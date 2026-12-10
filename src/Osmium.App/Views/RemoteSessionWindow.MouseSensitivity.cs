using System.Diagnostics;
using Microsoft.UI;
using Microsoft.UI.Dispatching;
using Microsoft.UI.Input;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Osmium.Core.Interop;
using Osmium.Core.Models;
using Windows.Foundation;
using Windows.UI;
using DispatcherQueueTimer = Microsoft.UI.Dispatching.DispatcherQueueTimer;

namespace Osmium.App.Views;

public sealed partial class RemoteSessionWindow : Window
{
    private DispatcherQueueTimer? _fullscreenBarRevealTimer;
    private DispatcherQueueTimer? _mousePopoverOpenTimer;
    private DispatcherQueueTimer? _mousePopoverCloseTimer;

    private volatile bool _pointerInMouseModeButton;
    private volatile bool _pointerInMousePopover;
    private volatile bool _mousePopoverOpen;
    private volatile bool _mousePopoverSliderPointerActive;

    private double _mouseDesktopSensitivity = RemoteSessionInputPolicy.DefaultMouseSensitivity;
    private double _mouse3DSensitivity = RemoteSessionInputPolicy.DefaultMouseSensitivity;

    private float _virtualDesktopNormX = 0.5f;
    private float _virtualDesktopNormY = 0.5f;
    private volatile bool _virtualDesktopSeeded;
    private bool _hasPrevDesktopRawAbs;
    private int _prevDesktopRawAbsX;
    private int _prevDesktopRawAbsY;
    private int _desktopCursorOverlayPending;
    private uint _lastBlockedOverlaySeq;

    private bool IsDesktopSensitivityScaledNow
        => RemoteSessionInputPolicy.IsDesktopScalingActive(Volatile.Read(ref _mouseDesktopSensitivity)) &&
           !_isCursorCaptured &&
           _pointerInVideoSurface &&
           !_pointerInTopBar &&
           !_pointerInMousePopover &&
           !_mousePopoverOpen &&
           _openFlyoutCount == 0 &&
           _isWindowFocused &&
           !_remoteSessionEnded &&
           !IsWindowMinimizedOrHidden();

    private void InitializeFullscreenEdgeAndMouseSensitivity()
    {
        var s = App.Engine.SettingsService.Settings;
        Volatile.Write(ref _mouseDesktopSensitivity, RemoteSessionInputPolicy.ClampSensitivity(s.ClientDesktopMouseSensitivity));
        Volatile.Write(ref _mouse3DSensitivity, RemoteSessionInputPolicy.ClampSensitivity(s.Client3DMouseSensitivity));

        _fullscreenBarRevealTimer = DispatcherQueue.CreateTimer();
        _fullscreenBarRevealTimer.Interval = TimeSpan.FromMilliseconds(RemoteSessionInputPolicy.FullscreenTopBarRevealDwellMs);
        _fullscreenBarRevealTimer.IsRepeating = false;
        _fullscreenBarRevealTimer.Tick += (_, _) =>
        {
            _fullscreenBarRevealTimer?.Stop();
            if (_isClosed || !_isFullscreen || !_isWindowFocused || _isCursorCaptured) return;
            if ((_xamlPressedButtonsMask | _rawPressedButtonsMask) != 0) return;
            if (!TryGetCursorAndWindowTopPx(out int curY, out int winTopPx)) return;
            if (RemoteSessionInputPolicy.ShouldCancelFullscreenTopBarReveal(
                    curY, winTopPx, _isFullscreen, _isWindowFocused, _isCursorCaptured,
                    (_xamlPressedButtonsMask | _rawPressedButtonsMask) != 0))
            {
                return;
            }
            RevealFullscreenTopBarNow();
        };

        _mousePopoverOpenTimer = DispatcherQueue.CreateTimer();
        _mousePopoverOpenTimer.Interval = TimeSpan.FromMilliseconds(85);
        _mousePopoverOpenTimer.IsRepeating = false;
        _mousePopoverOpenTimer.Tick += (_, _) =>
        {
            _mousePopoverOpenTimer?.Stop();
            if (_pointerInMouseModeButton && !_isCursorCaptured && !_isClosed && !_remoteSessionEnded)
            {
                OpenMouseSensitivityPopover();
            }
        };

        _mousePopoverCloseTimer = DispatcherQueue.CreateTimer();
        _mousePopoverCloseTimer.Interval = TimeSpan.FromMilliseconds(220);
        _mousePopoverCloseTimer.IsRepeating = false;
        _mousePopoverCloseTimer.Tick += (_, _) =>
        {
            _mousePopoverCloseTimer?.Stop();
            if (!_pointerInMouseModeButton && !_pointerInMousePopover && !_mousePopoverSliderPointerActive)
            {
                CloseMouseSensitivityPopover();
            }
        };

        SyncMouseSensitivityPopoverUi();
    }

    private void StopFullscreenEdgeAndMouseSensitivityTimers()
    {
        _fullscreenBarRevealTimer?.Stop();
        _mousePopoverOpenTimer?.Stop();
        _mousePopoverCloseTimer?.Stop();
    }

    private bool TryGetCursorAndWindowTopPx(out int cursorScreenY, out int windowTopPx)
    {
        cursorScreenY = 0;
        windowTopPx = 0;
        if (_hwnd == IntPtr.Zero || !GetCursorPos(out var cur) || !GetWindowRect(_hwnd, out var wr))
        {
            return false;
        }
        cursorScreenY = cur.Y;
        windowTopPx = wr.Top;
        return true;
    }

    /// <summary>
    /// Strictly evaluates whether the pointer is genuinely resting against the top edge
    /// of the screen (0..1 physical px) before revealing the fullscreen top bar.
    /// </summary>
    private void EvaluateFullscreenTopEdgeHover()
    {
        if (_isClosed || !_isFullscreen || _hwnd == IntPtr.Zero) return;
        if (!TryGetCursorAndWindowTopPx(out int curY, out int winTopPx)) return;

        bool btnHeld = (_xamlPressedButtonsMask | _rawPressedButtonsMask) != 0;
        bool barVisible = AppTitleBar != null && AppTitleBar.Visibility == Visibility.Visible;

        if (barVisible)
        {
            _fullscreenBarRevealTimer?.Stop();
            return;
        }

        if (RemoteSessionInputPolicy.ShouldStartFullscreenTopBarReveal(
                curY, winTopPx, _isFullscreen, _isWindowFocused, _isCursorCaptured, btnHeld, barVisible))
        {
            if (_fullscreenBarRevealTimer != null && !_fullscreenBarRevealTimer.IsRunning)
            {
                _fullscreenBarRevealTimer.Start();
            }
        }
        else if (RemoteSessionInputPolicy.ShouldCancelFullscreenTopBarReveal(
                     curY, winTopPx, _isFullscreen, _isWindowFocused, _isCursorCaptured, btnHeld))
        {
            _fullscreenBarRevealTimer?.Stop();
        }
    }

    private void RevealFullscreenTopBarNow()
    {
        if (_isClosed || !_isFullscreen) return;
        _pointerInTopBar = true;
        _pointerInVideoSurface = false;
        _fullscreenBarHideTimer.Stop();
        _fullscreenBarRevealTimer?.Stop();
        AppTitleBar.Visibility = Visibility.Visible;
        UpdateLocalVideoCursorVisibility();
        UpdateTitleBarPassthroughRegions();
    }

    private void DismissStrayToolTipPopups()
    {
        try
        {
            var root = RootSessionGrid?.XamlRoot;
            if (root == null) return;
            foreach (var popup in VisualTreeHelper.GetOpenPopupsForXamlRoot(root))
            {
                if (popup.Child is ToolTip)
                {
                    popup.IsOpen = false;
                }
            }
        }
        catch
        {
        }
    }

    private void MouseModeToolbarButton_PointerEntered(object sender, PointerRoutedEventArgs e)
    {
        _pointerInMouseModeButton = true;
        _mousePopoverCloseTimer?.Stop();
        _fullscreenBarHideTimer.Stop();
        if (_isCursorCaptured || _isClosed || _remoteSessionEnded) return;

        if (_mousePopoverOpen)
        {
            PositionMouseSensitivityPopover();
            SyncMouseSensitivityPopoverUi();
        }
        else if (_mousePopoverOpenTimer != null)
        {
            _mousePopoverOpenTimer.Stop();
            _mousePopoverOpenTimer.Start();
        }
    }

    private void MouseModeToolbarButton_PointerExited(object sender, PointerRoutedEventArgs e)
    {
        _pointerInMouseModeButton = false;
        _mousePopoverOpenTimer?.Stop();
        ScheduleMousePopoverClose();
    }

    private void MouseSensitivityPopoverHost_PointerEntered(object sender, PointerRoutedEventArgs e)
    {
        _pointerInMousePopover = true;
        _pointerInVideoSurface = false;
        _mousePopoverCloseTimer?.Stop();
        _fullscreenBarHideTimer.Stop();
        UpdateLocalVideoCursorVisibility();
    }

    private void MouseSensitivityPopoverHost_PointerExited(object sender, PointerRoutedEventArgs e)
    {
        _pointerInMousePopover = false;
        ScheduleMousePopoverClose();
    }

    private void MouseSensitivitySlider_PointerPressed(object sender, PointerRoutedEventArgs e)
    {
        _mousePopoverSliderPointerActive = true;
        _mousePopoverCloseTimer?.Stop();
        _fullscreenBarHideTimer.Stop();
    }

    private void MouseSensitivitySlider_PointerReleasedOrLost(object sender, PointerRoutedEventArgs e)
    {
        _mousePopoverSliderPointerActive = false;
        if (!_pointerInMouseModeButton && !_pointerInMousePopover)
        {
            ScheduleMousePopoverClose();
        }
    }

    private void ScheduleMousePopoverClose()
    {
        if (!_mousePopoverOpen || _mousePopoverSliderPointerActive) return;
        _mousePopoverCloseTimer?.Stop();
        _mousePopoverCloseTimer?.Start();
    }

    private void OpenMouseSensitivityPopover()
    {
        if (_isClosed || _remoteSessionEnded || MouseSensitivityPopoverHost == null) return;
        SyncMouseSensitivityPopoverUi();
        PositionMouseSensitivityPopover();
        _mousePopoverOpen = true;
        MouseSensitivityPopoverHost.Visibility = Visibility.Visible;
        MouseSensitivityPopoverHost.IsHitTestVisible = true;
        _fullscreenBarHideTimer.Stop();
        UpdateTitleBarPassthroughRegions();
        UpdateLocalVideoCursorVisibility();
    }

    private void CloseMouseSensitivityPopover()
    {
        _mousePopoverOpenTimer?.Stop();
        _mousePopoverCloseTimer?.Stop();
        _pointerInMousePopover = false;
        _mousePopoverSliderPointerActive = false;
        if (!_mousePopoverOpen && MouseSensitivityPopoverHost?.Visibility != Visibility.Visible)
        {
            return;
        }

        _mousePopoverOpen = false;
        if (MouseSensitivityPopoverHost != null)
        {
            MouseSensitivityPopoverHost.Visibility = Visibility.Collapsed;
            MouseSensitivityPopoverHost.IsHitTestVisible = false;
        }

        UpdateTitleBarPassthroughRegions();

        if (_isFullscreen && !_pointerInTopBar && _openFlyoutCount == 0)
        {
            _fullscreenBarHideTimer.Stop();
            _fullscreenBarHideTimer.Start();
        }
        UpdateLocalVideoCursorVisibility();
    }

    private void PositionMouseSensitivityPopover()
    {
        if (MouseSensitivityPopoverHost == null || MouseModeToolbarButton == null || RootSessionGrid == null) return;
        try
        {
            double rootW = RootSessionGrid.ActualWidth;
            double btnW = MouseModeToolbarButton.ActualWidth;
            double btnH = MouseModeToolbarButton.ActualHeight;
            if (rootW < 100 || btnW < 10) return;

            var pt = MouseModeToolbarButton.TransformToVisual(RootSessionGrid).TransformPoint(new Point(0, btnH));
            const double popoverW = 304.0;
            double left = pt.X + (btnW - popoverW) * 0.5;
            left = Math.Clamp(left, 10.0, Math.Max(10.0, rootW - popoverW - 10.0));
            double top = Math.Max(0.0, pt.Y - 2.0);
            MouseSensitivityPopoverHost.Margin = new Thickness(left, top, 0, 0);
        }
        catch
        {
        }
    }

    private void SyncMouseSensitivityPopoverUi()
    {
        if (DesktopSensitivitySlider == null || Mouse3DSensitivitySlider == null) return;
        bool prevUpdating = _isUpdatingUi;
        _isUpdatingUi = true;
        try
        {
            double desk = Volatile.Read(ref _mouseDesktopSensitivity);
            double s3d = Volatile.Read(ref _mouse3DSensitivity);

            DesktopSensitivitySlider.Value = desk;
            DesktopSensitivityValueText.Text = $"{desk:F2}x";
            DesktopSensitivityResetBtn.Visibility = RemoteSessionInputPolicy.IsDesktopScalingActive(desk)
                ? Visibility.Visible
                : Visibility.Collapsed;

            Mouse3DSensitivitySlider.Value = s3d;
            Mouse3DSensitivityValueText.Text = $"{s3d:F2}x";
            Mouse3DSensitivityResetBtn.Visibility = Math.Abs(s3d - 1.0) >= RemoteSessionInputPolicy.NativeUnityEpsilon
                ? Visibility.Visible
                : Visibility.Collapsed;

            string hidLabel = (_hostStatus.VirtualMouseHardware, _hostStatus.VirtualKeyboardHardware) switch
            {
                (true, true) => "HID 硬件键鼠",
                (true, false) => "HID 硬件鼠标",
                _ => "虚拟相对鼠标"
            };
            MousePopoverHidBadgeText.Text = hidLabel;

            var activeBg = new SolidColorBrush(Color.FromArgb(0xFF, 0x25, 0x63, 0xEB));
            var activeFg = new SolidColorBrush(Colors.White);
            var idleBg = new SolidColorBrush(Color.FromArgb(0x1C, 0xFF, 0xFF, 0xFF));
            var idleFg = new SolidColorBrush(Color.FromArgb(0xFF, 0xCB, 0xD5, 0xE1));

            void StyleModePill(Button btn, bool selected)
            {
                btn.Background = selected ? activeBg : idleBg;
                btn.Foreground = selected ? activeFg : idleFg;
            }

            StyleModePill(MousePopoverSmartBtn, _mouseMode == 2);
            StyleModePill(MousePopoverDesktopBtn, _mouseMode == 0);
            StyleModePill(MousePopover3DLockBtn, _mouseMode == 1);
        }
        finally
        {
            _isUpdatingUi = prevUpdating;
        }
    }

    private void MousePopoverModeBtn_Click(object sender, RoutedEventArgs e)
    {
        if (_clientHandle == IntPtr.Zero || sender is not Button { Tag: string tagStr } ||
            !int.TryParse(tagStr, out int mode))
        {
            return;
        }

        _mouseMode = Math.Clamp(mode, 0, 2);
        _userPausedVirtualCapture = false;
        UpdateMouseModeStatusLabel();
        SyncMouseSensitivityPopoverUi();

        App.Engine.SettingsService.Settings.PreferredMouseMode = (RemoteMouseMode)_mouseMode;
        App.Engine.SettingsService.SaveSettings();
        NativeMethods.Osmium_ClientSetMouseMode(_clientHandle, _mouseMode, _mouseMode == 0 ? 1 : 0);

        if (_mouseMode == 1)
        {
            CloseMouseSensitivityPopover();
        }

        UpdateLocalVideoCursorVisibility();
        DispatcherQueue.TryEnqueue(() =>
        {
            if (!_isClosed)
            {
                VideoInputSurface.Focus(FocusState.Programmatic);
                SyncKeyboardHookAndCursorCapture();
            }
        });
    }

    private void DesktopSensitivitySlider_ValueChanged(object sender, RangeBaseValueChangedEventArgs e)
    {
        if (_isUpdatingUi) return;
        double clamped = RemoteSessionInputPolicy.ClampSensitivity(e.NewValue);
        bool wasScaled = RemoteSessionInputPolicy.IsDesktopScalingActive(Volatile.Read(ref _mouseDesktopSensitivity));
        Volatile.Write(ref _mouseDesktopSensitivity, clamped);
        bool isScaled = RemoteSessionInputPolicy.IsDesktopScalingActive(clamped);

        if (DesktopSensitivityValueText != null)
        {
            DesktopSensitivityValueText.Text = $"{clamped:F2}x";
        }
        if (DesktopSensitivityResetBtn != null)
        {
            DesktopSensitivityResetBtn.Visibility = isScaled ? Visibility.Visible : Visibility.Collapsed;
        }

        if (wasScaled && !isScaled)
        {
            _virtualDesktopSeeded = false;
            _hasPrevDesktopRawAbs = false;
        }

        App.Engine.SettingsService.Settings.ClientDesktopMouseSensitivity = clamped;
        App.Engine.SettingsService.SaveSettings();
        UpdateLocalVideoCursorVisibility();
    }

    private void DesktopSensitivityResetBtn_Click(object sender, RoutedEventArgs e)
    {
        Volatile.Write(ref _mouseDesktopSensitivity, RemoteSessionInputPolicy.DefaultMouseSensitivity);
        _virtualDesktopSeeded = false;
        _hasPrevDesktopRawAbs = false;
        App.Engine.SettingsService.Settings.ClientDesktopMouseSensitivity = RemoteSessionInputPolicy.DefaultMouseSensitivity;
        App.Engine.SettingsService.SaveSettings();
        SyncMouseSensitivityPopoverUi();
        UpdateLocalVideoCursorVisibility();
    }

    private void Mouse3DSensitivitySlider_ValueChanged(object sender, RangeBaseValueChangedEventArgs e)
    {
        if (_isUpdatingUi) return;
        double clamped = RemoteSessionInputPolicy.ClampSensitivity(e.NewValue);
        Volatile.Write(ref _mouse3DSensitivity, clamped);

        if (Mouse3DSensitivityValueText != null)
        {
            Mouse3DSensitivityValueText.Text = $"{clamped:F2}x";
        }
        if (Mouse3DSensitivityResetBtn != null)
        {
            Mouse3DSensitivityResetBtn.Visibility = Math.Abs(clamped - 1.0) >= RemoteSessionInputPolicy.NativeUnityEpsilon
                ? Visibility.Visible
                : Visibility.Collapsed;
        }

        App.Engine.SettingsService.Settings.Client3DMouseSensitivity = clamped;
        App.Engine.SettingsService.SaveSettings();
    }

    private void Mouse3DSensitivityResetBtn_Click(object sender, RoutedEventArgs e)
    {
        Volatile.Write(ref _mouse3DSensitivity, RemoteSessionInputPolicy.DefaultMouseSensitivity);
        App.Engine.SettingsService.Settings.Client3DMouseSensitivity = RemoteSessionInputPolicy.DefaultMouseSensitivity;
        App.Engine.SettingsService.SaveSettings();
        SyncMouseSensitivityPopoverUi();
    }

    private (double vpW, double vpH) ComputeVideoViewportPx()
    {
        int sw = Math.Max(1, _surfWidthPx);
        int sh = Math.Max(1, _surfHeightPx);
        int srcW = _cachedStreamWidth;
        int srcH = _cachedStreamHeight;
        if (srcW <= 0 || srcH <= 0) return (sw, sh);

        double srcAspect = (double)srcW / srcH;
        double dstAspect = (double)sw / sh;
        if (srcAspect > dstAspect)
        {
            return (sw, Math.Max(1.0, sw / srcAspect));
        }
        return (Math.Max(1.0, sh * srcAspect), sh);
    }

    private void SeedVirtualDesktopCursorFromSurfaceDip(Point surfaceDip)
    {
        var (nx, ny) = ComputeNormalizedVideoCoords(surfaceDip);
        lock (_mousePacerLock)
        {
            _virtualDesktopNormX = nx;
            _virtualDesktopNormY = ny;
            _virtualDesktopSeeded = true;
        }
        _hasPrevDesktopRawAbs = false;
    }

    private void QueueDesktopScaledCursorOverlayUpdate(float normX, float normY)
    {
        if (Interlocked.Exchange(ref _desktopCursorOverlayPending, 1) != 0) return;
        DispatcherQueue.TryEnqueue(() =>
        {
            Interlocked.Exchange(ref _desktopCursorOverlayPending, 0);
            if (_isClosed || _isCursorCaptured || _remoteCursorUseVideo) return;
            float nx, ny;
            lock (_mousePacerLock)
            {
                nx = _virtualDesktopNormX;
                ny = _virtualDesktopNormY;
            }
            PositionRemoteCursorOverlay(MapNormToSurfaceDip(nx, ny));
        });
    }

    private void ProcessDesktopScaledRawMouseMove(in RawMouse rm, IntPtr handle, long now, long minTicks)
    {
        double dx = 0.0;
        double dy = 0.0;
        if ((rm.Flags & MouseMoveAbsolute) == 0)
        {
            _hasPrevDesktopRawAbs = false;
            dx = rm.LastX;
            dy = rm.LastY;
        }
        else if (rm.LastX != 0 || rm.LastY != 0)
        {
            if (_hasPrevDesktopRawAbs)
            {
                bool isVirtDesk = (rm.Flags & MouseVirtualDesktop) != 0;
                double screenW = Math.Max(1, GetSystemMetrics(isVirtDesk ? SmCxVirtualScreen : SmCxScreen));
                double screenH = Math.Max(1, GetSystemMetrics(isVirtDesk ? SmCyVirtualScreen : SmCyScreen));
                double adx = (rm.LastX - _prevDesktopRawAbsX) * screenW / 65535.0;
                double ady = (rm.LastY - _prevDesktopRawAbsY) * screenH / 65535.0;
                if (Math.Abs(adx) <= 500.0 && Math.Abs(ady) <= 500.0)
                {
                    dx = adx;
                    dy = ady;
                }
            }
            _prevDesktopRawAbsX = rm.LastX;
            _prevDesktopRawAbsY = rm.LastY;
            _hasPrevDesktopRawAbs = true;
        }

        if (dx == 0.0 && dy == 0.0) return;

        var (vpW, vpH) = ComputeVideoViewportPx();
        double deskSens = Volatile.Read(ref _mouseDesktopSensitivity);
        RemoteSessionInputPolicy.DesktopScaledMoveResult res;

        lock (_mousePacerLock)
        {
            if (!_virtualDesktopSeeded)
            {
                if (TrySampleCurrentCursorNorm(out float initX, out float initY))
                {
                    _virtualDesktopNormX = initX;
                    _virtualDesktopNormY = initY;
                }
                _virtualDesktopSeeded = true;
            }

            res = RemoteSessionInputPolicy.IntegrateDesktopScaledMove(
                _virtualDesktopNormX, _virtualDesktopNormY, dx, dy, deskSens, vpW, vpH);
            _virtualDesktopNormX = res.NormX;
            _virtualDesktopNormY = res.NormY;

            if ((now - _lastMouseSendTicks) >= minTicks)
            {
                if (Math.Abs(res.NormX - _lastSentNormX) >= 1e-5f ||
                    Math.Abs(res.NormY - _lastSentNormY) >= 1e-5f)
                {
                    _lastSentNormX = res.NormX;
                    _lastSentNormY = res.NormY;
                    _hasPendingAbsMove = false;
                    _lastMouseSendTicks = now;
                    NativeMethods.Osmium_ClientSendMouseMove(handle, 1, res.NormX, res.NormY);
                }
            }
            else
            {
                _hasPendingAbsMove = true;
                _mousePacerWake.Set();
            }
        }

        QueueDesktopScaledCursorOverlayUpdate(res.NormX, res.NormY);

        // Trap-free local cursor management:
        // - If the user pushes past an edge of the remote desktop, release local cursor to that exact edge
        //   so they can seamlessly reach the title bar, fullscreen top edge, or another local monitor!
        // - While strictly inside the remote desktop, gently recenter if the local cursor gets within
        //   48px of a VideoInputSurface edge (critical for low sensitivities like 0.25x).
        if (_hwnd != IntPtr.Zero && GetCursorPos(out var curScr))
        {
            var curCli = curScr;
            if (ScreenToClient(_hwnd, ref curCli))
            {
                int sl = _surfLeftPx;
                int st = _surfTopPx;
                int sw = _surfWidthPx;
                int sh = _surfHeightPx;
                if (sw >= 120 && sh >= 120)
                {
                    if (res.EscapedAnyEdge)
                    {
                        var edgePt = new NativePoint
                        {
                            X = res.EscapedLeft ? sl : (res.EscapedRight ? sl + sw - 1 : Math.Clamp(curCli.X, sl, sl + sw - 1)),
                            Y = res.EscapedTop ? st : (res.EscapedBottom ? st + sh - 1 : Math.Clamp(curCli.Y, st, st + sh - 1))
                        };
                        ClientToScreen(_hwnd, ref edgePt);
                        SetCursorPos(edgePt.X, edgePt.Y);
                    }
                    else
                    {
                        const int pad = 48;
                        bool nearEdge = curCli.X <= sl + pad || curCli.X >= sl + sw - pad ||
                                        curCli.Y <= st + pad || curCli.Y >= st + sh - pad;
                        if (nearEdge)
                        {
                            var center = new NativePoint { X = sl + sw / 2, Y = st + sh / 2 };
                            ClientToScreen(_hwnd, ref center);
                            SetCursorPos(center.X, center.Y);
                        }
                    }
                }
            }
        }
    }
}
