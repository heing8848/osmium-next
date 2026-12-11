using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Imaging;
using Microsoft.UI.Xaml.Navigation;
using Osmium.Core.Models;
using Osmium.Core.Services;
using Windows.ApplicationModel.DataTransfer;
using Windows.Storage.Streams;
using Windows.System;
using Windows.UI;

namespace Osmium.App.Views;

public sealed partial class NotificationsPage : Page
{
    private bool _suppressEvents;
    private string _activeFilter = "all";

    public NotificationsPage()
    {
        InitializeComponent();
        Loaded += NotificationsPage_Loaded;
        Unloaded += NotificationsPage_Unloaded;
    }

    protected override void OnNavigatedTo(NavigationEventArgs e)
    {
        base.OnNavigatedTo(e);
        App.Engine.NotificationMirror.MarkAllRead();
    }

    private void NotificationsPage_Loaded(object sender, RoutedEventArgs e)
    {
        _suppressEvents = true;
        MirrorEnabledSwitch.IsOn = App.Engine.SettingsService.Settings.EnableNotificationMirroring;
        _suppressEvents = false;

        App.Engine.NotificationMirror.MarkAllRead();
        App.Engine.NotificationMirror.HistoryChanged += OnHistoryChanged;
        App.Engine.AccountService.SameAccountDevicesChanged += OnDevicesChanged;

        UpdateSyncStatusText();
        RebuildTargetDeviceCombo();
        RebuildTimeline();
    }

    private void UpdateSyncStatusText()
    {
        bool enabled = App.Engine.SettingsService.Settings.EnableNotificationMirroring;
        int port = App.Engine.Signaling.ActiveDirectPeerPort;
        int queued = App.Engine.NotificationMirror.PendingRetryCount;
        string queueNote = queued > 0 ? $" · 待补发 {queued} 条" : string.Empty;
        SyncStatusText.Text = enabled
            ? $"已启用跨设备通知双向同步（TCP {(port > 0 ? port : 47991)} 监听中 · 自动镜像 Codex/Antigravity/系统通知{queueNote}）"
            : "已暂停系统通知自动镜像（仍可随时使用下方「信息传递助手」收发消息）";
    }

    private void NotificationsPage_Unloaded(object sender, RoutedEventArgs e)
    {
        App.Engine.NotificationMirror.HistoryChanged -= OnHistoryChanged;
        App.Engine.AccountService.SameAccountDevicesChanged -= OnDevicesChanged;
    }

    private void OnHistoryChanged()
    {
        DispatcherQueue.TryEnqueue(() =>
        {
            App.Engine.NotificationMirror.MarkAllRead();
            RebuildTimeline();
        });
    }

    private void OnDevicesChanged(IReadOnlyList<AccountDeviceDto> _)
    {
        DispatcherQueue.TryEnqueue(RebuildTargetDeviceCombo);
    }

    private void RebuildTargetDeviceCombo()
    {
        string prevTag = (TargetDeviceCombo.SelectedItem as ComboBoxItem)?.Tag as string ?? string.Empty;
        string localId = DeviceIdentity.NormalizeDeviceId(App.Engine.SettingsService.Identity.DeviceId);
        var onlinePeers = App.Engine.AccountService.SameAccountDevices
            .Where(d => d.IsOnline &&
                        !string.Equals(DeviceIdentity.NormalizeDeviceId(d.DeviceId), localId, StringComparison.Ordinal))
            .ToList();

        TargetDeviceCombo.Items.Clear();
        TargetDeviceCombo.Items.Add(new ComboBoxItem
        {
            Content = onlinePeers.Count > 0 ? $"全部在线设备 ({onlinePeers.Count})" : "局域网/Tailscale 自动探测",
            Tag = string.Empty
        });
        foreach (var peer in onlinePeers)
        {
            string norm = DeviceIdentity.NormalizeDeviceId(peer.DeviceId);
            TargetDeviceCombo.Items.Add(new ComboBoxItem
            {
                Content = string.IsNullOrWhiteSpace(peer.DeviceName) ? DeviceIdentity.FormatDeviceId(norm) : peer.DeviceName,
                Tag = norm
            });
        }

        int sel = 0;
        for (int i = 0; i < TargetDeviceCombo.Items.Count; i++)
        {
            if (TargetDeviceCombo.Items[i] is ComboBoxItem cbi &&
                string.Equals(cbi.Tag as string, prevTag, StringComparison.Ordinal))
            {
                sel = i;
                break;
            }
        }
        TargetDeviceCombo.SelectedIndex = sel;
    }

    private void MirrorEnabledSwitch_Toggled(object sender, RoutedEventArgs e)
    {
        if (_suppressEvents) return;
        App.Engine.SettingsService.Settings.EnableNotificationMirroring = MirrorEnabledSwitch.IsOn;
        App.Engine.SettingsService.SaveSettings();
        App.MainWindowInstance?.SyncTrayIconVisibility();
        UpdateSyncStatusText();
    }

    private void Filter_Changed(object sender, RoutedEventArgs e)
    {
        if (NotificationListPanel == null) return;
        if (FilterOtpBtn?.IsChecked == true) _activeFilter = "otp";
        else if (FilterMsgBtn?.IsChecked == true) _activeFilter = "message";
        else if (FilterSysBtn?.IsChecked == true) _activeFilter = "notification";
        else _activeFilter = "all";
        RebuildTimeline();
    }

    private void QuickMsgBox_KeyDown(object sender, KeyRoutedEventArgs e)
    {
        if (e.Key == VirtualKey.Enter)
        {
            e.Handled = true;
            _ = SendQuickMessageAsync();
        }
    }

    private void SendQuickMsgBtn_Click(object sender, RoutedEventArgs e)
    {
        _ = SendQuickMessageAsync();
    }

    private async Task SendQuickMessageAsync()
    {
        string text = (QuickMsgBox.Text ?? string.Empty).Trim();
        if (string.IsNullOrEmpty(text)) return;

        string targetId = (TargetDeviceCombo.SelectedItem as ComboBoxItem)?.Tag as string ?? string.Empty;
        SendQuickMsgBtn.IsEnabled = false;
        DeliveryResultText.Text = "正在直连发送…";
        try
        {
            string localName = string.IsNullOrWhiteSpace(App.Engine.SettingsService.Identity.DeviceName)
                ? Environment.MachineName
                : App.Engine.SettingsService.Identity.DeviceName;
            var res = await App.Engine.NotificationMirror.BroadcastLocalNotificationAsync(
                appName: "信息传递助手",
                title: $"来自 {localName}",
                body: text,
                kind: "message",
                forceEvenIfMirrorDisabled: true,
                targetDeviceId: string.IsNullOrEmpty(targetId) ? null : targetId);
            DeliveryResultText.Text = res.SummaryMessage;
            if (res.DeliveredCount > 0)
            {
                QuickMsgBox.Text = string.Empty;
            }
        }
        finally
        {
            SendQuickMsgBtn.IsEnabled = true;
        }
    }

    private async void SendTestBtn_Click(object sender, RoutedEventArgs e)
    {
        string targetId = (TargetDeviceCombo.SelectedItem as ComboBoxItem)?.Tag as string ?? string.Empty;
        SendTestBtn.IsEnabled = false;
        DeliveryResultText.Text = "正在发送测试通知…";
        try
        {
            string localName = string.IsNullOrWhiteSpace(App.Engine.SettingsService.Identity.DeviceName)
                ? Environment.MachineName
                : App.Engine.SettingsService.Identity.DeviceName;
            var res = await App.Engine.NotificationMirror.BroadcastLocalNotificationAsync(
                appName: "Osmium Next",
                title: "跨设备通知测试",
                body: $"验证码 648291 · 来自「{localName}」的直连推送测试",
                kind: "test",
                forceEvenIfMirrorDisabled: true,
                targetDeviceId: string.IsNullOrEmpty(targetId) ? null : targetId);
            DeliveryResultText.Text = res.SummaryMessage;
        }
        finally
        {
            SendTestBtn.IsEnabled = true;
        }
    }

    private void ClearHistoryBtn_Click(object sender, RoutedEventArgs e)
    {
        App.Engine.NotificationMirror.ClearHistory();
    }

    private void RebuildTimeline()
    {
        var all = App.Engine.NotificationMirror.GetRecentNotifications();
        var filtered = all.Where(n => _activeFilter switch
        {
            "otp" => !string.IsNullOrWhiteSpace(n.OtpCode),
            "message" => n.Kind is "message" or "test",
            "notification" => n.Kind == "notification",
            _ => true
        }).ToList();

        NotificationListPanel.Children.Clear();
        EmptyStatePanel.Visibility = filtered.Count == 0 ? Visibility.Visible : Visibility.Collapsed;
        TimelineScroll.Visibility = filtered.Count > 0 ? Visibility.Visible : Visibility.Collapsed;

        foreach (var item in filtered)
        {
            NotificationListPanel.Children.Add(BuildNotificationCard(item));
        }
    }

    private UIElement BuildNotificationCard(MirroredNotificationDto item)
    {
        bool outgoing = string.Equals(item.Direction, "outgoing", StringComparison.OrdinalIgnoreCase);
        var accent = outgoing ? Color.FromArgb(255, 56, 189, 248) : Color.FromArgb(255, 34, 197, 94);

        var card = new Border
        {
            CornerRadius = new CornerRadius(10),
            Padding = new Thickness(14, 12, 14, 12),
            Background = (Brush)Application.Current.Resources["CardBackgroundFillColorDefaultBrush"],
            BorderBrush = (Brush)Application.Current.Resources["CardStrokeColorDefaultBrush"],
            BorderThickness = new Thickness(1)
        };

        var cardRow = new Grid { ColumnSpacing = 12 };
        cardRow.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        cardRow.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });

        var logoBadge = BuildAppLogoElement(item.AppName, item.AppIconDataUri);
        logoBadge.VerticalAlignment = VerticalAlignment.Top;
        logoBadge.Margin = new Thickness(0, 2, 0, 0);
        Grid.SetColumn(logoBadge, 0);
        cardRow.Children.Add(logoBadge);

        var root = new StackPanel { Spacing = 6 };
        Grid.SetColumn(root, 1);
        cardRow.Children.Add(root);

        // Top metadata row
        var topRow = new Grid { ColumnSpacing = 8 };
        topRow.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        topRow.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        topRow.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

        var badge = new Border
        {
            CornerRadius = new CornerRadius(5),
            Padding = new Thickness(7, 2, 7, 2),
            Background = new SolidColorBrush(Color.FromArgb(36, accent.R, accent.G, accent.B)),
            Child = new TextBlock
            {
                Text = outgoing
                    ? $"发出 · {(string.IsNullOrWhiteSpace(item.TargetSummary) ? "在线设备" : item.TargetSummary)}"
                    : $"来自 {item.SourceDeviceName}",
                FontSize = 11.5,
                FontWeight = Microsoft.UI.Text.FontWeights.SemiBold,
                Foreground = new SolidColorBrush(accent)
            }
        };
        Grid.SetColumn(badge, 0);
        topRow.Children.Add(badge);

        var appMeta = new TextBlock
        {
            Text = $"{item.AppName}  ·  {item.TransportLabel}",
            FontSize = 11.5,
            VerticalAlignment = VerticalAlignment.Center,
            Foreground = (Brush)Application.Current.Resources["TextFillColorSecondaryBrush"],
            TextTrimming = TextTrimming.CharacterEllipsis
        };
        Grid.SetColumn(appMeta, 1);
        topRow.Children.Add(appMeta);

        string timeStr = item.TimestampMs > 0
            ? DateTimeOffset.FromUnixTimeMilliseconds(item.TimestampMs).ToLocalTime().ToString("MM-dd HH:mm:ss")
            : string.Empty;
        var timeTb = new TextBlock
        {
            Text = timeStr,
            FontSize = 11,
            VerticalAlignment = VerticalAlignment.Center,
            Foreground = (Brush)Application.Current.Resources["TextFillColorTertiaryBrush"]
        };
        Grid.SetColumn(timeTb, 2);
        topRow.Children.Add(timeTb);
        root.Children.Add(topRow);

        if (!string.IsNullOrWhiteSpace(item.Title))
        {
            root.Children.Add(new TextBlock
            {
                Text = item.Title,
                FontSize = 14,
                FontWeight = Microsoft.UI.Text.FontWeights.SemiBold,
                TextWrapping = TextWrapping.Wrap
            });
        }

        if (!string.IsNullOrWhiteSpace(item.Body) && !string.Equals(item.Body, item.Title, StringComparison.Ordinal))
        {
            root.Children.Add(new TextBlock
            {
                Text = item.Body,
                FontSize = 13,
                TextWrapping = TextWrapping.Wrap,
                Foreground = (Brush)Application.Current.Resources["TextFillColorSecondaryBrush"]
            });
        }

        var actions = new StackPanel
        {
            Orientation = Orientation.Horizontal,
            Spacing = 8,
            Margin = new Thickness(0, 4, 0, 0)
        };

        if (!string.IsNullOrWhiteSpace(item.OtpCode))
        {
            string otp = item.OtpCode;
            var otpBtn = new Button
            {
                Content = $"复制验证码 {otp}",
                Style = (Style)Application.Current.Resources["AccentButtonStyle"],
                CornerRadius = new CornerRadius(6),
                Padding = new Thickness(10, 4, 10, 4)
            };
            otpBtn.Click += (_, _) =>
            {
                CopyText(otp);
                otpBtn.Content = $"已复制 {otp}";
            };
            actions.Children.Add(otpBtn);
        }

        var copyBtn = new Button
        {
            Content = "复制正文",
            CornerRadius = new CornerRadius(6),
            Padding = new Thickness(10, 4, 10, 4)
        };
        string fullText = string.IsNullOrWhiteSpace(item.Body) ? item.Title : item.Body;
        copyBtn.Click += (_, _) =>
        {
            CopyText(fullText);
            copyBtn.Content = "已复制";
        };
        actions.Children.Add(copyBtn);

        var delBtn = new Button
        {
            Content = "删除",
            CornerRadius = new CornerRadius(6),
            Padding = new Thickness(10, 4, 10, 4)
        };
        string itemId = item.Id;
        delBtn.Click += (_, _) => App.Engine.NotificationMirror.DeleteNotification(itemId);
        actions.Children.Add(delBtn);

        root.Children.Add(actions);
        card.Child = cardRow;
        return card;
    }

    private static FrameworkElement BuildAppLogoElement(string appName, string? iconDataUri)
    {
        var (bgColor, label) = ResolveAppBrandBadge(appName);
        var host = new Border
        {
            Width = 36,
            Height = 36,
            CornerRadius = new CornerRadius(9),
            Background = new SolidColorBrush(bgColor),
            BorderBrush = new SolidColorBrush(Color.FromArgb(40, 255, 255, 255)),
            BorderThickness = new Thickness(1),
            Child = new TextBlock
            {
                Text = label,
                FontSize = label.Length <= 2 ? 14 : 11,
                FontWeight = Microsoft.UI.Text.FontWeights.Bold,
                Foreground = new SolidColorBrush(Color.FromArgb(255, 255, 255, 255)),
                HorizontalAlignment = HorizontalAlignment.Center,
                VerticalAlignment = VerticalAlignment.Center
            }
        };

        if (!string.IsNullOrWhiteSpace(iconDataUri))
        {
            _ = TryLoadDataUriIntoHostAsync(host, iconDataUri);
        }
        return host;
    }

    private static async Task TryLoadDataUriIntoHostAsync(Border host, string dataUri)
    {
        try
        {
            int comma = dataUri.IndexOf(',');
            string b64 = comma >= 0 ? dataUri[(comma + 1)..] : dataUri;
            byte[] bytes = Convert.FromBase64String(b64);
            if (bytes.Length == 0) return;

            var bmp = new BitmapImage();
            using var ras = new InMemoryRandomAccessStream();
            using (var dw = new DataWriter(ras.GetOutputStreamAt(0)))
            {
                dw.WriteBytes(bytes);
                await dw.StoreAsync();
                dw.DetachStream();
            }
            ras.Seek(0);
            await bmp.SetSourceAsync(ras);

            host.Background = new SolidColorBrush(Color.FromArgb(18, 148, 163, 184));
            host.Child = new Image
            {
                Source = bmp,
                Width = 28,
                Height = 28,
                Stretch = Stretch.Uniform,
                HorizontalAlignment = HorizontalAlignment.Center,
                VerticalAlignment = VerticalAlignment.Center
            };
        }
        catch
        {
        }
    }

    private static (Color Bg, string Label) ResolveAppBrandBadge(string? appName)
    {
        string name = (appName ?? string.Empty).Trim();
        string lower = name.ToLowerInvariant();
        if (lower.Contains("codex")) return (Color.FromArgb(255, 16, 163, 127), "CX");
        if (lower.Contains("antigravity")) return (Color.FromArgb(255, 59, 130, 246), "AG");
        if (lower.Contains("claude")) return (Color.FromArgb(255, 217, 119, 87), "CL");
        if (lower.Contains("hermes")) return (Color.FromArgb(255, 124, 58, 237), "HM");
        if (lower.Contains("opencode")) return (Color.FromArgb(255, 37, 99, 235), "OC");
        if (lower.Contains("微信") || lower.Contains("wechat")) return (Color.FromArgb(255, 7, 193, 96), "微");
        if (lower == "qq" || lower.Contains("tencent")) return (Color.FromArgb(255, 18, 183, 245), "QQ");
        if (lower.Contains("telegram")) return (Color.FromArgb(255, 38, 165, 228), "TG");
        if (lower.Contains("discord")) return (Color.FromArgb(255, 88, 101, 242), "DC");
        if (lower.Contains("飞书") || lower.Contains("lark") || lower.Contains("feishu")) return (Color.FromArgb(255, 51, 112, 255), "飞");
        if (lower.Contains("钉钉") || lower.Contains("dingtalk")) return (Color.FromArgb(255, 0, 137, 255), "钉");
        if (lower.Contains("osmium") || lower.Contains("信息")) return (Color.FromArgb(255, 14, 165, 233), "OS");
        string first = string.IsNullOrEmpty(name) ? "通" : name[..1].ToUpperInvariant();
        return (Color.FromArgb(255, 71, 85, 105), first);
    }

    private static void CopyText(string text)
    {
        if (string.IsNullOrEmpty(text)) return;
        var dp = new DataPackage();
        dp.SetText(text);
        Clipboard.SetContent(dp);
    }
}
