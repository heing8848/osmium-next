using System.Buffers;
using System.Buffers.Binary;
using System.Collections.Concurrent;
using System.Net;
using System.Net.Http;
using System.Net.Sockets;
using System.Net.WebSockets;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json;
using System.Threading.Channels;
using Osmium.Core.Interop;
using Osmium.Core.Services;

namespace Osmium.Core.Network;

public sealed record RelayConnectionInfo(string Endpoint, string Location, string NodeLabel, string Isp);

public sealed class CloudRelayTransport : IDisposable
{
    public const int RecoveryTimeoutSeconds = 30;

    private const int MaxPacketBytes = 32768;
    private const int MaxBatchPayloadBytes = 65536;
    private const int MaxQueuedVideoBytes = 512 * 1024;
    private const int MaxQueuedAudioPackets = 8;
    private const int MaxQueuedAuxPackets = 512;
    private const int MaxIncomingFrameBytes = 131072;
    private const int SocketBufferBytes = 2 * 1024 * 1024;
    private const int SilenceTimeoutMs = 10000;
    private const int SendWriteTimeoutMs = 8000;

    private static readonly ConcurrentDictionary<string, (IPAddress[] Addrs, long ExpiresTickMs)> RelayDnsCache =
        new(StringComparer.OrdinalIgnoreCase);

    private readonly IntPtr _nativeTransport;
    private readonly LoggingService _log;
    private readonly string _relayLabel;
    private ClientWebSocket _ws;
    private readonly CancellationTokenSource _cts = new();
    private TaskCompletionSource<bool> _peerReadyTcs = new(TaskCreationOptions.RunContinuationsAsynchronously);
    private string? _authenticatedRouteId;

    private readonly ConcurrentQueue<(byte[] Buf, int Len)> _ctrlQueue = new();
    private readonly ConcurrentQueue<(byte[] Buf, int Len)> _auxQueue = new();
    private int _queuedAuxCount;
    private readonly object _audioQueueLock = new();
    private readonly Queue<(byte[] Buf, int Len)> _audioQueue = new();
    private int _queuedAudioCount;
    private readonly object _videoQueueLock = new();
    private readonly Queue<(byte[] Buf, int Len, int GroupId, long QueuedAt)> _videoQueue = new();
    private RelaySendWindow _sendWindow = new();
    private bool _flowControl;
    private bool _isHost;
    private long _lastAckBytes;
    private long _lastAckMs;
    private long _pendingAckBytes;
    private long _receivedAtRouteStart;
    private readonly Timer _ackFlushTimer;
    private int _ackTimerScheduled;
    private readonly SemaphoreSlim _sendSignal = new(0, 1);
    private int _signalPending;
    private int _queuedVideoBytes;
    private long _lastVideoEnqueuedMs;
    private int _droppedVideoGroupId;
    private int _disposed;
    private int _everConnected;
    private int _disconnectedRaised;

    public event Action<string>? Disconnected;

    private void NotifyTransportDisconnected(string reason)
    {
        if (Volatile.Read(ref _disposed) != 0) return;
        if (Volatile.Read(ref _everConnected) == 0) return;
        if (Interlocked.Exchange(ref _disconnectedRaised, 1) != 0) return;
        _log.Warn($"CloudRelayTransport disconnected ({_relayLabel}): {reason}");
        try
        {
            if (_nativeTransport != IntPtr.Zero)
            {
                NativeMethods.Osmium_CloseTransport(_nativeTransport);
            }
        }
        catch
        {
        }
        Disconnected?.Invoke(reason);
    }

    private long _diagTxBytes;
    private long _diagDropPFrames;
    private long _diagEvictKeyframes;
    private long _diagRxBatches;
    private long _diagRxBytes;
    private long _diagRxOverflows;
    private long _diagPushFails;
    private long _diagMaxSendMs;
    private long _diagLastLogMs;
    private long _lastRelayReceiveMs;

    private OsmiumRelaySendDelegate? _sendDelegate;
    private Task? _sendTask;
    private Task? _recvTask;
    private Task? _routeTask;

    private RelayConnectionInfo? _connectionInfo;

    public RelayConnectionInfo? ConnectionInfo => Volatile.Read(ref _disposed) == 0
        ? Volatile.Read(ref _connectionInfo)
        : null;

    public string EndpointLabel => ConnectionInfo is { Location.Length: > 0 } info
        ? $"{info.Location} ({_relayLabel})"
        : _relayLabel;

    private static ClientWebSocket CreateWebSocket()
    {
        var ws = new ClientWebSocket();
        ws.Options.KeepAliveInterval = TimeSpan.FromSeconds(15);
        ws.Options.HttpVersion = HttpVersion.Version11;
        ws.Options.HttpVersionPolicy = HttpVersionPolicy.RequestVersionExact;
        ws.Options.DangerousDeflateOptions = null;
        ws.Options.CollectHttpResponseDetails = true;
        return ws;
    }

    public CloudRelayTransport(IntPtr nativeTransport, string endpointLabel, LoggingService log)
    {
        _nativeTransport = nativeTransport;
        _relayLabel = string.IsNullOrWhiteSpace(endpointLabel) ? "Cloud Relay (WSS)" : endpointLabel;
        _log = log;
        _ws = CreateWebSocket();
        _ackFlushTimer = new Timer(_ => FlushDeferredAck(), null, Timeout.Infinite, Timeout.Infinite);
    }

    public static Uri BuildRelayUri(string signalingServerUrl, string relayPath, string sessionId, string role,
        string relayToken, string? routeId = null)
    {
        string rawPath = string.IsNullOrWhiteSpace(relayPath) ? "/relay" : relayPath.Trim();
        string admission = routeId == null
            ? $"token={Uri.EscapeDataString(relayToken)}"
            : $"routeId={Uri.EscapeDataString(routeId)}";
        string query =
            $"sessionId={Uri.EscapeDataString(sessionId)}&role={Uri.EscapeDataString(role)}&{admission}&flow=1";

        if (Uri.TryCreate(rawPath, UriKind.Absolute, out var absUri) &&
            (string.Equals(absUri.Scheme, "ws", StringComparison.OrdinalIgnoreCase) ||
             string.Equals(absUri.Scheme, "wss", StringComparison.OrdinalIgnoreCase) ||
             string.Equals(absUri.Scheme, "http", StringComparison.OrdinalIgnoreCase) ||
             string.Equals(absUri.Scheme, "https", StringComparison.OrdinalIgnoreCase)))
        {
            string wsScheme = string.Equals(absUri.Scheme, "http", StringComparison.OrdinalIgnoreCase) ||
                              string.Equals(absUri.Scheme, "ws", StringComparison.OrdinalIgnoreCase)
                ? "ws"
                : "wss";
            var absBuilder = new UriBuilder(absUri)
            {
                Scheme = wsScheme,
                Path = string.IsNullOrWhiteSpace(absUri.AbsolutePath) || absUri.AbsolutePath == "/"
                    ? "/relay"
                    : absUri.AbsolutePath,
                Query = query
            };
            if (absUri.IsDefaultPort) absBuilder.Port = -1;
            return absBuilder.Uri;
        }

        string normalized = SignalingClient.NormalizeServerUrl(signalingServerUrl);
        var baseUri = new Uri(normalized);
        string path = rawPath.StartsWith('/') ? rawPath : "/" + rawPath;

        var ub = new UriBuilder(baseUri)
        {
            Path = path,
            Query = query
        };
        return ub.Uri;
    }

    public async Task<bool> ConnectAndBindAsync(
        Uri relayUri,
        byte[] sessionToken16,
        int localRole,
        int peerReadyTimeoutMs,
        CancellationToken ct,
        SignalingClient? signaling = null,
        RelayFallbackEventArgs? allocation = null)
    {
        if (signaling == null || allocation == null || string.IsNullOrEmpty(allocation.RouteId))
        {
            return await ConnectPathAsync(relayUri, sessionToken16, localRole, peerReadyTimeoutMs, ct, _cts.Token);
        }

        var ready = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
        _routeTask = FollowAllocationsAsync(signaling, allocation, sessionToken16, localRole, peerReadyTimeoutMs,
            ready, ct);
        return await ready.Task;
    }

    private async Task FollowAllocationsAsync(SignalingClient signaling, RelayFallbackEventArgs first,
        byte[] sessionToken, int localRole, int timeoutMs, TaskCompletionSource<bool> ready, CancellationToken startup)
    {
        var updates = Channel.CreateBounded<RelayFallbackEventArgs>(new BoundedChannelOptions(8)
        {
            FullMode = BoundedChannelFullMode.DropOldest,
            SingleReader = true
        });

        void OnRoute(RelayFallbackEventArgs update)
        {
            if (update.SessionId.Equals(first.SessionId, StringComparison.OrdinalIgnoreCase) &&
                string.Equals(update.Channel, first.Channel, StringComparison.OrdinalIgnoreCase))
            {
                updates.Writer.TryWrite(update);
            }
        }

        signaling.RelayFallbackReceived += OnRoute;
        using var sessionLifetime = CancellationTokenSource.CreateLinkedTokenSource(_cts.Token);

        void OnSessionEnded(string sessionId, string _, string reason)
        {
            if (!sessionId.Equals(first.SessionId, StringComparison.OrdinalIgnoreCase)) return;
            // Transient signaling-only peerOffline does NOT mean the separate community relay
            // WebSocket is dead; keep streaming and let media/relay health decide.
            if (string.Equals(reason, SignalingClient.PeerOfflineReason, StringComparison.Ordinal)) return;
            try { sessionLifetime.Cancel(); } catch (ObjectDisposedException) { }
        }

        signaling.SessionEnded += OnSessionEnded;
        try
        {
            using var initialCancellation = startup.Register(() => ready.TrySetResult(false));
            var seen = new HashSet<string>();
            var route = signaling.LatestRelayRoute(first);
            bool wasConnected = false;
            while (!sessionLifetime.IsCancellationRequested && !route.Unavailable && seen.Add(route.RouteId))
            {
                using var lifetime = CancellationTokenSource.CreateLinkedTokenSource(sessionLifetime.Token);
                string path = route.Channel == "audio" ? route.AudioRelayPath : route.RelayPath;
                string ticket = route.Channel == "audio" ? route.AudioRelayToken : route.RelayToken;
                var next = NextRouteAsync(updates.Reader, seen, lifetime.Token);
                if (Uri.TryCreate(path, UriKind.Absolute, out var endpoint) &&
                    string.Equals(endpoint.Scheme, "wss", StringComparison.OrdinalIgnoreCase) &&
                    !string.IsNullOrEmpty(ticket))
                {
                    var uri = BuildRelayUri(string.Empty, path, route.SessionId, localRole == 2 ? "host" : "client",
                        ticket, route.RouteId);
                    var opening = ConnectPathAsync(uri, sessionToken, localRole, timeoutMs, lifetime.Token,
                        lifetime.Token, signaling, route, ticket);
                    if (await Task.WhenAny(opening, next) == opening && await opening)
                    {
                        wasConnected = true;
                        Volatile.Write(ref _everConnected, 1);
                        ready.TrySetResult(true);
                        await ReportRouteAsync(signaling, route, "ready");
                        Task watchdog = WaitForRelaySilenceAsync(lifetime.Token);
                        await Task.WhenAny(_recvTask!, _sendTask!, next, watchdog);
                    }

                    lifetime.Cancel();
                    try { _ws.Abort(); } catch { }
                    try { await opening; } catch { }
                    Volatile.Write(ref _connectionInfo, null);
                    if (_recvTask != null && _sendTask != null)
                    {
                        try { await Task.WhenAll(_recvTask, _sendTask); } catch { }
                    }
                }

                lifetime.Cancel();
                RelayFallbackEventArgs? queued = await next;
                if (wasConnected && (queued == null || queued.Unavailable) && !sessionLifetime.IsCancellationRequested)
                {
                    queued = await RecoverRelayAsync(signaling, route, updates.Reader, seen, sessionLifetime.Token);
                }
                else if (queued == null && !sessionLifetime.IsCancellationRequested)
                {
                    await ReportRouteAsync(signaling, route, "failed");
                    using var wait = CancellationTokenSource.CreateLinkedTokenSource(sessionLifetime.Token);
                    try
                    {
                        queued = await signaling.WaitForRelayAllocationAsync(
                            NextRouteAsync(updates.Reader, seen, wait.Token), route.SessionId, route.Channel,
                            wait.Token);
                    }
                    catch (TimeoutException)
                    {
                    }
                    finally
                    {
                        wait.Cancel();
                    }
                }

                if (queued == null) break;

                try { _ws.Dispose(); } catch { }
                _ws = CreateWebSocket();
                _recvTask = _sendTask = null;
                _authenticatedRouteId = null;
                _peerReadyTcs = new(TaskCreationOptions.RunContinuationsAsynchronously);
                Volatile.Write(ref _flowControl, false);
                _sendWindow = new();
                _lastAckMs = _lastAckBytes = 0;
                _receivedAtRouteStart = Interlocked.Read(ref _diagRxBytes);
                Interlocked.Exchange(ref _pendingAckBytes, 0);
                DrainAndReturnPooledQueues();
                route = queued;
            }
        }
        catch (OperationCanceledException)
        {
        }
        finally
        {
            Volatile.Write(ref _connectionInfo, null);
            signaling.SessionEnded -= OnSessionEnded;
            signaling.RelayFallbackReceived -= OnRoute;
            ready.TrySetResult(false);
            if (Volatile.Read(ref _disposed) == 0 && Volatile.Read(ref _everConnected) != 0)
            {
                NotifyTransportDisconnected("Relay route ended");
            }
        }
    }

    private async Task WaitForRelaySilenceAsync(CancellationToken ct)
    {
        while (Environment.TickCount64 - Interlocked.Read(ref _lastRelayReceiveMs) < SilenceTimeoutMs)
        {
            await Task.Delay(500, ct);
        }

        _log.Warn($"Cloud relay is no longer receiving data ({_relayLabel}); requesting a replacement.");
    }

    private static async Task<RelayFallbackEventArgs?> RecoverRelayAsync(SignalingClient signaling,
        RelayFallbackEventArgs failed, ChannelReader<RelayFallbackEventArgs> updates, HashSet<string> seen,
        CancellationToken ct)
    {
        using var recovery = CancellationTokenSource.CreateLinkedTokenSource(ct);
        recovery.CancelAfter(TimeSpan.FromSeconds(RecoveryTimeoutSeconds));
        var next = NextRouteAsync(updates, seen, recovery.Token, ignoreUnavailable: true);
        while (!next.IsCompleted && !recovery.IsCancellationRequested)
        {
            if (signaling.State == SignalingConnectionState.Connected)
            {
                await signaling.SendRelayRouteStatusAsync(failed, "failed", recovery.Token);
                if (!next.IsCompleted)
                {
                    await signaling.SendRelayFallbackAsync(failed.SessionId, failed.Channel, recovery.Token);
                }
            }

            await Task.WhenAny(next, Task.Delay(2500, recovery.Token));
        }

        return await next;
    }

    private static async Task<RelayFallbackEventArgs?> NextRouteAsync(ChannelReader<RelayFallbackEventArgs> updates,
        HashSet<string> seen, CancellationToken ct, bool ignoreUnavailable = false)
    {
        try
        {
            while (await updates.WaitToReadAsync(ct))
            {
                if (updates.TryRead(out var route) &&
                    (route.Unavailable
                        ? !ignoreUnavailable
                        : (!string.IsNullOrEmpty(route.RouteId) && !seen.Contains(route.RouteId))))
                {
                    return route;
                }
            }
        }
        catch (OperationCanceledException) when (ct.IsCancellationRequested)
        {
        }

        return null;
    }

    private static async Task ReportRouteAsync(SignalingClient signaling, RelayFallbackEventArgs route, string status)
    {
        try
        {
            await signaling.SendRelayRouteStatusAsync(route, status).WaitAsync(TimeSpan.FromSeconds(2));
        }
        catch
        {
        }
    }

    private async Task<bool> ConnectPathAsync(
        Uri relayUri,
        byte[] sessionToken16,
        int localRole,
        int peerReadyTimeoutMs,
        CancellationToken ct,
        CancellationToken connectionLifetime,
        SignalingClient? signaling = null,
        RelayFallbackEventArgs? allocation = null,
        string? ticket = null)
    {
        try
        {
            using var linked = CancellationTokenSource.CreateLinkedTokenSource(ct, _cts.Token);

            bool hasSystemProxy = false;
            try
            {
                var httpsProbe = new UriBuilder(relayUri) { Scheme = relayUri.Scheme == "ws" ? "http" : "https" }.Uri;
                hasSystemProxy = !HttpClient.DefaultProxy.IsBypassed(httpsProbe) &&
                                 HttpClient.DefaultProxy.GetProxy(httpsProbe) is { } proxyUri &&
                                 proxyUri != httpsProbe;
            }
            catch
            {
            }

            bool primaryUseProxy = !LocalProxyPolicy.Bypass && hasSystemProxy;
            var attemptPlan = new List<(bool UseProxy, bool RotateEdge, string Label)>
            {
                (primaryUseProxy, false, primaryUseProxy ? "proxy" : "direct")
            };
            if (!primaryUseProxy)
            {
                attemptPlan.Add((false, true, "direct-alt-edge"));
            }
            if (hasSystemProxy)
            {
                attemptPlan.Add((!primaryUseProxy, false, primaryUseProxy ? "direct-fallback" : "proxy-fallback"));
            }

            string? failedDirectIp = null;
            string connectedVia = string.Empty;
            Exception? lastEx = null;
            bool wsConnected = false;

            _isHost = localRole == 2;

            foreach (var (useProxy, rotateEdge, label) in attemptPlan)
            {
                if (linked.IsCancellationRequested) break;

                var attemptWs = CreateWebSocket();
                if (allocation != null && !string.IsNullOrEmpty(ticket))
                {
                    attemptWs.Options.SetRequestHeader("Authorization", $"Bearer {ticket}");
                }

                string attemptedIp = string.Empty;
                try
                {
                    using var connectTimeout = new CancellationTokenSource(TimeSpan.FromSeconds(8));
                    using var connectLinked =
                        CancellationTokenSource.CreateLinkedTokenSource(linked.Token, connectTimeout.Token);

                    using var handler = new SocketsHttpHandler
                    {
                        UseProxy = useProxy,
                        Proxy = useProxy ? HttpClient.DefaultProxy : null,
                        AllowAutoRedirect = allocation == null,
                        ConnectCallback = async (context, token) =>
                        {
                            string host = context.DnsEndPoint.Host;
                            int port = context.DnsEndPoint.Port;
                            Socket socket;
                            if (!useProxy)
                            {
                                try
                                {
                                    IPAddress[] v4Addrs;
                                    if (IPAddress.TryParse(host, out var parsed))
                                    {
                                        v4Addrs = parsed.AddressFamily == AddressFamily.InterNetwork ? [parsed] : [];
                                    }
                                    else if (!rotateEdge && RelayDnsCache.TryGetValue(host, out var cached) &&
                                             Environment.TickCount64 < cached.ExpiresTickMs)
                                    {
                                        v4Addrs = cached.Addrs;
                                    }
                                    else
                                    {
                                        v4Addrs = await LocalProxyPolicy.ResolveIPv4Async(host, token);
                                        if (v4Addrs.Length > 0 && !v4Addrs.Any(LocalProxyPolicy.IsProxyFakeIp))
                                        {
                                            RelayDnsCache[host] = (v4Addrs, Environment.TickCount64 + 300_000L);
                                        }
                                    }

                                    if (rotateEdge && !string.IsNullOrEmpty(failedDirectIp) && v4Addrs.Length > 1)
                                    {
                                        var filtered = v4Addrs
                                            .Where(a => !string.Equals(a.ToString(), failedDirectIp, StringComparison.Ordinal))
                                            .ToArray();
                                        if (filtered.Length > 0)
                                        {
                                            v4Addrs = filtered;
                                        }
                                    }

                                    if (v4Addrs.Length > 0)
                                    {
                                        socket = await StaggeredTcpConnect.ConnectAsync(v4Addrs, port,
                                            () => new Socket(AddressFamily.InterNetwork, SocketType.Stream, ProtocolType.Tcp)
                                            {
                                                NoDelay = true,
                                                SendBufferSize = SocketBufferBytes,
                                                ReceiveBufferSize = SocketBufferBytes
                                            }, token);
                                        attemptedIp = ((IPEndPoint?)socket.RemoteEndPoint)?.Address.ToString() ?? string.Empty;
                                        return new NetworkStream(socket, ownsSocket: true);
                                    }
                                }
                                catch when (!token.IsCancellationRequested)
                                {
                                }
                            }

                            socket = new Socket(SocketType.Stream, ProtocolType.Tcp)
                            {
                                NoDelay = true,
                                SendBufferSize = SocketBufferBytes,
                                ReceiveBufferSize = SocketBufferBytes
                            };
                            try
                            {
                                await socket.ConnectAsync(context.DnsEndPoint, token);
                                attemptedIp = ((IPEndPoint?)socket.RemoteEndPoint)?.Address.ToString() ?? string.Empty;
                                return new NetworkStream(socket, ownsSocket: true);
                            }
                            catch
                            {
                                socket.Dispose();
                                throw;
                            }
                        }
                    };
                    using var invoker = new HttpMessageInvoker(handler);

                    await attemptWs.ConnectAsync(relayUri, invoker, connectLinked.Token);
                    var oldWs = Interlocked.Exchange(ref _ws, attemptWs);
                    try { oldWs.Dispose(); } catch { }
                    connectedVia = string.IsNullOrEmpty(attemptedIp) ? label : $"{label}/{attemptedIp}";
                    wsConnected = true;
                    break;
                }
                catch (Exception ex) when (!linked.IsCancellationRequested)
                {
                    lastEx = ex;
                    if (!useProxy)
                    {
                        RelayDnsCache.TryRemove(relayUri.Host, out _);
                        if (!string.IsNullOrEmpty(attemptedIp))
                        {
                            failedDirectIp = attemptedIp;
                        }
                    }

                    _log.Warn(RelayDiagnostics.FormatFailure(relayUri, localRole, $"connect/{label}",
                        attemptWs.HttpStatusCode, attemptWs.HttpResponseHeaders, ex));
                    try { attemptWs.Dispose(); } catch { }
                }
            }

            if (!wsConnected)
            {
                _log.Warn($"CloudRelayTransport connect failed: {lastEx?.Message ?? "all relay paths failed"}");
                return false;
            }

            if (allocation != null)
            {
                using var verification = CancellationTokenSource.CreateLinkedTokenSource(linked.Token);
                verification.CancelAfter(TimeSpan.FromSeconds(15));
                if (!await AuthenticateNodeAsync(signaling!, allocation, verification.Token))
                {
                    _log.Warn(RelayDiagnostics.FormatFailure(relayUri, localRole, "auth_proof",
                        _ws.HttpStatusCode, _ws.HttpResponseHeaders, null));
                    return false;
                }
                _authenticatedRouteId = allocation.RouteId;
            }

            bool BindNative()
            {
                if (_sendDelegate != null) return true;
                _sendDelegate = OnNativeSendRelay;
                if (NativeMethods.Osmium_EnableTransportRelay(
                        _nativeTransport,
                        sessionToken16,
                        localRole,
                        _sendDelegate,
                        _relayLabel) == 0)
                {
                    _sendDelegate = null;
                    _log.Warn("Osmium_EnableTransportRelay returned 0");
                    return false;
                }

                return true;
            }

            if (allocation == null && !BindNative())
            {
                return false;
            }

            _recvTask = Task.Run(() => ReceiveLoopAsync(BindNative, connectionLifetime));
            _sendTask = Task.Run(async () =>
            {
                try
                {
                    if (allocation == null || await _peerReadyTcs.Task.WaitAsync(connectionLifetime))
                    {
                        await SendLoopAsync(connectionLifetime);
                    }
                }
                catch (OperationCanceledException) when (connectionLifetime.IsCancellationRequested)
                {
                }
            });
            SignalSendLoop();

            using var peerTimeout =
                new CancellationTokenSource(TimeSpan.FromMilliseconds(Math.Max(2000, peerReadyTimeoutMs)));
            using var waitLinked = CancellationTokenSource.CreateLinkedTokenSource(linked.Token, peerTimeout.Token);
            using var reg = waitLinked.Token.Register(() => _peerReadyTcs.TrySetResult(false));

            bool ready = await _peerReadyTcs.Task;
            if (!ready)
            {
                _log.Warn(RelayDiagnostics.FormatFailure(relayUri, localRole, "peer_ready_timeout",
                    _ws.HttpStatusCode, _ws.HttpResponseHeaders, null));
                return false;
            }

            var node = allocation?.Node;
            var info = new RelayConnectionInfo($"{relayUri.Scheme}://{relayUri.Host}:{relayUri.Port}",
                node?.Location ?? string.Empty, node?.Label ?? string.Empty, node?.Isp ?? string.Empty);
            Volatile.Write(ref _connectionInfo, info);
            _log.Info(
                $"CloudRelayTransport connected ({(localRole == 2 ? "host" : "client")}, via={connectedVia}): {EndpointLabel}, endpoint={info.Endpoint}, node={info.NodeLabel}, isp={info.Isp}");
            return true;
        }
        catch (Exception ex)
        {
            _log.Warn(RelayDiagnostics.FormatFailure(relayUri, localRole, "connect",
                _ws.HttpStatusCode, _ws.HttpResponseHeaders, ex));
            return false;
        }
    }

    private async Task<bool> AuthenticateNodeAsync(SignalingClient signaling, RelayFallbackEventArgs route,
        CancellationToken ct)
    {
        var challenge = new byte[512];
        int length = 0;
        while (length < challenge.Length)
        {
            var result = await _ws.ReceiveAsync(challenge.AsMemory(length), ct);
            if (result.MessageType != WebSocketMessageType.Text) return false;
            length += result.Count;
            if (!result.EndOfMessage) continue;
            using var json = JsonDocument.Parse(challenge.AsMemory(0, length));
            var root = json.RootElement;
            if (root.GetProperty("type").GetString() != "relay_auth_challenge" ||
                root.GetProperty("routeId").GetString() != route.RouteId)
            {
                return false;
            }

            string? proof = root.GetProperty("proof").GetString();
            return proof?.Length == 64 && await signaling.VerifyRelayProofAsync(route, proof, ct);
        }

        return false;
    }

    private int OnNativeSendRelay(IntPtr dataPtr, int length, int dropGroupId)
    {
        if (Volatile.Read(ref _disposed) != 0 || dataPtr == IntPtr.Zero || length <= 0 || length > MaxPacketBytes)
        {
            return 0;
        }

        if (_ws.State != WebSocketState.Open)
        {
            return 0;
        }

        // dropGroupId convention:
        //   0         : critical control (Ping/Pong/Input/Auth/IDR/Status)
        //  -1         : real-time audio (bounded low-latency queue, drops oldest on overflow)
        //  int.MinVal : bulk AuxData (bounded queue with backpressure; never drops or starves control)
        //  <= -2      : video keyframe group (-(frameId + 2))
        //  > 0        : droppable video P-frame group (frameId)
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
                SignalSendLoop();
                return 0;
            }

            byte[] rentedAux = ArrayPool<byte>.Shared.Rent(length);
            Marshal.Copy(dataPtr, rentedAux, 0, length);
            _auxQueue.Enqueue((rentedAux, length));
            Interlocked.Increment(ref _queuedAuxCount);
        }
        else if (dropGroupId == -1)
        {
            byte[] rentedAudio = ArrayPool<byte>.Shared.Rent(length);
            Marshal.Copy(dataPtr, rentedAudio, 0, length);
            lock (_audioQueueLock)
            {
                while (_audioQueue.Count >= MaxQueuedAudioPackets)
                {
                    var staleAudio = _audioQueue.Dequeue();
                    ArrayPool<byte>.Shared.Return(staleAudio.Buf);
                }

                _audioQueue.Enqueue((rentedAudio, length));
                Volatile.Write(ref _queuedAudioCount, _audioQueue.Count);
            }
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
                        Interlocked.Increment(ref _diagDropPFrames);
                    }
                    else
                    {
                        long ev = Interlocked.Increment(ref _diagEvictKeyframes);
                        if (ev <= 5 || (ev % 20) == 0)
                        {
                            _log.Warn(
                                $"CloudRelayTransport evicted queued keyframe group={targetGroup} for incoming group={dropGroupId} (evicts={ev}, queuedBytes={_queuedVideoBytes})");
                        }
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
                _videoQueue.Enqueue((rentedVideo, length, dropGroupId, Environment.TickCount64));
            }
        }

        SignalSendLoop();
        return 1;
    }

    private void SignalSendLoop()
    {
        if (Interlocked.Exchange(ref _signalPending, 1) == 0)
        {
            try
            {
                _sendSignal.Release();
            }
            catch (ObjectDisposedException)
            {
            }
        }
    }

    private bool TryDequeueAudioPacket(out (byte[] Buf, int Len) item)
    {
        if (Volatile.Read(ref _queuedAudioCount) == 0)
        {
            item = default;
            return false;
        }

        lock (_audioQueueLock)
        {
            if (_audioQueue.Count > 0)
            {
                item = _audioQueue.Dequeue();
                Volatile.Write(ref _queuedAudioCount, _audioQueue.Count);
                return true;
            }

            Volatile.Write(ref _queuedAudioCount, 0);
        }

        item = default;
        return false;
    }

    private bool TryDequeueVideoChunk(int available, out (byte[] Buf, int Len) item)
    {
        lock (_videoQueueLock)
        {
            while (_videoQueue.TryPeek(out var next))
            {
                if (next.GroupId > 0 && (next.GroupId == _droppedVideoGroupId ||
                    (Volatile.Read(ref _flowControl) && Environment.TickCount64 - next.QueuedAt > 300)))
                {
                    _videoQueue.Dequeue();
                    _queuedVideoBytes -= next.Len;
                    if (next.GroupId != _droppedVideoGroupId)
                    {
                        Volatile.Write(ref _droppedVideoGroupId, next.GroupId);
                        Interlocked.Increment(ref _diagDropPFrames);
                    }
                    ArrayPool<byte>.Shared.Return(next.Buf);
                    continue;
                }

                if (next.Len + 2 > available) break;
                _videoQueue.Dequeue();
                _queuedVideoBytes -= next.Len;
                item = (next.Buf, next.Len);
                return true;
            }
        }

        item = default;
        return false;
    }

    private async Task SendLoopAsync(CancellationToken ct)
    {
        byte[] batchBuf = new byte[MaxBatchPayloadBytes + MaxPacketBytes + 16];

        async Task SendBatchAsync(int length)
        {
            _sendWindow.Sent(length);
            long start = Environment.TickCount64;
            using var sendCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
            sendCts.CancelAfter(SendWriteTimeoutMs);
            await _ws.SendAsync(new ArraySegment<byte>(batchBuf, 0, length), WebSocketMessageType.Binary, true, sendCts.Token);
            Interlocked.Add(ref _diagTxBytes, length);
            Volatile.Write(ref _diagMaxSendMs,
                Math.Max(Volatile.Read(ref _diagMaxSendMs), Environment.TickCount64 - start));
            MaybeLogRelayDiag(start);
        }

        try
        {
            while (!ct.IsCancellationRequested && _ws.State == WebSocketState.Open)
            {
                await _sendSignal.WaitAsync(ct);
                Interlocked.Exchange(ref _signalPending, 0);

                while (!ct.IsCancellationRequested && _ws.State == WebSocketState.Open)
                {
                    long ack = Interlocked.Exchange(ref _pendingAckBytes, 0);
                    if (ack != 0)
                    {
                        byte[] text = Encoding.UTF8.GetBytes(
                            FormattableString.Invariant($"{{\"type\":\"relay_ack\",\"bytes\":{ack}}}"));
                        using var ackCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
                        ackCts.CancelAfter(SendWriteTimeoutMs);
                        await _ws.SendAsync(new ArraySegment<byte>(text), WebSocketMessageType.Text, true, ackCts.Token);
                    }

                    int offset = 0;

                    while (_ctrlQueue.TryDequeue(out var ctrl))
                    {
                        try
                        {
                            int needed = 2 + ctrl.Len;
                            if (offset > 0 && offset + needed > MaxBatchPayloadBytes)
                            {
                                await SendBatchAsync(offset);
                                offset = 0;
                            }

                            BinaryPrimitives.WriteUInt16LittleEndian(batchBuf.AsSpan(offset, 2), (ushort)ctrl.Len);
                            Buffer.BlockCopy(ctrl.Buf, 0, batchBuf, offset + 2, ctrl.Len);
                            offset += needed;
                        }
                        finally
                        {
                            ArrayPool<byte>.Shared.Return(ctrl.Buf);
                        }

                        if (offset >= MaxBatchPayloadBytes) break;
                    }

                    while (offset < MaxBatchPayloadBytes && TryDequeueAudioPacket(out var aud))
                    {
                        try
                        {
                            int needed = 2 + aud.Len;
                            if (offset > 0 && offset + needed > MaxBatchPayloadBytes)
                            {
                                await SendBatchAsync(offset);
                                offset = 0;
                            }

                            BinaryPrimitives.WriteUInt16LittleEndian(batchBuf.AsSpan(offset, 2), (ushort)aud.Len);
                            Buffer.BlockCopy(aud.Buf, 0, batchBuf, offset + 2, aud.Len);
                            offset += needed;
                        }
                        finally
                        {
                            ArrayPool<byte>.Shared.Return(aud.Buf);
                        }
                    }

                    while (offset < MaxBatchPayloadBytes &&
                           _ctrlQueue.IsEmpty &&
                           Volatile.Read(ref _queuedAudioCount) == 0 &&
                           TryDequeueVideoChunk(Volatile.Read(ref _flowControl) && _isHost
                               ? Math.Min(MaxBatchPayloadBytes, _sendWindow.Available) - offset
                               : int.MaxValue, out var vid))
                    {
                        try
                        {
                            int needed = 2 + vid.Len;
                            if (offset > 0 && offset + needed > MaxBatchPayloadBytes)
                            {
                                await SendBatchAsync(offset);
                                offset = 0;
                            }

                            BinaryPrimitives.WriteUInt16LittleEndian(batchBuf.AsSpan(offset, 2), (ushort)vid.Len);
                            Buffer.BlockCopy(vid.Buf, 0, batchBuf, offset + 2, vid.Len);
                            offset += needed;
                        }
                        finally
                        {
                            ArrayPool<byte>.Shared.Return(vid.Buf);
                        }

                        if (!_ctrlQueue.IsEmpty || Volatile.Read(ref _queuedAudioCount) > 0) break;
                    }

                    // Strictly prioritize real-time video over bulk AuxData file transfers:
                    // never allow _auxQueue to exhaust _sendWindow and starve _videoQueue to 0fps.
                    bool videoActive = Volatile.Read(ref _queuedVideoBytes) > 0 ||
                                       (Environment.TickCount64 - Volatile.Read(ref _lastVideoEnqueuedMs)) < 1000;
                    int auxBatchLimit = videoActive ? Math.Min(MaxBatchPayloadBytes, 16384) : MaxBatchPayloadBytes;
                    int auxSentInBatch = 0;

                    while (offset < auxBatchLimit &&
                           _ctrlQueue.IsEmpty &&
                           Volatile.Read(ref _queuedAudioCount) == 0 &&
                           (!videoActive || Volatile.Read(ref _queuedVideoBytes) == 0))
                    {
                        if (Volatile.Read(ref _flowControl) && _isHost)
                        {
                            // Keep at least 64 KB of relay send window reserved exclusively for video.
                            int reserveForVideo = videoActive ? 65536 : 0;
                            if (_sendWindow.Available - offset < reserveForVideo + 2048)
                            {
                                break;
                            }
                        }

                        if (!_auxQueue.TryDequeue(out var aux))
                        {
                            break;
                        }

                        Interlocked.Decrement(ref _queuedAuxCount);
                        auxSentInBatch++;
                        try
                        {
                            int needed = 2 + aux.Len;
                            if (offset > 0 && offset + needed > MaxBatchPayloadBytes)
                            {
                                await SendBatchAsync(offset);
                                offset = 0;
                            }

                            BinaryPrimitives.WriteUInt16LittleEndian(batchBuf.AsSpan(offset, 2), (ushort)aux.Len);
                            Buffer.BlockCopy(aux.Buf, 0, batchBuf, offset + 2, aux.Len);
                            offset += needed;
                        }
                        finally
                        {
                            ArrayPool<byte>.Shared.Return(aux.Buf);
                        }

                        if (videoActive && auxSentInBatch >= 1) break;
                        if (!_ctrlQueue.IsEmpty || Volatile.Read(ref _queuedAudioCount) > 0) break;
                    }

                    if (offset == 0) break;

                    await SendBatchAsync(offset);
                }
            }
        }
        catch (OperationCanceledException)
        {
            if (!ct.IsCancellationRequested && Volatile.Read(ref _disposed) == 0)
            {
                _log.Warn($"CloudRelayTransport send loop timed out after {SendWriteTimeoutMs}ms ({_relayLabel}); requesting replacement.");
            }
        }
        catch (Exception ex)
        {
            if (Volatile.Read(ref _disposed) == 0)
            {
                _log.Warn($"CloudRelayTransport send loop ended: {ex.Message}");
            }
        }
    }

    private async Task ReceiveLoopAsync(Func<bool> bindNative, CancellationToken ct)
    {
        byte[] recvBuf = new byte[65536];
        using var frameMs = new MemoryStream(65536);
        Interlocked.Exchange(ref _lastRelayReceiveMs, Environment.TickCount64);
        try
        {
            while (!ct.IsCancellationRequested && _ws.State == WebSocketState.Open)
            {
                WebSocketReceiveResult result = await _ws.ReceiveAsync(new ArraySegment<byte>(recvBuf), ct);
                Interlocked.Exchange(ref _lastRelayReceiveMs, Environment.TickCount64);
                if (result.MessageType == WebSocketMessageType.Close)
                {
                    _peerReadyTcs.TrySetResult(false);
                    return;
                }

                if (result.EndOfMessage)
                {
                    if (result.MessageType == WebSocketMessageType.Binary && result.Count >= 10)
                    {
                        if (_authenticatedRouteId != null &&
                            (!_peerReadyTcs.Task.IsCompletedSuccessfully || !_peerReadyTcs.Task.Result))
                        {
                            // Ignore early binary frames arriving before relay_peer_ready instead of
                            // aborting the receive loop and killing a healthy route switch.
                            continue;
                        }
                        if (!CompletePeerReady(bindNative)) return;
                        Volatile.Write(ref _everConnected, 1);
                        Interlocked.Increment(ref _diagRxBatches);
                        RecordReceivedBatch(result.Count);
                        if (Volatile.Read(ref _disposed) == 0)
                        {
                            if (NativeMethods.Osmium_PushTransportRelayBatch(_nativeTransport, recvBuf, result.Count) == 0)
                            {
                                Interlocked.Increment(ref _diagPushFails);
                            }
                        }

                        MaybeLogRelayDiag(Environment.TickCount64);
                    }
                    else if (result.MessageType == WebSocketMessageType.Text && result.Count > 0)
                    {
                        string text = Encoding.UTF8.GetString(recvBuf, 0, result.Count);
                        HandleControlText(text, bindNative);
                    }

                    continue;
                }

                frameMs.SetLength(0);
                bool overflowed = false;
                if (result.Count > 0)
                {
                    frameMs.Write(recvBuf, 0, result.Count);
                }

                while (!result.EndOfMessage)
                {
                    result = await _ws.ReceiveAsync(new ArraySegment<byte>(recvBuf), ct);
                    Interlocked.Exchange(ref _lastRelayReceiveMs, Environment.TickCount64);
                    if (result.MessageType == WebSocketMessageType.Close)
                    {
                        _peerReadyTcs.TrySetResult(false);
                        return;
                    }

                    if (!overflowed)
                    {
                        if (frameMs.Length + result.Count > MaxIncomingFrameBytes)
                        {
                            overflowed = true;
                            frameMs.SetLength(0);
                        }
                        else if (result.Count > 0)
                        {
                            frameMs.Write(recvBuf, 0, result.Count);
                        }
                    }
                }

                if (overflowed)
                {
                    long ov = Interlocked.Increment(ref _diagRxOverflows);
                    if (ov <= 5 || (ov % 20) == 0)
                    {
                        _log.Warn($"CloudRelayTransport incoming WS frame exceeded {MaxIncomingFrameBytes} bytes (overflows={ov})");
                    }
                    continue;
                }

                if (result.MessageType == WebSocketMessageType.Text)
                {
                    if (frameMs.Length > 0)
                    {
                        string text = Encoding.UTF8.GetString(frameMs.GetBuffer(), 0, (int)frameMs.Length);
                        HandleControlText(text, bindNative);
                    }

                    continue;
                }

                if (result.MessageType == WebSocketMessageType.Binary && frameMs.Length >= 10)
                {
                    if (_authenticatedRouteId != null &&
                        (!_peerReadyTcs.Task.IsCompletedSuccessfully || !_peerReadyTcs.Task.Result))
                    {
                        continue;
                    }
                    if (!CompletePeerReady(bindNative)) return;
                    Interlocked.Increment(ref _diagRxBatches);
                    RecordReceivedBatch((int)frameMs.Length);
                    if (Volatile.Read(ref _disposed) == 0)
                    {
                        if (NativeMethods.Osmium_PushTransportRelayBatch(_nativeTransport, frameMs.GetBuffer(),
                                (int)frameMs.Length) == 0)
                        {
                            Interlocked.Increment(ref _diagPushFails);
                        }
                    }

                    MaybeLogRelayDiag(Environment.TickCount64);
                }
            }
        }
        catch (OperationCanceledException)
        {
        }
        catch (Exception ex)
        {
            if (Volatile.Read(ref _disposed) == 0)
            {
                _log.Warn($"CloudRelayTransport receive loop ended: {ex.Message}");
            }
        }
        finally
        {
            _peerReadyTcs.TrySetResult(false);
            // In legacy / self-hosted single-WebSocket relay mode (_routeTask == null),
            // exiting ReceiveLoopAsync means the relay channel is permanently closed.
            // Immediately close the native transport so HostRecvLoop wakes up instead of stalling 18-38s.
            if (_routeTask == null && Volatile.Read(ref _disposed) == 0)
            {
                NotifyTransportDisconnected("Relay WebSocket closed");
            }
        }
    }

    private void RecordReceivedBatch(int bytes)
    {
        long received = Interlocked.Add(ref _diagRxBytes, bytes) - _receivedAtRouteStart;
        if (_isHost || !Volatile.Read(ref _flowControl)) return;
        long now = Environment.TickCount64;
        if (now - _lastAckMs < 40 && received - _lastAckBytes < 24 * 1024)
        {
            if (Interlocked.CompareExchange(ref _ackTimerScheduled, 1, 0) == 0 && Volatile.Read(ref _disposed) == 0)
            {
                try
                {
                    _ackFlushTimer.Change(25, Timeout.Infinite);
                }
                catch (ObjectDisposedException)
                {
                }
            }

            return;
        }

        Interlocked.Exchange(ref _ackTimerScheduled, 0);
        _lastAckMs = now;
        _lastAckBytes = received;
        Interlocked.Exchange(ref _pendingAckBytes, received);
        SignalSendLoop();
    }

    private void FlushDeferredAck()
    {
        Interlocked.Exchange(ref _ackTimerScheduled, 0);
        if (Volatile.Read(ref _disposed) != 0 || _isHost || !Volatile.Read(ref _flowControl)) return;
        long received = Interlocked.Read(ref _diagRxBytes) - _receivedAtRouteStart;
        if (received <= _lastAckBytes) return;
        _lastAckMs = Environment.TickCount64;
        _lastAckBytes = received;
        Interlocked.Exchange(ref _pendingAckBytes, received);
        SignalSendLoop();
    }

    private void MaybeLogRelayDiag(long nowMs)
    {
        long prev = Volatile.Read(ref _diagLastLogMs);
        if (prev != 0 && nowMs - prev < 2000) return;
        if (Interlocked.CompareExchange(ref _diagLastLogMs, nowMs, prev) != prev) return;

        long txBytes = Interlocked.Read(ref _diagTxBytes);
        long rxBytes = Interlocked.Read(ref _diagRxBytes);
        long rxBatches = Interlocked.Read(ref _diagRxBatches);
        long dropP = Interlocked.Read(ref _diagDropPFrames);
        long evictK = Interlocked.Read(ref _diagEvictKeyframes);
        long ov = Interlocked.Read(ref _diagRxOverflows);
        long pushFails = Interlocked.Read(ref _diagPushFails);
        long maxSendMs = Interlocked.Exchange(ref _diagMaxSendMs, 0);
        int qBytes = Volatile.Read(ref _queuedVideoBytes);
        _log.Info(
            $"CloudRelay diag ({EndpointLabel}): txBytes={txBytes}, rxBytes={rxBytes} (batches={rxBatches}), qVidB={qBytes}, flow={Volatile.Read(ref _flowControl)}, inFlight={(_isHost && Volatile.Read(ref _flowControl) ? _sendWindow.InFlight : 0)}, maxSendMs={maxSendMs}, dropP={dropP}, evictKey={evictK}, rxOverflow={ov}, pushFail={pushFails}");
    }

    private bool CompletePeerReady(Func<bool> bindNative)
    {
        if (_peerReadyTcs.Task.IsCompletedSuccessfully) return _peerReadyTcs.Task.Result;
        _peerReadyTcs.TrySetResult(Volatile.Read(ref _disposed) == 0 && bindNative());
        return _peerReadyTcs.Task.Result;
    }

    private void HandleControlText(string text, Func<bool> bindNative)
    {
        try
        {
            using var doc = JsonDocument.Parse(text);
            var root = doc.RootElement;
            if (!root.TryGetProperty("type", out var type)) return;
            if (type.GetString() == "relay_peer_ready")
            {
                if (_authenticatedRouteId != null &&
                    (!root.TryGetProperty("routeId", out var readyRoute) ||
                     readyRoute.GetString() != _authenticatedRouteId))
                {
                    return;
                }

                Volatile.Write(ref _flowControl,
                    root.TryGetProperty("flowControl", out var flow) && flow.ValueKind == JsonValueKind.True);
                CompletePeerReady(bindNative);
            }
            else if (_isHost && Volatile.Read(ref _flowControl) && type.GetString() == "relay_ack" &&
                     root.TryGetProperty("bytes", out var bytes) && bytes.TryGetInt64(out long received) &&
                     _sendWindow.Acknowledge(received, Environment.TickCount64))
            {
                SignalSendLoop();
            }
        }
        catch
        {
        }
    }

    private void DrainAndReturnPooledQueues()
    {
        while (_ctrlQueue.TryDequeue(out var hi))
        {
            ArrayPool<byte>.Shared.Return(hi.Buf);
        }

        lock (_audioQueueLock)
        {
            while (_audioQueue.Count > 0)
            {
                var aud = _audioQueue.Dequeue();
                ArrayPool<byte>.Shared.Return(aud.Buf);
            }

            Volatile.Write(ref _queuedAudioCount, 0);
        }

        while (_auxQueue.TryDequeue(out var aux))
        {
            Interlocked.Decrement(ref _queuedAuxCount);
            ArrayPool<byte>.Shared.Return(aux.Buf);
        }

        lock (_videoQueueLock)
        {
            while (_videoQueue.Count > 0)
            {
                var vid = _videoQueue.Dequeue();
                _queuedVideoBytes -= vid.Len;
                ArrayPool<byte>.Shared.Return(vid.Buf);
            }

            _queuedVideoBytes = 0;
        }
    }

    public void Dispose()
    {
        if (Interlocked.Exchange(ref _disposed, 1) != 0) return;
        Volatile.Write(ref _connectionInfo, null);
        _peerReadyTcs.TrySetResult(false);

        try { _ackFlushTimer.Dispose(); } catch { }
        try { _cts.Cancel(); } catch { }
        try
        {
            if (_ws.State == WebSocketState.Open || _ws.State == WebSocketState.CloseReceived)
            {
                _ws.Abort();
            }
        }
        catch { }

        try { _routeTask?.Wait(3500); } catch { }
        try { _recvTask?.Wait(300); } catch { }
        try { _sendTask?.Wait(300); } catch { }

        DrainAndReturnPooledQueues();
        _ws.Dispose();
        _sendSignal.Dispose();
        _cts.Dispose();
        _sendDelegate = null;
    }
}
