using System.Net;
using System.Net.Sockets;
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

static void Check(bool condition)
{
    if (!condition) throw new InvalidOperationException("Network self-test failed.");
}
