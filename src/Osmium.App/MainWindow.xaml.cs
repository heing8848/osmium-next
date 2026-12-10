using System.Runtime.InteropServices;
using Microsoft.UI;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Animation;
using Osmium.App.Helpers;
using Osmium.App.Services;
using Osmium.App.Views;
using Osmium.Core.Models;
using Osmium.Core.Network;

namespace Osmium.App;

public sealed partial class MainWindow : Window
{
    private string? _pendingSettingsTab;
    private string? _pendingAccountTab;
    private int _currentNavIndex = -1;
    private Storyboard? _navTransitionStoryboard;
    private IntPtr _hwnd;
    private AppWindow? _appWindow;
    private TrayIconHelper? _trayIcon;
    private WindowsToastHelper? _windowsToast;
    private TaskbarFlashHelper? _taskbarFlasher;
    private bool _forceExit;
    private bool _isHiddenInTray;
    private bool _isRemoteWindowLocked;
    private bool _remoteLockDisconnecting;
    private HostSessionActiveInfo? _remoteLockSessionInfo;
    private DateTimeOffset _remoteLockStartedAtUtc;
    private DispatcherTimer? _remoteLockTimer;
    private readonly Dictionary<string, NavigationViewItem> _peerDeviceNavItems = new(StringComparer.Ordinal);
    private bool _hasAutoSelectedInitialPeer;
    private DispatcherTimer? _mirroredNotifyHideTimer;
    private Osmium.Core.Services.MirroredNotificationDto? _activeMirroredNotify;

    public event Action? AutoStartChangedFromTray;

    public MainWindow()
    {
        InitializeComponent();

        try
        {
            SystemBackdrop = new MicaBackdrop();
        }
        catch
        {
            RootShellGrid.Background = (Brush)Application.Current.Resources["ApplicationPageBackgroundThemeBrush"];
        }

        ExtendsContentIntoTitleBar = true;
        SetTitleBar(AppTitleBar);
        ImmersiveWindowHelper.EnsureTopInsetFixAttached(this);

        Activated += (_, args) =>
        {
            ImmersiveWindowHelper.SyncContentBridges(this);
            if (args.WindowActivationState != WindowActivationState.Deactivated)
            {
                _taskbarFlasher?.NotifyWindowActivated(
                    _hwnd,
                    isPointerActivated: args.WindowActivationState == WindowActivationState.PointerActivated);
            }
        };
        SizeChanged += (_, _) => ImmersiveWindowHelper.SyncContentBridges(this);
        RootShellGrid.ActualThemeChanged += (_, _) =>
            ImmersiveWindowHelper.ApplyImmersiveFrame(this, RootShellGrid.ActualTheme == ElementTheme.Dark);
        RootShellGrid.AddHandler(
            UIElement.PointerPressedEvent,
            new Microsoft.UI.Xaml.Input.PointerEventHandler((_, _) => _taskbarFlasher?.Clear(_hwnd)),
            handledEventsToo: true);

        _taskbarFlasher = new TaskbarFlashHelper();
        ConfigureWindowIconAndSize();
        ApplyTheme(App.Engine.SettingsService.Settings.UiTheme);
        ApplyLocalization();
        PopupCornerHelper.Install(this, RootShellGrid);
        ContentFrame.Navigated += (_, _) =>
            DispatcherQueue.TryEnqueue(() => PopupCornerHelper.AttachToTree(ContentFrame));

        App.Engine.Coordinator.ConfirmIncomingConnectionAsync = ConfirmIncomingConnectionOnUiAsync;
        App.Engine.Coordinator.ConfirmDriverActionAsync = ConfirmDriverActionOnUiAsync;
        App.Engine.Coordinator.HostSessionStarted += info =>
            DispatcherQueue.TryEnqueue(() => OnHostSessionStarted(info));
        App.Engine.Coordinator.HostSessionEnded += _ => DispatcherQueue.TryEnqueue(OnHostSessionEnded);
        App.Engine.Coordinator.FileTransferHostChanged += () => DispatcherQueue.TryEnqueue(() =>
        {
            SyncTrayIconVisibility();
            UpdateTrayTooltip();
        });
        App.Engine.QuickLaunch.AppLaunchedOnHost += args =>
            DispatcherQueue.TryEnqueue(() => OnQuickLaunchAppStartedOnHost(args));
        App.Engine.NotificationMirror.RemoteNotificationReceived += dto =>
            DispatcherQueue.TryEnqueue(() => ShowMirroredNotificationBannerAndToast(dto));
        App.Engine.NotificationMirror.HistoryChanged += () =>
            DispatcherQueue.TryEnqueue(UpdateNotificationNavBadge);
        UpdateNotificationNavBadge();
        _windowsToast = new WindowsToastHelper(
            onOpenNotifications: () => DispatcherQueue.TryEnqueue(OpenNotificationsFromAlert),
            onCopyOtp: otp => DispatcherQueue.TryEnqueue(() =>
            {
                try
                {
                    var dp = new Windows.ApplicationModel.DataTransfer.DataPackage();
                    dp.SetText(otp);
                    Windows.ApplicationModel.DataTransfer.Clipboard.SetContent(dp);
                }
                catch
                {
                }
            }),
            log: App.Engine.Logging);
        App.Engine.AccountService.SessionChanged += () => DispatcherQueue.TryEnqueue(() =>
        {
            ApplyLocalization();
            SyncSameAccountPeerNavItems();
        });
        App.Engine.AccountService.SameAccountDevicesChanged += _ =>
            DispatcherQueue.TryEnqueue(SyncSameAccountPeerNavItems);
        LocalizationService.LanguageChanged += () => DispatcherQueue.TryEnqueue(() =>
        {
            ApplyLocalization();
            UpdateTrayTooltip();
        });
        Closed += (_, _) =>
        {
            _remoteLockTimer?.Stop();
            _remoteLockTimer = null;
            ImmersiveWindowHelper.SetCloseAndMinimizeBlocked(this, false);
            _taskbarFlasher?.Dispose();
            _taskbarFlasher = null;
            _windowsToast?.Dispose();
            _windowsToast = null;
            _trayIcon?.Dispose();
            _trayIcon = null;
        };

        NavView.SelectedItem = NavOverviewItem;
    }

    public bool IsDarkThemeActive => RootShellGrid.ActualTheme == ElementTheme.Dark;

    public void ApplyTheme(AppThemePreference preference)
    {
        RootShellGrid.RequestedTheme = preference switch
        {
            AppThemePreference.Light => ElementTheme.Light,
            AppThemePreference.Dark => ElementTheme.Dark,
            _ => ElementTheme.Default
        };

        bool isDark = preference == AppThemePreference.Dark ||
                      (preference == AppThemePreference.System &&
                       Application.Current.RequestedTheme == ApplicationTheme.Dark);

        ImmersiveWindowHelper.ApplyImmersiveFrame(this, isDark);
    }

    public void ApplyLocalization()
    {
        NavHeaderThisDevice.Content = "设备连接";
        NavHeaderRemote.Content = "功能中心";

        string machine = App.Engine.AccountService.GetEffectiveLocalDeviceName();
        NavOverviewText.Text = $"{machine} (本机)";
        ToolTipService.SetToolTip(NavOverviewItem, $"{machine} (本机)");

        NavRemoteConnectText.Text = "ID / 直连连接";
        if (NavNotificationsText != null) NavNotificationsText.Text = "跨设备通知";
        NavQuickLaunchText.Text = "快速启动";
        NavGamepadText.Text = LocalizationService.GetString("Nav_GamepadMapper");

        string accountLabel = App.Engine.AccountService.IsLoggedIn &&
                              !string.IsNullOrWhiteSpace(App.Engine.AccountService.CurrentUsername)
            ? App.Engine.AccountService.CurrentUsername
            : LocalizationService.GetString("Nav_Account");
        NavAccountText.Text = accountLabel;
        ToolTipService.SetToolTip(NavAccountItem, accountLabel);

        NavSettingsText.Text = LocalizationService.GetString("Nav_Settings");
        RemoteLockTitleText.Text = LocalizationService.GetString("RemoteLock_Title");
        RemoteLockControllerLabelText.Text = LocalizationService.GetString("RemoteLock_ControllerLabel");
        RemoteLockModeLabelText.Text = LocalizationService.GetString("RemoteLock_ModeLabel");
        RemoteLockDurationLabelText.Text = LocalizationService.GetString("RemoteLock_DurationLabel");
        BtnRemoteLockDisconnect.Content = LocalizationService.GetString("RemoteLock_DisconnectBtn");
        if (_isRemoteWindowLocked)
        {
            UpdateRemoteLockSessionDisplay();
        }

        SyncSameAccountPeerNavItems();
    }

    public void SyncSameAccountPeerNavItems()
    {
        if (NavView?.MenuItems == null) return;

        string localDisplay = App.Engine.AccountService.GetEffectiveLocalDeviceName();
        NavOverviewText.Text = $"{localDisplay} (本机)";
        ToolTipService.SetToolTip(NavOverviewItem, $"{localDisplay} (本机)");

        var settings = App.Engine.SettingsService.Settings;
        var hiddenIds = settings.HiddenSidebarDeviceIds;
        string localId = DeviceIdentity.NormalizeDeviceId(App.Engine.SettingsService.Identity.DeviceId);
        // Sort connectable online remote devices FIRST, offline remote devices second,
        // and place the local device (本机) at the bottom of the device list.
        var peers = App.Engine.AccountService.IsLoggedIn && settings.ShowSameAccountDevicesInSidebar
            ? App.Engine.AccountService.SameAccountDevices
                .Where(d =>
                {
                    if (string.IsNullOrWhiteSpace(d.DeviceId)) return false;
                    string norm = DeviceIdentity.NormalizeDeviceId(d.DeviceId);
                    if (string.Equals(norm, localId, StringComparison.Ordinal)) return false;
                    return hiddenIds == null || !hiddenIds.Contains(norm);
                })
                .OrderByDescending(d => d.IsOnline)
                .ThenByDescending(d => d.IsBeingControlled)
                .ThenBy(d => string.IsNullOrWhiteSpace(d.DeviceName) ? d.DeviceId : d.DeviceName,
                    StringComparer.OrdinalIgnoreCase)
                .ToList()
            : [];

        var activeIds = new HashSet<string>(
            peers.Select(p => DeviceIdentity.NormalizeDeviceId(p.DeviceId)),
            StringComparer.Ordinal);

        foreach (string existingId in _peerDeviceNavItems.Keys.ToList())
        {
            if (!activeIds.Contains(existingId))
            {
                var itemToRemove = _peerDeviceNavItems[existingId];
                bool wasSelected = ReferenceEquals(NavView.SelectedItem, itemToRemove);
                NavView.MenuItems.Remove(itemToRemove);
                _peerDeviceNavItems.Remove(existingId);
                if (wasSelected)
                {
                    NavView.SelectedItem = NavOverviewItem;
                }
            }
        }

        string currentUserId = App.Engine.AccountService.CurrentUserId;
        var orderedNavItems = new List<NavigationViewItem>(peers.Count);
        NavigationViewItem? firstOnlinePeerItem = null;

        foreach (var peer in peers)
        {
            string devId = DeviceIdentity.NormalizeDeviceId(peer.DeviceId);
            string baseName = string.IsNullOrWhiteSpace(peer.DeviceName)
                ? DeviceIdentity.FormatDeviceId(devId)
                : peer.DeviceName;
            string displayText = peer.IsBeingControlled ? $"● {baseName}" : baseName;

            string tooltipText =
                $"{baseName} - {LocalizationService.GetString(peer.IsOnline ? "Status_Online" : "Status_Offline")}";
            if (peer.IsBeingControlled)
            {
                bool isSameAccountCtrl = !string.IsNullOrWhiteSpace(peer.ControllerUserId) &&
                                         string.Equals(peer.ControllerUserId, currentUserId,
                                             StringComparison.OrdinalIgnoreCase);
                string who = isSameAccountCtrl
                    ? App.Engine.AccountService.ResolveAccountDeviceName(peer.ControllerDeviceId,
                        peer.ControllerDeviceName)
                    : (!string.IsNullOrWhiteSpace(peer.ControllerUserName)
                        ? peer.ControllerUserName
                        : (peer.ControllerDeviceName ?? string.Empty));
                if (!string.IsNullOrWhiteSpace(who))
                {
                    tooltipText =
                        $"{baseName} - {LocalizationService.Format("Session_WhoControllingWhomFmt", who, baseName)}";
                }
            }

            double itemOpacity = peer.IsOnline ? 1.0 : 0.55;
            NavigationViewItem navItem;
            if (_peerDeviceNavItems.TryGetValue(devId, out var existingItem))
            {
                navItem = existingItem;
                if (existingItem.Content is TextBlock tb)
                {
                    tb.Text = displayText;
                    tb.Opacity = itemOpacity;
                }

                if (existingItem.Icon is UIElement existingIcon)
                {
                    existingIcon.Opacity = itemOpacity;
                }

                ToolTipService.SetToolTip(existingItem, tooltipText);
            }
            else
            {
                var icon = new FontIcon
                {
                    Glyph = "\uF35A",
                    Opacity = itemOpacity,
                    RenderTransformOrigin = new Windows.Foundation.Point(0.5, 0.5),
                    RenderTransform = new ScaleTransform { ScaleX = 1.28, ScaleY = 1.28 }
                };
                if (Application.Current.Resources.TryGetValue("FluentIconsFont", out object? fontObj) &&
                    fontObj is FontFamily ff)
                {
                    icon.FontFamily = ff;
                }

                var labelBlock = new TextBlock
                {
                    Text = displayText,
                    Opacity = itemOpacity,
                    TextTrimming = TextTrimming.CharacterEllipsis,
                    TextWrapping = TextWrapping.NoWrap
                };
                if (Application.Current.Resources.TryGetValue("AppGlobalFont", out object? appFontObj) &&
                    appFontObj is FontFamily appFf)
                {
                    labelBlock.FontFamily = appFf;
                }

                navItem = new NavigationViewItem
                {
                    Tag = "PeerDevice:" + devId,
                    Icon = icon,
                    Content = labelBlock
                };
                ToolTipService.SetToolTip(navItem, tooltipText);
                _peerDeviceNavItems[devId] = navItem;
            }

            orderedNavItems.Add(navItem);
            if (peer.IsOnline && firstOnlinePeerItem == null)
            {
                firstOnlinePeerItem = navItem;
            }
        }

        // Enforce exact order: NavHeaderThisDevice -> [online remote peers] -> [offline remote peers] -> NavOverviewItem (本机)
        int headerIdx = NavView.MenuItems.IndexOf(NavHeaderThisDevice);
        int baseInsertIdx = headerIdx >= 0 ? headerIdx + 1 : 0;
        var selectedBefore = NavView.SelectedItem;
        for (int i = 0; i < orderedNavItems.Count; i++)
        {
            var item = orderedNavItems[i];
            int targetIdx = baseInsertIdx + i;
            int curIdx = NavView.MenuItems.IndexOf(item);
            if (curIdx == targetIdx) continue;
            if (curIdx >= 0)
            {
                NavView.MenuItems.RemoveAt(curIdx);
                if (curIdx < targetIdx) targetIdx--;
            }
            NavView.MenuItems.Insert(Math.Clamp(targetIdx, 0, NavView.MenuItems.Count), item);
        }

        // Ensure NavOverviewItem (本机) always sits after all remote peers (just before NavHeaderRemote)
        int remoteHeaderIdx = NavView.MenuItems.IndexOf(NavHeaderRemote);
        int localCurIdx = NavView.MenuItems.IndexOf(NavOverviewItem);
        int desiredLocalIdx = remoteHeaderIdx >= 0 ? remoteHeaderIdx - 1 : NavView.MenuItems.Count - 1;
        if (localCurIdx >= 0 && localCurIdx != desiredLocalIdx)
        {
            NavView.MenuItems.RemoveAt(localCurIdx);
            int updatedRemoteIdx = NavView.MenuItems.IndexOf(NavHeaderRemote);
            int insertLocalAt = updatedRemoteIdx >= 0 ? updatedRemoteIdx : NavView.MenuItems.Count;
            NavView.MenuItems.Insert(insertLocalAt, NavOverviewItem);
        }

        if (selectedBefore != null && !ReferenceEquals(NavView.SelectedItem, selectedBefore) &&
            NavView.MenuItems.Contains(selectedBefore))
        {
            NavView.SelectedItem = selectedBefore;
        }

        // On initial login sync, jump straight to the first online connectable remote peer
        // so opening Osmium immediately focuses a connectable remote machine instead of self.
        if (!_hasAutoSelectedInitialPeer && firstOnlinePeerItem != null)
        {
            _hasAutoSelectedInitialPeer = true;
            if (NavView.SelectedItem == null || ReferenceEquals(NavView.SelectedItem, NavOverviewItem))
            {
                NavView.SelectedItem = firstOnlinePeerItem;
            }
        }
    }

    private void ConfigureWindowIconAndSize()
    {
        try
        {
            _hwnd = WinRT.Interop.WindowNative.GetWindowHandle(this);
            var windowId = Win32Interop.GetWindowIdFromWindow(_hwnd);
            var appWindow = AppWindow.GetFromWindowId(windowId);
            _appWindow = appWindow;

            WindowManagerHelper.ResizeWithDpi(appWindow, this, 1024, 726);
            WindowManagerHelper.CenterWindowOnScreen(appWindow, 1024, 726);

            if (appWindow.Presenter is OverlappedPresenter op)
            {
                op.PreferredMinimumWidth = 860;
                op.PreferredMinimumHeight = 600;
            }

            string iconPath = Path.Combine(AppContext.BaseDirectory, "Assets", "osmium.ico");
            if (File.Exists(iconPath))
            {
                appWindow.SetIcon(iconPath);
            }

            switch (App.Engine.SettingsService.Settings.UiDisplayMode)
            {
                case UiWindowDisplayMode.Maximized:
                    if (appWindow.Presenter is OverlappedPresenter opMax) opMax.Maximize();
                    break;
                case UiWindowDisplayMode.Fullscreen:
                    appWindow.SetPresenter(AppWindowPresenterKind.FullScreen);
                    break;
            }

            appWindow.Closing += MainWindow_AppWindowClosing;
            appWindow.Changed += MainWindow_AppWindowChanged;
            EnsureTrayIcon();
            SyncTrayIconVisibility();
        }
        catch
        {
        }
    }

    private void EnsureTrayIcon()
    {
        if (_trayIcon != null) return;
        string iconPath = Path.Combine(AppContext.BaseDirectory, "Assets", "osmium.ico");
        _trayIcon = new TrayIconHelper(
            iconPath,
            onRestore: () => DispatcherQueue.TryEnqueue(RestoreFromTray),
            onToggleAutoStart: () => DispatcherQueue.TryEnqueue(async () =>
            {
                bool next = !StartupHelper.IsAutoStartEnabled();
                StartupHelper.SetAutoStartEnabled(next);
                if (!next && StartupHelper.IsServiceAutoStartEnabled())
                {
                    await StartupHelper.DisableServiceAutoStartAsync();
                }

                AutoStartChangedFromTray?.Invoke();
            }),
            onDisconnectHost: () => DispatcherQueue.TryEnqueue(() => _ = Task.Run(() => App.Engine.Coordinator.StopHostSession())),
            onExit: () => DispatcherQueue.TryEnqueue(ExitFromTray),
            onSystemShutdown: ForceExit,
            getSnapshot: BuildTrayMenuSnapshot);
    }

    private TrayMenuSnapshot BuildTrayMenuSnapshot()
    {
        bool streaming = App.Engine.Coordinator.IsHostStreaming;
        return new TrayMenuSnapshot(
            OpenLabel: LocalizationService.GetString("Tray_OpenMain"),
            AutoStartLabel: LocalizationService.GetString("Tray_AutoStart"),
            AutoStartChecked: StartupHelper.IsAutoStartEnabled(),
            ShowDisconnect: streaming,
            DisconnectLabel: LocalizationService.GetString("Tray_DisconnectHost"),
            ExitLabel: LocalizationService.GetString("Tray_Exit"),
            Tooltip: BuildTrayTooltip(),
            ShowExit: !_isRemoteWindowLocked);
    }

    private static string BuildTrayTooltip()
    {
        if (!App.Engine.Coordinator.IsHostStreaming)
        {
            if (App.Engine.Coordinator.ActiveFileTransferHostCount > 0)
            {
                string peer = App.Engine.Coordinator.ActiveFileTransferPeerName ?? "远端设备";
                return $"Osmium - 独立文件通道活跃（{peer}）";
            }
            return "Osmium";
        }

        var info = App.Engine.Coordinator.ActiveHostSessionInfo;
        if (info != null && (!string.IsNullOrWhiteSpace(info.ControllerDisplayName) ||
                             !string.IsNullOrWhiteSpace(info.HostDisplayName)))
        {
            bool isSameAccount = info.IsSameAccount ||
                                 (App.Engine.AccountService.IsLoggedIn &&
                                  !string.IsNullOrWhiteSpace(info.ControllerUserId) &&
                                  string.Equals(info.ControllerUserId, App.Engine.AccountService.CurrentUserId,
                                      StringComparison.OrdinalIgnoreCase));
            string who = isSameAccount
                ? App.Engine.AccountService.ResolveAccountDeviceName(info.PeerDeviceId, info.ControllerDeviceName)
                : (string.IsNullOrWhiteSpace(info.ControllerDisplayName) ? info.PeerName : info.ControllerDisplayName);
            string whom = isSameAccount
                ? App.Engine.AccountService.GetEffectiveLocalDeviceName()
                : (string.IsNullOrWhiteSpace(info.HostDisplayName)
                    ? App.Engine.AccountService.GetEffectiveLocalDeviceName()
                    : info.HostDisplayName);
            return $"Osmium - {LocalizationService.Format("Session_WhoControllingWhomFmt", who, whom)}";
        }

        return LocalizationService.GetString("Tray_TooltipControlling");
    }

    private static string ResolveControllerDisplayName(HostSessionActiveInfo info)
    {
        bool isSameAccount = info.IsSameAccount ||
                             (App.Engine.AccountService.IsLoggedIn &&
                              !string.IsNullOrWhiteSpace(info.ControllerUserId) &&
                              string.Equals(info.ControllerUserId, App.Engine.AccountService.CurrentUserId,
                                  StringComparison.OrdinalIgnoreCase));
        string who = isSameAccount
            ? App.Engine.AccountService.ResolveAccountDeviceName(info.PeerDeviceId, info.ControllerDeviceName)
            : (string.IsNullOrWhiteSpace(info.ControllerDisplayName) ? info.PeerName : info.ControllerDisplayName);
        return string.IsNullOrWhiteSpace(who)
            ? DeviceIdentity.FormatDeviceId(info.PeerDeviceId)
            : who;
    }

    private void OnHostSessionStarted(HostSessionActiveInfo info)
    {
        // Guard against queued UI callbacks arriving after the host session already ended
        // (prevents permanent RemoteLockOverlay / red taskbar lockup on fast disconnect races).
        if (!App.Engine.Coordinator.IsHostStreaming)
        {
            OnHostSessionEnded();
            return;
        }
        var settings = App.Engine.SettingsService.Settings;
        if (!info.IsFileTransferOnly)
        {
            if (settings.HostLockWindowDuringRemote)
            {
                EnterRemoteWindowLockMode(info);
            }
            else if (settings.HostMinimizeOnConnect && !App.Engine.QuickLaunch.HasActiveSessionGuard)
            {
                if (!_isHiddenInTray)
                {
                    if (_appWindow?.Presenter is OverlappedPresenter op)
                    {
                        op.Minimize();
                    }
                    else
                    {
                        ShowWindow(_hwnd, 6 /* SW_MINIMIZE */);
                    }
                }
            }
            else if (!App.Engine.QuickLaunch.HasActiveSessionGuard)
            {
                NavigateToLocalHome();
                RestoreFromTray();
            }
        }

        SyncTrayIconVisibility();
        UpdateTrayTooltip();

        if (settings.HostNotifyOnConnect)
        {
            EnsureTrayIcon();
            string who = ResolveControllerDisplayName(info);
            string title = LocalizationService.GetString("Host_AlertConnectedTitle");
            string body = LocalizationService.Format("Host_AlertConnectedBodyFmt", who);
            _trayIcon?.ShowNotification(title, body);
        }

        if (settings.HostFlashTaskbarOnConnect)
        {
            _taskbarFlasher?.SetSolidRed(_hwnd);
        }
    }

    private void EnterRemoteWindowLockMode(HostSessionActiveInfo info)
    {
        _isRemoteWindowLocked = true;
        _remoteLockDisconnecting = false;
        _remoteLockSessionInfo = info;
        _remoteLockStartedAtUtc = App.Engine.Coordinator.HostSessionStartedAtUtc ?? DateTimeOffset.UtcNow;

        BtnRemoteLockDisconnect.IsEnabled = true;
        AppTitleBar.Visibility = Visibility.Collapsed;
        NavView.Visibility = Visibility.Collapsed;
        RemoteLockOverlay.Visibility = Visibility.Visible;
        UpdateRemoteLockSessionDisplay();

        RestoreFromTray();

        try
        {
            if (_appWindow?.Presenter is OverlappedPresenter op)
            {
                op.IsMinimizable = false;
                op.SetBorderAndTitleBar(true, false);
            }
        }
        catch
        {
        }

        ImmersiveWindowHelper.SetCloseAndMinimizeBlocked(this, true);
        ImmersiveWindowHelper.SyncContentBridges(this);

        if (_remoteLockTimer == null)
        {
            _remoteLockTimer = new DispatcherTimer { Interval = TimeSpan.FromSeconds(1) };
            _remoteLockTimer.Tick += (_, _) => UpdateRemoteLockDuration();
        }

        if (!_remoteLockTimer.IsEnabled)
        {
            _remoteLockTimer.Start();
        }
    }

    private void ExitRemoteWindowLockMode()
    {
        if (!_isRemoteWindowLocked) return;
        _isRemoteWindowLocked = false;
        _remoteLockDisconnecting = false;
        _remoteLockSessionInfo = null;
        _remoteLockTimer?.Stop();

        ImmersiveWindowHelper.SetCloseAndMinimizeBlocked(this, false);

        try
        {
            if (_appWindow?.Presenter is OverlappedPresenter op)
            {
                op.IsMinimizable = true;
                op.SetBorderAndTitleBar(true, true);
            }

            ExtendsContentIntoTitleBar = true;
            SetTitleBar(AppTitleBar);
            ImmersiveWindowHelper.ApplyImmersiveFrame(this, IsDarkThemeActive);
        }
        catch
        {
        }

        RemoteLockOverlay.Visibility = Visibility.Collapsed;
        AppTitleBar.Visibility = Visibility.Visible;
        NavView.Visibility = Visibility.Visible;
        BtnRemoteLockDisconnect.IsEnabled = true;
    }

    private void UpdateRemoteLockSessionDisplay()
    {
        if (_remoteLockSessionInfo is { } info)
        {
            string who = ResolveControllerDisplayName(info);
            string formattedId = DeviceIdentity.FormatDeviceId(info.PeerDeviceId);
            RemoteLockControllerValueText.Text =
                string.Equals(who, formattedId, StringComparison.Ordinal) || string.IsNullOrWhiteSpace(formattedId)
                    ? who
                    : $"{who} ({formattedId})";
        }
        else
        {
            RemoteLockControllerValueText.Text = "-";
        }

        RemoteLockModeValueText.Text = LocalizationService.GetString(
            App.Engine.Coordinator.IsHostViewOnly ? "RemoteLock_ModeViewOnly" : "RemoteLock_ModeFull");
        UpdateRemoteLockDuration();
    }

    private void UpdateRemoteLockDuration()
    {
        // Self-healing reconciliation: if the underlying host session has already ended,
        // exit the remote lock overlay immediately so the window can NEVER stay stuck!
        if (!App.Engine.Coordinator.IsHostStreaming)
        {
            OnHostSessionEnded();
            return;
        }
        var elapsed = DateTimeOffset.UtcNow - _remoteLockStartedAtUtc;
        if (elapsed < TimeSpan.Zero) elapsed = TimeSpan.Zero;
        RemoteLockDurationValueText.Text = elapsed.TotalHours >= 1
            ? $"{(int)elapsed.TotalHours:D2}:{elapsed.Minutes:D2}:{elapsed.Seconds:D2}"
            : $"{elapsed.Minutes:D2}:{elapsed.Seconds:D2}";
    }

    private void BtnRemoteLockDisconnect_Click(object sender, RoutedEventArgs e)
    {
        if (!App.Engine.Coordinator.IsHostStreaming)
        {
            OnHostSessionEnded();
            return;
        }
        if (_remoteLockDisconnecting) return;
        _remoteLockDisconnecting = true;
        BtnRemoteLockDisconnect.IsEnabled = false;
        _ = Task.Run(() =>
        {
            try
            {
                App.Engine.Coordinator.StopHostSession();
            }
            finally
            {
                DispatcherQueue.TryEnqueue(() =>
                {
                    if (!App.Engine.Coordinator.IsHostStreaming && _isRemoteWindowLocked)
                    {
                        OnHostSessionEnded();
                    }
                    else if (_isRemoteWindowLocked)
                    {
                        _remoteLockDisconnecting = false;
                        BtnRemoteLockDisconnect.IsEnabled = true;
                    }
                });
            }
        });
    }

    private void OnQuickLaunchAppStartedOnHost(Osmium.Core.Services.QuickLaunchHostStartedEventArgs args)
    {
        EnsureTrayIcon();
        string title = LocalizationService.GetString("Host_AlertQuickLaunchTitle");
        string body;
        if (args.IsLocalLaunch)
        {
            body = LocalizationService.Format("Host_AlertQuickLaunchLocalBodyFmt", args.AppName);
        }
        else
        {
            string who = App.Engine.AccountService.ResolveAccountDeviceName(
                args.RequesterDeviceId,
                DeviceIdentity.FormatDeviceId(args.RequesterDeviceId));
            body = LocalizationService.Format("Host_AlertQuickLaunchRemoteBodyFmt", who, args.AppName);
        }

        _trayIcon?.ShowNotification(title, body);
    }

    private void OnHostSessionEnded()
    {
        ExitRemoteWindowLockMode();
        _taskbarFlasher?.Clear(_hwnd);
        SyncTrayIconVisibility();
        UpdateTrayTooltip();
    }

    private void UpdateTrayTooltip()
    {
        _trayIcon?.UpdateTooltip(BuildTrayTooltip());
    }

    public void SyncTrayIconVisibility()
    {
        EnsureTrayIcon();
        var s = App.Engine.SettingsService.Settings;
        bool show = s.CloseToTray || s.HideToTrayOnMinimize || s.EnableNotificationMirroring ||
                    _isHiddenInTray || App.Engine.Coordinator.IsHostStreaming ||
                    App.Engine.Coordinator.ActiveFileTransferHostCount > 0;
        _trayIcon?.SetVisible(show, BuildTrayTooltip());
    }

    private void UpdateNotificationNavBadge()
    {
        if (NavNotificationsBadge == null) return;
        int unread = App.Engine.NotificationMirror.UnreadCount;
        NavNotificationsBadge.Value = unread;
        NavNotificationsBadge.Visibility = unread > 0 ? Visibility.Visible : Visibility.Collapsed;
    }

    private void OpenNotificationsFromAlert()
    {
        RestoreFromTray();
        if (NavNotificationsItem != null)
        {
            NavView.SelectedItem = NavNotificationsItem;
        }
    }

    private void ShowMirroredNotificationBannerAndToast(Osmium.Core.Services.MirroredNotificationDto dto)
    {
        _activeMirroredNotify = dto;

        string trayTitle = $"[{dto.SourceDeviceName}] {dto.AppName}";
        string trayBody = string.IsNullOrWhiteSpace(dto.Body)
            ? dto.Title
            : (string.IsNullOrWhiteSpace(dto.Title) ? dto.Body : $"{dto.Title}：{dto.Body}");
        App.Engine.NotificationMirror.RegisterLocalDisplayEcho(trayTitle, trayBody);

        // Prefer native Windows 11 AppNotification Toast (supports inline OTP copy & Action Center history);
        // fall back to Win32 tray balloon if AppNotification registration is unavailable.
        bool shownNative = _windowsToast?.TryShowMirroredNotification(dto) ?? false;
        if (!shownNative)
        {
            EnsureTrayIcon();
            _trayIcon?.ShowNotification(trayTitle, trayBody);
        }

        if (MirroredNotifyCard != null)
        {
            MirroredNotifySourceText.Text = $"{dto.SourceDeviceName} · {dto.AppName}（{dto.TransportLabel}）";
            MirroredNotifyTitleText.Text = string.IsNullOrWhiteSpace(dto.Title) ? dto.AppName : dto.Title;
            MirroredNotifyBodyText.Text = string.IsNullOrWhiteSpace(dto.Body) ? dto.Title : dto.Body;
            MirroredNotifyBodyText.Visibility = string.IsNullOrWhiteSpace(dto.Body)
                ? Visibility.Collapsed
                : Visibility.Visible;
            MirroredNotifyCopyAllBtn.Content = "复制内容";

            if (!string.IsNullOrWhiteSpace(dto.OtpCode))
            {
                MirroredNotifyCopyOtpBtn.Content = $"复制验证码 {dto.OtpCode}";
                MirroredNotifyCopyOtpBtn.Visibility = Visibility.Visible;
            }
            else
            {
                MirroredNotifyCopyOtpBtn.Visibility = Visibility.Collapsed;
            }

            MirroredNotifyCard.Visibility = Visibility.Visible;

            if (_mirroredNotifyHideTimer == null)
            {
                _mirroredNotifyHideTimer = new DispatcherTimer();
                _mirroredNotifyHideTimer.Tick += (_, _) =>
                {
                    _mirroredNotifyHideTimer?.Stop();
                    if (MirroredNotifyCard != null) MirroredNotifyCard.Visibility = Visibility.Collapsed;
                };
            }
            _mirroredNotifyHideTimer.Stop();
            _mirroredNotifyHideTimer.Interval = TimeSpan.FromSeconds(string.IsNullOrWhiteSpace(dto.OtpCode) ? 8 : 14);
            _mirroredNotifyHideTimer.Start();
        }
    }

    private void MirroredNotifyCopyOtpBtn_Click(object sender, RoutedEventArgs e)
    {
        string otp = _activeMirroredNotify?.OtpCode ?? string.Empty;
        if (!string.IsNullOrWhiteSpace(otp))
        {
            var dp = new Windows.ApplicationModel.DataTransfer.DataPackage();
            dp.SetText(otp);
            Windows.ApplicationModel.DataTransfer.Clipboard.SetContent(dp);
            MirroredNotifyCopyOtpBtn.Content = $"已复制 {otp}";
        }
    }

    private void MirroredNotifyCopyAllBtn_Click(object sender, RoutedEventArgs e)
    {
        if (_activeMirroredNotify == null) return;
        string text = string.IsNullOrWhiteSpace(_activeMirroredNotify.Body)
            ? _activeMirroredNotify.Title
            : $"{_activeMirroredNotify.Title}\n{_activeMirroredNotify.Body}";
        var dp = new Windows.ApplicationModel.DataTransfer.DataPackage();
        dp.SetText(text);
        Windows.ApplicationModel.DataTransfer.Clipboard.SetContent(dp);
        MirroredNotifyCopyAllBtn.Content = "已复制";
    }

    private void MirroredNotifyCloseBtn_Click(object sender, RoutedEventArgs e)
    {
        _mirroredNotifyHideTimer?.Stop();
        if (MirroredNotifyCard != null) MirroredNotifyCard.Visibility = Visibility.Collapsed;
    }

    public void HideToTray()
    {
        if (_forceExit || _isRemoteWindowLocked || _appWindow == null) return;
        _isHiddenInTray = true;
        EnsureTrayIcon();
        _trayIcon?.SetVisible(true, BuildTrayTooltip());
        _appWindow.Hide();
    }

    private readonly object _contextSendLock = new();
    private readonly List<string> _contextSendBatch = new();
    private CancellationTokenSource? _contextSendDebounceCts;
    private bool _contextSendDialogOpen;

    public void EnqueueContextMenuSendFiles(IEnumerable<string> paths)
    {
        bool added = false;
        lock (_contextSendLock)
        {
            foreach (string raw in paths)
            {
                string p = raw?.Trim() ?? string.Empty;
                if (string.IsNullOrEmpty(p)) continue;
                if (!File.Exists(p) && !Directory.Exists(p)) continue;
                if (!_contextSendBatch.Contains(p, StringComparer.OrdinalIgnoreCase))
                {
                    _contextSendBatch.Add(p);
                    added = true;
                }
            }
            if (!added) return;
            _contextSendDebounceCts?.Cancel();
            var cts = new CancellationTokenSource();
            _contextSendDebounceCts = cts;
            _ = Task.Run(async () =>
            {
                try
                {
                    await Task.Delay(320, cts.Token);
                    DispatcherQueue.TryEnqueue(() => _ = ShowContextMenuSendDialogAsync());
                }
                catch (OperationCanceledException)
                {
                }
            });
        }
    }

    private async Task ShowContextMenuSendDialogAsync()
    {
        if (_contextSendDialogOpen) return;
        List<string> batch;
        lock (_contextSendLock)
        {
            if (_contextSendBatch.Count == 0) return;
            batch = new List<string>(_contextSendBatch);
            _contextSendBatch.Clear();
        }

        _contextSendDialogOpen = true;
        try
        {
            RestoreFromTray();
            if (Content?.XamlRoot == null) return;

            string localId = DeviceIdentity.NormalizeDeviceId(App.Engine.SettingsService.Identity.DeviceId);
            var peers = App.Engine.AccountService.SameAccountDevices
                .Where(d => !string.Equals(DeviceIdentity.NormalizeDeviceId(d.DeviceId), localId, StringComparison.Ordinal))
                .OrderByDescending(d => d.IsOnline)
                .ThenBy(d => d.DeviceName, StringComparer.OrdinalIgnoreCase)
                .ToList();

            var panel = new StackPanel { Spacing = 10, MinWidth = 340 };
            string summary = batch.Count == 1
                ? $"准备发送：{Path.GetFileName(batch[0])}"
                : $"准备发送 {batch.Count} 个项目（{Path.GetFileName(batch[0])} 等）";
            panel.Children.Add(new TextBlock
            {
                Text = summary,
                TextWrapping = TextWrapping.Wrap,
                FontSize = 13
            });

            var listBox = new ListView
            {
                MaxHeight = 260,
                SelectionMode = ListViewSelectionMode.Single
            };

            var onlinePeers = peers.Where(d => d.IsOnline).ToList();
            if (onlinePeers.Count == 0)
            {
                panel.Children.Add(new TextBlock
                {
                    Text = "当前没有同账号在线设备，请确认目标设备已登录并在线。",
                    Foreground = new SolidColorBrush(Windows.UI.Color.FromArgb(255, 245, 158, 11)),
                    TextWrapping = TextWrapping.Wrap,
                    FontSize = 12.5
                });
            }
            else
            {
                foreach (var peer in onlinePeers)
                {
                    string name = string.IsNullOrWhiteSpace(peer.DeviceName)
                        ? DeviceIdentity.FormatDeviceId(peer.DeviceId)
                        : peer.DeviceName;
                    var badge = App.Engine.QuickLaunch.GetPeerRouteBadge(peer.DeviceId);
                    string subtitle = badge != null ? $"{DeviceIdentity.FormatDeviceId(peer.DeviceId)} · {badge.Value.Label}" : DeviceIdentity.FormatDeviceId(peer.DeviceId);
                    var row = new StackPanel { Spacing = 2, Padding = new Thickness(4, 4, 4, 4) };
                    row.Children.Add(new TextBlock { Text = name, FontWeight = Microsoft.UI.Text.FontWeights.SemiBold, FontSize = 13.5 });
                    row.Children.Add(new TextBlock { Text = subtitle, FontSize = 11.5, Opacity = 0.72 });
                    listBox.Items.Add(new ListViewItem { Content = row, Tag = peer });
                }
                listBox.SelectedIndex = 0;
                panel.Children.Add(listBox);
            }

            var dlg = new ContentDialog
            {
                XamlRoot = Content.XamlRoot,
                Title = "通过 Osmium 发送到设备",
                Content = panel,
                PrimaryButtonText = onlinePeers.Count > 0 ? "立即发送" : null,
                CloseButtonText = "取消",
                DefaultButton = onlinePeers.Count > 0 ? ContentDialogButton.Primary : ContentDialogButton.Close
            };

            var res = await dlg.ShowAsync();
            if (res == ContentDialogResult.Primary &&
                listBox.SelectedItem is ListViewItem lvi &&
                lvi.Tag is AccountDeviceDto chosen)
            {
                App.CurrentApp?.SetPendingAutoSendPaths(batch);
                _ = App.Engine.Coordinator.ConnectToSameAccountDeviceAsync(
                    chosen.DeviceId,
                    viewOnly: false,
                    ct: CancellationToken.None,
                    fileTransferOnly: true);
            }
        }
        catch (Exception ex)
        {
            App.Engine.Logging.Warn($"ShowContextMenuSendDialogAsync failed: {ex.Message}");
        }
        finally
        {
            _contextSendDialogOpen = false;
        }
    }

    public void RestoreFromTray()
    {
        if (_appWindow == null) return;
        if (_appWindow.Presenter is OverlappedPresenter op && op.State == OverlappedPresenterState.Minimized)
        {
            op.Restore();
        }

        _appWindow.Show();
        _isHiddenInTray = false;
        BringWindowToForeground();
        SyncTrayIconVisibility();
        DispatcherQueue.TryEnqueue(() => PopupCornerHelper.AttachToTree(ContentFrame));
    }

    private void BringWindowToForeground()
    {
        if (_hwnd == IntPtr.Zero)
        {
            Activate();
            return;
        }

        ShowWindow(_hwnd, IsIconic(_hwnd) ? SwRestore : SwShow);

        IntPtr fgHwnd = GetForegroundWindow();
        uint fgThread = fgHwnd != IntPtr.Zero ? GetWindowThreadProcessId(fgHwnd, out _) : 0;
        uint curThread = GetCurrentThreadId();
        bool attached = false;

        try
        {
            if (fgThread != 0 && fgThread != curThread)
            {
                attached = AttachThreadInput(curThread, fgThread, true);
            }

            SetWindowPos(_hwnd, HwndTopmost, 0, 0, 0, 0, SwpNoMove | SwpNoSize | SwpShowWindow);
            SetWindowPos(_hwnd, HwndNoTopmost, 0, 0, 0, 0, SwpNoMove | SwpNoSize | SwpShowWindow);
            BringWindowToTop(_hwnd);
            SetForegroundWindow(_hwnd);
            Activate();
        }
        finally
        {
            if (attached)
            {
                AttachThreadInput(curThread, fgThread, false);
            }
        }
    }

    public void ForceExit()
    {
        _forceExit = true;
        ExitRemoteWindowLockMode();
        _taskbarFlasher?.Dispose();
        _taskbarFlasher = null;
        _windowsToast?.Dispose();
        _windowsToast = null;
        _trayIcon?.Dispose();
        _trayIcon = null;
        Close();
    }

    private void ExitFromTray()
    {
        if (_isRemoteWindowLocked) return;
        ForceExit();
    }
}