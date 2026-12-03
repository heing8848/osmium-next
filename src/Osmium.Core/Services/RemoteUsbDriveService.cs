using System.Buffers.Binary;
using System.Collections.Concurrent;
using System.Diagnostics;
using System.Globalization;
using System.Net;
using System.Net.Sockets;
using System.Runtime.InteropServices;
using System.Security;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;
using Microsoft.Win32;
using Osmium.Core.Interop;
using Osmium.Core.Network;

namespace Osmium.Core.Services;

public sealed record LocalUsbDriveInfo(
    string DriveId,
    string RootPath,
    string VolumeLabel,
    string FileSystem,
    long TotalBytes,
    long FreeBytes,
    bool IsUsbBus,
    bool IsCustomFolder = false)
{
    public string DisplayName
    {
        get
        {
            if (IsCustomFolder)
            {
                string folderName = Path.GetFileName(RootPath.TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar));
                return string.IsNullOrWhiteSpace(folderName) ? RootPath : $"{folderName} ({RootPath})";
            }

            string letter = RootPath.TrimEnd('\\');
            string label = string.IsNullOrWhiteSpace(VolumeLabel) ? "USB 存储设备" : VolumeLabel;
            return $"{label} ({letter})";
        }
    }

    public string SizeSummary => TotalBytes > 0
        ? $"{FormatSize(FreeBytes)} 可用 / 共 {FormatSize(TotalBytes)}"
        : (IsCustomFolder ? "共享文件夹" : "外部存储");

    private static string FormatSize(long bytes)
    {
        if (bytes >= 1024L * 1024 * 1024 * 1024) return $"{bytes / (1024.0 * 1024 * 1024 * 1024):F2} TB";
        if (bytes >= 1024L * 1024 * 1024) return $"{bytes / (1024.0 * 1024 * 1024):F1} GB";
        if (bytes >= 1024L * 1024) return $"{bytes / (1024.0 * 1024):F0} MB";
        return $"{Math.Max(0, bytes / 1024.0):F0} KB";
    }
}

public sealed record RemoteUsbMountResult(
    bool Ok,
    string DriveId,
    string? DriveLetter,
    string? UncPath,
    string? Error);

internal static class UsbDriveRpcCodec
{
    public static readonly JsonSerializerOptions JsonOpts = new()
    {
        DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull
    };

    public static byte[] Pack(UsbDriveRpcMsg msg, byte[]? binaryData = null)
    {
        byte[] jsonBytes = JsonSerializer.SerializeToUtf8Bytes(msg, JsonOpts);
        int binLen = binaryData?.Length ?? 0;
        byte[] buf = new byte[4 + jsonBytes.Length + binLen];
        BinaryPrimitives.WriteInt32LittleEndian(buf.AsSpan(0, 4), jsonBytes.Length);
        Buffer.BlockCopy(jsonBytes, 0, buf, 4, jsonBytes.Length);
        if (binLen > 0 && binaryData != null)
        {
            Buffer.BlockCopy(binaryData, 0, buf, 4 + jsonBytes.Length, binLen);
        }

        return buf;
    }

    public static (UsbDriveRpcMsg? Msg, byte[] Binary) Unpack(byte[] packet)
    {
        if (packet == null || packet.Length < 4) return (null, []);
        int jsonLen = BinaryPrimitives.ReadInt32LittleEndian(packet.AsSpan(0, 4));
        if (jsonLen <= 0 || 4 + jsonLen > packet.Length) return (null, []);
        try
        {
            var msg = JsonSerializer.Deserialize<UsbDriveRpcMsg>(packet.AsSpan(4, jsonLen), JsonOpts);
            int binLen = packet.Length - (4 + jsonLen);
            byte[] bin = binLen > 0 ? packet.AsSpan(4 + jsonLen, binLen).ToArray() : [];
            return (msg, bin);
        }
        catch
        {
            return (null, []);
        }
    }
}

internal sealed class UsbDriveRpcMsg
{
    [JsonPropertyName("id")] public string Id { get; set; } = string.Empty;
    [JsonPropertyName("dir")] public string Dir { get; set; } = "req"; // "req" | "res"
    [JsonPropertyName("op")] public string Op { get; set; } = string.Empty;
    [JsonPropertyName("ok")] public bool Ok { get; set; }
    [JsonPropertyName("err")] public string? Err { get; set; }
    [JsonPropertyName("driveId")] public string? DriveId { get; set; }
    [JsonPropertyName("label")] public string? Label { get; set; }
    [JsonPropertyName("path")] public string? Path { get; set; }
    [JsonPropertyName("dst")] public string? DstPath { get; set; }
    [JsonPropertyName("off")] public long Offset { get; set; }
    [JsonPropertyName("len")] public int Length { get; set; }
    [JsonPropertyName("trunc")] public bool Truncate { get; set; }
    [JsonPropertyName("letter")] public string? DriveLetter { get; set; }
    [JsonPropertyName("unc")] public string? UncPath { get; set; }
    [JsonPropertyName("exists")] public bool Exists { get; set; }
    [JsonPropertyName("isDir")] public bool IsDir { get; set; }
    [JsonPropertyName("size")] public long Size { get; set; }
    [JsonPropertyName("mtime")] public long MtimeUtcMs { get; set; }
    [JsonPropertyName("ctime")] public long CtimeUtcMs { get; set; }
    [JsonPropertyName("entries")] public List<UsbDriveFsEntry>? Entries { get; set; }
}

internal sealed class UsbDriveFsEntry
{
    [JsonPropertyName("n")] public string Name { get; set; } = string.Empty;
    [JsonPropertyName("d")] public bool IsDir { get; set; }
    [JsonPropertyName("s")] public long Size { get; set; }
    [JsonPropertyName("m")] public long MtimeUtcMs { get; set; }
    [JsonPropertyName("c")] public long CtimeUtcMs { get; set; }
}

/// <summary>
/// Controller-side Zero-Driver Remote USB Drive provider:
/// detects plugged-in USB flash drives / external USB disks and serves them securely
/// to the remote Host PC's loopback WebDAV mounter over Osmium's encrypted AuxTransferChannel.
/// </summary>
public sealed class RemoteUsbDriveController : IDisposable
{
    private const int MaxReadChunkBytes = 512 * 1024;
    private readonly AuxTransferChannel _channel;
    private readonly LoggingService? _log;
    private readonly ConcurrentDictionary<string, string> _sharedRoots = new(StringComparer.OrdinalIgnoreCase);
    private readonly ConcurrentDictionary<string, string> _mountedRemoteLetters = new(StringComparer.OrdinalIgnoreCase);
    private readonly ConcurrentDictionary<string, TaskCompletionSource<(UsbDriveRpcMsg Msg, byte[] Bin)>> _pendingRpcs = new(StringComparer.Ordinal);
    private int _rpcSeq;
    private volatile bool _disposed;

    public IReadOnlyDictionary<string, string> MountedRemoteLetters => _mountedRemoteLetters;

    public RemoteUsbDriveController(AuxTransferChannel channel, LoggingService? log = null)
    {
        _channel = channel;
        _log = log;
        _channel.UsbDriveRpcReceived += OnRpcPacketReceived;
    }

    public static List<LocalUsbDriveInfo> EnumerateLocalUsbDrives()
    {
        var result = new List<LocalUsbDriveInfo>();
        string sysDriveRoot = Path.GetPathRoot(Environment.SystemDirectory) ?? "C:\\";

        foreach (var d in DriveInfo.GetDrives())
        {
            try
            {
                if (!d.IsReady) continue;
                string root = d.Name;
                if (string.Equals(root, sysDriveRoot, StringComparison.OrdinalIgnoreCase)) continue;

                bool isRemovable = d.DriveType == DriveType.Removable;
                bool isUsbBus = false;
                if (isRemovable || d.DriveType == DriveType.Fixed)
                {
                    isUsbBus = IsUsbStorageVolume(root);
                }

                if (!isRemovable && !isUsbBus) continue;

                string letter = root.TrimEnd('\\').TrimEnd(':');
                string driveId = $"usb_{letter.ToUpperInvariant()}";
                result.Add(new LocalUsbDriveInfo(
                    DriveId: driveId,
                    RootPath: root,
                    VolumeLabel: d.VolumeLabel ?? string.Empty,
                    FileSystem: d.DriveFormat ?? string.Empty,
                    TotalBytes: d.TotalSize,
                    FreeBytes: d.AvailableFreeSpace,
                    IsUsbBus: isUsbBus));
            }
            catch
            {
            }
        }

        return result;
    }

    public async Task<RemoteUsbMountResult> MountDriveOnHostAsync(LocalUsbDriveInfo drive, CancellationToken ct = default)
    {
        if (_disposed) return new RemoteUsbMountResult(false, drive.DriveId, null, null, "会话已结束");
        if (!Directory.Exists(drive.RootPath))
            return new RemoteUsbMountResult(false, drive.DriveId, null, null, "本地目录或驱动器不存在");

        string fullRoot = Path.GetFullPath(drive.RootPath);
        _sharedRoots[drive.DriveId] = fullRoot;

        var req = new UsbDriveRpcMsg
        {
            Id = $"m{Interlocked.Increment(ref _rpcSeq)}",
            Dir = "req",
            Op = "mount_drive",
            DriveId = drive.DriveId,
            Label = drive.DisplayName
        };

        var res = await SendRpcAsync(req, null, TimeSpan.FromSeconds(18), ct);
        if (res == null || !res.Value.Msg.Ok)
        {
            _sharedRoots.TryRemove(drive.DriveId, out _);
            return new RemoteUsbMountResult(
                false,
                drive.DriveId,
                null,
                null,
                res?.Msg.Err ?? "远端挂载超时或被控端 WebClient 服务未启动");
        }

        string? letter = res.Value.Msg.DriveLetter;
        if (!string.IsNullOrWhiteSpace(letter))
        {
            _mountedRemoteLetters[drive.DriveId] = letter;
        }

        return new RemoteUsbMountResult(true, drive.DriveId, letter, res.Value.Msg.UncPath, null);
    }

    public async Task<bool> UnmountDriveOnHostAsync(string driveId, CancellationToken ct = default)
    {
        _sharedRoots.TryRemove(driveId, out _);
        _mountedRemoteLetters.TryRemove(driveId, out _);
        if (_disposed) return true;

        var req = new UsbDriveRpcMsg
        {
            Id = $"u{Interlocked.Increment(ref _rpcSeq)}",
            Dir = "req",
            Op = "unmount_drive",
            DriveId = driveId
        };
        var res = await SendRpcAsync(req, null, TimeSpan.FromSeconds(8), ct);
        return res?.Msg.Ok == true;
    }

    public async Task<bool> OpenMountedDriveOnHostAsync(string driveId, CancellationToken ct = default)
    {
        if (_disposed) return false;
        var req = new UsbDriveRpcMsg
        {
            Id = $"o{Interlocked.Increment(ref _rpcSeq)}",
            Dir = "req",
            Op = "open_explorer",
            DriveId = driveId
        };
        var res = await SendRpcAsync(req, null, TimeSpan.FromSeconds(5), ct);
        return res?.Msg.Ok == true;
    }

    private async Task<(UsbDriveRpcMsg Msg, byte[] Bin)?> SendRpcAsync(
        UsbDriveRpcMsg req,
        byte[]? bin,
        TimeSpan timeout,
        CancellationToken ct)
    {
        var tcs = new TaskCompletionSource<(UsbDriveRpcMsg, byte[])>(TaskCreationOptions.RunContinuationsAsynchronously);
        _pendingRpcs[req.Id] = tcs;
        try
        {
            byte[] payload = UsbDriveRpcCodec.Pack(req, bin);
            if (!_channel.SendUsbDriveRpc(payload))
            {
                return null;
            }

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
            _pendingRpcs.TryRemove(req.Id, out _);
        }
    }

    private void OnRpcPacketReceived(byte[] packet)
    {
        if (_disposed) return;
        var (msg, bin) = UsbDriveRpcCodec.Unpack(packet);
        if (msg == null) return;

        if (string.Equals(msg.Dir, "res", StringComparison.Ordinal))
        {
            if (_pendingRpcs.TryRemove(msg.Id, out var tcs))
            {
                tcs.TrySetResult((msg, bin));
            }

            return;
        }

        _ = Task.Run(() => HandleIncomingFsRequest(msg, bin));
    }

    private void HandleIncomingFsRequest(UsbDriveRpcMsg req, byte[] reqBin)
    {
        var res = new UsbDriveRpcMsg
        {
            Id = req.Id,
            Dir = "res",
            Op = req.Op,
            DriveId = req.DriveId
        };
        byte[]? resBin = null;

        try
        {
            if (string.IsNullOrWhiteSpace(req.DriveId) || !_sharedRoots.TryGetValue(req.DriveId, out string? rootDir))
            {
                res.Ok = false;
                res.Err = "Drive not shared";
                _channel.SendUsbDriveRpc(UsbDriveRpcCodec.Pack(res));
                return;
            }

            if (!TryResolveSafePath(rootDir, req.Path ?? string.Empty, out string fullPath))
            {
                res.Ok = false;
                res.Err = "Invalid path";
                _channel.SendUsbDriveRpc(UsbDriveRpcCodec.Pack(res));
                return;
            }

            switch (req.Op)
            {
                case "stat":
                    if (Directory.Exists(fullPath))
                    {
                        var di = new DirectoryInfo(fullPath);
                        res.Ok = true;
                        res.Exists = true;
                        res.IsDir = true;
                        res.Size = 0;
                        res.MtimeUtcMs = new DateTimeOffset(di.LastWriteTimeUtc).ToUnixTimeMilliseconds();
                        res.CtimeUtcMs = new DateTimeOffset(di.CreationTimeUtc).ToUnixTimeMilliseconds();
                    }
                    else if (File.Exists(fullPath))
                    {
                        var fi = new FileInfo(fullPath);
                        res.Ok = true;
                        res.Exists = true;
                        res.IsDir = false;
                        res.Size = fi.Length;
                        res.MtimeUtcMs = new DateTimeOffset(fi.LastWriteTimeUtc).ToUnixTimeMilliseconds();
                        res.CtimeUtcMs = new DateTimeOffset(fi.CreationTimeUtc).ToUnixTimeMilliseconds();
                    }
                    else
                    {
                        res.Ok = true;
                        res.Exists = false;
                    }

                    break;

                case "list":
                    if (!Directory.Exists(fullPath))
                    {
                        res.Ok = false;
                        res.Err = "Not found";
                        break;
                    }

                    var list = new List<UsbDriveFsEntry>();
                    foreach (string entry in Directory.EnumerateFileSystemEntries(fullPath))
                    {
                        try
                        {
                            string name = Path.GetFileName(entry);
                            if (string.IsNullOrEmpty(name)) continue;
                            if (Directory.Exists(entry))
                            {
                                var di = new DirectoryInfo(entry);
                                if ((di.Attributes & (FileAttributes.System | FileAttributes.Hidden)) ==
                                    (FileAttributes.System | FileAttributes.Hidden))
                                {
                                    continue;
                                }

                                list.Add(new UsbDriveFsEntry
                                {
                                    Name = name,
                                    IsDir = true,
                                    Size = 0,
                                    MtimeUtcMs = new DateTimeOffset(di.LastWriteTimeUtc).ToUnixTimeMilliseconds(),
                                    CtimeUtcMs = new DateTimeOffset(di.CreationTimeUtc).ToUnixTimeMilliseconds()
                                });
                            }
                            else
                            {
                                var fi = new FileInfo(entry);
                                if ((fi.Attributes & (FileAttributes.System | FileAttributes.Hidden)) ==
                                    (FileAttributes.System | FileAttributes.Hidden))
                                {
                                    continue;
                                }

                                list.Add(new UsbDriveFsEntry
                                {
                                    Name = name,
                                    IsDir = false,
                                    Size = fi.Length,
                                    MtimeUtcMs = new DateTimeOffset(fi.LastWriteTimeUtc).ToUnixTimeMilliseconds(),
                                    CtimeUtcMs = new DateTimeOffset(fi.CreationTimeUtc).ToUnixTimeMilliseconds()
                                });
                            }
                        }
                        catch
                        {
                        }
                    }

                    res.Ok = true;
                    res.Exists = true;
                    res.IsDir = true;
                    res.Entries = list;
                    break;

                case "read":
                    if (!File.Exists(fullPath))
                    {
                        res.Ok = false;
                        res.Err = "File not found";
                        break;
                    }

                    int reqLen = Math.Clamp(req.Length, 1, MaxReadChunkBytes);
                    using (var fs = new FileStream(fullPath, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete))
                    {
                        res.Size = fs.Length;
                        long off = Math.Max(0, req.Offset);
                        if (off >= fs.Length)
                        {
                            res.Ok = true;
                            res.Length = 0;
                            resBin = [];
                        }
                        else
                        {
                            fs.Seek(off, SeekOrigin.Begin);
                            int toRead = (int)Math.Min(reqLen, fs.Length - off);
                            byte[] buf = new byte[toRead];
                            int totalRead = 0;
                            while (totalRead < toRead)
                            {
                                int r = fs.Read(buf, totalRead, toRead - totalRead);
                                if (r <= 0) break;
                                totalRead += r;
                            }

                            if (totalRead != buf.Length) Array.Resize(ref buf, totalRead);
                            res.Ok = true;
                            res.Length = totalRead;
                            resBin = buf;
                        }
                    }

                    break;

                case "write":
                    string? parentDir = Path.GetDirectoryName(fullPath);
                    if (!string.IsNullOrEmpty(parentDir) && !Directory.Exists(parentDir))
                    {
                        Directory.CreateDirectory(parentDir);
                    }

                    FileMode mode = req.Truncate ? FileMode.Create : FileMode.OpenOrCreate;
                    using (var fs = new FileStream(fullPath, mode, FileAccess.Write, FileShare.Read))
                    {
                        if (!req.Truncate && req.Offset > 0)
                        {
                            fs.Seek(req.Offset, SeekOrigin.Begin);
                        }

                        if (reqBin.Length > 0)
                        {
                            fs.Write(reqBin, 0, reqBin.Length);
                        }

                        res.Size = fs.Length;
                    }

                    res.Ok = true;
                    res.Length = reqBin.Length;
                    break;

                case "mkdir":
                    Directory.CreateDirectory(fullPath);
                    res.Ok = true;
                    break;

                case "delete":
                    if (Directory.Exists(fullPath))
                    {
                        if (!string.Equals(fullPath.TrimEnd('\\'), rootDir.TrimEnd('\\'), StringComparison.OrdinalIgnoreCase))
                        {
                            Directory.Delete(fullPath, recursive: true);
                        }
                        res.Ok = true;
                    }
                    else if (File.Exists(fullPath))
                    {
                        File.Delete(fullPath);
                        res.Ok = true;
                    }
                    else
                    {
                        res.Ok = false;
                        res.Err = "Not found";
                    }

                    break;

                case "move":
                    if (!TryResolveSafePath(rootDir, req.DstPath ?? string.Empty, out string dstFull))
                    {
                        res.Ok = false;
                        res.Err = "Invalid destination";
                        break;
                    }

                    if (Directory.Exists(fullPath))
                    {
                        Directory.Move(fullPath, dstFull);
                        res.Ok = true;
                    }
                    else if (File.Exists(fullPath))
                    {
                        File.Move(fullPath, dstFull, overwrite: true);
                        res.Ok = true;
                    }
                    else
                    {
                        res.Ok = false;
                        res.Err = "Source not found";
                    }

                    break;

                default:
                    res.Ok = false;
                    res.Err = "Unsupported op";
                    break;
            }
        }
        catch (Exception ex)
        {
            res.Ok = false;
            res.Err = ex.Message;
            _log?.Warn($"RemoteUsbDriveController op={req.Op} failed: {ex.Message}");
        }

        _channel.SendUsbDriveRpc(UsbDriveRpcCodec.Pack(res, resBin));
    }

    private static bool TryResolveSafePath(string rootDir, string relPath, out string fullPath)
    {
        fullPath = string.Empty;
        try
        {
            string normRoot = Path.GetFullPath(rootDir);
            string rootPrefix = normRoot.TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar) +
                                Path.DirectorySeparatorChar;
            string cleaned = (relPath ?? string.Empty).Replace('/', Path.DirectorySeparatorChar).TrimStart(Path.DirectorySeparatorChar);
            string candidate = string.IsNullOrEmpty(cleaned)
                ? normRoot
                : Path.GetFullPath(Path.Combine(normRoot, cleaned));
            if (string.Equals(candidate.TrimEnd(Path.DirectorySeparatorChar), normRoot.TrimEnd(Path.DirectorySeparatorChar),
                    StringComparison.OrdinalIgnoreCase) ||
                candidate.StartsWith(rootPrefix, StringComparison.OrdinalIgnoreCase))
            {
                fullPath = candidate;
                return true;
            }
        }
        catch
        {
        }

        return false;
    }

    private static bool IsUsbStorageVolume(string driveRoot)
    {
        try
        {
            string letter = driveRoot.TrimEnd('\\');
            if (letter.Length < 2 || letter[1] != ':') return false;
            string devPath = $@"\\.\{letter[0]}:";
            IntPtr h = CreateFileW(devPath, 0, FileShareRead | FileShareWrite, IntPtr.Zero, OpenExisting, 0, IntPtr.Zero);
            if (h == InvalidHandleValue || h == IntPtr.Zero) return false;
            try
            {
                var query = new StoragePropertyQuery
                {
                    PropertyId = 0, // StorageDeviceProperty
                    QueryType = 0   // PropertyStandardQuery
                };
                byte[] outBuf = new byte[1024];
                if (DeviceIoControl(h, IoctlStorageQueryProperty, ref query, Marshal.SizeOf<StoragePropertyQuery>(),
                        outBuf, outBuf.Length, out uint bytesRet, IntPtr.Zero) && bytesRet >= 36)
                {
                    // STORAGE_DEVICE_DESCRIPTOR.BusType is at offset 28 (int32):
                    // 7 = BusTypeUsb, 12 = BusTypeSd, 13 = BusTypeMmc
                    int busType = BitConverter.ToInt32(outBuf, 28);
                    return busType is 7 or 12 or 13;
                }
            }
            finally
            {
                CloseHandle(h);
            }
        }
        catch
        {
        }

        return false;
    }

    public void Dispose()
    {
        if (_disposed) return;
        _disposed = true;
        _channel.UsbDriveRpcReceived -= OnRpcPacketReceived;
        foreach (var kv in _pendingRpcs)
        {
            kv.Value.TrySetCanceled();
        }

        _pendingRpcs.Clear();
        _sharedRoots.Clear();
        _mountedRemoteLetters.Clear();
    }

    private const uint FileShareRead = 0x00000001;
    private const uint FileShareWrite = 0x00000002;
    private const uint OpenExisting = 3;
    private const uint IoctlStorageQueryProperty = 0x002D1400;
    private static readonly IntPtr InvalidHandleValue = new(-1);

    [StructLayout(LayoutKind.Sequential)]
    private struct StoragePropertyQuery
    {
        public uint PropertyId;
        public uint QueryType;
        public byte AdditionalParameters;
    }

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern IntPtr CreateFileW(
        string lpFileName,
        uint dwDesiredAccess,
        uint dwShareMode,
        IntPtr lpSecurityAttributes,
        uint dwCreationDisposition,
        uint dwFlagsAndAttributes,
        IntPtr hTemplateFile);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool DeviceIoControl(
        IntPtr hDevice,
        uint dwIoControlCode,
        ref StoragePropertyQuery lpInBuffer,
        int nInBufferSize,
        byte[] lpOutBuffer,
        int nOutBufferSize,
        out uint lpBytesReturned,
        IntPtr lpOverlapped);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool CloseHandle(IntPtr hObject);
}

/// <summary>
/// Host-side Zero-Driver Remote USB Drive mounter:
/// runs an embedded loopback RFC 4918 WebDAV server (127.0.0.1:&lt;port&gt;) backed by Controller's USB RPCs
/// and mounts each shared USB drive as a native Windows drive letter (e.g. U:\) via Windows WebClient + net use.
/// Automatically unmounts all drives cleanly when the remote session ends.
/// </summary>
public sealed class RemoteUsbDriveHost : IDisposable
{
    private const int DavChunkSize = 256 * 1024;
    private readonly AuxTransferChannel _channel;
    private readonly LoggingService? _log;
    private readonly Func<bool> _isAllowed;
    private readonly ConcurrentDictionary<string, MountedDriveInfo> _mounted = new(StringComparer.OrdinalIgnoreCase);
    private readonly ConcurrentDictionary<string, TaskCompletionSource<(UsbDriveRpcMsg Msg, byte[] Bin)>> _pendingRpcs = new(StringComparer.Ordinal);
    private readonly object _serverLock = new();
    private TcpListener? _listener;
    private CancellationTokenSource? _serverCts;
    private int _listenPort;
    private int _rpcSeq;
    private volatile bool _disposed;

    private sealed record MountedDriveInfo(string DriveId, string Label, string DriveLetter, string UncPath);

    public RemoteUsbDriveHost(AuxTransferChannel channel, Func<bool> isAllowed, LoggingService? log = null)
    {
        _channel = channel;
        _isAllowed = isAllowed;
        _log = log;
        _channel.UsbDriveRpcReceived += OnRpcPacketReceived;
    }

    private void OnRpcPacketReceived(byte[] packet)
    {
        if (_disposed) return;
        var (msg, bin) = UsbDriveRpcCodec.Unpack(packet);
        if (msg == null) return;

        if (string.Equals(msg.Dir, "res", StringComparison.Ordinal))
        {
            if (_pendingRpcs.TryRemove(msg.Id, out var tcs))
            {
                tcs.TrySetResult((msg, bin));
            }

            return;
        }

        _ = Task.Run(() => HandleControllerControlRequestAsync(msg));
    }

    private async Task HandleControllerControlRequestAsync(UsbDriveRpcMsg req)
    {
        var res = new UsbDriveRpcMsg
        {
            Id = req.Id,
            Dir = "res",
            Op = req.Op,
            DriveId = req.DriveId
        };

        try
        {
            if (!_isAllowed())
            {
                res.Ok = false;
                res.Err = "被控端未开启文件传输/外部存储权限";
                _channel.SendUsbDriveRpc(UsbDriveRpcCodec.Pack(res));
                return;
            }

            string driveId = SanitizeDriveId(req.DriveId ?? string.Empty);
            if (string.IsNullOrEmpty(driveId))
            {
                res.Ok = false;
                res.Err = "无效的驱动器标识";
                _channel.SendUsbDriveRpc(UsbDriveRpcCodec.Pack(res));
                return;
            }

            if (req.Op == "mount_drive")
            {
                if (_mounted.TryGetValue(driveId, out var existing))
                {
                    res.Ok = true;
                    res.DriveLetter = existing.DriveLetter;
                    res.UncPath = existing.UncPath;
                    _channel.SendUsbDriveRpc(UsbDriveRpcCodec.Pack(res));
                    return;
                }

                bool wcReady = false;
                try
                {
                    wcReady = NativeMethods.Osmium_EnsureWebClientService() != 0;
                }
                catch
                {
                }

                if (!wcReady)
                {
                    res.Ok = false;
                    res.Err = "被控端 Windows WebClient 服务未运行（请确保已安装 Osmium 系统服务或在 services.msc 中启动 WebClient）";
                    _channel.SendUsbDriveRpc(UsbDriveRpcCodec.Pack(res));
                    return;
                }

                EnsureWebDavServerStarted();
                string label = string.IsNullOrWhiteSpace(req.Label) ? driveId : req.Label;
                string davUrl = $"http://127.0.0.1:{_listenPort}/OsmiumUSB/{driveId}";
                string uncPath = $@"\\127.0.0.1@{_listenPort}\DavWWWRoot\OsmiumUSB\{driveId}";

                // Pre-register drive in _mounted map so WebDAV PROPFIND/OPTIONS immediately recognize it during `net use`
                string letter = PickAvailableDriveLetter();
                if (string.IsNullOrEmpty(letter))
                {
                    res.Ok = false;
                    res.Err = "被控端没有空闲盘符可供挂载";
                    _channel.SendUsbDriveRpc(UsbDriveRpcCodec.Pack(res));
                    return;
                }

                var info = new MountedDriveInfo(driveId, label, letter, uncPath);
                _mounted[driveId] = info;

                var (netOk, netErr) = await RunNetUseAsync($"{letter} \"{davUrl}\" /persistent:no", 12000);
                if (!netOk)
                {
                    _mounted.TryRemove(driveId, out _);
                    res.Ok = false;
                    res.Err = string.IsNullOrWhiteSpace(netErr)
                        ? "挂载远程 U 盘盘符失败（WebClient 连接未就绪）"
                        : $"挂载盘符失败: {netErr}";
                    _channel.SendUsbDriveRpc(UsbDriveRpcCodec.Pack(res));
                    return;
                }

                TrySetFriendlyDriveLabel(_listenPort, driveId, $"远程USB · {label}");
                _log?.Info($"RemoteUsbDriveHost mounted {driveId} ({label}) -> {letter} ({davUrl})");
                res.Ok = true;
                res.DriveLetter = letter;
                res.UncPath = uncPath;
            }
            else if (req.Op == "unmount_drive")
            {
                if (_mounted.TryRemove(driveId, out var info))
                {
                    await RunNetUseAsync($"{info.DriveLetter} /delete /y", 6000);
                    _log?.Info($"RemoteUsbDriveHost unmounted {driveId} ({info.DriveLetter})");
                }

                res.Ok = true;
            }
            else if (req.Op == "open_explorer")
            {
                if (_mounted.TryGetValue(driveId, out var info))
                {
                    try
                    {
                        Process.Start(new ProcessStartInfo("explorer.exe", info.DriveLetter + "\\")
                        {
                            UseShellExecute = true
                        });
                        res.Ok = true;
                    }
                    catch (Exception ex)
                    {
                        res.Ok = false;
                        res.Err = ex.Message;
                    }
                }
                else
                {
                    res.Ok = false;
                    res.Err = "Drive not mounted";
                }
            }
            else
            {
                res.Ok = false;
                res.Err = "Unsupported control op";
            }
        }
        catch (Exception ex)
        {
            res.Ok = false;
            res.Err = ex.Message;
            _log?.Warn($"RemoteUsbDriveHost control op={req.Op} failed: {ex.Message}");
        }

        _channel.SendUsbDriveRpc(UsbDriveRpcCodec.Pack(res));
    }

    private void EnsureWebDavServerStarted()
    {
        lock (_serverLock)
        {
            if (_listener != null) return;
            var listener = new TcpListener(IPAddress.Loopback, 0);
            listener.Start(32);
            _listenPort = ((IPEndPoint)listener.LocalEndpoint).Port;
            _listener = listener;
            _serverCts = new CancellationTokenSource();
            var ct = _serverCts.Token;
            _ = Task.Run(() => AcceptLoopAsync(listener, ct), ct);
            _log?.Info($"RemoteUsbDriveHost loopback WebDAV server listening on 127.0.0.1:{_listenPort}");
        }
    }

    private async Task AcceptLoopAsync(TcpListener listener, CancellationToken ct)
    {
        while (!ct.IsCancellationRequested && !_disposed)
        {
            try
            {
                TcpClient client = await listener.AcceptTcpClientAsync(ct);
                client.NoDelay = true;
                _ = Task.Run(() => HandleWebDavConnectionAsync(client, ct), ct);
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

    private async Task HandleWebDavConnectionAsync(TcpClient client, CancellationToken ct)
    {
        using (client)
        await using (NetworkStream net = client.GetStream())
        {
            var reader = new BufferedHttpReader(net);
            while (!ct.IsCancellationRequested && !_disposed)
            {
                string? reqLine = await reader.ReadLineAsync(ct);
                if (reqLine == null) break;
                if (string.IsNullOrWhiteSpace(reqLine)) continue;

                string[] parts = reqLine.Split(' ', 3, StringSplitOptions.RemoveEmptyEntries);
                if (parts.Length < 2) break;
                string method = parts[0].ToUpperInvariant();
                string rawTarget = parts[1];

                var headers = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
                while (true)
                {
                    string? hline = await reader.ReadLineAsync(ct);
                    if (string.IsNullOrEmpty(hline)) break;
                    int colon = hline.IndexOf(':');
                    if (colon > 0)
                    {
                        string k = hline[..colon].Trim();
                        string v = hline[(colon + 1)..].Trim();
                        headers[k] = v;
                    }
                }

                bool closeConn = headers.TryGetValue("Connection", out string? connHdr) &&
                                 connHdr.Contains("close", StringComparison.OrdinalIgnoreCase);

                if (headers.TryGetValue("Expect", out string? expHdr) &&
                    expHdr.Contains("100-continue", StringComparison.OrdinalIgnoreCase))
                {
                    byte[] cont = "HTTP/1.1 100 Continue\r\n\r\n"u8.ToArray();
                    await net.WriteAsync(cont, ct);
                }

                long contentLength = 0;
                if (headers.TryGetValue("Content-Length", out string? clStr))
                {
                    long.TryParse(clStr, out contentLength);
                }

                bool isChunked = headers.TryGetValue("Transfer-Encoding", out string? teStr) &&
                                 teStr.Contains("chunked", StringComparison.OrdinalIgnoreCase);

                // Drain non-PUT request bodies (e.g. PROPFIND / LOCK XML bodies)
                if (method != "PUT")
                {
                    if (isChunked)
                    {
                        await DrainChunkedBodyAsync(reader, ct);
                    }
                    else if (contentLength > 0)
                    {
                        await reader.SkipBytesAsync(contentLength, ct);
                    }
                }

                bool keepAlive = await DispatchWebDavRequestAsync(method, rawTarget, headers, reader, net, contentLength, isChunked, ct);
                if (!keepAlive || closeConn) break;
            }
        }
    }

    private async Task<bool> DispatchWebDavRequestAsync(
        string method,
        string rawTarget,
        Dictionary<string, string> headers,
        BufferedHttpReader reader,
        NetworkStream net,
        long contentLength,
        bool isChunked,
        CancellationToken ct)
    {
        string pathOnly = rawTarget;
        int qIdx = pathOnly.IndexOf('?');
        if (qIdx >= 0) pathOnly = pathOnly[..qIdx];
        if (Uri.TryCreate(pathOnly, UriKind.Absolute, out var absUri))
        {
            pathOnly = absUri.AbsolutePath;
        }

        if (method == "OPTIONS")
        {
            await SendHttpResponseAsync(net, "200 OK",
                "DAV: 1, 2\r\nMS-Author-Via: DAV\r\nAllow: OPTIONS, GET, HEAD, PUT, DELETE, PROPFIND, PROPPATCH, MKCOL, MOVE, COPY, LOCK, UNLOCK\r\n",
                [], ct);
            return true;
        }

        if (method == "LOCK")
        {
            string token = $"opaquelocktoken:{Guid.NewGuid():D}";
            string xml =
                "<?xml version=\"1.0\" encoding=\"utf-8\"?>" +
                "<D:prop xmlns:D=\"DAV:\"><D:lockdiscovery><D:activelock>" +
                "<D:locktype><D:write/></D:locktype><D:lockscope><D:exclusive/></D:lockscope>" +
                "<D:depth>0</D:depth><D:timeout>Second-600</D:timeout>" +
                $"<D:locktoken><D:href>{token}</D:href></D:locktoken>" +
                "</D:activelock></D:lockdiscovery></D:prop>";
            await SendHttpResponseAsync(net, "200 OK",
                $"Content-Type: application/xml; charset=\"utf-8\"\r\nLock-Token: <{token}>\r\n",
                Encoding.UTF8.GetBytes(xml), ct);
            return true;
        }

        if (method == "UNLOCK")
        {
            await SendHttpResponseAsync(net, "204 No Content", string.Empty, [], ct);
            return true;
        }

        if (method == "PROPPATCH")
        {
            string xml =
                "<?xml version=\"1.0\" encoding=\"utf-8\"?>" +
                $"<D:multistatus xmlns:D=\"DAV:\"><D:response><D:href>{XmlEscape(pathOnly)}</D:href>" +
                "<D:propstat><D:prop/><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response></D:multistatus>";
            await SendHttpResponseAsync(net, "207 Multi-Status",
                "Content-Type: application/xml; charset=\"utf-8\"\r\n",
                Encoding.UTF8.GetBytes(xml), ct);
            return true;
        }

        // Parse /OsmiumUSB/<driveId>/<relPath...>
        if (!TryParseUsbDavPath(pathOnly, out bool isVirtualContainer, out string driveId, out string relPath))
        {
            await SendHttpResponseAsync(net, "404 Not Found", string.Empty, [], ct);
            return true;
        }

        if (isVirtualContainer)
        {
            if (method == "PROPFIND")
            {
                string depth = headers.TryGetValue("Depth", out string? d) ? d.Trim() : "0";
                var sb = new StringBuilder();
                sb.Append("<?xml version=\"1.0\" encoding=\"utf-8\"?><D:multistatus xmlns:D=\"DAV:\">");
                AppendDavDirEntry(sb, pathOnly.EndsWith('/') ? pathOnly : pathOnly + "/", "OsmiumUSB", DateTimeOffset.UtcNow);
                if (depth != "0" && pathOnly.TrimEnd('/').Equals("/OsmiumUSB", StringComparison.OrdinalIgnoreCase))
                {
                    foreach (var m in _mounted.Values)
                    {
                        AppendDavDirEntry(sb, $"/OsmiumUSB/{Uri.EscapeDataString(m.DriveId)}/", m.Label, DateTimeOffset.UtcNow);
                    }
                }

                sb.Append("</D:multistatus>");
                await SendHttpResponseAsync(net, "207 Multi-Status",
                    "Content-Type: application/xml; charset=\"utf-8\"\r\n",
                    Encoding.UTF8.GetBytes(sb.ToString()), ct);
                return true;
            }

            await SendHttpResponseAsync(net, "200 OK", string.Empty, [], ct);
            return true;
        }

        if (!_mounted.ContainsKey(driveId))
        {
            await SendHttpResponseAsync(net, "404 Not Found", string.Empty, [], ct);
            return true;
        }

        switch (method)
        {
            case "PROPFIND":
            {
                string depth = headers.TryGetValue("Depth", out string? d) ? d.Trim() : "1";
                var statRes = await CallControllerRpcAsync(new UsbDriveRpcMsg
                {
                    Op = "stat",
                    DriveId = driveId,
                    Path = relPath
                }, null, ct);

                if (statRes == null || !statRes.Value.Msg.Ok || !statRes.Value.Msg.Exists)
                {
                    await SendHttpResponseAsync(net, "404 Not Found", string.Empty, [], ct);
                    return true;
                }

                var st = statRes.Value.Msg;
                string baseHref = BuildDavHref(driveId, relPath, st.IsDir);
                var sb = new StringBuilder();
                sb.Append("<?xml version=\"1.0\" encoding=\"utf-8\"?><D:multistatus xmlns:D=\"DAV:\">");
                string selfName = string.IsNullOrEmpty(relPath) ? driveId : Path.GetFileName(relPath.TrimEnd('/'));
                var selfTime = st.MtimeUtcMs > 0 ? DateTimeOffset.FromUnixTimeMilliseconds(st.MtimeUtcMs) : DateTimeOffset.UtcNow;
                if (st.IsDir)
                {
                    AppendDavDirEntry(sb, baseHref, selfName, selfTime);
                    if (depth != "0")
                    {
                        var listRes = await CallControllerRpcAsync(new UsbDriveRpcMsg
                        {
                            Op = "list",
                            DriveId = driveId,
                            Path = relPath
                        }, null, ct);
                        if (listRes?.Msg.Ok == true && listRes.Value.Msg.Entries != null)
                        {
                            foreach (var entry in listRes.Value.Msg.Entries)
                            {
                                string childRel = string.IsNullOrEmpty(relPath) ? entry.Name : $"{relPath}/{entry.Name}";
                                string childHref = BuildDavHref(driveId, childRel, entry.IsDir);
                                var childTime = entry.MtimeUtcMs > 0
                                    ? DateTimeOffset.FromUnixTimeMilliseconds(entry.MtimeUtcMs)
                                    : DateTimeOffset.UtcNow;
                                if (entry.IsDir)
                                    AppendDavDirEntry(sb, childHref, entry.Name, childTime);
                                else
                                    AppendDavFileEntry(sb, childHref, entry.Name, entry.Size, childTime);
                            }
                        }
                    }
                }
                else
                {
                    AppendDavFileEntry(sb, baseHref, selfName, st.Size, selfTime);
                }

                sb.Append("</D:multistatus>");
                await SendHttpResponseAsync(net, "207 Multi-Status",
                    "Content-Type: application/xml; charset=\"utf-8\"\r\n",
                    Encoding.UTF8.GetBytes(sb.ToString()), ct);
                return true;
            }

            case "HEAD":
            case "GET":
            {
                var statRes = await CallControllerRpcAsync(new UsbDriveRpcMsg
                {
                    Op = "stat",
                    DriveId = driveId,
                    Path = relPath
                }, null, ct);
                if (statRes == null || !statRes.Value.Msg.Ok || !statRes.Value.Msg.Exists || statRes.Value.Msg.IsDir)
                {
                    await SendHttpResponseAsync(net, "404 Not Found", string.Empty, [], ct);
                    return true;
                }

                long fileSize = statRes.Value.Msg.Size;
                long start = 0;
                long end = Math.Max(-1, fileSize - 1);
                bool isPartial = false;

                if (headers.TryGetValue("Range", out string? rangeHdr) &&
                    rangeHdr.StartsWith("bytes=", StringComparison.OrdinalIgnoreCase) && fileSize > 0)
                {
                    string spec = rangeHdr[6..].Split(',')[0].Trim();
                    int dash = spec.IndexOf('-');
                    if (dash >= 0)
                    {
                        string s0 = spec[..dash].Trim();
                        string s1 = spec[(dash + 1)..].Trim();
                        if (long.TryParse(s0, out long rStart))
                        {
                            start = Math.Clamp(rStart, 0, fileSize - 1);
                            end = long.TryParse(s1, out long rEnd) ? Math.Clamp(rEnd, start, fileSize - 1) : fileSize - 1;
                            isPartial = true;
                        }
                    }
                }

                long lenToSend = fileSize == 0 ? 0 : (end - start + 1);
                string status = isPartial ? "206 Partial Content" : "200 OK";
                var hdrSb = new StringBuilder();
                hdrSb.Append($"HTTP/1.1 {status}\r\n");
                hdrSb.Append("Accept-Ranges: bytes\r\n");
                hdrSb.Append("Content-Type: application/octet-stream\r\n");
                if (isPartial)
                {
                    hdrSb.Append($"Content-Range: bytes {start}-{end}/{fileSize}\r\n");
                }

                hdrSb.Append($"Content-Length: {lenToSend}\r\n\r\n");
                byte[] hdrBytes = Encoding.ASCII.GetBytes(hdrSb.ToString());
                await net.WriteAsync(hdrBytes, ct);

                if (method == "HEAD" || lenToSend == 0) return true;

                long cursor = start;
                long remaining = lenToSend;
                while (remaining > 0 && !ct.IsCancellationRequested && !_disposed)
                {
                    int want = (int)Math.Min(DavChunkSize, remaining);
                    var readRes = await CallControllerRpcAsync(new UsbDriveRpcMsg
                    {
                        Op = "read",
                        DriveId = driveId,
                        Path = relPath,
                        Offset = cursor,
                        Length = want
                    }, null, ct);

                    if (readRes == null || !readRes.Value.Msg.Ok || readRes.Value.Bin.Length == 0)
                    {
                        return false; // truncate connection cleanly on stream error
                    }

                    await net.WriteAsync(readRes.Value.Bin, ct);
                    cursor += readRes.Value.Bin.Length;
                    remaining -= readRes.Value.Bin.Length;
                }

                return true;
            }

            case "PUT":
            {
                long offset = 0;
                bool firstChunk = true;

                async Task<bool> WritePieceAsync(byte[] data)
                {
                    var wr = await CallControllerRpcAsync(new UsbDriveRpcMsg
                    {
                        Op = "write",
                        DriveId = driveId,
                        Path = relPath,
                        Offset = offset,
                        Truncate = firstChunk
                    }, data, ct);
                    firstChunk = false;
                    offset += data.Length;
                    return wr?.Msg.Ok == true;
                }

                if (isChunked)
                {
                    bool ok = true;
                    while (true)
                    {
                        string? sizeLine = await reader.ReadLineAsync(ct);
                        if (sizeLine == null) { ok = false; break; }
                        int semi = sizeLine.IndexOf(';');
                        if (semi >= 0) sizeLine = sizeLine[..semi];
                        if (!int.TryParse(sizeLine.Trim(), NumberStyles.HexNumber, CultureInfo.InvariantCulture, out int chunkLen))
                        {
                            ok = false;
                            break;
                        }

                        if (chunkLen == 0)
                        {
                            // Consume trailing CRLF after last chunk
                            while (true)
                            {
                                string? tr = await reader.ReadLineAsync(ct);
                                if (string.IsNullOrEmpty(tr)) break;
                            }

                            break;
                        }

                        int rem = chunkLen;
                        while (rem > 0)
                        {
                            int take = Math.Min(DavChunkSize, rem);
                            byte[]? piece = await reader.ReadExactAsync(take, ct);
                            if (piece == null) { ok = false; break; }
                            if (ok && !await WritePieceAsync(piece)) ok = false;
                            rem -= take;
                        }

                        await reader.ReadLineAsync(ct); // chunk trailing CRLF
                        if (!ok) break;
                    }

                    if (firstChunk && ok)
                    {
                        ok = await WritePieceAsync([]);
                    }

                    await SendHttpResponseAsync(net, ok ? "201 Created" : "500 Internal Server Error", string.Empty, [], ct);
                    return ok;
                }
                else
                {
                    bool ok = true;
                    long remaining = contentLength;
                    if (remaining == 0)
                    {
                        ok = await WritePieceAsync([]);
                    }
                    else
                    {
                        while (remaining > 0)
                        {
                            int take = (int)Math.Min(DavChunkSize, remaining);
                            byte[]? piece = await reader.ReadExactAsync(take, ct);
                            if (piece == null) { ok = false; break; }
                            if (ok && !await WritePieceAsync(piece)) ok = false;
                            remaining -= take;
                        }
                    }

                    await SendHttpResponseAsync(net, ok ? "201 Created" : "500 Internal Server Error", string.Empty, [], ct);
                    return ok;
                }
            }

            case "MKCOL":
            {
                var mk = await CallControllerRpcAsync(new UsbDriveRpcMsg
                {
                    Op = "mkdir",
                    DriveId = driveId,
                    Path = relPath
                }, null, ct);
                await SendHttpResponseAsync(net, mk?.Msg.Ok == true ? "201 Created" : "409 Conflict", string.Empty, [], ct);
                return true;
            }

            case "DELETE":
            {
                var del = await CallControllerRpcAsync(new UsbDriveRpcMsg
                {
                    Op = "delete",
                    DriveId = driveId,
                    Path = relPath
                }, null, ct);
                await SendHttpResponseAsync(net, del?.Msg.Ok == true ? "204 No Content" : "404 Not Found", string.Empty, [], ct);
                return true;
            }

            case "MOVE":
            {
                if (!headers.TryGetValue("Destination", out string? destRaw) || string.IsNullOrWhiteSpace(destRaw))
                {
                    await SendHttpResponseAsync(net, "400 Bad Request", string.Empty, [], ct);
                    return true;
                }

                string destPath = destRaw;
                if (Uri.TryCreate(destRaw, UriKind.Absolute, out var dUri))
                {
                    destPath = dUri.AbsolutePath;
                }

                if (!TryParseUsbDavPath(destPath, out bool isCont, out string dstDriveId, out string dstRel) ||
                    isCont || !string.Equals(dstDriveId, driveId, StringComparison.OrdinalIgnoreCase))
                {
                    await SendHttpResponseAsync(net, "403 Forbidden", string.Empty, [], ct);
                    return true;
                }

                var mv = await CallControllerRpcAsync(new UsbDriveRpcMsg
                {
                    Op = "move",
                    DriveId = driveId,
                    Path = relPath,
                    DstPath = dstRel
                }, null, ct);
                await SendHttpResponseAsync(net, mv?.Msg.Ok == true ? "201 Created" : "409 Conflict", string.Empty, [], ct);
                return true;
            }

            default:
                await SendHttpResponseAsync(net, "405 Method Not Allowed", string.Empty, [], ct);
                return true;
        }
    }

    private async Task<(UsbDriveRpcMsg Msg, byte[] Bin)?> CallControllerRpcAsync(
        UsbDriveRpcMsg req,
        byte[]? bin,
        CancellationToken ct)
    {
        req.Id = $"h{Interlocked.Increment(ref _rpcSeq)}";
        req.Dir = "req";
        var tcs = new TaskCompletionSource<(UsbDriveRpcMsg, byte[])>(TaskCreationOptions.RunContinuationsAsynchronously);
        _pendingRpcs[req.Id] = tcs;
        try
        {
            if (!_channel.SendUsbDriveRpc(UsbDriveRpcCodec.Pack(req, bin)))
            {
                return null;
            }

            using var cts = CancellationTokenSource.CreateLinkedTokenSource(ct);
            cts.CancelAfter(TimeSpan.FromSeconds(12));
            using var reg = cts.Token.Register(() => tcs.TrySetCanceled());
            return await tcs.Task;
        }
        catch
        {
            return null;
        }
        finally
        {
            _pendingRpcs.TryRemove(req.Id, out _);
        }
    }

    private static bool TryParseUsbDavPath(string rawPath, out bool isVirtualContainer, out string driveId, out string relPath)
    {
        isVirtualContainer = false;
        driveId = string.Empty;
        relPath = string.Empty;

        string decoded;
        try
        {
            decoded = Uri.UnescapeDataString(rawPath ?? "/");
        }
        catch
        {
            decoded = rawPath ?? "/";
        }

        string trimmed = decoded.Trim('/');
        if (string.IsNullOrEmpty(trimmed) || trimmed.Equals("OsmiumUSB", StringComparison.OrdinalIgnoreCase))
        {
            isVirtualContainer = true;
            return true;
        }

        string[] segs = trimmed.Split('/', StringSplitOptions.RemoveEmptyEntries);
        if (segs.Length < 2 || !segs[0].Equals("OsmiumUSB", StringComparison.OrdinalIgnoreCase))
        {
            return false;
        }

        driveId = SanitizeDriveId(segs[1]);
        relPath = segs.Length > 2 ? string.Join('/', segs.Skip(2)) : string.Empty;
        return !string.IsNullOrEmpty(driveId);
    }

    private static string BuildDavHref(string driveId, string relPath, bool isDir)
    {
        var sb = new StringBuilder();
        sb.Append("/OsmiumUSB/");
        sb.Append(Uri.EscapeDataString(driveId));
        if (!string.IsNullOrEmpty(relPath))
        {
            foreach (string seg in relPath.Split('/', StringSplitOptions.RemoveEmptyEntries))
            {
                sb.Append('/');
                sb.Append(Uri.EscapeDataString(seg));
            }
        }

        if (isDir) sb.Append('/');
        return sb.ToString();
    }

    private static void AppendDavDirEntry(StringBuilder sb, string href, string displayName, DateTimeOffset mtime)
    {
        sb.Append("<D:response><D:href>").Append(XmlEscape(href)).Append("</D:href><D:propstat><D:prop>");
        sb.Append("<D:displayname>").Append(XmlEscape(displayName)).Append("</D:displayname>");
        sb.Append("<D:resourcetype><D:collection/></D:resourcetype>");
        sb.Append("<D:getlastmodified>").Append(mtime.UtcDateTime.ToString("R", CultureInfo.InvariantCulture)).Append("</D:getlastmodified>");
        sb.Append("<D:creationdate>").Append(mtime.UtcDateTime.ToString("yyyy-MM-ddTHH:mm:ssZ", CultureInfo.InvariantCulture)).Append("</D:creationdate>");
        sb.Append("</D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>");
    }

    private static void AppendDavFileEntry(StringBuilder sb, string href, string displayName, long size, DateTimeOffset mtime)
    {
        sb.Append("<D:response><D:href>").Append(XmlEscape(href)).Append("</D:href><D:propstat><D:prop>");
        sb.Append("<D:displayname>").Append(XmlEscape(displayName)).Append("</D:displayname>");
        sb.Append("<D:resourcetype/>");
        sb.Append("<D:getcontentlength>").Append(Math.Max(0, size)).Append("</D:getcontentlength>");
        sb.Append("<D:getlastmodified>").Append(mtime.UtcDateTime.ToString("R", CultureInfo.InvariantCulture)).Append("</D:getlastmodified>");
        sb.Append("<D:creationdate>").Append(mtime.UtcDateTime.ToString("yyyy-MM-ddTHH:mm:ssZ", CultureInfo.InvariantCulture)).Append("</D:creationdate>");
        sb.Append("</D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>");
    }

    private static string XmlEscape(string s) => SecurityElement.Escape(s) ?? string.Empty;

    private static async Task SendHttpResponseAsync(
        NetworkStream net,
        string status,
        string extraHeaders,
        byte[] body,
        CancellationToken ct)
    {
        string hdr = $"HTTP/1.1 {status}\r\n{extraHeaders}Content-Length: {body.Length}\r\nConnection: keep-alive\r\n\r\n";
        byte[] hdrBytes = Encoding.ASCII.GetBytes(hdr);
        await net.WriteAsync(hdrBytes, ct);
        if (body.Length > 0)
        {
            await net.WriteAsync(body, ct);
        }
    }

    private static async Task DrainChunkedBodyAsync(BufferedHttpReader reader, CancellationToken ct)
    {
        while (true)
        {
            string? line = await reader.ReadLineAsync(ct);
            if (line == null) break;
            int semi = line.IndexOf(';');
            if (semi >= 0) line = line[..semi];
            if (!int.TryParse(line.Trim(), NumberStyles.HexNumber, CultureInfo.InvariantCulture, out int len) || len <= 0)
            {
                while (true)
                {
                    string? tr = await reader.ReadLineAsync(ct);
                    if (string.IsNullOrEmpty(tr)) break;
                }

                break;
            }

            await reader.SkipBytesAsync(len, ct);
            await reader.ReadLineAsync(ct);
        }
    }

    private static string SanitizeDriveId(string raw)
    {
        var sb = new StringBuilder();
        foreach (char c in raw)
        {
            if (char.IsLetterOrDigit(c) || c is '_' or '-') sb.Append(c);
        }

        return sb.ToString();
    }

    private static string PickAvailableDriveLetter()
    {
        var used = new HashSet<char>(
            DriveInfo.GetDrives().Select(d => char.ToUpperInvariant(d.Name[0])));
        const string preferred = "UVWXYZTSRQPONM";
        foreach (char ch in preferred)
        {
            if (!used.Contains(ch)) return $"{ch}:";
        }

        return string.Empty;
    }

    private static void TrySetFriendlyDriveLabel(int port, string driveId, string label)
    {
        try
        {
            string keyPath = $@"Software\Microsoft\Windows\CurrentVersion\Explorer\MountPoints2\##127.0.0.1@{port}#DavWWWRoot#OsmiumUSB#{driveId}";
            using var key = Registry.CurrentUser.CreateSubKey(keyPath);
            key?.SetValue("_LabelFromReg", label, RegistryValueKind.String);
        }
        catch
        {
        }
    }

    private static async Task<(bool Ok, string Error)> RunNetUseAsync(string args, int timeoutMs)
    {
        try
        {
            var psi = new ProcessStartInfo("net.exe", $"use {args}")
            {
                UseShellExecute = false,
                CreateNoWindow = true,
                RedirectStandardOutput = true,
                RedirectStandardError = true
            };
            using var proc = Process.Start(psi);
            if (proc == null) return (false, "无法启动 net.exe");
            using var cts = new CancellationTokenSource(timeoutMs);
            string err = await proc.StandardError.ReadToEndAsync(cts.Token);
            await proc.WaitForExitAsync(cts.Token);
            return (proc.ExitCode == 0, err.Trim());
        }
        catch (Exception ex)
        {
            return (false, ex.Message);
        }
    }

    public void Dispose()
    {
        if (_disposed) return;
        _disposed = true;
        _channel.UsbDriveRpcReceived -= OnRpcPacketReceived;

        foreach (var kv in _pendingRpcs)
        {
            kv.Value.TrySetCanceled();
        }

        _pendingRpcs.Clear();

        var mountedList = _mounted.Values.ToList();
        _mounted.Clear();
        foreach (var m in mountedList)
        {
            try
            {
                using var proc = Process.Start(new ProcessStartInfo("net.exe", $"use {m.DriveLetter} /delete /y")
                {
                    UseShellExecute = false,
                    CreateNoWindow = true
                });
                proc?.WaitForExit(3000);
            }
            catch
            {
            }
        }

        lock (_serverLock)
        {
            try { _serverCts?.Cancel(); } catch { }
            try { _listener?.Stop(); } catch { }
            _serverCts?.Dispose();
            _serverCts = null;
            _listener = null;
        }
    }

    private sealed class BufferedHttpReader(NetworkStream stream)
    {
        private readonly byte[] _buf = new byte[16384];
        private int _pos;
        private int _len;

        public async Task<string?> ReadLineAsync(CancellationToken ct)
        {
            var sb = new StringBuilder(128);
            while (true)
            {
                if (_pos >= _len)
                {
                    _len = await stream.ReadAsync(_buf, ct);
                    _pos = 0;
                    if (_len <= 0) return sb.Length > 0 ? sb.ToString() : null;
                }

                byte b = _buf[_pos++];
                if (b == (byte)'\n')
                {
                    if (sb.Length > 0 && sb[^1] == '\r') sb.Length--;
                    return sb.ToString();
                }

                sb.Append((char)b);
                if (sb.Length > 16384) return sb.ToString();
            }
        }

        public async Task<byte[]?> ReadExactAsync(int count, CancellationToken ct)
        {
            byte[] outBuf = new byte[count];
            int filled = 0;
            while (filled < count)
            {
                if (_pos < _len)
                {
                    int avail = Math.Min(_len - _pos, count - filled);
                    Buffer.BlockCopy(_buf, _pos, outBuf, filled, avail);
                    _pos += avail;
                    filled += avail;
                }
                else
                {
                    int r = await stream.ReadAsync(outBuf.AsMemory(filled, count - filled), ct);
                    if (r <= 0) return null;
                    filled += r;
                }
            }

            return outBuf;
        }

        public async Task SkipBytesAsync(long count, CancellationToken ct)
        {
            long rem = count;
            while (rem > 0)
            {
                if (_pos < _len)
                {
                    int take = (int)Math.Min(_len - _pos, rem);
                    _pos += take;
                    rem -= take;
                }
                else
                {
                    _len = await stream.ReadAsync(_buf, ct);
                    _pos = 0;
                    if (_len <= 0) break;
                }
            }
        }
    }
}
