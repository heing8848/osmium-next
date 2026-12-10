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
    private InputCursor? EnsureWinUiBlankCursor()
    {
        if (_winUiBlankCursor != null) return _winUiBlankCursor;
        try
        {
            _winUiBlankCursor = InputDesktopResourceCursor.CreateFromModule("OsmiumEngine.dll", 101);
        }
        catch (Exception ex1)
        {
            try
            {
                string dllPath = Path.Combine(AppContext.BaseDirectory, "OsmiumEngine.dll");
                _winUiBlankCursor = InputDesktopResourceCursor.CreateFromModule(dllPath, 101);
            }
            catch (Exception ex2)
            {
                if (!_loggedBlankCursorError)
                {
                    _loggedBlankCursorError = true;
                    App.Engine.Logging.Warn($"InputDesktopResourceCursor.CreateFromModule(101) failed: {ex1.Message} | {ex2.Message}");
                }
            }
        }

        return _winUiBlankCursor;
    }

    private bool ShouldHideUncapturedLocalCursor(IntPtr wmSetCursorLParam)
    {
        // Only hide inside the client video area (HTCLIENT = 1) so window resize borders remain normal.
        if ((((uint)wmSetCursorLParam.ToInt64()) & 0xFFFFU) != 1U) return false;
        bool scaledDesktop = RemoteSessionInputPolicy.IsDesktopScalingActive(Volatile.Read(ref _mouseDesktopSensitivity));
        bool hasRemoteCursorBitmap = RemoteCursorImage?.Source != null && _remoteCursorW > 0 && _remoteCursorH > 0;
        bool useRemoteOrHostCursor = scaledDesktop || (_hasRemoteCursorStream
            ? (_remoteCursorUseVideo || !_remoteCursorVisible || hasRemoteCursorBitmap)
            : (_mouseMode != 0));
        if (!useRemoteOrHostCursor || !_firstVideoFrameSeen || !_isWindowFocused || _remoteSessionEnded ||
            _openFlyoutCount > 0 || _pointerInTopBar || _pointerInMousePopover || _mousePopoverOpen ||
            IsWindowMinimizedOrHidden())
        {
            return false;
        }
        return TrySampleCurrentCursorNorm(out _, out _);
    }

    private (double vpX, double vpY, double vpW, double vpH) ComputeVideoViewportDip()
    {
        double vw = Math.Max(1.0, VideoInputSurface.ActualWidth);
        double vh = Math.Max(1.0, VideoInputSurface.ActualHeight);
        int srcW = _latestStats.VideoWidth > 0 ? _latestStats.VideoWidth : Math.Max(1, _hostStatus.StreamWidth);
        int srcH = _latestStats.VideoHeight > 0 ? _latestStats.VideoHeight : Math.Max(1, _hostStatus.StreamHeight);
        if (srcW <= 0 || srcH <= 0)
        {
            return (0.0, 0.0, vw, vh);
        }

        double srcAspect = (double)srcW / srcH;
        double dstAspect = vw / vh;
        if (srcAspect > dstAspect)
        {
            double vpW = vw;
            double vpH = vw / srcAspect;
            return (0.0, (vh - vpH) * 0.5, vpW, vpH);
        }
        else
        {
            double vpH = vh;
            double vpW = vh * srcAspect;
            return ((vw - vpW) * 0.5, 0.0, vpW, vpH);
        }
    }

    private Point MapNormToSurfaceDip(float normX, float normY)
    {
        var (vpX, vpY, vpW, vpH) = ComputeVideoViewportDip();
        double lx = vpX + Math.Clamp(normX, 0f, 1f) * vpW;
        double ly = vpY + Math.Clamp(normY, 0f, 1f) * vpH;
        return new Point(lx, ly);
    }

    private void WarpLocalCursorToNorm(float normX, float normY)
    {
        if (_hwnd == IntPtr.Zero || _isClosed || VideoInputSurface.XamlRoot == null) return;
        try
        {
            Point dip = MapNormToSurfaceDip(normX, normY);
            _lastPointerSurfaceDip = dip;
            _hasLastPointerSurfaceDip = true;

            float scale = (float)VideoInputSurface.XamlRoot.RasterizationScale;
            var surfOrigin = VideoInputSurface.TransformToVisual(null).TransformPoint(new Point(0, 0));
            var pt = new NativePoint
            {
                X = (int)Math.Round((surfOrigin.X + dip.X) * scale),
                Y = (int)Math.Round((surfOrigin.Y + dip.Y) * scale)
            };
            ClientToScreen(_hwnd, ref pt);
            SetCursorPos(pt.X, pt.Y);
        }
        catch
        {
        }
    }

    private void PositionRemoteCursorOverlay(Point surfaceDip)
    {
        _lastPointerSurfaceDip = surfaceDip;
        _hasLastPointerSurfaceDip = true;
        if (!_hasRemoteCursorStream || !_remoteCursorVisible || _remoteCursorUseVideo || _isCursorCaptured ||
            _remoteCursorW <= 0 || _remoteCursorH <= 0)
        {
            return;
        }

        var (_, _, vpW, vpH) = ComputeVideoViewportDip();
        double scaleX = vpW / Math.Max(1.0, _remoteCursorHostDispW);
        double scaleY = vpH / Math.Max(1.0, _remoteCursorHostDispH);
        double natW = _remoteCursorNativeW > 0 ? _remoteCursorNativeW : _remoteCursorW;
        double natH = _remoteCursorNativeH > 0 ? _remoteCursorNativeH : _remoteCursorH;
        double drawW = Math.Clamp(natW * scaleX, 12.0, 96.0);
        double drawH = Math.Clamp(natH * scaleY, 12.0, 96.0);
        double hotDipX = _remoteCursorHotX * drawW / Math.Max(1.0, _remoteCursorW);
        double hotDipY = _remoteCursorHotY * drawH / Math.Max(1.0, _remoteCursorH);

        RemoteCursorImage.Width = drawW;
        RemoteCursorImage.Height = drawH;
        RemoteCursorTranslate.X = surfaceDip.X - hotDipX;
        RemoteCursorTranslate.Y = surfaceDip.Y - hotDipY;
    }

    private void ApplyRemoteCursorUpdate(OsmiumRemoteCursorInfo info, byte[]? pixels)
    {
        if (_isClosed || _remoteSessionEnded) return;

        bool wasStreamActive = _hasRemoteCursorStream;
        bool wasCaptured = _isCursorCaptured;
        bool prevLocked = _remoteCursorLocked3D;

        _hasRemoteCursorStream = true;
        _remoteCursorVisible = info.Visible != 0;
        _remoteCursorUseVideo = info.UseVideoCursor != 0;
        _remoteCursorLocked3D = info.Locked3D != 0;
        if (info.HostDispW > 0) _remoteCursorHostDispW = info.HostDispW;
        if (info.HostDispH > 0) _remoteCursorHostDispH = info.HostDispH;

        if (!wasStreamActive)
        {
            App.Engine.Logging.Info(
                $"Remote cursor stream active (visible={info.Visible}, locked3D={info.Locked3D}, shape=0x{info.ShapeHash:X8}, {info.Width}x{info.Height})");
        }

        if (pixels != null && info.Width > 0 && info.Height > 0 && info.ShapeHash != 0)
        {
            try
            {
                var wb = new WriteableBitmap(info.Width, info.Height);
                using (var stream = wb.PixelBuffer.AsStream())
                {
                    stream.Write(pixels, 0, pixels.Length);
                }
                wb.Invalidate();

                var entry = new CachedRemoteCursorBitmap
                {
                    Bitmap = wb,
                    Width = info.Width,
                    Height = info.Height,
                    HotX = info.HotX,
                    HotY = info.HotY,
                    NativeWidth = info.NativeWidth > 0 ? info.NativeWidth : info.Width,
                    NativeHeight = info.NativeHeight > 0 ? info.NativeHeight : info.Height
                };

                _remoteCursorCache[info.ShapeHash] = entry;
                _remoteCursorLru.Remove(info.ShapeHash);
                _remoteCursorLru.Add(info.ShapeHash);
                while (_remoteCursorLru.Count > 48)
                {
                    uint oldest = _remoteCursorLru[0];
                    _remoteCursorLru.RemoveAt(0);
                    _remoteCursorCache.Remove(oldest);
                }
            }
            catch (Exception ex)
            {
                App.Engine.Logging.Warn($"Remote cursor WriteableBitmap creation failed: {ex.Message}");
            }
        }

        if (_remoteCursorVisible && info.ShapeHash != 0 &&
            _remoteCursorCache.TryGetValue(info.ShapeHash, out var cached))
        {
            _remoteCursorLru.Remove(info.ShapeHash);
            _remoteCursorLru.Add(info.ShapeHash);
            _activeRemoteCursorHash = info.ShapeHash;
            _remoteCursorW = cached.Width;
            _remoteCursorH = cached.Height;
            _remoteCursorHotX = cached.HotX;
            _remoteCursorHotY = cached.HotY;
            _remoteCursorNativeW = cached.NativeWidth;
            _remoteCursorNativeH = cached.NativeHeight;
            if (!ReferenceEquals(RemoteCursorImage.Source, cached.Bitmap))
            {
                RemoteCursorImage.Source = cached.Bitmap;
            }
        }

        _hostStatus.SmartFullscreenEngaged = _remoteCursorLocked3D;

        if (_remoteCursorLocked3D != prevLocked || ShouldCaptureCursorNow != _isCursorCaptured)
        {
            SyncKeyboardHookAndCursorCapture();
        }

        // Mirror UU Remote (GameViewer.exe::sub_1406690b0): when exiting 3D free-look capture
        // (e.g. user pressed ALT / ESC in game to reveal the custom game cursor), immediately warp
        // the local pointer to the game's reported (normX, normY) so the custom cursor appears
        // right where the game placed it!
        if (wasCaptured && !_isCursorCaptured && _remoteCursorVisible && !_remoteCursorUseVideo &&
            _isWindowFocused && !IsWindowMinimizedOrHidden())
        {
            WarpLocalCursorToNorm(info.NormX, info.NormY);
        }

        if (_hasLastPointerSurfaceDip)
        {
            PositionRemoteCursorOverlay(_lastPointerSurfaceDip);
        }
        else if (_remoteCursorVisible)
        {
            PositionRemoteCursorOverlay(MapNormToSurfaceDip(info.NormX, info.NormY));
        }

        UpdateLocalVideoCursorVisibility();
        UpdateMouseModeToolbarButtonVisual();
    }

    private void UpdateLocalVideoCursorVisibility()
    {
        if (_isClosed || RemoteCursorImage == null) return;
        bool scaledDesktop = RemoteSessionInputPolicy.IsDesktopScalingActive(Volatile.Read(ref _mouseDesktopSensitivity));
        bool hasRemoteCursorBitmap = RemoteCursorImage.Source != null && _remoteCursorW > 0 && _remoteCursorH > 0;
        bool useRemoteOrHostCursor = scaledDesktop || (_hasRemoteCursorStream
            ? (_remoteCursorUseVideo || !_remoteCursorVisible || hasRemoteCursorBitmap)
            : (_mouseMode != 0));
        bool overActiveVideo =
            _firstVideoFrameSeen &&
            _pointerInVideoSurface &&
            !_pointerInTopBar &&
            !_pointerInMousePopover &&
            !_mousePopoverOpen &&
            _openFlyoutCount == 0 &&
            _isWindowFocused &&
            !_remoteSessionEnded &&
            !IsWindowMinimizedOrHidden();

        bool hideLocalOsArrow = _isCursorCaptured || (useRemoteOrHostCursor && overActiveVideo);

        InputCursor? target = hideLocalOsArrow ? EnsureWinUiBlankCursor() : null;
        RootSessionGrid.CustomCursor = target;
        VideoInputSurface.CustomCursor = target;
        VideoStageGrid.CustomCursor = target;

        bool showRemoteCustomOverlay =
            _hasRemoteCursorStream &&
            _remoteCursorVisible &&
            !_remoteCursorUseVideo &&
            !_isCursorCaptured &&
            overActiveVideo &&
            RemoteCursorImage.Source != null &&
            _remoteCursorW > 0 && _remoteCursorH > 0;

        RemoteCursorImage.Visibility = showRemoteCustomOverlay ? Visibility.Visible : Visibility.Collapsed;

        if (hideLocalOsArrow)
        {
            SetCursor(IntPtr.Zero);
        }
        else if (!_isCursorCaptured)
        {
            IntPtr arrow = LoadCursor(IntPtr.Zero, (IntPtr)IdcArrow);
            if (arrow != IntPtr.Zero) SetCursor(arrow);
        }
    }

    private void EngageCursorCapture()
    {
        if (_isCursorCaptured || _hwnd == IntPtr.Zero || _remoteSessionEnded ||
            VideoInputSurface.XamlRoot == null || IsWindowMinimizedOrHidden()) return;

        try
        {
            if (!GetClientRect(_hwnd, out var cr) || (cr.Right - cr.Left) < 16 || (cr.Bottom - cr.Top) < 16) return;
            if (!GetWindowRect(_hwnd, out var wr) || (wr.Right - wr.Left) < 16 || (wr.Bottom - wr.Top) < 16) return;
            if (VideoInputSurface.ActualWidth < 16 || VideoInputSurface.ActualHeight < 16) return;

            EnsureChildHwndsSubclassed();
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
            }

            _pointerInTopBar = false;
            _pointerInVideoSurface = true;
            _fullscreenBarRevealTimer?.Stop();
            CloseMouseSensitivityPopover();
            if (_isFullscreen && AppTitleBar.Visibility == Visibility.Visible)
            {
                _fullscreenBarHideTimer.Stop();
                AppTitleBar.Visibility = Visibility.Collapsed;
                UpdateTitleBarPassthroughRegions();
            }

            UpdateCachedVideoSurfaceBounds();

            float scale = (float)VideoInputSurface.XamlRoot.RasterizationScale;
            var ptDip = VideoInputSurface.TransformToVisual(null).TransformPoint(new Point(0, 0));
            var topLeft = new NativePoint
            {
                X = (int)Math.Round(ptDip.X * scale),
                Y = (int)Math.Round(ptDip.Y * scale)
            };
            ClientToScreen(_hwnd, ref topLeft);

            int widthPx = Math.Max(16, (int)Math.Round(VideoInputSurface.ActualWidth * scale));
            int heightPx = Math.Max(16, (int)Math.Round(VideoInputSurface.ActualHeight * scale));
            int cx = topLeft.X + widthPx / 2;
            int cy = topLeft.Y + heightPx / 2;
            if (cx < wr.Left || cx >= wr.Right || cy < wr.Top || cy >= wr.Bottom) return;

            InputCursor? blankUi = EnsureWinUiBlankCursor();
            if (blankUi != null)
            {
                RootSessionGrid.CustomCursor = blankUi;
                VideoStageGrid.CustomCursor = blankUi;
                VideoInputSurface.CustomCursor = blankUi;
            }

            if (_blankCursor == IntPtr.Zero)
            {
                _blankCursor = CreateBlankCursor();
            }

            _hasPrevRawAbs = false;
            _isCursorCaptured = true;
            RemoteCursorImage.Visibility = Visibility.Collapsed;
            IntPtr capHandle = Volatile.Read(ref _clientHandle);
            if (capHandle != IntPtr.Zero)
            {
                NativeMethods.Osmium_ClientSetCursorCaptured(capHandle, 1);
            }

            SetBlankClassCursors(true);
            SetCursor(IntPtr.Zero);

            if (!_cursorHidden)
            {
                int guard = 0;
                while (ShowCursor(false) >= 0 && guard++ < 16)
                {
                }

                _cursorHidden = true;
            }

            // Clip to a centered safe box strictly inside VideoInputSurface and recenter on
            // >=20px drift: gives infinite 360-degree camera rotation via WM_INPUT deltas while
            // staying 100% compatible with Surface Book Precision Touchpads and high-DPI mice.
            int halfW = Math.Clamp(widthPx / 6, 24, 96);
            int halfH = Math.Clamp(heightPx / 6, 24, 96);
            int clipLeft = Math.Max(topLeft.X + 4, cx - halfW);
            int clipTop = Math.Max(topLeft.Y + 4, cy - halfH);
            int clipRight = Math.Min(topLeft.X + widthPx - 4, cx + halfW);
            int clipBottom = Math.Min(topLeft.Y + heightPx - 4, cy + halfH);
            if (clipRight <= clipLeft + 4 || clipBottom <= clipTop + 4)
            {
                clipLeft = cx;
                clipTop = cy;
                clipRight = cx + 1;
                clipBottom = cy + 1;
            }

            _captureCenterX = (clipLeft + clipRight) / 2;
            _captureCenterY = (clipTop + clipBottom) / 2;
            _captureSafeHalfW = Math.Max(1, (clipRight - clipLeft) / 2);
            _captureSafeHalfH = Math.Max(1, (clipBottom - clipTop) / 2);

            var clip = new NativeRect { Left = clipLeft, Top = clipTop, Right = clipRight, Bottom = clipBottom };
            SetCursorPos(_captureCenterX, _captureCenterY);
            if (!ClipCursor(ref clip))
            {
                ReleaseCursorCapture(manualPause: false);
                return;
            }

            // Match UU Remote (GameViewer.exe): immediately call SetCursor(NULL) after ClipCursor+SetCursorPos.
            SetCursor(IntPtr.Zero);

            App.Engine.Logging.Info(
                $"3D cursor capture engaged (mode={_mouseMode}, rawReg={_rawInputRegistered}, winUiBlank={blankUi != null}, clip=[{clipLeft},{clipTop},{clipRight},{clipBottom}])");

            UpdateMouseModeStatusLabel();
            ShowTopToast(_hostStatus.VirtualMouseHardware
                ? "游戏视角已锁定（硬件 HID 相对鼠标 · 按 Ctrl+Alt+Shift+M 解锁）"
                : LocalizationService.GetString("Session_ToastCursorCaptured"));
        }
        catch (Exception ex)
        {
            App.Engine.Logging.Warn($"EngageCursorCapture failed: {ex.Message}");
            ReleaseCursorCapture(manualPause: false);
        }
    }


    private void ReleaseCursorCaptureWin32()
    {
        bool wasCapturedOrHidden = _isCursorCaptured || _cursorHidden;
        _hasPrevRawAbs = false;
        if (_isCursorCaptured)
        {
            ClipCursor(IntPtr.Zero);
            _isCursorCaptured = false;
            IntPtr capHandle = Volatile.Read(ref _clientHandle);
            if (capHandle != IntPtr.Zero)
            {
                NativeMethods.Osmium_ClientSetCursorCaptured(capHandle, 0);
            }
        }

        lock (_mousePacerLock)
        {
            _pendingRelX = 0.0;
            _pendingRelY = 0.0;
            _hasPendingAbsMove = false;
        }

        SetBlankClassCursors(false);

        if (_cursorHidden)
        {
            int guard = 0;
            while (ShowCursor(true) < 0 && guard++ < 16)
            {
            }

            _cursorHidden = false;
        }

        if (wasCapturedOrHidden)
        {
            IntPtr arrow = LoadCursor(IntPtr.Zero, (IntPtr)IdcArrow);
            if (arrow != IntPtr.Zero)
            {
                SetCursor(arrow);
            }
        }
    }

    private void ReleaseCursorCapture(bool manualPause)
    {
        if (manualPause) _userPausedVirtualCapture = true;

        ReleaseCursorCaptureWin32();
        RootSessionGrid.CustomCursor = null;
        UpdateLocalVideoCursorVisibility();
        UpdateMouseModeStatusLabel();
    }

    private bool _linkInterrupted;

    // The transport keeps the session alive through short outages (path migration re-adopts a
    // changed address, and Cloud Relay v2 has up to 30s route recovery), so show what is happening
    // instead of prematurely disconnecting or freezing forever.
    private void UpdateLinkInterruptionNotice(int silentMs)
    {
        int activeRoute = _latestStats.TransportRoute > 0
            ? _latestStats.TransportRoute
            : _launchArgs.TransportRoute;
        int timeoutMs = activeRoute == 4 ? 42000 : 30000;
        if (silentMs >= timeoutMs)
        {
            HandleRemoteSessionEnded(LocalizationService.GetString("Session_LinkLostReason"));
            return;
        }
        if (silentMs >= 2000)
        {
            _linkInterrupted = true;
            ShowTopToast(LocalizationService.Format("Session_ToastLinkInterruptedFmt", silentMs / 1000));
        }
        else if (_linkInterrupted && silentMs < 1000)
        {
            _linkInterrupted = false;
            ShowTopToast(LocalizationService.GetString("Session_ToastLinkRestored"));
        }
    }

    private void ShowTopToast(string text)
    {
        _toastHideTimer.Stop();
        _toastStoryboard?.Stop();
        _toastStoryboard = null;

        TopToastText.Text = text;
        if (TopToastBanner.Visibility != Visibility.Visible)
        {
            TopToastTranslate.Y = -72;
            TopToastBanner.Opacity = 0;
            TopToastBanner.Visibility = Visibility.Visible;
        }

        var sb = new Storyboard();
        var slideIn = new DoubleAnimation
        {
            From = TopToastTranslate.Y,
            To = 0,
            Duration = new Duration(TimeSpan.FromMilliseconds(260)),
            EasingFunction = new ExponentialEase { Exponent = 5, EasingMode = EasingMode.EaseOut }
        };
        Storyboard.SetTarget(slideIn, TopToastTranslate);
        Storyboard.SetTargetProperty(slideIn, "Y");

        var fadeIn = new DoubleAnimation
        {
            From = TopToastBanner.Opacity,
            To = 1.0,
            Duration = new Duration(TimeSpan.FromMilliseconds(180)),
            EasingFunction = new CubicEase { EasingMode = EasingMode.EaseOut }
        };
        Storyboard.SetTarget(fadeIn, TopToastBanner);
        Storyboard.SetTargetProperty(fadeIn, "Opacity");

        sb.Children.Add(slideIn);
        sb.Children.Add(fadeIn);
        _toastStoryboard = sb;
        sb.Completed += (_, _) =>
        {
            if (ReferenceEquals(_toastStoryboard, sb))
            {
                TopToastTranslate.Y = 0;
                TopToastBanner.Opacity = 1.0;
                _toastStoryboard = null;
            }
        };
        sb.Begin();

        _toastHideTimer.Start();
    }

    private void HideTopToastAnimated()
    {
        if (_isClosed || TopToastBanner.Visibility != Visibility.Visible) return;
        _toastStoryboard?.Stop();

        var sb = new Storyboard();
        var slideOut = new DoubleAnimation
        {
            From = TopToastTranslate.Y,
            To = -72,
            Duration = new Duration(TimeSpan.FromMilliseconds(220)),
            EasingFunction = new CubicEase { EasingMode = EasingMode.EaseIn }
        };
        Storyboard.SetTarget(slideOut, TopToastTranslate);
        Storyboard.SetTargetProperty(slideOut, "Y");

        var fadeOut = new DoubleAnimation
        {
            From = TopToastBanner.Opacity,
            To = 0.0,
            Duration = new Duration(TimeSpan.FromMilliseconds(180)),
            EasingFunction = new CubicEase { EasingMode = EasingMode.EaseIn }
        };
        Storyboard.SetTarget(fadeOut, TopToastBanner);
        Storyboard.SetTargetProperty(fadeOut, "Opacity");

        sb.Children.Add(slideOut);
        sb.Children.Add(fadeOut);
        _toastStoryboard = sb;
        sb.Completed += (_, _) =>
        {
            if (!ReferenceEquals(_toastStoryboard, sb)) return;
            _toastStoryboard = null;
            TopToastTranslate.Y = -72;
            TopToastBanner.Opacity = 0;
            TopToastBanner.Visibility = Visibility.Collapsed;
        };
        sb.Begin();
    }

    private void UiTimer_Tick(DispatcherQueueTimer sender, object args)
    {
        if (_isClosed) return;
        bool isOurFgNow = _hwnd != IntPtr.Zero && IsSessionWindowForeground(out _);
        if (_isWindowFocused != isOurFgNow)
        {
            _isWindowFocused = isOurFgNow;
            SyncKeyboardHookAndCursorCapture();
        }
        else if (ShouldCaptureCursorNow != _isCursorCaptured)
        {
            SyncKeyboardHookAndCursorCapture();
        }

        if (_firstVideoFrameSeen && !_sessionMutuallyEstablished && !_remoteSessionEnded &&
            Environment.TickCount64 - _lastConfirmRetryTickMs >= 2000)
        {
            _lastConfirmRetryTickMs = Environment.TickCount64;
            _ = App.Engine.Coordinator.ConfirmClientSessionAsync(_launchArgs.SessionId);
        }

        UpdateOsdDisplay();
    }

    private void StatsHudToolbarButton_Click(object sender, RoutedEventArgs e)
    {
        var s = App.Engine.SettingsService.Settings;
        s.ShowPerformanceOverlay = !s.ShowPerformanceOverlay;
        App.Engine.SettingsService.SaveSettings();
        _isUpdatingUi = true;
        try
        {
            OsdToggleMenuItem.IsChecked = s.ShowPerformanceOverlay;
        }
        finally
        {
            _isUpdatingUi = false;
        }
        ApplyOsdVisibilityAndDetailLayout();
    }

    private void UpdateOsdDisplay()
    {
        var s = _latestStats;
        int route = s.TransportRoute > 0 ? s.TransportRoute : _launchArgs.TransportRoute;
        string routeLabel = FormatTransportRouteLabel(route);

        // Color-coded connection health dot (Green <=35ms, Cyan <=80ms, Amber <=140ms, Red >140ms)
        var healthColor = s.RttMs <= 35 && s.PacketLossPercent < 1.0
            ? Windows.UI.Color.FromArgb(0xFF, 0x22, 0xC5, 0x5E)
            : (s.RttMs <= 80 && s.PacketLossPercent < 2.5
                ? Windows.UI.Color.FromArgb(0xFF, 0x38, 0xBD, 0xF8)
                : (s.RttMs <= 140
                    ? Windows.UI.Color.FromArgb(0xFF, 0xF5, 0x9E, 0x0B)
                    : Windows.UI.Color.FromArgb(0xFF, 0xEF, 0x44, 0x44)));
        var healthBrush = new SolidColorBrush(healthColor);

        // Always update the live Title Bar telemetry pill so desktop users see live RTT/FPS/Bitrate at a glance!
        StatsHudDot.Fill = healthBrush;
        string aiPillTag = GetAiEnhanceShortTag();
        StatsHudPillText.Text = string.IsNullOrEmpty(aiPillTag)
            ? $"{s.RttMs}ms · {s.Fps:F0}fps · {s.BitrateMbps:F1}M"
            : $"{s.RttMs}ms · {s.Fps:F0}fps · {s.BitrateMbps:F1}M · {aiPillTag}";

        if (OsdOverlayBorder.Visibility != Visibility.Visible) return;

        var elapsed = _sessionClock.Elapsed;
        string elapsedStr = $"{(int)elapsed.TotalHours:00}:{elapsed.Minutes:00}:{elapsed.Seconds:00}";

        int natW = s.NativeWidth > 0 ? s.NativeWidth : _hostStatus.NativeWidth;
        int natH = s.NativeHeight > 0 ? s.NativeHeight : _hostStatus.NativeHeight;
        int vidW = s.VideoWidth > 0 ? s.VideoWidth : natW;
        int vidH = s.VideoHeight > 0 ? s.VideoHeight : natH;
        int hostHz = _hostStatus.Displays.FirstOrDefault(d => d.Index == _hostStatus.ActiveDisplayIndex)?.RefreshRate ?? 0;
        double reqMbps = _requestedBitrateKbps / 1000.0;

        OsdHealthDot.Fill = healthBrush;
        bool isEncrypted = App.Engine.SettingsService.Settings.EnableEncryption;
        string protoFlags = $"{(isEncrypted ? "AES-GCM" : "明文")}{(_launchArgs.KcpEnabled ? " · KCP" : "")}";
        OsdConnTypeText.Text = $"{routeLabel} · {protoFlags}";
        OsdDurationText.Text = elapsedStr;
        OsdLatencyText.Text = $"{s.RttMs} ms";
        OsdLatencyText.Foreground = healthBrush;
        OsdFpsText.Text = hostHz > 0 ? $"{s.Fps:F1}/{_currentFps} ({hostHz}Hz)" : $"{s.Fps:F1}/{_currentFps}";
        OsdBitrateText.Text = $"{s.BitrateMbps:F2} Mbps";

        string resPrefix = _hostStatus.VirtualDisplayActive
            ? $"超级屏 {natW}×{natH} ({_hostStatus.VirtualDisplayDpiPercent}%)"
            : $"画面 {natW}×{natH}";
        OsdNativeResText.Text = $"{resPrefix} → 推流 {vidW}×{vidH}";

        var detail = App.Engine.SettingsService.Settings.OsdDetailLevel;
        if (detail == OsdDetailLevel.Compact)
        {
            OsdStreamResText.Visibility = Visibility.Collapsed;
            OsdDecodeText.Visibility = Visibility.Collapsed;
            OsdPacketLossText.Visibility = Visibility.Collapsed;
            OsdCodecText.Visibility = Visibility.Collapsed;
            OsdVirtualDevicesText.Visibility = Visibility.Collapsed;
            OsdMouseText.Visibility = Visibility.Collapsed;
            OsdPeerText.Visibility = Visibility.Collapsed;
        }
        else if (detail == OsdDetailLevel.Standard)
        {
            OsdStreamResText.Visibility = Visibility.Visible;
            string recvFpsStr = _receivedVideoFps.HasValue ? $"{_receivedVideoFps.Value:F1}" : "--";
            OsdStreamResText.Text = $"接收 {recvFpsStr}fps · 解码 {s.DecodeLatencyMs:F1}ms · 目标码率 {reqMbps:F1}M{(_autoAdjustBitrate ? "(自动)" : "")}";
            OsdPacketLossText.Visibility = Visibility.Visible;
            OsdPacketLossText.Text = $"丢包 {s.PacketLossPercent:F2}% · 丢帧 {s.DroppedFrames} · 音频 {(_hostStatus.VirtualSpeakerActive ? "虚拟扬声器" : "系统")}{(_hostStatus.VirtualMicActive ? "+虚拟麦" : "")}";
            OsdDecodeText.Visibility = Visibility.Collapsed;
            OsdCodecText.Visibility = Visibility.Collapsed;
            OsdVirtualDevicesText.Visibility = Visibility.Collapsed;
            OsdMouseText.Visibility = Visibility.Collapsed;
            OsdPeerText.Visibility = Visibility.Collapsed;
        }
        else
        {
            string recvFpsStr = _receivedVideoFps.HasValue ? $"{_receivedVideoFps.Value:F1}" : "--";
            string hostFpsStr = _hostStatus.Fps > 0 ? $"{_hostStatus.Fps}" : "--";
            OsdStreamResText.Visibility = Visibility.Visible;
            OsdStreamResText.Text = $"帧率链路: 被控 {hostFpsStr} → 接收 {recvFpsStr} → 渲染 {s.Fps:F1} fps";

            OsdDecodeText.Visibility = Visibility.Visible;
            OsdDecodeText.Text = $"解码 {s.DecodeLatencyMs:F1}ms · 目标码率 {reqMbps:F1}M{(_autoAdjustBitrate ? "(自动)" : "(手动)")} · VSync {(_enableVsync ? "开" : "关")}";

            OsdPacketLossText.Visibility = Visibility.Visible;
            ulong totalPkts = s.ReceivedPackets + s.LostPackets;
            OsdPacketLossText.Text = $"丢包 {s.PacketLossPercent:F2}% ({s.LostPackets}/{totalPkts}) · 丢帧 {s.DroppedFrames}";

            OsdCodecText.Visibility = Visibility.Visible;
            string hdrTag = s.EnableHdr != 0 ? "HDR10" : "SDR";
            string cFmt = s.EnableYuv444 != 0 ? "YUV444" : "YUV420";
            string aiTag = GetAiEnhanceShortTag();
            string aiSuffix = string.IsNullOrEmpty(aiTag) ? string.Empty : $" · {aiTag}";
            OsdCodecText.Text = $"编码 {(string.IsNullOrEmpty(s.CodecName) ? "--" : s.CodecName)} · 解码器 {(string.IsNullOrEmpty(s.DecoderName) ? "--" : s.DecoderName)} · {hdrTag} · {cFmt}{aiSuffix}";

            OsdVirtualDevicesText.Visibility = Visibility.Visible;
            string spkTag = _hostStatus.VirtualSpeakerActive ? "虚拟扬声器" : "系统声卡";
            string micTag = _hostStatus.VirtualMicActive ? "虚拟麦(传输中)" : "虚拟麦(待命)";
            string vddTag = _hostStatus.VirtualDisplayActive ? $"超级屏({_hostStatus.VirtualDisplayDpiPercent}%)" : "物理屏";
            string hidTag = (_hostStatus.VirtualMouseHardware, _hostStatus.VirtualKeyboardHardware) switch
            {
                (true, true) => " · HID键鼠就绪",
                (true, false) => " · HID鼠标就绪",
                (false, true) => " · HID键盘就绪",
                _ => string.Empty
            };
            OsdVirtualDevicesText.Text = $"外设: {vddTag} · {spkTag} · {micTag}{hidTag}";

            OsdMouseText.Visibility = Visibility.Visible;
            string mText = _mouseMode switch
            {
                1 => LocalizationService.GetString("Session_OsdMouseVirtual"),
                2 => LocalizationService.GetString(_hostStatus.SmartFullscreenEngaged
                    ? "Session_OsdMouseSmartVirtual"
                    : "Session_OsdMouseSmartController"),
                _ => LocalizationService.GetString("Session_OsdMouseController")
            };
            string lockTag = _isCursorCaptured ? " [已锁视角 300Hz]" : string.Empty;
            string fgPart = string.IsNullOrWhiteSpace(_remoteForegroundAppLabel)
                ? string.Empty
                : $" · 前台 {_remoteForegroundAppLabel}";
            OsdMouseText.Text = $"输入: {mText}{lockTag}{fgPart}";

            OsdPeerText.Visibility = Visibility.Visible;
            string localEp = !string.IsNullOrWhiteSpace(s.LocalEndpoint)
                ? s.LocalEndpoint
                : (s.LocalPort > 0 ? $"0.0.0.0:{s.LocalPort}" : "自动");
            string peerEp = !string.IsNullOrWhiteSpace(s.PeerEndpoint) ? s.PeerEndpoint : _launchArgs.ActiveEndpoint;
            OsdPeerText.Text = $"端点: {localEp} ⇄ {peerEp}";
        }
    }

    private static string FormatTransportRouteLabel(int route) => route switch
    {
        1 => LocalizationService.GetString("Session_RouteLan"),
        2 => LocalizationService.GetString("Session_RouteIpv6"),
        3 => LocalizationService.GetString("Session_RouteDirect"),
        4 => LocalizationService.GetString("Session_RouteRelay"),
        5 => LocalizationService.GetString("Session_RouteTailscale"),
        _ => LocalizationService.GetString("Session_RouteDirect")
    };

    private string BuildDebugSnapshotText()
    {
        var s = _latestStats;
        var elapsed = _sessionClock.Elapsed;
        string elapsedStr = $"{(int)elapsed.TotalHours:00}:{elapsed.Minutes:00}:{elapsed.Seconds:00}";
        int route = s.TransportRoute > 0 ? s.TransportRoute : _launchArgs.TransportRoute;
        string routeLabel = FormatTransportRouteLabel(route);

        int natW = s.NativeWidth > 0 ? s.NativeWidth : _hostStatus.NativeWidth;
        int natH = s.NativeHeight > 0 ? s.NativeHeight : _hostStatus.NativeHeight;
        string localEp = !string.IsNullOrWhiteSpace(s.LocalEndpoint)
            ? s.LocalEndpoint
            : (s.LocalPort > 0 ? $"0.0.0.0:{s.LocalPort}" : LocalizationService.GetString("Session_LocalAutoPort"));
        string peerEp = !string.IsNullOrWhiteSpace(s.PeerEndpoint) ? s.PeerEndpoint : _launchArgs.ActiveEndpoint;

        var sb = new StringBuilder();
        sb.AppendLine(LocalizationService.Format("Session_DbgLineRouteFmt", routeLabel));
        sb.AppendLine(LocalizationService.Format("Session_DbgLineLocalFmt", localEp));
        sb.AppendLine(LocalizationService.Format("Session_DbgLinePeerFmt", peerEp));
        sb.AppendLine(LocalizationService.Format("Session_DbgLineSigHostFmt", _launchArgs.SignalingServerHost,
            _launchArgs.SignalingServerIp));
        sb.AppendLine(LocalizationService.Format("Session_DbgLineSigUriFmt", _launchArgs.SignalingServerUrl));
        sb.AppendLine(LocalizationService.Format("Session_DbgLineNativeFmt", natW, natH));
        sb.AppendLine(LocalizationService.Format("Session_DbgLineStreamFmt", s.VideoWidth, s.VideoHeight));
        sb.AppendLine(LocalizationService.Format("Session_DbgLinePerfFmt", $"{s.Fps:F1}", s.RttMs,
            $"{s.DecodeLatencyMs:F2}"));
        int hostHz = _hostStatus.Displays.FirstOrDefault(d => d.Index == _hostStatus.ActiveDisplayIndex)?.RefreshRate ??
                     0;
        int clientHz = GetSessionMonitorRefreshRate();
        sb.AppendLine(LocalizationService.Format("Session_DbgLineFpsPathFmt",
            _currentFps, _hostStatus.Fps > 0 ? _hostStatus.Fps.ToString() : "—",
            _receivedVideoFps?.ToString("F1") ?? "—",
            hostHz > 0 ? hostHz.ToString() : "—", clientHz > 0 ? clientHz.ToString() : "—",
            LocalizationService.GetString(_enableVsync ? "Common_On" : "Common_Off")));
        sb.AppendLine(LocalizationService.Format("Session_DbgLineBitrateFmt", $"{_requestedBitrateKbps / 1000.0:F1}",
            _hostStatus.BitrateKbps > 0 ? $"{_hostStatus.BitrateKbps / 1000.0:F1}" : "—", $"{s.BitrateMbps:F2}"));
        sb.AppendLine(LocalizationService.Format("Session_DbgLineDurationFmt", elapsedStr));
        sb.AppendLine(LocalizationService.Format("Session_DbgLineLossFmt", $"{s.PacketLossPercent:F2}", s.LostPackets,
            s.ReceivedPackets, s.DroppedFrames));
        sb.AppendLine(LocalizationService.Format("Session_DbgLineCodecFmt", s.CodecName, s.DecoderName,
            s.EnableHdr != 0 ? "HDR10" : "SDR", s.EnableYuv444 != 0 ? "4:4:4" : "4:2:0"));
        sb.AppendLine(LocalizationService.Format("Session_DbgLinePeripheralFmt", _mouseMode, _isCursorCaptured,
            _hostStatus.VirtualSpeakerActive, _hostStatus.VirtualMicActive));
        sb.AppendLine($"Virtual HID: Mouse={_hostStatus.VirtualMouseHardware}, Keyboard={_hostStatus.VirtualKeyboardHardware}, SmartLocked={_hostStatus.SmartFullscreenEngaged}");
        if (App.Engine.SettingsService.Settings.Network.EnableConnectionDiagnostics &&
            App.Engine.Coordinator.ActiveConnectionDiagnostics is { } networkDiagnostics)
        {
            sb.AppendLine(networkDiagnostics.ToDisplayText());
        }

        return sb.ToString().TrimEnd();
    }

    private int GetSessionMonitorRefreshRate()
    {
        if (_appWindow == null) return 0;
        var area = DisplayArea.GetFromWindowId(_appWindow.Id, DisplayAreaFallback.Nearest);
        if (area == null) return 0;

        var bounds = area.OuterBounds;
        var displays = new OsmiumDisplayInfo[16];
        int count = NativeMethods.Osmium_EnumDisplays(displays, displays.Length);
        for (int i = 0; i < count; i++)
        {
            var d = displays[i];
            if (d.Left == bounds.X && d.Top == bounds.Y && d.Width == bounds.Width && d.Height == bounds.Height)
                return d.RefreshRate;
        }

        return 0;
    }

    private static string GetAiEnhanceShortTag()
    {
        var st = App.Engine.SettingsService.Settings;
        if (st.ClientEnhanceEngine <= 0) return string.Empty;
        string eng = st.ClientEnhanceEngine == 1 ? "GPU" : "CPU";
        if (st.ClientEnhanceFrameInterp != 0) return $"{eng}·2x插帧";
        if (st.ClientEnhanceUpscale && st.ClientEnhanceSharpen > 0) return $"{eng}·超分锐化";
        if (st.ClientEnhanceUpscale) return $"{eng}·超分";
        return $"{eng}·AI增强";
    }

    private void SyncAiEnhanceMenuFromSettings()
    {
        if (AiEnhanceEngineOffItem == null) return;
        var st = App.Engine.SettingsService.Settings;
        int engine = Math.Clamp(st.ClientEnhanceEngine, 0, 2);
        bool enabled = engine != 0;
        AiEnhanceEngineOffItem.IsChecked = !enabled;
        AiEnhanceEngineGpuItem.IsChecked = engine == 1;
        AiEnhanceEngineCpuItem.IsChecked = engine == 2;

        // When AI enhancement is OFF, show all sub-toggles unchecked so the menu truthfully reflects
        // zero active post-processing and unchecking a sub-item can never silently re-enable GPU AI.
        AiEnhanceUpscaleItem.IsChecked = enabled && st.ClientEnhanceUpscale;
        AiEnhanceFrameInterpItem.IsChecked = enabled && st.ClientEnhanceFrameInterp != 0;
        AiEnhanceDenoiseItem.IsChecked = enabled && st.ClientEnhanceDenoise > 0;

        int sh = enabled ? Math.Clamp(st.ClientEnhanceSharpen, 0, 100) : 0;
        AiSharpen0Item.IsChecked = sh < 15;
        AiSharpen30Item.IsChecked = sh >= 15 && sh < 45;
        AiSharpen55Item.IsChecked = sh >= 45 && sh < 70;
        AiSharpen85Item.IsChecked = sh >= 70;
    }

    private void ApplyClientVideoEnhanceToNative()
    {
        IntPtr h = Volatile.Read(ref _clientHandle);
        if (h == IntPtr.Zero || _isClosed || _remoteSessionEnded) return;
        var st = App.Engine.SettingsService.Settings;
        int mode = Math.Clamp(st.ClientEnhanceEngine, 0, 2);
        var cfg = mode == 0
            ? new OsmiumVideoEnhanceConfig
            {
                EngineMode = 0,
                UpscaleMode = 0,
                SharpenStrength = 0,
                ClarityBoost = 0,
                DenoiseStrength = 0,
                FrameInterpMode = 0
            }
            : new OsmiumVideoEnhanceConfig
            {
                EngineMode = mode,
                UpscaleMode = st.ClientEnhanceUpscale ? 1 : 0,
                SharpenStrength = Math.Clamp(st.ClientEnhanceSharpen, 0, 100),
                ClarityBoost = Math.Clamp(st.ClientEnhanceClarity, 0, 100),
                DenoiseStrength = Math.Clamp(st.ClientEnhanceDenoise, 0, 100),
                FrameInterpMode = st.ClientEnhanceFrameInterp != 0 ? 1 : 0
            };
        try
        {
            NativeMethods.Osmium_ClientSetVideoEnhance(h, in cfg);
        }
        catch (EntryPointNotFoundException)
        {
        }
    }

    private void AiEnhanceEngine_Click(object sender, RoutedEventArgs e)
    {
        if (_isUpdatingUi) return;
        if (sender is RadioMenuFlyoutItem item && int.TryParse(item.Tag?.ToString(), out int mode))
        {
            var st = App.Engine.SettingsService.Settings;
            st.ClientEnhanceEngine = Math.Clamp(mode, 0, 2);
            _isUpdatingUi = true;
            try { SyncAiEnhanceMenuFromSettings(); } finally { _isUpdatingUi = false; }
            App.Engine.SettingsService.SaveSettings();
            ApplyClientVideoEnhanceToNative();
            UpdateOsdDisplay();
            ShowTopToast(mode switch
            {
                1 => "已开启本地 GPU AI 画质增强（超分 / CAS锐化 / 光流平滑）",
                2 => "已切换为本地 CPU 软件画质增强模式",
                _ => "已彻底关闭本地 AI 画质增强（原生画面直出，零后处理）"
            });
        }
    }

    private void AiEnhanceFeatureToggle_Click(object sender, RoutedEventArgs e)
    {
        if (_isUpdatingUi) return;
        var st = App.Engine.SettingsService.Settings;
        bool turnedOnClickedItem = sender is ToggleMenuFlyoutItem { IsChecked: true };

        if (st.ClientEnhanceEngine == 0 && !turnedOnClickedItem)
        {
            // Never silently re-enable GPU AI when user unchecks a sub-item while AI is Off.
            _isUpdatingUi = true;
            try { SyncAiEnhanceMenuFromSettings(); } finally { _isUpdatingUi = false; }
            return;
        }

        if (st.ClientEnhanceEngine == 0 && turnedOnClickedItem)
        {
            // User explicitly turned a feature ON from Off state: enable GPU engine with only what is checked.
            st.ClientEnhanceEngine = 1;
            st.ClientEnhanceUpscale = AiEnhanceUpscaleItem.IsChecked;
            st.ClientEnhanceFrameInterp = AiEnhanceFrameInterpItem.IsChecked ? 1 : 0;
            st.ClientEnhanceDenoise = AiEnhanceDenoiseItem.IsChecked ? 35 : 0;
            if (!AiEnhanceUpscaleItem.IsChecked && st.ClientEnhanceSharpen > 0 && AiSharpen0Item.IsChecked)
            {
                st.ClientEnhanceSharpen = 0;
                st.ClientEnhanceClarity = 0;
            }
        }
        else
        {
            st.ClientEnhanceUpscale = AiEnhanceUpscaleItem.IsChecked;
            st.ClientEnhanceFrameInterp = AiEnhanceFrameInterpItem.IsChecked ? 1 : 0;
            st.ClientEnhanceDenoise = AiEnhanceDenoiseItem.IsChecked ? 35 : 0;
            if (!st.ClientEnhanceUpscale && st.ClientEnhanceFrameInterp == 0 &&
                st.ClientEnhanceDenoise == 0 && st.ClientEnhanceSharpen == 0 && st.ClientEnhanceClarity == 0)
            {
                st.ClientEnhanceEngine = 0;
            }
        }

        _isUpdatingUi = true;
        try { SyncAiEnhanceMenuFromSettings(); } finally { _isUpdatingUi = false; }
        App.Engine.SettingsService.SaveSettings();
        ApplyClientVideoEnhanceToNative();
        UpdateOsdDisplay();
        ShowTopToast(st.ClientEnhanceEngine == 0
            ? "已彻底关闭本地 AI 画质增强（原生画面直出）"
            : (st.ClientEnhanceFrameInterp != 0
                ? "已启用 2x 光流插帧平滑与 AI 画质增强"
                : "已更新本地 AI 画质增强选项"));
    }

    private void AiEnhanceSharpen_Click(object sender, RoutedEventArgs e)
    {
        if (_isUpdatingUi) return;
        if (sender is RadioMenuFlyoutItem item && int.TryParse(item.Tag?.ToString(), out int val))
        {
            var st = App.Engine.SettingsService.Settings;
            st.ClientEnhanceSharpen = Math.Clamp(val, 0, 100);
            st.ClientEnhanceClarity = val > 0 ? Math.Min(65, val / 2 + 10) : 0;
            if (val > 0 && st.ClientEnhanceEngine == 0)
            {
                st.ClientEnhanceEngine = 1;
            }
            else if (val == 0 && !st.ClientEnhanceUpscale && st.ClientEnhanceFrameInterp == 0 && st.ClientEnhanceDenoise == 0)
            {
                st.ClientEnhanceEngine = 0;
            }
            _isUpdatingUi = true;
            try { SyncAiEnhanceMenuFromSettings(); } finally { _isUpdatingUi = false; }

            App.Engine.SettingsService.SaveSettings();
            ApplyClientVideoEnhanceToNative();
            UpdateOsdDisplay();
            ShowTopToast(val > 0 ? $"已设置智能锐化强度：{val}%" : "已关闭智能锐化");
        }
    }

    private void AiEnhancePreset_Click(object sender, RoutedEventArgs e)
    {
        if (sender is not MenuFlyoutItem item) return;
        string preset = item.Tag?.ToString() ?? string.Empty;
        var st = App.Engine.SettingsService.Settings;
        st.ClientEnhanceEngine = 1;
        switch (preset)
        {
            case "text":
                st.ClientEnhanceUpscale = true;
                st.ClientEnhanceSharpen = 60;
                st.ClientEnhanceClarity = 40;
                st.ClientEnhanceDenoise = 0;
                st.ClientEnhanceFrameInterp = 0;
                ShowTopToast("已应用【文字办公超清】：GPU 超分 + CAS 60% 锐化");
                break;
            case "smooth":
                st.ClientEnhanceUpscale = true;
                st.ClientEnhanceSharpen = 45;
                st.ClientEnhanceClarity = 30;
                st.ClientEnhanceDenoise = 20;
                st.ClientEnhanceFrameInterp = 1;
                ShowTopToast("已应用【影音/游戏丝滑】：GPU 超分 + 2x 光流插帧");
                break;
            case "lowbw":
                st.ClientEnhanceUpscale = true;
                st.ClientEnhanceSharpen = 55;
                st.ClientEnhanceClarity = 45;
                st.ClientEnhanceDenoise = 65;
                st.ClientEnhanceFrameInterp = 1;
                ShowTopToast("已应用【弱网低码率修复】：GPU 智能去噪 + 清晰度 + 2x 补帧");
                break;
        }

        _isUpdatingUi = true;
        try { SyncAiEnhanceMenuFromSettings(); } finally { _isUpdatingUi = false; }
        App.Engine.SettingsService.SaveSettings();
        ApplyClientVideoEnhanceToNative();
        UpdateOsdDisplay();
    }

    private void ApplyOsdVisibilityAndDetailLayout()
    {
        OsdOverlayBorder.Visibility = App.Engine.SettingsService.Settings.ShowPerformanceOverlay
            ? Visibility.Visible
            : Visibility.Collapsed;
        UpdateOsdDisplay();
    }

    private void DisplayTabSwitch_Click(object sender, RoutedEventArgs e)
    {
        if (sender is Button { Tag: int idx })
        {
            SwitchToHostDisplay(idx);
        }
    }

    private void DisplayMenuItem_Click(object sender, RoutedEventArgs e)
    {
        if (sender is RadioMenuFlyoutItem { Tag: int idx })
        {
            SwitchToHostDisplay(idx);
        }
    }

    private void SwitchToHostDisplay(int idx)
    {
        if (_clientHandle == IntPtr.Zero || _isClosed || _remoteSessionEnded) return;
        bool changed = _hostStatus.ActiveDisplayIndex != idx;
        _pendingDisplaySwitchIndex = idx;
        _lastDisplaySwitchTickMs = Environment.TickCount64;
        NativeMethods.Osmium_ClientSwitchDisplay(_clientHandle, idx);
        _hostStatus.ActiveDisplayIndex = idx;
        UpdateTabSelectionStyles();

        if (changed)
        {
            var disp = _renderedTabs.FirstOrDefault(t => t.Index == idx);
            string dispLabel = disp != null
                ? (!string.IsNullOrWhiteSpace(disp.DeviceName)
                    ? $"{idx + 1}. {disp.DeviceName.Trim()}"
                    : $"#{idx + 1}")
                : $"#{idx + 1}";
            ShowTopToast(LocalizationService.Format("Session_SwitchedDisplayFmt", dispLabel));
        }

        DispatcherQueue.TryEnqueue(() =>
        {
            if (!_isClosed)
            {
                VideoInputSurface.Focus(FocusState.Programmatic);
            }
        });
    }

    private void ViewScaleMenuItem_Click(object sender, RoutedEventArgs e)
    {
        if (_isUpdatingUi) return;
        if (sender is RadioMenuFlyoutItem { Tag: ScaleOption opt })
        {
            var s = App.Engine.SettingsService.Settings;
            if (opt.Percent == 100)
            {
                _targetScalePercent = 100;
                _targetCustomWidth = 0;
                _targetCustomHeight = 0;
                s.ClientScalePercent = 100;
                s.TargetWidth = 0;
                s.TargetHeight = 0;
            }
            else if (opt.Percent > 0)
            {
                _targetScalePercent = opt.Percent;
                _targetCustomWidth = opt.TargetW;
                _targetCustomHeight = opt.TargetH;
                s.ClientScalePercent = _targetScalePercent;
                s.TargetWidth = 0;
                s.TargetHeight = 0;
            }
            else
            {
                _targetScalePercent = 100;
                _targetCustomWidth = opt.TargetW;
                _targetCustomHeight = opt.TargetH;
                s.ClientScalePercent = 100;
                s.TargetWidth = opt.TargetW;
                s.TargetHeight = opt.TargetH;
            }

            App.Engine.SettingsService.SaveSettings();
            SendUpdatedVideoParams();
            ShowTopToast(opt.Percent == 100
                ? "已切换为原画分辨率"
                : $"已应用串流分辨率：{opt.Label}");
        }
    }

    private void FpsMenuItem_Click(object sender, RoutedEventArgs e)
    {
        if (_isUpdatingUi) return;
        if (sender is RadioMenuFlyoutItem { Tag: int fps })
        {
            _currentFps = fps;
            App.Engine.SettingsService.Settings.Fps = fps;
            App.Engine.SettingsService.SaveSettings();
            RefreshTargetMouseSamplingHz();
            SendUpdatedVideoParams();
            ShowTopToast($"已应用目标帧率：{fps} FPS");
        }
    }

    private void HdrMenuItem_Click(object sender, RoutedEventArgs e)
    {
        if (_isUpdatingUi) return;
        if (!_hostStatus.HostHdrEnabled)
        {
            _enableHdr = false;
            if (HdrMenuItem.IsChecked)
            {
                _isUpdatingUi = true;
                try
                {
                    HdrMenuItem.IsChecked = false;
                }
                finally
                {
                    _isUpdatingUi = false;
                }
            }

            ShowTopToast(LocalizationService.GetString("Session_HdrRequiresHostHint"));
            return;
        }

        _enableHdr = HdrMenuItem.IsChecked;
        App.Engine.SettingsService.Settings.EnableHdr = _enableHdr;
        App.Engine.SettingsService.SaveSettings();
        SendUpdatedVideoParams();
    }

    private void Yuv444MenuItem_Click(object sender, RoutedEventArgs e)
    {
        if (_isUpdatingUi) return;
        _enableYuv444 = Yuv444MenuItem.IsChecked;
        App.Engine.SettingsService.Settings.EnableYuv444 = _enableYuv444;
        App.Engine.SettingsService.SaveSettings();
        SendUpdatedVideoParams();
    }

    private async void SessionBitrateMenuItem_Click(object sender, RoutedEventArgs e)
    {
        if (_isClosed || _remoteSessionEnded || _clientHandle == IntPtr.Zero ||
            RootSessionGrid.XamlRoot == null) return;

        int maxKbps = GetSessionBitrateLimitKbps();
        var autoBitrate = new CheckBox
        {
            Content = LocalizationService.GetString("Set_AutoBitrate"),
            IsChecked = _autoAdjustBitrate
        };
        var bitrateBox = new NumberBox
        {
            Header = "Mbps",
            Minimum = 0.5,
            Maximum = maxKbps / 1000.0,
            Value = Math.Min(_requestedBitrateKbps, maxKbps) / 1000.0,
            IsEnabled = !_autoAdjustBitrate
        };
        autoBitrate.Checked += (_, _) => bitrateBox.IsEnabled = false;
        autoBitrate.Unchecked += (_, _) => bitrateBox.IsEnabled = true;
        var content = new StackPanel { Spacing = 8 };
        content.Children.Add(autoBitrate);
        content.Children.Add(bitrateBox);
        var dialog = new ContentDialog
        {
            XamlRoot = RootSessionGrid.XamlRoot,
            RequestedTheme = RootSessionGrid.ActualTheme,
            Title = LocalizationService.GetString("Set_BitrateTitle"),
            Content = content,
            PrimaryButtonText = LocalizationService.GetString("Dialog_Ok"),
            CloseButtonText = LocalizationService.GetString("Dialog_Cancel"),
            DefaultButton = ContentDialogButton.Primary
        };

        _openFlyoutCount++;
        ReleaseCursorCapture(manualPause: false);
        ReleaseHeldRemoteInput(includeKeys: false);
        SyncKeyboardHookAndCursorCapture();
        try
        {
            if (await dialog.ShowAsync() != ContentDialogResult.Primary || _isClosed || _remoteSessionEnded) return;
            bool automatic = autoBitrate.IsChecked == true;
            if (!automatic)
            {
                if (!double.IsFinite(bitrateBox.Value)) return;
                _manualBitrateKbps = Math.Clamp((int)Math.Round(bitrateBox.Value * 1000.0), 500, maxKbps);
            }

            _autoAdjustBitrate = automatic;
            var s = App.Engine.SettingsService.Settings;
            s.AutoAdjustBitrate = automatic;
            if (!automatic)
            {
                s.BitrateKbps = _manualBitrateKbps;
            }

            App.Engine.SettingsService.SaveSettings();
            SendUpdatedVideoParams();
        }
        catch (Exception ex)
        {
            App.Engine.Logging.Warn($"Could not show session bitrate settings: {ex.Message}");
        }
        finally
        {
            if (_openFlyoutCount > 0) _openFlyoutCount--;
            if (!_isClosed && !_remoteSessionEnded && _openFlyoutCount == 0)
            {
                VideoInputSurface.Focus(FocusState.Programmatic);
                SyncKeyboardHookAndCursorCapture();
            }
        }
    }

    private void VsyncMenuItem_Click(object sender, RoutedEventArgs e)
    {
        if (_isUpdatingUi || _clientHandle == IntPtr.Zero) return;
        _enableVsync = VsyncMenuItem.IsChecked;
        App.Engine.SettingsService.Settings.EnableVsync = _enableVsync;
        App.Engine.SettingsService.SaveSettings();
        NativeMethods.Osmium_ClientSetVsync(_clientHandle, _enableVsync ? 1 : 0);
    }

    private void MouseModeToolbarButton_Click(object sender, RoutedEventArgs e)
    {
        if (_clientHandle == IntPtr.Zero || _isClosed || _remoteSessionEnded) return;

        if (_isCursorCaptured || _mouseMode == 1)
        {
            // Exit forced game-lock mode back into Smart Auto mode so desktop/menus work normally.
            _mouseMode = 2;
            _userPausedVirtualCapture = _hostStatus.SmartFullscreenEngaged;
            UpdateMouseModeStatusLabel();
            App.Engine.SettingsService.Settings.PreferredMouseMode = RemoteMouseMode.SmartMode;
            App.Engine.SettingsService.SaveSettings();
            NativeMethods.Osmium_ClientSetMouseMode(_clientHandle, 2, 0);
            ReleaseCursorCapture(manualPause: _hostStatus.SmartFullscreenEngaged);
            UpdateLocalVideoCursorVisibility();
            ShowTopToast("已切回智能游戏鼠标（进 3D 游戏自动锁定 · 桌面绝对定位）");
        }
        else
        {
            // One-click force Game Relative Mouse Lock!
            _mouseMode = 1;
            _userPausedVirtualCapture = false;
            UpdateMouseModeStatusLabel();
            App.Engine.SettingsService.Settings.PreferredMouseMode = RemoteMouseMode.VirtualMouse;
            App.Engine.SettingsService.SaveSettings();
            NativeMethods.Osmium_ClientSetMouseMode(_clientHandle, 1, 0);
            DispatcherQueue.TryEnqueue(() =>
            {
                if (!_isClosed)
                {
                    VideoInputSurface.Focus(FocusState.Programmatic);
                    SyncKeyboardHookAndCursorCapture();
                }
            });
        }
    }

    private void MouseModeMenuItem_Click(object sender, RoutedEventArgs e)
    {
        if (_clientHandle == IntPtr.Zero || sender is not RadioMenuFlyoutItem { Tag: string tagStr } ||
            !int.TryParse(tagStr, out int mode))
        {
            return;
        }

        _mouseMode = Math.Clamp(mode, 0, 2);
        _userPausedVirtualCapture = false;
        UpdateMouseModeStatusLabel();

        App.Engine.SettingsService.Settings.PreferredMouseMode = (RemoteMouseMode)_mouseMode;
        App.Engine.SettingsService.SaveSettings();

        NativeMethods.Osmium_ClientSetMouseMode(_clientHandle, _mouseMode, _mouseMode == 0 ? 1 : 0);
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

    private void ReleaseCursorLockItem_Click(object sender, RoutedEventArgs e)
    {
        ReleaseCursorCapture(manualPause: true);
    }

    private void MuteRemoteAudioMenuItem_Click(object sender, RoutedEventArgs e)
    {
        if (_isUpdatingUi || _clientHandle == IntPtr.Zero) return;
        _remoteAudioMuted = MuteRemoteAudioMenuItem.IsChecked;
        NativeMethods.Osmium_ClientSetMute(_clientHandle, _remoteAudioMuted ? 1 : 0);
        App.Engine.SettingsService.Settings.MuteRemoteAudio = _remoteAudioMuted;
        App.Engine.SettingsService.SaveSettings();
    }

    private void MicToolbarButton_Click(object sender, RoutedEventArgs e)
    {
        if (_clientHandle == IntPtr.Zero) return;
        bool nextMic = !_virtualMicEnabled;
        ApplyVirtualAudioSelection(_virtualSpeakerEnabled, nextMic, showMicToast: true);
    }

    private void VirtualAudioMenuItem_Click(object sender, RoutedEventArgs e)
    {
        if (_isUpdatingUi || _clientHandle == IntPtr.Zero) return;
        bool prevMic = _virtualMicEnabled;
        ApplyVirtualAudioSelection(VirtualSpeakerMenuItem.IsChecked, VirtualMicMenuItem.IsChecked,
            showMicToast: VirtualMicMenuItem.IsChecked != prevMic);
    }

    private void ApplyVirtualAudioSelection(bool virtualSpeaker, bool virtualMic, bool showMicToast)
    {
        if (_clientHandle == IntPtr.Zero) return;
        _virtualSpeakerEnabled = virtualSpeaker;
        _virtualMicEnabled = virtualMic;
        _lastVirtualAudioToggleMs = Environment.TickCount64;

        bool prevUp = _isUpdatingUi;
        _isUpdatingUi = true;
        try
        {
            VirtualSpeakerMenuItem.IsChecked = _virtualSpeakerEnabled;
            VirtualMicMenuItem.IsChecked = _virtualMicEnabled;
        }
        finally
        {
            _isUpdatingUi = prevUp;
        }
        bool missingLocalMic = false;
        if (_virtualMicEnabled)
        {
            RefreshLocalMicList();
            if (_localMicDevices.Count == 0)
            {
                missingLocalMic = true;
                ShowTopToast("未检测到本机麦克风，已开启远端虚拟麦克风（插入麦克风后自动收音）");
            }
        }
        UpdateMicToolbarButtonVisual();

        App.Engine.SettingsService.Settings.MuteHostSpeakers = _virtualSpeakerEnabled;
        App.Engine.SettingsService.Settings.EnableVirtualMic = _virtualMicEnabled;
        App.Engine.SettingsService.SaveSettings();

        _lastVirtualAudioToggleMs = Environment.TickCount64;
        NativeMethods.Osmium_ClientSetVirtualAudio(
            _clientHandle,
            _virtualSpeakerEnabled ? 1 : 0,
            _virtualMicEnabled ? 1 : 0,
            string.IsNullOrWhiteSpace(_selectedLocalMicId) ? null : _selectedLocalMicId);

        if (showMicToast && !missingLocalMic)
        {
            string micName = GetActiveLocalMicDisplayName();
            string openMsg = string.IsNullOrWhiteSpace(micName)
                ? "麦克风透传已开启（本机 → 被控端）"
                : $"麦克风透传已开启（{micName} → 被控端）";
            ShowTopToast(_virtualMicEnabled ? openMsg : "麦克风透传已关闭");
        }
    }

    private void LocalMicMenuItem_Click(object sender, RoutedEventArgs e)
    {
        if (_isUpdatingUi) return;
        if (sender is RadioMenuFlyoutItem { Tag: string id })
        {
            _selectedLocalMicId = id;
            App.Engine.SettingsService.Settings.PreferredLocalMicDeviceId = id;
            App.Engine.SettingsService.SaveSettings();
            UpdateMicToolbarButtonVisual();

            if (_virtualMicEnabled && _clientHandle != IntPtr.Zero)
            {
                _lastVirtualAudioToggleMs = Environment.TickCount64;
                NativeMethods.Osmium_ClientSetVirtualAudio(
                    _clientHandle,
                    _virtualSpeakerEnabled ? 1 : 0,
                    1,
                    id);
                string micName = GetActiveLocalMicDisplayName();
                if (!string.IsNullOrWhiteSpace(micName))
                {
                    ShowTopToast($"已切换麦克风输入：{micName}");
                }
            }
        }
    }

    private void SyncPrivacyScreenMenu()
    {
        PrivacyScreenMenuItem.Visibility = _hostStatus.AllowPrivacyScreen ? Visibility.Visible : Visibility.Collapsed;
        PrivacyScreenMenuItem.IsEnabled = !_hostStatus.ScreenLocked || _hostStatus.PrivacyScreenActive;
        PrivacyScreenMenuItem.Text = LocalizationService.GetString(_hostStatus.PrivacyScreenActive
            ? "Session_DisablePrivacyScreen"
            : "Session_EnablePrivacyScreen");
    }

    private void PrivacyScreenMenuItem_Click(object sender, RoutedEventArgs e)
    {
        if (_clientHandle == IntPtr.Zero || !_hostStatus.AllowPrivacyScreen || !PrivacyScreenMenuItem.IsEnabled) return;
        bool wantActive = !_hostStatus.PrivacyScreenActive;
        NativeMethods.Osmium_ClientSendSystemAction(_clientHandle, wantActive ? 6 : 7);
        App.Engine.SettingsService.Settings.ClientAutoPrivacyScreen = wantActive;
        App.Engine.SettingsService.SaveSettings();
    }

    private void LockHostNow_Click(object sender, RoutedEventArgs e)
    {
        if (_clientHandle == IntPtr.Zero || _remoteSessionEnded) return;
        NativeMethods.Osmium_ClientSendSystemAction(_clientHandle, 3); // SystemActionId::LockWorkstation
        ShowTopToast("已向被控电脑发送锁屏指令（进入 Windows 密码锁屏，不休眠）");
    }

    private async void DisconnectAndLockBtn_Click(object sender, RoutedEventArgs e)
    {
        if (_isClosed) return;
        if (_clientHandle != IntPtr.Zero && !_remoteSessionEnded)
        {
            ShowTopToast("正在安全锁定被控电脑并断开远程连接...");
            if (_hostStatus.VirtualDisplayActive)
            {
                var (reqW, reqH, reqDpi, reqOrient) = ResolveDesiredVirtualDisplayParams();
                SendVirtualDisplayRequest(false, reqW, reqH, reqDpi, reqOrient);
                await Task.Delay(450);
            }
            if (_clientHandle != IntPtr.Zero && !_isClosed)
            {
                NativeMethods.Osmium_ClientSendSystemAction(_clientHandle, 3); // SystemActionId::LockWorkstation
                await Task.Delay(180);
            }
        }
        if (!_isClosed)
        {
            Close();
        }
    }

    private void SendCtrlAltDel_Click(object sender, RoutedEventArgs e)
    {
        if (_clientHandle != IntPtr.Zero)
        {
            NativeMethods.Osmium_ClientSendSystemAction(_clientHandle, 1);
        }
    }

    private void OpenTaskManager_Click(object sender, RoutedEventArgs e)
    {
        if (_clientHandle != IntPtr.Zero)
        {
            NativeMethods.Osmium_ClientSendSystemAction(_clientHandle, 2);
        }
    }

    private void RemoteInstallDrivers_Click(object sender, RoutedEventArgs e)
    {
        if (_clientHandle == IntPtr.Zero) return;
        NativeMethods.Osmium_ClientSendSystemAction(_clientHandle, 4);
        ShowTopToast(LocalizationService.GetString("Session_ToastDriverInstallSent"));
    }

    private void RemoteUninstallDrivers_Click(object sender, RoutedEventArgs e)
    {
        if (_clientHandle == IntPtr.Zero) return;
        NativeMethods.Osmium_ClientSendSystemAction(_clientHandle, 5);
        ShowTopToast(LocalizationService.GetString("Session_ToastDriverUninstallSent"));
    }

    private void OsdToggleMenuItem_Click(object sender, RoutedEventArgs e)
    {
        if (_isUpdatingUi) return;
        var s = App.Engine.SettingsService.Settings;
        s.ShowPerformanceOverlay = OsdToggleMenuItem.IsChecked;
        App.Engine.SettingsService.SaveSettings();
        ApplyOsdVisibilityAndDetailLayout();
    }

    private void OsdDetailMenuItem_Click(object sender, RoutedEventArgs e)
    {
        if (_isUpdatingUi) return;
        if (sender is RadioMenuFlyoutItem { Tag: string tagStr } &&
            int.TryParse(tagStr, out int level))
        {
            var detail = (OsdDetailLevel)Math.Clamp(level, 0, 2);
            App.Engine.SettingsService.Settings.OsdDetailLevel = detail;
            App.Engine.SettingsService.SaveSettings();
            ApplyOsdVisibilityAndDetailLayout();
        }
    }

    private async void ViewDebugInfo_Click(object sender, RoutedEventArgs e)
    {
        if (_isClosed || _isDebugDialogOpen || RootSessionGrid.XamlRoot == null) return;
        _isDebugDialogOpen = true;
        _openFlyoutCount++;
        ReleaseCursorCapture(manualPause: false);
        ReleaseHeldRemoteInput(includeKeys: false);
        SyncKeyboardHookAndCursorCapture();
        try
        {
            var textBlock = new TextBlock
            {
                Text = BuildDebugSnapshotText(),
                FontFamily = new FontFamily("Consolas"),
                FontSize = 12,
                IsTextSelectionEnabled = true,
                TextWrapping = TextWrapping.Wrap
            };
            var scroll = new ScrollViewer
            {
                MaxHeight = 380,
                VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
                Content = textBlock
            };
            var dlg = new ContentDialog
            {
                XamlRoot = RootSessionGrid.XamlRoot,
                RequestedTheme = RootSessionGrid.ActualTheme,
                Title = LocalizationService.GetString("Session_DebugInfoTitle"),
                Content = scroll,
                PrimaryButtonText = LocalizationService.GetString("Session_CopyDebugInfo"),
                CloseButtonText = LocalizationService.GetString("Dialog_Ok"),
                DefaultButton = ContentDialogButton.Close
            };

            var result = await dlg.ShowAsync();
            if (result == ContentDialogResult.Primary)
            {
                CopyDebugInfo_Click(sender, e);
            }
        }
        catch
        {
        }
        finally
        {
            _isDebugDialogOpen = false;
            if (_openFlyoutCount > 0) _openFlyoutCount--;
            if (!_isClosed && _openFlyoutCount == 0)
            {
                VideoInputSurface.Focus(FocusState.Programmatic);
                SyncKeyboardHookAndCursorCapture();
            }
        }
    }

    private void CopyDebugInfo_Click(object sender, RoutedEventArgs e)
    {
        var dp = new DataPackage();
        dp.SetText(BuildDebugSnapshotText());
        Clipboard.SetContent(dp);
        ShowTopToast(LocalizationService.GetString("Session_ToastDebugCopied"));
    }

    private void FullscreenBtn_Click(object sender, RoutedEventArgs e)
    {
        bool next = !_isFullscreen;
        SetFullscreenState(next);
        App.Engine.SettingsService.Settings.WindowMode = next ? StreamWindowMode.Fullscreen : StreamWindowMode.Windowed;
        App.Engine.SettingsService.SaveSettings();
    }

    private void SetFullscreenState(bool fullscreen)
    {
        if (_appWindow == null || _isFullscreen == fullscreen) return;
        _isFullscreen = fullscreen;
        FullscreenMenuItem.Text =
            LocalizationService.GetString(fullscreen ? "Session_FullscreenExit" : "Session_FullscreenEnter");

        if (fullscreen)
        {
            SetTitleBar(null);
            _appWindow.SetPresenter(AppWindowPresenterKind.FullScreen);
            TopBarRow.Height = new GridLength(0);
            Grid.SetRow(AppTitleBar, 1);
            AppTitleBar.VerticalAlignment = VerticalAlignment.Top;
            AppTitleBar.Padding = new Thickness(12, 0, 12, 0);
            AppTitleBar.Visibility = Visibility.Collapsed;
            // Fullscreen top-edge reveal is evaluated directly on physical screen y <= top+1px
            // with dwell timing so zero invisible top Border ever blocks clicks on remote tabs/buttons.
            FullscreenTopHoverTrigger.Visibility = Visibility.Collapsed;
            FullscreenTopHoverTrigger.IsHitTestVisible = false;
            _fullscreenBarRevealTimer?.Stop();
            CloseMouseSensitivityPopover();
        }
        else
        {
            FullscreenTopHoverTrigger.Visibility = Visibility.Collapsed;
            FullscreenTopHoverTrigger.IsHitTestVisible = false;
            _fullscreenBarRevealTimer?.Stop();
            _fullscreenBarHideTimer.Stop();
            CloseMouseSensitivityPopover();
            _appWindow.SetPresenter(AppWindowPresenterKind.Overlapped);
            TopBarRow.Height = new GridLength(46);
            Grid.SetRow(AppTitleBar, 0);
            AppTitleBar.VerticalAlignment = VerticalAlignment.Stretch;
            AppTitleBar.Visibility = Visibility.Visible;
            SetTitleBar(AppTitleBar);
        }

        ApplyTitleBarChromeTheme();
        UpdateTabSelectionStyles();
        UpdateTitleBarCaptionMetrics();
        SyncKeyboardHookAndCursorCapture();
        DispatcherQueue.TryEnqueue(() =>
        {
            UpdateTitleBarCaptionMetrics();
            UpdateTitleBarPassthroughRegions();
            UpdateCachedVideoSurfaceBounds();
        });
    }

    private void FullscreenTopHoverTrigger_PointerEntered(object sender, PointerRoutedEventArgs e)
    {
        if (!_isFullscreen) return;
        _pointerInTopBar = true;
        _pointerInVideoSurface = false;
        UpdateLocalVideoCursorVisibility();
        _fullscreenBarHideTimer.Stop();
        AppTitleBar.Visibility = Visibility.Visible;
        UpdateTitleBarPassthroughRegions();
    }

    private void AppTitleBar_PointerEntered(object sender, PointerRoutedEventArgs e)
    {
        _pointerInTopBar = true;
        _pointerInVideoSurface = false;
        UpdateLocalVideoCursorVisibility();
        _fullscreenBarHideTimer.Stop();
    }

    private void AppTitleBar_PointerExited(object sender, PointerRoutedEventArgs e)
    {
        _pointerInTopBar = false;
        UpdateLocalVideoCursorVisibility();
        if (_isFullscreen && _openFlyoutCount == 0 && !_pointerInMousePopover && !_mousePopoverOpen)
        {
            _fullscreenBarHideTimer.Stop();
            _fullscreenBarHideTimer.Start();
        }
    }

    private void SettingsFlyout_Opened(object? sender, object e)
    {
        _openFlyoutCount++;
        ReleaseCursorCapture(manualPause: false);
        ReleaseHeldRemoteInput(includeKeys: false);
        SyncKeyboardHookAndCursorCapture();
    }

    private void SessionMenuFlyout_Opened(object? sender, object e)
    {
        SettingsFlyout_Opened(sender, e);
        RefreshLocalMicList();
        RebuildDisplayMenuItems();
        UpdateTransferStatusHintUi();
    }

    private void SettingsFlyout_Closed(object? sender, object e)
    {
        if (_openFlyoutCount > 0) _openFlyoutCount--;
        if (_openFlyoutCount == 0)
        {
            if (IsSessionWindowForeground(out IntPtr fg) && fg == _hwnd)
            {
                _isWindowFocused = true;
            }
            else if (IsWindowMinimizedOrHidden())
            {
                _isWindowFocused = false;
            }

            if (_isFullscreen && !_pointerInTopBar)
            {
                _fullscreenBarHideTimer.Start();
            }

            if (_isWindowFocused && !IsWindowMinimizedOrHidden())
            {
                VideoInputSurface.Focus(FocusState.Programmatic);
            }

            SyncKeyboardHookAndCursorCapture();
        }
    }

    private void DisconnectBtn_Click(object sender, RoutedEventArgs e)
    {
        Close();
    }
}