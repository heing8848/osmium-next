using System.Collections.Concurrent;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;
using System.Xml.Linq;
using Osmium.Core.Models;
using Osmium.Core.Network;

namespace Osmium.Core.Services;

public sealed class MirroredNotificationDto
{
    public string Id { get; init; } = string.Empty;
    public string EventId { get; init; } = string.Empty;
    public string OriginDeviceId { get; init; } = string.Empty;
    public string Direction { get; init; } = "incoming"; // "incoming" | "outgoing"
    public string SourceDeviceId { get; init; } = string.Empty;
    public string SourceDeviceName { get; init; } = string.Empty;
    public string TargetSummary { get; init; } = string.Empty;
    public string AppName { get; init; } = string.Empty;
    public string AppIconDataUri { get; init; } = string.Empty;
    public string Title { get; init; } = string.Empty;
    public string Body { get; init; } = string.Empty;
    public string Kind { get; init; } = "notification"; // "notification" | "test" | "message" | "agent_approval" | "agent_question"
    public string ExtraJson { get; init; } = string.Empty;
    public string OtpCode { get; init; } = string.Empty;
    public string TransportLabel { get; init; } = "Direct";
    public long TimestampMs { get; init; }
    public bool IsRead { get; set; }
}

public sealed record NotificationBroadcastResult(
    int DeliveredCount,
    int DirectDeliveredCount,
    int SignalingDeliveredCount,
    int AttemptedCount,
    string SummaryMessage);

/// <summary>
/// NectarLink-inspired local-first cross-device notification &amp; message bridge.
/// Primary transport: direct LAN / Tailscale TCP 47991 (`direct_notify` + real `direct_notify_ack`),
/// working even without cloud login or when upstream signaling rejects quick-launch RPCs.
/// Secondary transport: dedicated `notify_push`/`notify_ack` (self-hosted signaling) and
/// Base64Url-safe `quick_launch_validate_req` fallback with independent ACK tracking + bounded offline retry queue.
/// </summary>
public sealed partial class NotificationMirrorService : IDisposable
{
    public const string NotifySentinelPrefix = "__OSMIUM_NOTIFY__:";

    private const int MaxPendingRetries = 20;
    private const long RetryItemTtlMs = 10 * 60 * 1000L; // 10 minutes
    private const int MaxLegacyValidatePathLength = 240;

    private sealed class DualAckTracker
    {
        private readonly object _lock = new();
        private readonly TaskCompletionSource<(bool Delivered, string Reason)> _tcs =
            new(TaskCreationOptions.RunContinuationsAsynchronously);
        private int _remaining;
        private string _lastFailureReason = string.Empty;

        public DualAckTracker(int transportCount)
        {
            _remaining = Math.Max(1, transportCount);
        }

        public Task<(bool Delivered, string Reason)> Task => _tcs.Task;

        public void Report(bool delivered, string reason)
        {
            if (delivered)
            {
                _tcs.TrySetResult((true, string.IsNullOrWhiteSpace(reason) ? "DELIVERED" : reason));
                return;
            }

            bool allDone;
            string finalReason;
            lock (_lock)
            {
                if (!string.IsNullOrWhiteSpace(reason))
                {
                    _lastFailureReason = reason;
                }
                _remaining--;
                allDone = _remaining <= 0;
                finalReason = _lastFailureReason;
            }

            if (allDone)
            {
                _tcs.TrySetResult((false, string.IsNullOrWhiteSpace(finalReason) ? "FAILED" : finalReason));
            }
        }

        public void Timeout()
        {
            string reason;
            lock (_lock)
            {
                reason = string.IsNullOrWhiteSpace(_lastFailureReason) ? "NO_ACK" : _lastFailureReason;
            }
            _tcs.TrySetResult((false, reason));
        }
    }

    private sealed class PendingRetryNotification
    {
        public required string DedupKey { get; init; }
        public required string AppName { get; init; }
        public required string Title { get; init; }
        public required string Body { get; init; }
        public required string Kind { get; init; }
        public required string ExtraJson { get; init; }
        public required bool ForceEvenIfMirrorDisabled { get; init; }
        public string? TargetDeviceId { get; init; }
        public required long EnqueuedAtMs { get; init; }
        public int Attempts { get; set; }
    }

    private static readonly string[] OtpKeywords =
    [
        "验证码", "校验码", "动态码", "确认码", "安全码", "认证码", "口令",
        "code", "otp", "pin", "passcode", "verification", "verify"
    ];

    private static readonly Regex SpecificOtpRegex = new(
        @"(?:验证码|校验码|动态码|确认码|安全码|认证码|code|otp|pin|passcode)[\s:：是为]*([0-9]{4,8})",
        RegexOptions.IgnoreCase | RegexOptions.Compiled);

    private static readonly Regex GenericOtpRegex = new(
        @"(?<!\d)([0-9]{4,8})(?!\d)",
        RegexOptions.Compiled);

    private readonly SettingsService _settings;
    private readonly AccountService _account;
    private readonly SignalingClient _signaling;
    private readonly LoggingService _log;
    private readonly Func<DirectIncomingNotification, DirectNotifyAckResult> _directNotifyHandler;
    private readonly ConcurrentDictionary<string, long> _recentHashes = new(StringComparer.Ordinal);
    private readonly ConcurrentDictionary<string, long> _recentLocalDisplayEchoes = new(StringComparer.Ordinal);
    private readonly ConcurrentDictionary<string, DualAckTracker> _pendingAcks = new(StringComparer.Ordinal);
    private readonly object _historyLock = new();
    private readonly List<MirroredNotificationDto> _recentReceived = new();
    private readonly object _retryLock = new();
    private readonly List<PendingRetryNotification> _retryQueue = new();
    private readonly string _historyPath;
    private readonly Timer _wpnPollTimer;
    private readonly Timer _retryFlushTimer;
    private long _lastWpnId = -1;
    private long _lastWpnArrivalTime = -1;
    private int _wpnPolling;
    private int _retryFlushing;
    private long _lastWpnWarnTickMs;
    private int _disposed;

    public event Action<MirroredNotificationDto>? RemoteNotificationReceived;
    public event Action? HistoryChanged;

    public NotificationMirrorService(
        SettingsService settings,
        AccountService account,
        SignalingClient signaling,
        LoggingService log)
    {
        _settings = settings;
        _account = account;
        _signaling = signaling;
        _log = log;
        _historyPath = Path.Combine(_settings.DataDirectory, "notification_history.json");
        LoadPersistedHistory();

        _directNotifyHandler = HandleDirectNotification;
        _signaling.DirectNotificationHandler = _directNotifyHandler;
        _signaling.NotifyPushReceived += OnSignalingNotifyPushReceived;
        _signaling.NotifyAckReceived += OnSignalingNotifyAckReceived;
        _signaling.QuickLaunchValidateResponseReceived += OnSignalingValidateResponseReceived;

        _wpnPollTimer = new Timer(_ => PollWindowsNotifications(), null,
            TimeSpan.FromMilliseconds(1200), TimeSpan.FromMilliseconds(900));
        _retryFlushTimer = new Timer(_ => _ = FlushPendingRetryQueueAsync(), null,
            TimeSpan.FromSeconds(18), TimeSpan.FromSeconds(20));
    }

    public int UnreadCount
    {
        get
        {
            lock (_historyLock)
            {
                return _recentReceived.Count(n => n.Direction == "incoming" && !n.IsRead);
            }
        }
    }

    public int PendingRetryCount
    {
        get
        {
            lock (_retryLock)
            {
                return _retryQueue.Count;
            }
        }
    }

    public IReadOnlyList<MirroredNotificationDto> GetRecentNotifications()
    {
        lock (_historyLock)
        {
            return _recentReceived.ToList();
        }
    }

    public void MarkAllRead()
    {
        bool changed = false;
        lock (_historyLock)
        {
            foreach (var n in _recentReceived)
            {
                if (!n.IsRead)
                {
                    n.IsRead = true;
                    changed = true;
                }
            }
        }
        if (changed)
        {
            SavePersistedHistoryAsync();
            HistoryChanged?.Invoke();
        }
    }

    public void DeleteNotification(string id)
    {
        bool removed;
        lock (_historyLock)
        {
            removed = _recentReceived.RemoveAll(n => string.Equals(n.Id, id, StringComparison.Ordinal)) > 0;
        }
        if (removed)
        {
            SavePersistedHistoryAsync();
            HistoryChanged?.Invoke();
        }
    }

    public void ClearHistory()
    {
        lock (_historyLock)
        {
            if (_recentReceived.Count == 0) return;
            _recentReceived.Clear();
        }
        SavePersistedHistoryAsync();
        HistoryChanged?.Invoke();
    }

    /// <summary>
    /// Registers a notification we are about to show locally in Windows (Toast / Tray Balloon)
    /// so wpndatabase.db polling will never echo our own mirrored notification back out.
    /// </summary>
    public void RegisterLocalDisplayEcho(string? title, string? body)
    {
        long now = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
        string normTitle = NormalizeEchoText(title);
        string normBody = NormalizeEchoText(body);
        if (!string.IsNullOrEmpty(normTitle))
        {
            _recentLocalDisplayEchoes[$"t:{normTitle}"] = now;
        }
        if (!string.IsNullOrEmpty(normBody))
        {
            _recentLocalDisplayEchoes[$"b:{normBody}"] = now;
        }
        if (!string.IsNullOrEmpty(normTitle) || !string.IsNullOrEmpty(normBody))
        {
            _recentLocalDisplayEchoes[$"tb:{normTitle}|{normBody}"] = now;
        }

        if (_recentLocalDisplayEchoes.Count > 128)
        {
            foreach (var kv in _recentLocalDisplayEchoes)
            {
                if (now - kv.Value > 30_000) _recentLocalDisplayEchoes.TryRemove(kv.Key, out _);
            }
        }
    }

    private bool IsRecentLocalDisplayEcho(string title, string body)
    {
        long now = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
        string normTitle = NormalizeEchoText(title);
        string normBody = NormalizeEchoText(body);

        bool Hit(string key) =>
            _recentLocalDisplayEchoes.TryGetValue(key, out long ts) && now - ts <= 45_000;

        if (!string.IsNullOrEmpty(normTitle) && Hit($"t:{normTitle}")) return true;
        if (!string.IsNullOrEmpty(normBody) && Hit($"b:{normBody}")) return true;
        if (Hit($"tb:{normTitle}|{normBody}")) return true;
        return false;
    }

    /// <summary>
    /// Returns recent originated notifications (up to 15 from the last 10 minutes) as JSON
    /// so iOS/Android peers waking from background can catch up missed notifications with zero duplicates.
    /// </summary>
    public string BuildRecentSyncPayloadJson(long sinceMs)
    {
        long cutoff = Math.Max(sinceMs, DateTimeOffset.UtcNow.ToUnixTimeMilliseconds() - 10 * 60 * 1000L);
        List<MirroredNotificationDto> snap;
        lock (_historyLock)
        {
            snap = _recentReceived
                .Where(n => n.Direction == "outgoing" && n.TimestampMs > cutoff)
                .Take(15)
                .ToList();
        }

        string localId = DeviceIdentity.NormalizeDeviceId(_settings.Identity.DeviceId);
        return JsonSerializer.Serialize(snap.Select(n => new
        {
            eventId = string.IsNullOrWhiteSpace(n.EventId) ? n.Id : n.EventId,
            originId = string.IsNullOrWhiteSpace(n.OriginDeviceId) ? localId : n.OriginDeviceId,
            hop = 1,
            app = n.AppName,
            icon = n.AppIconDataUri,
            title = n.Title,
            body = n.Body,
            srcName = n.SourceDeviceName,
            kind = n.Kind,
            extra = n.ExtraJson,
            ts = n.TimestampMs
        }));
    }

    private static string NormalizeEchoText(string? s)
    {
        if (string.IsNullOrWhiteSpace(s)) return string.Empty;
        string clean = s.Replace("\r", string.Empty).Replace("\n", " ").Trim();
        return clean.Length <= 80 ? clean : clean[..80];
    }

    private void RecordHistoryItem(MirroredNotificationDto dto)
    {
        int cap = Math.Clamp(_settings.Settings.NotificationHistoryLimit, 20, 500);
        lock (_historyLock)
        {
            _recentReceived.Insert(0, dto);
            if (_recentReceived.Count > cap)
                _recentReceived.RemoveRange(cap, _recentReceived.Count - cap);
        }
        SavePersistedHistoryAsync();
        HistoryChanged?.Invoke();
    }

    private void LoadPersistedHistory()
    {
        try
        {
            if (!File.Exists(_historyPath)) return;
            string json = File.ReadAllText(_historyPath);
            var list = JsonSerializer.Deserialize<List<MirroredNotificationDto>>(json);
            if (list == null) return;
            int cap = Math.Clamp(_settings.Settings.NotificationHistoryLimit, 20, 500);
            lock (_historyLock)
            {
                _recentReceived.Clear();
                _recentReceived.AddRange(list.Take(cap));
            }
        }
        catch
        {
        }
    }

    private void SavePersistedHistoryAsync()
    {
        List<MirroredNotificationDto> snap;
        lock (_historyLock) snap = _recentReceived.ToList();
        _ = Task.Run(() =>
        {
            try
            {
                Directory.CreateDirectory(Path.GetDirectoryName(_historyPath)!);
                string tmp = _historyPath + ".tmp";
                File.WriteAllText(tmp, JsonSerializer.Serialize(snap));
                File.Move(tmp, _historyPath, overwrite: true);
            }
            catch
            {
            }
        });
    }

    public static string ExtractOtpCode(string? title, string? body)
    {
        string combined = $"{title}\n{body}";
        if (string.IsNullOrWhiteSpace(combined)) return string.Empty;
        string lower = combined.ToLowerInvariant();
        bool hasKeyword = false;
        foreach (string kw in OtpKeywords)
        {
            if (lower.Contains(kw, StringComparison.Ordinal))
            {
                hasKeyword = true;
                break;
            }
        }
        if (!hasKeyword) return string.Empty;

        var m1 = SpecificOtpRegex.Match(combined);
        if (m1.Success && m1.Groups.Count > 1) return m1.Groups[1].Value;
        var m2 = GenericOtpRegex.Match(combined);
        return m2.Success && m2.Groups.Count > 1 ? m2.Groups[1].Value : string.Empty;
    }

    /// <summary>
    /// Encodes a JSON payload into unpadded Base64Url (A-Z, a-z, 0-9, '-', '_').
    /// Contains zero '/', '\', '+', or '=' characters so path-normalizing relays never corrupt it.
    /// </summary>
    public static string EncodeBase64Url(string text)
    {
        string b64 = Convert.ToBase64String(Encoding.UTF8.GetBytes(text));
        return b64.Replace('+', '-').Replace('/', '_').TrimEnd('=');
    }

    private static readonly JsonSerializerOptions CompactUtf8JsonOptions = new()
    {
        Encoder = System.Text.Encodings.Web.JavaScriptEncoder.UnsafeRelaxedJsonEscaping
    };

    /// <summary>
    /// Builds a compact path-safe sentinel for legacy `quick_launch_validate_req` fallback
    /// that fits safely under Windows MAX_PATH limits while never containing '/' or '\'.
    /// </summary>
    public static string BuildLegacyValidateSentinelPath(
        string appName,
        string title,
        string body,
        string srcName,
        string kind,
        long timestampMs)
    {
        string TryBuild(int titleCap, int bodyCap, int appCap, int srcCap)
        {
            string compactJson = JsonSerializer.Serialize(new
            {
                app = Truncate(appName, appCap),
                title = Truncate(title, titleCap),
                body = Truncate(body, bodyCap),
                srcName = Truncate(srcName, srcCap),
                kind,
                ts = timestampMs
            }, CompactUtf8JsonOptions);
            return NotifySentinelPrefix + EncodeBase64Url(compactJson);
        }

        (int t, int b, int a, int sr)[] steps =
        [
            (64, 120, 32, 28),
            (36, 64, 24, 20),
            (20, 28, 16, 14),
            (14, 16, 12, 10),
            (10, 8, 8, 8)
        ];
        string last = string.Empty;
        foreach (var (t, b, a, sr) in steps)
        {
            last = TryBuild(t, b, a, sr);
            if (last.Length <= MaxLegacyValidatePathLength) return last;
        }
        return last;
    }

    /// <summary>
    /// Resiliently decodes incoming notification payloads arriving over `quick_launch_validate_req`:
    /// accepts raw JSON, unpadded Base64Url (`-`/`_`), standard Base64, and even Base64 whose
    /// `/` characters were rewritten to `\` by a Windows path normalizer.
    /// </summary>
    public static bool TryDecodeNotificationPayloadJson(string? rawPayload, out string json)
    {
        json = string.Empty;
        if (string.IsNullOrWhiteSpace(rawPayload)) return false;

        string trimmed = rawPayload.Trim();
        if (trimmed.StartsWith(NotifySentinelPrefix, StringComparison.Ordinal))
        {
            trimmed = trimmed[NotifySentinelPrefix.Length..].Trim();
        }
        if (string.IsNullOrEmpty(trimmed)) return false;

        // 1. Raw JSON directly
        if (trimmed[0] == '{')
        {
            json = trimmed;
            return true;
        }

        // 2. Normalize Base64Url (`-`->`+`, `_`->`/`), repair path-mangled `\`->`/`, strip whitespace, restore padding
        var sb = new StringBuilder(trimmed.Length + 4);
        foreach (char c in trimmed)
        {
            if (char.IsWhiteSpace(c)) continue;
            if (c == '-') sb.Append('+');
            else if (c == '_' || c == '\\') sb.Append('/');
            else sb.Append(c);
        }

        string candidate = sb.ToString().TrimEnd('=');
        int mod = candidate.Length % 4;
        if (mod == 1) return false;
        if (mod == 2) candidate += "==";
        else if (mod == 3) candidate += "=";

        try
        {
            byte[] bytes = Convert.FromBase64String(candidate);
            string decoded = Encoding.UTF8.GetString(bytes).Trim();
            if (!string.IsNullOrEmpty(decoded) && decoded[0] == '{')
            {
                json = decoded;
                return true;
            }
        }
        catch
        {
        }

        return false;
    }

    private DirectNotifyAckResult HandleDirectNotification(DirectIncomingNotification incoming)
    {
        var (ok, reason) = ProcessIncomingJson(
            incoming.SenderDeviceId,
            incoming.SenderDeviceName,
            incoming.PayloadJson,
            transportLabel: "局域网/Tailscale 直连");
        return new DirectNotifyAckResult(ok, reason);
    }

    private void OnSignalingNotifyPushReceived(string reqId, string senderDeviceId, string senderName, string payloadJson)
    {
        var (ok, reason) = ProcessIncomingJson(senderDeviceId, senderName, payloadJson, transportLabel: "信令通道");
        if (!string.IsNullOrWhiteSpace(reqId) && !string.IsNullOrWhiteSpace(senderDeviceId))
        {
            _ = _signaling.SendNotifyAckAsync(reqId, senderDeviceId, ok, reason);
        }
    }

    private void OnSignalingNotifyAckReceived(string reqId, bool delivered, string responderDeviceId, string reason)
    {
        if (!string.IsNullOrWhiteSpace(reqId) && _pendingAcks.TryRemove(reqId, out var tracker))
        {
            tracker.Report(delivered, reason);
        }
    }

    private void OnSignalingValidateResponseReceived(QuickLaunchValidateResult res)
    {
        if (res != null && !string.IsNullOrWhiteSpace(res.RequestId) &&
            _pendingAcks.TryRemove(res.RequestId, out var tracker))
        {
            tracker.Report(res.Ok, res.Reason ?? string.Empty);
        }
    }

    public bool HandleIncomingPayload(string requesterDeviceId, string rawPayload)
    {
        var (ok, _) = HandleIncomingPayloadDetailed(requesterDeviceId, rawPayload);
        return ok;
    }

    public (bool Delivered, string Reason) HandleIncomingPayloadDetailed(string requesterDeviceId, string rawPayload)
    {
        if (!TryDecodeNotificationPayloadJson(rawPayload, out string json))
        {
            string preview = string.IsNullOrEmpty(rawPayload)
                ? "<empty>"
                : (rawPayload.Length <= 40 ? rawPayload : rawPayload[..40] + "...");
            _log.Warn($"[NotifyMirror] Failed to decode incoming notification payload (len={rawPayload?.Length ?? 0}, preview={preview})");
            return (false, "INVALID_PAYLOAD");
        }

        return ProcessIncomingJson(requesterDeviceId, string.Empty, json, transportLabel: "信令通道");
    }

    private (bool Delivered, string Reason) ProcessIncomingJson(
        string requesterDeviceId,
        string fallbackSrcName,
        string json,
        string transportLabel)
    {
        if (string.IsNullOrWhiteSpace(json)) return (false, "EMPTY_PAYLOAD");

        try
        {
            using var doc = JsonDocument.Parse(json);
            var r = doc.RootElement;
            string appName = GetStr(r, "app");
            string appIcon = GetStr(r, "icon");
            if (appIcon.Length > 18_000) appIcon = string.Empty;
            string title = GetStr(r, "title");
            string body = GetStr(r, "body");
            string srcName = GetStr(r, "srcName");
            if (string.IsNullOrWhiteSpace(srcName)) srcName = fallbackSrcName;
            string kind = GetStr(r, "kind");
            if (string.IsNullOrWhiteSpace(kind)) kind = "notification";
            string extra = GetStr(r, "extra");
            string eventId = GetStr(r, "eventId");
            string originId = DeviceIdentity.NormalizeDeviceId(GetStr(r, "originId"));
            int hop = r.TryGetProperty("hop", out var hopEl) && hopEl.ValueKind == JsonValueKind.Number
                ? hopEl.GetInt32()
                : 1;
            long ts = r.TryGetProperty("ts", out var tsEl) && tsEl.ValueKind == JsonValueKind.Number
                ? tsEl.GetInt64()
                : DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();

            bool bypassMirrorToggle = kind is "test" or "message" or "agent_approval" or "agent_question";
            if (!bypassMirrorToggle && !_settings.Settings.EnableNotificationMirroring)
            {
                return (false, "MIRROR_DISABLED");
            }

            if (string.IsNullOrWhiteSpace(title) && string.IsNullOrWhiteSpace(body))
            {
                return (false, "EMPTY_TEXT");
            }

            if (hop > 1)
            {
                return (true, "RELAY_HOP_BLOCKED");
            }

            string normSender = DeviceIdentity.NormalizeDeviceId(requesterDeviceId);
            string localId = DeviceIdentity.NormalizeDeviceId(_settings.Identity.DeviceId);
            if ((!string.IsNullOrEmpty(normSender) && string.Equals(normSender, localId, StringComparison.Ordinal)) ||
                (!string.IsNullOrEmpty(originId) && string.Equals(originId, localId, StringComparison.Ordinal)))
            {
                return (false, "SELF_ECHO");
            }

            // Multi-layer cross-device anti-echo deduplication:
            // 1. Exact global eventId (60s)
            // 2. Origin-based content hash (30s)
            // 3. Cross-sender content hash (20s) — defeats echoes even if an older PC-B re-emits PC-A's toast!
            if (!string.IsNullOrEmpty(eventId) && !TryMarkHash($"in_ev:{eventId}", 60_000))
                return (true, "DEDUP_OK");
            string normContent = $"{NormalizeEchoText(title)}|{NormalizeEchoText(body)}";
            if (!TryMarkHash($"in_content:{normContent}", 20_000))
                return (true, "DEDUP_OK");
            string dedupKey = $"in:{normSender}:{appName}:{title}:{body}";
            if (!TryMarkHash(dedupKey, 15_000)) return (true, "DEDUP_OK");

            string otp = ExtractOtpCode(title, body);
            var dto = new MirroredNotificationDto
            {
                Id = Guid.NewGuid().ToString("N")[..10],
                EventId = eventId,
                OriginDeviceId = string.IsNullOrEmpty(originId) ? normSender : originId,
                Direction = "incoming",
                SourceDeviceId = normSender,
                SourceDeviceName = string.IsNullOrWhiteSpace(srcName) ? (string.IsNullOrEmpty(normSender) ? "远端设备" : normSender) : srcName,
                AppName = string.IsNullOrWhiteSpace(appName) ? "远端设备" : appName,
                AppIconDataUri = appIcon,
                Title = title,
                Body = body,
                Kind = kind,
                ExtraJson = extra,
                OtpCode = _settings.Settings.AutoExtractOtp ? otp : string.Empty,
                TransportLabel = transportLabel,
                TimestampMs = ts,
                IsRead = false
            };

            // Register echo guard for EVERY exact format WindowsToastHelper & TrayBalloon render
            // so wpndatabase.db can NEVER reflect a received mirrored notification back out!
            string toastHeader = string.IsNullOrWhiteSpace(dto.AppName)
                ? dto.SourceDeviceName
                : $"{dto.SourceDeviceName} · {dto.AppName}";
            RegisterLocalDisplayEcho(dto.Title, dto.Body);
            RegisterLocalDisplayEcho(toastHeader, dto.Body);
            RegisterLocalDisplayEcho(toastHeader, $"{dto.Title} · {dto.Body}");
            RegisterLocalDisplayEcho($"[{dto.SourceDeviceName}] {dto.AppName}", dto.Body);

            RecordHistoryItem(dto);

            _log.Info($"[NotifyMirror] Delivered from {dto.SourceDeviceName} via {transportLabel}: [{dto.AppName}] {dto.Title}");
            RemoteNotificationReceived?.Invoke(dto);
            return (true, "DELIVERED");
        }
        catch (Exception ex)
        {
            _log.Warn($"[NotifyMirror] Failed to decode incoming notification JSON: {ex.Message}");
            return (false, "INVALID_JSON");
        }
    }

    public Task<NotificationBroadcastResult> BroadcastLocalNotificationAsync(
        string appName,
        string title,
        string body,
        string kind = "notification",
        string extraJson = "",
        bool forceEvenIfMirrorDisabled = false,
        string? targetDeviceId = null,
        string? appIconDataUri = null)
        => BroadcastLocalNotificationCoreAsync(
            appName, title, body, kind, extraJson, forceEvenIfMirrorDisabled, targetDeviceId,
            allowEnqueueOnFailure: true, appIconDataUri: appIconDataUri);

    private async Task<NotificationBroadcastResult> BroadcastLocalNotificationCoreAsync(
        string appName,
        string title,
        string body,
        string kind,
        string extraJson,
        bool forceEvenIfMirrorDisabled,
        string? targetDeviceId,
        bool allowEnqueueOnFailure,
        string? appIconDataUri = null)
    {
        if (!forceEvenIfMirrorDisabled && !_settings.Settings.EnableNotificationMirroring)
        {
            return new NotificationBroadcastResult(0, 0, 0, 0, "未开启跨设备通知同步");
        }

        string cleanTitle = Truncate(title, 120);
        string cleanBody = Truncate(body, 280);
        if (string.IsNullOrWhiteSpace(cleanTitle) && string.IsNullOrWhiteSpace(cleanBody))
        {
            return new NotificationBroadcastResult(0, 0, 0, 0, "通知内容为空");
        }

        string dedupKey = $"out:{kind}:{appName}:{cleanTitle}:{cleanBody}";
        if (allowEnqueueOnFailure && !forceEvenIfMirrorDisabled && !TryMarkHash(dedupKey, 8_000))
        {
            return new NotificationBroadcastResult(0, 0, 0, 0, "已去重跳过");
        }

        string resolvedIcon = appIconDataUri ?? string.Empty;
        if (string.IsNullOrWhiteSpace(resolvedIcon) && kind is "notification" or "agent_approval" or "agent_question")
        {
            try
            {
                resolvedIcon = await InstalledAppScanner.TryResolveIconDataUriForNotificationAsync(null, appName) ?? string.Empty;
            }
            catch { }
        }
        if (resolvedIcon.Length > 18_000) resolvedIcon = string.Empty;

        string localId = DeviceIdentity.NormalizeDeviceId(_settings.Identity.DeviceId);
        string localName = string.IsNullOrWhiteSpace(_settings.Identity.DeviceName)
            ? Environment.MachineName
            : _settings.Identity.DeviceName;
        string filterTarget = string.IsNullOrWhiteSpace(targetDeviceId)
            ? string.Empty
            : DeviceIdentity.NormalizeDeviceId(targetDeviceId);

        long nowMs = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
        string eventId = $"ev_{localId}_{Guid.NewGuid():N}"[..Math.Min(28, 16 + localId.Length)];
        string payloadJson = JsonSerializer.Serialize(new
        {
            eventId,
            originId = localId,
            hop = 1,
            app = Truncate(appName, 48),
            icon = resolvedIcon,
            title = cleanTitle,
            body = cleanBody,
            srcName = Truncate(localName, 48),
            kind,
            extra = Truncate(extraJson, 200),
            ts = nowMs
        });

        var onlineTargets = _account.SameAccountDevices
            .Where(d => d.IsOnline &&
                        !string.Equals(DeviceIdentity.NormalizeDeviceId(d.DeviceId), localId, StringComparison.Ordinal) &&
                        (string.IsNullOrEmpty(filterTarget) ||
                         string.Equals(DeviceIdentity.NormalizeDeviceId(d.DeviceId), filterTarget, StringComparison.Ordinal)))
            .Take(8)
            .ToList();

        // 1. Primary path (NectarLink local-first): Direct LAN / Tailscale TCP 47991 with real ACK!
        string directReqId = "dntf_" + Guid.NewGuid().ToString("N")[..12];
        var preferredIds = !string.IsNullOrEmpty(filterTarget)
            ? new[] { filterTarget }
            : onlineTargets.Select(t => t.DeviceId).ToArray();
        var directRes = await _signaling.SendDirectNotificationAsync(
            directReqId,
            payloadJson,
            preferredIds,
            strictTargetFilter: !string.IsNullOrEmpty(filterTarget));

        var deliveredIds = new HashSet<string>(directRes.DeliveredDeviceIds, StringComparer.OrdinalIgnoreCase);
        int directDelivered = directRes.DeliveredCount;
        int sigDelivered = 0;
        int attempted = directRes.AttemptedCount;
        var reasons = new List<string>(directRes.FailureReasons);

        // 2. Secondary path: For online same-account peers NOT reached via Direct LAN/Tailscale,
        //    send dedicated `notify_push` (self-hosted) and Base64Url-safe `quick_launch_validate_req`
        //    using DISTINCT requestIds so a fast negative validate_res never cancels a pending notify_ack!
        if (_signaling.State == SignalingConnectionState.Connected && onlineTargets.Count > 0)
        {
            string sentinelPath = BuildLegacyValidateSentinelPath(
                appName, cleanTitle, cleanBody, localName, kind, nowMs);
            var remainingTargets = onlineTargets
                .Where(t => !deliveredIds.Contains(DeviceIdentity.NormalizeDeviceId(t.DeviceId)))
                .ToList();

            var sigTasks = remainingTargets.Select(async target =>
            {
                string normTarget = DeviceIdentity.NormalizeDeviceId(target.DeviceId);
                string pushReqId = "ntfp_" + Guid.NewGuid().ToString("N")[..12];
                string valReqId = "ntfv_" + Guid.NewGuid().ToString("N")[..12];
                var tracker = new DualAckTracker(2);
                _pendingAcks[pushReqId] = tracker;
                _pendingAcks[valReqId] = tracker;
                Interlocked.Increment(ref attempted);
                try
                {
                    bool sentPush = await _signaling.SendNotifyPushAsync(pushReqId, normTarget, payloadJson);
                    bool sentLegacy = await _signaling.SendQuickLaunchValidateRequestAsync(valReqId, normTarget, sentinelPath);
                    if (!sentPush)
                    {
                        _pendingAcks.TryRemove(pushReqId, out _);
                        tracker.Report(false, string.Empty);
                    }
                    if (!sentLegacy)
                    {
                        _pendingAcks.TryRemove(valReqId, out _);
                        tracker.Report(false, string.Empty);
                    }
                    if (!sentPush && !sentLegacy) return;

                    using var timeoutCts = new CancellationTokenSource(TimeSpan.FromMilliseconds(4000));
                    using var reg = timeoutCts.Token.Register(tracker.Timeout);
                    var (ok, reason) = await tracker.Task;
                    if (ok)
                    {
                        Interlocked.Increment(ref sigDelivered);
                        lock (deliveredIds) deliveredIds.Add(normTarget);
                    }
                    else if (!string.IsNullOrWhiteSpace(reason) && reason != "NO_ACK")
                    {
                        lock (reasons) reasons.Add($"{target.DeviceName}: {reason}");
                    }
                }
                catch
                {
                }
                finally
                {
                    _pendingAcks.TryRemove(pushReqId, out _);
                    _pendingAcks.TryRemove(valReqId, out _);
                }
            }).ToList();

            await Task.WhenAll(sigTasks);
        }

        int totalDelivered = directDelivered + sigDelivered;
        string summary;
        if (totalDelivered > 0)
        {
            string routeInfo = directDelivered > 0 && sigDelivered > 0
                ? $"直连 {directDelivered} 台 + 信令 {sigDelivered} 台"
                : (directDelivered > 0 ? $"局域网/Tailscale 直连 {directDelivered} 台" : $"信令通道 {sigDelivered} 台");
            summary = $"已送达 {totalDelivered} 台设备（{routeInfo}）";
            _log.Info($"[NotifyMirror] Sent [{appName}] \"{cleanTitle}\" -> {summary}");
        }
        else if (reasons.Count > 0)
        {
            summary = $"未送达：{string.Join("；", reasons.Take(2))}";
            _log.Warn($"[NotifyMirror] Undelivered [{appName}] \"{cleanTitle}\": {summary}");
        }
        else
        {
            summary = "未检测到在线设备，已加入待发队列（设备上线后将自动补发）";
            if (allowEnqueueOnFailure)
            {
                _log.Info($"[NotifyMirror] Queued [{appName}] \"{cleanTitle}\" (attempted={attempted}, no reachable peer yet)");
            }
        }

        if (totalDelivered == 0 && allowEnqueueOnFailure &&
            kind is "notification" or "agent_approval" or "agent_question" or "message")
        {
            EnqueuePendingRetry(new PendingRetryNotification
            {
                DedupKey = dedupKey,
                AppName = appName,
                Title = cleanTitle,
                Body = cleanBody,
                Kind = kind,
                ExtraJson = extraJson,
                ForceEvenIfMirrorDisabled = forceEvenIfMirrorDisabled,
                TargetDeviceId = targetDeviceId,
                EnqueuedAtMs = nowMs
            });
        }

        if (allowEnqueueOnFailure && (kind == "message" || kind == "test" || kind == "agent_approval" || kind == "agent_question" || totalDelivered > 0))
        {
            string targetSummary = !string.IsNullOrEmpty(filterTarget)
                ? (_account.SameAccountDevices.FirstOrDefault(d =>
                    string.Equals(DeviceIdentity.NormalizeDeviceId(d.DeviceId), filterTarget, StringComparison.Ordinal))?.DeviceName ?? filterTarget)
                : (totalDelivered > 0 ? $"已送达 {totalDelivered} 台设备" : "待设备上线补发");
            RecordHistoryItem(new MirroredNotificationDto
            {
                Id = "out_" + Guid.NewGuid().ToString("N")[..12],
                EventId = eventId,
                OriginDeviceId = localId,
                Direction = "outgoing",
                SourceDeviceId = localId,
                SourceDeviceName = localName,
                TargetSummary = targetSummary,
                AppName = string.IsNullOrWhiteSpace(appName) ? "信息助手" : Truncate(appName, 48),
                AppIconDataUri = resolvedIcon,
                Title = cleanTitle,
                Body = cleanBody,
                Kind = kind,
                ExtraJson = extraJson,
                OtpCode = _settings.Settings.AutoExtractOtp ? ExtractOtpCode(cleanTitle, cleanBody) : string.Empty,
                TransportLabel = directDelivered > 0 ? "LAN/Tailscale 直连" : (sigDelivered > 0 ? "信令通道" : "待补发"),
                TimestampMs = nowMs,
                IsRead = true
            });
        }

        return new NotificationBroadcastResult(totalDelivered, directDelivered, sigDelivered, attempted, summary);
    }

    private void EnqueuePendingRetry(PendingRetryNotification item)
    {
        lock (_retryLock)
        {
            PruneExpiredRetriesLocked(DateTimeOffset.UtcNow.ToUnixTimeMilliseconds());
            if (_retryQueue.Any(x => string.Equals(x.DedupKey, item.DedupKey, StringComparison.Ordinal)))
            {
                return;
            }
            _retryQueue.Add(item);
            if (_retryQueue.Count > MaxPendingRetries)
            {
                _retryQueue.RemoveAt(0);
            }
        }
    }

    private void PruneExpiredRetriesLocked(long nowMs)
    {
        _retryQueue.RemoveAll(x => nowMs - x.EnqueuedAtMs > RetryItemTtlMs || x.Attempts >= 12);
    }

    /// <summary>
    /// Attempts to flush queued notifications that failed earlier while the phone was sleeping
    /// or switching between Wi-Fi / 5G / Tailscale.
    /// </summary>
    public async Task FlushPendingRetryQueueAsync()
    {
        if (Volatile.Read(ref _disposed) != 0) return;
        if (Interlocked.CompareExchange(ref _retryFlushing, 1, 0) != 0) return;

        try
        {
            List<PendingRetryNotification> snapshot;
            lock (_retryLock)
            {
                PruneExpiredRetriesLocked(DateTimeOffset.UtcNow.ToUnixTimeMilliseconds());
                if (_retryQueue.Count == 0) return;
                snapshot = _retryQueue.ToList();
            }

            foreach (var item in snapshot)
            {
                if (Volatile.Read(ref _disposed) != 0) break;
                item.Attempts++;
                var res = await BroadcastLocalNotificationCoreAsync(
                    item.AppName,
                    item.Title,
                    item.Body,
                    item.Kind,
                    item.ExtraJson,
                    item.ForceEvenIfMirrorDisabled,
                    item.TargetDeviceId,
                    allowEnqueueOnFailure: false);
                if (res.DeliveredCount > 0)
                {
                    lock (_retryLock)
                    {
                        _retryQueue.Remove(item);
                    }
                    _log.Info($"[NotifyMirror] Retried & delivered [{item.AppName}] \"{item.Title}\" ({res.SummaryMessage})");
                }
                else
                {
                    // If the first queued item still cannot reach any peer, don't hammer unreachable sockets for the rest
                    break;
                }
            }
        }
        catch
        {
        }
        finally
        {
            Interlocked.Exchange(ref _retryFlushing, 0);
        }
    }

    private bool TryMarkHash(string key, long ttlMs)
    {
        long now = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
        if (_recentHashes.TryGetValue(key, out long prev) && now - prev < ttlMs)
            return false;
        _recentHashes[key] = now;
        if (_recentHashes.Count > 256)
        {
            foreach (var kv in _recentHashes)
            {
                if (now - kv.Value > 60_000) _recentHashes.TryRemove(kv.Key, out _);
            }
        }
        return true;
    }

    private static string GetStr(JsonElement el, string prop)
        => el.TryGetProperty(prop, out var v) && v.ValueKind == JsonValueKind.String ? (v.GetString() ?? string.Empty) : string.Empty;

    private static string Truncate(string? text, int maxLen)
    {
        if (string.IsNullOrWhiteSpace(text)) return string.Empty;
        string clean = text.Replace("\r", string.Empty).Trim();
        return clean.Length <= maxLen ? clean : clean[..maxLen] + "…";
    }

    private void PollWindowsNotifications()
    {
        if (Volatile.Read(ref _disposed) != 0) return;
        // Headless SYSTEM service runs in Session 0 where interactive user's wpndatabase.db does not exist.
        if (_settings.IsServiceHostMode) return;

        // Note: NectarLink local-first mirroring works over LAN/Tailscale even when cloud signaling is disconnected!
        if (!_settings.Settings.EnableNotificationMirroring)
        {
            _lastWpnId = -1; // Re-baseline when toggled on so old toasts never replay
            _lastWpnArrivalTime = -1;
            return;
        }
        if (Interlocked.CompareExchange(ref _wpnPolling, 1, 0) != 0) return;

        try
        {
            string dbPath = Path.Combine(
                Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
                "Microsoft", "Windows", "Notifications", "wpndatabase.db");
            if (!File.Exists(dbPath)) return;

            long cursor = _lastWpnId;
            long arrivalCursor = _lastWpnArrivalTime;
            var newToasts = ReadWindowsNotificationsFromDb(dbPath, ref cursor, ref arrivalCursor, out string? error);
            _lastWpnId = cursor;
            _lastWpnArrivalTime = arrivalCursor;

            if (!string.IsNullOrEmpty(error))
            {
                long nowTick = Environment.TickCount64;
                if (nowTick - _lastWpnWarnTickMs > 60_000)
                {
                    _lastWpnWarnTickMs = nowTick;
                    _log.Warn($"[NotifyMirror] wpndatabase.db poll warning: {error}");
                }
            }

            foreach (var (_, appId, xml, group) in newToasts)
            {
                // Strict multi-layer self-echo guard: NEVER re-broadcast Osmium's own mirrored toasts!
                if (string.Equals(group, "osmium_mirror", StringComparison.OrdinalIgnoreCase)) continue;
                if (IsBlockedSelfSource(appId)) continue;
                if (IsOsmiumMirroredToastXml(xml)) continue;

                var (title, body) = ParseWindowsToastXml(xml);
                if (string.IsNullOrWhiteSpace(title) && string.IsNullOrWhiteSpace(body)) continue;
                if (IsRecentLocalDisplayEcho(title, body)) continue;

                string friendlyApp = FormatWindowsAppId(appId);
                string rawAppId = appId;
                string t = title;
                string b = body;
                // Dispatch asynchronously so a slow/unreachable peer never blocks wpndatabase polling
                _ = Task.Run(async () =>
                {
                    try
                    {
                        string? iconUri = await InstalledAppScanner.TryResolveIconDataUriForNotificationAsync(rawAppId, friendlyApp);
                        await BroadcastLocalNotificationAsync(friendlyApp, t, b, appIconDataUri: iconUri);
                    }
                    catch
                    {
                    }
                });
            }
        }
        catch (Exception ex)
        {
            long nowTick = Environment.TickCount64;
            if (nowTick - _lastWpnWarnTickMs > 60_000)
            {
                _lastWpnWarnTickMs = nowTick;
                _log.Warn($"[NotifyMirror] wpndatabase.db poll exception: {ex.Message}");
            }
        }
        finally
        {
            Interlocked.Exchange(ref _wpnPolling, 0);
        }
    }

    /// <summary>
    /// Backwards-compatible overload used by unit tests.
    /// </summary>
    public static List<(long Id, string AppId, string Xml)> ReadWindowsNotificationsFromDb(
        string dbPath,
        ref long lastId,
        out string? error)
    {
        long arrival = -1;
        var rows = ReadWindowsNotificationsFromDb(dbPath, ref lastId, ref arrival, out error);
        return rows.Select(r => (r.Id, r.AppId, r.Xml)).ToList();
    }

    /// <summary>
    /// Reads new Windows toast rows from `wpndatabase.db` (including active WAL frames and
    /// in-place toast replacements where ArrivalTime advances).
    /// Falls back to a short-lived temp copy of `.db` + `-wal` + `-shm` if the live file is locked/busy.
    /// </summary>
    public static List<(long Id, string AppId, string Xml, string Group)> ReadWindowsNotificationsFromDb(
        string dbPath,
        ref long lastId,
        ref long lastArrivalTime,
        out string? error)
    {
        error = null;
        if (TryQueryWpnSqlite(dbPath, ref lastId, ref lastArrivalTime, out var rows, out error))
        {
            return rows;
        }

        // Fallback: copy db + -wal + -shm to a temp folder so WAL frames are readable even under heavy WpnUserService locks
        string tempDir = Path.Combine(Path.GetTempPath(), "osmium_wpn_" + Guid.NewGuid().ToString("N")[..8]);
        try
        {
            Directory.CreateDirectory(tempDir);
            string tempDb = Path.Combine(tempDir, "wpndatabase.db");
            CopyFileShared(dbPath, tempDb);
            string walSrc = dbPath + "-wal";
            string shmSrc = dbPath + "-shm";
            if (File.Exists(walSrc)) CopyFileShared(walSrc, tempDb + "-wal");
            if (File.Exists(shmSrc)) CopyFileShared(shmSrc, tempDb + "-shm");

            if (TryQueryWpnSqlite(tempDb, ref lastId, ref lastArrivalTime, out var fallbackRows, out string? fallbackErr))
            {
                error = null;
                return fallbackRows;
            }
            error = fallbackErr ?? error;
            return [];
        }
        catch (Exception ex)
        {
            error = $"{error}; snapshot fallback failed: {ex.Message}";
            return [];
        }
        finally
        {
            try { if (Directory.Exists(tempDir)) Directory.Delete(tempDir, recursive: true); } catch { }
        }
    }

    private static void CopyFileShared(string src, string dst)
    {
        using var inStream = new FileStream(src, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete);
        using var outStream = new FileStream(dst, FileMode.Create, FileAccess.Write, FileShare.None);
        inStream.CopyTo(outStream);
    }

    private static bool TryQueryWpnSqlite(
        string dbPath,
        ref long lastId,
        ref long lastArrivalTime,
        out List<(long Id, string AppId, string Xml, string Group)> newToasts,
        out string? error)
    {
        newToasts = new List<(long Id, string AppId, string Xml, string Group)>();
        error = null;

        // RFC 8089 file:/// URI with percent-encoding so user profiles containing spaces never fail sqlite3_open_v2
        string uri = new Uri(dbPath).AbsoluteUri + "?mode=ro";
        int openRc = sqlite3_open_v2(uri, out IntPtr db, 0x00000001 | 0x00000040, IntPtr.Zero);
        if (openRc != 0 || db == IntPtr.Zero)
        {
            error = $"sqlite3_open_v2 rc={openRc}";
            if (db != IntPtr.Zero) sqlite3_close_v2(db);
            return false;
        }

        try
        {
            sqlite3_busy_timeout(db, 1000);

            long maxId = -1;
            long maxArrival = 0;
            int maxPrepRc = sqlite3_prepare_v2(
                db,
                "SELECT COALESCE(MAX(Id), 0), COALESCE(MAX(ArrivalTime), 0) FROM Notification",
                -1, out IntPtr s0, IntPtr.Zero);
            bool hasArrivalCol = true;
            if (maxPrepRc != 0 || s0 == IntPtr.Zero)
            {
                // Fallback for minimal synthetic unit-test tables without ArrivalTime / Group columns
                hasArrivalCol = false;
                maxPrepRc = sqlite3_prepare_v2(db, "SELECT COALESCE(MAX(Id), 0) FROM Notification", -1, out s0, IntPtr.Zero);
                if (maxPrepRc != 0 || s0 == IntPtr.Zero)
                {
                    error = $"prepare MAX(Id) rc={maxPrepRc}";
                    return false;
                }
            }
            try
            {
                int stepRc = sqlite3_step(s0);
                if (stepRc == 100)
                {
                    maxId = sqlite3_column_int64(s0, 0);
                    if (hasArrivalCol) maxArrival = sqlite3_column_int64(s0, 1);
                }
                else
                {
                    error = $"step MAX(Id) rc={stepRc}";
                    return false;
                }
            }
            finally
            {
                sqlite3_finalize(s0);
            }

            if (lastId < 0)
            {
                lastId = maxId;
                lastArrivalTime = maxArrival;
                return true;
            }

            // Recover automatically if Windows pruned/recreated wpndatabase.db and Id counter reset
            if (maxId < lastId)
            {
                lastId = maxId;
                lastArrivalTime = maxArrival;
                return true;
            }

            if (maxId == lastId && (!hasArrivalCol || lastArrivalTime < 0 || maxArrival <= lastArrivalTime))
            {
                return true;
            }

            string sql = hasArrivalCol && lastArrivalTime >= 0
                ? $"SELECT n.Id, COALESCE(h.PrimaryId, ''), COALESCE(CAST(n.Payload AS TEXT), ''), COALESCE(n.\"Group\", ''), COALESCE(n.ArrivalTime, 0) " +
                  $"FROM Notification n LEFT JOIN NotificationHandler h ON n.HandlerId = h.RecordId " +
                  $"WHERE n.Type IN ('toast', 'toastCondensed') AND LENGTH(COALESCE(n.Payload, '')) > 0 " +
                  $"AND (n.Id > {lastId} OR n.ArrivalTime > {lastArrivalTime}) ORDER BY n.Id ASC LIMIT 24"
                : $"SELECT n.Id, COALESCE(h.PrimaryId, ''), COALESCE(CAST(n.Payload AS TEXT), ''), '', 0 " +
                  $"FROM Notification n LEFT JOIN NotificationHandler h ON n.HandlerId = h.RecordId " +
                  $"WHERE n.Type IN ('toast', 'toastCondensed') AND n.Id > {lastId} ORDER BY n.Id ASC LIMIT 24";

            int prepRc = sqlite3_prepare_v2(db, sql, -1, out IntPtr stmt, IntPtr.Zero);
            if (prepRc != 0 || stmt == IntPtr.Zero)
            {
                error = $"prepare select rc={prepRc}";
                return false;
            }

            try
            {
                int rc;
                while ((rc = sqlite3_step(stmt)) == 100)
                {
                    long id = sqlite3_column_int64(stmt, 0);
                    string appId = ReadColText(stmt, 1);
                    string xml = ReadColText(stmt, 2);
                    string grp = ReadColText(stmt, 3);
                    long arr = sqlite3_column_int64(stmt, 4);
                    if (id > lastId) lastId = id;
                    if (arr > lastArrivalTime) lastArrivalTime = arr;
                    newToasts.Add((id, appId, xml, grp));
                }
                if (rc != 101) // SQLITE_DONE
                {
                    error = $"step select rc={rc}";
                    return false;
                }
            }
            finally
            {
                sqlite3_finalize(stmt);
            }

            return true;
        }
        finally
        {
            sqlite3_close_v2(db);
        }
    }

    public static bool IsBlockedSelfSource(string appId)
    {
        if (string.IsNullOrWhiteSpace(appId)) return false;
        return appId.Contains("Osmium", StringComparison.OrdinalIgnoreCase) ||
               appId.Contains("Nectarlink", StringComparison.OrdinalIgnoreCase);
    }

    public static bool IsOsmiumMirroredToastXml(string xml)
    {
        if (string.IsNullOrWhiteSpace(xml)) return false;
        return xml.Contains("osmium_mirror", StringComparison.OrdinalIgnoreCase) ||
               xml.Contains("action=open_notifications", StringComparison.OrdinalIgnoreCase) ||
               xml.Contains("Osmium Next ·", StringComparison.OrdinalIgnoreCase);
    }

    public static (string Title, string Body) ParseWindowsToastXml(string xml)
    {
        if (string.IsNullOrWhiteSpace(xml)) return (string.Empty, string.Empty);
        try
        {
            var doc = XDocument.Parse(xml);
            // Match by LocalName so toast payloads with a default XML namespace still parse cleanly!
            var texts = doc.Descendants()
                .Where(e => string.Equals(e.Name.LocalName, "text", StringComparison.OrdinalIgnoreCase))
                .Select(e => (e.Value ?? string.Empty).Trim())
                .Where(s => !string.IsNullOrEmpty(s))
                .ToList();
            if (texts.Count == 0) return (string.Empty, string.Empty);
            if (texts.Count == 1) return (texts[0], string.Empty);
            return (texts[0], string.Join(" · ", texts.Skip(1)));
        }
        catch
        {
            return (string.Empty, string.Empty);
        }
    }

    public static string FormatWindowsAppId(string appId)
    {
        if (string.IsNullOrWhiteSpace(appId)) return "Windows";
        string lower = appId.ToLowerInvariant();
        if (lower.Contains("openai.codex") || lower.Contains("codex")) return "Codex";
        if (lower.Contains("antigravity")) return "Antigravity";
        if (lower.Contains("claude")) return "Claude";
        if (lower.Contains("hermes")) return "Hermes";
        if (lower.Contains("traycer")) return "Traycer";
        if (lower.Contains("wechat") || lower.Contains("weixin")) return "微信";
        if (lower.Contains("tencent.qq") || lower.EndsWith("qq.exe", StringComparison.Ordinal)) return "QQ";
        if (lower.Contains("telegram")) return "Telegram";
        if (lower.Contains("discord")) return "Discord";
        if (lower.Contains("slack")) return "Slack";
        if (lower.Contains("feishu") || lower.Contains("lark")) return "飞书";
        if (lower.Contains("dingtalk")) return "钉钉";
        if (lower.Contains("cursor")) return "Cursor";
        if (lower.Contains("chrome")) return "Chrome";
        if (lower.Contains("msedge")) return "Edge";
        if (lower.Contains("visualstudiocode") || lower.EndsWith("code.exe", StringComparison.Ordinal)) return "VS Code";

        string clean = appId.Split('!')[0];
        int under = clean.IndexOf('_');
        if (under > 0) clean = clean[..under];
        int lastSlash = clean.LastIndexOfAny(['\\', '/']);
        if (lastSlash >= 0 && lastSlash + 1 < clean.Length) clean = clean[(lastSlash + 1)..];
        if (clean.EndsWith(".exe", StringComparison.OrdinalIgnoreCase)) clean = clean[..^4];
        if (clean.StartsWith("electron.app.", StringComparison.OrdinalIgnoreCase)) clean = clean["electron.app.".Length..];
        return string.IsNullOrWhiteSpace(clean) ? "Windows" : clean;
    }

    private static string ReadColText(IntPtr stmt, int col)
    {
        IntPtr ptr = sqlite3_column_text(stmt, col);
        return ptr == IntPtr.Zero ? string.Empty : (Marshal.PtrToStringUTF8(ptr) ?? string.Empty);
    }

    [DllImport("winsqlite3.dll", CallingConvention = CallingConvention.Cdecl)]
    private static extern int sqlite3_open_v2(
        [MarshalAs(UnmanagedType.LPUTF8Str)] string filename,
        out IntPtr ppDb, int flags, IntPtr zVfs);

    [DllImport("winsqlite3.dll", CallingConvention = CallingConvention.Cdecl)]
    private static extern int sqlite3_close_v2(IntPtr db);

    [DllImport("winsqlite3.dll", CallingConvention = CallingConvention.Cdecl)]
    private static extern int sqlite3_busy_timeout(IntPtr db, int ms);

    [DllImport("winsqlite3.dll", CallingConvention = CallingConvention.Cdecl)]
    private static extern int sqlite3_prepare_v2(
        IntPtr db, [MarshalAs(UnmanagedType.LPUTF8Str)] string zSql,
        int nByte, out IntPtr ppStmt, IntPtr pzTail);

    [DllImport("winsqlite3.dll", CallingConvention = CallingConvention.Cdecl)]
    private static extern int sqlite3_step(IntPtr stmt);

    [DllImport("winsqlite3.dll", CallingConvention = CallingConvention.Cdecl)]
    private static extern long sqlite3_column_int64(IntPtr stmt, int iCol);

    [DllImport("winsqlite3.dll", CallingConvention = CallingConvention.Cdecl)]
    private static extern IntPtr sqlite3_column_text(IntPtr stmt, int iCol);

    [DllImport("winsqlite3.dll", CallingConvention = CallingConvention.Cdecl)]
    private static extern int sqlite3_finalize(IntPtr stmt);

    public void Dispose()
    {
        if (Interlocked.Exchange(ref _disposed, 1) != 0) return;
        if (ReferenceEquals(_signaling.DirectNotificationHandler, _directNotifyHandler))
        {
            _signaling.DirectNotificationHandler = null;
        }
        _signaling.NotifyPushReceived -= OnSignalingNotifyPushReceived;
        _signaling.NotifyAckReceived -= OnSignalingNotifyAckReceived;
        _signaling.QuickLaunchValidateResponseReceived -= OnSignalingValidateResponseReceived;
        _wpnPollTimer.Dispose();
        _retryFlushTimer.Dispose();
        _recentHashes.Clear();
        _recentLocalDisplayEchoes.Clear();
        _pendingAcks.Clear();
        lock (_retryLock) _retryQueue.Clear();
    }
}
