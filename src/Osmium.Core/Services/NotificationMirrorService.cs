using System.Collections.Concurrent;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json;
using System.Xml.Linq;
using Osmium.Core.Models;
using Osmium.Core.Network;

namespace Osmium.Core.Services;

public sealed class MirroredNotificationDto
{
    public string Id { get; init; } = string.Empty;
    public string SourceDeviceId { get; init; } = string.Empty;
    public string SourceDeviceName { get; init; } = string.Empty;
    public string AppName { get; init; } = string.Empty;
    public string Title { get; init; } = string.Empty;
    public string Body { get; init; } = string.Empty;
    public string Kind { get; init; } = "notification"; // "notification" | "agent_approval" | "agent_question"
    public string ExtraJson { get; init; } = string.Empty;
    public long TimestampMs { get; init; }
}

/// <summary>
/// Cross-device always-on notification mirroring over the existing same-account signaling channel.
/// Works even when no remote desktop session is active, and bridges local AI Agent approvals/questions
/// as push alerts to other online devices of the same account.
/// </summary>
public sealed class NotificationMirrorService : IDisposable
{
    public const string NotifySentinelPrefix = "__OSMIUM_NOTIFY__:";

    private readonly SettingsService _settings;
    private readonly AccountService _account;
    private readonly SignalingClient _signaling;
    private readonly LoggingService _log;
    private readonly ConcurrentDictionary<string, long> _recentHashes = new(StringComparer.Ordinal);
    private readonly object _historyLock = new();
    private readonly List<MirroredNotificationDto> _recentReceived = new();
    private readonly Timer _wpnPollTimer;
    private long _lastWpnId = -1;
    private int _wpnPolling;

    public event Action<MirroredNotificationDto>? RemoteNotificationReceived;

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
        _wpnPollTimer = new Timer(_ => _ = PollWindowsNotificationsAsync(), null,
            TimeSpan.FromSeconds(3), TimeSpan.FromSeconds(2));
    }

    public IReadOnlyList<MirroredNotificationDto> GetRecentNotifications()
    {
        lock (_historyLock)
        {
            return _recentReceived.ToList();
        }
    }

    public bool HandleIncomingPayload(string requesterDeviceId, string base64Payload)
    {
        if (!_settings.Settings.EnableNotificationMirroring) return false;
        if (string.IsNullOrWhiteSpace(base64Payload)) return false;

        try
        {
            string json = Encoding.UTF8.GetString(Convert.FromBase64String(base64Payload));
            using var doc = JsonDocument.Parse(json);
            var r = doc.RootElement;
            string appName = GetStr(r, "app");
            string title = GetStr(r, "title");
            string body = GetStr(r, "body");
            string srcName = GetStr(r, "srcName");
            string kind = GetStr(r, "kind");
            string extra = GetStr(r, "extra");
            long ts = r.TryGetProperty("ts", out var tsEl) && tsEl.ValueKind == JsonValueKind.Number
                ? tsEl.GetInt64()
                : DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();

            if (string.IsNullOrWhiteSpace(title) && string.IsNullOrWhiteSpace(body)) return false;

            string dedupKey = $"in:{requesterDeviceId}:{appName}:{title}:{body}";
            if (!TryMarkHash(dedupKey, 10_000)) return true;

            var dto = new MirroredNotificationDto
            {
                Id = Guid.NewGuid().ToString("N")[..10],
                SourceDeviceId = DeviceIdentity.NormalizeDeviceId(requesterDeviceId),
                SourceDeviceName = string.IsNullOrWhiteSpace(srcName) ? requesterDeviceId : srcName,
                AppName = string.IsNullOrWhiteSpace(appName) ? "远端设备" : appName,
                Title = title,
                Body = body,
                Kind = string.IsNullOrWhiteSpace(kind) ? "notification" : kind,
                ExtraJson = extra,
                TimestampMs = ts
            };

            lock (_historyLock)
            {
                _recentReceived.Insert(0, dto);
                if (_recentReceived.Count > 50) _recentReceived.RemoveRange(50, _recentReceived.Count - 50);
            }

            RemoteNotificationReceived?.Invoke(dto);
            return true;
        }
        catch (Exception ex)
        {
            _log.Warn($"[NotifyMirror] Failed to decode incoming notification: {ex.Message}");
            return false;
        }
    }

    public async Task BroadcastLocalNotificationAsync(
        string appName,
        string title,
        string body,
        string kind = "notification",
        string extraJson = "",
        bool forceEvenIfMirrorDisabled = false)
    {
        if (!forceEvenIfMirrorDisabled && !_settings.Settings.EnableNotificationMirroring) return;
        if (_signaling.State != SignalingConnectionState.Connected) return;

        string dedupKey = $"out:{appName}:{title}:{body}";
        if (!TryMarkHash(dedupKey, 8_000)) return;

        string localId = DeviceIdentity.NormalizeDeviceId(_settings.Identity.DeviceId);
        string localName = string.IsNullOrWhiteSpace(_settings.Identity.DeviceName)
            ? Environment.MachineName
            : _settings.Identity.DeviceName;

        var targets = _account.SameAccountDevices
            .Where(d => d.IsOnline &&
                        !string.Equals(DeviceIdentity.NormalizeDeviceId(d.DeviceId), localId, StringComparison.Ordinal))
            .Take(8)
            .ToList();
        if (targets.Count == 0) return;

        string payloadJson = JsonSerializer.Serialize(new
        {
            app = Truncate(appName, 48),
            title = Truncate(title, 120),
            body = Truncate(body, 280),
            srcName = Truncate(localName, 48),
            kind,
            extra = Truncate(extraJson, 200),
            ts = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds()
        });
        string sentinelPath = NotifySentinelPrefix + Convert.ToBase64String(Encoding.UTF8.GetBytes(payloadJson));

        foreach (var target in targets)
        {
            try
            {
                string reqId = "ntf_" + Guid.NewGuid().ToString("N")[..12];
                await _signaling.SendQuickLaunchValidateRequestAsync(reqId, target.DeviceId, sentinelPath);
            }
            catch
            {
            }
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

    private async Task PollWindowsNotificationsAsync()
    {
        if (!_settings.Settings.EnableNotificationMirroring || _signaling.State != SignalingConnectionState.Connected)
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

            string uri = "file:" + dbPath.Replace('\\', '/') + "?mode=ro";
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
                if (appId.Contains("Osmium", StringComparison.OrdinalIgnoreCase)) continue;
                var (title, body) = ParseWindowsToastXml(xml);
                if (string.IsNullOrWhiteSpace(title) && string.IsNullOrWhiteSpace(body)) continue;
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

    private static (string Title, string Body) ParseWindowsToastXml(string xml)
    {
        if (string.IsNullOrWhiteSpace(xml)) return (string.Empty, string.Empty);
        try
        {
            var doc = XDocument.Parse(xml);
            var texts = doc.Descendants("text")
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
        _wpnPollTimer.Dispose();
        _recentHashes.Clear();
    }
}
