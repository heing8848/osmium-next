using System.Net;
using System.Net.Sockets;

namespace Osmium.Core.Network;

// A slow CDN address must not consume the entire connection timeout before other addresses are tried.
internal static class StaggeredTcpConnect
{
    private const int StaggerMs = 300;
    private const int MaxParallel = 6;

    private static async Task DialAsync(Socket socket, IPAddress address, int port, CancellationToken ct)
    {
        using var timeout = CancellationTokenSource.CreateLinkedTokenSource(ct);
        timeout.CancelAfter(TimeSpan.FromSeconds(2));
        await socket.ConnectAsync(new IPEndPoint(address, port), timeout.Token).ConfigureAwait(false);
    }

    public static async Task<Socket> ConnectAsync(
        IReadOnlyList<IPAddress> addresses,
        int port,
        Func<Socket> createSocket,
        CancellationToken ct)
    {
        if (addresses.Count == 0) throw new SocketException((int)SocketError.HostNotFound);

        using var winnerCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
        var attempts = new List<(Socket Socket, Task Task)>();
        Exception? lastError = null;
        int next = 0;
        try
        {
            while (true)
            {
                if (next < addresses.Count && attempts.Count < MaxParallel)
                {
                    var socket = createSocket();
                    attempts.Add((socket, DialAsync(socket, addresses[next++], port, winnerCts.Token)));
                }

                if (attempts.Count == 0)
                {
                    throw lastError ?? new SocketException((int)SocketError.ConnectionRefused);
                }

                var pending = attempts.Select(a => a.Task).ToList();
                bool canStartMore = next < addresses.Count && attempts.Count < MaxParallel;
                if (canStartMore) pending.Add(Task.Delay(StaggerMs, ct));

                var done = await Task.WhenAny(pending).ConfigureAwait(false);
                ct.ThrowIfCancellationRequested();

                int idx = attempts.FindIndex(a => ReferenceEquals(a.Task, done));
                if (idx < 0) continue; // stagger elapsed: start the next address

                var (doneSocket, doneTask) = attempts[idx];
                attempts.RemoveAt(idx);
                if (doneTask.IsCompletedSuccessfully)
                {
                    return doneSocket;
                }

                lastError = doneTask.Exception?.GetBaseException() ?? lastError;
                doneSocket.Dispose();
            }
        }
        finally
        {
            winnerCts.Cancel();
            foreach (var (socket, _) in attempts) socket.Dispose();
        }
    }
}
