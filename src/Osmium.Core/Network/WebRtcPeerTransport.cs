using System.Buffers;
using System.Collections.Concurrent;
using System.Runtime.InteropServices;
using Osmium.Core.Interop;
using Osmium.Core.Models;
using Osmium.Core.Services;
using SIPSorcery.Net;

namespace Osmium.Core.Network;

public sealed class WebRtcPeerTransport : IDisposable
{
    private const int MaxPacketBytes = 32768;
    private const int MaxQueuedVideoBytes = 384 * 1024;
    private const int MaxQueuedAudioPackets = 12;
    private const int MaxQueuedAuxPackets = 512;
    private const int MaxBufferedControlBytes = 2 * 1024 * 1024;
    private const int MaxBufferedMediaBytes = 256 * 1024;
    private const int MaxBufferedAudioBytes = 128 * 1024;

    private readonly IntPtr _nativeTransport;
    private readonly IntPtr _nativeAudioTransport;
    private readonly SignalingClient _signaling;
    private readonly string _sessionId;
    private readonly LoggingService _log;
    private readonly CancellationTokenSource _cts = new();
    private readonly TaskCompletionSource<bool> _readyTcs = new(TaskCreationOptions.RunContinuationsAsynchronously);
    private readonly TaskCompletionSource<bool> _mediaReadyTcs = new(TaskCreationOptions.RunContinuationsAsynchronously);

    // Video / Control send pipeline (completely isolated from audio)
    private readonly ConcurrentQueue<(byte[] Buf, int Len)> _ctrlQueue = new();
    private readonly ConcurrentQueue<(byte[] Buf, int Len)> _auxQueue = new();
    private int _queuedAuxCount;
    private readonly object _videoQueueLock = new();
    private readonly Queue<(byte[] Buf, int Len, int GroupId)> _videoQueue = new();
    private readonly SemaphoreSlim _sendSignal = new(0, 1);
    private int _signalPending;
    private int _queuedVideoBytes;
    private int _droppedVideoGroupId;

    // Dedicated Audio send pipeline ("audio" DataChannel)
    private readonly object _audioQueueLock = new();
    private readonly Queue<(byte[] Buf, int Len)> _audioQueue = new();
    private readonly SemaphoreSlim _audioSendSignal = new(0, 1);
    private int _audioSignalPending;

    private readonly object _iceLock = new();
    private readonly List<RTCIceCandidateInit> _pendingRemoteIce = [];

    private RTCPeerConnection? _pc;
    private RTCDataChannel? _ctrlChannel;
    private RTCDataChannel? _mediaChannel;
    private RTCDataChannel? _audioChannel;
    private OsmiumRelaySendDelegate? _sendDelegate;
    private OsmiumRelaySendDelegate? _audioSendDelegate;
    private Task? _sendTask;
    private Task? _audioSendTask;
    private bool _remoteDescSet;
    private bool _preferTailscale = true;
    private long _lastVideoEnqueuedMs;
    private int _disposed;
    private int _everConnected;
    private int _disconnectedRaised;

    public event Action<string>? Disconnected;

    private void NotifyTransportDisconnected(string reason)
    {
        if (Volatile.Read(ref _disposed) != 0) return;
        if (Volatile.Read(ref _everConnected) == 0) return;
        if (Interlocked.Exchange(ref _disconnectedRaised, 1) != 0) return;
        _log.Warn($"WebRTC transport disconnected ({_sessionId}): {reason}");
        try
        {
            if (_nativeTransport != IntPtr.Zero)
            {
                NativeMethods.Osmium_CloseTransport(_nativeTransport);
            }
            if (_nativeAudioTransport != IntPtr.Zero)
            {
                NativeMethods.Osmium_CloseTransport(_nativeAudioTransport);
            }
        }
        catch
        {
        }
        Disconnected?.Invoke(reason);
    }

    public string EndpointLabel
    {
        get;
        private set;
    } = "WebRTC P2P";

    public bool IsTurnRelayActive
    {
        get;
        private set;
    }

    public int NegotiatedTransportRoute
    {
        get;
        private set;
    } = 3;

    public ConnectionDiagnostics Diagnostics { get; }

    public WebRtcPeerTransport(
        IntPtr nativeTransport,
        IntPtr nativeAudioTransport,
        SignalingClient signaling,
        string sessionId,
        LoggingService log,
        ConnectionDiagnostics? sharedDiagnostics = null)
    {
        _nativeTransport = nativeTransport;
        _nativeAudioTransport = nativeAudioTransport;
        _signaling = signaling;
        _sessionId = sessionId;
        _log = log;
        Diagnostics = sharedDiagnostics ?? new ConnectionDiagnostics("WebRTC");
        Diagnostics.SetTransportKind("WebRTC");
    }

    public bool InitializePeerConnection(
        string stunHost,
        ushort stunPort,
        byte[] sessionToken16,
        byte[]? audioSessionToken16 = null,
        NetworkSettings? network = null,
        int localRole = 2)
    {
        try
        {
            network ??= new NetworkSettings();
            _preferTailscale = network.PreferTailscale;
            int normalizedRole = localRole == 1 ? 1 : 2;

            var iceServers = new List<RTCIceServer>();
            var stunUrls = network.StunServerUrls
                .Where(NetworkSettings.IsStunServerUrl)
                .Select(url => url!.Trim())
                .Distinct(StringComparer.OrdinalIgnoreCase)
                .ToList();
            if (stunUrls.Count == 0 && !string.IsNullOrWhiteSpace(stunHost))
            {
                ushort port = stunPort > 0 ? stunPort : (ushort)3478;
                stunUrls.Add($"stun:{stunHost}:{port}");
            }

            if (stunUrls.Count == 0)
            {
                stunUrls.Add("stun:stun.miwifi.com:3478");
                stunUrls.Add("stun:stun.qq.com:3478");
                stunUrls.Add("stun:stun.l.google.com:19302");
            }

            iceServers.Add(new RTCIceServer { urls = string.Join(',', stunUrls) });

            bool hasTurn = false;
            foreach (string? configuredUrl in network.TurnServerUrls)
            {
                if (!NetworkSettings.IsTurnServerUrl(configuredUrl)) continue;
                string url = configuredUrl!.Trim();
                if (!network.HasTurnCredentials)
                {
                    _log.Warn("Skipping TURN server because its username or password is not configured.");
                    continue;
                }

                iceServers.Add(new RTCIceServer
                {
                    urls = url,
                    username = network.TurnUsername,
                    credential = network.TurnPassword
                });
                hasTurn = true;
            }

            Diagnostics.SetStage(ConnectionStage.IceGathering,
                $"STUN {stunUrls.Count}, TURN {(hasTurn ? "configured" : "unavailable")}");

            var config = new RTCConfiguration
            {
                iceServers = iceServers,
                X_ICEIncludeAllInterfaceAddresses = true
            };

            _pc = new RTCPeerConnection(config);

            var blockedProxyIps = LocalProxyPolicy.Bypass ? LocalProxyPolicy.GetProxyVpnLocalIps() : null;
            _pc.onicecandidate += cand =>
            {
                if (Volatile.Read(ref _disposed) != 0 || cand == null) return;
                try
                {
                    string raw = cand.ToString();
                    if (string.IsNullOrWhiteSpace(raw)) return;
                    if (!raw.StartsWith("candidate:", StringComparison.OrdinalIgnoreCase))
                    {
                        raw = "candidate:" + raw;
                    }

                    if (!_preferTailscale && ConnectionDiagnostics.IsEndpointTailscale(raw))
                    {
                        return;
                    }

                    if (LocalProxyPolicy.Bypass)
                    {
                        if (LocalProxyPolicy.IsProxyFakeIpString(raw))
                        {
                            return;
                        }

                        if (blockedProxyIps != null && blockedProxyIps.Count > 0)
                        {
                            foreach (string blockedIp in blockedProxyIps)
                            {
                                if (raw.Contains($" {blockedIp} ", StringComparison.Ordinal))
                                {
                                    return;
                                }
                            }
                        }
                    }

                    Diagnostics.AddLocalCandidate(raw);
                    _ = _signaling.SendWebRtcIceAsync(
                        _sessionId,
                        raw,
                        cand.sdpMid,
                        cand.sdpMLineIndex);
                }
                catch
                {
                }
            };

            _pc.onicegatheringstatechange += state =>
            {
                if (Diagnostics.Stage is ConnectionStage.Connected or ConnectionStage.TurnRelay or
                    ConnectionStage.CandidateSelected or ConnectionStage.Dtls or ConnectionStage.DataChannel)
                {
                    return;
                }

                var stage = state == RTCIceGatheringState.complete
                    ? ConnectionStage.IceConnectivity
                    : ConnectionStage.IceGathering;
                Diagnostics.SetStage(stage, state.ToString());
            };

            _pc.oniceconnectionstatechange += state =>
            {
                switch (state)
                {
                    case RTCIceConnectionState.connected:
                        InspectSelectedIcePair();
                        if (Diagnostics.Stage != ConnectionStage.Connected)
                        {
                            Diagnostics.SetStage(ConnectionStage.Dtls,
                                IsTurnRelayActive ? "DTLS over TURN relay" : state.ToString());
                        }
                        break;
                    case RTCIceConnectionState.failed:
                    case RTCIceConnectionState.closed:
                        Diagnostics.MarkFailed(ConnectionStage.IceConnectivity, $"ICE {state}");
                        NotifyTransportDisconnected($"ICE {state}");
                        break;
                    default:
                        if (Diagnostics.Stage is ConnectionStage.Signaling or ConnectionStage.IceGathering or
                            ConnectionStage.IceConnectivity)
                        {
                            Diagnostics.SetStage(ConnectionStage.IceConnectivity, state.ToString());
                        }
                        break;
                }
            };

            _pc.onconnectionstatechange += state =>
            {
                _log.Info($"WebRTC P2P connection state ({_sessionId}): {state}");
                if (state == RTCPeerConnectionState.connected)
                {
                    InspectSelectedIcePair();
                    if (Diagnostics.Stage != ConnectionStage.Connected)
                    {
                        Diagnostics.SetStage(ConnectionStage.DataChannel, state.ToString());
                    }
                }
                else if (state == RTCPeerConnectionState.failed || state == RTCPeerConnectionState.closed)
                {
                    if (Volatile.Read(ref _disposed) == 0)
                    {
                        var failedAt = Diagnostics.Stage is ConnectionStage.Connected or ConnectionStage.Failed
                            ? ConnectionStage.Dtls
                            : Diagnostics.Stage;
                        Diagnostics.MarkFailed(failedAt, $"PeerConnection {state}");
                    }

                    _readyTcs.TrySetResult(false);
                    _mediaReadyTcs.TrySetResult(false);
                    NotifyTransportDisconnected($"PeerConnection {state}");
                }
            };

            _pc.ondatachannel += dc =>
            {
                if (Volatile.Read(ref _disposed) != 0 || dc == null) return;
                AttachDataChannel(dc);
            };

            _sendDelegate = OnNativeSendRelay;
            if (NativeMethods.Osmium_EnableTransportRelay(
                    _nativeTransport,
                    sessionToken16,
                    normalizedRole,
                    _sendDelegate,
                    EndpointLabel) == 0)
            {
                _log.Warn("Osmium_EnableTransportRelay returned 0 for WebRTC video transport");
                Diagnostics.MarkFailed(ConnectionStage.DataChannel, "Native transport relay bind failed");
                return false;
            }

            if (_nativeAudioTransport != IntPtr.Zero && audioSessionToken16 != null && audioSessionToken16.Length == 16)
            {
                _audioSendDelegate = OnNativeSendAudioRelay;
                if (NativeMethods.Osmium_EnableTransportRelay(
                        _nativeAudioTransport,
                        audioSessionToken16,
                        normalizedRole,
                        _audioSendDelegate,
                        "WebRTC Audio") != 0)
                {
                    _audioSendTask = Task.Run(() => AudioSendLoopAsync(_cts.Token));
                }
                else
                {
                    _log.Warn("Osmium_EnableTransportRelay returned 0 for WebRTC audio transport; video continues");
                }
            }

            _sendTask = Task.Run(() => SendLoopAsync(_cts.Token));
            return true;
        }
        catch (Exception ex)
        {
            _log.Warn($"WebRtcPeerTransport initialize failed: {ex.Message}");
            Diagnostics.MarkFailed(ConnectionStage.IceGathering, ex.Message);
            return false;
        }
    }

    public async Task<string?> CreateOfferAndChannelsAsync()
    {
        if (_pc == null || Volatile.Read(ref _disposed) != 0)
        {
            return null;
        }

        try
        {
            var ctrl = await _pc.createDataChannel("ctrl", new RTCDataChannelInit { ordered = true });
            if (ctrl == null)
            {
                Diagnostics.MarkFailed(ConnectionStage.DataChannel, "Failed to create ctrl DataChannel");
                return null;
            }
            AttachDataChannel(ctrl);

            var media = await _pc.createDataChannel("media", new RTCDataChannelInit
            {
                ordered = false,
                maxRetransmits = 0
            });
            if (media != null)
            {
                AttachDataChannel(media);
            }

            if (_nativeAudioTransport != IntPtr.Zero)
            {
                var audio = await _pc.createDataChannel("audio", new RTCDataChannelInit
                {
                    ordered = false,
                    maxRetransmits = 0
                });
                if (audio != null)
                {
                    AttachDataChannel(audio);
                }
            }

            var offer = _pc.createOffer(null);
            await _pc.setLocalDescription(offer);
            return offer.sdp;
        }
        catch (Exception ex)
        {
            _log.Warn($"WebRTC offer creation failed: {ex.Message}");
            Diagnostics.MarkFailed(ConnectionStage.IceGathering, ex.Message);
            return null;
        }
    }

    public bool HandleRemoteAnswer(string answerSdp)
    {
        if (_pc == null || Volatile.Read(ref _disposed) != 0 || string.IsNullOrWhiteSpace(answerSdp))
        {
            return false;
        }

        try
        {
            var setResult = _pc.setRemoteDescription(new RTCSessionDescriptionInit
            {
                type = RTCSdpType.answer,
                sdp = answerSdp
            });
            if (setResult != SetDescriptionResultEnum.OK)
            {
                _log.Warn($"WebRTC setRemoteDescription(answer) failed: {setResult}");
                Diagnostics.MarkFailed(ConnectionStage.Signaling, $"Invalid SDP answer ({setResult})");
                return false;
            }

            FlushPendingRemoteIce();
            return true;
        }
        catch (Exception ex)
        {
            _log.Warn($"WebRTC answer handling failed: {ex.Message}");
            Diagnostics.MarkFailed(ConnectionStage.Signaling, ex.Message);
            return false;
        }
    }

    public async Task<string?> HandleRemoteOfferAndCreateAnswerAsync(string offerSdp)
    {
        if (_pc == null || Volatile.Read(ref _disposed) != 0 || string.IsNullOrWhiteSpace(offerSdp))
        {
            return null;
        }

        try
        {
            var setResult = _pc.setRemoteDescription(new RTCSessionDescriptionInit
            {
                type = RTCSdpType.offer,
                sdp = offerSdp
            });

            if (setResult != SetDescriptionResultEnum.OK)
            {
                _log.Warn($"WebRTC setRemoteDescription failed: {setResult}");
                Diagnostics.MarkFailed(ConnectionStage.Signaling, $"Invalid SDP offer ({setResult})");
                return null;
            }

            FlushPendingRemoteIce();

            var answer = _pc.createAnswer(null);
            await _pc.setLocalDescription(answer);
            return answer.sdp;
        }
        catch (Exception ex)
        {
            _log.Warn($"WebRTC offer handling failed: {ex.Message}");
            Diagnostics.MarkFailed(ConnectionStage.Signaling, ex.Message);
            return null;
        }
    }

    private void FlushPendingRemoteIce()
    {
        if (_pc == null) return;
        List<RTCIceCandidateInit> queued;
        lock (_iceLock)
        {
            _remoteDescSet = true;
            queued = [.. _pendingRemoteIce];
            _pendingRemoteIce.Clear();
        }

        foreach (var cand in queued)
        {
            try
            {
                _pc.addIceCandidate(cand);
            }
            catch
            {
            }
        }
    }

    private void InspectSelectedIcePair()
    {
        try
        {
            var rtpChannel = _pc?.GetRtpChannel();
            var nominated = rtpChannel?.NominatedEntry;
            if (nominated?.LocalCandidate != null && nominated.RemoteCandidate != null)
            {
                var lc = nominated.LocalCandidate;
                var rc = nominated.RemoteCandidate;
                bool isRelay = lc.type == RTCIceCandidateType.relay || rc.type == RTCIceCandidateType.relay;
                string localEp = $"{lc.type} {lc.address}:{lc.port}/{lc.protocol}";
                string remoteEp = $"{rc.type} {rc.address}:{rc.port}/{rc.protocol}";
                bool isTailscale = !isRelay && _preferTailscale &&
                                   (ConnectionDiagnostics.IsEndpointTailscale(lc.address) ||
                                    ConnectionDiagnostics.IsEndpointTailscale(rc.address));

                IsTurnRelayActive = isRelay;
                if (isRelay)
                {
                    NegotiatedTransportRoute = 4;
                    EndpointLabel = $"TURN Relay ({rc.address}:{rc.port})";
                    Diagnostics.MarkCandidateSelected(localEp, remoteEp, "TURN Relay", isTurnRelay: true);
                }
                else if (isTailscale)
                {
                    NegotiatedTransportRoute = 5;
                    EndpointLabel = $"WebRTC Tailscale ({rc.address}:{rc.port})";
                    Diagnostics.MarkCandidateSelected(localEp, remoteEp, "Tailscale", isTailscale: true);
                }
                else
                {
                    NegotiatedTransportRoute = 3;
                    EndpointLabel = $"WebRTC P2P ({rc.address}:{rc.port})";
                    Diagnostics.MarkCandidateSelected(localEp, remoteEp, "WebRTC P2P");
                }

                return;
            }

            // Fallback heuristic if NominatedEntry is not yet populated
            bool localHasOnlyRelay = Diagnostics.LocalCandidates.Count > 0 &&
                                     Diagnostics.LocalCandidates.All(ConnectionDiagnostics.IsIceCandidateRelay);
            bool remoteHasOnlyRelay = Diagnostics.RemoteCandidates.Count > 0 &&
                                      Diagnostics.RemoteCandidates.All(ConnectionDiagnostics.IsIceCandidateRelay);
            if (localHasOnlyRelay || remoteHasOnlyRelay)
            {
                IsTurnRelayActive = true;
                NegotiatedTransportRoute = 4;
                EndpointLabel = "WebRTC TURN Relay";
                Diagnostics.MarkTurnRelay("TURN relay candidate pair");
            }
        }
        catch
        {
        }
    }

    public void AddRemoteIceCandidate(string candidate, string? sdpMid, int sdpMLineIndex)
    {
        if (Volatile.Read(ref _disposed) != 0 || string.IsNullOrWhiteSpace(candidate)) return;
        if (!_preferTailscale && ConnectionDiagnostics.IsEndpointTailscale(candidate)) return;
        if (LocalProxyPolicy.Bypass && LocalProxyPolicy.IsProxyFakeIpString(candidate)) return;
        Diagnostics.AddRemoteCandidate(candidate);
        var init = new RTCIceCandidateInit
        {
            candidate = candidate,
            sdpMid = string.IsNullOrWhiteSpace(sdpMid) ? "0" : sdpMid,
            sdpMLineIndex = (ushort)Math.Clamp(sdpMLineIndex, 0, ushort.MaxValue)
        };

        bool canApply;
        lock (_iceLock)
        {
            canApply = _remoteDescSet && _pc != null;
            if (!canApply)
            {
                _pendingRemoteIce.Add(init);
            }
        }

        if (canApply)
        {
            try
            {
                _pc?.addIceCandidate(init);
            }
            catch
            {
            }
        }
    }

    public async Task<bool> WaitForChannelsReadyAsync(int timeoutMs, CancellationToken ct)
    {
        using var timeoutCts = new CancellationTokenSource(TimeSpan.FromMilliseconds(Math.Max(3000, timeoutMs)));
        using var linked = CancellationTokenSource.CreateLinkedTokenSource(ct, _cts.Token, timeoutCts.Token);
        using var reg = linked.Token.Register(() => _readyTcs.TrySetResult(false));

        bool ctrlReady = await _readyTcs.Task;
        if (!ctrlReady)
        {
            if (Diagnostics.Stage != ConnectionStage.Failed)
            {
                Diagnostics.MarkFailed(
                    timeoutCts.IsCancellationRequested ? ConnectionStage.IceConnectivity : Diagnostics.Stage,
                    timeoutCts.IsCancellationRequested ? "Timed out waiting for WebRTC DataChannel" : "WebRTC channel closed");
            }

            return false;
        }

        if (!_mediaReadyTcs.Task.IsCompleted)
        {
            using var mediaWait = new CancellationTokenSource(TimeSpan.FromMilliseconds(1500));
            using var mediaLinked = CancellationTokenSource.CreateLinkedTokenSource(linked.Token, mediaWait.Token);
            try
            {
                await _mediaReadyTcs.Task.WaitAsync(mediaLinked.Token);
            }
            catch
            {
            }
        }

        InspectSelectedIcePair();
        Diagnostics.MarkConnected(IsTurnRelayActive
            ? $"Connected via {EndpointLabel}"
            : $"Connected ({EndpointLabel})");
        return true;
    }

    private void AttachDataChannel(RTCDataChannel dc)
    {
        string label = (dc.label ?? string.Empty).Trim().ToLowerInvariant();
        if (label == "audio")
        {
            _audioChannel = dc;
            dc.onopen += () =>
            {
                _log.Info("WebRTC DataChannel opened: audio (independent)");
                SignalAudioSender();
            };
            dc.onclose += () =>
            {
                // Independent audio channel close NEVER terminates video/ctrl session,
                // but closes the native audio transport so host stops pumping audio into it.
                _log.Info("WebRTC DataChannel closed: audio");
                if (Volatile.Read(ref _disposed) == 0 && _nativeAudioTransport != IntPtr.Zero)
                {
                    try { NativeMethods.Osmium_CloseTransport(_nativeAudioTransport); } catch { }
                }
            };
            dc.onmessage += (channel, protocol, data) =>
            {
                if (Volatile.Read(ref _disposed) != 0 || _nativeAudioTransport == IntPtr.Zero ||
                    data == null || data.Length < 8 || data.Length > MaxPacketBytes)
                {
                    return;
                }

                NativeMethods.Osmium_PushTransportRelayPacket(_nativeAudioTransport, data, data.Length);
            };
            if (dc.readyState == RTCDataChannelState.open)
            {
                SignalAudioSender();
            }
            return;
        }

        if (label == "media")
        {
            _mediaChannel = dc;
        }
        else
        {
            _ctrlChannel = dc;
        }

        dc.onopen += () =>
        {
            _log.Info($"WebRTC DataChannel opened: {label}");
            InspectSelectedIcePair();
            if (label == "media")
            {
                _mediaReadyTcs.TrySetResult(true);
            }
            else
            {
                if (_readyTcs.TrySetResult(true))
                {
                    Volatile.Write(ref _everConnected, 1);
                    Diagnostics.MarkConnected($"{label} channel open ({EndpointLabel})");
                }
            }

            SignalSender();
        };

        dc.onclose += () =>
        {
            _log.Info($"WebRTC DataChannel closed: {label}");
            if (label != "media")
            {
                _readyTcs.TrySetResult(false);
                NotifyTransportDisconnected($"DataChannel {label} closed");
            }
        };

        dc.onmessage += (channel, protocol, data) =>
        {
            if (Volatile.Read(ref _disposed) != 0 || data == null || data.Length < 8 || data.Length > MaxPacketBytes)
            {
                return;
            }

            NativeMethods.Osmium_PushTransportRelayPacket(_nativeTransport, data, data.Length);
        };

        if (dc.readyState == RTCDataChannelState.open)
        {
            InspectSelectedIcePair();
            if (label == "media")
            {
                _mediaReadyTcs.TrySetResult(true);
            }
            else
            {
                if (_readyTcs.TrySetResult(true))
                {
                    Diagnostics.MarkConnected($"{label} channel open ({EndpointLabel})");
                }
            }

            SignalSender();
        }
    }

    private void SignalSender()
    {
        if (Interlocked.Exchange(ref _signalPending, 1) == 0)
        {
            try
            {
                _sendSignal.Release();
            }
            catch
            {
            }
        }
    }

    private void SignalAudioSender()
    {
        if (Interlocked.Exchange(ref _audioSignalPending, 1) == 0)
        {
            try
            {
                _audioSendSignal.Release();
            }
            catch
            {
            }
        }
    }

    private int OnNativeSendAudioRelay(IntPtr dataPtr, int length, int dropGroupId)
    {
        if (Volatile.Read(ref _disposed) != 0 || dataPtr == IntPtr.Zero || length <= 0 || length > MaxPacketBytes)
        {
            return 0;
        }

        var audioCh = _audioChannel;
        if (audioCh == null || audioCh.readyState != RTCDataChannelState.open)
        {
            return 1;
        }

        byte[] rented = ArrayPool<byte>.Shared.Rent(length);
        Marshal.Copy(dataPtr, rented, 0, length);
        lock (_audioQueueLock)
        {
            while (_audioQueue.Count >= MaxQueuedAudioPackets)
            {
                var stale = _audioQueue.Dequeue();
                ArrayPool<byte>.Shared.Return(stale.Buf);
            }

            _audioQueue.Enqueue((rented, length));
        }

        SignalAudioSender();
        return 1;
    }

    private int OnNativeSendRelay(IntPtr dataPtr, int length, int dropGroupId)
    {
        if (Volatile.Read(ref _disposed) != 0 || dataPtr == IntPtr.Zero || length <= 0 || length > MaxPacketBytes)
        {
            return 0;
        }

        if (dropGroupId == 0)
        {
            byte[] rented = ArrayPool<byte>.Shared.Rent(length);
            Marshal.Copy(dataPtr, rented, 0, length);
            _ctrlQueue.Enqueue((rented, length));
        }
        else if (dropGroupId == int.MinValue)
        {
            if (Volatile.Read(ref _queuedAuxCount) >= MaxQueuedAuxPackets)
            {
                SignalSender();
                return 0;
            }

            byte[] rented = ArrayPool<byte>.Shared.Rent(length);
            Marshal.Copy(dataPtr, rented, 0, length);
            _auxQueue.Enqueue((rented, length));
            Interlocked.Increment(ref _queuedAuxCount);
        }
        else
        {
            Volatile.Write(ref _lastVideoEnqueuedMs, Environment.TickCount64);
            bool isKeyframe = dropGroupId <= -2;
            if (!isKeyframe && dropGroupId == Volatile.Read(ref _droppedVideoGroupId))
            {
                return 1;
            }

            lock (_videoQueueLock)
            {
                if (!isKeyframe && dropGroupId == _droppedVideoGroupId)
                {
                    return 1;
                }

                int byteLimit = isKeyframe ? MaxQueuedVideoBytes * 2 : MaxQueuedVideoBytes;
                while (_queuedVideoBytes + length > byteLimit && _videoQueue.Count > 0)
                {
                    int targetGroup = _videoQueue.Peek().GroupId;
                    bool targetIsKeyframe = targetGroup <= -2;
                    if (targetIsKeyframe && (!isKeyframe || targetGroup == dropGroupId))
                    {
                        if (!isKeyframe)
                        {
                            Volatile.Write(ref _droppedVideoGroupId, dropGroupId);
                            return 1;
                        }

                        break;
                    }

                    if (!targetIsKeyframe)
                    {
                        Volatile.Write(ref _droppedVideoGroupId, targetGroup);
                    }

                    while (_videoQueue.Count > 0 && _videoQueue.Peek().GroupId == targetGroup)
                    {
                        var stale = _videoQueue.Dequeue();
                        _queuedVideoBytes -= stale.Len;
                        ArrayPool<byte>.Shared.Return(stale.Buf);
                    }

                    if (targetGroup == dropGroupId)
                    {
                        return 1;
                    }
                }

                byte[] rentedVideo = ArrayPool<byte>.Shared.Rent(length);
                Marshal.Copy(dataPtr, rentedVideo, 0, length);
                _queuedVideoBytes += length;
                _videoQueue.Enqueue((rentedVideo, length, dropGroupId));
            }
        }

        SignalSender();
        return 1;
    }

    private bool TryDequeueAudioPacket(out (byte[] Buf, int Len) item)
    {
        lock (_audioQueueLock)
        {
            if (_audioQueue.Count > 0)
            {
                item = _audioQueue.Dequeue();
                return true;
            }
        }

        item = default;
        return false;
    }

    private bool TryDequeueVideoChunk(out (byte[] Buf, int Len, int GroupId) item)
    {
        lock (_videoQueueLock)
        {
            while (_videoQueue.Count > 0)
            {
                var next = _videoQueue.Dequeue();
                _queuedVideoBytes -= next.Len;
                if (next.GroupId > 0 && next.GroupId == _droppedVideoGroupId)
                {
                    ArrayPool<byte>.Shared.Return(next.Buf);
                    continue;
                }

                item = next;
                return true;
            }
        }

        item = default;
        return false;
    }

    private async Task AudioSendLoopAsync(CancellationToken ct)
    {
        try
        {
            while (!ct.IsCancellationRequested)
            {
                await _audioSendSignal.WaitAsync(ct);
                Interlocked.Exchange(ref _audioSignalPending, 0);

                while (!ct.IsCancellationRequested && TryDequeueAudioPacket(out var aud))
                {
                    try
                    {
                        var audioCh = _audioChannel;
                        if (audioCh != null &&
                            audioCh.readyState == RTCDataChannelState.open &&
                            audioCh.bufferedAmount <= MaxBufferedAudioBytes)
                        {
                            audioCh.send(aud.Buf, 0, aud.Len);
                        }
                    }
                    catch
                    {
                    }
                    finally
                    {
                        ArrayPool<byte>.Shared.Return(aud.Buf);
                    }
                }
            }
        }
        catch (OperationCanceledException)
        {
        }
        catch (Exception ex)
        {
            _log.Warn($"WebRtcPeerTransport audio send loop error: {ex.Message}");
        }
    }

    private async Task SendLoopAsync(CancellationToken ct)
    {
        try
        {
            while (!ct.IsCancellationRequested)
            {
                await _sendSignal.WaitAsync(ct);
                Interlocked.Exchange(ref _signalPending, 0);

                while (!ct.IsCancellationRequested)
                {
                    bool didWork = false;
                    var ctrl = _ctrlChannel;
                    var media = _mediaChannel;
                    bool ctrlOpen = ctrl != null && ctrl.readyState == RTCDataChannelState.open;
                    bool mediaOpen = media != null && media.readyState == RTCDataChannelState.open;

                    if (!ctrlOpen && !mediaOpen)
                    {
                        break;
                    }

                    while (ctrlOpen && _ctrlQueue.TryDequeue(out var hi))
                    {
                        didWork = true;
                        try
                        {
                            // Wait briefly for SCTP buffer room instead of dropping critical control packets.
                            int waited = 0;
                            while (ctrl!.readyState == RTCDataChannelState.open &&
                                   ctrl.bufferedAmount > (ulong)MaxBufferedControlBytes &&
                                   waited < 40 && !ct.IsCancellationRequested)
                            {
                                await Task.Delay(2, ct);
                                waited++;
                            }

                            if (ctrl.readyState == RTCDataChannelState.open)
                            {
                                ctrl.send(hi.Buf, 0, hi.Len);
                            }
                        }
                        catch
                        {
                        }
                        finally
                        {
                            ArrayPool<byte>.Shared.Return(hi.Buf);
                        }
                    }

                    if (TryDequeueVideoChunk(out var vid))
                    {
                        didWork = true;
                        try
                        {
                            bool isKeyframe = vid.GroupId <= -2;
                            var targetCh = isKeyframe
                                ? (ctrlOpen ? ctrl : media)
                                : (mediaOpen ? media : ctrl);
                            if (targetCh != null && targetCh.readyState == RTCDataChannelState.open)
                            {
                                ulong cap = isKeyframe ? (ulong)MaxBufferedControlBytes * 2UL : (ulong)MaxBufferedMediaBytes;
                                if (!isKeyframe && targetCh.bufferedAmount > cap)
                                {
                                    Volatile.Write(ref _droppedVideoGroupId, vid.GroupId);
                                }
                                else
                                {
                                    targetCh.send(vid.Buf, 0, vid.Len);
                                }
                            }
                        }
                        catch
                        {
                        }
                        finally
                        {
                            ArrayPool<byte>.Shared.Return(vid.Buf);
                        }
                    }

                    // Drain bulk AuxData without EVER dropping packets or head-of-line blocking keyframes.
                    bool videoActive = Volatile.Read(ref _queuedVideoBytes) > 0 ||
                                       (Environment.TickCount64 - Volatile.Read(ref _lastVideoEnqueuedMs)) < 1000;
                    ulong auxBufCap = videoActive ? 131072UL : (ulong)MaxBufferedControlBytes;
                    int auxMaxPerLoop = videoActive ? 2 : 32;
                    if (ctrlOpen && _ctrlQueue.IsEmpty && (!videoActive || Volatile.Read(ref _queuedVideoBytes) == 0) && _auxQueue.TryPeek(out _))
                    {
                        int auxSent = 0;
                        while (auxSent < auxMaxPerLoop && ctrl!.readyState == RTCDataChannelState.open && _ctrlQueue.IsEmpty)
                        {
                            if (ctrl.bufferedAmount > auxBufCap)
                            {
                                await Task.Delay(videoActive ? 4 : 2, ct);
                                didWork = true;
                                break;
                            }

                            if (!_auxQueue.TryDequeue(out var aux))
                            {
                                break;
                            }

                            Interlocked.Decrement(ref _queuedAuxCount);
                            didWork = true;
                            auxSent++;
                            try
                            {
                                ctrl.send(aux.Buf, 0, aux.Len);
                            }
                            catch
                            {
                            }
                            finally
                            {
                                ArrayPool<byte>.Shared.Return(aux.Buf);
                            }
                        }
                    }

                    if (!didWork)
                    {
                        break;
                    }
                }
            }
        }
        catch (OperationCanceledException)
        {
        }
        catch (Exception ex)
        {
            _log.Warn($"WebRtcPeerTransport send loop error: {ex.Message}");
        }
        finally
        {
            DrainQueues();
        }
    }

    private void DrainQueues()
    {
        while (_ctrlQueue.TryDequeue(out var hi))
        {
            ArrayPool<byte>.Shared.Return(hi.Buf);
        }

        while (_auxQueue.TryDequeue(out var aux))
        {
            Interlocked.Decrement(ref _queuedAuxCount);
            ArrayPool<byte>.Shared.Return(aux.Buf);
        }

        lock (_audioQueueLock)
        {
            while (_audioQueue.Count > 0)
            {
                var aud = _audioQueue.Dequeue();
                ArrayPool<byte>.Shared.Return(aud.Buf);
            }
        }

        lock (_videoQueueLock)
        {
            while (_videoQueue.Count > 0)
            {
                var vid = _videoQueue.Dequeue();
                ArrayPool<byte>.Shared.Return(vid.Buf);
            }

            _queuedVideoBytes = 0;
        }
    }

    public void Dispose()
    {
        if (Interlocked.Exchange(ref _disposed, 1) != 0) return;
        _readyTcs.TrySetResult(false);
        _mediaReadyTcs.TrySetResult(false);
        try
        {
            _cts.Cancel();
        }
        catch
        {
        }

        try
        {
            _ctrlChannel?.close();
        }
        catch
        {
        }

        try
        {
            _mediaChannel?.close();
        }
        catch
        {
        }

        try
        {
            _audioChannel?.close();
        }
        catch
        {
        }

        try
        {
            _pc?.close();
            _pc?.Dispose();
        }
        catch
        {
        }

        DrainQueues();
        _cts.Dispose();
        _sendSignal.Dispose();
        _audioSendSignal.Dispose();
    }
}
