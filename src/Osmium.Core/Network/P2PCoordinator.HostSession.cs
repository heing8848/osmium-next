using System.Collections.Concurrent;
using System.Net;
using System.Net.Sockets;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;
using Osmium.Core.Interop;
using Osmium.Core.Models;
using Osmium.Core.Services;

namespace Osmium.Core.Network;

public sealed partial class P2PCoordinator : IDisposable
{
    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool LockWorkStation();

    private const uint PowerRequestContextVersion = 0;
    private const uint PowerRequestContextSimpleString = 0x00000001;
    private const int PowerRequestDisplayRequired = 0;
    private const int PowerRequestSystemRequired = 1;
    private const uint EsSystemRequired = 0x00000001;
    private const uint EsDisplayRequired = 0x00000002;
    private static readonly IntPtr InvalidHandleValue = new(-1);

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct ReasonContext
    {
        public uint Version;
        public uint Flags;
        [MarshalAs(UnmanagedType.LPWStr)]
        public string SimpleReasonString;
    }

    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    private static extern IntPtr PowerCreateRequest(ref ReasonContext context);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool PowerSetRequest(IntPtr powerRequest, int requestType);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool PowerClearRequest(IntPtr powerRequest, int requestType);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool CloseHandle(IntPtr handle);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern uint SetThreadExecutionState(uint esFlags);

    private readonly object _hostWakeLock = new();
    private IntPtr _hostPowerRequestHandle = IntPtr.Zero;

    private void AcquireHostSessionWakeLock()
    {
        try
        {
            // One-shot pulse wakes a turned-off monitor immediately before DXGI capture attaches.
            SetThreadExecutionState(EsSystemRequired | EsDisplayRequired);
        }
        catch
        {
        }

        lock (_hostWakeLock)
        {
            if (_hostPowerRequestHandle != IntPtr.Zero) return;
            try
            {
                var ctx = new ReasonContext
                {
                    Version = PowerRequestContextVersion,
                    Flags = PowerRequestContextSimpleString,
                    SimpleReasonString = "Osmium Next active remote desktop host session"
                };
                IntPtr h = PowerCreateRequest(ref ctx);
                if (h == IntPtr.Zero || h == InvalidHandleValue) return;

                PowerSetRequest(h, PowerRequestSystemRequired);
                PowerSetRequest(h, PowerRequestDisplayRequired);
                _hostPowerRequestHandle = h;
                _log.Info("Acquired host kernel power wake lock (prevents display-off / Modern Standby during remote session)");
            }
            catch (Exception ex)
            {
                _log.Warn($"AcquireHostSessionWakeLock failed: {ex.Message}");
            }
        }
    }

    private void ReleaseHostSessionWakeLock()
    {
        IntPtr h;
        lock (_hostWakeLock)
        {
            h = _hostPowerRequestHandle;
            _hostPowerRequestHandle = IntPtr.Zero;
        }
        if (h == IntPtr.Zero || h == InvalidHandleValue) return;

        try { PowerClearRequest(h, PowerRequestDisplayRequired); } catch { }
        try { PowerClearRequest(h, PowerRequestSystemRequired); } catch { }
        try { CloseHandle(h); } catch { }
    }

    private byte[]? _lastHostSyncedClipboardHash;
    private RemoteUsbDriveHost? _hostRemoteUsbDrive;
    private RemoteUsbIpHost? _hostRemoteUsbIp;

    // Dedicated independent File-Transfer Host channel(s) — completely isolated from the
    // Remote Desktop Control slot (_activeHostHandle). File transfers NEVER trigger Virtual Display,
    // DXGI capture, video encoding, audio capture, privacy screen, red taskbar, wallpaper blur,
    // settings lock, or remote-session takeover!
    private sealed class FileTransferHostSession
    {
        public required string SessionId { get; init; }
        public required string PeerDeviceId { get; init; }
        public required string PeerName { get; init; }
        public IntPtr Handle;
        public IntPtr Transport;
        public CloudRelayTransport? Relay;
        public WebRtcPeerTransport? WebRtc;
        public AuxTransferChannel? AuxChannel;
        public OsmiumHostEndedDelegate? EndedDelegate;
        public OsmiumAuxDataDelegate? AuxDataDelegate;
        public readonly ReaderWriterLockSlim NativeHandleLock = new(LockRecursionPolicy.NoRecursion);
        public int Disposed;
    }

    private readonly ConcurrentDictionary<string, FileTransferHostSession> _fileHostSessions =
        new(StringComparer.Ordinal);

    public int ActiveFileTransferHostCount => _fileHostSessions.Count;
    public string? ActiveFileTransferPeerName => _fileHostSessions.Values.FirstOrDefault()?.PeerName;

    public void StopAllFileTransferHostSessions(bool notifyPeers = true, string reason = "Host closed file transfer channel")
    {
        foreach (string sid in _fileHostSessions.Keys.ToArray())
        {
            StopFileTransferHostSession(sid, notifyPeers, reason);
        }
    }

    private void StopFileTransferHostSession(string sessionId, bool notifyPeer, string reason)
    {
        if (string.IsNullOrWhiteSpace(sessionId)) return;
        if (!_fileHostSessions.TryRemove(sessionId, out var sess)) return;
        if (Interlocked.Exchange(ref sess.Disposed, 1) != 0) return;

        IntPtr handle = Interlocked.Exchange(ref sess.Handle, IntPtr.Zero);
        IntPtr transport = Interlocked.Exchange(ref sess.Transport, IntPtr.Zero);
        try { sess.AuxChannel?.Dispose(); } catch { }

        if (handle != IntPtr.Zero)
        {
            sess.NativeHandleLock.EnterWriteLock();
            sess.NativeHandleLock.ExitWriteLock();
            try
            {
                NativeMethods.Osmium_StopHostSession(handle);
            }
            catch (Exception ex)
            {
                _log.Error($"Osmium_StopHostSession(AuxOnly) failed: {ex}");
            }
        }

        try { sess.Relay?.Dispose(); } catch { }
        try { sess.WebRtc?.Dispose(); } catch { }
        if (transport != IntPtr.Zero)
        {
            NativeMethods.Osmium_DestroyTransport(transport);
        }
        try { sess.NativeHandleLock.Dispose(); } catch { }

        if (notifyPeer && !string.IsNullOrEmpty(sess.PeerDeviceId))
        {
            _ = _signaling.SendSessionEndAsync(sess.SessionId, sess.PeerDeviceId, reason, role: "host", failed: false);
        }

        _log.Info($"Dedicated file-transfer host channel closed ({sess.SessionId}, peer={sess.PeerName}): {reason}");
        FileTransferHostChanged?.Invoke();
    }

    private void OnIncomingConnect(IncomingConnectEventArgs args)
    {
        _ = Task.Run(() => HandleIncomingConnectAsync(args));
    }

    private async Task HandleIncomingConnectAsync(IncomingConnectEventArgs args)
    {
        try
        {
            // Upstream cloud signaling strips unknown JSON fields (`fileTransferOnly`), so an
            // incoming standalone File Transfer may arrive here with `args.FileTransferOnly == false`.
            // NEVER kick or reject an active remote-desktop session (`HasActiveHostPipeline`) before
            // WaitClientAuthHost verifies `Osmium_IsTransportAuxOnly(transport)` / `isFileOnlyProfile`!
            if (args.FileTransferOnly)
            {
                if (!_settings.Settings.HostAllowFileTransfer)
                {
                    await _signaling.SendConnectRejectAsync(args.SessionId, args.ClientDeviceId, "FILE_TRANSFER_DISABLED",
                        "Host disabled file transfer");
                    return;
                }
            }
            else if (!EffectiveAllowRemoteControl && !_settings.Settings.HostAllowFileTransfer)
            {
                await _signaling.SendConnectRejectAsync(args.SessionId, args.ClientDeviceId, "REMOTE_DISABLED",
                    "Host disabled remote control");
                return;
            }

            bool tookOverSession = false;

            bool relayOnly = _settings.Settings.RelayOnly || args.RelayOnly;
            bool hostEncrypt = args.EncryptionRequired || _signaling.EncryptionRequired || _settings.Settings.EnableEncryption;
            if (args.EnableEncryption != hostEncrypt)
            {
                await _signaling.SendConnectRejectAsync(
                    args.SessionId,
                    args.ClientDeviceId,
                    "ENCRYPTION_MISMATCH",
                    "Encryption setting mismatch between host and controller");
                return;
            }

            if (!args.SameAccountVerified && _settings.Settings.RequireApprovalDialog &&
                ConfirmIncomingConnectionAsync != null)
            {
                bool allowed = await ConfirmIncomingConnectionAsync(args);
                if (!allowed)
                {
                    await _signaling.SendConnectRejectAsync(args.SessionId, args.ClientDeviceId, "USER_DECLINED",
                        "Host user declined connection");
                    return;
                }

                if (!args.FileTransferOnly && !EffectiveAllowRemoteControl && !_settings.Settings.HostAllowFileTransfer)
                {
                    await _signaling.SendConnectRejectAsync(args.SessionId, args.ClientDeviceId, "REMOTE_DISABLED",
                        "Host disabled remote control");
                    return;
                }
            }

            byte[] sessionToken = Convert.FromHexString(args.SessionId);
            if (sessionToken.Length != 16)
            {
                await _signaling.SendConnectRejectAsync(args.SessionId, args.ClientDeviceId, "BAD_TOKEN",
                    "Invalid session token");
                return;
            }

            using var hostEcdh = ECDiffieHellman.Create(ECCurve.NamedCurves.nistP256);
            byte[] hostPubBytes = hostEcdh.PublicKey.ExportSubjectPublicKeyInfo();
            byte[] challengeNonce = RandomNumberGenerator.GetBytes(16);
            byte[] clientPubBytes = Convert.FromBase64String(args.ClientPublicKeyBase64);

            var id = _settings.Identity;
            string primaryCode = args.SameAccountVerified && !string.IsNullOrWhiteSpace(args.SameAccountAuthSecret)
                ? args.SameAccountAuthSecret
                : id.TemporaryAccessCode;
            byte[] tempTag =
                ComputeAccessAuthTag(primaryCode, sessionToken, challengeNonce, clientPubBytes, hostPubBytes);
            bool hasFixed = id.UseFixedAccessCode && !string.IsNullOrWhiteSpace(id.FixedAccessCode);
            byte[] fixedTag = hasFixed
                ? ComputeAccessAuthTag(id.FixedAccessCode, sessionToken, challengeNonce, clientPubBytes, hostPubBytes)
                : new byte[32];
            byte[] audioSessionToken = DeriveAudioSessionToken(sessionToken);
            byte[]? aesKey = null;
            IntPtr transport = IntPtr.Zero;
            IntPtr audioTransport = IntPtr.Zero;
            Task<(IntPtr Handle, string CandidatesJson)>? preTransportTask = null;
            Task<(IntPtr Handle, string CandidatesJson)>? preAudioTransportTask = null;
            CloudRelayTransport? hostRelay = null;
            CloudRelayTransport? hostAudioRelay = null;
            CancellationTokenSource? hostAudioCts = null;
            Task? hostAudioTask = null;
            var hostAudioAttachLock = new object();
            IntPtr activeHostHandleForAudio = IntPtr.Zero;
            bool audioTransportReady = false;
            bool audioTransportAttached = false;
            WebRtcPeerTransport? hostWebRtc = null;
            bool startedHost = false;

            var authTcs =
                new TaskCompletionSource<ConnectAuthEventArgs>(TaskCreationOptions.RunContinuationsAsynchronously);
            var bridgeReadyTcs =
                new TaskCompletionSource<BridgeReadyEventArgs>(TaskCreationOptions.RunContinuationsAsynchronously);
            var relayFallbackTcs =
                new TaskCompletionSource<RelayFallbackEventArgs>(TaskCreationOptions.RunContinuationsAsynchronously);
            var webrtcOfferTcs =
                new TaskCompletionSource<WebRtcSdpEventArgs>(TaskCreationOptions.RunContinuationsAsynchronously);
            var earlyWebRtcIce = new List<WebRtcIceEventArgs>();
            var earlyIceLock = new object();

            void OnAuth(ConnectAuthEventArgs a)
            {
                if (a.SessionId == args.SessionId) authTcs.TrySetResult(a);
            }

            void OnBridgeReady(BridgeReadyEventArgs br)
            {
                if (br.SessionId == args.SessionId) bridgeReadyTcs.TrySetResult(br);
            }

            void OnRelayFallback(RelayFallbackEventArgs rf)
            {
                if (rf.SessionId == args.SessionId &&
                    !string.Equals(rf.Channel, "audio", StringComparison.OrdinalIgnoreCase))
                {
                    relayFallbackTcs.TrySetResult(rf);
                }
            }

            void OnWebRtcOffer(WebRtcSdpEventArgs offer)
            {
                if (offer.SessionId == args.SessionId) webrtcOfferTcs.TrySetResult(offer);
            }

            void OnWebRtcIce(WebRtcIceEventArgs ice)
            {
                if (ice.SessionId != args.SessionId) return;
                WebRtcPeerTransport? rtc;
                lock (earlyIceLock)
                {
                    rtc = hostWebRtc;
                    if (rtc == null)
                    {
                        earlyWebRtcIce.Add(ice);
                        return;
                    }
                }

                rtc.AddRemoteIceCandidate(ice.Candidate, ice.SdpMid, ice.SdpMLineIndex);
            }

            bool handshakeAbortedByPeer = false;

            void OnHandshakeSessionEnded(string endedSid, string _, string endedReason)
            {
                if (!string.Equals(endedSid, args.SessionId, StringComparison.Ordinal)) return;
                if (string.Equals(endedReason, SignalingClient.PeerOfflineReason, StringComparison.Ordinal)) return;
                handshakeAbortedByPeer = true;
                _log.Info($"Incoming host handshake aborted by peer ({args.SessionId}): {endedReason}");
                authTcs.TrySetCanceled();
                bridgeReadyTcs.TrySetCanceled();
                relayFallbackTcs.TrySetCanceled();
                webrtcOfferTcs.TrySetCanceled();
            }

            _signaling.ConnectAuthReceived += OnAuth;
            _signaling.BridgeReady += OnBridgeReady;
            _signaling.RelayFallbackReceived += OnRelayFallback;
            _signaling.WebRtcOfferReceived += OnWebRtcOffer;
            _signaling.WebRtcIceReceived += OnWebRtcIce;
            _signaling.SessionEnded += OnHandshakeSessionEnded;

            int transportRoute = 0;
            var epSb = new StringBuilder(128);
            OsmiumClientConfig negotiatedProfile;
            bool bridgeReadyReached = false;
            var hostDiag = new ConnectionDiagnostics("NativeP2P");
            hostDiag.SetStage(ConnectionStage.Signaling, $"Incoming request from {DeviceIdentity.FormatDeviceId(args.ClientDeviceId)}");
            if (!args.FileTransferOnly && !HasActiveHostPipeline)
            {
                HostConnectionDiagnostics = hostDiag;
            }
            try
            {
                await _signaling.SendConnectChallengeAsync(
                    args.SessionId,
                    args.ClientDeviceId,
                    Convert.ToBase64String(hostPubBytes),
                    Convert.ToBase64String(challengeNonce),
                    hostEncrypt,
                    relayOnly: relayOnly);

                var (stunHost, stunPort) = relayOnly ? (null, (ushort)0) : GetStunEndpoint();
                if (!relayOnly && _settings.Settings.StunPortOverride <= 0 &&
                    !string.IsNullOrWhiteSpace(args.StunHost) && args.StunPort > 0)
                {
                    (stunHost, stunPort) = (args.StunHost, args.StunPort);
                }

                var preStunHost = stunHost;
                var preStunPort = stunPort;
                preTransportTask = Task.Run(() =>
                {
                    var sb = new StringBuilder(4096);
                    int ok = NativeMethods.Osmium_CreateTransport(preStunHost, preStunPort, _settings.Settings.Network.PreferTailscale ? 1 : 0, out IntPtr h, sb,
                        sb.Capacity);
                    return ok != 0 && h != IntPtr.Zero ? (h, sb.ToString()) : (IntPtr.Zero, string.Empty);
                });
                if (!args.FileTransferOnly)
                {
                    preAudioTransportTask = Task.Run(() =>
                    {
                        var sb = new StringBuilder(4096);
                        int ok = NativeMethods.Osmium_CreateTransport(preStunHost, preStunPort, _settings.Settings.Network.PreferTailscale ? 1 : 0, out IntPtr h, sb,
                            sb.Capacity);
                        return ok != 0 && h != IntPtr.Zero ? (h, sb.ToString()) : (IntPtr.Zero, string.Empty);
                    });
                }

                ConnectAuthEventArgs authMsg;
                using (var authTimeout = new CancellationTokenSource(TimeSpan.FromSeconds(15)))
                using (authTimeout.Token.Register(() => authTcs.TrySetCanceled()))
                {
                    try
                    {
                        authMsg = await authTcs.Task;
                    }
                    catch (OperationCanceledException)
                    {
                        _log.Warn($"Timed out waiting for access code auth from {args.ClientDeviceId}");
                        return;
                    }
                }

                byte[] receivedTag;
                try
                {
                    receivedTag = Convert.FromBase64String(authMsg.AuthTagBase64);
                }
                catch
                {
                    await _signaling.SendConnectRejectAsync(args.SessionId, args.ClientDeviceId, "INVALID_ACCESS_CODE",
                        "Invalid remote access code");
                    return;
                }

                bool tagMatched = receivedTag.Length == 32 &&
                                  (CryptographicOperations.FixedTimeEquals(receivedTag, tempTag) ||
                                   (hasFixed && CryptographicOperations.FixedTimeEquals(receivedTag, fixedTag)));
                if (!tagMatched)
                {
                    _log.Warn($"Rejected incoming connection from {args.ClientDeviceId}: invalid access code");
                    await _signaling.SendConnectRejectAsync(args.SessionId, args.ClientDeviceId, "INVALID_ACCESS_CODE",
                        "Invalid remote access code");
                    return;
                }

                string preCandidatesJson = string.Empty;
                if (preTransportTask != null)
                {
                    var pre = await preTransportTask;
                    preTransportTask = null;
                    transport = pre.Handle;
                    preCandidatesJson = pre.CandidatesJson;
                }
                else
                {
                    var candSb = new StringBuilder(4096);
                    if (NativeMethods.Osmium_CreateTransport(stunHost, stunPort, _settings.Settings.Network.PreferTailscale ? 1 : 0, out transport, candSb,
                            candSb.Capacity) != 0 && transport != IntPtr.Zero)
                    {
                        preCandidatesJson = candSb.ToString();
                    }
                }

                string preAudioCandidatesJson = "[]";
                if (preAudioTransportTask != null)
                {
                    try
                    {
                        var preAudio = await preAudioTransportTask;
                        preAudioTransportTask = null;
                        audioTransport = preAudio.Handle;
                        if (audioTransport != IntPtr.Zero && !string.IsNullOrWhiteSpace(preAudio.CandidatesJson))
                        {
                            preAudioCandidatesJson = preAudio.CandidatesJson;
                        }
                    }
                    catch
                    {
                        preAudioTransportTask = null;
                    }
                }

                if (transport == IntPtr.Zero)
                {
                    await _signaling.SendConnectRejectAsync(args.SessionId, args.ClientDeviceId, "TRANSPORT_ERROR",
                        "Host failed to bind UDP socket");
                    return;
                }

                if (!await _signaling.SendConnectAuthVerifiedAsync(
                        args.SessionId,
                        args.ClientDeviceId,
                        AppVersionInfo.Current,
                        args.WebRtcRequested ? null : (relayOnly ? "[]" : preCandidatesJson),
                        args.WebRtcRequested ? null : (relayOnly ? "[]" : preAudioCandidatesJson)))
                {
                    return;
                }

                bool reliableUnderlying = false;
                if (args.WebRtcRequested)
                {
                    if (relayOnly)
                    {
                        await _signaling.SendConnectRejectAsync(args.SessionId, args.ClientDeviceId,
                            "TRANSPORT_ERROR", "Cloud relay only mode does not support WebRTC clients");
                        return;
                    }

                    bridgeReadyReached = true;
                    aesKey = DeriveSessionAesKey(hostEcdh, clientPubBytes, sessionToken);
                    if (audioTransport != IntPtr.Zero)
                    {
                        byte[] audioAesKey = DeriveAudioAesKey(aesKey);
                        try
                        {
                            NativeMethods.Osmium_SetTransportEncryption(audioTransport, hostEncrypt ? 1 : 0);
                            if (hostEncrypt)
                            {
                                NativeMethods.Osmium_SetTransportKey(audioTransport, audioAesKey);
                            }
                            NativeMethods.Osmium_SetTransportKcpEnabled(audioTransport, 0);
                        }
                        finally
                        {
                            CryptographicOperations.ZeroMemory(audioAesKey);
                        }
                    }

                    string rtcStunHost = !string.IsNullOrWhiteSpace(args.StunHost)
                        ? args.StunHost
                        : (stunHost ?? string.Empty);
                    ushort rtcStunPort = args.StunPort > 0 ? args.StunPort : stunPort;

                    var rtc = new WebRtcPeerTransport(transport, audioTransport, _signaling, args.SessionId, _log, hostDiag);
                    if (!rtc.InitializePeerConnection(rtcStunHost, rtcStunPort, sessionToken, audioSessionToken,
                            _settings.Settings.Network, localRole: 2))
                    {
                        rtc.Dispose();
                        await _signaling.SendConnectRejectAsync(args.SessionId, args.ClientDeviceId, "TRANSPORT_ERROR",
                            "Host failed to initialize WebRTC transport");
                        return;
                    }

                    audioTransportReady = audioTransport != IntPtr.Zero;

                    List<WebRtcIceEventArgs> bufferedIce;
                    lock (earlyIceLock)
                    {
                        hostWebRtc = rtc;
                        bufferedIce = [.. earlyWebRtcIce];
                        earlyWebRtcIce.Clear();
                    }

                    foreach (var ice in bufferedIce)
                    {
                        rtc.AddRemoteIceCandidate(ice.Candidate, ice.SdpMid, ice.SdpMLineIndex);
                    }

                    WebRtcSdpEventArgs offer;
                    using (var offerTimeout = new CancellationTokenSource(TimeSpan.FromSeconds(18)))
                    using (offerTimeout.Token.Register(() => webrtcOfferTcs.TrySetCanceled()))
                    {
                        try
                        {
                            offer = await webrtcOfferTcs.Task;
                        }
                        catch (OperationCanceledException)
                        {
                            _log.Warn($"Timed out waiting for WebRTC offer for session {args.SessionId}");
                            return;
                        }
                    }

                    string? answerSdp = await rtc.HandleRemoteOfferAndCreateAnswerAsync(offer.Sdp);
                    if (string.IsNullOrWhiteSpace(answerSdp))
                    {
                        await _signaling.SendConnectRejectAsync(args.SessionId, args.ClientDeviceId, "TRANSPORT_ERROR",
                            "Host failed to generate WebRTC answer");
                        return;
                    }

                    await _signaling.SendWebRtcAnswerAsync(args.SessionId, answerSdp);

                    bool rtcReady = await rtc.WaitForChannelsReadyAsync(18000, CancellationToken.None);
                    if (!rtcReady)
                    {
                        _log.Warn($"WebRTC P2P channels failed to open for session {args.SessionId}");
                        return;
                    }

                    transportRoute = rtc.NegotiatedTransportRoute;
                    reliableUnderlying = true;
                    epSb.Clear();
                    epSb.Append(rtc.EndpointLabel);

                    NativeMethods.Osmium_SetTransportEncryption(transport, hostEncrypt ? 1 : 0);
                    if (hostEncrypt)
                    {
                        NativeMethods.Osmium_SetTransportKey(transport, aesKey);
                    }

                    NativeMethods.Osmium_SetTransportKcpEnabled(transport, 0);

                    int rtcAuthOk = NativeMethods.Osmium_WaitClientAuthHost(
                        transport,
                        tempTag,
                        fixedTag,
                        hasFixed ? 1 : 0,
                        12000,
                        out negotiatedProfile);

                    CryptographicOperations.ZeroMemory(aesKey);
                    aesKey = null;

                    if (rtcAuthOk != 1)
                    {
                        _log.Warn(
                            $"Rejected incoming WebRTC connection from {args.ClientDeviceId}: tunnel auth failed or timed out");
                        await _signaling.SendConnectRejectAsync(args.SessionId, args.ClientDeviceId,
                            "INVALID_ACCESS_CODE",
                            "Tunnel access code verification failed");
                        return;
                    }
                }
                else
                {
                    string localCandidatesJson = preCandidatesJson;
                    string localAudioCandidatesJson = preAudioCandidatesJson;
                    hostDiag.SetStage(ConnectionStage.IceGathering, relayOnly ? "Relay-only mode" : "Local UDP candidates gathered");
                    hostDiag.AddCandidatesFromJson(localCandidatesJson, isLocal: true);

                    BridgeReadyEventArgs bridge;
                    using (var bridgeTimeout = new CancellationTokenSource(TimeSpan.FromSeconds(18)))
                    using (bridgeTimeout.Token.Register(() => bridgeReadyTcs.TrySetCanceled()))
                    {
                        try
                        {
                            while (!bridgeReadyTcs.Task.IsCompleted && !bridgeTimeout.IsCancellationRequested)
                            {
                                using var retryDelayCts =
                                    CancellationTokenSource.CreateLinkedTokenSource(bridgeTimeout.Token);
                                var retryDelay = Task.Delay(TimeSpan.FromSeconds(4), retryDelayCts.Token);
                                var step = await Task.WhenAny(bridgeReadyTcs.Task, retryDelay);
                                if (step == bridgeReadyTcs.Task)
                                {
                                    retryDelayCts.Cancel();
                                    break;
                                }

                                if (!bridgeTimeout.IsCancellationRequested)
                                {
                                    if (!await _signaling.SendBridgeCandidatesAsync(
                                            args.SessionId,
                                            relayOnly ? "[]" : localCandidatesJson,
                                            relayOnly ? "[]" : localAudioCandidatesJson,
                                            bridgeTimeout.Token))
                                    {
                                        return;
                                    }
                                }
                            }

                            bridge = await bridgeReadyTcs.Task;
                            bridgeReadyReached = true;
                            hostDiag.AddCandidatesFromJson(bridge.CandidatesJson, isLocal: false);
                            hostDiag.SetStage(ConnectionStage.IceConnectivity, "Bridge candidates exchanged");
                        }
                        catch (OperationCanceledException)
                        {
                            _log.Warn($"Timed out waiting for bridge candidates for session {args.SessionId}");
                            return;
                        }
                    }

                    aesKey = DeriveSessionAesKey(hostEcdh, clientPubBytes, sessionToken);

                    // Setup independent audio transport IN PARALLEL with video punching (zero extra latency!)
                    // Standalone file-transfer sessions skip audio completely.
                    if (!args.FileTransferOnly && audioTransport != IntPtr.Zero)
                    {
                        byte[] audioAesKey = DeriveAudioAesKey(aesKey);
                        try
                        {
                            NativeMethods.Osmium_SetTransportEncryption(audioTransport, hostEncrypt ? 1 : 0);
                            if (hostEncrypt)
                            {
                                NativeMethods.Osmium_SetTransportKey(audioTransport, audioAesKey);
                            }
                            NativeMethods.Osmium_SetTransportKcpEnabled(audioTransport, 0);
                        }
                        finally
                        {
                            CryptographicOperations.ZeroMemory(audioAesKey);
                        }

                        hostAudioCts = new CancellationTokenSource();
                        CancellationToken audioCt = hostAudioCts.Token;
                        string sidForAudio = args.SessionId;
                        IntPtr audioTxLocal = audioTransport;
                        hostAudioTask = Task.Run(async () =>
                        {
                            var audioFbTcs = new TaskCompletionSource<RelayFallbackEventArgs>(
                                TaskCreationOptions.RunContinuationsAsynchronously);
                            void OnAudioFb(RelayFallbackEventArgs rf)
                            {
                                if (rf.SessionId == sidForAudio &&
                                    string.Equals(rf.Channel, "audio", StringComparison.OrdinalIgnoreCase))
                                {
                                    audioFbTcs.TrySetResult(rf);
                                }
                            }

                            _signaling.RelayFallbackReceived += OnAudioFb;
                            try
                            {
                                int aRoute = 0;
                                var aEpSb = new StringBuilder(128);
                                int aPunchOk = 0;
                                bool skipDirectAudio = relayOnly || string.IsNullOrWhiteSpace(bridge.AudioCandidatesJson) ||
                                    bridge.AudioCandidatesJson == "[]";
                                if (!skipDirectAudio)
                                {
                                    bool hasAudioTs =
                                        localAudioCandidatesJson.Contains("\"ts4\"", StringComparison.OrdinalIgnoreCase) ||
                                        bridge.AudioCandidatesJson.Contains("\"ts4\"", StringComparison.OrdinalIgnoreCase);
                                    for (int aAttempt = 1; aAttempt <= 2 && !audioCt.IsCancellationRequested; aAttempt++)
                                    {
                                        int audioPunchTimeoutMs = hasAudioTs ? (aAttempt == 1 ? 3200 : 2600) : 1400;
                                        aEpSb.Clear();
                                        aPunchOk = NativeMethods.Osmium_ConnectPeerP2P(
                                            audioTxLocal,
                                            audioSessionToken,
                                            2,
                                            bridge.AudioCandidatesJson,
                                            audioPunchTimeoutMs,
                                            out aRoute,
                                            aEpSb,
                                            aEpSb.Capacity);
                                        if (aPunchOk != 0 || audioFbTcs.Task.IsCompleted) break;
                                    }
                                }

                                bool aReady = aPunchOk != 0;
                                if (!aReady && !_signaling.IsDirectSession(sidForAudio) && !audioCt.IsCancellationRequested)
                                {
                                    try
                                    {
                                        if (!skipDirectAudio || string.IsNullOrWhiteSpace(bridge.AudioRelayToken))
                                        {
                                            await _signaling.SendRelayFallbackAsync(sidForAudio, "audio");
                                        }
                                    }
                                    catch
                                    {
                                    }

                                    RelayFallbackEventArgs? allocation = null;
                                    string arToken = bridge.AudioRelayToken;
                                    string arPath = string.IsNullOrWhiteSpace(bridge.AudioRelayPath)
                                        ? "/relay-audio"
                                        : bridge.AudioRelayPath;
                                    if (string.IsNullOrWhiteSpace(arToken))
                                    {
                                        try
                                        {
                                            var rf = allocation = await _signaling.WaitForRelayAllocationAsync(
                                                audioFbTcs.Task, sidForAudio, "audio", audioCt);
                                            arToken = rf.AudioRelayToken;
                                            if (!string.IsNullOrWhiteSpace(rf.AudioRelayPath)) arPath = rf.AudioRelayPath;
                                        }
                                        catch
                                        {
                                        }
                                    }

                                    if (!string.IsNullOrWhiteSpace(arToken) && !audioCt.IsCancellationRequested)
                                    {
                                        string sigNorm = SignalingClient.NormalizeServerUrl(
                                            _settings.Settings.Network.SignalingServerUrl);
                                        var relayUri = CloudRelayTransport.BuildRelayUri(
                                            sigNorm, arPath, sidForAudio, "host", arToken);
                                        string relayLabel = allocation?.RouteId is { Length: > 0 }
                                            ? "Audio Relay"
                                            : $"{relayUri.Host} (WSS Audio Relay)";
                                        var aRelay = new CloudRelayTransport(audioTxLocal, relayLabel, _log);
                                        bool relayOk = await aRelay.ConnectAndBindAsync(
                                            relayUri, audioSessionToken, 2, 12000, audioCt, _signaling, allocation);
                                        if (relayOk && !audioCt.IsCancellationRequested)
                                        {
                                            lock (_hostLock)
                                            {
                                                if (_activeHostAudioTransport == audioTxLocal)
                                                {
                                                    _activeHostAudioRelay = aRelay;
                                                }
                                                else
                                                {
                                                    hostAudioRelay = aRelay;
                                                }
                                            }
                                            aReady = true;
                                            _log.Info($"Host independent audio connected via {arPath}");
                                        }
                                        else
                                        {
                                            aRelay.Dispose();
                                        }
                                    }
                                }
                                else if (aReady)
                                {
                                    _log.Info($"Host independent audio connected direct (route={aRoute}, ep={aEpSb})");
                                }

                                if (aReady && !audioCt.IsCancellationRequested)
                                {
                                    IntPtr attachTarget = IntPtr.Zero;
                                    lock (hostAudioAttachLock)
                                    {
                                        audioTransportReady = true;
                                        if (activeHostHandleForAudio != IntPtr.Zero && !audioTransportAttached)
                                        {
                                            attachTarget = activeHostHandleForAudio;
                                            audioTransportAttached = true;
                                        }
                                    }

                                    if (attachTarget != IntPtr.Zero)
                                    {
                                        _hostNativeHandleLock.EnterReadLock();
                                        try
                                        {
                                            bool stillActive;
                                            lock (_hostLock) stillActive = (_activeHostHandle == attachTarget);
                                            if (stillActive)
                                            {
                                                NativeMethods.Osmium_AttachHostAudioTransport(attachTarget, audioTxLocal);
                                            }
                                        }
                                        finally
                                        {
                                            _hostNativeHandleLock.ExitReadLock();
                                        }
                                    }
                                }
                            }
                            catch (Exception ex)
                            {
                                _log.Warn($"Host independent audio setup failed (video unaffected): {ex.Message}");
                            }
                            finally
                            {
                                _signaling.RelayFallbackReceived -= OnAudioFb;
                            }
                        }, CancellationToken.None);
                    }

                    bool skipDirectVideo = relayOnly || string.IsNullOrWhiteSpace(bridge.CandidatesJson) ||
                        bridge.CandidatesJson == "[]";
                    bool hasTailscaleCand =
                        localCandidatesJson.Contains("\"ts4\"", StringComparison.OrdinalIgnoreCase) ||
                        bridge.CandidatesJson.Contains("\"ts4\"", StringComparison.OrdinalIgnoreCase);
                    const int maxDirectAttempts = 2;
                    int punchOk = 0;
                    for (int attempt = 1; !skipDirectVideo && attempt <= maxDirectAttempts; attempt++)
                    {
                        if (attempt > 1)
                        {
                            try
                            {
                                await _signaling.SendBridgeCandidatesAsync(args.SessionId, localCandidatesJson,
                                    localAudioCandidatesJson);
                            }
                            catch
                            {
                            }
                        }

                        int videoPunchTimeoutMs = hasTailscaleCand ? (attempt == 1 ? 3200 : 2600) : 1400;
                        long attemptStartMs = Environment.TickCount64;
                        epSb.Clear();
                        punchOk = await Task.Run(() => NativeMethods.Osmium_ConnectPeerP2P(
                            transport,
                            sessionToken,
                            2,
                            bridge.CandidatesJson,
                            videoPunchTimeoutMs,
                            out transportRoute,
                            epSb,
                            epSb.Capacity));

                        if (punchOk != 0)
                        {
                            _signaling.RecordDirectPeerEndpoint(args.ClientDeviceId, epSb.ToString());
                            break;
                        }

                        if (Environment.TickCount64 - attemptStartMs < 200 || relayFallbackTcs.Task.IsCompleted)
                        {
                            break;
                        }
                    }

                    bool webrtcFallbackUsed = false;

                    async Task<bool> SwitchHostToWebRtcAsync(WebRtcSdpEventArgs offer)
                    {
                        if (relayOnly || string.IsNullOrWhiteSpace(offer.Sdp)) return false;
                        string rtcStunHost = !string.IsNullOrWhiteSpace(args.StunHost)
                            ? args.StunHost
                            : (stunHost ?? string.Empty);
                        ushort rtcStunPort = args.StunPort > 0 ? args.StunPort : stunPort;

                        // Cancel direct UDP audio setup before WebRTC attaches the audioTransport handle.
                        try { hostAudioCts?.Cancel(); } catch { }
                        var rtc = new WebRtcPeerTransport(transport, audioTransport, _signaling, args.SessionId, _log, hostDiag);
                        if (!rtc.InitializePeerConnection(
                                rtcStunHost,
                                rtcStunPort,
                                sessionToken,
                                audioSessionToken,
                                _settings.Settings.Network,
                                localRole: 2))
                        {
                            rtc.Dispose();
                            return false;
                        }

                        List<WebRtcIceEventArgs> bufferedIce;
                        lock (earlyIceLock)
                        {
                            hostWebRtc = rtc;
                            bufferedIce = [.. earlyWebRtcIce];
                            earlyWebRtcIce.Clear();
                        }

                        foreach (var ice in bufferedIce)
                        {
                            rtc.AddRemoteIceCandidate(ice.Candidate, ice.SdpMid, ice.SdpMLineIndex);
                        }

                        string? answerSdp = await rtc.HandleRemoteOfferAndCreateAnswerAsync(offer.Sdp);
                        if (string.IsNullOrWhiteSpace(answerSdp))
                        {
                            lock (earlyIceLock) hostWebRtc = null;
                            rtc.Dispose();
                            return false;
                        }

                        await _signaling.SendWebRtcAnswerAsync(args.SessionId, answerSdp);
                        bool rtcReady = await rtc.WaitForChannelsReadyAsync(14000, CancellationToken.None);
                        if (!rtcReady)
                        {
                            lock (earlyIceLock) hostWebRtc = null;
                            rtc.Dispose();
                            return false;
                        }

                        webrtcFallbackUsed = true;
                        audioTransportReady = audioTransport != IntPtr.Zero;
                        transportRoute = rtc.NegotiatedTransportRoute;
                        epSb.Clear();
                        epSb.Append(rtc.EndpointLabel);
                        return true;
                    }

                    async Task<bool> SwitchHostToCloudRelayAsync()
                    {
                        hostDiag.SetTransportKind("CloudRelay");
                        hostDiag.SetStage(ConnectionStage.CloudRelay, "Requesting WSS relay token");
                        try
                        {
                            if (!skipDirectVideo || string.IsNullOrWhiteSpace(bridge.RelayToken))
                            {
                                await _signaling.SendRelayFallbackAsync(args.SessionId);
                            }
                        }
                        catch
                        {
                        }

                        RelayFallbackEventArgs? allocation = null;
                        string rToken = bridge.RelayToken;
                        string rPath = string.IsNullOrWhiteSpace(bridge.RelayPath) ? "/relay" : bridge.RelayPath;
                        if (string.IsNullOrWhiteSpace(rToken))
                        {
                            try
                            {
                                var rf = allocation = await _signaling.WaitForRelayAllocationAsync(
                                    relayFallbackTcs.Task, args.SessionId, "video", CancellationToken.None);
                                rToken = rf.RelayToken;
                                if (!string.IsNullOrWhiteSpace(rf.RelayPath)) rPath = rf.RelayPath;
                            }
                            catch
                            {
                            }
                        }

                        if (string.IsNullOrWhiteSpace(rToken))
                        {
                            hostDiag.MarkFailed(ConnectionStage.CloudRelay, "Relay token unavailable");
                            return false;
                        }

                        hostRelay?.Dispose();
                        string sigNorm = SignalingClient.NormalizeServerUrl(_settings.Settings.Network.SignalingServerUrl);
                        var relayUri =
                            CloudRelayTransport.BuildRelayUri(sigNorm, rPath, args.SessionId, "host", rToken);
                        string relayLabel = allocation?.RouteId is { Length: > 0 }
                            ? "Relay"
                            : $"{relayUri.Host} (WSS Relay)";
                        hostRelay = new CloudRelayTransport(transport, relayLabel, _log);
                        bool relayOk = await hostRelay.ConnectAndBindAsync(relayUri, sessionToken, 2, 12000,
                            CancellationToken.None, _signaling, allocation);
                        if (!relayOk)
                        {
                            hostRelay.Dispose();
                            hostRelay = null;
                            hostDiag.MarkFailed(ConnectionStage.CloudRelay, $"Failed connecting to {relayLabel}");
                            return false;
                        }

                        transportRoute = 4;
                        epSb.Clear();
                        epSb.Append(hostRelay.EndpointLabel);
                        hostDiag.MarkCloudRelay(hostRelay.EndpointLabel);
                        return true;
                    }

                    if (punchOk != 0)
                    {
                        hostDiag.MarkCandidateSelected("local-udp", epSb.ToString(), FormatNativeRouteName(transportRoute),
                            isTurnRelay: false, isTailscale: transportRoute == 5);
                    }
                    else
                    {
                        bool fallbackOk = false;
                        if (!skipDirectVideo)
                        {
                            if (!webrtcOfferTcs.Task.IsCompleted && !relayFallbackTcs.Task.IsCompleted)
                            {
                                await Task.WhenAny(webrtcOfferTcs.Task, relayFallbackTcs.Task, Task.Delay(2500));
                            }

                            if (webrtcOfferTcs.Task.IsCompletedSuccessfully)
                            {
                                fallbackOk = await SwitchHostToWebRtcAsync(await webrtcOfferTcs.Task);
                            }
                        }

                        if (!fallbackOk && !await SwitchHostToCloudRelayAsync())
                        {
                            hostDiag.MarkFailed(
                                skipDirectVideo ? ConnectionStage.CloudRelay : ConnectionStage.IceConnectivity,
                                skipDirectVideo
                                    ? "Host Cloud Relay connection failed"
                                    : "Host direct P2P, WebRTC/TURN, and Cloud Relay all failed");
                            _log.Warn(skipDirectVideo
                                ? $"Host failed to connect to Cloud Relay for {args.ClientDeviceId}"
                                : $"Host failed both direct P2P and Cloud Relay for {args.ClientDeviceId}");
                            return;
                        }
                    }

                    NativeMethods.Osmium_SetTransportEncryption(transport, hostEncrypt ? 1 : 0);
                    if (hostEncrypt)
                    {
                        NativeMethods.Osmium_SetTransportKey(transport, aesKey);
                    }

                    NativeMethods.Osmium_SetTransportKcpEnabled(transport,
                        (bridge.KcpEnabled && transportRoute != 4 && !webrtcFallbackUsed) ? 1 : 0);

                    int hostAuthTimeoutMs = (transportRoute == 4 || webrtcFallbackUsed)
                        ? 12000
                        : (transportRoute == 5
                            ? (relayFallbackTcs.Task.IsCompleted ? 5000 : 8500)
                            : (relayFallbackTcs.Task.IsCompleted ? 3000 : 6500));
                    int authOk = NativeMethods.Osmium_WaitClientAuthHost(
                        transport,
                        tempTag,
                        fixedTag,
                        hasFixed ? 1 : 0,
                        hostAuthTimeoutMs,
                        out negotiatedProfile);

                    if (authOk != 1 && transportRoute != 4 && !webrtcFallbackUsed)
                    {
                        if (await SwitchHostToCloudRelayAsync())
                        {
                            authOk = NativeMethods.Osmium_WaitClientAuthHost(
                                transport,
                                tempTag,
                                fixedTag,
                                hasFixed ? 1 : 0,
                                12000,
                                out negotiatedProfile);
                        }
                    }

                    CryptographicOperations.ZeroMemory(aesKey);
                    aesKey = null;

                    if (authOk != 1)
                    {
                        bool authRejected = authOk < 0;
                        hostDiag.MarkFailed(ConnectionStage.Dtls,
                            authRejected ? "Tunnel access code rejected" : "Tunnel access code verification timed out");
                        _log.Warn(
                            $"Rejected incoming connection from {args.ClientDeviceId}: tunnel auth {(authRejected ? "rejected" : "timed out")} (authOk={authOk}, route={transportRoute})");
                        await _signaling.SendConnectRejectAsync(args.SessionId, args.ClientDeviceId,
                            authRejected ? "INVALID_ACCESS_CODE" : "TUNNEL_AUTH_TIMEOUT",
                            authRejected ? "Tunnel access code verification failed" : "Tunnel authentication timed out");
                        return;
                    }

                    hostDiag.MarkConnected($"Authenticated via {epSb}");
                    reliableUnderlying = transportRoute == 4 || webrtcFallbackUsed || bridge.KcpEnabled;
                }

                var s = _settings.Settings;
                bool isFileOnlyProfile = negotiatedProfile.TargetWidth == 320 &&
                                         negotiatedProfile.TargetHeight == 180 &&
                                         negotiatedProfile.Fps <= 2 &&
                                         negotiatedProfile.BitrateKbps <= 64;
                bool isFileTransferOnly = args.FileTransferOnly ||
                                          NativeMethods.Osmium_IsTransportAuxOnly(transport) != 0 ||
                                          isFileOnlyProfile;

                if (isFileTransferOnly)
                {
                    // Tear down any speculative audio transport immediately (e.g. if signaling stripped fileTransferOnly)
                    try { hostAudioCts?.Cancel(); } catch { }
                    if (audioTransport != IntPtr.Zero)
                    {
                        IntPtr audioToDestroy = audioTransport;
                        audioTransport = IntPtr.Zero;
                        var audioRelayToDispose = hostAudioRelay;
                        hostAudioRelay = null;
                        var audioCtsToDispose = hostAudioCts;
                        hostAudioCts = null;
                        if (hostAudioTask != null && !hostAudioTask.IsCompleted)
                        {
                            _ = hostAudioTask.ContinueWith(_ =>
                            {
                                audioRelayToDispose?.Dispose();
                                audioCtsToDispose?.Dispose();
                                NativeMethods.Osmium_DestroyTransport(audioToDestroy);
                            }, TaskScheduler.Default);
                        }
                        else
                        {
                            audioRelayToDispose?.Dispose();
                            audioCtsToDispose?.Dispose();
                            NativeMethods.Osmium_DestroyTransport(audioToDestroy);
                        }
                    }
                    else
                    {
                        hostAudioRelay?.Dispose();
                        hostAudioRelay = null;
                        hostAudioCts?.Dispose();
                        hostAudioCts = null;
                    }

                    if (!s.HostAllowFileTransfer)
                    {
                        await _signaling.SendConnectRejectAsync(args.SessionId, args.ClientDeviceId,
                            "FILE_TRANSFER_DISABLED", "Host disabled file transfer");
                        return;
                    }

                    // Replace any previous stale file-transfer channel from the same peer ONLY
                    // (never touches _activeHostHandle remote-desktop control!).
                    foreach (var existing in _fileHostSessions.Values.ToArray())
                    {
                        if (string.Equals(existing.PeerDeviceId, args.ClientDeviceId, StringComparison.OrdinalIgnoreCase))
                        {
                            StopFileTransferHostSession(existing.SessionId, notifyPeer: false,
                                reason: "Replaced by newer file transfer connection");
                        }
                    }

                    bool ftSameAccount = args.SameAccountVerified ||
                                         (_account.IsLoggedIn &&
                                          !string.IsNullOrWhiteSpace(args.ControllerUserId) &&
                                          string.Equals(args.ControllerUserId, _account.CurrentUserId,
                                              StringComparison.OrdinalIgnoreCase));
                    string ftRawDev = !string.IsNullOrWhiteSpace(args.ControllerDeviceName)
                        ? args.ControllerDeviceName
                        : args.ClientName;
                    string ftPeerDisplay = ftSameAccount
                        ? _account.ResolveAccountDeviceName(args.ClientDeviceId, ftRawDev)
                        : (!string.IsNullOrWhiteSpace(args.ControllerUserName) ? args.ControllerUserName : args.ClientName);

                    var fileSess = new FileTransferHostSession
                    {
                        SessionId = args.SessionId,
                        PeerDeviceId = args.ClientDeviceId,
                        PeerName = ftPeerDisplay,
                        Transport = transport,
                        Relay = hostRelay,
                        WebRtc = hostWebRtc
                    };

                    var fileAux = new AuxTransferChannel(
                        isController: false,
                        sendRaw: (data, len) =>
                        {
                            if (Volatile.Read(ref fileSess.Disposed) != 0) return false;
                            fileSess.NativeHandleLock.EnterReadLock();
                            try
                            {
                                IntPtr h = Volatile.Read(ref fileSess.Handle);
                                if (h == IntPtr.Zero) return false;
                                return NativeMethods.Osmium_HostSendAuxData(h, data, len) != 0;
                            }
                            finally
                            {
                                fileSess.NativeHandleLock.ExitReadLock();
                            }
                        },
                        log: _log,
                        reliableUnderlyingTransport: reliableUnderlying);

                    fileAux.DirectDownloadDirectory = s.ResolveFileReceiveDirectory();
                    fileAux.ConfigureTransferTuning(
                        threadsOverride: s.FileTransferThreads,
                        bufferSizeKb: s.FileTransferBufferSizeKb,
                        windowScaleMode: s.FileTransferWindowScale,
                        multiThreadMinMb: s.FileTransferMultiThreadMinMb);
                    fileAux.GetHostAllowsFileTransfer = () => _settings.Settings.HostAllowFileTransfer;
                    fileAux.EnableFileBrowserHost(
                        allowFileTransfer: () => _settings.Settings.HostAllowFileTransfer,
                        getMaxBytes: () => 0L);

                    // Strict channel isolation: ONLY FileControl & FileSegment are permitted on the
                    // standalone File-Transfer channel (zero clipboard mutation, zero USB/IP).
                    fileAux.ValidateIncomingTransfer = (type, totalBytes) =>
                    {
                        if (!_settings.Settings.HostAllowFileTransfer) return AuxTransferRejectReason.Disabled;
                        if (type == AuxTransferType.FileControl)
                        {
                            return totalBytes <= 8L * 1024 * 1024
                                ? AuxTransferRejectReason.None
                                : AuxTransferRejectReason.TooLarge;
                        }
                        if (type == AuxTransferType.FileSegment)
                        {
                            return AuxTransferRejectReason.None;
                        }
                        return AuxTransferRejectReason.Disabled;
                    };

                    fileSess.AuxChannel = fileAux;
                    fileSess.EndedDelegate = (code, msg) =>
                    {
                        _log.Info($"Dedicated file-transfer host channel ended ({code}): {msg}");
                        _ = Task.Run(() => StopFileTransferHostSession(fileSess.SessionId, notifyPeer: true, reason: msg));
                    };
                    fileSess.AuxDataDelegate = (dataPtr, length) =>
                    {
                        if (dataPtr == IntPtr.Zero || length <= 0 || Volatile.Read(ref fileSess.Disposed) != 0) return;
                        byte[] copy = new byte[length];
                        Marshal.Copy(dataPtr, copy, 0, length);
                        fileAux.HandleIncomingPacket(copy);
                    };

                    var fileCallbacks = new OsmiumHostCallbacks
                    {
                        OnStatsUpdated = IntPtr.Zero,
                        OnEnded = Marshal.GetFunctionPointerForDelegate(fileSess.EndedDelegate),
                        OnLog = IntPtr.Zero,
                        OnConfirmDriverAction = IntPtr.Zero,
                        OnAuxData = Marshal.GetFunctionPointerForDelegate(fileSess.AuxDataDelegate)
                    };

                    if (NativeMethods.Osmium_StartHostAuxOnly(transport, in fileCallbacks, out IntPtr fileHandle) == 0)
                    {
                        fileAux.Dispose();
                        fileSess.NativeHandleLock.Dispose();
                        return;
                    }

                    Volatile.Write(ref fileSess.Handle, fileHandle);
                    _fileHostSessions[args.SessionId] = fileSess;
                    string ftSid = args.SessionId;
                    if (hostRelay != null)
                    {
                        hostRelay.Disconnected += r =>
                            _ = Task.Run(() => StopFileTransferHostSession(ftSid, notifyPeer: true, reason: r));
                    }
                    if (hostWebRtc != null)
                    {
                        hostWebRtc.Disconnected += r =>
                            _ = Task.Run(() => StopFileTransferHostSession(ftSid, notifyPeer: true, reason: r));
                    }
                    startedHost = true;
                    transport = IntPtr.Zero;
                    hostRelay = null;
                    hostWebRtc = null;

                    _log.Info($"Dedicated file-transfer host channel started (session={args.SessionId}, peer={ftPeerDisplay}, route={transportRoute}; zero VDD/capture/audio/UI lock)");
                    FileTransferHostChanged?.Invoke();
                    await _signaling.SendSessionConfirmAsync(args.SessionId);
                    return;
                }

                // Confirmed genuine Remote Desktop session (`isFileTransferOnly == false`).
                // Perform desktop admission, circular-loop guard, and single-slot takeover/HOST_BUSY
                // checks ONLY here — strictly isolated from standalone file-transfer connections!
                if (!EffectiveAllowRemoteControl)
                {
                    await _signaling.SendConnectRejectAsync(args.SessionId, args.ClientDeviceId, "REMOTE_DISABLED",
                        "Host disabled remote control");
                    return;
                }

                string normalizedIncomingClient = DeviceIdentity.NormalizeDeviceId(args.ClientDeviceId);
                string? activeDesktopTarget = _activeClientDesktopTargetId;
                if (!string.IsNullOrEmpty(activeDesktopTarget) &&
                    string.Equals(activeDesktopTarget, normalizedIncomingClient, StringComparison.OrdinalIgnoreCase))
                {
                    await _signaling.SendConnectRejectAsync(args.SessionId, args.ClientDeviceId, "CIRCULAR_SESSION",
                        "Cannot form circular remote control loop between the same two devices");
                    return;
                }

                if (HasActiveHostPipeline)
                {
                    bool incomingSameAccount =
                        args.SameAccountVerified ||
                        (_account.IsLoggedIn &&
                         !string.IsNullOrWhiteSpace(args.ControllerUserId) &&
                         string.Equals(args.ControllerUserId, _account.CurrentUserId,
                             StringComparison.OrdinalIgnoreCase));
                    var activeInfoNow = ActiveHostSessionInfo;
                    bool canTakeover =
                        incomingSameAccount &&
                        (activeInfoNow == null || activeInfoNow.IsSameAccount || !_hostSessionEstablished);

                    if (canTakeover)
                    {
                        tookOverSession = true;
                        _log.Info(
                            $"Same-account device {args.ClientDeviceId} taking over active host session from {activeInfoNow?.PeerDeviceId ?? _activeHostPeerId ?? "unknown"}");
                        StopHostSession(notifyPeer: true, notifyEndedReason: "已被您的另一台设备接管", isTakeover: true);
                        await Task.Delay(150);
                    }
                    else
                    {
                        await _signaling.SendConnectRejectAsync(args.SessionId, args.ClientDeviceId, "HOST_BUSY",
                            "Another remote control session is already active");
                        return;
                    }
                }

                HostConnectionDiagnostics = hostDiag;

                bool viewOnly = args.ViewOnlyRequested;
                _hostViewOnlySession = viewOnly;
                _hostRemoteSharedClipboardEnabled = true;
                _hostRemoteFileTransferEnabled = true;
                _hostRemoteFileTransferDirection = (int)FileTransferDirection.Bidirectional;
                _hostRemoteMaxFileTransferMb = 0; // 0 = unlimited
                _hostRemoteMaxClipboardMb = 32;
                Volatile.Write(ref _lastHostWrittenClipboardSeq, -1);
                _lastHostSyncedClipboardHash = null;

                _ = Task.Run(() => WindowsClipboardHelper.CleanupOldStagingDirs(TimeSpan.FromHours(6)));

                int maxBitrateKbps = s.HostLimitVideoRates ? s.HostMaxBitrateKbps : 0;
                int relayMaxBitrateKbps = _signaling.RelayBitrateLimitKbps(args.SessionId);
                if (transportRoute == 4 && (maxBitrateKbps <= 0 || maxBitrateKbps > relayMaxBitrateKbps))
                    maxBitrateKbps = relayMaxBitrateKbps;

                var hostCfg = new OsmiumHostConfig
                {
                    DisplayIndex = s.HostDisplayIndex,
                    MaxWidth = s.HostMaxWidth,
                    MaxHeight = s.HostMaxHeight,
                    MaxFps = s.HostLimitVideoRates ? s.HostMaxFps : 0,
                    MaxBitrateKbps = maxBitrateKbps,
                    CodecPreference = (int)s.HostCodec,
                    EncoderPreference = (int)s.HostEncoderMode,
                    CaptureAudio = s.HostCaptureAudio ? 1 : 0,
                    AllowInputControl = (!viewOnly && s.HostAllowInputControl) ? 1 : 0,
                    CaptureCursor = s.HostCaptureCursor ? 1 : 0,
                    AllowRemoteDriverMgmt = (!viewOnly && s.HostAllowRemoteDriverMgmt) ? 1 : 0,
                    RequireLocalDriverConfirm = s.HostRequireDriverConfirm ? 1 : 0,
                    PreferredEncoderGpuId = string.IsNullOrWhiteSpace(s.PreferredEncoderGpuId)
                        ? null
                        : s.PreferredEncoderGpuId.Trim(),
                    EnableVirtualDisplay = (!viewOnly && s.HostEnableVirtualDisplay) ? 1 : 0,
                    VirtualDisplayWidth = negotiatedProfile.TargetWidth > 0 ? negotiatedProfile.TargetWidth : 1920,
                    VirtualDisplayHeight = negotiatedProfile.TargetHeight > 0 ? negotiatedProfile.TargetHeight : 1080,
                    VirtualDisplayDpiPercent = Math.Clamp(s.HostVirtualDisplayDpiPercent, 100, 350),
                    VirtualDisplayOrientation = Math.Clamp(s.HostVirtualDisplayOrientation, 0, 3)
                };

                AuxTransferChannel? auxChannel = new AuxTransferChannel(
                    isController: false,
                    sendRaw: (data, len) =>
                    {
                        _hostNativeHandleLock.EnterReadLock();
                        try
                        {
                            IntPtr h;
                            lock (_hostLock) h = _activeHostHandle;
                            if (h == IntPtr.Zero) return false;
                            return NativeMethods.Osmium_HostSendAuxData(h, data, len) != 0;
                        }
                        finally
                        {
                            _hostNativeHandleLock.ExitReadLock();
                        }
                    },
                    log: _log,
                    reliableUnderlyingTransport: reliableUnderlying);

                auxChannel.DirectDownloadDirectory = _settings.Settings.ResolveFileReceiveDirectory();
                auxChannel.ConfigureTransferTuning(
                    threadsOverride: s.FileTransferThreads,
                    bufferSizeKb: s.FileTransferBufferSizeKb,
                    windowScaleMode: s.FileTransferWindowScale,
                    multiThreadMinMb: s.FileTransferMultiThreadMinMb);

                auxChannel.GetHostAllowsFileTransfer = () =>
                    !_hostViewOnlySession && _settings.Settings.HostAllowFileTransfer;

                auxChannel.EnableFileBrowserHost(
                    allowFileTransfer: () => !_hostViewOnlySession && _settings.Settings.HostAllowFileTransfer,
                    getMaxBytes: () => _hostRemoteMaxFileTransferMb <= 0
                        ? 0L
                        : (long)Math.Clamp(_hostRemoteMaxFileTransferMb, 1, 65535) * 1024L * 1024L);

                auxChannel.ValidateIncomingTransfer = (type, totalBytes) =>
                {
                    if (_hostViewOnlySession) return AuxTransferRejectReason.Disabled;

                    if (type is AuxTransferType.ClipboardText or AuxTransferType.ClipboardImage)
                    {
                        long maxClip = (long)Math.Clamp(_hostRemoteMaxClipboardMb, 1, 64) * 1024 * 1024 + 65536;
                        return totalBytes <= maxClip
                            ? AuxTransferRejectReason.None
                            : AuxTransferRejectReason.TooLarge;
                    }

                    if (type == AuxTransferType.FileControl)
                    {
                        if (!_settings.Settings.HostAllowFileTransfer)
                            return AuxTransferRejectReason.Disabled;
                        return totalBytes <= 8L * 1024 * 1024
                            ? AuxTransferRejectReason.None
                            : AuxTransferRejectReason.TooLarge;
                    }

                    if (type == AuxTransferType.UsbDriveRpc)
                    {
                        if (!_settings.Settings.HostAllowFileTransfer)
                            return AuxTransferRejectReason.Disabled;
                        return totalBytes <= 4L * 1024 * 1024
                            ? AuxTransferRejectReason.None
                            : AuxTransferRejectReason.TooLarge;
                    }

                    if (type == AuxTransferType.UsbIpTunnel)
                    {
                        if (!_settings.Settings.HostAllowInputControl)
                            return AuxTransferRejectReason.Disabled;
                        return totalBytes <= 2L * 1024 * 1024
                            ? AuxTransferRejectReason.None
                            : AuxTransferRejectReason.TooLarge;
                    }

                    if (type is AuxTransferType.FileBatch or AuxTransferType.FileSegment)
                    {
                        if (!_settings.Settings.HostAllowFileTransfer)
                            return AuxTransferRejectReason.Disabled;
                        if (type == AuxTransferType.FileBatch && !_hostRemoteFileTransferEnabled)
                            return AuxTransferRejectReason.Disabled;

                        var dir = (FileTransferDirection)_hostRemoteFileTransferDirection;
                        if (dir == FileTransferDirection.HostToControllerOnly)
                            return AuxTransferRejectReason.DirectionNotAllowed;

                        if (_hostRemoteMaxFileTransferMb <= 0)
                            return AuxTransferRejectReason.None;

                        long maxFiles = (long)Math.Clamp(_hostRemoteMaxFileTransferMb, 1, 65535) * 1024 * 1024 +
                                        16L * 1024 * 1024;
                        return totalBytes <= maxFiles
                            ? AuxTransferRejectReason.None
                            : AuxTransferRejectReason.TooLarge;
                    }

                    return AuxTransferRejectReason.Disabled;
                };

                auxChannel.RemoteFeatureConfigReceived += cfg =>
                {
                    _hostRemoteSharedClipboardEnabled = cfg.SharedClipboardEnabled;
                    _hostRemoteFileTransferEnabled = cfg.FileTransferEnabled;
                    _hostRemoteFileTransferDirection = (int)cfg.FileTransferDirection;
                    _hostRemoteMaxFileTransferMb = cfg.MaxFileTransferMb <= 0 ? 0 : Math.Clamp(cfg.MaxFileTransferMb, 1, 65535);
                    _hostRemoteMaxClipboardMb = Math.Clamp(cfg.MaxClipboardMb, 1, 64);
                    if (!cfg.FileTransferEnabled)
                    {
                        auxChannel.CancelAllFileTransfers();
                    }
                };

                auxChannel.ClipboardTextReceived += text =>
                {
                    if (_hostViewOnlySession) return;
                    _lastHostSyncedClipboardHash = SHA256.HashData(Encoding.UTF8.GetBytes(text ?? string.Empty));
                    WindowsClipboardHelper.TrySetText(text ?? string.Empty,
                        seq => Volatile.Write(ref _lastHostWrittenClipboardSeq, seq));
                };

                auxChannel.ClipboardImageReceived += imageOrDibBytes =>
                {
                    if (_hostViewOnlySession || imageOrDibBytes == null || imageOrDibBytes.Length < 16) return;
                    _lastHostSyncedClipboardHash = SHA256.HashData(imageOrDibBytes);
                    WindowsClipboardHelper.TrySetImage(imageOrDibBytes,
                        seq => Volatile.Write(ref _lastHostWrittenClipboardSeq, seq));
                };

                auxChannel.FilesReceived += (roots, itemCount, totalBytes) =>
                {
                    if (_hostViewOnlySession || !_settings.Settings.HostAllowFileTransfer) return;
                    if (WindowsClipboardHelper.TrySetDropFiles(roots,
                            seq => Volatile.Write(ref _lastHostWrittenClipboardSeq, seq)))
                    {
                        _log.Info($"Host staged {itemCount} file item(s) ({totalBytes} bytes) to clipboard");
                    }
                };

                _hostStatsDelegate = (in OsmiumHostStats stats) => HostStatsUpdated?.Invoke(stats);
                _hostEndedDelegate = (code, msg) =>
                {
                    _log.Info($"Host session ended ({code}): {msg}");
                    _ = Task.Run(() => StopHostSession(notifyPeer: true, notifyEndedReason: msg));
                };
                _hostDriverConfirmDelegate = actionType =>
                {
                    if (ConfirmDriverActionAsync == null) return 0;
                    try
                    {
                        bool isInstall = actionType == 1;
                        var task = ConfirmDriverActionAsync(isInstall, args.ClientName);
                        if (task.Wait(45000))
                        {
                            return task.Result ? 1 : 0;
                        }

                        return 0;
                    }
                    catch
                    {
                        return 0;
                    }
                };
                _hostAuxDataDelegate = (dataPtr, length) =>
                {
                    if (dataPtr == IntPtr.Zero || length <= 0) return;
                    var ch = Volatile.Read(ref _hostAuxChannel);
                    if (ch == null) return;
                    byte[] copy = new byte[length];
                    System.Runtime.InteropServices.Marshal.Copy(dataPtr, copy, 0, length);
                    ch.HandleIncomingPacket(copy);
                };

                var callbacks = new OsmiumHostCallbacks
                {
                    OnStatsUpdated =
                        System.Runtime.InteropServices.Marshal.GetFunctionPointerForDelegate(_hostStatsDelegate),
                    OnEnded = System.Runtime.InteropServices.Marshal.GetFunctionPointerForDelegate(_hostEndedDelegate),
                    OnLog = IntPtr.Zero,
                    OnConfirmDriverAction =
                        System.Runtime.InteropServices.Marshal
                            .GetFunctionPointerForDelegate(_hostDriverConfirmDelegate),
                    OnAuxData =
                        System.Runtime.InteropServices.Marshal.GetFunctionPointerForDelegate(_hostAuxDataDelegate)
                };

                if (!EffectiveAllowRemoteControl)
                {
                    auxChannel.Dispose();
                    await _signaling.SendConnectRejectAsync(args.SessionId, args.ClientDeviceId, "REMOTE_DISABLED",
                        "Host disabled remote control");
                    return;
                }

                Volatile.Write(ref _hostAuxChannel, auxChannel);
                var usbDriveHost = new RemoteUsbDriveHost(
                    auxChannel,
                    isAllowed: () => !_hostViewOnlySession && _settings.Settings.HostAllowFileTransfer,
                    log: _log);
                var usbIpHost = new RemoteUsbIpHost(
                    auxChannel,
                    isAllowed: () => !_hostViewOnlySession && _settings.Settings.HostAllowInputControl,
                    log: _log);
                Interlocked.Exchange(ref _hostRemoteUsbDrive, usbDriveHost)?.Dispose();
                Interlocked.Exchange(ref _hostRemoteUsbIp, usbIpHost)?.Dispose();

                if (NativeMethods.Osmium_StartHostSession(transport, in hostCfg, in negotiatedProfile, in callbacks,
                        out IntPtr hostHandle) == 0)
                {
                    Interlocked.Exchange(ref _hostRemoteUsbDrive, null)?.Dispose();
                    Interlocked.Exchange(ref _hostRemoteUsbIp, null)?.Dispose();
                    Interlocked.Exchange(ref _hostAuxChannel, null)?.Dispose();
                    return;
                }

                bool isSameAccount = args.SameAccountVerified ||
                                     (_account.IsLoggedIn &&
                                      !string.IsNullOrWhiteSpace(args.ControllerUserId) &&
                                      string.Equals(args.ControllerUserId, _account.CurrentUserId,
                                          StringComparison.OrdinalIgnoreCase));

                string rawControllerDev = !string.IsNullOrWhiteSpace(args.ControllerDeviceName)
                    ? args.ControllerDeviceName
                    : args.ClientName;
                string controllerDeviceName = isSameAccount
                    ? _account.ResolveAccountDeviceName(args.ClientDeviceId, rawControllerDev)
                    : rawControllerDev;
                string localDeviceName = _account.GetEffectiveLocalDeviceName();

                string controllerDisplay = isSameAccount
                    ? controllerDeviceName
                    : (!string.IsNullOrWhiteSpace(args.ControllerUserName) ? args.ControllerUserName : args.ClientName);
                string localHostDisplay = isSameAccount
                    ? localDeviceName
                    : (!string.IsNullOrWhiteSpace(_account.CurrentUsername)
                        ? _account.CurrentUsername
                        : localDeviceName);

                if (s.HostAllowPrivacyScreen && hostCfg.AllowInputControl != 0)
                {
                    int privacyMode = Math.Clamp(s.HostPrivacyMode, 0, 2);
                    if (privacyMode == 0 && s.HostUsePrivacyWallpaper)
                    {
                        // Backward compat with legacy HostUsePrivacyWallpaper toggle when user explicitly picked a wallpaper
                        string legacyWp = Path.Combine(_settings.DataDirectory, WindowsWallpaperHelper.PrivacyWallpaperFileName);
                        if (File.Exists(legacyWp)) privacyMode = 2;
                    }
                    string? wallpaper = privacyMode == 2
                        ? Path.Combine(_settings.DataDirectory, WindowsWallpaperHelper.PrivacyWallpaperFileName)
                        : null;
                    string logoCandidate = Path.Combine(AppContext.BaseDirectory, "Assets", "osmium_logo.png");
                    string? logoPath = File.Exists(logoCandidate) ? logoCandidate : null;
                    int autoShow = s.HostAutoEnablePrivacyOnConnect ? 1 : 0;
                    try
                    {
                        NativeMethods.Osmium_HostConfigurePrivacyScreen(
                            hostHandle,
                            privacyMode,
                            wallpaper,
                            logoPath,
                            controllerDisplay,
                            autoShow);
                    }
                    catch (EntryPointNotFoundException)
                    {
                        try
                        {
                            NativeMethods.Osmium_HostAllowPrivacyScreen(hostHandle, wallpaper);
                        }
                        catch (EntryPointNotFoundException)
                        {
                            _log.Warn("Privacy screen unavailable in the installed native engine");
                        }
                    }
                }

                var activeInfo = new HostSessionActiveInfo
                {
                    SessionId = args.SessionId,
                    PeerDeviceId = args.ClientDeviceId,
                    PeerName = controllerDisplay,
                    ControllerUserId = args.ControllerUserId,
                    ControllerDeviceName = controllerDeviceName,
                    IsSameAccount = isSameAccount,
                    ControllerDisplayName = controllerDisplay,
                    HostDisplayName = localHostDisplay,
                    ActiveEndpoint = epSb.ToString(),
                    TransportRoute = transportRoute,
                    IsFileTransferOnly = false
                };

                startedHost = true;
                var confirmWatchdogCts = new CancellationTokenSource();
                long sessionGen;
                lock (_hostLock)
                {
                    sessionGen = ++_hostSessionGeneration;
                    _activeHostHandle = hostHandle;
                    _activeHostTransport = transport;
                    _activeHostAudioTransport = audioTransport;
                    _activeHostRelay = hostRelay;
                    if (hostAudioRelay != null && _activeHostAudioRelay == null)
                    {
                        _activeHostAudioRelay = hostAudioRelay;
                    }
                    _activeHostAudioCts = hostAudioCts;
                    _activeHostAudioTask = hostAudioTask;
                    _activeHostWebRtc = hostWebRtc;
                    _activeHostSessionId = args.SessionId;
                    _activeHostPeerId = args.ClientDeviceId;
                    _hostSessionEstablished = false;
                    _pendingHostSessionInfo = activeInfo;
                    _pendingHostRefreshTempCode = !args.SameAccountVerified &&
                                                  _settings.Identity.RefreshPolicy !=
                                                  AccessCodeRefreshPolicy.ManualOnly;
                    _hostConfirmTimeoutCts?.Cancel();
                    _hostConfirmTimeoutCts?.Dispose();
                    _hostConfirmTimeoutCts = confirmWatchdogCts;
                    HostSessionStartedAtUtc = null;
                    ActiveHostSessionInfo = null;
                }

                string liveHostSid = args.SessionId;
                if (hostRelay != null)
                {
                    hostRelay.Disconnected += r =>
                    {
                        bool match;
                        lock (_hostLock) match = _hostSessionGeneration == sessionGen && _activeHostHandle == hostHandle;
                        if (match)
                        {
                            _log.Info($"Host relay closed ({liveHostSid}): {r}; stopping host session immediately");
                            _ = Task.Run(() => StopHostSession(notifyPeer: true, notifyEndedReason: r));
                        }
                    };
                }
                if (hostWebRtc != null)
                {
                    hostWebRtc.Disconnected += r =>
                    {
                        bool match;
                        lock (_hostLock) match = _hostSessionGeneration == sessionGen && _activeHostHandle == hostHandle;
                        if (match)
                        {
                            _log.Info($"Host WebRTC closed ({liveHostSid}): {r}; stopping host session immediately");
                            _ = Task.Run(() => StopHostSession(notifyPeer: true, notifyEndedReason: r));
                        }
                    };
                }

                if (handshakeAbortedByPeer)
                {
                    _log.Info($"Stopping host session {liveHostSid} immediately because peer cancelled during final startup");
                    _ = Task.Run(() => StopHostSession(notifyPeer: false, notifyEndedReason: "Peer cancelled during handshake"));
                    return;
                }

                // Attach audio transport immediately if already ready, or register hostHandle for async hot-attach
                bool attachAudioNow = false;
                lock (hostAudioAttachLock)
                {
                    activeHostHandleForAudio = hostHandle;
                    if (audioTransportReady && !audioTransportAttached && audioTransport != IntPtr.Zero)
                    {
                        audioTransportAttached = true;
                        attachAudioNow = true;
                    }
                }

                if (attachAudioNow)
                {
                    _hostNativeHandleLock.EnterReadLock();
                    try
                    {
                        bool stillActive;
                        lock (_hostLock) stillActive = (_activeHostHandle == hostHandle);
                        if (stillActive)
                        {
                            NativeMethods.Osmium_AttachHostAudioTransport(hostHandle, audioTransport);
                        }
                    }
                    finally
                    {
                        _hostNativeHandleLock.ExitReadLock();
                    }
                }

                string confirmSid = args.SessionId;
                bool isDirectHostSession = _signaling.IsDirectSession(confirmSid);
                await _signaling.SendSessionConfirmAsync(confirmSid);

                _ = Task.Run(async () =>
                {
                    try
                    {
                        await Task.Delay(TimeSpan.FromSeconds(2), confirmWatchdogCts.Token);
                        bool stillPending;
                        lock (_hostLock)
                        {
                            stillPending = _activeHostHandle != IntPtr.Zero &&
                                           !_hostSessionEstablished &&
                                           string.Equals(_activeHostSessionId, confirmSid, StringComparison.Ordinal);
                        }

                        if (stillPending)
                        {
                            await _signaling.SendSessionConfirmAsync(confirmSid);
                        }

                        // On point-to-point DirectPeerSignaling (Tailscale / LAN zero-server mode),
                        // both peers ALREADY completed the encrypted AES-256-GCM mutual auth handshake
                        // before StartHostSession succeeded. If an older peer doesn't send direct
                        // session_confirm (or the control TCP closed after punch), finalize establishment
                        // locally so the cloud mutual-confirm watchdog never kills a live Tailscale session.
                        if (isDirectHostSession && stillPending)
                        {
                            await Task.Delay(TimeSpan.FromMilliseconds(800), confirmWatchdogCts.Token);
                            bool stillPendingDirect;
                            lock (_hostLock)
                            {
                                stillPendingDirect = _activeHostHandle == hostHandle &&
                                                     _hostSessionGeneration == sessionGen &&
                                                     !_hostSessionEstablished &&
                                                     string.Equals(_activeHostSessionId, confirmSid, StringComparison.Ordinal);
                            }
                            if (stillPendingDirect)
                            {
                                long silenceMs = QueryActiveHostPeerSilenceMs(hostHandle, sessionGen);
                                if (silenceMs >= 0 && silenceMs <= 4000)
                                {
                                    _log.Info($"Direct peer session {confirmSid} authenticated & active (silence={silenceMs}ms); confirming locally");
                                    OnSignalingSessionEstablished(new SessionEstablishedEventArgs
                                    {
                                        SessionId = confirmSid,
                                        StartedAtUnixMs = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds(),
                                        ClientDeviceId = args.ClientDeviceId,
                                        HostDeviceId = _settings.Identity.DeviceId
                                    });
                                }
                                else
                                {
                                    _log.Warn($"Direct peer session {confirmSid} silent/dead before confirmation (silence={silenceMs}ms); tearing down");
                                    StopHostSession(notifyPeer: true, notifyEndedReason: "Client disconnected before confirmation");
                                }
                                return;
                            }
                        }

                        // Retry session_confirm periodically (2s + 4s + 6s = 12s total, strictly shorter
                        // than the 18s native relay keepalive timeout so dead startups never get promoted).
                        var retryDelays = new[] { 4, 6 };
                        foreach (int delaySec in retryDelays)
                        {
                            await Task.Delay(TimeSpan.FromSeconds(delaySec), confirmWatchdogCts.Token);
                            bool stillPendingRetry;
                            lock (_hostLock)
                            {
                                stillPendingRetry = _activeHostHandle == hostHandle &&
                                                    _hostSessionGeneration == sessionGen &&
                                                    !_hostSessionEstablished &&
                                                    string.Equals(_activeHostSessionId, confirmSid, StringComparison.Ordinal);
                            }

                            if (!stillPendingRetry) return;
                            await _signaling.SendSessionConfirmAsync(confirmSid);
                        }

                        bool stillPendingAtEnd;
                        lock (_hostLock)
                        {
                            stillPendingAtEnd = _activeHostHandle == hostHandle &&
                                                _hostSessionGeneration == sessionGen &&
                                                !_hostSessionEstablished &&
                                                string.Equals(_activeHostSessionId, confirmSid, StringComparison.Ordinal);
                        }

                        if (stillPendingAtEnd)
                        {
                            long silenceMs = QueryActiveHostPeerSilenceMs(hostHandle, sessionGen);
                            if (silenceMs >= 0 && silenceMs <= 3500)
                            {
                                _log.Warn(
                                    $"Host session {confirmSid} actively streaming after 12s (silence={silenceMs}ms) without signaling session_established; promoting to confirmed locally");
                                OnSignalingSessionEstablished(new SessionEstablishedEventArgs
                                {
                                    SessionId = confirmSid,
                                    StartedAtUnixMs = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds(),
                                    ClientDeviceId = args.ClientDeviceId,
                                    HostDeviceId = _settings.Identity.DeviceId
                                });
                            }
                            else
                            {
                                _log.Warn(
                                    $"Host session {confirmSid} unconfirmed and silent (silence={silenceMs}ms); stopping dead startup session");
                                StopHostSession(notifyPeer: true, notifyEndedReason: "Client connection timed out before confirmation");
                            }
                        }
                    }
                    catch (OperationCanceledException)
                    {
                    }
                    catch
                    {
                    }
                });
            }
            finally
            {
                _signaling.ConnectAuthReceived -= OnAuth;
                _signaling.BridgeReady -= OnBridgeReady;
                _signaling.RelayFallbackReceived -= OnRelayFallback;
                _signaling.WebRtcOfferReceived -= OnWebRtcOffer;
                _signaling.WebRtcIceReceived -= OnWebRtcIce;
                _signaling.SessionEnded -= OnHandshakeSessionEnded;
                if (aesKey != null) CryptographicOperations.ZeroMemory(aesKey);
                CryptographicOperations.ZeroMemory(tempTag);
                CryptographicOperations.ZeroMemory(fixedTag);
                if (!startedHost)
                {
                    if (tookOverSession && !HasActiveHostPipeline)
                    {
                        // If the takeover client failed to complete handshake, wait briefly for an
                        // immediate retry, then restore physical displays cleanly if no session took over.
                        _ = Task.Run(async () =>
                        {
                            try
                            {
                                await Task.Delay(6000);
                                if (!HasActiveHostPipeline)
                                {
                                    NativeMethods.Osmium_DetachIdleVirtualDisplays();
                                }
                            }
                            catch
                            {
                            }
                        });
                    }

                    if (bridgeReadyReached)
                    {
                        _ = _signaling.SendSessionEndAsync(args.SessionId, args.ClientDeviceId,
                            "Host failed to establish session", role: "host", failed: true);
                    }

                    if (preTransportTask != null)
                    {
                        var orphanTask = preTransportTask;
                        preTransportTask = null;
                        _ = orphanTask.ContinueWith(t =>
                        {
                            if (t.IsCompletedSuccessfully && t.Result.Handle != IntPtr.Zero)
                            {
                                NativeMethods.Osmium_DestroyTransport(t.Result.Handle);
                            }
                        }, TaskScheduler.Default);
                    }

                    if (preAudioTransportTask != null)
                    {
                        var orphanAudioTask = preAudioTransportTask;
                        preAudioTransportTask = null;
                        _ = orphanAudioTask.ContinueWith(t =>
                        {
                            if (t.IsCompletedSuccessfully && t.Result.Handle != IntPtr.Zero)
                            {
                                NativeMethods.Osmium_DestroyTransport(t.Result.Handle);
                            }
                        }, TaskScheduler.Default);
                    }

                    try
                    {
                        hostAudioCts?.Cancel();
                    }
                    catch
                    {
                    }

                    if (audioTransport != IntPtr.Zero)
                    {
                        IntPtr audioToDestroy = audioTransport;
                        var audioRelayToDispose = hostAudioRelay;
                        var audioCtsToDispose = hostAudioCts;
                        if (hostAudioTask != null && !hostAudioTask.IsCompleted)
                        {
                            _ = hostAudioTask.ContinueWith(_ =>
                            {
                                audioRelayToDispose?.Dispose();
                                audioCtsToDispose?.Dispose();
                                NativeMethods.Osmium_DestroyTransport(audioToDestroy);
                            }, TaskScheduler.Default);
                        }
                        else
                        {
                            audioRelayToDispose?.Dispose();
                            audioCtsToDispose?.Dispose();
                            NativeMethods.Osmium_DestroyTransport(audioToDestroy);
                        }
                    }
                    else
                    {
                        hostAudioRelay?.Dispose();
                        hostAudioCts?.Dispose();
                    }

                    if (transport != IntPtr.Zero)
                    {
                        Interlocked.Exchange(ref _hostAuxChannel, null)?.Dispose();
                        hostRelay?.Dispose();
                        hostWebRtc?.Dispose();
                        NativeMethods.Osmium_DestroyTransport(transport);
                    }
                }
            }
        }
        catch (Exception ex)
        {
            _log.Error($"HandleIncomingConnectAsync error: {ex}");
        }
    }

    private void OnSignalingSessionEstablished(SessionEstablishedEventArgs args)
    {
        if (string.IsNullOrWhiteSpace(args.SessionId)) return;

        if (_fileHostSessions.ContainsKey(args.SessionId))
        {
            _log.Info($"Dedicated file-transfer host channel mutually confirmed: {args.SessionId}");
            FileTransferHostChanged?.Invoke();
        }

        HostSessionActiveInfo? confirmedHostInfo = null;
        bool shouldRefreshTempCode = false;
        AuxTransferChannel? auxCh = null;
        CancellationTokenSource? confirmCts = null;
        long confirmedGen = 0;

        lock (_hostLock)
        {
            if (_activeHostHandle != IntPtr.Zero &&
                !_hostSessionEstablished &&
                string.Equals(_activeHostSessionId, args.SessionId, StringComparison.Ordinal))
            {
                _hostSessionEstablished = true;
                confirmedGen = _hostSessionGeneration;
                confirmedHostInfo = _pendingHostSessionInfo;
                _pendingHostSessionInfo = null;
                shouldRefreshTempCode = _pendingHostRefreshTempCode;
                _pendingHostRefreshTempCode = false;
                confirmCts = _hostConfirmTimeoutCts;
                _hostConfirmTimeoutCts = null;
                HostSessionStartedAtUtc = DateTimeOffset.UtcNow;
                ActiveHostSessionInfo = confirmedHostInfo;
                auxCh = Volatile.Read(ref _hostAuxChannel);
            }
        }

        if (confirmedHostInfo != null)
        {
            if (confirmCts != null)
            {
                try
                {
                    confirmCts.Cancel();
                }
                catch
                {
                }

                confirmCts.Dispose();
            }

            // Re-verify generation inside _hostLock before starting watchers or firing HostSessionStarted
            // so a racing StopHostSession can NEVER cause HostSessionStarted to fire after HostSessionEnded!
            bool stillCurrentSession;
            lock (_hostLock)
            {
                stillCurrentSession = _activeHostHandle != IntPtr.Zero &&
                                      _hostSessionEstablished &&
                                      _hostSessionGeneration == confirmedGen;
            }
            if (!stillCurrentSession)
            {
                _log.Info($"Skipping HostSessionStarted for {args.SessionId}: session already ended concurrently");
                return;
            }

            if (!confirmedHostInfo.IsFileTransferOnly)
            {
                AcquireHostSessionWakeLock();
            }

            if (auxCh != null)
            {
                if (!confirmedHostInfo.IsFileTransferOnly)
                {
                    StartHostClipboardWatcher(auxCh);
                    StartHostForegroundWatcher(auxCh);
                    SendHostDesktopWallpaper(auxCh);
                }
            }

            if (shouldRefreshTempCode)
            {
                _settings.RefreshTemporaryAccessCode();
            }

            // Final check before broadcasting UI start event
            lock (_hostLock)
            {
                stillCurrentSession = _activeHostHandle != IntPtr.Zero &&
                                      _hostSessionEstablished &&
                                      _hostSessionGeneration == confirmedGen;
            }
            if (!stillCurrentSession)
            {
                ReleaseHostSessionWakeLock();
                StopHostClipboardWatcher();
                StopHostForegroundWatcher();
                return;
            }

            _log.Info($"Host session mutually confirmed by both peers: {args.SessionId}");
            HostSessionStarted?.Invoke(confirmedHostInfo);
            RemoteSessionStateChanged?.Invoke();
        }

        if (_activeFileClientSessions.TryGetValue(args.SessionId, out var ftClientState))
        {
            ftClientState.Established = true;
            _log.Info($"Dedicated file-transfer client session mutually confirmed: {args.SessionId}");
        }

        bool matchesClient = false;
        lock (_clientLock)
        {
            if (string.Equals(_activeClientSessionId, args.SessionId, StringComparison.Ordinal))
            {
                _activeClientSessionEstablished = true;
                matchesClient = true;
            }
        }

        if (matchesClient)
        {
            _log.Info($"Client session mutually confirmed by both peers: {args.SessionId}");
            ClientSessionEstablished?.Invoke(args.SessionId, args.StartedAtUnixMs);
        }
    }

    private long QueryActiveHostPeerSilenceMs(IntPtr expectedHandle, long expectedGen)
    {
        _hostNativeHandleLock.EnterReadLock();
        try
        {
            lock (_hostLock)
            {
                if (_activeHostHandle == IntPtr.Zero ||
                    _activeHostHandle != expectedHandle ||
                    _hostSessionGeneration != expectedGen)
                {
                    return -1;
                }
            }
            return NativeMethods.Osmium_HostGetPeerSilenceMs(expectedHandle);
        }
        catch
        {
            return -1;
        }
        finally
        {
            _hostNativeHandleLock.ExitReadLock();
        }
    }

    private void ProbeHostSilenceOnSignalingOffline(string sessionId, IntPtr expectedHandle, long expectedGen)
    {
        _ = Task.Run(async () =>
        {
            try
            {
                // Clients send Ping every 250ms. Wait 3.5s after PEER_SIGNALING_OFFLINE:
                // - If mobile was killed / frozen by OS, silence >= 2500ms -> tear down immediately (~3.5s)!
                // - If mobile merely had a brief signaling blip while P2P/Tailscale stays alive,
                //   silence < 1500ms -> keep the live stream uninterrupted!
                await Task.Delay(3500);
                long silenceMs = QueryActiveHostPeerSilenceMs(expectedHandle, expectedGen);
                if (silenceMs < 0) return; // already stopped
                if (silenceMs >= 2500)
                {
                    _log.Warn($"Peer signaling offline AND media silent ({silenceMs}ms) for {sessionId}; terminating zombie host session");
                    StopHostSession(notifyPeer: true, notifyEndedReason: "Peer went offline");
                }
                else
                {
                    _log.Info($"Peer signaling dropped ({sessionId}) but media is actively alive (silence={silenceMs}ms); keeping session");
                }
            }
            catch
            {
            }
        });
    }

    private void ProbeFileSessionSilenceOnSignalingOffline(string sessionId)
    {
        _ = Task.Run(async () =>
        {
            try
            {
                await Task.Delay(3500);
                if (!_fileHostSessions.TryGetValue(sessionId, out var sess)) return;
                long silenceMs = -1;
                sess.NativeHandleLock.EnterReadLock();
                try
                {
                    IntPtr h = Volatile.Read(ref sess.Handle);
                    if (h != IntPtr.Zero && Volatile.Read(ref sess.Disposed) == 0)
                    {
                        silenceMs = NativeMethods.Osmium_HostGetPeerSilenceMs(h);
                    }
                }
                finally
                {
                    sess.NativeHandleLock.ExitReadLock();
                }

                if (silenceMs >= 2500)
                {
                    _log.Warn($"File-transfer peer signaling offline AND channel silent ({silenceMs}ms) for {sessionId}; closing channel");
                    StopFileTransferHostSession(sessionId, notifyPeer: false, reason: "Peer went offline");
                }
            }
            catch
            {
            }
        });
    }

    private void OnSignalingSessionEnded(string sessionId, string fromDeviceId, string reason)
    {
        bool peerSignalingOffline = string.Equals(reason, SignalingClient.PeerOfflineReason, StringComparison.Ordinal);

        if (!string.IsNullOrEmpty(sessionId) && _fileHostSessions.ContainsKey(sessionId))
        {
            if (peerSignalingOffline)
            {
                ProbeFileSessionSilenceOnSignalingOffline(sessionId);
            }
            else
            {
                _log.Info($"Peer signaled session_end for dedicated file channel ({sessionId}): {reason}");
                _ = Task.Run(() => StopFileTransferHostSession(sessionId, notifyPeer: false, reason: reason));
            }
        }

        bool matchesHost;
        IntPtr activeHandleSnapshot = IntPtr.Zero;
        long activeGenSnapshot = 0;
        lock (_hostLock)
        {
            matchesHost = _activeHostHandle != IntPtr.Zero &&
                          !string.IsNullOrEmpty(sessionId) &&
                          string.Equals(_activeHostSessionId, sessionId, StringComparison.Ordinal);
            if (matchesHost)
            {
                activeHandleSnapshot = _activeHostHandle;
                activeGenSnapshot = _hostSessionGeneration;
            }
        }

        if (matchesHost && peerSignalingOffline)
        {
            ProbeHostSilenceOnSignalingOffline(sessionId, activeHandleSnapshot, activeGenSnapshot);
            matchesHost = false;
        }

        if (matchesHost)
        {
            _log.Info($"Peer signaled session_end ({sessionId}): {reason}");
            _ = Task.Run(() => StopHostSession(notifyPeer: false, notifyEndedReason: reason));
        }

        if (!string.IsNullOrEmpty(sessionId) && _activeFileClientSessions.TryGetValue(sessionId, out var ftClientEnded))
        {
            if (peerSignalingOffline)
            {
                _log.Info($"Host signaling dropped for file transfer ({sessionId}); keeping active file channel alive");
            }
            else
            {
                ftClientEnded.PeerEnded = true;
                string ftEndReason = string.IsNullOrWhiteSpace(reason) ? "被控端已关闭文件传输通道" : reason;
                _log.Info($"Host signaled session_end for file transfer ({sessionId}): {ftEndReason}");
                FileTransferClientSessionEnded?.Invoke(sessionId, ftEndReason);
            }
        }

        bool matchesClient;
        lock (_clientLock)
        {
            matchesClient = !string.IsNullOrEmpty(_activeClientSessionId) &&
                            !string.IsNullOrEmpty(sessionId) &&
                            string.Equals(_activeClientSessionId, sessionId, StringComparison.Ordinal);
            if (matchesClient && peerSignalingOffline)
            {
                _log.Info($"Host signaling dropped ({sessionId}); keeping active media session alive");
                matchesClient = false;
            }
            if (matchesClient)
            {
                _peerEndedClientSession = true;
            }
        }

        if (matchesClient)
        {
            string endReason = string.IsNullOrWhiteSpace(reason) ? "Host ended the session" : reason;
            _log.Info($"Host signaled session_end ({sessionId}): {endReason}");
            ClientSessionEnded?.Invoke(endReason);
        }
    }

    public void StopHostSession() => StopHostSession(notifyPeer: true, notifyEndedReason: "Host stopped session");

    public void StopHostSession(string reason) => StopHostSession(notifyPeer: true,
        notifyEndedReason: string.IsNullOrWhiteSpace(reason) ? "Host stopped session" : reason);

    private void SendHostDesktopWallpaper(AuxTransferChannel channel)
    {
        _ = Task.Run(async () =>
        {
            try
            {
                byte[]? jpeg = await WindowsWallpaperHelper.TryGetCompressedWallpaperJpegAsync();
                if (jpeg == null || jpeg.Length == 0) return;
                if (!ReferenceEquals(Volatile.Read(ref _hostAuxChannel), channel)) return;
                channel.SendDesktopWallpaper(jpeg);
            }
            catch (Exception ex)
            {
                _log.Warn($"SendHostDesktopWallpaper failed: {ex.Message}");
            }
        });
    }

    private void StartHostClipboardWatcher(AuxTransferChannel channel)
    {
        StopHostClipboardWatcher();
        var cts = new CancellationTokenSource();
        Volatile.Write(ref _hostClipboardWatchCts, cts);
        CancellationToken ct = cts.Token;

        _ = Task.Run(async () =>
        {
            uint lastSeq = WindowsClipboardHelper.GetSequenceNumber();
            while (!ct.IsCancellationRequested)
            {
                try
                {
                    await Task.Delay(200, ct);
                }
                catch (OperationCanceledException)
                {
                    break;
                }

                uint curSeq = WindowsClipboardHelper.GetSequenceNumber();
                if (curSeq == lastSeq) continue;

                long writtenSeq = Volatile.Read(ref _lastHostWrittenClipboardSeq);
                if (writtenSeq >= 0 && curSeq == (uint)writtenSeq)
                {
                    lastSeq = curSeq;
                    continue;
                }

                if (_hostViewOnlySession)
                {
                    lastSeq = curSeq;
                    continue;
                }

                // 1. File drop clipboard sync (Host -> Controller)
                // Disabled by default (AutoSyncClipboardFiles = false) so Ctrl+C / Ctrl+X
                // on local files in Host Explorer never silently blasts multi-GB files
                // across the remote desktop session and crushes video quality.
                if (WindowsClipboardHelper.HasDropFiles())
                {
                    if (!_settings.Settings.AutoSyncClipboardFiles ||
                        !_hostRemoteFileTransferEnabled ||
                        !_settings.Settings.HostAllowFileTransfer)
                    {
                        lastSeq = curSeq;
                        continue;
                    }

                    var dir = (FileTransferDirection)_hostRemoteFileTransferDirection;
                    if (dir != FileTransferDirection.Bidirectional && dir != FileTransferDirection.HostToControllerOnly)
                    {
                        lastSeq = curSeq;
                        continue;
                    }

                    if (WindowsClipboardHelper.IsMoveDropEffect())
                    {
                        lastSeq = curSeq;
                        continue;
                    }

                    try
                    {
                        await Task.Delay(40, ct);
                    }
                    catch (OperationCanceledException)
                    {
                        break;
                    }

                    if (!WindowsClipboardHelper.TryReadDropFiles(out var paths) || paths.Count == 0) continue;
                    lastSeq = curSeq;
                    if (paths.Any(WindowsClipboardHelper.IsInsideStagingDir)) continue;

                    long autoCapBytes = (long)Math.Clamp(_settings.Settings.ClipboardFileAutoSyncMaxMb, 1, 100) * 1024L * 1024L;
                    long maxBytes = _hostRemoteMaxFileTransferMb <= 0
                        ? autoCapBytes
                        : Math.Min(autoCapBytes, (long)Math.Clamp(_hostRemoteMaxFileTransferMb, 1, 65535) * 1024L * 1024L);
                    if (!WindowsClipboardHelper.TryComputeFileSelectionSizeWithinCap(paths, maxBytes, out _))
                    {
                        _log.Info($"Host skipped clipboard file auto-sync: selection exceeds {maxBytes / (1024 * 1024)} MB safety cap");
                        continue;
                    }

                    _ = channel.StartSendFilesAsync(paths, maxBytes);
                    continue;
                }

                // 2. Bidirectional Text & Image clipboard sync (Host -> Controller)
                if (!_hostRemoteSharedClipboardEnabled)
                {
                    lastSeq = curSeq;
                    continue;
                }

                try
                {
                    await Task.Delay(35, ct);
                }
                catch (OperationCanceledException)
                {
                    break;
                }

                long maxClipBytes = (long)Math.Clamp(_hostRemoteMaxClipboardMb, 1, 64) * 1024L * 1024L;
                bool clipHasText = WindowsClipboardHelper.HasUnicodeText();
                bool hasImage = WindowsClipboardHelper.HasImage();
                if (!clipHasText && !hasImage)
                {
                    lastSeq = curSeq;
                    continue;
                }

                string hostText = string.Empty;
                bool hasText = clipHasText && WindowsClipboardHelper.TryReadText(out hostText);
                if (!hasText) hostText = string.Empty;

                if (hasImage && (!hasText || WindowsClipboardHelper.ShouldPreferImageOverText(hostText)))
                {
                    if (WindowsClipboardHelper.TryReadImagePngOrDib((int)Math.Min(maxClipBytes, 64L * 1024 * 1024), out byte[] imgPayload))
                    {
                        lastSeq = curSeq;
                        byte[] hash = SHA256.HashData(imgPayload);
                        if (_lastHostSyncedClipboardHash == null || !hash.AsSpan().SequenceEqual(_lastHostSyncedClipboardHash))
                        {
                            _lastHostSyncedClipboardHash = hash;
                            channel.SendClipboardImage(imgPayload, maxClipBytes);
                        }
                        continue;
                    }
                }

                if (hasText && hostText.Length > 0)
                {
                    lastSeq = curSeq;
                    byte[] utf8 = Encoding.UTF8.GetBytes(hostText);
                    byte[] hash = SHA256.HashData(utf8);
                    if (_lastHostSyncedClipboardHash == null || !hash.AsSpan().SequenceEqual(_lastHostSyncedClipboardHash))
                    {
                        _lastHostSyncedClipboardHash = hash;
                        channel.SendClipboardText(hostText, maxClipBytes);
                    }
                }
            }
        }, ct);
    }

    private void StopHostClipboardWatcher()
    {
        var cts = Interlocked.Exchange(ref _hostClipboardWatchCts, null);
        if (cts != null)
        {
            try
            {
                cts.Cancel();
            }
            catch
            {
            }

            cts.Dispose();
        }
    }

    private void StartHostForegroundWatcher(AuxTransferChannel channel)
    {
        StopHostForegroundWatcher();
        var cts = new CancellationTokenSource();
        var prev = Interlocked.Exchange(ref _hostForegroundWatchCts, cts);
        try { prev?.Cancel(); prev?.Dispose(); } catch { }

        var ct = cts.Token;
        _ = Task.Run(async () =>
        {
            string lastExe = string.Empty;
            string lastCategory = string.Empty;
            bool lastCaret = false;
            long lastSendMs = 0;

            while (!ct.IsCancellationRequested)
            {
                try
                {
                    await Task.Delay(300, ct);
                }
                catch (OperationCanceledException)
                {
                    break;
                }

                try
                {
                    var (exe, title, caret, winClass) = HostForegroundDetector.QueryActiveApp();
                    string cat = HostForegroundDetector.ClassifyCategory(exe, caret, winClass);
                    long now = Environment.TickCount64;
                    bool changed = !string.Equals(exe, lastExe, StringComparison.OrdinalIgnoreCase) ||
                                   !string.Equals(cat, lastCategory, StringComparison.Ordinal) ||
                                   caret != lastCaret;
                    if (changed || now - lastSendMs >= 3000)
                    {
                        lastExe = exe;
                        lastCategory = cat;
                        lastCaret = caret;
                        lastSendMs = now;
                        string json = JsonSerializer.Serialize(new
                        {
                            exe,
                            title,
                            cat,
                            caret
                        });
                        channel.SendHostContextJson(json);
                    }
                }
                catch
                {
                }
            }
        }, ct);
    }

    private void StopHostForegroundWatcher()
    {
        var cts = Interlocked.Exchange(ref _hostForegroundWatchCts, null);
        if (cts != null)
        {
            try { cts.Cancel(); } catch { }
            cts.Dispose();
        }
    }

    private static class HostForegroundDetector
    {
        private const uint ProcessQueryLimitedInformation = 0x1000;

        [StructLayout(LayoutKind.Sequential)]
        private struct RectNative
        {
            public int Left, Top, Right, Bottom;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct GuiThreadInfo
        {
            public uint cbSize;
            public uint flags;
            public IntPtr hwndActive;
            public IntPtr hwndFocus;
            public IntPtr hwndCapture;
            public IntPtr hwndMenuOwner;
            public IntPtr hwndMoveSize;
            public IntPtr hwndCaret;
            public RectNative rcCaret;
        }

        private delegate bool EnumWindowsProc(IntPtr hwnd, IntPtr lParam);

        [DllImport("user32.dll")]
        private static extern IntPtr GetForegroundWindow();

        [DllImport("user32.dll")]
        private static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint processId);

        [DllImport("user32.dll", CharSet = CharSet.Unicode)]
        private static extern int GetWindowTextW(IntPtr hWnd, StringBuilder lpString, int nMaxCount);

        [DllImport("user32.dll")]
        private static extern bool EnumChildWindows(IntPtr hWndParent, EnumWindowsProc lpEnumFunc, IntPtr lParam);

        [DllImport("user32.dll")]
        private static extern bool GetGUIThreadInfo(uint idThread, ref GuiThreadInfo lpgui);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern IntPtr OpenProcess(uint dwDesiredAccess, bool bInheritHandle, uint dwProcessId);

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern bool QueryFullProcessImageNameW(IntPtr hProcess, uint dwFlags, StringBuilder lpExeName, ref uint lpdwSize);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool CloseHandle(IntPtr hObject);

        private static readonly HashSet<string> CodingApps = new(StringComparer.OrdinalIgnoreCase)
        {
            "code.exe", "code - insiders.exe", "devenv.exe", "rider64.exe", "idea64.exe",
            "pycharm64.exe", "clion64.exe", "goland64.exe", "webstorm64.exe", "phpstorm64.exe",
            "cursor.exe", "windsurf.exe", "antigravity.exe", "windowsterminal.exe", "wt.exe",
            "powershell.exe", "pwsh.exe", "cmd.exe", "wezterm-gui.exe", "alacritty.exe",
            "notepad++.exe", "sublime_text.exe", "mintty.exe", "tabby.exe", "zed.exe"
        };

        private static readonly HashSet<string> BrowserApps = new(StringComparer.OrdinalIgnoreCase)
        {
            "chrome.exe", "msedge.exe", "firefox.exe", "brave.exe", "opera.exe",
            "vivaldi.exe", "arc.exe", "360chrome.exe", "360chromex.exe", "qqbrowser.exe",
            "sogouexplorer.exe", "centbrowser.exe", "zen.exe"
        };

        private static readonly HashSet<string> MediaApps = new(StringComparer.OrdinalIgnoreCase)
        {
            "potplayermini64.exe", "potplayermini.exe", "vlc.exe", "mpv.exe", "mpc-hc64.exe",
            "cloudmusic.exe", "qqmusic.exe", "spotify.exe", "foobar2000.exe", "bilibili.exe",
            "microsoft.media.player.exe", "wmplayer.exe", "obs64.exe", "kugou.exe", "applemusic.exe"
        };

        private static readonly HashSet<string> GamingApps = new(StringComparer.OrdinalIgnoreCase)
        {
            "yuanshen.exe", "genshinimpact.exe", "starrail.exe", "zenlesszonezero.exe",
            "bh3.exe", "honkai3rd.exe", "endfield.exe", "wuthering waves.exe",
            "client-win64-shipping.exe", "b1-win64-shipping.exe", "valorant-win64-shipping.exe",
            "cs2.exe", "csgo.exe", "dota2.exe", "league of legends.exe", "overwatch.exe",
            "r5apex.exe", "tslgame.exe", "naraka.exe", "eldenring.exe", "cyberpunk2077.exe",
            "gta5.exe", "rdr2.exe", "palworld-win64-shipping.exe", "monsterhunterworld.exe",
            "monsterhunterwilds.exe", "helldivers2.exe", "minecraft.windows.exe", "javaw.exe",
            "deltaforceclient-win64-shipping.exe", "crossfire.exe", "dnf.exe",
            "hearthstone.exe", "balatro.exe", "slaythespire.exe", "civilizationvi.exe",
            "factorio.exe", "rimworldwin64.exe", "stardew valley.exe", "worldofwarcraft.exe",
            "wow.exe", "diablo iv.exe", "pathofexile.exe", "pathofexile2.exe",
            "bg3.exe", "bg3_dx11.exe", "witcher3.exe", "sekiro.exe", "armoredcore6.exe",
            "hollow_knight.exe", "hades.exe", "hades2.exe", "terraria.exe",
            "mumuplayer.exe", "hd-player.exe", "dnplayer.exe"
        };

        private static readonly HashSet<string> GameEngineEditors = new(StringComparer.OrdinalIgnoreCase)
        {
            "unity.exe", "unrealeditor.exe", "ue4editor.exe", "ue5editor.exe", "godot.exe"
        };

        [DllImport("user32.dll", CharSet = CharSet.Unicode)]
        private static extern int GetClassNameW(IntPtr hWnd, StringBuilder lpClassName, int nMaxCount);

        private static readonly HashSet<string> TypingApps = new(StringComparer.OrdinalIgnoreCase)
        {
            "winword.exe", "wps.exe", "et.exe", "wpp.exe", "excel.exe", "powerpnt.exe",
            "notepad.exe", "wordpad.exe", "obsidian.exe", "notion.exe", "typora.exe",
            "wechat.exe", "weixin.exe", "qq.exe", "tim.exe", "feishu.exe", "lark.exe",
            "dingtalk.exe", "slack.exe", "discord.exe", "telegram.exe", "ms-teams.exe", "teams.exe"
        };

        public static (string Exe, string Title, bool CaretActive, string WindowClass) QueryActiveApp()
        {
            IntPtr hwnd = GetForegroundWindow();
            if (hwnd == IntPtr.Zero) return (string.Empty, string.Empty, false, string.Empty);

            uint tid = GetWindowThreadProcessId(hwnd, out uint pid);
            string exe = ResolveProcessExeName(pid);

            var classSb = new StringBuilder(64);
            int classLen = GetClassNameW(hwnd, classSb, classSb.Capacity);
            string winClass = classLen > 0 ? classSb.ToString(0, Math.Min(classLen, 64)).Trim() : string.Empty;

            // Resolve hosted UWP / WinUI apps behind ApplicationFrameHost.exe
            if (string.Equals(exe, "ApplicationFrameHost.exe", StringComparison.OrdinalIgnoreCase))
            {
                uint childPid = 0;
                EnumChildWindows(hwnd, (childHwnd, _) =>
                {
                    GetWindowThreadProcessId(childHwnd, out uint cpid);
                    if (cpid != 0 && cpid != pid)
                    {
                        childPid = cpid;
                        return false;
                    }
                    return true;
                }, IntPtr.Zero);
                if (childPid != 0)
                {
                    string childExe = ResolveProcessExeName(childPid);
                    if (!string.IsNullOrEmpty(childExe)) exe = childExe;
                }
            }

            var titleSb = new StringBuilder(128);
            int len = GetWindowTextW(hwnd, titleSb, titleSb.Capacity);
            string title = len > 0 ? titleSb.ToString(0, Math.Min(len, 96)).Trim() : string.Empty;

            bool caretActive = false;
            if (tid != 0)
            {
                var gui = new GuiThreadInfo { cbSize = (uint)Marshal.SizeOf<GuiThreadInfo>() };
                if (GetGUIThreadInfo(tid, ref gui))
                {
                    caretActive = gui.hwndCaret != IntPtr.Zero ||
                                  (gui.rcCaret.Right > gui.rcCaret.Left || gui.rcCaret.Bottom > gui.rcCaret.Top);
                }
            }

            return (exe, title, caretActive, winClass);
        }

        public static string ClassifyCategory(string exe, bool caretActive, string windowClass = "")
        {
            if (string.IsNullOrWhiteSpace(exe)) return caretActive ? "typing" : "general";
            if (GamingApps.Contains(exe) ||
                exe.EndsWith("-win64-shipping.exe", StringComparison.OrdinalIgnoreCase))
            {
                return "gaming";
            }
            if (!GameEngineEditors.Contains(exe) &&
                (string.Equals(windowClass, "UnityWndClass", StringComparison.OrdinalIgnoreCase) ||
                 string.Equals(windowClass, "UnrealWindow", StringComparison.OrdinalIgnoreCase)))
            {
                return "gaming";
            }
            if (CodingApps.Contains(exe)) return "coding";
            if (MediaApps.Contains(exe)) return "media";
            if (TypingApps.Contains(exe)) return "typing";
            if (BrowserApps.Contains(exe)) return caretActive ? "typing" : "browser";
            return caretActive ? "typing" : "general";
        }

        private static string ResolveProcessExeName(uint pid)
        {
            if (pid == 0) return string.Empty;
            IntPtr hProc = OpenProcess(ProcessQueryLimitedInformation, false, pid);
            if (hProc == IntPtr.Zero) return string.Empty;
            try
            {
                var sb = new StringBuilder(260);
                uint size = (uint)sb.Capacity;
                if (QueryFullProcessImageNameW(hProc, 0, sb, ref size) && size > 0)
                {
                    return Path.GetFileName(sb.ToString(0, (int)size));
                }
            }
            catch
            {
            }
            finally
            {
                CloseHandle(hProc);
            }
            return string.Empty;
        }
    }

    private void StopHostSession(bool notifyPeer, string notifyEndedReason, bool isTakeover = false)
    {
        IntPtr handle;
        IntPtr transport;
        IntPtr audioTransport;
        CloudRelayTransport? hostRelay;
        CloudRelayTransport? hostAudioRelay;
        CancellationTokenSource? hostAudioCts;
        Task? hostAudioTask;
        WebRtcPeerTransport? hostWebRtc;
        CancellationTokenSource? confirmCts;
        string? sid;
        string? peerId;
        bool hadSession;
        bool wasEstablished;
        bool wasFileTransferOnly;
        lock (_hostLock)
        {
            handle = _activeHostHandle;
            transport = _activeHostTransport;
            audioTransport = _activeHostAudioTransport;
            hostRelay = _activeHostRelay;
            hostAudioRelay = _activeHostAudioRelay;
            hostAudioCts = _activeHostAudioCts;
            hostAudioTask = _activeHostAudioTask;
            hostWebRtc = _activeHostWebRtc;
            confirmCts = _hostConfirmTimeoutCts;
            sid = _activeHostSessionId;
            peerId = _activeHostPeerId;
            wasEstablished = _hostSessionEstablished;
            wasFileTransferOnly = ActiveHostSessionInfo?.IsFileTransferOnly
                                  ?? _pendingHostSessionInfo?.IsFileTransferOnly
                                  ?? false;
            hadSession = handle != IntPtr.Zero || transport != IntPtr.Zero || audioTransport != IntPtr.Zero ||
                         hostRelay != null || hostAudioRelay != null || hostWebRtc != null;
            _activeHostHandle = IntPtr.Zero;
            _activeHostTransport = IntPtr.Zero;
            _activeHostAudioTransport = IntPtr.Zero;
            _activeHostRelay = null;
            _activeHostAudioRelay = null;
            _activeHostAudioCts = null;
            _activeHostAudioTask = null;
            _activeHostWebRtc = null;
            _hostConfirmTimeoutCts = null;
            _activeHostSessionId = null;
            _activeHostPeerId = null;
            _hostSessionEstablished = false;
            _hostSessionGeneration++;
            _pendingHostSessionInfo = null;
            _pendingHostRefreshTempCode = false;
            HostSessionStartedAtUtc = null;
            ActiveHostSessionInfo = null;
        }

        if (confirmCts != null)
        {
            try
            {
                confirmCts.Cancel();
            }
            catch
            {
            }

            confirmCts.Dispose();
        }

        if (hostAudioCts != null)
        {
            try
            {
                hostAudioCts.Cancel();
            }
            catch
            {
            }
        }

        if (!hadSession)
        {
            hostAudioCts?.Dispose();
            return;
        }

        StopHostClipboardWatcher();
        StopHostForegroundWatcher();
        Interlocked.Exchange(ref _hostRemoteUsbDrive, null)?.Dispose();
        Interlocked.Exchange(ref _hostRemoteUsbIp, null)?.Dispose();
        Interlocked.Exchange(ref _hostAuxChannel, null)?.Dispose();

        if (handle != IntPtr.Zero)
        {
            // Barrier: drain any in-flight native calls (Osmium_AttachHostAudioTransport / Osmium_HostSendAuxData)
            // that observed _activeHostHandle before it was cleared above, preventing use-after-free.
            _hostNativeHandleLock.EnterWriteLock();
            _hostNativeHandleLock.ExitWriteLock();

            try
            {
                if (isTakeover)
                {
                    NativeMethods.Osmium_StopHostSessionEx(handle, 1);
                }
                else
                {
                    NativeMethods.Osmium_StopHostSession(handle);
                }
            }
            catch (Exception ex)
            {
                _log.Error($"Osmium_StopHostSession failed: {ex}");
            }
        }

        hostRelay?.Dispose();
        hostWebRtc?.Dispose();

        if (audioTransport != IntPtr.Zero)
        {
            if (hostAudioTask != null && !hostAudioTask.IsCompleted)
            {
                _ = hostAudioTask.ContinueWith(_ =>
                {
                    hostAudioRelay?.Dispose();
                    hostAudioCts?.Dispose();
                    NativeMethods.Osmium_DestroyTransport(audioTransport);
                }, TaskScheduler.Default);
            }
            else
            {
                hostAudioRelay?.Dispose();
                hostAudioCts?.Dispose();
                NativeMethods.Osmium_DestroyTransport(audioTransport);
            }
        }
        else
        {
            hostAudioRelay?.Dispose();
            hostAudioCts?.Dispose();
        }

        if (transport != IntPtr.Zero)
        {
            NativeMethods.Osmium_DestroyTransport(transport);
        }

        if (notifyPeer && !string.IsNullOrEmpty(sid) && !string.IsNullOrEmpty(peerId))
        {
            _ = _signaling.SendSessionEndAsync(sid, peerId, notifyEndedReason, role: "host", failed: !wasEstablished);
        }

        ReleaseHostSessionWakeLock();

        if (wasEstablished)
        {
            HostSessionEnded?.Invoke(notifyEndedReason);
            RemoteSessionStateChanged?.Invoke();

            // Lock Windows workstation cleanly AFTER privacy screen & virtual display teardown
            // (returns to Windows password/PIN login screen without sleeping or hibernating).
            bool localUserExited = string.Equals(notifyEndedReason, "Host user exited remote control",
                StringComparison.Ordinal);
            if (!wasFileTransferOnly && !isTakeover && !localUserExited &&
                _settings.Settings.HostLockWorkstationOnDisconnect)
            {
                try
                {
                    _log.Info("Locking host workstation on remote session disconnect (without sleep/hibernate)");
                    LockWorkStation();
                }
                catch (Exception ex)
                {
                    _log.Warn($"Host auto-lock on disconnect failed: {ex.Message}");
                }
            }
        }
    }

    public void StopClientSession() => NativeMethods.Osmium_StopClientSession();
    public void ToggleClientOverlay() => NativeMethods.Osmium_ToggleClientOverlay();

    public void Dispose()
    {
        _signaling.IncomingConnect -= OnIncomingConnect;
        _signaling.SessionEnded -= OnSignalingSessionEnded;
        _signaling.SessionEstablishedReceived -= OnSignalingSessionEstablished;
        _signaling.ConnectCooldownUpdated -= OnSignalingConnectCooldownUpdated;
        StopHostSession();
        StopAllFileTransferHostSessions();
    }
}