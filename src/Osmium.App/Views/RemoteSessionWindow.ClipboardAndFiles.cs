using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Osmium.App.Services;
using Osmium.Core.Interop;
using Osmium.Core.Models;
using Osmium.Core.Network;
using Osmium.Core.Services;
using Windows.ApplicationModel.DataTransfer;
using Windows.Storage;

namespace Osmium.App.Views;

public sealed partial class RemoteSessionWindow : Window
{
    private const uint WmClipboardUpdate = 0x031D;
    private const long BackgroundAutoSendThresholdBytes = 10L * 1024 * 1024;

    private OsmiumAuxDataDelegate? _auxDataDel;
    private AuxTransferChannel? _auxChannel;
    private bool _clipboardListenerRegistered;

    private bool _sharedClipboardEnabled;
    private bool _fileTransferEnabled;
    private volatile bool _hostAllowsFileTransfer = true;
    private volatile bool _hasHostFilePolicy;

    private long _lastClientWrittenClipboardSeq = -1;
    private long _lastProcessedClipboardSeq = -1;
    private byte[]? _lastSyncedClipboardHash;
    private string? _lastSentFileDropSig;

    private readonly object _pendingFileDropLock = new();
    private List<string>? _pendingOutgoingFileDropPaths;
    private string? _pendingOutgoingFileDropSig;
    private string _latestTransferStatusText = string.Empty;
    private AuxFeatureConfig? _lastSentFeatureConfig;
    private bool _fileTransferPanelOpen;
    private FileTransferWindow? _attachedFileTransferWindow;
    private readonly Dictionary<string, DirectTransferSnapshot> _directTransfers = new(StringComparer.Ordinal);
    private readonly List<string> _directTransferOrder = [];

    public string TargetDeviceId => _launchArgs.TargetDeviceId;

    public void OpenOrFocusFileTransferWindow()
    {
        if (_isClosed || _remoteSessionEnded) return;
        var ch = Volatile.Read(ref _auxChannel);
        if (ch == null) return;

        if (_attachedFileTransferWindow != null)
        {
            try
            {
                _attachedFileTransferWindow.Activate();
                return;
            }
            catch
            {
                _attachedFileTransferWindow = null;
            }
        }

        string remoteName = string.IsNullOrWhiteSpace(_launchArgs.TargetDeviceName)
            ? _launchArgs.HostName
            : _launchArgs.TargetDeviceName;
        var win = FileTransferWindow.CreateAttached(ch, _launchArgs.TargetDeviceId, remoteName);
        _attachedFileTransferWindow = win;
        win.Closed += (_, _) =>
        {
            if (ReferenceEquals(_attachedFileTransferWindow, win))
            {
                _attachedFileTransferWindow = null;
            }
        };
        win.Activate();
    }

    private void InitializeClipboardAndTransferDefaults()
    {
        var s = App.Engine.SettingsService.Settings;
        _sharedClipboardEnabled = s.EnableSharedClipboard;
        _fileTransferEnabled = s.EnableFileTransfer;

        SharedClipboardMenuItem.IsChecked = _sharedClipboardEnabled;
        FileTransferMenuItem.IsChecked = _fileTransferEnabled;
        UpdateTransferStatusHintUi();
    }

    private void AttachClipboardListener()
    {
        if (_hwnd == IntPtr.Zero || _clipboardListenerRegistered) return;
        try
        {
            _clipboardListenerRegistered = AddClipboardFormatListener(_hwnd);
        }
        catch
        {
            _clipboardListenerRegistered = false;
        }
    }

    private void DetachClipboardListener()
    {
        if (_hwnd == IntPtr.Zero || !_clipboardListenerRegistered) return;
        try
        {
            RemoveClipboardFormatListener(_hwnd);
        }
        catch
        {
        }

        _clipboardListenerRegistered = false;
    }

    private void SetupAuxTransferChannel()
    {
        DisposeAuxTransferChannel();
        _ = Task.Run(() => WindowsClipboardHelper.CleanupOldStagingDirs(TimeSpan.FromHours(6)));

        var channel = new AuxTransferChannel(
            isController: true,
            sendRaw: (data, len) =>
            {
                IntPtr h = Volatile.Read(ref _clientHandle);
                if (h == IntPtr.Zero || _isClosed || _remoteSessionEnded) return false;
                return NativeMethods.Osmium_ClientSendAuxData(h, data, len) != 0;
            },
            log: App.Engine.Logging,
            reliableUnderlyingTransport: _launchArgs.TransportRoute == 4 || _launchArgs.KcpEnabled);

        var ftSettings = App.Engine.SettingsService.Settings;
        channel.ConfigureTransferTuning(
            threadsOverride: ftSettings.FileTransferThreads,
            bufferSizeKb: ftSettings.FileTransferBufferSizeKb,
            windowScaleMode: ftSettings.FileTransferWindowScale,
            multiThreadMinMb: ftSettings.FileTransferMultiThreadMinMb);
        var desiredProfile = ftSettings.FileTransferBandwidthProfileMode switch
        {
            1 => FileTransferBandwidthProfile.StandaloneFullSpeed,
            2 => FileTransferBandwidthProfile.YieldForRemoteControl,
            _ => _launchArgs.FileTransferOnly
                ? FileTransferBandwidthProfile.StandaloneFullSpeed
                : FileTransferBandwidthProfile.YieldForRemoteControl
        };
        channel.SetBandwidthProfile(desiredProfile, notifyPeer: false);
        DispatcherQueue.TryEnqueue(() =>
        {
            string maxLabel = ftSettings.FileTransferMaxSizeMb > 0
                ? $"单次上限 {ftSettings.FileTransferMaxSizeMb} MB"
                : "无大小上限";
            FileTransferHeaderSubtitle.Text =
                $"{channel.RecommendedThreadCount} 线程并发 · {maxLabel} · 支持文件夹与拖放";
        });

        channel.ValidateIncomingTransfer = (type, totalBytes) =>
        {
            if (type == AuxTransferType.DesktopWallpaper)
            {
                return totalBytes is > 0 and <= DeviceWallpaperStore.MaxWallpaperBytes
                    ? AuxTransferRejectReason.None
                    : AuxTransferRejectReason.TooLarge;
            }

            if (type == AuxTransferType.FileControl)
            {
                return totalBytes <= 8L * 1024 * 1024
                    ? AuxTransferRejectReason.None
                    : AuxTransferRejectReason.TooLarge;
            }

            if (type == AuxTransferType.UsbDriveRpc)
            {
                return totalBytes <= 4L * 1024 * 1024
                    ? AuxTransferRejectReason.None
                    : AuxTransferRejectReason.TooLarge;
            }

            if (type == AuxTransferType.UsbIpTunnel)
            {
                return totalBytes <= 2L * 1024 * 1024
                    ? AuxTransferRejectReason.None
                    : AuxTransferRejectReason.TooLarge;
            }

            if (type is AuxTransferType.ClipboardText or AuxTransferType.ClipboardImage)
            {
                if (!_sharedClipboardEnabled) return AuxTransferRejectReason.Disabled;
                var clipSettings = App.Engine.SettingsService.Settings;
                if (type == AuxTransferType.ClipboardImage && !clipSettings.SharedClipboardSyncImages)
                    return AuxTransferRejectReason.Disabled;
                long maxClipBytes = (long)Math.Clamp(clipSettings.SharedClipboardMaxSizeMb, 1, 64) * 1024L * 1024L + 65536;
                return totalBytes <= maxClipBytes
                    ? AuxTransferRejectReason.None
                    : AuxTransferRejectReason.TooLarge;
            }

            if (type is not (AuxTransferType.FileBatch or AuxTransferType.FileSegment))
                return AuxTransferRejectReason.Disabled;
            if (type == AuxTransferType.FileBatch && !_fileTransferEnabled) return AuxTransferRejectReason.Disabled;

            var s = App.Engine.SettingsService.Settings;
            if (s.FileTransferDirection != FileTransferDirection.Bidirectional &&
                s.FileTransferDirection != FileTransferDirection.HostToControllerOnly)
            {
                return AuxTransferRejectReason.DirectionNotAllowed;
            }

            if (s.FileTransferMaxSizeMb <= 0) return AuxTransferRejectReason.None;
            long maxBytes = (long)Math.Clamp(s.FileTransferMaxSizeMb, 1, 65535) * 1024 * 1024 + 16L * 1024 * 1024;
            return totalBytes <= maxBytes ? AuxTransferRejectReason.None : AuxTransferRejectReason.TooLarge;
        };

        channel.DesktopWallpaperReceived += wallpaperBytes =>
        {
            if (_isClosed || _remoteSessionEnded) return;
            string targetId = _launchArgs.TargetDeviceId;
            if (string.IsNullOrWhiteSpace(targetId) || wallpaperBytes == null || wallpaperBytes.Length == 0) return;

            _ = Task.Run(() =>
            {
                string? savedPath = App.Engine.DeviceWallpapers.SaveWallpaper(targetId, wallpaperBytes);
                if (!string.IsNullOrEmpty(savedPath))
                {
                    App.Engine.Logging.Info(
                        $"Client cached remote desktop wallpaper for {targetId} ({wallpaperBytes.Length} bytes)");
                }
            });
        };

        channel.HostFileTransferPolicyReceived += hostAllows =>
        {
            bool prev = _hostAllowsFileTransfer;
            bool hadBefore = _hasHostFilePolicy;
            _hostAllowsFileTransfer = hostAllows;
            _hasHostFilePolicy = true;

            DispatcherQueue.TryEnqueue(() =>
            {
                if (_isClosed) return;
                UpdateTransferStatusHintUi();
                if (!hostAllows && _fileTransferEnabled && (!hadBefore || prev))
                {
                    ShowTopToast(LocalizationService.GetString("Session_ToastHostFileTransferDisabled"));
                }
            });
        };

        channel.ClipboardTextReceived += text =>
        {
            if (_isClosed || _remoteSessionEnded || !_sharedClipboardEnabled || text == null) return;
            _lastSyncedClipboardHash = SHA256.HashData(Encoding.UTF8.GetBytes(text));
            if (WindowsClipboardHelper.TrySetText(text,
                    seq => Volatile.Write(ref _lastClientWrittenClipboardSeq, seq)))
            {
                App.Engine.Logging.Info($"Client synced remote clipboard text ({text.Length} chars)");
            }
        };

        channel.ClipboardImageReceived += imageBytes =>
        {
            if (_isClosed || _remoteSessionEnded || !_sharedClipboardEnabled) return;
            if (!App.Engine.SettingsService.Settings.SharedClipboardSyncImages) return;
            if (imageBytes == null || imageBytes.Length < 16) return;
            _lastSyncedClipboardHash = SHA256.HashData(imageBytes);
            if (WindowsClipboardHelper.TrySetImage(imageBytes,
                    seq => Volatile.Write(ref _lastClientWrittenClipboardSeq, seq)))
            {
                App.Engine.Logging.Info($"Client synced remote clipboard image ({imageBytes.Length} bytes)");
            }
        };

        channel.FilesReceived += (roots, itemCount, totalBytes) =>
        {
            if (_isClosed || _remoteSessionEnded) return;
            if (WindowsClipboardHelper.TrySetDropFiles(roots,
                    seq => Volatile.Write(ref _lastClientWrittenClipboardSeq, seq)))
            {
                App.Engine.Logging.Info(
                    $"Client received {itemCount} file item(s) ({totalBytes} bytes) from host; ready to paste");
            }
        };

        channel.TransferProgressChanged += OnAuxTransferProgressChanged;
        channel.DirectTransferUpdated += OnDirectTransferUpdated;
        channel.HostContextReceived += json =>
        {
            try
            {
                using var doc = System.Text.Json.JsonDocument.Parse(json);
                var root = doc.RootElement;
                string exe = root.TryGetProperty("exe", out var exeEl) ? (exeEl.GetString() ?? string.Empty) : string.Empty;
                string cat = root.TryGetProperty("cat", out var catEl) ? (catEl.GetString() ?? string.Empty) : string.Empty;
                string label = string.IsNullOrWhiteSpace(exe) ? string.Empty : (string.IsNullOrWhiteSpace(cat) ? exe : $"{exe} ({cat})");
                DispatcherQueue.TryEnqueue(() =>
                {
                    if (!_isClosed) _remoteForegroundAppLabel = label;
                });
            }
            catch
            {
            }
        };
        int bwMode = App.Engine.SettingsService.Settings.FileTransferBandwidthProfileMode;
        channel.SetBandwidthProfile(
            bwMode == 1
                ? FileTransferBandwidthProfile.StandaloneFullSpeed
                : FileTransferBandwidthProfile.YieldForRemoteControl,
            notifyPeer: false);
        AuxTransferChannel.NotifyRemoteVideoSessionStarted();
        channel.EnableFileBrowserHost(
            allowFileTransfer: () => _fileTransferEnabled,
            getMaxBytes: () =>
            {
                int maxMb = App.Engine.SettingsService.Settings.FileTransferMaxSizeMb;
                return maxMb <= 0 ? 0L : (long)Math.Clamp(maxMb, 1, 65535) * 1024L * 1024L;
            });

        _auxDataDel = (dataPtr, length) =>
        {
            if (dataPtr == IntPtr.Zero || length <= 0 || _isClosed || _remoteSessionEnded) return;
            var ch = Volatile.Read(ref _auxChannel);
            if (ch == null) return;
            byte[] copy = new byte[length];
            Marshal.Copy(dataPtr, copy, 0, length);
            ch.HandleIncomingPacket(copy);
        };

        Volatile.Write(ref _auxChannel, channel);
        InitializeRemoteUsbControllers(channel);
    }

    private void StartAuxTransferAfterSessionReady()
    {
        SendAuxFeatureConfig();

        if (_sharedClipboardEnabled || _fileTransferEnabled)
        {
            TriggerControllerClipboardCheck(forceClipboardSync: _sharedClipboardEnabled, isActivationTrigger: true);
        }
    }

    private void DisposeAuxTransferChannel()
    {
        var ftWin = Interlocked.Exchange(ref _attachedFileTransferWindow, null);
        if (ftWin != null)
        {
            DispatcherQueue.TryEnqueue(() =>
            {
                try { ftWin.Close(); } catch { }
            });
        }

        DisposeRemoteUsbControllers();

        var ch = Interlocked.Exchange(ref _auxChannel, null);
        if (ch != null)
        {
            AuxTransferChannel.NotifyRemoteVideoSessionEnded();
            ch.TransferProgressChanged -= OnAuxTransferProgressChanged;
            ch.DirectTransferUpdated -= OnDirectTransferUpdated;
            ch.Dispose();
        }
    }

    private void SendAuxFeatureConfig(bool force = true)
    {
        var ch = Volatile.Read(ref _auxChannel);
        if (ch == null || _isClosed || _remoteSessionEnded) return;

        var s = App.Engine.SettingsService.Settings;
        var cfg = new AuxFeatureConfig(
            SharedClipboardEnabled: _sharedClipboardEnabled,
            FileTransferEnabled: _fileTransferEnabled,
            FileTransferDirection: s.FileTransferDirection,
            MaxFileTransferMb: s.FileTransferMaxSizeMb <= 0 ? 0 : Math.Clamp(s.FileTransferMaxSizeMb, 1, 65535),
            MaxClipboardMb: Math.Clamp(s.SharedClipboardMaxSizeMb, 1, 64));

        if (!force && Equals(_lastSentFeatureConfig, cfg)) return;
        _lastSentFeatureConfig = cfg;
        ch.SendFeatureConfig(cfg);
    }

    private void SharedClipboardMenuItem_Click(object sender, RoutedEventArgs e)
    {
        if (_isUpdatingUi) return;
        _sharedClipboardEnabled = SharedClipboardMenuItem.IsChecked;

        var s = App.Engine.SettingsService.Settings;
        s.EnableSharedClipboard = _sharedClipboardEnabled;
        App.Engine.SettingsService.SaveSettings();

        SendAuxFeatureConfig();
        UpdateTransferStatusHintUi();

        if (_sharedClipboardEnabled)
        {
            _lastSyncedClipboardHash = null;
            ShowTopToast(LocalizationService.GetString("Session_ToastSharedClipboardOn"));
            TriggerControllerClipboardCheck(forceClipboardSync: true, isActivationTrigger: false);
        }
        else
        {
            ShowTopToast(LocalizationService.GetString("Session_ToastSharedClipboardOff"));
        }
    }

    private void FileTransferMenuItem_Click(object sender, RoutedEventArgs e)
    {
        if (_isUpdatingUi) return;
        _fileTransferEnabled = FileTransferMenuItem.IsChecked;

        var s = App.Engine.SettingsService.Settings;
        s.EnableFileTransfer = _fileTransferEnabled;
        App.Engine.SettingsService.SaveSettings();

        SendAuxFeatureConfig();
        UpdateTransferStatusHintUi();

        if (_fileTransferEnabled)
        {
            if (_hasHostFilePolicy && !_hostAllowsFileTransfer)
            {
                ShowTopToast(LocalizationService.GetString("Session_ToastHostFileTransferDisabled"));
            }
            else
            {
                ShowTopToast(LocalizationService.GetString("Session_ToastFileTransferOn"));
                TriggerControllerClipboardCheck(forceClipboardSync: false, isActivationTrigger: true);
            }
        }
        else
        {
            lock (_pendingFileDropLock)
            {
                _pendingOutgoingFileDropPaths = null;
                _pendingOutgoingFileDropSig = null;
            }

            Volatile.Read(ref _auxChannel)?.CancelAllFileTransfers();
            _latestTransferStatusText = string.Empty;
            UpdateTransferStatusHintUi();
            ShowTopToast(LocalizationService.GetString("Session_ToastFileTransferOff"));
        }
    }

    private void OnLocalClipboardUpdated()
    {
        if (_isClosed || _remoteSessionEnded) return;
        if (!_sharedClipboardEnabled && !_fileTransferEnabled) return;
        TriggerControllerClipboardCheck(forceClipboardSync: false, isActivationTrigger: false);
    }

    private void OnSessionWindowActivatedForClipboard()
    {
        if (_isClosed || _remoteSessionEnded) return;

        SendAuxFeatureConfig(force: false);


        List<string>? pendingPaths = null;
        string? pendingSig = null;
        lock (_pendingFileDropLock)
        {
            if (_pendingOutgoingFileDropPaths != null && _pendingOutgoingFileDropSig != null)
            {
                pendingPaths = _pendingOutgoingFileDropPaths;
                pendingSig = _pendingOutgoingFileDropSig;
                _pendingOutgoingFileDropPaths = null;
                _pendingOutgoingFileDropSig = null;
            }
        }

        if (pendingPaths != null && pendingSig != null && CanSendFilesToHostNow())
        {
            var settings = App.Engine.SettingsService.Settings;
            if (!settings.AutoSyncClipboardFiles) return;
            long autoCapBytes = (long)Math.Clamp(settings.ClipboardFileAutoSyncMaxMb, 1, 100) * 1024L * 1024L;
            long maxBytes = settings.FileTransferMaxSizeMb <= 0
                ? autoCapBytes
                : Math.Min(autoCapBytes, (long)Math.Clamp(settings.FileTransferMaxSizeMb, 1, 65535) * 1024L * 1024L);
            if (!WindowsClipboardHelper.TryComputeFileSelectionSizeWithinCap(pendingPaths, maxBytes, out _))
                return;

            _lastSentFileDropSig = pendingSig;
            var ch = Volatile.Read(ref _auxChannel);
            if (ch != null)
            {
                _ = ch.StartSendFilesAsync(pendingPaths, maxBytes);
            }

            return;
        }

        if (_sharedClipboardEnabled || _fileTransferEnabled)
        {
            TriggerControllerClipboardCheck(forceClipboardSync: false, isActivationTrigger: true);
        }
    }

    private bool CanSendFilesToHostNow()
    {
        if (!_fileTransferEnabled || !_hostAllowsFileTransfer) return false;
        var dir = App.Engine.SettingsService.Settings.FileTransferDirection;
        return dir == FileTransferDirection.Bidirectional || dir == FileTransferDirection.ControllerToHostOnly;
    }

    private void TriggerControllerClipboardCheck(bool forceClipboardSync, bool isActivationTrigger)
    {
        var ch = Volatile.Read(ref _auxChannel);
        if (ch == null || _isClosed || _remoteSessionEnded) return;

        _ = Task.Run(async () =>
        {
            if (!forceClipboardSync && !isActivationTrigger)
            {
                await Task.Delay(40);
            }
            if (_isClosed || _remoteSessionEnded) return;

            uint seq = WindowsClipboardHelper.GetSequenceNumber();
            long writtenSeq = Volatile.Read(ref _lastClientWrittenClipboardSeq);
            if (writtenSeq >= 0 && seq == (uint)writtenSeq) return;

            long prevProcessed = Volatile.Read(ref _lastProcessedClipboardSeq);
            if (!forceClipboardSync && !isActivationTrigger && prevProcessed >= 0 && seq == (uint)prevProcessed)
                return;


            if (WindowsClipboardHelper.HasDropFiles())
            {
                var fileSettings = App.Engine.SettingsService.Settings;
                // Do not silently push files copied/cut in Explorer unless the user
                // explicitly enabled AutoSyncClipboardFiles (and never push pre-existing
                // clipboard files merely on session start or Alt-Tab focus).
                if (!fileSettings.AutoSyncClipboardFiles ||
                    forceClipboardSync ||
                    isActivationTrigger ||
                    !CanSendFilesToHostNow() ||
                    WindowsClipboardHelper.IsMoveDropEffect())
                {
                    Volatile.Write(ref _lastProcessedClipboardSeq, seq);
                    return;
                }

                if (!WindowsClipboardHelper.TryReadDropFiles(out var paths) || paths.Count == 0) return;
                Volatile.Write(ref _lastProcessedClipboardSeq, seq);
                if (paths.Any(WindowsClipboardHelper.IsInsideStagingDir)) return;

                string sig = $"{seq}|{string.Join('|', paths)}";
                if (string.Equals(sig, _lastSentFileDropSig, StringComparison.Ordinal)) return;

                long autoCapBytes = (long)Math.Clamp(fileSettings.ClipboardFileAutoSyncMaxMb, 1, 100) * 1024L * 1024L;
                long maxBytes = fileSettings.FileTransferMaxSizeMb <= 0
                    ? autoCapBytes
                    : Math.Min(autoCapBytes, (long)Math.Clamp(fileSettings.FileTransferMaxSizeMb, 1, 65535) * 1024L * 1024L);
                if (!WindowsClipboardHelper.TryComputeFileSelectionSizeWithinCap(paths, maxBytes, out _))
                {
                    return;
                }

                bool shouldSendNow = _isWindowFocused ||
                                     IsSmallFileSelection(paths, BackgroundAutoSendThresholdBytes);
                if (!shouldSendNow)
                {
                    lock (_pendingFileDropLock)
                    {
                        _pendingOutgoingFileDropPaths = paths;
                        _pendingOutgoingFileDropSig = sig;
                    }

                    return;
                }

                _lastSentFileDropSig = sig;
                _ = ch.StartSendFilesAsync(paths, maxBytes);
                return;
            }


            if (!_sharedClipboardEnabled) return;

            var settings = App.Engine.SettingsService.Settings;
            long maxClipBytes = (long)Math.Clamp(settings.SharedClipboardMaxSizeMb, 1, 64) * 1024 * 1024;

            bool clipHasText = WindowsClipboardHelper.HasUnicodeText();
            bool hasImage = settings.SharedClipboardSyncImages && WindowsClipboardHelper.HasImage();
            if (!clipHasText && !hasImage)
            {
                Volatile.Write(ref _lastProcessedClipboardSeq, seq);
                return;
            }

            string text = string.Empty;
            bool hasText = clipHasText && WindowsClipboardHelper.TryReadText(out text);
            if (!hasText) text = string.Empty;

            // Check image BEFORE text when clipboard contains an image without multi-line prose
            // (Chrome/Edge/WeChat/QQ/Snipping Tool often place both an image and its URL/alt text on clipboard).
            if (hasImage && (!hasText || WindowsClipboardHelper.ShouldPreferImageOverText(text)))
            {
                if (WindowsClipboardHelper.TryReadImagePngOrDib((int)Math.Min(maxClipBytes, 64L * 1024 * 1024), out byte[] imgPayload))
                {
                    Volatile.Write(ref _lastProcessedClipboardSeq, seq);
                    byte[] hash = SHA256.HashData(imgPayload);
                    if (!forceClipboardSync && _lastSyncedClipboardHash != null &&
                        hash.AsSpan().SequenceEqual(_lastSyncedClipboardHash))
                    {
                        return;
                    }

                    _lastSyncedClipboardHash = hash;
                    ch.SendClipboardImage(imgPayload, maxClipBytes);
                    return;
                }
            }

            if (hasText)
            {
                Volatile.Write(ref _lastProcessedClipboardSeq, seq);
                byte[] utf8 = Encoding.UTF8.GetBytes(text);
                byte[] hash = SHA256.HashData(utf8);
                if (!forceClipboardSync && _lastSyncedClipboardHash != null &&
                    hash.AsSpan().SequenceEqual(_lastSyncedClipboardHash))
                {
                    return;
                }

                _lastSyncedClipboardHash = hash;
                ch.SendClipboardText(text, maxClipBytes);
            }
        });
    }

    private static bool IsSmallFileSelection(IReadOnlyList<string> paths, long thresholdBytes)
    {
        long total = 0;
        foreach (string p in paths)
        {
            if (Directory.Exists(p)) return false;
            try
            {
                total += new FileInfo(p).Length;
                if (total > thresholdBytes) return false;
            }
            catch
            {
                return false;
            }
        }

        return true;
    }

    private void OnAuxTransferProgressChanged(AuxTransferProgress p)
    {
        if (_isClosed || _remoteSessionEnded) return;

        DispatcherQueue.TryEnqueue(() =>
        {
            if (_isClosed || _remoteSessionEnded) return;

            if (p.TransferType is AuxTransferType.ClipboardText or AuxTransferType.ClipboardImage)
            {
                if (p.State == AuxTransferState.Rejected && p.RejectReason == AuxTransferRejectReason.TooLarge)
                {
                    int maxMb = Math.Clamp(App.Engine.SettingsService.Settings.SharedClipboardMaxSizeMb, 1, 64);
                    ShowTopToast(LocalizationService.Format("Session_ToastClipboardTooLargeFmt", maxMb));
                }

                return;
            }

            if (p.TransferType != AuxTransferType.FileBatch) return;

            int pct = p.TotalBytes > 0
                ? Math.Clamp((int)Math.Round(p.TransferredBytes * 100.0 / p.TotalBytes), 0, 100)
                : 100;
            string name = string.IsNullOrWhiteSpace(p.SummaryName) ? $"{p.ItemCount}" : p.SummaryName;

            switch (p.State)
            {
                case AuxTransferState.Started:
                    _latestTransferStatusText = p.IsOutgoing
                        ? LocalizationService.Format("Session_FileSendingFmt", name, 0)
                        : LocalizationService.Format("Session_FileReceivingFmt", name, 0);
                    break;

                case AuxTransferState.Progress:
                    _latestTransferStatusText = p.IsOutgoing
                        ? LocalizationService.Format("Session_FileSendingFmt", name, pct)
                        : LocalizationService.Format("Session_FileReceivingFmt", name, pct);
                    break;

                case AuxTransferState.Completed:
                    _latestTransferStatusText = string.Empty;
                    ShowTopToast(p.IsOutgoing
                        ? LocalizationService.Format("Session_FileSentReadyFmt", p.ItemCount)
                        : LocalizationService.Format("Session_FileReceivedReadyFmt", p.ItemCount));
                    break;

                case AuxTransferState.Rejected:
                    _latestTransferStatusText = string.Empty;
                    if (p.RejectReason == AuxTransferRejectReason.TooLarge)
                    {
                        int maxMb = Math.Clamp(App.Engine.SettingsService.Settings.FileTransferMaxSizeMb, 1, 4096);
                        ShowTopToast(LocalizationService.Format("Session_ToastFileTooLargeFmt", maxMb));
                    }
                    else if (p.RejectReason == AuxTransferRejectReason.Disabled)
                    {
                        ShowTopToast(LocalizationService.GetString("Session_ToastHostFileTransferDisabled"));
                    }
                    else if (p.RejectReason == AuxTransferRejectReason.DirectionNotAllowed)
                    {
                        ShowTopToast(LocalizationService.GetString("Session_ToastFileDirectionBlocked"));
                    }

                    break;

                case AuxTransferState.Failed:
                    _latestTransferStatusText = string.Empty;
                    ShowTopToast(LocalizationService.GetString("Session_ToastFileTransferFailed"));
                    break;

                case AuxTransferState.Cancelled:
                    _latestTransferStatusText = string.Empty;
                    ShowTopToast("已停止文件传输");
                    break;
            }

            UpdateTransferStatusHintUi();
            UpdateActiveTransferBannerUi();
        });
    }

    private void UpdateTransferStatusHintUi()
    {
        if (TransferStatusMenuItem == null) return;

        if (!string.IsNullOrEmpty(_latestTransferStatusText))
        {
            TransferStatusMenuItem.Text = _latestTransferStatusText;
            TransferStatusMenuItem.Visibility = Visibility.Visible;
        }
        else if (_fileTransferEnabled && _hasHostFilePolicy && !_hostAllowsFileTransfer)
        {
            TransferStatusMenuItem.Text = LocalizationService.GetString("Session_ToastHostFileTransferDisabled");
            TransferStatusMenuItem.Visibility = Visibility.Visible;
        }
        else
        {
            TransferStatusMenuItem.Text = string.Empty;
            TransferStatusMenuItem.Visibility = Visibility.Collapsed;
        }
    }

    private void SetFileTransferPanelOpen(bool open)
    {
        if (_fileTransferPanelOpen == open) return;
        _fileTransferPanelOpen = open;
        FileTransferPanel.Visibility = open ? Visibility.Visible : Visibility.Collapsed;
        FileTransferPanel.IsHitTestVisible = open;
        if (open)
        {
            _openFlyoutCount++;
            ReleaseCursorCapture(manualPause: false);
            ReleaseHeldRemoteInput(includeKeys: false);
            SyncKeyboardHookAndCursorCapture();
            RebuildDirectTransferListUi();
        }
        else
        {
            if (_openFlyoutCount > 0) _openFlyoutCount--;
            if (!_isClosed && !_remoteSessionEnded && _openFlyoutCount == 0)
            {
                VideoInputSurface.Focus(FocusState.Programmatic);
                SyncKeyboardHookAndCursorCapture();
            }
        }
    }

    private void FileTransferToolbarButton_Click(object sender, RoutedEventArgs e)
    {
        if (_isClosed || _remoteSessionEnded) return;
        ReleaseCursorCapture(manualPause: false);
        ReleaseHeldRemoteInput(includeKeys: false);
        OpenOrFocusFileTransferWindow();
    }

    private void CloseFileTransferPanel_Click(object sender, RoutedEventArgs e)
    {
        SetFileTransferPanelOpen(false);
    }

    private async void SendFilesBtn_Click(object sender, RoutedEventArgs e)
    {
        if (_isClosed || _remoteSessionEnded || _appWindow == null) return;
        var ch = Volatile.Read(ref _auxChannel);
        if (ch == null) return;

        _openFlyoutCount++;
        ReleaseCursorCapture(manualPause: false);
        SyncKeyboardHookAndCursorCapture();
        try
        {
            var picker = new Microsoft.Windows.Storage.Pickers.FileOpenPicker(_appWindow.Id);
            picker.FileTypeFilter.Add("*");
            var picked = await picker.PickMultipleFilesAsync();
            if (picked == null || picked.Count == 0 || _isClosed || _remoteSessionEnded) return;

            var paths = picked.Select(f => f.Path).Where(p => !string.IsNullOrWhiteSpace(p)).ToList();
            if (paths.Count > 0)
            {
                StartDirectPathsTransfer(paths);
            }
        }
        catch (Exception ex)
        {
            App.Engine.Logging.Warn($"SendFilesBtn picker error: {ex.Message}");
            ShowTopToast($"打开文件选择框失败：{ex.Message}");
        }
        finally
        {
            if (_openFlyoutCount > 0) _openFlyoutCount--;
            SyncKeyboardHookAndCursorCapture();
        }
    }

    private async void SendFolderBtn_Click(object sender, RoutedEventArgs e)
    {
        if (_isClosed || _remoteSessionEnded || _appWindow == null) return;
        var ch = Volatile.Read(ref _auxChannel);
        if (ch == null) return;

        _openFlyoutCount++;
        ReleaseCursorCapture(manualPause: false);
        SyncKeyboardHookAndCursorCapture();
        try
        {
            var picker = new Microsoft.Windows.Storage.Pickers.FolderPicker(_appWindow.Id);
            var picked = await picker.PickSingleFolderAsync();
            if (picked == null || string.IsNullOrWhiteSpace(picked.Path) || _isClosed || _remoteSessionEnded) return;

            StartDirectPathsTransfer([picked.Path]);
        }
        catch (Exception ex)
        {
            App.Engine.Logging.Warn($"SendFolderBtn picker error: {ex.Message}");
            ShowTopToast($"打开文件夹选择框失败：{ex.Message}");
        }
        finally
        {
            if (_openFlyoutCount > 0) _openFlyoutCount--;
            SyncKeyboardHookAndCursorCapture();
        }
    }

    private void OpenDownloadDirBtn_Click(object sender, RoutedEventArgs e)
    {
        try
        {
            string dir = Volatile.Read(ref _auxChannel)?.DirectDownloadDirectory
                         ?? AuxTransferChannel.GetDefaultDirectDownloadDirectory();
            Directory.CreateDirectory(dir);
            Process.Start(new ProcessStartInfo
            {
                FileName = dir,
                UseShellExecute = true
            });
        }
        catch (Exception ex)
        {
            App.Engine.Logging.Warn($"OpenDownloadDirBtn error: {ex.Message}");
        }
    }

    private void VideoStageGrid_DragOver(object sender, DragEventArgs e)
    {
        if (_isClosed || _remoteSessionEnded) return;
        if (e.DataView.Contains(StandardDataFormats.StorageItems))
        {
            e.AcceptedOperation = DataPackageOperation.Copy;
            if (e.DragUIOverride != null)
            {
                e.DragUIOverride.Caption = "发送到被控设备（多线程 · 无上限）";
                e.DragUIOverride.IsCaptionVisible = true;
            }
        }
    }

    private async void VideoStageGrid_Drop(object sender, DragEventArgs e)
    {
        if (_isClosed || _remoteSessionEnded) return;
        if (!e.DataView.Contains(StandardDataFormats.StorageItems)) return;
        try
        {
            var items = await e.DataView.GetStorageItemsAsync();
            if (items == null || items.Count == 0) return;
            var paths = items.Select(i => i.Path).Where(p => !string.IsNullOrWhiteSpace(p)).ToList();
            if (paths.Count > 0)
            {
                SetFileTransferPanelOpen(true);
                StartDirectPathsTransfer(paths);
            }
        }
        catch (Exception ex)
        {
            App.Engine.Logging.Warn($"VideoStageGrid_Drop error: {ex.Message}");
        }
    }

    private void StartDirectPathsTransfer(IReadOnlyList<string> paths)
    {
        var ch = Volatile.Read(ref _auxChannel);
        if (ch == null || paths.Count == 0) return;

        if (!_fileTransferEnabled)
        {
            _fileTransferEnabled = true;
            FileTransferMenuItem.IsChecked = true;
            App.Engine.SettingsService.Settings.EnableFileTransfer = true;
            App.Engine.SettingsService.SaveSettings();
            SendAuxFeatureConfig();
        }

        if (_hasHostFilePolicy && !_hostAllowsFileTransfer)
        {
            ShowTopToast(LocalizationService.GetString("Session_ToastHostFileTransferDisabled"));
            return;
        }

        int maxMb = App.Engine.SettingsService.Settings.FileTransferMaxSizeMb;
        long maxBytes = maxMb <= 0 ? 0L : (long)Math.Clamp(maxMb, 1, 65535) * 1024 * 1024;
        _ = ch.StartDirectTransferAsync(paths, maxBytes, threadCount: ch.RecommendedThreadCount);
    }

    private void OnDirectTransferUpdated(DirectTransferSnapshot snap)
    {
        if (_isClosed || _remoteSessionEnded) return;

        DispatcherQueue.TryEnqueue(() =>
        {
            if (_isClosed || _remoteSessionEnded) return;
            bool wasCompleted = _directTransfers.TryGetValue(snap.GroupId, out var prev) &&
                                prev.Status == DirectTransferStatus.Completed;
            _directTransfers[snap.GroupId] = snap;
            if (!_directTransferOrder.Contains(snap.GroupId))
            {
                _directTransferOrder.Insert(0, snap.GroupId);
                if (!snap.IsOutgoing && !_fileTransferPanelOpen)
                {
                    ShowTopToast($"正在接收：{snap.DisplayName}");
                }
            }

            if (snap.Status == DirectTransferStatus.Completed && !wasCompleted)
            {
                ShowTopToast(snap.IsOutgoing
                    ? $"发送完成：{snap.DisplayName}"
                    : $"接收完成：{snap.DisplayName}（已保存到 下载\\Osmium）");
            }
            else if (snap.Status == DirectTransferStatus.Failed)
            {
                ShowTopToast($"传输失败：{snap.DisplayName}");
            }

            UpdateDirectTransferBadgeUi();
            UpdateActiveTransferBannerUi();
            if (_fileTransferPanelOpen)
            {
                RebuildDirectTransferListUi();
            }
        });
    }

    private void UpdateActiveTransferBannerUi()
    {
        if (ActiveTransferBanner == null || ActiveTransferBannerText == null) return;

        DirectTransferSnapshot? active = null;
        int activeCount = 0;
        foreach (string gid in _directTransferOrder)
        {
            if (_directTransfers.TryGetValue(gid, out var snap) &&
                snap.Status is DirectTransferStatus.Queued or DirectTransferStatus.Transferring or DirectTransferStatus.Paused)
            {
                active ??= snap;
                activeCount++;
            }
        }

        if (active == null)
        {
            ActiveTransferBanner.Visibility = Visibility.Collapsed;
            return;
        }

        int pct = active.TotalBytes > 0
            ? Math.Clamp((int)Math.Round(active.TransferredBytes * 100.0 / active.TotalBytes), 0, 100)
            : 0;
        string dirLabel = active.IsOutgoing ? "正在发送到被控端" : "正在从被控端接收";
        string speedPart = active.SpeedBytesPerSec >= 1024
            ? $" · {FormatTransferSpeed(active.SpeedBytesPerSec)}"
            : string.Empty;
        string extraCount = activeCount > 1 ? $" 等{activeCount}项" : string.Empty;
        ActiveTransferBannerText.Text = $"{dirLabel}：{active.DisplayName}{extraCount} ({pct}%{speedPart})";
        ActiveTransferBanner.Visibility = Visibility.Visible;
    }

    private static string FormatTransferSpeed(double bytesPerSec)
    {
        if (bytesPerSec >= 1024 * 1024)
            return $"{bytesPerSec / (1024.0 * 1024.0):F1} MB/s";
        if (bytesPerSec >= 1024)
            return $"{bytesPerSec / 1024.0:F0} KB/s";
        return $"{bytesPerSec:F0} B/s";
    }

    private void ActiveTransferListBtn_Click(object sender, RoutedEventArgs e)
    {
        if (_isClosed || _remoteSessionEnded) return;
        ReleaseCursorCapture(manualPause: false);
        ReleaseHeldRemoteInput(includeKeys: false);
        OpenOrFocusFileTransferWindow();
    }

    private void ActiveTransferStopBtn_Click(object sender, RoutedEventArgs e)
    {
        var ch = Volatile.Read(ref _auxChannel);
        ch?.CancelAllFileTransfers();
        _latestTransferStatusText = string.Empty;
        if (ActiveTransferBanner != null)
        {
            ActiveTransferBanner.Visibility = Visibility.Collapsed;
        }
        ShowTopToast("已停止全部文件传输");
    }

    private void UpdateDirectTransferBadgeUi()
    {
        int active = _directTransfers.Values.Count(t =>
            t.Status is DirectTransferStatus.Queued or DirectTransferStatus.Transferring or DirectTransferStatus.Paused);
        if (active > 0)
        {
            FileTransferBadgeText.Text = active.ToString();
            FileTransferBadgeBorder.Visibility = Visibility.Visible;
        }
        else
        {
            FileTransferBadgeBorder.Visibility = Visibility.Collapsed;
        }
    }

    private void RebuildDirectTransferListUi()
    {
        if (FileTransferListPanel == null) return;
        FileTransferListPanel.Children.Clear();
        FileTransferEmptyHint.Visibility = _directTransferOrder.Count == 0 ? Visibility.Visible : Visibility.Collapsed;

        foreach (string gid in _directTransferOrder)
        {
            if (!_directTransfers.TryGetValue(gid, out var snap)) continue;
            FileTransferListPanel.Children.Add(BuildDirectTransferCard(snap));
        }
    }

    private Border BuildDirectTransferCard(DirectTransferSnapshot snap)
    {
        double pct = snap.TotalBytes > 0
            ? Math.Clamp(snap.TransferredBytes * 100.0 / snap.TotalBytes, 0.0, 100.0)
            : (snap.Status == DirectTransferStatus.Completed ? 100.0 : 0.0);

        string dirBadge = snap.IsOutgoing ? "↑ 发送" : "↓ 接收";
        string folderTag = snap.IsFolder ? $" · {snap.CompletedFiles}/{snap.TotalFiles} 文件" : string.Empty;
        string threadTag = snap.Status == DirectTransferStatus.Transferring && snap.ActiveThreads > 0
            ? $" · {snap.ActiveThreads} 线程"
            : string.Empty;

        string statusLine = snap.Status switch
        {
            DirectTransferStatus.Transferring =>
                $"{FormatHumanBytes(snap.TransferredBytes)} / {FormatHumanBytes(snap.TotalBytes)} · {FormatHumanBytes((long)snap.SpeedBytesPerSec)}/s{threadTag}",
            DirectTransferStatus.Paused =>
                $"已暂停 · {FormatHumanBytes(snap.TransferredBytes)} / {FormatHumanBytes(snap.TotalBytes)}",
            DirectTransferStatus.Completed =>
                $"已完成 · {FormatHumanBytes(snap.TotalBytes)}{folderTag}",
            DirectTransferStatus.Cancelled => "已取消",
            DirectTransferStatus.Rejected => $"被拒绝 ({snap.ErrorMessage ?? "权限或上限"})",
            DirectTransferStatus.Failed => $"失败：{snap.ErrorMessage ?? "传输中断"}",
            _ => "等待中…"
        };

        var root = new StackPanel { Spacing = 6 };
        var topRow = new Grid();
        topRow.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        topRow.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

        var titleTb = new TextBlock
        {
            Text = $"{dirBadge}  {snap.DisplayName}",
            Foreground = new SolidColorBrush(Windows.UI.Color.FromArgb(0xFF, 0xF8, 0xFA, 0xFC)),
            FontSize = 12.5,
            FontWeight = Microsoft.UI.Text.FontWeights.SemiBold,
            TextTrimming = TextTrimming.CharacterEllipsis,
            TextWrapping = TextWrapping.NoWrap
        };
        Grid.SetColumn(titleTb, 0);
        topRow.Children.Add(titleTb);

        var pctTb = new TextBlock
        {
            Text = $"{pct:F0}%",
            Foreground = new SolidColorBrush(Windows.UI.Color.FromArgb(0xFF, 0x60, 0xCD, 0xFF)),
            FontSize = 12,
            FontWeight = Microsoft.UI.Text.FontWeights.SemiBold,
            Margin = new Thickness(8, 0, 0, 0)
        };
        Grid.SetColumn(pctTb, 1);
        topRow.Children.Add(pctTb);
        root.Children.Add(topRow);

        var bar = new ProgressBar
        {
            Minimum = 0,
            Maximum = 100,
            Value = pct,
            Height = 4
        };
        root.Children.Add(bar);

        var bottomRow = new Grid();
        bottomRow.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        bottomRow.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

        var metaTb = new TextBlock
        {
            Text = statusLine,
            Foreground = new SolidColorBrush(Windows.UI.Color.FromArgb(0xFF, 0x94, 0xA3, 0xB8)),
            FontSize = 11,
            VerticalAlignment = VerticalAlignment.Center,
            TextTrimming = TextTrimming.CharacterEllipsis
        };
        Grid.SetColumn(metaTb, 0);
        bottomRow.Children.Add(metaTb);

        var actions = new StackPanel
        {
            Orientation = Orientation.Horizontal,
            Spacing = 6,
            Margin = new Thickness(8, 0, 0, 0)
        };
        string gid = snap.GroupId;
        if (snap.IsOutgoing && snap.Status == DirectTransferStatus.Transferring)
        {
            var pauseBtn = MakeMiniActionBtn("暂停");
            pauseBtn.Click += (_, _) => Volatile.Read(ref _auxChannel)?.PauseDirectTransfer(gid);
            actions.Children.Add(pauseBtn);
        }
        else if (snap.IsOutgoing && snap.Status == DirectTransferStatus.Paused)
        {
            var resumeBtn = MakeMiniActionBtn("继续");
            resumeBtn.Click += (_, _) => Volatile.Read(ref _auxChannel)?.ResumeDirectTransfer(gid);
            actions.Children.Add(resumeBtn);
        }

        if (snap.Status is DirectTransferStatus.Queued or DirectTransferStatus.Transferring or DirectTransferStatus.Paused)
        {
            var cancelBtn = MakeMiniActionBtn("取消");
            cancelBtn.Click += (_, _) => Volatile.Read(ref _auxChannel)?.CancelDirectTransfer(gid);
            actions.Children.Add(cancelBtn);
        }
        else if (!snap.IsOutgoing && snap.Status == DirectTransferStatus.Completed && !string.IsNullOrWhiteSpace(snap.SavedPath))
        {
            string openTarget = snap.SavedPath;
            var openBtn = MakeMiniActionBtn("打开位置");
            openBtn.Click += (_, _) =>
            {
                try
                {
                    if (File.Exists(openTarget))
                    {
                        Process.Start(new ProcessStartInfo("explorer.exe", $"/select,\"{openTarget}\"") { UseShellExecute = true });
                    }
                    else
                    {
                        string dir = Directory.Exists(openTarget) ? openTarget : (Path.GetDirectoryName(openTarget) ?? AuxTransferChannel.GetDefaultDirectDownloadDirectory());
                        Process.Start(new ProcessStartInfo { FileName = dir, UseShellExecute = true });
                    }
                }
                catch
                {
                }
            };
            actions.Children.Add(openBtn);
        }

        Grid.SetColumn(actions, 1);
        bottomRow.Children.Add(actions);
        root.Children.Add(bottomRow);

        return new Border
        {
            Padding = new Thickness(10, 8, 10, 8),
            CornerRadius = new CornerRadius(8),
            Background = new SolidColorBrush(Windows.UI.Color.FromArgb(0x20, 0xFF, 0xFF, 0xFF)),
            BorderBrush = new SolidColorBrush(Windows.UI.Color.FromArgb(0x18, 0xFF, 0xFF, 0xFF)),
            BorderThickness = new Thickness(1),
            Child = root
        };
    }

    private static Button MakeMiniActionBtn(string text) => new()
    {
        Content = text,
        FontSize = 11,
        Height = 22,
        Padding = new Thickness(8, 0, 8, 0),
        CornerRadius = new CornerRadius(4),
        Background = new SolidColorBrush(Windows.UI.Color.FromArgb(0x28, 0xFF, 0xFF, 0xFF)),
        Foreground = new SolidColorBrush(Windows.UI.Color.FromArgb(0xFF, 0xE2, 0xE8, 0xF0)),
        BorderThickness = new Thickness(0)
    };

    private static string FormatHumanBytes(long bytes)
    {
        if (bytes < 1024) return $"{bytes} B";
        if (bytes < 1024L * 1024) return $"{bytes / 1024.0:F1} KB";
        if (bytes < 1024L * 1024 * 1024) return $"{bytes / (1024.0 * 1024.0):F1} MB";
        return $"{bytes / (1024.0 * 1024.0 * 1024.0):F2} GB";
    }
}