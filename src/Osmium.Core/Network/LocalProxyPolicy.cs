using System.Buffers.Binary;
using System.Net;
using System.Net.Http;
using System.Net.NetworkInformation;
using System.Net.Sockets;
using System.Text;

namespace Osmium.Core.Network;

// Wraps the system proxy so toggling the setting applies to long-lived clients without recreating them.
// Also provides Fake-IP (198.18.0.0/15) detection, direct UDP DNS fallback, and proxy/VPN TUN adapter filtering.
public sealed class LocalProxyPolicy : IWebProxy
{
    public static readonly LocalProxyPolicy Instance = new();

    public static volatile bool Bypass = true;

    private static readonly IPAddress[] DirectDnsServers =
    [
        IPAddress.Parse("223.5.5.5"),
        IPAddress.Parse("119.29.29.29"),
        IPAddress.Parse("1.1.1.1")
    ];

    public ICredentials? Credentials
    {
        get => HttpClient.DefaultProxy.Credentials;
        set => HttpClient.DefaultProxy.Credentials = value;
    }

    public Uri? GetProxy(Uri destination) => HttpClient.DefaultProxy.GetProxy(destination);

    public bool IsBypassed(Uri host) => Bypass || HttpClient.DefaultProxy.IsBypassed(host);

    public static bool IsProxyFakeIp(IPAddress address)
    {
        if (address.AddressFamily != AddressFamily.InterNetwork) return false;
        Span<byte> b = stackalloc byte[4];
        if (!address.TryWriteBytes(b, out _)) return false;
        // RFC 2544 benchmark range 198.18.0.0/15 used by Clash/Mihomo/sing-box TUN Fake-IP
        return b[0] == 198 && (b[1] == 18 || b[1] == 19);
    }

    public static bool IsProxyFakeIpString(string? ipOrCandidate)
    {
        if (string.IsNullOrWhiteSpace(ipOrCandidate)) return false;
        if (IPAddress.TryParse(ipOrCandidate.Trim(), out var ip))
        {
            return IsProxyFakeIp(ip);
        }

        // Fast check for ICE candidate strings containing "198.18." or "198.19."
        return ipOrCandidate.Contains(" 198.18.", StringComparison.Ordinal) ||
               ipOrCandidate.Contains(" 198.19.", StringComparison.Ordinal);
    }

    public static HashSet<string> GetProxyVpnLocalIps()
    {
        var blocked = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        try
        {
            foreach (var nic in NetworkInterface.GetAllNetworkInterfaces())
            {
                if (nic.OperationalStatus != OperationalStatus.Up) continue;
                string name = (nic.Name ?? string.Empty).ToLowerInvariant();
                string desc = (nic.Description ?? string.Empty).ToLowerInvariant();
                if (name.Contains("tailscale") || desc.Contains("tailscale")) continue;

                bool isProxyTun =
                    name.Contains("clash") || desc.Contains("clash") ||
                    name.Contains("mihomo") || desc.Contains("mihomo") ||
                    name.Contains("meta") || desc.Contains("meta") ||
                    name.Contains("sing-box") || desc.Contains("sing-box") ||
                    name.Contains("singbox") || desc.Contains("singbox") ||
                    name.Contains("flclash") || desc.Contains("flclash") ||
                    name.Contains("stelliberty") || desc.Contains("stelliberty") ||
                    name.Contains("hiddify") || desc.Contains("hiddify") ||
                    name.Contains("verge") || desc.Contains("verge") ||
                    name.Contains("v2ray") || desc.Contains("v2ray") ||
                    name.Contains("v2rayn") || desc.Contains("v2rayn") ||
                    name.Contains("xray") || desc.Contains("xray") ||
                    name.Contains("nekobox") || desc.Contains("nekobox") ||
                    name.Contains("shadowsocks") || desc.Contains("shadowsocks") ||
                    name.Contains("wintun") || desc.Contains("wintun") ||
                    name.Contains("wireguard") || desc.Contains("wireguard") ||
                    name.Contains("openvpn") || desc.Contains("openvpn") ||
                    name.Contains("tap-windows") || desc.Contains("tap-windows") ||
                    name.Contains("zerotier") || desc.Contains("zerotier") ||
                    name.Contains("nordlynx") || desc.Contains("nordlynx") ||
                    name.Contains("proton") || desc.Contains("proton") ||
                    name.Contains("mullvad") || desc.Contains("mullvad") ||
                    name.Contains("surfshark") || desc.Contains("surfshark") ||
                    name.Contains("cloudflare") || desc.Contains("cloudflare") ||
                    name.Contains("warp") || desc.Contains("warp");

                if (!isProxyTun) continue;

                foreach (var ua in nic.GetIPProperties().UnicastAddresses)
                {
                    if (ua.Address.AddressFamily == AddressFamily.InterNetwork)
                    {
                        blocked.Add(ua.Address.ToString());
                    }
                }
            }
        }
        catch
        {
        }

        return blocked;
    }

    public static async Task<IPAddress[]> ResolveIPv4Async(string host, CancellationToken ct)
    {
        if (IPAddress.TryParse(host, out var parsed))
        {
            return parsed.AddressFamily == AddressFamily.InterNetwork ? [parsed] : [];
        }

        IPAddress[] sysAddrs = [];
        try
        {
            sysAddrs = await Dns.GetHostAddressesAsync(host, AddressFamily.InterNetwork, ct);
        }
        catch when (!ct.IsCancellationRequested)
        {
        }

        if (!Bypass)
        {
            return sysAddrs;
        }

        IPAddress[] realSys = sysAddrs.Where(a => !IsProxyFakeIp(a)).ToArray();
        if (realSys.Length > 0)
        {
            return realSys;
        }

        // System DNS returned only Clash/Mihomo/sing-box Fake-IPs (198.18.0.0/15) or failed:
        // resolve real IPv4 A records directly via UDP DNS to bypass TUN Fake-IP interception.
        IPAddress[] direct = await QueryDirectUdpDnsAAsync(host, ct);
        if (direct.Length > 0)
        {
            return direct;
        }

        return sysAddrs;
    }

    private static async Task<IPAddress[]> QueryDirectUdpDnsAAsync(string host, CancellationToken ct)
    {
        byte[]? query = BuildDnsAQuery(host, out ushort txId);
        if (query == null) return [];

        foreach (var dnsServer in DirectDnsServers)
        {
            if (ct.IsCancellationRequested) break;
            try
            {
                using var udp = new UdpClient(AddressFamily.InterNetwork);
                using var timeoutCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
                timeoutCts.CancelAfter(1200);
                await udp.SendAsync(query, new IPEndPoint(dnsServer, 53), timeoutCts.Token);
                var res = await udp.ReceiveAsync(timeoutCts.Token);
                var ips = ParseDnsAResponse(res.Buffer, txId);
                if (ips.Length > 0) return ips;
            }
            catch
            {
            }
        }

        return [];
    }

    private static byte[]? BuildDnsAQuery(string host, out ushort txId)
    {
        txId = (ushort)(Random.Shared.Next(1, 65535));
        string trimmed = host.Trim().TrimEnd('.');
        if (string.IsNullOrEmpty(trimmed) || trimmed.Length > 253) return null;

        string[] labels = trimmed.Split('.');
        using var ms = new MemoryStream(64);
        Span<byte> hdr = stackalloc byte[12];
        BinaryPrimitives.WriteUInt16BigEndian(hdr[..2], txId);
        BinaryPrimitives.WriteUInt16BigEndian(hdr.Slice(2, 2), 0x0100); // RD=1
        BinaryPrimitives.WriteUInt16BigEndian(hdr.Slice(4, 2), 1);      // QDCOUNT=1
        ms.Write(hdr);

        foreach (string label in labels)
        {
            byte[] lb = Encoding.ASCII.GetBytes(label);
            if (lb.Length == 0 || lb.Length > 63) return null;
            ms.WriteByte((byte)lb.Length);
            ms.Write(lb);
        }

        ms.WriteByte(0); // Root
        Span<byte> tail = stackalloc byte[4];
        BinaryPrimitives.WriteUInt16BigEndian(tail[..2], 1); // QTYPE=A
        BinaryPrimitives.WriteUInt16BigEndian(tail.Slice(2, 2), 1); // QCLASS=IN
        ms.Write(tail);
        return ms.ToArray();
    }

    private static IPAddress[] ParseDnsAResponse(byte[] buf, ushort expectedTxId)
    {
        if (buf.Length < 12) return [];
        ushort txId = BinaryPrimitives.ReadUInt16BigEndian(buf.AsSpan(0, 2));
        if (txId != expectedTxId) return [];
        ushort flags = BinaryPrimitives.ReadUInt16BigEndian(buf.AsSpan(2, 2));
        if ((flags & 0x8000) == 0 || (flags & 0x000F) != 0) return [];
        int qdCount = BinaryPrimitives.ReadUInt16BigEndian(buf.AsSpan(4, 2));
        int anCount = BinaryPrimitives.ReadUInt16BigEndian(buf.AsSpan(6, 2));
        if (anCount <= 0) return [];

        int pos = 12;
        for (int i = 0; i < qdCount; i++)
        {
            if (!SkipDnsName(buf, ref pos) || pos + 4 > buf.Length) return [];
            pos += 4;
        }

        var results = new List<IPAddress>();
        for (int i = 0; i < anCount && pos < buf.Length; i++)
        {
            if (!SkipDnsName(buf, ref pos) || pos + 10 > buf.Length) break;
            ushort rrType = BinaryPrimitives.ReadUInt16BigEndian(buf.AsSpan(pos, 2));
            ushort rrClass = BinaryPrimitives.ReadUInt16BigEndian(buf.AsSpan(pos + 2, 2));
            ushort rdLen = BinaryPrimitives.ReadUInt16BigEndian(buf.AsSpan(pos + 8, 2));
            pos += 10;
            if (pos + rdLen > buf.Length) break;
            if (rrType == 1 && rrClass == 1 && rdLen == 4)
            {
                var ip = new IPAddress(buf.AsSpan(pos, 4));
                if (!IsProxyFakeIp(ip))
                {
                    results.Add(ip);
                }
            }

            pos += rdLen;
        }

        return results.ToArray();
    }

    private static bool SkipDnsName(byte[] buf, ref int pos)
    {
        int guard = 0;
        while (pos < buf.Length && guard++ < 128)
        {
            byte len = buf[pos];
            if (len == 0)
            {
                pos++;
                return true;
            }

            if ((len & 0xC0) == 0xC0)
            {
                if (pos + 2 > buf.Length) return false;
                pos += 2;
                return true;
            }

            pos += 1 + len;
        }

        return false;
    }
}
