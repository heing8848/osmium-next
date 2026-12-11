using System.Collections.Concurrent;
using System.Diagnostics;
using System.Net;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;

namespace Osmium.Core.Services;

public sealed class AgentApprovalAlertEventArgs : EventArgs
{
    public required string RequestId { get; init; }
    public required string Harness { get; init; }
    public required string SessionId { get; init; }
    public required string Kind { get; init; } // "permission" | "question"
    public required string ToolName { get; init; }
    public required string Title { get; init; }
    public required string Detail { get; init; }
    public required IReadOnlyList<string> Options { get; init; }
}

/// <summary>
/// Discovers and controls local AI Agent harnesses (Claude Code, Codex, OpenCode, Hermes),
/// reads live session timelines & reasoning/tool-call status, launches or resumes prompts,
/// and hosts a local HTTP hook bridge for real-time mobile approval & question answering.
/// </summary>
public sealed class AgentHarnessService : IDisposable
{
    private const int DefaultBridgePort = 47621;
    private const int MaxResponseBytes = 58 * 1024; // Fits comfortably under 90k base64 signaling ceiling

    private readonly LoggingService _log;
    private readonly string _dataDir;
    private readonly ConcurrentDictionary<string, PendingApproval> _pendingApprovals = new(StringComparer.Ordinal);
    private readonly ConcurrentDictionary<string, ActiveCliRun> _activeRuns = new(StringComparer.Ordinal);
    private readonly CancellationTokenSource _disposeCts = new();
    private readonly ConcurrentDictionary<string, string> _knownCompletedTurns = new(StringComparer.Ordinal);
    private readonly Timer _completionPollTimer;
    private bool _completionBaselineReady;
    private int _completionPolling;
    private HttpListener? _hookListener;
    private int _bridgePort;
    private int _disposed;

    public int BridgePort => _bridgePort;
    public event Action<AgentApprovalAlertEventArgs>? ApprovalRequested;

    public AgentHarnessService(string dataDirectory, LoggingService log)
    {
        _dataDir = dataDirectory;
        _log = log;
        StartApprovalBridge();
        _completionPollTimer = new Timer(_ => PollBackgroundCompletions(), null,
            TimeSpan.FromSeconds(4), TimeSpan.FromSeconds(5));
    }

    // -------------------------------------------------------------------------
    // Public RPC Dispatcher (invoked over QuickLaunch validate sentinel or local UI)
    // -------------------------------------------------------------------------

    public Task<string> HandleRpcAsync(string requestJson, CancellationToken ct = default)
        => Task.Run(() => HandleRpcSync(requestJson), ct);

    private string HandleRpcSync(string requestJson)
    {
        try
        {
            using var doc = JsonDocument.Parse(requestJson);
            var root = doc.RootElement;
            string op = GetStr(root, "op").ToLowerInvariant();
            switch (op)
            {
                case "list":
                    return SerializeClamped(BuildListPayload());

                case "detail":
                {
                    string harness = GetStr(root, "harness").ToLowerInvariant();
                    string sessionId = GetStr(root, "sessionId");
                    return SerializeClamped(BuildDetailPayload(harness, sessionId));
                }

                case "send":
                {
                    string harness = GetStr(root, "harness").ToLowerInvariant();
                    string sessionId = GetStr(root, "sessionId");
                    string cwd = GetStr(root, "cwd");
                    string prompt = GetStr(root, "prompt");
                    var res = StartPromptRun(harness, sessionId, cwd, prompt);
                    return SerializeClamped(res);
                }

                case "approve":
                {
                    string requestId = GetStr(root, "requestId");
                    string decision = GetStr(root, "decision").ToLowerInvariant();
                    string answer = GetStr(root, "answer");
                    bool ok = ResolvePendingApproval(requestId, decision, answer);
                    return JsonSerializer.Serialize(new
                    {
                        ok,
                        requestId,
                        decision,
                        message = ok ? "已提交审批决策" : "审批请求已过期或不存在"
                    });
                }

                case "install_hooks":
                {
                    var (ok, msg) = InstallClaudeApprovalHooks();
                    return JsonSerializer.Serialize(new { ok, message = msg, bridgePort = _bridgePort });
                }

                default:
                    return JsonSerializer.Serialize(new { ok = false, error = $"UNKNOWN_OP:{op}" });
            }
        }
        catch (Exception ex)
        {
            _log.Warn($"[AgentHarness] RPC error: {ex.Message}");
            return JsonSerializer.Serialize(new { ok = false, error = ex.Message });
        }
    }

    // -------------------------------------------------------------------------
    // Local HTTP Hook Bridge (Claude Code / OpenCode / Hermes interactive approvals)
    // -------------------------------------------------------------------------

    private void StartApprovalBridge()
    {
        for (int port = DefaultBridgePort; port < DefaultBridgePort + 10; port++)
        {
            try
            {
                var listener = new HttpListener();
                listener.Prefixes.Add($"http://127.0.0.1:{port}/");
                listener.Start();
                _hookListener = listener;
                _bridgePort = port;
                try
                {
                    Directory.CreateDirectory(_dataDir);
                    File.WriteAllText(Path.Combine(_dataDir, "agent_bridge_port.txt"), port.ToString());
                }
                catch
                {
                }
                _ = Task.Run(() => ApprovalBridgeLoopAsync(listener, _disposeCts.Token));
                _log.Info($"[AgentHarness] Local hook bridge listening on http://127.0.0.1:{port}/api/agent/hook");
                return;
            }
            catch
            {
                // Port busy, try next
            }
        }
        _log.Warn("[AgentHarness] Failed to bind local approval hook bridge port.");
    }

    private async Task ApprovalBridgeLoopAsync(HttpListener listener, CancellationToken ct)
    {
        while (!ct.IsCancellationRequested && listener.IsListening)
        {
            HttpListenerContext ctx;
            try
            {
                ctx = await listener.GetContextAsync().WaitAsync(ct);
            }
            catch
            {
                break;
            }

            _ = Task.Run(() => HandleHookHttpRequestAsync(ctx, ct), ct);
        }
    }

    private async Task HandleHookHttpRequestAsync(HttpListenerContext ctx, CancellationToken ct)
    {
        try
        {
            string path = ctx.Request.Url?.AbsolutePath ?? string.Empty;
            if (ctx.Request.HttpMethod == "GET" && path == "/api/agent/health")
            {
                await WriteJsonResponseAsync(ctx.Response, 200, JsonSerializer.Serialize(new
                {
                    ok = true,
                    port = _bridgePort,
                    pending = _pendingApprovals.Count
                }));
                return;
            }

            if (ctx.Request.HttpMethod != "POST" || !path.StartsWith("/api/agent/hook", StringComparison.OrdinalIgnoreCase))
            {
                await WriteJsonResponseAsync(ctx.Response, 404, "{\"ok\":false}");
                return;
            }

            string rawBody;
            using (var reader = new StreamReader(ctx.Request.InputStream, Encoding.UTF8))
            {
                rawBody = await reader.ReadToEndAsync(ct);
            }

            string harness = "claude";
            string sessionId = string.Empty;
            string hookEvent = "PermissionRequest";
            string toolName = string.Empty;
            string title = "AI Agent 请求审批";
            string detail = string.Empty;
            var options = new List<string>();
            bool waitDecision = true;

            if (!string.IsNullOrWhiteSpace(rawBody))
            {
                try
                {
                    using var doc = JsonDocument.Parse(rawBody);
                    var r = doc.RootElement;
                    if (r.TryGetProperty("harness", out var hEl) && hEl.ValueKind == JsonValueKind.String)
                        harness = hEl.GetString() ?? "claude";
                    sessionId = FirstNonEmpty(GetStr(r, "session_id"), GetStr(r, "sessionId"));
                    hookEvent = FirstNonEmpty(GetStr(r, "hook_event_name"), GetStr(r, "event"), "PermissionRequest");
                    toolName = FirstNonEmpty(GetStr(r, "tool_name"), GetStr(r, "toolName"));
                    string hookTitle = GetStr(r, "title");
                    string message = FirstNonEmpty(
                        GetStr(r, "last_assistant_message"),
                        GetStr(r, "message"),
                        GetStr(r, "summary"),
                        GetStr(r, "prompt"),
                        GetStr(r, "question"));

                    if (r.TryGetProperty("tool_input", out var ti))
                    {
                        detail = Truncate(ti.GetRawText(), 600);
                    }
                    else if (!string.IsNullOrWhiteSpace(message))
                    {
                        detail = Truncate(message, 600);
                    }

                    if (r.TryGetProperty("options", out var optEl) && optEl.ValueKind == JsonValueKind.Array)
                    {
                        foreach (var o in optEl.EnumerateArray())
                        {
                            string s = o.ValueKind == JsonValueKind.String ? (o.GetString() ?? string.Empty) : o.GetRawText();
                            if (!string.IsNullOrWhiteSpace(s)) options.Add(Truncate(s, 80));
                        }
                    }

                    if (string.Equals(hookEvent, "Notification", StringComparison.OrdinalIgnoreCase) ||
                        string.Equals(hookEvent, "Stop", StringComparison.OrdinalIgnoreCase))
                    {
                        waitDecision = false;
                        string displayHarness = harness.Equals("claude", StringComparison.OrdinalIgnoreCase) ? "Claude Code" : harness;
                        if (string.Equals(hookEvent, "Stop", StringComparison.OrdinalIgnoreCase))
                        {
                            title = string.IsNullOrWhiteSpace(hookTitle) ? $"{displayHarness} 任务已完成" : Truncate(hookTitle, 80);
                            if (string.IsNullOrWhiteSpace(detail)) detail = "任务执行完毕，可返回电脑或通过 Osmium 远程查看";
                        }
                        else
                        {
                            title = FirstNonEmpty(Truncate(hookTitle, 80), Truncate(message, 80), $"{displayHarness} 状态通知");
                        }
                    }
                    else if (string.Equals(toolName, "AskUserQuestion", StringComparison.OrdinalIgnoreCase) ||
                             string.Equals(hookEvent, "AskUserQuestion", StringComparison.OrdinalIgnoreCase) ||
                             string.Equals(hookEvent, "Question", StringComparison.OrdinalIgnoreCase))
                    {
                        title = $"AI 提问 ({harness})";
                    }
                    else
                    {
                        title = string.IsNullOrWhiteSpace(toolName)
                            ? $"{harness} 请求工具权限"
                            : $"允许 {harness} 调用 {toolName}？";
                    }
                }
                catch
                {
                    detail = Truncate(rawBody, 400);
                }
            }

            string reqId = Guid.NewGuid().ToString("N")[..12];
            string kind = (string.Equals(toolName, "AskUserQuestion", StringComparison.OrdinalIgnoreCase) ||
                           string.Equals(hookEvent, "Question", StringComparison.OrdinalIgnoreCase) ||
                           options.Count > 0)
                ? "question"
                : "permission";

            if (!waitDecision)
            {
                ApprovalRequested?.Invoke(new AgentApprovalAlertEventArgs
                {
                    RequestId = reqId,
                    Harness = harness,
                    SessionId = sessionId,
                    Kind = "info",
                    ToolName = toolName,
                    Title = title,
                    Detail = detail,
                    Options = options
                });
                await WriteJsonResponseAsync(ctx.Response, 200, "{}");
                return;
            }

            var pending = new PendingApproval
            {
                RequestId = reqId,
                Harness = harness,
                SessionId = sessionId,
                HookEvent = hookEvent,
                Kind = kind,
                ToolName = toolName,
                Title = title,
                Detail = detail,
                Options = options,
                CreatedAtMs = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds()
            };
            _pendingApprovals[reqId] = pending;

            try
            {
                ApprovalRequested?.Invoke(new AgentApprovalAlertEventArgs
                {
                    RequestId = reqId,
                    Harness = harness,
                    SessionId = sessionId,
                    Kind = kind,
                    ToolName = toolName,
                    Title = title,
                    Detail = detail,
                    Options = options
                });

                using var timeoutCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
                timeoutCts.CancelAfter(TimeSpan.FromMinutes(5));
                var (decision, answer) = await pending.Tcs.Task.WaitAsync(timeoutCts.Token);

                string respJson;
                if (string.Equals(harness, "claude", StringComparison.OrdinalIgnoreCase) &&
                    string.Equals(hookEvent, "PermissionRequest", StringComparison.OrdinalIgnoreCase))
                {
                    bool allow = decision == "allow" || decision == "answer";
                    respJson = JsonSerializer.Serialize(new
                    {
                        hookSpecificOutput = new
                        {
                            hookEventName = "PermissionRequest",
                            decision = new
                            {
                                behavior = allow ? "allow" : "deny",
                                message = allow ? answer : (string.IsNullOrWhiteSpace(answer) ? "Denied remotely from Osmium" : answer)
                            }
                        }
                    });
                }
                else if (string.Equals(harness, "claude", StringComparison.OrdinalIgnoreCase) &&
                         string.Equals(hookEvent, "PreToolUse", StringComparison.OrdinalIgnoreCase))
                {
                    bool allow = decision == "allow" || decision == "answer";
                    respJson = JsonSerializer.Serialize(new
                    {
                        hookSpecificOutput = new
                        {
                            hookEventName = "PreToolUse",
                            permissionDecision = allow ? "allow" : "deny",
                            permissionDecisionReason = string.IsNullOrWhiteSpace(answer)
                                ? (allow ? "Approved remotely via Osmium" : "Denied remotely via Osmium")
                                : answer
                        }
                    });
                }
                else
                {
                    respJson = JsonSerializer.Serialize(new
                    {
                        ok = true,
                        decision,
                        approved = decision == "allow" || decision == "answer",
                        answer
                    });
                }

                await WriteJsonResponseAsync(ctx.Response, 200, respJson);
            }
            catch (OperationCanceledException)
            {
                // Timeout -> return empty JSON so the harness falls back to its local terminal prompt
                await WriteJsonResponseAsync(ctx.Response, 200, "{}");
            }
            finally
            {
                _pendingApprovals.TryRemove(reqId, out _);
            }
        }
        catch
        {
            try { ctx.Response.Abort(); } catch { }
        }
    }

    public bool ResolvePendingApproval(string requestId, string decision, string answer)
    {
        if (string.IsNullOrWhiteSpace(requestId)) return false;
        if (!_pendingApprovals.TryRemove(requestId, out var pending)) return false;
        string normDecision = decision switch
        {
            "allow" or "approve" or "yes" => "allow",
            "deny" or "reject" or "no" => "deny",
            "answer" or "reply" => "answer",
            _ => "allow"
        };
        return pending.Tcs.TrySetResult((normDecision, answer ?? string.Empty));
    }

    public (bool Ok, string Message) InstallClaudeApprovalHooks()
    {
        try
        {
            string userHome = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
            string claudeDir = Path.Combine(userHome, ".claude");
            Directory.CreateDirectory(claudeDir);

            string osmiumLocalDir = Path.Combine(
                Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
                "Osmium");
            Directory.CreateDirectory(osmiumLocalDir);

            int port = _bridgePort > 0 ? _bridgePort : DefaultBridgePort;
            string hookScriptPath = Path.Combine(osmiumLocalDir, "osmium-agent-hook.ps1");
            string portFilePath = Path.Combine(osmiumLocalDir, "agent_bridge_port.txt");
            string scriptContent = $@"
$ErrorActionPreference = 'SilentlyContinue'
$raw = [Console]::In.ReadToEnd()
if ([string]::IsNullOrWhiteSpace($raw)) {{ exit 0 }}
try {{
  # Bypass system proxy (Clash/Mihomo/v2ray) so loopback POST never fails silently
  [System.Net.WebRequest]::DefaultWebProxy = $null
  $port = {port}
  $portFile = '{portFilePath.Replace("'", "''")}'
  if (Test-Path $portFile) {{
    $pTxt = (Get-Content -Raw $portFile).Trim()
    if ($pTxt -match '^\d+$') {{ $port = [int]$pTxt }}
  }}
  $resp = Invoke-RestMethod -Method Post -Uri ""http://127.0.0.1:$port/api/agent/hook"" -ContentType 'application/json; charset=utf-8' -Body ([System.Text.Encoding]::UTF8.GetBytes($raw)) -TimeoutSec 305
  if ($null -ne $resp) {{
    $json = $resp | ConvertTo-Json -Depth 10 -Compress
    if (-not [string]::IsNullOrWhiteSpace($json) -and $json -ne '{{}}') {{
      [Console]::Out.Write($json)
    }}
  }}
}} catch {{
  # Osmium not running: fail open to normal terminal prompt
}}
exit 0
".Trim() + Environment.NewLine;
            File.WriteAllText(hookScriptPath, scriptContent, new UTF8Encoding(false));

            string settingsPath = Path.Combine(claudeDir, "settings.json");
            JsonObject root;
            if (File.Exists(settingsPath))
            {
                string existing = File.ReadAllText(settingsPath, Encoding.UTF8);
                root = JsonNode.Parse(existing) as JsonObject ?? new JsonObject();
            }
            else
            {
                root = new JsonObject();
            }

            var hooksObj = root["hooks"] as JsonObject;
            if (hooksObj == null)
            {
                hooksObj = new JsonObject();
                root["hooks"] = hooksObj;
            }

            string commandLine = $"powershell -NoProfile -ExecutionPolicy Bypass -File \"{hookScriptPath}\"";
            EnsureClaudeHookEvent(hooksObj, "PermissionRequest", commandLine);
            EnsureClaudeHookEvent(hooksObj, "Notification", commandLine);
            EnsureClaudeHookEvent(hooksObj, "Stop", commandLine);

            File.WriteAllText(settingsPath,
                root.ToJsonString(new JsonSerializerOptions { WriteIndented = true }),
                new UTF8Encoding(false));
            return (true, $"已接入 Claude Code 实时审批、提问与完成提醒桥接（端口 {port}），重启 Claude 会话后生效");
        }
        catch (Exception ex)
        {
            return (false, $"写入 Claude Hook 失败: {ex.Message}");
        }
    }

    private static void EnsureClaudeHookEvent(JsonObject hooksObj, string eventName, string commandLine)
    {
        var arr = hooksObj[eventName] as JsonArray;
        if (arr == null)
        {
            arr = new JsonArray();
            hooksObj[eventName] = arr;
        }

        // Remove any older Osmium hook entry before adding fresh one
        for (int i = arr.Count - 1; i >= 0; i--)
        {
            if (arr[i]?.ToJsonString().Contains("osmium-agent-hook.ps1", StringComparison.OrdinalIgnoreCase) == true)
            {
                arr.RemoveAt(i);
            }
        }

        arr.Add(new JsonObject
        {
            ["matcher"] = "",
            ["hooks"] = new JsonArray
            {
                new JsonObject
                {
                    ["type"] = "command",
                    ["command"] = commandLine,
                    ["timeout"] = 310
                }
            }
        });
    }

    // -------------------------------------------------------------------------
    // Session Listing & Detail Readers (Claude / Codex / OpenCode / Hermes)
    // -------------------------------------------------------------------------

    private object BuildListPayload()
    {
        var harnesses = DetectInstalledHarnesses();
        var sessions = new List<AgentSessionSummary>();
        try { sessions.AddRange(ReadAntigravitySessions()); } catch (Exception ex) { _log.Warn($"[AgentHarness] Antigravity scan: {ex.Message}"); }
        try { sessions.AddRange(ReadClaudeSessions()); } catch (Exception ex) { _log.Warn($"[AgentHarness] Claude scan: {ex.Message}"); }
        try { sessions.AddRange(ReadCodexSessions()); } catch (Exception ex) { _log.Warn($"[AgentHarness] Codex scan: {ex.Message}"); }
        try { sessions.AddRange(ReadOpenCodeSessions()); } catch (Exception ex) { _log.Warn($"[AgentHarness] OpenCode scan: {ex.Message}"); }
        try { sessions.AddRange(ReadHermesSessions()); } catch (Exception ex) { _log.Warn($"[AgentHarness] Hermes scan: {ex.Message}"); }

        // Overlay active Osmium-launched runs & pending approvals
        foreach (var run in _activeRuns.Values)
        {
            var match = sessions.FirstOrDefault(s =>
                string.Equals(s.Harness, run.Harness, StringComparison.OrdinalIgnoreCase) &&
                string.Equals(s.SessionId, run.SessionId, StringComparison.OrdinalIgnoreCase));
            if (match != null)
            {
                if (run.IsRunning)
                {
                    match.Status = run.Status;
                    match.CurrentActivity = run.CurrentActivity;
                    match.UpdatedAtMs = Math.Max(match.UpdatedAtMs, run.LastUpdateMs);
                }
            }
            else
            {
                sessions.Add(new AgentSessionSummary
                {
                    Harness = run.Harness,
                    SessionId = run.SessionId,
                    Title = Truncate(run.Prompt, 64),
                    Cwd = run.Cwd,
                    Model = run.Harness,
                    Status = run.Status,
                    CurrentActivity = run.CurrentActivity,
                    UpdatedAtMs = run.LastUpdateMs,
                    MessageCount = run.Events.Count
                });
            }
        }

        // Prune approvals older than 6 minutes
        long nowMs = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
        var approvals = new List<object>();
        foreach (var p in _pendingApprovals.Values.OrderByDescending(x => x.CreatedAtMs))
        {
            if (nowMs - p.CreatedAtMs > 360_000)
            {
                _pendingApprovals.TryRemove(p.RequestId, out _);
                continue;
            }
            var s = sessions.FirstOrDefault(x =>
                string.Equals(x.SessionId, p.SessionId, StringComparison.OrdinalIgnoreCase));
            if (s != null)
            {
                s.Status = p.Kind == "question" ? "waiting_question" : "waiting_approval";
                s.CurrentActivity = p.Title;
                s.PendingApprovalCount++;
            }
            approvals.Add(new
            {
                requestId = p.RequestId,
                harness = p.Harness,
                sessionId = p.SessionId,
                kind = p.Kind,
                toolName = p.ToolName,
                title = p.Title,
                detail = p.Detail,
                options = p.Options,
                createdAtMs = p.CreatedAtMs
            });
        }

        var ordered = sessions
            .OrderByDescending(s => s.PendingApprovalCount > 0 ? 1 : 0)
            .ThenByDescending(s => s.Status is "running" or "reasoning" or "tool_call" ? 1 : 0)
            .ThenByDescending(s => s.UpdatedAtMs)
            .Take(24)
            .Select(s => new
            {
                harness = s.Harness,
                sessionId = s.SessionId,
                title = s.Title,
                cwd = s.Cwd,
                model = s.Model,
                status = s.Status,
                currentActivity = s.CurrentActivity,
                updatedAtMs = s.UpdatedAtMs,
                messageCount = s.MessageCount,
                pendingApprovalCount = s.PendingApprovalCount
            })
            .ToList();

        return new
        {
            ok = true,
            hostName = Environment.MachineName,
            bridgePort = _bridgePort,
            claudeHooksInstalled = IsClaudeHooksInstalled(),
            harnesses,
            pendingApprovals = approvals,
            sessions = ordered
        };
    }

    private object BuildDetailPayload(string harness, string sessionId)
    {
        var events = new List<AgentTimelineEvent>();
        string title = sessionId;
        string cwd = string.Empty;
        string model = string.Empty;
        string status = "idle";
        string currentActivity = string.Empty;

        switch (harness)
        {
            case "antigravity":
                ReadAntigravityDetail(sessionId, events, ref title, ref cwd, ref model, ref status, ref currentActivity);
                break;
            case "claude":
                ReadClaudeDetail(sessionId, events, ref title, ref cwd, ref model, ref status, ref currentActivity);
                break;
            case "codex":
                ReadCodexDetail(sessionId, events, ref title, ref cwd, ref model, ref status, ref currentActivity);
                break;
            case "opencode":
                ReadOpenCodeDetail(sessionId, events, ref title, ref cwd, ref model, ref status, ref currentActivity);
                break;
            case "hermes":
                ReadHermesDetail(sessionId, events, ref title, ref cwd, ref model, ref status, ref currentActivity);
                break;
        }

        // Merge in-memory live CLI run events if present
        string runKey = $"{harness}:{sessionId}";
        if (_activeRuns.TryGetValue(runKey, out var run))
        {
            if (run.IsRunning)
            {
                status = run.Status;
                currentActivity = run.CurrentActivity;
            }
            lock (run.Events)
            {
                foreach (var ev in run.Events.TakeLast(12))
                {
                    events.Add(ev);
                }
            }
        }

        var pending = _pendingApprovals.Values
            .Where(p => string.IsNullOrEmpty(sessionId) ||
                        string.Equals(p.SessionId, sessionId, StringComparison.OrdinalIgnoreCase) ||
                        string.Equals(p.Harness, harness, StringComparison.OrdinalIgnoreCase))
            .OrderByDescending(p => p.CreatedAtMs)
            .Select(p => new
            {
                requestId = p.RequestId,
                harness = p.Harness,
                sessionId = p.SessionId,
                kind = p.Kind,
                toolName = p.ToolName,
                title = p.Title,
                detail = p.Detail,
                options = p.Options,
                createdAtMs = p.CreatedAtMs
            })
            .ToList();

        if (pending.Count > 0)
        {
            status = "waiting_approval";
        }

        var trimmed = events
            .TakeLast(24)
            .Select(e => new
            {
                role = e.Role,
                title = Truncate(e.Title, 90),
                content = Truncate(e.Content, 700),
                toolName = e.ToolName,
                timestampMs = e.TimestampMs
            })
            .ToList();

        return new
        {
            ok = true,
            harness,
            sessionId,
            title = Truncate(title, 80),
            cwd,
            model,
            status,
            currentActivity = Truncate(currentActivity, 140),
            pendingApprovals = pending,
            events = trimmed
        };
    }

    // -------------------------------------------------------------------------
    // Antigravity (~/.gemini/antigravity/brain/<id>/.system_generated/logs/transcript.jsonl)
    // -------------------------------------------------------------------------

    private List<AgentSessionSummary> ReadAntigravitySessions()
    {
        var result = new List<AgentSessionSummary>();
        string brainRoot = Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.UserProfile),
            ".gemini", "antigravity", "brain");
        if (!Directory.Exists(brainRoot)) return result;

        var candidates = new List<(string ConvId, FileInfo Transcript)>();
        foreach (string dir in Directory.EnumerateDirectories(brainRoot))
        {
            string convId = Path.GetFileName(dir);
            if (string.IsNullOrWhiteSpace(convId) || convId.StartsWith("temp", StringComparison.OrdinalIgnoreCase))
                continue;
            string tp = Path.Combine(dir, ".system_generated", "logs", "transcript.jsonl");
            if (File.Exists(tp))
            {
                candidates.Add((convId, new FileInfo(tp)));
            }
        }

        long nowMs = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
        foreach (var (convId, fi) in candidates.OrderByDescending(c => c.Transcript.LastWriteTimeUtc).Take(12))
        {
            string title = string.Empty;
            string model = "Antigravity";
            string status = "idle";
            string activity = string.Empty;
            int msgCount = 0;
            bool lastStepRunning = false;
            string lastKind = string.Empty;

            // Read head lines for first user request title
            foreach (string hline in ReadHeadLines(fi.FullName, 8))
            {
                if (string.IsNullOrWhiteSpace(hline) || hline[0] != '{') continue;
                try
                {
                    using var doc = JsonDocument.Parse(hline);
                    var r = doc.RootElement;
                    if (GetStr(r, "source") == "USER_EXPLICIT" && GetStr(r, "type") == "USER_INPUT")
                    {
                        string c = GetStr(r, "content");
                        if (!string.IsNullOrWhiteSpace(c))
                        {
                            title = c;
                            break;
                        }
                    }
                }
                catch { }
            }

            long mtimeMs = new DateTimeOffset(fi.LastWriteTimeUtc).ToUnixTimeMilliseconds();
            foreach (string line in ReadTailLines(fi.FullName, 96 * 1024))
            {
                if (string.IsNullOrWhiteSpace(line) || line[0] != '{') continue;
                try
                {
                    using var doc = JsonDocument.Parse(line);
                    var r = doc.RootElement;
                    string src = GetStr(r, "source");
                    string type = GetStr(r, "type");
                    string st = GetStr(r, "status");
                    string m = GetStr(r, "model");
                    if (!string.IsNullOrWhiteSpace(m)) model = m;

                    if (src == "USER_EXPLICIT" && type == "USER_INPUT")
                    {
                        msgCount++;
                        string ut = GetStr(r, "content");
                        if (string.IsNullOrWhiteSpace(title) && !string.IsNullOrWhiteSpace(ut)) title = ut;
                        lastStepRunning = false;
                    }
                    else if (src == "MODEL")
                    {
                        msgCount++;
                        lastStepRunning = string.Equals(st, "RUNNING", StringComparison.OrdinalIgnoreCase);
                        string thinking = GetStr(r, "thinking");
                        string content = GetStr(r, "content");
                        string firstTool = string.Empty;
                        if (r.TryGetProperty("tool_calls", out var tcs) && tcs.ValueKind == JsonValueKind.Array)
                        {
                            foreach (var tc in tcs.EnumerateArray())
                            {
                                string tn = GetStr(tc, "name");
                                if (!string.IsNullOrWhiteSpace(tn)) firstTool = tn;
                            }
                        }

                        if (!string.IsNullOrWhiteSpace(firstTool))
                        {
                            lastKind = "tool_call";
                            activity = $"调用工具: {firstTool}";
                        }
                        else if (!string.IsNullOrWhiteSpace(content))
                        {
                            lastKind = "running";
                            activity = Truncate(content, 100);
                        }
                        else if (!string.IsNullOrWhiteSpace(thinking))
                        {
                            lastKind = "reasoning";
                            activity = "思考: " + Truncate(thinking, 90);
                        }
                    }
                }
                catch { }
            }

            if ((lastStepRunning && nowMs - mtimeMs < 180_000) || nowMs - mtimeMs < 20_000)
            {
                status = string.IsNullOrEmpty(lastKind) ? "running" : lastKind;
            }

            result.Add(new AgentSessionSummary
            {
                Harness = "antigravity",
                SessionId = convId,
                Title = Truncate(FirstNonEmpty(title, convId), 64),
                Cwd = string.Empty,
                Model = model,
                Status = status,
                CurrentActivity = Truncate(activity, 110),
                UpdatedAtMs = mtimeMs,
                MessageCount = msgCount
            });
        }
        return result;
    }

    private void ReadAntigravityDetail(
        string sessionId, List<AgentTimelineEvent> events,
        ref string title, ref string cwd, ref string model, ref string status, ref string activity)
    {
        string tp = Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.UserProfile),
            ".gemini", "antigravity", "brain", sessionId, ".system_generated", "logs", "transcript.jsonl");
        if (!File.Exists(tp)) return;

        var fi = new FileInfo(tp);
        long mtimeMs = new DateTimeOffset(fi.LastWriteTimeUtc).ToUnixTimeMilliseconds();
        model = "Antigravity";
        bool lastRunning = false;

        foreach (string line in ReadTailLines(tp, 192 * 1024))
        {
            if (string.IsNullOrWhiteSpace(line) || line[0] != '{') continue;
            try
            {
                using var doc = JsonDocument.Parse(line);
                var r = doc.RootElement;
                string src = GetStr(r, "source");
                string type = GetStr(r, "type");
                string st = GetStr(r, "status");
                long ts = ParseTimestampMs(GetStr(r, "created_at"), mtimeMs);
                string m = GetStr(r, "model");
                if (!string.IsNullOrWhiteSpace(m)) model = m;

                if (src == "USER_EXPLICIT" && type == "USER_INPUT")
                {
                    string ut = GetStr(r, "content");
                    if (!string.IsNullOrWhiteSpace(ut))
                    {
                        if (title == sessionId) title = ut;
                        events.Add(new AgentTimelineEvent("user", "你", ut, string.Empty, ts));
                    }
                    lastRunning = false;
                }
                else if (src == "MODEL")
                {
                    lastRunning = string.Equals(st, "RUNNING", StringComparison.OrdinalIgnoreCase);
                    string thinking = GetStr(r, "thinking");
                    if (!string.IsNullOrWhiteSpace(thinking))
                    {
                        events.Add(new AgentTimelineEvent("reasoning", "Antigravity 思考", thinking, string.Empty, ts));
                        activity = "思考: " + Truncate(thinking, 90);
                    }
                    if (r.TryGetProperty("tool_calls", out var tcs) && tcs.ValueKind == JsonValueKind.Array)
                    {
                        foreach (var tc in tcs.EnumerateArray())
                        {
                            string tn = FirstNonEmpty(GetStr(tc, "name"), "Tool");
                            string args = tc.TryGetProperty("args", out var aEl) ? aEl.GetRawText() : string.Empty;
                            events.Add(new AgentTimelineEvent("tool_call", $"调用 {tn}", args, tn, ts));
                            activity = $"调用工具: {tn}";
                        }
                    }
                    string content = GetStr(r, "content");
                    if (!string.IsNullOrWhiteSpace(content))
                    {
                        events.Add(new AgentTimelineEvent("assistant", "Antigravity", content, string.Empty, ts));
                        activity = Truncate(content, 100);
                    }
                }
            }
            catch { }
        }

        if ((lastRunning && DateTimeOffset.UtcNow.ToUnixTimeMilliseconds() - mtimeMs < 180_000) ||
            DateTimeOffset.UtcNow.ToUnixTimeMilliseconds() - mtimeMs < 20_000)
        {
            status = events.LastOrDefault()?.Role switch
            {
                "tool_call" => "tool_call",
                "reasoning" => "reasoning",
                _ => "running"
            };
        }
    }

    // -------------------------------------------------------------------------
    // Claude Code (~/.claude/projects/**/*.jsonl)
    // -------------------------------------------------------------------------

    private List<AgentSessionSummary> ReadClaudeSessions()
    {
        var result = new List<AgentSessionSummary>();
        string root = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), ".claude", "projects");
        if (!Directory.Exists(root)) return result;

        var files = Directory.EnumerateFiles(root, "*.jsonl", SearchOption.AllDirectories)
            .Select(p => new FileInfo(p))
            .OrderByDescending(f => f.LastWriteTimeUtc)
            .Take(12)
            .ToList();

        long nowMs = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
        foreach (var fi in files)
        {
            string sessionId = Path.GetFileNameWithoutExtension(fi.Name);
            string title = string.Empty;
            string cwd = DecodeClaudeProjectSlug(fi.Directory?.Name ?? string.Empty);
            string model = "Claude Code";
            string status = "idle";
            string activity = string.Empty;
            int msgCount = 0;

            var lines = ReadTailLines(fi.FullName, 96 * 1024);
            long mtimeMs = new DateTimeOffset(fi.LastWriteTimeUtc).ToUnixTimeMilliseconds();
            string lastRole = string.Empty;
            string lastTool = string.Empty;
            bool hasOpenTool = false;

            foreach (string line in lines)
            {
                if (string.IsNullOrWhiteSpace(line) || line[0] != '{') continue;
                try
                {
                    using var doc = JsonDocument.Parse(line);
                    var r = doc.RootElement;
                    string type = GetStr(r, "type");
                    string c = GetStr(r, "cwd");
                    if (!string.IsNullOrWhiteSpace(c)) cwd = c;

                    if (type == "custom-title") title = FirstNonEmpty(GetStr(r, "customTitle"), title);
                    else if (type == "agent-name" && string.IsNullOrWhiteSpace(title)) title = GetStr(r, "agentName");
                    else if (type == "last-prompt" && string.IsNullOrWhiteSpace(title)) title = GetStr(r, "lastPrompt");
                    else if (type == "assistant" && r.TryGetProperty("message", out var msg))
                    {
                        msgCount++;
                        lastRole = "assistant";
                        string m = GetStr(msg, "model");
                        if (!string.IsNullOrWhiteSpace(m)) model = m;
                        if (msg.TryGetProperty("content", out var content) && content.ValueKind == JsonValueKind.Array)
                        {
                            foreach (var item in content.EnumerateArray())
                            {
                                string ct = GetStr(item, "type");
                                if (ct == "thinking")
                                {
                                    string th = GetStr(item, "thinking");
                                    if (!string.IsNullOrWhiteSpace(th)) activity = "思考: " + Truncate(th, 90);
                                }
                                else if (ct == "tool_use")
                                {
                                    lastTool = GetStr(item, "name");
                                    hasOpenTool = true;
                                    activity = $"调用工具: {lastTool}";
                                }
                                else if (ct == "text")
                                {
                                    string tx = GetStr(item, "text");
                                    if (!string.IsNullOrWhiteSpace(tx))
                                    {
                                        hasOpenTool = false;
                                        activity = Truncate(tx, 100);
                                    }
                                }
                            }
                        }
                    }
                    else if (type == "user")
                    {
                        msgCount++;
                        lastRole = "user";
                        hasOpenTool = false;
                        if (string.IsNullOrWhiteSpace(title) && r.TryGetProperty("message", out var umsg))
                        {
                            string ut = ExtractMessageText(umsg);
                            if (!string.IsNullOrWhiteSpace(ut)) title = ut;
                        }
                    }
                }
                catch { }
            }

            if (nowMs - mtimeMs < 18_000)
            {
                status = hasOpenTool
                    ? (string.Equals(lastTool, "AskUserQuestion", StringComparison.OrdinalIgnoreCase) ? "waiting_question" : "tool_call")
                    : (lastRole == "user" ? "reasoning" : "running");
            }
            else if (hasOpenTool && string.Equals(lastTool, "AskUserQuestion", StringComparison.OrdinalIgnoreCase) && nowMs - mtimeMs < 600_000)
            {
                status = "waiting_question";
            }

            result.Add(new AgentSessionSummary
            {
                Harness = "claude",
                SessionId = sessionId,
                Title = Truncate(FirstNonEmpty(title, Path.GetFileName(cwd), sessionId), 64),
                Cwd = cwd,
                Model = model,
                Status = status,
                CurrentActivity = Truncate(activity, 110),
                UpdatedAtMs = mtimeMs,
                MessageCount = msgCount
            });
        }
        return result;
    }

    private void ReadClaudeDetail(
        string sessionId, List<AgentTimelineEvent> events,
        ref string title, ref string cwd, ref string model, ref string status, ref string activity)
    {
        string root = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), ".claude", "projects");
        if (!Directory.Exists(root)) return;
        string? file = Directory.EnumerateFiles(root, $"{sessionId}.jsonl", SearchOption.AllDirectories).FirstOrDefault();
        if (file == null) return;

        var fi = new FileInfo(file);
        long mtimeMs = new DateTimeOffset(fi.LastWriteTimeUtc).ToUnixTimeMilliseconds();
        cwd = DecodeClaudeProjectSlug(fi.Directory?.Name ?? string.Empty);

        foreach (string line in ReadTailLines(file, 192 * 1024))
        {
            if (string.IsNullOrWhiteSpace(line) || line[0] != '{') continue;
            try
            {
                using var doc = JsonDocument.Parse(line);
                var r = doc.RootElement;
                string type = GetStr(r, "type");
                long ts = ParseTimestampMs(GetStr(r, "timestamp"), mtimeMs);
                string c = GetStr(r, "cwd");
                if (!string.IsNullOrWhiteSpace(c)) cwd = c;

                if (type == "custom-title") title = FirstNonEmpty(GetStr(r, "customTitle"), title);
                else if (type == "assistant" && r.TryGetProperty("message", out var msg))
                {
                    string m = GetStr(msg, "model");
                    if (!string.IsNullOrWhiteSpace(m)) model = m;
                    if (msg.TryGetProperty("content", out var content) && content.ValueKind == JsonValueKind.Array)
                    {
                        foreach (var item in content.EnumerateArray())
                        {
                            string ct = GetStr(item, "type");
                            if (ct == "thinking")
                            {
                                string th = GetStr(item, "thinking");
                                if (!string.IsNullOrWhiteSpace(th))
                                {
                                    events.Add(new AgentTimelineEvent("reasoning", "思考过程", th, string.Empty, ts));
                                    activity = "思考: " + Truncate(th, 90);
                                }
                            }
                            else if (ct == "tool_use")
                            {
                                string tn = GetStr(item, "name");
                                string inp = item.TryGetProperty("input", out var inpEl) ? inpEl.GetRawText() : string.Empty;
                                string role = string.Equals(tn, "AskUserQuestion", StringComparison.OrdinalIgnoreCase) ? "question" : "tool_call";
                                events.Add(new AgentTimelineEvent(role, $"调用 {tn}", inp, tn, ts));
                                activity = $"调用工具: {tn}";
                            }
                            else if (ct == "text")
                            {
                                string tx = GetStr(item, "text");
                                if (!string.IsNullOrWhiteSpace(tx))
                                {
                                    events.Add(new AgentTimelineEvent("assistant", "Claude", tx, string.Empty, ts));
                                    activity = Truncate(tx, 100);
                                }
                            }
                        }
                    }
                }
                else if (type == "user" && r.TryGetProperty("message", out var umsg))
                {
                    string ut = ExtractMessageText(umsg);
                    if (!string.IsNullOrWhiteSpace(ut))
                    {
                        events.Add(new AgentTimelineEvent("user", "你", ut, string.Empty, ts));
                    }
                }
            }
            catch { }
        }

        if (DateTimeOffset.UtcNow.ToUnixTimeMilliseconds() - mtimeMs < 18_000)
        {
            status = events.LastOrDefault()?.Role switch
            {
                "tool_call" => "tool_call",
                "reasoning" => "reasoning",
                "question" => "waiting_question",
                _ => "running"
            };
        }
    }

    // -------------------------------------------------------------------------
    // Codex (~/.codex/sessions/**/*.jsonl)
    // -------------------------------------------------------------------------

    private List<AgentSessionSummary> ReadCodexSessions()
    {
        var result = new List<AgentSessionSummary>();
        string root = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), ".codex", "sessions");
        if (!Directory.Exists(root)) return result;

        var files = Directory.EnumerateFiles(root, "*.jsonl", SearchOption.AllDirectories)
            .Select(p => new FileInfo(p))
            .OrderByDescending(f => f.LastWriteTimeUtc)
            .Take(12)
            .ToList();

        long nowMs = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
        foreach (var fi in files)
        {
            string sessionId = Path.GetFileNameWithoutExtension(fi.Name);
            string title = string.Empty;
            string cwd = string.Empty;
            string model = "Codex";
            string status = "idle";
            string activity = string.Empty;
            int msgCount = 0;
            bool taskActive = false;
            string activeKind = string.Empty;

            // Read head 2 lines for session_meta
            foreach (string hline in ReadHeadLines(fi.FullName, 3))
            {
                ParseCodexMetaLine(hline, ref sessionId, ref cwd, ref model);
            }

            long mtimeMs = new DateTimeOffset(fi.LastWriteTimeUtc).ToUnixTimeMilliseconds();
            foreach (string line in ReadTailLines(fi.FullName, 96 * 1024))
            {
                if (string.IsNullOrWhiteSpace(line) || line[0] != '{') continue;
                try
                {
                    using var doc = JsonDocument.Parse(line);
                    var r = doc.RootElement;
                    string type = GetStr(r, "type");
                    if (!r.TryGetProperty("payload", out var p) || p.ValueKind != JsonValueKind.Object) continue;

                    if (type == "turn_context")
                    {
                        string c = GetStr(p, "cwd");
                        if (!string.IsNullOrWhiteSpace(c)) cwd = c;
                    }
                    else if (type == "event_msg")
                    {
                        string pt = GetStr(p, "type");
                        if (pt == "thread_settings_applied" && p.TryGetProperty("thread_settings", out var ts))
                        {
                            model = FirstNonEmpty(GetStr(ts, "model"), model);
                        }
                        else if (pt == "task_started")
                        {
                            taskActive = true;
                            activeKind = "running";
                        }
                        else if (pt == "task_complete")
                        {
                            taskActive = false;
                        }
                        else if (pt == "item_completed" && p.TryGetProperty("item", out var item))
                        {
                            string it = GetStr(item, "type");
                            msgCount++;
                            if (it == "UserMessage")
                            {
                                string ut = ExtractCodexItemText(item);
                                if (!string.IsNullOrWhiteSpace(ut) && string.IsNullOrWhiteSpace(title)) title = ut;
                            }
                            else if (it == "Reasoning")
                            {
                                activeKind = "reasoning";
                                string rt = ExtractCodexItemText(item);
                                if (!string.IsNullOrWhiteSpace(rt)) activity = "推理: " + Truncate(rt, 90);
                            }
                            else if (it == "CommandExecution")
                            {
                                activeKind = "tool_call";
                                string cmd = FirstNonEmpty(GetStr(item, "command"), GetStr(item, "name"), "Shell");
                                activity = "执行命令: " + Truncate(cmd, 90);
                            }
                            else if (it == "AgentMessage")
                            {
                                string at = ExtractCodexItemText(item);
                                if (!string.IsNullOrWhiteSpace(at)) activity = Truncate(at, 100);
                            }
                        }
                    }
                    else if (type == "response_item")
                    {
                        string pt = GetStr(p, "type");
                        if (pt == "function_call" || pt == "custom_tool_call")
                        {
                            msgCount++;
                            activeKind = "tool_call";
                            string fn = FirstNonEmpty(GetStr(p, "name"), "Tool");
                            activity = $"调用工具: {fn}";
                        }
                        else if (pt == "reasoning")
                        {
                            activeKind = "reasoning";
                            string rt = ExtractCodexItemText(p);
                            if (!string.IsNullOrWhiteSpace(rt)) activity = "推理: " + Truncate(rt, 90);
                        }
                        else if (pt == "message")
                        {
                            msgCount++;
                            string role = GetStr(p, "role");
                            string mt = ExtractCodexItemText(p);
                            if (role == "user" && !string.IsNullOrWhiteSpace(mt) && string.IsNullOrWhiteSpace(title))
                                title = mt;
                            else if (role == "assistant" && !string.IsNullOrWhiteSpace(mt))
                                activity = Truncate(mt, 100);
                        }
                    }
                }
                catch { }
            }

            if ((taskActive && nowMs - mtimeMs < 120_000) || nowMs - mtimeMs < 15_000)
            {
                status = string.IsNullOrEmpty(activeKind) ? "running" : activeKind;
            }

            result.Add(new AgentSessionSummary
            {
                Harness = "codex",
                SessionId = sessionId,
                Title = Truncate(FirstNonEmpty(title, Path.GetFileName(cwd), sessionId), 64),
                Cwd = cwd,
                Model = model,
                Status = status,
                CurrentActivity = Truncate(activity, 110),
                UpdatedAtMs = mtimeMs,
                MessageCount = msgCount
            });
        }
        return result;
    }

    private void ReadCodexDetail(
        string sessionId, List<AgentTimelineEvent> events,
        ref string title, ref string cwd, ref string model, ref string status, ref string activity)
    {
        string root = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), ".codex", "sessions");
        if (!Directory.Exists(root)) return;

        string? file = Directory.EnumerateFiles(root, $"*{sessionId}*.jsonl", SearchOption.AllDirectories)
            .OrderByDescending(File.GetLastWriteTimeUtc)
            .FirstOrDefault();
        if (file == null) return;

        var fi = new FileInfo(file);
        long mtimeMs = new DateTimeOffset(fi.LastWriteTimeUtc).ToUnixTimeMilliseconds();
        string sid = sessionId;
        foreach (string hline in ReadHeadLines(file, 3))
        {
            ParseCodexMetaLine(hline, ref sid, ref cwd, ref model);
        }

        bool taskActive = false;
        foreach (string line in ReadTailLines(file, 192 * 1024))
        {
            if (string.IsNullOrWhiteSpace(line) || line[0] != '{') continue;
            try
            {
                using var doc = JsonDocument.Parse(line);
                var r = doc.RootElement;
                string type = GetStr(r, "type");
                long ts = ParseTimestampMs(GetStr(r, "timestamp"), mtimeMs);
                if (!r.TryGetProperty("payload", out var p) || p.ValueKind != JsonValueKind.Object) continue;

                if (type == "turn_context")
                {
                    cwd = FirstNonEmpty(GetStr(p, "cwd"), cwd);
                }
                else if (type == "event_msg")
                {
                    string pt = GetStr(p, "type");
                    if (pt == "task_started") taskActive = true;
                    else if (pt == "task_complete") taskActive = false;
                    else if (pt == "item_completed" && p.TryGetProperty("item", out var item))
                    {
                        string it = GetStr(item, "type");
                        if (it == "UserMessage")
                        {
                            string ut = ExtractCodexItemText(item);
                            if (!string.IsNullOrWhiteSpace(ut))
                            {
                                if (title == sessionId) title = ut;
                                events.Add(new AgentTimelineEvent("user", "你", ut, string.Empty, ts));
                            }
                        }
                        else if (it == "Reasoning")
                        {
                            string rt = ExtractCodexItemText(item);
                            if (!string.IsNullOrWhiteSpace(rt))
                                events.Add(new AgentTimelineEvent("reasoning", "Codex 推理", rt, string.Empty, ts));
                        }
                        else if (it == "CommandExecution")
                        {
                            string cmd = FirstNonEmpty(GetStr(item, "command"), "Shell");
                            string outStr = FirstNonEmpty(GetStr(item, "aggregated_output"), GetStr(item, "output"));
                            events.Add(new AgentTimelineEvent("tool_call", $"命令: {Truncate(cmd, 60)}",
                                string.IsNullOrWhiteSpace(outStr) ? cmd : $"{cmd}\n{outStr}", "shell", ts));
                            activity = "执行命令: " + Truncate(cmd, 80);
                        }
                        else if (it == "AgentMessage")
                        {
                            string at = ExtractCodexItemText(item);
                            if (!string.IsNullOrWhiteSpace(at))
                            {
                                events.Add(new AgentTimelineEvent("assistant", "Codex", at, string.Empty, ts));
                                activity = Truncate(at, 100);
                            }
                        }
                    }
                }
                else if (type == "response_item")
                {
                    string pt = GetStr(p, "type");
                    if (pt == "function_call" || pt == "custom_tool_call")
                    {
                        string fn = FirstNonEmpty(GetStr(p, "name"), "Tool");
                        string args = FirstNonEmpty(GetStr(p, "arguments"), GetStr(p, "input"));
                        events.Add(new AgentTimelineEvent("tool_call", $"调用 {fn}", args, fn, ts));
                        activity = $"调用工具: {fn}";
                    }
                    else if (pt == "function_call_output" || pt == "custom_tool_call_output")
                    {
                        string outText = GetStr(p, "output");
                        if (!string.IsNullOrWhiteSpace(outText))
                            events.Add(new AgentTimelineEvent("tool_result", "工具结果", outText, string.Empty, ts));
                    }
                    else if (pt == "message")
                    {
                        string role = GetStr(p, "role");
                        string mt = ExtractCodexItemText(p);
                        if (!string.IsNullOrWhiteSpace(mt))
                        {
                            if (role == "user")
                            {
                                if (title == sessionId) title = mt;
                                events.Add(new AgentTimelineEvent("user", "你", mt, string.Empty, ts));
                            }
                            else if (role == "assistant")
                            {
                                events.Add(new AgentTimelineEvent("assistant", "Codex", mt, string.Empty, ts));
                                activity = Truncate(mt, 100);
                            }
                        }
                    }
                }
            }
            catch { }
        }

        if ((taskActive && DateTimeOffset.UtcNow.ToUnixTimeMilliseconds() - mtimeMs < 120_000) ||
            DateTimeOffset.UtcNow.ToUnixTimeMilliseconds() - mtimeMs < 15_000)
        {
            status = events.LastOrDefault()?.Role switch
            {
                "tool_call" => "tool_call",
                "reasoning" => "reasoning",
                _ => "running"
            };
        }
    }

    // -------------------------------------------------------------------------
    // OpenCode (~/.local/share/opencode/opencode.db via built-in winsqlite3.dll)
    // -------------------------------------------------------------------------

    private List<AgentSessionSummary> ReadOpenCodeSessions()
    {
        var result = new List<AgentSessionSummary>();
        string dbPath = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile),
            ".local", "share", "opencode", "opencode.db");
        if (!File.Exists(dbPath)) return result;

        using var db = WinSqliteReader.TryOpenReadOnly(dbPath);
        if (db == null) return result;

        var rows = db.Query(
            "SELECT id, directory, title, time_updated FROM session ORDER BY time_updated DESC LIMIT 10");
        long nowMs = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
        foreach (var row in rows)
        {
            string sid = row[0] ?? string.Empty;
            if (string.IsNullOrWhiteSpace(sid)) continue;
            string dir = row[1] ?? string.Empty;
            string title = FirstNonEmpty(row[2], Path.GetFileName(dir), sid);
            long updatedMs = long.TryParse(row[3], out var ts) ? ts : 0;

            string activity = string.Empty;
            string status = "idle";
            var latestParts = db.Query(
                "SELECT data FROM part WHERE session_id = ? ORDER BY time_updated DESC LIMIT 1", sid);
            if (latestParts.Count > 0 && !string.IsNullOrWhiteSpace(latestParts[0][0]))
            {
                ParseOpenCodePartSummary(latestParts[0][0]!, nowMs - updatedMs < 20_000, ref status, ref activity);
            }

            result.Add(new AgentSessionSummary
            {
                Harness = "opencode",
                SessionId = sid,
                Title = Truncate(title, 64),
                Cwd = dir,
                Model = "OpenCode",
                Status = status,
                CurrentActivity = Truncate(activity, 110),
                UpdatedAtMs = updatedMs,
                MessageCount = 0
            });
        }
        return result;
    }

    private void ReadOpenCodeDetail(
        string sessionId, List<AgentTimelineEvent> events,
        ref string title, ref string cwd, ref string model, ref string status, ref string activity)
    {
        string dbPath = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile),
            ".local", "share", "opencode", "opencode.db");
        if (!File.Exists(dbPath)) return;

        using var db = WinSqliteReader.TryOpenReadOnly(dbPath);
        if (db == null) return;

        var sRows = db.Query("SELECT title, directory, time_updated FROM session WHERE id = ? LIMIT 1", sessionId);
        long updatedMs = 0;
        if (sRows.Count > 0)
        {
            title = FirstNonEmpty(sRows[0][0], title);
            cwd = sRows[0][1] ?? string.Empty;
            long.TryParse(sRows[0][2], out updatedMs);
        }
        model = "OpenCode";

        var partRows = db.Query(
            "SELECT data, time_created FROM part WHERE session_id = ? ORDER BY time_created DESC LIMIT 24",
            sessionId);
        partRows.Reverse();

        foreach (var row in partRows)
        {
            string raw = row[0] ?? string.Empty;
            long ts = long.TryParse(row[1], out var v) ? v : updatedMs;
            if (string.IsNullOrWhiteSpace(raw) || raw[0] != '{') continue;
            try
            {
                using var doc = JsonDocument.Parse(raw);
                var r = doc.RootElement;
                string pt = GetStr(r, "type");
                if (pt == "text")
                {
                    string tx = GetStr(r, "text");
                    if (!string.IsNullOrWhiteSpace(tx))
                    {
                        events.Add(new AgentTimelineEvent("assistant", "消息", tx, string.Empty, ts));
                        activity = Truncate(tx, 100);
                    }
                }
                else if (pt == "reasoning")
                {
                    string tx = FirstNonEmpty(GetStr(r, "text"), GetStr(r, "reasoning"));
                    if (!string.IsNullOrWhiteSpace(tx))
                    {
                        events.Add(new AgentTimelineEvent("reasoning", "推理过程", tx, string.Empty, ts));
                        activity = "推理: " + Truncate(tx, 90);
                    }
                }
                else if (pt == "tool" || pt == "tool-invocation")
                {
                    string tn = FirstNonEmpty(GetStr(r, "tool"), GetStr(r, "toolName"), "Tool");
                    string stateText = r.TryGetProperty("state", out var st) ? st.GetRawText() : raw;
                    events.Add(new AgentTimelineEvent("tool_call", $"调用 {tn}", stateText, tn, ts));
                    activity = $"调用工具: {tn}";
                }
            }
            catch { }
        }

        if (DateTimeOffset.UtcNow.ToUnixTimeMilliseconds() - updatedMs < 20_000)
        {
            status = events.LastOrDefault()?.Role switch
            {
                "tool_call" => "tool_call",
                "reasoning" => "reasoning",
                _ => "running"
            };
        }
    }

    // -------------------------------------------------------------------------
    // Hermes (%LOCALAPPDATA%\hermes\state.db via built-in winsqlite3.dll)
    // -------------------------------------------------------------------------

    private List<AgentSessionSummary> ReadHermesSessions()
    {
        var result = new List<AgentSessionSummary>();
        string dbPath = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
            "hermes", "state.db");
        if (!File.Exists(dbPath)) return result;

        using var db = WinSqliteReader.TryOpenReadOnly(dbPath);
        if (db == null) return result;

        var rows = db.Query(
            "SELECT id, title, model, cwd, started_at, ended_at, last_activity_at, last_activity_description, message_count " +
            "FROM sessions WHERE COALESCE(archived, 0) = 0 ORDER BY COALESCE(last_activity_at, started_at) DESC LIMIT 10");
        long nowMs = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
        foreach (var row in rows)
        {
            string sid = row[0] ?? string.Empty;
            if (string.IsNullOrWhiteSpace(sid)) continue;
            string title = FirstNonEmpty(row[1], sid);
            string model = FirstNonEmpty(row[2], "Hermes");
            string cwd = row[3] ?? string.Empty;
            double actSec = double.TryParse(row[6], System.Globalization.NumberStyles.Float,
                System.Globalization.CultureInfo.InvariantCulture, out var a)
                ? a
                : (double.TryParse(row[4], System.Globalization.NumberStyles.Float,
                    System.Globalization.CultureInfo.InvariantCulture, out var st) ? st : 0);
            long updatedMs = actSec > 1e12 ? (long)actSec : (long)(actSec * 1000.0);
            string desc = row[7] ?? string.Empty;
            int msgCount = int.TryParse(row[8], out var mc) ? mc : 0;

            string status = "idle";
            if (nowMs - updatedMs < 20_000 && string.IsNullOrWhiteSpace(row[5]))
            {
                status = desc.Contains("tool", StringComparison.OrdinalIgnoreCase)
                    ? "tool_call"
                    : (desc.Contains("reason", StringComparison.OrdinalIgnoreCase) ? "reasoning" : "running");
            }

            result.Add(new AgentSessionSummary
            {
                Harness = "hermes",
                SessionId = sid,
                Title = Truncate(title, 64),
                Cwd = cwd,
                Model = model,
                Status = status,
                CurrentActivity = Truncate(desc, 110),
                UpdatedAtMs = updatedMs,
                MessageCount = msgCount
            });
        }
        return result;
    }

    private void ReadHermesDetail(
        string sessionId, List<AgentTimelineEvent> events,
        ref string title, ref string cwd, ref string model, ref string status, ref string activity)
    {
        string dbPath = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
            "hermes", "state.db");
        if (!File.Exists(dbPath)) return;

        using var db = WinSqliteReader.TryOpenReadOnly(dbPath);
        if (db == null) return;

        var sRows = db.Query(
            "SELECT title, model, cwd, last_activity_at, last_activity_description FROM sessions WHERE id = ? LIMIT 1",
            sessionId);
        long updatedMs = 0;
        if (sRows.Count > 0)
        {
            title = FirstNonEmpty(sRows[0][0], title);
            model = FirstNonEmpty(sRows[0][1], "Hermes");
            cwd = sRows[0][2] ?? string.Empty;
            if (double.TryParse(sRows[0][3], System.Globalization.NumberStyles.Float,
                System.Globalization.CultureInfo.InvariantCulture, out var a))
            {
                updatedMs = a > 1e12 ? (long)a : (long)(a * 1000.0);
            }
            activity = sRows[0][4] ?? string.Empty;
        }

        var msgRows = db.Query(
            "SELECT role, content, tool_name, reasoning, reasoning_content, timestamp FROM messages " +
            "WHERE session_id = ? ORDER BY id DESC LIMIT 20",
            sessionId);
        msgRows.Reverse();
        foreach (var row in msgRows)
        {
            string role = (row[0] ?? string.Empty).ToLowerInvariant();
            string content = row[1] ?? string.Empty;
            string toolName = row[2] ?? string.Empty;
            string reasoning = FirstNonEmpty(row[3], row[4]);
            double tSec = double.TryParse(row[5], System.Globalization.NumberStyles.Float,
                System.Globalization.CultureInfo.InvariantCulture, out var tv) ? tv : 0;
            long ts = tSec > 1e12 ? (long)tSec : (long)(tSec * 1000.0);

            if (!string.IsNullOrWhiteSpace(reasoning))
                events.Add(new AgentTimelineEvent("reasoning", "Hermes 推理", reasoning, string.Empty, ts));
            if (role == "tool")
                events.Add(new AgentTimelineEvent("tool_result", $"工具结果: {toolName}", content, toolName, ts));
            else if (role == "user")
                events.Add(new AgentTimelineEvent("user", "你", content, string.Empty, ts));
            else if (!string.IsNullOrWhiteSpace(content))
                events.Add(new AgentTimelineEvent("assistant", "Hermes", content, string.Empty, ts));
        }

        if (DateTimeOffset.UtcNow.ToUnixTimeMilliseconds() - updatedMs < 20_000)
        {
            status = "running";
        }
    }

    // -------------------------------------------------------------------------
    // Remote CLI Runner (Resume or Start New Session)
    // -------------------------------------------------------------------------

    private object StartPromptRun(string harness, string sessionId, string cwd, string prompt)
    {
        if (string.IsNullOrWhiteSpace(prompt))
        {
            return new { ok = false, error = "提示词不能为空" };
        }

        string effectiveCwd = !string.IsNullOrWhiteSpace(cwd) && Directory.Exists(cwd)
            ? cwd
            : Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);

        var (exe, args, displayName) = BuildCliCommand(harness, sessionId, effectiveCwd, prompt);
        if (string.IsNullOrWhiteSpace(exe))
        {
            return new { ok = false, error = $"本机未找到 {harness} 可执行程序，请确认已安装并在 PATH 中" };
        }

        string effectiveSessionId = string.IsNullOrWhiteSpace(sessionId)
            ? $"run_{DateTimeOffset.UtcNow.ToUnixTimeMilliseconds()}"
            : sessionId;
        string runKey = $"{harness}:{effectiveSessionId}";

        var run = new ActiveCliRun
        {
            Harness = harness,
            SessionId = effectiveSessionId,
            Cwd = effectiveCwd,
            Prompt = prompt,
            Status = "running",
            CurrentActivity = $"正在启动 {displayName}…",
            IsRunning = true,
            LastUpdateMs = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds()
        };
        run.AddEvent("user", "你（远程发送）", prompt, string.Empty);
        _activeRuns[runKey] = run;

        _ = Task.Run(() => ExecuteCliRunAsync(run, exe, args));

        return new
        {
            ok = true,
            harness,
            sessionId = effectiveSessionId,
            message = $"已向 {displayName} 发送请求"
        };
    }

    private async Task ExecuteCliRunAsync(ActiveCliRun run, string exe, string args)
    {
        try
        {
            var psi = new ProcessStartInfo
            {
                FileName = exe,
                Arguments = args,
                WorkingDirectory = run.Cwd,
                UseShellExecute = false,
                RedirectStandardOutput = true,
                RedirectStandardError = true,
                CreateNoWindow = true,
                StandardOutputEncoding = Encoding.UTF8,
                StandardErrorEncoding = Encoding.UTF8
            };

            using var proc = Process.Start(psi);
            if (proc == null)
            {
                run.Status = "error";
                run.CurrentActivity = "无法启动进程";
                run.IsRunning = false;
                return;
            }

            var outBuf = new StringBuilder();
            var errBuf = new StringBuilder();

            var outTask = Task.Run(async () =>
            {
                while (await proc.StandardOutput.ReadLineAsync() is { } line)
                {
                    if (string.IsNullOrWhiteSpace(line)) continue;
                    run.LastUpdateMs = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
                    if (outBuf.Length < 12000) outBuf.AppendLine(line);
                    ParseLiveOutputLine(run, line);
                }
            });

            var errTask = Task.Run(async () =>
            {
                while (await proc.StandardError.ReadLineAsync() is { } line)
                {
                    if (string.IsNullOrWhiteSpace(line)) continue;
                    run.LastUpdateMs = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
                    if (errBuf.Length < 4000) errBuf.AppendLine(line);
                }
            });

            await Task.WhenAll(outTask, errTask, proc.WaitForExitAsync(_disposeCts.Token));

            string finalOut = outBuf.ToString().Trim();
            string finalErr = errBuf.ToString().Trim();
            if (proc.ExitCode == 0)
            {
                run.Status = "idle";
                run.CurrentActivity = string.IsNullOrWhiteSpace(finalOut) ? "任务已完成" : Truncate(finalOut, 110);
                if (!string.IsNullOrWhiteSpace(finalOut) && !run.HasAssistantEvent)
                {
                    run.AddEvent("assistant", run.Harness, finalOut, string.Empty);
                }
                ApprovalRequested?.Invoke(new AgentApprovalAlertEventArgs
                {
                    RequestId = "done_" + Guid.NewGuid().ToString("N")[..10],
                    Harness = run.Harness,
                    SessionId = run.SessionId,
                    Kind = "info",
                    ToolName = string.Empty,
                    Title = $"{run.Harness} 任务已完成",
                    Detail = run.CurrentActivity,
                    Options = []
                });
            }
            else
            {
                run.Status = "error";
                string errMsg = FirstNonEmpty(finalErr, finalOut, $"退出码 {proc.ExitCode}");
                run.CurrentActivity = "执行失败: " + Truncate(errMsg, 90);
                run.AddEvent("assistant", "错误输出", errMsg, string.Empty);
                ApprovalRequested?.Invoke(new AgentApprovalAlertEventArgs
                {
                    RequestId = "err_" + Guid.NewGuid().ToString("N")[..10],
                    Harness = run.Harness,
                    SessionId = run.SessionId,
                    Kind = "info",
                    ToolName = string.Empty,
                    Title = $"{run.Harness} 执行异常",
                    Detail = run.CurrentActivity,
                    Options = []
                });
            }
        }
        catch (Exception ex)
        {
            run.Status = "error";
            run.CurrentActivity = "运行异常: " + Truncate(ex.Message, 90);
            run.AddEvent("assistant", "异常", ex.Message, string.Empty);
        }
        finally
        {
            run.IsRunning = false;
            run.LastUpdateMs = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
        }
    }

    private static void ParseLiveOutputLine(ActiveCliRun run, string line)
    {
        if (line.StartsWith('{'))
        {
            try
            {
                using var doc = JsonDocument.Parse(line);
                var r = doc.RootElement;
                string type = GetStr(r, "type");
                if (type == "assistant" && r.TryGetProperty("message", out var msg))
                {
                    if (msg.TryGetProperty("content", out var arr) && arr.ValueKind == JsonValueKind.Array)
                    {
                        foreach (var c in arr.EnumerateArray())
                        {
                            string ct = GetStr(c, "type");
                            if (ct == "thinking")
                            {
                                run.Status = "reasoning";
                                string th = GetStr(c, "thinking");
                                run.CurrentActivity = "思考中: " + Truncate(th, 80);
                                run.AddEvent("reasoning", "思考过程", th, string.Empty);
                            }
                            else if (ct == "tool_use")
                            {
                                run.Status = "tool_call";
                                string tn = GetStr(c, "name");
                                run.CurrentActivity = $"调用工具: {tn}";
                                string inp = c.TryGetProperty("input", out var ie) ? ie.GetRawText() : string.Empty;
                                run.AddEvent("tool_call", $"调用 {tn}", inp, tn);
                            }
                            else if (ct == "text")
                            {
                                string tx = GetStr(c, "text");
                                run.CurrentActivity = Truncate(tx, 100);
                                run.AddEvent("assistant", run.Harness, tx, string.Empty);
                                run.HasAssistantEvent = true;
                            }
                        }
                    }
                    return;
                }
                if (type == "result")
                {
                    string resText = GetStr(r, "result");
                    if (!string.IsNullOrWhiteSpace(resText))
                    {
                        run.CurrentActivity = Truncate(resText, 100);
                        run.AddEvent("assistant", run.Harness, resText, string.Empty);
                        run.HasAssistantEvent = true;
                    }
                    return;
                }
            }
            catch { }
        }
        run.CurrentActivity = Truncate(line, 100);
    }

    private static (string Exe, string Args, string DisplayName) BuildCliCommand(
        string harness, string sessionId, string cwd, string prompt)
    {
        string escaped = EscapeArg(prompt);
        switch (harness)
        {
            case "antigravity":
            {
                string? bin = ResolveAntigravityCli();
                if (bin == null) return (string.Empty, string.Empty, "Antigravity");
                string cliArgs = string.IsNullOrWhiteSpace(sessionId) || sessionId.StartsWith("run_")
                    ? $"chat {escaped}"
                    : $"chat --conversation {EscapeArg(sessionId)} {escaped}";
                return WrapShellIfScript(bin, cliArgs, "Antigravity");
            }
            case "claude":
            {
                string? bin = ResolveClaudeCli();
                if (bin == null) return (string.Empty, string.Empty, "Claude Code");
                string cliArgs = string.IsNullOrWhiteSpace(sessionId) || sessionId.StartsWith("run_")
                    ? $"-p {escaped} --output-format stream-json --verbose"
                    : $"--resume {EscapeArg(sessionId)} -p {escaped} --output-format stream-json --verbose";
                return WrapShellIfScript(bin, cliArgs, "Claude Code");
            }
            case "codex":
            {
                string? bin = ResolveCodexCli();
                if (bin == null) return (string.Empty, string.Empty, "Codex");
                string cliArgs = string.IsNullOrWhiteSpace(sessionId) || sessionId.StartsWith("run_")
                    ? $"exec {escaped}"
                    : $"exec resume {EscapeArg(sessionId)} {escaped}";
                return WrapShellIfScript(bin, cliArgs, "Codex");
            }
            case "opencode":
            {
                string? bin = ResolveOpenCodeCli();
                if (bin == null) return (string.Empty, string.Empty, "OpenCode");
                string cliArgs = string.IsNullOrWhiteSpace(sessionId) || sessionId.StartsWith("run_")
                    ? $"run {escaped}"
                    : $"run -s {EscapeArg(sessionId)} {escaped}";
                return WrapShellIfScript(bin, cliArgs, "OpenCode");
            }
            case "hermes":
            {
                string? bin = ResolveHermesCli();
                if (bin == null) return (string.Empty, string.Empty, "Hermes");
                string cliArgs = string.IsNullOrWhiteSpace(sessionId) || sessionId.StartsWith("run_")
                    ? $"-z {escaped} --in {EscapeArg(cwd)}"
                    : $"--resume {EscapeArg(sessionId)} -z {escaped}";
                return WrapShellIfScript(bin, cliArgs, "Hermes");
            }
            default:
                return (string.Empty, string.Empty, harness);
        }
    }

    private static (string Exe, string Args, string DisplayName) WrapShellIfScript(
        string bin, string args, string displayName)
    {
        if (bin.EndsWith(".ps1", StringComparison.OrdinalIgnoreCase))
        {
            return ("powershell.exe", $"-NoProfile -ExecutionPolicy Bypass -File \"{bin}\" {args}", displayName);
        }
        if (bin.EndsWith(".cmd", StringComparison.OrdinalIgnoreCase) || bin.EndsWith(".bat", StringComparison.OrdinalIgnoreCase))
        {
            return ("cmd.exe", $"/c \"\"{bin}\" {args}\"", displayName);
        }
        return (bin, args, displayName);
    }

    private static string? ResolveNewestMatchingFile(string rootDir, string fileName)
    {
        try
        {
            if (!Directory.Exists(rootDir)) return null;
            return Directory.EnumerateFiles(rootDir, fileName, SearchOption.AllDirectories)
                .Select(p => new FileInfo(p))
                .OrderByDescending(f => f.LastWriteTimeUtc)
                .FirstOrDefault()?.FullName;
        }
        catch { return null; }
    }

    private static string? FindRunningProcessExe(params string[] processNames)
    {
        try
        {
            foreach (var p in Process.GetProcesses())
            {
                try
                {
                    string pn = p.ProcessName;
                    foreach (string target in processNames)
                    {
                        if (string.Equals(pn, target, StringComparison.OrdinalIgnoreCase))
                        {
                            string? path = p.MainModule?.FileName;
                            if (!string.IsNullOrWhiteSpace(path) && File.Exists(path)) return path;
                        }
                    }
                }
                catch { }
                finally { p.Dispose(); }
            }
        }
        catch { }
        return null;
    }

    private static bool IsAnyProcessRunning(params string[] processNames)
    {
        try
        {
            foreach (var p in Process.GetProcesses())
            {
                try
                {
                    foreach (string target in processNames)
                    {
                        if (string.Equals(p.ProcessName, target, StringComparison.OrdinalIgnoreCase))
                        {
                            return true;
                        }
                    }
                }
                catch { }
                finally { p.Dispose(); }
            }
        }
        catch { }
        return false;
    }

    private static string? ResolveCodexCli()
    {
        string home = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
        string local = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
        string appData = Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData);
        return FindRunningProcessExe("codex")
            ?? ResolveNewestMatchingFile(Path.Combine(local, "OpenAI", "Codex", "bin"), "codex.exe")
            ?? ResolveNewestMatchingFile(Path.Combine(home, ".local", "share", "codex-runtime", "packages"), "codex.exe")
            ?? FindCliBinary("codex",
                Path.Combine(home, ".local", "bin", "codex.exe"),
                Path.Combine(appData, "npm", "codex.cmd"),
                @"C:\nvm4w\nodejs\codex.cmd",
                @"C:\nvm4w\nodejs\codex.ps1");
    }

    private static string? ResolveClaudeCli()
    {
        string home = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
        string local = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
        string appData = Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData);
        return FindRunningProcessExe("claude")
            ?? FindCliBinary("claude",
                Path.Combine(home, ".local", "bin", "claude.exe"),
                Path.Combine(local, "Programs", "claude", "claude.exe"),
                Path.Combine(appData, "npm", "claude.cmd"),
                @"C:\nvm4w\nodejs\claude.cmd");
    }

    private static string? ResolveAntigravityCli()
    {
        string local = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
        return FindCliBinary("agy",
            Path.Combine(local, "Programs", "antigravity", "bin", "agy.cmd"),
            Path.Combine(local, "Programs", "antigravity", "bin", "agy.exe"),
            Path.Combine(local, "Programs", "antigravity", "resources", "app", "bin", "agy.cmd"));
    }

    private static string? ResolveOpenCodeCli()
    {
        string appData = Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData);
        return FindCliBinary("opencode",
            @"C:\nvm4w\nodejs\node_modules\opencode-ai\bin\opencode.exe",
            @"C:\nvm4w\nodejs\opencode.cmd",
            @"C:\nvm4w\nodejs\opencode.ps1",
            Path.Combine(appData, "npm", "opencode.cmd"));
    }

    private static string? ResolveHermesCli()
    {
        string local = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
        return FindCliBinary("hermes",
            Path.Combine(local, "hermes", "bin", "hermes.exe"));
    }

    private List<object> DetectInstalledHarnesses()
    {
        string home = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
        string local = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);

        bool agRunning = IsAnyProcessRunning("Antigravity");
        bool codexRunning = IsAnyProcessRunning("codex", "codex-plus-plus", "codex-runtime-launcher");
        bool claudeRunning = IsAnyProcessRunning("claude", "Claude");
        bool hermesRunning = IsAnyProcessRunning("Hermes", "hermes");
        bool opencodeRunning = IsAnyProcessRunning("opencode");

        string? agCli = ResolveAntigravityCli();
        string? claudeCli = ResolveClaudeCli();
        string? codexCli = ResolveCodexCli();
        string? opencodeCli = ResolveOpenCodeCli();
        string? hermesCli = ResolveHermesCli();

        return
        [
            new
            {
                id = "antigravity",
                name = "Antigravity",
                installed = agRunning || Directory.Exists(Path.Combine(home, ".gemini", "antigravity", "brain")),
                running = agRunning,
                canSend = agCli != null
            },
            new
            {
                id = "codex",
                name = "Codex",
                installed = codexRunning || Directory.Exists(Path.Combine(home, ".codex")) || codexCli != null,
                running = codexRunning,
                canSend = codexCli != null
            },
            new
            {
                id = "claude",
                name = "Claude Code",
                installed = claudeRunning || Directory.Exists(Path.Combine(home, ".claude")) || claudeCli != null,
                running = claudeRunning,
                canSend = claudeCli != null
            },
            new
            {
                id = "hermes",
                name = "Hermes",
                installed = hermesRunning || File.Exists(Path.Combine(local, "hermes", "state.db")),
                running = hermesRunning,
                canSend = hermesCli != null
            },
            new
            {
                id = "opencode",
                name = "OpenCode",
                installed = opencodeRunning || File.Exists(Path.Combine(home, ".local", "share", "opencode", "opencode.db")),
                running = opencodeRunning,
                canSend = opencodeCli != null
            }
        ];
    }

    private static bool IsClaudeHooksInstalled()
    {
        try
        {
            string settingsPath = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), ".claude", "settings.json");
            return File.Exists(settingsPath) &&
                   File.ReadAllText(settingsPath, Encoding.UTF8).Contains("osmium-agent-hook.ps1", StringComparison.OrdinalIgnoreCase);
        }
        catch { return false; }
    }

    // -------------------------------------------------------------------------
    // Helpers
    // -------------------------------------------------------------------------

    private static string? FindCliBinary(string commandName, params string[] explicitPaths)
    {
        foreach (string p in explicitPaths)
        {
            if (!string.IsNullOrWhiteSpace(p) && File.Exists(p)) return p;
        }
        string pathEnv = Environment.GetEnvironmentVariable("PATH") ?? string.Empty;
        string[] exts = [".exe", ".cmd", ".bat", ".ps1"];
        foreach (string dir in pathEnv.Split(';', StringSplitOptions.RemoveEmptyEntries))
        {
            string trimmed = dir.Trim();
            if (trimmed.Length == 0) continue;
            foreach (string ext in exts)
            {
                string candidate = Path.Combine(trimmed, commandName + ext);
                if (File.Exists(candidate)) return candidate;
            }
        }
        return null;
    }

    private static void ParseCodexMetaLine(string line, ref string sessionId, ref string cwd, ref string model)
    {
        if (string.IsNullOrWhiteSpace(line) || line[0] != '{') return;
        try
        {
            using var doc = JsonDocument.Parse(line);
            var r = doc.RootElement;
            string type = GetStr(r, "type");
            if (!r.TryGetProperty("payload", out var p) || p.ValueKind != JsonValueKind.Object) return;
            if (type == "session_meta")
            {
                sessionId = FirstNonEmpty(GetStr(p, "session_id"), GetStr(p, "id"), sessionId);
                cwd = FirstNonEmpty(GetStr(p, "cwd"), cwd);
                model = FirstNonEmpty(GetStr(p, "model"), model);
            }
            else if (type == "event_msg" && GetStr(p, "type") == "thread_settings_applied" &&
                     p.TryGetProperty("thread_settings", out var ts))
            {
                model = FirstNonEmpty(GetStr(ts, "model"), model);
            }
        }
        catch { }
    }

    private static void ParseOpenCodePartSummary(string rawJson, bool recentlyUpdated, ref string status, ref string activity)
    {
        try
        {
            using var doc = JsonDocument.Parse(rawJson);
            var r = doc.RootElement;
            string pt = GetStr(r, "type");
            if (pt == "text") activity = GetStr(r, "text");
            else if (pt == "reasoning") activity = "推理: " + FirstNonEmpty(GetStr(r, "text"), GetStr(r, "reasoning"));
            else if (pt == "tool" || pt == "tool-invocation") activity = "调用工具: " + FirstNonEmpty(GetStr(r, "tool"), GetStr(r, "toolName"), "Tool");
            else if (pt == "step-finish") activity = "本轮已完成";

            if (recentlyUpdated && pt != "step-finish")
            {
                status = pt == "reasoning" ? "reasoning" : (pt.StartsWith("tool") ? "tool_call" : "running");
            }
        }
        catch { }
    }

    private static string ExtractMessageText(JsonElement msg)
    {
        if (msg.ValueKind == JsonValueKind.String) return msg.GetString() ?? string.Empty;
        if (!msg.TryGetProperty("content", out var content)) return string.Empty;
        if (content.ValueKind == JsonValueKind.String) return content.GetString() ?? string.Empty;
        if (content.ValueKind == JsonValueKind.Array)
        {
            var sb = new StringBuilder();
            foreach (var item in content.EnumerateArray())
            {
                if (GetStr(item, "type") == "text")
                {
                    string t = GetStr(item, "text");
                    if (!string.IsNullOrWhiteSpace(t))
                    {
                        if (sb.Length > 0) sb.Append('\n');
                        sb.Append(t);
                    }
                }
            }
            return sb.ToString();
        }
        return string.Empty;
    }

    private static string ExtractCodexItemText(JsonElement item)
    {
        string direct = FirstNonEmpty(GetStr(item, "text"), GetStr(item, "summary"));
        if (!string.IsNullOrWhiteSpace(direct)) return direct;
        if (item.TryGetProperty("content", out var content) && content.ValueKind == JsonValueKind.Array)
        {
            var sb = new StringBuilder();
            foreach (var c in content.EnumerateArray())
            {
                string t = FirstNonEmpty(GetStr(c, "text"), GetStr(c, "input_text"), GetStr(c, "output_text"));
                if (!string.IsNullOrWhiteSpace(t))
                {
                    if (sb.Length > 0) sb.Append('\n');
                    sb.Append(t);
                }
            }
            return sb.ToString();
        }
        if (item.TryGetProperty("summary", out var sum) && sum.ValueKind == JsonValueKind.Array)
        {
            var sb = new StringBuilder();
            foreach (var s in sum.EnumerateArray())
            {
                string t = s.ValueKind == JsonValueKind.String ? (s.GetString() ?? string.Empty) : GetStr(s, "text");
                if (!string.IsNullOrWhiteSpace(t))
                {
                    if (sb.Length > 0) sb.Append('\n');
                    sb.Append(t);
                }
            }
            return sb.ToString();
        }
        return string.Empty;
    }

    private static string DecodeClaudeProjectSlug(string slug)
    {
        if (string.IsNullOrWhiteSpace(slug)) return string.Empty;
        if (slug.Length >= 3 && slug[1] == '-' && slug[2] == '-')
        {
            return $"{slug[0]}:\\{slug[3..].Replace('-', '\\')}";
        }
        return slug;
    }

    private static List<string> ReadHeadLines(string path, int maxLines)
    {
        var list = new List<string>(maxLines);
        try
        {
            using var fs = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete);
            using var sr = new StreamReader(fs, Encoding.UTF8);
            while (list.Count < maxLines && sr.ReadLine() is { } line)
            {
                list.Add(line);
            }
        }
        catch { }
        return list;
    }

    private static List<string> ReadTailLines(string path, int maxBytes)
    {
        var list = new List<string>();
        try
        {
            using var fs = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete);
            long start = Math.Max(0, fs.Length - maxBytes);
            fs.Seek(start, SeekOrigin.Begin);
            using var sr = new StreamReader(fs, Encoding.UTF8);
            if (start > 0) sr.ReadLine(); // discard partial first line
            while (sr.ReadLine() is { } line)
            {
                list.Add(line);
            }
        }
        catch { }
        return list;
    }

    private static string SerializeClamped(object payload)
    {
        string json = JsonSerializer.Serialize(payload);
        if (Encoding.UTF8.GetByteCount(json) <= MaxResponseBytes) return json;
        return json.Length > MaxResponseBytes ? json[..MaxResponseBytes] : json;
    }

    private static async Task WriteJsonResponseAsync(HttpListenerResponse resp, int statusCode, string json)
    {
        byte[] bytes = Encoding.UTF8.GetBytes(json);
        resp.StatusCode = statusCode;
        resp.ContentType = "application/json; charset=utf-8";
        resp.ContentLength64 = bytes.Length;
        await resp.OutputStream.WriteAsync(bytes);
        resp.Close();
    }

    private static string GetStr(JsonElement el, string prop)
    {
        if (el.ValueKind != JsonValueKind.Object) return string.Empty;
        if (!el.TryGetProperty(prop, out var v)) return string.Empty;
        return v.ValueKind == JsonValueKind.String ? (v.GetString() ?? string.Empty) : string.Empty;
    }

    private static string FirstNonEmpty(params string?[] values)
    {
        foreach (var v in values)
        {
            if (!string.IsNullOrWhiteSpace(v)) return v.Trim();
        }
        return string.Empty;
    }

    private static string Truncate(string? text, int maxLen)
    {
        if (string.IsNullOrWhiteSpace(text)) return string.Empty;
        string clean = text.Replace("\r", string.Empty).Trim();
        return clean.Length <= maxLen ? clean : clean[..maxLen] + "…";
    }

    private static long ParseTimestampMs(string raw, long fallback)
    {
        if (!string.IsNullOrWhiteSpace(raw) && DateTimeOffset.TryParse(raw, out var dto))
            return dto.ToUnixTimeMilliseconds();
        return fallback;
    }

    private static string EscapeArg(string s)
    {
        return "\"" + s.Replace("\\", "\\\\").Replace("\"", "\\\"") + "\"";
    }

    private void PollBackgroundCompletions()
    {
        if (Volatile.Read(ref _disposed) != 0) return;
        if (Interlocked.CompareExchange(ref _completionPolling, 1, 0) != 0) return;
        try
        {
            bool baseline = !_completionBaselineReady;
            PollCodexSessionCompletions(baseline);
            PollClaudeSessionCompletions(baseline);
            PollHermesSessionCompletions(baseline);
            PollAntigravitySessionCompletions(baseline);
            _completionBaselineReady = true;
        }
        catch
        {
        }
        finally
        {
            Interlocked.Exchange(ref _completionPolling, 0);
        }
    }

    private void PollCodexSessionCompletions(bool baseline)
    {
        string root = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), ".codex", "sessions");
        if (!Directory.Exists(root)) return;

        long nowMs = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
        var recentFiles = Directory.EnumerateFiles(root, "*.jsonl", SearchOption.AllDirectories)
            .Select(p => new FileInfo(p))
            .Where(f => nowMs - new DateTimeOffset(f.LastWriteTimeUtc).ToUnixTimeMilliseconds() < 15 * 60 * 1000L)
            .OrderByDescending(f => f.LastWriteTimeUtc)
            .Take(8)
            .ToList();

        foreach (var fi in recentFiles)
        {
            string key = "codex:" + fi.FullName;
            string lastCompleteId = string.Empty;
            string lastAssistantMsg = string.Empty;
            string title = string.Empty;
            int completeIdx = 0;

            foreach (string line in ReadTailLines(fi.FullName, 64 * 1024))
            {
                if (string.IsNullOrWhiteSpace(line) || line[0] != '{') continue;
                try
                {
                    using var doc = JsonDocument.Parse(line);
                    var r = doc.RootElement;
                    string type = GetStr(r, "type");
                    string ts = GetStr(r, "timestamp");
                    if (!r.TryGetProperty("payload", out var p) || p.ValueKind != JsonValueKind.Object) continue;

                    if (type == "event_msg")
                    {
                        string pt = GetStr(p, "type");
                        if (pt == "task_complete")
                        {
                            completeIdx++;
                            string turnId = FirstNonEmpty(GetStr(p, "turn_id"), ts, completeIdx.ToString());
                            lastCompleteId = turnId;
                            string msg = GetStr(p, "last_agent_message");
                            if (!string.IsNullOrWhiteSpace(msg)) lastAssistantMsg = msg;
                        }
                        else if (pt == "item_completed" && p.TryGetProperty("item", out var item))
                        {
                            string it = GetStr(item, "type");
                            if (it == "UserMessage" && string.IsNullOrWhiteSpace(title))
                            {
                                title = ExtractCodexItemText(item);
                            }
                            else if (it == "AgentMessage")
                            {
                                string at = ExtractCodexItemText(item);
                                if (!string.IsNullOrWhiteSpace(at)) lastAssistantMsg = at;
                            }
                        }
                    }
                    else if (type == "response_item" && GetStr(p, "type") == "message")
                    {
                        string role = GetStr(p, "role");
                        string mt = ExtractCodexItemText(p);
                        if (role == "user" && string.IsNullOrWhiteSpace(title) && !string.IsNullOrWhiteSpace(mt))
                            title = mt;
                        else if (role == "assistant" && !string.IsNullOrWhiteSpace(mt))
                            lastAssistantMsg = mt;
                    }
                }
                catch { }
            }

            if (string.IsNullOrEmpty(lastCompleteId)) continue;
            if (baseline)
            {
                _knownCompletedTurns[key] = lastCompleteId;
                continue;
            }

            if (!_knownCompletedTurns.TryGetValue(key, out string? prev) || !string.Equals(prev, lastCompleteId, StringComparison.Ordinal))
            {
                _knownCompletedTurns[key] = lastCompleteId;
                // Ignore files whose completion is stale (> 90s old) when newly discovered
                if (nowMs - new DateTimeOffset(fi.LastWriteTimeUtc).ToUnixTimeMilliseconds() > 90_000) continue;

                string alertTitle = string.IsNullOrWhiteSpace(title) ? "Codex 任务已完成" : Truncate(title, 68);
                string alertDetail = string.IsNullOrWhiteSpace(lastAssistantMsg) ? "Codex 已完成当前任务" : Truncate(lastAssistantMsg, 220);
                ApprovalRequested?.Invoke(new AgentApprovalAlertEventArgs
                {
                    RequestId = "cdx_" + Guid.NewGuid().ToString("N")[..10],
                    Harness = "Codex",
                    SessionId = Path.GetFileNameWithoutExtension(fi.Name),
                    Kind = "info",
                    ToolName = string.Empty,
                    Title = alertTitle,
                    Detail = alertDetail,
                    Options = []
                });
            }
        }
    }

    private void PollClaudeSessionCompletions(bool baseline)
    {
        string root = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), ".claude", "projects");
        if (!Directory.Exists(root)) return;

        long nowMs = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
        var recentFiles = Directory.EnumerateFiles(root, "*.jsonl", SearchOption.AllDirectories)
            .Select(p => new FileInfo(p))
            .Where(f => nowMs - new DateTimeOffset(f.LastWriteTimeUtc).ToUnixTimeMilliseconds() < 15 * 60 * 1000L)
            .OrderByDescending(f => f.LastWriteTimeUtc)
            .Take(8)
            .ToList();

        foreach (var fi in recentFiles)
        {
            string key = "claude:" + fi.FullName;
            string lastAssistantTurnId = string.Empty;
            string lastAssistantText = string.Empty;
            string title = string.Empty;
            bool endedWithFinalText = false;

            foreach (string line in ReadTailLines(fi.FullName, 64 * 1024))
            {
                if (string.IsNullOrWhiteSpace(line) || line[0] != '{') continue;
                try
                {
                    using var doc = JsonDocument.Parse(line);
                    var r = doc.RootElement;
                    string type = GetStr(r, "type");
                    if (type == "user" && r.TryGetProperty("message", out var umsg))
                    {
                        endedWithFinalText = false;
                        if (string.IsNullOrWhiteSpace(title))
                        {
                            title = ExtractMessageText(umsg);
                        }
                    }
                    else if (type == "assistant" && r.TryGetProperty("message", out var amsg))
                    {
                        bool hasTool = false;
                        string text = string.Empty;
                        if (amsg.TryGetProperty("content", out var contentArr) && contentArr.ValueKind == JsonValueKind.Array)
                        {
                            foreach (var item in contentArr.EnumerateArray())
                            {
                                string ct = GetStr(item, "type");
                                if (ct == "tool_use") hasTool = true;
                                else if (ct == "text")
                                {
                                    string tx = GetStr(item, "text");
                                    if (!string.IsNullOrWhiteSpace(tx)) text = tx;
                                }
                            }
                        }
                        if (!hasTool && !string.IsNullOrWhiteSpace(text))
                        {
                            endedWithFinalText = true;
                            lastAssistantText = text;
                            lastAssistantTurnId = FirstNonEmpty(GetStr(r, "uuid"), GetStr(r, "timestamp"), text.Length.ToString());
                        }
                        else
                        {
                            endedWithFinalText = false;
                        }
                    }
                }
                catch { }
            }

            if (!endedWithFinalText || string.IsNullOrEmpty(lastAssistantTurnId)) continue;
            if (baseline)
            {
                _knownCompletedTurns[key] = lastAssistantTurnId;
                continue;
            }

            if (!_knownCompletedTurns.TryGetValue(key, out string? prev) || !string.Equals(prev, lastAssistantTurnId, StringComparison.Ordinal))
            {
                _knownCompletedTurns[key] = lastAssistantTurnId;
                if (nowMs - new DateTimeOffset(fi.LastWriteTimeUtc).ToUnixTimeMilliseconds() > 90_000) continue;

                string alertTitle = string.IsNullOrWhiteSpace(title) ? "Claude Code 任务已完成" : Truncate(title, 68);
                ApprovalRequested?.Invoke(new AgentApprovalAlertEventArgs
                {
                    RequestId = "cld_" + Guid.NewGuid().ToString("N")[..10],
                    Harness = "Claude Code",
                    SessionId = Path.GetFileNameWithoutExtension(fi.Name),
                    Kind = "info",
                    ToolName = string.Empty,
                    Title = alertTitle,
                    Detail = Truncate(lastAssistantText, 220),
                    Options = []
                });
            }
        }
    }

    private void PollHermesSessionCompletions(bool baseline)
    {
        string dbPath = Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
            "hermes", "state.db");
        if (!File.Exists(dbPath)) return;

        using var db = WinSqliteReader.TryOpenReadOnly(dbPath);
        if (db == null) return;

        long nowMs = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
        var rows = db.Query(
            "SELECT s.id, COALESCE(s.title, ''), COALESCE(s.last_activity_at, s.started_at), " +
            "(SELECT m.id FROM messages m WHERE m.session_id = s.id AND m.role = 'assistant' AND LENGTH(TRIM(COALESCE(m.content, ''))) > 0 ORDER BY m.id DESC LIMIT 1), " +
            "(SELECT m.content FROM messages m WHERE m.session_id = s.id AND m.role = 'assistant' AND LENGTH(TRIM(COALESCE(m.content, ''))) > 0 ORDER BY m.id DESC LIMIT 1), " +
            "(SELECT m.timestamp FROM messages m WHERE m.session_id = s.id AND m.role = 'assistant' AND LENGTH(TRIM(COALESCE(m.content, ''))) > 0 ORDER BY m.id DESC LIMIT 1) " +
            "FROM sessions s WHERE COALESCE(s.archived, 0) = 0 ORDER BY COALESCE(s.last_activity_at, s.started_at) DESC LIMIT 8");

        foreach (var row in rows)
        {
            string sid = row[0] ?? string.Empty;
            string msgId = row[3] ?? string.Empty;
            string content = row[4] ?? string.Empty;
            if (string.IsNullOrWhiteSpace(sid) || string.IsNullOrWhiteSpace(msgId) || string.IsNullOrWhiteSpace(content))
                continue;

            string key = "hermes:" + sid;
            if (baseline)
            {
                _knownCompletedTurns[key] = msgId;
                continue;
            }

            if (!_knownCompletedTurns.TryGetValue(key, out string? prev) || !string.Equals(prev, msgId, StringComparison.Ordinal))
            {
                _knownCompletedTurns[key] = msgId;
                double tSec = double.TryParse(row[5], System.Globalization.NumberStyles.Float,
                    System.Globalization.CultureInfo.InvariantCulture, out var tv) ? tv : 0;
                long msgMs = tSec > 1e12 ? (long)tSec : (long)(tSec * 1000.0);
                if (msgMs > 0 && nowMs - msgMs > 120_000) continue;

                string title = string.IsNullOrWhiteSpace(row[1]) ? "Hermes 回复完成" : Truncate(row[1], 68);
                ApprovalRequested?.Invoke(new AgentApprovalAlertEventArgs
                {
                    RequestId = "hrm_" + Guid.NewGuid().ToString("N")[..10],
                    Harness = "Hermes",
                    SessionId = sid,
                    Kind = "info",
                    ToolName = string.Empty,
                    Title = title,
                    Detail = Truncate(content, 220),
                    Options = []
                });
            }
        }
    }

    private void PollAntigravitySessionCompletions(bool baseline)
    {
        string brainRoot = Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.UserProfile),
            ".gemini", "antigravity", "brain");
        if (!Directory.Exists(brainRoot)) return;

        long nowMs = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
        var recent = new List<(string ConvId, FileInfo Fi)>();
        foreach (string dir in Directory.EnumerateDirectories(brainRoot))
        {
            string convId = Path.GetFileName(dir);
            if (string.IsNullOrWhiteSpace(convId) || convId.StartsWith("temp", StringComparison.OrdinalIgnoreCase)) continue;
            string tp = Path.Combine(dir, ".system_generated", "logs", "transcript.jsonl");
            if (!File.Exists(tp)) continue;
            var fi = new FileInfo(tp);
            if (nowMs - new DateTimeOffset(fi.LastWriteTimeUtc).ToUnixTimeMilliseconds() < 15 * 60 * 1000L)
            {
                recent.Add((convId, fi));
            }
        }

        foreach (var (convId, fi) in recent.OrderByDescending(x => x.Fi.LastWriteTimeUtc).Take(6))
        {
            string key = "antigravity:" + convId;
            string lastFinalId = string.Empty;
            string lastFinalText = string.Empty;
            string title = string.Empty;
            bool endedWithFinalReply = false;

            foreach (string line in ReadTailLines(fi.FullName, 64 * 1024))
            {
                if (string.IsNullOrWhiteSpace(line) || line[0] != '{') continue;
                try
                {
                    using var doc = JsonDocument.Parse(line);
                    var r = doc.RootElement;
                    string src = GetStr(r, "source");
                    string type = GetStr(r, "type");
                    string st = GetStr(r, "status");
                    if (src == "USER_EXPLICIT" && type == "USER_INPUT")
                    {
                        endedWithFinalReply = false;
                        if (string.IsNullOrWhiteSpace(title)) title = GetStr(r, "content");
                    }
                    else if (src == "MODEL" && type == "PLANNER_RESPONSE")
                    {
                        bool hasTools = r.TryGetProperty("tool_calls", out var tcs) &&
                                        tcs.ValueKind == JsonValueKind.Array &&
                                        tcs.GetArrayLength() > 0;
                        string content = GetStr(r, "content");
                        if (string.Equals(st, "DONE", StringComparison.OrdinalIgnoreCase) &&
                            !hasTools && !string.IsNullOrWhiteSpace(content))
                        {
                            endedWithFinalReply = true;
                            lastFinalText = content;
                            lastFinalId = FirstNonEmpty(
                                r.TryGetProperty("step_index", out var si) ? si.GetRawText() : string.Empty,
                                GetStr(r, "created_at"),
                                content.Length.ToString());
                        }
                        else
                        {
                            endedWithFinalReply = false;
                        }
                    }
                }
                catch { }
            }

            if (!endedWithFinalReply || string.IsNullOrEmpty(lastFinalId)) continue;
            if (baseline)
            {
                _knownCompletedTurns[key] = lastFinalId;
                continue;
            }

            if (!_knownCompletedTurns.TryGetValue(key, out string? prev) || !string.Equals(prev, lastFinalId, StringComparison.Ordinal))
            {
                _knownCompletedTurns[key] = lastFinalId;
                if (nowMs - new DateTimeOffset(fi.LastWriteTimeUtc).ToUnixTimeMilliseconds() > 90_000) continue;

                string alertTitle = string.IsNullOrWhiteSpace(title) ? "Antigravity 任务已完成" : Truncate(title, 68);
                ApprovalRequested?.Invoke(new AgentApprovalAlertEventArgs
                {
                    RequestId = "agy_" + Guid.NewGuid().ToString("N")[..10],
                    Harness = "Antigravity",
                    SessionId = convId,
                    Kind = "info",
                    ToolName = string.Empty,
                    Title = alertTitle,
                    Detail = Truncate(lastFinalText, 220),
                    Options = []
                });
            }
        }
    }

    public void Dispose()
    {
        if (Interlocked.Exchange(ref _disposed, 1) != 0) return;
        try { _completionPollTimer.Dispose(); } catch { }
        try { _disposeCts.Cancel(); } catch { }
        try { _hookListener?.Stop(); _hookListener?.Close(); } catch { }
        foreach (var p in _pendingApprovals.Values)
        {
            p.Tcs.TrySetCanceled();
        }
        _pendingApprovals.Clear();
        _disposeCts.Dispose();
    }

    private sealed class AgentSessionSummary
    {
        public string Harness { get; set; } = string.Empty;
        public string SessionId { get; set; } = string.Empty;
        public string Title { get; set; } = string.Empty;
        public string Cwd { get; set; } = string.Empty;
        public string Model { get; set; } = string.Empty;
        public string Status { get; set; } = "idle";
        public string CurrentActivity { get; set; } = string.Empty;
        public long UpdatedAtMs { get; set; }
        public int MessageCount { get; set; }
        public int PendingApprovalCount { get; set; }
    }

    private sealed record AgentTimelineEvent(
        string Role,
        string Title,
        string Content,
        string ToolName,
        long TimestampMs);

    private sealed class PendingApproval
    {
        public required string RequestId { get; init; }
        public required string Harness { get; init; }
        public required string SessionId { get; init; }
        public required string HookEvent { get; init; }
        public required string Kind { get; init; }
        public required string ToolName { get; init; }
        public required string Title { get; init; }
        public required string Detail { get; init; }
        public required List<string> Options { get; init; }
        public required long CreatedAtMs { get; init; }
        public TaskCompletionSource<(string Decision, string Answer)> Tcs { get; } =
            new(TaskCreationOptions.RunContinuationsAsynchronously);
    }

    private sealed class ActiveCliRun
    {
        public required string Harness { get; init; }
        public required string SessionId { get; init; }
        public required string Cwd { get; init; }
        public required string Prompt { get; init; }
        public volatile string Status = "running";
        public volatile string CurrentActivity = string.Empty;
        public volatile bool IsRunning;
        public volatile bool HasAssistantEvent;
        public long LastUpdateMs;
        public List<AgentTimelineEvent> Events { get; } = new();

        public void AddEvent(string role, string title, string content, string toolName)
        {
            lock (Events)
            {
                Events.Add(new AgentTimelineEvent(
                    role, title, content, toolName, DateTimeOffset.UtcNow.ToUnixTimeMilliseconds()));
                if (Events.Count > 40) Events.RemoveRange(0, Events.Count - 40);
            }
        }
    }

    /// <summary>
    /// Zero-dependency read-only SQLite reader backed by Windows inbox winsqlite3.dll.
    /// </summary>
    private sealed class WinSqliteReader : IDisposable
    {
        private const int SqliteOk = 0;
        private const int SqliteRow = 100;
        private const int SqliteOpenReadOnly = 0x00000001;
        private const int SqliteOpenUri = 0x00000040;
        private IntPtr _db;

        private WinSqliteReader(IntPtr db) => _db = db;

        public static WinSqliteReader? TryOpenReadOnly(string filePath)
        {
            try
            {
                string uri = new Uri(filePath).AbsoluteUri + "?mode=ro";
                int rc = sqlite3_open_v2(uri, out IntPtr db, SqliteOpenReadOnly | SqliteOpenUri, IntPtr.Zero);
                if (rc != SqliteOk || db == IntPtr.Zero)
                {
                    if (db != IntPtr.Zero) sqlite3_close_v2(db);
                    return null;
                }
                sqlite3_busy_timeout(db, 1000);
                return new WinSqliteReader(db);
            }
            catch
            {
                return null;
            }
        }

        public List<string?[]> Query(string sql, params string[] parameters)
        {
            var rows = new List<string?[]>();
            if (_db == IntPtr.Zero) return rows;
            IntPtr stmt = IntPtr.Zero;
            try
            {
                if (sqlite3_prepare_v2(_db, sql, -1, out stmt, IntPtr.Zero) != SqliteOk || stmt == IntPtr.Zero)
                    return rows;

                for (int i = 0; i < parameters.Length; i++)
                {
                    byte[] utf8 = Encoding.UTF8.GetBytes(parameters[i]);
                    sqlite3_bind_text(stmt, i + 1, utf8, utf8.Length, new IntPtr(-1));
                }

                int cols = sqlite3_column_count(stmt);
                while (sqlite3_step(stmt) == SqliteRow)
                {
                    var row = new string?[cols];
                    for (int c = 0; c < cols; c++)
                    {
                        IntPtr ptr = sqlite3_column_text(stmt, c);
                        row[c] = ptr == IntPtr.Zero ? null : Marshal.PtrToStringUTF8(ptr);
                    }
                    rows.Add(row);
                }
            }
            catch
            {
            }
            finally
            {
                if (stmt != IntPtr.Zero) sqlite3_finalize(stmt);
            }
            return rows;
        }

        public void Dispose()
        {
            if (_db != IntPtr.Zero)
            {
                try { sqlite3_close_v2(_db); } catch { }
                _db = IntPtr.Zero;
            }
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
            IntPtr db,
            [MarshalAs(UnmanagedType.LPUTF8Str)] string zSql,
            int nByte,
            out IntPtr ppStmt,
            IntPtr pzTail);

        [DllImport("winsqlite3.dll", CallingConvention = CallingConvention.Cdecl)]
        private static extern int sqlite3_bind_text(
            IntPtr stmt, int index, byte[] value, int nBytes, IntPtr destructor);

        [DllImport("winsqlite3.dll", CallingConvention = CallingConvention.Cdecl)]
        private static extern int sqlite3_step(IntPtr stmt);

        [DllImport("winsqlite3.dll", CallingConvention = CallingConvention.Cdecl)]
        private static extern int sqlite3_column_count(IntPtr stmt);

        [DllImport("winsqlite3.dll", CallingConvention = CallingConvention.Cdecl)]
        private static extern IntPtr sqlite3_column_text(IntPtr stmt, int iCol);

        [DllImport("winsqlite3.dll", CallingConvention = CallingConvention.Cdecl)]
        private static extern int sqlite3_finalize(IntPtr stmt);
    }
}
