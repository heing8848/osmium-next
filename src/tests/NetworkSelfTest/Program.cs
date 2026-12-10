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

static void Check(bool condition)
{
    if (!condition) throw new InvalidOperationException("Network self-test failed.");
}
