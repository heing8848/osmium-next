using System.Collections.Concurrent;
using System.Diagnostics;
using System.Net;
using System.Net.NetworkInformation;
using System.Net.Sockets;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using Osmium.Core.Models;

namespace Osmium.Core.Network;

public sealed record DirectSameAccountIdentity(
    string UserId,
    string Email,
    string Username,
    IReadOnlyList<string> KnownDeviceIds);

public sealed record DirectPeerConnectResult(
    bool Success,
    string PeerIp = "",
    int PeerPort = 0,
    string MatchedDeviceId = "",
    string MatchedDeviceName = "");

public sealed record DirectIncomingNotification(
    string RequestId,
    string SenderDeviceId,
    string SenderDeviceName,
    string RemoteIp,
    bool SameAccountVerified,
    string PayloadJson);

public sealed record DirectNotifyAckResult(
    bool Delivered,
    string Reason);

public sealed record DirectNotifyBroadcastResult(
    int DeliveredCount,
    int AttemptedCount,
    IReadOnlyList<string> DeliveredDeviceIds,
    IReadOnlyList<string> DeliveredDeviceNames,
    IReadOnlyList<string> FailureReasons);

public sealed record DirectDiscoveredPeer(
    string DeviceId,
    string DeviceName,
    string OsVersion,
    bool AllowRemote,
    string Ip,
    int TcpPort,
    bool SameAccountVerified);

public sealed partial class SignalingClient
{
    public const int DefaultDirectPeerPort = 47991;

    private sealed class DirectPeerSession : IDisposable
    {
        public required string SessionId { get; init; }
        public required bool IsHostSide { get; init; }
        public required TcpClient Tcp { get; init; }
        public required StreamReader Reader { get; init; }
        public required StreamWriter Writer { get; init; }
        public required string PeerIp { get; init; }
        public string PeerDeviceId { get; set; } = string.Empty;
        public string PeerDeviceName { get; set; } = string.Empty;
        public bool SameAccountRequested { get; set; }
        public bool SameAccountVerified { get; set; }
        public string ProofNonce { get; set; } = string.Empty;
        public string ClientCandidatesJson { get; set; } = "[]";
        public string ClientAudioCandidatesJson { get; set; } = "[]";
        public string HostCandidatesJson { get; set; } = "[]";
        public string HostAudioCandidatesJson { get; set; } = "[]";
        public bool BridgeReadySent { get; set; }
        public bool HostConfirmed { get; set; }
        public bool ClientConfirmed { get; set; }
        public bool EstablishedEmitted { get; set; }
        public SemaphoreSlim WriteLock { get; } = new(1, 1);
        private int _disposed;

        public async Task<bool> SendLineAsync(object payload, CancellationToken ct = default)
        {
            if (Volatile.Read(ref _disposed) != 0) return false;
            string line = JsonSerializer.Serialize(payload);
            bool acquired = false;
            try
            {
                using var timeoutCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
                timeoutCts.CancelAfter(TimeSpan.FromSeconds(5));
                await WriteLock.WaitAsync(timeoutCts.Token);
                acquired = true;
                if (Volatile.Read(ref _disposed) != 0) return false;
                await Writer.WriteLineAsync(line.AsMemory(), timeoutCts.Token);
                await Writer.FlushAsync(timeoutCts.Token);
                return true;
            }
            catch
            {
                return false;
            }
            finally
            {
                if (acquired)
                {
                    try { WriteLock.Release(); } catch { }
                }
            }
        }

        public void Dispose()
        {
            if (Interlocked.Exchange(ref _disposed, 1) != 0) return;
            try { Writer.Dispose(); } catch { }
            try { Reader.Dispose(); } catch { }
            try { Tcp.Dispose(); } catch { }
            try { WriteLock.Dispose(); } catch { }
        }
    }

    private sealed class PersistedDirectEndpointEntry
    {
        public List<string> Endpoints { get; set; } = [];
        public long UpdatedAtUnixMs { get; set; }
    }

    private readonly ConcurrentDictionary<string, DirectPeerSession> _directSessions =
        new(StringComparer.OrdinalIgnoreCase);

    private readonly object _directListenerLock = new();
    private TcpListener? _directTcpListener;
    private UdpClient? _directUdpListener;
    private CancellationTokenSource? _directListenerCts;
    private int _directListenerRetryScheduled;

    private readonly object _directCacheLock = new();
    private string _directEndpointCachePath = string.Empty;
    private Dictionary<string, PersistedDirectEndpointEntry> _directEndpointCache =
        new(StringComparer.OrdinalIgnoreCase);

    private sealed record TailscalePeerInfo(
        string Ip,
        string HostName,
        string DnsLabel,
        string Os,
        bool Online,
        bool Active);

    private readonly object _tailscalePeerCacheLock = new();
    private long _tailscalePeerCacheMs;
    private List<TailscalePeerInfo> _tailscalePeerCache = [];

    public int DirectPeerListenPort { get; set; } = DefaultDirectPeerPort;
    public int ActiveDirectPeerPort { get; private set; }
    public Func<DirectSameAccountIdentity?>? DirectSameAccountProvider { get; set; }
    public Func<DirectIncomingNotification, DirectNotifyAckResult>? DirectNotificationHandler { get; set; }
    public Func<string, Task<string>>? DirectAgentRpcHandler { get; set; }
    public Func<long, string>? DirectNotifySyncHandler { get; set; }
    public event Action<DirectDiscoveredPeer>? DirectSameAccountPeerDiscovered;

    private List<object> BuildKnownDirectPeerGossipList(string excludeDeviceId)
    {
        var list = new List<object>();
        lock (_directCacheLock)
        {
            foreach (var kv in _directEndpointCache)
            {
                if (string.IsNullOrWhiteSpace(kv.Key) ||
                    string.Equals(kv.Key, excludeDeviceId, StringComparison.OrdinalIgnoreCase) ||
                    string.Equals(kv.Key, DeviceIdentity.NormalizeDeviceId(_deviceId), StringComparison.OrdinalIgnoreCase))
                {
                    continue;
                }
                var ips = kv.Value.Endpoints.Where(IsDirectCacheableAddress).Take(4).ToArray();
                if (ips.Length > 0)
                {
                    list.Add(new { deviceId = kv.Key, ips });
                }
                if (list.Count >= 16) break;
            }
        }
        return list;
    }

    public IReadOnlyList<string> GetAllCachedDirectPeerIps()
    {
        var ips = new List<string>();
        var seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        lock (_directCacheLock)
        {
            foreach (var entry in _directEndpointCache.Values)
            {
                foreach (string ip in entry.Endpoints)
                {
                    if (!string.IsNullOrWhiteSpace(ip) && seen.Add(ip))
                    {
                        ips.Add(ip);
                    }
                }
            }
        }
        return ips;
    }

    public bool IsDirectSession(string? sessionId) =>
        !string.IsNullOrWhiteSpace(sessionId) && _directSessions.ContainsKey(sessionId);

    public bool IsUpstreamGatewayError =>
        !string.IsNullOrWhiteSpace(LastError) &&
        (LastError.Contains("'429'", StringComparison.Ordinal) ||
         LastError.Contains("429", StringComparison.Ordinal) ||
         LastError.Contains("'502'", StringComparison.Ordinal) ||
         LastError.Contains("502", StringComparison.Ordinal) ||
         LastError.Contains("'503'", StringComparison.Ordinal) ||
         LastError.Contains("503", StringComparison.Ordinal) ||
         LastError.Contains("'504'", StringComparison.Ordinal) ||
         LastError.Contains("504", StringComparison.Ordinal));

    public void ConfigureDirectPeerStore(string dataDirectory)
    {
        if (string.IsNullOrWhiteSpace(dataDirectory)) return;
        lock (_directCacheLock)
        {
            try
            {
                Directory.CreateDirectory(dataDirectory);
                _directEndpointCachePath = Path.Combine(dataDirectory, "peer_direct_endpoints.json");
                if (File.Exists(_directEndpointCachePath))
                {
                    string json = File.ReadAllText(_directEndpointCachePath);
                    var loaded = JsonSerializer.Deserialize<Dictionary<string, PersistedDirectEndpointEntry>>(json, JsonOpts);
                    if (loaded != null)
                    {
                        _directEndpointCache = new Dictionary<string, PersistedDirectEndpointEntry>(
                            loaded, StringComparer.OrdinalIgnoreCase);
                    }
                }
            }
            catch (Exception ex)
            {
                _log.Warn($"DirectPeerSignaling: failed to load endpoint cache: {ex.Message}");
            }
        }
    }

    public void RecordDirectPeerEndpoint(string? deviceId, string? endpointOrIp)
    {
        string normId = DeviceIdentity.NormalizeDeviceId(deviceId);
        if (normId.Length < 6 || string.IsNullOrWhiteSpace(endpointOrIp)) return;
        if (!TryExtractIpAddress(endpointOrIp, out string ip) || !IsDirectCacheableAddress(ip)) return;

        lock (_directCacheLock)
        {
            if (!_directEndpointCache.TryGetValue(normId, out var entry))
            {
                entry = new PersistedDirectEndpointEntry();
                _directEndpointCache[normId] = entry;
            }

            entry.Endpoints.RemoveAll(e => string.Equals(e, ip, StringComparison.OrdinalIgnoreCase));
            entry.Endpoints.Insert(0, ip);
            if (entry.Endpoints.Count > 6)
            {
                entry.Endpoints.RemoveRange(6, entry.Endpoints.Count - 6);
            }

            entry.UpdatedAtUnixMs = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
            SaveDirectEndpointCacheLocked();
        }
    }

    public IReadOnlyList<string> GetCachedDirectPeerIps(string? deviceId)
    {
        string normId = DeviceIdentity.NormalizeDeviceId(deviceId);
        if (string.IsNullOrEmpty(normId)) return [];
        lock (_directCacheLock)
        {
            return _directEndpointCache.TryGetValue(normId, out var entry)
                ? entry.Endpoints.ToList()
                : [];
        }
    }

    private void SaveDirectEndpointCacheLocked()
    {
        if (string.IsNullOrWhiteSpace(_directEndpointCachePath)) return;
        try
        {
            string tmp = _directEndpointCachePath + ".tmp";
            string json = JsonSerializer.Serialize(_directEndpointCache, new JsonSerializerOptions { WriteIndented = true });
            File.WriteAllText(tmp, json);
            File.Move(tmp, _directEndpointCachePath, overwrite: true);

            string serviceProfileDir = Osmium.Core.Services.ServiceAutoStartHelper.GetServiceProfileDirectory();
            string? currentDir = Path.GetDirectoryName(_directEndpointCachePath);
            if (!string.IsNullOrWhiteSpace(currentDir) &&
                !string.Equals(
                    Path.GetFullPath(currentDir).TrimEnd('\\', '/'),
                    Path.GetFullPath(serviceProfileDir).TrimEnd('\\', '/'),
                    StringComparison.OrdinalIgnoreCase))
            {
                Osmium.Core.Services.ServiceAutoStartHelper.SyncProfileFileToService(
                    _directEndpointCachePath, "peer_direct_endpoints.json");
            }
        }
        catch
        {
        }
    }

    public void StartDirectPeerListener(bool enableUdpDiscovery = true)
    {
        if (Volatile.Read(ref _disposed) != 0) return;
        bool scheduleRetry = false;
        lock (_directListenerLock)
        {
            if (_directTcpListener != null) return;
            int port = DirectPeerListenPort is > 0 and <= 65535 ? DirectPeerListenPort : DefaultDirectPeerPort;
            var cts = new CancellationTokenSource();
            try
            {
                TcpListener tcp;
                try
                {
                    // Prefer dual-stack IPv6Any so both IPv4 (100.x / LAN) and Tailscale IPv6 (fd7a::) connect.
                    tcp = TcpListener.Create(port);
                    tcp.Server.SetSocketOption(SocketOptionLevel.Socket, SocketOptionName.ReuseAddress, true);
                    tcp.Start(16);
                }
                catch
                {
                    tcp = new TcpListener(IPAddress.Any, port);
                    tcp.Server.SetSocketOption(SocketOptionLevel.Socket, SocketOptionName.ReuseAddress, true);
                    tcp.Start(16);
                }

                _directTcpListener = tcp;
                _directListenerCts = cts;
                ActiveDirectPeerPort = ((IPEndPoint)tcp.LocalEndpoint).Port;
                _ = Task.Run(() => DirectTcpAcceptLoopAsync(tcp, cts.Token));
                _log.Info($"DirectPeerSignaling: listening on TCP {ActiveDirectPeerPort} (zero-server LAN/Tailscale fallback ready)");
            }
            catch (SocketException ex)
            {
                cts.Dispose();
                _log.Warn($"DirectPeerSignaling: TCP {port} unavailable ({ex.SocketErrorCode}); will retry in background");
                if (ex.SocketErrorCode == SocketError.AddressAlreadyInUse)
                {
                    scheduleRetry = true;
                }
                else
                {
                    return;
                }
            }
            catch (Exception ex)
            {
                cts.Dispose();
                _log.Warn($"DirectPeerSignaling: failed to start TCP listener on {port}: {ex.Message}");
                return;
            }

            if (!scheduleRetry && enableUdpDiscovery)
            {
                try
                {
                    var udp = new UdpClient();
                    udp.Client.SetSocketOption(SocketOptionLevel.Socket, SocketOptionName.ReuseAddress, true);
                    udp.Client.Bind(new IPEndPoint(IPAddress.Any, ActiveDirectPeerPort));
                    _directUdpListener = udp;
                    _ = Task.Run(() => DirectUdpDiscoveryLoopAsync(udp, cts.Token));
                }
                catch (Exception ex)
                {
                    _log.Info($"DirectPeerSignaling: UDP {ActiveDirectPeerPort} LAN discovery skipped ({ex.Message})");
                }
            }
        }

        if (scheduleRetry && Interlocked.CompareExchange(ref _directListenerRetryScheduled, 1, 0) == 0)
        {
            _ = Task.Run(async () =>
            {
                try
                {
                    for (int attempt = 1; attempt <= 15 && Volatile.Read(ref _disposed) == 0; attempt++)
                    {
                        await Task.Delay(1000);
                        lock (_directListenerLock)
                        {
                            if (_directTcpListener != null) return;
                        }
                        StartDirectPeerListener(enableUdpDiscovery);
                        lock (_directListenerLock)
                        {
                            if (_directTcpListener != null) return;
                        }
                    }
                }
                finally
                {
                    Interlocked.Exchange(ref _directListenerRetryScheduled, 0);
                }
            });
        }
    }

    public void StopDirectPeerListener()
    {
        TcpListener? tcp;
        UdpClient? udp;
        CancellationTokenSource? cts;
        lock (_directListenerLock)
        {
            tcp = _directTcpListener;
            udp = _directUdpListener;
            cts = _directListenerCts;
            _directTcpListener = null;
            _directUdpListener = null;
            _directListenerCts = null;
            ActiveDirectPeerPort = 0;
        }

        try { cts?.Cancel(); } catch { }
        try { tcp?.Stop(); } catch { }
        try { udp?.Dispose(); } catch { }
        try { cts?.Dispose(); } catch { }

        foreach (var kv in _directSessions)
        {
            if (_directSessions.TryRemove(kv.Key, out var ds))
            {
                ds.Dispose();
            }
        }
    }

    public void CloseDirectSession(string? sessionId)
    {
        if (string.IsNullOrWhiteSpace(sessionId)) return;
        if (_directSessions.TryRemove(sessionId, out var ds))
        {
            ds.Dispose();
        }
    }

    private async Task DirectTcpAcceptLoopAsync(TcpListener listener, CancellationToken ct)
    {
        while (!ct.IsCancellationRequested)
        {
            TcpClient client;
            try
            {
                client = await listener.AcceptTcpClientAsync(ct);
            }
            catch (OperationCanceledException)
            {
                break;
            }
            catch (ObjectDisposedException)
            {
                break;
            }
            catch
            {
                await Task.Delay(200, CancellationToken.None);
                continue;
            }

            _ = Task.Run(() => HandleIncomingDirectTcpAsync(client, ct), CancellationToken.None);
        }
    }

    private async Task DirectUdpDiscoveryLoopAsync(UdpClient udp, CancellationToken ct)
    {
        while (!ct.IsCancellationRequested)
        {
            UdpReceiveResult res;
            try
            {
                res = await udp.ReceiveAsync(ct);
            }
            catch (OperationCanceledException)
            {
                break;
            }
            catch (ObjectDisposedException)
            {
                break;
            }
            catch
            {
                continue;
            }

            try
            {
                using var doc = JsonDocument.Parse(res.Buffer);
                var root = doc.RootElement;
                if (!root.TryGetProperty("type", out var tEl) ||
                    !string.Equals(tEl.GetString(), "osmium_probe", StringComparison.Ordinal))
                {
                    continue;
                }

                string target = root.TryGetProperty("targetDeviceId", out var tid) && tid.ValueKind == JsonValueKind.String
                    ? DeviceIdentity.NormalizeDeviceId(tid.GetString())
                    : string.Empty;
                string myId = DeviceIdentity.NormalizeDeviceId(_deviceId);
                if (string.IsNullOrEmpty(myId)) continue;
                if (!string.IsNullOrEmpty(target) && !string.Equals(target, myId, StringComparison.Ordinal))
                {
                    continue;
                }

                byte[] ack = Encoding.UTF8.GetBytes(JsonSerializer.Serialize(new
                {
                    type = "osmium_probe_ack",
                    deviceId = myId,
                    deviceName = _deviceName,
                    allowRemote = _allowRemote,
                    tcpPort = ActiveDirectPeerPort > 0 ? ActiveDirectPeerPort : DirectPeerListenPort
                }));
                await udp.SendAsync(ack, ack.Length, res.RemoteEndPoint);
            }
            catch
            {
            }
        }
    }

    private async Task HandleIncomingDirectTcpAsync(TcpClient tcp, CancellationToken ct)
    {
        DirectPeerSession? boundSession = null;
        bool explicitSessionEndReceived = false;
        try
        {
            tcp.NoDelay = true;
            string remoteIp = (tcp.Client.RemoteEndPoint as IPEndPoint)?.Address.MapToIPv4IfMapped().ToString()
                              ?? string.Empty;
            var stream = tcp.GetStream();
            var reader = new StreamReader(stream, new UTF8Encoding(false), leaveOpen: true);
            var writer = new StreamWriter(stream, new UTF8Encoding(false)) { AutoFlush = false, NewLine = "\n" };

            using var handshakeIdleCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
            handshakeIdleCts.CancelAfter(TimeSpan.FromSeconds(45));

            while (!ct.IsCancellationRequested)
            {
                string? line;
                try
                {
                    // Before a session is bound, enforce a 45s handshake timeout; once bound,
                    // keep the direct TCP control socket alive for the full session lifetime
                    // (never self-destruct at 120s so later session_end messages always arrive!).
                    var readToken = boundSession == null ? handshakeIdleCts.Token : ct;
                    line = await reader.ReadLineAsync(readToken);
                }
                catch
                {
                    break;
                }

                if (line == null) break;
                if (string.IsNullOrWhiteSpace(line) || line.Length > 65536) continue;

                JsonDocument doc;
                try
                {
                    doc = JsonDocument.Parse(line);
                }
                catch
                {
                    break;
                }

                using (doc)
                {
                    var root = doc.RootElement;
                    string type = root.TryGetProperty("type", out var tEl) && tEl.ValueKind == JsonValueKind.String
                        ? tEl.GetString() ?? string.Empty
                        : string.Empty;

                    if (type == "direct_probe")
                    {
                        string reqTarget = root.TryGetProperty("targetDeviceId", out var tid) &&
                                           tid.ValueKind == JsonValueKind.String
                            ? DeviceIdentity.NormalizeDeviceId(tid.GetString())
                            : string.Empty;
                        string myId = DeviceIdentity.NormalizeDeviceId(_deviceId);
                        bool match = string.IsNullOrEmpty(reqTarget) ||
                                     string.Equals(reqTarget, myId, StringComparison.Ordinal);

                        bool sameAccountVerified = false;
                        string replyProof = string.Empty;
                        string probeSenderId = DeviceIdentity.NormalizeDeviceId(
                            root.TryGetProperty("senderDeviceId", out var psId) && psId.ValueKind == JsonValueKind.String
                                ? psId.GetString()
                                : null);
                        string probeSenderName = root.TryGetProperty("senderDeviceName", out var psName) &&
                                                 psName.ValueKind == JsonValueKind.String
                            ? psName.GetString() ?? string.Empty
                            : string.Empty;
                        string probeSenderOs = root.TryGetProperty("senderOsVersion", out var psOs) &&
                                               psOs.ValueKind == JsonValueKind.String
                            ? psOs.GetString() ?? string.Empty
                            : string.Empty;
                        bool probeSenderAllowRemote = !root.TryGetProperty("senderAllowRemote", out var psAr) ||
                                                      psAr.ValueKind != JsonValueKind.False;
                        string probeUserId = root.TryGetProperty("probeUserId", out var puEl) &&
                                             puEl.ValueKind == JsonValueKind.String
                            ? puEl.GetString() ?? string.Empty
                            : string.Empty;
                        string probeNonce = root.TryGetProperty("probeNonce", out var pnEl) &&
                                            pnEl.ValueKind == JsonValueKind.String
                            ? pnEl.GetString() ?? string.Empty
                            : string.Empty;
                        string probeProof = root.TryGetProperty("probeProof", out var ppEl) &&
                                            ppEl.ValueKind == JsonValueKind.String
                            ? ppEl.GetString() ?? string.Empty
                            : string.Empty;

                        var acc = DirectSameAccountProvider?.Invoke();
                        if (acc != null &&
                            !string.IsNullOrWhiteSpace(acc.UserId) &&
                            !string.IsNullOrWhiteSpace(acc.Email) &&
                            !string.IsNullOrWhiteSpace(probeUserId) &&
                            !string.IsNullOrWhiteSpace(probeNonce) &&
                            !string.IsNullOrWhiteSpace(probeProof) &&
                            !string.IsNullOrEmpty(probeSenderId) &&
                            string.Equals(acc.UserId.Trim(), probeUserId.Trim(), StringComparison.OrdinalIgnoreCase) &&
                            IsDirectCacheableAddress(remoteIp))
                        {
                            string expected = ComputeDirectProbeProof(acc.UserId, acc.Email, probeSenderId, probeNonce);
                            try
                            {
                                byte[] gotBytes = Convert.FromBase64String(probeProof);
                                byte[] expBytes = Convert.FromBase64String(expected);
                                if (gotBytes.Length == expBytes.Length &&
                                    CryptographicOperations.FixedTimeEquals(gotBytes, expBytes))
                                {
                                    sameAccountVerified = true;
                                    replyProof = ComputeDirectProbeAckProof(acc.UserId, acc.Email, myId, probeNonce);
                                    if (!string.Equals(probeSenderId, myId, StringComparison.Ordinal))
                                    {
                                        RecordDirectPeerEndpoint(probeSenderId, remoteIp);
                                        var discovered = new DirectDiscoveredPeer(
                                            DeviceId: probeSenderId,
                                            DeviceName: string.IsNullOrWhiteSpace(probeSenderName) ? probeSenderId : probeSenderName,
                                            OsVersion: string.IsNullOrWhiteSpace(probeSenderOs) ? "Windows" : probeSenderOs,
                                            AllowRemote: probeSenderAllowRemote,
                                            Ip: remoteIp,
                                            TcpPort: DefaultDirectPeerPort,
                                            SameAccountVerified: true);
                                        _ = Task.Run(() => DirectSameAccountPeerDiscovered?.Invoke(discovered));
                                    }
                                }
                            }
                            catch
                            {
                            }
                        }

                        var knownPeers = sameAccountVerified ? BuildKnownDirectPeerGossipList(probeSenderId) : [];
                        string ack = JsonSerializer.Serialize(new
                        {
                            type = "direct_probe_ack",
                            match,
                            deviceId = myId,
                            deviceName = _deviceName,
                            osVersion = "Windows",
                            allowRemote = _allowRemote,
                            version = AppVersionInfo.Current,
                            tcpPort = ActiveDirectPeerPort > 0 ? ActiveDirectPeerPort : DirectPeerListenPort,
                            sameAccountVerified,
                            replyProof,
                            knownPeers
                        });
                        await writer.WriteLineAsync(ack);
                        await writer.FlushAsync();
                        if (!match) break;
                        continue;
                    }

                    if (type == "direct_agent_rpc")
                    {
                        string reqId = root.TryGetProperty("requestId", out var rEl) && rEl.ValueKind == JsonValueKind.String
                            ? rEl.GetString() ?? string.Empty
                            : string.Empty;
                        string senderId = DeviceIdentity.NormalizeDeviceId(
                            root.TryGetProperty("senderDeviceId", out var sEl) ? sEl.GetString() : null);
                        string claimedUid = root.TryGetProperty("userId", out var uEl) && uEl.ValueKind == JsonValueKind.String
                            ? uEl.GetString() ?? string.Empty
                            : string.Empty;
                        string proofNonce = root.TryGetProperty("proofNonce", out var pnEl) && pnEl.ValueKind == JsonValueKind.String
                            ? pnEl.GetString() ?? string.Empty
                            : string.Empty;
                        string accProof = root.TryGetProperty("accountProof", out var apEl) && apEl.ValueKind == JsonValueKind.String
                            ? apEl.GetString() ?? string.Empty
                            : string.Empty;
                        string rpcJson = root.TryGetProperty("payload", out var pEl) && pEl.ValueKind == JsonValueKind.Object
                            ? pEl.GetRawText()
                            : (root.TryGetProperty("payloadJson", out var pjEl) && pjEl.ValueKind == JsonValueKind.String
                                ? pjEl.GetString() ?? string.Empty
                                : string.Empty);

                        var (authorized, _, authReason) = VerifyDirectNotifySender(
                            reqId, senderId, claimedUid, proofNonce, accProof, remoteIp);

                        bool ok = false;
                        string respJson = string.Empty;
                        string reason = authReason;
                        if (authorized && !string.IsNullOrWhiteSpace(rpcJson))
                        {
                            if (!string.IsNullOrEmpty(senderId)) RecordDirectPeerEndpoint(senderId, remoteIp);
                            var rpcHandler = DirectAgentRpcHandler;
                            if (rpcHandler != null)
                            {
                                try
                                {
                                    respJson = await rpcHandler(rpcJson);
                                    ok = !string.IsNullOrWhiteSpace(respJson);
                                    reason = ok ? "OK" : "EMPTY_RESPONSE";
                                }
                                catch (Exception ex)
                                {
                                    reason = ex.Message;
                                }
                            }
                            else
                            {
                                reason = "NO_AGENT_HANDLER";
                            }
                        }

                        string resLine = JsonSerializer.Serialize(new
                        {
                            type = "direct_agent_rpc_res",
                            requestId = reqId,
                            ok,
                            deviceId = DeviceIdentity.NormalizeDeviceId(_deviceId),
                            deviceName = _deviceName,
                            reason,
                            payloadJson = respJson
                        });
                        await writer.WriteLineAsync(resLine);
                        await writer.FlushAsync();
                        break;
                    }

                    if (type == "direct_notify_sync")
                    {
                        string reqId = root.TryGetProperty("requestId", out var rEl) && rEl.ValueKind == JsonValueKind.String
                            ? rEl.GetString() ?? string.Empty
                            : string.Empty;
                        string senderId = DeviceIdentity.NormalizeDeviceId(
                            root.TryGetProperty("senderDeviceId", out var sEl) ? sEl.GetString() : null);
                        string claimedUid = root.TryGetProperty("userId", out var uEl) && uEl.ValueKind == JsonValueKind.String
                            ? uEl.GetString() ?? string.Empty
                            : string.Empty;
                        string proofNonce = root.TryGetProperty("proofNonce", out var pnEl) && pnEl.ValueKind == JsonValueKind.String
                            ? pnEl.GetString() ?? string.Empty
                            : string.Empty;
                        string accProof = root.TryGetProperty("accountProof", out var apEl) && apEl.ValueKind == JsonValueKind.String
                            ? apEl.GetString() ?? string.Empty
                            : string.Empty;
                        long sinceMs = root.TryGetProperty("sinceMs", out var smEl) && smEl.ValueKind == JsonValueKind.Number
                            ? smEl.GetInt64()
                            : 0;

                        var (authorized, _, authReason) = VerifyDirectNotifySender(
                            reqId, senderId, claimedUid, proofNonce, accProof, remoteIp);

                        string itemsJson = "[]";
                        if (authorized)
                        {
                            if (!string.IsNullOrEmpty(senderId)) RecordDirectPeerEndpoint(senderId, remoteIp);
                            var syncHandler = DirectNotifySyncHandler;
                            if (syncHandler != null)
                            {
                                itemsJson = syncHandler(sinceMs);
                            }
                        }

                        string resLine = JsonSerializer.Serialize(new
                        {
                            type = "direct_notify_sync_res",
                            requestId = reqId,
                            ok = authorized,
                            deviceId = DeviceIdentity.NormalizeDeviceId(_deviceId),
                            deviceName = _deviceName,
                            reason = authReason,
                            itemsJson
                        });
                        await writer.WriteLineAsync(resLine);
                        await writer.FlushAsync();
                        break;
                    }

                    if (type == "direct_notify")
                    {
                        string reqId = root.TryGetProperty("requestId", out var rEl) && rEl.ValueKind == JsonValueKind.String
                            ? rEl.GetString() ?? string.Empty
                            : string.Empty;
                        string senderId = DeviceIdentity.NormalizeDeviceId(
                            root.TryGetProperty("senderDeviceId", out var sEl) ? sEl.GetString() : null);
                        string senderName = root.TryGetProperty("senderDeviceName", out var snEl) && snEl.ValueKind == JsonValueKind.String
                            ? snEl.GetString() ?? string.Empty
                            : string.Empty;
                        string claimedUid = root.TryGetProperty("userId", out var uEl) && uEl.ValueKind == JsonValueKind.String
                            ? uEl.GetString() ?? string.Empty
                            : string.Empty;
                        string proofNonce = root.TryGetProperty("proofNonce", out var pnEl) && pnEl.ValueKind == JsonValueKind.String
                            ? pnEl.GetString() ?? string.Empty
                            : string.Empty;
                        string accProof = root.TryGetProperty("accountProof", out var apEl) && apEl.ValueKind == JsonValueKind.String
                            ? apEl.GetString() ?? string.Empty
                            : string.Empty;
                        string payloadJson = root.TryGetProperty("payload", out var pEl) && pEl.ValueKind == JsonValueKind.Object
                            ? pEl.GetRawText()
                            : (root.TryGetProperty("payloadJson", out var pjEl) && pjEl.ValueKind == JsonValueKind.String
                                ? pjEl.GetString() ?? string.Empty
                                : string.Empty);

                        var (authorized, sameAccountVerified, authReason) = VerifyDirectNotifySender(
                            reqId, senderId, claimedUid, proofNonce, accProof, remoteIp);

                        bool delivered = false;
                        string reason = authReason;
                        if (authorized && !string.IsNullOrWhiteSpace(payloadJson))
                        {
                            if (!string.IsNullOrEmpty(senderId))
                            {
                                RecordDirectPeerEndpoint(senderId, remoteIp);
                            }
                            var handler = DirectNotificationHandler;
                            if (handler != null)
                            {
                                var res = handler(new DirectIncomingNotification(
                                    reqId, senderId, senderName, remoteIp, sameAccountVerified, payloadJson));
                                delivered = res.Delivered;
                                reason = res.Reason;
                            }
                            else
                            {
                                reason = "NO_HANDLER";
                            }
                        }

                        string ack = JsonSerializer.Serialize(new
                        {
                            type = "direct_notify_ack",
                            requestId = reqId,
                            ok = delivered,
                            delivered,
                            deviceId = DeviceIdentity.NormalizeDeviceId(_deviceId),
                            deviceName = _deviceName,
                            reason
                        });
                        await writer.WriteLineAsync(ack);
                        await writer.FlushAsync();
                        break;
                    }

                    if (type == "direct_connect_request")
                    {
                        string sid = root.TryGetProperty("sessionId", out var sEl) ? sEl.GetString() ?? string.Empty : string.Empty;
                        string clientId = DeviceIdentity.NormalizeDeviceId(
                            root.TryGetProperty("clientDeviceId", out var cEl) ? cEl.GetString() : null);
                        string clientName = root.TryGetProperty("clientName", out var cnEl) && cnEl.ValueKind == JsonValueKind.String
                            ? cnEl.GetString() ?? "Remote Peer"
                            : "Remote Peer";
                        string clientPub = root.TryGetProperty("clientPublicKey", out var cpEl) ? cpEl.GetString() ?? string.Empty : string.Empty;
                        bool enableEnc = !root.TryGetProperty("enableEncryption", out var encEl) || encEl.ValueKind != JsonValueKind.False;
                        bool sameAccReq = root.TryGetProperty("sameAccountConnect", out var saEl) && saEl.ValueKind == JsonValueKind.True;
                        bool viewOnly = root.TryGetProperty("viewOnly", out var voEl) && voEl.ValueKind == JsonValueKind.True;
                        bool fileTransferOnly =
                            (root.TryGetProperty("fileTransferOnly", out var ftoEl) && ftoEl.ValueKind == JsonValueKind.True) ||
                            (root.TryGetProperty("sessionType", out var stEl) && stEl.ValueKind == JsonValueKind.String &&
                             string.Equals(stEl.GetString(), "file_transfer", StringComparison.OrdinalIgnoreCase));
                        string claimedUid = root.TryGetProperty("userId", out var uEl) && uEl.ValueKind == JsonValueKind.String
                            ? uEl.GetString() ?? string.Empty
                            : string.Empty;
                        string proofNonce = root.TryGetProperty("proofNonce", out var pnEl) && pnEl.ValueKind == JsonValueKind.String
                            ? pnEl.GetString() ?? string.Empty
                            : string.Empty;
                        string accProof = root.TryGetProperty("accountProof", out var apEl) && apEl.ValueKind == JsonValueKind.String
                            ? apEl.GetString() ?? string.Empty
                            : string.Empty;
                        string candsJson = root.TryGetProperty("candidates", out var cdEl) ? cdEl.GetRawText() : "[]";

                        if (string.IsNullOrWhiteSpace(sid) || string.IsNullOrWhiteSpace(clientPub))
                        {
                            break;
                        }

                        var (sameAccVerified, sameAccSecret, verifiedUserName) = VerifyDirectSameAccountRequest(
                            sid, clientId, claimedUid, proofNonce, accProof, remoteIp, sameAccReq);

                        boundSession = new DirectPeerSession
                        {
                            SessionId = sid,
                            IsHostSide = true,
                            Tcp = tcp,
                            Reader = reader,
                            Writer = writer,
                            PeerIp = remoteIp,
                            PeerDeviceId = clientId,
                            PeerDeviceName = clientName,
                            SameAccountRequested = sameAccReq,
                            SameAccountVerified = sameAccVerified,
                            ProofNonce = proofNonce,
                            ClientCandidatesJson = candsJson
                        };
                        _directSessions[sid] = boundSession;
                        RecordDirectPeerEndpoint(clientId, remoteIp);

                        _log.Info(
                            $"DirectPeerSignaling(Host): accepted direct connect_request from {clientId} ({remoteIp}, sameAccountVerified={sameAccVerified})");

                        IncomingConnect?.Invoke(new IncomingConnectEventArgs
                        {
                            SessionId = sid,
                            ClientDeviceId = clientId,
                            ClientName = clientName,
                            ControllerUserId = sameAccVerified ? claimedUid : null,
                            ControllerUserName = sameAccVerified ? verifiedUserName : null,
                            ControllerDeviceName = clientName,
                            HostDisplayName = _deviceName,
                            ClientPublicKeyBase64 = clientPub,
                            EncryptionRequired = EncryptionRequired,
                            RelayOnly = false,
                            EnableEncryption = enableEnc,
                            SameAccountVerified = sameAccVerified,
                            SameAccountAuthSecret = sameAccSecret,
                            ViewOnlyRequested = viewOnly,
                            WebRtcRequested = false,
                            FileTransferOnly = fileTransferOnly,
                            CandidatesJson = candsJson,
                            ObservedClientIp = remoteIp,
                            StunHost = AdvertisedStunHost,
                            StunPort = AdvertisedStunPort
                        });
                        continue;
                    }

                    if (type == "connect_auth" && boundSession != null)
                    {
                        string sid = root.TryGetProperty("sessionId", out var sEl) ? sEl.GetString() ?? string.Empty : boundSession.SessionId;
                        string authTag = root.TryGetProperty("authTag", out var atEl) ? atEl.GetString() ?? string.Empty : string.Empty;
                        if (root.TryGetProperty("candidates", out var cEl))
                        {
                            boundSession.ClientCandidatesJson = EnsurePeerIpInCandidates(cEl.GetRawText(), boundSession.PeerIp);
                        }
                        if (root.TryGetProperty("audioCandidates", out var acEl))
                        {
                            boundSession.ClientAudioCandidatesJson = EnsurePeerIpInCandidates(acEl.GetRawText(), boundSession.PeerIp);
                        }

                        ConnectAuthReceived?.Invoke(new ConnectAuthEventArgs
                        {
                            SessionId = sid,
                            ClientDeviceId = boundSession.PeerDeviceId,
                            AuthTagBase64 = authTag
                        });
                        continue;
                    }

                    if (type == "bridge_candidates" && boundSession != null)
                    {
                        if (root.TryGetProperty("candidates", out var cEl))
                        {
                            boundSession.ClientCandidatesJson = EnsurePeerIpInCandidates(cEl.GetRawText(), boundSession.PeerIp);
                        }
                        if (root.TryGetProperty("audioCandidates", out var acEl))
                        {
                            boundSession.ClientAudioCandidatesJson = EnsurePeerIpInCandidates(acEl.GetRawText(), boundSession.PeerIp);
                        }
                        continue;
                    }

                    if (type == "session_confirm" && boundSession != null)
                    {
                        boundSession.ClientConfirmed = true;
                        await TryEmitDirectSessionEstablishedAsync(boundSession);
                        continue;
                    }

                    if (type == "session_established" && boundSession != null)
                    {
                        boundSession.HostConfirmed = true;
                        boundSession.ClientConfirmed = true;
                        long startedAt = root.TryGetProperty("startedAt", out var stEl) && stEl.TryGetInt64(out var parsedTs)
                            ? parsedTs
                            : DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
                        EmitDirectSessionEstablishedLocal(boundSession, startedAt);
                        continue;
                    }

                    if (type == "session_end" && boundSession != null)
                    {
                        explicitSessionEndReceived = true;
                        string reason = root.TryGetProperty("reason", out var rEl) && rEl.ValueKind == JsonValueKind.String
                            ? rEl.GetString() ?? "Peer ended session"
                            : "Peer ended session";
                        SessionEnded?.Invoke(boundSession.SessionId, boundSession.PeerDeviceId, reason);
                        break;
                    }
                }
            }
        }
        catch
        {
        }
        finally
        {
            if (boundSession != null)
            {
                _directSessions.TryRemove(boundSession.SessionId, out _);
                boundSession.Dispose();
                if (!explicitSessionEndReceived && !ct.IsCancellationRequested)
                {
                    // Peer closed DirectPeer TCP without sending session_end (e.g. mobile OS killed app).
                    // Emit PeerOfflineReason so P2PCoordinator runs its fast 3.5s silence probe!
                    SessionEnded?.Invoke(boundSession.SessionId, boundSession.PeerDeviceId, PeerOfflineReason);
                }
            }
            else
            {
                try { tcp.Dispose(); } catch { }
            }
        }
    }

    public async Task<DirectPeerConnectResult> TryOpenDirectPeerSessionAsync(
        string sessionId,
        string targetDeviceIdOrIp,
        string? peerDisplayNameHint = null,
        int? explicitPort = null,
        CancellationToken ct = default)
    {
        if (string.IsNullOrWhiteSpace(sessionId) || string.IsNullOrWhiteSpace(targetDeviceIdOrIp))
        {
            return new DirectPeerConnectResult(false);
        }

        int defaultPort = explicitPort is > 0 and <= 65535 ? explicitPort.Value : DirectPeerListenPort;
        bool isExplicitIp = TryParseIpAndOptionalPort(targetDeviceIdOrIp, out string explicitIp, out int? parsedPort);
        string normalizedTarget = isExplicitIp ? string.Empty : DeviceIdentity.NormalizeDeviceId(targetDeviceIdOrIp);

        var targets = new List<(string Ip, int Port)>();
        var seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase);

        void AddTarget(string ip, int port)
        {
            if (string.IsNullOrWhiteSpace(ip) || port is <= 0 or > 65535) return;
            string key = $"{ip}:{port}";
            if (seen.Add(key)) targets.Add((ip, port));
        }

        int cachedCount = 0;
        int lanCount = 0;
        int tsCount = 0;

        if (isExplicitIp)
        {
            AddTarget(explicitIp, parsedPort ?? defaultPort);
        }
        else
        {
            // 1. Cached direct IPs for this deviceId (fastest: <15ms)
            foreach (string cachedIp in GetCachedDirectPeerIps(normalizedTarget))
            {
                AddTarget(cachedIp, defaultPort);
                cachedCount++;
            }

            // 2. Live Tailscale peers + LAN UDP broadcast discovery in parallel
            var tsTask = Task.Run(() => QueryOnlineTailscalePeers(peerDisplayNameHint), ct);
            var lanTask = ProbeLanUdpPeersAsync(normalizedTarget, defaultPort, ct);
            try { await Task.WhenAll(tsTask, lanTask); } catch { }

            if (lanTask.IsCompletedSuccessfully)
            {
                foreach (var (ip, port) in lanTask.Result)
                {
                    AddTarget(ip, port);
                    lanCount++;
                }
            }

            if (tsTask.IsCompletedSuccessfully)
            {
                foreach (var peer in tsTask.Result)
                {
                    AddTarget(peer.Ip, defaultPort);
                    tsCount++;
                }
            }
        }

        IPAddress? localTsIp = GetLocalTailscaleIpv4();
        if (targets.Count == 0)
        {
            _log.Info(
                $"DirectPeerSignaling(Client): 0 direct candidates for '{targetDeviceIdOrIp}' (cached={cachedCount}, lan={lanCount}, ts={tsCount}, localTsIp={localTsIp?.ToString() ?? "none"})");
            return new DirectPeerConnectResult(false);
        }

        _log.Info(
            $"DirectPeerSignaling(Client): probing {targets.Count} direct peer candidate(s) for '{targetDeviceIdOrIp}' (cached={cachedCount}, lan={lanCount}, ts={tsCount}, localTsIp={localTsIp?.ToString() ?? "none"})");

        IPAddress? localTsIpv6 = GetLocalTailscaleIpv6();
        using var raceCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
        raceCts.CancelAfter(TimeSpan.FromMilliseconds(5500));
        using var sem = new SemaphoreSlim(24, 24);

        var probeTasks = targets.Take(32).Select(async t =>
        {
            await sem.WaitAsync(raceCts.Token);
            TcpClient? tcp = null;
            try
            {
                // Bind to Tailscale v4/v6 interface when dialing mesh peers (bypasses proxy TUN),
                // and construct TcpClient with matching AddressFamily so raw IPv6 never fails!
                tcp = CreateDirectTcpClient(t.Ip, localTsIp, localTsIpv6);

                tcp.NoDelay = true;
                using var perHostCts = CancellationTokenSource.CreateLinkedTokenSource(raceCts.Token);
                perHostCts.CancelAfter(TimeSpan.FromMilliseconds(4000));
                await tcp.ConnectAsync(t.Ip, t.Port, perHostCts.Token);

                var stream = tcp.GetStream();
                var reader = new StreamReader(stream, new UTF8Encoding(false), leaveOpen: true);
                var writer = new StreamWriter(stream, new UTF8Encoding(false)) { AutoFlush = false, NewLine = "\n" };

                string probeLine = JsonSerializer.Serialize(new
                {
                    type = "direct_probe",
                    targetDeviceId = normalizedTarget
                });
                await writer.WriteLineAsync(probeLine.AsMemory(), perHostCts.Token);
                await writer.FlushAsync(perHostCts.Token);

                string? ackLine = await reader.ReadLineAsync(perHostCts.Token);
                if (string.IsNullOrWhiteSpace(ackLine))
                {
                    tcp.Dispose();
                    return null;
                }

                using var doc = JsonDocument.Parse(ackLine);
                var root = doc.RootElement;
                if (!root.TryGetProperty("type", out var tEl) ||
                    !string.Equals(tEl.GetString(), "direct_probe_ack", StringComparison.Ordinal))
                {
                    tcp.Dispose();
                    return null;
                }

                bool match = root.TryGetProperty("match", out var mEl) && mEl.ValueKind == JsonValueKind.True;
                string devId = DeviceIdentity.NormalizeDeviceId(
                    root.TryGetProperty("deviceId", out var dEl) ? dEl.GetString() : null);
                string devName = root.TryGetProperty("deviceName", out var nEl) && nEl.ValueKind == JsonValueKind.String
                    ? nEl.GetString() ?? devId
                    : devId;

                if (!match || string.IsNullOrEmpty(devId))
                {
                    tcp.Dispose();
                    return null;
                }

                if (!isExplicitIp && !string.Equals(devId, normalizedTarget, StringComparison.Ordinal))
                {
                    tcp.Dispose();
                    return null;
                }

                var session = new DirectPeerSession
                {
                    SessionId = sessionId,
                    IsHostSide = false,
                    Tcp = tcp,
                    Reader = reader,
                    Writer = writer,
                    PeerIp = t.Ip,
                    PeerDeviceId = devId,
                    PeerDeviceName = devName
                };
                tcp = null; // ownership transferred
                return (Session: session, Port: t.Port);
            }
            catch
            {
                try { tcp?.Dispose(); } catch { }
                return ((DirectPeerSession Session, int Port)?)null;
            }
            finally
            {
                sem.Release();
            }
        }).ToList();

        (DirectPeerSession Session, int Port)? winner = null;
        var remaining = new List<Task<(DirectPeerSession Session, int Port)?>>(probeTasks);
        while (remaining.Count > 0)
        {
            var done = await Task.WhenAny(remaining);
            remaining.Remove(done);
            if (done.IsCompletedSuccessfully && done.Result.HasValue)
            {
                winner = done.Result.Value;
                try { raceCts.Cancel(); } catch { }
                break;
            }
        }

        // Clean up any other probes that may have completed simultaneously
        _ = Task.WhenAll(remaining).ContinueWith(t =>
        {
            foreach (var task in remaining)
            {
                if (task.IsCompletedSuccessfully && task.Result.HasValue)
                {
                    task.Result.Value.Session.Dispose();
                }
            }
        }, TaskScheduler.Default);

        if (!winner.HasValue)
        {
            _log.Warn(
                $"DirectPeerSignaling(Client): none of {targets.Count} candidate(s) matched '{targetDeviceIdOrIp}' (first={targets[0].Ip}:{targets[0].Port})");
            return new DirectPeerConnectResult(false);
        }

        var win = winner.Value;
        _directSessions[sessionId] = win.Session;
        RecordDirectPeerEndpoint(win.Session.PeerDeviceId, win.Session.PeerIp);
        _ = Task.Run(() => DirectClientReadLoopAsync(win.Session), CancellationToken.None);

        _log.Info(
            $"DirectPeerSignaling(Client): direct peer channel ready -> {win.Session.PeerDeviceId} ({win.Session.PeerDeviceName}) at {win.Session.PeerIp}:{win.Port}");

        return new DirectPeerConnectResult(
            Success: true,
            PeerIp: win.Session.PeerIp,
            PeerPort: win.Port,
            MatchedDeviceId: win.Session.PeerDeviceId,
            MatchedDeviceName: win.Session.PeerDeviceName);
    }

    private async Task DirectClientReadLoopAsync(DirectPeerSession session)
    {
        try
        {
            using var idleCts = new CancellationTokenSource(TimeSpan.FromSeconds(120));
            while (!idleCts.IsCancellationRequested)
            {
                string? line;
                try
                {
                    line = await session.Reader.ReadLineAsync(idleCts.Token);
                }
                catch
                {
                    break;
                }

                if (line == null) break;
                if (string.IsNullOrWhiteSpace(line) || line.Length > 65536) continue;

                using var doc = JsonDocument.Parse(line);
                var root = doc.RootElement;
                string type = root.TryGetProperty("type", out var tEl) && tEl.ValueKind == JsonValueKind.String
                    ? tEl.GetString() ?? string.Empty
                    : string.Empty;

                if (type == "connect_challenge")
                {
                    string hostId = DeviceIdentity.NormalizeDeviceId(
                        root.TryGetProperty("hostDeviceId", out var hid) ? hid.GetString() : session.PeerDeviceId);
                    string hostName = root.TryGetProperty("hostName", out var hn) && hn.ValueKind == JsonValueKind.String
                        ? hn.GetString() ?? session.PeerDeviceName
                        : session.PeerDeviceName;
                    bool sameAccVerified = root.TryGetProperty("sameAccountVerified", out var sav) &&
                                           sav.ValueKind == JsonValueKind.True;
                    string? derivedSecret = null;
                    if (sameAccVerified && session.SameAccountRequested && !string.IsNullOrEmpty(session.ProofNonce))
                    {
                        var acc = DirectSameAccountProvider?.Invoke();
                        if (acc != null && !string.IsNullOrWhiteSpace(acc.UserId) && !string.IsNullOrWhiteSpace(acc.Email))
                        {
                            derivedSecret = ComputeDirectSameAccountSecret(
                                acc.UserId, acc.Email, session.SessionId, hostId,
                                DeviceIdentity.NormalizeDeviceId(_deviceId), session.ProofNonce);
                        }
                    }

                    ConnectChallengeReceived?.Invoke(new ConnectChallengeEventArgs
                    {
                        SessionId = session.SessionId,
                        HostDeviceId = hostId,
                        HostName = string.IsNullOrWhiteSpace(hostName) ? "Osmium Host" : hostName,
                        HostPublicKeyBase64 = root.TryGetProperty("hostPublicKey", out var hp) ? hp.GetString() ?? string.Empty : string.Empty,
                        HostChallengeNonceBase64 = root.TryGetProperty("hostChallengeNonce", out var hcn) ? hcn.GetString() ?? string.Empty : string.Empty,
                        EnableEncryption = !root.TryGetProperty("enableEncryption", out var enc) || enc.ValueKind != JsonValueKind.False,
                        EncryptionRequired = root.TryGetProperty("encryptionRequired", out var er) && er.ValueKind == JsonValueKind.True,
                        RelayOnly = false,
                        SameAccountAuthSecret = derivedSecret,
                        StunHost = AdvertisedStunHost,
                        StunPort = AdvertisedStunPort
                    });
                }
                else if (type == "bridge_ready")
                {
                    string rawCands = root.TryGetProperty("candidates", out var cEl) ? cEl.GetRawText() : "[]";
                    string rawAudioCands = root.TryGetProperty("audioCandidates", out var acEl) ? acEl.GetRawText() : "[]";
                    BridgeReady?.Invoke(new BridgeReadyEventArgs
                    {
                        SessionId = session.SessionId,
                        PeerDeviceId = session.PeerDeviceId,
                        CandidatesJson = EnsurePeerIpInCandidates(rawCands, session.PeerIp),
                        AudioCandidatesJson = EnsurePeerIpInCandidates(rawAudioCands, session.PeerIp),
                        StunHost = AdvertisedStunHost,
                        StunPort = AdvertisedStunPort,
                        RelayToken = string.Empty,
                        RelayPath = "/relay",
                        AudioRelayToken = string.Empty,
                        AudioRelayPath = "/relay-audio",
                        KcpEnabled = true,
                        SamePublicNetwork = true,
                        PunchDelayMs = 0
                    });
                }
                else if (type == "connect_reject")
                {
                    ConnectRejected?.Invoke(new ConnectRejectEventArgs
                    {
                        SessionId = session.SessionId,
                        Code = root.TryGetProperty("code", out var cEl) ? cEl.GetString() ?? "REJECTED" : "REJECTED",
                        Reason = root.TryGetProperty("reason", out var rEl) ? rEl.GetString() ?? string.Empty : string.Empty
                    });
                    break;
                }
                else if (type == "session_confirm")
                {
                    session.HostConfirmed = true;
                    await TryEmitDirectSessionEstablishedAsync(session);
                }
                else if (type == "session_established")
                {
                    session.HostConfirmed = true;
                    session.ClientConfirmed = true;
                    long startedAt = root.TryGetProperty("startedAt", out var stEl) && stEl.TryGetInt64(out var parsedTs)
                        ? parsedTs
                        : DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
                    EmitDirectSessionEstablishedLocal(session, startedAt);
                }
                else if (type == "session_end")
                {
                    string reason = root.TryGetProperty("reason", out var rEl) && rEl.ValueKind == JsonValueKind.String
                        ? rEl.GetString() ?? "Host ended session"
                        : "Host ended session";
                    SessionEnded?.Invoke(session.SessionId, session.PeerDeviceId, reason);
                    break;
                }
            }
        }
        catch
        {
        }
        finally
        {
            _directSessions.TryRemove(session.SessionId, out _);
            session.Dispose();
        }
    }

    private async Task<bool> TrySendDirectConnectRequestAsync(
        string sessionId,
        string targetDeviceId,
        string clientPublicKeyBase64,
        string candidatesJson,
        bool enableEncryption,
        bool sameAccountConnect,
        bool viewOnly,
        bool fileTransferOnly = false)
    {
        if (!_directSessions.TryGetValue(sessionId, out var ds) || ds.IsHostSide) return false;

        string targetId = string.IsNullOrWhiteSpace(ds.PeerDeviceId)
            ? DeviceIdentity.NormalizeDeviceId(targetDeviceId)
            : ds.PeerDeviceId;
        string myId = DeviceIdentity.NormalizeDeviceId(_deviceId);
        string proofNonce = Convert.ToHexString(RandomNumberGenerator.GetBytes(16));
        string userId = string.Empty;
        string accountProof = string.Empty;

        if (sameAccountConnect)
        {
            var acc = DirectSameAccountProvider?.Invoke();
            if (acc != null && !string.IsNullOrWhiteSpace(acc.UserId) && !string.IsNullOrWhiteSpace(acc.Email))
            {
                userId = acc.UserId;
                accountProof = ComputeDirectSameAccountProof(acc.UserId, acc.Email, sessionId, targetId, myId, proofNonce);
            }
        }

        ds.SameAccountRequested = sameAccountConnect;
        ds.ProofNonce = proofNonce;

        using var candDoc = JsonDocument.Parse(string.IsNullOrWhiteSpace(candidatesJson) ? "[]" : candidatesJson);
        return await ds.SendLineAsync(new
        {
            type = "direct_connect_request",
            sessionId,
            clientDeviceId = myId,
            clientName = _deviceName,
            clientPublicKey = clientPublicKeyBase64,
            enableEncryption,
            sameAccountConnect,
            viewOnly,
            fileTransferOnly,
            sessionType = fileTransferOnly ? "file_transfer" : "desktop",
            userId,
            proofNonce,
            accountProof,
            candidates = candDoc.RootElement
        });
    }

    private async Task<bool> TrySendDirectConnectChallengeAsync(
        string sessionId,
        string hostPublicKeyBase64,
        string hostChallengeNonceBase64,
        bool enableEncryption)
    {
        if (!_directSessions.TryGetValue(sessionId, out var ds) || !ds.IsHostSide) return false;
        return await ds.SendLineAsync(new
        {
            type = "connect_challenge",
            sessionId,
            hostDeviceId = DeviceIdentity.NormalizeDeviceId(_deviceId),
            hostName = _deviceName,
            hostPublicKey = hostPublicKeyBase64,
            hostChallengeNonce = hostChallengeNonceBase64,
            enableEncryption,
            encryptionRequired = EncryptionRequired,
            relayOnly = false,
            sameAccountVerified = ds.SameAccountVerified
        });
    }

    private async Task<bool> TrySendDirectConnectAuthAsync(
        string sessionId,
        string authTagBase64,
        string? candidatesJson,
        string? audioCandidatesJson,
        CancellationToken ct)
    {
        if (!_directSessions.TryGetValue(sessionId, out var ds) || ds.IsHostSide) return false;
        using var candDoc = JsonDocument.Parse(string.IsNullOrWhiteSpace(candidatesJson) ? "[]" : candidatesJson);
        using var audioDoc = JsonDocument.Parse(string.IsNullOrWhiteSpace(audioCandidatesJson) ? "[]" : audioCandidatesJson);
        return await ds.SendLineAsync(new
        {
            type = "connect_auth",
            sessionId,
            authTag = authTagBase64,
            candidates = candDoc.RootElement,
            audioCandidates = audioDoc.RootElement
        }, ct);
    }

    private async Task<bool> TrySendDirectConnectAuthVerifiedAsync(
        string sessionId,
        string? hostCandidatesJson,
        string? hostAudioCandidatesJson,
        CancellationToken ct)
    {
        if (!_directSessions.TryGetValue(sessionId, out var ds) || !ds.IsHostSide) return false;

        string hostCands = string.IsNullOrWhiteSpace(hostCandidatesJson) ? "[]" : hostCandidatesJson;
        string hostAudioCands = string.IsNullOrWhiteSpace(hostAudioCandidatesJson) ? "[]" : hostAudioCandidatesJson;
        ds.HostCandidatesJson = hostCands;
        ds.HostAudioCandidatesJson = hostAudioCands;

        using var candDoc = JsonDocument.Parse(hostCands);
        using var audioDoc = JsonDocument.Parse(hostAudioCands);
        bool ok = await ds.SendLineAsync(new
        {
            type = "bridge_ready",
            sessionId,
            peerDeviceId = DeviceIdentity.NormalizeDeviceId(_deviceId),
            candidates = candDoc.RootElement,
            audioCandidates = audioDoc.RootElement,
            kcpEnabled = true
        }, ct);

        if (ok && !ds.BridgeReadySent)
        {
            ds.BridgeReadySent = true;
            // Immediately trigger Host-side BridgeReady with the Client's UDP candidates!
            _ = Task.Run(() =>
            {
                BridgeReady?.Invoke(new BridgeReadyEventArgs
                {
                    SessionId = sessionId,
                    PeerDeviceId = ds.PeerDeviceId,
                    CandidatesJson = EnsurePeerIpInCandidates(ds.ClientCandidatesJson, ds.PeerIp),
                    AudioCandidatesJson = EnsurePeerIpInCandidates(ds.ClientAudioCandidatesJson, ds.PeerIp),
                    StunHost = AdvertisedStunHost,
                    StunPort = AdvertisedStunPort,
                    RelayToken = string.Empty,
                    RelayPath = "/relay",
                    AudioRelayToken = string.Empty,
                    AudioRelayPath = "/relay-audio",
                    KcpEnabled = true,
                    SamePublicNetwork = true,
                    PunchDelayMs = 0
                });
            }, CancellationToken.None);
        }

        return ok;
    }

    private async Task<bool> TrySendDirectBridgeCandidatesAsync(
        string sessionId,
        string candidatesJson,
        string? audioCandidatesJson,
        CancellationToken ct)
    {
        if (!_directSessions.TryGetValue(sessionId, out var ds)) return false;
        using var candDoc = JsonDocument.Parse(string.IsNullOrWhiteSpace(candidatesJson) ? "[]" : candidatesJson);
        using var audioDoc = JsonDocument.Parse(string.IsNullOrWhiteSpace(audioCandidatesJson) ? "[]" : audioCandidatesJson);
        return await ds.SendLineAsync(new
        {
            type = "bridge_candidates",
            sessionId,
            candidates = candDoc.RootElement,
            audioCandidates = audioDoc.RootElement
        }, ct);
    }

    private async Task<bool> TrySendDirectRejectAsync(string sessionId, string code, string reason)
    {
        if (!_directSessions.TryGetValue(sessionId, out var ds)) return false;
        bool ok = await ds.SendLineAsync(new
        {
            type = "connect_reject",
            sessionId,
            code,
            reason
        });
        CloseDirectSession(sessionId);
        return ok;
    }

    private async Task<bool> TrySendDirectSessionConfirmAsync(string sessionId)
    {
        if (!_directSessions.TryGetValue(sessionId, out var ds)) return false;
        if (ds.IsHostSide) ds.HostConfirmed = true;
        else ds.ClientConfirmed = true;

        bool ok = await ds.SendLineAsync(new
        {
            type = "session_confirm",
            sessionId
        });
        await TryEmitDirectSessionEstablishedAsync(ds);
        return ok;
    }

    private async Task TryEmitDirectSessionEstablishedAsync(DirectPeerSession ds)
    {
        if (!ds.HostConfirmed || !ds.ClientConfirmed || ds.EstablishedEmitted) return;
        long startedAt = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
        EmitDirectSessionEstablishedLocal(ds, startedAt);
        await ds.SendLineAsync(new
        {
            type = "session_established",
            sessionId = ds.SessionId,
            startedAt
        });
    }

    private void EmitDirectSessionEstablishedLocal(DirectPeerSession ds, long startedAtUnixMs)
    {
        if (ds.EstablishedEmitted) return;
        ds.EstablishedEmitted = true;
        string myId = DeviceIdentity.NormalizeDeviceId(_deviceId);
        SessionEstablishedReceived?.Invoke(new SessionEstablishedEventArgs
        {
            SessionId = ds.SessionId,
            StartedAtUnixMs = startedAtUnixMs > 0
                ? startedAtUnixMs
                : DateTimeOffset.UtcNow.ToUnixTimeMilliseconds(),
            HostDeviceId = ds.IsHostSide ? myId : ds.PeerDeviceId,
            ClientDeviceId = ds.IsHostSide ? ds.PeerDeviceId : myId
        });
    }

    private async Task<bool> TrySendDirectSessionEndAsync(string sessionId, string reason)
    {
        if (!_directSessions.TryGetValue(sessionId, out var ds)) return false;
        bool ok = await ds.SendLineAsync(new
        {
            type = "session_end",
            sessionId,
            reason
        });
        CloseDirectSession(sessionId);
        return ok;
    }

    private (bool Verified, string? AuthSecret, string? UserName) VerifyDirectSameAccountRequest(
        string sessionId,
        string clientDeviceId,
        string claimedUserId,
        string proofNonce,
        string proofB64,
        string remoteIp,
        bool sameAccountRequested)
    {
        if (!sameAccountRequested || string.IsNullOrWhiteSpace(claimedUserId) ||
            string.IsNullOrWhiteSpace(proofNonce) || string.IsNullOrWhiteSpace(proofB64))
        {
            return (false, null, null);
        }

        if (!IsDirectCacheableAddress(remoteIp))
        {
            return (false, null, null);
        }

        var acc = DirectSameAccountProvider?.Invoke();
        if (acc == null || string.IsNullOrWhiteSpace(acc.UserId) || string.IsNullOrWhiteSpace(acc.Email))
        {
            return (false, null, null);
        }

        if (!string.Equals(acc.UserId.Trim(), claimedUserId.Trim(), StringComparison.OrdinalIgnoreCase))
        {
            return (false, null, null);
        }

        if (acc.KnownDeviceIds.Count > 0 &&
            !acc.KnownDeviceIds.Any(id => string.Equals(
                DeviceIdentity.NormalizeDeviceId(id), clientDeviceId, StringComparison.Ordinal)))
        {
            return (false, null, null);
        }

        string expectedB64 = ComputeDirectSameAccountProof(
            acc.UserId, acc.Email, sessionId, DeviceIdentity.NormalizeDeviceId(_deviceId), clientDeviceId, proofNonce);

        try
        {
            byte[] got = Convert.FromBase64String(proofB64);
            byte[] exp = Convert.FromBase64String(expectedB64);
            if (got.Length != exp.Length || !CryptographicOperations.FixedTimeEquals(got, exp))
            {
                return (false, null, null);
            }
        }
        catch
        {
            return (false, null, null);
        }

        string secret = ComputeDirectSameAccountSecret(
            acc.UserId, acc.Email, sessionId, DeviceIdentity.NormalizeDeviceId(_deviceId), clientDeviceId, proofNonce);
        return (true, secret, acc.Username);
    }

    public async Task<(bool Ok, string PayloadJson, string Reason)> SendDirectAgentRpcAsync(
        string targetDeviceId,
        string requestJson,
        string? peerNameHint = null,
        CancellationToken ct = default)
    {
        string normTarget = DeviceIdentity.NormalizeDeviceId(targetDeviceId);
        if (string.IsNullOrEmpty(normTarget) || string.IsNullOrWhiteSpace(requestJson))
        {
            return (false, string.Empty, "INVALID_ARG");
        }

        int defaultPort = DirectPeerListenPort is > 0 and <= 65535 ? DirectPeerListenPort : DefaultDirectPeerPort;
        var targets = new List<(string Ip, int Port)>();
        var seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        var localIps = CollectLocalInterfaceIps();

        void AddTarget(string ip, int port)
        {
            if (string.IsNullOrWhiteSpace(ip) || port is <= 0 or > 65535) return;
            if (localIps.Contains(ip)) return;
            if (seen.Add($"{ip}:{port}")) targets.Add((ip, port));
        }

        foreach (string ip in GetCachedDirectPeerIps(normTarget)) AddTarget(ip, defaultPort);

        var tsTask = Task.Run(() => QueryOnlineTailscalePeers(peerNameHint), ct);
        var lanTask = ProbeLanUdpPeersAsync(normTarget, defaultPort, ct);
        try { await Task.WhenAll(tsTask, lanTask); } catch { }
        if (lanTask.IsCompletedSuccessfully)
        {
            foreach (var (ip, port) in lanTask.Result) AddTarget(ip, port);
        }
        if (tsTask.IsCompletedSuccessfully)
        {
            foreach (var peer in tsTask.Result) AddTarget(peer.Ip, defaultPort);
        }

        if (targets.Count == 0)
        {
            return (false, string.Empty, "NO_DIRECT_TARGET");
        }

        string reqId = "drpc_" + Guid.NewGuid().ToString("N")[..12];
        string myId = DeviceIdentity.NormalizeDeviceId(_deviceId);
        var acc = DirectSameAccountProvider?.Invoke();
        string userId = acc?.UserId?.Trim() ?? string.Empty;
        string email = acc?.Email?.Trim() ?? string.Empty;
        string proofNonce = Convert.ToHexString(RandomNumberGenerator.GetBytes(12)).ToLowerInvariant();
        string accountProof = (!string.IsNullOrEmpty(userId) && !string.IsNullOrEmpty(email))
            ? ComputeDirectNotifyProof(userId, email, reqId, myId, proofNonce)
            : string.Empty;

        string wireLine = JsonSerializer.Serialize(new
        {
            type = "direct_agent_rpc",
            requestId = reqId,
            senderDeviceId = myId,
            senderDeviceName = _deviceName,
            userId,
            proofNonce,
            accountProof,
            payloadJson = requestJson
        });

        IPAddress? localTsIp = GetLocalTailscaleIpv4();
        IPAddress? localTsIpv6 = GetLocalTailscaleIpv6();
        using var overallCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
        overallCts.CancelAfter(TimeSpan.FromMilliseconds(5500));

        var winnerTcs = new TaskCompletionSource<(bool Ok, string PayloadJson, string Reason)>(
            TaskCreationOptions.RunContinuationsAsynchronously);

        var tasks = targets.Take(16).Select(async t =>
        {
            TcpClient? tcp = null;
            try
            {
                if (overallCts.IsCancellationRequested || winnerTcs.Task.IsCompleted) return;
                tcp = CreateDirectTcpClient(t.Ip, localTsIp, localTsIpv6);
                tcp.NoDelay = true;
                using var connCts = CancellationTokenSource.CreateLinkedTokenSource(overallCts.Token);
                connCts.CancelAfter(TimeSpan.FromMilliseconds(2200));
                await tcp.ConnectAsync(t.Ip, t.Port, connCts.Token);

                var stream = tcp.GetStream();
                using var reader = new StreamReader(stream, Encoding.UTF8, false, 8192, leaveOpen: true);
                using var writer = new StreamWriter(stream, new UTF8Encoding(false), 4096, leaveOpen: true)
                {
                    AutoFlush = false,
                    NewLine = "\n"
                };
                await writer.WriteLineAsync(wireLine);
                await writer.FlushAsync();

                using var readCts = CancellationTokenSource.CreateLinkedTokenSource(overallCts.Token);
                readCts.CancelAfter(TimeSpan.FromMilliseconds(4500));
                string? resLine = await reader.ReadLineAsync(readCts.Token);
                if (string.IsNullOrWhiteSpace(resLine)) return;

                using var doc = JsonDocument.Parse(resLine);
                var ar = doc.RootElement;
                if (!ar.TryGetProperty("type", out var tEl) ||
                    !string.Equals(tEl.GetString(), "direct_agent_rpc_res", StringComparison.Ordinal))
                {
                    return;
                }

                string peerId = DeviceIdentity.NormalizeDeviceId(
                    ar.TryGetProperty("deviceId", out var idEl) ? idEl.GetString() : null);
                if (!string.IsNullOrEmpty(peerId) &&
                    !string.Equals(peerId, normTarget, StringComparison.OrdinalIgnoreCase))
                {
                    return;
                }

                RecordDirectPeerEndpoint(normTarget, t.Ip);
                bool ok = ar.TryGetProperty("ok", out var okEl) && okEl.ValueKind == JsonValueKind.True;
                string payload = ar.TryGetProperty("payloadJson", out var pjEl) && pjEl.ValueKind == JsonValueKind.String
                    ? pjEl.GetString() ?? string.Empty
                    : string.Empty;
                string reason = ar.TryGetProperty("reason", out var reEl) && reEl.ValueKind == JsonValueKind.String
                    ? reEl.GetString() ?? string.Empty
                    : string.Empty;
                if (ok && !string.IsNullOrWhiteSpace(payload))
                {
                    winnerTcs.TrySetResult((true, payload, "DIRECT_OK"));
                }
            }
            catch
            {
            }
            finally
            {
                try { tcp?.Dispose(); } catch { }
            }
        }).ToArray();

        var allDone = Task.WhenAll(tasks);
        var finished = await Task.WhenAny(winnerTcs.Task, allDone);
        if (finished == winnerTcs.Task && winnerTcs.Task.IsCompletedSuccessfully)
        {
            return winnerTcs.Task.Result;
        }
        return (false, string.Empty, "DIRECT_RPC_UNREACHABLE");
    }

    public async Task<DirectNotifyBroadcastResult> SendDirectNotificationAsync(
        string requestId,
        string payloadJson,
        IEnumerable<string>? preferredDeviceIds = null,
        CancellationToken ct = default,
        bool strictTargetFilter = false)
    {
        int defaultPort = DirectPeerListenPort is > 0 and <= 65535 ? DirectPeerListenPort : DefaultDirectPeerPort;
        var targets = new List<(string Ip, int Port)>();
        var seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        var localIps = CollectLocalInterfaceIps();
        var allowedTargetIds = new HashSet<string>(StringComparer.OrdinalIgnoreCase);

        void AddTarget(string ip, int port)
        {
            if (string.IsNullOrWhiteSpace(ip) || port is <= 0 or > 65535) return;
            if (localIps.Contains(ip)) return;
            if (seen.Add($"{ip}:{port}")) targets.Add((ip, port));
        }

        if (preferredDeviceIds != null)
        {
            foreach (string id in preferredDeviceIds)
            {
                string norm = DeviceIdentity.NormalizeDeviceId(id);
                if (!string.IsNullOrEmpty(norm)) allowedTargetIds.Add(norm);
                foreach (string ip in GetCachedDirectPeerIps(id)) AddTarget(ip, defaultPort);
            }
        }

        bool useStrictTarget = strictTargetFilter && allowedTargetIds.Count > 0;
        if (!useStrictTarget)
        {
            foreach (string ip in GetAllCachedDirectPeerIps())
            {
                AddTarget(ip, defaultPort);
            }

            var tsTask = Task.Run(() => QueryOnlineTailscalePeers(null), ct);
            var lanTask = ProbeLanUdpPeersAsync(string.Empty, defaultPort, ct);
            try { await Task.WhenAll(tsTask, lanTask); } catch { }

            if (lanTask.IsCompletedSuccessfully)
            {
                foreach (var (ip, port) in lanTask.Result) AddTarget(ip, port);
            }
            if (tsTask.IsCompletedSuccessfully)
            {
                foreach (var peer in tsTask.Result) AddTarget(peer.Ip, defaultPort);
            }
        }
        else if (allowedTargetIds.Count == 1)
        {
            // Targeted send: only probe LAN UDP specifically for this single target deviceId
            string onlyTarget = allowedTargetIds.First();
            var lanHits = await ProbeLanUdpPeersAsync(onlyTarget, defaultPort, ct);
            foreach (var (ip, port) in lanHits) AddTarget(ip, port);
        }

        if (targets.Count == 0)
        {
            return new DirectNotifyBroadcastResult(0, 0, [], [], []);
        }

        string myId = DeviceIdentity.NormalizeDeviceId(_deviceId);
        var acc = DirectSameAccountProvider?.Invoke();
        string userId = acc?.UserId?.Trim() ?? string.Empty;
        string email = acc?.Email?.Trim() ?? string.Empty;
        string proofNonce = Convert.ToHexString(RandomNumberGenerator.GetBytes(12)).ToLowerInvariant();
        string accountProof = (!string.IsNullOrEmpty(userId) && !string.IsNullOrEmpty(email))
            ? ComputeDirectNotifyProof(userId, email, requestId, myId, proofNonce)
            : string.Empty;

        using var payloadDoc = JsonDocument.Parse(payloadJson);
        string wireLine = JsonSerializer.Serialize(new
        {
            type = "direct_notify",
            requestId,
            senderDeviceId = myId,
            senderDeviceName = _deviceName,
            userId,
            proofNonce,
            accountProof,
            payload = payloadDoc.RootElement
        });

        IPAddress? localTsIp = GetLocalTailscaleIpv4();
        IPAddress? localTsIpv6 = GetLocalTailscaleIpv6();
        var deliveredIds = new ConcurrentDictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        var failureReasons = new ConcurrentBag<string>();
        int attempted = 0;

        using var overallCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
        overallCts.CancelAfter(TimeSpan.FromMilliseconds(3500));
        using var sem = new SemaphoreSlim(16, 16);

        var tasks = targets.Take(24).Select(async t =>
        {
            try
            {
                await sem.WaitAsync(overallCts.Token);
            }
            catch
            {
                return;
            }

            TcpClient? tcp = null;
            try
            {
                Interlocked.Increment(ref attempted);
                tcp = CreateDirectTcpClient(t.Ip, localTsIp, localTsIpv6);

                tcp.NoDelay = true;
                using var perCts = CancellationTokenSource.CreateLinkedTokenSource(overallCts.Token);
                perCts.CancelAfter(TimeSpan.FromMilliseconds(2400));
                await tcp.ConnectAsync(t.Ip, t.Port, perCts.Token);

                var stream = tcp.GetStream();
                using var reader = new StreamReader(stream, new UTF8Encoding(false), leaveOpen: true);
                using var writer = new StreamWriter(stream, new UTF8Encoding(false), leaveOpen: true)
                {
                    AutoFlush = false,
                    NewLine = "\n"
                };
                await writer.WriteLineAsync(wireLine.AsMemory(), perCts.Token);
                await writer.FlushAsync(perCts.Token);

                string? ackLine = await reader.ReadLineAsync(perCts.Token);
                if (string.IsNullOrWhiteSpace(ackLine)) return;

                using var ackDoc = JsonDocument.Parse(ackLine);
                var ar = ackDoc.RootElement;
                if (!ar.TryGetProperty("type", out var tEl) ||
                    !string.Equals(tEl.GetString(), "direct_notify_ack", StringComparison.Ordinal))
                {
                    return;
                }

                string peerId = DeviceIdentity.NormalizeDeviceId(
                    ar.TryGetProperty("deviceId", out var idEl) ? idEl.GetString() : null);
                if (string.Equals(peerId, myId, StringComparison.Ordinal)) return;
                if (useStrictTarget && !string.IsNullOrEmpty(peerId) && !allowedTargetIds.Contains(peerId)) return;

                string peerName = ar.TryGetProperty("deviceName", out var nEl) && nEl.ValueKind == JsonValueKind.String
                    ? nEl.GetString() ?? peerId
                    : peerId;
                bool ok = (ar.TryGetProperty("delivered", out var dEl) && dEl.ValueKind == JsonValueKind.True) ||
                          (ar.TryGetProperty("ok", out var oEl) && oEl.ValueKind == JsonValueKind.True);
                string reason = ar.TryGetProperty("reason", out var reEl) && reEl.ValueKind == JsonValueKind.String
                    ? reEl.GetString() ?? string.Empty
                    : string.Empty;

                if (!string.IsNullOrEmpty(peerId))
                {
                    RecordDirectPeerEndpoint(peerId, t.Ip);
                }

                if (ok)
                {
                    string key = !string.IsNullOrEmpty(peerId) ? peerId : t.Ip;
                    deliveredIds.TryAdd(key, string.IsNullOrWhiteSpace(peerName) ? key : peerName);
                }
                else if (!string.IsNullOrWhiteSpace(reason))
                {
                    failureReasons.Add($"{(string.IsNullOrWhiteSpace(peerName) ? t.Ip : peerName)}: {reason}");
                }
            }
            catch
            {
            }
            finally
            {
                try { tcp?.Dispose(); } catch { }
                sem.Release();
            }
        }).ToList();

        try { await Task.WhenAll(tasks); } catch { }

        return new DirectNotifyBroadcastResult(
            deliveredIds.Count,
            attempted,
            deliveredIds.Keys.ToList(),
            deliveredIds.Values.ToList(),
            failureReasons.Distinct().ToList());
    }

    private (bool Authorized, bool SameAccountVerified, string Reason) VerifyDirectNotifySender(
        string requestId,
        string senderDeviceId,
        string claimedUserId,
        string proofNonce,
        string proofB64,
        string remoteIp)
    {
        if (!IsDirectCacheableAddress(remoteIp))
        {
            return (false, false, "NON_LOCAL_REJECTED");
        }

        var acc = DirectSameAccountProvider?.Invoke();
        bool localLoggedIn = acc != null && !string.IsNullOrWhiteSpace(acc.UserId) && !string.IsNullOrWhiteSpace(acc.Email);
        if (localLoggedIn && !string.IsNullOrWhiteSpace(claimedUserId))
        {
            if (!string.Equals(acc!.UserId.Trim(), claimedUserId.Trim(), StringComparison.OrdinalIgnoreCase))
            {
                return (false, false, "ACCOUNT_MISMATCH");
            }
            if (!string.IsNullOrWhiteSpace(proofNonce) && !string.IsNullOrWhiteSpace(proofB64))
            {
                string expectedB64 = ComputeDirectNotifyProof(
                    acc.UserId, acc.Email, requestId, senderDeviceId, proofNonce);
                try
                {
                    byte[] got = Convert.FromBase64String(proofB64);
                    byte[] exp = Convert.FromBase64String(expectedB64);
                    if (got.Length == exp.Length && CryptographicOperations.FixedTimeEquals(got, exp))
                    {
                        return (true, true, "OK");
                    }
                }
                catch
                {
                }
                return (false, false, "INVALID_PROOF");
            }

            // Peer has matching UserId on private LAN/Tailscale but couldn't derive HMAC (e.g. OAuth session without email)
            return (true, false, "OK_SAME_UID_LOCAL");
        }

        // Mainland China login-free LAN / Tailscale direct trust (private LAN or Tailscale mesh only)
        if (!localLoggedIn || string.IsNullOrWhiteSpace(claimedUserId))
        {
            return (true, false, "OK_LOCAL");
        }

        return (false, false, "UNAUTHORIZED");
    }

    public static string ComputeDirectNotifyProof(
        string userId,
        string email,
        string requestId,
        string senderDeviceId,
        string proofNonce)
    {
        byte[] key = DeriveDirectAccountKey(userId, email);
        try
        {
            string msg = $"notify|{requestId}|{senderDeviceId}|{proofNonce}";
            return Convert.ToBase64String(HMACSHA256.HashData(key, Encoding.UTF8.GetBytes(msg)));
        }
        finally
        {
            CryptographicOperations.ZeroMemory(key);
        }
    }

    public static string ComputeDirectProbeProof(
        string userId,
        string email,
        string senderDeviceId,
        string probeNonce)
    {
        byte[] key = DeriveDirectAccountKey(userId, email);
        try
        {
            string msg = $"probe|{senderDeviceId}|{probeNonce}";
            return Convert.ToBase64String(HMACSHA256.HashData(key, Encoding.UTF8.GetBytes(msg)));
        }
        finally
        {
            CryptographicOperations.ZeroMemory(key);
        }
    }

    public static string ComputeDirectProbeAckProof(
        string userId,
        string email,
        string responderDeviceId,
        string probeNonce)
    {
        byte[] key = DeriveDirectAccountKey(userId, email);
        try
        {
            string msg = $"probe_ack|{responderDeviceId}|{probeNonce}";
            return Convert.ToBase64String(HMACSHA256.HashData(key, Encoding.UTF8.GetBytes(msg)));
        }
        finally
        {
            CryptographicOperations.ZeroMemory(key);
        }
    }

    /// <summary>
    /// Discovers online same-account peers over LAN UDP + cached endpoints + Tailscale status
    /// using zero-trust mutual HMAC-SHA256 verification on TCP 47991 (zero cloud dependency).
    /// </summary>
    public async Task<IReadOnlyList<DirectDiscoveredPeer>> DiscoverDirectSameAccountPeersAsync(
        CancellationToken ct = default)
    {
        var acc = DirectSameAccountProvider?.Invoke();
        if (acc == null || string.IsNullOrWhiteSpace(acc.UserId) || string.IsNullOrWhiteSpace(acc.Email))
        {
            return [];
        }

        string myId = DeviceIdentity.NormalizeDeviceId(_deviceId);
        if (string.IsNullOrEmpty(myId)) return [];

        int defaultPort = DirectPeerListenPort is > 0 and <= 65535 ? DirectPeerListenPort : DefaultDirectPeerPort;
        var targets = new List<(string Ip, int Port)>();
        var seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        var localIps = CollectLocalInterfaceIps();

        void AddTarget(string ip, int port)
        {
            if (string.IsNullOrWhiteSpace(ip) || port is <= 0 or > 65535) return;
            if (localIps.Contains(ip)) return;
            if (seen.Add($"{ip}:{port}")) targets.Add((ip, port));
        }

        foreach (string ip in GetAllCachedDirectPeerIps()) AddTarget(ip, defaultPort);

        var tsTask = Task.Run(() => QueryOnlineTailscalePeers(null), ct);
        var lanTask = ProbeLanUdpPeersAsync(string.Empty, defaultPort, ct);
        try { await Task.WhenAll(tsTask, lanTask); } catch { }

        if (lanTask.IsCompletedSuccessfully)
        {
            foreach (var (ip, port) in lanTask.Result) AddTarget(ip, port);
        }
        if (tsTask.IsCompletedSuccessfully)
        {
            foreach (var peer in tsTask.Result) AddTarget(peer.Ip, defaultPort);
        }

        if (targets.Count == 0) return [];

        string probeNonce = Convert.ToHexString(RandomNumberGenerator.GetBytes(12)).ToLowerInvariant();
        string probeProof = ComputeDirectProbeProof(acc.UserId, acc.Email, myId, probeNonce);
        string wireLine = JsonSerializer.Serialize(new
        {
            type = "direct_probe",
            targetDeviceId = string.Empty,
            senderDeviceId = myId,
            senderDeviceName = _deviceName,
            senderOsVersion = "Windows",
            senderAllowRemote = _allowRemote,
            probeUserId = acc.UserId.Trim(),
            probeNonce,
            probeProof
        });

        IPAddress? localTsIp = GetLocalTailscaleIpv4();
        IPAddress? localTsIpv6 = GetLocalTailscaleIpv6();
        var discovered = new ConcurrentDictionary<string, DirectDiscoveredPeer>(StringComparer.OrdinalIgnoreCase);
        using var overallCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
        overallCts.CancelAfter(TimeSpan.FromMilliseconds(3200));
        using var sem = new SemaphoreSlim(16, 16);

        var tasks = targets.Take(24).Select(async t =>
        {
            try
            {
                await sem.WaitAsync(overallCts.Token);
            }
            catch
            {
                return;
            }

            TcpClient? tcp = null;
            try
            {
                tcp = CreateDirectTcpClient(t.Ip, localTsIp, localTsIpv6);

                tcp.NoDelay = true;
                using var perCts = CancellationTokenSource.CreateLinkedTokenSource(overallCts.Token);
                perCts.CancelAfter(TimeSpan.FromMilliseconds(1800));
                await tcp.ConnectAsync(t.Ip, t.Port, perCts.Token);

                var stream = tcp.GetStream();
                using var reader = new StreamReader(stream, new UTF8Encoding(false), leaveOpen: true);
                using var writer = new StreamWriter(stream, new UTF8Encoding(false), leaveOpen: true)
                {
                    AutoFlush = false,
                    NewLine = "\n"
                };
                await writer.WriteLineAsync(wireLine.AsMemory(), perCts.Token);
                await writer.FlushAsync(perCts.Token);

                string? ackLine = await reader.ReadLineAsync(perCts.Token);
                if (string.IsNullOrWhiteSpace(ackLine)) return;

                using var doc = JsonDocument.Parse(ackLine);
                var root = doc.RootElement;
                if (!root.TryGetProperty("type", out var tEl) ||
                    !string.Equals(tEl.GetString(), "direct_probe_ack", StringComparison.Ordinal))
                {
                    return;
                }

                string peerId = DeviceIdentity.NormalizeDeviceId(
                    root.TryGetProperty("deviceId", out var idEl) ? idEl.GetString() : null);
                if (string.IsNullOrEmpty(peerId) || string.Equals(peerId, myId, StringComparison.Ordinal))
                {
                    return;
                }

                bool ackVerified = root.TryGetProperty("sameAccountVerified", out var svEl) &&
                                   svEl.ValueKind == JsonValueKind.True;
                string replyProof = root.TryGetProperty("replyProof", out var rpEl) &&
                                    rpEl.ValueKind == JsonValueKind.String
                    ? rpEl.GetString() ?? string.Empty
                    : string.Empty;
                if (!ackVerified || string.IsNullOrWhiteSpace(replyProof)) return;

                string expectedReply = ComputeDirectProbeAckProof(acc.UserId, acc.Email, peerId, probeNonce);
                byte[] gotBytes = Convert.FromBase64String(replyProof);
                byte[] expBytes = Convert.FromBase64String(expectedReply);
                if (gotBytes.Length != expBytes.Length ||
                    !CryptographicOperations.FixedTimeEquals(gotBytes, expBytes))
                {
                    return;
                }

                string peerName = root.TryGetProperty("deviceName", out var nEl) && nEl.ValueKind == JsonValueKind.String
                    ? nEl.GetString() ?? peerId
                    : peerId;
                string osVer = root.TryGetProperty("osVersion", out var osEl) && osEl.ValueKind == JsonValueKind.String
                    ? osEl.GetString() ?? string.Empty
                    : string.Empty;
                if (string.IsNullOrWhiteSpace(osVer) &&
                    root.TryGetProperty("platform", out var pfEl) && pfEl.ValueKind == JsonValueKind.String)
                {
                    osVer = string.Equals(pfEl.GetString(), "android", StringComparison.OrdinalIgnoreCase)
                        ? "Android"
                        : pfEl.GetString() ?? "Windows";
                }
                if (string.IsNullOrWhiteSpace(osVer)) osVer = "Windows";
                bool allowRemote = !root.TryGetProperty("allowRemote", out var arEl) ||
                                   arEl.ValueKind != JsonValueKind.False;
                int tcpPort = root.TryGetProperty("tcpPort", out var tpEl) && tpEl.TryGetInt32(out int p) && p > 0
                    ? p
                    : t.Port;

                RecordDirectPeerEndpoint(peerId, t.Ip);
                discovered[peerId] = new DirectDiscoveredPeer(
                    DeviceId: peerId,
                    DeviceName: string.IsNullOrWhiteSpace(peerName) ? peerId : peerName,
                    OsVersion: osVer,
                    AllowRemote: allowRemote,
                    Ip: t.Ip,
                    TcpPort: tcpPort,
                    SameAccountVerified: true);
            }
            catch
            {
            }
            finally
            {
                try { tcp?.Dispose(); } catch { }
                sem.Release();
            }
        }).ToList();

        try { await Task.WhenAll(tasks); } catch { }
        return discovered.Values.ToList();
    }

    private static HashSet<string> CollectLocalInterfaceIps()
    {
        var set = new HashSet<string>(StringComparer.OrdinalIgnoreCase) { "127.0.0.1", "::1" };
        try
        {
            foreach (var nic in NetworkInterface.GetAllNetworkInterfaces())
            {
                if (nic.OperationalStatus != OperationalStatus.Up) continue;
                foreach (var ua in nic.GetIPProperties().UnicastAddresses)
                {
                    set.Add(ua.Address.MapToIPv4IfMapped().ToString());
                }
            }
        }
        catch
        {
        }
        return set;
    }

    public static byte[] DeriveDirectAccountKey(string userId, string email)
    {
        string material = $"OsmiumDirectSameAccount.v1|{userId.Trim()}|{email.Trim().ToLowerInvariant()}";
        return SHA256.HashData(Encoding.UTF8.GetBytes(material));
    }

    public static string ComputeDirectSameAccountProof(
        string userId,
        string email,
        string sessionId,
        string hostDeviceId,
        string clientDeviceId,
        string proofNonce)
    {
        byte[] key = DeriveDirectAccountKey(userId, email);
        try
        {
            string msg = $"{sessionId}|{hostDeviceId}|{clientDeviceId}|{proofNonce}";
            return Convert.ToBase64String(HMACSHA256.HashData(key, Encoding.UTF8.GetBytes(msg)));
        }
        finally
        {
            CryptographicOperations.ZeroMemory(key);
        }
    }

    public static string ComputeDirectSameAccountSecret(
        string userId,
        string email,
        string sessionId,
        string hostDeviceId,
        string clientDeviceId,
        string proofNonce)
    {
        byte[] key = DeriveDirectAccountKey(userId, email);
        try
        {
            string msg = $"secret|{sessionId}|{hostDeviceId}|{clientDeviceId}|{proofNonce}";
            return Convert.ToBase64String(HMACSHA256.HashData(key, Encoding.UTF8.GetBytes(msg)));
        }
        finally
        {
            CryptographicOperations.ZeroMemory(key);
        }
    }

    private static string ResolveTailscaleExecutable()
    {
        string[] candidates =
        [
            Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles), "Tailscale", "tailscale.exe"),
            Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ProgramFilesX86), "Tailscale", "tailscale.exe"),
            Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "Tailscale", "tailscale.exe")
        ];
        foreach (string path in candidates)
        {
            if (!string.IsNullOrWhiteSpace(path) && File.Exists(path))
            {
                return path;
            }
        }

        return "tailscale";
    }

    private static IPAddress? GetLocalTailscaleIpv6()
    {
        try
        {
            foreach (var nic in NetworkInterface.GetAllNetworkInterfaces())
            {
                if (nic.OperationalStatus != OperationalStatus.Up ||
                    nic.NetworkInterfaceType == NetworkInterfaceType.Loopback) continue;

                foreach (var ua in nic.GetIPProperties().UnicastAddresses)
                {
                    if (ua.Address.AddressFamily != AddressFamily.InterNetworkV6) continue;
                    if (IsTailscaleIpv6Address(ua.Address)) return ua.Address;
                }
            }

            return null;
        }
        catch
        {
            return null;
        }
    }

    private static TcpClient CreateDirectTcpClient(string targetIp, IPAddress? localTsV4, IPAddress? localTsV6)
    {
        if (IPAddress.TryParse(targetIp, out var targetAddr))
        {
            if (targetAddr.AddressFamily == AddressFamily.InterNetworkV6)
            {
                if (localTsV6 != null && IsTailscaleIpv6Address(targetAddr))
                {
                    try { return new TcpClient(new IPEndPoint(localTsV6, 0)); }
                    catch { }
                }
                return new TcpClient(AddressFamily.InterNetworkV6);
            }

            if (targetAddr.AddressFamily == AddressFamily.InterNetwork &&
                localTsV4 != null &&
                IsTailscaleIpv4Address(targetAddr))
            {
                try { return new TcpClient(new IPEndPoint(localTsV4, 0)); }
                catch { }
            }
        }
        return new TcpClient(AddressFamily.InterNetwork);
    }

    private static bool IsTailscaleIpv6Address(IPAddress addr)
    {
        if (addr.AddressFamily != AddressFamily.InterNetworkV6) return false;
        byte[] b = addr.GetAddressBytes();
        return b.Length == 16 && b[0] == 0xFD && b[1] == 0x7A && b[2] == 0x11 && b[3] == 0x5C;
    }

    private static IPAddress? GetLocalTailscaleIpv4()
    {
        try
        {
            IPAddress? fallbackCgnat = null;
            foreach (var nic in NetworkInterface.GetAllNetworkInterfaces())
            {
                if (nic.OperationalStatus != OperationalStatus.Up ||
                    nic.NetworkInterfaceType == NetworkInterfaceType.Loopback) continue;

                string label = $"{nic.Name} {nic.Description}".ToLowerInvariant();
                bool isTs = label.Contains("tailscale", StringComparison.Ordinal);
                bool isProxy = !isTs && (label.Contains("clash", StringComparison.Ordinal) ||
                                         label.Contains("mihomo", StringComparison.Ordinal) ||
                                         label.Contains("sing-box", StringComparison.Ordinal) ||
                                         label.Contains("v2ray", StringComparison.Ordinal) ||
                                         label.Contains("flclash", StringComparison.Ordinal));
                if (isProxy) continue;

                foreach (var ua in nic.GetIPProperties().UnicastAddresses)
                {
                    if (ua.Address.AddressFamily != AddressFamily.InterNetwork) continue;
                    if (!IsTailscaleIpv4Address(ua.Address)) continue;
                    if (isTs) return ua.Address;
                    fallbackCgnat ??= ua.Address;
                }
            }

            return fallbackCgnat;
        }
        catch
        {
            return null;
        }
    }

    private List<TailscalePeerInfo> QueryOnlineTailscalePeers(string? peerDisplayNameHint)
    {
        List<TailscalePeerInfo> snapshot;
        lock (_tailscalePeerCacheLock)
        {
            if (Environment.TickCount64 - _tailscalePeerCacheMs < 12000 && _tailscalePeerCache.Count > 0)
            {
                snapshot = _tailscalePeerCache.ToList();
                return SortTailscalePeers(snapshot, peerDisplayNameHint);
            }
        }

        var found = new List<TailscalePeerInfo>();
        try
        {
            string tsExe = ResolveTailscaleExecutable();
            using var proc = new Process();
            proc.StartInfo = new ProcessStartInfo
            {
                FileName = tsExe,
                Arguments = "status --json",
                UseShellExecute = false,
                RedirectStandardOutput = true,
                RedirectStandardError = true,
                CreateNoWindow = true
            };
            if (proc.Start())
            {
                var readOutTask = proc.StandardOutput.ReadToEndAsync();
                var readErrTask = proc.StandardError.ReadToEndAsync();
                if (proc.WaitForExit(4000) && proc.ExitCode == 0 && readOutTask.Wait(500))
                {
                    using var doc = JsonDocument.Parse(readOutTask.Result);
                    if (doc.RootElement.TryGetProperty("Peer", out var peersEl) &&
                        peersEl.ValueKind == JsonValueKind.Object)
                    {
                        foreach (var prop in peersEl.EnumerateObject())
                        {
                            var p = prop.Value;
                            string hostName = p.TryGetProperty("HostName", out var hnEl) && hnEl.ValueKind == JsonValueKind.String
                                ? hnEl.GetString() ?? string.Empty
                                : string.Empty;
                            if (hostName.Equals("funnel-ingress-node", StringComparison.OrdinalIgnoreCase)) continue;

                            string dnsName = p.TryGetProperty("DNSName", out var dnsEl) && dnsEl.ValueKind == JsonValueKind.String
                                ? dnsEl.GetString() ?? string.Empty
                                : string.Empty;
                            string dnsLabel = dnsName.Split('.', StringSplitOptions.RemoveEmptyEntries).FirstOrDefault() ?? string.Empty;
                            string os = p.TryGetProperty("OS", out var osEl) && osEl.ValueKind == JsonValueKind.String
                                ? osEl.GetString() ?? string.Empty
                                : string.Empty;
                            bool online = p.TryGetProperty("Online", out var onEl) && onEl.ValueKind == JsonValueKind.True;
                            bool active = p.TryGetProperty("Active", out var actEl) && actEl.ValueKind == JsonValueKind.True;

                            // Skip offline cloud Linux servers, but keep offline desktop/mobile peers
                            // at lower priority in case Tailscale's control-plane Online flag lags.
                            bool isPersonalDeviceOs = os.Equals("windows", StringComparison.OrdinalIgnoreCase) ||
                                                      os.Equals("macos", StringComparison.OrdinalIgnoreCase) ||
                                                      os.Equals("android", StringComparison.OrdinalIgnoreCase) ||
                                                      os.Equals("ios", StringComparison.OrdinalIgnoreCase);
                            if (!online && !isPersonalDeviceOs) continue;

                            if (p.TryGetProperty("TailscaleIPs", out var ipsEl) && ipsEl.ValueKind == JsonValueKind.Array)
                            {
                                foreach (var ipEl in ipsEl.EnumerateArray())
                                {
                                    string? ip = ipEl.GetString();
                                    if (!string.IsNullOrWhiteSpace(ip) && IPAddress.TryParse(ip, out var parsed) &&
                                        parsed.AddressFamily == AddressFamily.InterNetwork)
                                    {
                                        found.Add(new TailscalePeerInfo(ip, hostName, dnsLabel, os, online, active));
                                        break;
                                    }
                                }
                            }
                        }
                    }
                }
                else
                {
                    try { proc.Kill(); } catch { }
                    _ = readErrTask;
                }
            }
        }
        catch (Exception ex)
        {
            _log.Info($"DirectPeerSignaling: tailscale CLI discovery unavailable ({ex.Message})");
        }

        lock (_tailscalePeerCacheLock)
        {
            _tailscalePeerCache = found;
            _tailscalePeerCacheMs = Environment.TickCount64;
        }

        return SortTailscalePeers(found, peerDisplayNameHint);
    }

    private static List<TailscalePeerInfo> SortTailscalePeers(
        List<TailscalePeerInfo> peers,
        string? hint)
    {
        if (peers.Count <= 1) return peers;
        string cleanHint = (hint ?? string.Empty).Trim().ToLowerInvariant();
        string[] tokens = string.IsNullOrEmpty(cleanHint)
            ? []
            : cleanHint.Split(['-', '_', ' ', '.'], StringSplitOptions.RemoveEmptyEntries);
        return peers
            .OrderByDescending(p =>
            {
                int score = 0;
                if (p.Online) score += 45;
                if (p.Active) score += 15;
                if (p.Os.Equals("windows", StringComparison.OrdinalIgnoreCase)) score += 30;
                else if (p.Os.Equals("macos", StringComparison.OrdinalIgnoreCase) ||
                         p.Os.Equals("android", StringComparison.OrdinalIgnoreCase)) score += 20;

                if (!string.IsNullOrEmpty(cleanHint))
                {
                    string h = p.HostName.ToLowerInvariant();
                    string d = p.DnsLabel.ToLowerInvariant();
                    if (h == cleanHint || d == cleanHint) score += 120;
                    else if ((!string.IsNullOrEmpty(h) && (h.Contains(cleanHint, StringComparison.Ordinal) || cleanHint.Contains(h, StringComparison.Ordinal))) ||
                             (!string.IsNullOrEmpty(d) && (d.Contains(cleanHint, StringComparison.Ordinal) || cleanHint.Contains(d, StringComparison.Ordinal))))
                    {
                        score += 80;
                    }
                    else
                    {
                        int tokHits = tokens.Count(t => t.Length >= 3 &&
                            (h.Contains(t, StringComparison.Ordinal) || d.Contains(t, StringComparison.Ordinal)));
                        score += tokHits * 25;
                    }
                }
                return score;
            })
            .ToList();
    }

    private static async Task<List<(string Ip, int Port)>> ProbeLanUdpPeersAsync(
        string normalizedTarget,
        int udpPort,
        CancellationToken ct)
    {
        var results = new List<(string Ip, int Port)>();
        try
        {
            using var udp = new UdpClient(AddressFamily.InterNetwork) { EnableBroadcast = true };
            udp.Client.Bind(new IPEndPoint(IPAddress.Any, 0));

            byte[] req = Encoding.UTF8.GetBytes(JsonSerializer.Serialize(new
            {
                type = "osmium_probe",
                targetDeviceId = normalizedTarget
            }));

            var bcastTargets = new HashSet<string>(StringComparer.OrdinalIgnoreCase) { "255.255.255.255" };
            foreach (var nic in NetworkInterface.GetAllNetworkInterfaces())
            {
                if (nic.OperationalStatus != OperationalStatus.Up ||
                    nic.NetworkInterfaceType == NetworkInterfaceType.Loopback) continue;
                foreach (var ua in nic.GetIPProperties().UnicastAddresses)
                {
                    if (ua.Address.AddressFamily != AddressFamily.InterNetwork || ua.IPv4Mask == null) continue;
                    byte[] ipBytes = ua.Address.GetAddressBytes();
                    byte[] maskBytes = ua.IPv4Mask.GetAddressBytes();
                    if (ipBytes.Length != 4 || maskBytes.Length != 4) continue;
                    byte[] bc = new byte[4];
                    for (int i = 0; i < 4; i++) bc[i] = (byte)(ipBytes[i] | ~maskBytes[i]);
                    bcastTargets.Add(new IPAddress(bc).ToString());
                }
            }

            foreach (string bc in bcastTargets)
            {
                try
                {
                    await udp.SendAsync(req, req.Length, bc, udpPort);
                }
                catch
                {
                }
            }

            using var waitCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
            waitCts.CancelAfter(TimeSpan.FromMilliseconds(650));
            while (!waitCts.IsCancellationRequested)
            {
                UdpReceiveResult reply;
                try
                {
                    reply = await udp.ReceiveAsync(waitCts.Token);
                }
                catch
                {
                    break;
                }

                try
                {
                    using var doc = JsonDocument.Parse(reply.Buffer);
                    var root = doc.RootElement;
                    if (!root.TryGetProperty("type", out var tEl) ||
                        !string.Equals(tEl.GetString(), "osmium_probe_ack", StringComparison.Ordinal))
                    {
                        continue;
                    }

                    string devId = DeviceIdentity.NormalizeDeviceId(
                        root.TryGetProperty("deviceId", out var dEl) ? dEl.GetString() : null);
                    if (!string.IsNullOrEmpty(normalizedTarget) &&
                        !string.Equals(devId, normalizedTarget, StringComparison.Ordinal))
                    {
                        continue;
                    }

                    int tcpPort = root.TryGetProperty("tcpPort", out var pEl) && pEl.ValueKind == JsonValueKind.Number
                        ? pEl.GetInt32()
                        : udpPort;
                    string ip = reply.RemoteEndPoint.Address.MapToIPv4IfMapped().ToString();
                    results.Add((ip, tcpPort));
                    if (!string.IsNullOrEmpty(normalizedTarget)) break;
                }
                catch
                {
                }
            }
        }
        catch
        {
        }

        return results;
    }

    private static string EnsurePeerIpInCandidates(string candidatesJson, string peerIp)
    {
        if (string.IsNullOrWhiteSpace(peerIp)) return string.IsNullOrWhiteSpace(candidatesJson) ? "[]" : candidatesJson;
        try
        {
            using var doc = JsonDocument.Parse(string.IsNullOrWhiteSpace(candidatesJson) ? "[]" : candidatesJson);
            if (doc.RootElement.ValueKind != JsonValueKind.Array) return "[]";

            bool hasPeerIp = false;
            int fallbackPort = 0;
            var list = new List<Dictionary<string, object>>();
            foreach (var item in doc.RootElement.EnumerateArray())
            {
                if (item.ValueKind != JsonValueKind.Object) continue;
                string ip = item.TryGetProperty("ip", out var ipEl) ? ipEl.GetString() ?? string.Empty : string.Empty;
                int port = item.TryGetProperty("port", out var pEl) && pEl.ValueKind == JsonValueKind.Number
                    ? pEl.GetInt32()
                    : 0;
                string type = item.TryGetProperty("type", out var tEl) ? tEl.GetString() ?? "lan4" : "lan4";
                int tier = item.TryGetProperty("tier", out var trEl) && trEl.ValueKind == JsonValueKind.Number
                    ? trEl.GetInt32()
                    : 1;
                if (string.Equals(ip, peerIp, StringComparison.OrdinalIgnoreCase)) hasPeerIp = true;
                if (fallbackPort == 0 && port > 0 && type != "pub6") fallbackPort = port;
                list.Add(new Dictionary<string, object>
                {
                    ["ip"] = ip,
                    ["port"] = port,
                    ["type"] = type,
                    ["tier"] = tier
                });
            }

            if (!hasPeerIp && fallbackPort > 0 && IPAddress.TryParse(peerIp, out var parsed))
            {
                bool isTs = parsed.AddressFamily == AddressFamily.InterNetwork && IsTailscaleIpv4Address(parsed);
                list.Insert(0, new Dictionary<string, object>
                {
                    ["ip"] = peerIp,
                    ["port"] = fallbackPort,
                    ["type"] = isTs ? "ts4" : (parsed.AddressFamily == AddressFamily.InterNetworkV6 ? "pub6" : "lan4"),
                    ["tier"] = isTs ? 0 : 1
                });
            }

            return JsonSerializer.Serialize(list);
        }
        catch
        {
            return string.IsNullOrWhiteSpace(candidatesJson) ? "[]" : candidatesJson;
        }
    }

    public static bool TryParseIpAndOptionalPort(string raw, out string ip, out int? port)
    {
        ip = string.Empty;
        port = null;
        if (string.IsNullOrWhiteSpace(raw)) return false;
        string trimmed = raw.Trim();
        // Reject bare integers like 9-digit Device IDs ("200866630") which .NET IPAddress.TryParse
        // otherwise accepts as legacy 32-bit decimal IPv4 addresses (e.g. 11.248.248.102).
        if (!trimmed.Contains('.') && !trimmed.Contains(':')) return false;
        if (IPAddress.TryParse(trimmed, out var directAddr))
        {
            ip = directAddr.MapToIPv4IfMapped().ToString();
            return true;
        }

        if (IPEndPoint.TryParse(trimmed, out var ep) && ep.Port is > 0 and <= 65535)
        {
            ip = ep.Address.MapToIPv4IfMapped().ToString();
            port = ep.Port;
            return true;
        }

        return false;
    }

    private static bool TryExtractIpAddress(string raw, out string ip)
    {
        if (TryParseIpAndOptionalPort(raw, out ip, out _)) return true;
        return false;
    }

    private static bool IsTailscaleIpv4Address(IPAddress addr)
    {
        byte[] b = addr.GetAddressBytes();
        return b.Length == 4 && b[0] == 100 && (b[1] & 0xC0) == 64;
    }

    private static bool IsDirectCacheableAddress(string ipStr)
    {
        if (!IPAddress.TryParse(ipStr, out var addr)) return false;
        addr = addr.MapToIPv4IfMapped();
        if (IPAddress.IsLoopback(addr)) return true;
        if (addr.AddressFamily == AddressFamily.InterNetwork)
        {
            byte[] b = addr.GetAddressBytes();
            if (b[0] == 10) return true;
            if (b[0] == 172 && b[1] >= 16 && b[1] <= 31) return true;
            if (b[0] == 192 && b[1] == 168) return true;
            if (b[0] == 100 && (b[1] & 0xC0) == 64) return true; // Tailscale / CGNAT mesh
            return false;
        }

        if (addr.AddressFamily == AddressFamily.InterNetworkV6)
        {
            if (addr.IsIPv6LinkLocal) return true;
            byte[] b = addr.GetAddressBytes();
            return (b[0] & 0xFE) == 0xFC; // ULA fc00::/7
        }

        return false;
    }
}

file static class DirectIpExtensions
{
    public static IPAddress MapToIPv4IfMapped(this IPAddress addr) =>
        addr.IsIPv4MappedToIPv6 ? addr.MapToIPv4() : addr;
}
