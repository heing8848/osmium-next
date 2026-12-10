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
}
