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
    public string Direction { get; init; } = "incoming"; // "incoming" | "outgoing"
    public string SourceDeviceId { get; init; } = string.Empty;
    public string SourceDeviceName { get; init; } = string.Empty;
    public string TargetSummary { get; init; } = string.Empty;
    public string AppName { get; init; } = string.Empty;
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
/// legacy `quick_launch_validate_req` fallback with real ACK verification (never lies on failure).
/// </summary>
public sealed partial class NotificationMirrorService : IDisposable
{
    public const string NotifySentinelPrefix = "__OSMIUM_NOTIFY__:";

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
    private readonly ConcurrentDictionary<string, long> _recentHashes = new(StringComparer.Ordinal);
    private readonly ConcurrentDictionary<string, TaskCompletionSource<(bool Delivered, string Reason)>> _pendingAcks =
        new(StringComparer.Ordinal);
    private readonly object _historyLock = new();
    private readonly List<MirroredNotificationDto> _recentReceived = new();
    private readonly string _historyPath;
    private readonly Timer _wpnPollTimer;
    private long _lastWpnId = -1;
    private int _wpnPolling;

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

        _signaling.DirectNotificationHandler = HandleDirectNotification;
        _signaling.NotifyPushReceived += OnSignalingNotifyPushReceived;
        _signaling.NotifyAckReceived += OnSignalingNotifyAckReceived;
        _signaling.QuickLaunchValidateResponseReceived += OnSignalingValidateResponseReceived;

        _wpnPollTimer = new Timer(_ => _ = PollWindowsNotificationsAsync(), null,
            TimeSpan.FromSeconds(3), TimeSpan.FromSeconds(2));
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
        if (_pendingAcks.TryRemove(reqId, out var tcs))
        {
            tcs.TrySetResult((delivered, reason));
        }
    }

    private void OnSignalingValidateResponseReceived(QuickLaunchValidateResult res)
    {
        if (res != null && !string.IsNullOrWhiteSpace(res.RequestId) &&
            _pendingAcks.TryRemove(res.RequestId, out var tcs))
        {
            tcs.TrySetResult((res.Ok, res.Reason ?? string.Empty));
        }
    }

    public bool HandleIncomingPayload(string requesterDeviceId, string base64Payload)
    {
        if (string.IsNullOrWhiteSpace(base64Payload)) return false;
        try
        {
            string json = Encoding.UTF8.GetString(Convert.FromBase64String(base64Payload));
            var (ok, _) = ProcessIncomingJson(requesterDeviceId, string.Empty, json, transportLabel: "信令通道");
            return ok;
        }
        catch (Exception ex)
        {
            _log.Warn($"[NotifyMirror] Failed to decode incoming base64 notification: {ex.Message}");
            return false;
        }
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
            string title = GetStr(r, "title");
            string body = GetStr(r, "body");
            string srcName = GetStr(r, "srcName");
            if (string.IsNullOrWhiteSpace(srcName)) srcName = fallbackSrcName;
            string kind = GetStr(r, "kind");
            if (string.IsNullOrWhiteSpace(kind)) kind = "notification";
            string extra = GetStr(r, "extra");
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

            string normSender = DeviceIdentity.NormalizeDeviceId(requesterDeviceId);
            string localId = DeviceIdentity.NormalizeDeviceId(_settings.Identity.DeviceId);
            if (!string.IsNullOrEmpty(normSender) && string.Equals(normSender, localId, StringComparison.Ordinal))
            {
                return (false, "SELF_ECHO");
            }

            string dedupKey = $"in:{normSender}:{appName}:{title}:{body}";
            if (!TryMarkHash(dedupKey, 10_000)) return (true, "DEDUP_OK");

            string otp = ExtractOtpCode(title, body);
            var dto = new MirroredNotificationDto
            {
                Id = Guid.NewGuid().ToString("N")[..10],
                Direction = "incoming",
                SourceDeviceId = normSender,
                SourceDeviceName = string.IsNullOrWhiteSpace(srcName) ? (string.IsNullOrEmpty(normSender) ? "远端设备" : normSender) : srcName,
                AppName = string.IsNullOrWhiteSpace(appName) ? "远端设备" : appName,
                Title = title,
                Body = body,
                Kind = kind,
                ExtraJson = extra,
                OtpCode = _settings.Settings.AutoExtractOtp ? otp : string.Empty,
                TransportLabel = transportLabel,
                TimestampMs = ts,
                IsRead = false
            };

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

    public async Task<NotificationBroadcastResult> BroadcastLocalNotificationAsync(
        string appName,
        string title,
        string body,
        string kind = "notification",
        string extraJson = "",
        bool forceEvenIfMirrorDisabled = false,
        string? targetDeviceId = null)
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
        if (!forceEvenIfMirrorDisabled && !TryMarkHash(dedupKey, 8_000))
        {
            return new NotificationBroadcastResult(0, 0, 0, 0, "已去重跳过");
        }

        string localId = DeviceIdentity.NormalizeDeviceId(_settings.Identity.DeviceId);
        string localName = string.IsNullOrWhiteSpace(_settings.Identity.DeviceName)
            ? Environment.MachineName
            : _settings.Identity.DeviceName;
        string filterTarget = string.IsNullOrWhiteSpace(targetDeviceId)
            ? string.Empty
            : DeviceIdentity.NormalizeDeviceId(targetDeviceId);

        string payloadJson = JsonSerializer.Serialize(new
        {
            app = Truncate(appName, 48),
            title = cleanTitle,
            body = cleanBody,
            srcName = Truncate(localName, 48),
            kind,
            extra = Truncate(extraJson, 200),
            ts = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds()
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
            preferredIds);

        var deliveredIds = new HashSet<string>(directRes.DeliveredDeviceIds, StringComparer.OrdinalIgnoreCase);
        int directDelivered = directRes.DeliveredCount;
        int sigDelivered = 0;
        int attempted = directRes.AttemptedCount;
        var reasons = new List<string>(directRes.FailureReasons);

        // 2. Secondary path: For online same-account peers NOT reached via Direct LAN/Tailscale,
        //    try dedicated `notify_push` (self-hosted signaling) + `quick_launch_validate_req`
        //    and wait for a REAL ACK instead of blindly assuming delivery!
        if (_signaling.State == SignalingConnectionState.Connected && onlineTargets.Count > 0)
        {
            string sentinelPath = NotifySentinelPrefix + Convert.ToBase64String(Encoding.UTF8.GetBytes(payloadJson));
            var remainingTargets = onlineTargets
                .Where(t => !deliveredIds.Contains(DeviceIdentity.NormalizeDeviceId(t.DeviceId)))
                .ToList();

            var sigTasks = remainingTargets.Select(async target =>
            {
                string normTarget = DeviceIdentity.NormalizeDeviceId(target.DeviceId);
                string reqId = "ntf_" + Guid.NewGuid().ToString("N")[..12];
                var tcs = new TaskCompletionSource<(bool Delivered, string Reason)>(
                    TaskCreationOptions.RunContinuationsAsynchronously);
                _pendingAcks[reqId] = tcs;
                Interlocked.Increment(ref attempted);
                try
                {
                    bool sentPush = await _signaling.SendNotifyPushAsync(reqId, normTarget, payloadJson);
                    bool sentLegacy = await _signaling.SendQuickLaunchValidateRequestAsync(reqId, normTarget, sentinelPath);
                    if (!sentPush && !sentLegacy) return;

                    using var timeoutCts = new CancellationTokenSource(TimeSpan.FromMilliseconds(2200));
                    using var reg = timeoutCts.Token.Register(() => tcs.TrySetResult((false, "NO_ACK")));
                    var (ok, reason) = await tcs.Task;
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
                    _pendingAcks.TryRemove(reqId, out _);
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
        }
        else if (reasons.Count > 0)
        {
            summary = $"未送达：{string.Join("；", reasons.Take(2))}";
        }
        else
        {
            summary = "未检测到同局域网/Tailscale 在线设备（请确认对方已打开 Osmium Next 并连接同一 Wi-Fi 或 Tailscale）";
        }

        if (kind == "message" || kind == "test" || totalDelivered > 0)
        {
            string targetSummary = !string.IsNullOrEmpty(filterTarget)
                ? (_account.SameAccountDevices.FirstOrDefault(d =>
                    string.Equals(DeviceIdentity.NormalizeDeviceId(d.DeviceId), filterTarget, StringComparison.Ordinal))?.DeviceName ?? filterTarget)
                : (totalDelivered > 0 ? $"已送达 {totalDelivered} 台设备" : "广播至在线设备");
            RecordHistoryItem(new MirroredNotificationDto
            {
                Id = "out_" + Guid.NewGuid().ToString("N")[..12],
                Direction = "outgoing",
                SourceDeviceId = localId,
                SourceDeviceName = localName,
                TargetSummary = targetSummary,
                AppName = string.IsNullOrWhiteSpace(appName) ? "信息助手" : Truncate(appName, 48),
                Title = cleanTitle,
                Body = cleanBody,
                Kind = kind,
                OtpCode = _settings.Settings.AutoExtractOtp ? ExtractOtpCode(cleanTitle, cleanBody) : string.Empty,
                TransportLabel = directDelivered > 0 ? "LAN/Tailscale 直连" : (sigDelivered > 0 ? "信令通道" : "未送达"),
                TimestampMs = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds(),
                IsRead = true
            });
        }

        return new NotificationBroadcastResult(totalDelivered, directDelivered, sigDelivered, attempted, summary);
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

    private async Task PollWindowsNotificationsAsync()
    {
        // Note: NectarLink local-first mirroring works over LAN/Tailscale even when cloud signaling is disconnected!
        if (!_settings.Settings.EnableNotificationMirroring)
        {
            _lastWpnId = -1; // Re-baseline when toggled on so old toasts never replay
            return;
        }
        if (Interlocked.CompareExchange(ref _wpnPolling, 1, 0) != 0) return;

        try
        {
            string dbPath = Path.Combine(
                Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
                "Microsoft", "Windows", "Notifications", "wpndatabase.db");
            if (!File.Exists(dbPath)) return;

            // RFC 8089 file:/// URI with percent-encoding so user profiles containing spaces never fail sqlite3_open_v2
            string uri = new Uri(dbPath).AbsoluteUri + "?mode=ro";
            if (sqlite3_open_v2(uri, out IntPtr db, 0x00000001 | 0x00000040, IntPtr.Zero) != 0 || db == IntPtr.Zero)
            {
                if (db != IntPtr.Zero) sqlite3_close_v2(db);
                return;
            }

            var newToasts = new List<(long Id, string AppId, string Xml)>();
            try
            {
                sqlite3_busy_timeout(db, 200);
                if (_lastWpnId < 0)
                {
                    if (sqlite3_prepare_v2(db, "SELECT COALESCE(MAX(Id), 0) FROM Notification", -1, out IntPtr s0, IntPtr.Zero) == 0 && s0 != IntPtr.Zero)
                    {
                        if (sqlite3_step(s0) == 100)
                        {
                            _lastWpnId = sqlite3_column_int64(s0, 0);
                        }
                        sqlite3_finalize(s0);
                    }
                    return;
                }

                string sql =
                    $"SELECT n.Id, COALESCE(h.PrimaryId, ''), COALESCE(CAST(n.Payload AS TEXT), '') " +
                    $"FROM Notification n LEFT JOIN NotificationHandler h ON n.HandlerId = h.RecordId " +
                    $"WHERE n.Type = 'toast' AND n.Id > {_lastWpnId} ORDER BY n.Id ASC LIMIT 8";
                if (sqlite3_prepare_v2(db, sql, -1, out IntPtr stmt, IntPtr.Zero) == 0 && stmt != IntPtr.Zero)
                {
                    while (sqlite3_step(stmt) == 100)
                    {
                        long id = sqlite3_column_int64(stmt, 0);
                        string appId = ReadColText(stmt, 1);
                        string xml = ReadColText(stmt, 2);
                        if (id > _lastWpnId) _lastWpnId = id;
                        newToasts.Add((id, appId, xml));
                    }
                    sqlite3_finalize(stmt);
                }
            }
            finally
            {
                sqlite3_close_v2(db);
            }

            foreach (var (_, appId, xml) in newToasts)
            {
                if (IsBlockedSelfSource(appId)) continue;
                var (title, body) = ParseWindowsToastXml(xml);
                if (string.IsNullOrWhiteSpace(title) && string.IsNullOrWhiteSpace(body)) continue;
                // Guard against echoing our own mirrored balloon notifications back out
                if (title.StartsWith("[", StringComparison.Ordinal) && title.Contains(']')) continue;
                string friendlyApp = FormatWindowsAppId(appId);
                await BroadcastLocalNotificationAsync(friendlyApp, title, body);
            }
        }
        catch
        {
        }
        finally
        {
            Interlocked.Exchange(ref _wpnPolling, 0);
        }
    }

    private static bool IsBlockedSelfSource(string appId)
    {
        if (string.IsNullOrWhiteSpace(appId)) return false;
        return appId.Contains("Osmium", StringComparison.OrdinalIgnoreCase);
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

    private static string FormatWindowsAppId(string appId)
    {
        if (string.IsNullOrWhiteSpace(appId)) return "Windows";
        string clean = appId.Split('!')[0];
        int under = clean.IndexOf('_');
        if (under > 0) clean = clean[..under];
        int lastSlash = clean.LastIndexOfAny(['\\', '/']);
        if (lastSlash >= 0 && lastSlash + 1 < clean.Length) clean = clean[(lastSlash + 1)..];
        if (clean.EndsWith(".exe", StringComparison.OrdinalIgnoreCase)) clean = clean[..^4];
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
        if (ReferenceEquals(_signaling.DirectNotificationHandler, (Func<DirectIncomingNotification, DirectNotifyAckResult>)HandleDirectNotification))
        {
            _signaling.DirectNotificationHandler = null;
        }
        _signaling.NotifyPushReceived -= OnSignalingNotifyPushReceived;
        _signaling.NotifyAckReceived -= OnSignalingNotifyAckReceived;
        _signaling.QuickLaunchValidateResponseReceived -= OnSignalingValidateResponseReceived;
        _wpnPollTimer.Dispose();
        _recentHashes.Clear();
        _pendingAcks.Clear();
    }
}
