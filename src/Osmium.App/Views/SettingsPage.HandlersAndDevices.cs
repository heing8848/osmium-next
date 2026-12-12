using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Animation;
using Microsoft.UI.Xaml.Navigation;
using Osmium.App.Helpers;
using Osmium.App.Services;
using Osmium.Core.Models;
using Osmium.Core.Network;
using Osmium.Core.Services;

namespace Osmium.App.Views;

public sealed partial class SettingsPage : Page
{
    private bool _selectingPrivacyWallpaper;

    private void RefreshPrivacyWallpaperButtons()
    {
        bool custom = App.Engine.SettingsService.Settings.HostUsePrivacyWallpaper;
        bool canEdit = !_selectingPrivacyWallpaper && !App.Engine.Coordinator.IsHostStreaming;
        HostPrivacyWallpaperBtn.Content = LocalizationService.GetString(custom
            ? "Host_PrivacyWallpaperChange"
            : "Host_PrivacyWallpaperChoose");
        HostPrivacyWallpaperBtn.IsEnabled = canEdit;
        HostResetPrivacyWallpaperBtn.Visibility = custom ? Visibility.Visible : Visibility.Collapsed;
        HostResetPrivacyWallpaperBtn.IsEnabled = canEdit;
    }

    private async void HostPrivacyWallpaperBtn_Click(object sender, RoutedEventArgs e)
    {
        if (_selectingPrivacyWallpaper || App.Engine.Coordinator.IsHostStreaming ||
            App.MainWindowInstance is not { } window)
            return;

        var settings = App.Engine.SettingsService;
        _selectingPrivacyWallpaper = true;
        RefreshPrivacyWallpaperButtons();
        string? stagingPath = null;
        try
        {
            var picker = new Microsoft.Windows.Storage.Pickers.FileOpenPicker(window.AppWindow.Id);
            foreach (string ext in new[] { ".jpg", ".jpeg", ".png", ".bmp" }) picker.FileTypeFilter.Add(ext);
            var picked = await picker.PickSingleFileAsync();
            if (picked == null || App.Engine.Coordinator.IsHostStreaming) return;

            var jpeg = await WindowsWallpaperHelper.ReadPrivacyWallpaperAsync(picked.Path);
            if (jpeg == null) throw new InvalidDataException("Invalid privacy wallpaper image");
            if (App.Engine.Coordinator.IsHostStreaming) return;

            string name = WindowsWallpaperHelper.PrivacyWallpaperFileName;
            string target = Path.Combine(settings.DataDirectory, name);
            stagingPath = Path.Combine(settings.DataDirectory, $"{Guid.NewGuid():N}.tmp");
            await File.WriteAllBytesAsync(stagingPath, jpeg);
            if (App.Engine.Coordinator.IsHostStreaming) return;
            File.Move(stagingPath, target, overwrite: true);
            stagingPath = null;
            ServiceAutoStartHelper.SyncProfileFileToService(target, name);
            settings.Settings.HostUsePrivacyWallpaper = true;
            settings.SaveSettings();
        }
        catch (Exception ex)
        {
            App.Engine.Logging.Warn($"Could not set privacy screen wallpaper: {ex.Message}");
            if (XamlRoot != null)
            {
                var dialog = new ContentDialog
                {
                    XamlRoot = XamlRoot,
                    RequestedTheme = ActualTheme,
                    Title = LocalizationService.GetString("Host_PrivacyWallpaper"),
                    Content = LocalizationService.GetString("Host_PrivacyWallpaperError"),
                    CloseButtonText = LocalizationService.GetString("Dialog_Ok")
                };
                await dialog.ShowAsync();
            }
        }
        finally
        {
            if (stagingPath != null)
            {
                try
                {
                    File.Delete(stagingPath);
                }
                catch (IOException)
                {
                }
                catch (UnauthorizedAccessException)
                {
                }
            }

            _selectingPrivacyWallpaper = false;
            RefreshPrivacyWallpaperButtons();
        }
    }

    private void HostResetPrivacyWallpaperBtn_Click(object sender, RoutedEventArgs e)
    {
        if (_selectingPrivacyWallpaper || App.Engine.Coordinator.IsHostStreaming) return;
        var settings = App.Engine.SettingsService;
        settings.Settings.HostUsePrivacyWallpaper = false;
        settings.SaveSettings();
        RefreshPrivacyWallpaperButtons();
    }

    private void NotificationMirrorSwitch_Toggled(object sender, RoutedEventArgs e)
    {
        if (_loading) return;
        App.Engine.SettingsService.Settings.EnableNotificationMirroring = NotificationMirrorSwitch.IsOn;
        App.Engine.SettingsService.SaveSettings();
        App.MainWindowInstance?.SyncTrayIconVisibility();
    }

    private async void TestNotifyMirrorBtn_Click(object sender, RoutedEventArgs e)
    {
        TestNotifyMirrorBtn.IsEnabled = false;
        if (NotifyMirrorStatusText != null)
        {
            NotifyMirrorStatusText.Text = "正在通过局域网 / Tailscale 直连探测并发送测试通知...";
            NotifyMirrorStatusText.Visibility = Visibility.Visible;
        }
        try
        {
            var res = await App.Engine.NotificationMirror.BroadcastLocalNotificationAsync(
                appName: "Osmium Next",
                title: "跨设备通知同步测试",
                body: $"来自 {Environment.MachineName} 的直连测试通知（验证码示例 849201）",
                kind: "test",
                forceEvenIfMirrorDisabled: true);
            if (NotifyMirrorStatusText != null)
            {
                NotifyMirrorStatusText.Text = res.SummaryMessage;
                NotifyMirrorStatusText.Visibility = Visibility.Visible;
            }
        }
        finally
        {
            TestNotifyMirrorBtn.IsEnabled = true;
        }
    }

    private void QuickMessageBox_KeyDown(object sender, Microsoft.UI.Xaml.Input.KeyRoutedEventArgs e)
    {
        if (e.Key == Windows.System.VirtualKey.Enter)
        {
            SendQuickMessageBtn_Click(sender, e);
        }
    }

    private async void SendQuickMessageBtn_Click(object sender, RoutedEventArgs e)
    {
        string text = QuickMessageBox?.Text?.Trim() ?? string.Empty;
        if (string.IsNullOrEmpty(text)) return;
        if (SendQuickMessageBtn != null) SendQuickMessageBtn.IsEnabled = false;
        if (NotifyMirrorStatusText != null)
        {
            NotifyMirrorStatusText.Text = "正在发送快捷消息...";
            NotifyMirrorStatusText.Visibility = Visibility.Visible;
        }
        try
        {
            var res = await App.Engine.NotificationMirror.BroadcastLocalNotificationAsync(
                appName: "信息传递助手",
                title: $"来自 {Environment.MachineName} 的消息",
                body: text,
                kind: "message",
                forceEvenIfMirrorDisabled: true);
            if (NotifyMirrorStatusText != null)
            {
                NotifyMirrorStatusText.Text = res.SummaryMessage;
                NotifyMirrorStatusText.Visibility = Visibility.Visible;
            }
            if (res.DeliveredCount > 0 && QuickMessageBox != null)
            {
                QuickMessageBox.Text = string.Empty;
            }
        }
        finally
        {
            if (SendQuickMessageBtn != null) SendQuickMessageBtn.IsEnabled = true;
        }
    }

    private void NetworkSetting_Toggled(object sender, RoutedEventArgs e)
    {
        if (_loading) return;
        var network = App.Engine.SettingsService.Settings.Network;
        if (ReferenceEquals(sender, TailscaleSwitch)) network.PreferTailscale = TailscaleSwitch.IsOn;
        if (ReferenceEquals(sender, NetworkDiagnosticsSwitch))
            network.EnableConnectionDiagnostics = NetworkDiagnosticsSwitch.IsOn;
        App.Engine.SettingsService.SaveSettings();
    }

    private void AutoNetworkOption_Toggled(object sender, RoutedEventArgs e)
    {
        if (_loading) return;
        var network = App.Engine.SettingsService.Settings.Network;
        if (ReferenceEquals(sender, AutoUpnpSwitch)) network.AutoUpnpPortMapping = AutoUpnpSwitch.IsOn;
        if (ReferenceEquals(sender, AutoFirewallSwitch)) network.AutoConfigureFirewall = AutoFirewallSwitch.IsOn;
        App.Engine.SettingsService.SaveSettings();
        _ = App.Engine.NetworkAutoConfig.RefreshReadinessAsync(allowSilentAutoFix: false);
    }

    private void PersistentUdpPortBox_ValueChanged(NumberBox sender, NumberBoxValueChangedEventArgs args)
    {
        if (_loading) return;
        int val = double.IsNaN(sender.Value) ? 0 : Math.Clamp((int)sender.Value, 0, 65535);
        if (val is > 0 and < 1024) val = 0;
        var network = App.Engine.SettingsService.Settings.Network;
        network.PersistentDirectUdpPort = val;
        App.Engine.SettingsService.SaveSettings();
        int effPort = App.Engine.NetworkAutoConfig.EnsurePersistentUdpPort();
        App.Engine.NetworkAutoConfig.PublishPreferredUdpPortEnv(effPort);
        _ = App.Engine.NetworkAutoConfig.RefreshReadinessAsync(allowSilentAutoFix: false);
    }

    private void ApplyNetworkReadinessSnapshot(NetworkReadinessSnapshot snap)
    {
        if (ReadinessFirewallBadge == null || ReadinessUpnpBadge == null) return;

        void SetPill(Border pill, TextBlock label, string text, string state)
        {
            label.Text = text;
            if (state == "warn")
            {
                bool dark = ActualTheme == ElementTheme.Dark;
                pill.Background = new SolidColorBrush(dark
                    ? Windows.UI.Color.FromArgb(255, 66, 46, 16)
                    : Windows.UI.Color.FromArgb(255, 254, 243, 199));
                label.Foreground = new SolidColorBrush(dark
                    ? Windows.UI.Color.FromArgb(255, 251, 191, 36)
                    : Windows.UI.Color.FromArgb(255, 180, 83, 9));
                return;
            }
            string bgKey = state == "ok" ? "OsmiumBadgeSuccessBg" : "OsmiumBadgeNeutralBg";
            string fgKey = state == "ok" ? "OsmiumBadgeSuccessFg" : "OsmiumBadgeNeutralFg";
            if (Application.Current.Resources.TryGetValue(bgKey, out var bgObj) && bgObj is Brush bg)
                pill.Background = bg;
            if (Application.Current.Resources.TryGetValue(fgKey, out var fgObj) && fgObj is Brush fg)
                label.Foreground = fg;
        }

        if (!snap.FirewallChecked)
            SetPill(ReadinessFirewallPill, ReadinessFirewallBadge, "检测中", "neutral");
        else if (snap.FirewallAllowed)
            SetPill(ReadinessFirewallPill, ReadinessFirewallBadge, "已放行", "ok");
        else
            SetPill(ReadinessFirewallPill, ReadinessFirewallBadge, "待放行", "warn");
        ReadinessFirewallDetail.Text = snap.FirewallSummary;

        if (!snap.UpnpAttempted)
            SetPill(ReadinessUpnpPill, ReadinessUpnpBadge, "未开启", "neutral");
        else if (snap.UpnpMapped)
            SetPill(ReadinessUpnpPill, ReadinessUpnpBadge, "映射成功", "ok");
        else if (snap.UpnpBehindCgnat)
            SetPill(ReadinessUpnpPill, ReadinessUpnpBadge, "对称打洞", "ok");
        else
            SetPill(ReadinessUpnpPill, ReadinessUpnpBadge, "未发现", "neutral");
        ReadinessUpnpDetail.Text = $"{snap.UpnpSummary}（本地固定端口：{snap.PreferredUdpPort}）";

        SetPill(ReadinessChannelsPill, ReadinessChannelsBadge,
            snap.DetectedChannels.Count > 1 ? $"{snap.DetectedChannels.Count} 条通路" : "基础通路",
            snap.DetectedChannels.Count > 1 ? "ok" : "neutral");
        ReadinessChannelsDetail.Text = snap.ChannelsSummary;

        if (snap.WolReady && snap.FastStartupDisabled)
            SetPill(ReadinessWolPill, ReadinessWolBadge, "已就绪", "ok");
        else if (snap.WolReady || snap.FastStartupDisabled)
            SetPill(ReadinessWolPill, ReadinessWolBadge, "部分就绪", "warn");
        else
            SetPill(ReadinessWolPill, ReadinessWolBadge, "待配置", "warn");
        ReadinessWolDetail.Text = snap.WolSummary;

        if (PersistentUdpPortBox != null && !_loading && (int)PersistentUdpPortBox.Value != snap.PreferredUdpPort)
        {
            bool prev = _loading;
            _loading = true;
            PersistentUdpPortBox.Value = snap.PreferredUdpPort;
            _loading = prev;
        }
    }

    private async void BtnRefreshNetworkReadiness_Click(object sender, RoutedEventArgs e)
    {
        BtnRefreshNetworkReadiness.IsEnabled = false;
        BtnOneClickNetworkOptimize.IsEnabled = false;
        try
        {
            var snap = await App.Engine.NetworkAutoConfig.RefreshReadinessAsync(allowSilentAutoFix: false);
            ApplyNetworkReadinessSnapshot(snap);
        }
        finally
        {
            BtnRefreshNetworkReadiness.IsEnabled = true;
            BtnOneClickNetworkOptimize.IsEnabled = true;
        }
    }

    private async void BtnOneClickNetworkOptimize_Click(object sender, RoutedEventArgs e)
    {
        BtnRefreshNetworkReadiness.IsEnabled = false;
        BtnOneClickNetworkOptimize.IsEnabled = false;
        NetworkAutoConfigBar.IsOpen = false;
        try
        {
            var (ok, msg, snap) = await App.Engine.NetworkAutoConfig.ApplyOneClickOptimizationAsync();
            ApplyNetworkReadinessSnapshot(snap);
            NetworkAutoConfigBar.Severity = ok ? InfoBarSeverity.Success : InfoBarSeverity.Warning;
            NetworkAutoConfigBar.Message = msg;
            NetworkAutoConfigBar.IsOpen = true;
        }
        finally
        {
            BtnRefreshNetworkReadiness.IsEnabled = true;
            BtnOneClickNetworkOptimize.IsEnabled = true;
        }
    }

    private void NetworkSetting_LostFocus(object sender, RoutedEventArgs e)
    {
        if (_loading) return;
        var settings = App.Engine.SettingsService;
        var network = settings.Settings.Network;
        string signaling = SignalingServerBox.Text.Trim();
        var stunUrls = ParseServerLines(StunServersBox.Text);
        var turnUrls = ParseServerLines(TurnServersBox.Text);
        if (!NetworkSettings.IsValidSignalingUrl(signaling) ||
            stunUrls.Any(url => !NetworkSettings.IsStunServerUrl(url)) ||
            turnUrls.Any(url => !NetworkSettings.IsTurnServerUrl(url)))
        {
            NetworkSettingsError.Message = LocalizationService.GetString("Set_NetworkInvalidUrl");
            NetworkSettingsError.IsOpen = true;
            return;
        }

        if (turnUrls.Count > 0 &&
            (string.IsNullOrWhiteSpace(TurnUsernameBox.Text) || string.IsNullOrEmpty(TurnPasswordBox.Password)))
        {
            NetworkSettingsError.Message = LocalizationService.GetString("Set_NetworkTurnCredentials");
            NetworkSettingsError.IsOpen = true;
            return;
        }

        NetworkSettingsError.IsOpen = false;
        string previousSignaling = network.SignalingServerUrl;
        network.SignalingServerUrl = SignalingClient.NormalizeServerUrl(signaling);
        network.StunServerUrls = stunUrls;
        network.TurnServerUrls = turnUrls;
        network.TurnUsername = TurnUsernameBox.Text.Trim();
        network.TurnPassword = TurnPasswordBox.Password;
        settings.SaveSettings();

        if (!string.Equals(previousSignaling, network.SignalingServerUrl, StringComparison.OrdinalIgnoreCase) &&
            !App.Engine.Coordinator.IsAnyRemoteSessionActive)
        {
            App.Engine.ConnectSignaling();
        }
    }

    private static List<string> ParseServerLines(string text) => text
        .Split(['\r', '\n'], StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries)
        .ToList();

    private void NetworkNumberBox_ValueChanged(NumberBox sender, NumberBoxValueChangedEventArgs args)
    {
        if (_loading) return;
        var s = App.Engine.SettingsService.Settings;
        s.StunPortOverride = double.IsNaN(StunPortBox.Value) ? 0 : Math.Clamp((int)StunPortBox.Value, 0, 65535);
        s.PacketSize = double.IsNaN(PacketSizeBox.Value) ? 1240 : Math.Clamp((int)PacketSizeBox.Value, 512, 1460);
        App.Engine.SettingsService.SaveSettings();
    }

    private void ClientResCombo_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (_loading) return;
        if (ClientResCombo.SelectedItem is ComboBoxItem item && item.Tag?.ToString() is string resStr)
        {
            var parts = resStr.Split('x');
            if (parts.Length == 2 && int.TryParse(parts[0], out int w) && int.TryParse(parts[1], out int h))
            {
                var s = App.Engine.SettingsService.Settings;
                s.TargetWidth = w;
                s.TargetHeight = h;
                MaybeAutoAdjustBitrate();
                App.Engine.SettingsService.SaveSettings();
            }
        }
    }

    private void ClientFpsCombo_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (_loading) return;
        if (ClientFpsCombo.SelectedItem is ComboBoxItem item && int.TryParse(item.Tag?.ToString(), out int fps))
        {
            App.Engine.SettingsService.Settings.Fps = fps;
            MaybeAutoAdjustBitrate();
            App.Engine.SettingsService.SaveSettings();
        }
    }

    private async void CustomRes_Click(object sender, RoutedEventArgs e)
    {
        var s = App.Engine.SettingsService.Settings;
        int initW = s.TargetWidth > 0 ? s.TargetWidth : 1920;
        int initH = s.TargetHeight > 0 ? s.TargetHeight : 1080;
        var wBox = new NumberBox
        {
            Header = LocalizationService.GetString("Set_CustomResWidth"), Value = initW, Minimum = 256,
            Maximum = 8192
        };
        var hBox = new NumberBox
        {
            Header = LocalizationService.GetString("Set_CustomResHeight"), Value = initH, Minimum = 144,
            Maximum = 4320
        };
        var panel = new StackPanel { Spacing = 10 };
        panel.Children.Add(wBox);
        panel.Children.Add(hBox);

        var dlg = new ContentDialog
        {
            XamlRoot = XamlRoot,
            RequestedTheme = ActualTheme,
            Title = LocalizationService.GetString("Settings_CustomResLabel"),
            Content = panel,
            PrimaryButtonText = LocalizationService.GetString("Dialog_Ok"),
            CloseButtonText = LocalizationService.GetString("Dialog_Cancel"),
            DefaultButton = ContentDialogButton.Primary
        };

        if (await dlg.ShowAsync() == ContentDialogResult.Primary)
        {
            int w = double.IsNaN(wBox.Value) ? initW : Math.Clamp((int)wBox.Value, 256, 8192);
            int h = double.IsNaN(hBox.Value) ? initH : Math.Clamp((int)hBox.Value, 144, 4320);
            s.TargetWidth = w & ~1;
            s.TargetHeight = h & ~1;

            _loading = true;
            PopulateResolutionCombo(s.TargetWidth, s.TargetHeight);
            _loading = false;
            MaybeAutoAdjustBitrate();
            App.Engine.SettingsService.SaveSettings();
        }
    }

    private async void CustomFps_Click(object sender, RoutedEventArgs e)
    {
        var s = App.Engine.SettingsService.Settings;
        var fpsBox = new NumberBox
        {
            Header = $"FPS ({OsmiumSettings.MinStreamFps}–{OsmiumSettings.MaxStreamFps})",
            Value = s.Fps,
            Minimum = OsmiumSettings.MinStreamFps,
            Maximum = OsmiumSettings.MaxStreamFps
        };

        var dlg = new ContentDialog
        {
            XamlRoot = XamlRoot,
            RequestedTheme = ActualTheme,
            Title = LocalizationService.GetString("Settings_CustomFpsLabel"),
            Content = fpsBox,
            PrimaryButtonText = LocalizationService.GetString("Dialog_Ok"),
            CloseButtonText = LocalizationService.GetString("Dialog_Cancel"),
            DefaultButton = ContentDialogButton.Primary
        };

        if (await dlg.ShowAsync() == ContentDialogResult.Primary)
        {
            int fps = double.IsNaN(fpsBox.Value)
                ? s.Fps
                : Math.Clamp((int)fpsBox.Value,
                    OsmiumSettings.MinStreamFps, OsmiumSettings.MaxStreamFps);
            s.Fps = fps;
            _loading = true;
            PopulateFpsCombo(fps);
            _loading = false;
            MaybeAutoAdjustBitrate();
            App.Engine.SettingsService.SaveSettings();
        }
    }

    private void ResetBitrate_Click(object sender, RoutedEventArgs e)
    {
        var s = App.Engine.SettingsService.Settings;
        s.AutoAdjustBitrate = true;
        s.BitrateKbps = OsmiumSettings.GetDefaultBitrateKbps(s.TargetWidth, s.TargetHeight, s.Fps, s.EnableYuv444);
        _loading = true;
        AutoAdjustBitrateSwitch.IsOn = true;
        UpdateBitrateSliderBoundsAndValue();
        _loading = false;
        App.Engine.SettingsService.SaveSettings();
    }

    private void ClientBitrateSlider_ValueChanged(object sender, RangeBaseValueChangedEventArgs e)
    {
        if (ClientBitrateLabel == null || _loading) return;
        var s = App.Engine.SettingsService.Settings;
        s.BitrateKbps = (int)e.NewValue;
        s.AutoAdjustBitrate = false;
        _loading = true;
        AutoAdjustBitrateSwitch.IsOn = false;
        UpdateBitrateSliderBoundsAndValue();
        _loading = false;
        App.Engine.SettingsService.SaveSettings();
    }

    private void UnlockBitrateSwitch_Toggled(object sender, RoutedEventArgs e)
    {
        if (_loading) return;
        var s = App.Engine.SettingsService.Settings;
        s.UnlockBitrate = UnlockBitrateSwitch.IsOn;
        _loading = true;
        UpdateBitrateSliderBoundsAndValue();
        _loading = false;
        App.Engine.SettingsService.SaveSettings();
    }

    private void ClientCombo_Changed(object sender, SelectionChangedEventArgs e)
    {
        if (_loading) return;
        var s = App.Engine.SettingsService.Settings;

        if (WindowModeCombo.SelectedItem is ComboBoxItem wmItem && int.TryParse(wmItem.Tag?.ToString(), out int wm))
            s.WindowMode = (StreamWindowMode)wm;
        if (ClientCodecCombo.SelectedItem is ComboBoxItem codecItem &&
            int.TryParse(codecItem.Tag?.ToString(), out int c))
            s.VideoCodec = (VideoCodecPreference)c;
        if (ClientDecoderCombo.SelectedItem is ComboBoxItem decItem && int.TryParse(decItem.Tag?.ToString(), out int d))
            s.VideoDecoderMode = (HardwarePreference)d;
        if (AudioChannelsCombo.SelectedItem is ComboBoxItem audItem && int.TryParse(audItem.Tag?.ToString(), out int a))
            s.AudioChannels = (AudioChannelConfig)a;
        if (CaptureSysKeysCombo.SelectedItem is ComboBoxItem skItem && int.TryParse(skItem.Tag?.ToString(), out int sk))
            s.CaptureSysKeys = (CaptureSysKeysMode)sk;
        if (UiDisplayModeCombo.SelectedItem is ComboBoxItem uiItem && int.TryParse(uiItem.Tag?.ToString(), out int ui))
            s.UiDisplayMode = (UiWindowDisplayMode)ui;
        if (SharedClipboardMaxSizeCombo.SelectedItem is ComboBoxItem clipSizeItem &&
            int.TryParse(clipSizeItem.Tag?.ToString(), out int clipMb))
            s.SharedClipboardMaxSizeMb = Math.Clamp(clipMb, 1, 64);
        if (FileTransferDirectionCombo.SelectedItem is ComboBoxItem dirItem &&
            int.TryParse(dirItem.Tag?.ToString(), out int dirVal))
            s.FileTransferDirection = (FileTransferDirection)Math.Clamp(dirVal, 0, 2);
        if (FileTransferMaxSizeCombo.SelectedItem is ComboBoxItem fileSizeItem &&
            int.TryParse(fileSizeItem.Tag?.ToString(), out int fileMb))
            s.FileTransferMaxSizeMb = fileMb <= 0 ? 0 : Math.Clamp(fileMb, 16, 65535);
        if (FileTransferThreadsCombo?.SelectedItem is ComboBoxItem threadsItem &&
            int.TryParse(threadsItem.Tag?.ToString(), out int threadsVal))
            s.FileTransferThreads = Math.Clamp(threadsVal, 0, 12);
        if (FileTransferProfileCombo?.SelectedItem is ComboBoxItem profItem &&
            int.TryParse(profItem.Tag?.ToString(), out int profVal))
            s.FileTransferBandwidthProfileMode = Math.Clamp(profVal, 0, 2);
        if (FileTransferBufferCombo?.SelectedItem is ComboBoxItem bufItem &&
            int.TryParse(bufItem.Tag?.ToString(), out int bufVal))
            s.FileTransferBufferSizeKb = Math.Clamp(bufVal, 64, 1024);
        if (FileTransferWindowCombo?.SelectedItem is ComboBoxItem winItem &&
            int.TryParse(winItem.Tag?.ToString(), out int winVal))
            s.FileTransferWindowScale = Math.Clamp(winVal, 0, 2);
        if (FileTransferSplitMinCombo?.SelectedItem is ComboBoxItem splitItem &&
            int.TryParse(splitItem.Tag?.ToString(), out int splitVal))
            s.FileTransferMultiThreadMinMb = Math.Clamp(splitVal, 0, 32);
        if (NotificationHistoryLimitCombo?.SelectedItem is ComboBoxItem nCapItem &&
            int.TryParse(nCapItem.Tag?.ToString(), out int nCapVal))
            s.NotificationHistoryLimit = Math.Clamp(nCapVal, 20, 500);
        if (PreferredMouseModeCombo?.SelectedItem is ComboBoxItem mmItem &&
            int.TryParse(mmItem.Tag?.ToString(), out int mmVal))
            s.PreferredMouseMode = (RemoteMouseMode)Math.Clamp(mmVal, 0, 2);

        App.Engine.SettingsService.SaveSettings();
    }

    private void OpenNotificationsCenterBtn_Click(object sender, RoutedEventArgs e)
    {
        App.MainWindowInstance?.NavigateToNotifications();
    }

    private void OpenGamepadMapperBtn_Click(object sender, RoutedEventArgs e)
    {
        App.MainWindowInstance?.NavigateToGamepadMapper();
    }

    private void GpuCombo_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (_loading) return;
        var s = App.Engine.SettingsService.Settings;

        if (ReferenceEquals(sender, EncodeGpuCombo))
        {
            if (App.Engine.Coordinator.IsHostStreaming)
            {
                bool prev = _loading;
                _loading = true;
                PopulateSingleGpuCombo(EncodeGpuCombo, forEncode: true, s.PreferredEncoderGpuId,
                    s.PreferredEncoderGpuName);
                _loading = prev;
                return;
            }

            string selectedId = (EncodeGpuCombo.SelectedItem as ComboBoxItem)?.Tag?.ToString()?.Trim() ?? string.Empty;
            s.PreferredEncoderGpuId = selectedId;
            if (string.IsNullOrEmpty(selectedId))
            {
                s.PreferredEncoderGpuName = string.Empty;
            }
            else
            {
                var matched = App.Engine.Gpus.FirstOrDefault(g =>
                    string.Equals(g.Id, selectedId, StringComparison.OrdinalIgnoreCase));
                if (!string.IsNullOrEmpty(matched.Id))
                {
                    s.PreferredEncoderGpuName = matched.Name;
                }
            }

            App.Engine.SettingsService.SaveSettings();
        }
        else if (ReferenceEquals(sender, DecodeGpuCombo))
        {
            string selectedId = (DecodeGpuCombo.SelectedItem as ComboBoxItem)?.Tag?.ToString()?.Trim() ?? string.Empty;
            s.PreferredDecoderGpuId = selectedId;
            if (string.IsNullOrEmpty(selectedId))
            {
                s.PreferredDecoderGpuName = string.Empty;
            }
            else
            {
                var matched = App.Engine.Gpus.FirstOrDefault(g =>
                    string.Equals(g.Id, selectedId, StringComparison.OrdinalIgnoreCase));
                if (!string.IsNullOrEmpty(matched.Id))
                {
                    s.PreferredDecoderGpuName = matched.Name;
                }
            }

            App.Engine.SettingsService.SaveSettings();
        }
    }

    private async void LanguageCombo_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (_loading) return;
        if (LanguageCombo.SelectedItem is not ComboBoxItem item || item.Tag?.ToString() is not string lang)
            return;

        if (string.Equals(App.Engine.SettingsService.Settings.Language, lang, StringComparison.OrdinalIgnoreCase))
            return;

        App.Engine.SettingsService.Settings.Language = lang;
        App.Engine.SettingsService.SaveSettings();

        var action = App.CurrentApp?.RequestLanguageRestart(lang) ?? LanguageRestartAction.None;
        switch (action)
        {
            case LanguageRestartAction.None:
                LangRestartBar.IsOpen = false;
                break;

            case LanguageRestartAction.RestartingNow:
                LanguageCombo.IsEnabled = false;
                LangRestartBar.Severity = InfoBarSeverity.Informational;
                LangRestartBar.Message = LocalizationService.GetString("Settings_LangRestartNotice");
                LangRestartBar.IsOpen = true;
                break;

            case LanguageRestartAction.DeferredUntilSessionEnds:
                LangRestartBar.Severity = InfoBarSeverity.Informational;
                LangRestartBar.Message = LocalizationService.GetString("Settings_LangRestartPendingMsg");
                LangRestartBar.IsOpen = true;
                if (XamlRoot != null)
                {
                    try
                    {
                        var dlg = new ContentDialog
                        {
                            XamlRoot = XamlRoot,
                            RequestedTheme = ActualTheme,
                            Title = LocalizationService.GetString("Settings_LangRestartPendingTitle"),
                            Content = new TextBlock
                            {
                                Text = LocalizationService.GetString("Settings_LangRestartPendingMsg"),
                                FontSize = 13,
                                TextWrapping = TextWrapping.Wrap,
                                MinWidth = 300,
                                MaxWidth = 420
                            },
                            CloseButtonText = LocalizationService.GetString("Assist_OkBtn"),
                            DefaultButton = ContentDialogButton.Close
                        };
                        await dlg.ShowAsync();
                    }
                    catch
                    {
                    }
                }

                break;
        }
    }

    private void ThemeCombo_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (_loading) return;
        if (ThemeCombo.SelectedItem is ComboBoxItem item && int.TryParse(item.Tag?.ToString(), out int themeVal))
        {
            var pref = (AppThemePreference)themeVal;
            App.Engine.SettingsService.Settings.UiTheme = pref;
            App.Engine.SettingsService.SaveSettings();
            App.MainWindowInstance?.ApplyTheme(pref);
        }
    }

    private void BypassProxySwitch_Toggled(object sender, RoutedEventArgs e)
    {
        if (_loading) return;
        var settings = App.Engine.SettingsService;
        settings.Settings.BypassLocalProxy = BypassProxySwitch.IsOn;
        LocalProxyPolicy.Bypass = BypassProxySwitch.IsOn;
        settings.SaveSettings();
        if (!App.Engine.Coordinator.IsAnyRemoteSessionActive)
        {
            App.Engine.ConnectSignaling();
        }
    }

    private void RelayOnlySwitch_Toggled(object sender, RoutedEventArgs e)
    {
        if (_loading) return;
        var settings = App.Engine.SettingsService;
        settings.Settings.RelayOnly = RelayOnlySwitch.IsOn;
        settings.SaveSettings();
    }

    private void SettingSwitch_Toggled(object sender, RoutedEventArgs e)
    {
        if (_loading) return;
        var s = App.Engine.SettingsService.Settings;

        bool yuvChanged = s.EnableYuv444 != EnableYuv444Switch.IsOn;

        s.AutoAdjustBitrate = AutoAdjustBitrateSwitch.IsOn;
        s.EnableVsync = VsyncSwitch.IsOn;
        FramePacingSwitch.IsEnabled = s.EnableVsync;
        s.EnableFramePacing = FramePacingSwitch.IsOn;
        s.EnableHdr = EnableHdrSwitch.IsOn;
        s.EnableYuv444 = EnableYuv444Switch.IsOn;
        s.ShowPerformanceOverlay = PerfOverlaySwitch.IsOn;
        s.ShowConnectionWarnings = ConnWarningsSwitch.IsOn;
        s.ShowConfigurationWarnings = ConfWarningsSwitch.IsOn;

        s.MuteHostSpeakers = MuteHostSpeakersSwitch.IsOn;
        if (EnableVirtualMicSwitch != null) s.EnableVirtualMic = EnableVirtualMicSwitch.IsOn;
        if (MuteRemoteAudioSwitch != null) s.MuteRemoteAudio = MuteRemoteAudioSwitch.IsOn;
        s.MuteOnFocusLoss = MuteOnFocusLossSwitch.IsOn;
        if (AutoExtractOtpSwitch != null) s.AutoExtractOtp = AutoExtractOtpSwitch.IsOn;

        s.AbsoluteMouseMode = AbsMouseSwitch.IsOn;
        s.AbsoluteTouchMode = AbsTouchSwitch.IsOn;
        s.SwapMouseButtons = SwapMouseSwitch.IsOn;
        s.ReverseScrollDirection = ReverseScrollSwitch.IsOn;
        s.MultiController = MultiControllerSwitch.IsOn;
        s.SwapFaceButtons = SwapFaceButtonsSwitch.IsOn;
        s.GamepadMouse = GamepadMouseSwitch.IsOn;
        s.BackgroundGamepad = BackgroundGamepadSwitch.IsOn;
        s.KeepAwake = KeepAwakeSwitch.IsOn;
        bool trayChanged = s.CloseToTray != CloseToTraySwitch.IsOn ||
                           s.HideToTrayOnMinimize != HideToTrayOnMinimizeSwitch.IsOn;
        s.CloseToTray = CloseToTraySwitch.IsOn;
        s.HideToTrayOnMinimize = HideToTrayOnMinimizeSwitch.IsOn;
        s.EnableSharedClipboard = SharedClipboardDefaultSwitch.IsOn;
        s.SharedClipboardSyncImages = SharedClipboardImagesSwitch.IsOn;
        s.EnableFileTransfer = FileTransferDefaultSwitch.IsOn;
        if (AutoSyncClipboardFilesSwitch != null)
            s.AutoSyncClipboardFiles = AutoSyncClipboardFilesSwitch.IsOn;

        if (yuvChanged)
        {
            MaybeAutoAdjustBitrate();
        }

        App.Engine.SettingsService.SaveSettings();
        if (trayChanged)
        {
            App.MainWindowInstance?.SyncTrayIconVisibility();
        }
    }

    private void UpdateServiceAutoStartRowVisibility()
    {
        if (RowServiceAutoStart == null || ServiceAutoStartDivider == null) return;
        // Always expose pre-login / lock-screen boot service toggle directly in General settings
        // so users can enable remote unlock after reboot without discovering a hidden sub-row.
        RowServiceAutoStart.Visibility = Visibility.Visible;
        ServiceAutoStartDivider.Visibility = Visibility.Visible;
    }

    private async void LaunchOnStartupSwitch_Toggled(object sender, RoutedEventArgs e)
    {
        if (_loading) return;
        bool desired = LaunchOnStartupSwitch.IsOn;
        if (!StartupHelper.SetAutoStartEnabled(desired))
        {
            bool prev = _loading;
            _loading = true;
            LaunchOnStartupSwitch.IsOn = StartupHelper.IsAutoStartEnabled();
            UpdateServiceAutoStartRowVisibility();
            _loading = prev;
            return;
        }

        if (!desired && StartupHelper.IsServiceAutoStartEnabled())
        {
            ServiceAutoStartSwitch.IsEnabled = false;
            try
            {
                await StartupHelper.DisableServiceAutoStartAsync();
            }
            finally
            {
                bool prev = _loading;
                _loading = true;
                ServiceAutoStartSwitch.IsOn = StartupHelper.IsServiceAutoStartEnabled();
                _loading = prev;
                ServiceAutoStartSwitch.IsEnabled = !App.Engine.Coordinator.IsHostStreaming;
            }
        }

        UpdateServiceAutoStartRowVisibility();
    }

    private async void ServiceAutoStartSwitch_Toggled(object sender, RoutedEventArgs e)
    {
        if (_loading || App.Engine.Coordinator.IsHostStreaming) return;
        bool desired = ServiceAutoStartSwitch.IsOn;

        if (desired && XamlRoot != null)
        {
            var confirmDlg = new ContentDialog
            {
                XamlRoot = XamlRoot,
                RequestedTheme = ActualTheme,
                Title = LocalizationService.GetString("Set_ServiceAutoStartConfirmTitle"),
                Content = new TextBlock
                {
                    Text = LocalizationService.GetString("Set_ServiceAutoStartConfirmBody"),
                    FontSize = 13,
                    TextWrapping = TextWrapping.Wrap,
                    MaxWidth = 420
                },
                PrimaryButtonText = LocalizationService.GetString("Set_ServiceAutoStartEnableBtn"),
                CloseButtonText = LocalizationService.GetString("Dialog_Cancel"),
                DefaultButton = ContentDialogButton.Primary
            };
            if (await confirmDlg.ShowAsync() != ContentDialogResult.Primary)
            {
                bool prev = _loading;
                _loading = true;
                ServiceAutoStartSwitch.IsOn = false;
                UpdateServiceAutoStartRowVisibility();
                _loading = prev;
                return;
            }
        }

        ServiceAutoStartSwitch.IsEnabled = false;
        bool ok;
        try
        {
            if (desired)
            {
                ok = await StartupHelper.EnableServiceAutoStartAsync(
                    App.Engine.AccountService,
                    App.Engine.SettingsService);
                if (ok && !StartupHelper.IsAutoStartEnabled())
                {
                    StartupHelper.SetAutoStartEnabled(true);
                }
            }
            else
            {
                ok = await StartupHelper.DisableServiceAutoStartAsync();
            }
        }
        finally
        {
            bool prev = _loading;
            _loading = true;
            LaunchOnStartupSwitch.IsOn = StartupHelper.IsAutoStartEnabled();
            ServiceAutoStartSwitch.IsOn = StartupHelper.IsServiceAutoStartEnabled();
            UpdateServiceAutoStartRowVisibility();
            _loading = prev;
            ServiceAutoStartSwitch.IsEnabled = !App.Engine.Coordinator.IsHostStreaming;
        }

        if (!ok && XamlRoot != null)
        {
            var errDlg = new ContentDialog
            {
                XamlRoot = XamlRoot,
                RequestedTheme = ActualTheme,
                Title = LocalizationService.GetString("Set_ServiceAutoStartFailedTitle"),
                Content = new TextBlock
                {
                    Text = LocalizationService.GetString("Set_ServiceAutoStartFailedBody"),
                    FontSize = 13,
                    TextWrapping = TextWrapping.Wrap,
                    MaxWidth = 420
                },
                CloseButtonText = LocalizationService.GetString("Assist_OkBtn"),
                DefaultButton = ContentDialogButton.Close
            };
            await errDlg.ShowAsync();
        }
    }

    private async void BrowseFileReceiveDirBtn_Click(object sender, RoutedEventArgs e)
    {
        try
        {
            var picker = new Windows.Storage.Pickers.FolderPicker();
            picker.FileTypeFilter.Add("*");
            picker.SuggestedStartLocation = Windows.Storage.Pickers.PickerLocationId.Downloads;
            if (App.MainWindowInstance != null)
            {
                IntPtr hwnd = WinRT.Interop.WindowNative.GetWindowHandle(App.MainWindowInstance);
                WinRT.Interop.InitializeWithWindow.Initialize(picker, hwnd);
            }

            var folder = await picker.PickSingleFolderAsync();
            if (folder == null || string.IsNullOrWhiteSpace(folder.Path)) return;

            var s = App.Engine.SettingsService.Settings;
            s.FileReceiveDirectory = folder.Path;
            App.Engine.SettingsService.SaveSettings();
            if (FileReceiveDirPathText != null)
            {
                FileReceiveDirPathText.Text = s.ResolveFileReceiveDirectory();
            }
        }
        catch (Exception ex)
        {
            App.Engine.Logging.Warn($"BrowseFileReceiveDirBtn_Click failed: {ex.Message}");
        }
    }

    private async void ClearTransferCacheBtn_Click(object sender, RoutedEventArgs e)
    {
        ClearTransferCacheBtn.IsEnabled = false;
        try
        {
            long freedBytes = await Task.Run(WindowsClipboardHelper.ClearAllStagingCache);
            double freedMb = freedBytes / (1024.0 * 1024.0);
            LangRestartBar.Severity = InfoBarSeverity.Success;
            LangRestartBar.Message = freedBytes > 0
                ? LocalizationService.Format("Set_FileTransferCacheClearedFmt", $"{freedMb:F1}")
                : LocalizationService.GetString("Set_FileTransferCacheEmpty");
            LangRestartBar.IsOpen = true;
        }
        finally
        {
            ClearTransferCacheBtn.IsEnabled = true;
        }
    }

    private void RefreshHostSystemServiceRowStatus()
    {
        if (RowHostSystemService == null) return;
        bool ready = SystemServiceHelper.IsServiceReady();
        RowHostSystemService.Description = ready
            ? LocalizationService.GetString("Host_SystemServiceReady")
            : LocalizationService.GetString("Host_SystemServiceMissing");
        InstallSystemServiceBtn.Content = ready
            ? LocalizationService.GetString("Host_SystemServiceReinstallBtn")
            : LocalizationService.GetString("Host_SystemServiceInstallBtn");
        UninstallSystemServiceBtn.Content = LocalizationService.GetString("Host_SystemServiceUninstallBtn");
        bool locked = App.Engine.Coordinator.IsHostStreaming;
        InstallSystemServiceBtn.IsEnabled = !locked;
        UninstallSystemServiceBtn.IsEnabled = ready && !locked;
    }

    private async Task ExecuteHostSystemServiceOpAsync(bool install)
    {
        InstallSystemServiceBtn.IsEnabled = false;
        UninstallSystemServiceBtn.IsEnabled = false;
        try
        {
            if (install)
                await SystemServiceHelper.InstallAsync();
            else
                await SystemServiceHelper.UninstallAsync();
        }
        finally
        {
            RefreshHostSystemServiceRowStatus();
        }
    }

    private async void InstallSystemServiceBtn_Click(object sender, RoutedEventArgs e)
    {
        if (App.Engine.Coordinator.IsHostStreaming) return;
        await ExecuteHostSystemServiceOpAsync(install: true);
    }

    private async void UninstallSystemServiceBtn_Click(object sender, RoutedEventArgs e)
    {
        if (App.Engine.Coordinator.IsHostStreaming) return;
        if (XamlRoot != null)
        {
            var dlg = new ContentDialog
            {
                XamlRoot = XamlRoot,
                RequestedTheme = ActualTheme,
                Title = LocalizationService.GetString("Host_SystemServiceUninstallTitle"),
                Content = LocalizationService.GetString("Host_SystemServiceUninstallConfirm"),
                PrimaryButtonText = LocalizationService.GetString("Dialog_Ok"),
                CloseButtonText = LocalizationService.GetString("Dialog_Cancel"),
                DefaultButton = ContentDialogButton.Close
            };
            if (await dlg.ShowAsync() != ContentDialogResult.Primary)
            {
                return;
            }
        }

        await ExecuteHostSystemServiceOpAsync(install: false);
    }

    private void RefreshHostDriverRowStatus()
    {
        try
        {
            Osmium.Core.Interop.NativeMethods.Osmium_GetDriverStatus(
                out int hasUsb, out int _, out int _);
            int hasVdd = 0;
            try
            {
                hasVdd = Osmium.Core.Interop.NativeMethods.Osmium_IsVirtualDisplayDriverAvailable();
            }
            catch
            {
            }
            bool ready = hasUsb != 0 || hasVdd != 0;
            string usbDesc = hasUsb != 0
                ? LocalizationService.GetString("Host_DriversReady")
                : LocalizationService.GetString("Host_DriversMissing");
            string vddDesc = hasVdd != 0
                ? LocalizationService.GetString("Host_VddDriverReady")
                : LocalizationService.GetString("Host_VddDriverMissing");
            RowHostDrivers.Description = $"{usbDesc} | {vddDesc}";
            InstallDriversBtn.Content = ready
                ? LocalizationService.GetString("Host_DriversReinstallBtn")
                : LocalizationService.GetString("Host_DriversInstallBtn");
            UninstallDriversBtn.Content = LocalizationService.GetString("Host_DriversUninstallBtn");
            bool locked = App.Engine.Coordinator.IsHostStreaming;
            if (TestVirtualAudioBtn != null)
            {
                TestVirtualAudioBtn.IsEnabled = !locked;
            }
            InstallDriversBtn.IsEnabled = !locked;
            UninstallDriversBtn.IsEnabled = ready && !locked;
        }
        catch
        {
        }
    }

    private async void TestVirtualAudioBtn_Click(object sender, RoutedEventArgs e)
    {
        if (App.Engine.Coordinator.IsHostStreaming) return;
        if (TestVirtualAudioBtn != null)
        {
            TestVirtualAudioBtn.IsEnabled = false;
            TestVirtualAudioBtn.Content = "正在实测挂载…";
        }

        string json = string.Empty;
        try
        {
            json = await Task.Run(() =>
            {
                var sb = new System.Text.StringBuilder(1024);
                int ok = Osmium.Core.Interop.NativeMethods.Osmium_RunVirtualAudioDiagnostic(sb, sb.Capacity);
                return ok != 0 ? sb.ToString() : string.Empty;
            });
        }
        catch (Exception ex)
        {
            json = $"{{\"error\":\"{ex.Message.Replace("\"", "'")}\"}}";
        }
        finally
        {
            if (TestVirtualAudioBtn != null)
            {
                TestVirtualAudioBtn.Content = "诊断虚拟声卡";
                TestVirtualAudioBtn.IsEnabled = !App.Engine.Coordinator.IsHostStreaming;
            }
            RefreshHostDriverRowStatus();
        }

        bool driverAvailable = false;
        bool vhciOpenable = false;
        uint vhciError = 0;
        bool hvciEnabled = false;
        string diagnosticHint = string.Empty;
        bool speakerAttached = false;
        bool speakerReady = false;
        bool micAttached = false;
        bool micReady = false;
        long elapsedMs = 0;
        try
        {
            using var doc = System.Text.Json.JsonDocument.Parse(string.IsNullOrWhiteSpace(json) ? "{}" : json);
            var root = doc.RootElement;
            if (root.TryGetProperty("driverAvailable", out var v)) driverAvailable = v.GetBoolean();
            if (root.TryGetProperty("vhciOpenable", out v)) vhciOpenable = v.GetBoolean();
            if (root.TryGetProperty("vhciError", out v)) vhciError = v.GetUInt32();
            if (root.TryGetProperty("hvciEnabled", out v)) hvciEnabled = v.GetBoolean();
            if (root.TryGetProperty("diagnosticHint", out v)) diagnosticHint = v.GetString() ?? string.Empty;
            if (root.TryGetProperty("speakerAttached", out v)) speakerAttached = v.GetBoolean();
            if (root.TryGetProperty("speakerEndpointReady", out v)) speakerReady = v.GetBoolean();
            if (root.TryGetProperty("micAttached", out v)) micAttached = v.GetBoolean();
            if (root.TryGetProperty("micEndpointReady", out v)) micReady = v.GetBoolean();
            if (root.TryGetProperty("elapsedMs", out v)) elapsedMs = v.GetInt64();
        }
        catch
        {
        }

        string extraAdvice = string.Empty;
        if (diagnosticHint == "HVCI_MEMORY_INTEGRITY_BLOCK")
        {
            extraAdvice =
                "\n⚠️ 检测到 Windows「内存完整性 (HVCI)」已开启（Surface / Win11 安全核心设备默认开启）：\n" +
                "当前内核级 usbip2_ude.sys 驱动可能被 HVCI / 内核堆栈保护拦截，导致虚拟声卡与虚拟麦克风无法加载。\n" +
                "解决方式：可在「Windows 安全中心 → 设备安全性 → 内核隔离」中临时关闭「内存完整性」并重启，或等待后续版本内置独立 WaveRT 虚拟声卡驱动（普通系统回环收音不受影响）。\n";
        }
        else if (diagnosticHint == "DRIVER_NOT_STARTED_OR_REBOOT_NEEDED")
        {
            extraAdvice =
                "\n⚠️ 虚拟 USB 驱动设备节点已安装但尚未启动，请重启电脑一次，或以管理员身份点击「重新安装驱动」。\n";
        }

        bool allPass = driverAvailable && vhciOpenable && speakerReady && micReady;
        string summary =
            $"• 虚拟 USB 总线驱动 (usbip2_ude.sys)：{(driverAvailable ? "✅ 已安装并运行" : "❌ 未安装或未启动")}\n" +
            $"• 虚拟总线接口权限：{(vhciOpenable ? "✅ 可正常热插拔" : $"❌ 无法打开（错误码 {vhciError}）")}\n" +
            $"• Windows 内存完整性 (HVCI)：{(hvciEnabled ? "⚠️ 已开启（可能拦截内核虚拟声卡驱动）" : "✅ 未拦截")}\n" +
            $"• 虚拟输出声卡 (Osmium Virtual Speaker)：{(speakerReady ? "✅ 实测挂载并就绪" : (speakerAttached ? "⚠️ 已插入但音频端点未就绪" : "❌ 挂载失败"))}\n" +
            $"• 虚拟输入麦克风 (Osmium Virtual Microphone)：{(micReady ? "✅ 实测挂载并就绪" : (micAttached ? "⚠️ 已插入但音频端点未就绪" : "❌ 挂载失败"))}\n" +
            $"• 实测耗时：{elapsedMs} ms（测试完成后已自动安全卸载，不残留默认声卡改动）\n" +
            extraAdvice + "\n" +
            "工作原理说明：\n" +
            "Osmium 虚拟扬声器与虚拟麦克风采用按需热插拔机制——仅在本机作为【被控端】被远控连接时自动挂载，断开远控后自动卸载并恢复原默认设备；当本机作为【主控端】收听远端声音时，直接使用本机物理扬声器播放。因此未处于被控状态时，在 Windows 声音列表里看不到 Osmium 声卡属于正常现象。";

        if (XamlRoot != null)
        {
            var dlg = new ContentDialog
            {
                XamlRoot = XamlRoot,
                RequestedTheme = ActualTheme,
                Title = allPass ? "虚拟声卡诊断通过" : "虚拟声卡诊断发现异常",
                Content = new TextBlock
                {
                    Text = summary,
                    FontSize = 13,
                    TextWrapping = TextWrapping.Wrap,
                    MaxWidth = 460
                },
                CloseButtonText = LocalizationService.GetString("Dialog_Ok"),
                DefaultButton = allPass ? ContentDialogButton.Close : ContentDialogButton.Primary
            };
            if (!allPass)
            {
                dlg.PrimaryButtonText = "立即修复/重装驱动";
            }

            if (await dlg.ShowAsync() == ContentDialogResult.Primary && !allPass)
            {
                await ExecuteHostDriverOpAsync(install: true);
            }
        }
    }

    private async void EnableEncryptionSwitch_Toggled(object sender, RoutedEventArgs e)
    {
        if (_loading) return;
        var s = App.Engine.SettingsService.Settings;
        if (App.Engine.Coordinator.IsHostStreaming)
        {
            bool prev = _loading;
            _loading = true;
            EnableEncryptionSwitch.IsOn = s.EnableEncryption;
            _loading = prev;
            return;
        }

        if (EnableEncryptionSwitch.IsOn)
        {
            s.EnableEncryption = true;
            App.Engine.SettingsService.SaveSettings();
            return;
        }

        bool confirmed = false;
        if (XamlRoot != null)
        {
            var warningText = new TextBlock
            {
                Text = LocalizationService.GetString("Set_DisableEncryptionWarnBody"),
                TextWrapping = TextWrapping.Wrap,
                Foreground = new SolidColorBrush(Windows.UI.Color.FromArgb(0xFF, 0xE5, 0x2E, 0x2E)),
                FontWeight = Microsoft.UI.Text.FontWeights.SemiBold,
                FontSize = 14
            };
            var dlg = new ContentDialog
            {
                XamlRoot = XamlRoot,
                RequestedTheme = ActualTheme,
                Title = LocalizationService.GetString("Set_DisableEncryptionWarnTitle"),
                Content = warningText,
                PrimaryButtonText = LocalizationService.GetString("Set_DisableEncryptionConfirm"),
                CloseButtonText = LocalizationService.GetString("Dialog_Cancel"),
                DefaultButton = ContentDialogButton.Close
            };
            confirmed = await dlg.ShowAsync() == ContentDialogResult.Primary;
        }

        if (confirmed && !App.Engine.Coordinator.IsHostStreaming)
        {
            s.EnableEncryption = false;
            App.Engine.SettingsService.SaveSettings();
        }
        else
        {
            bool prev = _loading;
            _loading = true;
            EnableEncryptionSwitch.IsOn = true;
            _loading = prev;
        }
    }

    private async Task ExecuteHostDriverOpAsync(bool install)
    {
        InstallDriversBtn.IsEnabled = false;
        UninstallDriversBtn.IsEnabled = false;
        try
        {
            Osmium.Core.Interop.NativeMethods.Osmium_GetDriverStatus(
                out _, out int isElevated, out _);

            if (isElevated != 0)
            {
                await Task.Run(() => install
                    ? Osmium.Core.Interop.NativeMethods.Osmium_InstallVirtualDrivers()
                    : Osmium.Core.Interop.NativeMethods.Osmium_UninstallVirtualDrivers());
            }
            else if (!string.IsNullOrEmpty(Environment.ProcessPath))
            {
                var psi = new System.Diagnostics.ProcessStartInfo
                {
                    FileName = Environment.ProcessPath,
                    Arguments = install ? "--install-drivers" : "--uninstall-drivers",
                    UseShellExecute = true,
                    Verb = "runas"
                };
                using var proc = System.Diagnostics.Process.Start(psi);
                if (proc != null)
                {
                    await proc.WaitForExitAsync();
                }
            }
        }
        catch
        {
        }
        finally
        {
            RefreshHostDriverRowStatus();
            InstallDriversBtn.IsEnabled = !App.Engine.Coordinator.IsHostStreaming;
        }
    }

    private async void InstallDriversBtn_Click(object sender, RoutedEventArgs e)
    {
        if (App.Engine.Coordinator.IsHostStreaming) return;
        await ExecuteHostDriverOpAsync(install: true);
    }

    private async void UninstallDriversBtn_Click(object sender, RoutedEventArgs e)
    {
        if (App.Engine.Coordinator.IsHostStreaming) return;
        if (XamlRoot != null)
        {
            var dlg = new ContentDialog
            {
                XamlRoot = XamlRoot,
                RequestedTheme = ActualTheme,
                Title = LocalizationService.GetString("Host_DriversUninstallTitle"),
                Content = LocalizationService.GetString("Host_DriversUninstallConfirm"),
                PrimaryButtonText = LocalizationService.GetString("Dialog_Ok"),
                CloseButtonText = LocalizationService.GetString("Dialog_Cancel"),
                DefaultButton = ContentDialogButton.Close
            };
            if (await dlg.ShowAsync() != ContentDialogResult.Primary)
            {
                return;
            }
        }

        await ExecuteHostDriverOpAsync(install: false);
    }

    private void BtnRefreshRemotePowerStatus_Click(object sender, RoutedEventArgs e)
        => RefreshHostRemotePowerRowStatus();

    private void RefreshHostRemotePowerRowStatus()
    {
        if (RowHostAllowRemotePower == null) return;
        _ = Task.Run(() => (Profile: App.Engine.GetLocalPowerProfile(), HasBackup: WakeOnLanService.HasWolBackup()))
            .ContinueWith(t =>
            {
                if (t.IsFaulted) return;
                var (profile, hasBackup) = t.Result;
                if (profile == null) return;
                DispatcherQueue.TryEnqueue(() =>
                {
                    if (RowHostAllowRemotePower == null) return;
                    bool locked = App.Engine.Coordinator.IsHostStreaming;
                    bool powerProfileBlocked = App.Engine.AccountService.IsLoggedIn &&
                                               !App.Engine.AccountService.IsProfileComplete;
                    HostAllowRemotePowerSwitch.IsEnabled = !locked && !powerProfileBlocked;
                    ConfigureWolBtn.IsEnabled = !locked && !powerProfileBlocked;
                    RestoreWolBtn.IsEnabled = !locked && (hasBackup || profile.WolReady);
                    if (BtnRefreshRemotePowerStatus != null)
                    {
                        BtnRefreshRemotePowerStatus.IsEnabled = !locked;
                    }

                    if (RemotePowerProfileWarningBar != null)
                    {
                        RemotePowerProfileWarningBar.Title =
                            LocalizationService.GetString("Acc_ProfileIncompleteTitle");
                        RemotePowerProfileWarningBar.Message =
                            LocalizationService.GetString("Power_ProfileWarningDesc");
                        RemotePowerProfileWarningBar.IsOpen = powerProfileBlocked;
                        RemotePowerProfileWarningBar.Visibility =
                            powerProfileBlocked ? Visibility.Visible : Visibility.Collapsed;
                    }

                    bool hasMac = !string.IsNullOrEmpty(profile.PrimaryMac);
                    if (RemotePowerMacText != null)
                    {
                        RemotePowerMacText.Text = hasMac ? profile.PrimaryMac : "-";
                    }

                    if (RowRemotePowerNicInfo != null)
                    {
                        RowRemotePowerNicInfo.Description = !string.IsNullOrWhiteSpace(profile.AdapterSummary)
                            ? profile.AdapterSummary
                            : LocalizationService.GetString("Host_WolNoNicFound");
                    }

                    if (RowHostWolConfig != null)
                    {
                        if (!hasMac)
                        {
                            RowHostWolConfig.Description = LocalizationService.GetString("Host_WolNoNicFound");
                        }
                        else
                        {
                            string stateText = LocalizationService.GetString(profile.WolReady
                                ? "Host_WolStatusReady"
                                : "Host_WolStatusNeedsConfig");
                            RowHostWolConfig.Description = $"{stateText} - MAC: {profile.PrimaryMac}";
                        }
                    }
                });
            });
    }

    private async Task<bool> ExecuteRestoreWolElevatedAsync(bool allowDefaultFallback)
    {
        try
        {
            if (SystemServiceHelper.IsCurrentProcessElevated())
            {
                var res = await Task.Run(() => WakeOnLanService.RestoreLocalWindowsWol(allowDefaultFallback));
                return res.Success;
            }

            if (!string.IsNullOrEmpty(Environment.ProcessPath))
            {
                var psi = new System.Diagnostics.ProcessStartInfo
                {
                    FileName = Environment.ProcessPath,
                    Arguments = allowDefaultFallback ? "--restore-wol --force-default" : "--restore-wol",
                    UseShellExecute = true,
                    Verb = "runas",
                    WindowStyle = System.Diagnostics.ProcessWindowStyle.Hidden
                };
                using var proc = System.Diagnostics.Process.Start(psi);
                if (proc != null)
                {
                    await proc.WaitForExitAsync();
                    return proc.ExitCode == 0;
                }
            }
        }
        catch
        {
        }

        return false;
    }

    private async void HostAllowRemotePowerSwitch_Toggled(object sender, RoutedEventArgs e)
    {
        if (_loading || App.Engine.Coordinator.IsHostStreaming) return;
        if (App.Engine.AccountService.IsLoggedIn && !App.Engine.AccountService.IsProfileComplete)
        {
            bool prev = _loading;
            _loading = true;
            HostAllowRemotePowerSwitch.IsOn = App.Engine.SettingsService.Settings.HostAllowRemotePower;
            _loading = prev;
            return;
        }

        var s = App.Engine.SettingsService.Settings;
        s.HostAllowRemotePower = HostAllowRemotePowerSwitch.IsOn;
        App.Engine.SettingsService.SaveSettings();
        await App.Engine.SyncSignalingStatusAsync();
        RefreshHostRemotePowerRowStatus();

        if (!s.HostAllowRemotePower && WakeOnLanService.HasWolBackup() && XamlRoot != null)
        {
            var promptDlg = new ContentDialog
            {
                XamlRoot = XamlRoot,
                RequestedTheme = ActualTheme,
                Title = LocalizationService.GetString("Host_RestoreWolTitle"),
                Content = new TextBlock
                {
                    Text = LocalizationService.GetString("Host_DisablePowerRestorePrompt"),
                    FontSize = 13,
                    TextWrapping = TextWrapping.Wrap,
                    MaxWidth = 420
                },
                PrimaryButtonText = LocalizationService.GetString("Host_RestoreWolBtn"),
                CloseButtonText = LocalizationService.GetString("Host_DisablePowerKeepWolBtn"),
                DefaultButton = ContentDialogButton.Primary
            };
            if (await promptDlg.ShowAsync() == ContentDialogResult.Primary)
            {
                ConfigureWolBtn.IsEnabled = false;
                RestoreWolBtn.IsEnabled = false;
                bool ok = false;
                try
                {
                    ok = await ExecuteRestoreWolElevatedAsync(allowDefaultFallback: false);
                }
                finally
                {
                    RefreshHostRemotePowerRowStatus();
                    await App.Engine.SyncSignalingStatusAsync();
                }

                if (XamlRoot != null)
                {
                    var resultDlg = new ContentDialog
                    {
                        XamlRoot = XamlRoot,
                        RequestedTheme = ActualTheme,
                        Title = LocalizationService.GetString("Host_RestoreWolTitle"),
                        Content = new TextBlock
                        {
                            Text = LocalizationService.GetString(
                                ok ? "Host_RestoreWolSuccess" : "Host_RestoreWolFailed"),
                            FontSize = 13,
                            TextWrapping = TextWrapping.Wrap,
                            MaxWidth = 420
                        },
                        CloseButtonText = LocalizationService.GetString("Assist_OkBtn"),
                        DefaultButton = ContentDialogButton.Close
                    };
                    await resultDlg.ShowAsync();
                }
            }
        }
    }

    private async void RestoreWolBtn_Click(object sender, RoutedEventArgs e)
    {
        if (App.Engine.Coordinator.IsHostStreaming) return;
        if (XamlRoot != null)
        {
            var confirmDlg = new ContentDialog
            {
                XamlRoot = XamlRoot,
                RequestedTheme = ActualTheme,
                Title = LocalizationService.GetString("Host_RestoreWolTitle"),
                Content = new TextBlock
                {
                    Text = LocalizationService.GetString("Host_RestoreWolConfirm"),
                    FontSize = 13,
                    TextWrapping = TextWrapping.Wrap,
                    MaxWidth = 420
                },
                PrimaryButtonText = LocalizationService.GetString("Host_RestoreWolBtn"),
                CloseButtonText = LocalizationService.GetString("Dialog_Cancel"),
                DefaultButton = ContentDialogButton.Close
            };
            if (await confirmDlg.ShowAsync() != ContentDialogResult.Primary)
            {
                return;
            }
        }

        ConfigureWolBtn.IsEnabled = false;
        RestoreWolBtn.IsEnabled = false;
        HostAllowRemotePowerSwitch.IsEnabled = false;
        bool ok = false;
        try
        {
            ok = await ExecuteRestoreWolElevatedAsync(allowDefaultFallback: true);
            if (ok)
            {
                var s = App.Engine.SettingsService.Settings;
                s.HostAllowRemotePower = false;
                bool prev = _loading;
                _loading = true;
                HostAllowRemotePowerSwitch.IsOn = false;
                _loading = prev;
                App.Engine.SettingsService.SaveSettings();
            }
        }
        finally
        {
            bool locked = App.Engine.Coordinator.IsHostStreaming;
            bool powerProfileBlocked = App.Engine.AccountService.IsLoggedIn &&
                                       !App.Engine.AccountService.IsProfileComplete;
            HostAllowRemotePowerSwitch.IsEnabled = !locked && !powerProfileBlocked;
            ConfigureWolBtn.IsEnabled = !locked && !powerProfileBlocked;
            RefreshHostRemotePowerRowStatus();
            await App.Engine.SyncSignalingStatusAsync();
        }

        if (XamlRoot != null)
        {
            var resultDlg = new ContentDialog
            {
                XamlRoot = XamlRoot,
                RequestedTheme = ActualTheme,
                Title = LocalizationService.GetString("Host_RestoreWolTitle"),
                Content = new TextBlock
                {
                    Text = LocalizationService.GetString(ok ? "Host_RestoreWolSuccess" : "Host_RestoreWolFailed"),
                    FontSize = 13,
                    TextWrapping = TextWrapping.Wrap,
                    MaxWidth = 420
                },
                CloseButtonText = LocalizationService.GetString("Assist_OkBtn"),
                DefaultButton = ContentDialogButton.Close
            };
            await resultDlg.ShowAsync();
        }
    }

    private async void ConfigureWolBtn_Click(object sender, RoutedEventArgs e)
    {
        if (App.Engine.Coordinator.IsHostStreaming) return;
        if (App.Engine.AccountService.IsLoggedIn && !App.Engine.AccountService.IsProfileComplete) return;
        if (XamlRoot != null)
        {
            var confirmDlg = new ContentDialog
            {
                XamlRoot = XamlRoot,
                RequestedTheme = ActualTheme,
                Title = LocalizationService.GetString("Host_ConfigureWolTitle"),
                Content = new TextBlock
                {
                    Text = LocalizationService.GetString("Host_ConfigureWolConfirm"),
                    FontSize = 13,
                    TextWrapping = TextWrapping.Wrap,
                    MaxWidth = 420
                },
                PrimaryButtonText = LocalizationService.GetString("Host_ConfigureWolBtn"),
                CloseButtonText = LocalizationService.GetString("Dialog_Cancel"),
                DefaultButton = ContentDialogButton.Primary
            };
            if (await confirmDlg.ShowAsync() != ContentDialogResult.Primary)
            {
                return;
            }
        }

        ConfigureWolBtn.IsEnabled = false;
        RestoreWolBtn.IsEnabled = false;
        bool ok = false;
        try
        {
            if (SystemServiceHelper.IsCurrentProcessElevated())
            {
                var res = await Task.Run(WakeOnLanService.ConfigureLocalWindowsWol);
                ok = res.Success;
            }
            else if (!string.IsNullOrEmpty(Environment.ProcessPath))
            {
                var psi = new System.Diagnostics.ProcessStartInfo
                {
                    FileName = Environment.ProcessPath,
                    Arguments = "--configure-wol",
                    UseShellExecute = true,
                    Verb = "runas",
                    WindowStyle = System.Diagnostics.ProcessWindowStyle.Hidden
                };
                using var proc = System.Diagnostics.Process.Start(psi);
                if (proc != null)
                {
                    await proc.WaitForExitAsync();
                    ok = proc.ExitCode == 0;
                }
            }
        }
        catch
        {
            ok = false;
        }
        finally
        {
            bool powerProfileBlocked = App.Engine.AccountService.IsLoggedIn &&
                                       !App.Engine.AccountService.IsProfileComplete;
            ConfigureWolBtn.IsEnabled = !App.Engine.Coordinator.IsHostStreaming && !powerProfileBlocked;
            RefreshHostRemotePowerRowStatus();
            await App.Engine.SyncSignalingStatusAsync();
        }

        if (XamlRoot != null)
        {
            var resultDlg = new ContentDialog
            {
                XamlRoot = XamlRoot,
                RequestedTheme = ActualTheme,
                Title = LocalizationService.GetString("Host_ConfigureWolTitle"),
                Content = new TextBlock
                {
                    Text = LocalizationService.GetString(ok ? "Host_ConfigureWolSuccess" : "Host_ConfigureWolFailed"),
                    FontSize = 13,
                    TextWrapping = TextWrapping.Wrap,
                    MaxWidth = 420
                },
                CloseButtonText = LocalizationService.GetString("Assist_OkBtn"),
                DefaultButton = ContentDialogButton.Close
            };
            await resultDlg.ShowAsync();
        }
    }

    private void ShowSidebarDevicesSwitch_Toggled(object sender, RoutedEventArgs e)
    {
        if (_loading) return;
        App.Engine.SettingsService.Settings.ShowSameAccountDevicesInSidebar = ShowSidebarDevicesSwitch.IsOn;
        App.Engine.SettingsService.SaveSettings();
        App.MainWindowInstance?.SyncSameAccountPeerNavItems();
        RenderDeviceManagementPanel();
    }

    private void BtnDevicesGoLogin_Click(object sender, RoutedEventArgs e)
        => App.MainWindowInstance?.NavigateToAccount();

    private async void BtnRefreshSettingsDevices_Click(object sender, RoutedEventArgs e)
        => await RefreshSettingsDevicesAsync();

    private async Task RefreshSettingsDevicesAsync()
    {
        if (!App.Engine.AccountService.IsLoggedIn)
        {
            RenderDeviceManagementPanel();
            return;
        }

        BtnRefreshSettingsDevices.IsEnabled = false;
        try
        {
            var res = await App.Engine.AccountService.RefreshDevicesAsync();
            if (!res.Ok)
            {
                DevicesStatusBar.Severity = InfoBarSeverity.Error;
                DevicesStatusBar.Message = App.Engine.AccountService.FormatFriendlyError(res.Code, res.HttpStatusCode);
                DevicesStatusBar.IsOpen = true;
            }

            RenderDeviceManagementPanel();
        }
        finally
        {
            BtnRefreshSettingsDevices.IsEnabled = App.Engine.AccountService.IsLoggedIn;
        }
    }

    private void RenderDeviceManagementPanel()
    {
        if (SettingsDevicesListPanel == null) return;

        var acc = App.Engine.AccountService;
        var settings = App.Engine.SettingsService.Settings;
        bool isLoggedIn = acc.IsLoggedIn;

        RowSettingsDevicesHeader.Visibility = isLoggedIn ? Visibility.Visible : Visibility.Collapsed;
        RowDevicesLoginPrompt.Visibility = isLoggedIn ? Visibility.Collapsed : Visibility.Visible;
        SettingsDevicesListPanel.Children.Clear();

        if (!isLoggedIn)
        {
            SettingsDevicesCountText.Text = string.Empty;
            return;
        }

        var devices = acc.SameAccountDevices;
        SettingsDevicesCountText.Text = $"{devices.Count} / 1000";
        BtnRefreshSettingsDevices.IsEnabled = true;

        if (devices.Count == 0)
        {
            SettingsDevicesListPanel.Children.Add(new TextBlock
            {
                Text = LocalizationService.GetString("Set_DevicesEmpty"),
                FontSize = 13,
                Margin = new Thickness(4, 6, 0, 0),
                Foreground = (Brush)Application.Current.Resources["TextFillColorSecondaryBrush"]
            });
            return;
        }

        string localId = DeviceIdentity.NormalizeDeviceId(App.Engine.SettingsService.Identity.DeviceId);
        var hiddenIds = settings.HiddenSidebarDeviceIds ?? new HashSet<string>(StringComparer.Ordinal);
        bool hostControlled = App.Engine.Coordinator.IsHostStreaming;
        bool globalSidebarEnabled = settings.ShowSameAccountDevicesInSidebar;
        var compactToggleStyle = Application.Current.Resources["OsmiumCompactToggleStyle"] as Style;
        var secondaryBrush = Application.Current.Resources["TextFillColorSecondaryBrush"] as Brush;
        var criticalBrush = Application.Current.Resources["SystemFillColorCriticalBrush"] as Brush;
        bool profileComplete = acc.IsProfileComplete;

        foreach (var dev in devices)
        {
            string normId = DeviceIdentity.NormalizeDeviceId(dev.DeviceId);
            bool isCurrentDevice = string.Equals(normId, localId, StringComparison.Ordinal);
            string displayName = string.IsNullOrWhiteSpace(dev.DeviceName)
                ? dev.FormattedDeviceId
                : dev.DeviceName;

            string title = isCurrentDevice
                ? $"{displayName} - {dev.FormattedDeviceId} - {LocalizationService.GetString("Set_DeviceThisTag")}"
                : $"{displayName} - {dev.FormattedDeviceId}";

            string statusText = dev.IsBeingControlled
                ? LocalizationService.GetString("Status_Streaming")
                : LocalizationService.GetString(dev.IsOnline ? "Status_Online" : "Status_Offline");
            string ipText = string.IsNullOrWhiteSpace(dev.LastIp) ? "-" : dev.LastIp;

            var card = new Controls.SettingsRowCard
            {
                Title = title,
                Description = $"{statusText} - {dev.OsVersion} - {ipText}",
                Glyph = "\uF35A"
            };

            var rightStack = new StackPanel
            {
                Orientation = Orientation.Horizontal,
                Spacing = 12,
                VerticalAlignment = VerticalAlignment.Center
            };

            if (!isCurrentDevice)
            {
                if (dev.IsComputerDevice && dev.AllowRemotePower)
                {
                    var capturedPowerDev = dev;
                    if (!dev.IsOnline)
                    {
                        bool hasMacs = dev.WolMacs.Count > 0;
                        var wakeBtn = new Button
                        {
                            Content = LocalizationService.GetString("Power_ActionWake"),
                            CornerRadius = new CornerRadius(6),
                            IsEnabled = !hostControlled && profileComplete && hasMacs
                        };
                        if (!profileComplete)
                        {
                            ToolTipService.SetToolTip(wakeBtn,
                                LocalizationService.GetString("Power_ProfileIncompleteHint"));
                        }
                        else if (!hasMacs)
                        {
                            ToolTipService.SetToolTip(wakeBtn, LocalizationService.GetString("Power_TargetNoMacHint"));
                        }

                        wakeBtn.Click += async (_, _) =>
                        {
                            if (App.Engine.Coordinator.IsHostStreaming || XamlRoot == null) return;
                            wakeBtn.IsEnabled = false;
                            try
                            {
                                await RemotePowerDialogHelper.ExecuteAsync(
                                    XamlRoot, ActualTheme, capturedPowerDev, "wake", requireConfirm: false);
                            }
                            finally
                            {
                                RenderDeviceManagementPanel();
                            }
                        };
                        rightStack.Children.Add(wakeBtn);
                    }
                    else
                    {
                        var restartBtn = new Button
                        {
                            Content = LocalizationService.GetString("Power_ActionRestart"),
                            CornerRadius = new CornerRadius(6),
                            IsEnabled = !hostControlled && profileComplete
                        };
                        var shutdownBtn = new Button
                        {
                            Content = LocalizationService.GetString("Power_ActionShutdown"),
                            CornerRadius = new CornerRadius(6),
                            Foreground = criticalBrush,
                            IsEnabled = !hostControlled && profileComplete
                        };
                        if (!profileComplete)
                        {
                            string tip = LocalizationService.GetString("Power_ProfileIncompleteHint");
                            ToolTipService.SetToolTip(restartBtn, tip);
                            ToolTipService.SetToolTip(shutdownBtn, tip);
                        }

                        restartBtn.Click += async (_, _) =>
                        {
                            if (App.Engine.Coordinator.IsHostStreaming || XamlRoot == null) return;
                            restartBtn.IsEnabled = false;
                            shutdownBtn.IsEnabled = false;
                            try
                            {
                                await RemotePowerDialogHelper.ExecuteAsync(
                                    XamlRoot, ActualTheme, capturedPowerDev, "restart", requireConfirm: true);
                            }
                            finally
                            {
                                RenderDeviceManagementPanel();
                            }
                        };
                        shutdownBtn.Click += async (_, _) =>
                        {
                            if (App.Engine.Coordinator.IsHostStreaming || XamlRoot == null) return;
                            restartBtn.IsEnabled = false;
                            shutdownBtn.IsEnabled = false;
                            try
                            {
                                await RemotePowerDialogHelper.ExecuteAsync(
                                    XamlRoot, ActualTheme, capturedPowerDev, "shutdown", requireConfirm: true);
                            }
                            finally
                            {
                                RenderDeviceManagementPanel();
                            }
                        };
                        rightStack.Children.Add(restartBtn);
                        rightStack.Children.Add(shutdownBtn);
                    }
                }

                var sidebarToggleGroup = new StackPanel
                {
                    Orientation = Orientation.Horizontal,
                    Spacing = 6,
                    VerticalAlignment = VerticalAlignment.Center
                };
                sidebarToggleGroup.Children.Add(new TextBlock
                {
                    Text = LocalizationService.GetString("Set_DeviceSidebarToggleLabel"),
                    FontSize = 12,
                    Foreground = secondaryBrush,
                    VerticalAlignment = VerticalAlignment.Center
                });

                var sidebarSwitch = new ToggleSwitch
                {
                    Style = compactToggleStyle,
                    IsOn = !hiddenIds.Contains(normId),
                    IsEnabled = globalSidebarEnabled
                };
                string capturedNormId = normId;
                sidebarSwitch.Toggled += (_, _) =>
                {
                    var s = App.Engine.SettingsService.Settings;
                    s.HiddenSidebarDeviceIds ??= new HashSet<string>(StringComparer.Ordinal);
                    if (sidebarSwitch.IsOn)
                    {
                        s.HiddenSidebarDeviceIds.Remove(capturedNormId);
                    }
                    else
                    {
                        s.HiddenSidebarDeviceIds.Add(capturedNormId);
                    }

                    App.Engine.SettingsService.SaveSettings();
                    App.MainWindowInstance?.SyncSameAccountPeerNavItems();
                };
                sidebarToggleGroup.Children.Add(sidebarSwitch);
                rightStack.Children.Add(sidebarToggleGroup);
            }

            var renameBtn = new Button
            {
                Content = LocalizationService.GetString("Set_DeviceRenameBtn"),
                CornerRadius = new CornerRadius(6),
                IsEnabled = !hostControlled
            };
            var capturedDevForRename = dev;
            renameBtn.Click += async (_, _) =>
            {
                if (App.Engine.Coordinator.IsHostStreaming || XamlRoot == null) return;
                var (updated, cleared) =
                    await DeviceRenameDialogHelper.ShowAsync(XamlRoot, ActualTheme, capturedDevForRename);
                if (updated)
                {
                    App.MainWindowInstance?.SyncSameAccountPeerNavItems();
                    DevicesStatusBar.Severity = InfoBarSeverity.Success;
                    DevicesStatusBar.Message = LocalizationService.GetString(
                        cleared ? "Set_DeviceRenameCleared" : "Set_DeviceRenameSuccess");
                    DevicesStatusBar.IsOpen = true;
                    RenderDeviceManagementPanel();
                }
            };
            rightStack.Children.Add(renameBtn);

            var signOutBtn = new Button
            {
                Content = LocalizationService.GetString("Set_DeviceSignOutBtn"),
                CornerRadius = new CornerRadius(6),
                IsEnabled = !hostControlled
            };
            string targetId = dev.DeviceId;
            string capturedLabel = $"{displayName} - {dev.FormattedDeviceId}";
            bool capturedIsSelf = isCurrentDevice;
            string capturedNormForSignOut = normId;
            signOutBtn.Click += async (_, _) =>
            {
                if (App.Engine.Coordinator.IsHostStreaming) return;
                if (XamlRoot != null)
                {
                    string body = LocalizationService.Format(
                        capturedIsSelf ? "Set_DeviceSignOutSelfBodyFmt" : "Set_DeviceSignOutBodyFmt",
                        capturedLabel);
                    var confirmDlg = new ContentDialog
                    {
                        XamlRoot = XamlRoot,
                        RequestedTheme = ActualTheme,
                        Title = LocalizationService.GetString("Set_DeviceSignOutTitle"),
                        Content = new TextBlock
                        {
                            Text = body,
                            FontSize = 13,
                            TextWrapping = TextWrapping.Wrap,
                            MaxWidth = 380
                        },
                        PrimaryButtonText = LocalizationService.GetString("Set_DeviceSignOutBtn"),
                        CloseButtonText = LocalizationService.GetString("Dialog_Cancel"),
                        DefaultButton = ContentDialogButton.Close
                    };
                    if (await confirmDlg.ShowAsync() != ContentDialogResult.Primary)
                    {
                        return;
                    }
                }

                signOutBtn.IsEnabled = false;
                var res = await App.Engine.AccountService.RemoveDeviceAsync(targetId);
                if (res.Ok)
                {
                    var s = App.Engine.SettingsService.Settings;
                    if (s.HiddenSidebarDeviceIds != null && s.HiddenSidebarDeviceIds.Remove(capturedNormForSignOut))
                    {
                        App.Engine.SettingsService.SaveSettings();
                    }

                    App.MainWindowInstance?.SyncSameAccountPeerNavItems();
                    DevicesStatusBar.Severity = InfoBarSeverity.Success;
                    DevicesStatusBar.Message = LocalizationService.GetString("Set_DeviceSignOutSuccess");
                    DevicesStatusBar.IsOpen = true;
                    RenderDeviceManagementPanel();
                }
                else
                {
                    DevicesStatusBar.Severity = InfoBarSeverity.Error;
                    DevicesStatusBar.Message =
                        App.Engine.AccountService.FormatFriendlyError(res.Code, res.HttpStatusCode);
                    DevicesStatusBar.IsOpen = true;
                    signOutBtn.IsEnabled = !App.Engine.Coordinator.IsHostStreaming;
                }
            };
            rightStack.Children.Add(signOutBtn);

            card.ActionContent = rightStack;
            SettingsDevicesListPanel.Children.Add(card);
        }
    }
}