using System.Buffers.Binary;
using System.Numerics;
using System.Security.Cryptography;
using System.Text;

namespace Osmium.Core.Network;

/// <summary>
/// Cross-platform E2EE framing layer for Osmium FastP2P Direct Bulk TCP File Transfer (OSM-BTCP1).
/// Uses RFC 8439 ChaCha20 + RFC 2104 HMAC-SHA256 (Encrypt-then-MAC) with independent directional
/// 256-bit keys and strict monotonic 64-bit sequence counters — bit-for-bit identical to
/// mobile/lib/services/session/aux_bulk_tcp.dart and 100% constant-time / zero native deps.
/// </summary>
public static class AuxBulkTcpCrypto
{
    public const int BulkFramePayloadSize = 65536;
    public const int MaxFramePayloadSize = 131072;
    public const int HelloPacketSize = 58; // 9B magic + 1B role + 16B sid + 32B HMAC-SHA256

    public const byte RoleOfferer = 1;
    public const byte RoleAccepter = 2;

    public const byte FrameSegStart = 1;
    public const byte FrameSegData = 2;
    public const byte FrameSegEnd = 3;
    public const byte FrameSegAck = 4;
    public const byte FrameSegCancel = 5;
    public const byte FramePing = 6;

    private static readonly byte[] MagicBytes = "OSM-BTCP1"u8.ToArray();
    private static readonly byte[] DirTagO2A = [(byte)'O', (byte)'2', (byte)'A', 0];
    private static readonly byte[] DirTagA2O = [(byte)'A', (byte)'2', (byte)'O', 0];
    private static readonly uint[] Crc32Table = BuildCrc32Table();

    public static byte[] DeriveSubkey(ReadOnlySpan<byte> masterKey32, string asciiLabel)
    {
        if (masterKey32.Length != 32)
            throw new ArgumentException("Master key must be 32 bytes.", nameof(masterKey32));
        byte[] labelBytes = Encoding.ASCII.GetBytes(asciiLabel);
        return HMACSHA256.HashData(masterKey32, labelBytes);
    }

    public static byte[] BuildHello(ReadOnlySpan<byte> masterKey32, byte role, string sessionId16)
    {
        byte[] sidBytes = NormalizeSessionIdBytes(sessionId16);
        byte[] hsKey = DeriveSubkey(masterKey32, "OSM-BTCP1-HANDSHAKE");
        byte[] hello = new byte[HelloPacketSize];
        MagicBytes.CopyTo(hello, 0);
        hello[9] = role;
        sidBytes.CopyTo(hello, 10);
        byte[] mac = HMACSHA256.HashData(hsKey, hello.AsSpan(0, 26));
        mac.CopyTo(hello, 26);
        CryptographicOperations.ZeroMemory(hsKey);
        return hello;
    }

    public static bool VerifyHello(
        ReadOnlySpan<byte> hello,
        ReadOnlySpan<byte> masterKey32,
        byte expectedRemoteRole,
        string expectedSessionId16)
    {
        if (hello.Length != HelloPacketSize || masterKey32.Length != 32) return false;
        if (!hello.Slice(0, 9).SequenceEqual(MagicBytes)) return false;
        if (hello[9] != expectedRemoteRole) return false;
        byte[] expectedSid = NormalizeSessionIdBytes(expectedSessionId16);
        if (!hello.Slice(10, 16).SequenceEqual(expectedSid)) return false;

        byte[] hsKey = DeriveSubkey(masterKey32, "OSM-BTCP1-HANDSHAKE");
        try
        {
            byte[] expectedMac = HMACSHA256.HashData(hsKey, hello.Slice(0, 26));
            return CryptographicOperations.FixedTimeEquals(expectedMac, hello.Slice(26, 32));
        }
        finally
        {
            CryptographicOperations.ZeroMemory(hsKey);
        }
    }

    private static byte[] NormalizeSessionIdBytes(string sessionId16)
    {
        byte[] raw = Encoding.ASCII.GetBytes(sessionId16 ?? string.Empty);
        byte[] buf = new byte[16];
        int copy = Math.Min(16, raw.Length);
        Array.Copy(raw, buf, copy);
        return buf;
    }

    /// <summary>
    /// RFC 8439 Section 2.4 ChaCha20 XOR stream cipher.
    /// </summary>
    public static void ChaCha20Xor(
        ReadOnlySpan<byte> key32,
        ReadOnlySpan<byte> nonce12,
        uint initialCounter,
        ReadOnlySpan<byte> input,
        Span<byte> output)
    {
        if (key32.Length != 32) throw new ArgumentException("Key must be 32 bytes.", nameof(key32));
        if (nonce12.Length != 12) throw new ArgumentException("Nonce must be 12 bytes.", nameof(nonce12));
        if (output.Length < input.Length) throw new ArgumentException("Output buffer too small.", nameof(output));

        Span<uint> initial = stackalloc uint[16];
        initial[0] = 0x61707865u;
        initial[1] = 0x3320646eu;
        initial[2] = 0x79622d32u;
        initial[3] = 0x6b206574u;
        for (int i = 0; i < 8; i++)
        {
            initial[4 + i] = BinaryPrimitives.ReadUInt32LittleEndian(key32.Slice(i * 4, 4));
        }
        initial[12] = initialCounter;
        initial[13] = BinaryPrimitives.ReadUInt32LittleEndian(nonce12.Slice(0, 4));
        initial[14] = BinaryPrimitives.ReadUInt32LittleEndian(nonce12.Slice(4, 4));
        initial[15] = BinaryPrimitives.ReadUInt32LittleEndian(nonce12.Slice(8, 4));

        Span<uint> work = stackalloc uint[16];
        Span<byte> keystream = stackalloc byte[64];
        int offset = 0;
        uint counter = initialCounter;

        while (offset < input.Length)
        {
            initial[12] = counter;
            initial.CopyTo(work);

            for (int r = 0; r < 10; r++)
            {
                // Column rounds
                QuarterRound(work, 0, 4, 8, 12);
                QuarterRound(work, 1, 5, 9, 13);
                QuarterRound(work, 2, 6, 10, 14);
                QuarterRound(work, 3, 7, 11, 15);
                // Diagonal rounds
                QuarterRound(work, 0, 5, 10, 15);
                QuarterRound(work, 1, 6, 11, 12);
                QuarterRound(work, 2, 7, 8, 13);
                QuarterRound(work, 3, 4, 9, 14);
            }

            for (int i = 0; i < 16; i++)
            {
                BinaryPrimitives.WriteUInt32LittleEndian(keystream.Slice(i * 4, 4), unchecked(work[i] + initial[i]));
            }

            int take = Math.Min(64, input.Length - offset);
            for (int i = 0; i < take; i++)
            {
                output[offset + i] = (byte)(input[offset + i] ^ keystream[i]);
            }

            offset += take;
            counter++;
        }
    }

    private static void QuarterRound(Span<uint> x, int a, int b, int c, int d)
    {
        x[a] = unchecked(x[a] + x[b]); x[d] = BitOperations.RotateLeft(x[d] ^ x[a], 16);
        x[c] = unchecked(x[c] + x[d]); x[b] = BitOperations.RotateLeft(x[b] ^ x[c], 12);
        x[a] = unchecked(x[a] + x[b]); x[d] = BitOperations.RotateLeft(x[d] ^ x[a], 8);
        x[c] = unchecked(x[c] + x[d]); x[b] = BitOperations.RotateLeft(x[b] ^ x[c], 7);
    }

    public static uint UpdateCrc32(uint crcState, ReadOnlySpan<byte> data)
    {
        uint c = crcState;
        for (int i = 0; i < data.Length; i++)
        {
            c = Crc32Table[(c ^ data[i]) & 0xFF] ^ (c >> 8);
        }
        return c;
    }

    public static uint FinalizeCrc32(uint crcState) => crcState ^ 0xFFFFFFFFu;

    private static uint[] BuildCrc32Table()
    {
        uint[] table = new uint[256];
        for (uint i = 0; i < 256; i++)
        {
            uint c = i;
            for (int j = 0; j < 8; j++)
            {
                c = (c & 1u) != 0 ? (0xEDB88320u ^ (c >> 1)) : (c >> 1);
            }
            table[i] = c;
        }
        return table;
    }

    public sealed class SecureFrameStream : IDisposable
    {
        private readonly Stream _inner;
        private readonly byte[] _txEncKey;
        private readonly byte[] _txMacKey;
        private readonly byte[] _rxEncKey;
        private readonly byte[] _rxMacKey;
        private readonly byte[] _txDirTag;
        private readonly byte[] _rxDirTag;
        private readonly SemaphoreSlim _writeLock = new(1, 1);
        private ulong _txSeq;
        private ulong _rxExpectedSeq = 1;
        private int _disposed;

        public SecureFrameStream(Stream inner, ReadOnlySpan<byte> masterKey32, bool isOfferer)
        {
            _inner = inner;
            byte[] o2aEnc = DeriveSubkey(masterKey32, "OSM-BTCP1-O2A-ENC");
            byte[] o2aMac = DeriveSubkey(masterKey32, "OSM-BTCP1-O2A-MAC");
            byte[] a2oEnc = DeriveSubkey(masterKey32, "OSM-BTCP1-A2O-ENC");
            byte[] a2oMac = DeriveSubkey(masterKey32, "OSM-BTCP1-A2O-MAC");

            if (isOfferer)
            {
                _txEncKey = o2aEnc; _txMacKey = o2aMac; _txDirTag = DirTagO2A;
                _rxEncKey = a2oEnc; _rxMacKey = a2oMac; _rxDirTag = DirTagA2O;
            }
            else
            {
                _txEncKey = a2oEnc; _txMacKey = a2oMac; _txDirTag = DirTagA2O;
                _rxEncKey = o2aEnc; _rxMacKey = o2aMac; _rxDirTag = DirTagO2A;
            }
        }

        private byte[] BuildEncryptedWireFrame(byte frameKind, ReadOnlySpan<byte> body, ulong seq)
        {
            int plainLen = 1 + body.Length;
            byte[] wire = new byte[12 + plainLen + 32];
            BinaryPrimitives.WriteInt32LittleEndian(wire.AsSpan(0, 4), plainLen);
            BinaryPrimitives.WriteUInt64LittleEndian(wire.AsSpan(4, 8), seq);

            byte[] plain = new byte[plainLen];
            plain[0] = frameKind;
            if (!body.IsEmpty)
            {
                body.CopyTo(plain.AsSpan(1));
            }

            Span<byte> nonce = stackalloc byte[12];
            _txDirTag.CopyTo(nonce);
            BinaryPrimitives.WriteUInt64LittleEndian(nonce.Slice(4, 8), seq);

            ChaCha20Xor(_txEncKey, nonce, 1u, plain, wire.AsSpan(12, plainLen));
            byte[] tag = HMACSHA256.HashData(_txMacKey, wire.AsSpan(0, 12 + plainLen));
            tag.CopyTo(wire.AsSpan(12 + plainLen, 32));
            return wire;
        }

        private (byte Kind, byte[] Body) VerifyAndDecryptFrame(
            ReadOnlySpan<byte> header,
            ReadOnlySpan<byte> cipherAndTag,
            int plainLen,
            ulong seq)
        {
            byte[] authBuf = new byte[12 + plainLen];
            header.CopyTo(authBuf.AsSpan(0, 12));
            cipherAndTag.Slice(0, plainLen).CopyTo(authBuf.AsSpan(12, plainLen));
            byte[] expectedTag = HMACSHA256.HashData(_rxMacKey, authBuf);
            if (!CryptographicOperations.FixedTimeEquals(expectedTag, cipherAndTag.Slice(plainLen, 32)))
            {
                throw new CryptographicException("Bulk TCP frame HMAC verification failed.");
            }

            Span<byte> nonce = stackalloc byte[12];
            _rxDirTag.CopyTo(nonce);
            BinaryPrimitives.WriteUInt64LittleEndian(nonce.Slice(4, 8), seq);

            byte[] plain = new byte[plainLen];
            ChaCha20Xor(_rxEncKey, nonce, 1u, cipherAndTag.Slice(0, plainLen), plain);

            byte kind = plain[0];
            byte[] body = plainLen > 1 ? plain[1..] : [];
            return (kind, body);
        }

        public async Task WriteFrameAsync(byte frameKind, ReadOnlyMemory<byte> body, CancellationToken ct)
        {
            int plainLen = 1 + body.Length;
            if (plainLen > MaxFramePayloadSize)
                throw new ArgumentOutOfRangeException(nameof(body), "Bulk TCP frame exceeds max payload size.");

            await _writeLock.WaitAsync(ct).ConfigureAwait(false);
            try
            {
                ulong seq = ++_txSeq;
                byte[] wire = BuildEncryptedWireFrame(frameKind, body.Span, seq);
                await _inner.WriteAsync(wire, ct).ConfigureAwait(false);
            }
            finally
            {
                _writeLock.Release();
            }
        }

        public async Task<(byte Kind, byte[] Body)?> ReadFrameAsync(CancellationToken ct)
        {
            byte[] header = new byte[12];
            if (!await ReadExactOrEofAsync(_inner, header, ct).ConfigureAwait(false))
            {
                return null;
            }

            int plainLen = BinaryPrimitives.ReadInt32LittleEndian(header.AsSpan(0, 4));
            ulong seq = BinaryPrimitives.ReadUInt64LittleEndian(header.AsSpan(4, 8));
            if (plainLen <= 0 || plainLen > MaxFramePayloadSize)
                throw new InvalidDataException($"Invalid bulk TCP frame length: {plainLen}");
            if (seq != _rxExpectedSeq)
                throw new CryptographicException($"Bulk TCP sequence mismatch: got {seq}, expected {_rxExpectedSeq}");

            byte[] cipherAndTag = new byte[plainLen + 32];
            if (!await ReadExactOrEofAsync(_inner, cipherAndTag, ct).ConfigureAwait(false))
            {
                throw new EndOfStreamException("Truncated bulk TCP frame.");
            }

            var result = VerifyAndDecryptFrame(header, cipherAndTag, plainLen, seq);
            _rxExpectedSeq++;
            return result;
        }

        public static async Task<bool> ReadExactOrEofAsync(Stream stream, byte[] buffer, CancellationToken ct)
        {
            int offset = 0;
            while (offset < buffer.Length)
            {
                int n = await stream.ReadAsync(buffer.AsMemory(offset, buffer.Length - offset), ct).ConfigureAwait(false);
                if (n <= 0)
                {
                    if (offset == 0) return false;
                    throw new EndOfStreamException("Unexpected EOF mid-frame.");
                }
                offset += n;
            }
            return true;
        }

        public void Dispose()
        {
            if (Interlocked.Exchange(ref _disposed, 1) != 0) return;
            CryptographicOperations.ZeroMemory(_txEncKey);
            CryptographicOperations.ZeroMemory(_txMacKey);
            CryptographicOperations.ZeroMemory(_rxEncKey);
            CryptographicOperations.ZeroMemory(_rxMacKey);
            _writeLock.Dispose();
        }
    }
}
