using System.Runtime.InteropServices.WindowsRuntime;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Imaging;
using Osmium.App.Helpers;
using Osmium.Core.Models;
using Osmium.Core.Network;
using Osmium.Core.Services;
using Windows.ApplicationModel.DataTransfer;
using Windows.Storage.Streams;
using Windows.UI;

namespace Osmium.App.Views;

public sealed partial class RemoteHomePage : Page
{
    private readonly Dictionary<string, Image> _wallPreviewImages = new(StringComparer.Ordinal);
    private readonly Dictionary<string, Border> _wallRouteBadges = new(StringComparer.Ordinal);
    private readonly Dictionary<string, TextBlock> _wallRouteLabels = new(StringComparer.Ordinal);
    private readonly Dictionary<string, Microsoft.UI.Xaml.Shapes.Ellipse> _wallRouteDots = new(StringComparer.Ordinal);
    private CancellationTokenSource? _wallPreviewCts;
    private int _lastWallRenderedColumns = -1;
    private bool _homeOptimizeBusy;
    private bool _isWallConnecting;

    private void UpdateHomeReadinessBar(NetworkReadinessSnapshot snap)
    {
        if (HomeReadinessBar == null || HomeReadinessDot == null || HomeReadinessSummaryText == null) return;

        bool ready = snap.FirewallChecked && snap.FirewallAllowed && (!snap.UpnpAttempted || snap.UpnpMapped || snap.UpnpBehindCgnat);
        HomeReadinessDot.Fill = new SolidColorBrush(ready
            ? Color.FromArgb(255, 34, 197, 94)
            : Color.FromArgb(255, 245, 158, 11));

        HomeReadinessTitle.Text = ready
            ? $"网络打洞已就绪 · 固定 UDP {snap.PreferredUdpPort}"
            : $"网络可进一步优化 · 固定 UDP {snap.PreferredUdpPort}";
        HomeReadinessSummaryText.Text = snap.OverallSummary;

        if (HomeOneClickOptimizeBtn != null)
        {
            HomeOneClickOptimizeBtn.IsEnabled = !_homeOptimizeBusy;
            HomeOneClickOptimizeBtn.Content = _homeOptimizeBusy
                ? "配置中..."
                : (snap.NeedsAttention ? "一键配好" : "重新优化");
        }
    }

    private async void HomeOneClickOptimize_Click(object sender, RoutedEventArgs e)
    {
        if (_homeOptimizeBusy) return;
        _homeOptimizeBusy = true;
        UpdateHomeReadinessBar(App.Engine.NetworkAutoConfig.CurrentSnapshot);
        try
        {
            var (_, _, snap) = await App.Engine.NetworkAutoConfig.ApplyOneClickOptimizationAsync();
            UpdateHomeReadinessBar(snap);
        }
        finally
        {
            _homeOptimizeBusy = false;
            UpdateHomeReadinessBar(App.Engine.NetworkAutoConfig.CurrentSnapshot);
        }
    }

    private void HomeOpenNetworkSettings_Click(object sender, RoutedEventArgs e)
        => App.MainWindowInstance?.NavigateToSettings("Network");

    private void WallColumnMode_Click(object sender, RoutedEventArgs e)
    {
        if (sender is not Button btn || !int.TryParse(btn.Tag?.ToString(), out int colMode)) return;
        App.Engine.SettingsService.Settings.DeviceWallColumns = colMode;
        App.Engine.SettingsService.SaveSettings();
        _lastWallRenderedColumns = -1;
        RenderDeviceWall();
    }

    private async void WallRefresh_Click(object sender, RoutedEventArgs e)
    {
        WallRefreshBtn.IsEnabled = false;
        try
        {
            await App.Engine.AccountService.RefreshDevicesAsync();
            RenderDeviceWall();
            RestartDeviceWallPreviewLoop();
        }
        finally
        {
            WallRefreshBtn.IsEnabled = true;
        }
    }

    private void DeviceWallGrid_SizeChanged(object sender, SizeChangedEventArgs e)
    {
        int targetCols = ResolveWallColumns(e.NewSize.Width);
        if (targetCols != _lastWallRenderedColumns && DeviceWallSection.Visibility == Visibility.Visible)
        {
            RenderDeviceWall();
        }
    }

    private int ResolveWallColumns(double availableWidth)
    {
        int pref = App.Engine.SettingsService.Settings.DeviceWallColumns;
        if (pref is 2 or 3) return pref;
        if (availableWidth <= 0) availableWidth = ActualWidth > 0 ? ActualWidth - 64 : 860;
        if (availableWidth >= 980) return 3;
        if (availableWidth >= 560) return 2;
        return 1;
    }

    private void UpdateWallColumnToggleStyles()
    {
        int pref = App.Engine.SettingsService.Settings.DeviceWallColumns;
        Style? accent = Application.Current.Resources.TryGetValue("AccentButtonStyle", out var obj) ? obj as Style : null;
        if (WallColAutoBtn != null) WallColAutoBtn.Style = pref == 0 ? accent : null;
        if (WallCol2Btn != null) WallCol2Btn.Style = pref == 2 ? accent : null;
        if (WallCol3Btn != null) WallCol3Btn.Style = pref == 3 ? accent : null;
    }

    private List<AccountDeviceDto> GetOrderedPeerDevices()
    {
        if (!App.Engine.AccountService.IsLoggedIn) return [];
        string localId = DeviceIdentity.NormalizeDeviceId(App.Engine.SettingsService.Identity.DeviceId);
        return App.Engine.AccountService.SameAccountDevices
            .Where(d => !string.IsNullOrWhiteSpace(d.DeviceId) &&
                        !string.Equals(DeviceIdentity.NormalizeDeviceId(d.DeviceId), localId, StringComparison.Ordinal))
            .OrderByDescending(d => d.IsOnline)
            .ThenByDescending(d => d.IsBeingControlled)
            .ThenBy(d => string.IsNullOrWhiteSpace(d.DeviceName) ? d.DeviceId : d.DeviceName, StringComparer.OrdinalIgnoreCase)
            .ToList();
    }

    private void RenderDeviceWall()
    {
        if (DeviceWallSection == null || DeviceWallGrid == null) return;

        UpdateWallColumnToggleStyles();
        var peers = GetOrderedPeerDevices();
        if (peers.Count == 0)
        {
            DeviceWallSection.Visibility = Visibility.Collapsed;
            DeviceWallGrid.Children.Clear();
            _wallPreviewImages.Clear();
            _wallRouteBadges.Clear();
            _wallRouteLabels.Clear();
            _wallRouteDots.Clear();
            return;
        }

        DeviceWallSection.Visibility = Visibility.Visible;
        int onlineCount = peers.Count(p => p.IsOnline);
        if (DeviceWallCountText != null)
        {
            DeviceWallCountText.Text = $"{onlineCount} / {peers.Count} 台在线";
        }

        int cols = ResolveWallColumns(DeviceWallGrid.ActualWidth);
        _lastWallRenderedColumns = cols;
        int rows = (peers.Count + cols - 1) / cols;

        DeviceWallGrid.Children.Clear();
        DeviceWallGrid.ColumnDefinitions.Clear();
        DeviceWallGrid.RowDefinitions.Clear();
        _wallPreviewImages.Clear();
        _wallRouteBadges.Clear();
        _wallRouteLabels.Clear();
        _wallRouteDots.Clear();

        for (int c = 0; c < cols; c++)
        {
            DeviceWallGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        }
        for (int r = 0; r < rows; r++)
        {
            DeviceWallGrid.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        }

        bool isDark = ActualTheme == ElementTheme.Dark;
        for (int i = 0; i < peers.Count; i++)
        {
            var card = BuildDeviceWallCard(peers[i], isDark);
            Grid.SetRow(card, i / cols);
            Grid.SetColumn(card, i % cols);
            DeviceWallGrid.Children.Add(card);
        }
    }

    private FrameworkElement BuildDeviceWallCard(AccountDeviceDto dev, bool isDark)
    {
        string normId = DeviceIdentity.NormalizeDeviceId(dev.DeviceId);
        string displayName = string.IsNullOrWhiteSpace(dev.DeviceName)
            ? DeviceIdentity.FormatDeviceId(normId)
            : dev.DeviceName;

        var cardBrush = Application.Current.Resources.TryGetValue("OsmiumCardBrush", out var cb) && cb is Brush b1
            ? b1
            : new SolidColorBrush(isDark ? Color.FromArgb(255, 32, 34, 40) : Color.FromArgb(255, 255, 255, 255));
        var borderBrush = Application.Current.Resources.TryGetValue("OsmiumCardBorderBrush", out var bb) && bb is Brush b2
            ? b2
            : new SolidColorBrush(Color.FromArgb(40, 128, 128, 128));
        var dividerBrush = Application.Current.Resources.TryGetValue("OsmiumDividerBrush", out var db) && db is Brush b3
            ? b3
            : new SolidColorBrush(Color.FromArgb(30, 128, 128, 128));

        var outer = new Border
        {
            CornerRadius = new CornerRadius(12),
            Background = cardBrush,
            BorderBrush = borderBrush,
            BorderThickness = new Thickness(1),
            AllowDrop = true
        };

        var rootGrid = new Grid();
        rootGrid.RowDefinitions.Add(new RowDefinition { Height = new GridLength(148) });
        rootGrid.RowDefinitions.Add(new RowDefinition { Height = new GridLength(42) });

        // Top Preview Area
        var previewGrid = new Grid
        {
            Background = new SolidColorBrush(Color.FromArgb(255, 16, 19, 25)),
            CornerRadius = new CornerRadius(11, 11, 0, 0)
        };

        var previewImg = new Image
        {
            Stretch = Stretch.UniformToFill,
            HorizontalAlignment = HorizontalAlignment.Center,
            VerticalAlignment = VerticalAlignment.Center,
            Opacity = dev.IsOnline ? 1.0 : 0.48
        };
        _wallPreviewImages[normId] = previewImg;
        _ = LoadInitialWallThumbnailAsync(normId, previewImg, isDark, !dev.IsOnline);
        previewGrid.Children.Add(previewImg);

        // Clickable overlay to connect desktop directly
        var vignette = new LinearGradientBrush
        {
            StartPoint = new Windows.Foundation.Point(0.5, 0),
            EndPoint = new Windows.Foundation.Point(0.5, 1)
        };
        vignette.GradientStops.Add(new GradientStop { Color = Color.FromArgb(55, 0, 0, 0), Offset = 0.0 });
        vignette.GradientStops.Add(new GradientStop { Color = Color.FromArgb(20, 0, 0, 0), Offset = 0.45 });
        vignette.GradientStops.Add(new GradientStop { Color = Color.FromArgb(190, 0, 0, 0), Offset = 1.0 });

        bool sigOffline = App.Engine.Signaling.State != SignalingConnectionState.Connected;
        bool canCardConnect = dev.AllowRemote && (dev.IsOnline || sigOffline);
        bool canCardFiles = dev.IsOnline || (sigOffline && dev.AllowRemote);

        var clickBtn = new Button
        {
            HorizontalAlignment = HorizontalAlignment.Stretch,
            VerticalAlignment = VerticalAlignment.Stretch,
            HorizontalContentAlignment = HorizontalAlignment.Stretch,
            VerticalContentAlignment = VerticalAlignment.Bottom,
            Background = vignette,
            BorderThickness = new Thickness(0),
            Padding = new Thickness(12, 8, 12, 10),
            CornerRadius = new CornerRadius(11, 11, 0, 0),
            IsEnabled = canCardConnect
        };
        var titleStack = new StackPanel { Spacing = 2 };
        titleStack.Children.Add(new TextBlock
        {
            Text = displayName,
            FontSize = 14.5,
            FontWeight = FontWeights.SemiBold,
            Foreground = new SolidColorBrush(Color.FromArgb(255, 255, 255, 255)),
            TextTrimming = TextTrimming.CharacterEllipsis,
            TextWrapping = TextWrapping.NoWrap
        });
        string osPart = string.IsNullOrWhiteSpace(dev.OsVersion) ? DeviceIdentity.FormatDeviceId(normId) : $"{DeviceIdentity.FormatDeviceId(normId)} · {dev.OsVersion}";
        titleStack.Children.Add(new TextBlock
        {
            Text = osPart,
            FontSize = 11,
            Foreground = new SolidColorBrush(Color.FromArgb(205, 226, 232, 240)),
            TextTrimming = TextTrimming.CharacterEllipsis,
            TextWrapping = TextWrapping.NoWrap
        });
        clickBtn.Content = titleStack;
        clickBtn.Click += (_, _) => _ = ConnectWallDeviceAsync(normId, fileTransferOnly: false);
        ToolTipService.SetToolTip(clickBtn, dev.IsOnline ? $"点击直接进入 {displayName} 桌面，或拖拽文件到此卡片直接发送" : $"{displayName} 当前离线");
        previewGrid.Children.Add(clickBtn);

        // Top-left status pill
        var statusColor = dev.IsBeingControlled
            ? Color.FromArgb(255, 239, 68, 68)
            : (dev.IsOnline ? Color.FromArgb(255, 34, 197, 94) : Color.FromArgb(255, 148, 163, 184));
        var statusPill = new Border
        {
            Background = new SolidColorBrush(Color.FromArgb(175, 11, 14, 20)),
            BorderBrush = new SolidColorBrush(Color.FromArgb(80, statusColor.R, statusColor.G, statusColor.B)),
            BorderThickness = new Thickness(1),
            CornerRadius = new CornerRadius(10),
            Padding = new Thickness(8, 3, 8, 3),
            HorizontalAlignment = HorizontalAlignment.Left,
            VerticalAlignment = VerticalAlignment.Top,
            Margin = new Thickness(9),
            IsHitTestVisible = false
        };
        var statusRow = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 5 };
        statusRow.Children.Add(new Microsoft.UI.Xaml.Shapes.Ellipse { Width = 6, Height = 6, Fill = new SolidColorBrush(statusColor) });
        statusRow.Children.Add(new TextBlock
        {
            Text = dev.IsBeingControlled ? "控制中" : (dev.IsOnline ? "在线" : "离线"),
            FontSize = 11,
            FontWeight = FontWeights.Medium,
            Foreground = new SolidColorBrush(Color.FromArgb(255, 255, 255, 255))
        });
        statusPill.Child = statusRow;
        previewGrid.Children.Add(statusPill);

        // Top-right route pill
        var routeDot = new Microsoft.UI.Xaml.Shapes.Ellipse { Width = 6, Height = 6, Fill = new SolidColorBrush(Color.FromArgb(255, 56, 189, 248)) };
        var routeLabel = new TextBlock { FontSize = 11, FontWeight = FontWeights.Medium, Foreground = new SolidColorBrush(Color.FromArgb(255, 255, 255, 255)) };
        var routeRow = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 5 };
        routeRow.Children.Add(routeDot);
        routeRow.Children.Add(routeLabel);
        var routeBadge = new Border
        {
            Background = new SolidColorBrush(Color.FromArgb(175, 11, 14, 20)),
            BorderBrush = new SolidColorBrush(Color.FromArgb(90, 56, 189, 248)),
            BorderThickness = new Thickness(1),
            CornerRadius = new CornerRadius(10),
            Padding = new Thickness(8, 3, 8, 3),
            HorizontalAlignment = HorizontalAlignment.Right,
            VerticalAlignment = VerticalAlignment.Top,
            Margin = new Thickness(9),
            Visibility = Visibility.Collapsed,
            IsHitTestVisible = false,
            Child = routeRow
        };
        _wallRouteBadges[normId] = routeBadge;
        _wallRouteLabels[normId] = routeLabel;
        _wallRouteDots[normId] = routeDot;
        ApplyWallRouteBadge(normId);
        previewGrid.Children.Add(routeBadge);

        // Drag-to-send drop overlay
        var dropOverlay = new Border
        {
            Visibility = Visibility.Collapsed,
            Background = new SolidColorBrush(Color.FromArgb(215, 11, 18, 32)),
            BorderBrush = new SolidColorBrush(Color.FromArgb(255, 56, 189, 248)),
            BorderThickness = new Thickness(2),
            CornerRadius = new CornerRadius(10),
            Margin = new Thickness(4),
            IsHitTestVisible = false
        };
        var dropStack = new StackPanel
        {
            HorizontalAlignment = HorizontalAlignment.Center,
            VerticalAlignment = VerticalAlignment.Center,
            Spacing = 4
        };
        dropStack.Children.Add(new FontIcon
        {
            Glyph = "\uE898",
            FontSize = 22,
            Foreground = new SolidColorBrush(Color.FromArgb(255, 56, 189, 248)),
            HorizontalAlignment = HorizontalAlignment.Center
        });
        dropStack.Children.Add(new TextBlock
        {
            Text = $"松开发送到 {displayName}",
            FontSize = 13,
            FontWeight = FontWeights.SemiBold,
            Foreground = new SolidColorBrush(Color.FromArgb(255, 255, 255, 255)),
            HorizontalAlignment = HorizontalAlignment.Center
        });
        dropOverlay.Child = dropStack;
        previewGrid.Children.Add(dropOverlay);

        outer.DragOver += (_, args) =>
        {
            if (!dev.IsOnline || !args.DataView.Contains(StandardDataFormats.StorageItems))
            {
                args.AcceptedOperation = DataPackageOperation.None;
                dropOverlay.Visibility = Visibility.Collapsed;
                return;
            }
            args.AcceptedOperation = DataPackageOperation.Copy;
            args.DragUIOverride.Caption = $"发送到 {displayName}";
            args.DragUIOverride.IsCaptionVisible = true;
            dropOverlay.Visibility = Visibility.Visible;
        };
        outer.DragLeave += (_, _) => dropOverlay.Visibility = Visibility.Collapsed;
        outer.Drop += async (_, args) =>
        {
            dropOverlay.Visibility = Visibility.Collapsed;
            if (!dev.IsOnline || !args.DataView.Contains(StandardDataFormats.StorageItems)) return;
            try
            {
                var items = await args.DataView.GetStorageItemsAsync();
                var paths = new List<string>();
                foreach (var it in items)
                {
                    if (!string.IsNullOrWhiteSpace(it.Path) && (File.Exists(it.Path) || Directory.Exists(it.Path)))
                    {
                        paths.Add(it.Path);
                    }
                }
                if (paths.Count == 0) return;

                if (App.CurrentApp?.TrySendFilesToActiveFileTransferWindow(normId, paths) == true)
                {
                    return;
                }
                App.CurrentApp?.SetPendingAutoSendPaths(paths);
                await ConnectWallDeviceAsync(normId, fileTransferOnly: true);
            }
            catch (Exception ex)
            {
                App.Engine.Logging.Warn($"Wall card file drop failed: {ex.Message}");
            }
        };

        Grid.SetRow(previewGrid, 0);
        rootGrid.Children.Add(previewGrid);

        // Bottom Action Bar
        var actionBar = new Border
        {
            BorderBrush = dividerBrush,
            BorderThickness = new Thickness(0, 1, 0, 0),
            Padding = new Thickness(6, 0, 6, 0)
        };
        var actionGrid = new Grid();
        actionGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        actionGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        if (dev.IsComputerDevice)
        {
            actionGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        }
        actionGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

        Button MakeMiniAction(string glyph, string text, bool enabled, RoutedEventHandler onClick)
        {
            var sp = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 5 };
            sp.Children.Add(new FontIcon { Glyph = glyph, FontSize = 12.5 });
            sp.Children.Add(new TextBlock { Text = text, FontSize = 12 });
            var b = new Button
            {
                Content = sp,
                Background = new SolidColorBrush(Color.FromArgb(0, 0, 0, 0)),
                BorderThickness = new Thickness(0),
                HorizontalAlignment = HorizontalAlignment.Stretch,
                VerticalAlignment = VerticalAlignment.Stretch,
                CornerRadius = new CornerRadius(6),
                Padding = new Thickness(4, 4, 4, 4),
                IsEnabled = enabled
            };
            b.Click += onClick;
            return b;
        }

        int colIdx = 0;
        var btnConnect = MakeMiniAction("\uE7F4", sigOffline ? "直连" : "控屏", canCardConnect,
            (_, _) => _ = ConnectWallDeviceAsync(normId, fileTransferOnly: false));
        Grid.SetColumn(btnConnect, colIdx++);
        actionGrid.Children.Add(btnConnect);

        var btnFiles = MakeMiniAction("\uE8B7", "传文件", canCardFiles,
            (_, _) =>
            {
                if (App.CurrentApp?.TryOpenFileTransferForActiveSession(normId) == true) return;
                _ = ConnectWallDeviceAsync(normId, fileTransferOnly: true);
            });
        Grid.SetColumn(btnFiles, colIdx++);
        actionGrid.Children.Add(btnFiles);

        if (dev.IsComputerDevice)
        {
            var btnAgent = MakeMiniAction("\uE99A", "Agent", dev.IsOnline,
                (_, _) =>
                {
                    var win = new AgentMonitorWindow(normId, displayName);
                    win.Activate();
                });
            Grid.SetColumn(btnAgent, colIdx++);
            actionGrid.Children.Add(btnAgent);
        }

        var btnDetail = new Button
        {
            Content = new FontIcon { Glyph = "\uE76C", FontSize = 12 },
            Background = new SolidColorBrush(Color.FromArgb(0, 0, 0, 0)),
            BorderThickness = new Thickness(0),
            VerticalAlignment = VerticalAlignment.Stretch,
            CornerRadius = new CornerRadius(6),
            Padding = new Thickness(8, 4, 8, 4)
        };
        ToolTipService.SetToolTip(btnDetail, "打开设备详情页");
        btnDetail.Click += (_, _) => App.MainWindowInstance?.NavigateToPeerDevice(normId);
        Grid.SetColumn(btnDetail, colIdx);
        actionGrid.Children.Add(btnDetail);

        actionBar.Child = actionGrid;
        Grid.SetRow(actionBar, 1);
        rootGrid.Children.Add(actionBar);

        outer.Child = rootGrid;
        return outer;
    }

    private async Task LoadInitialWallThumbnailAsync(string normId, Image img, bool isDark, bool isOffline)
    {
        try
        {
            string? cachedPath = App.Engine.DeviceWallpapers.GetWallpaperPath(normId);
            var src = await WallpaperHelper.GetHeroWallpaperVariantAsync(
                isDark,
                grayscale: isOffline,
                blur: false,
                preferSecondary: true,
                decodeWidth: 640,
                customImagePath: cachedPath);
            if (src != null && img.Source == null)
            {
                img.Source = src;
            }
        }
        catch
        {
        }
    }

    private void ApplyWallRouteBadge(string normId)
    {
        if (!_wallRouteBadges.TryGetValue(normId, out var badge) ||
            !_wallRouteLabels.TryGetValue(normId, out var label) ||
            !_wallRouteDots.TryGetValue(normId, out var dot))
        {
            return;
        }

        var info = App.Engine.QuickLaunch.GetPeerRouteBadge(normId);
        if (info == null)
        {
            badge.Visibility = Visibility.Collapsed;
            return;
        }

        label.Text = info.Value.Label;
        var color = info.Value.RouteCode switch
        {
            1 => Color.FromArgb(255, 34, 197, 94),
            2 => Color.FromArgb(255, 20, 184, 166),
            4 => Color.FromArgb(255, 245, 158, 11),
            5 => Color.FromArgb(255, 56, 189, 248),
            _ => Color.FromArgb(255, 96, 165, 250)
        };
        dot.Fill = new SolidColorBrush(color);
        badge.BorderBrush = new SolidColorBrush(Color.FromArgb(110, color.R, color.G, color.B));
        badge.Visibility = Visibility.Visible;
    }

    private void StartDeviceWallPreviewLoop()
    {
        StopDeviceWallPreviewLoop();
        var cts = new CancellationTokenSource();
        _wallPreviewCts = cts;
        _ = RunDeviceWallPreviewLoopAsync(cts.Token);
    }

    private void RestartDeviceWallPreviewLoop() => StartDeviceWallPreviewLoop();

    private void StopDeviceWallPreviewLoop()
    {
        try { _wallPreviewCts?.Cancel(); } catch { }
        try { _wallPreviewCts?.Dispose(); } catch { }
        _wallPreviewCts = null;
    }

    private async Task RunDeviceWallPreviewLoopAsync(CancellationToken ct)
    {
        while (!ct.IsCancellationRequested)
        {
            try
            {
                if (!App.Engine.Coordinator.IsAnyRemoteSessionActive)
                {
                    var onlinePeers = GetOrderedPeerDevices()
                        .Where(p => p.IsOnline && p.AllowRemote)
                        .Take(6)
                        .ToList();

                    foreach (var peer in onlinePeers)
                    {
                        if (ct.IsCancellationRequested || App.Engine.Coordinator.IsAnyRemoteSessionActive) break;
                        string normId = DeviceIdentity.NormalizeDeviceId(peer.DeviceId);
                        bool wantLive = App.Engine.SettingsService.Settings.GetEffectivePeerPreviewMode(normId) == PeerPreviewMode.LiveScreen;
                        var (ok, bytes, _, _) = await App.Engine.QuickLaunch.FetchRemotePreviewAsync(normId, liveScreen: wantLive, ct);
                        if (ct.IsCancellationRequested) break;

                        DispatcherQueue.TryEnqueue(() => ApplyWallRouteBadge(normId));
                        if (ok && bytes != null && bytes.Length > 0)
                        {
                            if (!wantLive)
                            {
                                App.Engine.DeviceWallpapers.SaveWallpaper(normId, bytes);
                            }
                            await ApplyWallLiveThumbnailAsync(normId, bytes, ct);
                        }

                        await Task.Delay(450, ct);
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
                await Task.Delay(3500, ct);
            }
            catch (OperationCanceledException)
            {
                break;
            }
        }
    }

    private Task ApplyWallLiveThumbnailAsync(string normId, byte[] jpegBytes, CancellationToken ct)
    {
        var tcs = new TaskCompletionSource<bool>();
        DispatcherQueue.TryEnqueue(async () =>
        {
            try
            {
                if (ct.IsCancellationRequested || !_wallPreviewImages.TryGetValue(normId, out var img))
                {
                    tcs.TrySetResult(false);
                    return;
                }
                using var stream = new InMemoryRandomAccessStream();
                await stream.WriteAsync(jpegBytes.AsBuffer());
                stream.Seek(0);
                var bmp = new BitmapImage();
                await bmp.SetSourceAsync(stream);
                if (!ct.IsCancellationRequested)
                {
                    img.Stretch = Stretch.UniformToFill;
                    img.Source = bmp;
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

    private async Task ConnectWallDeviceAsync(string targetDeviceId, bool fileTransferOnly)
    {
        if (_isWallConnecting || App.Engine.Coordinator.IsHostStreaming || App.Engine.Coordinator.RemainingConnectCooldownMs > 0)
            return;

        _isWallConnecting = true;
        using var cts = new CancellationTokenSource();
        Action<string>? stageHandler = null;
        Action? streamStartedHandler = null;
        try
        {
            var connectTask = App.Engine.Coordinator.ConnectToSameAccountDeviceAsync(
                targetDeviceId,
                viewOnly: false,
                ct: cts.Token,
                fileTransferOnly: fileTransferOnly);

            if (connectTask.IsCompleted)
            {
                var (okImm, msgImm) = await connectTask;
                if (!okImm && !string.IsNullOrWhiteSpace(msgImm) && XamlRoot != null)
                {
                    await ShowWallErrorDialogAsync(msgImm);
                }
                return;
            }

            if (XamlRoot == null)
            {
                await connectTask;
                return;
            }

            var progressRing = new ProgressRing
                { IsActive = true, Width = 22, Height = 22, VerticalAlignment = VerticalAlignment.Center };
            var stageText = new TextBlock
            {
                Text = "正在连接设备...",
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
                Title = "正在建立连接",
                Content = statusRow,
                CloseButtonText = "取消",
                DefaultButton = ContentDialogButton.Close
            };

            bool userCanceled = false;
            bool closedForStream = false;
            bool switchedToError = false;

            stageHandler = s => DispatcherQueue.TryEnqueue(() =>
            {
                if (!switchedToError && !closedForStream) stageText.Text = s;
            });
            streamStartedHandler = () => DispatcherQueue.TryEnqueue(() =>
            {
                if (!closedForStream && !switchedToError)
                {
                    closedForStream = true;
                    try { dlg.Hide(); } catch { }
                }
            });
            App.Engine.Coordinator.ClientStageUpdated += stageHandler;
            App.Engine.Coordinator.ClientStreamStarted += streamStartedHandler;

            dlg.Closing += (_, _) =>
            {
                if (!closedForStream && !switchedToError)
                {
                    userCanceled = true;
                    try { cts.Cancel(); } catch { }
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
                    dlg.Title = "连接提示";
                    stageText.Text = string.IsNullOrWhiteSpace(msg) ? "连接失败，请重试" : msg;
                    dlg.CloseButtonText = "确定";
                    await dialogTask;
                }
                else
                {
                    closedForStream = true;
                    try { dlg.Hide(); } catch { }
                    await dialogTask;
                }
            }
            else
            {
                await dialogTask;
                var (ok, msg) = await connectTask;
                if (!ok && !userCanceled && !string.IsNullOrWhiteSpace(msg))
                {
                    await ShowWallErrorDialogAsync(msg);
                }
            }
        }
        catch (Exception ex)
        {
            App.Engine.Logging.Warn($"ConnectWallDeviceAsync failed: {ex.Message}");
        }
        finally
        {
            if (stageHandler != null) App.Engine.Coordinator.ClientStageUpdated -= stageHandler;
            if (streamStartedHandler != null) App.Engine.Coordinator.ClientStreamStarted -= streamStartedHandler;
            _isWallConnecting = false;
            UpdateHostStatusPill();
        }
    }

    private async Task ShowWallErrorDialogAsync(string message)
    {
        if (XamlRoot == null) return;
        var dlg = new ContentDialog
        {
            XamlRoot = XamlRoot,
            RequestedTheme = ActualTheme,
            Title = "连接提示",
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
            CloseButtonText = "确定",
            DefaultButton = ContentDialogButton.Close
        };
        await dlg.ShowAsync();
    }
}
