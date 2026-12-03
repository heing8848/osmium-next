using System.Numerics;
using System.Runtime.InteropServices.WindowsRuntime;
using Microsoft.UI.Composition;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Hosting;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Animation;
using Microsoft.UI.Xaml.Media.Imaging;
using Microsoft.UI.Xaml.Navigation;
using Osmium.App.Helpers;
using Osmium.App.Services;
using Osmium.Core.Models;
using Osmium.Core.Network;
using Windows.ApplicationModel.DataTransfer;
using Windows.Storage.Streams;
using Windows.UI;

namespace Osmium.App.Views;

public sealed partial class PeerDevicePage : Page
{
    private PeerPreviewMode GetEffectivePreviewMode()
        => App.Engine.SettingsService.Settings.GetEffectivePeerPreviewMode(_targetDeviceId);

    private void UpdatePreviewModeUi()
    {
        if (HeroPreviewModeLabel == null || HeroPreviewLiveDot == null) return;
        var mode = GetEffectivePreviewMode();
        if (mode == PeerPreviewMode.LiveScreen)
        {
            HeroPreviewModeLabel.Text = "实时画面";
            HeroPreviewLiveDot.Fill = new SolidColorBrush(Color.FromArgb(255, 34, 197, 94));
            if (MenuTogglePreviewModeItem != null) MenuTogglePreviewModeItem.Text = "切换为电脑背景桌布";
            if (FlyoutTogglePreviewMode != null) FlyoutTogglePreviewMode.Text = "切换为电脑背景桌布";
        }
        else
        {
            HeroPreviewModeLabel.Text = "背景桌布";
            HeroPreviewLiveDot.Fill = new SolidColorBrush(Color.FromArgb(255, 148, 163, 184));
            if (HeroLockHintBadge != null) HeroLockHintBadge.Visibility = Visibility.Collapsed;
            if (MenuTogglePreviewModeItem != null) MenuTogglePreviewModeItem.Text = "切换为实时低帧画面";
            if (FlyoutTogglePreviewMode != null) FlyoutTogglePreviewMode.Text = "切换为实时低帧画面";
        }
    }

    private void OpenAgentMonitor_Click(object sender, RoutedEventArgs e)
    {
        var dev = App.Engine.AccountService.FindPeerDevice(_targetDeviceId);
        if (dev == null || !dev.IsOnline) return;
        string displayName = string.IsNullOrWhiteSpace(dev.DeviceName)
            ? DeviceIdentity.FormatDeviceId(dev.DeviceId)
            : dev.DeviceName;
        var win = new AgentMonitorWindow(_targetDeviceId, displayName);
        win.Activate();
    }

    private void TogglePreviewMode_Click(object sender, RoutedEventArgs e)
    {
        string key = DeviceIdentity.NormalizeDeviceId(_targetDeviceId);
        if (string.IsNullOrEmpty(key)) return;
        var current = GetEffectivePreviewMode();
        var next = current == PeerPreviewMode.LiveScreen ? PeerPreviewMode.Wallpaper : PeerPreviewMode.LiveScreen;

        var s = App.Engine.SettingsService.Settings;
        s.PeerPreviewModes ??= new Dictionary<string, PeerPreviewMode>(StringComparer.Ordinal);
        s.PeerPreviewModes[key] = next;
        App.Engine.SettingsService.SaveSettings();

        _showingLiveFrame = false;
        _appliedWallpaperIdentity = null;
        UpdatePreviewModeUi();
        SyncPreviewPipeline(App.Engine.AccountService.FindPeerDevice(_targetDeviceId));
        _ = UpdateWallpaperAsync();
    }

    private void StopLivePreviewLoop()
    {
        try { _livePreviewCts?.Cancel(); } catch { }
        try { _livePreviewCts?.Dispose(); } catch { }
        _livePreviewCts = null;
        _livePreviewLoopDeviceId = null;
        _livePreviewLoopMode = null;
        _showingLiveFrame = false;
    }

    private void SyncPreviewPipeline(AccountDeviceDto? dev)
    {
        if (!_isPageLoaded || dev == null || !dev.IsOnline || !dev.AllowRemote)
        {
            StopLivePreviewLoop();
            if (HeroLockHintBadge != null) HeroLockHintBadge.Visibility = Visibility.Collapsed;
            return;
        }

        var mode = GetEffectivePreviewMode();
        if (string.Equals(_livePreviewLoopDeviceId, _targetDeviceId, StringComparison.Ordinal) &&
            _livePreviewLoopMode == mode &&
            _livePreviewCts != null &&
            !_livePreviewCts.IsCancellationRequested)
        {
            return;
        }

        StopLivePreviewLoop();
        UpdateHeroRouteBadge(_targetDeviceId);
        var cts = new CancellationTokenSource();
        _livePreviewCts = cts;
        _livePreviewLoopDeviceId = _targetDeviceId;
        _livePreviewLoopMode = mode;
        string targetId = _targetDeviceId;

        if (mode == PeerPreviewMode.LiveScreen)
        {
            _ = RunLiveScreenPreviewLoopAsync(targetId, cts.Token);
        }
        else
        {
            // Wallpaper mode: if no cached remote wallpaper yet, fetch it once over signaling
            if (string.IsNullOrEmpty(App.Engine.DeviceWallpapers.GetWallpaperPath(targetId)))
            {
                _ = FetchRemoteWallpaperOnceAsync(targetId, cts.Token);
            }
        }
    }

    private async Task FetchRemoteWallpaperOnceAsync(string targetId, CancellationToken ct)
    {
        try
        {
            var (ok, bytes, _, _) = await App.Engine.QuickLaunch.FetchRemotePreviewAsync(targetId, liveScreen: false, ct);
            DispatcherQueue.TryEnqueue(() => UpdateHeroRouteBadge(targetId));
            if (!ok || bytes == null || bytes.Length == 0 || ct.IsCancellationRequested) return;
            App.Engine.DeviceWallpapers.SaveWallpaper(targetId, bytes);
        }
        catch
        {
        }
    }

    private async Task RunLiveScreenPreviewLoopAsync(string targetId, CancellationToken ct)
    {
        while (!ct.IsCancellationRequested)
        {
            try
            {
                if (!App.Engine.Coordinator.IsAnyRemoteSessionActive)
                {
                    var (ok, bytes, locked, _) =
                        await App.Engine.QuickLaunch.FetchRemotePreviewAsync(targetId, liveScreen: true, ct);
                    if (ct.IsCancellationRequested) break;
                    DispatcherQueue.TryEnqueue(() => UpdateHeroRouteBadge(targetId));

                    if (ok && bytes != null && bytes.Length > 0)
                    {
                        await ApplyLivePreviewFrameAsync(bytes, locked, ct);
                    }
                    else
                    {
                        DispatcherQueue.TryEnqueue(() =>
                        {
                            if (ct.IsCancellationRequested) return;
                            if (HeroLockHintBadge != null)
                            {
                                HeroLockHintBadge.Visibility = locked ? Visibility.Visible : Visibility.Collapsed;
                            }
                        });
                    }
                }
            }
            catch (OperationCanceledException)
            {
                break;
            }
            catch
            {
            }

            try
            {
                await Task.Delay(2000, ct);
            }
            catch (OperationCanceledException)
            {
                break;
            }
        }
    }

    private void UpdateHeroRouteBadge(string targetId)
    {
        if (HeroRouteBadge == null || HeroRouteLabel == null || HeroRouteDot == null) return;
        if (!string.Equals(DeviceIdentity.NormalizeDeviceId(_targetDeviceId),
                DeviceIdentity.NormalizeDeviceId(targetId), StringComparison.Ordinal))
        {
            return;
        }

        var badge = App.Engine.QuickLaunch.GetPeerRouteBadge(targetId);
        if (badge == null)
        {
            HeroRouteBadge.Visibility = Visibility.Collapsed;
            return;
        }

        HeroRouteLabel.Text = badge.Value.Label;
        var color = badge.Value.RouteCode switch
        {
            1 => Windows.UI.Color.FromArgb(255, 34, 197, 94),   // LAN green
            2 => Windows.UI.Color.FromArgb(255, 20, 184, 166),  // IPv6 teal
            4 => Windows.UI.Color.FromArgb(255, 245, 158, 11),  // Relay amber
            5 => Windows.UI.Color.FromArgb(255, 56, 189, 248),  // Tailscale cyan
            _ => Windows.UI.Color.FromArgb(255, 96, 165, 250)   // P2P blue
        };
        HeroRouteDot.Fill = new SolidColorBrush(color);
        HeroRouteBadge.BorderBrush = new SolidColorBrush(Windows.UI.Color.FromArgb(110, color.R, color.G, color.B));
        HeroRouteBadge.Visibility = Visibility.Visible;
    }

    private Task ApplyLivePreviewFrameAsync(byte[] jpegBytes, bool locked, CancellationToken ct)
    {
        var tcs = new TaskCompletionSource<bool>();
        DispatcherQueue.TryEnqueue(async () =>
        {
            try
            {
                if (ct.IsCancellationRequested || !_isPageLoaded || GetEffectivePreviewMode() != PeerPreviewMode.LiveScreen)
                {
                    tcs.TrySetResult(false);
                    return;
                }

                using var stream = new InMemoryRandomAccessStream();
                await stream.WriteAsync(jpegBytes.AsBuffer());
                stream.Seek(0);

                var bmp = new BitmapImage();
                await bmp.SetSourceAsync(stream);
                if (ct.IsCancellationRequested || !_isPageLoaded)
                {
                    tcs.TrySetResult(false);
                    return;
                }

                _wallpaperFadeStoryboard?.Stop();
                _wallpaperFadeStoryboard = null;
                HeroWallpaperImage.Stretch = Stretch.Uniform;
                HeroWallpaperScale.ScaleX = 1.0;
                HeroWallpaperScale.ScaleY = 1.0;
                HeroWallpaperBackImage.Source = HeroWallpaperImage.Source;
                HeroWallpaperBackImage.Opacity = 0;
                HeroWallpaperImage.Source = bmp;
                HeroWallpaperImage.Opacity = 1.0;
                _showingLiveFrame = true;
                if (HeroLockHintBadge != null)
                {
                    HeroLockHintBadge.Visibility = locked ? Visibility.Visible : Visibility.Collapsed;
                }

                tcs.TrySetResult(true);
            }
            catch
            {
                tcs.TrySetResult(false);
            }
        });
        return tcs.Task;
    }

    private async Task UpdateWallpaperAsync()
    {
        if (HeroWallpaperImage == null || HeroWallpaperBackImage == null) return;
        if (_showingLiveFrame && GetEffectivePreviewMode() == PeerPreviewMode.LiveScreen) return;

        HeroWallpaperImage.Stretch = Stretch.UniformToFill;
        if (HeroWallpaperScale != null)
        {
            HeroWallpaperScale.ScaleX = 1.02;
            HeroWallpaperScale.ScaleY = 1.02;
        }

        var dev = App.Engine.AccountService.FindPeerDevice(_targetDeviceId);
        bool isDark = ActualTheme == ElementTheme.Dark;
        bool isOffline = dev == null || !dev.IsOnline;
        bool isBlurred = dev is { IsBeingControlled: true };
        string? cachedPath = App.Engine.DeviceWallpapers.GetWallpaperPath(_targetDeviceId);
        string identity = WallpaperHelper.GetWallpaperIdentityKey(cachedPath);

        if (_appliedWallpaperDark == isDark &&
            _appliedWallpaperOffline == isOffline &&
            _appliedWallpaperBlurred == isBlurred &&
            string.Equals(_appliedWallpaperIdentity, identity, StringComparison.Ordinal) &&
            HeroWallpaperImage.Source != null)
        {
            return;
        }

        int version = ++_wallpaperVersion;

        var src = await WallpaperHelper.GetHeroWallpaperVariantAsync(
            isDark,
            grayscale: isOffline,
            blur: isBlurred,
            preferSecondary: true,
            decodeWidth: 1280,
            customImagePath: cachedPath);
        if (version != _wallpaperVersion || src == null) return;

        _appliedWallpaperDark = isDark;
        _appliedWallpaperOffline = isOffline;
        _appliedWallpaperBlurred = isBlurred;
        _appliedWallpaperIdentity = identity;

        ApplyHeroWallpaperWithTransition(src);
    }

    private void ApplyHeroWallpaperWithTransition(ImageSource targetSource)
    {
        if (HeroWallpaperImage == null || HeroWallpaperBackImage == null) return;

        if (HeroWallpaperImage.Source == null)
        {
            _wallpaperFadeStoryboard?.Stop();
            HeroWallpaperBackImage.Source = null;
            HeroWallpaperBackImage.Opacity = 0;
            HeroWallpaperImage.Opacity = 0;
            HeroWallpaperImage.Source = targetSource;

            var firstFade = new Storyboard();
            var firstAnim = new DoubleAnimation
            {
                From = 0,
                To = 1.0,
                Duration = new Duration(TimeSpan.FromMilliseconds(380)),
                EasingFunction = new CubicEase { EasingMode = EasingMode.EaseOut }
            };
            Storyboard.SetTarget(firstAnim, HeroWallpaperImage);
            Storyboard.SetTargetProperty(firstAnim, "Opacity");
            firstFade.Children.Add(firstAnim);

            _wallpaperFadeStoryboard = firstFade;
            firstFade.Completed += (_, _) =>
            {
                if (!ReferenceEquals(_wallpaperFadeStoryboard, firstFade)) return;
                HeroWallpaperBackImage.Source = targetSource;
                HeroWallpaperBackImage.Opacity = 1.0;
                HeroWallpaperImage.Opacity = 1.0;
                _wallpaperFadeStoryboard = null;
            };
            firstFade.Begin();
            return;
        }

        if (ReferenceEquals(HeroWallpaperImage.Source, targetSource))
        {
            return;
        }

        if (_wallpaperFadeStoryboard == null || HeroWallpaperImage.Opacity >= 0.45)
        {
            HeroWallpaperBackImage.Source = HeroWallpaperImage.Source;
        }

        HeroWallpaperBackImage.Opacity = 1.0;

        _wallpaperFadeStoryboard?.Stop();
        HeroWallpaperImage.Opacity = 0;
        HeroWallpaperImage.Source = targetSource;

        var storyboard = new Storyboard();
        var fadeAnim = new DoubleAnimation
        {
            From = 0,
            To = 1.0,
            Duration = new Duration(TimeSpan.FromMilliseconds(420)),
            EasingFunction = new CubicEase { EasingMode = EasingMode.EaseInOut }
        };
        Storyboard.SetTarget(fadeAnim, HeroWallpaperImage);
        Storyboard.SetTargetProperty(fadeAnim, "Opacity");
        storyboard.Children.Add(fadeAnim);

        _wallpaperFadeStoryboard = storyboard;
        storyboard.Completed += (_, _) =>
        {
            if (!ReferenceEquals(_wallpaperFadeStoryboard, storyboard)) return;
            HeroWallpaperBackImage.Source = targetSource;
            HeroWallpaperBackImage.Opacity = 1.0;
            HeroWallpaperImage.Opacity = 1.0;
            _wallpaperFadeStoryboard = null;
        };
        storyboard.Begin();
    }

    private void ConnectInteractive_Click(object sender, RoutedEventArgs e)
        => _ = StartSameAccountConnectAsync(viewOnly: false, fileTransferOnly: false);

    private void ConnectViewOnly_Click(object sender, RoutedEventArgs e)
        => _ = StartSameAccountConnectAsync(viewOnly: true, fileTransferOnly: false);

    private void OpenFileTransfer_Click(object sender, RoutedEventArgs e)
    {
        if (App.CurrentApp?.TryOpenFileTransferForActiveSession(_targetDeviceId) == true)
        {
            return;
        }

        _ = StartSameAccountConnectAsync(viewOnly: false, fileTransferOnly: true);
    }

    private void HeroWallpaperArea_DragOver(object sender, DragEventArgs e)
    {
        var dev = App.Engine.AccountService.FindPeerDevice(_targetDeviceId);
        if (dev == null || !dev.IsOnline || !e.DataView.Contains(StandardDataFormats.StorageItems))
        {
            e.AcceptedOperation = DataPackageOperation.None;
            if (HeroFileDropOverlay != null) HeroFileDropOverlay.Visibility = Visibility.Collapsed;
            return;
        }

        e.AcceptedOperation = DataPackageOperation.Copy;
        string devName = string.IsNullOrWhiteSpace(dev.DeviceName)
            ? DeviceIdentity.FormatDeviceId(_targetDeviceId)
            : dev.DeviceName;
        e.DragUIOverride.Caption = $"直接发送到 {devName}";
        e.DragUIOverride.IsCaptionVisible = true;
        e.DragUIOverride.IsGlyphVisible = true;
        if (HeroFileDropTitleText != null)
        {
            HeroFileDropTitleText.Text = $"松开立即发送文件到 {devName}";
        }
        if (HeroFileDropOverlay != null)
        {
            HeroFileDropOverlay.Visibility = Visibility.Visible;
        }
    }

    private void HeroWallpaperArea_DragLeave(object sender, DragEventArgs e)
    {
        if (HeroFileDropOverlay != null)
        {
            HeroFileDropOverlay.Visibility = Visibility.Collapsed;
        }
    }

    private async void HeroWallpaperArea_Drop(object sender, DragEventArgs e)
    {
        if (HeroFileDropOverlay != null)
        {
            HeroFileDropOverlay.Visibility = Visibility.Collapsed;
        }

        if (!e.DataView.Contains(StandardDataFormats.StorageItems)) return;
        try
        {
            var items = await e.DataView.GetStorageItemsAsync();
            var paths = new List<string>();
            foreach (var item in items)
            {
                if (!string.IsNullOrWhiteSpace(item.Path) &&
                    (File.Exists(item.Path) || Directory.Exists(item.Path)))
                {
                    paths.Add(item.Path);
                }
            }

            if (paths.Count == 0) return;

            if (App.CurrentApp?.TrySendFilesToActiveFileTransferWindow(_targetDeviceId, paths) == true)
            {
                return;
            }

            App.CurrentApp?.SetPendingAutoSendPaths(paths);
            await StartSameAccountConnectAsync(viewOnly: false, fileTransferOnly: true);
        }
        catch (Exception ex)
        {
            App.Engine.Logging.Warn($"PeerDevicePage card drop failed: {ex.Message}");
        }
    }

    private async void ConfigureAutoPassword_Click(object sender, RoutedEventArgs e)
    {
        if (XamlRoot == null || string.IsNullOrWhiteSpace(_targetDeviceId)) return;
        var dev = App.Engine.AccountService.FindPeerDevice(_targetDeviceId);
        bool changed = await PeerPasswordDialogHelper.ShowAsync(
            XamlRoot, ActualTheme, _targetDeviceId, dev?.DeviceName);
        if (changed)
        {
            UpdateDockCooldownState();
        }
    }

    private async Task StartSameAccountConnectAsync(bool viewOnly, bool fileTransferOnly = false)
    {
        if (_isConnecting || App.Engine.Coordinator.IsHostStreaming ||
            App.Engine.Coordinator.RemainingConnectCooldownMs > 0)
        {
            UpdateDockCooldownState();
            return;
        }

        _isConnecting = true;
        UpdateDockCooldownState();

        using var cts = new CancellationTokenSource();
        try
        {
            var connectTask =
                App.Engine.Coordinator.ConnectToSameAccountDeviceAsync(_targetDeviceId, viewOnly, cts.Token,
                    fileTransferOnly: fileTransferOnly);
            if (connectTask.IsCompleted)
            {
                var (okImm, msgImm) = await connectTask;
                if (!okImm) await ShowErrorDialogAsync(msgImm);
                return;
            }

            var progressRing = new ProgressRing
                { IsActive = true, Width = 22, Height = 22, VerticalAlignment = VerticalAlignment.Center };
            var stageText = new TextBlock
            {
                Text = LocalizationService.GetString("Assist_Connecting"),
                FontSize = 13,
                TextWrapping = TextWrapping.Wrap,
                VerticalAlignment = VerticalAlignment.Center
            };
            var statusRow = new Grid { ColumnSpacing = 12, MinWidth = 300, MaxWidth = 420 };
            statusRow.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
            statusRow.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            Grid.SetColumn(progressRing, 0);
            Grid.SetColumn(stageText, 1);
            statusRow.Children.Add(progressRing);
            statusRow.Children.Add(stageText);

            var dlg = new ContentDialog
            {
                XamlRoot = XamlRoot,
                RequestedTheme = ActualTheme,
                Title = LocalizationService.GetString("Assist_ConnectingTitle"),
                Content = statusRow,
                CloseButtonText = LocalizationService.GetString("Assist_CancelBtn"),
                DefaultButton = ContentDialogButton.Close
            };

            bool userCanceled = false;
            bool closedForStream = false;
            bool switchedToError = false;

            _activeStageSink = s =>
            {
                if (!switchedToError && !closedForStream) stageText.Text = s;
            };
            _activeStreamStartedSink = () =>
            {
                if (!closedForStream && !switchedToError)
                {
                    closedForStream = true;
                    dlg.Hide();
                }
            };
            dlg.Closing += (_, _) =>
            {
                if (!closedForStream && !switchedToError)
                {
                    userCanceled = true;
                    cts.Cancel();
                }
            };

            var dialogTask = dlg.ShowAsync().AsTask();
            var finished = await Task.WhenAny(connectTask, dialogTask);
            if (finished == connectTask)
            {
                var (ok, msg) = await connectTask;
                if (!ok && !userCanceled && !closedForStream)
                {
                    switchedToError = true;
                    progressRing.IsActive = false;
                    progressRing.Visibility = Visibility.Collapsed;
                    statusRow.ColumnSpacing = 0;
                    dlg.Title = LocalizationService.GetString("Assist_ErrorTitle");
                    stageText.Text = msg;
                    dlg.CloseButtonText = LocalizationService.GetString("Assist_OkBtn");
                    await dialogTask;
                }
                else
                {
                    closedForStream = true;
                    dlg.Hide();
                    await dialogTask;
                }
            }
            else
            {
                await dialogTask;
                var (ok, msg) = await connectTask;
                if (!ok && !userCanceled) await ShowErrorDialogAsync(msg);
            }
        }
        catch (Exception ex)
        {
            await ShowErrorDialogAsync(ex.Message);
        }
        finally
        {
            _activeStageSink = null;
            _activeStreamStartedSink = null;
            _isConnecting = false;
            UpdateDockCooldownState();
        }
    }

    private async void DisconnectPeerSession_Click(object sender, RoutedEventArgs e)
    {
        await App.Engine.Coordinator.ForceDisconnectAccountDeviceAsync(_targetDeviceId);
        await App.Engine.AccountService.RefreshDevicesAsync();
    }

    private async void BlacklistController_Click(object sender, RoutedEventArgs e)
    {
        var dev = App.Engine.AccountService.FindPeerDevice(_targetDeviceId);
        if (dev != null && IsSelfAccountController(dev)) return;
        await App.Engine.Coordinator.BlacklistControllerOnDeviceAsync(_targetDeviceId);
        await App.Engine.AccountService.RefreshDevicesAsync();
    }

    private async void RenamePeerDevice_Click(object sender, RoutedEventArgs e)
    {
        if (XamlRoot == null || App.Engine.Coordinator.IsHostStreaming) return;
        var dev = App.Engine.AccountService.FindPeerDevice(_targetDeviceId);
        if (dev == null) return;

        var (updated, _) = await DeviceRenameDialogHelper.ShowAsync(XamlRoot, ActualTheme, dev);
        if (updated)
        {
            RefreshPeerDeviceState();
            App.MainWindowInstance?.SyncSameAccountPeerNavItems();
        }
    }

    private void CopyDeviceId_Click(object sender, RoutedEventArgs e)
    {
        var dp = new DataPackage();
        dp.SetText(DeviceIdentity.FormatDeviceId(_targetDeviceId));
        Clipboard.SetContent(dp);
    }

    private async void RefreshDevice_Click(object sender, RoutedEventArgs e)
    {
        await App.Engine.AccountService.RefreshDevicesAsync();
    }

    private void ManageDevices_Click(object sender, RoutedEventArgs e)
        => App.MainWindowInstance?.NavigateToSettings("Devices");

    private void PowerWake_Click(object sender, RoutedEventArgs e)
        => _ = ExecuteRemotePowerActionAsync("wake", requireConfirm: false);

    private void PowerRestart_Click(object sender, RoutedEventArgs e)
        => _ = ExecuteRemotePowerActionAsync("restart", requireConfirm: true);

    private void PowerShutdown_Click(object sender, RoutedEventArgs e)
        => _ = ExecuteRemotePowerActionAsync("shutdown", requireConfirm: true);

    private async Task ExecuteRemotePowerActionAsync(string action, bool requireConfirm)
    {
        if (_isPowerBusy || XamlRoot == null) return;
        var dev = App.Engine.AccountService.FindPeerDevice(_targetDeviceId);
        if (dev == null || !dev.IsComputerDevice || !dev.AllowRemotePower) return;

        _isPowerBusy = true;
        UpdateDockPowerState(dev);
        try
        {
            await RemotePowerDialogHelper.ExecuteAsync(XamlRoot, ActualTheme, dev, action, requireConfirm);
        }
        finally
        {
            _isPowerBusy = false;
            RefreshPeerDeviceState();
        }
    }

    private async Task ShowErrorDialogAsync(string message)
    {
        if (XamlRoot == null) return;
        var dlg = new ContentDialog
        {
            XamlRoot = XamlRoot,
            RequestedTheme = ActualTheme,
            Title = LocalizationService.GetString("Assist_ErrorTitle"),
            Content = new ScrollViewer
            {
                MaxHeight = 260,
                HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled,
                VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
                Content = new TextBlock
                {
                    Text = message,
                    FontSize = 13,
                    TextWrapping = TextWrapping.Wrap,
                    IsTextSelectionEnabled = true,
                    MinWidth = 300,
                    MaxWidth = 420
                }
            },
            CloseButtonText = LocalizationService.GetString("Assist_OkBtn"),
            DefaultButton = ContentDialogButton.Close
        };
        await dlg.ShowAsync();
    }
}