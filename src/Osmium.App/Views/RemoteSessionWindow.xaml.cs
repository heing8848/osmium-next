using System.Collections.Concurrent;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Runtime.InteropServices.WindowsRuntime;
using System.Text;
using System.Text.Json;
using Microsoft.UI;
using Microsoft.UI.Dispatching;
using Microsoft.UI.Input;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Animation;
using Microsoft.UI.Xaml.Media.Imaging;
using ShapesPath = Microsoft.UI.Xaml.Shapes.Path;
using Osmium.App.Helpers;
using Osmium.App.Services;
using Osmium.Core.Interop;
using Osmium.Core.Models;
using Osmium.Core.Network;
using Windows.ApplicationModel.DataTransfer;
using Windows.Foundation;
using Windows.Graphics;
using Windows.System;
using WinRT;
using WinRT.Interop;
using DispatcherQueueTimer = Microsoft.UI.Dispatching.DispatcherQueueTimer;

namespace Osmium.App.Views;

public sealed partial class RemoteSessionWindow : Window
{
    private const int GwlWndProc = -4;
    private const int GclpHCursor = -12;
    private const int IdcArrow = 32512;
    private const uint GaRoot = 2;
    private const uint GaRootOwner = 3;
    private const uint WmSize = 0x0005;
    private const uint WmActivate = 0x0006;
    private const uint WmShowWindow = 0x0018;
    private const uint WmActivateApp = 0x001C;
    private const uint WmInput = 0x00FF;
    private const uint WmSetCursor = 0x0020;
    private const uint WmMouseActivate = 0x0021;
    private const uint WmNcDestroy = 0x0082;
    private const uint WmNcLButtonDblClk = 0x00A3;
    private const uint WmSysCommand = 0x0112;
    private const uint ScMove = 0xF010;
    private const uint ScMinimize = 0xF020;
    private const uint SizeMinimized = 1;
    private const uint SwpNoMove = 0x0002;
    private const uint SwpNoZOrder = 0x0004;
    private const uint SwpNoActivate = 0x0010;
    private const uint WmMouseMove = 0x0200;
    private const uint WmLButtonDown = 0x0201;
    private const uint WmLButtonUp = 0x0202;
    private const uint WmLButtonDblClk = 0x0203;
    private const uint WmRButtonDown = 0x0204;
    private const uint WmRButtonUp = 0x0205;
    private const uint WmRButtonDblClk = 0x0206;
    private const uint WmMButtonDown = 0x0207;
    private const uint WmMButtonUp = 0x0208;
    private const uint WmMButtonDblClk = 0x0209;
    private const uint WmMouseWheel = 0x020A;
    private const uint WmXButtonDown = 0x020B;
    private const uint WmXButtonUp = 0x020C;
    private const uint WmXButtonDblClk = 0x020D;
    private const uint WmMouseHWheel = 0x020E;
    private const uint WmDisplayChange = 0x007E;
    private const uint WmDpiChanged = 0x02E0;
    private const uint WmParentNotify = 0x0210;
    private const uint WmPointerUpdate = 0x0245;
    private const uint WmPointerEnter = 0x0249;
    private const uint WmKeyDown = 0x0100;
    private const uint WmKeyUp = 0x0101;
    private const uint WmSysKeyDown = 0x0104;
    private const uint WmSysKeyUp = 0x0105;
    private const uint RidInput = 0x10000003;
    private const uint RimTypeMouse = 0;
    private const uint RidevInputSink = 0x00000100;
    private const uint RidevRemove = 0x00000001;
    private const ushort MouseMoveAbsolute = 0x0001;
    private const ushort MouseVirtualDesktop = 0x0002;
    private const int SmCxScreen = 0;
    private const int SmCyScreen = 1;
    private const int SmCxVirtualScreen = 78;
    private const int SmCyVirtualScreen = 79;
    private const int WhKeyboardLl = 13;
    private const uint MapVkVscToVkEx = 3;

    private sealed class SubclassedWindowEntry
    {
        public required WeakReference<RemoteSessionWindow> Window
        {
            get;
            init;
        }

        public required IntPtr PrevWndProc
        {
            get;
            init;
        }
    }

    private static readonly ConcurrentDictionary<IntPtr, SubclassedWindowEntry> SubclassedWindows = new();

    private delegate IntPtr WndProcDelegate(IntPtr hwnd, uint msg, IntPtr wParam, IntPtr lParam);

    private delegate IntPtr LowLevelKeyboardProc(int nCode, IntPtr wParam, IntPtr lParam);

    private delegate bool EnumWindowsProc(IntPtr hwnd, IntPtr lParam);

    private readonly RemoteSessionLaunchArgs _launchArgs;
    private readonly Stopwatch _sessionClock = new();
    private int _clientConfirmSent;
    private bool _sessionMutuallyEstablished;
    private long _lastConfirmRetryTickMs;
    private readonly DispatcherQueueTimer _uiTimer;
    private readonly DispatcherQueueTimer _gamepadTimer;
    private readonly DispatcherQueueTimer _toastHideTimer;
    private readonly DispatcherQueueTimer _fullscreenBarHideTimer;

    private IntPtr _hwnd;
    private AppWindow? _appWindow;
    private IntPtr _clientHandle = IntPtr.Zero;
    private volatile bool _isClosed;
    private volatile bool _remoteSessionEnded;
    private volatile bool _isWindowFocused = true;
    private bool _isFullscreen;
    private bool _isUpdatingUi;
    private volatile int _openFlyoutCount;
    private volatile bool _pointerInTopBar;
    private volatile bool _pointerInVideoSurface;
    private volatile int _rawPressedButtonsMask;
    private readonly long[] _lastRawBtnDownTickMs = new long[6];
    private readonly long[] _lastRawBtnUpTickMs = new long[6];
    private long _lastRawWheelTickMs;
    private bool _loggedBlankCursorError;

    private OsmiumClientStartedDelegate? _startedDel;
    private OsmiumClientStatsDelegate? _statsDel;
    private OsmiumClientEndedDelegate? _endedDel;
    private OsmiumClientStatusJsonDelegate? _statusJsonDel;
    private OsmiumClientCursorDelegate? _cursorDel;
    private OsmiumLogDelegate? _logDel;

    private sealed class CachedRemoteCursorBitmap
    {
        public required WriteableBitmap Bitmap { get; init; }
        public int Width { get; init; }
        public int Height { get; init; }
        public int HotX { get; init; }
        public int HotY { get; init; }
        public int NativeWidth { get; init; }
        public int NativeHeight { get; init; }
    }

    private readonly Dictionary<uint, CachedRemoteCursorBitmap> _remoteCursorCache = new();
    private readonly List<uint> _remoteCursorLru = [];
    private volatile bool _hasRemoteCursorStream;
    private volatile bool _remoteCursorVisible;
    private volatile bool _remoteCursorUseVideo;
    private volatile bool _remoteCursorLocked3D;
    private uint _activeRemoteCursorHash;
    private int _remoteCursorW;
    private int _remoteCursorH;
    private int _remoteCursorHotX;
    private int _remoteCursorHotY;
    private int _remoteCursorNativeW;
    private int _remoteCursorNativeH;
    private int _remoteCursorHostDispW = 1920;
    private int _remoteCursorHostDispH = 1080;
    private Point _lastPointerSurfaceDip;
    private bool _hasLastPointerSurfaceDip;
    private bool _loggedFirst3DClick;

    private readonly object _subclassLock = new();
    private readonly List<IntPtr> _ownedSubclassedHwnds = [];
    private readonly Dictionary<IntPtr, IntPtr> _savedClassCursors = new();
    private WndProcDelegate? _wndProcDel;
    private EnumWindowsProc? _enumChildDel;
    private IntPtr _wndProcPtr = IntPtr.Zero;
    private bool _rawInputRegistered;
    private IntPtr _blankCursor = IntPtr.Zero;
    private InputCursor? _winUiBlankCursor;

    private LowLevelKeyboardProc? _llKeyProcDel;
    private IntPtr _llKeyHook = IntPtr.Zero;
    private readonly Dictionary<(ushort Vk, ushort Scan, bool Ext), bool> _hookSwallowedKeys = new();
    private readonly HashSet<(ushort Vk, ushort Scan, bool Ext)> _shortcutConsumedKeys = new();
    private volatile bool _llLCtrlDown;
    private volatile bool _llRCtrlDown;
    private volatile bool _llLAltDown;
    private volatile bool _llRAltDown;
    private volatile bool _llLShiftDown;
    private volatile bool _llRShiftDown;

    private volatile bool _isCursorCaptured;
    private bool _cursorHidden;
    private bool _userPausedVirtualCapture;
    private bool _hasPrevRawAbs;
    private int _prevRawAbsX;
    private int _prevRawAbsY;
    private volatile int _captureCenterX;
    private volatile int _captureCenterY;
    private volatile int _captureSafeHalfW;
    private volatile int _captureSafeHalfH;

    private readonly object _mousePacerLock = new();
    private readonly ManualResetEventSlim _mousePacerWake = new(false);
    private volatile bool _mousePacerStop;
    private Thread? _mousePacerThread;
    private bool _timerPeriodActive;
    private double _pendingRelX;
    private double _pendingRelY;
    private bool _hasPendingAbsMove;
    private long _lastMouseSendTicks;
    private float _lastSentNormX = -1f;
    private float _lastSentNormY = -1f;
    private volatile int _surfLeftPx;
    private volatile int _surfTopPx;
    private volatile int _surfWidthPx;
    private volatile int _surfHeightPx;
    private volatile int _cachedStreamWidth;
    private volatile int _cachedStreamHeight;

    private volatile int _targetMouseSamplingHz = 80;

    private sealed class DisplayTabVisual
    {
        public int DisplayIndex
        {
            get;
            init;
        }

        public Grid RootGrid
        {
            get;
            init;
        } = null!;

        public ShapesPath FillPath
        {
            get;
            init;
        } = null!;

        public ShapesPath StrokePath
        {
            get;
            init;
        } = null!;

        public Button SwitchButton
        {
            get;
            init;
        } = null!;

        public FontIcon Icon
        {
            get;
            init;
        } = null!;

        public TextBlock TitleBlock
        {
            get;
            init;
        } = null!;

        public bool IsHovered
        {
            get;
            set;
        }
    }

    private OsmiumClientStats _latestStats;
    private long _lastStatsSampleTime;
    private double? _receivedVideoFps;
    private HostSessionStatusDto _hostStatus = new();
    private List<HostStatusDisplayDto> _renderedTabs = [];
    private readonly List<DisplayTabVisual> _tabVisuals = [];
    private int _pendingDisplaySwitchIndex = -1;
    private long _lastDisplaySwitchTickMs;
    private bool _isDebugDialogOpen;
    private List<OsmiumAudioDeviceInfo> _localMicDevices = [];
    private bool _firstVideoFrameSeen;
    private bool _pipelineInitFailed;
    private string? _endedReasonMsg;
    private int _lastScaleNativeW = 1920;
    private int _lastScaleNativeH = 1080;
    private bool _hasAdaptedToStreamAspect;
    private int _lastAutoSizedHostW;
    private int _lastAutoSizedHostH;
    private int _lastSwapChainPxW;
    private int _lastSwapChainPxH;
    private float _lastSwapChainScale;
    private Storyboard? _toastStoryboard;

    private int _targetScalePercent;
    private int _targetCustomWidth;
    private int _targetCustomHeight;
    private int _currentFps;
    private readonly int _maxBitrateKbps;
    private int _manualBitrateKbps;
    private int _requestedBitrateKbps;
    private bool _autoAdjustBitrate;
    private bool _enableHdr;
    private bool _hasReceivedHostHdrStatus;
    private bool _hostHdrAvailable;
    private bool _enableYuv444;
    private bool _enableVsync;
    private int _mouseMode;
    private bool _virtualSpeakerEnabled;
    private bool _virtualMicEnabled;
    private bool _remoteAudioMuted;
    private bool _appliedInitialPrivacySync;
    private bool _wasHostScreenLocked;
    private bool _autoUnlockAttemptedForCurrentLock;
    private int _sendingSavedPassword;
    private long _lastVirtualAudioToggleMs;
    private string _selectedLocalMicId = string.Empty;
    private bool _virtualDisplayMatchClientScreen = true;
    private bool _virtualDisplayAutoOrientation = true;
    private int _virtualDisplayReqWidth;
    private int _virtualDisplayReqHeight;
    private int _virtualDisplayReqDpi;
    private int _virtualDisplayReqOrientation;
    private int _virtualDisplayProjectionMode;
    private bool _appliedInitialVirtualDisplaySync;
    private int _lastReportedClientOrient = -1;
    private int _lastReportedClientW;
    private int _lastReportedClientH;
    private int _lastReportedClientDpi;
    private string _remoteForegroundAppLabel = string.Empty;

    public RemoteSessionWindow(RemoteSessionLaunchArgs launchArgs)
    {
        _launchArgs = launchArgs;
        InitializeComponent();

        var s = App.Engine.SettingsService.Settings;
        _currentFps = Math.Clamp(launchArgs.InitialConfig.Fps > 0 ? launchArgs.InitialConfig.Fps : 60,
            OsmiumSettings.MinStreamFps, OsmiumSettings.MaxStreamFps);
        RefreshTargetMouseSamplingHz();
        _maxBitrateKbps = s.UnlockBitrate ? 500000 : 150000;
        _manualBitrateKbps = Math.Clamp(
            launchArgs.InitialConfig.BitrateKbps > 0 ? launchArgs.InitialConfig.BitrateKbps : 20000,
            500, GetSessionBitrateLimitKbps());
        _requestedBitrateKbps = _manualBitrateKbps;
        _autoAdjustBitrate = s.AutoAdjustBitrate;
        _enableHdr = launchArgs.InitialConfig.EnableHdr != 0;
        _enableYuv444 = launchArgs.InitialConfig.EnableYuv444 != 0;
        _enableVsync = launchArgs.InitialConfig.EnableVsync != 0;
        _mouseMode = launchArgs.InitialConfig.MouseMode;
        _virtualSpeakerEnabled = launchArgs.InitialConfig.EnableVirtualSpeaker != 0;
        _virtualMicEnabled = launchArgs.InitialConfig.EnableVirtualMic != 0;
        _remoteAudioMuted = s.MuteRemoteAudio;
        _selectedLocalMicId = launchArgs.InitialConfig.LocalMicDeviceId ?? string.Empty;
        _targetScalePercent = Math.Clamp(s.ClientScalePercent, 25, 100);
        _targetCustomWidth = launchArgs.InitialConfig.TargetWidth;
        _targetCustomHeight = launchArgs.InitialConfig.TargetHeight;
        _virtualDisplayMatchClientScreen = s.ClientVirtualDisplayMatchClientScreen;
        _virtualDisplayAutoOrientation = s.ClientVirtualDisplayAutoOrientation;
        _virtualDisplayReqWidth = s.ClientVirtualDisplayWidth;
        _virtualDisplayReqHeight = s.ClientVirtualDisplayHeight;
        _virtualDisplayReqDpi = s.ClientVirtualDisplayDpiPercent;
        _virtualDisplayReqOrientation = Math.Clamp(s.ClientVirtualDisplayOrientation, 0, 3);
        _virtualDisplayProjectionMode = Math.Clamp(s.ClientVirtualDisplayProjectionMode, 0, 3);

        _uiTimer = DispatcherQueue.CreateTimer();
        _uiTimer.Interval = TimeSpan.FromMilliseconds(250);
        _uiTimer.Tick += UiTimer_Tick;

        _gamepadTimer = DispatcherQueue.CreateTimer();
        _gamepadTimer.Interval = TimeSpan.FromMilliseconds(16);
        _gamepadTimer.Tick += (_, _) =>
        {
            if (!_isClosed && !_remoteSessionEnded && _clientHandle != IntPtr.Zero)
            {
                NativeMethods.Osmium_ClientPollInput(_clientHandle,
                    (_isWindowFocused && !IsTextInputFocused()) ? 1 : 0);
            }
        };

        _toastHideTimer = DispatcherQueue.CreateTimer();
        _toastHideTimer.Interval = TimeSpan.FromSeconds(3.2);
        _toastHideTimer.Tick += (_, _) =>
        {
            _toastHideTimer.Stop();
            HideTopToastAnimated();
        };

        _fullscreenBarHideTimer = DispatcherQueue.CreateTimer();
        _fullscreenBarHideTimer.Interval = TimeSpan.FromMilliseconds(RemoteSessionInputPolicy.FullscreenTopBarAutoHideMs);
        _fullscreenBarHideTimer.Tick += (_, _) =>
        {
            _fullscreenBarHideTimer.Stop();
            if (_isFullscreen && !_pointerInTopBar && !_pointerInMousePopover && !_mousePopoverOpen && _openFlyoutCount == 0)
            {
                AppTitleBar.Visibility = Visibility.Collapsed;
                UpdateTitleBarPassthroughRegions();
            }
        };

        InitializeFullscreenEdgeAndMouseSensitivity();
        InitializeOsdShadowLayer();
        InitializeChromeAndTheme();
        InitializeUiDefaults();

        Activated += RemoteSessionWindow_Activated;
        SizeChanged += RemoteSessionWindow_SizeChanged;
        Closed += RemoteSessionWindow_Closed;
        VideoStageGrid.SizeChanged += (_, e) =>
        {
            if (e.NewSize.Width > 0 && e.NewSize.Height > 0)
            {
                VideoStageGrid.Clip = new RectangleGeometry
                {
                    Rect = new Rect(0, 0, e.NewSize.Width, e.NewSize.Height)
                };
            }
        };
        VideoSwapChainPanel.SizeChanged += VideoSwapChainPanel_SizeChanged;
        VideoSwapChainPanel.CompositionScaleChanged += VideoSwapChainPanel_CompositionScaleChanged;
        VideoInputSurface.SizeChanged += (_, _) => UpdateCachedVideoSurfaceBounds();
        DisplayTabsPanel.SizeChanged += (_, _) => UpdateTitleBarPassthroughRegions();
        BrowserTabsArea.SizeChanged += (_, _) => UpdateTitleBarPassthroughRegions();
        RootSessionGrid.Loaded += RootSessionGrid_Loaded;
        RootSessionGrid.PreviewKeyDown += RootSessionGrid_PreviewKeyDown;
        RootSessionGrid.PreviewKeyUp += RootSessionGrid_PreviewKeyUp;
        RootSessionGrid.ActualThemeChanged += (_, _) =>
        {
            ImmersiveWindowHelper.ApplyImmersiveFrame(this, RootSessionGrid.ActualTheme == ElementTheme.Dark);
            ApplyTitleBarChromeTheme();
            UpdateTabSelectionStyles();
        };
        App.Engine.Coordinator.ClientSessionEstablished += OnCoordinatorClientSessionEstablished;
        App.Engine.Coordinator.ClientSessionEnded += OnCoordinatorClientSessionEnded;
        LocalizationService.LanguageChanged += OnLanguageChanged;
    }

    private void OnLanguageChanged()
    {
        if (_isClosed) return;
        DispatcherQueue.TryEnqueue(ApplyLocalization);
    }

    private void InitializeChromeAndTheme()
    {
        try
        {
            SystemBackdrop = new MicaBackdrop();
        }
        catch
        {
            RootSessionGrid.Background = (Brush)Application.Current.Resources["ApplicationPageBackgroundThemeBrush"];
        }

        ExtendsContentIntoTitleBar = true;
        SetTitleBar(AppTitleBar);
        ImmersiveWindowHelper.EnsureTopInsetFixAttached(this);

        _hwnd = WindowNative.GetWindowHandle(this);
        var winId = Win32Interop.GetWindowIdFromWindow(_hwnd);
        _appWindow = AppWindow.GetFromWindowId(winId);
        _appWindow.Changed += (_, a) =>
        {
            if (_isClosed) return;

            bool minimized = IsWindowMinimizedOrHidden() ||
                             (_appWindow.Presenter is OverlappedPresenter op &&
                              op.State == OverlappedPresenterState.Minimized);
            if (minimized)
            {
                _isWindowFocused = false;
                ReleaseCursorCapture(manualPause: false);
                SetLowLevelKeyboardHook(false);
            }

            if (a.DidSizeChange || a.DidPresenterChange || a.DidVisibilityChange)
            {
                DispatcherQueue.TryEnqueue(() =>
                {
                    if (_isClosed) return;
                    UpdateTitleBarCaptionMetrics();
                    UpdateTitleBarPassthroughRegions();
                    UpdateCachedVideoSurfaceBounds();
                    SyncKeyboardHookAndCursorCapture();
                    UpdateMouseModeToolbarButtonVisual();
                });
            }
        };

        string hostTitle = string.IsNullOrWhiteSpace(_launchArgs.HostName)
            ? DeviceIdentity.FormatDeviceId(_launchArgs.TargetDeviceId)
            : _launchArgs.HostName;
        Title = $"Osmium - {hostTitle}";
        string chipTitle = !string.IsNullOrWhiteSpace(_launchArgs.TargetDeviceName)
            ? _launchArgs.TargetDeviceName
            : hostTitle;
        RemoteHostTitleText.Text = string.IsNullOrWhiteSpace(chipTitle)
            ? LocalizationService.GetString("Session_DefaultHostTitle")
            : chipTitle;

        if (_appWindow.Presenter is OverlappedPresenter op)
        {
            op.PreferredMinimumWidth = 360;
            op.PreferredMinimumHeight = 320;
        }

        var winMode = App.Engine.SettingsService.Settings.WindowMode;
        if (winMode != StreamWindowMode.Fullscreen)
        {
            int initAspectW = _launchArgs.InitialConfig.TargetWidth > 0 ? _launchArgs.InitialConfig.TargetWidth : 1280;
            int initAspectH = _launchArgs.InitialConfig.TargetHeight > 0 ? _launchArgs.InitialConfig.TargetHeight : 720;
            TryAdaptWindowSizeToHostAspect(initAspectW, initAspectH, recenter: true, markAdapted: false);
        }

        string iconPath = Path.Combine(AppContext.BaseDirectory, "Assets", "osmium.ico");
        if (File.Exists(iconPath))
        {
            _appWindow.SetIcon(iconPath);
        }

        var pref = App.Engine.SettingsService.Settings.UiTheme;
        RootSessionGrid.RequestedTheme = pref switch
        {
            AppThemePreference.Light => ElementTheme.Light,
            AppThemePreference.Dark => ElementTheme.Dark,
            _ => ElementTheme.Default
        };
        bool isDark = pref == AppThemePreference.Dark ||
                      (pref == AppThemePreference.System &&
                       Application.Current.RequestedTheme == ApplicationTheme.Dark);
        ImmersiveWindowHelper.ApplyImmersiveFrame(this, isDark);
        ApplyTitleBarChromeTheme();

        PopupCornerHelper.Install(this, RootSessionGrid);
        PopupCornerHelper.AttachMenuFlyout(SessionMenuFlyout, SessionMenuButton);

        if (winMode == StreamWindowMode.Fullscreen)
        {
            SetFullscreenState(true);
        }
        else if (winMode == StreamWindowMode.BorderlessWindowed && _appWindow.Presenter is OverlappedPresenter maxOp)
        {
            maxOp.Maximize();
        }
    }

    private void InitializeUiDefaults()
    {
        _isUpdatingUi = true;
        try
        {
            HdrMenuItem.IsEnabled = false;
            HdrMenuItem.IsChecked = false;
            Yuv444MenuItem.IsChecked = _enableYuv444;
            VsyncMenuItem.IsChecked = _enableVsync;

            VirtualSpeakerMenuItem.IsChecked = _virtualSpeakerEnabled;
            VirtualMicMenuItem.IsChecked = _virtualMicEnabled;

            MouseModeControllerMenuItem.IsChecked = _mouseMode == 0;
            MouseModeVirtualMenuItem.IsChecked = _mouseMode == 1;
            MouseModeSmartMenuItem.IsChecked = _mouseMode == 2;

            PopulateFpsMenu();
            RebuildScaleOptions(1920, 1080);

            var s = App.Engine.SettingsService.Settings;
            OsdToggleMenuItem.IsChecked = s.ShowPerformanceOverlay;
            int osdIdx = Math.Clamp((int)s.OsdDetailLevel, 0, 2);
            OsdDetailCompactMenuItem.IsChecked = osdIdx == 0;
            OsdDetailStandardMenuItem.IsChecked = osdIdx == 1;
            OsdDetailDetailedMenuItem.IsChecked = osdIdx == 2;
            ApplyOsdVisibilityAndDetailLayout();
            InitializeClipboardAndTransferDefaults();
            SyncAiEnhanceMenuFromSettings();

            ApplyLocalization();
        }
        finally
        {
            _isUpdatingUi = false;
        }
    }

    private void ApplyLocalization()
    {
        if (_isClosed) return;

        bool prev = _isUpdatingUi;
        _isUpdatingUi = true;
        try
        {
            if (string.IsNullOrWhiteSpace(_launchArgs.HostName) &&
                string.IsNullOrWhiteSpace(_launchArgs.TargetDeviceId))
            {
                RemoteHostTitleText.Text = LocalizationService.GetString("Session_DefaultHostTitle");
            }

            if (_remoteSessionEnded)
            {
                WaitingVideoText.Text = BuildSessionEndedText(_endedReasonMsg);
            }
            else if (_pipelineInitFailed)
            {
                WaitingVideoText.Text = LocalizationService.GetString("Session_PipelineInitFailed");
            }
            else if (!_firstVideoFrameSeen)
            {
                WaitingVideoText.Text = LocalizationService.GetString("Session_WaitingVideo");
            }

            SessionMenuBtnText.Text = LocalizationService.GetString("Session_ControlCenter");
            ToolTipService.SetToolTip(SessionMenuButton, LocalizationService.GetString("Session_MenuTooltip"));
            FileTransferBtnText.Text = LocalizationService.GetString("Session_FileTransferBtn");
            OpenFileTransferPanelMenuItem.Text = LocalizationService.GetString("Session_OpenFileTransferPanel");
            MuteRemoteAudioMenuItem.Text = LocalizationService.GetString("Session_MuteRemoteAudio");

            MenuSubDisplay.Text = LocalizationService.GetString("Session_MenuDisplay");
            MenuSubQuality.Text = LocalizationService.GetString("Session_MenuQuality");
            MenuSubResolution.Text = LocalizationService.GetString("Session_MenuResolution");
            MenuSubFps.Text = LocalizationService.GetString("Session_MenuFps");
            SessionBitrateMenuItem.Text = LocalizationService.GetString("Set_BitrateTitle") + "…";
            HostNativeResMenuItem.Text = _hostStatus.NativeWidth > 0 && _hostStatus.NativeHeight > 0
                ? LocalizationService.Format("Session_NativeResFmt", _hostStatus.NativeWidth, _hostStatus.NativeHeight)
                : LocalizationService.GetString("Session_NativeResUnknown");

            HdrMenuItem.Text = _hostStatus.HostHdrEnabled
                ? LocalizationService.GetString("Session_HdrHeader")
                : $"{LocalizationService.GetString("Session_HdrHeader")} ({LocalizationService.GetString("Session_HdrUnavailableShort")})";
            Yuv444MenuItem.Text = LocalizationService.GetString("Session_Yuv444Header");
            VsyncMenuItem.Text = LocalizationService.GetString("Session_VsyncHeader");

            MenuSubMouse.Text = LocalizationService.GetString("Session_MenuMouse");
            MouseModeControllerMenuItem.Text = LocalizationService.GetString("Session_UseControllerMouse");
            MouseModeVirtualMenuItem.Text = LocalizationService.GetString("Session_UseVirtualMouse");
            MouseModeSmartMenuItem.Text = LocalizationService.GetString("Session_SmartMode");
            ReleaseCursorLockMenuItem.Text = LocalizationService.GetString("Session_ReleaseCursorLock");

            MenuSubAudio.Text = LocalizationService.GetString("Session_MenuAudio");
            VirtualSpeakerMenuItem.Text = LocalizationService.GetString("Session_VirtualSpeaker");
            VirtualMicMenuItem.Text = LocalizationService.GetString("Session_VirtualMic");
            MenuSubLocalMic.Text = LocalizationService.GetString("Session_LocalMicHeader");

            MenuSubClipboardTransfer.Text = LocalizationService.GetString("Session_ClipboardTransferTitle");
            SharedClipboardMenuItem.Text = LocalizationService.GetString("Session_SharedClipboardHeader");
            FileTransferMenuItem.Text = LocalizationService.GetString("Session_FileTransferHeader");
            UpdateTransferStatusHintUi();

            MenuSubTools.Text = LocalizationService.GetString("Session_MenuTools");
            SyncPrivacyScreenMenu();
            HostLockedPill.Text = LocalizationService.GetString("Session_ScreenLocked");
            TaskManagerMenuItem.Text = LocalizationService.GetString("Session_TaskManagerBtn");
            MenuSubDrivers.Text = LocalizationService.GetString("Session_DriversTitle");
            UpdateHostDriverStatusUi();

            MenuSubMore.Text = LocalizationService.GetString("Session_MenuMore");
            OsdToggleMenuItem.Text = LocalizationService.GetString("Session_OsdToggleHeader");
            MenuSubOsdDetail.Text = LocalizationService.GetString("Session_OsdDetailHeader");
            OsdDetailCompactMenuItem.Text = LocalizationService.GetString("Session_OsdCompact");
            OsdDetailStandardMenuItem.Text = LocalizationService.GetString("Session_OsdStandard");
            OsdDetailDetailedMenuItem.Text = LocalizationService.GetString("Session_OsdDetailed");
            ViewDebugInfoMenuItem.Text = LocalizationService.GetString("Session_ViewDebugInfo");
            CopyDebugInfoMenuItem.Text = LocalizationService.GetString("Session_CopyDebugInfo");

            FullscreenMenuItem.Text =
                LocalizationService.GetString(_isFullscreen ? "Session_FullscreenExit" : "Session_FullscreenEnter");
            DisconnectMenuItem.Text = LocalizationService.GetString("Session_DisconnectBtn");

            PopulateFpsMenu();
            RebuildScaleOptions(_lastScaleNativeW, _lastScaleNativeH);
            RefreshLocalMicList();
            _renderedTabs.Clear();
            RebuildDisplayTabsIfChanged();
            UpdateOsdDisplay();
        }
        finally
        {
            _isUpdatingUi = prev;
        }
    }

    private void UpdateMouseModeStatusLabel()
    {
        if (MouseModeControllerMenuItem != null)
        {
            MouseModeControllerMenuItem.IsChecked = _mouseMode == 0;
            MouseModeVirtualMenuItem.IsChecked = _mouseMode == 1;
            MouseModeSmartMenuItem.IsChecked = _mouseMode == 2;
        }
        UpdateMouseModeToolbarButtonVisual();
    }

    private void RootSessionGrid_Loaded(object sender, RoutedEventArgs e)
    {
        AttachInputWndProc();
        if (App.Engine.SettingsService.Settings.WindowMode == StreamWindowMode.Fullscreen)
        {
            SetFullscreenState(true);
        }
        UpdateCachedVideoSurfaceBounds();
        StartEmbeddedNativeSession();
        StartMousePacer();
        ApplyTitleBarChromeTheme();
        UpdateTitleBarPassthroughRegions();
        if (!_isFullscreen && _lastAutoSizedHostW > 0 && _lastAutoSizedHostH > 0)
        {
            DispatcherQueue.TryEnqueue(() =>
                VerifyAndTrimVideoViewportAspect(_lastAutoSizedHostW, _lastAutoSizedHostH,
                    recenter: !_hasAdaptedToStreamAspect));
        }

        _uiTimer.Start();
        _gamepadTimer.Start();
        SyncKeyboardHookAndCursorCapture();
    }

    private void StartEmbeddedNativeSession()
    {
        if (_clientHandle != IntPtr.Zero || _isClosed) return;

        float scaleX = VideoSwapChainPanel.CompositionScaleX > 0.1f
            ? VideoSwapChainPanel.CompositionScaleX
            : (float)(RootSessionGrid.XamlRoot?.RasterizationScale ?? 1.0);
        double dipW = Math.Max(320.0, VideoSwapChainPanel.ActualWidth);
        double dipH = Math.Max(200.0, VideoSwapChainPanel.ActualHeight);
        int initW = Math.Max(64, (int)Math.Ceiling(dipW * scaleX));
        int initH = Math.Max(64, (int)Math.Ceiling(dipH * scaleX));
        float exactScale = (float)(initW / dipW);

        IntPtr panelUnk = ((IWinRTObject)VideoSwapChainPanel).NativeObject.ThisPtr;

        _startedDel = (w, h, codec, dec) =>
        {
            if (_isClosed || _remoteSessionEnded) return;
            App.Engine.Logging.Info($"Embedded stream active: {w}x{h} {codec} via {dec}");
            DispatcherQueue.TryEnqueue(() =>
            {
                if (_isClosed || _remoteSessionEnded) return;
                _firstVideoFrameSeen = true;
                UpdateLocalVideoCursorVisibility();
                NotifyClientReadyForMutualConfirm();
                if (w > 0 && h > 0)
                {
                    _cachedStreamWidth = w;
                    _cachedStreamHeight = h;
                    TryAdaptWindowSizeToHostAspect(w, h, recenter: !_hasAdaptedToStreamAspect, markAdapted: true);
                }

                WaitingProgressRing.IsActive = false;
                WaitingProgressRing.Visibility = Visibility.Collapsed;
                WaitingVideoOverlay.Visibility = Visibility.Collapsed;
            });
        };

        _statsDel = (in OsmiumClientStats stats) =>
        {
            if (_isClosed || _remoteSessionEnded) return;
            OsmiumClientStats copy = stats;
            long sampleTime = Stopwatch.GetTimestamp();
            DispatcherQueue.TryEnqueue(() =>
            {
                if (_isClosed || _remoteSessionEnded) return;
                if (_lastStatsSampleTime != 0 && sampleTime > _lastStatsSampleTime)
                {
                    uint received = unchecked(copy.ReceivedFrames - _latestStats.ReceivedFrames);
                    _receivedVideoFps =
                        received / Stopwatch.GetElapsedTime(_lastStatsSampleTime, sampleTime).TotalSeconds;
                }

                _lastStatsSampleTime = sampleTime;
                _latestStats = copy;
                UpdateLinkInterruptionNotice(copy.LinkSilentMs);
                if (copy.VideoWidth > 0 && copy.VideoHeight > 0)
                {
                    _cachedStreamWidth = copy.VideoWidth;
                    _cachedStreamHeight = copy.VideoHeight;
                    if (!_hasAdaptedToStreamAspect || copy.VideoWidth != _lastAutoSizedHostW ||
                        copy.VideoHeight != _lastAutoSizedHostH)
                    {
                        TryAdaptWindowSizeToHostAspect(copy.VideoWidth, copy.VideoHeight,
                            recenter: !_hasAdaptedToStreamAspect, markAdapted: true);
                    }
                }

                RefreshTargetMouseSamplingHz();
                if (!_firstVideoFrameSeen && copy.RenderedFrames > 0)
                {
                    _firstVideoFrameSeen = true;
                    UpdateLocalVideoCursorVisibility();
                    NotifyClientReadyForMutualConfirm();
                    WaitingProgressRing.IsActive = false;
                    WaitingProgressRing.Visibility = Visibility.Collapsed;
                    WaitingOverlayActionsPanel.Visibility = Visibility.Collapsed;
                    WaitingOverlaySubText.Visibility = Visibility.Collapsed;
                    WaitingVideoOverlay.IsHitTestVisible = false;
                    WaitingVideoOverlay.Visibility = Visibility.Collapsed;
                }

                UpdateOsdDisplay();
            });
        };

        _endedDel = (code, msg) =>
        {
            if (_isClosed) return;
            App.Engine.Logging.Info($"Embedded stream ended ({code}): {msg}");
            DispatcherQueue.TryEnqueue(() => HandleRemoteSessionEnded(msg));
        };

        _statusJsonDel = json =>
        {
            if (_isClosed || _remoteSessionEnded || string.IsNullOrWhiteSpace(json)) return;
            DispatcherQueue.TryEnqueue(() =>
            {
                if (_isClosed || _remoteSessionEnded) return;
                ApplyHostStatusJson(json);
            });
        };

        _logDel = msg => App.Engine.Logging.RawNative(msg);
        SetupAuxTransferChannel();

        var cfg = _launchArgs.InitialConfig;
        cfg.ShowPerformanceOverlay = 0;

        var callbacks = new OsmiumClientCallbacks
        {
            OnStarted = Marshal.GetFunctionPointerForDelegate(_startedDel),
            OnStatsUpdated = Marshal.GetFunctionPointerForDelegate(_statsDel),
            OnEnded = Marshal.GetFunctionPointerForDelegate(_endedDel),
            OnLog = Marshal.GetFunctionPointerForDelegate(_logDel),
            OnStatusJson = Marshal.GetFunctionPointerForDelegate(_statusJsonDel),
            OnAuxData = _auxDataDel != null ? Marshal.GetFunctionPointerForDelegate(_auxDataDel) : IntPtr.Zero
        };

        if (NativeMethods.Osmium_StartClientEmbedded(
                _launchArgs.Transport,
                panelUnk,
                initW,
                initH,
                exactScale,
                in cfg,
                in callbacks,
                out IntPtr handle) == 0 || handle == IntPtr.Zero)
        {
            DisposeAuxTransferChannel();
            _pipelineInitFailed = true;
            WaitingProgressRing.IsActive = false;
            WaitingProgressRing.Visibility = Visibility.Collapsed;
            WaitingVideoText.Text = LocalizationService.GetString("Session_PipelineInitFailed");
            WaitingVideoOverlay.IsHitTestVisible = true;
            WaitingOverlayActionsPanel.Visibility = Visibility.Visible;
            ReconnectSessionBtn.IsEnabled = true;
            return;
        }

        _clientHandle = handle;
        _cursorDel = (in OsmiumRemoteCursorInfo info) =>
        {
            if (_isClosed || _remoteSessionEnded) return;
            OsmiumRemoteCursorInfo copy = info;
            byte[]? pixels = null;
            if (copy.HasImage != 0 && copy.BgraPixels != IntPtr.Zero && copy.BgraBytes > 0 &&
                copy.Width > 0 && copy.Height > 0 && copy.BgraBytes == copy.Width * copy.Height * 4)
            {
                pixels = new byte[copy.BgraBytes];
                Marshal.Copy(copy.BgraPixels, pixels, 0, copy.BgraBytes);
            }
            DispatcherQueue.TryEnqueue(() => ApplyRemoteCursorUpdate(copy, pixels));
        };
        NativeMethods.Osmium_ClientSetCursorCallback(_clientHandle, _cursorDel);

        _launchArgs.OnClientHandleReady?.Invoke(handle);
        ApplyClientVideoEnhanceToNative();
        StartAuxTransferAfterSessionReady();
        DispatcherQueue.TryEnqueue(UpdateVideoSwapChainSize);
        SyncKeyboardHookAndCursorCapture();

        // Dispatch Super Virtual Display IMMEDIATELY upon session start (before Virtual Audio
        // and without waiting for HostStatusJson round-trip), cutting 250-1200ms of startup latency
        // and superseding any Host-side default 1920x1080 auto-VDD before it runs!
        if (!_launchArgs.FileTransferOnly && App.Engine.SettingsService.Settings.ClientVirtualDisplayEnabled)
        {
            _appliedInitialVirtualDisplaySync = true;
            var (reqW, reqH, reqDpi, reqOrient) = ResolveDesiredVirtualDisplayParams();
            SendVirtualDisplayRequest(enabled: true, reqW, reqH, reqDpi, reqOrient);
        }

        if (_remoteAudioMuted)
        {
            NativeMethods.Osmium_ClientSetMute(_clientHandle, 1);
            DispatcherQueue.TryEnqueue(() =>
            {
                bool prev = _isUpdatingUi;
                _isUpdatingUi = true;
                MuteRemoteAudioMenuItem.IsChecked = true;
                _isUpdatingUi = prev;
            });
        }
        if (_virtualSpeakerEnabled || _virtualMicEnabled)
        {
            _lastVirtualAudioToggleMs = Environment.TickCount64;
            NativeMethods.Osmium_ClientSetVirtualAudio(
                _clientHandle,
                _virtualSpeakerEnabled ? 1 : 0,
                _virtualMicEnabled ? 1 : 0,
                string.IsNullOrWhiteSpace(_selectedLocalMicId) ? null : _selectedLocalMicId);
        }
    }

    private void ApplyHostStatusJson(string json)
    {
        try
        {
            var dto = JsonSerializer.Deserialize<HostSessionStatusDto>(json);
            if (dto == null) return;

            bool nativeSizeChanged = dto.NativeWidth != _hostStatus.NativeWidth ||
                                     dto.NativeHeight != _hostStatus.NativeHeight;
            bool vddStateChanged = dto.VirtualDisplayActive != _hostStatus.VirtualDisplayActive ||
                                   dto.VirtualDisplayDpiPercent != _hostStatus.VirtualDisplayDpiPercent ||
                                   dto.VirtualDisplayOrientation != _hostStatus.VirtualDisplayOrientation ||
                                   dto.HasVirtualDisplayDriver != _hostStatus.HasVirtualDisplayDriver;
            bool lastActionChanged = !string.IsNullOrEmpty(dto.LastAction) &&
                                     (dto.LastAction != _hostStatus.LastAction ||
                                      (dto.LastActionSeq != 0 && dto.LastActionSeq != _hostStatus.LastActionSeq));

            if (_pendingDisplaySwitchIndex >= 0)
            {
                if (dto.ActiveDisplayIndex == _pendingDisplaySwitchIndex ||
                    Environment.TickCount64 - _lastDisplaySwitchTickMs > 1200)
                {
                    _pendingDisplaySwitchIndex = -1;
                }
                else
                {
                    dto.ActiveDisplayIndex = _pendingDisplaySwitchIndex;
                }
            }

            // When real-time cursor streaming (60Hz HostCursorShape) is active, keep its instant
            // locked3D flag authoritative so an older queued HostStatusJson never reverts a
            // fresh 3D-lock or ALT-reveal transition.
            if (_hasRemoteCursorStream)
            {
                dto.SmartFullscreenEngaged = _remoteCursorLocked3D;
            }

            _hostStatus = dto;
            if (dto.StreamWidth > 0 && dto.StreamHeight > 0 && _cachedStreamWidth <= 0)
            {
                _cachedStreamWidth = dto.StreamWidth;
                _cachedStreamHeight = dto.StreamHeight;
            }

            RefreshTargetMouseSamplingHz();
            RebuildDisplayTabsIfChanged();
            if (vddStateChanged || nativeSizeChanged)
            {
                RebuildDisplayMenuItems();
            }

            if (!_appliedInitialPrivacySync &&
                !_launchArgs.FileTransferOnly &&
                dto.AllowPrivacyScreen &&
                !dto.PrivacyScreenActive &&
                App.Engine.SettingsService.Settings.ClientAutoPrivacyScreen &&
                _clientHandle != IntPtr.Zero)
            {
                _appliedInitialPrivacySync = true;
                NativeMethods.Osmium_ClientSendSystemAction(_clientHandle, 6);
            }
            if (nativeSizeChanged && dto.NativeWidth > 0 && dto.NativeHeight > 0)
            {
                var st = App.Engine.SettingsService.Settings;
                if (st.TargetWidth <= 0 && st.TargetHeight <= 0 &&
                    _targetScalePercent > 0 && _targetScalePercent < 100)
                {
                    _targetCustomWidth = Math.Max(320,
                        ((int)Math.Round(dto.NativeWidth * _targetScalePercent / 100.0)) & ~1);
                    _targetCustomHeight = Math.Max(180,
                        ((int)Math.Round(dto.NativeHeight * _targetScalePercent / 100.0)) & ~1);
                    SendUpdatedVideoParams();
                }

                RebuildScaleOptions(dto.NativeWidth, dto.NativeHeight);
                if (dto.StreamWidth > 0 && dto.StreamHeight > 0)
                {
                    TryAdaptWindowSizeToHostAspect(dto.StreamWidth, dto.StreamHeight,
                        recenter: !_hasAdaptedToStreamAspect, markAdapted: true);
                }
            }

            HostLockedPillBorder.Visibility = dto.ScreenLocked ? Visibility.Visible : Visibility.Collapsed;
            UpdateUnlockPasswordUiAndAutoUnlock(dto.ScreenLocked, dto.CredentialPromptActive, dto.AuthPromptKind);
            SyncPrivacyScreenMenu();
            SyncHdrAvailabilityFromHostStatus(dto.HostHdrEnabled);
            UpdateHostDriverStatusUi();

            if (Environment.TickCount64 - _lastVirtualAudioToggleMs > 10000)
            {
                // Mirror host-reported virtual audio state into UI only — NEVER echo
                // Osmium_ClientSetVirtualAudio back to the Host in response to HostStatusJson,
                // otherwise delayed status packets form an infinite 9-second USB/IP 1-3/1-2
                // detach/re-attach oscillation loop!
                bool prevUp = _isUpdatingUi;
                _isUpdatingUi = true;
                try
                {
                    _virtualSpeakerEnabled = dto.VirtualSpeakerActive;
                    _virtualMicEnabled = dto.VirtualMicActive;
                    VirtualSpeakerMenuItem.IsChecked = _virtualSpeakerEnabled;
                    VirtualMicMenuItem.IsChecked = _virtualMicEnabled;
                }
                finally
                {
                    _isUpdatingUi = prevUp;
                }
                UpdateMicToolbarButtonVisual();
            }

            if (!_appliedInitialVirtualDisplaySync)
            {
                _appliedInitialVirtualDisplaySync = true;
                var cs = App.Engine.SettingsService.Settings;
                bool wantVdd = dto.VirtualDisplayActive || cs.ClientVirtualDisplayEnabled;
                if (wantVdd && dto.HasVirtualDisplayDriver)
                {
                    var (reqW, reqH, reqDpi, reqOrient) = ResolveDesiredVirtualDisplayParams();
                    int expectedW = (reqOrient is 1 or 3) ? reqH : reqW;
                    int expectedH = (reqOrient is 1 or 3) ? reqW : reqH;
                    bool needsConfigure = !dto.VirtualDisplayActive ||
                                          (_virtualDisplayMatchClientScreen &&
                                           (Math.Abs(dto.NativeWidth - expectedW) > 4 ||
                                            Math.Abs(dto.NativeHeight - expectedH) > 4)) ||
                                          dto.VirtualDisplayDpiPercent != reqDpi ||
                                          dto.VirtualDisplayOrientation != reqOrient;
                    if (needsConfigure)
                    {
                        SendVirtualDisplayRequest(enabled: true, reqW, reqH, reqDpi, reqOrient);
                    }
                }
            }

            SyncKeyboardHookAndCursorCapture();
            UpdateMouseModeToolbarButtonVisual();

            if (dto.BlockedOverlaySeq > _lastBlockedOverlaySeq &&
                !string.IsNullOrWhiteSpace(dto.BlockedOverlayProcess))
            {
                _lastBlockedOverlaySeq = dto.BlockedOverlaySeq;
                ShowTopToast($"被控端透明/防截屏浮窗「{dto.BlockedOverlayProcess}」遮挡了该区域点击");
            }

            if (lastActionChanged)
            {
                if (dto.LastAction == "AUDIO_DRIVER_UNAVAILABLE")
                {
                    bool hadMicEnabled = _virtualMicEnabled;
                    bool prevUp = _isUpdatingUi;
                    _isUpdatingUi = true;
                    try
                    {
                        _virtualSpeakerEnabled = dto.VirtualSpeakerActive;
                        _virtualMicEnabled = false;
                        VirtualSpeakerMenuItem.IsChecked = _virtualSpeakerEnabled;
                        VirtualMicMenuItem.IsChecked = false;
                    }
                    finally
                    {
                        _isUpdatingUi = prevUp;
                    }
                    UpdateMicToolbarButtonVisual();

                    if (hadMicEnabled && _clientHandle != IntPtr.Zero)
                    {
                        _lastVirtualAudioToggleMs = Environment.TickCount64;
                        NativeMethods.Osmium_ClientSetVirtualAudio(
                            _clientHandle, dto.VirtualSpeakerActive ? 1 : 0, 0, null);
                    }
                }

                string? noticeKey = dto.LastAction switch
                {
                    "SAS_SENT" => "Session_NoticeSasSent",
                    "SAS_NEEDS_ADMIN" => "Session_NoticeSasNeedsAdmin",
                    "TASKMGR_OPENED" => "Session_NoticeTaskMgrOpened",
                    "PRIVACY_SCREEN_UNAVAILABLE" => "Session_PrivacyScreenUnavailable",
                    "DRIVER_INSTALLED" => "Session_NoticeDriverInstalled",
                    "DRIVER_INSTALL_FAILED" => "Session_NoticeDriverInstallFailed",
                    "DRIVER_UNINSTALLED" => "Session_NoticeDriverUninstalled",
                    "DRIVER_UNINSTALL_FAILED" => "Session_NoticeDriverUninstallFailed",
                    "DRIVER_MGMT_DISABLED" => "Session_NoticeDriverMgmtDisabled",
                    "DRIVER_MGMT_DENIED" => "Session_NoticeDriverMgmtDenied",
                    "AUDIO_DRIVER_UNAVAILABLE" => "Session_NoticeAudioDriverUnavailable",
                    "VIRTUAL_DISPLAY_ACTIVE" => "Session_NoticeVddActive",
                    "VIRTUAL_DISPLAY_RESTORED" => "Session_NoticeVddRestored",
                    "VIRTUAL_DISPLAY_DRIVER_MISSING" => "Session_NoticeVddDriverMissing",
                    "VIRTUAL_DISPLAY_DENIED" => "Session_NoticeVddDenied",
                    "VIRTUAL_DISPLAY_FAILED" => "Session_NoticeVddFailed",
                    "VIRTUAL_DISPLAY_ATTACH_FAILED" => "Session_NoticeVddFailed",
                    "VIRTUAL_DISPLAY_TOPOLOGY_FAILED" => "Session_NoticeVddFailed",
                    "VIRTUAL_DISPLAY_PRIMARY_FAILED" => "Session_NoticeVddFailed",
                    _ => null
                };
                if (!string.IsNullOrEmpty(noticeKey)) ShowTopToast(LocalizationService.GetString(noticeKey));
            }
        }
        catch (Exception ex)
        {
            App.Engine.Logging.Warn($"Parse HostStatusJson failed: {ex.Message}");
        }
    }

    private void SyncHdrAvailabilityFromHostStatus(bool hostHdrEnabled)
    {
        bool firstSync = !_hasReceivedHostHdrStatus;
        bool wasAvailable = _hostHdrAvailable;
        _hasReceivedHostHdrStatus = true;
        _hostHdrAvailable = hostHdrEnabled;

        if (!hostHdrEnabled)
        {
            HdrMenuItem.IsEnabled = false;
            HdrMenuItem.Text =
                $"{LocalizationService.GetString("Session_HdrHeader")} ({LocalizationService.GetString("Session_HdrUnavailableShort")})";

            bool needNotifyReset = _enableHdr || HdrMenuItem.IsChecked;
            _enableHdr = false;
            _isUpdatingUi = true;
            try
            {
                HdrMenuItem.IsChecked = false;
            }
            finally
            {
                _isUpdatingUi = false;
            }

            if (needNotifyReset)
            {
                SendUpdatedVideoParams();
                if (!firstSync && wasAvailable)
                {
                    ShowTopToast(LocalizationService.GetString("Session_HdrRequiresHostHint"));
                }
            }

            return;
        }

        HdrMenuItem.IsEnabled = true;
        HdrMenuItem.Text = LocalizationService.GetString("Session_HdrHeader");

        if (firstSync)
        {
            _isUpdatingUi = true;
            try
            {
                HdrMenuItem.IsChecked = _enableHdr;
            }
            finally
            {
                _isUpdatingUi = false;
            }
        }
    }

    private void UpdateHostDriverStatusUi()
    {
        var dto = _hostStatus;
        if (dto.Displays.Count == 0 && !dto.HasUsbIpDriver && !dto.HasVirtualDisplayDriver && string.IsNullOrEmpty(dto.LastAction))
        {
            HostDriverStatusMenuItem.Text = LocalizationService.GetString("Session_DriverChecking");
        }
        else
        {
            string usbText =
                LocalizationService.GetString(
                    dto.HasUsbIpDriver ? "Session_DriverUsbReady" : "Session_DriverUsbMissing");
            string vddText =
                LocalizationService.GetString(
                    dto.HasVirtualDisplayDriver ? "Host_VddDriverReady" : "Host_VddDriverMissing");
            string policyNote = LocalizationService.GetString(dto.AllowRemoteDriverMgmt
                ? "Session_DriverPolicyEnabled"
                : "Session_DriverPolicyDisabled");
            HostDriverStatusMenuItem.Text = $"{usbText} | {vddText} - {policyNote}";
        }

        RemoteInstallDriversMenuItem.IsEnabled = dto.AllowRemoteDriverMgmt;
        RemoteInstallDriversMenuItem.Text = LocalizationService.GetString((dto.HasUsbIpDriver && dto.HasVirtualDisplayDriver)
            ? "Session_RemoteReinstallDriver"
            : "Session_RemoteInstallDriver");
        RemoteUninstallDriversMenuItem.IsEnabled = dto.AllowRemoteDriverMgmt && (dto.HasUsbIpDriver || dto.HasVirtualDisplayDriver);
        RemoteUninstallDriversMenuItem.Text = LocalizationService.GetString("Session_RemoteUninstallDriver");
    }

    private void UpdateUnlockPasswordUiAndAutoUnlock(bool screenLocked, bool credentialPromptActive = false, string? authPromptKind = null)
    {
        if (UnlockWithSavedPasswordBtn == null) return;

        bool showPrompt = screenLocked || credentialPromptActive;
        var cred = App.Engine.PeerCredentials.Get(_launchArgs.TargetDeviceId);
        UnlockWithSavedPasswordBtn.Visibility = showPrompt ? Visibility.Visible : Visibility.Collapsed;
        if (UnlockWithSavedPasswordText != null)
        {
            var (_, willUsePin) = cred.ResolveSecretForPrompt(authPromptKind, screenLocked, _hostStatus.LockScreenPrefersPin);
            if (credentialPromptActive && !screenLocked)
            {
                bool isUac = string.Equals(authPromptKind, "uac", StringComparison.OrdinalIgnoreCase);
                UnlockWithSavedPasswordText.Text = cred.HasAnyWindowsSecret
                    ? (isUac
                        ? (willUsePin ? "一键填入 UAC PIN" : "一键填入 UAC 密码")
                        : (willUsePin ? "一键填入 PIN" : "一键填入密码"))
                    : "设置自动密码/PIN";
            }
            else
            {
                UnlockWithSavedPasswordText.Text = cred.HasAnyWindowsSecret
                    ? (willUsePin ? "一键解锁 (PIN)" : "一键解锁 (密码)")
                    : "设置自动密码";
            }
        }

        if (!screenLocked)
        {
            _wasHostScreenLocked = false;
            _autoUnlockAttemptedForCurrentLock = false;
            return;
        }

        bool justLocked = !_wasHostScreenLocked;
        _wasHostScreenLocked = true;
        if ((justLocked || !_autoUnlockAttemptedForCurrentLock) &&
            !_autoUnlockAttemptedForCurrentLock &&
            cred.HasAnyWindowsSecret &&
            cred.AutoUnlockOnLockScreen)
        {
            _autoUnlockAttemptedForCurrentLock = true;
            _ = TrySendSavedWindowsPasswordAsync(isAuto: true);
        }
    }

    private void UnlockWithSavedPasswordBtn_Click(object sender, RoutedEventArgs e)
        => _ = TrySendSavedWindowsPasswordAsync(isAuto: false);

    private async void AutoPasswordSettingsMenuItem_Click(object sender, RoutedEventArgs e)
    {
        await OpenAutoPasswordDialogAsync();
    }

    private async Task<bool> OpenAutoPasswordDialogAsync()
    {
        if (_isClosed || _remoteSessionEnded || RootSessionGrid.XamlRoot == null) return false;
        _openFlyoutCount++;
        ReleaseCursorCapture(manualPause: false);
        ReleaseHeldRemoteInput(includeKeys: true);
        SyncKeyboardHookAndCursorCapture();
        try
        {
            bool changed = await PeerPasswordDialogHelper.ShowAsync(
                RootSessionGrid.XamlRoot,
                RootSessionGrid.ActualTheme,
                _launchArgs.TargetDeviceId,
                string.IsNullOrWhiteSpace(_launchArgs.TargetDeviceName) ? _launchArgs.HostName : _launchArgs.TargetDeviceName);
            if (changed)
            {
                var cred = App.Engine.PeerCredentials.Get(_launchArgs.TargetDeviceId);
                UpdateUnlockPasswordUiAndAutoUnlock(_hostStatus.ScreenLocked, _hostStatus.CredentialPromptActive, _hostStatus.AuthPromptKind);
                ShowTopToast(cred.HasAnyWindowsSecret ? "已将密码/PIN 加密保存到本机" : "已清除本地保存的密码/PIN");
            }
            return changed;
        }
        finally
        {
            if (_openFlyoutCount > 0) _openFlyoutCount--;
            SyncKeyboardHookAndCursorCapture();
            UpdateMouseModeToolbarButtonVisual();
        }
    }

    private async Task TrySendSavedWindowsPasswordAsync(bool isAuto)
    {
        if (_isClosed || _remoteSessionEnded) return;
        IntPtr handle = Volatile.Read(ref _clientHandle);
        if (handle == IntPtr.Zero) return;

        bool isCredDialog = _hostStatus.CredentialPromptActive && !_hostStatus.ScreenLocked;

        var cred = App.Engine.PeerCredentials.Get(_launchArgs.TargetDeviceId);
        var (secret, usedPin) = cred.ResolveSecretForPrompt(
            _hostStatus.AuthPromptKind,
            _hostStatus.ScreenLocked,
            _hostStatus.LockScreenPrefersPin);
        if (string.IsNullOrEmpty(secret))
        {
            if (isAuto) return;
            bool saved = await OpenAutoPasswordDialogAsync();
            if (!saved || _isClosed || _remoteSessionEnded) return;
            cred = App.Engine.PeerCredentials.Get(_launchArgs.TargetDeviceId);
            (secret, usedPin) = cred.ResolveSecretForPrompt(
                _hostStatus.AuthPromptKind,
                _hostStatus.ScreenLocked,
                _hostStatus.LockScreenPrefersPin);
            if (string.IsNullOrEmpty(secret)) return;
        }

        if (Interlocked.Exchange(ref _sendingSavedPassword, 1) != 0) return;
        try
        {
            string toType = secret!;
            string credLabel = usedPin ? "PIN" : "密码";
            DispatcherQueue.TryEnqueue(() =>
            {
                ShowTopToast(isAuto
                    ? $"检测到远程锁屏，正在自动输入本地保存的 {credLabel}..."
                    : (isCredDialog ? $"正在填入本地保存的 {credLabel}..." : $"正在自动输入本地保存的解锁 {credLabel}..."));
            });

            // Fresh boot LogonUI takes ~700-900ms to mount its PIN/password field after connection.
            await Task.Delay(isAuto ? 900 : 100);
            if (_isClosed || _remoteSessionEnded) return;
            if (isAuto && !_hostStatus.ScreenLocked) return;

            handle = Volatile.Read(ref _clientHandle);
            if (handle == IntPtr.Zero) return;

            // Dismiss the Windows Lock Screen spotlight curtain using VK_BACK (Backspace) instead of
            // VK_SPACE: Backspace dismisses LockApp cleanly when the curtain is up, yet NEVER prepends
            // a leading space character or clicks a focused button if the PIN/password box is already open.
            if (!isCredDialog && _hostStatus.ScreenLocked)
            {
                NativeMethods.Osmium_ClientSendKey(handle, 0x08, 0x0E, 1, 0); // VK_BACK down
                await Task.Delay(30);
                NativeMethods.Osmium_ClientSendKey(handle, 0x08, 0x0E, 0, 0); // VK_BACK up

                await Task.Delay(850);
                if (_isClosed || _remoteSessionEnded) return;
                if (isAuto && !_hostStatus.ScreenLocked) return;

                handle = Volatile.Read(ref _clientHandle);
                if (handle == IntPtr.Zero) return;
            }

            // Clear any stale/partial characters in the focused PIN or password field (Ctrl+A, Backspace).
            NativeMethods.Osmium_ClientSendKey(handle, 0xA2, 0x1D, 1, 0); // VK_LCONTROL down
            await Task.Delay(20);
            NativeMethods.Osmium_ClientSendKey(handle, 0x41, 0x1E, 1, 0); // 'A' down
            await Task.Delay(25);
            NativeMethods.Osmium_ClientSendKey(handle, 0x41, 0x1E, 0, 0); // 'A' up
            await Task.Delay(20);
            NativeMethods.Osmium_ClientSendKey(handle, 0xA2, 0x1D, 0, 0); // VK_LCONTROL up
            await Task.Delay(35);
            NativeMethods.Osmium_ClientSendKey(handle, 0x08, 0x0E, 1, 0); // VK_BACK down
            await Task.Delay(25);
            NativeMethods.Osmium_ClientSendKey(handle, 0x08, 0x0E, 0, 0); // VK_BACK up
            await Task.Delay(60);
            if (_isClosed || _remoteSessionEnded) return;
            if (isAuto && !_hostStatus.ScreenLocked) return;

            handle = Volatile.Read(ref _clientHandle);
            if (handle == IntPtr.Zero) return;

            // Append '\r' atomically inside the single UnicodeText packet so VK_RETURN can never
            // overtake paced host auth typing (and next-2.31+ hosts automatically skip Enter if
            // Windows Hello PIN already auto-submitted and unlocked the session).
            NativeMethods.Osmium_ClientSendUnicodeText(handle, toType + "\r");
        }
        catch (Exception ex)
        {
            App.Engine.Logging.Warn($"TrySendSavedWindowsPasswordAsync failed: {ex.Message}");
        }
        finally
        {
            Interlocked.Exchange(ref _sendingSavedPassword, 0);
        }
    }
}