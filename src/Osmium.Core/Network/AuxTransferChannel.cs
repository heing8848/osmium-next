using System.Buffers;
using System.Buffers.Binary;
using System.Collections.Concurrent;
using System.Numerics;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;
using Osmium.Core.Models;
using Osmium.Core.Services;

namespace Osmium.Core.Network;

public enum AuxTransferType : byte
{
    ClipboardText = 1,
    ClipboardImage = 2,
    FileBatch = 3,
    DesktopWallpaper = 4,
    FileSegment = 5,
    FileControl = 6,
    UsbDriveRpc = 7,
    UsbIpTunnel = 8
}

public enum AuxTransferRejectReason : byte
{
    None = 0,
    Disabled = 1,
    TooLarge = 2,
    DirectionNotAllowed = 3,
    IoError = 4,
    Cancelled = 5
}

public enum AuxTransferState
{
    Started,
    Progress,
    Completed,
    Failed,
    Cancelled,
    Rejected
}

public enum FileTransferBandwidthProfile : byte
{
    YieldForRemoteControl = 0,
    StandaloneFullSpeed = 1
}

public sealed record AuxFeatureConfig(
    bool SharedClipboardEnabled,
    bool FileTransferEnabled,
    FileTransferDirection FileTransferDirection,
    int MaxFileTransferMb,
    int MaxClipboardMb);

public sealed record AuxTransferProgress(
    bool IsOutgoing,
    AuxTransferType TransferType,
    string SummaryName,
    int ItemCount,
    long TransferredBytes,
    long TotalBytes,
    AuxTransferState State,
    AuxTransferRejectReason RejectReason = AuxTransferRejectReason.None,
    string? ErrorMessage = null);

public sealed partial class AuxTransferChannel : IDisposable
{
    private const byte KindFeatureConfig = 1;
    private const byte KindFeatureConfigAck = 2;
    private const byte KindTransferStart = 10;
    private const byte KindTransferStartAck = 11;
    private const byte KindTransferChunk = 12;
    private const byte KindTransferAck = 13;
    private const byte KindTransferCancel = 14;
    private const byte KindTransferKeepAlive = 15;
    private const byte KindBandwidthProfile = 19;
    private const byte KindHostContext = 20;

    private const int ChunkPayloadSize = 1160;
    private const int NonFragUdpChunkPayloadSize = 1120;
    // Stay strictly under 16,384 B WebRTC SCTP max-message-size including Aux + wire headers
    private const int ReliableBulkChunkPayloadSize = 15360;
    private const int MaxReceiveWindowSize = 1024;
    private const int WindowSize = 256;
    private const int MaxManifestBytes = 16 * 1024 * 1024;
    private const int MaxDecompressedImageBytes = 64 * 1024 * 1024;
    private const int StartRetransmitMs = 180;
    private const int StartTimeoutMs = 12000;
    private const int ChunkRetransmitMs = 130;
    private const int IdleTimeoutMs = 45000;

    private static int _activeRemoteVideoSessions;
    public static int ActiveRemoteVideoSessions => Math.Max(0, Volatile.Read(ref _activeRemoteVideoSessions));
    public static bool IsRemoteVideoSessionActive => ActiveRemoteVideoSessions > 0;
    public static event Action<bool>? RemoteVideoSessionStateChanged;

    public static void NotifyRemoteVideoSessionStarted()
    {
        int next = Interlocked.Increment(ref _activeRemoteVideoSessions);
        if (next == 1)
        {
            try { RemoteVideoSessionStateChanged?.Invoke(true); } catch { }
        }
    }

    public static void NotifyRemoteVideoSessionEnded()
    {
        int next = Interlocked.Decrement(ref _activeRemoteVideoSessions);
        if (next <= 0)
        {
            Interlocked.Exchange(ref _activeRemoteVideoSessions, 0);
            try { RemoteVideoSessionStateChanged?.Invoke(false); } catch { }
        }
    }

    private static readonly uint[] Crc32Table = BuildCrc32Table();

    private readonly bool _isController;
    private readonly string _stagingSubDir;
    private readonly Func<byte[], int, bool> _sendRaw;
    private readonly LoggingService? _log;
    private readonly bool _reliableUnderlyingTransport;
    private readonly int _startRetransmitMs;
    private readonly int _chunkRetransmitMs;
    private readonly int _maxBurst;
    private int _bandwidthProfile = (int)FileTransferBandwidthProfile.YieldForRemoteControl;
    private int _peerMaxChunkPayload = ChunkPayloadSize;
    private uint _hostContextSendSeq;
    private uint _hostContextLastRecvSeq;
    private readonly CancellationTokenSource _disposeCts = new();

    private int _nextTransferSeq;
    private volatile bool _disposed;

    private readonly object _configLock = new();
    private uint _pendingConfigSeq;
    private uint _ackedConfigSeq;
    private AuxFeatureConfig? _pendingConfig;
    private long _lastConfigSendMs;
    private uint _lastRecvConfigSeq;

    private readonly ConcurrentDictionary<uint, OutgoingTransfer> _outgoing = new();
    private readonly ConcurrentDictionary<uint, IncomingTransfer> _incoming = new();

    private readonly ConcurrentDictionary<uint, (uint TotalChunks, long CompletedAtMs)> _recentlyCompletedIncoming =
        new();

    // Tracks recently cancelled incoming transfer IDs -> last cancel-retransmit tick (ms)
    // so if a single UDP KindTransferCancel is lost, subsequent chunks immediately re-trigger cancel.
    private readonly ConcurrentDictionary<uint, long> _recentlyCancelledIncoming = new();

    private readonly object _laneLock = new();
    private uint _activeClipboardOutId;
    private uint _activeFileOutId;
    private uint _activeWallpaperOutId;

    private readonly Thread _pumpThread;
    private readonly AutoResetEvent _pumpWake = new(false);

    public Func<AuxTransferType, long, AuxTransferRejectReason>? ValidateIncomingTransfer
    {
        get;
        set;
    }

    public Func<bool>? GetHostAllowsFileTransfer
    {
        get;
        set;
    }

    public event Action<AuxFeatureConfig>? RemoteFeatureConfigReceived;
    public event Action<bool>? HostFileTransferPolicyReceived;
    public event Action<string>? ClipboardTextReceived;
    public event Action<byte[]>? ClipboardImageReceived;
    public event Action<byte[]>? DesktopWallpaperReceived;
    public event Action<IReadOnlyList<string>, int, long>? FilesReceived;
    public event Action<string>? FileControlMessageReceived;
    public event Action<byte[]>? UsbDriveRpcReceived;
    public event Action<byte[]>? UsbIpTunnelReceived;
    public event Action<AuxTransferProgress>? TransferProgressChanged;
    public event Action<FileTransferBandwidthProfile>? BandwidthProfileChanged;
    public event Action<string>? HostContextReceived;

    private int _configuredThreadsOverride;
    private int _ioBufferSizeBytes = 262144;
    private int _windowScaleMode; // 0 = Balanced (1x), 1 = Conservative (0.5x), 2 = High (2x)
    private long _multiThreadMinBytesOverride;

    public void ConfigureTransferTuning(
        int threadsOverride = 0,
        int bufferSizeKb = 256,
        int windowScaleMode = 0,
        int multiThreadMinMb = 0)
    {
        Volatile.Write(ref _configuredThreadsOverride, Math.Clamp(threadsOverride, 0, MaxTransferThreads));
        Volatile.Write(ref _ioBufferSizeBytes, Math.Clamp(bufferSizeKb, 64, 1024) * 1024);
        Volatile.Write(ref _windowScaleMode, Math.Clamp(windowScaleMode, 0, 2));
        Volatile.Write(ref _multiThreadMinBytesOverride,
            multiThreadMinMb <= 0 ? 0L : Math.Clamp(multiThreadMinMb, 1, 32) * 1024L * 1024L);
    }

    internal int EffectiveIoBufferSizeBytes => Volatile.Read(ref _ioBufferSizeBytes);

    public FileTransferBandwidthProfile BandwidthProfile =>
        (FileTransferBandwidthProfile)Volatile.Read(ref _bandwidthProfile);

    public int RecommendedThreadCount
    {
        get
        {
            int custom = Volatile.Read(ref _configuredThreadsOverride);
            if (custom > 0) return Math.Clamp(custom, 1, MaxTransferThreads);
            return BandwidthProfile == FileTransferBandwidthProfile.StandaloneFullSpeed
                ? StandaloneDefaultTransferThreads
                : RemoteYieldTransferThreads;
        }
    }

    private int LocalAdvertisedMaxChunkPayload =>
        _reliableUnderlyingTransport ? ReliableBulkChunkPayloadSize : NonFragUdpChunkPayloadSize;

    private int NegotiatedChunkPayloadSize =>
        Math.Clamp(
            Math.Min(LocalAdvertisedMaxChunkPayload, Volatile.Read(ref _peerMaxChunkPayload)),
            512,
            ReliableBulkChunkPayloadSize);

    private int _outgoingPumpCursor;

    private static bool IsPriorityControlTransfer(AuxTransferType type) =>
        type is AuxTransferType.FileControl
            or AuxTransferType.ClipboardText
            or AuxTransferType.UsbDriveRpc
            or AuxTransferType.UsbIpTunnel;

    private double WindowScaleMultiplier => Volatile.Read(ref _windowScaleMode) switch
    {
        1 => 0.5,
        2 => 2.0,
        _ => 1.0
    };

    private int EffectiveWindowSizeForChunk(int chunkSize, int activeLanes = 1)
    {
        bool full = BandwidthProfile == FileTransferBandwidthProfile.StandaloneFullSpeed;
        int lanes = Math.Max(1, activeLanes);
        int baseWin = chunkSize >= 8192
            ? (full ? Math.Clamp(192 / lanes, 16, 128) : Math.Clamp(16 / lanes, 4, 12))
            : (full ? Math.Clamp(768 / lanes, 64, 384) : Math.Clamp(64 / lanes, 16, 48));
        return Math.Clamp((int)Math.Round(baseWin * WindowScaleMultiplier), 4, MaxReceiveWindowSize);
    }

    private int EffectiveMaxBurstForChunk(int chunkSize, int activeLanes = 1)
    {
        bool full = BandwidthProfile == FileTransferBandwidthProfile.StandaloneFullSpeed;
        int lanes = Math.Max(1, activeLanes);
        int baseBurst = chunkSize >= 8192
            ? (full ? Math.Clamp(24 / lanes, 4, 16) : Math.Clamp(4 / lanes, 1, 2))
            : (full
                ? Math.Clamp((_reliableUnderlyingTransport ? 64 : 80) / lanes, 8, 32)
                : Math.Clamp((_reliableUnderlyingTransport ? 12 : 10) / lanes, 3, 8));
        return Math.Clamp((int)Math.Round(baseBurst * WindowScaleMultiplier), 1, 96);
    }

    private int EffectiveAckChunkInterval =>
        BandwidthProfile == FileTransferBandwidthProfile.StandaloneFullSpeed ? 16 : 8;

    private int EffectiveAckMaxDelayMs =>
        BandwidthProfile == FileTransferBandwidthProfile.StandaloneFullSpeed ? 8 : 20;

    public AuxTransferChannel(
        bool isController,
        Func<byte[], int, bool> sendRaw,
        LoggingService? log = null,
        bool reliableUnderlyingTransport = false)
    {
        _isController = isController;
        _stagingSubDir = isController ? "ClientIn" : "HostIn";
        _sendRaw = sendRaw;
        _log = log;
        _reliableUnderlyingTransport = reliableUnderlyingTransport;
        // Over reliable ordered transports (KCP / CloudRelay / WebRTC), underlying transport ARQ
        // handles all packet loss cleanly; keep app-level chunk retransmit at 30s safety fallback
        // only so we never inject duplicate chunks into an active pipe (double-ARQ collapse).
        _startRetransmitMs = reliableUnderlyingTransport ? 1500 : StartRetransmitMs;
        _chunkRetransmitMs = reliableUnderlyingTransport ? 5000 : ChunkRetransmitMs;
        _maxBurst = reliableUnderlyingTransport ? 24 : 24;
        _nextTransferSeq = isController ? 1 : 2;
        EnsureFileControlSubscribed();

        _pumpThread = new Thread(PumpLoop)
        {
            IsBackground = true,
            Name = isController ? "OsmiumAuxClientPump" : "OsmiumAuxHostPump"
        };
        _pumpThread.Start();
    }

    public void SetBandwidthProfile(FileTransferBandwidthProfile profile, bool notifyPeer = true)
    {
        int prev = Interlocked.Exchange(ref _bandwidthProfile, (int)profile);
        if (notifyPeer && !_disposed)
        {
            byte[] pkt = [KindBandwidthProfile, (byte)profile];
            try { _sendRaw(pkt, pkt.Length); } catch { }
        }
        _pumpWake.Set();
        if (prev != (int)profile)
        {
            try { BandwidthProfileChanged?.Invoke(profile); } catch { }
        }
    }

    public bool SendHostContextJson(string json)
    {
        if (_disposed || string.IsNullOrEmpty(json)) return false;
        byte[] utf8 = Encoding.UTF8.GetBytes(json);
        // Single-packet 0-RTT payload fits cleanly within kMaxAuxDataPayload (1240 bytes)
        if (utf8.Length > 1220) return false;
        uint seq = Interlocked.Increment(ref _hostContextSendSeq);
        byte[] pkt = new byte[5 + utf8.Length];
        pkt[0] = KindHostContext;
        BinaryPrimitives.WriteUInt32LittleEndian(pkt.AsSpan(1, 4), seq);
        Buffer.BlockCopy(utf8, 0, pkt, 5, utf8.Length);
        try
        {
            return _sendRaw(pkt, pkt.Length);
        }
        catch
        {
            return false;
        }
    }

    public bool HasActiveOutgoingFileTransfer
    {
        get
        {
            uint id = Volatile.Read(ref _activeFileOutId);
            return id != 0 && _outgoing.ContainsKey(id);
        }
    }

    public void SendFeatureConfig(AuxFeatureConfig config)
    {
        if (_disposed) return;
        uint seq;
        lock (_configLock)
        {
            _pendingConfigSeq++;
            if (_pendingConfigSeq == 0) _pendingConfigSeq = 1;
            seq = _pendingConfigSeq;
            _pendingConfig = config;
            _lastConfigSendMs = Environment.TickCount64;
        }

        TransmitFeatureConfigPacket(seq, config);
        _pumpWake.Set();
    }

    public bool SendClipboardText(string text, long maxBytes)
    {
        if (_disposed || text == null) return false;
        byte[] payload = Encoding.UTF8.GetBytes(text);
        if (payload.Length > maxBytes)
        {
            RaiseProgress(new AuxTransferProgress(
                IsOutgoing: true,
                TransferType: AuxTransferType.ClipboardText,
                SummaryName: string.Empty,
                ItemCount: 1,
                TransferredBytes: 0,
                TotalBytes: payload.Length,
                State: AuxTransferState.Rejected,
                RejectReason: AuxTransferRejectReason.TooLarge));
            return false;
        }

        return StartOutgoingMemoryTransfer(AuxTransferType.ClipboardText, payload, 1, "Clipboard");
    }

    public bool SendClipboardImage(byte[] imageOrDibBytes, long maxPayloadBytes)
    {
        if (_disposed || imageOrDibBytes == null || imageOrDibBytes.Length < 16) return false;
        if (WindowsClipboardHelper.IsEncodedImageBytes(imageOrDibBytes))
        {
            if (imageOrDibBytes.Length > maxPayloadBytes)
            {
                RaiseProgress(new AuxTransferProgress(
                    IsOutgoing: true,
                    TransferType: AuxTransferType.ClipboardImage,
                    SummaryName: string.Empty,
                    ItemCount: 1,
                    TransferredBytes: 0,
                    TotalBytes: imageOrDibBytes.Length,
                    State: AuxTransferState.Rejected,
                    RejectReason: AuxTransferRejectReason.TooLarge));
                return false;
            }

            return StartOutgoingMemoryTransfer(AuxTransferType.ClipboardImage, imageOrDibBytes, 1, "clipboard.png");
        }

        return SendClipboardImageDib(imageOrDibBytes, maxPayloadBytes);
    }

    public bool SendClipboardImageDib(byte[] dibBytes, long maxCompressedBytes)
    {
        if (_disposed || dibBytes == null || dibBytes.Length < 40) return false;
        byte[] compressed = WindowsClipboardHelper.CompressDib(dibBytes);
        if (compressed.Length > maxCompressedBytes)
        {
            RaiseProgress(new AuxTransferProgress(
                IsOutgoing: true,
                TransferType: AuxTransferType.ClipboardImage,
                SummaryName: string.Empty,
                ItemCount: 1,
                TransferredBytes: 0,
                TotalBytes: compressed.Length,
                State: AuxTransferState.Rejected,
                RejectReason: AuxTransferRejectReason.TooLarge));
            return false;
        }

        return StartOutgoingMemoryTransfer(AuxTransferType.ClipboardImage, compressed, 1, "Image");
    }

    public bool SendDesktopWallpaper(byte[] imageBytes, long maxBytes = 512 * 1024)
    {
        if (_disposed || imageBytes == null || imageBytes.Length == 0 || imageBytes.Length > maxBytes)
            return false;

        return StartOutgoingMemoryTransfer(AuxTransferType.DesktopWallpaper, imageBytes, 1, "wallpaper.jpg");
    }

    public bool SendFileControlJson(string json, long maxBytes = 8 * 1024 * 1024)
    {
        if (_disposed || string.IsNullOrEmpty(json)) return false;
        byte[] payload = Encoding.UTF8.GetBytes(json);
        if (payload.Length == 0 || payload.Length > maxBytes) return false;
        return StartOutgoingMemoryTransfer(AuxTransferType.FileControl, payload, 1, "fs_ctrl");
    }

    public bool SendUsbDriveRpc(byte[] payload, long maxBytes = 4 * 1024 * 1024)
    {
        if (_disposed || payload == null || payload.Length == 0 || payload.Length > maxBytes) return false;
        return StartOutgoingMemoryTransfer(AuxTransferType.UsbDriveRpc, payload, 1, "usb_rpc");
    }

    public bool SendUsbIpTunnel(byte[] payload, long maxBytes = 2 * 1024 * 1024)
    {
        if (_disposed || payload == null || payload.Length == 0 || payload.Length > maxBytes) return false;
        return StartOutgoingMemoryTransfer(AuxTransferType.UsbIpTunnel, payload, 1, "usbip_tun");
    }

    public Task<bool> StartSendFilesAsync(IReadOnlyList<string> sourcePaths, long maxTotalBytes)
    {
        if (_disposed || sourcePaths == null || sourcePaths.Count == 0)
            return Task.FromResult(false);

        return Task.Run(() =>
        {
            if (_disposed) return false;
            try
            {
                var buildResult = BuildFileBatch(sourcePaths, maxTotalBytes);
                if (buildResult.RejectReason != AuxTransferRejectReason.None || buildResult.Stream == null)
                {
                    RaiseProgress(new AuxTransferProgress(
                        IsOutgoing: true,
                        TransferType: AuxTransferType.FileBatch,
                        SummaryName: buildResult.SummaryName,
                        ItemCount: buildResult.ItemCount,
                        TransferredBytes: 0,
                        TotalBytes: buildResult.TotalFileBytes,
                        State: AuxTransferState.Rejected,
                        RejectReason: buildResult.RejectReason));
                    return false;
                }

                StartOutgoingStreamTransfer(
                    AuxTransferType.FileBatch,
                    buildResult.Stream,
                    buildResult.Stream.Length,
                    buildResult.ItemCount,
                    buildResult.SummaryName);
                return true;
            }
            catch (Exception ex)
            {
                _log?.Warn($"StartSendFilesAsync failed: {ex.Message}");
                RaiseProgress(new AuxTransferProgress(
                    IsOutgoing: true,
                    TransferType: AuxTransferType.FileBatch,
                    SummaryName: string.Empty,
                    ItemCount: sourcePaths.Count,
                    TransferredBytes: 0,
                    TotalBytes: 0,
                    State: AuxTransferState.Failed,
                    RejectReason: AuxTransferRejectReason.IoError,
                    ErrorMessage: ex.Message));
                return false;
            }
        });
    }

    public void CancelAllFileTransfers()
    {
        CancelAllDirectTransfers();
        foreach (var kv in _outgoing)
        {
            if (kv.Value.TransferType is AuxTransferType.FileBatch or AuxTransferType.FileSegment)
            {
                CancelOutgoing(kv.Key, AuxTransferRejectReason.Cancelled, notifyPeer: true);
            }
        }

        foreach (var kv in _incoming)
        {
            if (kv.Value.TransferType is AuxTransferType.FileBatch or AuxTransferType.FileSegment)
            {
                CancelIncoming(kv.Key, AuxTransferRejectReason.Cancelled, notifyPeer: true);
            }
        }
    }

    public void HandleIncomingPacket(ReadOnlySpan<byte> data)
    {
        if (_disposed || data.Length < 2) return;
        byte kind = data[0];
        switch (kind)
        {
            case KindFeatureConfig:
                HandleFeatureConfigPacket(data);
                break;
            case KindFeatureConfigAck:
                HandleFeatureConfigAckPacket(data);
                break;
            case KindTransferStart:
                HandleTransferStartPacket(data);
                break;
            case KindTransferStartAck:
                HandleTransferStartAckPacket(data);
                break;
            case KindTransferChunk:
                HandleTransferChunkPacket(data);
                break;
            case KindTransferAck:
                HandleTransferAckPacket(data);
                break;
            case KindTransferCancel:
                HandleTransferCancelPacket(data);
                break;
            case KindTransferKeepAlive:
                HandleTransferKeepAlivePacket(data);
                break;
            case KindBandwidthProfile:
                if (data.Length >= 2)
                {
                    var profile = data[1] == (byte)FileTransferBandwidthProfile.StandaloneFullSpeed
                        ? FileTransferBandwidthProfile.StandaloneFullSpeed
                        : FileTransferBandwidthProfile.YieldForRemoteControl;
                    SetBandwidthProfile(profile, notifyPeer: false);
                }
                break;
            case KindHostContext:
                if (data.Length > 5)
                {
                    uint seq = BinaryPrimitives.ReadUInt32LittleEndian(data.Slice(1, 4));
                    if (seq != _hostContextLastRecvSeq)
                    {
                        _hostContextLastRecvSeq = seq;
                        string json = Encoding.UTF8.GetString(data.Slice(5));
                        try { HostContextReceived?.Invoke(json); } catch { }
                    }
                }
                break;
        }
    }

    private uint AllocateTransferId()
    {
        int val = Interlocked.Add(ref _nextTransferSeq, 2);
        return unchecked((uint)val);
    }

    private bool StartOutgoingMemoryTransfer(AuxTransferType type, byte[] data, int itemCount, string summaryName)
    {
        var ms = new MemoryStream(data, writable: false);
        StartOutgoingStreamTransfer(type, ms, data.Length, itemCount, summaryName);
        return true;
    }

    private uint StartOutgoingStreamTransfer(
        AuxTransferType type,
        Stream stream,
        long totalBytes,
        int itemCount,
        string summaryName,
        string? directGroupId = null,
        long directPayloadHeaderLen = 0,
        Action<uint, bool, AuxTransferRejectReason, string?>? onCompleted = null)
    {
        uint id = AllocateTransferId();
        int chunkSize = NegotiatedChunkPayloadSize;
        uint totalChunks = totalBytes <= 0 ? 0u : (uint)((totalBytes + chunkSize - 1) / chunkSize);
        string safeSummary = TruncateUtf8(summaryName ?? string.Empty, 200);

        uint prevIdToCancel = 0;
        if (type is not AuxTransferType.FileSegment and not AuxTransferType.FileControl
            and not AuxTransferType.UsbDriveRpc and not AuxTransferType.UsbIpTunnel)
        {
            lock (_laneLock)
            {
                if (type == AuxTransferType.FileBatch)
                {
                    prevIdToCancel = _activeFileOutId;
                    _activeFileOutId = id;
                }
                else if (type == AuxTransferType.DesktopWallpaper)
                {
                    prevIdToCancel = _activeWallpaperOutId;
                    _activeWallpaperOutId = id;
                }
                else
                {
                    prevIdToCancel = _activeClipboardOutId;
                    _activeClipboardOutId = id;
                }
            }
        }

        if (prevIdToCancel != 0)
        {
            CancelOutgoing(prevIdToCancel, AuxTransferRejectReason.Cancelled, notifyPeer: true);
        }

        var transfer = new OutgoingTransfer(id, type, stream, totalBytes, totalChunks, chunkSize, itemCount, safeSummary)
        {
            DirectGroupId = directGroupId,
            DirectHeaderBytes = directPayloadHeaderLen,
            OnCompleted = onCompleted
        };
        _outgoing[id] = transfer;

        if (type == AuxTransferType.FileBatch)
        {
            RaiseProgress(new AuxTransferProgress(
                IsOutgoing: true,
                TransferType: type,
                SummaryName: safeSummary,
                ItemCount: itemCount,
                TransferredBytes: 0,
                TotalBytes: totalBytes,
                State: AuxTransferState.Started));
        }

        TransmitTransferStartPacket(transfer);
        _pumpWake.Set();
        return id;
    }

    private void PumpLoop()
    {
        int fullSpeedYieldStreak = 0;
        while (!_disposed && !_disposeCts.IsCancellationRequested)
        {
            bool didWork = false;
            bool hitBackpressure = false;
            long now = Environment.TickCount64;
            bool isFullSpeed = BandwidthProfile == FileTransferBandwidthProfile.StandaloneFullSpeed;
            int activeAckDelayMs = EffectiveAckMaxDelayMs;


            AuxFeatureConfig? cfgToSend = null;
            uint cfgSeq = 0;
            lock (_configLock)
            {
                if (_pendingConfig != null && _ackedConfigSeq != _pendingConfigSeq &&
                    now - _lastConfigSendMs >= 250)
                {
                    cfgToSend = _pendingConfig;
                    cfgSeq = _pendingConfigSeq;
                    _lastConfigSendMs = now;
                }
            }

            if (cfgToSend != null)
            {
                TransmitFeatureConfigPacket(cfgSeq, cfgToSend);
                didWork = true;
            }

            // Flush incoming ACKs BEFORE bulk outgoing chunks so ACKs never starve behind uploads.
            foreach (var kv in _incoming)
            {
                var inc = kv.Value;
                bool sendAck = false;
                uint ackBase = 0;
                ulong ackMask = 0;
                bool expired = false;

                lock (inc.Sync)
                {
                    if (inc.IsDone) continue;
                    if (now - inc.LastActivityMs >= IdleTimeoutMs)
                    {
                        expired = true;
                    }
                    else if (inc.AckDirty && now - inc.LastAckSentMs >= activeAckDelayMs)
                    {
                        sendAck = true;
                        ackBase = inc.BaseSeq;
                        ackMask = BuildSackMaskLocked(inc);
                        inc.AckDirty = false;
                        inc.ChunksSinceLastAck = 0;
                        inc.LastAckSentMs = now;
                    }
                }

                if (expired)
                {
                    CancelIncoming(inc.TransferId, AuxTransferRejectReason.IoError, notifyPeer: true);
                }
                else if (sendAck)
                {
                    if (!TransmitTransferAckPacket(inc.TransferId, ackBase, ackMask, complete: false))
                    {
                        // Transport backpressured: keep AckDirty set so next pump tick retries!
                        lock (inc.Sync)
                        {
                            if (!inc.IsDone) inc.AckDirty = true;
                        }
                    }
                    else
                    {
                        didWork = true;
                    }
                }
            }

            var outgoingSnapshot = _outgoing.Values.ToArray();
            int activeBulkLanes = 0;
            for (int i = 0; i < outgoingSnapshot.Length; i++)
            {
                if (!outgoingSnapshot[i].IsDone && !IsPriorityControlTransfer(outgoingSnapshot[i].TransferType))
                {
                    activeBulkLanes++;
                }
            }
            int laneStart = outgoingSnapshot.Length > 0
                ? (int)((uint)Interlocked.Increment(ref _outgoingPumpCursor) % (uint)outgoingSnapshot.Length)
                : 0;

            // Pass 0: priority control / directory RPC / clipboard transfers ALWAYS pump first so
            // remote file browsing ("读取远程目录超时") never starves behind bulk uploads.
            // Pass 1: round-robin bulk transfers (FileSegment / FileBatch / ClipboardImage).
            for (int pass = 0; pass < 2; pass++)
            {
                bool controlPass = pass == 0;
                for (int idx = 0; idx < outgoingSnapshot.Length; idx++)
                {
                    var tr = outgoingSnapshot[(laneStart + idx) % outgoingSnapshot.Length];
                    if (tr.IsDone) continue;
                    bool isCtrl = IsPriorityControlTransfer(tr.TransferType);
                    if (isCtrl != controlPass) continue;

                    lock (tr.Sync)
                    {
                        if (tr.IsDone) continue;

                        if (!tr.StartAccepted)
                        {
                            if (now - tr.CreatedMs >= StartTimeoutMs)
                            {
                                FailOutgoingLocked(tr, AuxTransferRejectReason.IoError, "Start ACK timed out");
                                continue;
                            }

                            if (now - tr.LastStartSendMs >= _startRetransmitMs)
                            {
                                tr.LastStartSendMs = now;
                                TransmitTransferStartPacket(tr);
                                didWork = true;
                            }

                            continue;
                        }

                        if (tr.IsPaused)
                        {
                            tr.LastActivityMs = now;
                            if (now - tr.LastKeepAliveMs >= 4000)
                            {
                                tr.LastKeepAliveMs = now;
                                TransmitTransferKeepAlivePacket(tr.TransferId);
                            }

                            continue;
                        }

                        if (now - tr.LastActivityMs >= IdleTimeoutMs)
                        {
                            FailOutgoingLocked(tr, AuxTransferRejectReason.IoError, "Transfer timed out");
                            continue;
                        }

                        if (!controlPass && hitBackpressure)
                        {
                            continue;
                        }

                        int sentInTick = 0;
                        int lanesForBudget = controlPass ? 1 : Math.Max(1, activeBulkLanes);
                        int activeWindowSize = EffectiveWindowSizeForChunk(tr.ChunkSize, lanesForBudget);
                        int maxBurst = EffectiveMaxBurstForChunk(tr.ChunkSize, lanesForBudget);

                        uint windowEnd = (uint)Math.Min((long)tr.TotalChunks, (long)tr.BaseSeq + activeWindowSize);


                        for (uint seq = tr.BaseSeq; seq < tr.NextReadSeq && sentInTick < maxBurst; seq++)
                        {
                            if (tr.InFlight.TryGetValue(seq, out var entry) && !entry.Acked &&
                                now - entry.LastSentMs >= _chunkRetransmitMs)
                            {
                                if (!TransmitTransferChunkPacket(tr.TransferId, seq, entry.Crc32, entry.Payload))
                                {
                                    hitBackpressure = true;
                                    break;
                                }

                                entry.LastSentMs = now;
                                sentInTick++;
                                didWork = true;
                            }
                        }


                        while (!hitBackpressure && tr.NextReadSeq < windowEnd && sentInTick < maxBurst)
                        {
                            uint seq = tr.NextReadSeq;
                            byte[]? chunk = tr.PendingChunk;
                            uint crc = tr.PendingChunkCrc;
                            if (chunk == null)
                            {
                                chunk = ReadNextChunkFromStream(tr.SourceStream, tr.ChunkSize);
                                if (chunk == null || chunk.Length == 0)
                                {
                                    FailOutgoingLocked(tr, AuxTransferRejectReason.IoError, "Unexpected end of stream");
                                    break;
                                }

                                crc = ComputeCrc32(chunk);
                            }

                            if (!TransmitTransferChunkPacket(tr.TransferId, seq, crc, chunk))
                            {
                                tr.PendingChunk = chunk;
                                tr.PendingChunkCrc = crc;
                                hitBackpressure = true;
                                break;
                            }

                            tr.PendingChunk = null;
                            tr.InFlight[seq] = new SentChunkEntry(chunk, crc, now);
                            tr.NextReadSeq++;
                            sentInTick++;
                            didWork = true;
                        }
                    }
                }
            }


            foreach (var kv in _recentlyCompletedIncoming)
            {
                if (now - kv.Value.CompletedAtMs > 30000)
                {
                    _recentlyCompletedIncoming.TryRemove(kv.Key, out _);
                }
            }

            if (hitBackpressure)
            {
                fullSpeedYieldStreak = 0;
                _pumpWake.WaitOne(1);
            }
            else if (didWork)
            {
                if (isFullSpeed)
                {
                    // Avoid Windows 15.6ms Thread.Sleep(1) timer quantization ceiling in standalone
                    // file transfer mode so LAN / Tailscale Direct can saturate link throughput!
                    fullSpeedYieldStreak++;
                    if (fullSpeedYieldStreak < 24)
                    {
                        Thread.Yield();
                    }
                    else
                    {
                        fullSpeedYieldStreak = 0;
                        Thread.Sleep(0);
                    }
                }
                else
                {
                    fullSpeedYieldStreak = 0;
                    // Real pacing floor (4ms) while remote desktop video & mouse are active so
                    // ACK wakeups cannot turn bulk file transfers into unpaced packet bursts.
                    Thread.Sleep(4);
                }
            }
            else
            {
                fullSpeedYieldStreak = 0;
                _pumpWake.WaitOne(isFullSpeed ? 5 : 15);
            }
        }
    }

    private void HandleFeatureConfigPacket(ReadOnlySpan<byte> data)
    {
        if (data.Length < 12) return;
        uint seq = BinaryPrimitives.ReadUInt32LittleEndian(data.Slice(1, 4));
        bool sharedClipboard = data[5] != 0;
        bool fileTransfer = data[6] != 0;
        var direction = (FileTransferDirection)Math.Clamp((int)data[7], 0, 2);
        // 0 = Unlimited file transfer size
        int rawMaxFileMb = BinaryPrimitives.ReadUInt16LittleEndian(data.Slice(8, 2));
        int maxFileMb = rawMaxFileMb == 0 ? 0 : Math.Clamp(rawMaxFileMb, 1, 65535);
        int maxClipMb = Math.Clamp((int)BinaryPrimitives.ReadUInt16LittleEndian(data.Slice(10, 2)), 1, 64);

        if (data.Length >= 14)
        {
            int peerMaxChunk = BinaryPrimitives.ReadUInt16LittleEndian(data.Slice(12, 2));
            if (peerMaxChunk >= 512 && peerMaxChunk <= 32768)
            {
                Volatile.Write(ref _peerMaxChunkPayload, peerMaxChunk);
            }
        }

        if (data.Length >= 15)
        {
            var peerProfile = data[14] == (byte)FileTransferBandwidthProfile.StandaloneFullSpeed
                ? FileTransferBandwidthProfile.StandaloneFullSpeed
                : FileTransferBandwidthProfile.YieldForRemoteControl;
            SetBandwidthProfile(peerProfile, notifyPeer: false);
        }

        bool hostAllows = GetHostAllowsFileTransfer?.Invoke() ?? true;
        TransmitFeatureConfigAckPacket(seq, hostAllows);

        if (seq != _lastRecvConfigSeq)
        {
            _lastRecvConfigSeq = seq;
            var cfg = new AuxFeatureConfig(sharedClipboard, fileTransfer, direction, maxFileMb, maxClipMb);
            try
            {
                RemoteFeatureConfigReceived?.Invoke(cfg);
            }
            catch
            {
            }
        }
    }

    private void HandleFeatureConfigAckPacket(ReadOnlySpan<byte> data)
    {
        if (data.Length < 6) return;
        uint seq = BinaryPrimitives.ReadUInt32LittleEndian(data.Slice(1, 4));
        bool hostAllows = data[5] != 0;

        if (data.Length >= 8)
        {
            int peerMaxChunk = BinaryPrimitives.ReadUInt16LittleEndian(data.Slice(6, 2));
            if (peerMaxChunk >= 512 && peerMaxChunk <= 32768)
            {
                Volatile.Write(ref _peerMaxChunkPayload, peerMaxChunk);
            }
        }

        lock (_configLock)
        {
            if (seq == _pendingConfigSeq)
            {
                _ackedConfigSeq = seq;
            }
        }

        try
        {
            HostFileTransferPolicyReceived?.Invoke(hostAllows);
        }
        catch
        {
        }
    }

    private void HandleTransferStartPacket(ReadOnlySpan<byte> data)
    {
        if (data.Length < 24) return;
        uint transferId = BinaryPrimitives.ReadUInt32LittleEndian(data.Slice(1, 4));
        var type = (AuxTransferType)data[5];
        long totalBytes = BinaryPrimitives.ReadInt64LittleEndian(data.Slice(6, 8));
        uint totalChunks = BinaryPrimitives.ReadUInt32LittleEndian(data.Slice(14, 4));
        int itemCount = BinaryPrimitives.ReadInt32LittleEndian(data.Slice(18, 4));
        ushort summaryLen = BinaryPrimitives.ReadUInt16LittleEndian(data.Slice(22, 2));
        if (24 + summaryLen > data.Length) return;
        string summaryName = summaryLen > 0 ? Encoding.UTF8.GetString(data.Slice(24, summaryLen)) : string.Empty;

        if (_recentlyCompletedIncoming.TryGetValue(transferId, out var completed))
        {
            TransmitTransferStartAckPacket(transferId, accepted: true, AuxTransferRejectReason.None);
            TransmitTransferAckPacket(transferId, completed.TotalChunks, 0, complete: true);
            return;
        }

        if (_incoming.ContainsKey(transferId))
        {
            TransmitTransferStartAckPacket(transferId, accepted: true, AuxTransferRejectReason.None);
            return;
        }

        if (totalBytes < 0 || itemCount < 0)
        {
            TransmitTransferStartAckPacket(transferId, accepted: false, AuxTransferRejectReason.IoError);
            return;
        }

        bool validChunks = totalBytes == 0
            ? totalChunks == 0
            : (totalChunks >= (uint)((totalBytes + ReliableBulkChunkPayloadSize - 1) / ReliableBulkChunkPayloadSize) &&
               totalChunks <= (uint)((totalBytes + 511) / 512));
        if (!validChunks)
        {
            TransmitTransferStartAckPacket(transferId, accepted: false, AuxTransferRejectReason.IoError);
            return;
        }

        var reject = ValidateIncomingTransfer?.Invoke(type, totalBytes) ?? AuxTransferRejectReason.None;
        if (reject != AuxTransferRejectReason.None)
        {
            TransmitTransferStartAckPacket(transferId, accepted: false, reject);
            if (type == AuxTransferType.FileBatch)
            {
                RaiseProgress(new AuxTransferProgress(
                    IsOutgoing: false,
                    TransferType: type,
                    SummaryName: summaryName,
                    ItemCount: itemCount,
                    TransferredBytes: 0,
                    TotalBytes: totalBytes,
                    State: AuxTransferState.Rejected,
                    RejectReason: reject));
            }

            return;
        }

        IncomingTransfer incoming;
        try
        {
            incoming = new IncomingTransfer(
                transferId, type, totalBytes, totalChunks, itemCount, summaryName, _stagingSubDir, this);
        }
        catch (Exception ex)
        {
            _log?.Warn($"Create IncomingTransfer failed: {ex.Message}");
            TransmitTransferStartAckPacket(transferId, accepted: false, AuxTransferRejectReason.IoError);
            return;
        }

        if (!_incoming.TryAdd(transferId, incoming))
        {
            incoming.DisposeAndCleanup(deleteStaging: true);
            TransmitTransferStartAckPacket(transferId, accepted: true, AuxTransferRejectReason.None);
            return;
        }

        TransmitTransferStartAckPacket(transferId, accepted: true, AuxTransferRejectReason.None);

        if (type == AuxTransferType.FileBatch)
        {
            RaiseProgress(new AuxTransferProgress(
                IsOutgoing: false,
                TransferType: type,
                SummaryName: summaryName,
                ItemCount: itemCount,
                TransferredBytes: 0,
                TotalBytes: totalBytes,
                State: AuxTransferState.Started));
        }

        if (totalChunks == 0)
        {
            FinalizeIncomingTransfer(incoming);
        }
    }

    private void HandleTransferStartAckPacket(ReadOnlySpan<byte> data)
    {
        if (data.Length < 7) return;
        uint transferId = BinaryPrimitives.ReadUInt32LittleEndian(data.Slice(1, 4));
        bool accepted = data[5] != 0;
        var reason = (AuxTransferRejectReason)data[6];

        if (!_outgoing.TryGetValue(transferId, out var tr)) return;

        lock (tr.Sync)
        {
            if (tr.IsDone) return;
            tr.LastActivityMs = Environment.TickCount64;
            if (!accepted)
            {
                tr.IsDone = true;
                _outgoing.TryRemove(transferId, out _);
                ClearLaneIdIfMatch(transferId);
                tr.Dispose();
                tr.InvokeCompleted(false, reason, null);

                if (tr.TransferType != AuxTransferType.DesktopWallpaper &&
                    tr.TransferType != AuxTransferType.FileSegment &&
                    (tr.TransferType == AuxTransferType.FileBatch || reason == AuxTransferRejectReason.TooLarge))
                {
                    RaiseProgress(new AuxTransferProgress(
                        IsOutgoing: true,
                        TransferType: tr.TransferType,
                        SummaryName: tr.SummaryName,
                        ItemCount: tr.ItemCount,
                        TransferredBytes: 0,
                        TotalBytes: tr.TotalBytes,
                        State: AuxTransferState.Rejected,
                        RejectReason: reason));
                }

                return;
            }

            tr.StartAccepted = true;
        }

        _pumpWake.Set();
    }

    private void HandleTransferChunkPacket(ReadOnlySpan<byte> data)
    {
        if (data.Length < 14) return;
        uint transferId = BinaryPrimitives.ReadUInt32LittleEndian(data.Slice(1, 4));
        uint chunkIndex = BinaryPrimitives.ReadUInt32LittleEndian(data.Slice(5, 4));
        uint expectedCrc = BinaryPrimitives.ReadUInt32LittleEndian(data.Slice(9, 4));
        ReadOnlySpan<byte> payload = data.Slice(13);

        if (ComputeCrc32(payload) != expectedCrc) return;

        if (_recentlyCompletedIncoming.TryGetValue(transferId, out var done))
        {
            TransmitTransferAckPacket(transferId, done.TotalChunks, 0, complete: true);
            return;
        }

        if (!_incoming.TryGetValue(transferId, out var inc))
        {
            if (_recentlyCancelledIncoming.TryGetValue(transferId, out long lastCancelMs))
            {
                long nowMs = Environment.TickCount64;
                if (nowMs - lastCancelMs >= 250)
                {
                    _recentlyCancelledIncoming[transferId] = nowMs;
                    TransmitTransferCancelPacket(transferId, AuxTransferRejectReason.Cancelled);
                }
            }
            return;
        }

        bool completedNow = false;
        bool failedIo = false;
        string? ioError = null;
        bool sendAckNow = false;
        uint ackBase = 0;
        ulong ackMask = 0;
        long reportBytes = -1;

        lock (inc.Sync)
        {
            if (inc.IsDone) return;
            long now = Environment.TickCount64;
            inc.LastActivityMs = now;

            if (chunkIndex >= inc.TotalChunks) return;

            if (chunkIndex < inc.BaseSeq)
            {
                inc.AckDirty = true;
                inc.ChunksSinceLastAck++;
            }
            else if (chunkIndex < inc.BaseSeq + MaxReceiveWindowSize)
            {
                bool isOutOfOrder = chunkIndex > inc.BaseSeq;
                if (!inc.OutOfOrder.ContainsKey(chunkIndex))
                {
                    inc.OutOfOrder[chunkIndex] = payload.ToArray();
                }

                try
                {
                    while (inc.OutOfOrder.Remove(inc.BaseSeq, out byte[]? nextBytes))
                    {
                        inc.WriteSequential(nextBytes);
                        inc.BaseSeq++;
                        inc.ReceivedBytes += nextBytes.Length;
                    }
                }
                catch (Exception ex)
                {
                    failedIo = true;
                    ioError = ex.Message;
                }

                if (!failedIo)
                {
                    inc.AckDirty = true;
                    inc.ChunksSinceLastAck++;
                    if (inc.BaseSeq >= inc.TotalChunks)
                    {
                        completedNow = true;
                    }
                    else if (isOutOfOrder || inc.ChunksSinceLastAck >= EffectiveAckChunkInterval ||
                             now - inc.LastAckSentMs >= EffectiveAckMaxDelayMs)
                    {
                        sendAckNow = true;
                        ackBase = inc.BaseSeq;
                        ackMask = BuildSackMaskLocked(inc);
                        inc.AckDirty = false;
                        inc.ChunksSinceLastAck = 0;
                        inc.LastAckSentMs = now;
                    }

                    if (inc.TransferType == AuxTransferType.FileBatch &&
                        now - inc.LastProgressReportMs >= 160)
                    {
                        inc.LastProgressReportMs = now;
                        reportBytes = inc.ReceivedBytes;
                    }
                }
            }
        }

        if (failedIo)
        {
            _log?.Warn($"Incoming transfer {transferId} write error: {ioError}");
            CancelIncoming(transferId, AuxTransferRejectReason.IoError, notifyPeer: true);
            return;
        }

        if (completedNow)
        {
            FinalizeIncomingTransfer(inc);
            return;
        }

        if (sendAckNow)
        {
            if (!TransmitTransferAckPacket(transferId, ackBase, ackMask, complete: false))
            {
                lock (inc.Sync)
                {
                    if (!inc.IsDone) inc.AckDirty = true;
                }
                _pumpWake.Set();
            }
        }

        if (reportBytes >= 0)
        {
            RaiseProgress(new AuxTransferProgress(
                IsOutgoing: false,
                TransferType: inc.TransferType,
                SummaryName: inc.SummaryName,
                ItemCount: inc.ItemCount,
                TransferredBytes: reportBytes,
                TotalBytes: inc.TotalBytes,
                State: AuxTransferState.Progress));
        }
    }

    private void HandleTransferAckPacket(ReadOnlySpan<byte> data)
    {
        if (data.Length < 18) return;
        uint transferId = BinaryPrimitives.ReadUInt32LittleEndian(data.Slice(1, 4));
        uint baseSeq = BinaryPrimitives.ReadUInt32LittleEndian(data.Slice(5, 4));
        ulong sackMask = BinaryPrimitives.ReadUInt64LittleEndian(data.Slice(9, 8));
        bool complete = (data[17] & 0x01) != 0;

        if (!_outgoing.TryGetValue(transferId, out var tr)) return;

        bool finishedNow = false;
        long reportBytes = -1;

        lock (tr.Sync)
        {
            if (tr.IsDone) return;
            long now = Environment.TickCount64;
            tr.LastActivityMs = now;
            tr.StartAccepted = true;

            if (baseSeq > tr.BaseSeq)
            {
                for (uint s = tr.BaseSeq; s < baseSeq; s++)
                {
                    if (tr.InFlight.Remove(s, out var doneEntry))
                    {
                        tr.AckedBytes += doneEntry.Payload.Length;
                    }
                }

                tr.BaseSeq = baseSeq;
            }

            if (sackMask != 0)
            {
                for (int bit = 0; bit < 64; bit++)
                {
                    if ((sackMask & (1UL << bit)) == 0) continue;
                    uint s = baseSeq + 1u + (uint)bit;
                    if (tr.InFlight.TryGetValue(s, out var entry) && !entry.Acked)
                    {
                        entry.Acked = true;
                        tr.AckedBytes += entry.Payload.Length;
                    }
                }

                // Fast-retransmit missing baseSeq immediately on raw UDP (20ms), or after a 1500ms
                // safety stall guard over reliable transports so any edge drop recovers in ~1.5s
                // instead of stalling for 30s (without causing double-ARQ during normal KCP flow).
                int sackRetxDelayMs = _reliableUnderlyingTransport ? 1500 : 20;
                if (BitOperations.PopCount(sackMask) >= 3 &&
                    tr.InFlight.TryGetValue(tr.BaseSeq, out var missingHead) &&
                    !missingHead.Acked &&
                    now - missingHead.LastSentMs >= sackRetxDelayMs)
                {
                    missingHead.LastSentMs = 0;
                }
            }

            if (complete || tr.BaseSeq >= tr.TotalChunks)
            {
                long finalPayloadDelta = Math.Max(0, (tr.TotalBytes - tr.DirectHeaderBytes) - tr.LastReportedPayloadBytes);
                if (finalPayloadDelta > 0 && tr.DirectGroupId != null)
                {
                    tr.LastReportedPayloadBytes += finalPayloadDelta;
                    OnDirectOutgoingBytesAcked(tr.DirectGroupId, finalPayloadDelta);
                }

                tr.IsDone = true;
                finishedNow = true;
                _outgoing.TryRemove(transferId, out _);
                ClearLaneIdIfMatch(transferId);
                tr.Dispose();
            }
            else if (tr.TransferType == AuxTransferType.FileSegment && tr.DirectGroupId != null)
            {
                long payloadAcked = Math.Max(0, Math.Min(tr.TotalBytes, tr.AckedBytes) - tr.DirectHeaderBytes);
                long delta = payloadAcked - tr.LastReportedPayloadBytes;
                if (delta > 0)
                {
                    tr.LastReportedPayloadBytes = payloadAcked;
                    OnDirectOutgoingBytesAcked(tr.DirectGroupId, delta);
                }
            }
            else if (tr.TransferType == AuxTransferType.FileBatch &&
                     now - tr.LastProgressReportMs >= 160)
            {
                tr.LastProgressReportMs = now;
                reportBytes = Math.Min(tr.TotalBytes, tr.AckedBytes);
            }
        }

        if (finishedNow)
        {
            tr.InvokeCompleted(true, AuxTransferRejectReason.None, null);
            if (tr.TransferType == AuxTransferType.FileBatch)
            {
                RaiseProgress(new AuxTransferProgress(
                    IsOutgoing: true,
                    TransferType: tr.TransferType,
                    SummaryName: tr.SummaryName,
                    ItemCount: tr.ItemCount,
                    TransferredBytes: tr.TotalBytes,
                    TotalBytes: tr.TotalBytes,
                    State: AuxTransferState.Completed));
            }
        }
        else
        {
            if (reportBytes >= 0)
            {
                RaiseProgress(new AuxTransferProgress(
                    IsOutgoing: true,
                    TransferType: tr.TransferType,
                    SummaryName: tr.SummaryName,
                    ItemCount: tr.ItemCount,
                    TransferredBytes: reportBytes,
                    TotalBytes: tr.TotalBytes,
                    State: AuxTransferState.Progress));
            }

            _pumpWake.Set();
        }
    }

    private void HandleTransferCancelPacket(ReadOnlySpan<byte> data)
    {
        if (data.Length < 6) return;
        uint transferId = BinaryPrimitives.ReadUInt32LittleEndian(data.Slice(1, 4));
        var reason = (AuxTransferRejectReason)data[5];

        if (_outgoing.ContainsKey(transferId))
        {
            CancelOutgoing(transferId, reason, notifyPeer: false);
        }

        if (_incoming.ContainsKey(transferId))
        {
            CancelIncoming(transferId, reason, notifyPeer: false);
        }
    }

    private void HandleTransferKeepAlivePacket(ReadOnlySpan<byte> data)
    {
        if (data.Length < 5) return;
        uint transferId = BinaryPrimitives.ReadUInt32LittleEndian(data.Slice(1, 4));
        long now = Environment.TickCount64;
        if (_incoming.TryGetValue(transferId, out var inc))
        {
            lock (inc.Sync)
            {
                inc.LastActivityMs = now;
            }
        }

        if (_outgoing.TryGetValue(transferId, out var tr))
        {
            lock (tr.Sync)
            {
                tr.LastActivityMs = now;
            }
        }
    }

    private void FinalizeIncomingTransfer(IncomingTransfer inc)
    {
        byte[]? memBytes = null;
        IReadOnlyList<string>? stagedRoots = null;
        bool ok = false;

        lock (inc.Sync)
        {
            if (inc.IsDone) return;
            inc.IsDone = true;
            _incoming.TryRemove(inc.TransferId, out _);
            try
            {
                if (inc.ReceivedBytes != inc.TotalBytes)
                {
                    throw new InvalidDataException($"Byte count mismatch ({inc.ReceivedBytes} != {inc.TotalBytes})");
                }

                if (inc.TransferType == AuxTransferType.FileSegment)
                {
                    ok = inc.CompleteFileSegment();
                }
                else if (inc.TransferType == AuxTransferType.FileBatch)
                {
                    stagedRoots = inc.CompleteFileBatch();
                    ok = stagedRoots != null && stagedRoots.Count > 0;
                }
                else
                {
                    memBytes = inc.CompleteMemory();
                    ok = memBytes != null;
                }
            }
            catch (Exception ex)
            {
                _log?.Warn($"FinalizeIncomingTransfer({inc.TransferId}) failed: {ex.Message}");
                inc.DisposeAndCleanup(deleteStaging: true);
                ok = false;
            }
        }

        if (!ok)
        {
            TransmitTransferCancelPacket(inc.TransferId, AuxTransferRejectReason.IoError);
            if (inc.TransferType == AuxTransferType.FileBatch)
            {
                RaiseProgress(new AuxTransferProgress(
                    IsOutgoing: false,
                    TransferType: inc.TransferType,
                    SummaryName: inc.SummaryName,
                    ItemCount: inc.ItemCount,
                    TransferredBytes: inc.ReceivedBytes,
                    TotalBytes: inc.TotalBytes,
                    State: AuxTransferState.Failed,
                    RejectReason: AuxTransferRejectReason.IoError));
            }

            return;
        }

        _recentlyCompletedIncoming[inc.TransferId] = (inc.TotalChunks, Environment.TickCount64);


        for (int i = 0; i < 3; i++)
        {
            TransmitTransferAckPacket(inc.TransferId, inc.TotalChunks, 0, complete: true);
        }


        _ = Task.Run(() =>
        {
            if (_disposed) return;
            try
            {
                if (inc.TransferType == AuxTransferType.ClipboardText && memBytes != null)
                {
                    string text = Encoding.UTF8.GetString(memBytes);
                    ClipboardTextReceived?.Invoke(text);
                }
                else if (inc.TransferType == AuxTransferType.ClipboardImage && memBytes != null)
                {
                    if (WindowsClipboardHelper.IsEncodedImageBytes(memBytes))
                    {
                        ClipboardImageReceived?.Invoke(memBytes);
                    }
                    else
                    {
                        byte[]? dib = WindowsClipboardHelper.DecompressDib(memBytes, MaxDecompressedImageBytes);
                        if (dib != null && dib.Length >= 40)
                        {
                            ClipboardImageReceived?.Invoke(dib);
                        }
                    }
                }
                else if (inc.TransferType == AuxTransferType.DesktopWallpaper && memBytes != null)
                {
                    DesktopWallpaperReceived?.Invoke(memBytes);
                }
                else if (inc.TransferType == AuxTransferType.FileControl && memBytes != null)
                {
                    string json = Encoding.UTF8.GetString(memBytes);
                    FileControlMessageReceived?.Invoke(json);
                }
                else if (inc.TransferType == AuxTransferType.UsbDriveRpc && memBytes != null)
                {
                    UsbDriveRpcReceived?.Invoke(memBytes);
                }
                else if (inc.TransferType == AuxTransferType.UsbIpTunnel && memBytes != null)
                {
                    UsbIpTunnelReceived?.Invoke(memBytes);
                }
                else if (inc.TransferType == AuxTransferType.FileBatch && stagedRoots != null)
                {
                    FilesReceived?.Invoke(stagedRoots, inc.ItemCount, inc.TotalBytes);
                    RaiseProgress(new AuxTransferProgress(
                        IsOutgoing: false,
                        TransferType: AuxTransferType.FileBatch,
                        SummaryName: inc.SummaryName,
                        ItemCount: inc.ItemCount,
                        TransferredBytes: inc.TotalBytes,
                        TotalBytes: inc.TotalBytes,
                        State: AuxTransferState.Completed));
                }
            }
            catch (Exception ex)
            {
                _log?.Warn($"Aux transfer delivery callback error: {ex.Message}");
            }
        });
    }

    private void FailOutgoingLocked(OutgoingTransfer tr, AuxTransferRejectReason reason, string message)
    {
        if (tr.IsDone) return;
        tr.IsDone = true;
        _outgoing.TryRemove(tr.TransferId, out _);
        ClearLaneIdIfMatch(tr.TransferId);
        tr.Dispose();
        tr.InvokeCompleted(false, reason, message);
        TransmitTransferCancelPacket(tr.TransferId, reason);

        if (tr.TransferType == AuxTransferType.FileBatch)
        {
            RaiseProgress(new AuxTransferProgress(
                IsOutgoing: true,
                TransferType: tr.TransferType,
                SummaryName: tr.SummaryName,
                ItemCount: tr.ItemCount,
                TransferredBytes: tr.AckedBytes,
                TotalBytes: tr.TotalBytes,
                State: AuxTransferState.Failed,
                RejectReason: reason,
                ErrorMessage: message));
        }
    }

    private void CancelOutgoing(uint transferId, AuxTransferRejectReason reason, bool notifyPeer)
    {
        if (!_outgoing.TryRemove(transferId, out var tr)) return;
        bool wasActive;
        lock (tr.Sync)
        {
            wasActive = !tr.IsDone;
            tr.IsDone = true;
            tr.Dispose();
        }

        ClearLaneIdIfMatch(transferId);
        tr.InvokeCompleted(false, reason, null);
        if (notifyPeer && wasActive)
        {
            TransmitTransferCancelPacket(transferId, reason);
        }

        if (wasActive && tr.TransferType == AuxTransferType.FileBatch)
        {
            RaiseProgress(new AuxTransferProgress(
                IsOutgoing: true,
                TransferType: tr.TransferType,
                SummaryName: tr.SummaryName,
                ItemCount: tr.ItemCount,
                TransferredBytes: tr.AckedBytes,
                TotalBytes: tr.TotalBytes,
                State: reason == AuxTransferRejectReason.Cancelled
                    ? AuxTransferState.Cancelled
                    : AuxTransferState.Failed,
                RejectReason: reason));
        }
    }

    private void CancelIncoming(uint transferId, AuxTransferRejectReason reason, bool notifyPeer)
    {
        if (!_incoming.TryRemove(transferId, out var inc)) return;
        bool wasActive;
        lock (inc.Sync)
        {
            wasActive = !inc.IsDone;
            inc.IsDone = true;
            inc.DisposeAndCleanup(deleteStaging: true);
        }

        if (notifyPeer && wasActive)
        {
            _recentlyCancelledIncoming[transferId] = Environment.TickCount64;
            TransmitTransferCancelPacket(transferId, reason);
        }

        if (wasActive && inc.TransferType == AuxTransferType.FileBatch)
        {
            RaiseProgress(new AuxTransferProgress(
                IsOutgoing: false,
                TransferType: inc.TransferType,
                SummaryName: inc.SummaryName,
                ItemCount: inc.ItemCount,
                TransferredBytes: inc.ReceivedBytes,
                TotalBytes: inc.TotalBytes,
                State: reason == AuxTransferRejectReason.Cancelled
                    ? AuxTransferState.Cancelled
                    : AuxTransferState.Failed,
                RejectReason: reason));
        }
    }

    private void ClearLaneIdIfMatch(uint transferId)
    {
        lock (_laneLock)
        {
            if (_activeClipboardOutId == transferId) _activeClipboardOutId = 0;
            if (_activeFileOutId == transferId) _activeFileOutId = 0;
            if (_activeWallpaperOutId == transferId) _activeWallpaperOutId = 0;
        }
    }

    private void RaiseProgress(AuxTransferProgress progress)
    {
        try
        {
            TransferProgressChanged?.Invoke(progress);
        }
        catch
        {
        }

        // Mirror clipboard/legacy FileBatch progress into DirectTransferUpdated so
        // FileTransferWindow, embedded FileTransferPanel, and ActiveTransferBanner
        // always show live progress and 1-click Cancel for EVERY active file transfer.
        if (progress.TransferType == AuxTransferType.FileBatch)
        {
            var status = progress.State switch
            {
                AuxTransferState.Started => DirectTransferStatus.Transferring,
                AuxTransferState.Progress => DirectTransferStatus.Transferring,
                AuxTransferState.Completed => DirectTransferStatus.Completed,
                AuxTransferState.Cancelled => DirectTransferStatus.Cancelled,
                AuxTransferState.Rejected => DirectTransferStatus.Rejected,
                _ => DirectTransferStatus.Failed
            };
            string gid = progress.IsOutgoing ? "clipboard-out-active" : "clipboard-in-active";
            string name = string.IsNullOrWhiteSpace(progress.SummaryName)
                ? $"剪贴板文件 ({progress.ItemCount} 项)"
                : progress.SummaryName;
            RaiseDirectTransferUpdate(new DirectTransferSnapshot(
                GroupId: gid,
                IsOutgoing: progress.IsOutgoing,
                DisplayName: name,
                IsFolder: false,
                TotalFiles: Math.Max(1, progress.ItemCount),
                CompletedFiles: status == DirectTransferStatus.Completed ? Math.Max(1, progress.ItemCount) : 0,
                TransferredBytes: progress.TransferredBytes,
                TotalBytes: progress.TotalBytes,
                SpeedBytesPerSec: 0,
                ActiveThreads: status == DirectTransferStatus.Transferring ? 1 : 0,
                Status: status,
                ErrorMessage: progress.ErrorMessage));
        }
    }

    private static ulong BuildSackMaskLocked(IncomingTransfer inc)
    {
        ulong mask = 0;
        for (int bit = 0; bit < 64; bit++)
        {
            if (inc.OutOfOrder.ContainsKey(inc.BaseSeq + 1u + (uint)bit))
            {
                mask |= 1UL << bit;
            }
        }

        return mask;
    }

    private void TransmitFeatureConfigPacket(uint seq, AuxFeatureConfig cfg)
    {
        byte[] buf = new byte[15];
        buf[0] = KindFeatureConfig;
        BinaryPrimitives.WriteUInt32LittleEndian(buf.AsSpan(1, 4), seq);
        buf[5] = (byte)(cfg.SharedClipboardEnabled ? 1 : 0);
        buf[6] = (byte)(cfg.FileTransferEnabled ? 1 : 0);
        buf[7] = (byte)cfg.FileTransferDirection;
        ushort wireMaxFileMb = cfg.MaxFileTransferMb <= 0
            ? (ushort)0
            : (ushort)Math.Clamp(cfg.MaxFileTransferMb, 1, 65535);
        BinaryPrimitives.WriteUInt16LittleEndian(buf.AsSpan(8, 2), wireMaxFileMb);
        BinaryPrimitives.WriteUInt16LittleEndian(buf.AsSpan(10, 2), (ushort)Math.Clamp(cfg.MaxClipboardMb, 1, 64));
        BinaryPrimitives.WriteUInt16LittleEndian(buf.AsSpan(12, 2), (ushort)LocalAdvertisedMaxChunkPayload);
        buf[14] = (byte)BandwidthProfile;
        SafeSendRaw(buf, buf.Length);
    }

    private void TransmitFeatureConfigAckPacket(uint seq, bool hostAllowsFileTransfer)
    {
        byte[] buf = new byte[8];
        buf[0] = KindFeatureConfigAck;
        BinaryPrimitives.WriteUInt32LittleEndian(buf.AsSpan(1, 4), seq);
        buf[5] = (byte)(hostAllowsFileTransfer ? 1 : 0);
        BinaryPrimitives.WriteUInt16LittleEndian(buf.AsSpan(6, 2), (ushort)LocalAdvertisedMaxChunkPayload);
        SafeSendRaw(buf, buf.Length);
    }

    private void TransmitTransferStartPacket(OutgoingTransfer tr)
    {
        byte[] summaryBytes = Encoding.UTF8.GetBytes(tr.SummaryName);
        byte[] buf = new byte[24 + summaryBytes.Length];
        buf[0] = KindTransferStart;
        BinaryPrimitives.WriteUInt32LittleEndian(buf.AsSpan(1, 4), tr.TransferId);
        buf[5] = (byte)tr.TransferType;
        BinaryPrimitives.WriteInt64LittleEndian(buf.AsSpan(6, 8), tr.TotalBytes);
        BinaryPrimitives.WriteUInt32LittleEndian(buf.AsSpan(14, 4), tr.TotalChunks);
        BinaryPrimitives.WriteInt32LittleEndian(buf.AsSpan(18, 4), tr.ItemCount);
        BinaryPrimitives.WriteUInt16LittleEndian(buf.AsSpan(22, 2), (ushort)summaryBytes.Length);
        if (summaryBytes.Length > 0)
        {
            Buffer.BlockCopy(summaryBytes, 0, buf, 24, summaryBytes.Length);
        }

        SafeSendRaw(buf, buf.Length);
    }

    private void TransmitTransferStartAckPacket(uint transferId, bool accepted, AuxTransferRejectReason reason)
    {
        byte[] buf = new byte[7];
        buf[0] = KindTransferStartAck;
        BinaryPrimitives.WriteUInt32LittleEndian(buf.AsSpan(1, 4), transferId);
        buf[5] = (byte)(accepted ? 1 : 0);
        buf[6] = (byte)reason;
        SafeSendRaw(buf, buf.Length);
    }

    private bool TransmitTransferChunkPacket(uint transferId, uint chunkIndex, uint crc32, byte[] payload)
    {
        int totalLen = 13 + payload.Length;
        byte[] buf = ArrayPool<byte>.Shared.Rent(totalLen);
        try
        {
            buf[0] = KindTransferChunk;
            BinaryPrimitives.WriteUInt32LittleEndian(buf.AsSpan(1, 4), transferId);
            BinaryPrimitives.WriteUInt32LittleEndian(buf.AsSpan(5, 4), chunkIndex);
            BinaryPrimitives.WriteUInt32LittleEndian(buf.AsSpan(9, 4), crc32);
            Buffer.BlockCopy(payload, 0, buf, 13, payload.Length);
            return SafeSendRaw(buf, totalLen);
        }
        finally
        {
            ArrayPool<byte>.Shared.Return(buf);
        }
    }

    private bool TransmitTransferAckPacket(uint transferId, uint baseSeq, ulong sackMask, bool complete)
    {
        byte[] buf = new byte[18];
        buf[0] = KindTransferAck;
        BinaryPrimitives.WriteUInt32LittleEndian(buf.AsSpan(1, 4), transferId);
        BinaryPrimitives.WriteUInt32LittleEndian(buf.AsSpan(5, 4), baseSeq);
        BinaryPrimitives.WriteUInt64LittleEndian(buf.AsSpan(9, 8), sackMask);
        buf[17] = (byte)(complete ? 1 : 0);
        return SafeSendRaw(buf, buf.Length);
    }

    private void TransmitTransferCancelPacket(uint transferId, AuxTransferRejectReason reason)
    {
        byte[] buf = new byte[6];
        buf[0] = KindTransferCancel;
        BinaryPrimitives.WriteUInt32LittleEndian(buf.AsSpan(1, 4), transferId);
        buf[5] = (byte)reason;
        SafeSendRaw(buf, buf.Length);
    }

    private void TransmitTransferKeepAlivePacket(uint transferId)
    {
        byte[] buf = new byte[5];
        buf[0] = KindTransferKeepAlive;
        BinaryPrimitives.WriteUInt32LittleEndian(buf.AsSpan(1, 4), transferId);
        SafeSendRaw(buf, buf.Length);
    }

    private bool SafeSendRaw(byte[] data, int length)
    {
        if (_disposed) return false;
        try
        {
            return _sendRaw(data, length);
        }
        catch
        {
            return false;
        }
    }

    private static byte[]? ReadNextChunkFromStream(Stream stream, int maxLen)
    {
        byte[] buf = new byte[maxLen];
        int totalRead = 0;
        while (totalRead < maxLen)
        {
            int n = stream.Read(buf, totalRead, maxLen - totalRead);
            if (n <= 0) break;
            totalRead += n;
        }

        if (totalRead == 0) return null;
        if (totalRead == maxLen) return buf;
        Array.Resize(ref buf, totalRead);
        return buf;
    }

    private static string TruncateUtf8(string text, int maxBytes)
    {
        if (string.IsNullOrEmpty(text)) return string.Empty;
        if (Encoding.UTF8.GetByteCount(text) <= maxBytes) return text;
        var sb = new StringBuilder();
        int used = 0;
        foreach (Rune r in text.EnumerateRunes())
        {
            int sz = r.Utf8SequenceLength;
            if (used + sz > maxBytes) break;
            sb.Append(r.ToString());
            used += sz;
        }

        return sb.ToString();
    }

    private static uint[] BuildCrc32Table()
    {
        uint[] table = new uint[256];
        for (uint i = 0; i < 256; i++)
        {
            uint c = i;
            for (int k = 0; k < 8; k++)
            {
                c = (c & 1) != 0 ? (0xEDB88320u ^ (c >> 1)) : (c >> 1);
            }

            table[i] = c;
        }

        return table;
    }

    private static uint ComputeCrc32(ReadOnlySpan<byte> data)
    {
        uint crc = 0xFFFFFFFFu;
        for (int i = 0; i < data.Length; i++)
        {
            crc = Crc32Table[(crc ^ data[i]) & 0xFF] ^ (crc >> 8);
        }

        return ~crc;
    }

    public void Dispose()
    {
        if (_disposed) return;
        _disposed = true;
        try
        {
            _disposeCts.Cancel();
        }
        catch
        {
        }

        _pumpWake.Set();
        if (_pumpThread.IsAlive && Thread.CurrentThread != _pumpThread)
        {
            _pumpThread.Join(500);
        }

        foreach (var kv in _outgoing)
        {
            lock (kv.Value.Sync)
            {
                kv.Value.IsDone = true;
                kv.Value.Dispose();
            }
        }

        _outgoing.Clear();

        foreach (var kv in _incoming)
        {
            lock (kv.Value.Sync)
            {
                kv.Value.IsDone = true;
                kv.Value.DisposeAndCleanup(deleteStaging: true);
            }
        }

        _incoming.Clear();
        DisposeDirectTransfers();
        _pumpWake.Dispose();
        _disposeCts.Dispose();
    }

    private sealed record FileBatchBuildResult(
        FileBatchReadStream? Stream,
        int ItemCount,
        long TotalFileBytes,
        string SummaryName,
        AuxTransferRejectReason RejectReason);

    private static FileBatchBuildResult BuildFileBatch(IReadOnlyList<string> sourcePaths, long maxTotalBytes)
    {
        var manifest = new FileBatchManifest();
        var fileSources = new List<(string FullPath, long Size)>();
        var usedRootNames = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        long totalFileBytes = 0;
        int topLevelCount = 0;
        string firstName = string.Empty;

        var enumOpts = new EnumerationOptions
        {
            IgnoreInaccessible = true,
            RecurseSubdirectories = false,
            AttributesToSkip = FileAttributes.ReparsePoint
        };

        foreach (string rawPath in sourcePaths)
        {
            if (string.IsNullOrWhiteSpace(rawPath)) continue;
            string fullPath;
            try
            {
                fullPath = Path.GetFullPath(rawPath);
            }
            catch
            {
                continue;
            }

            bool isFile = File.Exists(fullPath);
            bool isDir = !isFile && Directory.Exists(fullPath);
            if (!isFile && !isDir) continue;

            string leaf =
                Path.GetFileName(fullPath.TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar));
            if (string.IsNullOrWhiteSpace(leaf)) continue;

            string rootName = MakeUniqueName(leaf, usedRootNames);
            manifest.Roots.Add(rootName);
            topLevelCount++;
            if (string.IsNullOrEmpty(firstName)) firstName = rootName;

            if (isFile)
            {
                var fi = new FileInfo(fullPath);
                totalFileBytes += fi.Length;
                if (maxTotalBytes > 0 && totalFileBytes > maxTotalBytes)
                {
                    return new FileBatchBuildResult(null, topLevelCount, totalFileBytes, firstName,
                        AuxTransferRejectReason.TooLarge);
                }

                manifest.Items.Add(new FileBatchItem
                {
                    RelPath = rootName,
                    Size = fi.Length,
                    IsDirectory = false
                });
                fileSources.Add((fullPath, fi.Length));
            }
            else
            {
                manifest.Items.Add(new FileBatchItem
                {
                    RelPath = rootName,
                    Size = 0,
                    IsDirectory = true
                });

                var stack = new Stack<(string DirPath, string RelPrefix)>();
                stack.Push((fullPath, rootName));

                while (stack.Count > 0)
                {
                    var (curDir, relPrefix) = stack.Pop();
                    IEnumerable<string> subDirs;
                    IEnumerable<string> files;
                    try
                    {
                        subDirs = Directory.EnumerateDirectories(curDir, "*", enumOpts);
                        files = Directory.EnumerateFiles(curDir, "*", enumOpts);
                    }
                    catch
                    {
                        continue;
                    }

                    foreach (string sub in subDirs)
                    {
                        string subLeaf = Path.GetFileName(sub);
                        if (string.IsNullOrEmpty(subLeaf)) continue;
                        string rel = $"{relPrefix}/{subLeaf}";
                        manifest.Items.Add(new FileBatchItem
                        {
                            RelPath = rel,
                            Size = 0,
                            IsDirectory = true
                        });
                        stack.Push((sub, rel));
                    }

                    foreach (string f in files)
                    {
                        string fLeaf = Path.GetFileName(f);
                        if (string.IsNullOrEmpty(fLeaf)) continue;
                        long len;
                        try
                        {
                            len = new FileInfo(f).Length;
                        }
                        catch
                        {
                            continue;
                        }

                        totalFileBytes += len;
                        if (maxTotalBytes > 0 && totalFileBytes > maxTotalBytes)
                        {
                            return new FileBatchBuildResult(null, topLevelCount, totalFileBytes, firstName,
                                AuxTransferRejectReason.TooLarge);
                        }

                        manifest.Items.Add(new FileBatchItem
                        {
                            RelPath = $"{relPrefix}/{fLeaf}",
                            Size = len,
                            IsDirectory = false
                        });
                        fileSources.Add((f, len));
                    }
                }
            }
        }

        if (manifest.Items.Count == 0)
        {
            return new FileBatchBuildResult(null, 0, 0, string.Empty, AuxTransferRejectReason.IoError);
        }

        byte[] manifestBytes = JsonSerializer.SerializeToUtf8Bytes(manifest);
        if (manifestBytes.Length > MaxManifestBytes)
        {
            return new FileBatchBuildResult(null, topLevelCount, totalFileBytes, firstName,
                AuxTransferRejectReason.TooLarge);
        }

        string summary = topLevelCount <= 1 ? firstName : $"{firstName} (+{topLevelCount - 1})";
        var stream = new FileBatchReadStream(manifestBytes, fileSources, totalFileBytes);
        return new FileBatchBuildResult(stream, topLevelCount, totalFileBytes, summary, AuxTransferRejectReason.None);
    }

    private static string MakeUniqueName(string name, HashSet<string> used)
    {
        if (used.Add(name)) return name;
        string stem = Path.GetFileNameWithoutExtension(name);
        string ext = Path.GetExtension(name);
        for (int i = 2; i < 10000; i++)
        {
            string candidate = $"{stem} ({i}){ext}";
            if (used.Add(candidate)) return candidate;
        }

        string fallback = $"{stem}_{Guid.NewGuid():N}{ext}";
        used.Add(fallback);
        return fallback;
    }

    private sealed class SentChunkEntry
    {
        public byte[] Payload
        {
            get;
        }

        public uint Crc32
        {
            get;
        }

        public long LastSentMs
        {
            get;
            set;
        }

        public bool Acked
        {
            get;
            set;
        }

        public SentChunkEntry(byte[] payload, uint crc32, long lastSentMs)
        {
            Payload = payload;
            Crc32 = crc32;
            LastSentMs = lastSentMs;
        }
    }

    private sealed class OutgoingTransfer : IDisposable
    {
        public object Sync
        {
            get;
        } = new();

        public uint TransferId
        {
            get;
        }

        public AuxTransferType TransferType
        {
            get;
        }

        public Stream SourceStream
        {
            get;
        }

        public long TotalBytes
        {
            get;
        }

        public uint TotalChunks
        {
            get;
        }

        public int ItemCount
        {
            get;
        }

        public string SummaryName
        {
            get;
        }

        public long CreatedMs
        {
            get;
        }

        public long LastStartSendMs
        {
            get;
            set;
        }

        public long LastActivityMs
        {
            get;
            set;
        }

        public long LastProgressReportMs
        {
            get;
            set;
        }

        public bool StartAccepted
        {
            get;
            set;
        }

        public bool IsDone
        {
            get;
            set;
        }

        public uint BaseSeq
        {
            get;
            set;
        }

        public uint NextReadSeq
        {
            get;
            set;
        }

        public long AckedBytes
        {
            get;
            set;
        }

        public Dictionary<uint, SentChunkEntry> InFlight
        {
            get;
        } = new();

        public int ChunkSize { get; }
        public byte[]? PendingChunk { get; set; }
        public uint PendingChunkCrc { get; set; }
        public string? DirectGroupId { get; init; }
        public long DirectHeaderBytes { get; init; }
        public long LastReportedPayloadBytes { get; set; }
        public volatile bool IsPaused;
        public long LastKeepAliveMs { get; set; }
        public Action<uint, bool, AuxTransferRejectReason, string?>? OnCompleted { get; init; }
        private int _completedInvoked;

        public void InvokeCompleted(bool success, AuxTransferRejectReason reason, string? error)
        {
            if (Interlocked.Exchange(ref _completedInvoked, 1) == 0)
            {
                try
                {
                    OnCompleted?.Invoke(TransferId, success, reason, error);
                }
                catch
                {
                }
            }
        }

        public OutgoingTransfer(
            uint transferId,
            AuxTransferType transferType,
            Stream sourceStream,
            long totalBytes,
            uint totalChunks,
            int chunkSize,
            int itemCount,
            string summaryName)
        {
            TransferId = transferId;
            TransferType = transferType;
            SourceStream = sourceStream;
            TotalBytes = totalBytes;
            TotalChunks = totalChunks;
            ChunkSize = Math.Clamp(chunkSize, 512, ReliableBulkChunkPayloadSize);
            ItemCount = itemCount;
            SummaryName = summaryName;
            long now = Environment.TickCount64;
            CreatedMs = now;
            LastStartSendMs = now;
            LastActivityMs = now;
            LastProgressReportMs = now;
        }

        public void Dispose()
        {
            InFlight.Clear();
            try
            {
                SourceStream.Dispose();
            }
            catch
            {
            }
        }
    }

    private sealed class IncomingTransfer
    {
        public object Sync
        {
            get;
        } = new();

        public uint TransferId
        {
            get;
        }

        public AuxTransferType TransferType
        {
            get;
        }

        public long TotalBytes
        {
            get;
        }

        public uint TotalChunks
        {
            get;
        }

        public int ItemCount
        {
            get;
        }

        public string SummaryName
        {
            get;
        }

        public long LastActivityMs
        {
            get;
            set;
        }

        public long LastAckSentMs
        {
            get;
            set;
        }

        public long LastProgressReportMs
        {
            get;
            set;
        }

        public bool AckDirty
        {
            get;
            set;
        }

        public int ChunksSinceLastAck
        {
            get;
            set;
        }

        public bool IsDone
        {
            get;
            set;
        }

        public uint BaseSeq
        {
            get;
            set;
        }

        public long ReceivedBytes
        {
            get;
            set;
        }

        public Dictionary<uint, byte[]> OutOfOrder
        {
            get;
        } = new();

        private MemoryStream? _memoryDest;
        private FileBatchWriteSink? _fileSink;
        private FileSegmentWriteSink? _segmentSink;

        public IncomingTransfer(
            uint transferId,
            AuxTransferType transferType,
            long totalBytes,
            uint totalChunks,
            int itemCount,
            string summaryName,
            string stagingSubDir,
            AuxTransferChannel owner)
        {
            TransferId = transferId;
            TransferType = transferType;
            TotalBytes = totalBytes;
            TotalChunks = totalChunks;
            ItemCount = itemCount;
            SummaryName = summaryName;
            long now = Environment.TickCount64;
            LastActivityMs = now;
            LastAckSentMs = now;
            LastProgressReportMs = now;

            if (transferType == AuxTransferType.FileSegment)
            {
                _segmentSink = new FileSegmentWriteSink(owner, totalBytes);
            }
            else if (transferType == AuxTransferType.FileBatch)
            {
                string batchDir = Path.Combine(
                    WindowsClipboardHelper.StagingRootDir,
                    stagingSubDir,
                    $"{DateTime.UtcNow:yyyyMMdd_HHmmss}_{transferId}_{Guid.NewGuid().ToString("N")[..6]}");
                _fileSink = new FileBatchWriteSink(batchDir, totalBytes);
            }
            else
            {
                _memoryDest = new MemoryStream((int)Math.Min(totalBytes, 1024 * 1024));
            }
        }

        public void WriteSequential(byte[] data)
        {
            if (_segmentSink != null)
            {
                _segmentSink.Write(data);
            }
            else if (_fileSink != null)
            {
                _fileSink.Write(data);
            }
            else
            {
                _memoryDest?.Write(data, 0, data.Length);
            }
        }

        public bool CompleteFileSegment()
        {
            if (_segmentSink == null) return false;
            bool ok = _segmentSink.FinalizeSegment();
            _segmentSink.Dispose();
            _segmentSink = null;
            OutOfOrder.Clear();
            return ok;
        }

        public byte[]? CompleteMemory()
        {
            if (_memoryDest == null) return null;
            byte[] result = _memoryDest.ToArray();
            _memoryDest.Dispose();
            _memoryDest = null;
            OutOfOrder.Clear();
            return result;
        }

        public IReadOnlyList<string>? CompleteFileBatch()
        {
            if (_fileSink == null) return null;
            var roots = _fileSink.FinalizeAndGetRoots();
            _fileSink.Dispose();
            _fileSink = null;
            OutOfOrder.Clear();
            return roots;
        }

        public void DisposeAndCleanup(bool deleteStaging)
        {
            OutOfOrder.Clear();
            try
            {
                _memoryDest?.Dispose();
            }
            catch
            {
            }

            _memoryDest = null;

            if (_segmentSink != null)
            {
                try
                {
                    if (deleteStaging)
                    {
                        _segmentSink.NotifyAborted();
                    }

                    _segmentSink.Dispose();
                }
                catch
                {
                }

                _segmentSink = null;
            }

            if (_fileSink != null)
            {
                string dir = _fileSink.BatchRootDir;
                try
                {
                    _fileSink.Dispose();
                }
                catch
                {
                }

                _fileSink = null;
                if (deleteStaging)
                {
                    try
                    {
                        if (Directory.Exists(dir)) Directory.Delete(dir, recursive: true);
                    }
                    catch
                    {
                    }
                }
            }
        }
    }

    private sealed class FileBatchManifest
    {
        [JsonPropertyName("roots")]
        public List<string> Roots
        {
            get;
            set;
        } = [];

        [JsonPropertyName("items")]
        public List<FileBatchItem> Items
        {
            get;
            set;
        } = [];
    }

    private sealed class FileBatchItem
    {
        [JsonPropertyName("rel")]
        public string RelPath
        {
            get;
            set;
        } = string.Empty;

        [JsonPropertyName("size")]
        public long Size
        {
            get;
            set;
        }

        [JsonPropertyName("dir")]
        public bool IsDirectory
        {
            get;
            set;
        }
    }

    private sealed class FileBatchReadStream : Stream
    {
        private readonly byte[] _headerAndManifest;
        private readonly List<(string FullPath, long Size)> _files;
        private readonly long _totalLength;

        private int _headerPos;
        private int _fileIndex;
        private FileStream? _currentFileStream;
        private long _currentFileRemaining;
        private long _position;

        public FileBatchReadStream(byte[] manifestBytes, List<(string FullPath, long Size)> files, long totalFileBytes)
        {
            _headerAndManifest = new byte[4 + manifestBytes.Length];
            BinaryPrimitives.WriteInt32LittleEndian(_headerAndManifest.AsSpan(0, 4), manifestBytes.Length);
            Buffer.BlockCopy(manifestBytes, 0, _headerAndManifest, 4, manifestBytes.Length);
            _files = files;
            _totalLength = _headerAndManifest.Length + totalFileBytes;
        }

        public override bool CanRead => true;
        public override bool CanSeek => false;
        public override bool CanWrite => false;
        public override long Length => _totalLength;

        public override long Position
        {
            get => _position;
            set => throw new NotSupportedException();
        }

        public override int Read(byte[] buffer, int offset, int count)
        {
            int written = 0;
            while (written < count)
            {
                if (_headerPos < _headerAndManifest.Length)
                {
                    int take = Math.Min(count - written, _headerAndManifest.Length - _headerPos);
                    Buffer.BlockCopy(_headerAndManifest, _headerPos, buffer, offset + written, take);
                    _headerPos += take;
                    written += take;
                    _position += take;
                    continue;
                }

                if (_currentFileStream == null)
                {
                    while (_fileIndex < _files.Count && _files[_fileIndex].Size == 0)
                    {
                        _fileIndex++;
                    }

                    if (_fileIndex >= _files.Count) break;

                    var (path, size) = _files[_fileIndex];
                    _currentFileStream = new FileStream(path, FileMode.Open, FileAccess.Read,
                        FileShare.ReadWrite | FileShare.Delete, 65536);
                    _currentFileRemaining = size;
                }

                int toRead = (int)Math.Min(count - written, _currentFileRemaining);
                int n = _currentFileStream.Read(buffer, offset + written, toRead);
                if (n <= 0)
                {
                    Array.Clear(buffer, offset + written, toRead);
                    n = toRead;
                }

                written += n;
                _position += n;
                _currentFileRemaining -= n;

                if (_currentFileRemaining <= 0)
                {
                    _currentFileStream.Dispose();
                    _currentFileStream = null;
                    _fileIndex++;
                }
            }

            return written;
        }

        protected override void Dispose(bool disposing)
        {
            if (disposing)
            {
                _currentFileStream?.Dispose();
                _currentFileStream = null;
            }

            base.Dispose(disposing);
        }

        public override void Flush()
        {
        }

        public override long Seek(long offset, SeekOrigin origin) => throw new NotSupportedException();
        public override void SetLength(long value) => throw new NotSupportedException();
        public override void Write(byte[] buffer, int offset, int count) => throw new NotSupportedException();
    }

    private sealed class FileBatchWriteSink : IDisposable
    {
        public string BatchRootDir
        {
            get;
        }

        private readonly string _batchRootPrefix;
        private readonly long _expectedTotalBytes;

        private readonly byte[] _lenBuf = new byte[4];
        private int _lenBufPos;
        private byte[]? _manifestBuf;
        private int _manifestPos;
        private bool _manifestParsed;

        private FileBatchManifest? _manifest;
        private readonly List<(string FullPath, long Size)> _nonEmptyFiles = [];
        private int _fileIndex;
        private FileStream? _currentOut;
        private long _currentRemaining;

        public FileBatchWriteSink(string batchRootDir, long expectedTotalBytes)
        {
            BatchRootDir = Path.GetFullPath(batchRootDir);
            _batchRootPrefix = BatchRootDir.TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar) +
                               Path.DirectorySeparatorChar;
            _expectedTotalBytes = expectedTotalBytes;
            Directory.CreateDirectory(BatchRootDir);
        }

        public void Write(ReadOnlySpan<byte> data)
        {
            int offset = 0;
            while (offset < data.Length)
            {
                if (!_manifestParsed)
                {
                    if (_lenBufPos < 4)
                    {
                        int take = Math.Min(4 - _lenBufPos, data.Length - offset);
                        data.Slice(offset, take).CopyTo(_lenBuf.AsSpan(_lenBufPos));
                        _lenBufPos += take;
                        offset += take;
                        if (_lenBufPos == 4)
                        {
                            int mLen = BinaryPrimitives.ReadInt32LittleEndian(_lenBuf);
                            if (mLen <= 0 || mLen > MaxManifestBytes || 4L + mLen > _expectedTotalBytes)
                            {
                                throw new InvalidDataException("Invalid file batch manifest length");
                            }

                            _manifestBuf = new byte[mLen];
                        }

                        continue;
                    }

                    if (_manifestBuf != null && _manifestPos < _manifestBuf.Length)
                    {
                        int take = Math.Min(_manifestBuf.Length - _manifestPos, data.Length - offset);
                        data.Slice(offset, take).CopyTo(_manifestBuf.AsSpan(_manifestPos));
                        _manifestPos += take;
                        offset += take;
                        if (_manifestPos == _manifestBuf.Length)
                        {
                            ParseAndPrepareManifest();
                        }

                        continue;
                    }
                }

                if (_currentOut == null)
                {
                    if (_fileIndex >= _nonEmptyFiles.Count)
                    {
                        throw new InvalidDataException("Received excess bytes past end of file batch");
                    }

                    var (destPath, size) = _nonEmptyFiles[_fileIndex];
                    string? parent = Path.GetDirectoryName(destPath);
                    if (!string.IsNullOrEmpty(parent)) Directory.CreateDirectory(parent);
                    _currentOut = new FileStream(destPath, FileMode.Create, FileAccess.Write, FileShare.None, 65536);
                    _currentRemaining = size;
                }

                int writeCount = (int)Math.Min(data.Length - offset, _currentRemaining);
                _currentOut.Write(data.Slice(offset, writeCount));
                offset += writeCount;
                _currentRemaining -= writeCount;

                if (_currentRemaining <= 0)
                {
                    _currentOut.Flush();
                    _currentOut.Dispose();
                    _currentOut = null;
                    _fileIndex++;
                }
            }
        }

        private void ParseAndPrepareManifest()
        {
            FileBatchManifest manifest;
            using (var doc = JsonDocument.Parse(_manifestBuf!))
            {
                var root = doc.RootElement;
                manifest = new FileBatchManifest();
                if (root.TryGetProperty("roots", out var rootsEl) && rootsEl.ValueKind == JsonValueKind.Array)
                {
                    foreach (var r in rootsEl.EnumerateArray())
                    {
                        if (r.ValueKind == JsonValueKind.String && !string.IsNullOrWhiteSpace(r.GetString()))
                        {
                            manifest.Roots.Add(r.GetString()!);
                        }
                    }
                }

                if (root.TryGetProperty("items", out var itemsEl) && itemsEl.ValueKind == JsonValueKind.Array)
                {
                    foreach (var it in itemsEl.EnumerateArray())
                    {
                        manifest.Items.Add(new FileBatchItem
                        {
                            RelPath = it.TryGetProperty("rel", out var relEl) ? relEl.GetString() ?? string.Empty : string.Empty,
                            Size = it.TryGetProperty("size", out var szEl) && szEl.TryGetInt64(out long sz) ? sz : 0,
                            IsDirectory = it.TryGetProperty("dir", out var dEl) && dEl.ValueKind == JsonValueKind.True
                        });
                    }
                }
                else if (root.TryGetProperty("entries", out var entriesEl) && entriesEl.ValueKind == JsonValueKind.Array)
                {
                    // Legacy mobile manifest schema fallback
                    var seenRoots = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
                    foreach (var it in entriesEl.EnumerateArray())
                    {
                        string rel = it.TryGetProperty("relativePath", out var relEl)
                            ? relEl.GetString() ?? string.Empty
                            : (it.TryGetProperty("rel", out var r2) ? r2.GetString() ?? string.Empty : string.Empty);
                        long sz = it.TryGetProperty("size", out var szEl) && szEl.TryGetInt64(out long v) ? v : 0;
                        bool isDir = (it.TryGetProperty("isDirectory", out var dEl) && dEl.ValueKind == JsonValueKind.True) ||
                                     (it.TryGetProperty("dir", out var d2) && d2.ValueKind == JsonValueKind.True);
                        if (string.IsNullOrWhiteSpace(rel)) continue;
                        manifest.Items.Add(new FileBatchItem { RelPath = rel, Size = sz, IsDirectory = isDir });
                        string top = rel.Replace('\\', '/').Split('/', StringSplitOptions.RemoveEmptyEntries).FirstOrDefault() ?? rel;
                        if (seenRoots.Add(top)) manifest.Roots.Add(top);
                    }
                }
            }

            if (manifest.Items.Count == 0 || manifest.Roots.Count == 0)
            {
                throw new InvalidDataException("Manifest has no items");
            }

            long declaredFileBytes = 0;
            foreach (var item in manifest.Items)
            {
                if (item.Size < 0) throw new InvalidDataException("Negative file size");
                string safeFull = ResolveSafePath(item.RelPath);
                if (item.IsDirectory)
                {
                    Directory.CreateDirectory(safeFull);
                }
                else
                {
                    declaredFileBytes += item.Size;
                    string? parent = Path.GetDirectoryName(safeFull);
                    if (!string.IsNullOrEmpty(parent)) Directory.CreateDirectory(parent);
                    if (item.Size == 0)
                    {
                        using var _ = File.Create(safeFull);
                    }
                    else
                    {
                        _nonEmptyFiles.Add((safeFull, item.Size));
                    }
                }
            }

            long expectedPayload = _expectedTotalBytes - 4L - _manifestBuf!.Length;
            if (declaredFileBytes != expectedPayload)
            {
                throw new InvalidDataException("Declared file size mismatch");
            }

            _manifest = manifest;
            _manifestBuf = null;
            _manifestParsed = true;
        }

        public IReadOnlyList<string> FinalizeAndGetRoots()
        {
            if (!_manifestParsed || _manifest == null)
            {
                throw new InvalidDataException("File batch incomplete");
            }

            if (_currentOut != null || _fileIndex != _nonEmptyFiles.Count)
            {
                throw new InvalidDataException("Not all files finished writing");
            }

            var roots = new List<string>(_manifest.Roots.Count);
            foreach (string r in _manifest.Roots)
            {
                string safeRoot = ResolveSafePath(r);
                if (File.Exists(safeRoot) || Directory.Exists(safeRoot))
                {
                    roots.Add(safeRoot);
                }
            }

            return roots;
        }

        private string ResolveSafePath(string relPath)
        {
            if (string.IsNullOrWhiteSpace(relPath))
                throw new InvalidDataException("Empty relative path");
            if (relPath.Contains(':') || relPath.Contains('\0'))
                throw new InvalidDataException("Forbidden character in path");

            string normalized = relPath.Replace('/', Path.DirectorySeparatorChar)
                .TrimStart(Path.DirectorySeparatorChar);
            foreach (string seg in normalized.Split(Path.DirectorySeparatorChar, StringSplitOptions.RemoveEmptyEntries))
            {
                if (seg == "." || seg == "..")
                    throw new InvalidDataException("Path traversal detected");
            }

            string combined = Path.GetFullPath(Path.Combine(BatchRootDir, normalized));
            if (!combined.StartsWith(_batchRootPrefix, StringComparison.OrdinalIgnoreCase))
                throw new InvalidDataException("Path escaped staging directory");

            return combined;
        }

        public void Dispose()
        {
            try
            {
                _currentOut?.Dispose();
            }
            catch
            {
            }

            _currentOut = null;
        }
    }
}