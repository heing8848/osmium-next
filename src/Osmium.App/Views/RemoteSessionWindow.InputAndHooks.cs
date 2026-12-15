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
    private (float normX, float normY) ComputeNormalizedVideoCoords(Point localDip)
    {
        double vw = Math.Max(1.0, VideoInputSurface.ActualWidth);
        double vh = Math.Max(1.0, VideoInputSurface.ActualHeight);

        int srcW = _latestStats.VideoWidth > 0 ? _latestStats.VideoWidth : Math.Max(1, _hostStatus.StreamWidth);
        int srcH = _latestStats.VideoHeight > 0 ? _latestStats.VideoHeight : Math.Max(1, _hostStatus.StreamHeight);
        if (srcW <= 0 || srcH <= 0)
        {
            return (Math.Clamp((float)(localDip.X / vw), 0f, 1f), Math.Clamp((float)(localDip.Y / vh), 0f, 1f));
        }

        double srcAspect = (double)srcW / srcH;
        double dstAspect = vw / vh;
        double vpW, vpH, vpX, vpY;
        if (srcAspect > dstAspect)
        {
            vpW = vw;
            vpH = vw / srcAspect;
            vpX = 0.0;
            vpY = (vh - vpH) * 0.5;
        }
        else
        {
            vpH = vh;
            vpW = vh * srcAspect;
            vpY = 0.0;
            vpX = (vw - vpW) * 0.5;
        }

        float nx = Math.Clamp((float)((localDip.X - vpX) / Math.Max(1.0, vpW)), 0f, 1f);
        float ny = Math.Clamp((float)((localDip.Y - vpY) / Math.Max(1.0, vpH)), 0f, 1f);
        return (nx, ny);
    }

    private void VideoInputSurface_PointerEntered(object sender, PointerRoutedEventArgs e)
    {
        _pointerInVideoSurface = true;
        _pointerInTopBar = false;
        DismissStrayToolTipPopups();
        EnsureChildHwndsSubclassed();
        UpdateCachedVideoSurfaceBounds();
        var pt = e.GetCurrentPoint(VideoInputSurface);
        SeedVirtualDesktopCursorFromSurfaceDip(pt.Position);
        PositionRemoteCursorOverlay(pt.Position);
        UpdateLocalVideoCursorVisibility();
        if (_clientHandle == IntPtr.Zero || _isCursorCaptured || _isClosed || _remoteSessionEnded ||
            _openFlyoutCount > 0) return;
        var (nx, ny) = ComputeNormalizedVideoCoords(pt.Position);
        SendAbsoluteMouseImmediate(nx, ny);
    }

    private volatile int _xamlPressedButtonsMask;
    private readonly long[] _lastXamlBtnDownTickMs = new long[6];
    private uint? _activeXamlPointerId;
    private PointerDeviceType _activeXamlPointerType = PointerDeviceType.Mouse;
    private const int SmSwapButton = 23;

    private static RemoteSessionInputPolicy.PointerInputKind ToInputKind(PointerDeviceType deviceType) =>
        deviceType switch
        {
            PointerDeviceType.Touch => RemoteSessionInputPolicy.PointerInputKind.Touch,
            PointerDeviceType.Pen => RemoteSessionInputPolicy.PointerInputKind.Pen,
            _ => RemoteSessionInputPolicy.PointerInputKind.Mouse
        };

    private static int ReadXamlPressedButtonsMask(Microsoft.UI.Input.PointerPointProperties props)
    {
        int mask = 0;
        if (props.IsLeftButtonPressed) mask |= 1 << 0;
        if (props.IsMiddleButtonPressed) mask |= 1 << 1;
        if (props.IsRightButtonPressed) mask |= 1 << 2;
        if (props.IsXButton1Pressed) mask |= 1 << 3;
        if (props.IsXButton2Pressed) mask |= 1 << 4;
        return mask;
    }

    private static int ReadWin32PhysicalButtonsMask()
    {
        bool swapped = GetSystemMetrics(SmSwapButton) != 0;
        int mask = 0;
        for (byte btn = 1; btn <= 5; btn++)
        {
            int vk = RemoteSessionInputPolicy.MapLogicalButtonToVirtualKey(btn, swapped);
            if (vk != 0 && (GetAsyncKeyState(vk) & 0x8000) != 0)
            {
                mask |= 1 << (btn - 1);
            }
        }
        return mask;
    }

    // Unified click forwarder (mirrors UU Remote's normal-mouse click delivery while preserving
    // sub-millisecond RawInput latency when physical mice fire WM_INPUT):
    // - Physical USB/BT mouse in 3D mode: WM_INPUT delivers button down/up immediately; XAML/Win32
    //   sees the same press within <=25ms and is cleanly deduplicated.
    // - Precision Touchpad / clickpad / pen / touch (e.g. Surface Book): HID Digitizer does NOT
    //   emit RIM_TYPEMOUSE button flags, so XAML/Win32 delivers 100% of clicks in 3D mode!
    private void SendClientMouseButtonUnified(byte btn, bool isDown, bool fromRawInput, bool isFreshPointerPressed = false)
    {
        if (btn < 1 || btn > 5) return;
        IntPtr handle = Volatile.Read(ref _clientHandle);
        if (handle == IntPtr.Zero || _isClosed || _remoteSessionEnded) return;

        int bit = 1 << (btn - 1);
        long nowMs = Environment.TickCount64;

        if (fromRawInput)
        {
            if (isDown)
            {
                Volatile.Write(ref _lastRawBtnDownTickMs[btn], nowMs);
                _rawPressedButtonsMask |= bit;
                if (_isCursorCaptured && !_loggedFirst3DClick)
                {
                    _loggedFirst3DClick = true;
                    App.Engine.Logging.Info($"3D mouse click sent (btn={btn}, src=raw_input)");
                }
                NativeMethods.Osmium_ClientSendMouseButton(handle, btn, 1);
            }
            else
            {
                Volatile.Write(ref _lastRawBtnUpTickMs[btn], nowMs);
                _rawPressedButtonsMask &= ~bit;
                _xamlPressedButtonsMask &= ~bit;
                if (_xamlPressedButtonsMask == 0)
                {
                    _activeXamlPointerId = null;
                }
                NativeMethods.Osmium_ClientSendMouseButton(handle, btn, 0);
            }
            return;
        }

        if (isDown)
        {
            if (_isCursorCaptured)
            {
                if ((_rawPressedButtonsMask & bit) != 0 ||
                    (nowMs - Volatile.Read(ref _lastRawBtnDownTickMs[btn])) <= 25 ||
                    (nowMs - Volatile.Read(ref _lastRawBtnUpTickMs[btn])) <= 40)
                {
                    return;
                }

                lock (_mousePacerLock)
                {
                    if (_clientHandle != IntPtr.Zero && !_isClosed && !_remoteSessionEnded)
                    {
                        FlushPendingMouseLocked(_clientHandle, Stopwatch.GetTimestamp());
                    }
                }
            }

            bool alreadyHeld = (_xamlPressedButtonsMask & bit) != 0;
            long prevDownMs = Volatile.Read(ref _lastXamlBtnDownTickMs[btn]);
            long elapsedSinceDownMs = prevDownMs > 0 && nowMs >= prevDownMs
                ? (nowMs - prevDownMs)
                : RemoteSessionInputPolicy.StaleButtonDownRecoveryMinAgeMs;
            var decision = RemoteSessionInputPolicy.EvaluateXamlButtonDown(
                isCursorCaptured: _isCursorCaptured,
                alreadyHeldInXamlMask: alreadyHeld,
                isFreshPointerPressed: isFreshPointerPressed,
                elapsedSinceLastDownMs: elapsedSinceDownMs);
            if (!decision.EmitDown) return;

            if (decision.EmitSyntheticUpFirst)
            {
                _xamlPressedButtonsMask &= ~bit;
                NativeMethods.Osmium_ClientSendMouseButton(handle, btn, 0);
            }

            _xamlPressedButtonsMask |= bit;
            Volatile.Write(ref _lastXamlBtnDownTickMs[btn], nowMs);
            if (_isCursorCaptured && !_loggedFirst3DClick)
            {
                _loggedFirst3DClick = true;
                App.Engine.Logging.Info($"3D mouse click sent (btn={btn}, src=win32_xaml)");
            }
            NativeMethods.Osmium_ClientSendMouseButton(handle, btn, 1);
        }
        else
        {
            _xamlPressedButtonsMask &= ~bit;
            if (_xamlPressedButtonsMask == 0)
            {
                _activeXamlPointerId = null;
            }
            if ((_rawPressedButtonsMask & bit) != 0)
            {
                if (_isCursorCaptured)
                {
                    // In captured mode RawInput owns down/up; let RawInput UP release.
                    return;
                }
                // Captured -> uncaptured transition mid-click: clear raw mask too and release!
                _rawPressedButtonsMask &= ~bit;
            }
            NativeMethods.Osmium_ClientSendMouseButton(handle, btn, 0);
        }
    }

    private void VideoInputSurface_PointerPressed(object sender, PointerRoutedEventArgs e)
    {
        if (_hwnd != IntPtr.Zero && GetForegroundWindow() != _hwnd)
        {
            SetForegroundWindow(_hwnd);
        }

        DismissStrayToolTipPopups();
        if (_mousePopoverOpen)
        {
            CloseMouseSensitivityPopover();
        }
        if (_fileTransferPanelOpen)
        {
            SetFileTransferPanelOpen(false);
        }

        // If a WinUI MenuFlyout missed its Closed event during focus/fullscreen switch,
        // a direct pointer press on VideoInputSurface proves no modal flyout is open.
        if (_openFlyoutCount > 0)
        {
            _openFlyoutCount = 0;
        }

        _pointerInVideoSurface = true;
        _pointerInTopBar = false;
        _isWindowFocused = true;
        _fullscreenBarRevealTimer?.Stop();
        VideoInputSurface.Focus(FocusState.Programmatic);
        UpdateCachedVideoSurfaceBounds();
        if (_clientHandle == IntPtr.Zero || _remoteSessionEnded) return;

        if (_userPausedVirtualCapture && IsVirtualMouseEngagedNow)
        {
            _userPausedVirtualCapture = false;
            SyncKeyboardHookAndCursorCapture();
            e.Handled = true;
            return;
        }

        SyncKeyboardHookAndCursorCapture();

        var pt = e.GetCurrentPoint(VideoInputSurface);
        if (!_isCursorCaptured)
        {
            float nx, ny;
            if (IsDesktopSensitivityScaledNow && _virtualDesktopSeeded)
            {
                lock (_mousePacerLock)
                {
                    nx = _virtualDesktopNormX;
                    ny = _virtualDesktopNormY;
                }
            }
            else
            {
                (nx, ny) = ComputeNormalizedVideoCoords(pt.Position);
            }
            SendAbsoluteMouseImmediate(nx, ny, force: true);
        }

        byte btn = PressedButtonOf(pt.Properties.PointerUpdateKind);
        if (btn != 0)
        {
            _activeXamlPointerId = e.Pointer.PointerId;
            _activeXamlPointerType = e.Pointer.PointerDeviceType;
            SendClientMouseButtonUnified(btn, isDown: true, fromRawInput: false, isFreshPointerPressed: true);
            if (!_isCursorCaptured)
            {
                VideoInputSurface.CapturePointer(e.Pointer);
            }
        }

        e.Handled = true;
    }

    private void VideoInputSurface_PointerReleased(object sender, PointerRoutedEventArgs e)
    {
        if (_clientHandle == IntPtr.Zero || _remoteSessionEnded) return;

        var pt = e.GetCurrentPoint(VideoInputSurface);
        if (!_isCursorCaptured && (_xamlPressedButtonsMask | _rawPressedButtonsMask) != 0)
        {
            float nx, ny;
            if (IsDesktopSensitivityScaledNow && _virtualDesktopSeeded)
            {
                lock (_mousePacerLock)
                {
                    nx = _virtualDesktopNormX;
                    ny = _virtualDesktopNormY;
                }
            }
            else
            {
                (nx, ny) = ComputeNormalizedVideoCoords(pt.Position);
            }
            if (MathF.Abs(nx - _lastSentNormX) > 0.002f || MathF.Abs(ny - _lastSentNormY) > 0.002f)
            {
                SendAbsoluteMouseImmediate(nx, ny, force: true);
            }
        }

        byte btn = ReleasedButtonOf(pt.Properties.PointerUpdateKind);
        if (btn != 0)
        {
            SendClientMouseButtonUnified(btn, isDown: false, fromRawInput: false);
        }
        else
        {
            // PointerUpdateKind.Other on touch/pen/touchpad release: only reconcile for the active
            // pointer so secondary pointers never cancel an active drag.
            ReconcileReleasedXamlButtons(pt, e.Pointer, isPointerReleasedEvent: true);
        }
        try
        {
            VideoInputSurface.ReleasePointerCapture(e.Pointer);
        }
        catch
        {
        }

        e.Handled = true;
    }

    private void ReconcileReleasedXamlButtons(
        Microsoft.UI.Input.PointerPoint pt,
        Microsoft.UI.Xaml.Input.Pointer pointer,
        bool isPointerReleasedEvent)
    {
        int held = _xamlPressedButtonsMask;
        if (held == 0) return;
        int releaseMask = RemoteSessionInputPolicy.ComputeButtonsToReconcileOnMove(
            xamlHeldMask: held,
            deviceKind: ToInputKind(pointer.PointerDeviceType),
            pointerId: pointer.PointerId,
            activePointerId: _activeXamlPointerId,
            isInContact: !isPointerReleasedEvent && pt.IsInContact,
            xamlPropsPressedMask: ReadXamlPressedButtonsMask(pt.Properties),
            win32PhysicalHeldMask: ReadWin32PhysicalButtonsMask(),
            nowMs: Environment.TickCount64,
            lastDownTickMs: _lastXamlBtnDownTickMs,
            requirePhysicalUpForMouse: !isPointerReleasedEvent);
        ReleaseButtonMask(releaseMask);
    }

    private void ReleaseButtonMask(int mask)
    {
        if (mask == 0) return;
        for (byte btn = 1; btn <= 5; btn++)
        {
            if ((mask & (1 << (btn - 1))) != 0)
            {
                SendClientMouseButtonUnified(btn, isDown: false, fromRawInput: false);
            }
        }
    }

    private void VideoInputSurface_PointerCanceled(object sender, PointerRoutedEventArgs e)
    {
        if (!_activeXamlPointerId.HasValue || e.Pointer.PointerId == _activeXamlPointerId.Value)
        {
            ReleaseStuckXamlMouseButtons();
        }
        try
        {
            VideoInputSurface.ReleasePointerCapture(e.Pointer);
        }
        catch
        {
        }
    }

    private void VideoInputSurface_PointerCaptureLost(object sender, PointerRoutedEventArgs e)
    {
        int held = _isCursorCaptured ? _xamlPressedButtonsMask : (_xamlPressedButtonsMask | _rawPressedButtonsMask);
        int releaseMask = RemoteSessionInputPolicy.ComputeButtonsToReleaseOnCaptureLost(
            heldMask: held,
            isCursorCaptured: _isCursorCaptured,
            deviceKind: ToInputKind(e.Pointer.PointerDeviceType),
            pointerId: e.Pointer.PointerId,
            activePointerId: _activeXamlPointerId,
            win32PhysicalHeldMask: ReadWin32PhysicalButtonsMask());
        ReleaseButtonMask(releaseMask);
    }

    private void ReleaseStuckXamlMouseButtons()
    {
        int held = _isCursorCaptured ? _xamlPressedButtonsMask : (_xamlPressedButtonsMask | _rawPressedButtonsMask);
        ReleaseButtonMask(held);
    }

    private static byte PressedButtonOf(PointerUpdateKind kind) => kind switch
    {
        PointerUpdateKind.LeftButtonPressed => 1,
        PointerUpdateKind.MiddleButtonPressed => 2,
        PointerUpdateKind.RightButtonPressed => 3,
        PointerUpdateKind.XButton1Pressed => 4,
        PointerUpdateKind.XButton2Pressed => 5,
        _ => 0
    };

    private static byte ReleasedButtonOf(PointerUpdateKind kind) => kind switch
    {
        PointerUpdateKind.LeftButtonReleased => 1,
        PointerUpdateKind.MiddleButtonReleased => 2,
        PointerUpdateKind.RightButtonReleased => 3,
        PointerUpdateKind.XButton1Released => 4,
        PointerUpdateKind.XButton2Released => 5,
        _ => 0
    };

    private void VideoInputSurface_PointerMoved(object sender, PointerRoutedEventArgs e)
    {
        // WinUI raises PointerPressed/PointerReleased only for the first press and last release;
        // pressing or releasing another button while one is held (e.g. RMB aim + LMB fire)
        // arrives as PointerMoved — handle in BOTH captured 3D mode and uncaptured desktop mode!
        if (_clientHandle != IntPtr.Zero && !_isClosed && !_remoteSessionEnded)
        {
            var ptBtn = e.GetCurrentPoint(VideoInputSurface);
            var kind = ptBtn.Properties.PointerUpdateKind;
            byte released = ReleasedButtonOf(kind);
            byte pressed = PressedButtonOf(kind);
            if (released != 0)
            {
                SendClientMouseButtonUnified(released, isDown: false, fromRawInput: false);
            }
            else if (pressed != 0 && _openFlyoutCount == 0 &&
                     (_xamlPressedButtonsMask & (1 << (pressed - 1))) == 0)
            {
                // Only forward genuinely new chorded button presses (e.g. RMB while LMB is held);
                // ignore repeated LeftButtonPressed updates so a single press/hold never double-clicks.
                if (_xamlPressedButtonsMask == 0)
                {
                    _activeXamlPointerId = e.Pointer.PointerId;
                    _activeXamlPointerType = e.Pointer.PointerDeviceType;
                }
                SendClientMouseButtonUnified(pressed, isDown: true, fromRawInput: false, isFreshPointerPressed: false);
            }
            if (!_isCursorCaptured && _xamlPressedButtonsMask != 0)
            {
                // Strictly guarded reconciliation: checks pointerId, contact state (Touch/Pen),
                // physical Win32 button state (Mouse), and press grace window so active drags never drop.
                ReconcileReleasedXamlButtons(ptBtn, e.Pointer, isPointerReleasedEvent: false);
            }
        }

        if (_isFullscreen && !_isCursorCaptured && _isWindowFocused)
        {
            EvaluateFullscreenTopEdgeHover();
        }

        var ptCur = e.GetCurrentPoint(VideoInputSurface);
        if (IsDesktopSensitivityScaledNow)
        {
            // When 2D desktop sensitivity != 1.0x, WM_INPUT raw deltas drive _virtualDesktopNormX/Y
            // so the remote cursor moves smoothly at the chosen speed without raw-position snapback.
            if (!_virtualDesktopSeeded)
            {
                SeedVirtualDesktopCursorFromSurfaceDip(ptCur.Position);
            }
            if (!_remoteCursorUseVideo)
            {
                float vx, vy;
                lock (_mousePacerLock)
                {
                    vx = _virtualDesktopNormX;
                    vy = _virtualDesktopNormY;
                }
                PositionRemoteCursorOverlay(MapNormToSurfaceDip(vx, vy));
            }
            return;
        }

        if (!_isCursorCaptured && _isWindowFocused && !_remoteCursorUseVideo)
        {
            PositionRemoteCursorOverlay(ptCur.Position);
        }

        if (_clientHandle == IntPtr.Zero || _isCursorCaptured || _isClosed || _remoteSessionEnded ||
            _openFlyoutCount > 0) return;
        if (!_isWindowFocused)
        {
            if (IsSessionWindowForeground(out IntPtr fg) && fg == _hwnd)
                _isWindowFocused = true;
            else if (_mouseMode != 0)
                return;
        }

        var pts = e.GetIntermediatePoints(VideoInputSurface);
        if (pts != null && pts.Count > 1)
        {
            for (int i = pts.Count - 1; i >= 0; i--)
            {
                var (nx, ny) = ComputeNormalizedVideoCoords(pts[i].Position);
                SendAbsoluteMouseImmediate(nx, ny);
            }

            return;
        }

        var (cx, cy) = ComputeNormalizedVideoCoords(ptCur.Position);
        SendAbsoluteMouseImmediate(cx, cy);
    }

    private void VideoInputSurface_PointerWheelChanged(object sender, PointerRoutedEventArgs e)
    {
        if (_clientHandle == IntPtr.Zero || _remoteSessionEnded) return;
        if (_isCursorCaptured &&
            (Environment.TickCount64 - Volatile.Read(ref _lastRawWheelTickMs)) <= 25)
        {
            e.Handled = true;
            return;
        }
        var pt = e.GetCurrentPoint(VideoInputSurface);
        short delta = (short)pt.Properties.MouseWheelDelta;
        if (pt.Properties.IsHorizontalMouseWheel)
        {
            SendMouseWheelInput(delta, 0);
        }
        else
        {
            SendMouseWheelInput(0, delta);
        }

        e.Handled = true;
    }

    private void SendMouseWheelInput(short deltaX, short deltaY)
    {
        if (_clientHandle == IntPtr.Zero) return;
        short adjY = App.Engine.SettingsService.Settings.ReverseScrollDirection
            ? (short)Math.Clamp(-(int)deltaY, short.MinValue, short.MaxValue)
            : deltaY;
        if (deltaX != 0 || adjY != 0)
        {
            NativeMethods.Osmium_ClientSendMouseWheel(_clientHandle, deltaX, adjY);
        }
    }

    private void VideoInputSurface_PointerExited(object sender, PointerRoutedEventArgs e)
    {
        _pointerInVideoSurface = false;
        UpdateLocalVideoCursorVisibility();
    }

    private bool IsTextInputFocused()
    {
        if (RootSessionGrid.XamlRoot == null) return false;
        var focused = FocusManager.GetFocusedElement(RootSessionGrid.XamlRoot);
        return focused is TextBox or PasswordBox or RichEditBox;
    }

    private bool AreTripleShortcutModifiersDown(bool llAltFlag = false)
    {
        bool ctrl = _llLCtrlDown || _llRCtrlDown ||
                    (GetAsyncKeyState(0x11) & 0x8000) != 0 ||
                    (GetAsyncKeyState(0xA2) & 0x8000) != 0 ||
                    (GetAsyncKeyState(0xA3) & 0x8000) != 0;
        bool alt = llAltFlag || _llLAltDown || _llRAltDown ||
                   (GetAsyncKeyState(0x12) & 0x8000) != 0 ||
                   (GetAsyncKeyState(0xA4) & 0x8000) != 0 ||
                   (GetAsyncKeyState(0xA5) & 0x8000) != 0;
        bool shift = _llLShiftDown || _llRShiftDown ||
                     (GetAsyncKeyState(0x10) & 0x8000) != 0 ||
                     (GetAsyncKeyState(0xA0) & 0x8000) != 0 ||
                     (GetAsyncKeyState(0xA1) & 0x8000) != 0;
        return ctrl && alt && shift;
    }

    private bool ExecuteSessionShortcut(VirtualKey key)
    {
        if (_isClosed) return false;
        switch (key)
        {
            case VirtualKey.F11:
            case VirtualKey.F:
            {
                bool nextFs = !_isFullscreen;
                SetFullscreenState(nextFs);
                App.Engine.SettingsService.Settings.WindowMode = nextFs
                    ? StreamWindowMode.Fullscreen
                    : StreamWindowMode.Windowed;
                App.Engine.SettingsService.SaveSettings();
                return true;
            }
            case VirtualKey.M:
                if (_isCursorCaptured)
                {
                    ReleaseCursorCapture(manualPause: true);
                    ShowTopToast("已解除游戏鼠标锁定（点击画面或再按 Ctrl+Alt+Shift+M 重新锁定）");
                }
                else if (IsVirtualMouseEngagedNow)
                {
                    _userPausedVirtualCapture = false;
                    SyncKeyboardHookAndCursorCapture();
                }
                else if (_clientHandle != IntPtr.Zero)
                {
                    // Allow instant 3D-game relative mouse capture toggle from any mode via Ctrl+Alt+Shift+M
                    _mouseMode = 1;
                    _userPausedVirtualCapture = false;
                    App.Engine.SettingsService.Settings.PreferredMouseMode = RemoteMouseMode.VirtualMouse;
                    App.Engine.SettingsService.SaveSettings();
                    UpdateMouseModeStatusLabel();
                    NativeMethods.Osmium_ClientSetMouseMode(_clientHandle, 1, 0);
                    SyncKeyboardHookAndCursorCapture();
                }

                return true;
            case VirtualKey.Q:
                Close();
                return true;
            case VirtualKey.O:
                var s = App.Engine.SettingsService.Settings;
                s.ShowPerformanceOverlay = !s.ShowPerformanceOverlay;
                _isUpdatingUi = true;
                OsdToggleMenuItem.IsChecked = s.ShowPerformanceOverlay;
                _isUpdatingUi = false;
                App.Engine.SettingsService.SaveSettings();
                ApplyOsdVisibilityAndDetailLayout();
                return true;
            default:
                return false;
        }
    }

    private bool HandleGlobalSessionShortcut(VirtualKey key, bool down)
    {
        if (!down) return false;

        if (key == VirtualKey.F11 && !IsTextInputFocused())
        {
            return ExecuteSessionShortcut(VirtualKey.F11);
        }

        if (!AreTripleShortcutModifiersDown()) return false;
        if (key is VirtualKey.M or VirtualKey.Q or VirtualKey.F or VirtualKey.O)
        {
            ReleaseAllSwallowedRemoteKeys();
            return ExecuteSessionShortcut(key);
        }

        return false;
    }

    private void RootSessionGrid_PreviewKeyDown(object sender, KeyRoutedEventArgs e)
    {
        if (_isClosed) return;
        if (HandleGlobalSessionShortcut(e.Key, down: true))
        {
            e.Handled = true;
            return;
        }

        if (IsTextInputFocused() || !_isWindowFocused) return;
        if (_llKeyHook != IntPtr.Zero) return;

        if (_clientHandle != IntPtr.Zero)
        {
            ushort vk = ResolveExactVk((ushort)e.Key, (ushort)e.KeyStatus.ScanCode, e.KeyStatus.IsExtendedKey);
            NativeMethods.Osmium_ClientSendKey(_clientHandle, vk, (ushort)e.KeyStatus.ScanCode, 1,
                e.KeyStatus.IsExtendedKey ? 1 : 0);
            e.Handled = true;
        }
    }

    private void RootSessionGrid_PreviewKeyUp(object sender, KeyRoutedEventArgs e)
    {
        if (_isClosed || IsTextInputFocused() || !_isWindowFocused) return;
        if (_llKeyHook != IntPtr.Zero) return;

        if (_clientHandle != IntPtr.Zero)
        {
            ushort vk = ResolveExactVk((ushort)e.Key, (ushort)e.KeyStatus.ScanCode, e.KeyStatus.IsExtendedKey);
            NativeMethods.Osmium_ClientSendKey(_clientHandle, vk, (ushort)e.KeyStatus.ScanCode, 0,
                e.KeyStatus.IsExtendedKey ? 1 : 0);
            e.Handled = true;
        }
    }

    private static ushort ResolveExactVk(ushort vk, ushort scanCode, bool isExtended)
    {
        if (vk is 0x10 or 0x11 or 0x12)
        {
            uint mapped = MapVirtualKey(isExtended ? (uint)(0xE000 | scanCode) : scanCode, MapVkVscToVkEx);
            if (mapped != 0) return (ushort)mapped;
        }

        return vk;
    }

    private void RemoteSessionWindow_Activated(object sender, WindowActivatedEventArgs args)
    {
        ImmersiveWindowHelper.SyncContentBridges(this);
        _isWindowFocused = args.WindowActivationState != WindowActivationState.Deactivated &&
                           !IsWindowMinimizedOrHidden();
        if (_clientHandle != IntPtr.Zero && !_remoteSessionEnded &&
            App.Engine.SettingsService.Settings.MuteOnFocusLoss)
        {
            NativeMethods.Osmium_ClientSetMute(_clientHandle, (!_isWindowFocused || _remoteAudioMuted) ? 1 : 0);
        }

        if (!_isWindowFocused)
        {
            _fullscreenBarRevealTimer?.Stop();
            CloseMouseSensitivityPopover();
            ReleaseCursorCapture(manualPause: false);
            UpdateLocalVideoCursorVisibility();
            SetLowLevelKeyboardHook(false);
            ReleaseHeldRemoteInput(includeKeys: true);
        }
        else
        {
            SyncKeyboardHookAndCursorCapture();
            UpdateLocalVideoCursorVisibility();
            if (_isFullscreen)
            {
                UpdateTitleBarPassthroughRegions();
            }
            OnSessionWindowActivatedForClipboard();
        }
    }

    // Once the window loses focus (or a flyout takes the mouse) the matching releases can no longer
    // reach us, so release whatever the host still holds on our behalf.
    private void ReleaseHeldRemoteInput(bool includeKeys)
    {
        _xamlPressedButtonsMask = 0;
        _rawPressedButtonsMask = 0;
        _activeXamlPointerId = null;
        IntPtr handle = _clientHandle;
        if (handle == IntPtr.Zero || _remoteSessionEnded) return;
        NativeMethods.Osmium_ClientReleaseHeldInput(handle, includeKeys ? 1 : 0);
    }

    private void VideoSwapChainPanel_SizeChanged(object sender, SizeChangedEventArgs e)
    {
        UpdateVideoSwapChainSize();
    }

    private void VideoSwapChainPanel_CompositionScaleChanged(SwapChainPanel sender, object args)
    {
        UpdateVideoSwapChainSize();
    }

    private void UpdateVideoSwapChainSize()
    {
        if (_clientHandle == IntPtr.Zero || _isClosed) return;
        double w = VideoSwapChainPanel.ActualWidth;
        double h = VideoSwapChainPanel.ActualHeight;
        if (w < 16 || h < 16) return;

        float scale = VideoSwapChainPanel.CompositionScaleX > 0.1f
            ? VideoSwapChainPanel.CompositionScaleX
            : (float)(VideoSwapChainPanel.XamlRoot?.RasterizationScale ?? 1.0);
        int wPx = Math.Max(64, (int)Math.Ceiling(w * scale));
        int hPx = Math.Max(64, (int)Math.Ceiling(h * scale));
        float exactScale = (float)(wPx / w);
        if (wPx == _lastSwapChainPxW && hPx == _lastSwapChainPxH && Math.Abs(exactScale - _lastSwapChainScale) < 0.001f)
        {
            return;
        }

        _lastSwapChainPxW = wPx;
        _lastSwapChainPxH = hPx;
        _lastSwapChainScale = exactScale;
        NativeMethods.Osmium_ClientResize(_clientHandle, wPx, hPx, exactScale);
    }

    private void RemoteSessionWindow_SizeChanged(object sender, WindowSizeChangedEventArgs args)
    {
        ImmersiveWindowHelper.SyncContentBridges(this);
        UpdateVideoSwapChainSize();
        DispatcherQueue.TryEnqueue(() =>
        {
            UpdateVideoSwapChainSize();
            UpdateTitleBarPassthroughRegions();
            UpdateCachedVideoSurfaceBounds();
            if (_mousePopoverOpen)
            {
                PositionMouseSensitivityPopover();
            }
        });
    }

    private void UpdateTitleBarCaptionMetrics()
    {
        if (_appWindow == null || AppTitleBar.XamlRoot == null) return;
        try
        {
            if (_isFullscreen)
            {
                AppTitleBar.Padding = new Thickness(12, 0, 12, 0);
                TitleBarBottomDivider.Margin = new Thickness(-12, 0, -12, 0);
                RightMenuToolbar.Height = double.NaN;
                RightMenuToolbar.VerticalAlignment = VerticalAlignment.Center;
                SessionMenuButton.VerticalAlignment = VerticalAlignment.Center;
                SessionMenuButton.Height = 28;
                SessionMenuButton.CornerRadius = new CornerRadius(6);
                FileTransferToolbarButton.VerticalAlignment = VerticalAlignment.Center;
                FileTransferToolbarButton.Height = 28;
                FileTransferToolbarButton.CornerRadius = new CornerRadius(6);
                MicToolbarButton.VerticalAlignment = VerticalAlignment.Center;
                MicToolbarButton.Height = 28;
                MicToolbarButton.CornerRadius = new CornerRadius(6);
                RemoteUsbToolbarButton.VerticalAlignment = VerticalAlignment.Center;
                RemoteUsbToolbarButton.Height = 28;
                RemoteUsbToolbarButton.CornerRadius = new CornerRadius(6);
                MouseModeToolbarButton.VerticalAlignment = VerticalAlignment.Center;
                MouseModeToolbarButton.Height = 28;
                MouseModeToolbarButton.CornerRadius = new CornerRadius(6);
                StatsHudToolbarButton.VerticalAlignment = VerticalAlignment.Center;
                StatsHudToolbarButton.Height = 28;
                StatsHudToolbarButton.CornerRadius = new CornerRadius(6);
                return;
            }

            double scale = Math.Max(0.5, AppTitleBar.XamlRoot.RasterizationScale);
            double rightInsetDip = _appWindow.TitleBar.RightInset > 0
                ? _appWindow.TitleBar.RightInset / scale
                : 138.0;
            double captionH = _appWindow.TitleBar.Height > 0
                ? _appWindow.TitleBar.Height / scale
                : 32.0;
            captionH = Math.Clamp(captionH, 28.0, AppTitleBar.Height > 0 ? AppTitleBar.Height : 46.0);

            AppTitleBar.Padding = new Thickness(12, 0, rightInsetDip, 0);
            TitleBarBottomDivider.Margin = new Thickness(-12, 0, -(rightInsetDip + 16), 0);
            RightMenuToolbar.Height = captionH;
            RightMenuToolbar.VerticalAlignment = VerticalAlignment.Top;
            double btnH = Math.Clamp(Math.Round(captionH - 4.0), 24.0, 30.0);
            SessionMenuButton.VerticalAlignment = VerticalAlignment.Center;
            SessionMenuButton.Height = btnH;
            SessionMenuButton.CornerRadius = new CornerRadius(6);
            FileTransferToolbarButton.VerticalAlignment = VerticalAlignment.Center;
            FileTransferToolbarButton.Height = btnH;
            FileTransferToolbarButton.CornerRadius = new CornerRadius(6);
            MicToolbarButton.VerticalAlignment = VerticalAlignment.Center;
            MicToolbarButton.Height = btnH;
            MicToolbarButton.CornerRadius = new CornerRadius(6);
            RemoteUsbToolbarButton.VerticalAlignment = VerticalAlignment.Center;
            RemoteUsbToolbarButton.Height = btnH;
            RemoteUsbToolbarButton.CornerRadius = new CornerRadius(6);
            MouseModeToolbarButton.VerticalAlignment = VerticalAlignment.Center;
            MouseModeToolbarButton.Height = btnH;
            MouseModeToolbarButton.CornerRadius = new CornerRadius(6);
            StatsHudToolbarButton.VerticalAlignment = VerticalAlignment.Center;
            StatsHudToolbarButton.Height = btnH;
            StatsHudToolbarButton.CornerRadius = new CornerRadius(6);
        }
        catch
        {
        }
    }

    private void UpdateTitleBarPassthroughRegions()
    {
        if (_appWindow == null || AppTitleBar.XamlRoot == null) return;
        try
        {
            UpdateTitleBarCaptionMetrics();
            AppTitleBar.UpdateLayout();

            var nonClient = InputNonClientPointerSource.GetForWindowId(_appWindow.Id);
            if (_isFullscreen)
            {
                nonClient.SetRegionRects(NonClientRegionKind.Caption, []);
                if (AppTitleBar.Visibility != Visibility.Visible || AppTitleBar.ActualWidth <= 1 ||
                    AppTitleBar.ActualHeight <= 1)
                {
                    nonClient.SetRegionRects(NonClientRegionKind.Passthrough, []);
                    return;
                }

                float fsScale = (float)AppTitleBar.XamlRoot.RasterizationScale;
                var barPt = AppTitleBar.TransformToVisual(null).TransformPoint(new Point(0, 0));
                nonClient.SetRegionRects(NonClientRegionKind.Passthrough, [
                    new RectInt32(
                        (int)Math.Floor(barPt.X * fsScale),
                        (int)Math.Floor(barPt.Y * fsScale),
                        (int)Math.Ceiling(AppTitleBar.ActualWidth * fsScale),
                        (int)Math.Ceiling(AppTitleBar.ActualHeight * fsScale))
                ]);
                return;
            }

            if (AppTitleBar.Visibility != Visibility.Visible)
            {
                nonClient.SetRegionRects(NonClientRegionKind.Passthrough, []);
                return;
            }

            float scale = (float)AppTitleBar.XamlRoot.RasterizationScale;
            var rects = new List<RectInt32>();

            void AddElementRect(FrameworkElement el, double? maxWidth = null)
            {
                if (el.Visibility != Visibility.Visible || el.ActualWidth <= 1 || el.ActualHeight <= 1) return;
                double w = maxWidth.HasValue ? Math.Min(el.ActualWidth, maxWidth.Value) : el.ActualWidth;
                if (w <= 1) return;
                var pt = el.TransformToVisual(null).TransformPoint(new Point(0, 0));
                rects.Add(new RectInt32(
                    (int)Math.Floor(pt.X * scale),
                    (int)Math.Floor(pt.Y * scale),
                    (int)Math.Ceiling(w * scale),
                    (int)Math.Ceiling(el.ActualHeight * scale)));
            }

            AddElementRect(BrowserTabsArea);
            AddElementRect(UnlockWithSavedPasswordBtn);
            AddElementRect(StatsHudToolbarButton);
            AddElementRect(MouseModeToolbarButton);
            if (_mousePopoverOpen && MouseSensitivityPopoverHost != null &&
                MouseSensitivityPopoverHost.Visibility == Visibility.Visible)
            {
                AddElementRect(MouseSensitivityPopoverHost);
            }
            AddElementRect(RemoteUsbToolbarButton);
            AddElementRect(MicToolbarButton);
            AddElementRect(FileTransferToolbarButton);
            AddElementRect(SessionMenuButton);

            nonClient.SetRegionRects(NonClientRegionKind.Passthrough, rects.ToArray());
        }
        catch
        {
        }
    }

    private void AttachInputWndProc()
    {
        if (_hwnd == IntPtr.Zero) return;

        lock (_subclassLock)
        {
            if (_blankCursor == IntPtr.Zero)
            {
                _blankCursor = CreateBlankCursor();
            }

            if (_wndProcDel == null)
            {
                _wndProcDel = SubclassInputWndProc;
                _wndProcPtr = Marshal.GetFunctionPointerForDelegate(_wndProcDel);
            }

            _enumChildDel ??= (child, _) =>
            {
                SubclassWindowLocked(child);
                return true;
            };

            SubclassWindowLocked(_hwnd);
            EnumChildWindows(_hwnd, _enumChildDel, IntPtr.Zero);
        }

        if (!_rawInputRegistered)
        {
            var rid = new RawInputDevice
            {
                UsagePage = 0x01,
                Usage = 0x02,
                Flags = RidevInputSink,
                Target = _hwnd
            };
            _rawInputRegistered = RegisterRawInputDevices([rid], 1, (uint)Marshal.SizeOf<RawInputDevice>());
            if (!_rawInputRegistered)
            {
                App.Engine.Logging.Warn($"RegisterRawInputDevices failed (err={Marshal.GetLastWin32Error()})");
            }
        }

        AttachClipboardListener();
    }

    private void EnsureChildHwndsSubclassed()
    {
        if (_hwnd == IntPtr.Zero || _isClosed || _wndProcPtr == IntPtr.Zero) return;
        lock (_subclassLock)
        {
            _enumChildDel ??= (child, _) =>
            {
                SubclassWindowLocked(child);
                return true;
            };
            SubclassWindowLocked(_hwnd);
            EnumChildWindows(_hwnd, _enumChildDel, IntPtr.Zero);
        }
    }

    private void SubclassWindowLocked(IntPtr targetHwnd)
    {
        if (targetHwnd == IntPtr.Zero || _wndProcPtr == IntPtr.Zero || SubclassedWindows.ContainsKey(targetHwnd))
            return;

        GetWindowThreadProcessId(targetHwnd, out uint pid);
        if (pid != (uint)Environment.ProcessId) return;

        IntPtr prev = SetWindowLongPtr(targetHwnd, GwlWndProc, _wndProcPtr);
        if (prev != IntPtr.Zero && prev != _wndProcPtr)
        {
            SubclassedWindows[targetHwnd] = new SubclassedWindowEntry
            {
                Window = new WeakReference<RemoteSessionWindow>(this),
                PrevWndProc = prev
            };
            if (!_ownedSubclassedHwnds.Contains(targetHwnd))
            {
                _ownedSubclassedHwnds.Add(targetHwnd);
            }
        }
        else if (prev == _wndProcPtr)
        {
        }
    }

    private void SetBlankClassCursors(bool blank)
    {
        lock (_subclassLock)
        {
            if (blank)
            {
                foreach (IntPtr h in _ownedSubclassedHwnds)
                {
                    if (!IsWindow(h)) continue;
                    // Set NULL class cursor (matching UU Remote's SetCursor(NULL) discipline) so
                    // Windows never repaints IDC_ARROW on mouse moves before WM_SETCURSOR runs.
                    IntPtr prev = SetClassLongPtr(h, GclpHCursor, IntPtr.Zero);
                    if (prev != IntPtr.Zero && !_savedClassCursors.ContainsKey(h))
                    {
                        _savedClassCursors[h] = prev;
                    }
                }
            }
            else
            {
                foreach (var kv in _savedClassCursors)
                {
                    if (IsWindow(kv.Key))
                    {
                        SetClassLongPtr(kv.Key, GclpHCursor, kv.Value);
                    }
                }

                _savedClassCursors.Clear();
            }
        }
    }

    private static IntPtr CreateBlankCursor()
    {
        byte[] andMask = new byte[128];
        Array.Fill(andMask, (byte)0xFF);
        byte[] xorMask = new byte[128];
        return CreateCursor(GetModuleHandle(null), 0, 0, 32, 32, andMask, xorMask);
    }

    private void DetachInputWndProcAndHooks()
    {
        DetachClipboardListener();
        SetLowLevelKeyboardHook(false);

        if (_rawInputRegistered && _hwnd != IntPtr.Zero)
        {
            var rid = new RawInputDevice { UsagePage = 0x01, Usage = 0x02, Flags = RidevRemove, Target = IntPtr.Zero };
            RegisterRawInputDevices([rid], 1, (uint)Marshal.SizeOf<RawInputDevice>());
            _rawInputRegistered = false;
        }

        SetBlankClassCursors(false);

        lock (_subclassLock)
        {
            for (int i = _ownedSubclassedHwnds.Count - 1; i >= 0; i--)
            {
                IntPtr h = _ownedSubclassedHwnds[i];
                if (SubclassedWindows.TryRemove(h, out var entry) && IsWindow(h))
                {
                    if (GetWindowLongPtr(h, GwlWndProc) == _wndProcPtr)
                    {
                        SetWindowLongPtr(h, GwlWndProc, entry.PrevWndProc);
                    }
                }
            }

            _ownedSubclassedHwnds.Clear();
        }

        IntPtr blank = Interlocked.Exchange(ref _blankCursor, IntPtr.Zero);
        if (blank != IntPtr.Zero)
        {
            DestroyCursor(blank);
        }
    }

    private static IntPtr SubclassInputWndProc(IntPtr hwnd, uint msg, IntPtr wParam, IntPtr lParam)
    {
        if (SubclassedWindows.TryGetValue(hwnd, out var entry))
        {
            entry.Window.TryGetTarget(out var win);

            if (msg == WmNcDestroy)
            {
                SubclassedWindows.TryRemove(hwnd, out _);
                if (win != null)
                {
                    lock (win._subclassLock)
                    {
                        if (win._savedClassCursors.Remove(hwnd, out IntPtr origCursor) && IsWindow(hwnd))
                        {
                            SetClassLongPtr(hwnd, GclpHCursor, origCursor);
                        }

                        win._ownedSubclassedHwnds.Remove(hwnd);
                    }
                }

                if (GetWindowLongPtr(hwnd, GwlWndProc) == (win?._wndProcPtr ?? IntPtr.Zero))
                {
                    SetWindowLongPtr(hwnd, GwlWndProc, entry.PrevWndProc);
                }

                return CallWindowProc(entry.PrevWndProc, hwnd, msg, wParam, lParam);
            }

            if (win != null && !win._isClosed)
            {
                if (win._isFullscreen)
                {
                    if (msg == WmNcLButtonDblClk)
                    {
                        return IntPtr.Zero;
                    }

                    if (msg == WmSysCommand && (((uint)wParam.ToInt64()) & 0xFFF0U) == ScMove)
                    {
                        return IntPtr.Zero;
                    }
                }

                if (hwnd == win._hwnd)
                {
                    bool minimizingOrDeactivating =
                        (msg == WmSysCommand && (((uint)wParam.ToInt64()) & 0xFFF0U) == ScMinimize) ||
                        (msg == WmSize && (uint)wParam.ToInt64() == SizeMinimized) ||
                        (msg == WmShowWindow && wParam == IntPtr.Zero) ||
                        (msg == WmActivateApp && wParam == IntPtr.Zero) ||
                        (msg == WmActivate && ((((uint)wParam.ToInt64()) & 0xFFFFU) == 0 ||
                                               ((((uint)wParam.ToInt64()) >> 16) & 0xFFFFU) != 0));
                    if (minimizingOrDeactivating)
                    {
                        win._isWindowFocused = false;
                        win.ReleaseCursorCaptureWin32();
                        win.SetLowLevelKeyboardHook(false);
                        win.ReleaseHeldRemoteInput(includeKeys: true);
                        win.DispatcherQueue.TryEnqueue(() =>
                        {
                            if (!win._isClosed)
                            {
                                win.SyncKeyboardHookAndCursorCapture();
                            }
                        });
                    }
                }

                if (msg == WmParentNotify && (((uint)wParam.ToInt64()) & 0xFFFF) == 1)
                {
                    win.EnsureChildHwndsSubclassed();
                }

                if (msg == WmClipboardUpdate && hwnd == win._hwnd && !win._remoteSessionEnded)
                {
                    win.OnLocalClipboardUpdated();
                }

                if ((msg == WmDisplayChange || msg == WmDpiChanged) && hwnd == win._hwnd && !win._remoteSessionEnded)
                {
                    win.DispatcherQueue.TryEnqueue(win.HandleClientDisplayChanged);
                }

                if (msg == WmInput && hwnd == win._hwnd && !win._remoteSessionEnded)
                {
                    if (win._isWindowFocused && win._openFlyoutCount == 0 && !win.IsWindowMinimizedOrHidden())
                    {
                        win.ProcessRawMouseInput(lParam);
                    }
                    else if ((win._xamlPressedButtonsMask | win._rawPressedButtonsMask) != 0)
                    {
                        // Never block button-UP events if a flyout opened or focus changed mid-click!
                        win.ProcessRawButtonReleasesOnly(lParam);
                    }
                }

                if (msg == WmMouseMove && win._isFullscreen && !win._isCursorCaptured &&
                    win._isWindowFocused && !win._remoteSessionEnded)
                {
                    win.EvaluateFullscreenTopEdgeHover();
                }

                if (win._isCursorCaptured && win._isWindowFocused && !win._remoteSessionEnded &&
                    !win.IsWindowMinimizedOrHidden())
                {
                    if (msg == WmSetCursor)
                    {
                        SetCursor(IntPtr.Zero);
                        return new IntPtr(1);
                    }

                    // Win32 mouse-button fallback during 3D cursor lock (mirrors UU Remote's
                    // normal-window click handling): includes DBLCLK messages so rapid melee/fire
                    // clicks from Precision Touchpads, clickpads, and mice NEVER drop in 3D games!
                    if (msg == WmLButtonDown || msg == WmLButtonDblClk) win.SendClientMouseButtonUnified(1, isDown: true, fromRawInput: false);
                    else if (msg == WmLButtonUp) win.SendClientMouseButtonUnified(1, isDown: false, fromRawInput: false);
                    else if (msg == WmRButtonDown || msg == WmRButtonDblClk) win.SendClientMouseButtonUnified(3, isDown: true, fromRawInput: false);
                    else if (msg == WmRButtonUp) win.SendClientMouseButtonUnified(3, isDown: false, fromRawInput: false);
                    else if (msg == WmMButtonDown || msg == WmMButtonDblClk) win.SendClientMouseButtonUnified(2, isDown: true, fromRawInput: false);
                    else if (msg == WmMButtonUp) win.SendClientMouseButtonUnified(2, isDown: false, fromRawInput: false);
                    else if (msg == WmXButtonDown || msg == WmXButtonDblClk || msg == WmXButtonUp)
                    {
                        uint xBtn = (((uint)wParam.ToInt64()) >> 16) & 0xFFFFU;
                        byte btn = xBtn == 1 ? (byte)4 : (xBtn == 2 ? (byte)5 : (byte)0);
                        if (btn != 0)
                        {
                            win.SendClientMouseButtonUnified(btn, isDown: msg != WmXButtonUp, fromRawInput: false);
                        }
                    }

                    if (msg == WmMouseMove || msg == WmPointerUpdate || msg == WmPointerEnter || msg == WmMouseActivate)
                    {
                        if (msg == WmMouseMove)
                        {
                            win.RecenterCapturedCursorIfNeeded();
                        }

                        // During 3D cursor capture over the video area, WM_INPUT already handles all
                        // high-rate motion; short-circuit WM_MOUSEMOVE / WM_POINTERUPDATE so WinUI
                        // XAML isn't flooded at 500-1000Hz (which added UI-thread jitter to 3D look).
                        if ((msg == WmMouseMove || msg == WmPointerUpdate) && !win._pointerInTopBar)
                        {
                            SetCursor(IntPtr.Zero);
                            return IntPtr.Zero;
                        }

                        IntPtr res = CallWindowProc(entry.PrevWndProc, hwnd, msg, wParam, lParam);
                        SetCursor(IntPtr.Zero);
                        return res;
                    }
                }
                else if (msg == WmSetCursor && win.ShouldHideUncapturedLocalCursor(lParam))
                {
                    // In Smart Mode / Host-Rendered Cursor modes, hide the local client arrow
                    // strictly over the video surface so only the remote/game cursor is visible
                    // ("融入游戏中", matching UU Remote's controlled_mouse behavior).
                    SetCursor(IntPtr.Zero);
                    return new IntPtr(1);
                }
            }

            return CallWindowProc(entry.PrevWndProc, hwnd, msg, wParam, lParam);
        }

        return DefWindowProc(hwnd, msg, wParam, lParam);
    }

    private void RefreshTargetMouseSamplingHz()
    {
        double hostFps = _hostStatus.Fps > 0 ? _hostStatus.Fps : _currentFps;
        if (_latestStats.Fps > hostFps) hostFps = _latestStats.Fps;
        hostFps = Math.Clamp(hostFps, 30.0, 240.0);
        _targetMouseSamplingHz = Math.Clamp((int)Math.Ceiling(hostFps * 1.2) + 5, 75, 300);
    }

    private void UpdateCachedVideoSurfaceBounds()
    {
        try
        {
            if (_isClosed || VideoInputSurface.XamlRoot == null) return;
            double vw = VideoInputSurface.ActualWidth;
            double vh = VideoInputSurface.ActualHeight;
            if (vw < 16 || vh < 16) return;

            float scale = (float)VideoInputSurface.XamlRoot.RasterizationScale;
            var ptDip = VideoInputSurface.TransformToVisual(null).TransformPoint(new Point(0, 0));
            _surfLeftPx = (int)Math.Round(ptDip.X * scale);
            _surfTopPx = (int)Math.Round(ptDip.Y * scale);
            _surfWidthPx = Math.Max(1, (int)Math.Round(vw * scale));
            _surfHeightPx = Math.Max(1, (int)Math.Round(vh * scale));

            int sw = _latestStats.VideoWidth > 0 ? _latestStats.VideoWidth : _hostStatus.StreamWidth;
            int sh = _latestStats.VideoHeight > 0 ? _latestStats.VideoHeight : _hostStatus.StreamHeight;
            if (sw > 0 && sh > 0)
            {
                _cachedStreamWidth = sw;
                _cachedStreamHeight = sh;
            }
        }
        catch
        {
        }
    }

    private bool TryComputeNormFromClientPx(int clientX, int clientY, out float nx, out float ny)
    {
        int sl = _surfLeftPx;
        int st = _surfTopPx;
        int sw = _surfWidthPx;
        int sh = _surfHeightPx;
        if (sw <= 1 || sh <= 1 || clientX < sl || clientX >= sl + sw || clientY < st || clientY >= st + sh)
        {
            nx = 0;
            ny = 0;
            return false;
        }

        double localX = clientX - sl;
        double localY = clientY - st;
        int srcW = _cachedStreamWidth;
        int srcH = _cachedStreamHeight;
        if (srcW <= 0 || srcH <= 0)
        {
            nx = Math.Clamp((float)(localX / sw), 0f, 1f);
            ny = Math.Clamp((float)(localY / sh), 0f, 1f);
            return true;
        }

        double srcAspect = (double)srcW / srcH;
        double dstAspect = (double)sw / sh;
        double vpW, vpH, vpX, vpY;
        if (srcAspect > dstAspect)
        {
            vpW = sw;
            vpH = sw / srcAspect;
            vpX = 0.0;
            vpY = (sh - vpH) * 0.5;
        }
        else
        {
            vpH = sh;
            vpW = sh * srcAspect;
            vpY = 0.0;
            vpX = (sw - vpW) * 0.5;
        }

        nx = Math.Clamp((float)((localX - vpX) / Math.Max(1.0, vpW)), 0f, 1f);
        ny = Math.Clamp((float)((localY - vpY) / Math.Max(1.0, vpH)), 0f, 1f);
        return true;
    }

    private bool TrySampleCurrentCursorNorm(out float nx, out float ny)
    {
        nx = 0;
        ny = 0;
        if (_hwnd == IntPtr.Zero || _pointerInTopBar) return false;
        if (!GetCursorPos(out var scr)) return false;

        IntPtr hoveredRoot = GetAncestor(WindowFromPoint(scr), GaRoot);
        if (hoveredRoot != _hwnd) return false;

        if (!ScreenToClient(_hwnd, ref scr)) return false;
        return TryComputeNormFromClientPx(scr.X, scr.Y, out nx, out ny);
    }

    private void SendAbsoluteMouseImmediate(float nx, float ny, bool force = false)
    {
        lock (_mousePacerLock)
        {
            IntPtr handle = _clientHandle;
            if (handle == IntPtr.Zero || _isClosed || _remoteSessionEnded) return;
            if (!force && Math.Abs(nx - _lastSentNormX) < 1e-5f && Math.Abs(ny - _lastSentNormY) < 1e-5f)
                return;

            _lastSentNormX = nx;
            _lastSentNormY = ny;
            _hasPendingAbsMove = false;
            _lastMouseSendTicks = Stopwatch.GetTimestamp();
            NativeMethods.Osmium_ClientSendMouseMove(handle, 1, nx, ny);
        }
    }

    private void FlushPendingMouseLocked(IntPtr handle, long nowTicks)
    {
        if (_isCursorCaptured)
        {
            if (_pendingRelX != 0.0 || _pendingRelY != 0.0)
            {
                float dx = (float)_pendingRelX;
                float dy = (float)_pendingRelY;
                _pendingRelX = 0.0;
                _pendingRelY = 0.0;
                _lastMouseSendTicks = nowTicks;
                NativeMethods.Osmium_ClientSendMouseMove(handle, 0, dx, dy);
            }
        }
        else if (_hasPendingAbsMove)
        {
            _hasPendingAbsMove = false;
            float nx, ny;
            bool haveCoords;
            if (IsDesktopSensitivityScaledNow && _virtualDesktopSeeded)
            {
                nx = _virtualDesktopNormX;
                ny = _virtualDesktopNormY;
                haveCoords = true;
            }
            else
            {
                haveCoords = TrySampleCurrentCursorNorm(out nx, out ny);
            }
            if (haveCoords &&
                (Math.Abs(nx - _lastSentNormX) >= 1e-5f || Math.Abs(ny - _lastSentNormY) >= 1e-5f))
            {
                _lastSentNormX = nx;
                _lastSentNormY = ny;
                _lastMouseSendTicks = nowTicks;
                NativeMethods.Osmium_ClientSendMouseMove(handle, 1, nx, ny);
            }
        }
    }
}