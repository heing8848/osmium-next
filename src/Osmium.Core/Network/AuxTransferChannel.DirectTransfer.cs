using System.Buffers.Binary;
using System.Collections.Concurrent;
using System.Text.Json;
using System.Text.Json.Serialization;
using Microsoft.Win32.SafeHandles;

namespace Osmium.Core.Network;

public enum DirectTransferStatus
{
    Queued,
    Transferring,
    Paused,
    Completed,
    Cancelled,
    Failed,
    Rejected
}

public sealed record DirectTransferSnapshot(
    string GroupId,
    bool IsOutgoing,
    string DisplayName,
    bool IsFolder,
    int TotalFiles,
    int CompletedFiles,
    long TransferredBytes,
    long TotalBytes,
    double SpeedBytesPerSec,
    int ActiveThreads,
    DirectTransferStatus Status,
    string? SavedPath = null,
    string? ErrorMessage = null,
    string? SourcePath = null,
    string? TargetPath = null);

public sealed partial class AuxTransferChannel
{
    private const long StandaloneMultiThreadMinFileBytes = 2L * 1024 * 1024; // >= 2 MB per segment in standalone mode
    private const long RemoteYieldMultiThreadMinFileBytes = 4L * 1024 * 1024; // >= 4 MB per segment in yield mode
    private const int StandaloneDefaultTransferThreads = 6;
    private const int RemoteYieldTransferThreads = 3;
    private const int DefaultTransferThreads = 6;
    private const int MaxTransferThreads = 12;

    private readonly ConcurrentDictionary<string, OutgoingDirectGroup> _directOutgoingGroups = new(StringComparer.Ordinal);
    private readonly ConcurrentDictionary<string, IncomingDirectGroup> _directIncomingGroups = new(StringComparer.Ordinal);

    public string DirectDownloadDirectory { get; set; } = GetDefaultDirectDownloadDirectory();

    public event Action<DirectTransferSnapshot>? DirectTransferUpdated;

    public static string GetDefaultDirectDownloadDirectory()
    {
        try
        {
            string profile = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
            if (!string.IsNullOrWhiteSpace(profile))
            {
                return Path.Combine(profile, "Downloads", "Osmium");
            }
        }
        catch
        {
        }

        return Path.Combine(Path.GetTempPath(), "OsmiumDownloads");
    }

    public IReadOnlyList<DirectTransferSnapshot> GetDirectTransfersSnapshot()
    {
        var list = new List<DirectTransferSnapshot>();
        foreach (var g in _directOutgoingGroups.Values) list.Add(g.ToSnapshot());
        foreach (var g in _directIncomingGroups.Values) list.Add(g.ToSnapshot());
        // Include any active clipboard/legacy FileBatch transfers so opening
        // FileTransferWindow mid-transfer always displays progress and Cancel button.
        foreach (var tr in _outgoing.Values)
        {
            if (tr.TransferType == AuxTransferType.FileBatch && !tr.IsDone)
            {
                list.Add(new DirectTransferSnapshot(
                    GroupId: "clipboard-out-active",
                    IsOutgoing: true,
                    DisplayName: string.IsNullOrWhiteSpace(tr.SummaryName) ? $"剪贴板文件 ({tr.ItemCount} 项)" : tr.SummaryName,
                    IsFolder: false,
                    TotalFiles: Math.Max(1, tr.ItemCount),
                    CompletedFiles: 0,
                    TransferredBytes: tr.AckedBytes,
                    TotalBytes: tr.TotalBytes,
                    SpeedBytesPerSec: 0,
                    ActiveThreads: 1,
                    Status: DirectTransferStatus.Transferring));
            }
        }
        foreach (var inc in _incoming.Values)
        {
            if (inc.TransferType == AuxTransferType.FileBatch && !inc.IsDone)
            {
                list.Add(new DirectTransferSnapshot(
                    GroupId: "clipboard-in-active",
                    IsOutgoing: false,
                    DisplayName: string.IsNullOrWhiteSpace(inc.SummaryName) ? $"剪贴板文件 ({inc.ItemCount} 项)" : inc.SummaryName,
                    IsFolder: false,
                    TotalFiles: Math.Max(1, inc.ItemCount),
                    CompletedFiles: 0,
                    TransferredBytes: inc.ReceivedBytes,
                    TotalBytes: inc.TotalBytes,
                    SpeedBytesPerSec: 0,
                    ActiveThreads: 1,
                    Status: DirectTransferStatus.Transferring));
            }
        }
        return list;
    }

    public Task<string?> StartDirectTransferAsync(
        IReadOnlyList<string> sourcePaths,
        long maxTotalBytes = 0,
        int threadCount = 0,
        string? targetDirectory = null)
    {
        if (_disposed || sourcePaths == null || sourcePaths.Count == 0)
            return Task.FromResult<string?>(null);

        int requestedThreads = threadCount > 0 ? threadCount : RecommendedThreadCount;
        int workers = Math.Clamp(requestedThreads, 1, MaxTransferThreads);
        long customSplitMin = Volatile.Read(ref _multiThreadMinBytesOverride);
        long splitMinBytes = customSplitMin > 0
            ? customSplitMin
            : (BandwidthProfile == FileTransferBandwidthProfile.StandaloneFullSpeed
                ? StandaloneMultiThreadMinFileBytes
                : RemoteYieldMultiThreadMinFileBytes);
        string? normalizedTargetDir = string.IsNullOrWhiteSpace(targetDirectory) ? null : targetDirectory.Trim();

        return Task.Run(() =>
        {
            if (_disposed) return (string?)null;
            string groupId = Guid.NewGuid().ToString("N")[..12];
            var jobs = new ConcurrentQueue<DirectSegmentJob>();
            var usedRootNames = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            long totalBytes = 0;
            int totalFiles = 0;
            int topLevelCount = 0;
            bool hasFolder = false;
            string firstName = string.Empty;
            string firstSourcePath = string.Empty;

            var enumOpts = new EnumerationOptions
            {
                IgnoreInaccessible = true,
                RecurseSubdirectories = false,
                AttributesToSkip = FileAttributes.ReparsePoint
            };

            void EnqueueFileJobs(string fullPath, string relPath, long fileSize)
            {
                totalFiles++;
                totalBytes += fileSize;
                if (fileSize >= splitMinBytes * 2 && workers > 1)
                {
                    int segCount = (int)Math.Clamp(fileSize / splitMinBytes, 1, workers);
                    long baseSeg = fileSize / segCount;
                    long offset = 0;
                    for (int si = 0; si < segCount; si++)
                    {
                        long len = (si == segCount - 1) ? (fileSize - offset) : baseSeg;
                        jobs.Enqueue(new DirectSegmentJob(fullPath, relPath, false, fileSize, offset, len, si, segCount));
                        offset += len;
                    }
                }
                else
                {
                    jobs.Enqueue(new DirectSegmentJob(fullPath, relPath, false, fileSize, 0, fileSize, 0, 1));
                }
            }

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

                string leaf = Path.GetFileName(fullPath.TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar));
                if (string.IsNullOrWhiteSpace(leaf)) continue;

                string rootName = MakeUniqueName(leaf, usedRootNames);
                topLevelCount++;
                if (string.IsNullOrEmpty(firstName))
                {
                    firstName = rootName;
                    firstSourcePath = fullPath;
                }

                if (isFile)
                {
                    long len;
                    try
                    {
                        len = new FileInfo(fullPath).Length;
                    }
                    catch
                    {
                        continue;
                    }

                    if (maxTotalBytes > 0 && totalBytes + len > maxTotalBytes)
                    {
                        RaiseDirectTransferUpdate(new DirectTransferSnapshot(
                            groupId, true, firstName, false, totalFiles + 1, 0, 0, totalBytes + len, 0, 0,
                            DirectTransferStatus.Rejected, ErrorMessage: "File size exceeds limit"));
                        return null;
                    }

                    EnqueueFileJobs(fullPath, rootName, len);
                }
                else
                {
                    hasFolder = true;
                    var stack = new Stack<(string DirPath, string RelPrefix)>();
                    stack.Push((fullPath, rootName));

                    while (stack.Count > 0)
                    {
                        var (curDir, relPrefix) = stack.Pop();
                        var subDirs = new List<string>();
                        var files = new List<string>();
                        try
                        {
                            subDirs.AddRange(Directory.EnumerateDirectories(curDir, "*", enumOpts));
                            files.AddRange(Directory.EnumerateFiles(curDir, "*", enumOpts));
                        }
                        catch
                        {
                        }

                        if (subDirs.Count == 0 && files.Count == 0)
                        {
                            // Preserve empty directories explicitly
                            jobs.Enqueue(new DirectSegmentJob(string.Empty, relPrefix, true, 0, 0, 0, 0, 1));
                        }

                        foreach (string sub in subDirs)
                        {
                            string subLeaf = Path.GetFileName(sub);
                            if (string.IsNullOrEmpty(subLeaf)) continue;
                            stack.Push((sub, $"{relPrefix}/{subLeaf}"));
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

                            if (maxTotalBytes > 0 && totalBytes + len > maxTotalBytes)
                            {
                                RaiseDirectTransferUpdate(new DirectTransferSnapshot(
                                    groupId, true, firstName, true, totalFiles + 1, 0, 0, totalBytes + len, 0, 0,
                                    DirectTransferStatus.Rejected, ErrorMessage: "Folder size exceeds limit"));
                                return null;
                            }

                            EnqueueFileJobs(f, $"{relPrefix}/{fLeaf}", len);
                        }
                    }
                }
            }

            if (jobs.IsEmpty)
            {
                return null;
            }

            string displayName = topLevelCount <= 1 ? firstName : $"{firstName} (+{topLevelCount - 1})";
            string sourceSummaryPath = topLevelCount <= 1
                ? firstSourcePath
                : (Path.GetDirectoryName(firstSourcePath) ?? firstSourcePath);
            var group = new OutgoingDirectGroup(
                groupId,
                displayName,
                hasFolder,
                Math.Max(1, totalFiles),
                totalBytes,
                jobs,
                workers,
                sourceSummaryPath,
                normalizedTargetDir);
            _directOutgoingGroups[groupId] = group;
            RaiseDirectTransferUpdate(group.ToSnapshot());

            _ = Task.Run(() => RunOutgoingDirectGroupAsync(group));
            return groupId;
        });
    }

    public void PauseDirectTransfer(string groupId)
    {
        if (string.IsNullOrWhiteSpace(groupId)) return;
        if (_directOutgoingGroups.TryGetValue(groupId, out var g))
        {
            g.Pause();
            foreach (var kv in _outgoing)
            {
                if (string.Equals(kv.Value.DirectGroupId, groupId, StringComparison.Ordinal))
                {
                    kv.Value.IsPaused = true;
                }
            }

            RaiseDirectTransferUpdate(g.ToSnapshot());
        }
        else if (_directIncomingGroups.TryGetValue(groupId, out var inGroup))
        {
            inGroup.SetPaused(true);
            RaiseDirectTransferUpdate(inGroup.ToSnapshot());
            SendRemoteTransferOp(groupId, "pause");
        }
    }

    public void ResumeDirectTransfer(string groupId)
    {
        if (string.IsNullOrWhiteSpace(groupId)) return;
        if (_directOutgoingGroups.TryGetValue(groupId, out var g))
        {
            g.Resume();
            foreach (var kv in _outgoing)
            {
                if (string.Equals(kv.Value.DirectGroupId, groupId, StringComparison.Ordinal))
                {
                    kv.Value.IsPaused = false;
                }
            }

            _pumpWake.Set();
            RaiseDirectTransferUpdate(g.ToSnapshot());
        }
        else if (_directIncomingGroups.TryGetValue(groupId, out var inGroup))
        {
            inGroup.SetPaused(false);
            RaiseDirectTransferUpdate(inGroup.ToSnapshot());
            SendRemoteTransferOp(groupId, "resume");
        }
    }

    public void PauseAllDirectTransfers()
    {
        foreach (string gid in _directOutgoingGroups.Keys.ToList()) PauseDirectTransfer(gid);
        foreach (string gid in _directIncomingGroups.Keys.ToList()) PauseDirectTransfer(gid);
    }

    public void ResumeAllDirectTransfers()
    {
        foreach (string gid in _directOutgoingGroups.Keys.ToList()) ResumeDirectTransfer(gid);
        foreach (string gid in _directIncomingGroups.Keys.ToList()) ResumeDirectTransfer(gid);
    }

    public void ClearFinishedDirectTransfers()
    {
        foreach (var kv in _directOutgoingGroups.ToArray())
        {
            var st = kv.Value.ToSnapshot().Status;
            if (st is DirectTransferStatus.Completed or DirectTransferStatus.Cancelled or DirectTransferStatus.Failed or DirectTransferStatus.Rejected)
            {
                _directOutgoingGroups.TryRemove(kv.Key, out _);
            }
        }

        foreach (var kv in _directIncomingGroups.ToArray())
        {
            var st = kv.Value.ToSnapshot().Status;
            if (st is DirectTransferStatus.Completed or DirectTransferStatus.Cancelled or DirectTransferStatus.Failed or DirectTransferStatus.Rejected)
            {
                _directIncomingGroups.TryRemove(kv.Key, out _);
            }
        }
    }

    public void CancelDirectTransfer(string groupId)
    {
        if (string.IsNullOrWhiteSpace(groupId)) return;

        if (string.Equals(groupId, "clipboard-out-active", StringComparison.Ordinal))
        {
            foreach (var kv in _outgoing)
            {
                if (kv.Value.TransferType == AuxTransferType.FileBatch)
                {
                    CancelOutgoing(kv.Key, AuxTransferRejectReason.Cancelled, notifyPeer: true);
                }
            }
            return;
        }

        if (string.Equals(groupId, "clipboard-in-active", StringComparison.Ordinal))
        {
            foreach (var kv in _incoming)
            {
                if (kv.Value.TransferType == AuxTransferType.FileBatch)
                {
                    CancelIncoming(kv.Key, AuxTransferRejectReason.Cancelled, notifyPeer: true);
                }
            }
            return;
        }

        if (_directOutgoingGroups.TryGetValue(groupId, out var outGroup))
        {
            outGroup.Cancel();
            foreach (var kv in _outgoing)
            {
                if (string.Equals(kv.Value.DirectGroupId, groupId, StringComparison.Ordinal))
                {
                    CancelOutgoing(kv.Key, AuxTransferRejectReason.Cancelled, notifyPeer: true);
                }
            }

            // Notify receiver so it immediately closes & deletes its pre-allocated .osmium.part file.
            SendRemoteTransferOp(groupId, "cancel");
            RaiseDirectTransferUpdate(outGroup.ToSnapshot());
        }

        if (_directIncomingGroups.TryGetValue(groupId, out var inGroup))
        {
            inGroup.CancelAndCleanup();
            foreach (var kv in _incoming)
            {
                if (kv.Value.TransferType == AuxTransferType.FileSegment &&
                    string.Equals(kv.Value.SummaryName, groupId, StringComparison.Ordinal))
                {
                    CancelIncoming(kv.Key, AuxTransferRejectReason.Cancelled, notifyPeer: true);
                }
            }

            RaiseDirectTransferUpdate(inGroup.ToSnapshot());
            SendRemoteTransferOp(groupId, "cancel");
        }
    }

    public void CancelAllDirectTransfers()
    {
        foreach (string gid in _directOutgoingGroups.Keys.ToList())
        {
            CancelDirectTransfer(gid);
        }

        foreach (string gid in _directIncomingGroups.Keys.ToList())
        {
            CancelDirectTransfer(gid);
        }

        // Also stop any active clipboard/legacy FileBatch transfers so "Cancel All"
        // in FileTransferWindow never leaves an unstoppable background transfer running.
        foreach (var kv in _outgoing)
        {
            if (kv.Value.TransferType == AuxTransferType.FileBatch)
            {
                CancelOutgoing(kv.Key, AuxTransferRejectReason.Cancelled, notifyPeer: true);
            }
        }

        foreach (var kv in _incoming)
        {
            if (kv.Value.TransferType == AuxTransferType.FileBatch)
            {
                CancelIncoming(kv.Key, AuxTransferRejectReason.Cancelled, notifyPeer: true);
            }
        }
    }

    private void DisposeDirectTransfers()
    {
        DisposeBulkTcp();
        foreach (var g in _directOutgoingGroups.Values) g.Cancel();
        foreach (var g in _directIncomingGroups.Values) g.CancelAndCleanup();
        _directOutgoingGroups.Clear();
        _directIncomingGroups.Clear();
    }

    private async Task RunOutgoingDirectGroupAsync(OutgoingDirectGroup group)
    {
        int workerCount = Math.Min(group.MaxThreads, Math.Max(1, group.Jobs.Count));
        var workerTasks = new List<Task>(workerCount);

        for (int w = 0; w < workerCount; w++)
        {
            int workerIdx = w;
            workerTasks.Add(Task.Run(async () =>
            {
                while (!_disposed && !group.IsCancelled && !group.HasError)
                {
                    while (group.IsPaused && !group.IsCancelled && !_disposed)
                    {
                        try
                        {
                            await Task.Delay(120, _disposeCts.Token);
                        }
                        catch
                        {
                            return;
                        }
                    }

                    if (_disposed || group.IsCancelled || group.HasError) break;
                    if (!group.Jobs.TryDequeue(out var job)) break;

                    var meta = new DirectSegmentMetadata
                    {
                        GroupId = group.GroupId,
                        GroupDisplayName = group.DisplayName,
                        GroupIsFolder = group.IsFolder,
                        GroupTotalFiles = group.TotalFiles,
                        GroupTotalBytes = group.TotalBytes,
                        RelPath = job.RelPath,
                        IsDirectory = job.IsDirectory,
                        FileSize = job.FileSize,
                        Offset = job.Offset,
                        Length = job.Length,
                        SegIndex = job.SegIndex,
                        SegCount = job.SegCount,
                        TargetDir = group.TargetDirectory,
                        SourceDisplayPath = group.SourcePath
                    };

                    byte[] metaJson = JsonSerializer.SerializeToUtf8Bytes(meta);

                    // FastP2P Direct Bulk TCP fast-path: stream 64KB ChaCha20+HMAC frames over direct
                    // kernel TCP (BBR/CUBIC + TSO/LRO, isolated from video UDP socket) with instant
                    // transparent fallback to upgraded NAT4 KCP conv=2 if direct TCP is unavailable.
                    group.IncrementActiveThreads();
                    bool sentViaBulkTcp = await TrySendDirectSegmentViaBulkTcpAsync(group, job, metaJson, workerIdx);
                    group.DecrementActiveThreads();
                    if (sentViaBulkTcp)
                    {
                        if (!group.IsCancelled && !group.HasError &&
                            !job.IsDirectory && group.MarkSegmentCompleted(job.RelPath, job.SegCount))
                        {
                            RaiseDirectTransferUpdate(group.ToSnapshot());
                        }
                        continue;
                    }

                    Stream segStream;
                    long headerLen = 4L + metaJson.Length;
                    try
                    {
                        segStream = new FileSegmentReadStream(metaJson, job.SourcePath, job.Offset, job.Length);
                    }
                    catch (Exception ex)
                    {
                        group.MarkFailed($"Failed opening {job.RelPath}: {ex.Message}");
                        RaiseDirectTransferUpdate(group.ToSnapshot());
                        break;
                    }

                    var tcs = new TaskCompletionSource<(bool Ok, AuxTransferRejectReason Reason, string? Err)>(
                        TaskCreationOptions.RunContinuationsAsynchronously);

                    group.IncrementActiveThreads();
                    uint tid = StartOutgoingStreamTransfer(
                        AuxTransferType.FileSegment,
                        segStream,
                        segStream.Length,
                        1,
                        group.GroupId,
                        directGroupId: group.GroupId,
                        directPayloadHeaderLen: headerLen,
                        onCompleted: (_, ok, reason, err) => tcs.TrySetResult((ok, reason, err)));

                    if (group.IsPaused && _outgoing.TryGetValue(tid, out var tr))
                    {
                        tr.IsPaused = true;
                    }

                    var (segOk, segReason, segErr) = await tcs.Task;
                    group.DecrementActiveThreads();

                    if (segOk)
                    {
                        if (!job.IsDirectory && group.MarkSegmentCompleted(job.RelPath, job.SegCount))
                        {
                            RaiseDirectTransferUpdate(group.ToSnapshot());
                        }
                    }
                    else
                    {
                        if (segReason == AuxTransferRejectReason.Cancelled || group.IsCancelled)
                        {
                            group.Cancel();
                        }
                        else if (segReason is AuxTransferRejectReason.Disabled or AuxTransferRejectReason.DirectionNotAllowed or AuxTransferRejectReason.TooLarge)
                        {
                            group.MarkRejected(segReason.ToString());
                        }
                        else
                        {
                            group.MarkFailed(segErr ?? $"Transfer failed ({segReason})");
                        }

                        // Cancel remaining lanes in this group on fatal error
                        foreach (var kv in _outgoing)
                        {
                            if (string.Equals(kv.Value.DirectGroupId, group.GroupId, StringComparison.Ordinal))
                            {
                                CancelOutgoing(kv.Key, AuxTransferRejectReason.Cancelled, notifyPeer: true);
                            }
                        }

                        RaiseDirectTransferUpdate(group.ToSnapshot());
                        break;
                    }
                }
            }));
        }

        await Task.WhenAll(workerTasks);

        if (!group.IsCancelled && !group.HasError)
        {
            group.MarkCompleted();
            RaiseDirectTransferUpdate(group.ToSnapshot());
        }
    }

    private void OnDirectOutgoingBytesAcked(string groupId, long deltaBytes)
    {
        if (deltaBytes <= 0) return;
        if (_directOutgoingGroups.TryGetValue(groupId, out var group))
        {
            if (group.AddTransferredBytes(deltaBytes))
            {
                RaiseDirectTransferUpdate(group.ToSnapshot());
            }
        }
    }

    private string ResolveIncomingTargetDirectory(string? requestedDir)
    {
        if (!string.IsNullOrWhiteSpace(requestedDir))
        {
            try
            {
                string trimmed = requestedDir.Trim();
                if (!trimmed.Contains('\0') && Path.IsPathRooted(trimmed))
                {
                    string full = Path.GetFullPath(trimmed);
                    string? root = Path.GetPathRoot(full);
                    if (!string.IsNullOrWhiteSpace(root) && Directory.Exists(root))
                    {
                        Directory.CreateDirectory(full);
                        return full;
                    }
                }
            }
            catch
            {
            }
        }

        Directory.CreateDirectory(DirectDownloadDirectory);
        return Path.GetFullPath(DirectDownloadDirectory);
    }

    private IncomingDirectGroup GetOrCreateIncomingDirectGroup(DirectSegmentMetadata meta)
    {
        return _directIncomingGroups.GetOrAdd(meta.GroupId, _ =>
        {
            string destRoot = ResolveIncomingTargetDirectory(meta.TargetDir);
            string savedRoot = meta.GroupIsFolder
                ? Path.Combine(destRoot, meta.GroupDisplayName)
                : destRoot;
            var g = new IncomingDirectGroup(
                meta.GroupId,
                string.IsNullOrWhiteSpace(meta.GroupDisplayName) ? meta.RelPath : meta.GroupDisplayName,
                meta.GroupIsFolder,
                Math.Max(1, meta.GroupTotalFiles),
                Math.Max(0, meta.GroupTotalBytes),
                destRoot,
                savedRoot,
                meta.SourceDisplayPath);
            RaiseDirectTransferUpdate(g.ToSnapshot());
            return g;
        });
    }

    private void RaiseDirectTransferUpdate(DirectTransferSnapshot snapshot)
    {
        try
        {
            DirectTransferUpdated?.Invoke(snapshot);
        }
        catch
        {
        }
    }

    private sealed record DirectSegmentJob(
        string SourcePath,
        string RelPath,
        bool IsDirectory,
        long FileSize,
        long Offset,
        long Length,
        int SegIndex,
        int SegCount);

    private sealed class DirectSegmentMetadata
    {
        [JsonPropertyName("g")] public string GroupId { get; set; } = string.Empty;
        [JsonPropertyName("gname")] public string GroupDisplayName { get; set; } = string.Empty;
        [JsonPropertyName("gdir")] public bool GroupIsFolder { get; set; }
        [JsonPropertyName("gfiles")] public int GroupTotalFiles { get; set; }
        [JsonPropertyName("gtotal")] public long GroupTotalBytes { get; set; }
        [JsonPropertyName("rel")] public string RelPath { get; set; } = string.Empty;
        [JsonPropertyName("dir")] public bool IsDirectory { get; set; }
        [JsonPropertyName("fsize")] public long FileSize { get; set; }
        [JsonPropertyName("off")] public long Offset { get; set; }
        [JsonPropertyName("len")] public long Length { get; set; }
        [JsonPropertyName("si")] public int SegIndex { get; set; }
        [JsonPropertyName("sc")] public int SegCount { get; set; } = 1;
        [JsonPropertyName("tdir")] public string? TargetDir { get; set; }
        [JsonPropertyName("spath")] public string? SourceDisplayPath { get; set; }
    }

    private sealed class OutgoingDirectGroup
    {
        private readonly object _sync = new();
        private readonly Dictionary<string, int> _fileSegDone = new(StringComparer.OrdinalIgnoreCase);
        private long _transferredBytes;
        private int _completedFiles;
        private int _activeThreads;
        private long _lastReportMs;
        private long _speedWindowStartMs;
        private long _speedWindowBytes;
        private double _smoothedSpeed;
        private DirectTransferStatus _status = DirectTransferStatus.Transferring;
        private string? _errorMessage;

        public string GroupId { get; }
        public string DisplayName { get; }
        public bool IsFolder { get; }
        public int TotalFiles { get; }
        public long TotalBytes { get; }
        public int MaxThreads { get; }
        public ConcurrentQueue<DirectSegmentJob> Jobs { get; }
        public string SourcePath { get; }
        public string? TargetDirectory { get; }

        public volatile bool IsPaused;
        public volatile bool IsCancelled;
        public volatile bool HasError;

        public OutgoingDirectGroup(
            string groupId, string displayName, bool isFolder, int totalFiles, long totalBytes,
            ConcurrentQueue<DirectSegmentJob> jobs, int maxThreads,
            string sourcePath, string? targetDirectory)
        {
            GroupId = groupId;
            DisplayName = displayName;
            IsFolder = isFolder;
            TotalFiles = totalFiles;
            TotalBytes = totalBytes;
            Jobs = jobs;
            MaxThreads = maxThreads;
            SourcePath = sourcePath;
            TargetDirectory = targetDirectory;
            long now = Environment.TickCount64;
            _lastReportMs = now;
            _speedWindowStartMs = now;
        }

        public void IncrementActiveThreads() => Interlocked.Increment(ref _activeThreads);
        public void DecrementActiveThreads() => Interlocked.Decrement(ref _activeThreads);

        public void Pause()
        {
            lock (_sync)
            {
                if (_status is DirectTransferStatus.Completed or DirectTransferStatus.Cancelled or DirectTransferStatus.Failed) return;
                IsPaused = true;
                _status = DirectTransferStatus.Paused;
                _smoothedSpeed = 0;
            }
        }

        public void Resume()
        {
            lock (_sync)
            {
                if (_status != DirectTransferStatus.Paused) return;
                IsPaused = false;
                _status = DirectTransferStatus.Transferring;
                _speedWindowStartMs = Environment.TickCount64;
                _speedWindowBytes = 0;
            }
        }

        public void Cancel()
        {
            lock (_sync)
            {
                if (_status == DirectTransferStatus.Completed) return;
                IsCancelled = true;
                IsPaused = false;
                _status = DirectTransferStatus.Cancelled;
                _smoothedSpeed = 0;
            }
        }

        public void MarkFailed(string msg)
        {
            lock (_sync)
            {
                HasError = true;
                _status = DirectTransferStatus.Failed;
                _errorMessage = msg;
                _smoothedSpeed = 0;
            }
        }

        public void MarkRejected(string msg)
        {
            lock (_sync)
            {
                HasError = true;
                _status = DirectTransferStatus.Rejected;
                _errorMessage = msg;
                _smoothedSpeed = 0;
            }
        }

        public void MarkCompleted()
        {
            lock (_sync)
            {
                _status = DirectTransferStatus.Completed;
                _transferredBytes = TotalBytes;
                _completedFiles = TotalFiles;
                _smoothedSpeed = 0;
            }
        }

        public bool MarkSegmentCompleted(string relPath, int segCount)
        {
            lock (_sync)
            {
                _fileSegDone.TryGetValue(relPath, out int done);
                done++;
                _fileSegDone[relPath] = done;
                if (done >= Math.Max(1, segCount))
                {
                    _completedFiles = Math.Min(TotalFiles, _completedFiles + 1);
                    return true;
                }

                return false;
            }
        }

        public bool AddTransferredBytes(long delta)
        {
            lock (_sync)
            {
                _transferredBytes = Math.Min(TotalBytes, _transferredBytes + delta);
                _speedWindowBytes += delta;
                long now = Environment.TickCount64;
                long dt = now - _speedWindowStartMs;
                if (dt >= 400)
                {
                    double inst = _speedWindowBytes * 1000.0 / dt;
                    _smoothedSpeed = _smoothedSpeed <= 0 ? inst : (_smoothedSpeed * 0.65 + inst * 0.35);
                    _speedWindowStartMs = now;
                    _speedWindowBytes = 0;
                }

                if (now - _lastReportMs >= 200)
                {
                    _lastReportMs = now;
                    return true;
                }

                return false;
            }
        }

        public DirectTransferSnapshot ToSnapshot()
        {
            lock (_sync)
            {
                return new DirectTransferSnapshot(
                    GroupId, true, DisplayName, IsFolder, TotalFiles, _completedFiles,
                    _transferredBytes, TotalBytes, _smoothedSpeed,
                    Math.Max(0, Volatile.Read(ref _activeThreads)), _status, null, _errorMessage,
                    SourcePath, TargetDirectory ?? string.Empty);
            }
        }
    }

    private sealed class IncomingDirectFileState : IDisposable
    {
        public object Sync { get; } = new();
        public string PartPath { get; }
        public string FinalPath { get; }
        public long FileSize { get; }
        public int SegCount { get; }
        public SafeFileHandle? Handle { get; private set; }
        public int CompletedSegments { get; private set; }
        public bool Finalized { get; private set; }

        public IncomingDirectFileState(string finalPath, long fileSize, int segCount)
        {
            FinalPath = finalPath;
            PartPath = finalPath + ".osmium.part";
            FileSize = fileSize;
            SegCount = Math.Max(1, segCount);
            string? dir = Path.GetDirectoryName(FinalPath);
            if (!string.IsNullOrEmpty(dir)) Directory.CreateDirectory(dir);
            Handle = File.OpenHandle(PartPath, FileMode.Create, FileAccess.ReadWrite,
                FileShare.ReadWrite, FileOptions.RandomAccess);
            if (fileSize > 0)
            {
                RandomAccess.SetLength(Handle, fileSize);
            }
        }

        public void WriteAt(long offset, ReadOnlySpan<byte> data)
        {
            SafeFileHandle? h = Handle;
            if (h == null || h.IsClosed) throw new IOException("Target file handle closed");
            RandomAccess.Write(h, data, offset);
        }

        public bool MarkSegmentComplete()
        {
            lock (Sync)
            {
                if (Finalized) return false;
                CompletedSegments++;
                if (CompletedSegments >= SegCount)
                {
                    Finalized = true;
                    try
                    {
                        Handle?.Dispose();
                    }
                    catch
                    {
                    }

                    Handle = null;
                    string dest = FinalPath;
                    if (File.Exists(dest))
                    {
                        string dir = Path.GetDirectoryName(dest) ?? string.Empty;
                        string stem = Path.GetFileNameWithoutExtension(dest);
                        string ext = Path.GetExtension(dest);
                        for (int i = 2; i < 10000; i++)
                        {
                            string cand = Path.Combine(dir, $"{stem} ({i}){ext}");
                            if (!File.Exists(cand))
                            {
                                dest = cand;
                                break;
                            }
                        }
                    }

                    File.Move(PartPath, dest, overwrite: true);
                    return true;
                }

                return false;
            }
        }

        public void DisposeAndDeletePart()
        {
            lock (Sync)
            {
                try
                {
                    Handle?.Dispose();
                }
                catch
                {
                }

                Handle = null;
                if (!Finalized)
                {
                    try
                    {
                        if (File.Exists(PartPath)) File.Delete(PartPath);
                    }
                    catch
                    {
                    }
                }
            }
        }

        public void Dispose()
        {
            try
            {
                Handle?.Dispose();
            }
            catch
            {
            }

            Handle = null;
        }
    }

    private sealed class IncomingDirectGroup
    {
        private readonly object _sync = new();
        private readonly string _rootDirPrefix;
        private readonly Dictionary<string, IncomingDirectFileState> _files = new(StringComparer.OrdinalIgnoreCase);
        private long _transferredBytes;
        private int _completedFiles;
        private int _activeThreads;
        private long _lastReportMs;
        private long _speedWindowStartMs;
        private long _speedWindowBytes;
        private double _smoothedSpeed;
        private DirectTransferStatus _status = DirectTransferStatus.Transferring;
        private string? _errorMessage;

        public string GroupId { get; }
        public string DisplayName { get; }
        public bool IsFolder { get; }
        public int TotalFiles { get; }
        public long TotalBytes { get; }
        public string RootDir { get; }
        public string SavedPath { get; private set; }
        public string SourcePath { get; }

        public IncomingDirectGroup(
            string groupId, string displayName, bool isFolder, int totalFiles, long totalBytes,
            string rootDir, string savedPath, string? sourcePath = null)
        {
            GroupId = groupId;
            DisplayName = displayName;
            IsFolder = isFolder;
            TotalFiles = totalFiles;
            TotalBytes = totalBytes;
            RootDir = Path.GetFullPath(rootDir);
            _rootDirPrefix = RootDir.TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar) +
                             Path.DirectorySeparatorChar;
            SavedPath = savedPath;
            SourcePath = sourcePath ?? string.Empty;
            long now = Environment.TickCount64;
            _lastReportMs = now;
            _speedWindowStartMs = now;
        }

        public void SetPaused(bool paused)
        {
            lock (_sync)
            {
                if (_status is DirectTransferStatus.Completed or DirectTransferStatus.Cancelled or DirectTransferStatus.Failed)
                    return;
                _status = paused ? DirectTransferStatus.Paused : DirectTransferStatus.Transferring;
                if (paused) _smoothedSpeed = 0;
            }
        }

        public string ResolveSafePath(string relPath)
        {
            if (string.IsNullOrWhiteSpace(relPath) || relPath.Contains(':') || relPath.Contains('\0'))
                throw new InvalidDataException("Invalid relative path");
            string normalized = relPath.Replace('/', Path.DirectorySeparatorChar)
                .Replace('\\', Path.DirectorySeparatorChar)
                .TrimStart(Path.DirectorySeparatorChar);
            foreach (string seg in normalized.Split(Path.DirectorySeparatorChar, StringSplitOptions.RemoveEmptyEntries))
            {
                if (seg == "." || seg == "..") throw new InvalidDataException("Path traversal detected");
            }

            string combined = Path.GetFullPath(Path.Combine(RootDir, normalized));
            if (!combined.StartsWith(_rootDirPrefix, StringComparison.OrdinalIgnoreCase))
                throw new InvalidDataException("Path escaped download directory");
            return combined;
        }

        public IncomingDirectFileState GetOrCreateFileState(string relPath, long fileSize, int segCount)
        {
            lock (_sync)
            {
                if (_files.TryGetValue(relPath, out var existing)) return existing;
                string safeFull = ResolveSafePath(relPath);
                if (!IsFolder && TotalFiles == 1)
                {
                    SavedPath = safeFull;
                }

                var st = new IncomingDirectFileState(safeFull, fileSize, segCount);
                _files[relPath] = st;
                return st;
            }
        }

        public void IncrementActiveThreads() => Interlocked.Increment(ref _activeThreads);
        public void DecrementActiveThreads() => Interlocked.Decrement(ref _activeThreads);

        public bool AddReceivedBytes(long delta)
        {
            lock (_sync)
            {
                _transferredBytes = Math.Min(TotalBytes, _transferredBytes + delta);
                _speedWindowBytes += delta;
                long now = Environment.TickCount64;
                long dt = now - _speedWindowStartMs;
                if (dt >= 400)
                {
                    double inst = _speedWindowBytes * 1000.0 / dt;
                    _smoothedSpeed = _smoothedSpeed <= 0 ? inst : (_smoothedSpeed * 0.65 + inst * 0.35);
                    _speedWindowStartMs = now;
                    _speedWindowBytes = 0;
                }

                if (now - _lastReportMs >= 200)
                {
                    _lastReportMs = now;
                    return true;
                }

                return false;
            }
        }

        public bool NotifyFileCompleted(string relPath)
        {
            lock (_sync)
            {
                _files.Remove(relPath);
                _completedFiles = Math.Min(TotalFiles, _completedFiles + 1);
                if (_completedFiles >= TotalFiles && _transferredBytes >= TotalBytes)
                {
                    _status = DirectTransferStatus.Completed;
                    _smoothedSpeed = 0;
                }

                return true;
            }
        }

        public bool NotifyEmptyDirOrZeroFile(bool isDir)
        {
            lock (_sync)
            {
                if (!isDir)
                {
                    _completedFiles = Math.Min(TotalFiles, _completedFiles + 1);
                }

                if (_completedFiles >= TotalFiles && _transferredBytes >= TotalBytes)
                {
                    _status = DirectTransferStatus.Completed;
                    _smoothedSpeed = 0;
                }

                return true;
            }
        }

        public void CancelAndCleanup()
        {
            lock (_sync)
            {
                if (_status == DirectTransferStatus.Completed) return;
                _status = DirectTransferStatus.Cancelled;
                _smoothedSpeed = 0;
                foreach (var st in _files.Values) st.DisposeAndDeletePart();
                _files.Clear();
            }
        }

        public DirectTransferSnapshot ToSnapshot()
        {
            lock (_sync)
            {
                return new DirectTransferSnapshot(
                    GroupId, false, DisplayName, IsFolder, TotalFiles, _completedFiles,
                    _transferredBytes, TotalBytes, _smoothedSpeed,
                    Math.Max(0, Volatile.Read(ref _activeThreads)), _status, SavedPath, _errorMessage,
                    SourcePath, RootDir);
            }
        }
    }

    private sealed class FileSegmentReadStream : Stream
    {
        private readonly byte[] _header;
        private readonly string _sourcePath;
        private readonly long _sliceOffset;
        private readonly long _sliceLength;
        private readonly long _totalLength;

        private int _headerPos;
        private FileStream? _fs;
        private long _sliceRemaining;
        private long _position;

        public FileSegmentReadStream(byte[] metaJson, string sourcePath, long sliceOffset, long sliceLength)
        {
            _header = new byte[4 + metaJson.Length];
            BinaryPrimitives.WriteInt32LittleEndian(_header.AsSpan(0, 4), metaJson.Length);
            Buffer.BlockCopy(metaJson, 0, _header, 4, metaJson.Length);
            _sourcePath = sourcePath;
            _sliceOffset = sliceOffset;
            _sliceLength = sliceLength;
            _sliceRemaining = sliceLength;
            _totalLength = _header.Length + sliceLength;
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
                if (_headerPos < _header.Length)
                {
                    int take = Math.Min(count - written, _header.Length - _headerPos);
                    Buffer.BlockCopy(_header, _headerPos, buffer, offset + written, take);
                    _headerPos += take;
                    written += take;
                    _position += take;
                    continue;
                }

                if (_sliceRemaining <= 0) break;

                if (_fs == null)
                {
                    _fs = new FileStream(_sourcePath, FileMode.Open, FileAccess.Read,
                        FileShare.ReadWrite | FileShare.Delete, 262144, FileOptions.SequentialScan);
                    if (_sliceOffset > 0) _fs.Seek(_sliceOffset, SeekOrigin.Begin);
                }

                int toRead = (int)Math.Min(count - written, _sliceRemaining);
                int n = _fs.Read(buffer, offset + written, toRead);
                if (n <= 0)
                {
                    Array.Clear(buffer, offset + written, toRead);
                    n = toRead;
                }

                written += n;
                _position += n;
                _sliceRemaining -= n;

                if (_sliceRemaining <= 0)
                {
                    _fs.Dispose();
                    _fs = null;
                }
            }

            return written;
        }

        protected override void Dispose(bool disposing)
        {
            if (disposing)
            {
                _fs?.Dispose();
                _fs = null;
            }

            base.Dispose(disposing);
        }

        public override void Flush() { }
        public override long Seek(long offset, SeekOrigin origin) => throw new NotSupportedException();
        public override void SetLength(long value) => throw new NotSupportedException();
        public override void Write(byte[] buffer, int offset, int count) => throw new NotSupportedException();
    }

    private sealed class FileSegmentWriteSink : IDisposable
    {
        private readonly int _writeBufferSize;
        private readonly AuxTransferChannel _owner;
        private readonly long _expectedTotalBytes;
        private readonly byte[] _lenBuf = new byte[4];
        private int _lenBufPos;
        private byte[]? _metaBuf;
        private int _metaPos;
        private bool _metaParsed;

        private DirectSegmentMetadata? _meta;
        private IncomingDirectGroup? _group;
        private IncomingDirectFileState? _fileState;
        private long _writtenInSeg;
        private bool _threadCounted;
        private byte[]? _writeBuf;
        private int _writeBufLen;
        private long _writeBufFileOffset;

        public FileSegmentWriteSink(AuxTransferChannel owner, long expectedTotalBytes)
        {
            _owner = owner;
            _expectedTotalBytes = expectedTotalBytes;
            _writeBufferSize = Math.Clamp(owner.EffectiveIoBufferSizeBytes, 65536, 1048576);
        }

        private void FlushWriteBuffer()
        {
            if (_writeBuf != null && _writeBufLen > 0 && _fileState != null)
            {
                _fileState.WriteAt(_writeBufFileOffset, _writeBuf.AsSpan(0, _writeBufLen));
                _writeBufFileOffset += _writeBufLen;
                _writeBufLen = 0;
            }
        }

        public void Write(ReadOnlySpan<byte> data)
        {
            int offset = 0;
            while (offset < data.Length)
            {
                if (!_metaParsed)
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
                            if (mLen <= 0 || mLen > 65536 || 4L + mLen > _expectedTotalBytes)
                                throw new InvalidDataException("Invalid segment metadata length");
                            _metaBuf = new byte[mLen];
                        }

                        continue;
                    }

                    if (_metaBuf != null && _metaPos < _metaBuf.Length)
                    {
                        int take = Math.Min(_metaBuf.Length - _metaPos, data.Length - offset);
                        data.Slice(offset, take).CopyTo(_metaBuf.AsSpan(_metaPos));
                        _metaPos += take;
                        offset += take;
                        if (_metaPos == _metaBuf.Length)
                        {
                            ParseMetadata();
                        }

                        continue;
                    }
                }

                if (_meta == null || _group == null) throw new InvalidDataException("Segment metadata missing");

                int toWrite = (int)Math.Min(data.Length - offset, _meta.Length - _writtenInSeg);
                if (toWrite <= 0) throw new InvalidDataException("Excess data in file segment");

                if (_fileState != null)
                {
                    ReadOnlySpan<byte> slice = data.Slice(offset, toWrite);
                    if (_writeBuf == null)
                    {
                        _writeBuf = System.Buffers.ArrayPool<byte>.Shared.Rent(_writeBufferSize);
                        _writeBufFileOffset = _meta.Offset + _writtenInSeg;
                        _writeBufLen = 0;
                    }

                    if (_writeBufLen + slice.Length > _writeBufferSize)
                    {
                        FlushWriteBuffer();
                    }

                    if (slice.Length >= _writeBufferSize)
                    {
                        _fileState.WriteAt(_writeBufFileOffset, slice);
                        _writeBufFileOffset += slice.Length;
                    }
                    else
                    {
                        slice.CopyTo(_writeBuf.AsSpan(_writeBufLen));
                        _writeBufLen += slice.Length;
                    }
                }

                offset += toWrite;
                _writtenInSeg += toWrite;
                if (_group.AddReceivedBytes(toWrite))
                {
                    _owner.RaiseDirectTransferUpdate(_group.ToSnapshot());
                }
            }
        }

        private void ParseMetadata()
        {
            _meta = JsonSerializer.Deserialize<DirectSegmentMetadata>(_metaBuf!)
                    ?? throw new InvalidDataException("Empty segment metadata");
            _metaBuf = null;
            if (string.IsNullOrWhiteSpace(_meta.GroupId) || string.IsNullOrWhiteSpace(_meta.RelPath))
                throw new InvalidDataException("Segment metadata missing group or path");
            if (_meta.Offset < 0 || _meta.Length < 0 || _meta.FileSize < 0)
                throw new InvalidDataException("Invalid segment range");

            _group = _owner.GetOrCreateIncomingDirectGroup(_meta);
            _group.IncrementActiveThreads();
            _threadCounted = true;

            if (_meta.IsDirectory)
            {
                string dirPath = _group.ResolveSafePath(_meta.RelPath);
                Directory.CreateDirectory(dirPath);
            }
            else if (_meta.FileSize == 0)
            {
                string filePath = _group.ResolveSafePath(_meta.RelPath);
                string? parent = Path.GetDirectoryName(filePath);
                if (!string.IsNullOrEmpty(parent)) Directory.CreateDirectory(parent);
                using var _ = File.Create(filePath);
            }
            else
            {
                _fileState = _group.GetOrCreateFileState(_meta.RelPath, _meta.FileSize, _meta.SegCount);
            }

            _metaParsed = true;
        }

        public bool FinalizeSegment()
        {
            if (!_metaParsed || _meta == null || _group == null) return false;
            FlushWriteBuffer();
            if (_writtenInSeg != _meta.Length) return false;

            ReleaseThreadCount();

            if (_meta.IsDirectory || _meta.FileSize == 0)
            {
                _group.NotifyEmptyDirOrZeroFile(_meta.IsDirectory);
                _owner.RaiseDirectTransferUpdate(_group.ToSnapshot());
                return true;
            }

            if (_fileState != null && _fileState.MarkSegmentComplete())
            {
                _group.NotifyFileCompleted(_meta.RelPath);
                _owner.RaiseDirectTransferUpdate(_group.ToSnapshot());
            }
            else
            {
                _owner.RaiseDirectTransferUpdate(_group.ToSnapshot());
            }

            return true;
        }

        public void NotifyAborted()
        {
            ReleaseThreadCount();
        }

        private void ReleaseThreadCount()
        {
            if (_threadCounted && _group != null)
            {
                _threadCounted = false;
                _group.DecrementActiveThreads();
            }
        }

        public void Dispose()
        {
            if (_writeBuf != null)
            {
                byte[] b = _writeBuf;
                _writeBuf = null;
                _writeBufLen = 0;
                System.Buffers.ArrayPool<byte>.Shared.Return(b);
            }
            ReleaseThreadCount();
        }
    }
}
