using System.Buffers.Binary;
using System.Collections.Concurrent;
using System.Diagnostics;
using System.Net;
using System.Net.Sockets;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;
using Osmium.Core.Interop;
using Osmium.Core.Network;

namespace Osmium.Core.Services;

public sealed record LocalUsbIpDeviceInfo(
    string BusId,
    string Description,
    string InstanceId,
    bool IsBound,
    bool IsAttachedElsewhere);

public sealed record RemoteUsbIpAttachResult(
    bool Ok,
    string BusId,
    int HostVhciPort,
    string? Error);

internal static class UsbIpTunnelCodec
{
    // Wire format over AuxTransferType.UsbIpTunnel:
    // [byte kind: 1=CtrlJson, 2=StreamOpen, 3=StreamData, 4=StreamClose]
    // For CtrlJson: [1][utf8 json]
    // For Stream*:  [kind:1][uint32 connId LE][uint32 seq LE][payload...]
    public const byte KindCtrlJson = 1;
    public const byte KindStreamOpen = 2;
    public const byte KindStreamData = 3;
    public const byte KindStreamClose = 4;

    public static byte[] PackCtrl(UsbIpCtrlMsg msg)
    {
        byte[] json = JsonSerializer.SerializeToUtf8Bytes(msg);
        byte[] buf = new byte[1 + json.Length];
        buf[0] = KindCtrlJson;
        Buffer.BlockCopy(json, 0, buf, 1, json.Length);
        return buf;
    }

    public static byte[] PackStream(byte kind, uint connId, uint seq, ReadOnlySpan<byte> data)
    {
        byte[] buf = new byte[9 + data.Length];
        buf[0] = kind;
        BinaryPrimitives.WriteUInt32LittleEndian(buf.AsSpan(1, 4), connId);
        BinaryPrimitives.WriteUInt32LittleEndian(buf.AsSpan(5, 4), seq);
        if (data.Length > 0) data.CopyTo(buf.AsSpan(9));
        return buf;
    }
}

internal sealed class UsbIpCtrlMsg
{
    [JsonPropertyName("id")] public string Id { get; set; } = string.Empty;
    [JsonPropertyName("dir")] public string Dir { get; set; } = "req";
    [JsonPropertyName("op")] public string Op { get; set; } = string.Empty; // attach | detach
    [JsonPropertyName("ok")] public bool Ok { get; set; }
    [JsonPropertyName("busId")] public string? BusId { get; set; }
    [JsonPropertyName("port")] public int VhciPort { get; set; }
    [JsonPropertyName("err")] public string? Err { get; set; }
}

internal sealed class OrderedTcpStreamState : IDisposable
{
    private readonly object _rxLock = new();
    private readonly SortedDictionary<uint, (byte Kind, byte[] Data)> _reorder = new();
    private uint _nextRxSeq = 1;
    private uint _nextTxSeq;
    private TcpClient? _client;
    private NetworkStream? _stream;
    private volatile bool _closed;

    public uint ConnId { get; }
    public NetworkStream? Stream => _stream;

    public OrderedTcpStreamState(uint connId, TcpClient? client = null)
    {
        ConnId = connId;
        if (client != null)
        {
            AttachClient(client);
        }
    }

    public void AttachClient(TcpClient client)
    {
        List<(byte Kind, byte[] Data)>? ready = null;
        lock (_rxLock)
        {
            if (_closed)
            {
                try { client.Close(); } catch { }
                return;
            }

            client.NoDelay = true;
            _client = client;
            _stream = client.GetStream();
            while (_reorder.Remove(_nextRxSeq, out var item))
            {
                ready ??= [];
                ready.Add(item);
                _nextRxSeq++;
            }
        }

        FlushReady(ready);
    }

    public uint NextTxSeq() => Interlocked.Increment(ref _nextTxSeq);

    public void EnqueueIncoming(uint seq, byte kind, byte[] data)
    {
        if (_closed) return;
        List<(byte Kind, byte[] Data)>? ready = null;
        lock (_rxLock)
        {
            if (_closed || seq < _nextRxSeq) return;
            _reorder[seq] = (kind, data);
            if (_stream == null) return;
            while (_reorder.Remove(_nextRxSeq, out var item))
            {
                ready ??= [];
                ready.Add(item);
                _nextRxSeq++;
            }
        }

        FlushReady(ready);
    }

    private void FlushReady(List<(byte Kind, byte[] Data)>? ready)
    {
        if (ready == null) return;
        var stream = _stream;
        if (stream == null) return;
        foreach (var (k, payload) in ready)
        {
            if (k == UsbIpTunnelCodec.KindStreamClose)
            {
                Dispose();
                return;
            }

            if (payload.Length > 0)
            {
                try
                {
                    stream.Write(payload, 0, payload.Length);
                }
                catch
                {
                    Dispose();
                    return;
                }
            }
        }
    }

    public void Dispose()
    {
        if (_closed) return;
        _closed = true;
        try { _stream?.Close(); } catch { }
        try { _client?.Close(); } catch { }
    }
}

/// <summary>
/// Controller-side Scheme A Native USB/IP Raw Device Passthrough:
/// enumerates local physical USB devices via `usbipd-win`, binds them on demand, and tunnels
/// standard USB/IP v1.1.1 TCP traffic (127.0.0.1:3240) over Osmium's encrypted AuxTransferChannel
/// directly into the Host PC's WHQL-signed `usbip2_ude.sys` virtual host controller.
/// </summary>
public sealed class RemoteUsbIpController : IDisposable
{
    private const int TunnelChunkBytes = 32 * 1024;
    private readonly AuxTransferChannel _channel;
    private readonly LoggingService? _log;
    private readonly ConcurrentDictionary<string, int> _attachedBusToHostPort = new(StringComparer.OrdinalIgnoreCase);
    private readonly ConcurrentDictionary<string, TaskCompletionSource<UsbIpCtrlMsg>> _pendingCtrl = new(StringComparer.Ordinal);
    private readonly ConcurrentDictionary<uint, OrderedTcpStreamState> _streams = new();
    private int _ctrlSeq;
    private volatile bool _disposed;

    public IReadOnlyDictionary<string, int> AttachedBusIds => _attachedBusToHostPort;

    public RemoteUsbIpController(AuxTransferChannel channel, LoggingService? log = null)
    {
        _channel = channel;
        _log = log;
        _channel.UsbIpTunnelReceived += OnTunnelPacketReceived;
    }

    public static string? ResolveUsbipdExePath()
    {
        string defaultPath = Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles),
            "usbipd-win",
            "usbipd.exe");
        if (File.Exists(defaultPath)) return defaultPath;

        string? pathEnv = Environment.GetEnvironmentVariable("PATH");
        if (!string.IsNullOrEmpty(pathEnv))
        {
            foreach (string dir in pathEnv.Split(Path.PathSeparator, StringSplitOptions.RemoveEmptyEntries))
            {
                try
                {
                    string cand = Path.Combine(dir.Trim(), "usbipd.exe");
                    if (File.Exists(cand)) return cand;
                }
                catch
                {
                }
            }
        }

        return null;
    }

    public static bool IsUsbipdInstalled() => !string.IsNullOrEmpty(ResolveUsbipdExePath());

    public static async Task<List<LocalUsbIpDeviceInfo>> EnumeratePhysicalUsbDevicesAsync(CancellationToken ct = default)
    {
        var list = new List<LocalUsbIpDeviceInfo>();
        string? exe = ResolveUsbipdExePath();
        if (string.IsNullOrEmpty(exe)) return list;

        try
        {
            var psi = new ProcessStartInfo(exe, "state")
            {
                UseShellExecute = false,
                CreateNoWindow = true,
                RedirectStandardOutput = true,
                RedirectStandardError = true,
                StandardOutputEncoding = Encoding.UTF8
            };
            using var proc = Process.Start(psi);
            if (proc == null) return list;
            using var cts = CancellationTokenSource.CreateLinkedTokenSource(ct);
            cts.CancelAfter(6000);
            string json = await proc.StandardOutput.ReadToEndAsync(cts.Token);
            await proc.WaitForExitAsync(cts.Token);
            if (proc.ExitCode != 0 || string.IsNullOrWhiteSpace(json)) return list;

            using var doc = JsonDocument.Parse(json);
            if (!doc.RootElement.TryGetProperty("Devices", out var devicesEl) ||
                devicesEl.ValueKind != JsonValueKind.Array)
            {
                return list;
            }

            foreach (var d in devicesEl.EnumerateArray())
            {
                string busId = d.TryGetProperty("BusId", out var bEl) && bEl.ValueKind == JsonValueKind.String
                    ? (bEl.GetString() ?? string.Empty).Trim()
                    : string.Empty;
                if (string.IsNullOrEmpty(busId)) continue; // Skip unplugged persisted devices

                string desc = d.TryGetProperty("Description", out var descEl) && descEl.ValueKind == JsonValueKind.String
                    ? (descEl.GetString() ?? string.Empty).Trim()
                    : busId;
                string instId = d.TryGetProperty("InstanceId", out var instEl) && instEl.ValueKind == JsonValueKind.String
                    ? (instEl.GetString() ?? string.Empty).Trim()
                    : string.Empty;
                bool isBound = d.TryGetProperty("PersistedGuid", out var guidEl) && guidEl.ValueKind == JsonValueKind.String &&
                               !string.IsNullOrWhiteSpace(guidEl.GetString());
                bool attached = d.TryGetProperty("ClientIPAddress", out var ipEl) && ipEl.ValueKind == JsonValueKind.String &&
                                !string.IsNullOrWhiteSpace(ipEl.GetString());

                list.Add(new LocalUsbIpDeviceInfo(busId, desc, instId, isBound, attached));
            }
        }
        catch
        {
        }

        return list;
    }

    public static async Task<bool> EnsureDeviceBoundAsync(string busId, CancellationToken ct = default)
    {
        string? exe = ResolveUsbipdExePath();
        if (string.IsNullOrEmpty(exe) || string.IsNullOrWhiteSpace(busId)) return false;

        try
        {
            // First try directly (succeeds if already elevated or already bound)
            var psiDirect = new ProcessStartInfo(exe, $"bind --busid {busId}")
            {
                UseShellExecute = false,
                CreateNoWindow = true,
                RedirectStandardOutput = true,
                RedirectStandardError = true
            };
            using (var proc = Process.Start(psiDirect))
            {
                if (proc != null)
                {
                    await proc.WaitForExitAsync(ct);
                    if (proc.ExitCode == 0) return true;
                }
            }

            // Elevated UAC bind (one-time per USB device; persisted by usbipd-win across reboots)
            var psiElevated = new ProcessStartInfo(exe, $"bind --busid {busId}")
            {
                UseShellExecute = true,
                Verb = "runas",
                WindowStyle = ProcessWindowStyle.Hidden
            };
            using var elevProc = Process.Start(psiElevated);
            if (elevProc != null)
            {
                await elevProc.WaitForExitAsync(ct);
                return elevProc.ExitCode == 0;
            }
        }
        catch
        {
        }

        return false;
    }

    public async Task<RemoteUsbIpAttachResult> AttachDeviceToHostAsync(LocalUsbIpDeviceInfo device, CancellationToken ct = default)
    {
        if (_disposed) return new RemoteUsbIpAttachResult(false, device.BusId, 0, "会话已结束");
        if (!IsUsbipdInstalled())
            return new RemoteUsbIpAttachResult(false, device.BusId, 0, "本机未安装 usbipd-win");

        if (!device.IsBound)
        {
            bool bound = await EnsureDeviceBoundAsync(device.BusId, ct);
            if (!bound)
            {
                return new RemoteUsbIpAttachResult(false, device.BusId, 0, "共享 USB 设备失败（请在 UAC 提示中允许 usbipd bind）");
            }
        }

        var req = new UsbIpCtrlMsg
        {
            Id = $"ua{Interlocked.Increment(ref _ctrlSeq)}",
            Dir = "req",
            Op = "attach",
            BusId = device.BusId
        };

        var res = await SendCtrlAsync(req, TimeSpan.FromSeconds(15), ct);
        if (res == null || !res.Ok || res.VhciPort <= 0)
        {
            return new RemoteUsbIpAttachResult(false, device.BusId, 0, res?.Err ?? "远端 USB/IP 直通附加失败");
        }

        _attachedBusToHostPort[device.BusId] = res.VhciPort;
        return new RemoteUsbIpAttachResult(true, device.BusId, res.VhciPort, null);
    }

    public async Task<bool> DetachDeviceFromHostAsync(string busId, CancellationToken ct = default)
    {
        if (!_attachedBusToHostPort.TryRemove(busId, out int port)) return true;
        if (_disposed) return true;

        var req = new UsbIpCtrlMsg
        {
            Id = $"ud{Interlocked.Increment(ref _ctrlSeq)}",
            Dir = "req",
            Op = "detach",
            BusId = busId,
            VhciPort = port
        };
        var res = await SendCtrlAsync(req, TimeSpan.FromSeconds(8), ct);
        return res?.Ok == true;
    }

    private async Task<UsbIpCtrlMsg?> SendCtrlAsync(UsbIpCtrlMsg req, TimeSpan timeout, CancellationToken ct)
    {
        var tcs = new TaskCompletionSource<UsbIpCtrlMsg>(TaskCreationOptions.RunContinuationsAsynchronously);
        _pendingCtrl[req.Id] = tcs;
        try
        {
            if (!_channel.SendUsbIpTunnel(UsbIpTunnelCodec.PackCtrl(req))) return null;
            using var cts = CancellationTokenSource.CreateLinkedTokenSource(ct);
            cts.CancelAfter(timeout);
            using var reg = cts.Token.Register(() => tcs.TrySetCanceled());
            return await tcs.Task;
        }
        catch
        {
            return null;
        }
        finally
        {
            _pendingCtrl.TryRemove(req.Id, out _);
        }
    }

    private void OnTunnelPacketReceived(byte[] packet)
    {
        if (_disposed || packet == null || packet.Length < 2) return;
        byte kind = packet[0];

        if (kind == UsbIpTunnelCodec.KindCtrlJson)
        {
            try
            {
                var msg = JsonSerializer.Deserialize<UsbIpCtrlMsg>(packet.AsSpan(1));
                if (msg != null && string.Equals(msg.Dir, "res", StringComparison.Ordinal) &&
                    _pendingCtrl.TryRemove(msg.Id, out var tcs))
                {
                    tcs.TrySetResult(msg);
                }
            }
            catch
            {
            }

            return;
        }

        if (packet.Length < 9) return;
        uint connId = BinaryPrimitives.ReadUInt32LittleEndian(packet.AsSpan(1, 4));
        uint seq = BinaryPrimitives.ReadUInt32LittleEndian(packet.AsSpan(5, 4));

        if (kind == UsbIpTunnelCodec.KindStreamOpen)
        {
            var stPending = _streams.GetOrAdd(connId, id => new OrderedTcpStreamState(id));
            _ = Task.Run(() => OpenLocalUsbipdStreamAsync(stPending));
            return;
        }

        var st = _streams.GetOrAdd(connId, id => new OrderedTcpStreamState(id));
        byte[] payload = packet.Length > 9 ? packet.AsSpan(9).ToArray() : [];
        st.EnqueueIncoming(seq, kind, payload);
        if (kind == UsbIpTunnelCodec.KindStreamClose)
        {
            _streams.TryRemove(connId, out _);
        }
    }

    private async Task OpenLocalUsbipdStreamAsync(OrderedTcpStreamState st)
    {
        uint connId = st.ConnId;
        var tcp = new TcpClient();
        try
        {
            await tcp.ConnectAsync(IPAddress.Loopback, 3240);
            st.AttachClient(tcp);
            var stream = st.Stream;
            if (stream == null) return;

            byte[] buf = new byte[TunnelChunkBytes];
            while (!_disposed)
            {
                int r = await stream.ReadAsync(buf);
                if (r <= 0) break;
                uint seq = st.NextTxSeq();
                _channel.SendUsbIpTunnel(UsbIpTunnelCodec.PackStream(
                    UsbIpTunnelCodec.KindStreamData, connId, seq, buf.AsSpan(0, r)));
            }
        }
        catch (Exception ex)
        {
            _log?.Warn($"RemoteUsbIpController stream {connId} ended: {ex.Message}");
        }
        finally
        {
            _streams.TryRemove(connId, out _);
            uint closeSeq = st.NextTxSeq();
            _channel.SendUsbIpTunnel(UsbIpTunnelCodec.PackStream(
                UsbIpTunnelCodec.KindStreamClose, connId, closeSeq, ReadOnlySpan<byte>.Empty));
            st.Dispose();
        }
    }

    public void Dispose()
    {
        if (_disposed) return;
        _disposed = true;
        _channel.UsbIpTunnelReceived -= OnTunnelPacketReceived;
        foreach (var kv in _pendingCtrl) kv.Value.TrySetCanceled();
        _pendingCtrl.Clear();
        foreach (var kv in _streams) kv.Value.Dispose();
        _streams.Clear();
        _attachedBusToHostPort.Clear();
    }
}

/// <summary>
/// Host-side Scheme A Native USB/IP Raw Device Receiver:
/// listens on a local loopback TCP port, tunnels every URB connection from Host's WHQL `usbip2_ude.sys`
/// to Controller's `usbipd` daemon over Osmium's encrypted AuxTransferChannel, and cleanly detaches
/// all VHCI ports on disconnect.
/// </summary>
public sealed class RemoteUsbIpHost : IDisposable
{
    private const int TunnelChunkBytes = 32 * 1024;
    private readonly AuxTransferChannel _channel;
    private readonly Func<bool> _isAllowed;
    private readonly LoggingService? _log;
    private readonly ConcurrentDictionary<int, string> _attachedPorts = new();
    private readonly ConcurrentDictionary<uint, OrderedTcpStreamState> _streams = new();
    private readonly object _listenerLock = new();
    private TcpListener? _listener;
    private CancellationTokenSource? _listenerCts;
    private ushort _listenPort;
    private int _nextConnId;
    private volatile bool _disposed;

    public RemoteUsbIpHost(AuxTransferChannel channel, Func<bool> isAllowed, LoggingService? log = null)
    {
        _channel = channel;
        _isAllowed = isAllowed;
        _log = log;
        _channel.UsbIpTunnelReceived += OnTunnelPacketReceived;
    }

    private void OnTunnelPacketReceived(byte[] packet)
    {
        if (_disposed || packet == null || packet.Length < 2) return;
        byte kind = packet[0];

        if (kind == UsbIpTunnelCodec.KindCtrlJson)
        {
            try
            {
                var req = JsonSerializer.Deserialize<UsbIpCtrlMsg>(packet.AsSpan(1));
                if (req != null && string.Equals(req.Dir, "req", StringComparison.Ordinal))
                {
                    _ = Task.Run(() => HandleCtrlRequest(req));
                }
            }
            catch
            {
            }

            return;
        }

        if (packet.Length < 9) return;
        uint connId = BinaryPrimitives.ReadUInt32LittleEndian(packet.AsSpan(1, 4));
        uint seq = BinaryPrimitives.ReadUInt32LittleEndian(packet.AsSpan(5, 4));
        if (_streams.TryGetValue(connId, out var st))
        {
            byte[] payload = packet.Length > 9 ? packet.AsSpan(9).ToArray() : [];
            st.EnqueueIncoming(seq, kind, payload);
            if (kind == UsbIpTunnelCodec.KindStreamClose)
            {
                _streams.TryRemove(connId, out _);
            }
        }
    }

    private void HandleCtrlRequest(UsbIpCtrlMsg req)
    {
        var res = new UsbIpCtrlMsg
        {
            Id = req.Id,
            Dir = "res",
            Op = req.Op,
            BusId = req.BusId
        };

        try
        {
            if (!_isAllowed())
            {
                res.Ok = false;
                res.Err = "被控端未开启远程控制/设备接入权限";
                _channel.SendUsbIpTunnel(UsbIpTunnelCodec.PackCtrl(res));
                return;
            }

            if (req.Op == "attach")
            {
                if (string.IsNullOrWhiteSpace(req.BusId))
                {
                    res.Ok = false;
                    res.Err = "无效的 USB BusId";
                    _channel.SendUsbIpTunnel(UsbIpTunnelCodec.PackCtrl(res));
                    return;
                }

                EnsureLoopbackListenerStarted();
                int ok = NativeMethods.Osmium_UsbIpAttachRemoteTcp(
                    req.BusId.Trim(), _listenPort, out int vhciPort, out uint win32Err);
                if (ok != 0 && vhciPort > 0)
                {
                    _attachedPorts[vhciPort] = req.BusId.Trim();
                    res.Ok = true;
                    res.VhciPort = vhciPort;
                    _log?.Info($"RemoteUsbIpHost attached remote USB {req.BusId} -> VHCI port {vhciPort}");
                }
                else
                {
                    res.Ok = false;
                    res.Err = win32Err == 2
                        ? "被控端未安装或未启动 usbip2_ude.sys 虚拟 USB 总线驱动"
                        : $"被控端挂载 USB/IP 设备失败 (Win32 err={win32Err})";
                }
            }
            else if (req.Op == "detach")
            {
                if (req.VhciPort > 0)
                {
                    _attachedPorts.TryRemove(req.VhciPort, out _);
                    NativeMethods.Osmium_UsbIpDetachPort(req.VhciPort);
                    _log?.Info($"RemoteUsbIpHost detached VHCI port {req.VhciPort}");
                }

                res.Ok = true;
            }
            else
            {
                res.Ok = false;
                res.Err = "Unsupported op";
            }
        }
        catch (Exception ex)
        {
            res.Ok = false;
            res.Err = ex.Message;
        }

        _channel.SendUsbIpTunnel(UsbIpTunnelCodec.PackCtrl(res));
    }

    private void EnsureLoopbackListenerStarted()
    {
        lock (_listenerLock)
        {
            if (_listener != null) return;
            var listener = new TcpListener(IPAddress.Loopback, 0);
            listener.Start(16);
            _listenPort = (ushort)((IPEndPoint)listener.LocalEndpoint).Port;
            _listener = listener;
            _listenerCts = new CancellationTokenSource();
            var ct = _listenerCts.Token;
            _ = Task.Run(() => AcceptLoopAsync(listener, ct), ct);
            _log?.Info($"RemoteUsbIpHost loopback USB/IP tunnel listening on 127.0.0.1:{_listenPort}");
        }
    }

    private async Task AcceptLoopAsync(TcpListener listener, CancellationToken ct)
    {
        while (!ct.IsCancellationRequested && !_disposed)
        {
            try
            {
                TcpClient client = await listener.AcceptTcpClientAsync(ct);
                uint connId = unchecked((uint)Interlocked.Increment(ref _nextConnId));
                var st = new OrderedTcpStreamState(connId, client);
                _streams[connId] = st;

                _channel.SendUsbIpTunnel(UsbIpTunnelCodec.PackStream(
                    UsbIpTunnelCodec.KindStreamOpen, connId, 0, ReadOnlySpan<byte>.Empty));

                _ = Task.Run(() => PumpHostToControllerAsync(st), ct);
            }
            catch (OperationCanceledException)
            {
                break;
            }
            catch
            {
                if (_disposed) break;
                await Task.Delay(50, ct);
            }
        }
    }

    private async Task PumpHostToControllerAsync(OrderedTcpStreamState st)
    {
        var stream = st.Stream;
        if (stream == null) return;
        byte[] buf = new byte[TunnelChunkBytes];
        try
        {
            while (!_disposed)
            {
                int r = await stream.ReadAsync(buf);
                if (r <= 0) break;
                uint seq = st.NextTxSeq();
                _channel.SendUsbIpTunnel(UsbIpTunnelCodec.PackStream(
                    UsbIpTunnelCodec.KindStreamData, st.ConnId, seq, buf.AsSpan(0, r)));
            }
        }
        catch
        {
        }
        finally
        {
            _streams.TryRemove(st.ConnId, out _);
            uint closeSeq = st.NextTxSeq();
            _channel.SendUsbIpTunnel(UsbIpTunnelCodec.PackStream(
                UsbIpTunnelCodec.KindStreamClose, st.ConnId, closeSeq, ReadOnlySpan<byte>.Empty));
            st.Dispose();
        }
    }

    public void Dispose()
    {
        if (_disposed) return;
        _disposed = true;
        _channel.UsbIpTunnelReceived -= OnTunnelPacketReceived;

        foreach (int port in _attachedPorts.Keys.ToList())
        {
            try { NativeMethods.Osmium_UsbIpDetachPort(port); } catch { }
        }

        _attachedPorts.Clear();
        foreach (var kv in _streams) kv.Value.Dispose();
        _streams.Clear();

        lock (_listenerLock)
        {
            try { _listenerCts?.Cancel(); } catch { }
            try { _listener?.Stop(); } catch { }
            _listenerCts?.Dispose();
            _listenerCts = null;
            _listener = null;
        }
    }
}
