using System.Buffers.Binary;
using System.Collections.Concurrent;
using System.Net;
using System.Net.NetworkInformation;
using System.Net.Sockets;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;
using Microsoft.Win32.SafeHandles;

namespace Osmium.Core.Network;

public sealed partial class AuxTransferChannel
{
    private const int BulkTcpMaxStandaloneLanes = 4;
    private const int BulkTcpMaxYieldLanes = 1;
    private const int BulkTcpSocketBufferBytes = 4 * 1024 * 1024;
    private const int BulkTcpNegotiationTimeoutMs = 900;

    private readonly object _bulkTcpLock = new();
    private readonly SemaphoreSlim _bulkTcpEnsureGate = new(1, 1);
    private readonly ConcurrentQueue<BulkTcpLane> _idleBulkTcpLanes = new();
    private readonly ConcurrentBag<BulkTcpLane> _allBulkTcpLanes = new();
    private readonly List<Socket> _bulkTcpListeners = new();
    private CancellationTokenSource? _bulkTcpCts;
    private string? _bulkTcpSessionId;
    private byte[]? _bulkTcpMasterKey;
    private bool _bulkTcpNegotiated;
    private bool _bulkTcpFailed;
    private long _bulkTcpFailedAtMs;
    private IPEndPoint? _bulkTcpWinningPeerEp;
    private TaskCompletionSource<BulkTcpOfferPayload?>? _pendingBulkAcceptTcs;
    private TaskCompletionSource<BulkTcpLane?>? _firstBulkLaneTcs;

    public bool IsBulkTcpActive => _bulkTcpNegotiated && !_bulkTcpFailed && !_disposed &&
                                   (_bulkTcpWinningPeerEp != null || !_idleBulkTcpLanes.IsEmpty);

    private sealed class BulkTcpCandidate
    {
        [JsonPropertyName("ip")] public string Ip { get; set; } = string.Empty;
        [JsonPropertyName("port")] public int Port { get; set; }
        [JsonPropertyName("kind")] public string Kind { get; set; } = "lan4";
    }

    private sealed class BulkTcpOfferPayload
    {
        [JsonPropertyName("ver")] public int Version { get; set; } = 1;
        [JsonPropertyName("sid")] public string SessionId { get; set; } = string.Empty;
        [JsonPropertyName("key")] public string? KeyBase64 { get; set; }
        [JsonPropertyName("cands")] public List<BulkTcpCandidate> Candidates { get; set; } = [];
    }

    private sealed class BulkTcpLane : IDisposable
    {
        private int _disposed;
        public Socket Socket { get; }
        public NetworkStream NetStream { get; }
        public AuxBulkTcpCrypto.SecureFrameStream Secure { get; }
        public IPEndPoint RemoteEndPoint { get; }
        public bool IsAlive => Volatile.Read(ref _disposed) == 0 && Socket.Connected;

        public BulkTcpLane(Socket socket, NetworkStream netStream, AuxBulkTcpCrypto.SecureFrameStream secure, IPEndPoint remoteEp)
        {
            Socket = socket;
            NetStream = netStream;
            Secure = secure;
            RemoteEndPoint = remoteEp;
        }

        public void Dispose()
        {
            if (Interlocked.Exchange(ref _disposed, 1) != 0) return;
            try { Secure.Dispose(); } catch { }
            try { NetStream.Dispose(); } catch { }
            try { Socket.Shutdown(SocketShutdown.Both); } catch { }
            try { Socket.Dispose(); } catch { }
        }
    }

    private int DesiredBulkTcpLaneCount =>
        BandwidthProfile == FileTransferBandwidthProfile.StandaloneFullSpeed
            ? BulkTcpMaxStandaloneLanes
            : BulkTcpMaxYieldLanes;

    private static void ConfigureBulkTcpSocket(Socket s)
    {
        try { s.NoDelay = false; } catch { } // Enable Nagle/TSO/GSO coalescing for max bulk throughput
        try { s.SendBufferSize = BulkTcpSocketBufferBytes; } catch { }
        try { s.ReceiveBufferSize = BulkTcpSocketBufferBytes; } catch { }
        try { s.SetSocketOption(SocketOptionLevel.Socket, SocketOptionName.KeepAlive, true); } catch { }
    }

    private (List<Socket> Listeners, List<BulkTcpCandidate> Candidates) StartBulkTcpListeners()
    {
        var listeners = new List<Socket>();
        var cands = new List<BulkTcpCandidate>();
        int boundV4Port = 0;
        int boundV6Port = 0;

        // Try binding to the router-mapped TCP port (UPnP / PCP / NAT-PMP) first if configured!
        int preferredTcpPort = 0;
        string? mappedTcpIntStr = Environment.GetEnvironmentVariable("OSMIUM_UPNP_TCP_INTERNAL_PORT");
        string? mappedTcpExtStr = Environment.GetEnvironmentVariable("OSMIUM_UPNP_TCP_EXTERNAL_ENDPOINT");
        if (int.TryParse(mappedTcpIntStr, out int pInt) && pInt is >= 1024 and <= 65535)
        {
            preferredTcpPort = pInt;
        }

        try
        {
            var s4 = new Socket(AddressFamily.InterNetwork, SocketType.Stream, ProtocolType.Tcp);
            s4.SetSocketOption(SocketOptionLevel.Socket, SocketOptionName.ReuseAddress, true);
            bool boundPreferred = false;
            if (preferredTcpPort > 0)
            {
                try
                {
                    s4.Bind(new IPEndPoint(IPAddress.Any, preferredTcpPort));
                    boundPreferred = true;
                }
                catch
                {
                }
            }
            if (!boundPreferred)
            {
                s4.Bind(new IPEndPoint(IPAddress.Any, 0));
            }
            s4.Listen(16);
            boundV4Port = ((IPEndPoint)s4.LocalEndPoint!).Port;
            listeners.Add(s4);
        }
        catch
        {
        }

        try
        {
            var s6 = new Socket(AddressFamily.InterNetworkV6, SocketType.Stream, ProtocolType.Tcp);
            s6.SetSocketOption(SocketOptionLevel.IPv6, SocketOptionName.IPv6Only, true);
            s6.SetSocketOption(SocketOptionLevel.Socket, SocketOptionName.ReuseAddress, true);
            s6.Bind(new IPEndPoint(IPAddress.IPv6Any, 0));
            s6.Listen(16);
            boundV6Port = ((IPEndPoint)s6.LocalEndPoint!).Port;
            listeners.Add(s6);
        }
        catch
        {
        }

        var seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        void AddCand(string ip, int port, string kind)
        {
            if (string.IsNullOrWhiteSpace(ip) || port is <= 0 or > 65535) return;
            string key = $"{ip}:{port}";
            if (seen.Add(key))
            {
                cands.Add(new BulkTcpCandidate { Ip = ip, Port = port, Kind = kind });
            }
        }

        try
        {
            var blockedProxyIps = LocalProxyPolicy.GetProxyVpnLocalIps();
            foreach (var nic in NetworkInterface.GetAllNetworkInterfaces())
            {
                if (nic.OperationalStatus != OperationalStatus.Up) continue;
                if (nic.NetworkInterfaceType == NetworkInterfaceType.Loopback) continue;
                string label = $"{nic.Name} {nic.Description}".ToLowerInvariant();
                bool isTs = label.Contains("tailscale");
                if (!isTs && (label.Contains("vethernet") || label.Contains("hyper-v") ||
                              label.Contains("wsl") || label.Contains("docker") ||
                              label.Contains("vmware") || label.Contains("virtualbox")))
                {
                    continue;
                }

                foreach (var ua in nic.GetIPProperties().UnicastAddresses)
                {
                    if (ua.Address.AddressFamily == AddressFamily.InterNetwork && boundV4Port > 0)
                    {
                        string ipStr = ua.Address.ToString();
                        if (blockedProxyIps.Contains(ipStr)) continue;
                        byte[] b = ua.Address.GetAddressBytes();
                        if (b[0] == 127 || b[0] == 0 || (b[0] == 169 && b[1] == 254)) continue;
                        if (b[0] == 198 && (b[1] == 18 || b[1] == 19)) continue;
                        bool isTs4 = b[0] == 100 && b[1] >= 64 && b[1] <= 127;
                        if (isTs4 && !isTs) continue;
                        if (isTs4) AddCand(ipStr, boundV4Port, "ts4");
                        else if (b[0] == 10 || (b[0] == 172 && b[1] >= 16 && b[1] <= 31) || (b[0] == 192 && b[1] == 168))
                            AddCand(ipStr, boundV4Port, "lan4");
                        else
                            AddCand(ipStr, boundV4Port, "pub4");
                    }
                    else if (ua.Address.AddressFamily == AddressFamily.InterNetworkV6 && boundV6Port > 0)
                    {
                        byte[] b = ua.Address.GetAddressBytes();
                        bool isTs6 = b[0] == 0xFD && b[1] == 0x7A && b[2] == 0x11 && b[3] == 0x5C && b[4] == 0xA1 && b[5] == 0xE0;
                        bool isGlobal = (b[0] & 0xE0) == 0x20 &&
                                        !(b[0] == 0x20 && b[1] == 0x01 && b[2] == 0x00 && b[3] == 0x00) &&
                                        !(b[0] == 0x20 && b[1] == 0x02) &&
                                        !(b[0] == 0x20 && b[1] == 0x01 && b[2] == 0x0D && b[3] == 0xB8);
                        if (isTs6) AddCand(ua.Address.ToString(), boundV6Port, "ts6");
                        else if (isGlobal) AddCand(ua.Address.ToString(), boundV6Port, "pub6");
                    }
                }
            }
        }
        catch
        {
        }

        // Inject UPnP / PCP / NAT-PMP mapped public TCP endpoint if listener bound that port
        if (boundV4Port > 0 && boundV4Port == preferredTcpPort && !string.IsNullOrWhiteSpace(mappedTcpExtStr))
        {
            int colon = mappedTcpExtStr.LastIndexOf(':');
            if (colon > 0 && int.TryParse(mappedTcpExtStr[(colon + 1)..], out int extPort) && extPort is > 0 and <= 65535)
            {
                AddCand(mappedTcpExtStr[..colon], extPort, "upnp4");
            }
        }

        if (boundV4Port > 0)
        {
            AddCand("127.0.0.1", boundV4Port, "loopback");
        }

        return (listeners, cands);
    }

    private void StartAcceptLoops(List<Socket> listeners, string sid, byte[] masterKey, bool isOfferer, bool serveIncomingSegments, CancellationToken ct)
    {
        foreach (var listener in listeners)
        {
            _ = Task.Run(async () =>
            {
                while (!ct.IsCancellationRequested && !_disposed)
                {
                    Socket? accepted = null;
                    try
                    {
                        accepted = await listener.AcceptAsync(ct).ConfigureAwait(false);
                    }
                    catch
                    {
                        break;
                    }

                    _ = Task.Run(async () =>
                    {
                        try
                        {
                            ConfigureBulkTcpSocket(accepted);
                            var ns = new NetworkStream(accepted, ownsSocket: false);
                            byte myRole = isOfferer ? AuxBulkTcpCrypto.RoleOfferer : AuxBulkTcpCrypto.RoleAccepter;
                            byte peerRole = isOfferer ? AuxBulkTcpCrypto.RoleAccepter : AuxBulkTcpCrypto.RoleOfferer;

                            using var hsCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
                            hsCts.CancelAfter(1200);
                            byte[] peerHello = new byte[AuxBulkTcpCrypto.HelloPacketSize];
                            if (!await AuxBulkTcpCrypto.SecureFrameStream.ReadExactOrEofAsync(ns, peerHello, hsCts.Token).ConfigureAwait(false) ||
                                !AuxBulkTcpCrypto.VerifyHello(peerHello, masterKey, peerRole, sid))
                            {
                                ns.Dispose();
                                accepted.Dispose();
                                return;
                            }

                            byte[] myHello = AuxBulkTcpCrypto.BuildHello(masterKey, myRole, sid);
                            await ns.WriteAsync(myHello, hsCts.Token).ConfigureAwait(false);

                            var secure = new AuxBulkTcpCrypto.SecureFrameStream(ns, masterKey, isOfferer);
                            var remoteEp = accepted.RemoteEndPoint as IPEndPoint ?? new IPEndPoint(IPAddress.Loopback, 0);
                            var lane = new BulkTcpLane(accepted, ns, secure, remoteEp);
                            _allBulkTcpLanes.Add(lane);

                            if (serveIncomingSegments)
                            {
                                await ServeIncomingBulkTcpLaneAsync(lane, ct).ConfigureAwait(false);
                            }
                            else
                            {
                                lock (_bulkTcpLock)
                                {
                                    _bulkTcpWinningPeerEp ??= remoteEp;
                                    _bulkTcpNegotiated = true;
                                }
                                if (_firstBulkLaneTcs?.TrySetResult(lane) != true)
                                {
                                    _idleBulkTcpLanes.Enqueue(lane);
                                }
                            }
                        }
                        catch
                        {
                            try { accepted.Dispose(); } catch { }
                        }
                    }, ct);
                }
            }, ct);
        }
    }

    private async Task<BulkTcpLane?> DialAndHandshakeBulkTcpAsync(
        IPAddress ip,
        int port,
        string sid,
        byte[] masterKey,
        bool isOfferer,
        int bindLocalPortForSimOpen,
        int timeoutMs,
        CancellationToken ct)
    {
        Socket? sock = null;
        try
        {
            sock = new Socket(ip.AddressFamily, SocketType.Stream, ProtocolType.Tcp);
            ConfigureBulkTcpSocket(sock);
            if (bindLocalPortForSimOpen > 0 && ip.AddressFamily == AddressFamily.InterNetwork)
            {
                try
                {
                    sock.SetSocketOption(SocketOptionLevel.Socket, SocketOptionName.ReuseAddress, true);
                    sock.Bind(new IPEndPoint(IPAddress.Any, bindLocalPortForSimOpen));
                }
                catch
                {
                }
            }

            using var cts = CancellationTokenSource.CreateLinkedTokenSource(ct);
            cts.CancelAfter(timeoutMs);
            await sock.ConnectAsync(new IPEndPoint(ip, port), cts.Token).ConfigureAwait(false);

            var ns = new NetworkStream(sock, ownsSocket: false);
            byte myRole = isOfferer ? AuxBulkTcpCrypto.RoleOfferer : AuxBulkTcpCrypto.RoleAccepter;
            byte peerRole = isOfferer ? AuxBulkTcpCrypto.RoleAccepter : AuxBulkTcpCrypto.RoleOfferer;

            byte[] myHello = AuxBulkTcpCrypto.BuildHello(masterKey, myRole, sid);
            await ns.WriteAsync(myHello, cts.Token).ConfigureAwait(false);

            byte[] peerHello = new byte[AuxBulkTcpCrypto.HelloPacketSize];
            if (!await AuxBulkTcpCrypto.SecureFrameStream.ReadExactOrEofAsync(ns, peerHello, cts.Token).ConfigureAwait(false) ||
                !AuxBulkTcpCrypto.VerifyHello(peerHello, masterKey, peerRole, sid))
            {
                ns.Dispose();
                sock.Dispose();
                return null;
            }

            var secure = new AuxBulkTcpCrypto.SecureFrameStream(ns, masterKey, isOfferer);
            var lane = new BulkTcpLane(sock, ns, secure, new IPEndPoint(ip, port));
            _allBulkTcpLanes.Add(lane);
            return lane;
        }
        catch
        {
            try { sock?.Dispose(); } catch { }
            return null;
        }
    }

    private static int BulkTcpCandidateStaggerMs(string kind) => kind switch
    {
        "lan4" => 0,
        "loopback" => 20,
        "ts4" or "ts6" => 35,
        "pub6" => 70,
        _ => 110
    };

    private async Task<BulkTcpLane?> RaceBulkTcpCandidatesAsync(
        List<BulkTcpCandidate> peerCands,
        string sid,
        byte[] masterKey,
        bool isOfferer,
        int localSimOpenPort,
        int timeoutMs,
        CancellationToken ct)
    {
        if (peerCands.Count == 0) return null;
        using var raceCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
        raceCts.CancelAfter(timeoutMs);
        var winner = new TaskCompletionSource<BulkTcpLane?>(TaskCreationOptions.RunContinuationsAsynchronously);

        var ordered = peerCands
            .OrderBy(c => BulkTcpCandidateStaggerMs(c.Kind))
            .Take(10)
            .ToList();

        var dialTasks = ordered.Select(cand => Task.Run(async () =>
        {
            if (!IPAddress.TryParse(cand.Ip, out var ip)) return;
            int delay = BulkTcpCandidateStaggerMs(cand.Kind);
            if (delay > 0)
            {
                try { await Task.Delay(delay, raceCts.Token).ConfigureAwait(false); }
                catch { return; }
            }
            if (winner.Task.IsCompleted || raceCts.IsCancellationRequested) return;

            int simOpenPort = cand.Kind is "upnp4" or "pub4" or "srflx4" ? localSimOpenPort : 0;
            var lane = await DialAndHandshakeBulkTcpAsync(
                ip, cand.Port, sid, masterKey, isOfferer, simOpenPort, Math.Max(350, timeoutMs - delay), raceCts.Token).ConfigureAwait(false);
            if (lane != null)
            {
                if (winner.TrySetResult(lane))
                {
                    try { raceCts.Cancel(); } catch { }
                }
                else
                {
                    // Extra winning socket goes cleanly into idle pool if space remains
                    if (_idleBulkTcpLanes.Count < BulkTcpMaxStandaloneLanes)
                    {
                        _idleBulkTcpLanes.Enqueue(lane);
                    }
                    else
                    {
                        lane.Dispose();
                    }
                }
            }
        })).ToList();

        _ = Task.WhenAll(dialTasks).ContinueWith(_ => winner.TrySetResult(null), TaskScheduler.Default);

        try
        {
            var timeoutTask = Task.Delay(timeoutMs, ct);
            var done = await Task.WhenAny(winner.Task, timeoutTask).ConfigureAwait(false);
            if (done == winner.Task)
            {
                return await winner.Task.ConfigureAwait(false);
            }
        }
        catch
        {
        }
        try { raceCts.Cancel(); } catch { }
        return null;
    }

    private bool HandleBulkTcpControlMessage(FileControlEnvelope env)
    {
        if (env.Op == "bulk_tcp_offer" && env.Bulk != null &&
            !string.IsNullOrWhiteSpace(env.Bulk.SessionId) &&
            !string.IsNullOrWhiteSpace(env.Bulk.KeyBase64))
        {
            _ = Task.Run(() => HandleIncomingBulkTcpOffer(env.ReqId, env.Bulk));
            return true;
        }

        if (env.Op == "bulk_tcp_accept" && env.Bulk != null)
        {
            TaskCompletionSource<BulkTcpOfferPayload?>? tcs;
            lock (_bulkTcpLock)
            {
                tcs = _pendingBulkAcceptTcs;
            }
            tcs?.TrySetResult(env.Bulk);
            return true;
        }

        return false;
    }

    private void HandleIncomingBulkTcpOffer(string? reqId, BulkTcpOfferPayload offer)
    {
        if (_disposed) return;
        byte[] key;
        try
        {
            key = Convert.FromBase64String(offer.KeyBase64 ?? string.Empty);
            if (key.Length != 32) return;
        }
        catch
        {
            return;
        }

        List<Socket> listeners;
        List<BulkTcpCandidate> localCands;
        CancellationToken ct;
        lock (_bulkTcpLock)
        {
            if (_disposed) return;
            _bulkTcpCts ??= CancellationTokenSource.CreateLinkedTokenSource(_disposeCts.Token);
            ct = _bulkTcpCts.Token;
            (listeners, localCands) = StartBulkTcpListeners();
            _bulkTcpListeners.AddRange(listeners);
        }

        if (listeners.Count == 0) return;

        // Accept incoming Bulk TCP lanes from the sender and serve direct segments straight to disk
        StartAcceptLoops(listeners, offer.SessionId, key, isOfferer: false, serveIncomingSegments: true, ct);

        SendFileControlJson(JsonSerializer.Serialize(new FileControlEnvelope
        {
            Op = "bulk_tcp_accept",
            ReqId = reqId,
            Bulk = new BulkTcpOfferPayload
            {
                Version = 1,
                SessionId = offer.SessionId,
                Candidates = localCands
            }
        }, FileBrowserJsonOpts));

        // Also attempt fastp2p-style reverse/simultaneous-open dial to the offerer's public/UPnP/LAN endpoints
        // if an accepted connection hasn't arrived within 150ms (enables Cone<->Cone TCP simultaneous open!).
        _ = Task.Run(async () =>
        {
            try
            {
                await Task.Delay(150, ct).ConfigureAwait(false);
                if (ct.IsCancellationRequested || _disposed) return;
                int localV4Port = listeners.FirstOrDefault(s => s.AddressFamily == AddressFamily.InterNetwork) is { LocalEndPoint: IPEndPoint lep }
                    ? lep.Port : 0;
                var revLane = await RaceBulkTcpCandidatesAsync(
                    offer.Candidates, offer.SessionId, key, isOfferer: false, localV4Port, 700, ct).ConfigureAwait(false);
                if (revLane != null)
                {
                    await ServeIncomingBulkTcpLaneAsync(revLane, ct).ConfigureAwait(false);
                }
            }
            catch
            {
            }
        }, ct);
    }

    private async Task<BulkTcpLane?> AcquireBulkTcpSenderLaneAsync(CancellationToken ct)
    {
        if (_disposed) return null;

        while (_idleBulkTcpLanes.TryDequeue(out var cached))
        {
            if (cached.IsAlive) return cached;
            cached.Dispose();
        }

        // If previously failed within the last 15s (e.g., strict NAT4 or legacy peer), skip directly to KCP!
        if (_bulkTcpFailed && Environment.TickCount64 - Volatile.Read(ref _bulkTcpFailedAtMs) < 15000)
        {
            return null;
        }

        // If already negotiated and we know the peer's winning TCP endpoint, open an extra parallel lane fast!
        IPEndPoint? fastEp;
        string? existingSid;
        byte[]? existingKey;
        lock (_bulkTcpLock)
        {
            fastEp = _bulkTcpNegotiated && !_bulkTcpFailed ? _bulkTcpWinningPeerEp : null;
            existingSid = _bulkTcpSessionId;
            existingKey = _bulkTcpMasterKey;
        }
        if (fastEp != null && existingSid != null && existingKey != null)
        {
            var extra = await DialAndHandshakeBulkTcpAsync(
                fastEp.Address, fastEp.Port, existingSid, existingKey, isOfferer: true,
                bindLocalPortForSimOpen: 0, timeoutMs: 650, ct).ConfigureAwait(false);
            if (extra != null) return extra;
        }

        await _bulkTcpEnsureGate.WaitAsync(ct).ConfigureAwait(false);
        try
        {
            while (_idleBulkTcpLanes.TryDequeue(out var cached))
            {
                if (cached.IsAlive) return cached;
                cached.Dispose();
            }

            if (_bulkTcpFailed && Environment.TickCount64 - Volatile.Read(ref _bulkTcpFailedAtMs) < 15000)
            {
                return null;
            }

            if (_bulkTcpNegotiated && _bulkTcpWinningPeerEp != null && _bulkTcpSessionId != null && _bulkTcpMasterKey != null)
            {
                return await DialAndHandshakeBulkTcpAsync(
                    _bulkTcpWinningPeerEp.Address, _bulkTcpWinningPeerEp.Port, _bulkTcpSessionId, _bulkTcpMasterKey,
                    isOfferer: true, bindLocalPortForSimOpen: 0, timeoutMs: 650, ct).ConfigureAwait(false);
            }

            EnsureFileControlSubscribed();
            string sid = Guid.NewGuid().ToString("N")[..16];
            byte[] key = RandomNumberGenerator.GetBytes(32);
            var acceptTcs = new TaskCompletionSource<BulkTcpOfferPayload?>(TaskCreationOptions.RunContinuationsAsynchronously);
            var firstLaneTcs = new TaskCompletionSource<BulkTcpLane?>(TaskCreationOptions.RunContinuationsAsynchronously);

            List<Socket> listeners;
            List<BulkTcpCandidate> localCands;
            CancellationToken bulkCt;
            lock (_bulkTcpLock)
            {
                _bulkTcpCts ??= CancellationTokenSource.CreateLinkedTokenSource(_disposeCts.Token);
                bulkCt = _bulkTcpCts.Token;
                _bulkTcpSessionId = sid;
                _bulkTcpMasterKey = key;
                _pendingBulkAcceptTcs = acceptTcs;
                _firstBulkLaneTcs = firstLaneTcs;
                (listeners, localCands) = StartBulkTcpListeners();
                _bulkTcpListeners.AddRange(listeners);
            }

            if (listeners.Count > 0)
            {
                StartAcceptLoops(listeners, sid, key, isOfferer: true, serveIncomingSegments: false, bulkCt);
            }

            string reqId = $"btcp_{Guid.NewGuid():N}"[..16];
            SendFileControlJson(JsonSerializer.Serialize(new FileControlEnvelope
            {
                Op = "bulk_tcp_offer",
                ReqId = reqId,
                Bulk = new BulkTcpOfferPayload
                {
                    Version = 1,
                    SessionId = sid,
                    KeyBase64 = Convert.ToBase64String(key),
                    Candidates = localCands
                }
            }, FileBrowserJsonOpts));

            // Wait up to 450ms for peer's bulk_tcp_accept (legacy peers ignore it and fall back cleanly!)
            var acceptWait = await Task.WhenAny(acceptTcs.Task, Task.Delay(450, bulkCt)).ConfigureAwait(false);
            BulkTcpOfferPayload? acceptPayload = acceptWait == acceptTcs.Task ? await acceptTcs.Task.ConfigureAwait(false) : null;
            if (acceptPayload == null || acceptPayload.Candidates.Count == 0)
            {
                _bulkTcpFailed = true;
                Volatile.Write(ref _bulkTcpFailedAtMs, Environment.TickCount64);
                _log?.Info("FastP2P Bulk TCP not accepted by peer (legacy peer or timeout); using KCP conv=2");
                return null;
            }

            int localV4Port = listeners.FirstOrDefault(s => s.AddressFamily == AddressFamily.InterNetwork) is { LocalEndPoint: IPEndPoint lep }
                ? lep.Port : 0;

            var dialTask = RaceBulkTcpCandidatesAsync(
                acceptPayload.Candidates, sid, key, isOfferer: true, localV4Port, BulkTcpNegotiationTimeoutMs, bulkCt);
            var raceDone = await Task.WhenAny(dialTask, firstLaneTcs.Task).ConfigureAwait(false);
            BulkTcpLane? winLane = raceDone == dialTask
                ? await dialTask.ConfigureAwait(false)
                : await firstLaneTcs.Task.ConfigureAwait(false);

            if (winLane == null)
            {
                _bulkTcpFailed = true;
                Volatile.Write(ref _bulkTcpFailedAtMs, Environment.TickCount64);
                _log?.Info("FastP2P Bulk TCP direct punch unavailable (strict NAT4); seamlessly using KCP conv=2");
                return null;
            }

            lock (_bulkTcpLock)
            {
                _bulkTcpWinningPeerEp = winLane.RemoteEndPoint;
                _bulkTcpNegotiated = true;
                _bulkTcpFailed = false;
            }
            _log?.Info($"FastP2P Direct Bulk TCP lane connected -> {winLane.RemoteEndPoint} (64KB ChaCha20+HMAC frames, 4MB buffers)");
            return winLane;
        }
        catch
        {
            _bulkTcpFailed = true;
            Volatile.Write(ref _bulkTcpFailedAtMs, Environment.TickCount64);
            return null;
        }
        finally
        {
            _bulkTcpEnsureGate.Release();
        }
    }

    private void ReturnBulkTcpLane(BulkTcpLane lane)
    {
        if (!_disposed && lane.IsAlive && _idleBulkTcpLanes.Count < BulkTcpMaxStandaloneLanes)
        {
            _idleBulkTcpLanes.Enqueue(lane);
        }
        else
        {
            lane.Dispose();
        }
    }

    private async Task<bool> TrySendDirectSegmentViaBulkTcpAsync(
        OutgoingDirectGroup group,
        DirectSegmentJob job,
        byte[] metaJson,
        int workerIndex)
    {
        // In YieldForRemoteControl mode, keep at most 1 isolated Bulk TCP lane active so router queues stay clean.
        if (workerIndex >= DesiredBulkTcpLaneCount) return false;

        BulkTcpLane? lane = await AcquireBulkTcpSenderLaneAsync(_disposeCts.Token).ConfigureAwait(false);
        if (lane == null) return false;

        bool laneHealthy = false;
        try
        {
            // 1) SegStart: [4B metaLen][metaJson]
            byte[] startBody = new byte[4 + metaJson.Length];
            BinaryPrimitives.WriteInt32LittleEndian(startBody.AsSpan(0, 4), metaJson.Length);
            Buffer.BlockCopy(metaJson, 0, startBody, 4, metaJson.Length);
            await lane.Secure.WriteFrameAsync(AuxBulkTcpCrypto.FrameSegStart, startBody, _disposeCts.Token).ConfigureAwait(false);

            // 2) Stream 64KB encrypted SegData frames straight from disk
            uint crcState = 0xFFFFFFFFu;
            if (!job.IsDirectory && job.Length > 0)
            {
                using SafeFileHandle fh = File.OpenHandle(job.SourcePath, FileMode.Open, FileAccess.Read, FileShare.ReadWrite);
                byte[] buf = new byte[AuxBulkTcpCrypto.BulkFramePayloadSize];
                long remaining = job.Length;
                long pos = job.Offset;
                long lastPausePingMs = Environment.TickCount64;

                while (remaining > 0)
                {
                    while (group.IsPaused && !group.IsCancelled && !_disposed)
                    {
                        long nowMs = Environment.TickCount64;
                        if (nowMs - lastPausePingMs >= 5000)
                        {
                            lastPausePingMs = nowMs;
                            await lane.Secure.WriteFrameAsync(AuxBulkTcpCrypto.FramePing, ReadOnlyMemory<byte>.Empty, _disposeCts.Token).ConfigureAwait(false);
                        }
                        await Task.Delay(80, _disposeCts.Token).ConfigureAwait(false);
                    }

                    if (_disposed || group.IsCancelled || group.HasError)
                    {
                        await lane.Secure.WriteFrameAsync(AuxBulkTcpCrypto.FrameSegCancel, ReadOnlyMemory<byte>.Empty, _disposeCts.Token).ConfigureAwait(false);
                        laneHealthy = true;
                        return true; // group cancellation handled by caller
                    }

                    int toRead = (int)Math.Min(buf.Length, remaining);
                    int n = RandomAccess.Read(fh, buf.AsSpan(0, toRead), pos);
                    if (n <= 0) throw new EndOfStreamException($"Unexpected EOF reading {job.RelPath}");

                    crcState = AuxBulkTcpCrypto.UpdateCrc32(crcState, buf.AsSpan(0, n));
                    await lane.Secure.WriteFrameAsync(AuxBulkTcpCrypto.FrameSegData, buf.AsMemory(0, n), _disposeCts.Token).ConfigureAwait(false);

                    pos += n;
                    remaining -= n;
                    OnDirectOutgoingBytesAcked(group.GroupId, n);
                }
            }

            // 3) SegEnd with end-to-end CRC32
            byte[] endBody = new byte[4];
            BinaryPrimitives.WriteUInt32LittleEndian(endBody, AuxBulkTcpCrypto.FinalizeCrc32(crcState));
            await lane.Secure.WriteFrameAsync(AuxBulkTcpCrypto.FrameSegEnd, endBody, _disposeCts.Token).ConfigureAwait(false);

            // 4) Wait for receiver's SegAck confirming disk flush
            while (true)
            {
                var resp = await lane.Secure.ReadFrameAsync(_disposeCts.Token).ConfigureAwait(false);
                if (resp == null) return false;
                if (resp.Value.Kind == AuxBulkTcpCrypto.FramePing) continue;
                if (resp.Value.Kind == AuxBulkTcpCrypto.FrameSegAck && resp.Value.Body.Length >= 1)
                {
                    laneHealthy = true;
                    return resp.Value.Body[0] == 1;
                }
                return false;
            }
        }
        catch (Exception ex)
        {
            _log?.Info($"FastP2P Bulk TCP segment fallback to KCP ({job.RelPath}): {ex.Message}");
            return false;
        }
        finally
        {
            if (laneHealthy)
            {
                ReturnBulkTcpLane(lane);
            }
            else
            {
                lane.Dispose();
            }
        }
    }

    private async Task ServeIncomingBulkTcpLaneAsync(BulkTcpLane lane, CancellationToken ct)
    {
        IncomingDirectGroup? activeGroup = null;
        IncomingDirectFileState? activeFile = null;
        DirectSegmentMetadata? activeMeta = null;
        long writePos = 0;
        long segWritten = 0;
        uint crcState = 0xFFFFFFFFu;

        void ReleaseActiveSegment(bool decrementThread)
        {
            if (decrementThread && activeGroup != null)
            {
                activeGroup.DecrementActiveThreads();
            }
            activeGroup = null;
            activeFile = null;
            activeMeta = null;
            writePos = 0;
            segWritten = 0;
            crcState = 0xFFFFFFFFu;
        }

        try
        {
            while (!ct.IsCancellationRequested && !_disposed)
            {
                var frame = await lane.Secure.ReadFrameAsync(ct).ConfigureAwait(false);
                if (frame == null) break;

                byte kind = frame.Value.Kind;
                byte[] body = frame.Value.Body;

                if (kind == AuxBulkTcpCrypto.FramePing)
                {
                    await lane.Secure.WriteFrameAsync(AuxBulkTcpCrypto.FramePing, ReadOnlyMemory<byte>.Empty, ct).ConfigureAwait(false);
                    continue;
                }

                if (kind == AuxBulkTcpCrypto.FrameSegStart)
                {
                    ReleaseActiveSegment(decrementThread: true);
                    if (body.Length < 4) break;
                    int metaLen = BinaryPrimitives.ReadInt32LittleEndian(body.AsSpan(0, 4));
                    if (metaLen <= 0 || 4 + metaLen > body.Length) break;

                    var meta = JsonSerializer.Deserialize<DirectSegmentMetadata>(body.AsSpan(4, metaLen));
                    if (meta == null || string.IsNullOrWhiteSpace(meta.GroupId) || string.IsNullOrWhiteSpace(meta.RelPath))
                        break;

                    // Enforce host permission policy identically to KCP FileSegment path
                    if (ValidateIncomingTransfer != null &&
                        ValidateIncomingTransfer(AuxTransferType.FileSegment, Math.Max(0, meta.Length)) != AuxTransferRejectReason.None)
                    {
                        byte[] nack = new byte[9];
                        nack[0] = 0;
                        await lane.Secure.WriteFrameAsync(AuxBulkTcpCrypto.FrameSegAck, nack, ct).ConfigureAwait(false);
                        continue;
                    }

                    activeMeta = meta;
                    activeGroup = GetOrCreateIncomingDirectGroup(meta);
                    activeGroup.IncrementActiveThreads();
                    writePos = meta.Offset;
                    segWritten = 0;
                    crcState = 0xFFFFFFFFu;

                    if (meta.IsDirectory)
                    {
                        string dirPath = activeGroup.ResolveSafePath(meta.RelPath);
                        Directory.CreateDirectory(dirPath);
                    }
                    else
                    {
                        activeFile = activeGroup.GetOrCreateFileState(meta.RelPath, meta.FileSize, Math.Max(1, meta.SegCount));
                    }
                    continue;
                }

                if (kind == AuxBulkTcpCrypto.FrameSegData)
                {
                    if (activeMeta == null || activeGroup == null) break;
                    if (!activeMeta.IsDirectory && activeFile != null && body.Length > 0)
                    {
                        activeFile.WriteAt(writePos, body);
                        writePos += body.Length;
                        segWritten += body.Length;
                        crcState = AuxBulkTcpCrypto.UpdateCrc32(crcState, body);
                        if (activeGroup.AddReceivedBytes(body.Length))
                        {
                            RaiseDirectTransferUpdate(activeGroup.ToSnapshot());
                        }
                    }
                    continue;
                }

                if (kind == AuxBulkTcpCrypto.FrameSegCancel)
                {
                    if (activeGroup != null)
                    {
                        activeGroup.CancelAndCleanup();
                        RaiseDirectTransferUpdate(activeGroup.ToSnapshot());
                    }
                    ReleaseActiveSegment(decrementThread: true);
                    continue;
                }

                if (kind == AuxBulkTcpCrypto.FrameSegEnd)
                {
                    if (activeMeta == null || activeGroup == null || body.Length < 4) break;
                    uint expectedCrc = BinaryPrimitives.ReadUInt32LittleEndian(body.AsSpan(0, 4));
                    uint actualCrc = AuxBulkTcpCrypto.FinalizeCrc32(crcState);
                    bool crcOk = expectedCrc == actualCrc &&
                                 (activeMeta.IsDirectory || segWritten == activeMeta.Length);

                    byte[] ack = new byte[9];
                    ack[0] = crcOk ? (byte)1 : (byte)0;
                    BinaryPrimitives.WriteUInt64LittleEndian(ack.AsSpan(1, 8), (ulong)Math.Max(0, segWritten));
                    await lane.Secure.WriteFrameAsync(AuxBulkTcpCrypto.FrameSegAck, ack, ct).ConfigureAwait(false);

                    if (crcOk)
                    {
                        if (activeMeta.IsDirectory)
                        {
                            if (activeGroup.NotifyEmptyDirOrZeroFile(true))
                            {
                                RaiseDirectTransferUpdate(activeGroup.ToSnapshot());
                            }
                        }
                        else if (activeFile != null && activeFile.MarkSegmentComplete())
                        {
                            if (activeGroup.NotifyFileCompleted(activeMeta.RelPath))
                            {
                                RaiseDirectTransferUpdate(activeGroup.ToSnapshot());
                            }
                        }
                        else
                        {
                            RaiseDirectTransferUpdate(activeGroup.ToSnapshot());
                        }

                        var snap = activeGroup.ToSnapshot();
                        if (snap.Status == DirectTransferStatus.Completed)
                        {
                            try
                            {
                                FilesReceived?.Invoke([snap.SavedPath ?? activeGroup.RootDir], snap.TotalFiles, snap.TotalBytes);
                            }
                            catch
                            {
                            }
                        }
                    }

                    ReleaseActiveSegment(decrementThread: true);
                }
            }
        }
        catch
        {
        }
        finally
        {
            ReleaseActiveSegment(decrementThread: true);
            lane.Dispose();
        }
    }

    private void DisposeBulkTcp()
    {
        try { _bulkTcpCts?.Cancel(); } catch { }
        lock (_bulkTcpLock)
        {
            _pendingBulkAcceptTcs?.TrySetResult(null);
            _firstBulkLaneTcs?.TrySetResult(null);
            foreach (var l in _bulkTcpListeners)
            {
                try { l.Dispose(); } catch { }
            }
            _bulkTcpListeners.Clear();
            if (_bulkTcpMasterKey != null)
            {
                CryptographicOperations.ZeroMemory(_bulkTcpMasterKey);
                _bulkTcpMasterKey = null;
            }
        }
        while (_idleBulkTcpLanes.TryDequeue(out var idle))
        {
            idle.Dispose();
        }
        while (_allBulkTcpLanes.TryTake(out var lane))
        {
            lane.Dispose();
        }
        try { _bulkTcpCts?.Dispose(); } catch { }
        try { _bulkTcpEnsureGate.Dispose(); } catch { }
    }
}
