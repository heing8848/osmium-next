using System.Numerics;
using Microsoft.UI.Composition;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Hosting;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Animation;
using Osmium.App.Helpers;
using Osmium.App.Services;
using Osmium.Core.Models;
using Osmium.Core.Network;

namespace Osmium.App.Views;

public sealed partial class RemoteHomePage : Page
{
    private void ApplyLocalization()
    {
        DisconnectHostBtn.Content = LocalizationService.GetString("Home_DisconnectBtn");
        BlacklistHostControllerBtn.Content = LocalizationService.GetString("Peer_BlacklistControllerBtn");
        UpdateHostControllingHeadline();

        DockHostPolicyLabel.Text = LocalizationService.GetString("Dock_CapturePolicy");
        DockRemoteAssistLabel.Text = LocalizationService.GetString("Dock_RemoteAssist");
        QuickLaunchTitleText.Text = LocalizationService.GetString("Home_QuickLaunch");
        QuickLaunchHintText.Text = LocalizationService.GetString("Home_AddAssistShortcut");

        MenuGoAssistItem.Text = LocalizationService.GetString("Home_MenuGoAssist");
        MenuOpenHostItem.Text = LocalizationService.GetString("Nav_HostControl");
        MenuRenameLocalDeviceItem.Text = LocalizationService.GetString("Set_DeviceRenameTitle");
        MenuReconnectItem.Text = LocalizationService.GetString("Home_MenuReconnect");

        FlyoutToggleApproval.Text = LocalizationService.GetString("Flyout_ToggleApproval");
        FlyoutOpenGamepad.Text = LocalizationService.GetString("Nav_GamepadMapper");
        FlyoutOpenSettings.Text = LocalizationService.GetString("Nav_Settings");

        SystemServiceBar.Message = LocalizationService.GetString("Home_SystemServicePrompt");
        EnableSystemServiceBtn.Content = LocalizationService.GetString("Home_SystemServiceEnableBtn");

        UpdateDeviceHeader();
        UpdateHostStatusPill();
        UpdateDockActionLabels();
        UpdateSystemServiceBar();
    }

    private void UpdateSystemServiceBar()
    {
        if (SystemServiceBar == null) return;

        bool streaming = App.Engine.Coordinator.IsHostStreaming;
        bool shouldShow = !_systemServiceBarDismissed
                          && !SystemServiceHelper.IsServiceReady()
                          && !SystemServiceHelper.IsCurrentProcessElevated();

        SystemServiceBar.Visibility = shouldShow ? Visibility.Visible : Visibility.Collapsed;
        SystemServiceBar.IsOpen = shouldShow;
        EnableSystemServiceBtn.IsEnabled = !streaming;
    }

    private void SystemServiceBar_CloseButtonClick(InfoBar sender, object args)
    {
        _systemServiceBarDismissed = true;
        SystemServiceBar.Visibility = Visibility.Collapsed;
    }

    private async void EnableSystemServiceBtn_Click(object sender, RoutedEventArgs e)
    {
        if (App.Engine.Coordinator.IsHostStreaming) return;
        EnableSystemServiceBtn.IsEnabled = false;
        try
        {
            await SystemServiceHelper.InstallAsync();
        }
        finally
        {
            UpdateSystemServiceBar();
        }
    }

    private static Brush? TryGetHostThemeBrush(string key)
        => Application.Current?.Resources != null &&
           Application.Current.Resources.TryGetValue(key, out object? obj) &&
           obj is Brush brush
            ? brush
            : null;

    private void UpdateHostStatusPill()
    {
        bool streaming = App.Engine.Coordinator.IsHostStreaming;
        bool isOnline = App.Engine.Signaling.State == SignalingConnectionState.Connected;

        string bgKey, fgKey;
        string pillText;
        if (streaming)
        {
            bgKey = "OsmiumBadgeDangerBg";
            fgKey = "OsmiumBadgeDangerFg";
            pillText = LocalizationService.GetString("Status_Streaming");
        }
        else if (isOnline)
        {
            bgKey = "OsmiumBadgeSuccessBg";
            fgKey = "OsmiumBadgeSuccessFg";
            pillText = LocalizationService.GetString("Status_Online");
        }
        else if (App.Engine.Signaling.IsUpstreamGatewayError)
        {
            bgKey = "OsmiumBadgeWarnBg";
            fgKey = "OsmiumBadgeWarnFg";
            pillText = "信令异常 · 可直连";
        }
        else
        {
            bgKey = "OsmiumBadgeNeutralBg";
            fgKey = "OsmiumBadgeNeutralFg";
            pillText = LocalizationService.GetString("Status_Offline");
        }

        if (TryGetHostThemeBrush(bgKey) is Brush bg) HostStatePill.Background = bg;
        if (TryGetHostThemeBrush(fgKey) is Brush fg) HostStatePillText.Foreground = fg;
        HostStatePillText.Text = pillText;

        bool clientControlling = App.Engine.Coordinator.IsClientSessionActive;
        bool allowRemote = App.Engine.Coordinator.EffectiveAllowRemoteControl;
        MenuToggleAllowItem.Text = LocalizationService.GetString(
            allowRemote ? "Home_MenuDisableRemote" : "Home_MenuEnableRemote");

        _updatingHomeRemoteSwitch = true;
        try
        {
            bool settingAllowRemote = App.Engine.SettingsService.Settings.AllowRemoteControl;
            HomeAllowRemoteSwitch.IsOn = allowRemote;
            HomeAllowRemoteSwitch.IsEnabled = !streaming && !clientControlling;
            if (clientControlling && settingAllowRemote)
            {
                HomeRemoteAccessHint.Text = "本机正在控制其他设备，已暂时暂停接受远控；断开后自动恢复。";
            }
            else
            {
                HomeRemoteAccessHint.Text = allowRemote
                    ? "远程操控已开启，其他设备可通过同账号或设备 ID 与访问码连接。"
                    : "远程操控已关闭，请打开右侧开关以允许其他设备连接这台电脑。";
            }
        }
        finally
        {
            _updatingHomeRemoteSwitch = false;
        }

        bool securityLocked = streaming;
        MenuGoAssistItem.IsEnabled = !securityLocked;
        MenuOpenHostItem.IsEnabled = !securityLocked;
        MenuRenameLocalDeviceItem.IsEnabled = App.Engine.AccountService.IsLoggedIn && !securityLocked;
        MenuToggleAllowItem.IsEnabled = !securityLocked && !clientControlling;
        DockInputBtn.IsEnabled = !securityLocked;
        DockAudioBtn.IsEnabled = !securityLocked;
        DockHostPolicyBtn.IsEnabled = !securityLocked;
        DockRemoteAssistBtn.IsEnabled = !securityLocked;
        QuickLaunchAssistBtn.IsEnabled = !securityLocked;
        FlyoutToggleApproval.IsEnabled = !securityLocked;
        EnableSystemServiceBtn.IsEnabled = !securityLocked;

        UpdateHeroWallpaper();
        UpdateHostControllingHeadline();
        if (streaming && ActiveHostBanner.Visibility != Visibility.Visible)
        {
            var info = App.Engine.Coordinator.ActiveHostSessionInfo;
            if (info != null && string.IsNullOrWhiteSpace(ActiveHostBannerMessage.Text))
            {
                bool isSameAccount = IsSameAccountController(info);
                string peerLabel = isSameAccount
                    ? App.Engine.AccountService.ResolveAccountDeviceName(
                        info.PeerDeviceId,
                        !string.IsNullOrWhiteSpace(info.ControllerDeviceName)
                            ? info.ControllerDeviceName
                            : info.PeerName)
                    : info.PeerName;
                ActiveHostBannerMessage.Text = $"{peerLabel} - {DeviceIdentity.FormatDeviceId(info.PeerDeviceId)}";
            }

            ActiveHostBanner.IsExpanded = false;
            ActiveHostBanner.Visibility = Visibility.Visible;
        }
        else if (!streaming && ActiveHostBanner.Visibility == Visibility.Visible)
        {
            ActiveHostBanner.Visibility = Visibility.Collapsed;
            ActiveHostBanner.IsExpanded = false;
        }

        UpdateHostControllingOverlay(streaming);
    }

    private void UpdateHostControllingOverlay(bool streaming)
    {
        if (HostControllingOverlay == null) return;

        if (streaming)
        {
            UpdateHostDurationDisplay();
            if (!_hostDurationTimer.IsEnabled)
            {
                _hostDurationTimer.Start();
            }

            if (_isControllingOverlayVisible && HostControllingOverlay.Visibility == Visibility.Visible)
            {
                return;
            }
        }
        else
        {
            _hostDurationTimer.Stop();
            if (!_isControllingOverlayVisible && HostControllingOverlay.Visibility == Visibility.Collapsed)
            {
                return;
            }
        }

        _isControllingOverlayVisible = streaming;
        _overlayFadeStoryboard?.Stop();
        if (streaming)
        {
            HostControllingOverlay.Visibility = Visibility.Visible;
        }

        double targetOpacity = streaming ? 1.0 : 0.0;
        var sb = new Storyboard();
        var fadeAnim = new DoubleAnimation
        {
            To = targetOpacity,
            Duration = new Duration(TimeSpan.FromMilliseconds(streaming ? 280 : 220)),
            EasingFunction = new CubicEase { EasingMode = EasingMode.EaseOut }
        };
        Storyboard.SetTarget(fadeAnim, HostControllingOverlay);
        Storyboard.SetTargetProperty(fadeAnim, "Opacity");
        sb.Children.Add(fadeAnim);

        _overlayFadeStoryboard = sb;
        sb.Completed += (_, _) =>
        {
            if (!ReferenceEquals(_overlayFadeStoryboard, sb)) return;
            HostControllingOverlay.Opacity = targetOpacity;
            if (!streaming)
            {
                HostControllingOverlay.Visibility = Visibility.Collapsed;
            }

            _overlayFadeStoryboard = null;
        };
        sb.Begin();
    }

    private void UpdateHostDurationDisplay()
    {
        if (HostControllingDurationText == null) return;

        DateTimeOffset startUtc = App.Engine.Coordinator.HostSessionStartedAtUtc
                                  ?? _fallbackHostStartUtc
                                  ?? DateTimeOffset.UtcNow;
        TimeSpan elapsed = DateTimeOffset.UtcNow - startUtc;
        if (elapsed < TimeSpan.Zero) elapsed = TimeSpan.Zero;

        HostControllingDurationText.Text = elapsed.TotalHours >= 1.0
            ? $"{(int)elapsed.TotalHours:D2}:{elapsed.Minutes:D2}:{elapsed.Seconds:D2}"
            : $"{elapsed.Minutes:D2}:{elapsed.Seconds:D2}";
    }

    private void UpdateDockActionLabels()
    {
        var s = App.Engine.SettingsService.Settings;
        DockInputLabel.Text = LocalizationService.GetString(
            s.HostAllowInputControl ? "Dock_InteractiveOn" : "Dock_ViewOnlyOn");

        DockAudioLabel.Text = LocalizationService.GetString(
            s.HostCaptureAudio ? "Dock_AudioOn" : "Dock_AudioMuted");
    }

    private async void ToggleAllowRemoteMenu_Click(object sender, RoutedEventArgs e)
    {
        if (App.Engine.Coordinator.IsHostStreaming || App.Engine.Coordinator.IsClientSessionActive) return;
        var s = App.Engine.SettingsService.Settings;
        s.AllowRemoteControl = !s.AllowRemoteControl;
        App.Engine.SettingsService.SaveSettings();
        UpdateHostStatusPill();
        await App.Engine.SyncSignalingStatusAsync();
    }

    private async void HomeAllowRemoteSwitch_Toggled(object sender, RoutedEventArgs e)
    {
        if (_updatingHomeRemoteSwitch || HomeAllowRemoteSwitch == null ||
            App.Engine.Coordinator.IsHostStreaming || App.Engine.Coordinator.IsClientSessionActive) return;
        App.Engine.SettingsService.Settings.AllowRemoteControl = HomeAllowRemoteSwitch.IsOn;
        App.Engine.SettingsService.SaveSettings();
        UpdateHostStatusPill();
        await App.Engine.SyncSignalingStatusAsync();
    }

    private void DockToggleInputControl_Click(object sender, RoutedEventArgs e)
    {
        if (App.Engine.Coordinator.IsHostStreaming) return;
        var s = App.Engine.SettingsService.Settings;
        s.HostAllowInputControl = !s.HostAllowInputControl;
        App.Engine.SettingsService.SaveSettings();
        UpdateDockActionLabels();
    }

    private void DockToggleAudio_Click(object sender, RoutedEventArgs e)
    {
        if (App.Engine.Coordinator.IsHostStreaming) return;
        var s = App.Engine.SettingsService.Settings;
        s.HostCaptureAudio = !s.HostCaptureAudio;
        App.Engine.SettingsService.SaveSettings();
        UpdateDockActionLabels();
    }

    private void DockToggleApproval_Click(object sender, RoutedEventArgs e)
    {
        if (App.Engine.Coordinator.IsHostStreaming) return;
        var s = App.Engine.SettingsService.Settings;
        s.RequireApprovalDialog = !s.RequireApprovalDialog;
        App.Engine.SettingsService.SaveSettings();
    }

    private void ReconnectDevice_Click(object sender, RoutedEventArgs e)
        => App.Engine.ConnectSignaling();

    private void OpenHostSettings_Click(object sender, RoutedEventArgs e)
    {
        if (App.Engine.Coordinator.IsHostStreaming) return;
        App.MainWindowInstance?.NavigateToHostControl();
    }

    private void GoToRemoteConnect_Click(object sender, RoutedEventArgs e)
    {
        if (App.Engine.Coordinator.IsHostStreaming) return;
        App.MainWindowInstance?.NavigateToRemoteConnect();
    }

    private void GoToGamepad_Click(object sender, RoutedEventArgs e)
        => App.MainWindowInstance?.NavigateToGamepadMapper();

    private void GoToSettings_Click(object sender, RoutedEventArgs e)
        => App.MainWindowInstance?.NavigateToSettings();

    private async void DisconnectHostSession_Click(object sender, RoutedEventArgs e)
    {
        DisconnectHostBtn.IsEnabled = false;
        ActiveHostBanner.Visibility = Visibility.Collapsed;
        ActiveHostBanner.IsExpanded = false;
        try
        {
            await Task.Run(() => App.Engine.Coordinator.StopHostSession());
        }
        catch (Exception ex)
        {
            App.Engine.Logging.Error($"DisconnectHostSession_Click error: {ex}");
        }
        finally
        {
            DisconnectHostBtn.IsEnabled = true;
            UpdateHostStatusPill();
        }
    }

    private async void BlacklistHostController_Click(object sender, RoutedEventArgs e)
    {
        var info = App.Engine.Coordinator.ActiveHostSessionInfo;
        if (info != null && IsSameAccountController(info)) return;
        BlacklistHostControllerBtn.IsEnabled = false;
        try
        {
            string localDevId = App.Engine.SettingsService.Identity.DeviceId;
            await App.Engine.Coordinator.BlacklistControllerOnDeviceAsync(localDevId);
            await Task.Run(() => App.Engine.Coordinator.StopHostSession());
        }
        catch (Exception ex)
        {
            App.Engine.Logging.Error($"BlacklistHostController_Click error: {ex}");
        }
        finally
        {
            BlacklistHostControllerBtn.IsEnabled = true;
            ActiveHostBanner.Visibility = Visibility.Collapsed;
            ActiveHostBanner.IsExpanded = false;
            UpdateHostStatusPill();
        }
    }

    private async void RenameLocalDevice_Click(object sender, RoutedEventArgs e)
    {
        if (XamlRoot == null || !App.Engine.AccountService.IsLoggedIn || App.Engine.Coordinator.IsHostStreaming)
            return;

        var id = App.Engine.SettingsService.Identity;
        var localDev = App.Engine.AccountService.FindPeerDevice(id.DeviceId)
                       ?? new AccountDeviceDto
                       {
                           DeviceId = id.DeviceId,
                           DeviceName = string.IsNullOrWhiteSpace(id.DeviceName)
                               ? Environment.MachineName
                               : id.DeviceName,
                           RawDeviceName = string.IsNullOrWhiteSpace(id.DeviceName)
                               ? Environment.MachineName
                               : id.DeviceName
                       };

        var (updated, _) = await DeviceRenameDialogHelper.ShowAsync(XamlRoot, ActualTheme, localDev);
        if (updated)
        {
            UpdateDeviceHeader();
            UpdateHostControllingHeadline();
            App.MainWindowInstance?.SyncSameAccountPeerNavItems();
        }
    }
}