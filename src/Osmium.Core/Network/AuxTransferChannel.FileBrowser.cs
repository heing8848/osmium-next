using System.Collections.Concurrent;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace Osmium.Core.Network;

public sealed record RemoteFsEntry(
    [property: JsonPropertyName("name")] string Name,
    [property: JsonPropertyName("path")] string FullPath,
    [property: JsonPropertyName("isDir")] bool IsDirectory,
    [property: JsonPropertyName("isDrive")] bool IsDrive,
    [property: JsonPropertyName("special")] string SpecialKind,
    [property: JsonPropertyName("size")] long SizeBytes,
    [property: JsonPropertyName("mtime")] long ModifiedUtcMs,
    [property: JsonPropertyName("type")] string TypeLabel);

public sealed record RemoteFsListResult(
    [property: JsonPropertyName("ok")] bool Ok,
    [property: JsonPropertyName("host")] string HostName,
    [property: JsonPropertyName("path")] string CurrentPath,
    [property: JsonPropertyName("parent")] string ParentPath,
    [property: JsonPropertyName("entries")] List<RemoteFsEntry> Entries,
    [property: JsonPropertyName("error")] string? Error = null);

public sealed record RemoteFsOpResult(
    [property: JsonPropertyName("ok")] bool Ok,
    [property: JsonPropertyName("path")] string? Path = null,
    [property: JsonPropertyName("groupId")] string? GroupId = null,
    [property: JsonPropertyName("error")] string? Error = null);

public sealed partial class AuxTransferChannel
{
    public const string ThisPcSentinel = "";

    private readonly ConcurrentDictionary<string, TaskCompletionSource<string>> _pendingFileControlRpcs =
        new(StringComparer.Ordinal);

    private int _fileBrowserHostWired;
    private Func<bool>? _fileBrowserAllowFunc;
    private Func<long>? _fileBrowserMaxBytesFunc;

    private static readonly JsonSerializerOptions FileBrowserJsonOpts = new()
    {
        PropertyNamingPolicy = JsonNamingPolicy.CamelCase,
        DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull
    };

    private sealed class FileControlEnvelope
    {
        [JsonPropertyName("op")] public string Op { get; set; } = string.Empty;
        [JsonPropertyName("id")] public string? ReqId { get; set; }
        [JsonPropertyName("path")] public string? Path { get; set; }
        [JsonPropertyName("name")] public string? Name { get; set; }
        [JsonPropertyName("paths")] public List<string>? Paths { get; set; }
        [JsonPropertyName("destDir")] public string? DestDir { get; set; }
        [JsonPropertyName("threads")] public int Threads { get; set; } = 4;
        [JsonPropertyName("groupId")] public string? GroupId { get; set; }
        [JsonPropertyName("action")] public string? Action { get; set; }
        [JsonPropertyName("list")] public RemoteFsListResult? List { get; set; }
        [JsonPropertyName("res")] public RemoteFsOpResult? Result { get; set; }
        [JsonPropertyName("bulk")] public BulkTcpOfferPayload? Bulk { get; set; }
    }

    public void EnableFileBrowserHost(Func<bool> allowFileTransfer, Func<long> getMaxBytes)
    {
        _fileBrowserAllowFunc = allowFileTransfer;
        _fileBrowserMaxBytesFunc = getMaxBytes;
        EnsureFileControlSubscribed();
    }

    private void EnsureFileControlSubscribed()
    {
        if (Interlocked.CompareExchange(ref _fileBrowserHostWired, 1, 0) == 0)
        {
            FileControlMessageReceived += OnFileControlMessageReceived;
        }
    }

    private void SendRemoteTransferOp(string groupId, string action)
    {
        if (_disposed || string.IsNullOrWhiteSpace(groupId)) return;
        EnsureFileControlSubscribed();
        var env = new FileControlEnvelope
        {
            Op = "transfer_op",
            GroupId = groupId,
            Action = action
        };
        SendFileControlJson(JsonSerializer.Serialize(env, FileBrowserJsonOpts));
    }

    private void OnFileControlMessageReceived(string json)
    {
        if (_disposed || string.IsNullOrWhiteSpace(json)) return;
        FileControlEnvelope? env;
        try
        {
            env = JsonSerializer.Deserialize<FileControlEnvelope>(json, FileBrowserJsonOpts);
        }
        catch
        {
            return;
        }

        if (env == null || string.IsNullOrWhiteSpace(env.Op)) return;

        // FastP2P Direct Bulk TCP negotiation (bidirectional)
        if (HandleBulkTcpControlMessage(env)) return;

        // RPC response path
        if (env.Op is "list_res" or "mkdir_res" or "pull_res" or "default_dir_res")
        {
            if (!string.IsNullOrEmpty(env.ReqId) &&
                _pendingFileControlRpcs.TryRemove(env.ReqId, out var tcs))
            {
                tcs.TrySetResult(json);
            }
            return;
        }

        // Control transfer op (bidirectional)
        if (env.Op == "transfer_op" && !string.IsNullOrWhiteSpace(env.GroupId))
        {
            switch (env.Action)
            {
                case "pause":
                    PauseDirectTransfer(env.GroupId);
                    break;
                case "resume":
                    ResumeDirectTransfer(env.GroupId);
                    break;
                case "cancel":
                    CancelDirectTransfer(env.GroupId);
                    break;
            }
            return;
        }

        // Host RPC handlers
        if (_fileBrowserAllowFunc == null) return;

        _ = Task.Run(async () =>
        {
            bool allowed = false;
            try
            {
                allowed = _fileBrowserAllowFunc();
            }
            catch
            {
                allowed = false;
            }

            if (env.Op == "list")
            {
                RemoteFsListResult listRes = allowed
                    ? BrowseLocalPath(env.Path ?? string.Empty)
                    : new RemoteFsListResult(false, Environment.MachineName, env.Path ?? string.Empty,
                        string.Empty, [], "对方已关闭文件传输权限");

                SendFileControlJson(JsonSerializer.Serialize(new FileControlEnvelope
                {
                    Op = "list_res",
                    ReqId = env.ReqId,
                    List = listRes
                }, FileBrowserJsonOpts));
            }
            else if (env.Op == "mkdir")
            {
                RemoteFsOpResult opRes;
                if (!allowed)
                {
                    opRes = new RemoteFsOpResult(false, Error: "对方已关闭文件传输权限");
                }
                else
                {
                    opRes = CreateLocalFolder(env.Path ?? string.Empty, env.Name ?? string.Empty);
                }

                SendFileControlJson(JsonSerializer.Serialize(new FileControlEnvelope
                {
                    Op = "mkdir_res",
                    ReqId = env.ReqId,
                    Result = opRes
                }, FileBrowserJsonOpts));
            }
            else if (env.Op == "default_dir")
            {
                string dir = DirectDownloadDirectory;
                if (string.IsNullOrWhiteSpace(dir))
                {
                    dir = GetPreferredDefaultWritableDirectory();
                }
                else
                {
                    try { Directory.CreateDirectory(dir); }
                    catch { dir = GetPreferredDefaultWritableDirectory(); }
                }
                SendFileControlJson(JsonSerializer.Serialize(new FileControlEnvelope
                {
                    Op = "default_dir_res",
                    ReqId = env.ReqId,
                    Result = new RemoteFsOpResult(true, Path: dir)
                }, FileBrowserJsonOpts));
            }
            else if (env.Op == "pull")
            {
                RemoteFsOpResult opRes;
                if (!allowed)
                {
                    opRes = new RemoteFsOpResult(false, Error: "对方已关闭文件传输权限");
                }
                else if (env.Paths == null || env.Paths.Count == 0)
                {
                    opRes = new RemoteFsOpResult(false, Error: "未选择文件或文件夹");
                }
                else
                {
                    long maxBytes = 0;
                    try
                    {
                        maxBytes = _fileBrowserMaxBytesFunc?.Invoke() ?? 0;
                    }
                    catch
                    {
                        maxBytes = 0;
                    }

                    // Respect controller's requested thread count safely up to MaxTransferThreads (1..12)
                    // so user-configured download concurrency is never silently capped below their choice.
                    int cappedThreads = env.Threads > 0
                        ? Math.Clamp(env.Threads, 1, MaxTransferThreads)
                        : Math.Clamp(RecommendedThreadCount, 1, MaxTransferThreads);
                    string? gid = await StartDirectTransferAsync(
                        env.Paths,
                        maxTotalBytes: maxBytes,
                        threadCount: cappedThreads,
                        targetDirectory: env.DestDir);

                    opRes = string.IsNullOrEmpty(gid)
                        ? new RemoteFsOpResult(false, Error: "启动传输失败或文件不存在")
                        : new RemoteFsOpResult(true, GroupId: gid);
                }

                SendFileControlJson(JsonSerializer.Serialize(new FileControlEnvelope
                {
                    Op = "pull_res",
                    ReqId = env.ReqId,
                    Result = opRes
                }, FileBrowserJsonOpts));
            }
        });
    }

    private async Task<FileControlEnvelope?> SendFileControlRpcAsync(FileControlEnvelope req, TimeSpan timeout, CancellationToken ct)
    {
        if (_disposed) return null;
        EnsureFileControlSubscribed();

        string reqId = Guid.NewGuid().ToString("N")[..12];
        req.ReqId = reqId;
        var tcs = new TaskCompletionSource<string>(TaskCreationOptions.RunContinuationsAsynchronously);
        _pendingFileControlRpcs[reqId] = tcs;

        try
        {
            string payload = JsonSerializer.Serialize(req, FileBrowserJsonOpts);
            if (!SendFileControlJson(payload)) return null;

            using var linked = CancellationTokenSource.CreateLinkedTokenSource(ct, _disposeCts.Token);
            linked.CancelAfter(timeout);
            string rawRes = await tcs.Task.WaitAsync(linked.Token);
            return JsonSerializer.Deserialize<FileControlEnvelope>(rawRes, FileBrowserJsonOpts);
        }
        catch
        {
            return null;
        }
        finally
        {
            _pendingFileControlRpcs.TryRemove(reqId, out _);
        }
    }

    public async Task<RemoteFsListResult> RequestRemoteListAsync(string path, CancellationToken ct = default)
    {
        var resp = await SendFileControlRpcAsync(new FileControlEnvelope
        {
            Op = "list",
            Path = path ?? string.Empty
        }, TimeSpan.FromSeconds(12), ct);

        if (resp?.List != null) return resp.List;
        return new RemoteFsListResult(false, string.Empty, path ?? string.Empty, string.Empty, [], "读取远程目录超时");
    }

    public async Task<RemoteFsOpResult> RequestRemoteMkdirAsync(string parentPath, string folderName, CancellationToken ct = default)
    {
        var resp = await SendFileControlRpcAsync(new FileControlEnvelope
        {
            Op = "mkdir",
            Path = parentPath ?? string.Empty,
            Name = folderName ?? string.Empty
        }, TimeSpan.FromSeconds(10), ct);

        return resp?.Result ?? new RemoteFsOpResult(false, Error: "远程新建文件夹超时");
    }

    public async Task<string?> RequestRemoteDefaultDirAsync(CancellationToken ct = default)
    {
        var resp = await SendFileControlRpcAsync(new FileControlEnvelope
        {
            Op = "default_dir"
        }, TimeSpan.FromSeconds(8), ct);

        return resp?.Result?.Ok == true ? resp.Result.Path : null;
    }

    public async Task<RemoteFsOpResult> RequestRemotePullAsync(
        IReadOnlyList<string> remoteSourcePaths,
        string localDestDir,
        int threads = 4,
        CancellationToken ct = default)
    {
        var resp = await SendFileControlRpcAsync(new FileControlEnvelope
        {
            Op = "pull",
            Paths = remoteSourcePaths.ToList(),
            DestDir = localDestDir,
            Threads = Math.Clamp(threads, 1, MaxTransferThreads)
        }, TimeSpan.FromSeconds(15), ct);

        return resp?.Result ?? new RemoteFsOpResult(false, Error: "请求远程发送超时");
    }

    public static string GetPreferredDefaultWritableDirectory()
    {
        try
        {
            string profile = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
            if (!string.IsNullOrWhiteSpace(profile))
            {
                string dl = Path.Combine(profile, "Downloads");
                if (Directory.Exists(dl)) return dl;
                string desktop = Environment.GetFolderPath(Environment.SpecialFolder.DesktopDirectory);
                if (!string.IsNullOrWhiteSpace(desktop) && Directory.Exists(desktop)) return desktop;
            }
        }
        catch
        {
        }

        string fallback = GetDefaultDirectDownloadDirectory();
        try { Directory.CreateDirectory(fallback); } catch { }
        return fallback;
    }

    public static RemoteFsOpResult CreateLocalFolder(string parentPath, string folderName)
    {
        if (string.IsNullOrWhiteSpace(parentPath))
            return new RemoteFsOpResult(false, Error: "无法在“此电脑”根目录新建文件夹，请先进入磁盘或文件夹");

        string cleanName = (folderName ?? string.Empty).Trim();
        if (string.IsNullOrEmpty(cleanName) || cleanName is "." or ".." ||
            cleanName.IndexOfAny(Path.GetInvalidFileNameChars()) >= 0)
        {
            return new RemoteFsOpResult(false, Error: "文件夹名称包含非法字符");
        }

        try
        {
            string fullParent = Path.GetFullPath(parentPath);
            if (!Directory.Exists(fullParent))
                return new RemoteFsOpResult(false, Error: "目标目录不存在");

            string target = Path.Combine(fullParent, cleanName);
            Directory.CreateDirectory(target);
            return new RemoteFsOpResult(true, Path: target);
        }
        catch (Exception ex)
        {
            return new RemoteFsOpResult(false, Error: ex.Message);
        }
    }

    public static RemoteFsListResult BrowseLocalPath(string rawPath)
    {
        string host = Environment.MachineName;
        string trimmed = (rawPath ?? string.Empty).Trim();
        if (string.IsNullOrEmpty(trimmed) || string.Equals(trimmed, "此电脑", StringComparison.Ordinal))
        {
            var entries = new List<RemoteFsEntry>();

            try
            {
                foreach (var drive in DriveInfo.GetDrives())
                {
                    try
                    {
                        if (!drive.IsReady) continue;
                        string letter = drive.Name.TrimEnd('\\');
                        string vol = string.Empty;
                        try { vol = drive.VolumeLabel ?? string.Empty; } catch { }
                        string label = string.IsNullOrWhiteSpace(vol)
                            ? $"({letter})"
                            : $"{vol} ({letter})";
                        entries.Add(new RemoteFsEntry(
                            Name: label,
                            FullPath: drive.RootDirectory.FullName,
                            IsDirectory: true,
                            IsDrive: true,
                            SpecialKind: "drive",
                            SizeBytes: -1,
                            ModifiedUtcMs: 0,
                            TypeLabel: "磁盘"));
                    }
                    catch
                    {
                    }
                }
            }
            catch
            {
            }

            string userProfile = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
            (string Display, string Kind, string PathVal)[] specials =
            [
                ("我的文档", "documents", Environment.GetFolderPath(Environment.SpecialFolder.MyDocuments)),
                ("桌面", "desktop", Environment.GetFolderPath(Environment.SpecialFolder.DesktopDirectory)),
                ("图片", "pictures", Environment.GetFolderPath(Environment.SpecialFolder.MyPictures)),
                ("视频", "videos", Environment.GetFolderPath(Environment.SpecialFolder.MyVideos)),
                ("音乐", "music", Environment.GetFolderPath(Environment.SpecialFolder.MyMusic)),
                ("下载", "downloads", string.IsNullOrWhiteSpace(userProfile) ? string.Empty : Path.Combine(userProfile, "Downloads"))
            ];

            foreach (var (display, kind, spath) in specials)
            {
                if (string.IsNullOrWhiteSpace(spath)) continue;
                try
                {
                    if (!Directory.Exists(spath)) continue;
                    var di = new DirectoryInfo(spath);
                    long mtime = new DateTimeOffset(di.LastWriteTimeUtc).ToUnixTimeMilliseconds();
                    entries.Add(new RemoteFsEntry(
                        Name: display,
                        FullPath: di.FullName,
                        IsDirectory: true,
                        IsDrive: false,
                        SpecialKind: kind,
                        SizeBytes: -1,
                        ModifiedUtcMs: mtime,
                        TypeLabel: "文件夹"));
                }
                catch
                {
                }
            }

            return new RemoteFsListResult(true, host, string.Empty, string.Empty, entries);
        }

        try
        {
            string fullPath = Path.GetFullPath(trimmed);
            if (!Directory.Exists(fullPath))
            {
                return new RemoteFsListResult(false, host, fullPath, string.Empty, [], "路径不存在");
            }

            var di = new DirectoryInfo(fullPath);
            string parentPath = di.Parent?.FullName ?? string.Empty;

            var enumOpts = new EnumerationOptions
            {
                IgnoreInaccessible = true,
                RecurseSubdirectories = false,
                AttributesToSkip = FileAttributes.System
            };

            var dirs = new List<RemoteFsEntry>();
            foreach (var sub in di.EnumerateDirectories("*", enumOpts))
            {
                try
                {
                    dirs.Add(new RemoteFsEntry(
                        Name: sub.Name,
                        FullPath: sub.FullName,
                        IsDirectory: true,
                        IsDrive: false,
                        SpecialKind: string.Empty,
                        SizeBytes: -1,
                        ModifiedUtcMs: new DateTimeOffset(sub.LastWriteTimeUtc).ToUnixTimeMilliseconds(),
                        TypeLabel: "文件夹"));
                }
                catch
                {
                }
            }

            dirs.Sort((a, b) => StringComparer.CurrentCultureIgnoreCase.Compare(a.Name, b.Name));

            var files = new List<RemoteFsEntry>();
            foreach (var fi in di.EnumerateFiles("*", enumOpts))
            {
                try
                {
                    string ext = fi.Extension.TrimStart('.').ToUpperInvariant();
                    string typeLabel = string.IsNullOrEmpty(ext) ? "文件" : $"{ext} 文件";
                    files.Add(new RemoteFsEntry(
                        Name: fi.Name,
                        FullPath: fi.FullName,
                        IsDirectory: false,
                        IsDrive: false,
                        SpecialKind: string.Empty,
                        SizeBytes: fi.Length,
                        ModifiedUtcMs: new DateTimeOffset(fi.LastWriteTimeUtc).ToUnixTimeMilliseconds(),
                        TypeLabel: typeLabel));
                }
                catch
                {
                }
            }

            files.Sort((a, b) => StringComparer.CurrentCultureIgnoreCase.Compare(a.Name, b.Name));

            var combined = new List<RemoteFsEntry>(dirs.Count + files.Count);
            combined.AddRange(dirs);
            combined.AddRange(files);
            return new RemoteFsListResult(true, host, fullPath, parentPath, combined);
        }
        catch (Exception ex)
        {
            return new RemoteFsListResult(false, host, trimmed, string.Empty, [], ex.Message);
        }
    }
}
