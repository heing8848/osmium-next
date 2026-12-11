using System.Collections.Concurrent;
using System.Diagnostics;
using System.Runtime.InteropServices;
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
    private void RebuildDisplayTabsIfChanged()
    {
        var displays = _hostStatus.Displays;
        bool same = displays.Count == _renderedTabs.Count;
        if (same)
        {
            for (int i = 0; i < displays.Count; i++)
            {
                if (displays[i].Index != _renderedTabs[i].Index ||
                    displays[i].Width != _renderedTabs[i].Width ||
                    displays[i].Height != _renderedTabs[i].Height ||
                    displays[i].RefreshRate != _renderedTabs[i].RefreshRate ||
                    displays[i].IsPrimary != _renderedTabs[i].IsPrimary ||
                    !string.Equals(displays[i].Name, _renderedTabs[i].Name, StringComparison.Ordinal) ||
                    !string.Equals(displays[i].DeviceName, _renderedTabs[i].DeviceName, StringComparison.Ordinal))
                {
                    same = false;
                    break;
                }
            }
        }

        if (same)
        {
            if (MenuSubDisplay.Items.Count == 0)
            {
                RebuildDisplayMenuItems();
            }

            UpdateTabSelectionStyles();
            return;
        }

        _renderedTabs = displays.ToList();
        _tabVisuals.Clear();
        DisplayTabsPanel.Children.Clear();

        var transparentBrush = new SolidColorBrush(Colors.Transparent);
        string primaryTag = LocalizationService.GetString("Session_PrimaryDisplayTag");

        foreach (var d in _renderedTabs)
        {
            var tabRoot = new Grid
            {
                Tag = d.Index,
                Height = 32,
                Margin = new Thickness(0, 0, -4, 0),
                VerticalAlignment = VerticalAlignment.Top,
                Background = transparentBrush
            };

            var fillPath = new ShapesPath
            {
                StrokeThickness = 0,
                IsHitTestVisible = false
            };

            var strokePath = new ShapesPath
            {
                StrokeThickness = 1,
                IsHitTestVisible = false
            };

            var row = new StackPanel
            {
                Orientation = Orientation.Horizontal,
                Spacing = 6,
                VerticalAlignment = VerticalAlignment.Center
            };

            var icon = new FontIcon
            {
                FontFamily = (FontFamily)Application.Current.Resources["FluentIconsFont"],
                Glyph = "\uF35A",
                FontSize = 13
            };
            row.Children.Add(icon);

            string baseName = !string.IsNullOrWhiteSpace(d.DeviceName)
                ? d.DeviceName.Trim()
                : (!string.IsNullOrWhiteSpace(d.Name) ? d.Name.Trim() : $"DISPLAY{d.Index + 1}");
            string tabLabel = _renderedTabs.Count > 1 ? $"{d.Index + 1}. {baseName}" : baseName;
            string primarySuffix = d.IsPrimary ? $" ({primaryTag})" : string.Empty;

            var titleTb = new TextBlock
            {
                Text = tabLabel,
                FontSize = 12,
                MaxWidth = _renderedTabs.Count > 1 ? 150 : 185,
                TextTrimming = TextTrimming.CharacterEllipsis,
                TextWrapping = TextWrapping.NoWrap,
                VerticalAlignment = VerticalAlignment.Center
            };
            row.Children.Add(titleTb);

            var switchBtn = new Button
            {
                Content = row,
                Tag = d.Index,
                Background = transparentBrush,
                BorderThickness = new Thickness(0),
                CornerRadius = new CornerRadius(0),
                Padding = new Thickness(16, 0, 16, 2),
                MinWidth = 0,
                MinHeight = 0,
                HorizontalAlignment = HorizontalAlignment.Stretch,
                VerticalAlignment = VerticalAlignment.Stretch,
                HorizontalContentAlignment = HorizontalAlignment.Center,
                VerticalContentAlignment = VerticalAlignment.Center,
                IsTabStop = false,
                UseSystemFocusVisuals = false
            };
            switchBtn.Resources["ButtonBackgroundPointerOver"] = transparentBrush;
            switchBtn.Resources["ButtonBackgroundPressed"] = transparentBrush;
            switchBtn.Resources["ButtonBorderBrushPointerOver"] = transparentBrush;
            switchBtn.Resources["ButtonBorderBrushPressed"] = transparentBrush;
            switchBtn.Click += DisplayTabSwitch_Click;
            ToolTipService.SetToolTip(switchBtn,
                $"{tabLabel}{primarySuffix} - {d.Width}×{d.Height} @ {d.RefreshRate}Hz");

            tabRoot.Children.Add(fillPath);
            tabRoot.Children.Add(strokePath);
            tabRoot.Children.Add(switchBtn);

            var visual = new DisplayTabVisual
            {
                DisplayIndex = d.Index,
                RootGrid = tabRoot,
                FillPath = fillPath,
                StrokePath = strokePath,
                SwitchButton = switchBtn,
                Icon = icon,
                TitleBlock = titleTb
            };
            tabRoot.SizeChanged += (_, _) => UpdateTabPathGeometries(visual);
            tabRoot.PointerEntered += (_, _) =>
            {
                visual.IsHovered = true;
                UpdateTabSelectionStyles();
            };
            tabRoot.PointerExited += (_, _) =>
            {
                visual.IsHovered = false;
                UpdateTabSelectionStyles();
            };

            _tabVisuals.Add(visual);
            DisplayTabsPanel.Children.Add(tabRoot);

            var sep = new Border
            {
                Tag = ("sep", d.Index),
                Width = 1,
                Height = 14,
                VerticalAlignment = VerticalAlignment.Top,
                Margin = new Thickness(3, 9, -1, 0),
                Background = ResolveDividerBrush(),
                IsHitTestVisible = false
            };
            DisplayTabsPanel.Children.Add(sep);
        }

        RebuildDisplayMenuItems();
        UpdateTabSelectionStyles();
        DispatcherQueue.TryEnqueue(UpdateTitleBarPassthroughRegions);
        DispatcherQueue.TryEnqueue(Microsoft.UI.Dispatching.DispatcherQueuePriority.Low,
            UpdateTitleBarPassthroughRegions);
    }

    private void RebuildDisplayMenuItems()
    {
        MenuSubDisplay.Items.Clear();
        if (_renderedTabs.Count == 0)
        {
            MenuSubDisplay.Items.Add(new MenuFlyoutItem
            {
                Text = LocalizationService.GetString("Session_NoDisplays"),
                IsEnabled = false
            });
            return;
        }

        string primaryTag = LocalizationService.GetString("Session_PrimaryDisplayTag");
        int activeIdx = _hostStatus.ActiveDisplayIndex;
        foreach (var d in _renderedTabs)
        {
            string baseName = !string.IsNullOrWhiteSpace(d.DeviceName)
                ? d.DeviceName.Trim()
                : (!string.IsNullOrWhiteSpace(d.Name) ? d.Name.Trim() : $"DISPLAY{d.Index + 1}");
            string prefix = _renderedTabs.Count > 1 ? $"{d.Index + 1}. " : string.Empty;
            string primarySuffix = d.IsPrimary ? $" [{primaryTag}]" : string.Empty;
            var item = new RadioMenuFlyoutItem
            {
                Text = $"{prefix}{baseName}{primarySuffix} ({d.Width}×{d.Height} @ {d.RefreshRate}Hz)",
                GroupName = "HostDisplayGroup",
                Tag = d.Index,
                IsChecked = d.Index == activeIdx
            };
            item.Click += DisplayMenuItem_Click;
            MenuSubDisplay.Items.Add(item);
        }

        MenuSubDisplay.Items.Add(new MenuFlyoutSeparator());

        var metrics = DisplayHelper.GetMonitorMetricsForWindow(_hwnd);
        bool vddActive = _hostStatus.VirtualDisplayActive;
        var vddToggle = new ToggleMenuFlyoutItem
        {
            Text = LocalizationService.GetString("Session_VddToggle"),
            IsChecked = vddActive
        };
        vddToggle.Click += (_, _) =>
        {
            bool nextEnabled = !_hostStatus.VirtualDisplayActive;
            var s = App.Engine.SettingsService.Settings;
            s.ClientVirtualDisplayEnabled = nextEnabled;
            App.Engine.SettingsService.SaveSettings();

            var (reqW, reqH, reqDpi, reqOrient) = ResolveDesiredVirtualDisplayParams();
            SendVirtualDisplayRequest(
                enabled: nextEnabled,
                width: reqW,
                height: reqH,
                dpiPercent: reqDpi,
                orientation: reqOrient);
            RebuildDisplayMenuItems();
            ShowTopToast(nextEnabled
                ? $"正在启用超级虚拟屏 ({reqW}×{reqH} · {reqDpi}%)"
                : "正在关闭超级虚拟屏并恢复物理主屏...");
        };
        MenuSubDisplay.Items.Add(vddToggle);

        var vddResSub = new MenuFlyoutSubItem
        {
            Text = LocalizationService.GetString("Session_VddResolutionMenu"),
            IsEnabled = true
        };
        var matchResItem = new RadioMenuFlyoutItem
        {
            Text = LocalizationService.Format("Session_VddResMatchClientFmt",
                metrics.LandscapeWidth, metrics.LandscapeHeight),
            GroupName = "HostVddResGroup",
            IsChecked = _virtualDisplayMatchClientScreen
        };
        matchResItem.Click += (_, _) =>
        {
            _virtualDisplayMatchClientScreen = true;
            _virtualDisplayReqWidth = 0;
            _virtualDisplayReqHeight = 0;
            SaveClientVirtualDisplaySettings(enabled: true);
            var (reqW, reqH, reqDpi, reqOrient) = ResolveDesiredVirtualDisplayParams();
            SendVirtualDisplayRequest(true, reqW, reqH, reqDpi, reqOrient);
            RebuildDisplayMenuItems();
            ShowTopToast($"正在应用分辨率：{reqW}×{reqH}");
        };
        vddResSub.Items.Add(matchResItem);
        vddResSub.Items.Add(new MenuFlyoutSeparator());

        // Dynamically generate same-aspect-ratio downscaled resolution tiers matching the
        // controlling device's exact screen aspect ratio (e.g. 3:2 -> 2880x1920, 2400x1600,
        // 2160x1440, 1920x1280, 1620x1080, 1440x960, 1200x800) so lowering resolution for
        // bandwidth optimization never breaks screen proportion!
        var aspectPresets = BuildAspectMatchedResolutions(metrics.LandscapeWidth, metrics.LandscapeHeight);
        var addedRes = new HashSet<(int, int)> { (metrics.LandscapeWidth, metrics.LandscapeHeight) };

        void AddVddResItem(int rw, int rh, string label)
        {
            bool isResChecked = !_virtualDisplayMatchClientScreen &&
                                (_virtualDisplayReqWidth > 0 && _virtualDisplayReqHeight > 0
                                    ? (_virtualDisplayReqWidth == rw && _virtualDisplayReqHeight == rh)
                                    : (_hostStatus.VirtualDisplayActive &&
                                       ((_hostStatus.NativeWidth == rw && _hostStatus.NativeHeight == rh) ||
                                        (_hostStatus.NativeWidth == rh && _hostStatus.NativeHeight == rw))));
            var rItem = new RadioMenuFlyoutItem
            {
                Text = label,
                GroupName = "HostVddResGroup",
                IsChecked = isResChecked
            };
            int capW = rw, capH = rh;
            rItem.Click += (_, _) =>
            {
                _virtualDisplayMatchClientScreen = false;
                _virtualDisplayReqWidth = capW;
                _virtualDisplayReqHeight = capH;
                SaveClientVirtualDisplaySettings(enabled: true);
                var (_, _, reqDpi, reqOrient) = ResolveDesiredVirtualDisplayParams();
                SendVirtualDisplayRequest(true, capW, capH, reqDpi, reqOrient);
                RebuildDisplayMenuItems();
                ShowTopToast($"正在应用分辨率：{capW}×{capH}");
            };
            vddResSub.Items.Add(rItem);
        }

        foreach (var (rw, rh, label) in aspectPresets)
        {
            if (addedRes.Add((rw, rh)))
            {
                AddVddResItem(rw, rh, label);
            }
        }

        vddResSub.Items.Add(new MenuFlyoutSeparator());

        (int rw, int rh, string label)[] vddStdPresets =
        [
            (1920, 1080, "1920×1080 (16:9 FHD)"),
            (2560, 1440, "2560×1440 (16:9 2K)"),
            (2560, 1600, "2560×1600 (16:10)"),
            (3840, 2160, "3840×2160 (16:9 4K)")
        ];
        foreach (var (rw, rh, label) in vddStdPresets)
        {
            if (addedRes.Add((rw, rh)))
            {
                AddVddResItem(rw, rh, label);
            }
        }
        MenuSubDisplay.Items.Add(vddResSub);

        var vddProjSub = new MenuFlyoutSubItem
        {
            Text = "超级屏投影模式",
            IsEnabled = true
        };
        (int modeVal, string modeLabel, string toastLabel)[] projOpts =
        [
            (0, "仅超级屏（主屏 · 全部窗口集中，推荐）", "仅超级屏（全窗口集中主屏）"),
            (1, "同步显示（镜像主屏）", "同步显示（镜像主屏）"),
            (2, "扩展显示（超级屏为主屏）", "扩展显示（超级屏为主屏）"),
            (3, "扩展第二屏幕（无线副屏 · 局域网零感延迟）", "扩展第二屏幕（无线副屏模式）")
        ];
        foreach (var (modeVal, modeLabel, toastLabel) in projOpts)
        {
            var pItem = new RadioMenuFlyoutItem
            {
                Text = modeLabel,
                GroupName = "HostVddProjGroup",
                IsChecked = _virtualDisplayProjectionMode == modeVal
            };
            int capMode = modeVal;
            string capToast = toastLabel;
            pItem.Click += (_, _) =>
            {
                _virtualDisplayProjectionMode = capMode;
                SaveClientVirtualDisplaySettings(enabled: true);
                if (capMode == 3 && _enableVsync)
                {
                    // Disable VSync in Extended Second Display mode for ultra-low-latency LAN monitor feel
                    _enableVsync = false;
                    bool prevUp = _isUpdatingUi;
                    _isUpdatingUi = true;
                    VsyncMenuItem.IsChecked = false;
                    _isUpdatingUi = prevUp;
                    if (_clientHandle != IntPtr.Zero) NativeMethods.Osmium_ClientSetVsync(_clientHandle, 0);
                }
                var (reqW, reqH, reqDpi, reqOrient) = ResolveDesiredVirtualDisplayParams();
                SendVirtualDisplayRequest(true, reqW, reqH, reqDpi, reqOrient);
                RebuildDisplayMenuItems();
                ShowTopToast(capMode == 3
                    ? "已切换为扩展第二屏幕（无线副屏）· 按 F11 可全屏贴合显示器"
                    : $"正在切换投影模式：{capToast}");
            };
            vddProjSub.Items.Add(pItem);
        }
        MenuSubDisplay.Items.Add(vddProjSub);

        // Quick 1-click toggle right in the Display menu for using this PC as an Extended Second Screen!
        bool isSecondScreenActive = _hostStatus.VirtualDisplayActive && !_hostStatus.VirtualDisplayPrimary;
        var secondScreenToggle = new ToggleMenuFlyoutItem
        {
            Text = isSecondScreenActive
                ? "无线副屏模式（已开启 · 点击关闭）"
                : "作为额外第二屏幕（扩展副屏 · 局域网超低延迟）",
            IsChecked = isSecondScreenActive
        };
        secondScreenToggle.Click += (_, _) =>
        {
            if (isSecondScreenActive)
            {
                var s = App.Engine.SettingsService.Settings;
                s.ClientVirtualDisplayEnabled = false;
                App.Engine.SettingsService.SaveSettings();
                var (reqW, reqH, reqDpi, reqOrient) = ResolveDesiredVirtualDisplayParams();
                SendVirtualDisplayRequest(false, reqW, reqH, reqDpi, reqOrient);
                RebuildDisplayMenuItems();
                ShowTopToast("正在关闭扩展第二屏幕并恢复被控端原始显示器布局...");
            }
            else
            {
                _virtualDisplayProjectionMode = 3;
                _virtualDisplayMatchClientScreen = true;
                SaveClientVirtualDisplaySettings(enabled: true);
                if (_enableVsync && _clientHandle != IntPtr.Zero)
                {
                    _enableVsync = false;
                    bool prevUp = _isUpdatingUi;
                    _isUpdatingUi = true;
                    VsyncMenuItem.IsChecked = false;
                    _isUpdatingUi = prevUp;
                    NativeMethods.Osmium_ClientSetVsync(_clientHandle, 0);
                }
                var (reqW, reqH, reqDpi, reqOrient) = ResolveDesiredVirtualDisplayParams();
                SendVirtualDisplayRequest(true, reqW, reqH, reqDpi, reqOrient);
                RebuildDisplayMenuItems();
                ShowTopToast($"正在启用扩展第二屏幕 ({reqW}×{reqH} · {reqDpi}%) · 主电脑鼠标可直接滑入本机屏幕！");
            }
        };
        MenuSubDisplay.Items.Add(secondScreenToggle);

        var vddDpiSub = new MenuFlyoutSubItem
        {
            Text = LocalizationService.GetString("Session_VddDpiMenu"),
            IsEnabled = true
        };
        var matchDpiItem = new RadioMenuFlyoutItem
        {
            Text = LocalizationService.Format("Session_VddDpiMatchClientFmt", metrics.DpiPercent),
            GroupName = "HostVddDpiGroup",
            IsChecked = _virtualDisplayReqDpi <= 0
        };
        matchDpiItem.Click += (_, _) =>
        {
            _virtualDisplayReqDpi = 0;
            SaveClientVirtualDisplaySettings(enabled: true);
            var (reqW, reqH, reqDpi, reqOrient) = ResolveDesiredVirtualDisplayParams();
            SendVirtualDisplayRequest(true, reqW, reqH, reqDpi, reqOrient);
            RebuildDisplayMenuItems();
            ShowTopToast($"正在应用缩放比例：{reqDpi}%");
        };
        vddDpiSub.Items.Add(matchDpiItem);
        vddDpiSub.Items.Add(new MenuFlyoutSeparator());

        int curDpi = _virtualDisplayReqDpi > 0
            ? _virtualDisplayReqDpi
            : (_hostStatus.VirtualDisplayDpiPercent > 0 ? _hostStatus.VirtualDisplayDpiPercent : metrics.DpiPercent);
        foreach (int dpi in new[] { 100, 125, 150, 175, 200, 225, 250, 300, 350 })
        {
            var dpiItem = new RadioMenuFlyoutItem
            {
                Text = dpi == metrics.DpiPercent ? $"{dpi}% (推荐)" : $"{dpi}%",
                GroupName = "HostVddDpiGroup",
                IsChecked = _virtualDisplayReqDpi > 0 && curDpi == dpi
            };
            int capturedDpi = dpi;
            dpiItem.Click += (_, _) =>
            {
                _virtualDisplayReqDpi = capturedDpi;
                SaveClientVirtualDisplaySettings(enabled: true);
                var (reqW, reqH, _, reqOrient) = ResolveDesiredVirtualDisplayParams();
                SendVirtualDisplayRequest(true, reqW, reqH, capturedDpi, reqOrient);
                RebuildDisplayMenuItems();
                ShowTopToast($"正在应用缩放比例：{capturedDpi}%");
            };
            vddDpiSub.Items.Add(dpiItem);
        }
        MenuSubDisplay.Items.Add(vddDpiSub);

        var vddOrientSub = new MenuFlyoutSubItem
        {
            Text = LocalizationService.GetString("Session_VddOrientationMenu"),
            IsEnabled = true
        };
        var autoOrientItem = new ToggleMenuFlyoutItem
        {
            Text = LocalizationService.GetString("Session_VddOrientAuto"),
            IsChecked = _virtualDisplayAutoOrientation
        };
        autoOrientItem.Click += (_, _) =>
        {
            _virtualDisplayAutoOrientation = autoOrientItem.IsChecked;
            bool currentlyActive = _hostStatus.VirtualDisplayActive;
            SaveClientVirtualDisplaySettings(enabled: currentlyActive || _virtualDisplayAutoOrientation);
            if (currentlyActive || _virtualDisplayAutoOrientation)
            {
                var (reqW, reqH, reqDpi, reqOrient) = ResolveDesiredVirtualDisplayParams();
                SendVirtualDisplayRequest(true, reqW, reqH, reqDpi, reqOrient);
                ShowTopToast(_virtualDisplayAutoOrientation ? "已启用自动跟随屏幕方向" : "已关闭自动跟随方向");
            }
            RebuildDisplayMenuItems();
        };
        vddOrientSub.Items.Add(autoOrientItem);
        vddOrientSub.Items.Add(new MenuFlyoutSeparator());

        int curOrient = _virtualDisplayAutoOrientation
            ? metrics.Orientation
            : (vddActive ? _hostStatus.VirtualDisplayOrientation : _virtualDisplayReqOrientation);
        (int val, string key)[] orientOpts =
        [
            (0, "Session_VddOrientLandscape"),
            (1, "Session_VddOrientPortrait"),
            (2, "Session_VddOrientLandscapeFlip"),
            (3, "Session_VddOrientPortraitFlip")
        ];
        foreach (var (val, key) in orientOpts)
        {
            var oItem = new RadioMenuFlyoutItem
            {
                Text = LocalizationService.GetString(key),
                GroupName = "HostVddOrientGroup",
                IsChecked = !_virtualDisplayAutoOrientation && curOrient == val
            };
            int capturedOrient = val;
            string capturedLabel = LocalizationService.GetString(key);
            oItem.Click += (_, _) =>
            {
                _virtualDisplayAutoOrientation = false;
                _virtualDisplayReqOrientation = capturedOrient;
                SaveClientVirtualDisplaySettings(enabled: true);
                var (reqW, reqH, reqDpi, _) = ResolveDesiredVirtualDisplayParams();
                SendVirtualDisplayRequest(true, reqW, reqH, reqDpi, capturedOrient);
                RebuildDisplayMenuItems();
                ShowTopToast($"正在切换显示方向：{capturedLabel}");
            };
            vddOrientSub.Items.Add(oItem);
        }
        MenuSubDisplay.Items.Add(vddOrientSub);
    }

    private (int Width, int Height, int DpiPercent, int Orientation) ResolveDesiredVirtualDisplayParams()
    {
        var metrics = DisplayHelper.GetMonitorMetricsForWindow(_hwnd);
        _lastReportedClientOrient = metrics.Orientation;
        _lastReportedClientW = metrics.LandscapeWidth;
        _lastReportedClientH = metrics.LandscapeHeight;
        _lastReportedClientDpi = metrics.DpiPercent;

        int w = (_virtualDisplayMatchClientScreen || _virtualDisplayReqWidth <= 0)
            ? metrics.LandscapeWidth
            : _virtualDisplayReqWidth;
        int h = (_virtualDisplayMatchClientScreen || _virtualDisplayReqHeight <= 0)
            ? metrics.LandscapeHeight
            : _virtualDisplayReqHeight;
        int dpi = _virtualDisplayReqDpi > 0
            ? Math.Clamp(_virtualDisplayReqDpi, 100, 350)
            : metrics.DpiPercent;
        int orient = _virtualDisplayAutoOrientation
            ? metrics.Orientation
            : Math.Clamp(_virtualDisplayReqOrientation, 0, 3);
        return (w, h, dpi, orient);
    }

    private static List<(int Width, int Height, string Label)> BuildAspectMatchedResolutions(int clientW, int clientH)
    {
        int lw = Math.Max(clientW, clientH) & ~1;
        int lh = Math.Min(clientW, clientH) & ~1;
        if (lw < 640 || lh < 480)
        {
            lw = 1920;
            lh = 1080;
        }

        int Gcd(int a, int b)
        {
            while (b != 0)
            {
                int t = a % b;
                a = b;
                b = t;
            }
            return Math.Max(1, a);
        }

        int g = Gcd(lw, lh);
        int arW = lw / g;
        int arH = lh / g;
        double ratio = (double)lw / lh;
        string ratioTag;
        if (Math.Abs(ratio - 1.5) < 0.025) ratioTag = "3:2";
        else if (Math.Abs(ratio - 1.6) < 0.025) ratioTag = "16:10";
        else if (Math.Abs(ratio - (16.0 / 9.0)) < 0.025) ratioTag = "16:9";
        else if (Math.Abs(ratio - (4.0 / 3.0)) < 0.025) ratioTag = "4:3";
        else if (Math.Abs(ratio - (21.0 / 9.0)) < 0.04) ratioTag = "21:9";
        else if (arW <= 32 && arH <= 32) ratioTag = $"{arW}:{arH}";
        else ratioTag = $"{ratio:0.##}:1";

        var result = new List<(int, int, string)>();
        var seen = new HashSet<(int, int)> { (lw, lh) };
        double[] scales = [0.89, 0.80, 0.74, 0.67, 0.59, 0.50, 0.44, 0.37];
        foreach (double sc in scales)
        {
            int sw;
            int sh;
            if (arW <= 32 && arH <= 32)
            {
                int unitStep = ((arW & 1) == 0 && (arH & 1) == 0) ? 1 : 2;
                int k = (int)Math.Round((lw * sc) / arW);
                k = (k / unitStep) * unitStep;
                if (k < unitStep) continue;
                sw = k * arW;
                sh = k * arH;
            }
            else
            {
                sw = (int)Math.Round(lw * sc) & ~1;
                sh = (int)Math.Round(lh * sc) & ~1;
            }

            if (sw < 960 || sh < 600 || sw >= lw) continue;
            if (!seen.Add((sw, sh))) continue;
            int pct = (int)Math.Round(sw * 100.0 / lw);
            result.Add((sw, sh, $"{sw}×{sh} (同比例 {ratioTag} · {pct}%)"));
        }
        return result;
    }

    private void SaveClientVirtualDisplaySettings(bool enabled)
    {
        var s = App.Engine.SettingsService.Settings;
        s.ClientVirtualDisplayEnabled = enabled;
        s.ClientVirtualDisplayMatchClientScreen = _virtualDisplayMatchClientScreen;
        s.ClientVirtualDisplayAutoOrientation = _virtualDisplayAutoOrientation;
        s.ClientVirtualDisplayWidth = _virtualDisplayReqWidth;
        s.ClientVirtualDisplayHeight = _virtualDisplayReqHeight;
        s.ClientVirtualDisplayDpiPercent = _virtualDisplayReqDpi;
        s.ClientVirtualDisplayOrientation = _virtualDisplayReqOrientation;
        s.ClientVirtualDisplayProjectionMode = Math.Clamp(_virtualDisplayProjectionMode, 0, 3);
        App.Engine.SettingsService.SaveSettings();
    }

    private void HandleClientDisplayChanged()
    {
        if (_isClosed || _remoteSessionEnded || !_hostStatus.VirtualDisplayActive) return;
        if (!_virtualDisplayAutoOrientation && !_virtualDisplayMatchClientScreen && _virtualDisplayReqDpi > 0) return;

        var metrics = DisplayHelper.GetMonitorMetricsForWindow(_hwnd);
        bool changed = (_virtualDisplayAutoOrientation && metrics.Orientation != _lastReportedClientOrient) ||
                       (_virtualDisplayMatchClientScreen &&
                        (metrics.LandscapeWidth != _lastReportedClientW || metrics.LandscapeHeight != _lastReportedClientH)) ||
                       (_virtualDisplayReqDpi <= 0 && metrics.DpiPercent != _lastReportedClientDpi);
        if (!changed) return;

        var (reqW, reqH, reqDpi, reqOrient) = ResolveDesiredVirtualDisplayParams();
        SendVirtualDisplayRequest(true, reqW, reqH, reqDpi, reqOrient);
        RebuildDisplayMenuItems();
    }

    private void SendVirtualDisplayRequest(bool enabled, int width, int height, int dpiPercent, int orientation)
    {
        if (_clientHandle == IntPtr.Zero || _isClosed || _remoteSessionEnded) return;
        var metrics = DisplayHelper.GetMonitorMetricsForWindow(_hwnd);
        int w = width > 0 ? width : metrics.LandscapeWidth;
        int h = height > 0 ? height : metrics.LandscapeHeight;
        int hz = Math.Clamp(_currentFps > 0 ? _currentFps : metrics.RefreshRate, 30, 240);
        // Mode 3 = Extended Second Display: makePrimary = 0 (non-primary), projectionMode = 2 (extend) => packed = 4!
        int packedMakePrimary = _virtualDisplayProjectionMode == 3
            ? (0 | (2 << 1))
            : (1 | (Math.Clamp(_virtualDisplayProjectionMode, 0, 2) << 1));
        NativeMethods.Osmium_ClientConfigureVirtualDisplay(
            _clientHandle,
            enabled ? 1 : 0,
            makePrimary: packedMakePrimary,
            w,
            h,
            hz,
            Math.Clamp(dpiPercent > 0 ? dpiPercent : metrics.DpiPercent, 100, 350),
            Math.Clamp(orientation, 0, 3));
    }

    private void UpdateDisplayMenuSelection()
    {
        int activeIdx = _hostStatus.ActiveDisplayIndex;
        foreach (var item in MenuSubDisplay.Items)
        {
            if (item is RadioMenuFlyoutItem radio && radio.Tag is int idx)
            {
                radio.IsChecked = idx == activeIdx;
            }
        }
    }

    private static void UpdateTabPathGeometries(DisplayTabVisual visual)
    {
        double w = visual.RootGrid.ActualWidth;
        double h = double.IsNaN(visual.RootGrid.Height) ? visual.RootGrid.ActualHeight : visual.RootGrid.Height;
        if (w < 24 || h < 16) return;

        visual.FillPath.Data = BuildTopHangingTabGeometry(w, h, 8.0, 8.0, closed: true, inset: 0.0);
        visual.StrokePath.Data = BuildTopHangingTabGeometry(w, h, 8.0, 8.0, closed: false, inset: 0.5);
    }

    private static Geometry BuildTopHangingTabGeometry(double w, double h, double skirtR, double cornerR, bool closed,
        double inset)
    {
        double left = inset;
        double top = closed ? 0.0 : inset;
        double right = Math.Max(left + 28.0, w - inset);
        double bottom = h - inset;
        double sR = Math.Min(skirtR, Math.Min((right - left) * 0.16, (bottom - top) * 0.35));
        double cR = Math.Min(cornerR, Math.Min((right - left) * 0.22, (bottom - top) * 0.45));

        var fig = new PathFigure
        {
            StartPoint = new Point(left, top),
            IsClosed = closed,
            IsFilled = closed
        };
        fig.Segments.Add(new ArcSegment
        {
            Point = new Point(left + sR, top + sR),
            Size = new Size(sR, sR),
            SweepDirection = SweepDirection.Clockwise,
            IsLargeArc = false
        });
        fig.Segments.Add(new LineSegment { Point = new Point(left + sR, bottom - cR) });
        fig.Segments.Add(new ArcSegment
        {
            Point = new Point(left + sR + cR, bottom),
            Size = new Size(cR, cR),
            SweepDirection = SweepDirection.Counterclockwise,
            IsLargeArc = false
        });
        fig.Segments.Add(new LineSegment { Point = new Point(right - sR - cR, bottom) });
        fig.Segments.Add(new ArcSegment
        {
            Point = new Point(right - sR, bottom - cR),
            Size = new Size(cR, cR),
            SweepDirection = SweepDirection.Counterclockwise,
            IsLargeArc = false
        });
        fig.Segments.Add(new LineSegment { Point = new Point(right - sR, top + sR) });
        fig.Segments.Add(new ArcSegment
        {
            Point = new Point(right, top),
            Size = new Size(sR, sR),
            SweepDirection = SweepDirection.Clockwise,
            IsLargeArc = false
        });

        var geo = new PathGeometry();
        geo.Figures.Add(fig);
        return geo;
    }

    private Brush ResolveDividerBrush()
        => ResolveThemeBrush("OsmiumDividerBrush", Windows.UI.Color.FromArgb(0x10, 0, 0, 0),
            Windows.UI.Color.FromArgb(0x18, 255, 255, 255));

    private Brush ResolveThemeBrush(string key, Windows.UI.Color fallbackLight, Windows.UI.Color fallbackDark)
    {
        bool isDark = RootSessionGrid.ActualTheme == ElementTheme.Dark;
        string themeKey = isDark ? "Dark" : "Light";
        foreach (var md in Application.Current.Resources.MergedDictionaries)
        {
            if (md.ThemeDictionaries.TryGetValue(themeKey, out var tdObj) &&
                tdObj is ResourceDictionary td &&
                td.TryGetValue(key, out var val) &&
                val is Brush b)
            {
                return b;
            }
        }

        if (Application.Current.Resources.TryGetValue(key, out var topVal) && topVal is Brush topBrush)
        {
            return topBrush;
        }

        return new SolidColorBrush(isDark ? fallbackDark : fallbackLight);
    }

    private void ApplyTitleBarChromeTheme()
    {
        if (_isFullscreen)
        {
            AppTitleBar.Background = new SolidColorBrush(Windows.UI.Color.FromArgb(0x8C, 0x14, 0x18, 0x21));
            TitleBarBottomDivider.Background = new SolidColorBrush(Windows.UI.Color.FromArgb(0x28, 0xFF, 0xFF, 0xFF));
            RemoteHostTitleText.Foreground = new SolidColorBrush(Windows.UI.Color.FromArgb(0xF2, 0xF8, 0xFA, 0xFC));
            SessionMenuButton.Background = new SolidColorBrush(Windows.UI.Color.FromArgb(0x28, 0xFF, 0xFF, 0xFF));
            SessionMenuButton.Foreground = new SolidColorBrush(Windows.UI.Color.FromArgb(0xF5, 0xF8, 0xFA, 0xFC));
            FileTransferToolbarButton.Background = SessionMenuButton.Background;
            FileTransferToolbarButton.Foreground = SessionMenuButton.Foreground;
        }
        else
        {
            AppTitleBar.Background = new SolidColorBrush(Windows.UI.Color.FromArgb(0x01, 0, 0, 0));
            TitleBarBottomDivider.Background = ResolveDividerBrush();
            RemoteHostTitleText.Foreground = ResolveThemeBrush(
                "TextFillColorPrimaryBrush",
                Windows.UI.Color.FromArgb(0xFF, 0x18, 0x1C, 0x24),
                Windows.UI.Color.FromArgb(0xFF, 0xF3, 0xF6, 0xFA));
            SessionMenuButton.Background = ResolveThemeBrush(
                "OsmiumSubtlePillBrush",
                Windows.UI.Color.FromArgb(0x0B, 0, 0, 0),
                Windows.UI.Color.FromArgb(0x16, 0xFF, 0xFF, 0xFF));
            SessionMenuButton.Foreground = ResolveThemeBrush(
                "TextFillColorPrimaryBrush",
                Windows.UI.Color.FromArgb(0xFF, 0x18, 0x1C, 0x24),
                Windows.UI.Color.FromArgb(0xFF, 0xF3, 0xF6, 0xFA));
            FileTransferToolbarButton.Background = SessionMenuButton.Background;
            FileTransferToolbarButton.Foreground = SessionMenuButton.Foreground;
        }
        UpdateMicToolbarButtonVisual();
        UpdateMouseModeToolbarButtonVisual();
    }

    private void UpdateMouseModeToolbarButtonVisual()
    {
        if (MouseModeToolbarButton == null || SessionMenuButton == null) return;

        // Hovering MouseModeToolbarButton opens the custom MouseSensitivityPopoverHost card,
        // so clear any WinUI native ToolTip that would overlap or fight the popover.
        ToolTipService.SetToolTip(MouseModeToolbarButton, null);

        if (_isCursorCaptured)
        {
            MouseModeToolbarButton.Background = new SolidColorBrush(Windows.UI.Color.FromArgb(0xDC, 0x25, 0x63, 0xEB));
            MouseModeToolbarButton.Foreground = new SolidColorBrush(Windows.UI.Color.FromArgb(0xFF, 0xFF, 0xFF, 0xFF));
            MouseModeToolbarText.Text = "视角已锁";
            MouseModeActiveDot.Fill = new SolidColorBrush(Windows.UI.Color.FromArgb(0xFF, 0x38, 0xBD, 0xF8));
            MouseModeActiveDot.Visibility = Visibility.Visible;
        }
        else if (_mouseMode == 1)
        {
            MouseModeToolbarButton.Background = new SolidColorBrush(Windows.UI.Color.FromArgb(0xD8, 0xD9, 0x77, 0x06));
            MouseModeToolbarButton.Foreground = new SolidColorBrush(Windows.UI.Color.FromArgb(0xFF, 0xFF, 0xFF, 0xFF));
            MouseModeToolbarText.Text = "锁鼠暂停";
            MouseModeActiveDot.Fill = new SolidColorBrush(Windows.UI.Color.FromArgb(0xFF, 0xFD, 0xE0, 0x47));
            MouseModeActiveDot.Visibility = Visibility.Visible;
        }
        else if (_mouseMode == 2)
        {
            MouseModeToolbarButton.Background = SessionMenuButton.Background;
            MouseModeToolbarButton.Foreground = SessionMenuButton.Foreground;
            MouseModeToolbarText.Text = "智能鼠标";
            MouseModeActiveDot.Fill = new SolidColorBrush(Windows.UI.Color.FromArgb(0xFF, 0x22, 0xC5, 0x5E));
            MouseModeActiveDot.Visibility = _hostStatus.VirtualMouseHardware ? Visibility.Visible : Visibility.Collapsed;
        }
        else
        {
            MouseModeToolbarButton.Background = SessionMenuButton.Background;
            MouseModeToolbarButton.Foreground = SessionMenuButton.Foreground;
            MouseModeToolbarText.Text = "办公鼠标";
            MouseModeActiveDot.Visibility = Visibility.Collapsed;
        }

        SyncMouseSensitivityPopoverUi();
    }

    private string GetActiveLocalMicDisplayName()
    {
        if (_localMicDevices.Count == 0) return string.Empty;
        if (!string.IsNullOrWhiteSpace(_selectedLocalMicId))
        {
            var matched = _localMicDevices.FirstOrDefault(m => m.Id == _selectedLocalMicId);
            if (!string.IsNullOrWhiteSpace(matched.Name)) return matched.Name;
        }
        var defMic = _localMicDevices.FirstOrDefault(m => m.IsDefault != 0);
        if (!string.IsNullOrWhiteSpace(defMic.Name)) return defMic.Name;
        return _localMicDevices[0].Name ?? string.Empty;
    }

    private void UpdateMicToolbarButtonVisual()
    {
        if (MicToolbarButton == null) return;
        if (_virtualMicEnabled)
        {
            string micName = GetActiveLocalMicDisplayName();
            string tip = string.IsNullOrWhiteSpace(micName)
                ? "麦克风透传已开启（本机 → 被控端）· 点击关闭"
                : $"麦克风透传已开启（{micName} → 被控端）· 点击关闭";
            MicToolbarButton.Background = new SolidColorBrush(Windows.UI.Color.FromArgb(0xDC, 0x05, 0x96, 0x69));
            MicToolbarButton.Foreground = new SolidColorBrush(Windows.UI.Color.FromArgb(0xFF, 0xFF, 0xFF, 0xFF));
            MicToolbarIcon.Glyph = "\uE720";
            MicToolbarBtnText.Text = "麦克风已开";
            MicActiveDot.Visibility = Visibility.Visible;
            ToolTipService.SetToolTip(MicToolbarButton, tip);
        }
        else
        {
            MicToolbarButton.Background = SessionMenuButton.Background;
            MicToolbarButton.Foreground = SessionMenuButton.Foreground;
            MicToolbarIcon.Glyph = "\uE720";
            MicToolbarBtnText.Text = "麦克风";
            MicActiveDot.Visibility = Visibility.Collapsed;
            ToolTipService.SetToolTip(MicToolbarButton, "点击开启麦克风透传（将本机麦克风声音传给被控端）");
        }
    }

    private void UpdateTabSelectionStyles()
    {
        bool isDark = RootSessionGrid.ActualTheme == ElementTheme.Dark;
        Brush activeBg;
        Brush hoverBg;
        Brush activeBorder;
        Brush dividerBrush;
        Brush activeFg;
        Brush hoverFg;
        Brush inactiveFg;

        if (_isFullscreen)
        {
            activeBg = new SolidColorBrush(Windows.UI.Color.FromArgb(0x88, 0x24, 0x2C, 0x3A));
            hoverBg = new SolidColorBrush(Windows.UI.Color.FromArgb(0x2C, 0x00, 0x00, 0x00));
            activeBorder = new SolidColorBrush(Windows.UI.Color.FromArgb(0x44, 0xFF, 0xFF, 0xFF));
            dividerBrush = new SolidColorBrush(Windows.UI.Color.FromArgb(0x30, 0xFF, 0xFF, 0xFF));
            activeFg = new SolidColorBrush(Windows.UI.Color.FromArgb(0xFF, 0xF8, 0xFA, 0xFC));
            hoverFg = new SolidColorBrush(Windows.UI.Color.FromArgb(0xF5, 0xFF, 0xFF, 0xFF));
            inactiveFg = new SolidColorBrush(Windows.UI.Color.FromArgb(0xD8, 0xE2, 0xE8, 0xF0));
        }
        else
        {
            activeBg = new SolidColorBrush(isDark
                ? Windows.UI.Color.FromArgb(0x26, 0xFF, 0xFF, 0xFF)
                : Windows.UI.Color.FromArgb(0xDC, 0xFF, 0xFF, 0xFF));
            hoverBg = new SolidColorBrush(isDark
                ? Windows.UI.Color.FromArgb(0x18, 0xFF, 0xFF, 0xFF)
                : Windows.UI.Color.FromArgb(0x12, 0x00, 0x00, 0x00));
            activeBorder = new SolidColorBrush(isDark
                ? Windows.UI.Color.FromArgb(0x30, 0xFF, 0xFF, 0xFF)
                : Windows.UI.Color.FromArgb(0x22, 0, 0, 0));
            dividerBrush = ResolveDividerBrush();
            activeFg = new SolidColorBrush(isDark
                ? Windows.UI.Color.FromArgb(0xFF, 0xF8, 0xFA, 0xFC)
                : Windows.UI.Color.FromArgb(0xFF, 0x0F, 0x17, 0x2A));
            hoverFg = new SolidColorBrush(isDark
                ? Windows.UI.Color.FromArgb(0xF0, 0xFF, 0xFF, 0xFF)
                : Windows.UI.Color.FromArgb(0xE6, 0x0F, 0x17, 0x2A));
            inactiveFg = new SolidColorBrush(isDark
                ? Windows.UI.Color.FromArgb(0xB8, 0xE2, 0xE8, 0xF0)
                : Windows.UI.Color.FromArgb(0xB8, 0x33, 0x41, 0x55));
        }

        var transparent = new SolidColorBrush(Colors.Transparent);
        int activeIdx = _hostStatus.ActiveDisplayIndex;

        foreach (var v in _tabVisuals)
        {
            bool active = v.DisplayIndex == activeIdx;
            double targetH = active ? 38.0 : 32.0;
            bool heightChanged = Math.Abs(v.RootGrid.Height - targetH) > 0.1;
            if (heightChanged)
            {
                v.RootGrid.Height = targetH;
            }

            v.FillPath.Fill = active ? activeBg : (v.IsHovered ? hoverBg : transparent);
            v.StrokePath.Stroke = active ? activeBorder : transparent;
            Brush fg = active ? activeFg : (v.IsHovered ? hoverFg : inactiveFg);
            v.Icon.Foreground = fg;
            v.TitleBlock.Foreground = fg;
            v.TitleBlock.FontWeight =
                active ? Microsoft.UI.Text.FontWeights.SemiBold : Microsoft.UI.Text.FontWeights.Normal;
            v.SwitchButton.Padding = active ? new Thickness(16, 0, 16, 0) : new Thickness(16, 0, 16, 2);
            Canvas.SetZIndex(v.RootGrid, active ? 5 : (v.IsHovered ? 2 : 1));
            if (heightChanged)
            {
                UpdateTabPathGeometries(v);
            }
        }

        foreach (var child in DisplayTabsPanel.Children)
        {
            if (child is Border sep && sep.Tag is ValueTuple<string, int> pair && pair.Item1 == "sep")
            {
                int leftIdx = pair.Item2;
                int pos = _renderedTabs.FindIndex(t => t.Index == leftIdx);
                bool nextIsActive = pos >= 0 && pos + 1 < _renderedTabs.Count &&
                                    _renderedTabs[pos + 1].Index == activeIdx;
                sep.Background = dividerBrush;
                sep.Visibility = (leftIdx == activeIdx || nextIsActive) ? Visibility.Collapsed : Visibility.Visible;
            }
        }

        UpdateDisplayMenuSelection();
    }

    private void TryAdaptWindowSizeToHostAspect(int hostW, int hostH, bool recenter, bool markAdapted)
    {
        if (_isClosed || _appWindow == null || _isFullscreen || hostW < 64 || hostH < 64) return;

        if (_appWindow.Presenter is OverlappedPresenter op && op.State != OverlappedPresenterState.Restored)
        {
            _lastAutoSizedHostW = hostW;
            _lastAutoSizedHostH = hostH;
            if (markAdapted) _hasAdaptedToStreamAspect = true;
            return;
        }

        if (_lastAutoSizedHostW == hostW && _lastAutoSizedHostH == hostH && (!markAdapted || _hasAdaptedToStreamAspect))
        {
            return;
        }

        try
        {
            var displayArea = DisplayArea.GetFromWindowId(_appWindow.Id, DisplayAreaFallback.Primary);
            if (displayArea == null) return;

            var workArea = displayArea.WorkArea;
            uint dpi = _hwnd != IntPtr.Zero ? GetDpiForWindow(_hwnd) : 96u;
            double scale = dpi > 0 ? dpi / 96.0 : 1.0;

            double barDip = AppTitleBar.ActualHeight > 1 ? AppTitleBar.ActualHeight : 46.0;
            int titleBarPx = (int)Math.Round(barDip * scale);
            int minWpx = (int)Math.Ceiling((hostW < hostH ? 380.0 : 560.0) * scale);

            int maxClientWpx = Math.Max(minWpx, (int)Math.Floor(workArea.Width * 0.90));
            int maxVideoHpx = Math.Max(280,
                (int)Math.Floor(workArea.Height * 0.90) - titleBarPx - (int)Math.Round(16.0 * scale));

            double fitScale = Math.Min((double)maxClientWpx / hostW, (double)maxVideoHpx / hostH);
            double chosenScale = Math.Min(1.0, fitScale);

            int videoWpx = Math.Max(minWpx, (int)Math.Round(hostW * chosenScale));
            int videoHpx = Math.Max(240, (int)Math.Round((double)videoWpx * hostH / hostW));
            if (videoHpx > maxVideoHpx)
            {
                videoHpx = maxVideoHpx;
                videoWpx = Math.Max(minWpx, (int)Math.Round((double)videoHpx * hostW / hostH));
            }

            if (videoWpx > maxClientWpx)
            {
                videoWpx = maxClientWpx;
                videoHpx = Math.Max(240, (int)Math.Round((double)videoWpx * hostH / hostW));
            }

            _lastAutoSizedHostW = hostW;
            _lastAutoSizedHostH = hostH;
            if (markAdapted) _hasAdaptedToStreamAspect = true;

            int targetClientW = videoWpx;
            int targetClientH = videoHpx + titleBarPx;
            if (_hwnd != IntPtr.Zero &&
                GetWindowRect(_hwnd, out var wr) &&
                GetClientRect(_hwnd, out var cr) &&
                wr.Right > wr.Left && cr.Bottom > cr.Top)
            {
                int overheadW = Math.Max(0, (wr.Right - wr.Left) - (cr.Right - cr.Left));
                int overheadH = Math.Max(0, (wr.Bottom - wr.Top) - (cr.Bottom - cr.Top));
                SetWindowPos(_hwnd, IntPtr.Zero, 0, 0, targetClientW + overheadW, targetClientH + overheadH,
                    SwpNoMove | SwpNoZOrder | SwpNoActivate);
            }
            else
            {
                _appWindow.ResizeClient(new SizeInt32(targetClientW, targetClientH));
            }

            if (recenter)
            {
                WindowManagerHelper.CenterWindowOnScreen(_appWindow, targetClientW, targetClientH);
            }

            DispatcherQueue.TryEnqueue(() =>
            {
                VerifyAndTrimVideoViewportAspect(hostW, hostH, recenter);
                UpdateVideoSwapChainSize();
                UpdateCachedVideoSurfaceBounds();
            });
        }
        catch
        {
        }
    }

    private void VerifyAndTrimVideoViewportAspect(int hostW, int hostH, bool recenter)
    {
        if (_isClosed || _isFullscreen || _hwnd == IntPtr.Zero || _appWindow == null || hostW <= 0 || hostH <= 0)
            return;
        if (_appWindow.Presenter is OverlappedPresenter op && op.State != OverlappedPresenterState.Restored)
            return;

        double dipW = VideoSwapChainPanel.ActualWidth;
        double dipH = VideoSwapChainPanel.ActualHeight;
        if (dipW < 64 || dipH < 64) return;

        float scale = VideoSwapChainPanel.CompositionScaleX > 0.1f
            ? VideoSwapChainPanel.CompositionScaleX
            : (float)(VideoSwapChainPanel.XamlRoot?.RasterizationScale ?? 1.0);
        int curWpx = (int)Math.Round(dipW * scale);
        int curHpx = (int)Math.Round(dipH * scale);
        int desiredHpx = Math.Max(200, (int)Math.Round((double)curWpx * hostH / hostW));
        int deltaH = desiredHpx - curHpx;
        if (Math.Abs(deltaH) < 1) return;

        if (GetWindowRect(_hwnd, out var wr))
        {
            int curWinW = wr.Right - wr.Left;
            int newWinH = Math.Max(320, (wr.Bottom - wr.Top) + deltaH);
            SetWindowPos(_hwnd, IntPtr.Zero, 0, 0, curWinW, newWinH, SwpNoMove | SwpNoZOrder | SwpNoActivate);
            if (recenter)
            {
                WindowManagerHelper.CenterWindowOnScreen(_appWindow, curWinW, newWinH);
            }

            UpdateVideoSwapChainSize();
            UpdateCachedVideoSurfaceBounds();
        }
    }

    private void InitializeOsdShadowLayer()
    {
        OsdShadowPanel.Children.Clear();
    }

    private void SyncOsdShadow()
    {
    }

    private void PopulateFpsMenu()
    {
        int[] options = [30, 60, 90, 120, 144, 165, 240];
        MenuSubFps.Items.Clear();
        bool matched = options.Contains(_currentFps);
        foreach (int fps in options)
        {
            var item = new RadioMenuFlyoutItem
            {
                Text = $"{fps} FPS",
                GroupName = "FpsGroup",
                Tag = fps,
                IsChecked = matched ? fps == _currentFps : fps == 60
            };
            item.Click += FpsMenuItem_Click;
            MenuSubFps.Items.Add(item);
        }
    }

    private sealed record ScaleOption(string Label, int Percent, int TargetW, int TargetH);

    private void RebuildScaleOptions(int nativeW, int nativeH)
    {
        bool prev = _isUpdatingUi;
        _isUpdatingUi = true;
        try
        {
            nativeW = Math.Max(640, nativeW);
            nativeH = Math.Max(360, nativeH);
            _lastScaleNativeW = nativeW;
            _lastScaleNativeH = nativeH;
            HostNativeResMenuItem.Text = LocalizationService.Format("Session_NativeResFmt", nativeW, nativeH);

            var opts = new List<ScaleOption>
            {
                new(LocalizationService.Format("Session_ScaleNativeFmt", nativeW, nativeH), 100, nativeW, nativeH)
            };

            int[] percents = [85, 75, 60, 50, 35];
            foreach (int pct in percents)
            {
                int sw = Math.Max(320, ((int)Math.Round(nativeW * pct / 100.0)) & ~1);
                int sh = Math.Max(180, ((int)Math.Round(nativeH * pct / 100.0)) & ~1);
                if (sw < nativeW && sh < nativeH)
                {
                    opts.Add(new(LocalizationService.Format("Session_ScalePercentFmt", pct, sw, sh), pct, sw, sh));
                }
            }

            (int rw, int rh)[] presets = [(2560, 1440), (1920, 1080), (1600, 900), (1280, 720)];
            foreach (var (rw, rh) in presets)
            {
                if (rw < nativeW && rh < nativeH)
                {
                    double boxScale = Math.Min((double)rw / nativeW, (double)rh / nativeH);
                    int fw = Math.Max(320, ((int)Math.Round(nativeW * boxScale)) & ~1);
                    int fh = Math.Max(180, ((int)Math.Round(nativeH * boxScale)) & ~1);
                    if (!opts.Any(o => o.TargetW == fw && o.TargetH == fh))
                    {
                        opts.Add(new(LocalizationService.Format("Session_ScaleBoxFmt", rw, rh, fw, fh), 0, fw, fh));
                    }
                }
            }

            int selectedIdx = 0;
            if (_targetCustomWidth > 0 && _targetCustomHeight > 0)
            {
                int fitW = nativeW;
                int fitH = nativeH;
                if (nativeW > _targetCustomWidth || nativeH > _targetCustomHeight)
                {
                    double boxScale = Math.Min((double)_targetCustomWidth / nativeW,
                        (double)_targetCustomHeight / nativeH);
                    fitW = Math.Max(320, ((int)Math.Round(nativeW * boxScale)) & ~1);
                    fitH = Math.Max(180, ((int)Math.Round(nativeH * boxScale)) & ~1);
                }

                int matchIdx = -1;
                for (int i = 0; i < opts.Count; i++)
                {
                    if (Math.Abs(opts[i].TargetW - fitW) <= 8 && Math.Abs(opts[i].TargetH - fitH) <= 8)
                    {
                        matchIdx = i;
                        break;
                    }
                }

                if (matchIdx < 0 && (fitW < nativeW || fitH < nativeH))
                {
                    opts.Add(new(
                        LocalizationService.Format("Session_ScaleBoxFmt", _targetCustomWidth, _targetCustomHeight, fitW,
                            fitH), 0, fitW, fitH));
                    matchIdx = opts.Count - 1;
                }

                selectedIdx = matchIdx >= 0 ? matchIdx : 0;
            }
            else
            {
                for (int i = 0; i < opts.Count; i++)
                {
                    if (opts[i].Percent > 0 && opts[i].Percent == _targetScalePercent)
                    {
                        selectedIdx = i;
                        break;
                    }
                }
            }

            MenuSubResolution.Items.Clear();
            for (int i = 0; i < opts.Count; i++)
            {
                var item = new RadioMenuFlyoutItem
                {
                    Text = opts[i].Label,
                    GroupName = "ViewScaleGroup",
                    Tag = opts[i],
                    IsChecked = i == selectedIdx
                };
                item.Click += ViewScaleMenuItem_Click;
                MenuSubResolution.Items.Add(item);
            }
        }
        finally
        {
            _isUpdatingUi = prev;
        }
    }

    private int GetSessionBitrateLimitKbps()
    {
        int route = _latestStats.TransportRoute > 0 ? _latestStats.TransportRoute : _launchArgs.TransportRoute;
        return route == 4 ? Math.Min(_maxBitrateKbps, 16000) : _maxBitrateKbps;
    }

    private void SendUpdatedVideoParams()
    {
        if (_clientHandle == IntPtr.Zero) return;

        int nativeW = _hostStatus.NativeWidth > 0 ? _hostStatus.NativeWidth : Math.Max(1920, _latestStats.NativeWidth);
        int nativeH = _hostStatus.NativeHeight > 0
            ? _hostStatus.NativeHeight
            : Math.Max(1080, _latestStats.NativeHeight);
        bool useNative = _targetCustomWidth <= 0 || _targetCustomHeight <= 0;
        int effW = useNative ? nativeW : Math.Min(_targetCustomWidth, nativeW);
        int effH = useNative ? nativeH : Math.Min(_targetCustomHeight, nativeH);
        int sendW = useNative ? 0 : effW;
        int sendH = useNative ? 0 : effH;

        int bitrate = _autoAdjustBitrate
            ? OsmiumSettings.GetDefaultBitrateKbps(effW, effH, _currentFps, _enableYuv444)
            : _manualBitrateKbps;
        _requestedBitrateKbps = Math.Clamp(bitrate, 500, GetSessionBitrateLimitKbps());

        App.Engine.Logging.Info(
            $"Client SendUpdatedVideoParams: send={sendW}x{sendH} (native={nativeW}x{nativeH}), fps={_currentFps}, bitrate={_requestedBitrateKbps}kbps, hdr={(_hostStatus.HostHdrEnabled && _enableHdr ? 1 : 0)}, yuv444={(_enableYuv444 ? 1 : 0)}");

        NativeMethods.Osmium_ClientUpdateVideoParams(
            _clientHandle,
            sendW,
            sendH,
            _currentFps,
            _requestedBitrateKbps,
            (_hostStatus.HostHdrEnabled && _enableHdr) ? 1 : 0,
            _enableYuv444 ? 1 : 0);
    }

    private void RefreshLocalMicList()
    {
        bool prev = _isUpdatingUi;
        _isUpdatingUi = true;
        try
        {
            var buf = new OsmiumAudioDeviceInfo[16];
            int count = NativeMethods.Osmium_EnumMicDevices(buf, buf.Length);
            _localMicDevices = buf.Take(count).ToList();

            MenuSubLocalMic.Items.Clear();
            int sel = -1;
            for (int i = 0; i < _localMicDevices.Count; i++)
            {
                var mic = _localMicDevices[i];
                if (!string.IsNullOrEmpty(_selectedLocalMicId) && mic.Id == _selectedLocalMicId)
                {
                    sel = i;
                }
                else if (sel < 0 && mic.IsDefault != 0)
                {
                    sel = i;
                }
            }

            if (_localMicDevices.Count == 0)
            {
                MenuSubLocalMic.Items.Add(new MenuFlyoutItem
                {
                    Text = LocalizationService.GetString("Session_NoLocalMic"),
                    IsEnabled = false
                });
                // Keep VirtualMicMenuItem enabled so user can still toggle/retry after plugging in a mic
                // or mount the remote virtual microphone cleanly.
                VirtualMicMenuItem.IsEnabled = true;
            }
            else
            {
                VirtualMicMenuItem.IsEnabled = true;
                int chosenIdx = Math.Max(0, sel);
                _selectedLocalMicId = _localMicDevices[chosenIdx].Id;

                for (int i = 0; i < _localMicDevices.Count; i++)
                {
                    var mic = _localMicDevices[i];
                    var item = new RadioMenuFlyoutItem
                    {
                        Text = mic.IsDefault != 0
                            ? LocalizationService.Format("Session_MicDefaultFmt", mic.Name)
                            : mic.Name,
                        GroupName = "LocalMicGroup",
                        Tag = mic.Id,
                        IsChecked = i == chosenIdx
                    };
                    item.Click += LocalMicMenuItem_Click;
                    MenuSubLocalMic.Items.Add(item);
                }
            }
        }
        finally
        {
            _isUpdatingUi = prev;
        }
    }

    private bool IsVirtualMouseEngagedNow
        => _mouseMode == 1 || (_mouseMode == 2 && _hostStatus.SmartFullscreenEngaged);

    private bool ShouldCaptureCursorNow
        => _isWindowFocused &&
           !_isClosed &&
           !_remoteSessionEnded &&
           !_userPausedVirtualCapture &&
           _openFlyoutCount == 0 &&
           IsVirtualMouseEngagedNow &&
           IsSessionWindowForeground(out IntPtr fg) &&
           fg == _hwnd;

    private void SyncKeyboardHookAndCursorCapture()
    {
        if (_isClosed) return;

        if (IsWindowMinimizedOrHidden())
        {
            _isWindowFocused = false;
        }

        if (ShouldCaptureCursorNow)
        {
            EngageCursorCapture();
        }
        else
        {
            ReleaseCursorCapture(manualPause: false);
        }

        bool isForeground = IsSessionWindowForeground(out IntPtr fg);
        bool wantKeyHook = !_isClosed && ((_isWindowFocused && isForeground) || _isCursorCaptured);
        bool wantHostForwarding = _isWindowFocused &&
                                  isForeground &&
                                  fg == _hwnd &&
                                  !_isClosed &&
                                  !_remoteSessionEnded &&
                                  _clientHandle != IntPtr.Zero &&
                                  _openFlyoutCount == 0 &&
                                  !IsTextInputFocused();
        SetLowLevelKeyboardHook(wantKeyHook);
        if (!wantHostForwarding)
        {
            ReleaseAllSwallowedRemoteKeys();
        }
    }

    private void OnCoordinatorClientSessionEstablished(string sessionId, long startedAtUnixMs)
    {
        if (_isClosed || _remoteSessionEnded) return;
        if (!string.Equals(sessionId, _launchArgs.SessionId, StringComparison.Ordinal)) return;

        DispatcherQueue.TryEnqueue(() =>
        {
            if (_isClosed || _remoteSessionEnded || _sessionMutuallyEstablished) return;
            _sessionMutuallyEstablished = true;
            _sessionClock.Restart();
            UpdateOsdDisplay();
        });
    }

    private void NotifyClientReadyForMutualConfirm()
    {
        if (_isClosed || _remoteSessionEnded || _sessionMutuallyEstablished) return;

        if (Interlocked.Exchange(ref _clientConfirmSent, 1) == 0)
        {
            _lastConfirmRetryTickMs = Environment.TickCount64;
            _ = App.Engine.Coordinator.ConfirmClientSessionAsync(_launchArgs.SessionId);
        }

        if (App.Engine.Coordinator.IsClientSessionEstablished(_launchArgs.SessionId))
        {
            _sessionMutuallyEstablished = true;
            if (!_sessionClock.IsRunning)
            {
                _sessionClock.Restart();
            }
        }
    }

    private void OnCoordinatorClientSessionEnded(string reason)
    {
        if (_isClosed) return;
        DispatcherQueue.TryEnqueue(() => HandleRemoteSessionEnded(reason));
    }

    private static string BuildSessionEndedText(string? msg)
        => string.IsNullOrWhiteSpace(msg) || msg.Contains("Host ended", StringComparison.OrdinalIgnoreCase)
            ? LocalizationService.GetString("Session_EndedByHost")
            : LocalizationService.Format("Session_EndedFmt", msg);

    private bool _reconnectingSession;
    private bool _replacedByNewSession;
    private CancellationTokenSource? _reconnectCts;

    internal void MarkReplacedByNewSession() => _replacedByNewSession = true;

    private void HandleRemoteSessionEnded(string? msg)
    {
        if (_isClosed || _remoteSessionEnded) return;
        _remoteSessionEnded = true;
        _endedReasonMsg = msg;
        _sessionClock.Stop();

        App.Engine.Coordinator.ClientSessionEnded -= OnCoordinatorClientSessionEnded;

        _uiTimer.Stop();
        _gamepadTimer.Stop();
        _toastHideTimer.Stop();
        _fullscreenBarHideTimer.Stop();

        ReleaseCursorCapture(manualPause: false);
        SetLowLevelKeyboardHook(false);
        DisposeAuxTransferChannel();

        WaitingProgressRing.IsActive = false;
        WaitingProgressRing.Visibility = Visibility.Collapsed;
        WaitingVideoText.Text = BuildSessionEndedText(msg);
        WaitingOverlaySubText.Text = string.IsNullOrWhiteSpace(_launchArgs.TargetDeviceName)
            ? DeviceIdentity.FormatDeviceId(_launchArgs.TargetDeviceId)
            : $"{_launchArgs.TargetDeviceName} ({DeviceIdentity.FormatDeviceId(_launchArgs.TargetDeviceId)})";
        WaitingOverlaySubText.Visibility = Visibility.Visible;
        WaitingOverlayActionsPanel.Visibility = Visibility.Visible;
        ReconnectSessionBtn.IsEnabled = true;
        WaitingVideoOverlay.IsHitTestVisible = true;
        WaitingVideoOverlay.Visibility = Visibility.Visible;

        StopMousePacer();
        IntPtr handle = Interlocked.Exchange(ref _clientHandle, IntPtr.Zero);
        if (handle != IntPtr.Zero)
        {
            _launchArgs.OnClientHandleReady?.Invoke(IntPtr.Zero);
            _ = Task.Run(() => NativeMethods.Osmium_StopClientEmbedded(handle));
        }
    }

    private async void ReconnectSessionBtn_Click(object sender, RoutedEventArgs e)
    {
        if (_isClosed || _reconnectingSession || App.CurrentApp == null) return;
        _reconnectingSession = true;
        ReconnectSessionBtn.IsEnabled = false;
        WaitingProgressRing.Visibility = Visibility.Visible;
        WaitingProgressRing.IsActive = true;
        WaitingVideoText.Text = "正在重新连接...";
        WaitingOverlaySubText.Text = string.IsNullOrWhiteSpace(_launchArgs.TargetDeviceName)
            ? DeviceIdentity.FormatDeviceId(_launchArgs.TargetDeviceId)
            : $"目标设备：{_launchArgs.TargetDeviceName}";
        WaitingOverlaySubText.Visibility = Visibility.Visible;

        _reconnectCts?.Cancel();
        _reconnectCts?.Dispose();
        var cts = new CancellationTokenSource();
        _reconnectCts = cts;

        void OnStage(string stage)
        {
            if (_isClosed || cts.IsCancellationRequested) return;
            DispatcherQueue.TryEnqueue(() =>
            {
                if (!_isClosed && _reconnectingSession)
                {
                    WaitingOverlaySubText.Text = stage;
                    WaitingOverlaySubText.Visibility = Visibility.Visible;
                }
            });
        }

        App.Engine.Coordinator.ClientStageUpdated += OnStage;
        try
        {
            var (ok, errMsg) = await App.CurrentApp.ReconnectFromLaunchArgsAsync(_launchArgs, cts.Token);
            if (!_isClosed && !ok)
            {
                WaitingProgressRing.IsActive = false;
                WaitingProgressRing.Visibility = Visibility.Collapsed;
                WaitingVideoText.Text = string.IsNullOrWhiteSpace(errMsg) ? "重新连接失败" : errMsg;
                ReconnectSessionBtn.IsEnabled = true;
            }
        }
        catch (OperationCanceledException)
        {
        }
        catch (Exception ex)
        {
            if (!_isClosed)
            {
                WaitingProgressRing.IsActive = false;
                WaitingProgressRing.Visibility = Visibility.Collapsed;
                WaitingVideoText.Text = $"重新连接失败：{ex.Message}";
                ReconnectSessionBtn.IsEnabled = true;
            }
        }
        finally
        {
            App.Engine.Coordinator.ClientStageUpdated -= OnStage;
            _reconnectingSession = false;
        }
    }

    private void CloseEndedSessionBtn_Click(object sender, RoutedEventArgs e)
    {
        try { _reconnectCts?.Cancel(); } catch { }
        try { Close(); } catch { }
    }
}