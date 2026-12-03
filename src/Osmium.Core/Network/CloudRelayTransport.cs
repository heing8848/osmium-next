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
using Osmium.Core.Interop;
using Osmium.Core.Services;

namespace Osmium.Core.Network;

public sealed class CloudRelayTransport : IDisposable
{
    private const int MaxPacketBytes = 32768;
    private const int MaxBatchPayloadBytes = 65536;
    private const int MaxQueuedVideoBytes = 256 * 1024;
    private const int MaxQueuedAudioPackets = 8;
    private const int MaxQueuedAuxPackets = 512;
    private const int MaxIncomingFrameBytes = 131072;
    private const int SocketBufferBytes = 2 * 1024 * 1024;

    private static readonly ConcurrentDictionary<string, (IPAddress[] Addrs, long ExpiresTickMs)> RelayDnsCache =
        new(StringComparer.OrdinalIgnoreCase);

    private readonly IntPtr _nativeTransport;
    private readonly LoggingService _log;
    private ClientWebSocket _ws;
    private readonly CancellationTokenSource _cts = new();
    private readonly TaskCompletionSource<bool> _peerReadyTcs = new(TaskCreationOptions.RunContinuationsAsynchronously);

    private readonly ConcurrentQueue<(byte[] Buf, int Len)> _ctrlQueue = new();
    private readonly ConcurrentQueue<(byte[] Buf, int Len)> _auxQueue = new();
    private int _queuedAuxCount;
    private readonly object _audioQueueLock = new();
    private readonly Queue<(byte[] Buf, int Len)> _audioQueue = new();
    private int _queuedAudioCount;
    private readonly object _videoQueueLock = new();
    private readonly Queue<(byte[] Buf, int Len, int GroupId, long QueuedAt)> _videoQueue = new();
    private readonly RelaySendWindow _sendWindow = new();
    private bool _flowControl;
    private bool _isHost;
    private long _lastAckBytes;
    private long _lastAckMs;
    private long _pendingAckBytes;
    private readonly Timer _ackFlushTimer;
    private int _ackTimerScheduled;
    private readonly SemaphoreSlim _sendSignal = new(0, 1);
    private int _signalPending;
    private int _queuedVideoBytes;
    private int _droppedVideoGroupId;
    private int _disposed;

    private long _diagTxBytes;
    private long _diagDropPFrames;
    private long _diagEvictKeyframes;
    private long _diagRxBatches;
    private long _diagRxBytes;
    private long _diagRxOverflows;
    private long _diagPushFails;
    private long _diagMaxSendMs;
    private long _diagLastLogMs;

    private OsmiumRelaySendDelegate? _sendDelegate;
    private Task? _sendTask;
    private Task? _recvTask;

    public string EndpointLabel
    {
        get;
    }

    private static ClientWebSocket CreateWebSocket()
    {
        var ws = new ClientWebSocket();
        ws.Options.KeepAliveInterval = TimeSpan.FromSeconds(15);
        ws.Options.HttpVersion = HttpVersion.Version11;
        ws.Options.HttpVersionPolicy = HttpVersionPolicy.RequestVersionExact;
        ws.Options.DangerousDeflateOptions = null;
        return ws;
    }

    public CloudRelayTransport(IntPtr nativeTransport, string endpointLabel, LoggingService log)
    {
        _nativeTransport = nativeTransport;
        EndpointLabel = string.IsNullOrWhiteSpace(endpointLabel) ? "Cloud Relay (WSS)" : endpointLabel;
        _log = log;
        _ws = CreateWebSocket();
        _ackFlushTimer = new Timer(_ => FlushDeferredAck(), null, Timeout.Infinite, Timeout.Infinite);
    }

    public static Uri BuildRelayUri(string signalingServerUrl, string relayPath, string sessionId, string role,
        string relayToken)
    {
        string rawPath = string.IsNullOrWhiteSpace(relayPath) ? "/relay" : relayPath.Trim();
        string query =
            $"sessionId={Uri.EscapeDataString(sessionId)}&role={Uri.EscapeDataString(role)}&token={Uri.EscapeDataString(relayToken)}&flow=1";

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
        CancellationToken ct)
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
                string attemptedIp = string.Empty;
                try
                {
                    using var connectTimeout = new CancellationTokenSource(TimeSpan.FromSeconds(6));
                    using var connectLinked =
                        CancellationTokenSource.CreateLinkedTokenSource(linked.Token, connectTimeout.Token);

                    using var handler = new SocketsHttpHandler
                    {
                        UseProxy = useProxy,
                        Proxy = useProxy ? HttpClient.DefaultProxy : null,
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
                    try { attemptWs.Dispose(); } catch { }
                    if (!useProxy)
                    {
                        RelayDnsCache.TryRemove(relayUri.Host, out _);
                        if (!string.IsNullOrEmpty(attemptedIp))
                        {
                            failedDirectIp = attemptedIp;
                        }
                    }

                    _log.Warn(
                        $"CloudRelayTransport attempt failed ({label}, ip={(string.IsNullOrEmpty(attemptedIp) ? "n/a" : attemptedIp)}, host={relayUri.Host}): {ex.Message}");
                }
            }

            if (!wsConnected)
            {
                _log.Warn($"CloudRelayTransport connect failed: {lastEx?.Message ?? "all relay paths failed"}");
                return false;
            }

            _log.Info($"CloudRelayTransport connected ({(localRole == 2 ? "host" : "client")}, via={connectedVia}): {EndpointLabel}");

            _sendDelegate = OnNativeSendRelay;
            if (NativeMethods.Osmium_EnableTransportRelay(
                    _nativeTransport,
                    sessionToken16,
                    localRole,
                    _sendDelegate,
                    EndpointLabel) == 0)
            {
                _log.Warn("Osmium_EnableTransportRelay returned 0");
                return false;
            }

            _recvTask = Task.Run(() => ReceiveLoopAsync(_cts.Token));
            _sendTask = Task.Run(() => SendLoopAsync(_cts.Token));

            using var peerTimeout =
                new CancellationTokenSource(TimeSpan.FromMilliseconds(Math.Max(2000, peerReadyTimeoutMs)));
            using var waitLinked = CancellationTokenSource.CreateLinkedTokenSource(linked.Token, peerTimeout.Token);
            using var reg = waitLinked.Token.Register(() => _peerReadyTcs.TrySetResult(false));

            bool ready = await _peerReadyTcs.Task;
            if (!ready)
            {
                _log.Warn($"CloudRelayTransport timed out waiting for peer ({(localRole == 2 ? "host" : "client")})");
            }

            return ready;
        }
        catch (Exception ex)
        {
            _log.Warn($"CloudRelayTransport connect failed: {ex.Message}");
            return false;
        }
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

                    // Protect an in-flight keyframe from being evicted by a P-frame or by itself.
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
            await _ws.SendAsync(new ArraySegment<byte>(batchBuf, 0, length), WebSocketMessageType.Binary, true, ct);
            Interlocked.Add(ref _diagTxBytes, length);
            Volatile.Write(ref _diagMaxSendMs, Math.Max(Volatile.Read(ref _diagMaxSendMs), Environment.TickCount64 - start));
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
                        byte[] text = Encoding.UTF8.GetBytes(FormattableString.Invariant($"{{\"type\":\"relay_ack\",\"bytes\":{ack}}}"));
                        await _ws.SendAsync(new ArraySegment<byte>(text), WebSocketMessageType.Text, true, ct);
                    }

                    int offset = 0;

                    // 1. Always pack critical control packets first (Ping/Pong/Input/Auth/IDR).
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

                        if (offset >= MaxBatchPayloadBytes)
                        {
                            break;
                        }
                    }

                    // 2. Coalesce real-time audio packets into the SAME WebSocket binary batch
                    // instead of flushing a separate tiny WS/TLS frame per audio packet.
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

                    // 3. Fill remaining batch space with video chunks while control & audio stay clear.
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

                        if (!_ctrlQueue.IsEmpty || Volatile.Read(ref _queuedAudioCount) > 0)
                        {
                            break;
                        }
                    }

                    // 4. Pack bulk AuxData after control/audio/video so file transfers saturate idle relay bandwidth
                    // without starving interactive control or audio.
                    while (offset < MaxBatchPayloadBytes &&
                           _ctrlQueue.IsEmpty &&
                           Volatile.Read(ref _queuedAudioCount) == 0 &&
                           _auxQueue.TryDequeue(out var aux))
                    {
                        Interlocked.Decrement(ref _queuedAuxCount);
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

                        if (!_ctrlQueue.IsEmpty || Volatile.Read(ref _queuedAudioCount) > 0)
                        {
                            break;
                        }
                    }

                    if (offset == 0)
                    {
                        break;
                    }

                    await SendBatchAsync(offset);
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
                _log.Warn($"CloudRelayTransport send loop ended: {ex.Message}");
            }
        }
    }

    private async Task ReceiveLoopAsync(CancellationToken ct)
    {
        byte[] recvBuf = new byte[65536];
        using var frameMs = new MemoryStream(65536);
        try
        {
            while (!ct.IsCancellationRequested && _ws.State == WebSocketState.Open)
            {
                WebSocketReceiveResult result = await _ws.ReceiveAsync(new ArraySegment<byte>(recvBuf), ct);
                if (result.MessageType == WebSocketMessageType.Close)
                {
                    _peerReadyTcs.TrySetResult(false);
                    return;
                }

                if (result.EndOfMessage)
                {
                    if (result.MessageType == WebSocketMessageType.Binary && result.Count >= 10)
                    {
                        _peerReadyTcs.TrySetResult(true);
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
                        HandleControlText(text);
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
                        HandleControlText(text);
                    }

                    continue;
                }

                if (result.MessageType == WebSocketMessageType.Binary && frameMs.Length >= 10)
                {
                    _peerReadyTcs.TrySetResult(true);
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
        }
    }

    private void RecordReceivedBatch(int bytes)
    {
        long received = Interlocked.Add(ref _diagRxBytes, bytes);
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
        long received = Interlocked.Read(ref _diagRxBytes);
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

    private void HandleControlText(string text)
    {
        try
        {
            using var doc = JsonDocument.Parse(text);
            var root = doc.RootElement;
            if (!root.TryGetProperty("type", out var type)) return;
            if (type.GetString() == "relay_peer_ready")
            {
                Volatile.Write(ref _flowControl, root.TryGetProperty("flowControl", out var flow) && flow.ValueKind == JsonValueKind.True);
                _peerReadyTcs.TrySetResult(true);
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
        _peerReadyTcs.TrySetResult(false);

        try
        {
            _ackFlushTimer.Dispose();
        }
        catch
        {
        }

        try
        {
            _cts.Cancel();
        }
        catch
        {
        }

        try
        {
            if (_ws.State == WebSocketState.Open || _ws.State == WebSocketState.CloseReceived)
            {
                _ws.Abort();
            }
        }
        catch
        {
        }

        try
        {
            _recvTask?.Wait(300);
        }
        catch
        {
        }

        try
        {
            _sendTask?.Wait(300);
        }
        catch
        {
        }

        DrainAndReturnPooledQueues();
        _ws.Dispose();
        _sendSignal.Dispose();
        _cts.Dispose();
        _sendDelegate = null;
    }
}