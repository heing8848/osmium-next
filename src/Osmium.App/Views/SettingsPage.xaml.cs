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

namespace Osmium.App.Views;

public sealed partial class SettingsPage : Page
{
    private const int TabCount = 8;
    private const int CaptureSecurityTabIndex = 1;
    private const int RemotePowerTabIndex = 2;
    private const int VideoTabIndex = 3;
    private const int DevicesTabIndex = 6;

    private static bool IsHostLockedTab(int index)
        => index is CaptureSecurityTabIndex or RemotePowerTabIndex;

    private bool _loading = true;
    private bool _suppressNavSelection = false;
    private int _currentTabIndex = 0;
    private Storyboard? _tabTransitionStoryboard;

    public SettingsPage()
    {
        InitializeComponent();
        Loaded += SettingsPage_Loaded;
        Unloaded += SettingsPage_Unloaded;
        LocalizationService.LanguageChanged += () => DispatcherQueue.TryEnqueue(() =>
        {
            ApplyLocalization();
            LoadValues();
        });
        if (App.MainWindowInstance != null)
        {
            App.MainWindowInstance.AutoStartChangedFromTray += () => DispatcherQueue.TryEnqueue(() =>
            {
                bool prev = _loading;
                _loading = true;
                LaunchOnStartupSwitch.IsOn = StartupHelper.IsAutoStartEnabled();
                ServiceAutoStartSwitch.IsOn = StartupHelper.IsServiceAutoStartEnabled();
                UpdateServiceAutoStartRowVisibility();
                _loading = prev;
            });
        }

        App.Engine.Coordinator.HostSessionStarted += _ => DispatcherQueue.TryEnqueue(ApplyHostSecurityLockState);
        App.Engine.Coordinator.HostSessionEnded += _ => DispatcherQueue.TryEnqueue(ApplyHostSecurityLockState);
    }

    private void OnAccountSessionChanged()
        => DispatcherQueue.TryEnqueue(() =>
        {
            ApplyHostSecurityLockState();
            RenderDeviceManagementPanel();
        });

    private void OnSameAccountDevicesChanged(IReadOnlyList<AccountDeviceDto> _)
        => DispatcherQueue.TryEnqueue(RenderDeviceManagementPanel);

    private void OnSystemServiceStatusChanged()
        => DispatcherQueue.TryEnqueue(RefreshHostSystemServiceRowStatus);

    private void OnNetworkReadinessChanged(Osmium.Core.Services.NetworkReadinessSnapshot snap)
        => DispatcherQueue.TryEnqueue(() => ApplyNetworkReadinessSnapshot(snap));

    protected override void OnNavigatedTo(NavigationEventArgs e)
    {
        base.OnNavigatedTo(e);
        if (e.Parameter is string initialTab && !string.IsNullOrEmpty(initialTab))
        {
            int idx = GetTabIndex(initialTab);
            if (idx >= 0)
            {
                if (IsHostLockedTab(idx) && App.Engine.Coordinator.IsHostStreaming) idx = 0;
                _currentTabIndex = idx;
            }
        }
    }

    private void SettingsPage_Loaded(object sender, RoutedEventArgs e)
    {
        App.Engine.AccountService.SessionChanged -= OnAccountSessionChanged;
        App.Engine.AccountService.SessionChanged += OnAccountSessionChanged;
        App.Engine.AccountService.SameAccountDevicesChanged -= OnSameAccountDevicesChanged;
        App.Engine.AccountService.SameAccountDevicesChanged += OnSameAccountDevicesChanged;
        App.Engine.NetworkAutoConfig.ReadinessChanged -= OnNetworkReadinessChanged;
        App.Engine.NetworkAutoConfig.ReadinessChanged += OnNetworkReadinessChanged;
        SystemServiceHelper.StatusChanged -= OnSystemServiceStatusChanged;
        SystemServiceHelper.StatusChanged += OnSystemServiceStatusChanged;

        _loading = true;
        ApplyLocalization();
        LoadValues();
        if (IsHostLockedTab(_currentTabIndex) && App.Engine.Coordinator.IsHostStreaming)
        {
            _currentTabIndex = 0;
        }

        ApplyTabSelectionImmediate(_currentTabIndex);
        ApplyHostSecurityLockState();
        if (App.IsPendingLanguageRestart)
        {
            LangRestartBar.Severity = InfoBarSeverity.Informational;
            LangRestartBar.Message = LocalizationService.GetString("Settings_LangRestartPendingMsg");
            LangRestartBar.IsOpen = true;
        }

        _loading = false;

        if (_currentTabIndex == DevicesTabIndex && App.Engine.AccountService.IsLoggedIn)
        {
            _ = RefreshSettingsDevicesAsync();
        }
    }

    private void SettingsPage_Unloaded(object sender, RoutedEventArgs e)
    {
        App.Engine.AccountService.SessionChanged -= OnAccountSessionChanged;
        App.Engine.AccountService.SameAccountDevicesChanged -= OnSameAccountDevicesChanged;
        App.Engine.NetworkAutoConfig.ReadinessChanged -= OnNetworkReadinessChanged;
        SystemServiceHelper.StatusChanged -= OnSystemServiceStatusChanged;
    }

    private void ApplyHostSecurityLockState()
    {
        if (NavTabCaptureSecurity == null) return;
        bool locked = App.Engine.Coordinator.IsHostStreaming;

        NavTabCaptureSecurity.IsEnabled = !locked;
        if (NavTabRemotePower != null)
        {
            NavTabRemotePower.IsEnabled = !locked;
        }

        if (locked && IsHostLockedTab(_currentTabIndex))
        {
            ApplyTabSelectionImmediate(0);
        }

        EnableEncryptionSwitch.IsEnabled = !locked;
        if (EncodeGpuCombo != null)
        {
            EncodeGpuCombo.IsEnabled = !locked;
        }
        DeviceAliasBox.IsEnabled = !locked;
        CodePolicyCombo.IsEnabled = !locked;
        UseFixedCodeSwitch.IsEnabled = !locked;
        FixedCodeBox.IsEnabled = !locked && UseFixedCodeSwitch.IsOn;
        FixedCodeBox.AllowReveal = !locked;
        HostCaptureAudioSwitch.IsEnabled = !locked;
        HostAllowInputSwitch.IsEnabled = !locked;
        HostCaptureCursorSwitch.IsEnabled = !locked;
        if (HostAllowPrivacyScreenSwitch != null)
            HostAllowPrivacyScreenSwitch.IsEnabled = !locked && HostAllowInputSwitch.IsOn;
        if (HostPrivacyModeCombo != null)
            HostPrivacyModeCombo.IsEnabled = !locked && HostAllowInputSwitch.IsOn && (HostAllowPrivacyScreenSwitch?.IsOn ?? false);
        if (HostAutoPrivacyOnConnectSwitch != null)
            HostAutoPrivacyOnConnectSwitch.IsEnabled = !locked && HostAllowInputSwitch.IsOn && (HostAllowPrivacyScreenSwitch?.IsOn ?? false);
        if (HostLockOnDisconnectSwitch != null)
            HostLockOnDisconnectSwitch.IsEnabled = !locked;
        if (HostVirtualDisplaySwitch != null)
        {
            HostVirtualDisplaySwitch.IsEnabled = !locked && HostAllowInputSwitch.IsOn;
        }
        HostAllowDriverMgmtSwitch.IsEnabled = !locked;
        HostRequireDriverConfirmSwitch.IsEnabled = !locked && HostAllowDriverMgmtSwitch.IsOn;
        HostAllowFileTransferSwitch.IsEnabled = !locked;
        HostAllowQuickLaunchSwitch.IsEnabled = !locked;
        bool powerProfileBlocked = App.Engine.AccountService.IsLoggedIn && !App.Engine.AccountService.IsProfileComplete;
        HostAllowRemotePowerSwitch.IsEnabled = !locked && !powerProfileBlocked;
        ConfigureWolBtn.IsEnabled = !locked && !powerProfileBlocked;
        ServiceAutoStartSwitch.IsEnabled = !locked;
        HostNotifyOnConnectSwitch.IsEnabled = !locked;
        HostFlashTaskbarOnConnectSwitch.IsEnabled = !locked;
        HostMinimizeOnConnectSwitch.IsEnabled = !locked;
        HostLockWindowDuringRemoteSwitch.IsEnabled = !locked;
        InstallSystemServiceBtn.IsEnabled = !locked;
        InstallDriversBtn.IsEnabled = !locked;
        if (locked)
        {
            UninstallSystemServiceBtn.IsEnabled = false;
            UninstallDriversBtn.IsEnabled = false;
            RestoreWolBtn.IsEnabled = false;
            if (BtnRefreshRemotePowerStatus != null)
            {
                BtnRefreshRemotePowerStatus.IsEnabled = false;
            }
        }
        else
        {
            RefreshHostSystemServiceRowStatus();
            RefreshHostDriverRowStatus();
            RefreshHostRemotePowerRowStatus();
        }

        RenderDeviceManagementPanel();
    }

    private void SettingsTabViewport_SizeChanged(object sender, SizeChangedEventArgs e)
    {
        if (e.NewSize.Width > 0 && e.NewSize.Height > 0)
        {
            SettingsTabViewport.Clip = new RectangleGeometry
            {
                Rect = new Windows.Foundation.Rect(0, 0, e.NewSize.Width, e.NewSize.Height)
            };
        }
    }

    public void SelectTab(string tabKey)
    {
        int targetIndex = GetTabIndex(tabKey);
        if (targetIndex < 0) return;
        if (IsHostLockedTab(targetIndex) && App.Engine.Coordinator.IsHostStreaming) return;

        var navItem = GetNavItem(targetIndex);
        if (!Equals(SettingsNavView.SelectedItem, navItem))
        {
            _suppressNavSelection = true;
            SettingsNavView.SelectedItem = navItem;
            _suppressNavSelection = false;
        }

        SwitchSettingsTab(targetIndex);
    }

    private void SettingsNavView_SelectionChanged(NavigationView sender, NavigationViewSelectionChangedEventArgs args)
    {
        if (_suppressNavSelection || PanelGeneral == null) return;
        if (args.SelectedItem is NavigationViewItem item && item.Tag is string tag)
        {
            int targetIndex = GetTabIndex(tag);
            if (IsHostLockedTab(targetIndex) && App.Engine.Coordinator.IsHostStreaming)
            {
                _suppressNavSelection = true;
                SettingsNavView.SelectedItem = GetNavItem(IsHostLockedTab(_currentTabIndex) ? 0 : _currentTabIndex);
                _suppressNavSelection = false;
                return;
            }

            if (targetIndex >= 0)
            {
                SwitchSettingsTab(targetIndex);
            }
        }
    }

    private void ApplyTabSelectionImmediate(int targetIndex)
    {
        _currentTabIndex = targetIndex;
        _suppressNavSelection = true;
        SettingsNavView.SelectedItem = GetNavItem(targetIndex);
        _suppressNavSelection = false;

        for (int i = 0; i < TabCount; i++)
        {
            var (panel, translate) = GetTabParts(i);
            panel.Visibility = i == targetIndex ? Visibility.Visible : Visibility.Collapsed;
            panel.Opacity = 1.0;
            translate.X = 0;
        }
    }

    private void SwitchSettingsTab(int targetIndex)
    {
        if (IsHostLockedTab(targetIndex) && App.Engine.Coordinator.IsHostStreaming) return;
        int previousIndex = _currentTabIndex;
        if (targetIndex == previousIndex) return;

        _tabTransitionStoryboard?.Stop();
        _currentTabIndex = targetIndex;

        StackPanel? targetPanel = null;
        TranslateTransform? targetTranslate = null;

        for (int i = 0; i < TabCount; i++)
        {
            var (panel, translate) = GetTabParts(i);
            if (i == targetIndex)
            {
                targetPanel = panel;
                targetTranslate = translate;
            }
            else
            {
                panel.Visibility = Visibility.Collapsed;
                panel.Opacity = 1.0;
                translate.X = 0;
            }
        }

        if (targetPanel == null || targetTranslate == null) return;

        SettingsScrollViewer.ChangeView(null, 0, null, true);

        int direction = targetIndex > previousIndex ? 1 : -1;
        double width = SettingsTabViewport?.ActualWidth ?? 0;
        double slideOffset = Math.Min(100.0, Math.Max(width * 0.22, 64.0)) * direction;

        targetPanel.Visibility = Visibility.Visible;
        targetPanel.Opacity = 0;
        targetTranslate.X = slideOffset;

        var storyboard = new Storyboard();
        var slideDuration = new Duration(TimeSpan.FromMilliseconds(280));
        var fadeDuration = new Duration(TimeSpan.FromMilliseconds(200));
        var slideEasing = new ExponentialEase { Exponent = 5, EasingMode = EasingMode.EaseOut };
        var fadeEasing = new CubicEase { EasingMode = EasingMode.EaseOut };

        var slideAnim = new DoubleAnimation
        {
            To = 0,
            Duration = slideDuration,
            EasingFunction = slideEasing,
            EnableDependentAnimation = false
        };
        Storyboard.SetTarget(slideAnim, targetTranslate);
        Storyboard.SetTargetProperty(slideAnim, "X");

        var fadeAnim = new DoubleAnimation
        {
            To = 1.0,
            Duration = fadeDuration,
            EasingFunction = fadeEasing
        };
        Storyboard.SetTarget(fadeAnim, targetPanel);
        Storyboard.SetTargetProperty(fadeAnim, "Opacity");

        storyboard.Children.Add(slideAnim);
        storyboard.Children.Add(fadeAnim);

        _tabTransitionStoryboard = storyboard;
        storyboard.Completed += (_, _) =>
        {
            if (!ReferenceEquals(_tabTransitionStoryboard, storyboard)) return;
            targetTranslate.X = 0;
            targetPanel.Opacity = 1.0;
            _tabTransitionStoryboard = null;
        };
        storyboard.Begin();

        if (targetIndex == RemotePowerTabIndex)
        {
            RefreshHostRemotePowerRowStatus();
        }
        else if (targetIndex == VideoTabIndex)
        {
            bool prev = _loading;
            _loading = true;
            App.Engine.RefreshGpus();
            PopulateGpuCombos();
            _loading = prev;
        }
        else if (targetIndex == 5)
        {
            ApplyNetworkReadinessSnapshot(App.Engine.NetworkAutoConfig.CurrentSnapshot);
        }
        else if (targetIndex == DevicesTabIndex)
        {
            RenderDeviceManagementPanel();
            if (App.Engine.AccountService.IsLoggedIn)
            {
                _ = RefreshSettingsDevicesAsync();
            }
        }

        DispatcherQueue.TryEnqueue(() => PopupCornerHelper.AttachToTree(targetPanel));
    }

    private static int GetTabIndex(string tag) => tag switch
    {
        "General" => 0,
        "CaptureSecurity" => 1,
        "RemotePower" => 2,
        "Video" => 3,
        "AudioInput" => 4,
        "Network" => 5,
        "Devices" => 6,
        "About" => 7,
        _ => -1
    };

    private NavigationViewItem GetNavItem(int index) => index switch
    {
        0 => NavTabGeneral,
        1 => NavTabCaptureSecurity,
        2 => NavTabRemotePower,
        3 => NavTabVideo,
        4 => NavTabAudioInput,
        5 => NavTabNetwork,
        6 => NavTabDevices,
        _ => NavTabAbout
    };

    private (StackPanel Panel, TranslateTransform Translate) GetTabParts(int index) => index switch
    {
        0 => (PanelGeneral, PanelGeneralTranslate),
        1 => (PanelCaptureSecurity, PanelCaptureSecurityTranslate),
        2 => (PanelRemotePower, PanelRemotePowerTranslate),
        3 => (PanelVideo, PanelVideoTranslate),
        4 => (PanelAudioInput, PanelAudioInputTranslate),
        5 => (PanelNetwork, PanelNetworkTranslate),
        6 => (PanelDevices, PanelDevicesTranslate),
        _ => (PanelAbout, PanelAboutTranslate)
    };

    private void LoadValues()
    {
        bool prev = _loading;
        _loading = true;

        var s = App.Engine.SettingsService.Settings;
        var id = App.Engine.SettingsService.Identity;

        HostDisplayCombo.Items.Clear();
        var friendlyDisplays = DisplayHelper.GetFriendlyMonitorNamesByGdiDevice();
        foreach (var d in App.Engine.Displays)
        {
            HostDisplayCombo.Items.Add(new ComboBoxItem
            {
                Content = DisplayHelper.FormatDisplayOption(d, friendlyDisplays),
                Tag = d.Index
            });
        }

        if (HostDisplayCombo.Items.Count == 0)
        {
            HostDisplayCombo.Items.Add(new ComboBoxItem
                { Content = LocalizationService.GetString("Host_DefaultDisplay"), Tag = 0 });
        }

        SelectByTag(HostDisplayCombo, s.HostDisplayIndex.ToString());

        SelectByTag(HostMaxResCombo, $"{s.HostMaxWidth}x{s.HostMaxHeight}");
        HostLimitVideoRatesSwitch.IsOn = s.HostLimitVideoRates;
        HostVideoRateLimits.Visibility = s.HostLimitVideoRates ? Visibility.Visible : Visibility.Collapsed;
        SelectByTag(HostMaxFpsCombo, Math.Min(s.HostMaxFps, OsmiumSettings.MaxStreamFps).ToString());
        HostBitrateSlider.Value = Math.Clamp(s.HostMaxBitrateKbps, 2000, 500000);
        HostBitrateLabel.Text = $"{HostBitrateSlider.Value / 1000.0:F0} Mbps";

        SelectByTag(HostCodecCombo, ((int)s.HostCodec).ToString());
        SelectByTag(HostEncoderModeCombo, ((int)s.HostEncoderMode).ToString());

        DeviceAliasBox.Text = id.DeviceName;
        SelectByTag(CodePolicyCombo, ((int)id.RefreshPolicy).ToString());
        UseFixedCodeSwitch.IsOn = id.UseFixedAccessCode;
        FixedCodeBox.Password = id.FixedAccessCode;
        bool locked = App.Engine.Coordinator.IsHostStreaming;
        FixedCodeBox.IsEnabled = !locked && id.UseFixedAccessCode;
        FixedCodeBox.AllowReveal = !locked;

        HostCaptureAudioSwitch.IsOn = s.HostCaptureAudio;
        HostAllowInputSwitch.IsOn = s.HostAllowInputControl;
        HostCaptureCursorSwitch.IsOn = s.HostCaptureCursor;
        HostVirtualDisplaySwitch.IsOn = s.HostEnableVirtualDisplay;
        HostVirtualDisplaySwitch.IsEnabled = !locked && s.HostAllowInputControl;
        HostAllowPrivacyScreenSwitch.IsOn = s.HostAllowPrivacyScreen;
        HostAllowPrivacyScreenSwitch.IsEnabled = !locked && s.HostAllowInputControl;
        if (HostPrivacyModeCombo != null)
        {
            SelectByTag(HostPrivacyModeCombo, Math.Clamp(s.HostPrivacyMode, 0, 2).ToString());
            HostPrivacyModeCombo.IsEnabled = !locked && s.HostAllowInputControl && s.HostAllowPrivacyScreen;
        }
        if (HostAutoPrivacyOnConnectSwitch != null)
        {
            HostAutoPrivacyOnConnectSwitch.IsOn = s.HostAutoEnablePrivacyOnConnect;
            HostAutoPrivacyOnConnectSwitch.IsEnabled = !locked && s.HostAllowInputControl && s.HostAllowPrivacyScreen;
        }
        if (HostLockOnDisconnectSwitch != null)
        {
            HostLockOnDisconnectSwitch.IsOn = s.HostLockWorkstationOnDisconnect;
            HostLockOnDisconnectSwitch.IsEnabled = !locked;
        }
        RefreshPrivacyWallpaperButtons();
        HostAllowDriverMgmtSwitch.IsOn = s.HostAllowRemoteDriverMgmt;
        HostRequireDriverConfirmSwitch.IsOn = s.HostRequireDriverConfirm;
        HostRequireDriverConfirmSwitch.IsEnabled = !locked && s.HostAllowRemoteDriverMgmt;
        HostAllowFileTransferSwitch.IsOn = s.HostAllowFileTransfer;
        HostAllowQuickLaunchSwitch.IsOn = s.HostAllowQuickLaunch;
        HostAllowRemotePowerSwitch.IsOn = s.HostAllowRemotePower;
        HostNotifyOnConnectSwitch.IsOn = s.HostNotifyOnConnect;
        HostFlashTaskbarOnConnectSwitch.IsOn = s.HostFlashTaskbarOnConnect;
        HostMinimizeOnConnectSwitch.IsOn = s.HostMinimizeOnConnect;
        HostLockWindowDuringRemoteSwitch.IsOn = s.HostLockWindowDuringRemote;
        RefreshHostSystemServiceRowStatus();
        RefreshHostDriverRowStatus();
        RefreshHostRemotePowerRowStatus();

        var network = s.Network;
        SignalingServerBox.Text = network.SignalingServerUrl;
        StunServersBox.Text = string.Join(Environment.NewLine, network.StunServerUrls);
        TurnServersBox.Text = string.Join(Environment.NewLine, network.TurnServerUrls);
        TurnUsernameBox.Text = network.TurnUsername;
        TurnPasswordBox.Password = network.TurnPassword;
        TailscaleSwitch.IsOn = network.PreferTailscale;
        NetworkDiagnosticsSwitch.IsOn = network.EnableConnectionDiagnostics;
        if (AutoUpnpSwitch != null) AutoUpnpSwitch.IsOn = network.AutoUpnpPortMapping;
        if (AutoFirewallSwitch != null) AutoFirewallSwitch.IsOn = network.AutoConfigureFirewall;
        if (PersistentUdpPortBox != null) PersistentUdpPortBox.Value = network.PersistentDirectUdpPort;
        ApplyNetworkReadinessSnapshot(App.Engine.NetworkAutoConfig.CurrentSnapshot);
        StunPortBox.Value = s.StunPortOverride;
        PacketSizeBox.Value = Math.Clamp(s.PacketSize, 512, 1460);
        BypassProxySwitch.IsOn = s.BypassLocalProxy;
        RelayOnlySwitch.IsOn = s.RelayOnly;
        EnableEncryptionSwitch.IsOn = s.EnableEncryption;

        PopulateResolutionCombo(s.TargetWidth, s.TargetHeight);
        s.Fps = Math.Clamp(s.Fps > 0 ? s.Fps : 60, OsmiumSettings.MinStreamFps, OsmiumSettings.MaxStreamFps);
        PopulateFpsCombo(s.Fps);

        UnlockBitrateSwitch.IsOn = s.UnlockBitrate;
        AutoAdjustBitrateSwitch.IsOn = s.AutoAdjustBitrate;
        UpdateBitrateSliderBoundsAndValue();

        SelectByTag(WindowModeCombo, ((int)s.WindowMode).ToString());
        SelectByTag(ClientCodecCombo, ((int)s.VideoCodec).ToString());
        SelectByTag(ClientDecoderCombo, ((int)s.VideoDecoderMode).ToString());
        App.Engine.RefreshGpus();
        PopulateGpuCombos();
        SelectByTag(AudioChannelsCombo, ((int)s.AudioChannels).ToString());
        SelectByTag(CaptureSysKeysCombo, ((int)s.CaptureSysKeys).ToString());
        SelectByTag(LanguageCombo, s.Language);
        SelectByTag(ThemeCombo, ((int)s.UiTheme).ToString());
        SelectByTag(UiDisplayModeCombo, ((int)s.UiDisplayMode).ToString());
        SelectByTag(PeerPreviewModeCombo, ((int)s.DefaultPeerPreviewMode).ToString());

        VsyncSwitch.IsOn = s.EnableVsync;
        FramePacingSwitch.IsOn = s.EnableFramePacing;
        FramePacingSwitch.IsEnabled = s.EnableVsync;
        EnableHdrSwitch.IsOn = s.EnableHdr;
        EnableYuv444Switch.IsOn = s.EnableYuv444;
        PerfOverlaySwitch.IsOn = s.ShowPerformanceOverlay;
        ConnWarningsSwitch.IsOn = s.ShowConnectionWarnings;
        ConfWarningsSwitch.IsOn = s.ShowConfigurationWarnings;

        MuteHostSpeakersSwitch.IsOn = s.MuteHostSpeakers;
        if (EnableVirtualMicSwitch != null) EnableVirtualMicSwitch.IsOn = s.EnableVirtualMic;
        if (MuteRemoteAudioSwitch != null) MuteRemoteAudioSwitch.IsOn = s.MuteRemoteAudio;
        MuteOnFocusLossSwitch.IsOn = s.MuteOnFocusLoss;
        if (PreferredMouseModeCombo != null)
            SelectByTag(PreferredMouseModeCombo, ((int)s.PreferredMouseMode).ToString());

        AbsMouseSwitch.IsOn = s.AbsoluteMouseMode;
        AbsTouchSwitch.IsOn = s.AbsoluteTouchMode;
        SwapMouseSwitch.IsOn = s.SwapMouseButtons;
        ReverseScrollSwitch.IsOn = s.ReverseScrollDirection;
        MultiControllerSwitch.IsOn = s.MultiController;
        SwapFaceButtonsSwitch.IsOn = s.SwapFaceButtons;
        GamepadMouseSwitch.IsOn = s.GamepadMouse;
        BackgroundGamepadSwitch.IsOn = s.BackgroundGamepad;
        KeepAwakeSwitch.IsOn = s.KeepAwake;
        CloseToTraySwitch.IsOn = s.CloseToTray;
        HideToTrayOnMinimizeSwitch.IsOn = s.HideToTrayOnMinimize;
        SharedClipboardDefaultSwitch.IsOn = s.EnableSharedClipboard;
        SharedClipboardImagesSwitch.IsOn = s.SharedClipboardSyncImages;
        SelectByTag(SharedClipboardMaxSizeCombo, Math.Clamp(s.SharedClipboardMaxSizeMb, 2, 32).ToString());
        FileTransferDefaultSwitch.IsOn = s.EnableFileTransfer;
        if (AutoSyncClipboardFilesSwitch != null)
            AutoSyncClipboardFilesSwitch.IsOn = s.AutoSyncClipboardFiles;
        SelectByTag(FileTransferDirectionCombo, ((int)s.FileTransferDirection).ToString());
        SelectByTag(FileTransferMaxSizeCombo,
            s.FileTransferMaxSizeMb <= 0 ? "0" : Math.Clamp(s.FileTransferMaxSizeMb, 64, 2048).ToString());
        if (FileTransferThreadsCombo != null)
            SelectByTag(FileTransferThreadsCombo, Math.Clamp(s.FileTransferThreads, 0, 12).ToString());
        if (FileTransferProfileCombo != null)
            SelectByTag(FileTransferProfileCombo, Math.Clamp(s.FileTransferBandwidthProfileMode, 0, 2).ToString());
        if (FileTransferBufferCombo != null)
            SelectByTag(FileTransferBufferCombo, Math.Clamp(s.FileTransferBufferSizeKb, 64, 1024).ToString());
        if (FileTransferWindowCombo != null)
            SelectByTag(FileTransferWindowCombo, Math.Clamp(s.FileTransferWindowScale, 0, 2).ToString());
        if (FileTransferSplitMinCombo != null)
            SelectByTag(FileTransferSplitMinCombo, Math.Clamp(s.FileTransferMultiThreadMinMb, 0, 16).ToString());
        if (NotificationHistoryLimitCombo != null)
            SelectByTag(NotificationHistoryLimitCombo, Math.Clamp(s.NotificationHistoryLimit, 50, 500).ToString());
        if (AutoExtractOtpSwitch != null)
            AutoExtractOtpSwitch.IsOn = s.AutoExtractOtp;
        if (FileReceiveDirPathText != null)
        {
            FileReceiveDirPathText.Text = s.ResolveFileReceiveDirectory();
        }
        if (NotificationMirrorSwitch != null)
        {
            NotificationMirrorSwitch.IsOn = s.EnableNotificationMirroring;
        }
        ShowSidebarDevicesSwitch.IsOn = s.ShowSameAccountDevicesInSidebar;
        LaunchOnStartupSwitch.IsOn = StartupHelper.IsAutoStartEnabled();
        ServiceAutoStartSwitch.IsOn = StartupHelper.IsServiceAutoStartEnabled();
        UpdateServiceAutoStartRowVisibility();
        RenderDeviceManagementPanel();
        AboutVersionText.Text = $"Version {AppVersionInfo.DisplayVersion}";
        AboutBuildText.Text = $"{AppVersionInfo.BuildIdentifier} (proto {AppVersionInfo.Current})";

        _loading = prev;
    }

    private void ApplyLocalization()
    {
        bool prev = _loading;
        _loading = true;

        SettingsTitleText.Text = LocalizationService.GetString("Settings_PageTitle");
        NavTabGeneral.Content = LocalizationService.GetString("Tab_General");
        NavTabCaptureSecurity.Content = LocalizationService.GetString("Tab_CaptureSecurity");
        NavTabRemotePower.Content = LocalizationService.GetString("Tab_RemotePower");
        NavTabVideo.Content = LocalizationService.GetString("Tab_Video");
        NavTabAudioInput.Content = LocalizationService.GetString("Tab_AudioInput");
        NavTabNetwork.Content = LocalizationService.GetString("Tab_Network");
        NavTabDevices.Content = LocalizationService.GetString("Tab_Devices");
        NavTabAbout.Content = LocalizationService.GetString("Tab_About");

        RowLanguage.Title = LocalizationService.GetString("Set_Language");
        RowTheme.Title = LocalizationService.GetString("Set_Theme");
        RowUiDisplayMode.Title = LocalizationService.GetString("Set_UiMode");
        RowKeepAwake.Title = LocalizationService.GetString("Set_KeepAwake");
        RowKeepAwake.Description = LocalizationService.GetString("Set_KeepAwakeDesc");
        RowCloseToTray.Title = LocalizationService.GetString("Set_CloseToTray");
        RowHideToTrayOnMinimize.Title = LocalizationService.GetString("Set_HideToTrayOnMinimize");
        RowLaunchOnStartup.Title = LocalizationService.GetString("Set_AutoStart");
        RowLaunchOnStartup.Description = LocalizationService.GetString("Set_AutoStartDesc");
        RowServiceAutoStart.Title = LocalizationService.GetString("Set_ServiceAutoStart");
        RowServiceAutoStart.Description = LocalizationService.GetString("Set_ServiceAutoStartDesc");

        SecClipboardTransferTitle.Text = LocalizationService.GetString("Set_SecClipboardTransfer");
        RowSharedClipboardDefault.Title = LocalizationService.GetString("Set_SharedClipboardDefault");
        RowSharedClipboardDefault.Description = LocalizationService.GetString("Set_SharedClipboardDefaultDesc");
        RowSharedClipboardImages.Title = LocalizationService.GetString("Set_SharedClipboardImages");
        RowSharedClipboardImages.Description = LocalizationService.GetString("Set_SharedClipboardImagesDesc");
        RowSharedClipboardMaxSize.Title = LocalizationService.GetString("Set_SharedClipboardMaxSize");
        RowFileTransferDefault.Title = LocalizationService.GetString("Set_FileTransferDefault");
        RowFileTransferDefault.Description = LocalizationService.GetString("Set_FileTransferDefaultDesc");
        RowFileTransferDirection.Title = LocalizationService.GetString("Set_FileTransferDirection");
        RowFileTransferMaxSize.Title = LocalizationService.GetString("Set_FileTransferMaxSize");
        if (FileTransferMaxUnlimitedItem != null)
        {
            FileTransferMaxUnlimitedItem.Content = LocalizationService.GetString("Set_FileMaxUnlimited");
        }
        RowFileTransferClearCache.Title = LocalizationService.GetString("Set_FileTransferClearCache");
        RowFileTransferClearCache.Description = LocalizationService.GetString("Set_FileTransferClearCacheDesc");
        ClearTransferCacheBtn.Content = LocalizationService.GetString("Set_ClearCacheBtn");

        LocalizationService.SetComboItems(FileTransferDirectionCombo,
            ("Set_FileDirBidirectional", "0"),
            ("Set_FileDirCtrlToHost", "1"),
            ("Set_FileDirHostToCtrl", "2"));

        LocalizationService.SetComboItems(LanguageCombo,
            ("Set_LangAuto", "auto"), ("Set_LangZh", "zh-CN"), ("Set_LangEn", "en-US"));
        LocalizationService.SetComboItems(ThemeCombo,
            ("Set_ThemeLight", "0"), ("Set_ThemeDark", "1"), ("Set_ThemeSystem", "2"));
        LocalizationService.SetComboItems(UiDisplayModeCombo,
            ("Set_UiWindowed", "0"), ("Set_UiMaximized", "1"), ("Set_UiFullscreen", "2"));

        SecHostVideoTitle.Text = LocalizationService.GetString("Host_SecVideo");
        SecHostSecurityTitle.Text = LocalizationService.GetString("Host_SecSecurity");
        SecHostPermissionsTitle.Text = LocalizationService.GetString("Host_SecPermissions");

        RowHostDisplay.Title = LocalizationService.GetString("Host_RowDisplay");
        RowHostVirtualDisplay.Title = LocalizationService.GetString("Host_RowVirtualDisplay");
        RowHostVirtualDisplay.Description = LocalizationService.GetString("Host_RowVirtualDisplayDesc");
        bool isZhUi = LocalizationService.ActiveLanguage.StartsWith("zh", StringComparison.OrdinalIgnoreCase);
        if (RowHostRestorePhysicalDisplays != null)
        {
            RowHostRestorePhysicalDisplays.Title = isZhUi ? "修复物理显示器与多屏布局" : "Restore Physical Displays";
            RowHostRestorePhysicalDisplays.Description = isZhUi
                ? "关闭残留虚拟屏并重新点亮所有已插线但被断开的外接物理显示器（多显卡适用）"
                : "Detach idle virtual displays and re-enable all connected physical monitors across all GPUs";
        }
        if (HostRestorePhysicalDisplaysBtn != null)
        {
            HostRestorePhysicalDisplaysBtn.Content = isZhUi ? "一键恢复物理屏" : "Restore Monitors";
        }
        RowHostMaxRes.Title = LocalizationService.GetString("Host_RowMaxRes");
        RowHostLimitVideoRates.Title = LocalizationService.GetString("Host_LimitVideoRates");
        RowHostMaxFps.Title = LocalizationService.GetString("Host_RowMaxFps");
        RowHostMaxBitrate.Title = LocalizationService.GetString("Host_RowMaxBitrate");
        RowHostCodec.Title = LocalizationService.GetString("Host_RowCodec");
        RowHostEncoderMode.Title = LocalizationService.GetString("Host_RowEncoderMode");

        RowDeviceAlias.Title = LocalizationService.GetString("Host_RowAlias");
        RowCodePolicy.Title = LocalizationService.GetString("Host_RowCodePolicy");
        RowFixedSwitch.Title = LocalizationService.GetString("Host_RowFixedSwitch");
        RowFixedBox.Title = LocalizationService.GetString("Host_RowFixedBox");
        FixedCodeBox.PlaceholderText = LocalizationService.GetString("Host_FixedPlaceholder");

        RowHostAudio.Title = LocalizationService.GetString("Host_RowAudio");
        RowHostInput.Title = LocalizationService.GetString("Host_RowInput");
        RowHostCursor.Title = LocalizationService.GetString("Host_RowCursor");
        RowHostAllowPrivacyScreen.Title = LocalizationService.GetString("Host_AllowPrivacyScreen");
        RowHostAllowPrivacyScreen.Description = LocalizationService.GetString("Host_PrivacyScreenExitHint");
        RowHostPrivacyWallpaper.Title = LocalizationService.GetString("Host_PrivacyWallpaper");
        HostResetPrivacyWallpaperBtn.Content = LocalizationService.GetString("Host_PrivacyWallpaperReset");
        RefreshPrivacyWallpaperButtons();
        RowHostSystemService.Title = LocalizationService.GetString("Host_RowSystemService");
        RowHostDrivers.Title = LocalizationService.GetString("Host_RowDrivers");
        RowHostAllowRemoteDriverMgmt.Title = LocalizationService.GetString("Host_RowAllowDriverMgmt");
        RowHostAllowRemoteDriverMgmt.Description = LocalizationService.GetString("Host_RowAllowDriverMgmtDesc");
        RowHostRequireDriverConfirm.Title = LocalizationService.GetString("Host_RowRequireDriverConfirm");
        RowHostRequireDriverConfirm.Description = LocalizationService.GetString("Host_RowRequireDriverConfirmDesc");
        RowHostAllowFileTransfer.Title = LocalizationService.GetString("Host_RowAllowFileTransfer");
        RowHostAllowFileTransfer.Description = LocalizationService.GetString("Host_RowAllowFileTransferDesc");
        RowHostAllowQuickLaunch.Title = LocalizationService.GetString("Host_RowAllowQuickLaunch");
        RowHostAllowQuickLaunch.Description = LocalizationService.GetString("Host_RowAllowQuickLaunchDesc");
        SecRemotePowerLocalTitle.Text = LocalizationService.GetString("Power_SecLocalTitle");
        SecRemotePowerEnvTitle.Text = LocalizationService.GetString("Power_SecEnvTitle");
        RowHostAllowRemotePower.Title = LocalizationService.GetString("Host_RowAllowRemotePower");
        RowHostAllowRemotePower.Description = LocalizationService.GetString("Host_RowAllowRemotePowerDesc");
        RowHostWolConfig.Title = LocalizationService.GetString("Power_RowWolConfigTitle");
        ConfigureWolBtn.Content = LocalizationService.GetString("Host_ConfigureWolBtn");
        RestoreWolBtn.Content = LocalizationService.GetString("Host_RestoreWolBtn");
        RowRemotePowerNicInfo.Title = LocalizationService.GetString("Power_RowNicInfoTitle");
        RowRemotePowerBiosTip.Title = LocalizationService.GetString("Power_RowBiosTipTitle");
        RowRemotePowerBiosTip.Description = LocalizationService.GetString("Power_RowBiosTipDesc");
        BtnRefreshRemotePowerStatus.Content = LocalizationService.GetString("Gamepad_RefreshBtn");
        SecHostAlertsTitle.Text = LocalizationService.GetString("Host_SecAlerts");
        RowHostNotifyOnConnect.Title = LocalizationService.GetString("Host_RowNotifyOnConnect");
        RowHostNotifyOnConnect.Description = LocalizationService.GetString("Host_RowNotifyOnConnectDesc");
        RowHostFlashTaskbarOnConnect.Title = LocalizationService.GetString("Host_RowFlashTaskbarOnConnect");
        RowHostFlashTaskbarOnConnect.Description = LocalizationService.GetString("Host_RowFlashTaskbarOnConnectDesc");
        RowHostLockWindowDuringRemote.Title = LocalizationService.GetString("Set_HostLockWindowTitle");
        RowHostLockWindowDuringRemote.Description = LocalizationService.GetString("Set_HostLockWindowDesc");
        RefreshHostSystemServiceRowStatus();
        RefreshHostDriverRowStatus();
        RefreshHostRemotePowerRowStatus();

        HostMaxResCombo.Items.Clear();
        HostMaxResCombo.Items.Add(new ComboBoxItem
            { Content = LocalizationService.GetString("Host_ResNative"), Tag = "0x0" });
        foreach (string res in new[]
                 {
                     "7680x4320 - 8K", "5120x2880 - 5K", "3840x2160 - 4K",
                     "3440x1440 - UWQHD", "2560x1440 - 2K", "1920x1080 - 1080p", "1280x720 - 720p"
                 })
        {
            HostMaxResCombo.Items.Add(new ComboBoxItem { Content = res, Tag = res.Split(' ')[0] });
        }

        HostCodecCombo.Items.Clear();
        HostCodecCombo.Items.Add(new ComboBoxItem
            { Content = LocalizationService.GetString("Host_CodecAuto"), Tag = "0" });
        HostCodecCombo.Items.Add(new ComboBoxItem { Content = "H.264", Tag = "1" });
        HostCodecCombo.Items.Add(new ComboBoxItem { Content = "HEVC", Tag = "2" });
        HostCodecCombo.Items.Add(new ComboBoxItem { Content = "AV1", Tag = "3" });

        LocalizationService.SetComboItems(
            HostEncoderModeCombo,
            ("Host_EncAuto", "0"),
            ("Host_EncHw", "1"),
            ("Host_EncSw", "2"));

        LocalizationService.SetComboItems(
            CodePolicyCombo,
            ("Host_PolicyManual", "0"),
            ("Host_PolicyAfterSession", "1"),
            ("Host_PolicyOnStartup", "2"));

        RowClientRes.Title = LocalizationService.GetString("Set_ResTitle");
        BtnCustomRes.Content = LocalizationService.GetString("Set_CustomBtn");
        RowClientFps.Title = LocalizationService.GetString("Set_FpsTitle");
        BtnCustomFps.Content = LocalizationService.GetString("Set_CustomBtn");
        RowClientBitrate.Title = LocalizationService.GetString("Set_BitrateTitle");
        RowAutoBitrate.Title = LocalizationService.GetString("Set_AutoBitrate");
        RowUnlockBitrate.Title = LocalizationService.GetString("Set_UnlockBitrate");
        RowUnlockBitrate.Description = LocalizationService.GetString("Set_UnlockBitrateDesc");
        RowWindowMode.Title = LocalizationService.GetString("Set_WindowMode");
        RowVsync.Title = LocalizationService.GetString("Set_Vsync");
        RowFramePacing.Title = LocalizationService.GetString("Set_FramePacing");
        RowFramePacing.Description = LocalizationService.GetString("Set_FramePacingDesc");
        RowClientCodec.Title = LocalizationService.GetString("Set_Codec");
        RowClientDecoder.Title = LocalizationService.GetString("Set_Decoder");
        RowEncodeGpu.Title = LocalizationService.GetString("Set_EncodeGpu");
        RowEncodeGpu.Description = LocalizationService.GetString("Set_EncodeGpuDesc");
        RowDecodeGpu.Title = LocalizationService.GetString("Set_DecodeGpu");
        RowDecodeGpu.Description = LocalizationService.GetString("Set_DecodeGpuDesc");
        RowHdr.Title = LocalizationService.GetString("Set_Hdr");
        RowHdr.Description = LocalizationService.GetString("Set_HdrDesc");
        RowYuv444.Title = LocalizationService.GetString("Set_Yuv444");
        RowPerfOverlay.Title = LocalizationService.GetString("Set_PerfOverlay");
        RowConnWarn.Title = LocalizationService.GetString("Set_ConnWarn");
        RowConfWarn.Title = LocalizationService.GetString("Set_ConfWarn");

        LocalizationService.SetComboItems(WindowModeCombo,
            ("Set_WinFullscreen", "0"), ("Set_WinBorderless", "1"), ("Set_WinWindowed", "2"));
        LocalizationService.SetComboItems(ClientDecoderCombo,
            ("Set_DecAuto", "0"), ("Set_DecHw", "1"), ("Set_DecSw", "2"));

        ClientCodecCombo.Items.Clear();
        ClientCodecCombo.Items.Add(new ComboBoxItem
            { Content = LocalizationService.GetString("Host_CodecAuto"), Tag = "0" });
        ClientCodecCombo.Items.Add(new ComboBoxItem { Content = "H.264", Tag = "1" });
        ClientCodecCombo.Items.Add(new ComboBoxItem { Content = "HEVC", Tag = "2" });
        ClientCodecCombo.Items.Add(new ComboBoxItem { Content = "AV1", Tag = "3" });

        RowAudioChannels.Title = LocalizationService.GetString("Set_AudioChannels");
        RowMuteHost.Title = LocalizationService.GetString("Set_MuteHost");
        RowMuteFocus.Title = LocalizationService.GetString("Set_MuteFocus");
        RowSysKeys.Title = LocalizationService.GetString("Set_SysKeys");
        RowAbsMouse.Title = LocalizationService.GetString("Set_AbsMouse");
        RowAbsTouch.Title = LocalizationService.GetString("Set_AbsTouch");
        RowSwapMouse.Title = LocalizationService.GetString("Set_SwapMouse");
        RowReverseScroll.Title = LocalizationService.GetString("Set_ReverseScroll");
        RowMultiGamepad.Title = LocalizationService.GetString("Set_MultiGamepad");
        RowSwapFace.Title = LocalizationService.GetString("Set_SwapFace");
        RowGamepadMouse.Title = LocalizationService.GetString("Set_GamepadMouse");
        RowBgGamepad.Title = LocalizationService.GetString("Set_BgGamepad");

        LocalizationService.SetComboItems(AudioChannelsCombo,
            ("Set_AudioStereo", "0"), ("Set_Audio51", "1"), ("Set_Audio71", "2"));
        LocalizationService.SetComboItems(CaptureSysKeysCombo,
            ("Set_SysKeysOff", "0"), ("Set_SysKeysFull", "1"), ("Set_SysKeysAlways", "2"));

        RowTailscale.Title = LocalizationService.GetString("Set_Tailscale");
        RowTailscale.Description = LocalizationService.GetString("Set_TailscaleDesc");
        RowSignalingServer.Title = LocalizationService.GetString("Set_SignalingServer");
        RowSignalingServer.Description = LocalizationService.GetString("Set_SignalingServerDesc");
        RowStunServers.Title = LocalizationService.GetString("Set_StunServers");
        RowStunServers.Description = LocalizationService.GetString("Set_StunServersDesc");
        RowTurnServers.Title = LocalizationService.GetString("Set_TurnServers");
        RowTurnServers.Description = LocalizationService.GetString("Set_TurnServersDesc");
        RowTurnUsername.Title = LocalizationService.GetString("Set_TurnUsername");
        RowTurnPassword.Title = LocalizationService.GetString("Set_TurnPassword");
        RowTurnPassword.Description = LocalizationService.GetString("Set_TurnPasswordDesc");
        RowNetworkDiagnostics.Title = LocalizationService.GetString("Set_NetworkDiagnostics");
        RowNetworkDiagnostics.Description = LocalizationService.GetString("Set_NetworkDiagnosticsDesc");
        RowBypassProxy.Title = LocalizationService.GetString("Set_BypassProxy");
        RowRelayOnly.Title = LocalizationService.GetString("Set_RelayOnly");
        RowUdpPort.Title = LocalizationService.GetString("Set_UdpPort");
        RowUdpPort.Description = LocalizationService.GetString("Set_UdpPortDesc");
        RowPacketSize.Title = LocalizationService.GetString("Set_Mtu");
        RowEnableEncryption.Title = LocalizationService.GetString("Set_EnableEncryption");
        RowEnableEncryption.Description = LocalizationService.GetString("Set_EnableEncryptionDesc");

        RowShowSidebarDevices.Title = LocalizationService.GetString("Set_ShowSidebarDevices");
        RowShowSidebarDevices.Description = LocalizationService.GetString("Set_ShowSidebarDevicesDesc");
        if (RowPeerPreviewMode != null && PeerPreviewModeCombo != null)
        {
            RowPeerPreviewMode.Title = "设备窗口默认预览画面";
            RowPeerPreviewMode.Description = "在设备详情窗口中默认显示压缩低帧实时画面，或显示对方电脑桌面壁纸（也可在各设备卡片右上角单独切换）";
            PeerPreviewModeCombo.Items.Clear();
            PeerPreviewModeCombo.Items.Add(new ComboBoxItem { Content = "实时低帧画面（压缩）", Tag = "0" });
            PeerPreviewModeCombo.Items.Add(new ComboBoxItem { Content = "电脑背景桌布", Tag = "1" });
        }
        RowSettingsDevicesHeader.Title = LocalizationService.GetString("Set_DevicesSectionTitle");
        BtnRefreshSettingsDevices.Content = LocalizationService.GetString("Gamepad_RefreshBtn");
        RowDevicesLoginPrompt.Title = LocalizationService.GetString("Set_DevicesLoginPromptTitle");
        RowDevicesLoginPrompt.Description = LocalizationService.GetString("Set_DevicesLoginPromptDesc");
        BtnDevicesGoLogin.Content = LocalizationService.GetString("Assist_GoLoginBtn");
        RowAboutVersion.Title = LocalizationService.GetString("About_RowVersion");
        RowAboutBuild.Title = LocalizationService.GetString("About_RowBuild");
        RowAboutCheckUpdate.Title = LocalizationService.GetString("About_RowCheckUpdate");
        BtnAboutCheckUpdate.Content = LocalizationService.GetString("About_CheckUpdateBtn");
        AboutPlatformsSupportedText.Text = LocalizationService.GetString("About_PlatformsSupported");
        AboutPlatformsUpcomingText.Text = LocalizationService.GetString("About_PlatformsUpcoming");
        AboutPlatformLinuxText.Text = LocalizationService.GetString("About_PlatformLinuxLabel");
        RenderDeviceManagementPanel();

        _loading = prev;
    }

    private void HostSettingChanged(object sender, SelectionChangedEventArgs e)
    {
        if (_loading || App.Engine.Coordinator.IsHostStreaming) return;
        var s = App.Engine.SettingsService.Settings;
        var id = App.Engine.SettingsService.Identity;

        if (HostDisplayCombo.SelectedItem is ComboBoxItem dispItem &&
            int.TryParse(dispItem.Tag?.ToString(), out int dIdx))
            s.HostDisplayIndex = dIdx;

        if (HostMaxResCombo.SelectedItem is ComboBoxItem resItem && resItem.Tag?.ToString() is string resStr)
        {
            var parts = resStr.Split('x');
            if (parts.Length == 2 && int.TryParse(parts[0], out int w) && int.TryParse(parts[1], out int h))
            {
                s.HostMaxWidth = w;
                s.HostMaxHeight = h;
            }
        }

        if (HostMaxFpsCombo.SelectedItem is ComboBoxItem fpsItem && int.TryParse(fpsItem.Tag?.ToString(), out int fps))
            s.HostMaxFps = fps;

        if (HostCodecCombo.SelectedItem is ComboBoxItem codecItem &&
            int.TryParse(codecItem.Tag?.ToString(), out int codec))
            s.HostCodec = (VideoCodecPreference)codec;

        if (HostEncoderModeCombo.SelectedItem is ComboBoxItem encItem &&
            int.TryParse(encItem.Tag?.ToString(), out int enc))
            s.HostEncoderMode = (HardwarePreference)enc;

        if (CodePolicyCombo.SelectedItem is ComboBoxItem polItem && int.TryParse(polItem.Tag?.ToString(), out int pol))
            id.RefreshPolicy = (AccessCodeRefreshPolicy)pol;

        if (HostPrivacyModeCombo?.SelectedItem is ComboBoxItem privItem &&
            int.TryParse(privItem.Tag?.ToString(), out int privMode))
        {
            s.HostPrivacyMode = Math.Clamp(privMode, 0, 2);
            s.HostUsePrivacyWallpaper = (s.HostPrivacyMode == 2);
        }

        App.Engine.SettingsService.SaveSettings();
        App.Engine.SettingsService.SaveIdentity();
    }

    private void HostLimitVideoRatesSwitch_Toggled(object sender, RoutedEventArgs e)
    {
        if (_loading || App.Engine.Coordinator.IsHostStreaming) return;
        var settings = App.Engine.SettingsService;
        bool enabled = HostLimitVideoRatesSwitch.IsOn;
        settings.Settings.HostLimitVideoRates = enabled;
        HostVideoRateLimits.Visibility = enabled ? Visibility.Visible : Visibility.Collapsed;
        settings.SaveSettings();
    }

    private void HostBitrateSlider_ValueChanged(object sender, RangeBaseValueChangedEventArgs e)
    {
        if (HostBitrateLabel == null) return;
        HostBitrateLabel.Text = $"{e.NewValue / 1000.0:F0} Mbps";
        if (_loading || App.Engine.Coordinator.IsHostStreaming) return;
        App.Engine.SettingsService.Settings.HostMaxBitrateKbps = (int)e.NewValue;
        App.Engine.SettingsService.SaveSettings();
    }

    private async void DeviceAliasBox_LostFocus(object sender, RoutedEventArgs e)
    {
        if (_loading || App.Engine.Coordinator.IsHostStreaming) return;
        string name = DeviceAliasBox.Text.Trim();
        if (!string.IsNullOrEmpty(name))
        {
            App.Engine.SettingsService.Identity.DeviceName = name;
            App.Engine.SettingsService.SaveIdentity();
            App.MainWindowInstance?.ApplyLocalization();
            await App.Engine.SyncSignalingStatusAsync();
        }
    }

    private void FixedCodeSetting_Toggled(object sender, RoutedEventArgs e)
    {
        if (_loading || App.Engine.Coordinator.IsHostStreaming) return;
        FixedCodeBox.IsEnabled = UseFixedCodeSwitch.IsOn;
        App.Engine.SettingsService.Identity.UseFixedAccessCode = UseFixedCodeSwitch.IsOn;
        App.Engine.SettingsService.SaveIdentity();
    }

    private void FixedCodeBox_LostFocus(object sender, RoutedEventArgs e)
    {
        if (_loading || App.Engine.Coordinator.IsHostStreaming) return;
        App.Engine.SettingsService.Identity.FixedAccessCode = FixedCodeBox.Password.Trim();
        App.Engine.SettingsService.SaveIdentity();
    }

    private void HostPermissionSwitch_Toggled(object sender, RoutedEventArgs e)
    {
        if (_loading || App.Engine.Coordinator.IsHostStreaming) return;
        var s = App.Engine.SettingsService.Settings;
        s.HostCaptureAudio = HostCaptureAudioSwitch.IsOn;
        s.HostAllowInputControl = HostAllowInputSwitch.IsOn;
        s.HostCaptureCursor = HostCaptureCursorSwitch.IsOn;
        s.HostEnableVirtualDisplay = HostVirtualDisplaySwitch.IsOn;
        HostVirtualDisplaySwitch.IsEnabled = s.HostAllowInputControl;
        s.HostAllowPrivacyScreen = HostAllowPrivacyScreenSwitch.IsOn;
        HostAllowPrivacyScreenSwitch.IsEnabled = s.HostAllowInputControl;
        if (HostPrivacyModeCombo != null)
            HostPrivacyModeCombo.IsEnabled = s.HostAllowInputControl && s.HostAllowPrivacyScreen;
        if (HostAutoPrivacyOnConnectSwitch != null)
        {
            s.HostAutoEnablePrivacyOnConnect = HostAutoPrivacyOnConnectSwitch.IsOn;
            HostAutoPrivacyOnConnectSwitch.IsEnabled = s.HostAllowInputControl && s.HostAllowPrivacyScreen;
        }
        if (HostLockOnDisconnectSwitch != null)
        {
            s.HostLockWorkstationOnDisconnect = HostLockOnDisconnectSwitch.IsOn;
        }
        s.HostAllowRemoteDriverMgmt = HostAllowDriverMgmtSwitch.IsOn;
        s.HostRequireDriverConfirm = HostRequireDriverConfirmSwitch.IsOn;
        s.HostAllowFileTransfer = HostAllowFileTransferSwitch.IsOn;
        bool quickLaunchChanged = s.HostAllowQuickLaunch != HostAllowQuickLaunchSwitch.IsOn;
        s.HostAllowQuickLaunch = HostAllowQuickLaunchSwitch.IsOn;
        s.HostNotifyOnConnect = HostNotifyOnConnectSwitch.IsOn;
        s.HostFlashTaskbarOnConnect = HostFlashTaskbarOnConnectSwitch.IsOn;
        s.HostMinimizeOnConnect = HostMinimizeOnConnectSwitch.IsOn;
        s.HostLockWindowDuringRemote = HostLockWindowDuringRemoteSwitch.IsOn;
        HostRequireDriverConfirmSwitch.IsEnabled = s.HostAllowRemoteDriverMgmt;
        App.Engine.SettingsService.SaveSettings();
        if (quickLaunchChanged)
        {
            _ = App.Engine.SyncSignalingStatusAsync();
        }
    }

    private void PopulateResolutionCombo(int currentW, int currentH)
    {
        ClientResCombo.Items.Clear();
        var entries = new List<(int w, int h, string label)>
        {
            (1280, 720, "720p - 1280×720"),
            (1920, 1080, "1080p - 1920×1080"),
            (2560, 1440, "1440p - 2560×1440"),
            (3440, 1440, "UWQHD - 3440×1440"),
            (3840, 2160, "4K - 3840×2160"),
            (5120, 2880, "5K - 5120×2880"),
            (7680, 4320, "8K - 7680×4320")
        };

        foreach (var d in App.Engine.Displays)
        {
            if (d.Width > 0 && d.Height > 0 && !entries.Any(x => x.w == d.Width && x.h == d.Height))
            {
                entries.Add((d.Width, d.Height,
                    LocalizationService.Format("Set_ResNativeLabel", d.Index + 1, d.Width, d.Height)));
            }
        }

        entries = entries.OrderBy(e => (long)e.w * e.h).ToList();
        entries.Insert(0, (0, 0, LocalizationService.GetString("Set_ResAutoHost")));

        int matchedIdx = -1;
        for (int i = 0; i < entries.Count; i++)
        {
            var e = entries[i];
            ClientResCombo.Items.Add(new ComboBoxItem { Content = e.label, Tag = $"{e.w}x{e.h}" });
            if ((currentW <= 0 || currentH <= 0) && e.w == 0 && e.h == 0)
                matchedIdx = i;
            else if (e.w == currentW && e.h == currentH)
                matchedIdx = i;
        }

        if (matchedIdx < 0)
        {
            ClientResCombo.Items.Add(new ComboBoxItem
            {
                Content = LocalizationService.Format("Set_ResCustomLabel", currentW, currentH),
                Tag = $"{currentW}x{currentH}"
            });
            matchedIdx = ClientResCombo.Items.Count - 1;
        }

        ClientResCombo.SelectedIndex = matchedIdx;
    }

    private void PopulateFpsCombo(int currentFps)
    {
        ClientFpsCombo.Items.Clear();
        var rates = new SortedSet<int> { 30, 60, 90, 120, 144, 165, OsmiumSettings.MaxStreamFps, currentFps };
        foreach (var d in App.Engine.Displays)
        {
            if (d.RefreshRate is >= 24 and <= OsmiumSettings.MaxStreamFps) rates.Add(d.RefreshRate);
        }

        int matchedIdx = 0;
        int idx = 0;
        foreach (int r in rates)
        {
            bool isNative = App.Engine.Displays.Any(d => d.RefreshRate == r);
            ClientFpsCombo.Items.Add(new ComboBoxItem
            {
                Content = isNative ? LocalizationService.Format("Set_FpsNativeLabel", r) : $"{r} FPS",
                Tag = r.ToString()
            });
            if (r == currentFps) matchedIdx = idx;
            idx++;
        }

        ClientFpsCombo.SelectedIndex = matchedIdx;
    }

    private void PopulateGpuCombos()
    {
        if (EncodeGpuCombo == null || DecodeGpuCombo == null) return;
        var s = App.Engine.SettingsService.Settings;
        PopulateSingleGpuCombo(EncodeGpuCombo, forEncode: true, s.PreferredEncoderGpuId, s.PreferredEncoderGpuName);
        PopulateSingleGpuCombo(DecodeGpuCombo, forEncode: false, s.PreferredDecoderGpuId, s.PreferredDecoderGpuName);
    }

    private void PopulateSingleGpuCombo(ComboBox combo, bool forEncode, string savedId, string savedName)
    {
        combo.Items.Clear();
        combo.Items.Add(new ComboBoxItem
        {
            Content = LocalizationService.GetString("Set_GpuAuto"),
            Tag = string.Empty
        });

        var gpus = App.Engine.Gpus;
        var nameTotals = new Dictionary<string, int>(StringComparer.OrdinalIgnoreCase);
        foreach (var gpu in gpus)
        {
            string n = gpu.Name;
            nameTotals[n] = nameTotals.TryGetValue(n, out int c) ? c + 1 : 1;
        }

        var nameSeen = new Dictionary<string, int>(StringComparer.OrdinalIgnoreCase);
        string normalizedSaved = (savedId ?? string.Empty).Trim();
        int matchedIndex = 0;
        bool matchedSaved = string.IsNullOrEmpty(normalizedSaved) ||
                            string.Equals(normalizedSaved, "auto", StringComparison.OrdinalIgnoreCase);

        foreach (var gpu in gpus)
        {
            string displayName = string.IsNullOrWhiteSpace(gpu.Name) ? gpu.Id : gpu.Name;
            int seen = nameSeen.TryGetValue(gpu.Name, out int prevSeen) ? prevSeen + 1 : 1;
            nameSeen[gpu.Name] = seen;
            if (nameTotals.TryGetValue(gpu.Name, out int total) && total > 1)
            {
                displayName = $"{displayName} #{seen}";
            }

            if (forEncode && gpu.SupportsHardwareEncode == 0)
            {
                displayName += LocalizationService.GetString("Set_GpuNoHwEncodeSuffix");
            }
            else if (!forEncode && gpu.SupportsHardwareDecode == 0)
            {
                displayName += LocalizationService.GetString("Set_GpuNoHwDecodeSuffix");
            }

            combo.Items.Add(new ComboBoxItem
            {
                Content = displayName,
                Tag = gpu.Id
            });

            if (!matchedSaved && string.Equals(gpu.Id, normalizedSaved, StringComparison.OrdinalIgnoreCase))
            {
                matchedIndex = combo.Items.Count - 1;
                matchedSaved = true;
            }
        }

        if (!matchedSaved)
        {
            string missingLabel = !string.IsNullOrWhiteSpace(savedName)
                ? LocalizationService.Format("Set_GpuUnavailableNamedFmt", savedName.Trim())
                : LocalizationService.GetString("Set_GpuUnavailableGeneric");
            combo.Items.Add(new ComboBoxItem
            {
                Content = missingLabel,
                Tag = normalizedSaved
            });
            matchedIndex = combo.Items.Count - 1;
        }

        combo.SelectedIndex = matchedIndex;
    }

    private void UpdateBitrateSliderBoundsAndValue()
    {
        var s = App.Engine.SettingsService.Settings;
        ClientBitrateSlider.Maximum = s.UnlockBitrate ? 500000 : 150000;
        s.BitrateKbps = Math.Clamp(s.BitrateKbps, 500, (int)ClientBitrateSlider.Maximum);
        ClientBitrateSlider.Value = s.BitrateKbps;

        int rec = OsmiumSettings.GetDefaultBitrateKbps(s.TargetWidth, s.TargetHeight, s.Fps, s.EnableYuv444);
        ClientBitrateLabel.Text = $"{s.BitrateKbps / 1000.0:F1} Mbps";
        ResetBitrateButton.Content = LocalizationService.Format("Set_ResetRec", $"{rec / 1000.0:F0}");
        ResetBitrateButton.Visibility = s.BitrateKbps != rec ? Visibility.Visible : Visibility.Collapsed;
    }

    private void MaybeAutoAdjustBitrate()
    {
        var s = App.Engine.SettingsService.Settings;
        if (s.AutoAdjustBitrate)
        {
            s.BitrateKbps = OsmiumSettings.GetDefaultBitrateKbps(s.TargetWidth, s.TargetHeight, s.Fps, s.EnableYuv444);
        }

        bool prev = _loading;
        _loading = true;
        UpdateBitrateSliderBoundsAndValue();
        _loading = prev;
    }

    private static void SelectByTag(ComboBox combo, string tagValue)
    {
        for (int i = 0; i < combo.Items.Count; i++)
        {
            if (combo.Items[i] is ComboBoxItem item && item.Tag?.ToString() == tagValue)
            {
                combo.SelectedIndex = i;
                return;
            }
        }

        if (combo.Items.Count > 0) combo.SelectedIndex = 0;
    }

    private void AboutRepoOsmiumLink_Click(object sender, RoutedEventArgs e)
        => OpenExternalUrl("https://github.com/OsmiumRemote/Osmium");

    private async void BtnAboutCheckUpdate_Click(object sender, RoutedEventArgs e)
    {
        var app = App.CurrentApp;
        if (app == null) return;

        BtnAboutCheckUpdate.IsEnabled = false;
        AboutUpdateStatusText.Text = LocalizationService.GetString("About_CheckingUpdate");
        ManualUpdateResult result;
        try
        {
            result = await app.CheckForUpdateManuallyAsync();
        }
        catch
        {
            result = ManualUpdateResult.Failed;
        }

        AboutUpdateStatusText.Text = result switch
        {
            ManualUpdateResult.Available => LocalizationService.GetString("About_UpdateFound"),
            ManualUpdateResult.UpToDate => LocalizationService.GetString("About_UpToDate"),
            _ => LocalizationService.GetString("About_CheckUpdateFailed")
        };
        BtnAboutCheckUpdate.IsEnabled = true;
    }

    private void PeerPreviewModeCombo_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (_loading) return;
        if (PeerPreviewModeCombo.SelectedItem is ComboBoxItem item &&
            int.TryParse(item.Tag?.ToString(), out int modeVal))
        {
            var mode = modeVal == 1 ? PeerPreviewMode.Wallpaper : PeerPreviewMode.LiveScreen;
            var s = App.Engine.SettingsService.Settings;
            s.DefaultPeerPreviewMode = mode;
            s.PeerPreviewModes?.Clear();
            App.Engine.SettingsService.SaveSettings();
        }
    }

    private void AboutRepoWebLink_Click(object sender, RoutedEventArgs e)
        => OpenExternalUrl("https://github.com/OsmiumRemote/OsmiumWeb");

    private async void HostRestorePhysicalDisplaysBtn_Click(object sender, RoutedEventArgs e)
    {
        if (HostRestorePhysicalDisplaysBtn == null) return;
        bool isZhUi = LocalizationService.ActiveLanguage.StartsWith("zh", StringComparison.OrdinalIgnoreCase);
        HostRestorePhysicalDisplaysBtn.IsEnabled = false;
        HostRestorePhysicalDisplaysBtn.Content = isZhUi ? "正在恢复..." : "Restoring...";
        bool ok = false;
        try
        {
            ok = await System.Threading.Tasks.Task.Run(
                () => Osmium.Core.Interop.NativeMethods.Osmium_RestoreAllPhysicalDisplays() != 0);
        }
        catch
        {
            ok = false;
        }
        if (RowHostRestorePhysicalDisplays != null)
        {
            RowHostRestorePhysicalDisplays.Description = ok
                ? (isZhUi ? "已清理虚拟屏并重新激活全部已连接的物理显示器" : "All connected physical displays restored")
                : (isZhUi ? "未能更改显示配置（请确认未处于锁屏状态后重试）" : "Display restore failed (unlock desktop and retry)");
        }
        HostRestorePhysicalDisplaysBtn.Content = isZhUi ? "一键恢复物理屏" : "Restore Monitors";
        HostRestorePhysicalDisplaysBtn.IsEnabled = true;
    }

    private static void OpenExternalUrl(string url)
    {
        if (string.IsNullOrWhiteSpace(url)) return;
        try
        {
            System.Diagnostics.Process.Start(new System.Diagnostics.ProcessStartInfo
            {
                FileName = url,
                UseShellExecute = true
            });
        }
        catch
        {
        }
    }
}