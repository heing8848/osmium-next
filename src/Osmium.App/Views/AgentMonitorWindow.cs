using System.Text.Json;
using Microsoft.UI;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Osmium.App.Helpers;
using Windows.Graphics;
using Windows.UI;

namespace Osmium.App.Views;

/// <summary>
/// Live AI Agent Harness remote monitor, prompt runner & approval console for Windows.
/// Monitors Claude Code, Codex, OpenCode & Hermes sessions on any online same-account PC.
/// </summary>
public sealed class AgentMonitorWindow : Window
{
    private readonly string _targetDeviceId;
    private readonly string _deviceName;
    private readonly DispatcherTimer _pollTimer;

    private readonly StackPanel _harnessBadgesPanel = new() { Orientation = Orientation.Horizontal, Spacing = 6 };
    private readonly StackPanel _approvalsPanel = new() { Spacing = 8 };
    private readonly Border _approvalsContainer;
    private readonly ListView _sessionsList = new() { SelectionMode = ListViewSelectionMode.Single };
    private readonly StackPanel _timelinePanel = new() { Spacing = 8 };
    private readonly ScrollViewer _timelineScroll = new() { VerticalScrollBarVisibility = ScrollBarVisibility.Auto };
    private readonly TextBlock _detailHeader = new() { FontSize = 15, FontWeight = Microsoft.UI.Text.FontWeights.SemiBold };
    private readonly TextBlock _detailSub = new() { FontSize = 12, Opacity = 0.7 };
    private readonly TextBlock _statusText = new() { FontSize = 12, Opacity = 0.75 };
    private readonly ComboBox _harnessSelect = new() { MinWidth = 128 };
    private readonly TextBox _promptBox = new() { PlaceholderText = "向当前会话或所选 AI Agent 发送指令 / 回答提问…", AcceptsReturn = false };
    private readonly Button _sendBtn = new() { Content = "发送", CornerRadius = new CornerRadius(6) };
    private readonly Button _hookBtn = new() { Content = "接入 Claude 审批 Hook", CornerRadius = new CornerRadius(6) };

    private List<SessionEntry> _sessions = [];
    private string _selectedHarness = string.Empty;
    private string _selectedSessionId = string.Empty;
    private string _selectedCwd = string.Empty;
    private bool _refreshing;
    private bool _closed;

    public AgentMonitorWindow(string targetDeviceId, string deviceName)
    {
        _targetDeviceId = targetDeviceId;
        _deviceName = string.IsNullOrWhiteSpace(deviceName) ? targetDeviceId : deviceName;
        Title = $"AI Agent 控制台 — {_deviceName}";

        try
        {
            IntPtr hwnd = WinRT.Interop.WindowNative.GetWindowHandle(this);
            var winId = Win32Interop.GetWindowIdFromWindow(hwnd);
            uint dpi = GetDpiForWindow(hwnd);
            double scale = dpi >= 96 ? dpi / 96.0 : 1.0;
            var work = DisplayArea.GetFromWindowId(winId, DisplayAreaFallback.Primary)?.WorkArea
                       ?? new RectInt32(0, 0, 1920, 1040);
            int w = Math.Min((int)Math.Round(1080 * scale), (int)Math.Round(work.Width * 0.88));
            int h = Math.Min((int)Math.Round(720 * scale), (int)Math.Round(work.Height * 0.85));
            AppWindow.MoveAndResize(new RectInt32(work.X + (work.Width - w) / 2, work.Y + (work.Height - h) / 2, w, h));
        }
        catch { }

        foreach (var (id, label) in new[]
                 {
                     ("antigravity", "Antigravity"),
                     ("codex", "Codex"),
                     ("claude", "Claude Code"),
                     ("hermes", "Hermes"),
                     ("opencode", "OpenCode")
                 })
        {
            _harnessSelect.Items.Add(new ComboBoxItem { Tag = id, Content = label });
        }
        _harnessSelect.SelectedIndex = 0;

        _approvalsContainer = new Border
        {
            Visibility = Visibility.Collapsed,
            CornerRadius = new CornerRadius(10),
            Padding = new Thickness(12),
            Margin = new Thickness(0, 0, 0, 10),
            Background = new SolidColorBrush(Color.FromArgb(40, 245, 158, 11)),
            BorderBrush = new SolidColorBrush(Color.FromArgb(140, 245, 158, 11)),
            BorderThickness = new Thickness(1),
            Child = _approvalsPanel
        };

        var root = BuildLayout();
        Content = root;

        bool isDark = App.MainWindowInstance?.IsDarkThemeActive ?? true;
        root.RequestedTheme = isDark ? ElementTheme.Dark : ElementTheme.Light;
        ImmersiveWindowHelper.ApplyImmersiveFrame(this, isDark);

        _pollTimer = new DispatcherTimer { Interval = TimeSpan.FromSeconds(2.5) };
        _pollTimer.Tick += (_, _) => _ = RefreshAsync();
        _pollTimer.Start();

        Closed += (_, _) =>
        {
            _closed = true;
            _pollTimer.Stop();
        };

        _ = RefreshAsync();
    }

    private FrameworkElement BuildLayout()
    {
        var root = new Grid { Padding = new Thickness(16), RowSpacing = 10 };
        root.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        root.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        root.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });

        // Top header bar
        var topBar = new Grid { ColumnSpacing = 10 };
        topBar.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        topBar.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        topBar.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

        var titleStack = new StackPanel { Spacing = 4 };
        titleStack.Children.Add(new TextBlock
        {
            Text = $"AI Agent Harness 控制台 · {_deviceName}",
            FontSize = 18,
            FontWeight = Microsoft.UI.Text.FontWeights.SemiBold
        });
        titleStack.Children.Add(_harnessBadgesPanel);
        Grid.SetColumn(titleStack, 0);
        topBar.Children.Add(titleStack);

        _hookBtn.Click += async (_, _) => await InstallClaudeHooksAsync();
        Grid.SetColumn(_hookBtn, 1);
        topBar.Children.Add(_hookBtn);

        var refreshBtn = new Button { Content = "刷新", CornerRadius = new CornerRadius(6) };
        refreshBtn.Click += (_, _) => _ = RefreshAsync();
        Grid.SetColumn(refreshBtn, 2);
        topBar.Children.Add(refreshBtn);

        Grid.SetRow(topBar, 0);
        root.Children.Add(topBar);

        Grid.SetRow(_approvalsContainer, 1);
        root.Children.Add(_approvalsContainer);

        // Split content (sessions left, timeline + composer right)
        var split = new Grid { ColumnSpacing = 12 };
        split.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(300) });
        split.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });

        _sessionsList.SelectionChanged += (_, _) =>
        {
            if (_sessionsList.SelectedIndex >= 0 && _sessionsList.SelectedIndex < _sessions.Count)
            {
                var s = _sessions[_sessionsList.SelectedIndex];
                _selectedHarness = s.Harness;
                _selectedSessionId = s.SessionId;
                _selectedCwd = s.Cwd;
                SelectHarnessCombo(s.Harness);
                _ = RefreshDetailAsync();
            }
        };

        var leftCard = new Border
        {
            CornerRadius = new CornerRadius(10),
            BorderThickness = new Thickness(1),
            BorderBrush = new SolidColorBrush(Color.FromArgb(40, 148, 163, 184)),
            Padding = new Thickness(8),
            Child = _sessionsList
        };
        Grid.SetColumn(leftCard, 0);
        split.Children.Add(leftCard);

        var rightGrid = new Grid { RowSpacing = 8 };
        rightGrid.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        rightGrid.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });
        rightGrid.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        rightGrid.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });

        var detailHeaderStack = new StackPanel { Spacing = 2 };
        detailHeaderStack.Children.Add(_detailHeader);
        detailHeaderStack.Children.Add(_detailSub);
        Grid.SetRow(detailHeaderStack, 0);
        rightGrid.Children.Add(detailHeaderStack);

        _timelineScroll.Content = _timelinePanel;
        var timelineCard = new Border
        {
            CornerRadius = new CornerRadius(10),
            BorderThickness = new Thickness(1),
            BorderBrush = new SolidColorBrush(Color.FromArgb(40, 148, 163, 184)),
            Padding = new Thickness(12),
            Child = _timelineScroll
        };
        Grid.SetRow(timelineCard, 1);
        rightGrid.Children.Add(timelineCard);

        var composer = new Grid { ColumnSpacing = 8 };
        composer.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        composer.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        composer.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

        Grid.SetColumn(_harnessSelect, 0);
        composer.Children.Add(_harnessSelect);

        _promptBox.KeyDown += (_, args) =>
        {
            if (args.Key == Windows.System.VirtualKey.Enter)
            {
                args.Handled = true;
                _ = SendPromptAsync();
            }
        };
        Grid.SetColumn(_promptBox, 1);
        composer.Children.Add(_promptBox);

        _sendBtn.Click += (_, _) => _ = SendPromptAsync();
        Grid.SetColumn(_sendBtn, 2);
        composer.Children.Add(_sendBtn);

        Grid.SetRow(composer, 2);
        rightGrid.Children.Add(composer);

        Grid.SetRow(_statusText, 3);
        rightGrid.Children.Add(_statusText);

        Grid.SetColumn(rightGrid, 1);
        split.Children.Add(rightGrid);

        Grid.SetRow(split, 2);
        root.Children.Add(split);
        return root;
    }

    private async Task RefreshAsync()
    {
        if (_refreshing || _closed) return;
        _refreshing = true;
        try
        {
            var (ok, json, reason) = await App.Engine.QuickLaunch.QueryRemoteAgentAsync(
                _targetDeviceId, "{\"op\":\"list\"}");
            if (_closed) return;
            if (!ok || string.IsNullOrWhiteSpace(json))
            {
                _statusText.Text = $"查询失败：{reason ?? "目标离线或未升级至 next-1.11"}";
                return;
            }

            using var doc = JsonDocument.Parse(json);
            var root = doc.RootElement;

            _harnessBadgesPanel.Children.Clear();
            if (root.TryGetProperty("harnesses", out var hArr) && hArr.ValueKind == JsonValueKind.Array)
            {
                foreach (var h in hArr.EnumerateArray())
                {
                    bool inst = h.TryGetProperty("installed", out var ie) && ie.ValueKind == JsonValueKind.True;
                    bool running = h.TryGetProperty("running", out var re) && re.ValueKind == JsonValueKind.True;
                    string name = GetStr(h, "name");
                    _harnessBadgesPanel.Children.Add(new Border
                    {
                        CornerRadius = new CornerRadius(999),
                        Padding = new Thickness(8, 2, 8, 2),
                        Background = new SolidColorBrush(running
                            ? Color.FromArgb(60, 16, 185, 129)
                            : (inst
                                ? Color.FromArgb(36, 59, 130, 246)
                                : Color.FromArgb(24, 148, 163, 184))),
                        Child = new TextBlock
                        {
                            Text = running ? $"● {name} 运行中" : (inst ? $"● {name}" : name),
                            FontSize = 11,
                            Opacity = (running || inst) ? 1.0 : 0.5
                        }
                    });
                }
            }

            bool hooksInstalled = root.TryGetProperty("claudeHooksInstalled", out var hi) && hi.ValueKind == JsonValueKind.True;
            _hookBtn.Content = hooksInstalled ? "Claude 审批 Hook 已接入 ✓" : "接入 Claude 审批 Hook";

            RenderApprovals(root);

            var nextSessions = new List<SessionEntry>();
            if (root.TryGetProperty("sessions", out var sArr) && sArr.ValueKind == JsonValueKind.Array)
            {
                foreach (var s in sArr.EnumerateArray())
                {
                    nextSessions.Add(new SessionEntry(
                        GetStr(s, "harness"),
                        GetStr(s, "sessionId"),
                        GetStr(s, "title"),
                        GetStr(s, "cwd"),
                        GetStr(s, "model"),
                        GetStr(s, "status"),
                        GetStr(s, "currentActivity"),
                        s.TryGetProperty("pendingApprovalCount", out var pc) ? pc.GetInt32() : 0));
                }
            }

            _sessions = nextSessions;
            _sessionsList.Items.Clear();
            int restoreIdx = -1;
            for (int i = 0; i < _sessions.Count; i++)
            {
                var s = _sessions[i];
                if (string.Equals(s.SessionId, _selectedSessionId, StringComparison.OrdinalIgnoreCase) &&
                    string.Equals(s.Harness, _selectedHarness, StringComparison.OrdinalIgnoreCase))
                {
                    restoreIdx = i;
                }
                _sessionsList.Items.Add(BuildSessionRow(s));
            }

            if (restoreIdx >= 0)
            {
                _sessionsList.SelectedIndex = restoreIdx;
                await RefreshDetailAsync();
            }
            else if (_sessions.Count > 0 && string.IsNullOrEmpty(_selectedSessionId))
            {
                _sessionsList.SelectedIndex = 0;
            }

            _statusText.Text = $"已发现 {_sessions.Count} 个近期会话 · 每 2.5 秒自动刷新";
        }
        catch (Exception ex)
        {
            if (!_closed) _statusText.Text = $"刷新异常：{ex.Message}";
        }
        finally
        {
            _refreshing = false;
        }
    }

    private void RenderApprovals(JsonElement root)
    {
        _approvalsPanel.Children.Clear();
        if (!root.TryGetProperty("pendingApprovals", out var arr) || arr.ValueKind != JsonValueKind.Array || arr.GetArrayLength() == 0)
        {
            _approvalsContainer.Visibility = Visibility.Collapsed;
            return;
        }

        _approvalsContainer.Visibility = Visibility.Visible;
        foreach (var item in arr.EnumerateArray())
        {
            string reqId = GetStr(item, "requestId");
            string title = GetStr(item, "title");
            string detail = GetStr(item, "detail");
            string kind = GetStr(item, "kind");

            var card = new StackPanel { Spacing = 6 };
            card.Children.Add(new TextBlock
            {
                Text = $"⚠ {title}",
                FontSize = 13.5,
                FontWeight = Microsoft.UI.Text.FontWeights.SemiBold
            });
            if (!string.IsNullOrWhiteSpace(detail))
            {
                card.Children.Add(new TextBlock
                {
                    Text = detail,
                    FontSize = 11.5,
                    TextWrapping = TextWrapping.Wrap,
                    MaxLines = 3,
                    Opacity = 0.85
                });
            }

            var btnRow = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
            var allowBtn = new Button { Content = kind == "question" ? "同意继续" : "允许调用", CornerRadius = new CornerRadius(6) };
            allowBtn.Click += async (_, _) => await SendDecisionAsync(reqId, "allow", string.Empty);
            var denyBtn = new Button { Content = "拒绝", CornerRadius = new CornerRadius(6) };
            denyBtn.Click += async (_, _) => await SendDecisionAsync(reqId, "deny", "Denied from Osmium");
            btnRow.Children.Add(allowBtn);
            btnRow.Children.Add(denyBtn);

            if (kind == "question")
            {
                var replyBox = new TextBox { PlaceholderText = "输入回复…", MinWidth = 220 };
                var replyBtn = new Button { Content = "回复", CornerRadius = new CornerRadius(6) };
                replyBtn.Click += async (_, _) => await SendDecisionAsync(reqId, "answer", replyBox.Text.Trim());
                btnRow.Children.Add(replyBox);
                btnRow.Children.Add(replyBtn);
            }

            card.Children.Add(btnRow);
            _approvalsPanel.Children.Add(card);
        }
    }

    private async Task RefreshDetailAsync()
    {
        if (_closed || string.IsNullOrEmpty(_selectedSessionId)) return;
        string req = JsonSerializer.Serialize(new
        {
            op = "detail",
            harness = _selectedHarness,
            sessionId = _selectedSessionId
        });
        var (ok, json, _) = await App.Engine.QuickLaunch.QueryRemoteAgentAsync(_targetDeviceId, req);
        if (_closed || !ok || string.IsNullOrWhiteSpace(json)) return;

        try
        {
            using var doc = JsonDocument.Parse(json);
            var r = doc.RootElement;
            _detailHeader.Text = $"{GetStr(r, "title")}  [{GetStr(r, "harness").ToUpperInvariant()}]";
            _detailSub.Text = $"{FormatStatus(GetStr(r, "status"))} · {GetStr(r, "model")} · {GetStr(r, "cwd")}";
            _timelinePanel.Children.Clear();

            if (r.TryGetProperty("events", out var evArr) && evArr.ValueKind == JsonValueKind.Array)
            {
                foreach (var ev in evArr.EnumerateArray())
                {
                    string role = GetStr(ev, "role");
                    string evTitle = GetStr(ev, "title");
                    string content = GetStr(ev, "content");
                    var accent = role switch
                    {
                        "reasoning" => Color.FromArgb(40, 168, 85, 247),
                        "tool_call" => Color.FromArgb(40, 56, 189, 248),
                        "question" => Color.FromArgb(55, 245, 158, 11),
                        "user" => Color.FromArgb(45, 59, 130, 246),
                        _ => Color.FromArgb(24, 148, 163, 184)
                    };
                    var itemPanel = new StackPanel { Spacing = 3 };
                    itemPanel.Children.Add(new TextBlock
                    {
                        Text = evTitle,
                        FontSize = 11.5,
                        FontWeight = Microsoft.UI.Text.FontWeights.SemiBold,
                        Opacity = 0.85
                    });
                    if (!string.IsNullOrWhiteSpace(content))
                    {
                        itemPanel.Children.Add(new TextBlock
                        {
                            Text = content,
                            FontSize = 12.5,
                            TextWrapping = TextWrapping.Wrap,
                            IsTextSelectionEnabled = true
                        });
                    }
                    _timelinePanel.Children.Add(new Border
                    {
                        CornerRadius = new CornerRadius(8),
                        Padding = new Thickness(10, 8, 10, 8),
                        Background = new SolidColorBrush(accent),
                        Child = itemPanel
                    });
                }
            }
            _timelineScroll.ChangeView(null, _timelineScroll.ScrollableHeight, null, true);
        }
        catch { }
    }

    private async Task SendPromptAsync()
    {
        string text = _promptBox.Text.Trim();
        if (string.IsNullOrEmpty(text)) return;
        string harness = (_harnessSelect.SelectedItem as ComboBoxItem)?.Tag?.ToString() ?? "claude";
        string sessionId = string.Equals(harness, _selectedHarness, StringComparison.OrdinalIgnoreCase)
            ? _selectedSessionId
            : string.Empty;

        _sendBtn.IsEnabled = false;
        _promptBox.Text = string.Empty;
        try
        {
            string req = JsonSerializer.Serialize(new
            {
                op = "send",
                harness,
                sessionId,
                cwd = _selectedCwd,
                prompt = text
            });
            var (ok, json, reason) = await App.Engine.QuickLaunch.QueryRemoteAgentAsync(_targetDeviceId, req);
            if (ok && !string.IsNullOrWhiteSpace(json))
            {
                using var doc = JsonDocument.Parse(json);
                bool rOk = doc.RootElement.TryGetProperty("ok", out var o) && o.ValueKind == JsonValueKind.True;
                _statusText.Text = rOk ? GetStr(doc.RootElement, "message") : GetStr(doc.RootElement, "error");
                string newSid = GetStr(doc.RootElement, "sessionId");
                if (rOk && !string.IsNullOrWhiteSpace(newSid))
                {
                    _selectedHarness = harness;
                    _selectedSessionId = newSid;
                }
                await RefreshAsync();
            }
            else
            {
                _statusText.Text = $"发送失败：{reason}";
            }
        }
        finally
        {
            _sendBtn.IsEnabled = true;
        }
    }

    private async Task SendDecisionAsync(string requestId, string decision, string answer)
    {
        string req = JsonSerializer.Serialize(new { op = "approve", requestId, decision, answer });
        var (ok, _, reason) = await App.Engine.QuickLaunch.QueryRemoteAgentAsync(_targetDeviceId, req);
        _statusText.Text = ok ? "已提交审批决策" : $"提交失败：{reason}";
        await RefreshAsync();
    }

    private async Task InstallClaudeHooksAsync()
    {
        _hookBtn.IsEnabled = false;
        try
        {
            var (ok, json, reason) = await App.Engine.QuickLaunch.QueryRemoteAgentAsync(
                _targetDeviceId, "{\"op\":\"install_hooks\"}");
            if (ok && !string.IsNullOrWhiteSpace(json))
            {
                using var doc = JsonDocument.Parse(json);
                _statusText.Text = GetStr(doc.RootElement, "message");
                await RefreshAsync();
            }
            else
            {
                _statusText.Text = $"接入失败：{reason}";
            }
        }
        finally
        {
            _hookBtn.IsEnabled = true;
        }
    }

    private static StackPanel BuildSessionRow(SessionEntry s)
    {
        var panel = new StackPanel { Spacing = 3, Padding = new Thickness(4, 6, 4, 6) };
        var top = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6 };
        var dotColor = s.Status switch
        {
            "waiting_approval" or "waiting_question" => Color.FromArgb(255, 245, 158, 11),
            "tool_call" => Color.FromArgb(255, 56, 189, 248),
            "reasoning" => Color.FromArgb(255, 168, 85, 247),
            "running" => Color.FromArgb(255, 34, 197, 94),
            _ => Color.FromArgb(255, 148, 163, 184)
        };
        top.Children.Add(new Border
        {
            Width = 8, Height = 8, CornerRadius = new CornerRadius(4),
            Background = new SolidColorBrush(dotColor),
            VerticalAlignment = VerticalAlignment.Center
        });
        top.Children.Add(new TextBlock
        {
            Text = s.Harness.ToUpperInvariant(),
            FontSize = 10.5,
            FontWeight = Microsoft.UI.Text.FontWeights.Bold,
            Opacity = 0.8
        });
        top.Children.Add(new TextBlock
        {
            Text = FormatStatus(s.Status),
            FontSize = 10.5,
            Opacity = 0.7
        });
        panel.Children.Add(top);
        panel.Children.Add(new TextBlock
        {
            Text = string.IsNullOrWhiteSpace(s.Title) ? s.SessionId : s.Title,
            FontSize = 13,
            FontWeight = Microsoft.UI.Text.FontWeights.SemiBold,
            TextTrimming = TextTrimming.CharacterEllipsis
        });
        if (!string.IsNullOrWhiteSpace(s.CurrentActivity))
        {
            panel.Children.Add(new TextBlock
            {
                Text = s.CurrentActivity,
                FontSize = 11.5,
                Opacity = 0.7,
                TextTrimming = TextTrimming.CharacterEllipsis
            });
        }
        return panel;
    }

    private void SelectHarnessCombo(string harness)
    {
        for (int i = 0; i < _harnessSelect.Items.Count; i++)
        {
            if (_harnessSelect.Items[i] is ComboBoxItem cbi &&
                string.Equals(cbi.Tag?.ToString(), harness, StringComparison.OrdinalIgnoreCase))
            {
                _harnessSelect.SelectedIndex = i;
                return;
            }
        }
    }

    private static string FormatStatus(string status) => status switch
    {
        "waiting_approval" => "等待工具审批",
        "waiting_question" => "等待回答提问",
        "tool_call" => "正在调用工具",
        "reasoning" => "推理思考中",
        "running" => "执行中",
        "error" => "执行出错",
        _ => "空闲"
    };

    private static string GetStr(JsonElement el, string prop)
        => el.TryGetProperty(prop, out var v) && v.ValueKind == JsonValueKind.String ? (v.GetString() ?? string.Empty) : string.Empty;

    [System.Runtime.InteropServices.DllImport("user32.dll")]
    private static extern uint GetDpiForWindow(IntPtr hwnd);

    private sealed record SessionEntry(
        string Harness,
        string SessionId,
        string Title,
        string Cwd,
        string Model,
        string Status,
        string CurrentActivity,
        int PendingApprovalCount);
}
