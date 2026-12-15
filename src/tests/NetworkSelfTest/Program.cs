using System.Net;
using System.Net.Sockets;
using Osmium.Core.Models;
using Osmium.Core.Network;

var window = new RelaySendWindow();
int initial = window.Available;
window.Sent(initial);
Check(window.Available == 0 && window.InFlight == initial);
Check(!window.Acknowledge(initial + 1, 100));
Check(window.Acknowledge(1024, 100));
Check(!window.Acknowledge(1024, 150));
Check(window.Available == 1024);
Check(window.Acknowledge(initial / 2, 1100));
Check(window.Available == 0);
Check(window.Acknowledge(initial, 1200));
Check(window.Available == 48 * 1024 && window.InFlight == 0);

using var listener = new TcpListener(IPAddress.Loopback, 0);
listener.Start();
using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(5));
using var socket = await StaggeredTcpConnect.ConnectAsync(
    [IPAddress.Parse("127.0.0.2"), IPAddress.Loopback], ((IPEndPoint)listener.LocalEndpoint).Port,
    () => new Socket(AddressFamily.InterNetwork, SocketType.Stream, ProtocolType.Tcp), timeout.Token);
Check(((IPEndPoint)socket.RemoteEndPoint!).Address.Equals(IPAddress.Loopback));
Console.WriteLine("Relay send window and connection fallback passed.");

// next-2.21: Strict fullscreen top-edge bar reveal policy (no false pops on window tabs/buttons!)
Check(RemoteSessionInputPolicy.ShouldStartFullscreenTopBarReveal(
    cursorScreenY: 0, windowTopPx: 0, isFullscreen: true, isWindowFocused: true,
    isCursorCaptured: false, anyMouseButtonHeld: false, barAlreadyVisible: false));
Check(RemoteSessionInputPolicy.ShouldStartFullscreenTopBarReveal(
    cursorScreenY: 1, windowTopPx: 0, isFullscreen: true, isWindowFocused: true,
    isCursorCaptured: false, anyMouseButtonHeld: false, barAlreadyVisible: false));
Check(!RemoteSessionInputPolicy.ShouldStartFullscreenTopBarReveal(
    cursorScreenY: 2, windowTopPx: 0, isFullscreen: true, isWindowFocused: true,
    isCursorCaptured: false, anyMouseButtonHeld: false, barAlreadyVisible: false));
Check(!RemoteSessionInputPolicy.ShouldStartFullscreenTopBarReveal(
    cursorScreenY: 6, windowTopPx: 0, isFullscreen: true, isWindowFocused: true,
    isCursorCaptured: false, anyMouseButtonHeld: false, barAlreadyVisible: false));
Check(!RemoteSessionInputPolicy.ShouldStartFullscreenTopBarReveal(
    cursorScreenY: 0, windowTopPx: 0, isFullscreen: true, isWindowFocused: true,
    isCursorCaptured: false, anyMouseButtonHeld: true, barAlreadyVisible: false));
Check(!RemoteSessionInputPolicy.ShouldStartFullscreenTopBarReveal(
    cursorScreenY: 0, windowTopPx: 0, isFullscreen: true, isWindowFocused: true,
    isCursorCaptured: true, anyMouseButtonHeld: false, barAlreadyVisible: false));
Check(RemoteSessionInputPolicy.ShouldCancelFullscreenTopBarReveal(
    cursorScreenY: 4, windowTopPx: 0, isFullscreen: true, isWindowFocused: true,
    isCursorCaptured: false, anyMouseButtonHeld: false));
Check(!RemoteSessionInputPolicy.ShouldCancelFullscreenTopBarReveal(
    cursorScreenY: 1, windowTopPx: 0, isFullscreen: true, isWindowFocused: true,
    isCursorCaptured: false, anyMouseButtonHeld: false));

// next-2.21: Desktop (2D) & 3D mouse sensitivity clamping, scaling, and trap-free edge escape
Check(Math.Abs(RemoteSessionInputPolicy.ClampSensitivity(double.NaN) - 1.0) < 1e-6);
Check(Math.Abs(RemoteSessionInputPolicy.ClampSensitivity(0.01) - 0.2) < 1e-6);
Check(Math.Abs(RemoteSessionInputPolicy.ClampSensitivity(9.9) - 3.0) < 1e-6);
Check(!RemoteSessionInputPolicy.IsDesktopScalingActive(1.0));
Check(RemoteSessionInputPolicy.IsDesktopScalingActive(1.5));
Check(RemoteSessionInputPolicy.IsDesktopScalingActive(0.5));

var (s3x, s3y) = RemoteSessionInputPolicy.ScaleRelative3DDelta(10.0, -4.0, 1.75);
Check(Math.Abs(s3x - 17.5) < 1e-6 && Math.Abs(s3y - (-7.0)) < 1e-6);

var mvIn = RemoteSessionInputPolicy.IntegrateDesktopScaledMove(0.5f, 0.5f, 100.0, -50.0, 2.0, 2000.0, 1000.0);
Check(Math.Abs(mvIn.NormX - 0.6f) < 1e-5f && Math.Abs(mvIn.NormY - 0.4f) < 1e-5f && !mvIn.EscapedAnyEdge);

var mvTop = RemoteSessionInputPolicy.IntegrateDesktopScaledMove(0.5f, 0.01f, 0.0, -40.0, 1.5, 2000.0, 1000.0);
Check(mvTop.NormY == 0f && mvTop.EscapedTop && mvTop.EscapedAnyEdge);

var mvRight = RemoteSessionInputPolicy.IntegrateDesktopScaledMove(0.99f, 0.5f, 60.0, 0.0, 0.5, 2000.0, 1000.0);
Check(mvRight.NormX == 1f && mvRight.EscapedRight && mvRight.EscapedAnyEdge);

Console.WriteLine("Fullscreen top-edge reveal policy and 2D/3D mouse sensitivity scaling passed.");

// next-2.30: Desktop mouse click/long-press/drag state machine invariants (never synthesize double-click or drop drag)
{
    // 1) Fresh click when unheld emits strictly 1 DOWN, zero synthetic UP
    var fresh = RemoteSessionInputPolicy.EvaluateXamlButtonDown(
        isCursorCaptured: false, alreadyHeldInXamlMask: false, isFreshPointerPressed: true, elapsedSinceLastDownMs: 0);
    Check(!fresh.EmitSyntheticUpFirst && fresh.EmitDown);

    // 2) Duplicate PointerMoved(LeftButtonPressed) while already held MUST NEVER emit UP + DOWN (double-click!)
    var dupMove = RemoteSessionInputPolicy.EvaluateXamlButtonDown(
        isCursorCaptured: false, alreadyHeldInXamlMask: true, isFreshPointerPressed: false, elapsedSinceLastDownMs: 12);
    Check(!dupMove.EmitSyntheticUpFirst && !dupMove.EmitDown);

    // 3) Duplicate PointerPressed inside Windows 500ms double-click window MUST NEVER emit UP + DOWN
    var dupFastPress = RemoteSessionInputPolicy.EvaluateXamlButtonDown(
        isCursorCaptured: false, alreadyHeldInXamlMask: true, isFreshPointerPressed: true, elapsedSinceLastDownMs: 120);
    Check(!dupFastPress.EmitSyntheticUpFirst && !dupFastPress.EmitDown);

    // 4) Genuine orphaned stale bit recovery ONLY allowed on fresh PointerPressed after >= 550ms
    var staleRecover = RemoteSessionInputPolicy.EvaluateXamlButtonDown(
        isCursorCaptured: false, alreadyHeldInXamlMask: true, isFreshPointerPressed: true, elapsedSinceLastDownMs: 600);
    Check(staleRecover.EmitSyntheticUpFirst && staleRecover.EmitDown);

    // 5) Touch/Pen dragging reports IsLeftButtonPressed=false while IsInContact=true -> MUST NOT drop drag!
    long[] downTicks = [0, 1000, 0, 0, 0, 0];
    int touchDragRel = RemoteSessionInputPolicy.ComputeButtonsToReconcileOnMove(
        xamlHeldMask: 1, deviceKind: RemoteSessionInputPolicy.PointerInputKind.Touch,
        pointerId: 7, activePointerId: 7, isInContact: true,
        xamlPropsPressedMask: 0, win32PhysicalHeldMask: 0, nowMs: 1200, lastDownTickMs: downTicks);
    Check(touchDragRel == 0);

    int penDragRel = RemoteSessionInputPolicy.ComputeButtonsToReconcileOnMove(
        xamlHeldMask: 1, deviceKind: RemoteSessionInputPolicy.PointerInputKind.Pen,
        pointerId: 8, activePointerId: 8, isInContact: true,
        xamlPropsPressedMask: 0, win32PhysicalHeldMask: 0, nowMs: 1200, lastDownTickMs: downTicks);
    Check(penDragRel == 0);

    int touchLiftRel = RemoteSessionInputPolicy.ComputeButtonsToReconcileOnMove(
        xamlHeldMask: 1, deviceKind: RemoteSessionInputPolicy.PointerInputKind.Touch,
        pointerId: 7, activePointerId: 7, isInContact: false,
        xamlPropsPressedMask: 0, win32PhysicalHeldMask: 0, nowMs: 1200, lastDownTickMs: downTicks);
    Check(touchLiftRel == 1);

    // 6) Secondary/hover/palm pointer during active mouse drag MUST NOT drop drag!
    int secondaryPtrRel = RemoteSessionInputPolicy.ComputeButtonsToReconcileOnMove(
        xamlHeldMask: 1, deviceKind: RemoteSessionInputPolicy.PointerInputKind.Mouse,
        pointerId: 99, activePointerId: 1, isInContact: false,
        xamlPropsPressedMask: 0, win32PhysicalHeldMask: 0, nowMs: 1200, lastDownTickMs: downTicks);
    Check(secondaryPtrRel == 0);

    // 7) Mouse drag with stale XAML IsLeftButtonPressed=false while physical Win32 LMB is still down -> MUST NOT drop!
    int staleXamlWhilePhysDown = RemoteSessionInputPolicy.ComputeButtonsToReconcileOnMove(
        xamlHeldMask: 1, deviceKind: RemoteSessionInputPolicy.PointerInputKind.Mouse,
        pointerId: 1, activePointerId: 1, isInContact: true,
        xamlPropsPressedMask: 0, win32PhysicalHeldMask: 1, nowMs: 1200, lastDownTickMs: downTicks);
    Check(staleXamlWhilePhysDown == 0);

    // 8) Mouse move within 40ms grace window after press -> MUST NOT prematurely release!
    int graceRel = RemoteSessionInputPolicy.ComputeButtonsToReconcileOnMove(
        xamlHeldMask: 1, deviceKind: RemoteSessionInputPolicy.PointerInputKind.Mouse,
        pointerId: 1, activePointerId: 1, isInContact: true,
        xamlPropsPressedMask: 0, win32PhysicalHeldMask: 0, nowMs: 1020, lastDownTickMs: downTicks);
    Check(graceRel == 0);

    // 9) Mouse genuinely released (both XAML and Win32 physical up, past grace window) -> releases cleanly!
    int realMouseUpRel = RemoteSessionInputPolicy.ComputeButtonsToReconcileOnMove(
        xamlHeldMask: 1, deviceKind: RemoteSessionInputPolicy.PointerInputKind.Mouse,
        pointerId: 1, activePointerId: 1, isInContact: false,
        xamlPropsPressedMask: 0, win32PhysicalHeldMask: 0, nowMs: 1060, lastDownTickMs: downTicks);
    Check(realMouseUpRel == 1);

    // 10) PointerCaptureLost during mouse drag while physical button still held -> MUST keep drag alive!
    int capLostStillDown = RemoteSessionInputPolicy.ComputeButtonsToReleaseOnCaptureLost(
        heldMask: 1, isCursorCaptured: false, deviceKind: RemoteSessionInputPolicy.PointerInputKind.Mouse,
        pointerId: 1, activePointerId: 1, win32PhysicalHeldMask: 1);
    Check(capLostStillDown == 0);

    // 11) PointerCaptureLost after physical release -> releases cleanly!
    int capLostPhysUp = RemoteSessionInputPolicy.ComputeButtonsToReleaseOnCaptureLost(
        heldMask: 1, isCursorCaptured: false, deviceKind: RemoteSessionInputPolicy.PointerInputKind.Mouse,
        pointerId: 1, activePointerId: 1, win32PhysicalHeldMask: 0);
    Check(capLostPhysUp == 1);

    // 12) Left-handed (SM_SWAPBUTTON) mapping
    Check(RemoteSessionInputPolicy.MapRawPhysicalMouseButton(1, buttonsSwapped: true, isCursorCaptured: false) == 3);
    Check(RemoteSessionInputPolicy.MapRawPhysicalMouseButton(3, buttonsSwapped: true, isCursorCaptured: false) == 1);
    Check(RemoteSessionInputPolicy.MapRawPhysicalMouseButton(1, buttonsSwapped: true, isCursorCaptured: true) == 1);
    Check(RemoteSessionInputPolicy.MapLogicalButtonToVirtualKey(1, buttonsSwapped: true) == 0x02);
    Check(RemoteSessionInputPolicy.MapLogicalButtonToVirtualKey(3, buttonsSwapped: true) == 0x01);
}
Console.WriteLine("next-2.30 desktop click/drag/capture-loss state machine policy passed.");

// next-2.31: RemoteSessionInputPolicy PIN/Password selection across Lock Screen / Boot / CredUI / UAC
{
    var rLockPin = RemoteSessionInputPolicy.ResolveWindowsCredentialForPrompt(
        "MyComplexPassword!", "123456", "lock_screen", screenLocked: true, lockScreenPrefersPin: true);
    Check(rLockPin.Secret == "123456" && rLockPin.UsedPin);

    var rLockPwd = RemoteSessionInputPolicy.ResolveWindowsCredentialForPrompt(
        "MyComplexPassword!", "123456", "lock_screen", screenLocked: true, lockScreenPrefersPin: false);
    Check(rLockPwd.Secret == "MyComplexPassword!" && !rLockPwd.UsedPin);

    var rCredUi = RemoteSessionInputPolicy.ResolveWindowsCredentialForPrompt(
        "MyComplexPassword!", "123456", "credential_ui", screenLocked: false, lockScreenPrefersPin: false);
    Check(rCredUi.Secret == "123456" && rCredUi.UsedPin);

    var rUacPin = RemoteSessionInputPolicy.ResolveWindowsCredentialForPrompt(
        "MyComplexPassword!", "123456", "uac", screenLocked: false, lockScreenPrefersPin: true);
    Check(rUacPin.Secret == "123456" && rUacPin.UsedPin);

    var rUacPwd = RemoteSessionInputPolicy.ResolveWindowsCredentialForPrompt(
        "MyComplexPassword!", "123456", "uac", screenLocked: false, lockScreenPrefersPin: false);
    Check(rUacPwd.Secret == "MyComplexPassword!" && !rUacPwd.UsedPin);

    var rFallbackPwd = RemoteSessionInputPolicy.ResolveWindowsCredentialForPrompt(
        "OnlyPassword", null, "lock_screen", screenLocked: true, lockScreenPrefersPin: true);
    Check(rFallbackPwd.Secret == "OnlyPassword" && !rFallbackPwd.UsedPin);

    var rFallbackPin = RemoteSessionInputPolicy.ResolveWindowsCredentialForPrompt(
        null, "998877", "lock_screen", screenLocked: true, lockScreenPrefersPin: false);
    Check(rFallbackPin.Secret == "998877" && rFallbackPin.UsedPin);
}
Console.WriteLine("next-2.31 Hello Face/PIN credential selection policy tests passed.");

static void Check(bool condition)
{
    if (!condition) throw new InvalidOperationException("Network self-test failed.");
}
