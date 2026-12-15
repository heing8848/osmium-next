using System.Buffers.Binary;
using System.Net;
using System.Net.Sockets;

namespace Osmium.Core.Network;

/// <summary>
/// Zero-dependency RFC 6887 (PCP) &amp; RFC 6886 (NAT-PMP) wire packet codec for
/// router port mapping on gateways without UPnP IGD (OpenWrt, UniFi, pfSense,
/// Apple, FRITZ!Box, MikroTik, etc.). Pure managed implementation for direct unit testing.
/// </summary>
public static class PcpNatPmpCodec
{
    public const int GatewayPort = 5351;

    private static readonly byte[] Ipv4MappedPrefix = [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xFF, 0xFF];

    public static byte[] BuildPcpMapRequest(
        IPAddress localIpv4,
        int internalPort,
        int suggestedExternalPort,
        bool isTcp,
        uint lifetimeSeconds,
        ReadOnlySpan<byte> nonce12)
    {
        if (localIpv4.AddressFamily != AddressFamily.InterNetwork)
            throw new ArgumentException("PCP client address must be IPv4.", nameof(localIpv4));
        if (nonce12.Length != 12)
            throw new ArgumentException("PCP mapping nonce must be exactly 12 bytes.", nameof(nonce12));

        byte[] req = new byte[60];
        req[0] = 2; // PCP version 2
        req[1] = 1; // MAP opcode request (R=0)
        BinaryPrimitives.WriteUInt32BigEndian(req.AsSpan(4, 4), lifetimeSeconds);
        req[18] = 0xFF;
        req[19] = 0xFF;
        localIpv4.TryWriteBytes(req.AsSpan(20, 4), out _);
        nonce12.CopyTo(req.AsSpan(24, 12));
        req[36] = (byte)(isTcp ? 6 : 17); // IPPROTO_TCP / IPPROTO_UDP
        BinaryPrimitives.WriteUInt16BigEndian(req.AsSpan(40, 2), (ushort)Math.Clamp(internalPort, 0, 65535));
        BinaryPrimitives.WriteUInt16BigEndian(req.AsSpan(42, 2), (ushort)Math.Clamp(suggestedExternalPort, 0, 65535));
        req[54] = 0xFF;
        req[55] = 0xFF;
        return req;
    }

    public static bool TryParsePcpMapResponse(
        ReadOnlySpan<byte> response,
        ReadOnlySpan<byte> expectedNonce12,
        bool isTcp,
        int expectedInternalPort,
        out IPAddress externalIp,
        out int externalPort,
        out uint lifetimeSeconds)
    {
        externalIp = IPAddress.None;
        externalPort = 0;
        lifetimeSeconds = 0;

        if (response.Length < 60 || expectedNonce12.Length != 12) return false;
        if (response[0] != 2 || response[1] != 0x81) return false; // v2 MAP response
        if (response[3] != 0) return false; // result != SUCCESS
        if (!response.Slice(24, 12).SequenceEqual(expectedNonce12)) return false;
        if (response[36] != (byte)(isTcp ? 6 : 17)) return false;

        int rInt = BinaryPrimitives.ReadUInt16BigEndian(response.Slice(40, 2));
        if (rInt != expectedInternalPort) return false;

        uint rLife = BinaryPrimitives.ReadUInt32BigEndian(response.Slice(4, 4));
        int rExt = BinaryPrimitives.ReadUInt16BigEndian(response.Slice(42, 2));
        if (rLife == 0 || rExt == 0) return false;
        if (!response.Slice(44, 12).SequenceEqual(Ipv4MappedPrefix)) return false;

        var ip = new IPAddress(response.Slice(56, 4));
        if (IPAddress.Any.Equals(ip)) return false;

        externalIp = ip;
        externalPort = rExt;
        lifetimeSeconds = rLife;
        return true;
    }

    public static byte[] BuildNatPmpPublicAddressRequest() => [0, 0];

    public static bool TryParseNatPmpPublicAddressResponse(
        ReadOnlySpan<byte> response,
        out IPAddress externalIp)
    {
        externalIp = IPAddress.None;
        if (response.Length < 12) return false;
        if (response[0] != 0 || response[1] != 0x80) return false;
        if (BinaryPrimitives.ReadUInt16BigEndian(response.Slice(2, 2)) != 0) return false;
        var ip = new IPAddress(response.Slice(8, 4));
        if (IPAddress.Any.Equals(ip)) return false;
        externalIp = ip;
        return true;
    }

    public static byte[] BuildNatPmpMapRequest(
        int internalPort,
        int suggestedExternalPort,
        bool isTcp,
        uint lifetimeSeconds)
    {
        byte[] req = new byte[12];
        req[0] = 0; // NAT-PMP v0
        req[1] = (byte)(isTcp ? 2 : 1); // 1=UDP, 2=TCP
        BinaryPrimitives.WriteUInt16BigEndian(req.AsSpan(4, 2), (ushort)Math.Clamp(internalPort, 0, 65535));
        BinaryPrimitives.WriteUInt16BigEndian(req.AsSpan(6, 2), (ushort)Math.Clamp(suggestedExternalPort, 0, 65535));
        BinaryPrimitives.WriteUInt32BigEndian(req.AsSpan(8, 4), lifetimeSeconds);
        return req;
    }

    public static bool TryParseNatPmpMapResponse(
        ReadOnlySpan<byte> response,
        bool isTcp,
        int expectedInternalPort,
        out int externalPort,
        out uint lifetimeSeconds)
    {
        externalPort = 0;
        lifetimeSeconds = 0;
        if (response.Length < 16) return false;
        if (response[0] != 0 || response[1] != (byte)(isTcp ? 0x82 : 0x81)) return false;
        if (BinaryPrimitives.ReadUInt16BigEndian(response.Slice(2, 2)) != 0) return false;
        int rInt = BinaryPrimitives.ReadUInt16BigEndian(response.Slice(8, 2));
        if (rInt != expectedInternalPort) return false;
        int rExt = BinaryPrimitives.ReadUInt16BigEndian(response.Slice(10, 2));
        uint rLife = BinaryPrimitives.ReadUInt32BigEndian(response.Slice(12, 4));
        if (rExt == 0 || rLife == 0) return false;
        externalPort = rExt;
        lifetimeSeconds = rLife;
        return true;
    }
}
