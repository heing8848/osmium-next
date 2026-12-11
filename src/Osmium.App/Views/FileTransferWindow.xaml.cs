using System.Collections.ObjectModel;
using System.ComponentModel;
using System.Diagnostics;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using Microsoft.UI;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Osmium.Core.Interop;
using Osmium.Core.Models;
using Osmium.Core.Network;
using Windows.ApplicationModel.DataTransfer;
using Windows.Graphics;
using Windows.Storage;
using Windows.System;
using Windows.UI;

namespace Osmium.App.Views;

public sealed class FileEntryItem : INotifyPropertyChanged, ISortableFileEntry
{
    private bool _isSelected;

    public string Name { get; init; } = string.Empty;
    public string FullPath { get; init; } = string.Empty;
    public bool IsDirectory { get; init; }
    public bool IsDrive { get; init; }
    public string SpecialKind { get; init; } = string.Empty;
    public long SizeBytes { get; init; }
    public long ModifiedUtcMs { get; init; }
    public string TypeLabel { get; init; } = string.Empty;

    public bool CanSelect => !IsDrive;

    public bool IsSelected
    {
        get => _isSelected;
        set
        {
            if (_isSelected != value)
            {
                _isSelected = value;
                OnPropertyChanged();
            }
        }
    }

    public string ModifiedDisplay
    {
        get
        {
            if (ModifiedUtcMs <= 0) return "--";
            var dt = DateTimeOffset.FromUnixTimeMilliseconds(ModifiedUtcMs).ToLocalTime();
            return dt.ToString("yyyy/MM/dd HH:mm");
        }
    }

    public string SizeDisplay => (IsDirectory || IsDrive || SizeBytes < 0)
        ? "--"
        : FileTransferWindow.FormatBytes(SizeBytes);

    public string IconGlyph => SpecialKind switch
    {
        "drive" => "\uEDA2",
        "documents" => "\uE8A5",
        "desktop" => "\uE7F4",
        "pictures" => "\uEB9F",
        "videos" => "\uE714",
        "music" => "\uE8D6",
        "downloads" => "\uE896",
        _ => IsDirectory ? "\uE8B7" : "\uE8A5"
    };

    public SolidColorBrush IconBrush => SpecialKind switch
    {
        "drive" => new SolidColorBrush(Color.FromArgb(255, 100, 116, 139)),
        "documents" => new SolidColorBrush(Color.FromArgb(255, 71, 85, 105)),
        "desktop" => new SolidColorBrush(Color.FromArgb(255, 14, 165, 233)),
        "pictures" => new SolidColorBrush(Color.FromArgb(255, 37, 99, 235)),
        "videos" => new SolidColorBrush(Color.FromArgb(255, 99, 102, 241)),
        "music" => new SolidColorBrush(Color.FromArgb(255, 239, 68, 68)),
        "downloads" => new SolidColorBrush(Color.FromArgb(255, 16, 185, 129)),
        _ => IsDirectory
            ? new SolidColorBrush(Color.FromArgb(255, 234, 179, 8))
            : new SolidColorBrush(Color.FromArgb(255, 100, 116, 139))
    };

    public event PropertyChangedEventHandler? PropertyChanged;

    private void OnPropertyChanged([CallerMemberName] string? name = null) =>
        PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(name));
}

public sealed class TransferQueueItem : INotifyPropertyChanged
{
    public string GroupId { get; }
    private DirectTransferSnapshot _snap;

    public TransferQueueItem(DirectTransferSnapshot snap)
    {
        GroupId = snap.GroupId;
        _snap = snap;
    }

    public DirectTransferSnapshot Snapshot => _snap;

    public void Update(DirectTransferSnapshot snap)
    {
        _snap = snap;
        OnPropertyChanged(string.Empty);
    }

    public string DisplayName => _snap.DisplayName;
    public bool IsOutgoing => _snap.IsOutgoing;
    public string DirectionBadge => _snap.IsOutgoing ? "↑" : "↓";
    public SolidColorBrush DirectionBrush => _snap.IsOutgoing
        ? new SolidColorBrush(Color.FromArgb(255, 37, 99, 235))
        : new SolidColorBrush(Color.FromArgb(255, 22, 163, 74));

    public double ProgressPercent => _snap.TotalBytes <= 0
        ? (_snap.Status == DirectTransferStatus.Completed ? 100 : 0)
        : Math.Clamp(_snap.TransferredBytes * 100.0 / _snap.TotalBytes, 0, 100);

    public string StatusText => _snap.Status switch
    {
        DirectTransferStatus.Completed => "已完成",
        DirectTransferStatus.Paused => $"已暂停 · {ProgressPercent:F0}%",
        DirectTransferStatus.Cancelled => "已取消",
        DirectTransferStatus.Failed => string.IsNullOrWhiteSpace(_snap.ErrorMessage) ? "传输失败" : $"失败: {_snap.ErrorMessage}",
        DirectTransferStatus.Rejected => "对方已拒绝",
        _ => _snap.SpeedBytesPerSec > 0
            ? $"{ProgressPercent:F0}% · {FileTransferWindow.FormatBytes((long)_snap.SpeedBytesPerSec)}/s · {Math.Max(1, _snap.ActiveThreads)}线程"
            : $"{ProgressPercent:F0}% · 准备中..."
    };

    public string SizeText => _snap.TotalBytes > 0
        ? FileTransferWindow.FormatBytes(_snap.TotalBytes)
        : "--";

    public string SourcePathDisplay => string.IsNullOrWhiteSpace(_snap.SourcePath) ? "--" : _snap.SourcePath;
    public string TargetPathDisplay => string.IsNullOrWhiteSpace(_snap.TargetPath)
        ? (string.IsNullOrWhiteSpace(_snap.SavedPath) ? "--" : _snap.SavedPath)
        : _snap.TargetPath;

    public string SavedPath => _snap.SavedPath ?? _snap.TargetPath ?? string.Empty;

    public Visibility PauseResumeVisibility =>
        _snap.Status is DirectTransferStatus.Transferring or DirectTransferStatus.Paused or DirectTransferStatus.Queued
            ? Visibility.Visible
            : Visibility.Collapsed;

    public string PauseResumeGlyph => _snap.Status == DirectTransferStatus.Paused ? "\uE768" : "\uE769";
    public string PauseResumeTooltip => _snap.Status == DirectTransferStatus.Paused ? "继续" : "暂停";

    public Visibility CancelVisibility =>
        _snap.Status is DirectTransferStatus.Transferring or DirectTransferStatus.Paused or DirectTransferStatus.Queued
            ? Visibility.Visible
            : Visibility.Collapsed;

    public Visibility OpenFolderVisibility =>
        !_snap.IsOutgoing && _snap.Status == DirectTransferStatus.Completed && !string.IsNullOrWhiteSpace(SavedPath)
            ? Visibility.Visible
            : Visibility.Collapsed;

    public event PropertyChangedEventHandler? PropertyChanged;

    private void OnPropertyChanged([CallerMemberName] string? name = null) =>
        PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(name));
}

public sealed partial class FileTransferWindow : Window
{
    private const string ThisPcLabel = "此电脑";

    private readonly RemoteSessionLaunchArgs? _standaloneArgs;
    private readonly bool _ownsChannel;
    private readonly string _targetDeviceId;
    private readonly string _remoteName;

    private AuxTransferChannel? _auxChannel;
    private IntPtr _standaloneClientHandle = IntPtr.Zero;
    private OsmiumClientEndedDelegate? _endedDelegate;
    private OsmiumAuxDataDelegate? _auxDataDelegate;
    private OsmiumClientStatusJsonDelegate? _statusJsonDelegate;
    private bool _closed;
    private bool _replacedByNewSession;
    private bool _standaloneDisconnected;
    private bool _reconnectingStandalone;
    private CancellationTokenSource? _reconnectCts;

    private FileSortState _localSort = FileSortState.Default;
    private FileSortState _remoteSort = FileSortState.Default;

    [DllImport("user32.dll")]
    private static extern uint GetDpiForWindow(IntPtr hwnd);

    internal void MarkReplacedByNewSession() => _replacedByNewSession = true;

    private readonly ObservableCollection<FileEntryItem> _localEntries = [];
    private readonly ObservableCollection<FileEntryItem> _remoteEntries = [];
    private readonly ObservableCollection<TransferQueueItem> _queueItems = [];
    private readonly Dictionary<string, TransferQueueItem> _queueMap = new(StringComparer.Ordinal);
    private readonly Dictionary<string, string> _pendingAutoOpenGroups = new(StringComparer.Ordinal);

    private readonly Stack<string> _localHistory = new();
    private readonly Stack<string> _remoteHistory = new();
    private string _localCurrentPath = string.Empty;
    private string _localParentPath = string.Empty;
    private string _remoteCurrentPath = string.Empty;
    private string _remoteParentPath = string.Empty;
    private bool _suppressLocalComboEvent;
    private bool _suppressRemoteComboEvent;
    // 0 = Auto scenario-aware, 1 = Force FullSpeed, 2 = Force YieldForRemoteControl
    private int _profileOverrideMode;
    private readonly List<string>? _initialSendPaths;

    public static FileTransferWindow CreateStandalone(
        RemoteSessionLaunchArgs args,
        IReadOnlyList<string>? initialSendPaths = null) =>
        new(args, attachedChannel: null, args.TargetDeviceId,
            string.IsNullOrWhiteSpace(args.TargetDeviceName) ? args.HostName : args.TargetDeviceName,
            initialSendPaths);

    public static FileTransferWindow CreateAttached(AuxTransferChannel channel, string targetDeviceId, string remoteName) =>
        new(standaloneArgs: null, attachedChannel: channel, targetDeviceId, remoteName, initialSendPaths: null);

    private FileTransferWindow(
        RemoteSessionLaunchArgs? standaloneArgs,
        AuxTransferChannel? attachedChannel,
        string targetDeviceId,
        string remoteName,
        IReadOnlyList<string>? initialSendPaths)
    {
        _standaloneArgs = standaloneArgs;
        _ownsChannel = standaloneArgs != null;
        _targetDeviceId = targetDeviceId;
        _remoteName = string.IsNullOrWhiteSpace(remoteName) ? DeviceIdentity.FormatDeviceId(targetDeviceId) : remoteName;
        _initialSendPaths = initialSendPaths != null && initialSendPaths.Count > 0
            ? new List<string>(initialSendPaths)
            : null;

        _profileOverrideMode = Math.Clamp(App.Engine.SettingsService.Settings.FileTransferBandwidthProfileMode, 0, 2);
        InitializeComponent();
        ExtendsContentIntoTitleBar = true;
        SetTitleBar(AppTitleBar);
        ConfigureWindow();

        LocalHostNameText.Text = Environment.MachineName;
        RemoteHostNameText.Text = _remoteName;
        LocalFileList.ItemsSource = _localEntries;
        RemoteFileList.ItemsSource = _remoteEntries;
        TransferQueueList.ItemsSource = _queueItems;

        if (_ownsChannel)
        {
            App.Engine.Coordinator.FileTransferClientSessionEnded += OnCoordinatorFileSessionEnded;
            StartStandaloneClient();
        }
        else if (attachedChannel != null)
        {
            AttachChannel(attachedChannel);
        }

        UpdateSortHeaderIndicators(isLocal: true);
        UpdateSortHeaderIndicators(isLocal: false);

        Closed += OnWindowClosed;

        var savedSettings = App.Engine.SettingsService.Settings;
        string initialLocal = savedSettings.LastLocalFileTransferPath?.Trim() ?? string.Empty;
        if (!string.IsNullOrEmpty(initialLocal) && !Directory.Exists(initialLocal))
        {
            initialLocal = string.Empty;
        }
        NavigateLocal(initialLocal, recordHistory: false, persistPath: false);

        string remoteKey = NormalizeDeviceKey(_targetDeviceId);
        string initialRemote = string.Empty;
        if (!string.IsNullOrEmpty(remoteKey) &&
            savedSettings.LastRemoteFileTransferPaths != null &&
            savedSettings.LastRemoteFileTransferPaths.TryGetValue(remoteKey, out string? savedRemote) &&
            !string.IsNullOrWhiteSpace(savedRemote))
        {
            initialRemote = savedRemote.Trim();
        }
        _ = NavigateRemoteAsync(initialRemote, recordHistory: false, fallbackToRootOnFailure: !string.IsNullOrEmpty(initialRemote), persistPath: false);
    }

    private void ConfigureWindow()
    {
        try
        {
            IntPtr hwnd = WinRT.Interop.WindowNative.GetWindowHandle(this);
            Microsoft.UI.WindowId winId = Win32Interop.GetWindowIdFromWindow(hwnd);
            AppWindow appWin = AppWindow.GetFromWindowId(winId);
            appWin.Title = $"文件传输 - {_remoteName}";

            // AppWindow.Resize/MoveAndResize take physical pixels, NOT logical DIPs!
            // Scale target 1280x800 logical DIPs by the monitor's DPI so 200%/250% HiDPI displays
            // never open a tiny window that crushes both file lists to 0px height.
            uint dpi = 96;
            try
            {
                uint queried = GetDpiForWindow(hwnd);
                if (queried >= 96) dpi = queried;
            }
            catch
            {
            }

            DisplayArea? displayArea = DisplayArea.GetFromWindowId(winId, DisplayAreaFallback.Primary);
            RectInt32 work = displayArea?.WorkArea ?? new RectInt32(0, 0, 1920, 1040);
            WindowPixelRect bounds = FileBrowserWindowSizing.ComputeInitialBounds(
                dpi, work.X, work.Y, work.Width, work.Height);
            appWin.MoveAndResize(new RectInt32(bounds.X, bounds.Y, bounds.Width, bounds.Height));

            string iconPath = Path.Combine(AppContext.BaseDirectory, "Assets", "osmium.ico");
            if (File.Exists(iconPath)) appWin.SetIcon(iconPath);

            if (appWin.Presenter is OverlappedPresenter presenter)
            {
                presenter.IsResizable = true;
                presenter.IsMaximizable = true;
                presenter.IsMinimizable = true;
            }
        }
        catch
        {
        }
    }

    private void StartStandaloneClient()
    {
        if (_standaloneArgs == null) return;

        bool reliableUnderlying = _standaloneArgs.TransportRoute == 4 || _standaloneArgs.KcpEnabled;
        var channel = new AuxTransferChannel(
            isController: true,
            sendRaw: (data, len) =>
            {
                IntPtr h = _standaloneClientHandle;
                if (h == IntPtr.Zero || _closed) return false;
                return NativeMethods.Osmium_ClientSendAuxData(h, data, len) != 0;
            },
            log: App.Engine.Logging,
            reliableUnderlyingTransport: reliableUnderlying);

        channel.ValidateIncomingTransfer = (type, totalBytes) =>
        {
            if (type == AuxTransferType.FileControl)
            {
                return totalBytes <= 8L * 1024 * 1024
                    ? AuxTransferRejectReason.None
                    : AuxTransferRejectReason.TooLarge;
            }

            if (type is AuxTransferType.FileSegment or AuxTransferType.FileBatch)
            {
                return AuxTransferRejectReason.None;
            }

            return AuxTransferRejectReason.Disabled;
        };

        channel.DirectDownloadDirectory = App.Engine.SettingsService.Settings.ResolveFileReceiveDirectory();

        channel.EnableFileBrowserHost(
            allowFileTransfer: () => true,
            getMaxBytes: () => 0L);

        _auxDataDelegate = (ptr, len) =>
        {
            if (ptr == IntPtr.Zero || len <= 0 || _closed) return;
            byte[] buf = new byte[len];
            Marshal.Copy(ptr, buf, 0, len);
            _auxChannel?.HandleIncomingPacket(buf);
        };

        _endedDelegate = (_, msg) =>
        {
            DispatcherQueue.TryEnqueue(() => HandleStandaloneDisconnected(msg));
        };

        _statusJsonDelegate = _ => { };

        var callbacks = new OsmiumClientCallbacks
        {
            OnStarted = IntPtr.Zero,
            OnStatsUpdated = IntPtr.Zero,
            OnEnded = Marshal.GetFunctionPointerForDelegate(_endedDelegate),
            OnLog = IntPtr.Zero,
            OnStatusJson = Marshal.GetFunctionPointerForDelegate(_statusJsonDelegate),
            OnAuxData = Marshal.GetFunctionPointerForDelegate(_auxDataDelegate)
        };

        int ok = NativeMethods.Osmium_StartClientAuxOnly(_standaloneArgs.Transport, in callbacks, out IntPtr handle);
        if (ok == 0 || handle == IntPtr.Zero)
        {
            channel.Dispose();
            HandleStandaloneDisconnected("通道初始化失败");
            return;
        }

        _standaloneClientHandle = handle;
        ConnectionStatusBadge.Text = $"· 已连接 ({_standaloneArgs.ActiveEndpoint})";
        var ftSettings = App.Engine.SettingsService.Settings;
        channel.ConfigureTransferTuning(
            threadsOverride: ftSettings.FileTransferThreads,
            bufferSizeKb: ftSettings.FileTransferBufferSizeKb,
            windowScaleMode: ftSettings.FileTransferWindowScale,
            multiThreadMinMb: ftSettings.FileTransferMultiThreadMinMb);
        AttachChannel(channel);

        var s = App.Engine.SettingsService.Settings;
        channel.SendFeatureConfig(new AuxFeatureConfig(
            SharedClipboardEnabled: false,
            FileTransferEnabled: true,
            FileTransferDirection: FileTransferDirection.Bidirectional,
            MaxFileTransferMb: 0,
            MaxClipboardMb: Math.Clamp(s.SharedClipboardMaxSizeMb, 1, 64)));

        _ = App.Engine.Coordinator.ConfirmClientSessionAsync(_standaloneArgs.SessionId);
        // Retry confirmation a few times in case signaling WebSocket was briefly reconnecting
        // (matching RemoteSessionWindow so Host's mutual confirmation watchdog never tears down
        // a live standalone Tailscale/P2P file transfer).
        string confirmSid = _standaloneArgs.SessionId;
        _ = Task.Run(async () =>
        {
            for (int attempt = 0; attempt < 5 && !_closed; attempt++)
            {
                try
                {
                    await Task.Delay(2000);
                    if (_closed) break;
                    await App.Engine.Coordinator.ConfirmClientSessionAsync(confirmSid);
                }
                catch
                {
                }
            }
        });

        if (_initialSendPaths != null && _initialSendPaths.Count > 0)
        {
            var toSend = _initialSendPaths.ToList();
            _ = Task.Run(async () =>
            {
                try
                {
                    await Task.Delay(350);
                    if (_closed || _auxChannel == null) return;
                    string? destDir = await _auxChannel.RequestRemoteDefaultDirAsync();
                    if (_closed || _auxChannel == null) return;
                    await _auxChannel.StartDirectTransferAsync(
                        toSend,
                        maxTotalBytes: 0,
                        threadCount: _auxChannel.RecommendedThreadCount,
                        targetDirectory: destDir);
                }
                catch (Exception ex)
                {
                    App.Engine.Logging.Warn($"Auto-send initial files failed: {ex.Message}");
                }
            });
        }
    }

    public string TargetDeviceId => DeviceIdentity.NormalizeDeviceId(_targetDeviceId);

    public void QueueAutoSendPaths(IReadOnlyList<string> paths)
    {
        if (_closed || paths == null || paths.Count == 0) return;
        var toSend = paths.Where(p => !string.IsNullOrWhiteSpace(p) && (File.Exists(p) || Directory.Exists(p))).ToList();
        if (toSend.Count == 0) return;

        _ = Task.Run(async () =>
        {
            try
            {
                var ch = _auxChannel;
                if (ch == null || _closed) return;
                string? destDir = !string.IsNullOrWhiteSpace(_remoteCurrentPath)
                    ? _remoteCurrentPath
                    : await ch.RequestRemoteDefaultDirAsync();
                if (_closed || _auxChannel == null) return;
                await ch.StartDirectTransferAsync(
                    toSend,
                    maxTotalBytes: 0,
                    threadCount: ch.RecommendedThreadCount,
                    targetDirectory: destDir);
            }
            catch (Exception ex)
            {
                App.Engine.Logging.Warn($"QueueAutoSendPaths failed: {ex.Message}");
            }
        });
    }

    private void AttachChannel(AuxTransferChannel channel)
    {
        _auxChannel = channel;
        _auxChannel.DirectTransferUpdated += OnDirectTransferUpdated;
        AuxTransferChannel.RemoteVideoSessionStateChanged += OnRemoteVideoSessionStateChanged;
        ApplyScenarioBandwidthProfile();

        // Populate any already-active transfers when opened from an existing remote session
        foreach (var snap in _auxChannel.GetDirectTransfersSnapshot())
        {
            UpsertTransferRow(snap);
        }
    }

    private void OnRemoteVideoSessionStateChanged(bool remoteActive)
    {
        if (_closed) return;
        DispatcherQueue.TryEnqueue(ApplyScenarioBandwidthProfile);
    }

    private void TransferProfileBtn_Click(object sender, RoutedEventArgs e)
    {
        _profileOverrideMode = (_profileOverrideMode + 1) % 3;
        App.Engine.SettingsService.Settings.FileTransferBandwidthProfileMode = _profileOverrideMode;
        App.Engine.SettingsService.SaveSettings();
        ApplyScenarioBandwidthProfile();
    }

    private void ApplyScenarioBandwidthProfile()
    {
        if (_auxChannel == null || _closed) return;

        // Only yield bandwidth when sharing the channel with an active remote desktop session;
        // standalone file transfer windows always run at full link speed in auto mode.
        bool remoteActive = !_ownsChannel;
        FileTransferBandwidthProfile targetProfile = _profileOverrideMode switch
        {
            1 => FileTransferBandwidthProfile.StandaloneFullSpeed,
            2 => FileTransferBandwidthProfile.YieldForRemoteControl,
            _ => remoteActive
                ? FileTransferBandwidthProfile.YieldForRemoteControl
                : FileTransferBandwidthProfile.StandaloneFullSpeed
        };

        _auxChannel.SetBandwidthProfile(targetProfile, notifyPeer: true);

        bool isFull = targetProfile == FileTransferBandwidthProfile.StandaloneFullSpeed;
        string modePrefix = _profileOverrideMode switch
        {
            1 => "强制",
            2 => "手动",
            _ => "自动"
        };
        TransferProfileText.Text = isFull
            ? $"⚡ {modePrefix}满速 · {_auxChannel.RecommendedThreadCount}并发"
            : $"🛡 {modePrefix}避让 · {_auxChannel.RecommendedThreadCount}并发";
        TransferProfileText.Foreground = new SolidColorBrush(isFull
            ? Color.FromArgb(255, 22, 163, 74)
            : Color.FromArgb(255, 217, 119, 6));
        TransferProfileBtn.Background = new SolidColorBrush(isFull
            ? Color.FromArgb(31, 34, 197, 94)
            : Color.FromArgb(31, 245, 158, 11));
        TransferProfileBtn.BorderBrush = new SolidColorBrush(isFull
            ? Color.FromArgb(85, 34, 197, 94)
            : Color.FromArgb(85, 245, 158, 11));
    }

    private void OnWindowClosed(object sender, WindowEventArgs args)
    {
        _closed = true;
        if (!_replacedByNewSession)
        {
            try { _reconnectCts?.Cancel(); } catch { }
        }
        App.Engine.Coordinator.FileTransferClientSessionEnded -= OnCoordinatorFileSessionEnded;
        AuxTransferChannel.RemoteVideoSessionStateChanged -= OnRemoteVideoSessionStateChanged;
        if (_auxChannel != null)
        {
            _auxChannel.DirectTransferUpdated -= OnDirectTransferUpdated;
            if (_ownsChannel)
            {
                _auxChannel.Dispose();
            }
            _auxChannel = null;
        }

        if (_standaloneClientHandle != IntPtr.Zero)
        {
            IntPtr h = _standaloneClientHandle;
            _standaloneClientHandle = IntPtr.Zero;
            _ = Task.Run(() => NativeMethods.Osmium_StopClientEmbedded(h));
        }
    }

    private void OnCoordinatorFileSessionEnded(string sessionId, string reason)
    {
        if (_closed || !_ownsChannel || _standaloneArgs == null) return;
        if (!string.Equals(sessionId, _standaloneArgs.SessionId, StringComparison.Ordinal)) return;
        DispatcherQueue.TryEnqueue(() => HandleStandaloneDisconnected(reason));
    }

    private void HandleStandaloneDisconnected(string? msg)
    {
        if (_closed) return;
        _standaloneDisconnected = true;
        string display = string.IsNullOrWhiteSpace(msg) ? "被控端已断开连接" : msg;
        ConnectionStatusBadge.Text = $"· 已断开 ({display})";
        RemoteLoadingPanel.Visibility = Visibility.Collapsed;
        RemoteErrorText.Text = $"文件传输通道已断开：{display}";
        RemoteReconnectBtn.Visibility = _ownsChannel && _standaloneArgs != null
            ? Visibility.Visible
            : Visibility.Collapsed;
        RemoteReconnectBtn.IsEnabled = true;
        RemoteErrorPanel.Visibility = Visibility.Visible;
    }

    private async void RemoteReconnectBtn_Click(object sender, RoutedEventArgs e)
    {
        if (_closed || _reconnectingStandalone || !_ownsChannel || _standaloneArgs == null || App.CurrentApp == null)
        {
            return;
        }

        _reconnectingStandalone = true;
        RemoteReconnectBtn.IsEnabled = false;
        RemoteErrorPanel.Visibility = Visibility.Collapsed;
        RemoteLoadingPanel.Visibility = Visibility.Visible;
        ConnectionStatusBadge.Text = "· 正在重新连接...";

        _reconnectCts?.Cancel();
        _reconnectCts?.Dispose();
        var cts = new CancellationTokenSource();
        _reconnectCts = cts;

        try
        {
            var (ok, errMsg) = await App.CurrentApp.ReconnectFromLaunchArgsAsync(_standaloneArgs, cts.Token);
            if (!_closed && !ok)
            {
                RemoteLoadingPanel.Visibility = Visibility.Collapsed;
                ConnectionStatusBadge.Text = "· 重连失败";
                RemoteErrorText.Text = string.IsNullOrWhiteSpace(errMsg) ? "重新连接失败，请重试" : errMsg;
                RemoteReconnectBtn.Visibility = Visibility.Visible;
                RemoteReconnectBtn.IsEnabled = true;
                RemoteErrorPanel.Visibility = Visibility.Visible;
            }
        }
        catch (OperationCanceledException)
        {
        }
        catch (Exception ex)
        {
            if (!_closed)
            {
                RemoteLoadingPanel.Visibility = Visibility.Collapsed;
                ConnectionStatusBadge.Text = "· 重连失败";
                RemoteErrorText.Text = $"重新连接失败：{ex.Message}";
                RemoteReconnectBtn.Visibility = Visibility.Visible;
                RemoteReconnectBtn.IsEnabled = true;
                RemoteErrorPanel.Visibility = Visibility.Visible;
            }
        }
        finally
        {
            _reconnectingStandalone = false;
        }
    }

    // ─── Column Sorting (Windows File Explorer Style) ─────────────────────

    private static FileSortColumn ParseSortColumnTag(object? tag) => (tag as string) switch
    {
        "Modified" => FileSortColumn.Modified,
        "Type" => FileSortColumn.Type,
        "Size" => FileSortColumn.Size,
        _ => FileSortColumn.Name
    };

    private void LocalSortHeader_Click(object sender, RoutedEventArgs e)
    {
        if (sender is not FrameworkElement fe) return;
        _localSort = _localSort.Toggle(ParseSortColumnTag(fe.Tag));
        ApplySortInPlace(_localEntries, _localSort);
        UpdateSortHeaderIndicators(isLocal: true);
    }

    private void RemoteSortHeader_Click(object sender, RoutedEventArgs e)
    {
        if (sender is not FrameworkElement fe) return;
        _remoteSort = _remoteSort.Toggle(ParseSortColumnTag(fe.Tag));
        ApplySortInPlace(_remoteEntries, _remoteSort);
        UpdateSortHeaderIndicators(isLocal: false);
    }

    private static void ApplySortInPlace(ObservableCollection<FileEntryItem> collection, FileSortState sortState)
    {
        if (collection.Count <= 1) return;
        var sorted = FileBrowserSorter.Sort(collection, sortState);
        collection.Clear();
        foreach (var item in sorted)
        {
            collection.Add(item);
        }
    }

    private void UpdateSortHeaderIndicators(bool isLocal)
    {
        FileSortState state = isLocal ? _localSort : _remoteSort;
        string arrow = state.Ascending ? "▲" : "▼";

        var pairs = isLocal
            ? new (FileSortColumn Col, TextBlock Label, TextBlock Arrow)[]
            {
                (FileSortColumn.Name, LocalSortNameText, LocalSortNameArrow),
                (FileSortColumn.Modified, LocalSortModifiedText, LocalSortModifiedArrow),
                (FileSortColumn.Type, LocalSortTypeText, LocalSortTypeArrow),
                (FileSortColumn.Size, LocalSortSizeText, LocalSortSizeArrow)
            }
            : new (FileSortColumn Col, TextBlock Label, TextBlock Arrow)[]
            {
                (FileSortColumn.Name, RemoteSortNameText, RemoteSortNameArrow),
                (FileSortColumn.Modified, RemoteSortModifiedText, RemoteSortModifiedArrow),
                (FileSortColumn.Type, RemoteSortTypeText, RemoteSortTypeArrow),
                (FileSortColumn.Size, RemoteSortSizeText, RemoteSortSizeArrow)
            };

        var primaryBrush = Application.Current.Resources.TryGetValue("TextFillColorPrimaryBrush", out object? pb)
            ? pb as Brush
            : null;
        var secondaryBrush = Application.Current.Resources.TryGetValue("TextFillColorSecondaryBrush", out object? sb)
            ? sb as Brush
            : null;

        foreach (var (col, label, arrowBlock) in pairs)
        {
            bool active = col == state.Column;
            arrowBlock.Text = active ? arrow : string.Empty;
            label.FontWeight = active ? Microsoft.UI.Text.FontWeights.SemiBold : Microsoft.UI.Text.FontWeights.Normal;
            if (active && primaryBrush != null) label.Foreground = primaryBrush;
            else if (!active && secondaryBrush != null) label.Foreground = secondaryBrush;
        }
    }

    // ─── Local File Browser ───────────────────────────────────────────────

    private void NavigateLocal(string path, bool recordHistory, bool persistPath = true)
    {
        var result = AuxTransferChannel.BrowseLocalPath(path);
        if (!result.Ok)
        {
            if (!string.IsNullOrEmpty(path))
            {
                NavigateLocal(string.Empty, recordHistory: false, persistPath: persistPath);
            }
            return;
        }

        if (recordHistory && !string.Equals(_localCurrentPath, result.CurrentPath, StringComparison.OrdinalIgnoreCase))
        {
            _localHistory.Push(_localCurrentPath);
        }

        _localCurrentPath = result.CurrentPath;
        _localParentPath = result.ParentPath;
        LocalBackBtn.IsEnabled = _localHistory.Count > 0;
        LocalUpBtn.IsEnabled = !string.IsNullOrEmpty(_localCurrentPath);
        LocalNewFolderBtn.IsEnabled = !string.IsNullOrEmpty(_localCurrentPath);

        UpdatePathCombo(LocalPathCombo, _localCurrentPath, result.Entries, ref _suppressLocalComboEvent);

        var sortedLocal = FileBrowserSorter.Sort(result.Entries.Select(ToEntryItem), _localSort);
        _localEntries.Clear();
        foreach (var item in sortedLocal)
        {
            _localEntries.Add(item);
        }

        LocalSelectAllCheck.IsChecked = false;
        UpdateSendButtonsState();

        if (persistPath)
        {
            PersistLastLocalPath(_localCurrentPath);
        }
    }

    private void LocalBackBtn_Click(object sender, RoutedEventArgs e)
    {
        if (_localHistory.Count == 0) return;
        NavigateLocal(_localHistory.Pop(), recordHistory: false);
    }

    private void LocalUpBtn_Click(object sender, RoutedEventArgs e)
    {
        if (string.IsNullOrEmpty(_localCurrentPath)) return;
        NavigateLocal(_localParentPath, recordHistory: true);
    }

    private void LocalRefreshBtn_Click(object sender, RoutedEventArgs e) =>
        NavigateLocal(_localCurrentPath, recordHistory: false);

    private async void LocalNewFolderBtn_Click(object sender, RoutedEventArgs e)
    {
        if (string.IsNullOrEmpty(_localCurrentPath)) return;
        string? name = await PromptNewFolderNameAsync("新建本地文件夹");
        if (string.IsNullOrWhiteSpace(name)) return;
        var res = AuxTransferChannel.CreateLocalFolder(_localCurrentPath, name);
        if (res.Ok) NavigateLocal(_localCurrentPath, recordHistory: false);
    }

    private void LocalPathCombo_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (_suppressLocalComboEvent) return;
        if (LocalPathCombo.SelectedItem is string s)
        {
            NavigateLocal(s == ThisPcLabel ? string.Empty : s, recordHistory: true);
        }
    }

    private void LocalPathCombo_TextSubmitted(ComboBox sender, ComboBoxTextSubmittedEventArgs args)
    {
        args.Handled = true;
        string text = args.Text?.Trim() ?? string.Empty;
        NavigateLocal(text == ThisPcLabel ? string.Empty : text, recordHistory: true);
    }

    private void LocalSelectAllCheck_Click(object sender, RoutedEventArgs e)
    {
        bool check = LocalSelectAllCheck.IsChecked == true;
        foreach (var item in _localEntries)
        {
            if (item.CanSelect) item.IsSelected = check;
        }
        UpdateSendButtonsState();
    }

    private void LocalRowCheck_Click(object sender, RoutedEventArgs e) => UpdateSendButtonsState();

    private void LocalFileList_DoubleTapped(object sender, DoubleTappedRoutedEventArgs e)
    {
        if (IsDescendantOfCheckBox(e.OriginalSource)) return;
        if (FindClickedEntry(e.OriginalSource) is FileEntryItem item)
        {
            OpenOrEnterLocalEntry(item);
        }
    }

    private void LocalFileList_KeyDown(object sender, KeyRoutedEventArgs e)
    {
        if (e.Key == VirtualKey.Enter && LocalFileList.SelectedItem is FileEntryItem item)
        {
            e.Handled = true;
            OpenOrEnterLocalEntry(item);
        }
    }

    private void OpenOrEnterLocalEntry(FileEntryItem item)
    {
        if (item.IsDirectory || item.IsDrive)
        {
            NavigateLocal(item.FullPath, recordHistory: true);
        }
        else if (!string.IsNullOrWhiteSpace(item.FullPath))
        {
            OpenLocalFileInShell(item.FullPath);
        }
    }

    // ─── Remote File Browser ──────────────────────────────────────────────

    private async Task NavigateRemoteAsync(
        string path,
        bool recordHistory,
        bool fallbackToRootOnFailure = false,
        bool persistPath = true)
    {
        if (_auxChannel == null || _closed) return;

        RemoteLoadingPanel.Visibility = Visibility.Visible;
        RemoteErrorPanel.Visibility = Visibility.Collapsed;

        var result = await _auxChannel.RequestRemoteListAsync(path);
        if (_closed) return;

        RemoteLoadingPanel.Visibility = Visibility.Collapsed;

        if (!result.Ok)
        {
            if (fallbackToRootOnFailure && !string.IsNullOrEmpty(path))
            {
                PersistLastRemotePath(string.Empty);
                await NavigateRemoteAsync(string.Empty, recordHistory: false, fallbackToRootOnFailure: false, persistPath: false);
                return;
            }

            RemoteErrorText.Text = string.IsNullOrWhiteSpace(result.Error) ? "无法读取远程目录" : result.Error;
            RemoteReconnectBtn.Visibility = _ownsChannel && _standaloneArgs != null
                ? Visibility.Visible
                : Visibility.Collapsed;
            RemoteReconnectBtn.IsEnabled = true;
            RemoteErrorPanel.Visibility = Visibility.Visible;
            return;
        }

        if (!string.IsNullOrWhiteSpace(result.HostName) && string.IsNullOrWhiteSpace(_remoteName))
        {
            RemoteHostNameText.Text = result.HostName;
        }

        if (recordHistory && !string.Equals(_remoteCurrentPath, result.CurrentPath, StringComparison.OrdinalIgnoreCase))
        {
            _remoteHistory.Push(_remoteCurrentPath);
        }

        _remoteCurrentPath = result.CurrentPath;
        _remoteParentPath = result.ParentPath;
        RemoteBackBtn.IsEnabled = _remoteHistory.Count > 0;
        RemoteUpBtn.IsEnabled = !string.IsNullOrEmpty(_remoteCurrentPath);
        RemoteNewFolderBtn.IsEnabled = !string.IsNullOrEmpty(_remoteCurrentPath);

        UpdatePathCombo(RemotePathCombo, _remoteCurrentPath, result.Entries, ref _suppressRemoteComboEvent);

        var sortedRemote = FileBrowserSorter.Sort(result.Entries.Select(ToEntryItem), _remoteSort);
        _remoteEntries.Clear();
        foreach (var item in sortedRemote)
        {
            _remoteEntries.Add(item);
        }

        RemoteSelectAllCheck.IsChecked = false;
        UpdateSendButtonsState();

        if (persistPath)
        {
            PersistLastRemotePath(_remoteCurrentPath);
        }
    }

    private void RemoteBackBtn_Click(object sender, RoutedEventArgs e)
    {
        if (_remoteHistory.Count == 0) return;
        _ = NavigateRemoteAsync(_remoteHistory.Pop(), recordHistory: false);
    }

    private void RemoteUpBtn_Click(object sender, RoutedEventArgs e)
    {
        if (string.IsNullOrEmpty(_remoteCurrentPath)) return;
        _ = NavigateRemoteAsync(_remoteParentPath, recordHistory: true);
    }

    private void RemoteRefreshBtn_Click(object sender, RoutedEventArgs e) =>
        _ = NavigateRemoteAsync(_remoteCurrentPath, recordHistory: false);

    private async void RemoteNewFolderBtn_Click(object sender, RoutedEventArgs e)
    {
        if (_auxChannel == null || string.IsNullOrEmpty(_remoteCurrentPath)) return;
        string? name = await PromptNewFolderNameAsync("新建远程文件夹");
        if (string.IsNullOrWhiteSpace(name)) return;
        var res = await _auxChannel.RequestRemoteMkdirAsync(_remoteCurrentPath, name);
        if (res.Ok)
        {
            await NavigateRemoteAsync(_remoteCurrentPath, recordHistory: false);
        }
    }

    private void RemotePathCombo_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (_suppressRemoteComboEvent) return;
        if (RemotePathCombo.SelectedItem is string s)
        {
            _ = NavigateRemoteAsync(s == ThisPcLabel ? string.Empty : s, recordHistory: true);
        }
    }

    private void RemotePathCombo_TextSubmitted(ComboBox sender, ComboBoxTextSubmittedEventArgs args)
    {
        args.Handled = true;
        string text = args.Text?.Trim() ?? string.Empty;
        _ = NavigateRemoteAsync(text == ThisPcLabel ? string.Empty : text, recordHistory: true);
    }

    private void RemoteSelectAllCheck_Click(object sender, RoutedEventArgs e)
    {
        bool check = RemoteSelectAllCheck.IsChecked == true;
        foreach (var item in _remoteEntries)
        {
            if (item.CanSelect) item.IsSelected = check;
        }
        UpdateSendButtonsState();
    }

    private void RemoteRowCheck_Click(object sender, RoutedEventArgs e) => UpdateSendButtonsState();

    private void RemoteFileList_DoubleTapped(object sender, DoubleTappedRoutedEventArgs e)
    {
        if (IsDescendantOfCheckBox(e.OriginalSource)) return;
        if (FindClickedEntry(e.OriginalSource) is FileEntryItem item)
        {
            OpenOrEnterRemoteEntry(item);
        }
    }

    private void RemoteFileList_KeyDown(object sender, KeyRoutedEventArgs e)
    {
        if (e.Key == VirtualKey.Enter && RemoteFileList.SelectedItem is FileEntryItem item)
        {
            e.Handled = true;
            OpenOrEnterRemoteEntry(item);
        }
    }

    private void OpenOrEnterRemoteEntry(FileEntryItem item)
    {
        if (item.IsDirectory || item.IsDrive)
        {
            _ = NavigateRemoteAsync(item.FullPath, recordHistory: true);
        }
        else if (!string.IsNullOrWhiteSpace(item.FullPath))
        {
            _ = OpenRemoteFileAsync(item);
        }
    }

    private async Task OpenRemoteFileAsync(FileEntryItem item)
    {
        if (_auxChannel == null || _closed) return;
        try
        {
            string devKey = NormalizeDeviceKey(_targetDeviceId);
            if (string.IsNullOrEmpty(devKey)) devKey = "remote";
            string hash = ComputeShortHash(item.FullPath);
            string cacheDir = Path.Combine(Path.GetTempPath(), "Osmium", "RemotePreview", devKey, hash);
            Directory.CreateDirectory(cacheDir);
            string expectedPath = Path.Combine(cacheDir, item.Name);

            // Fast-path: reuse cached file if size matches and timestamp is fresh
            if (File.Exists(expectedPath) && item.SizeBytes >= 0)
            {
                var fi = new FileInfo(expectedPath);
                if (fi.Length == item.SizeBytes &&
                    (item.ModifiedUtcMs <= 0 ||
                     Math.Abs((fi.LastWriteTimeUtc - DateTimeOffset.FromUnixTimeMilliseconds(item.ModifiedUtcMs).UtcDateTime).TotalSeconds) <= 2.0))
                {
                    OpenLocalFileInShell(expectedPath);
                    return;
                }
            }

            var res = await _auxChannel.RequestRemotePullAsync(
                [item.FullPath],
                cacheDir,
                threads: _auxChannel.RecommendedThreadCount);
            if (res.Ok && !string.IsNullOrWhiteSpace(res.GroupId))
            {
                _pendingAutoOpenGroups[res.GroupId] = expectedPath;
            }
        }
        catch (Exception ex)
        {
            App.Engine.Logging.Warn($"OpenRemoteFileAsync failed: {ex.Message}");
        }
    }

    // ─── Send Actions & Drag/Drop ─────────────────────────────────────────

    private async void SendToRemoteBtn_Click(object sender, RoutedEventArgs e)
    {
        if (_auxChannel == null) return;
        var selected = _localEntries.Where(x => x.IsSelected && x.CanSelect).Select(x => x.FullPath).ToList();
        if (selected.Count == 0) return;

        string? destDir = _remoteCurrentPath;
        if (string.IsNullOrWhiteSpace(destDir))
        {
            destDir = await _auxChannel.RequestRemoteDefaultDirAsync();
        }

        int maxMb = App.Engine.SettingsService.Settings.FileTransferMaxSizeMb;
        long maxBytes = maxMb > 0 ? (long)Math.Clamp(maxMb, 1, 65535) * 1024L * 1024L : 0L;
        await _auxChannel.StartDirectTransferAsync(
            selected,
            maxTotalBytes: maxBytes,
            threadCount: _auxChannel.RecommendedThreadCount,
            targetDirectory: destDir);

        foreach (var item in _localEntries) item.IsSelected = false;
        LocalSelectAllCheck.IsChecked = false;
        UpdateSendButtonsState();
    }

    private async void SendToLocalBtn_Click(object sender, RoutedEventArgs e)
    {
        if (_auxChannel == null) return;
        var selected = _remoteEntries.Where(x => x.IsSelected && x.CanSelect).Select(x => x.FullPath).ToList();
        if (selected.Count == 0) return;

        string localDest = string.IsNullOrWhiteSpace(_localCurrentPath)
            ? AuxTransferChannel.GetPreferredDefaultWritableDirectory()
            : _localCurrentPath;

        await _auxChannel.RequestRemotePullAsync(selected, localDest, threads: _auxChannel.RecommendedThreadCount);

        foreach (var item in _remoteEntries) item.IsSelected = false;
        RemoteSelectAllCheck.IsChecked = false;
        UpdateSendButtonsState();
    }

    private void Pane_DragOver(object sender, DragEventArgs e)
    {
        if (e.DataView.Contains(StandardDataFormats.StorageItems))
        {
            e.AcceptedOperation = DataPackageOperation.Copy;
        }
    }

    private async void RemotePane_Drop(object sender, DragEventArgs e)
    {
        if (_auxChannel == null || !e.DataView.Contains(StandardDataFormats.StorageItems)) return;
        var items = await e.DataView.GetStorageItemsAsync();
        var paths = items.Select(i => i.Path).Where(p => !string.IsNullOrWhiteSpace(p)).ToList();
        if (paths.Count == 0) return;

        string? destDir = _remoteCurrentPath;
        if (string.IsNullOrWhiteSpace(destDir))
        {
            destDir = await _auxChannel.RequestRemoteDefaultDirAsync();
        }

        int maxMb = App.Engine.SettingsService.Settings.FileTransferMaxSizeMb;
        long maxBytes = maxMb > 0 ? (long)Math.Clamp(maxMb, 1, 65535) * 1024L * 1024L : 0L;
        await _auxChannel.StartDirectTransferAsync(
            paths,
            maxTotalBytes: maxBytes,
            threadCount: _auxChannel.RecommendedThreadCount,
            targetDirectory: destDir);
    }

    private async void LocalPane_Drop(object sender, DragEventArgs e)
    {
        if (!e.DataView.Contains(StandardDataFormats.StorageItems)) return;
        var items = await e.DataView.GetStorageItemsAsync();
        if (items.FirstOrDefault() is StorageFolder folder && !string.IsNullOrWhiteSpace(folder.Path))
        {
            NavigateLocal(folder.Path, recordHistory: true);
        }
    }

    // ─── Transfer Queue Events & Toolbar ──────────────────────────────────

    private void OnDirectTransferUpdated(DirectTransferSnapshot snap)
    {
        DispatcherQueue.TryEnqueue(() =>
        {
            if (_closed) return;
            bool wasCompleted = _queueMap.TryGetValue(snap.GroupId, out var prev) &&
                                prev.Snapshot.Status == DirectTransferStatus.Completed;
            UpsertTransferRow(snap);

            if (!wasCompleted && snap.Status == DirectTransferStatus.Completed)
            {
                if (_pendingAutoOpenGroups.Remove(snap.GroupId, out string? fallbackPath))
                {
                    string openPath = !string.IsNullOrWhiteSpace(snap.SavedPath) && File.Exists(snap.SavedPath)
                        ? snap.SavedPath
                        : fallbackPath;
                    if (!string.IsNullOrWhiteSpace(openPath) && File.Exists(openPath))
                    {
                        OpenLocalFileInShell(openPath);
                    }
                    return;
                }

                if (snap.IsOutgoing)
                {
                    if (!string.IsNullOrEmpty(_remoteCurrentPath))
                    {
                        _ = NavigateRemoteAsync(_remoteCurrentPath, recordHistory: false, persistPath: false);
                    }
                }
                else
                {
                    if (!string.IsNullOrEmpty(_localCurrentPath))
                    {
                        NavigateLocal(_localCurrentPath, recordHistory: false, persistPath: false);
                    }
                }
            }
            else if (snap.Status is DirectTransferStatus.Failed or DirectTransferStatus.Cancelled or DirectTransferStatus.Rejected)
            {
                _pendingAutoOpenGroups.Remove(snap.GroupId);
            }
        });
    }

    private void UpsertTransferRow(DirectTransferSnapshot snap)
    {
        if (_queueMap.TryGetValue(snap.GroupId, out var row))
        {
            row.Update(snap);
        }
        else
        {
            row = new TransferQueueItem(snap);
            _queueMap[snap.GroupId] = row;
            _queueItems.Insert(0, row);
        }

        EmptyQueueHint.Visibility = _queueItems.Count == 0 ? Visibility.Visible : Visibility.Collapsed;
    }

    private void PauseAllBtn_Click(object sender, RoutedEventArgs e) => _auxChannel?.PauseAllDirectTransfers();
    private void ResumeAllBtn_Click(object sender, RoutedEventArgs e) => _auxChannel?.ResumeAllDirectTransfers();
    private void CancelAllBtn_Click(object sender, RoutedEventArgs e) => _auxChannel?.CancelAllDirectTransfers();

    private void ClearFinishedBtn_Click(object sender, RoutedEventArgs e)
    {
        _auxChannel?.ClearFinishedDirectTransfers();
        for (int i = _queueItems.Count - 1; i >= 0; i--)
        {
            var st = _queueItems[i].Snapshot.Status;
            if (st is DirectTransferStatus.Completed or DirectTransferStatus.Cancelled or DirectTransferStatus.Failed or DirectTransferStatus.Rejected)
            {
                _queueMap.Remove(_queueItems[i].GroupId);
                _queueItems.RemoveAt(i);
            }
        }
        EmptyQueueHint.Visibility = _queueItems.Count == 0 ? Visibility.Visible : Visibility.Collapsed;
    }

    private void RowPauseResume_Click(object sender, RoutedEventArgs e)
    {
        if (sender is FrameworkElement fe && fe.Tag is string gid && _queueMap.TryGetValue(gid, out var row))
        {
            if (row.Snapshot.Status == DirectTransferStatus.Paused)
                _auxChannel?.ResumeDirectTransfer(gid);
            else
                _auxChannel?.PauseDirectTransfer(gid);
        }
    }

    private void RowCancel_Click(object sender, RoutedEventArgs e)
    {
        if (sender is FrameworkElement fe && fe.Tag is string gid)
        {
            _auxChannel?.CancelDirectTransfer(gid);
        }
    }

    private void RowOpenFolder_Click(object sender, RoutedEventArgs e)
    {
        if (sender is not FrameworkElement fe || fe.Tag is not string path || string.IsNullOrWhiteSpace(path))
            return;
        try
        {
            if (File.Exists(path))
            {
                Process.Start(new ProcessStartInfo("explorer.exe", $"/select,\"{path}\"") { UseShellExecute = true });
            }
            else if (Directory.Exists(path))
            {
                Process.Start(new ProcessStartInfo("explorer.exe", $"\"{path}\"") { UseShellExecute = true });
            }
        }
        catch
        {
        }
    }

    // ─── Helpers ──────────────────────────────────────────────────────────

    private void UpdateSendButtonsState()
    {
        SendToRemoteBtn.IsEnabled = _auxChannel != null && _localEntries.Any(x => x.IsSelected && x.CanSelect);
        SendToLocalBtn.IsEnabled = _auxChannel != null && _remoteEntries.Any(x => x.IsSelected && x.CanSelect);
    }

    private static void UpdatePathCombo(ComboBox combo, string currentPath, List<RemoteFsEntry> entries, ref bool suppress)
    {
        suppress = true;
        try
        {
            string display = string.IsNullOrEmpty(currentPath) ? ThisPcLabel : currentPath;
            var items = new List<string> { ThisPcLabel };
            if (!string.IsNullOrEmpty(currentPath) && !items.Contains(currentPath, StringComparer.OrdinalIgnoreCase))
            {
                items.Add(currentPath);
            }

            if (string.IsNullOrEmpty(currentPath))
            {
                foreach (var entry in entries)
                {
                    if (!string.IsNullOrWhiteSpace(entry.FullPath) && !items.Contains(entry.FullPath, StringComparer.OrdinalIgnoreCase))
                    {
                        items.Add(entry.FullPath);
                    }
                }
            }

            combo.ItemsSource = items;
            combo.SelectedItem = display;
            combo.Text = display;
        }
        finally
        {
            suppress = false;
        }
    }

    private static FileEntryItem ToEntryItem(RemoteFsEntry e) => new()
    {
        Name = e.Name,
        FullPath = e.FullPath,
        IsDirectory = e.IsDirectory,
        IsDrive = e.IsDrive,
        SpecialKind = e.SpecialKind,
        SizeBytes = e.SizeBytes,
        ModifiedUtcMs = e.ModifiedUtcMs,
        TypeLabel = e.TypeLabel
    };

    private static bool IsDescendantOfCheckBox(object? source)
    {
        DependencyObject? cur = source as DependencyObject;
        while (cur != null)
        {
            if (cur is CheckBox) return true;
            cur = VisualTreeHelper.GetParent(cur);
        }
        return false;
    }

    private static void OpenLocalFileInShell(string path)
    {
        try
        {
            if (string.IsNullOrWhiteSpace(path) || !File.Exists(path)) return;
            Process.Start(new ProcessStartInfo(path) { UseShellExecute = true });
        }
        catch (Exception ex)
        {
            App.Engine.Logging.Warn($"OpenLocalFileInShell failed ({path}): {ex.Message}");
        }
    }

    private static string NormalizeDeviceKey(string? deviceId)
    {
        string norm = DeviceIdentity.NormalizeDeviceId(deviceId ?? string.Empty);
        return string.IsNullOrEmpty(norm) ? (deviceId?.Trim() ?? string.Empty) : norm;
    }

    private static string ComputeShortHash(string input)
    {
        byte[] hash = SHA256.HashData(Encoding.UTF8.GetBytes(input.ToLowerInvariant()));
        return Convert.ToHexString(hash)[..12].ToLowerInvariant();
    }

    private static void PersistLastLocalPath(string path)
    {
        try
        {
            var s = App.Engine.SettingsService.Settings;
            if (!string.Equals(s.LastLocalFileTransferPath, path, StringComparison.OrdinalIgnoreCase))
            {
                s.LastLocalFileTransferPath = path;
                App.Engine.SettingsService.SaveSettings();
            }
        }
        catch
        {
        }
    }

    private void PersistLastRemotePath(string path)
    {
        try
        {
            string key = NormalizeDeviceKey(_targetDeviceId);
            if (string.IsNullOrEmpty(key)) return;
            var s = App.Engine.SettingsService.Settings;
            s.LastRemoteFileTransferPaths ??= new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
            if (!s.LastRemoteFileTransferPaths.TryGetValue(key, out string? existing) ||
                !string.Equals(existing, path, StringComparison.OrdinalIgnoreCase))
            {
                s.LastRemoteFileTransferPaths[key] = path;
                App.Engine.SettingsService.SaveSettings();
            }
        }
        catch
        {
        }
    }

    private static FileEntryItem? FindClickedEntry(object? source)
    {
        DependencyObject? cur = source as DependencyObject;
        while (cur != null)
        {
            if (cur is FrameworkElement fe)
            {
                if (fe.Tag is FileEntryItem tagged) return tagged;
                if (fe.DataContext is FileEntryItem dc) return dc;
            }
            cur = VisualTreeHelper.GetParent(cur);
        }
        return null;
    }

    private async Task<string?> PromptNewFolderNameAsync(string title)
    {
        if (RootGrid.XamlRoot == null) return null;
        var tb = new TextBox
        {
            PlaceholderText = "输入新文件夹名称",
            Text = "新建文件夹"
        };
        tb.SelectAll();

        var dlg = new ContentDialog
        {
            Title = title,
            Content = tb,
            PrimaryButtonText = "创建",
            CloseButtonText = "取消",
            DefaultButton = ContentDialogButton.Primary,
            XamlRoot = RootGrid.XamlRoot
        };

        var res = await dlg.ShowAsync();
        return res == ContentDialogResult.Primary ? tb.Text.Trim() : null;
    }

    public static string FormatBytes(long bytes)
    {
        if (bytes < 0) return "--";
        if (bytes < 1024) return $"{bytes} B";
        double kb = bytes / 1024.0;
        if (kb < 1024) return $"{kb:F1} KB";
        double mb = kb / 1024.0;
        if (mb < 1024) return $"{mb:F1} MB";
        double gb = mb / 1024.0;
        if (gb < 1024) return $"{gb:F2} GB";
        return $"{gb / 1024.0:F2} TB";
    }
}
