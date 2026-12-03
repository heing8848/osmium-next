namespace Osmium.Core.Network;

internal sealed class RelaySendWindow
{
    private const int MinBytes = 48 * 1024;
    private const int MaxBytes = 256 * 1024;
    private long _sent, _received, _sampleBytes, _sampleMs;
    private int _limit = 96 * 1024;

    public long InFlight => Math.Max(0, Interlocked.Read(ref _sent) - Interlocked.Read(ref _received));
    public int Available => (int)Math.Max(0, Volatile.Read(ref _limit) - InFlight);

    public void Sent(int bytes) => Interlocked.Add(ref _sent, bytes);

    // One receive loop reports cumulative delivery; old or impossible ACKs grant no credit.
    public bool Acknowledge(long received, long nowMs)
    {
        if (received <= _received || received > Interlocked.Read(ref _sent)) return false;
        long elapsed = nowMs - _sampleMs;
        if (_sampleMs == 0 || elapsed >= 1000)
        {
            if (_sampleMs != 0)
            {
                double halfSecondBytes = (received - _sampleBytes) * 500.0 / elapsed;
                Volatile.Write(ref _limit, (int)Math.Clamp(halfSecondBytes, MinBytes, MaxBytes));
            }
            _sampleMs = nowMs;
            _sampleBytes = received;
        }
        Interlocked.Exchange(ref _received, received);
        return true;
    }
}
