using System.Diagnostics;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Osmium.Core.Network;
using Osmium.Core.Services;
using Windows.Storage.Pickers;
using WinRT.Interop;

namespace Osmium.App.Views;

public sealed partial class RemoteSessionWindow : Window
{
    private RemoteUsbDriveController? _remoteUsbDrive;
    private RemoteUsbIpController? _remoteUsbIp;
    private readonly List<LocalUsbDriveInfo> _customMountedFolders = [];
    private bool _remoteUsbDialogOpen;

    private void InitializeRemoteUsbControllers(AuxTransferChannel channel)
    {
        DisposeRemoteUsbControllers();
        Volatile.Write(ref _remoteUsbDrive, new RemoteUsbDriveController(channel, App.Engine.Logging));
        Volatile.Write(ref _remoteUsbIp, new RemoteUsbIpController(channel, App.Engine.Logging));
        UpdateRemoteUsbBadgeUi();
    }

    private void DisposeRemoteUsbControllers()
    {
        Interlocked.Exchange(ref _remoteUsbDrive, null)?.Dispose();
        Interlocked.Exchange(ref _remoteUsbIp, null)?.Dispose();
        _customMountedFolders.Clear();
    }

    private void UpdateRemoteUsbBadgeUi()
    {
        DispatcherQueue.TryEnqueue(() =>
        {
            if (_isClosed || RemoteUsbBadgeBorder == null || RemoteUsbBadgeText == null) return;
            int count = (Volatile.Read(ref _remoteUsbDrive)?.MountedRemoteLetters.Count ?? 0) +
                        (Volatile.Read(ref _remoteUsbIp)?.AttachedBusIds.Count ?? 0);
            RemoteUsbBadgeBorder.Visibility = count > 0 ? Visibility.Visible : Visibility.Collapsed;
            RemoteUsbBadgeText.Text = count.ToString();
        });
    }

    private async void RemoteUsbToolbarButton_Click(object sender, RoutedEventArgs e)
    {
        if (_isClosed || _remoteSessionEnded || _remoteUsbDialogOpen) return;
        if (RootSessionGrid.XamlRoot == null) return;

        var driveCtrl = Volatile.Read(ref _remoteUsbDrive);
        var usbIpCtrl = Volatile.Read(ref _remoteUsbIp);
        if (driveCtrl == null || usbIpCtrl == null)
        {
            ShowTopToast("数据通道尚未就绪，请稍后再试");
            return;
        }

        _remoteUsbDialogOpen = true;
        ReleaseCursorCapture(manualPause: false);

        try
        {
            var rootPanel = new StackPanel { Spacing = 14, MinWidth = 480, MaxWidth = 560 };

            var statusBar = new InfoBar
            {
                IsOpen = false,
                IsClosable = true,
                Severity = InfoBarSeverity.Informational
            };
            rootPanel.Children.Add(statusBar);

            // Header bar with Refresh & Custom Folder Share
            var topActions = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
            var refreshBtn = new Button { Content = "刷新本机 USB 设备", CornerRadius = new CornerRadius(6) };
            var addFolderBtn = new Button { Content = "映射自定义目录为远端盘", CornerRadius = new CornerRadius(6) };
            topActions.Children.Add(refreshBtn);
            topActions.Children.Add(addFolderBtn);
            rootPanel.Children.Add(topActions);

            // Section 1: Scheme B Zero-Driver USB Flash Drives / External Storage
            var sec1Title = new TextBlock
            {
                Text = "免驱 U 盘 / 移动硬盘挂载（零额外驱动 · 推荐）",
                FontSize = 14,
                FontWeight = Microsoft.UI.Text.FontWeights.SemiBold
            };
            var sec1Desc = new TextBlock
            {
                Text = "将本机插入的 U 盘、读卡器、移动硬盘直接映射为远端电脑“此电脑”中的独立盘符（如 U:\\），读写流畅、断开自动卸载。",
                FontSize = 12,
                Opacity = 0.72,
                TextWrapping = TextWrapping.Wrap
            };
            var driveListPanel = new StackPanel { Spacing = 8 };
            rootPanel.Children.Add(sec1Title);
            rootPanel.Children.Add(sec1Desc);
            rootPanel.Children.Add(driveListPanel);

            // Divider
            rootPanel.Children.Add(new Border
            {
                Height = 1,
                Background = new SolidColorBrush(Windows.UI.Color.FromArgb(0x28, 0xFF, 0xFF, 0xFF)),
                Margin = new Thickness(0, 4, 0, 4)
            });

            // Section 2: Scheme A Native USB/IP Raw Hardware Passthrough
            var sec2Title = new TextBlock
            {
                Text = "原生 USB/IP 全设备直通（加密狗 / 硬件 Key / 手柄 / 串口 / 任意 USB）",
                FontSize = 14,
                FontWeight = Microsoft.UI.Text.FontWeights.SemiBold
            };
            var sec2Desc = new TextBlock
            {
                Text = "复用被控端已内置的 WHQL 虚拟 USB 总线驱动 (usbip2_ude.sys)，将本机物理 USB 硬件原样直通到远端电脑（主控端需安装开源组件 usbipd-win）。",
                FontSize = 12,
                Opacity = 0.72,
                TextWrapping = TextWrapping.Wrap
            };
            var usbIpListPanel = new StackPanel { Spacing = 8 };
            rootPanel.Children.Add(sec2Title);
            rootPanel.Children.Add(sec2Desc);
            rootPanel.Children.Add(usbIpListPanel);

            void ShowStatus(string message, InfoBarSeverity severity)
            {
                statusBar.Severity = severity;
                statusBar.Message = message;
                statusBar.IsOpen = true;
            }

            async Task RefreshAllAsync()
            {
                refreshBtn.IsEnabled = false;
                try
                {
                    // 1. Enumerate local USB drives + custom mounted folders
                    var localDrives = await Task.Run(RemoteUsbDriveController.EnumerateLocalUsbDrives);
                    foreach (var custom in _customMountedFolders)
                    {
                        if (!localDrives.Any(d => string.Equals(d.DriveId, custom.DriveId, StringComparison.OrdinalIgnoreCase)))
                        {
                            localDrives.Add(custom);
                        }
                    }

                    driveListPanel.Children.Clear();
                    if (localDrives.Count == 0)
                    {
                        driveListPanel.Children.Add(new TextBlock
                        {
                            Text = "当前未检测到插入本机的 U 盘或移动硬盘。插入 USB 存储后点击上方“刷新”，或点击“映射自定义目录为远端盘”共享任意文件夹。",
                            FontSize = 12,
                            Opacity = 0.65,
                            TextWrapping = TextWrapping.Wrap
                        });
                    }
                    else
                    {
                        foreach (var drv in localDrives)
                        {
                            bool isMounted = driveCtrl.MountedRemoteLetters.TryGetValue(drv.DriveId, out string? remoteLetter);
                            var row = new Border
                            {
                                CornerRadius = new CornerRadius(8),
                                Padding = new Thickness(12, 9, 12, 9),
                                Background = new SolidColorBrush(Windows.UI.Color.FromArgb(0x16, 0x80, 0x80, 0x80))
                            };
                            var grid = new Grid { ColumnSpacing = 10 };
                            grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
                            grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

                            var infoStack = new StackPanel { Spacing = 2, VerticalAlignment = VerticalAlignment.Center };
                            infoStack.Children.Add(new TextBlock
                            {
                                Text = isMounted ? $"{drv.DisplayName}  →  远端 {remoteLetter}\\" : drv.DisplayName,
                                FontSize = 13,
                                FontWeight = Microsoft.UI.Text.FontWeights.SemiBold,
                                TextTrimming = TextTrimming.CharacterEllipsis
                            });
                            infoStack.Children.Add(new TextBlock
                            {
                                Text = isMounted
                                    ? $"已挂载为远端原生盘符 {remoteLetter}\\ · {drv.SizeSummary}"
                                    : $"{(string.IsNullOrEmpty(drv.FileSystem) ? "本地目录" : drv.FileSystem)} · {drv.SizeSummary}",
                                FontSize = 11.5,
                                Opacity = 0.72
                            });
                            Grid.SetColumn(infoStack, 0);
                            grid.Children.Add(infoStack);

                            var btnStack = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6, VerticalAlignment = VerticalAlignment.Center };
                            if (isMounted)
                            {
                                var openBtn = new Button { Content = "打开", CornerRadius = new CornerRadius(6) };
                                openBtn.Click += async (_, _) =>
                                {
                                    await driveCtrl.OpenMountedDriveOnHostAsync(drv.DriveId);
                                    ShowStatus($"已在远端电脑资源管理器打开 {remoteLetter}\\", InfoBarSeverity.Success);
                                };
                                var unmountBtn = new Button { Content = "卸载", CornerRadius = new CornerRadius(6) };
                                unmountBtn.Click += async (_, _) =>
                                {
                                    unmountBtn.IsEnabled = false;
                                    await driveCtrl.UnmountDriveOnHostAsync(drv.DriveId);
                                    UpdateRemoteUsbBadgeUi();
                                    ShowStatus($"已安全卸载远端盘符 {remoteLetter}\\", InfoBarSeverity.Informational);
                                    await RefreshAllAsync();
                                };
                                btnStack.Children.Add(openBtn);
                                btnStack.Children.Add(unmountBtn);
                            }
                            else
                            {
                                var mountBtn = new Button
                                {
                                    Content = "挂载到远端",
                                    CornerRadius = new CornerRadius(6),
                                    Style = Application.Current.Resources["AccentButtonStyle"] as Style
                                };
                                mountBtn.Click += async (_, _) =>
                                {
                                    mountBtn.IsEnabled = false;
                                    mountBtn.Content = "挂载中…";
                                    var res = await driveCtrl.MountDriveOnHostAsync(drv);
                                    UpdateRemoteUsbBadgeUi();
                                    if (res.Ok)
                                    {
                                        ShowStatus($"挂载成功！已映射为远端电脑 {res.DriveLetter}\\ 盘，可直接读写。", InfoBarSeverity.Success);
                                        ShowTopToast($"远程 U 盘已挂载为远端 {res.DriveLetter}\\");
                                    }
                                    else
                                    {
                                        ShowStatus(res.Error ?? "挂载失败", InfoBarSeverity.Error);
                                    }

                                    await RefreshAllAsync();
                                };
                                btnStack.Children.Add(mountBtn);
                            }

                            Grid.SetColumn(btnStack, 1);
                            grid.Children.Add(btnStack);
                            row.Child = grid;
                            driveListPanel.Children.Add(row);
                        }
                    }

                    // 2. Enumerate USB/IP physical devices (if usbipd-win is installed on Controller)
                    usbIpListPanel.Children.Clear();
                    if (!RemoteUsbIpController.IsUsbipdInstalled())
                    {
                        var hintBox = new StackPanel { Spacing = 8 };
                        hintBox.Children.Add(new TextBlock
                        {
                            Text = "当前主控电脑尚未安装 usbipd-win。若仅需读写 U 盘/移动硬盘，直接使用上方免驱挂载即可；若需直通加密狗、硬件 Key、串口或打印机等原生 USB 硬件，可一键安装 usbipd-win（被控端无需额外安装）。",
                            FontSize = 12,
                            Opacity = 0.72,
                            TextWrapping = TextWrapping.Wrap
                        });
                        var installBtn = new Button { Content = "一键安装 usbipd-win (winget)", CornerRadius = new CornerRadius(6) };
                        installBtn.Click += async (_, _) =>
                        {
                            installBtn.IsEnabled = false;
                            installBtn.Content = "正在调用 winget 安装…";
                            try
                            {
                                var psi = new ProcessStartInfo("winget.exe",
                                    "install --exact --id dorssel.usbipd-win --accept-package-agreements --accept-source-agreements")
                                {
                                    UseShellExecute = true
                                };
                                using var p = Process.Start(psi);
                                if (p != null) await p.WaitForExitAsync();
                            }
                            catch (Exception ex)
                            {
                                ShowStatus($"启动 winget 失败: {ex.Message}，请手动从 GitHub 安装 usbipd-win", InfoBarSeverity.Warning);
                            }
                            await RefreshAllAsync();
                        };
                        hintBox.Children.Add(installBtn);
                        usbIpListPanel.Children.Add(hintBox);
                    }
                    else
                    {
                        var usbDevices = await RemoteUsbIpController.EnumeratePhysicalUsbDevicesAsync();
                        if (usbDevices.Count == 0)
                        {
                            usbIpListPanel.Children.Add(new TextBlock
                            {
                                Text = "未检测到可直通的物理 USB 设备。",
                                FontSize = 12,
                                Opacity = 0.65
                            });
                        }
                        else
                        {
                            foreach (var dev in usbDevices)
                            {
                                bool isAttached = usbIpCtrl.AttachedBusIds.TryGetValue(dev.BusId, out int vhciPort);
                                var row = new Border
                                {
                                    CornerRadius = new CornerRadius(8),
                                    Padding = new Thickness(12, 8, 12, 8),
                                    Background = new SolidColorBrush(Windows.UI.Color.FromArgb(0x14, 0x80, 0x80, 0x80))
                                };
                                var grid = new Grid { ColumnSpacing = 10 };
                                grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
                                grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

                                var info = new StackPanel { Spacing = 2, VerticalAlignment = VerticalAlignment.Center };
                                info.Children.Add(new TextBlock
                                {
                                    Text = $"{dev.Description}",
                                    FontSize = 12.5,
                                    FontWeight = Microsoft.UI.Text.FontWeights.SemiBold,
                                    TextTrimming = TextTrimming.CharacterEllipsis
                                });
                                info.Children.Add(new TextBlock
                                {
                                    Text = isAttached
                                        ? $"BUSID {dev.BusId} · 已直通至远端 VHCI 端口 #{vhciPort}"
                                        : $"BUSID {dev.BusId} · {(dev.IsBound ? "已共享就绪" : "首次直通需授权共享")}",
                                    FontSize = 11,
                                    Opacity = 0.72
                                });
                                Grid.SetColumn(info, 0);
                                grid.Children.Add(info);

                                if (isAttached)
                                {
                                    var detachBtn = new Button { Content = "断开直通", CornerRadius = new CornerRadius(6) };
                                    detachBtn.Click += async (_, _) =>
                                    {
                                        detachBtn.IsEnabled = false;
                                        await usbIpCtrl.DetachDeviceFromHostAsync(dev.BusId);
                                        UpdateRemoteUsbBadgeUi();
                                        ShowStatus($"已断开 USB 设备 {dev.Description} 的远端直通", InfoBarSeverity.Informational);
                                        await RefreshAllAsync();
                                    };
                                    Grid.SetColumn(detachBtn, 1);
                                    grid.Children.Add(detachBtn);
                                }
                                else
                                {
                                    var attachBtn = new Button { Content = "原生直通", CornerRadius = new CornerRadius(6) };
                                    attachBtn.Click += async (_, _) =>
                                    {
                                        attachBtn.IsEnabled = false;
                                        attachBtn.Content = "直通中…";
                                        var res = await usbIpCtrl.AttachDeviceToHostAsync(dev);
                                        UpdateRemoteUsbBadgeUi();
                                        if (res.Ok)
                                        {
                                            ShowStatus($"原生直通成功！远端电脑已识别 {dev.Description}（端口 #{res.HostVhciPort}）", InfoBarSeverity.Success);
                                            ShowTopToast($"已将 {dev.Description} 直通至远端电脑");
                                        }
                                        else
                                        {
                                            ShowStatus(res.Error ?? "直通失败", InfoBarSeverity.Error);
                                        }

                                        await RefreshAllAsync();
                                    };
                                    Grid.SetColumn(attachBtn, 1);
                                    grid.Children.Add(attachBtn);
                                }

                                row.Child = grid;
                                usbIpListPanel.Children.Add(row);
                            }
                        }
                    }
                }
                finally
                {
                    refreshBtn.IsEnabled = true;
                }
            }

            refreshBtn.Click += async (_, _) => await RefreshAllAsync();
            addFolderBtn.Click += async (_, _) =>
            {
                try
                {
                    var picker = new FolderPicker();
                    picker.FileTypeFilter.Add("*");
                    InitializeWithWindow.Initialize(picker, _hwnd);
                    var folder = await picker.PickSingleFolderAsync();
                    if (folder != null && !string.IsNullOrWhiteSpace(folder.Path))
                    {
                        string id = $"dir_{Math.Abs(folder.Path.GetHashCode()):X}";
                        if (!_customMountedFolders.Any(f => string.Equals(f.DriveId, id, StringComparison.OrdinalIgnoreCase)))
                        {
                            _customMountedFolders.Add(new LocalUsbDriveInfo(
                                DriveId: id,
                                RootPath: folder.Path,
                                VolumeLabel: folder.Name,
                                FileSystem: "目录映射",
                                TotalBytes: 0,
                                FreeBytes: 0,
                                IsUsbBus: false,
                                IsCustomFolder: true));
                        }

                        await RefreshAllAsync();
                    }
                }
                catch
                {
                }
            };

            await RefreshAllAsync();

            var scroll = new ScrollViewer
            {
                MaxHeight = 480,
                VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
                Content = rootPanel
            };

            var dlg = new ContentDialog
            {
                XamlRoot = RootSessionGrid.XamlRoot,
                RequestedTheme = RootSessionGrid.ActualTheme,
                Title = "远程 USB 设备映射与直通",
                Content = scroll,
                CloseButtonText = "关闭",
                DefaultButton = ContentDialogButton.Close
            };
            await dlg.ShowAsync();
        }
        finally
        {
            _remoteUsbDialogOpen = false;
            UpdateRemoteUsbBadgeUi();
        }
    }
}
