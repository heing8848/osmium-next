namespace Osmium.Core.Models;

/// <summary>
/// Pure, unit-testable policy for fullscreen top-bar edge reveal and 2D/3D mouse sensitivity scaling.
/// </summary>
public static class RemoteSessionInputPolicy
{
    // Fullscreen top bar reveal strictly requires touching the very top pixel edge of the monitor
    // (0..1 physical px) and dwelling briefly, preventing false triggers on remote window buttons/tabs.
    public const int FullscreenTopEdgeTriggerPx = 1;
    public const int FullscreenTopEdgeCancelPx = 3;
    public const int FullscreenTopBarRevealDwellMs = 180;
    public const int FullscreenTopBarAutoHideMs = 550;

    public const double MinMouseSensitivity = 0.2;
    public const double MaxMouseSensitivity = 3.0;
    public const double DefaultMouseSensitivity = 1.0;
    public const double NativeUnityEpsilon = 0.005;

    // Strictly above Windows' default 500ms double-click threshold so stale-bit recovery on a
    // fresh PointerPressed can never synthesize UP + DOWN inside Explorer's WM_LBUTTONDBLCLK window.
    public const long StaleButtonDownRecoveryMinAgeMs = 550;

    // Grace period after PointerPressed before PointerMoved reconciliation may release a mouse button,
    // guarding against stale queued PointerMoved frames right after button-down.
    public const long MoveReconcileMinAgeMs = 40;

    public enum PointerInputKind
    {
        Mouse = 0,
        Touch = 1,
        Pen = 2
    }

    public readonly record struct ButtonDownDecision(bool EmitSyntheticUpFirst, bool EmitDown);

    public static ButtonDownDecision EvaluateXamlButtonDown(
        bool isCursorCaptured,
        bool alreadyHeldInXamlMask,
        bool isFreshPointerPressed,
        long elapsedSinceLastDownMs)
    {
        if (!alreadyHeldInXamlMask)
        {
            return new ButtonDownDecision(EmitSyntheticUpFirst: false, EmitDown: true);
        }

        // Duplicate PointerMoved(LeftButtonPressed), Win32 DBLCLK, or any press inside the
        // double-click window must NEVER synthesize UP + DOWN (which turns 1 click or 1 long-press
        // into WM_LBUTTONDBLCLK and opens folders instead of selecting/dragging).
        if (isCursorCaptured || !isFreshPointerPressed || elapsedSinceLastDownMs < StaleButtonDownRecoveryMinAgeMs)
        {
            return new ButtonDownDecision(EmitSyntheticUpFirst: false, EmitDown: false);
        }

        return new ButtonDownDecision(EmitSyntheticUpFirst: true, EmitDown: true);
    }

    public static int ComputeButtonsToReconcileOnMove(
        int xamlHeldMask,
        PointerInputKind deviceKind,
        uint pointerId,
        uint? activePointerId,
        bool isInContact,
        int xamlPropsPressedMask,
        int win32PhysicalHeldMask,
        long nowMs,
        ReadOnlySpan<long> lastDownTickMs,
        bool requirePhysicalUpForMouse = true)
    {
        if (xamlHeldMask == 0) return 0;
        if (activePointerId.HasValue && pointerId != activePointerId.Value) return 0;

        if (deviceKind != PointerInputKind.Mouse)
        {
            // WinUI 3 Touch/Pen reports IsLeftButtonPressed == false while dragging;
            // only release when contact actually lifted.
            return isInContact ? 0 : xamlHeldMask;
        }

        int releaseMask = 0;
        for (int btn = 1; btn <= 5; btn++)
        {
            int bit = 1 << (btn - 1);
            if ((xamlHeldMask & bit) == 0) continue;
            if ((xamlPropsPressedMask & bit) != 0) continue;
            if (requirePhysicalUpForMouse && (win32PhysicalHeldMask & bit) != 0) continue;
            long downTs = btn < lastDownTickMs.Length ? lastDownTickMs[btn] : 0;
            if (downTs > 0 && nowMs >= downTs && (nowMs - downTs) < MoveReconcileMinAgeMs) continue;
            releaseMask |= bit;
        }
        return releaseMask;
    }

    public static int ComputeButtonsToReleaseOnCaptureLost(
        int heldMask,
        bool isCursorCaptured,
        PointerInputKind deviceKind,
        uint pointerId,
        uint? activePointerId,
        int win32PhysicalHeldMask)
    {
        if (heldMask == 0) return 0;
        if (activePointerId.HasValue && pointerId != activePointerId.Value) return 0;

        // In uncaptured desktop mode, global WM_INPUT (RIDEV_INPUTSINK) guarantees delivery of
        // physical mouse button releases even after XAML loses capture, so keep still-held drags alive.
        if (!isCursorCaptured && deviceKind == PointerInputKind.Mouse)
        {
            return heldMask & ~win32PhysicalHeldMask;
        }
        return heldMask;
    }

    public static byte MapRawPhysicalMouseButton(byte physicalBtn, bool buttonsSwapped, bool isCursorCaptured)
    {
        if (isCursorCaptured || !buttonsSwapped) return physicalBtn;
        return physicalBtn switch
        {
            1 => 3,
            3 => 1,
            _ => physicalBtn
        };
    }

    public static int MapLogicalButtonToVirtualKey(byte logicalBtn, bool buttonsSwapped) => logicalBtn switch
    {
        1 => buttonsSwapped ? 0x02 : 0x01,
        2 => 0x04,
        3 => buttonsSwapped ? 0x01 : 0x02,
        4 => 0x05,
        5 => 0x06,
        _ => 0
    };

    public static double ClampSensitivity(double value)
    {
        if (double.IsNaN(value) || double.IsInfinity(value))
        {
            return DefaultMouseSensitivity;
        }
        return Math.Round(Math.Clamp(value, MinMouseSensitivity, MaxMouseSensitivity), 2);
    }

    public static bool IsDesktopScalingActive(double desktopSensitivity)
        => Math.Abs(ClampSensitivity(desktopSensitivity) - 1.0) >= NativeUnityEpsilon;

    public static bool ShouldStartFullscreenTopBarReveal(
        int cursorScreenY,
        int windowTopPx,
        bool isFullscreen,
        bool isWindowFocused,
        bool isCursorCaptured,
        bool anyMouseButtonHeld,
        bool barAlreadyVisible)
    {
        if (!isFullscreen || !isWindowFocused || isCursorCaptured || anyMouseButtonHeld || barAlreadyVisible)
        {
            return false;
        }
        return cursorScreenY <= windowTopPx + FullscreenTopEdgeTriggerPx;
    }

    public static bool ShouldCancelFullscreenTopBarReveal(
        int cursorScreenY,
        int windowTopPx,
        bool isFullscreen,
        bool isWindowFocused,
        bool isCursorCaptured,
        bool anyMouseButtonHeld)
    {
        if (!isFullscreen || !isWindowFocused || isCursorCaptured || anyMouseButtonHeld)
        {
            return true;
        }
        return cursorScreenY > windowTopPx + FullscreenTopEdgeCancelPx;
    }

    public static (double ScaledDx, double ScaledDy) ScaleRelative3DDelta(
        double rawDx,
        double rawDy,
        double sensitivity3D)
    {
        double sens = ClampSensitivity(sensitivity3D);
        return (rawDx * sens, rawDy * sens);
    }

    public readonly record struct DesktopScaledMoveResult(
        float NormX,
        float NormY,
        bool EscapedLeft,
        bool EscapedRight,
        bool EscapedTop,
        bool EscapedBottom)
    {
        public bool EscapedAnyEdge => EscapedLeft || EscapedRight || EscapedTop || EscapedBottom;
    }

    public static DesktopScaledMoveResult IntegrateDesktopScaledMove(
        float currentNormX,
        float currentNormY,
        double rawDx,
        double rawDy,
        double desktopSensitivity,
        double viewportWidthPx,
        double viewportHeightPx)
    {
        double sens = ClampSensitivity(desktopSensitivity);
        double w = Math.Max(1.0, viewportWidthPx);
        double h = Math.Max(1.0, viewportHeightPx);

        double unclampedX = Math.Clamp(currentNormX, 0f, 1f) + (rawDx * sens) / w;
        double unclampedY = Math.Clamp(currentNormY, 0f, 1f) + (rawDy * sens) / h;

        bool escLeft = unclampedX < 0.0 && rawDx < 0.0;
        bool escRight = unclampedX > 1.0 && rawDx > 0.0;
        bool escTop = unclampedY < 0.0 && rawDy < 0.0;
        bool escBottom = unclampedY > 1.0 && rawDy > 0.0;

        return new DesktopScaledMoveResult(
            NormX: Math.Clamp((float)unclampedX, 0f, 1f),
            NormY: Math.Clamp((float)unclampedY, 0f, 1f),
            EscapedLeft: escLeft,
            EscapedRight: escRight,
            EscapedTop: escTop,
            EscapedBottom: escBottom);
    }

    public static bool ShouldPreferPinForAuthPrompt(
        string? authPromptKind,
        bool screenLocked,
        bool lockScreenPrefersPin)
    {
        if (string.Equals(authPromptKind, "credential_ui", StringComparison.OrdinalIgnoreCase))
        {
            return true;
        }
        bool isUac = string.Equals(authPromptKind, "uac", StringComparison.OrdinalIgnoreCase);
        bool isLock = screenLocked || string.Equals(authPromptKind, "lock_screen", StringComparison.OrdinalIgnoreCase);
        return (isLock || isUac) && lockScreenPrefersPin;
    }

    public static (string? Secret, bool UsedPin) ResolveWindowsCredentialForPrompt(
        string? windowsPassword,
        string? windowsHelloPin,
        string? authPromptKind,
        bool screenLocked,
        bool lockScreenPrefersPin)
    {
        bool hasPwd = !string.IsNullOrEmpty(windowsPassword);
        bool hasPin = !string.IsNullOrEmpty(windowsHelloPin);
        bool preferPin = ShouldPreferPinForAuthPrompt(authPromptKind, screenLocked, lockScreenPrefersPin);
        if (preferPin)
        {
            return hasPin ? (windowsHelloPin, true) : (windowsPassword, false);
        }
        return hasPwd ? (windowsPassword, false) : (windowsHelloPin, true);
    }
}
