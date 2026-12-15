#include "OsmiumTransport.h"

#include <mswsock.h>
#include <iphlpapi.h>
#include <mmsystem.h>
#include <algorithm>
#include <chrono>
#include <cstring>
#include <regex>
#include <sstream>
#include <unordered_map>

#pragma comment(lib, "ws2_32.lib")
#pragma comment(lib, "iphlpapi.lib")
#pragma comment(lib, "bcrypt.lib")
#pragma comment(lib, "winmm.lib")

namespace osmium
{
    namespace
    {
        class ScopedTransportHighResTimer
        {
        public:
            ScopedTransportHighResTimer()
            {
                m_Active = (timeBeginPeriod(1) == TIMERR_NOERROR);
            }
            ~ScopedTransportHighResTimer()
            {
                if (m_Active)
                {
                    timeEndPeriod(1);
                }
            }
            ScopedTransportHighResTimer(const ScopedTransportHighResTimer&) = delete;
            ScopedTransportHighResTimer& operator=(const ScopedTransportHighResTimer&) = delete;
        private:
            bool m_Active = false;
        };
        bool IsSameAddr(const sockaddr_storage& a, const sockaddr_storage& b)
        {
            if (a.ss_family != b.ss_family) return false;
            if (a.ss_family == AF_INET)
            {
                const auto* a4 = reinterpret_cast<const sockaddr_in*>(&a);
                const auto* b4 = reinterpret_cast<const sockaddr_in*>(&b);
                return a4->sin_addr.s_addr == b4->sin_addr.s_addr && a4->sin_port == b4->sin_port;
            }
            if (a.ss_family == AF_INET6)
            {
                const auto* a6 = reinterpret_cast<const sockaddr_in6*>(&a);
                const auto* b6 = reinterpret_cast<const sockaddr_in6*>(&b);
                return memcmp(&a6->sin6_addr, &b6->sin6_addr, sizeof(in6_addr)) == 0 &&
                    a6->sin6_port == b6->sin6_port;
            }
            return false;
        }

        enum class IPv4Class { Invalid, Loopback, Lan, Public };

        bool ContainsAsciiInsensitive(const wchar_t* haystack, const wchar_t* needleLower)
        {
            if (!haystack || !needleLower || !*needleLower) return false;
            std::wstring lowered(haystack);
            for (wchar_t& ch : lowered)
            {
                if (ch >= L'A' && ch <= L'Z') ch = static_cast<wchar_t>(ch - L'A' + L'a');
            }
            return lowered.find(needleLower) != std::wstring::npos;
        }

        bool IsTailscaleIpv4(uint32_t ipHost)
        {
            return (ipHost & 0xFFC00000U) == 0x64400000U;
        }

        bool IsTailscaleAdapter(const IP_ADAPTER_ADDRESSES* adapter)
        {
            if (!adapter) return false;
            if (ContainsAsciiInsensitive(adapter->FriendlyName, L"tailscale") ||
                ContainsAsciiInsensitive(adapter->Description, L"tailscale"))
            {
                return true;
            }
            return false;
        }

        // Exclude proxy TUNs & commercial privacy VPNs from being misclassified as direct mesh adapters.
        bool IsProxyOrPrivacyVpnAdapter(const IP_ADAPTER_ADDRESSES* adapter)
        {
            if (!adapter) return false;
            static constexpr const wchar_t* kProxyTokens[] = {
                L"clash", L"mihomo", L"sing-box", L"singbox",
                L"v2ray", L"v2rayn", L"nekobox", L"nekoray", L"flclash",
                L"stelliberty", L"hiddify", L"verge", L"clash_meta", L"mihomo-tun",
                L"shadowsocks", L"xray", L"nordlynx", L"mullvad", L"proton", L"surfshark"
            };
            for (const wchar_t* tok : kProxyTokens)
            {
                if (ContainsAsciiInsensitive(adapter->FriendlyName, tok) ||
                    ContainsAsciiInsensitive(adapter->Description, tok))
                {
                    return true;
                }
            }
            return false;
        }

        // Recognize direct P2P mesh VPN adapters (ZeroTier, EasyTier, WireGuard, Nebula, NetBird)
        // so same-mesh peers punch directly over the virtual LAN without going through WAN/Relay.
        bool IsMeshVpnAdapter(const IP_ADAPTER_ADDRESSES* adapter)
        {
            if (!adapter) return false;
            if (IsTailscaleAdapter(adapter)) return false;
            if (IsProxyOrPrivacyVpnAdapter(adapter)) return false;
            static constexpr const wchar_t* kMeshTokens[] = {
                L"zerotier", L"easytier", L"wireguard", L"nebula", L"netbird",
                L"headscale", L"wg0", L"wg-", L"zt"
            };
            for (const wchar_t* tok : kMeshTokens)
            {
                if (ContainsAsciiInsensitive(adapter->FriendlyName, tok) ||
                    ContainsAsciiInsensitive(adapter->Description, tok))
                {
                    return true;
                }
            }
            return false;
        }

        // Exclude Clash / Mihomo / sing-box / v2ray / Wintun / VPN virtual adapters (which often
        // register as IF_TYPE_PROP_VIRTUAL=53 with RFC1918 IPs like 172.18.0.1 / 172.19.0.1)
        // so proxy TUN interfaces never pollute direct LAN candidates or hijack UDP media!
        bool IsProxyOrVpnVirtualAdapter(const IP_ADAPTER_ADDRESSES* adapter)
        {
            if (!adapter) return false;
            if (IsTailscaleAdapter(adapter) || IsMeshVpnAdapter(adapter)) return false;
            if (IsProxyOrPrivacyVpnAdapter(adapter)) return true;
            static constexpr const wchar_t* kTokens[] = {
                L"wintun", L"openvpn", L"tap-windows",
                L"tun ", L"utun", L"meta", L"vpn",
                L"vethernet", L"hyper-v", L"wsl", L"docker", L"vmware", L"vmnet",
                L"virtualbox", L"vbox", L"npcap"
            };
            for (const wchar_t* tok : kTokens)
            {
                if (ContainsAsciiInsensitive(adapter->FriendlyName, tok) ||
                    ContainsAsciiInsensitive(adapter->Description, tok))
                {
                    return true;
                }
            }
            return false;
        }

        uint16_t ReadEnvPreferredUdpPort()
        {
            char buf[32]{};
            DWORD n = GetEnvironmentVariableA("OSMIUM_PREFERRED_UDP_PORT", buf, sizeof(buf));
            if (n == 0 || n >= sizeof(buf)) return 0;
            int port = atoi(buf);
            return (port >= 1024 && port <= 65535) ? static_cast<uint16_t>(port) : 0;
        }

        bool ReadEnvUpnpExternalCandidate(uint16_t localPort4, sockaddr_in& outMapped)
        {
            if (localPort4 == 0) return false;
            char intBuf[32]{};
            DWORD nInt = GetEnvironmentVariableA("OSMIUM_UPNP_INTERNAL_PORT", intBuf, sizeof(intBuf));
            if (nInt == 0 || nInt >= sizeof(intBuf)) return false;
            int upnpIntPort = atoi(intBuf);
            if (upnpIntPort != static_cast<int>(localPort4)) return false;

            char epBuf[96]{};
            DWORD nEp = GetEnvironmentVariableA("OSMIUM_UPNP_EXTERNAL_ENDPOINT", epBuf, sizeof(epBuf));
            if (nEp == 0 || nEp >= sizeof(epBuf)) return false;
            std::string ep(epBuf, nEp);
            size_t colon = ep.rfind(':');
            if (colon == std::string::npos || colon == 0 || colon + 1 >= ep.size()) return false;
            std::string ipStr = ep.substr(0, colon);
            int extPort = atoi(ep.c_str() + colon + 1);
            if (extPort <= 0 || extPort > 65535) return false;

            std::memset(&outMapped, 0, sizeof(outMapped));
            outMapped.sin_family = AF_INET;
            outMapped.sin_port = htons(static_cast<uint16_t>(extPort));
            if (inet_pton(AF_INET, ipStr.c_str(), &outMapped.sin_addr) != 1) return false;
            return true;
        }

        bool IsFakeIpBenchmark(uint32_t ipHost)
        {
            // RFC 2544 198.18.0.0/15 used by Clash/Mihomo/sing-box TUN Fake-IP DNS
            return (ipHost & 0xFFFE0000U) == 0xC6120000U;
        }

        IPv4Class ClassifyIPv4(uint32_t ipHost)
        {
            if ((ipHost >> 24) == 0 || ipHost >= 0xE0000000U) return IPv4Class::Invalid;
            if ((ipHost >> 24) == 127) return IPv4Class::Loopback;
            if (IsTailscaleIpv4(ipHost)) return IPv4Class::Lan;
            if ((ipHost >> 16) == 0xA9FEU) return IPv4Class::Invalid;
            if ((ipHost & 0xFFFE0000U) == 0xC6120000U) return IPv4Class::Invalid;
            if ((ipHost & 0xFFFFFF00U) == 0xC0000000U ||
                (ipHost & 0xFFFFFF00U) == 0xC0000200U ||
                (ipHost & 0xFFFFFF00U) == 0xC6336400U ||
                (ipHost & 0xFFFFFF00U) == 0xCB007100U)
            {
                return IPv4Class::Invalid;
            }

            if ((ipHost >> 24) == 10 ||
                (ipHost & 0xFFF00000U) == 0xAC100000U ||
                (ipHost >> 16) == 0xC0A8U)
            {
                return IPv4Class::Lan;
            }

            return IPv4Class::Public;
        }

        bool IsTailscaleIpv6(const in6_addr& a6)
        {
            return a6.u.Byte[0] == 0xFD && a6.u.Byte[1] == 0x7A &&
                   a6.u.Byte[2] == 0x11 && a6.u.Byte[3] == 0x5C &&
                   a6.u.Byte[4] == 0xA1 && a6.u.Byte[5] == 0xE0;
        }

        bool IsPublicDynamicIPv6(const in6_addr& a6)
        {
            // Allow Tailscale IPv6 ULA prefix (fd7a:115c:a1e0::/48) as direct peer IPv6
            if (IsTailscaleIpv6(a6))
            {
                return true;
            }
            if ((a6.u.Byte[0] & 0xE0) != 0x20) return false;
            if (a6.u.Byte[0] == 0x20 && a6.u.Byte[1] == 0x01 && a6.u.Byte[2] == 0x00 && a6.u.Byte[3] == 0x00)
                return
                    false;
            if (a6.u.Byte[0] == 0x20 && a6.u.Byte[1] == 0x02) return false;
            if (a6.u.Byte[0] == 0x20 && a6.u.Byte[1] == 0x01 && a6.u.Byte[2] == 0x0D && a6.u.Byte[3] == 0xB8)
                return
                    false;
            return true;
        }

        int RouteFromTier(int tier)
        {
            if (tier == 0) return static_cast<int>(TransportRoute::Tailscale);
            if (tier == 1) return static_cast<int>(TransportRoute::LanIPv4);
            if (tier == 2) return static_cast<int>(TransportRoute::PublicIPv6);
            return static_cast<int>(TransportRoute::P2pIPv4);
        }

        int ClassifySockAddrTier(const sockaddr_storage& ss, bool preferTailscale = true)
        {
            if (ss.ss_family == AF_INET)
            {
                uint32_t ipHost = ntohl(reinterpret_cast<const sockaddr_in*>(&ss)->sin_addr.s_addr);
                if (preferTailscale && IsTailscaleIpv4(ipHost)) return 0;
                auto cls = ClassifyIPv4(ipHost);
                if (cls == IPv4Class::Lan || cls == IPv4Class::Loopback) return 1;
                return 3;
            }
            if (ss.ss_family == AF_INET6)
            {
                const auto& a6 = reinterpret_cast<const sockaddr_in6*>(&ss)->sin6_addr;
                if (preferTailscale && IsTailscaleIpv6(a6)) return 0;
                return 2;
            }
            return 3;
        }

        uint16_t ReadBE16(const uint8_t* p)
        {
            return static_cast<uint16_t>((uint16_t(p[0]) << 8) | uint16_t(p[1]));
        }

        void WriteBE16(uint8_t* p, uint16_t v)
        {
            p[0] = static_cast<uint8_t>((v >> 8) & 0xff);
            p[1] = static_cast<uint8_t>(v & 0xff);
        }

        struct CachedIpv4Dns
        {
            in_addr addr{};
            uint64_t expiresMs = 0;
        };

        std::mutex g_StunDnsCacheMutex;
        std::unordered_map<std::string, CachedIpv4Dns> g_StunDnsCache;
    }

    OsmiumTransport::OsmiumTransport()
    {
        if (!BCRYPT_SUCCESS(
            BCryptGenRandom(nullptr, m_NoncePrefix, sizeof(m_NoncePrefix), BCRYPT_USE_SYSTEM_PREFERRED_RNG)))
        {
            LARGE_INTEGER pc{};
            QueryPerformanceCounter(&pc);
            uint32_t mix = static_cast<uint32_t>(pc.QuadPart ^ (pc.QuadPart >> 32) ^ GetCurrentProcessId() ^
                GetCurrentThreadId());
            memcpy(m_NoncePrefix, &mix, sizeof(m_NoncePrefix));
        }
    }

    OsmiumTransport::~OsmiumTransport()
    {
        Close();
        std::lock_guard<std::mutex> lockSend(m_SendMutex);
        std::lock_guard<std::mutex> lockRecv(m_RecvCryptoMutex);
        if (m_EncKey)
        {
            BCryptDestroyKey(m_EncKey);
            m_EncKey = nullptr;
        }
        if (m_DecKey)
        {
            BCryptDestroyKey(m_DecKey);
            m_DecKey = nullptr;
        }
        if (!m_EncKeyObj.empty())
        {
            SecureZeroMemory(m_EncKeyObj.data(), m_EncKeyObj.size());
            m_EncKeyObj.clear();
        }
        if (!m_DecKeyObj.empty())
        {
            SecureZeroMemory(m_DecKeyObj.data(), m_DecKeyObj.size());
            m_DecKeyObj.clear();
        }
        SecureZeroMemory(m_MasterKey, sizeof(m_MasterKey));
        m_HasMasterKey = false;
        if (m_AesAlg)
        {
            BCryptCloseAlgorithmProvider(m_AesAlg, 0);
            m_AesAlg = nullptr;
        }
    }

    void OsmiumTransport::Close()
    {
        m_Closed.store(true);
        m_Connected.store(false);
        StopKcp();
        {
            std::lock_guard<std::mutex> lockSend(m_SendMutex);
            std::lock_guard<std::mutex> lockRecv(m_RecvCryptoMutex);
            SecureZeroMemory(m_MasterKey, sizeof(m_MasterKey));
            m_HasMasterKey = false;
        }
        {
            std::lock_guard<std::mutex> rl(m_RelaySendMutex);
            m_RelaySendFn = nullptr;
        }
        {
            std::lock_guard<std::mutex> ql(m_RelayRecvMutex);
            m_RelayRecvQueue.clear();
            m_RelayFreePool.clear();
        }
        m_RelayRecvCv.notify_all();
        SOCKET s4 = m_Sock4;
        SOCKET s6 = m_Sock6;
        SOCKET sTs = m_SockTs;
        m_Sock4 = INVALID_SOCKET;
        m_Sock6 = INVALID_SOCKET;
        m_SockTs = INVALID_SOCKET;
        m_LocalPortTs = 0;
        m_TailscaleBindIp4 = 0;
        m_ActiveSock = INVALID_SOCKET;
        m_UdpConnected.store(false, std::memory_order_release);
        m_PunchAttemptCount = 0;
        ReleaseBirthdayPool(INVALID_SOCKET);
        if (s4 != INVALID_SOCKET) closesocket(s4);
        if (s6 != INVALID_SOCKET && s6 != s4) closesocket(s6);
        if (sTs != INVALID_SOCKET && sTs != s4 && sTs != s6) closesocket(sTs);
    }

    void OsmiumTransport::ReleaseBirthdayPool(SOCKET keepSock)
    {
        for (SOCKET s : m_BirthdaySocks)
        {
            if (s != INVALID_SOCKET && s != keepSock &&
                s != m_Sock4 && s != m_Sock6 && s != m_SockTs)
            {
                closesocket(s);
            }
        }
        m_BirthdaySocks.clear();
    }

    namespace
    {
        void ConfigureDirectUdpSocket(SOCKET s)
        {
            int rcvBuf = 8 * 1024 * 1024;
            int sndBuf = 4 * 1024 * 1024;
            setsockopt(s, SOL_SOCKET, SO_RCVBUF, reinterpret_cast<const char*>(&rcvBuf), sizeof(rcvBuf));
            setsockopt(s, SOL_SOCKET, SO_SNDBUF, reinterpret_cast<const char*>(&sndBuf), sizeof(sndBuf));
            BOOL newBehavior = FALSE;
            DWORD bytesReturned = 0;
            WSAIoctl(s, SIO_UDP_CONNRESET, &newBehavior, sizeof(newBehavior), nullptr, 0, &bytesReturned, nullptr,
                     nullptr);
        }

        bool QueryDirectUdpDnsA(const char* host, in_addr& outAddr)
        {
            if (!host || !*host) return false;
            size_t hostLen = strlen(host);
            if (hostLen == 0 || hostLen > 253) return false;

            uint8_t query[512]{};
            uint16_t txId = static_cast<uint16_t>((NowMicros() ^ GetCurrentThreadId()) & 0xFFFFU);
            if (txId == 0) txId = 0x5A3CU;
            WriteBE16(query, txId);
            WriteBE16(query + 2, 0x0100); // RD=1
            WriteBE16(query + 4, 1);      // QDCOUNT=1

            int pos = 12;
            const char* p = host;
            while (*p)
            {
                const char* dot = strchr(p, '.');
                size_t labelLen = dot ? static_cast<size_t>(dot - p) : strlen(p);
                if (labelLen == 0)
                {
                    if (!dot) break;
                    return false;
                }
                if (labelLen > 63 || pos + 1 + static_cast<int>(labelLen) + 6 > static_cast<int>(sizeof(query)))
                {
                    return false;
                }
                query[pos++] = static_cast<uint8_t>(labelLen);
                memcpy(query + pos, p, labelLen);
                pos += static_cast<int>(labelLen);
                if (!dot) break;
                p = dot + 1;
            }
            query[pos++] = 0;
            WriteBE16(query + pos, 1); // QTYPE=A
            pos += 2;
            WriteBE16(query + pos, 1); // QCLASS=IN
            pos += 2;

            static constexpr const char* kDirectDns[] = {"223.5.5.5", "119.29.29.29", "1.1.1.1"};
            for (const char* dnsIp : kDirectDns)
            {
                SOCKET s = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
                if (s == INVALID_SOCKET) continue;
                sockaddr_in dst{};
                dst.sin_family = AF_INET;
                dst.sin_port = htons(53);
                inet_pton(AF_INET, dnsIp, &dst.sin_addr);

                bool resolved = false;
                if (sendto(s, reinterpret_cast<const char*>(query), pos, 0,
                           reinterpret_cast<const sockaddr*>(&dst), sizeof(dst)) == pos)
                {
                    fd_set rfds;
                    FD_ZERO(&rfds);
                    FD_SET(s, &rfds);
                    timeval tv{0, 350000};
                    if (select(0, &rfds, nullptr, nullptr, &tv) > 0)
                    {
                        uint8_t resp[512]{};
                        sockaddr_in from{};
                        int fromLen = sizeof(from);
                        int n = recvfrom(s, reinterpret_cast<char*>(resp), sizeof(resp), 0,
                                         reinterpret_cast<sockaddr*>(&from), &fromLen);
                        if (n >= 12 && ReadBE16(resp) == txId && (ReadBE16(resp + 2) & 0x800F) == 0x8000)
                        {
                            uint16_t qd = ReadBE16(resp + 4);
                            uint16_t an = ReadBE16(resp + 6);
                            int rpos = 12;
                            auto skipName = [&](int& idx) -> bool
                            {
                                int guard = 0;
                                while (idx < n && guard++ < 128)
                                {
                                    uint8_t len = resp[idx];
                                    if (len == 0)
                                    {
                                        idx++;
                                        return true;
                                    }
                                    if ((len & 0xC0) == 0xC0)
                                    {
                                        if (idx + 2 > n) return false;
                                        idx += 2;
                                        return true;
                                    }
                                    idx += 1 + len;
                                }
                                return false;
                            };

                            bool ok = true;
                            for (uint16_t i = 0; i < qd; ++i)
                            {
                                if (!skipName(rpos) || rpos + 4 > n)
                                {
                                    ok = false;
                                    break;
                                }
                                rpos += 4;
                            }
                            for (uint16_t i = 0; ok && i < an && rpos < n; ++i)
                            {
                                if (!skipName(rpos) || rpos + 10 > n) break;
                                uint16_t rrType = ReadBE16(resp + rpos);
                                uint16_t rrClass = ReadBE16(resp + rpos + 2);
                                uint16_t rdLen = ReadBE16(resp + rpos + 8);
                                rpos += 10;
                                if (rpos + rdLen > n) break;
                                if (rrType == 1 && rrClass == 1 && rdLen == 4)
                                {
                                    in_addr cand{};
                                    memcpy(&cand, resp + rpos, 4);
                                    uint32_t ipHost = ntohl(cand.s_addr);
                                    if (!IsFakeIpBenchmark(ipHost) && ClassifyIPv4(ipHost) != IPv4Class::Invalid)
                                    {
                                        outAddr = cand;
                                        resolved = true;
                                        break;
                                    }
                                }
                                rpos += rdLen;
                            }
                        }
                    }
                }
                closesocket(s);
                if (resolved) return true;
            }
            return false;
        }
    }

    bool OsmiumTransport::EnsureTailscaleSocket(uint32_t ipNetOrder)
    {
        if (ipNetOrder == 0) return false;
        if (m_SockTs != INVALID_SOCKET && m_TailscaleBindIp4 == ipNetOrder && m_LocalPortTs > 0)
        {
            return true;
        }
        if (m_SockTs != INVALID_SOCKET)
        {
            closesocket(m_SockTs);
            m_SockTs = INVALID_SOCKET;
            m_LocalPortTs = 0;
            m_TailscaleBindIp4 = 0;
        }

        SOCKET s = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
        if (s == INVALID_SOCKET) return false;
        ConfigureDirectUdpSocket(s);

        sockaddr_in bindTs{};
        bindTs.sin_family = AF_INET;
        bindTs.sin_addr.s_addr = ipNetOrder;
        bindTs.sin_port = 0;
        if (bind(s, reinterpret_cast<const sockaddr*>(&bindTs), sizeof(bindTs)) == SOCKET_ERROR)
        {
            closesocket(s);
            return false;
        }

        int len = sizeof(bindTs);
        if (getsockname(s, reinterpret_cast<sockaddr*>(&bindTs), &len) != 0 || ntohs(bindTs.sin_port) == 0)
        {
            closesocket(s);
            return false;
        }

        m_SockTs = s;
        m_LocalPortTs = ntohs(bindTs.sin_port);
        m_TailscaleBindIp4 = ipNetOrder;
        return true;
    }

    bool OsmiumTransport::ResolveIPv4(const char* host, uint16_t port, sockaddr_in& outAddr)
    {
        if (!host || !*host) return false;
        std::memset(&outAddr, 0, sizeof(outAddr));
        outAddr.sin_family = AF_INET;
        outAddr.sin_port = htons(port);

        if (inet_pton(AF_INET, host, &outAddr.sin_addr) == 1)
        {
            return true;
        }

        const uint64_t nowMs = NowMillis();
        const std::string key(host);
        {
            std::lock_guard<std::mutex> dl(g_StunDnsCacheMutex);
            auto it = g_StunDnsCache.find(key);
            if (it != g_StunDnsCache.end() && nowMs < it->second.expiresMs)
            {
                outAddr.sin_addr = it->second.addr;
                return true;
            }
        }

        addrinfo hints{};
        hints.ai_family = AF_INET;
        hints.ai_socktype = SOCK_DGRAM;
        addrinfo* res = nullptr;
        if (getaddrinfo(host, nullptr, &hints, &res) != 0 || !res)
        {
            return false;
        }
        bool foundReal = false;
        for (addrinfo* cur = res; cur != nullptr; cur = cur->ai_next)
        {
            if (cur->ai_family != AF_INET || !cur->ai_addr) continue;
            auto* ipv4 = reinterpret_cast<sockaddr_in*>(cur->ai_addr);
            const uint32_t ipHost = ntohl(ipv4->sin_addr.s_addr);
            // Reject Clash/Mihomo/sing-box TUN Fake-IP (198.18.0.0/15) so STUN never poisons DNS cache
            if (IsFakeIpBenchmark(ipHost)) continue;
            outAddr.sin_addr = ipv4->sin_addr;
            foundReal = true;
            break;
        }
        freeaddrinfo(res);
        if (!foundReal)
        {
            if (QueryDirectUdpDnsA(host, outAddr.sin_addr))
            {
                OSM_LOG_INFO("OsmiumTransport::ResolveIPv4(%s) bypassed proxy Fake-IP via direct UDP DNS", host);
            }
            else
            {
                OSM_LOG_WARN("OsmiumTransport::ResolveIPv4(%s) rejected proxy Fake-IP (198.18.0.0/15)", host);
                return false;
            }
        }
        {
            std::lock_guard<std::mutex> dl(g_StunDnsCacheMutex);
            g_StunDnsCache[key] = CachedIpv4Dns{outAddr.sin_addr, NowMillis() + 300000ULL};
        }
        return true;
    }

    bool OsmiumTransport::InitializeAndProbeStun(
        const char* stunHost,
        uint16_t stunPort,
        std::string& outCandidatesJson)
    {
        m_Sock4 = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
        if (m_Sock4 == INVALID_SOCKET)
        {
            OSM_LOG_ERROR("Failed to create IPv4 UDP socket: %d", WSAGetLastError());
            return false;
        }

        ConfigureDirectUdpSocket(m_Sock4);

        const uint16_t preferredPort = ReadEnvPreferredUdpPort();

        sockaddr_in bindAddr4{};
        bindAddr4.sin_family = AF_INET;
        bindAddr4.sin_addr.s_addr = INADDR_ANY;
        bindAddr4.sin_port = htons(preferredPort);
        if (bind(m_Sock4, reinterpret_cast<const sockaddr*>(&bindAddr4), sizeof(bindAddr4)) == SOCKET_ERROR)
        {
            if (preferredPort != 0)
            {
                // Preferred UDP port is busy (e.g., concurrent session); seamlessly fall back to ephemeral port
                bindAddr4.sin_port = 0;
                if (bind(m_Sock4, reinterpret_cast<const sockaddr*>(&bindAddr4), sizeof(bindAddr4)) == SOCKET_ERROR)
                {
                    OSM_LOG_ERROR("Failed to bind IPv4 UDP socket: %d", WSAGetLastError());
                    Close();
                    return false;
                }
            }
            else
            {
                OSM_LOG_ERROR("Failed to bind IPv4 UDP socket: %d", WSAGetLastError());
                Close();
                return false;
            }
        }

        int addrLen4 = sizeof(bindAddr4);
        getsockname(m_Sock4, reinterpret_cast<sockaddr*>(&bindAddr4), &addrLen4);
        m_LocalPort4 = ntohs(bindAddr4.sin_port);
        m_ActiveLocalPort.store(m_LocalPort4);

        m_Sock6 = socket(AF_INET6, SOCK_DGRAM, IPPROTO_UDP);
        if (m_Sock6 != INVALID_SOCKET)
        {
            DWORD v6Only = 1;
            setsockopt(m_Sock6, IPPROTO_IPV6, IPV6_V6ONLY, reinterpret_cast<const char*>(&v6Only), sizeof(v6Only));
            ConfigureDirectUdpSocket(m_Sock6);

            sockaddr_in6 bindAddr6{};
            bindAddr6.sin6_family = AF_INET6;
            bindAddr6.sin6_addr = in6addr_any;
            bindAddr6.sin6_port = htons(preferredPort);
            if (bind(m_Sock6, reinterpret_cast<const sockaddr*>(&bindAddr6), sizeof(bindAddr6)) == SOCKET_ERROR)
            {
                bindAddr6.sin6_port = 0;
                if (bind(m_Sock6, reinterpret_cast<const sockaddr*>(&bindAddr6), sizeof(bindAddr6)) == SOCKET_ERROR)
                {
                    closesocket(m_Sock6);
                    m_Sock6 = INVALID_SOCKET;
                }
            }
            if (m_Sock6 != INVALID_SOCKET)
            {
                int addrLen6 = sizeof(bindAddr6);
                getsockname(m_Sock6, reinterpret_cast<sockaddr*>(&bindAddr6), &addrLen6);
                m_LocalPort6 = ntohs(bindAddr6.sin6_port);
            }
        }

        return RefreshCandidates(stunHost, stunPort, outCandidatesJson);
    }

    bool OsmiumTransport::RefreshCandidates(
        const char* stunHost,
        uint16_t stunPort,
        std::string& outCandidatesJson)
    {
        if (m_Sock4 == INVALID_SOCKET || m_Closed.load(std::memory_order_acquire))
        {
            outCandidatesJson = "[]";
            return false;
        }

        std::vector<CandidateEndpoint> candidates;
        m_HasPublicV6 = false;

        ULONG adapterBufLen = 32768;
        std::vector<uint8_t> adapterBuf(adapterBufLen);
        auto* addresses = reinterpret_cast<IP_ADAPTER_ADDRESSES*>(adapterBuf.data());
        ULONG gaaFlags = GAA_FLAG_SKIP_ANYCAST | GAA_FLAG_SKIP_MULTICAST | GAA_FLAG_SKIP_DNS_SERVER;
        ULONG ret = GetAdaptersAddresses(AF_UNSPEC, gaaFlags, nullptr, addresses, &adapterBufLen);
        if (ret == ERROR_BUFFER_OVERFLOW)
        {
            adapterBuf.resize(adapterBufLen);
            addresses = reinterpret_cast<IP_ADAPTER_ADDRESSES*>(adapterBuf.data());
            ret = GetAdaptersAddresses(AF_UNSPEC, gaaFlags, nullptr, addresses, &adapterBufLen);
        }

        if (ret == NO_ERROR)
        {
            for (auto* cur = addresses; cur != nullptr; cur = cur->Next)
            {
                if (cur->OperStatus != IfOperStatusUp) continue;
                const bool tailscaleAdapter = m_PreferTailscale && IsTailscaleAdapter(cur);
                const bool meshAdapter = !tailscaleAdapter && IsMeshVpnAdapter(cur);
                if (cur->IfType == IF_TYPE_SOFTWARE_LOOPBACK) continue;
                if (cur->IfType == IF_TYPE_TUNNEL && !tailscaleAdapter && !meshAdapter) continue;
                if (!tailscaleAdapter && !meshAdapter && IsProxyOrVpnVirtualAdapter(cur)) continue;

                for (auto* ua = cur->FirstUnicastAddress; ua != nullptr; ua = ua->Next)
                {
                    if (!ua->Address.lpSockaddr) continue;

                    if (ua->Address.lpSockaddr->sa_family == AF_INET)
                    {
                        auto* sa = reinterpret_cast<sockaddr_in*>(ua->Address.lpSockaddr);
                        uint32_t ipHost = ntohl(sa->sin_addr.s_addr);
                        if (IsTailscaleIpv4(ipHost) && !tailscaleAdapter && !(meshAdapter && m_PreferTailscale)) continue;
                        IPv4Class cls = ClassifyIPv4(ipHost);
                        if (cls == IPv4Class::Invalid || cls == IPv4Class::Loopback) continue;

                        CandidateEndpoint ep;
                        memcpy(&ep.addr, sa, sizeof(sockaddr_in));
                        ep.addrLen = sizeof(sockaddr_in);
                        if (IsTailscaleIpv4(ipHost))
                        {
                            // Bind a dedicated UDP socket directly to the Tailscale/Mesh 100.x.x.x IP so
                            // Clash/FlClash/Stelliberty TUN auto-route/strict-route cannot hijack
                            // INADDR_ANY mesh packets.
                            uint16_t tsPort = (tailscaleAdapter && EnsureTailscaleSocket(sa->sin_addr.s_addr))
                                                  ? m_LocalPortTs
                                                  : m_LocalPort4;
                            reinterpret_cast<sockaddr_in*>(&ep.addr)->sin_port = htons(tsPort);
                            ep.type = "ts4";
                            ep.tier = 0;
                        }
                        else if (cls == IPv4Class::Lan)
                        {
                            reinterpret_cast<sockaddr_in*>(&ep.addr)->sin_port = htons(m_LocalPort4);
                            ep.type = "lan4";
                            ep.tier = 1;
                        }
                        else
                        {
                            reinterpret_cast<sockaddr_in*>(&ep.addr)->sin_port = htons(m_LocalPort4);
                            ep.type = "pub4";
                            ep.tier = 3;
                        }
                        candidates.push_back(ep);
                    }
                    else if (ua->Address.lpSockaddr->sa_family == AF_INET6 && m_Sock6 != INVALID_SOCKET)
                    {
                        if (ua->DadState != IpDadStatePreferred || ua->ValidLifetime == 0 || ua->PreferredLifetime == 0)
                        {
                            continue;
                        }
                        auto* sa6 = reinterpret_cast<sockaddr_in6*>(ua->Address.lpSockaddr);
                        if (!IsPublicDynamicIPv6(sa6->sin6_addr)) continue;

                        const bool isTs6 = IsTailscaleIpv6(sa6->sin6_addr);
                        if (isTs6 && !m_PreferTailscale) continue;

                        CandidateEndpoint ep;
                        sockaddr_in6 clean6{};
                        clean6.sin6_family = AF_INET6;
                        clean6.sin6_addr = sa6->sin6_addr;
                        clean6.sin6_port = htons(m_LocalPort6);
                        memcpy(&ep.addr, &clean6, sizeof(sockaddr_in6));
                        ep.addrLen = sizeof(sockaddr_in6);
                        ep.type = isTs6 ? "ts6" : "pub6";
                        ep.tier = isTs6 ? 0 : 2;
                        candidates.push_back(ep);
                        if (!isTs6) m_HasPublicV6 = true;
                    }
                }
            }
        }

        struct StunProbeTarget
        {
            std::string host;
            uint16_t port;
            bool tryBothFormats;
            sockaddr_in addr4{};
            bool resolved = false;
        };
        std::vector<StunProbeTarget> stunTargets;
        if (stunHost && *stunHost && stunPort > 0)
        {
            stunTargets.push_back({stunHost, stunPort, stunPort != 19302});
        }
        auto addFallbackStun = [&](const char* h, uint16_t p)
        {
            for (const auto& t : stunTargets)
            {
                if (_stricmp(t.host.c_str(), h) == 0 && t.port == p) return;
            }
            stunTargets.push_back({h, p, false});
        };
        addFallbackStun("stun.miwifi.com", 3478);
        addFallbackStun("stun.qq.com", 3478);
        addFallbackStun("stun.l.google.com", 19302);

        uint8_t osmReq[16]{};
        uint64_t reqId = NowMicros();
        memcpy(osmReq, proto::kMagic, 4);
        osmReq[4] = 1;
        osmReq[5] = static_cast<uint8_t>(proto::WireMsgType::StunReq);
        memcpy(osmReq + 8, &reqId, 8);

        uint8_t rfcReq[20]{};
        rfcReq[0] = 0x00;
        rfcReq[1] = 0x01;
        rfcReq[2] = 0x00;
        rfcReq[3] = 0x00;
        rfcReq[4] = 0x21;
        rfcReq[5] = 0x12;
        rfcReq[6] = 0xA4;
        rfcReq[7] = 0x42;
        memcpy(rfcReq + 8, &reqId, 8);
        memcpy(rfcReq + 16, m_NoncePrefix, 4);

        auto sendStunTo = [&](const StunProbeTarget& target)
        {
            if (!target.resolved) return;
            sockaddr_storage stunSs{};
            memcpy(&stunSs, &target.addr4, sizeof(sockaddr_in));
            RawSendTo(m_Sock4, stunSs, sizeof(sockaddr_in), rfcReq, sizeof(rfcReq));
            if (target.tryBothFormats)
            {
                RawSendTo(m_Sock4, stunSs, sizeof(sockaddr_in), osmReq, sizeof(osmReq));
            }
        };

        // Multi-STUN NAT classification + port-stride + multi-egress CGNAT probing
        // (collects >=2 distinct STUN server replies within a tight 180ms grace window after the 1st reply).
        std::vector<nat::StunObservation> stunObservations;
        stunObservations.reserve(6);
        bool sentOtherAddrProbe = false;
        uint64_t firstStunReplyMs = 0;

        auto countDistinctStunServers = [&]() -> size_t
        {
            std::vector<std::pair<uint32_t, uint16_t>> seen;
            for (const auto& ob : stunObservations)
            {
                auto key = std::make_pair(ob.serverIpHost, ob.serverPort);
                if (std::find(seen.begin(), seen.end(), key) == seen.end())
                {
                    seen.push_back(key);
                }
            }
            return seen.size();
        };

        auto waitStunReplies = [&](uint64_t waitDeadlineMs, size_t desiredServers)
        {
            while (countDistinctStunServers() < desiredServers)
            {
                uint64_t nowMs = NowMillis();
                if (nowMs >= waitDeadlineMs) break;
                if (firstStunReplyMs > 0 && nowMs >= firstStunReplyMs + 180ULL) break;
                uint64_t remMs = waitDeadlineMs - nowMs;
                if (firstStunReplyMs > 0)
                {
                    uint64_t graceEnd = firstStunReplyMs + 180ULL;
                    if (graceEnd > nowMs)
                    {
                        remMs = (std::min)(remMs, graceEnd - nowMs);
                    }
                    else
                    {
                        break;
                    }
                }

                fd_set rfds;
                FD_ZERO(&rfds);
                FD_SET(m_Sock4, &rfds);
                timeval tv{};
                tv.tv_sec = static_cast<long>(remMs / 1000);
                tv.tv_usec = static_cast<long>((remMs % 1000) * 1000);
                int sel = select(0, &rfds, nullptr, nullptr, &tv);
                if (sel <= 0) break;

                uint8_t resp[512]{};
                sockaddr_in from{};
                int fromLen = sizeof(from);
                int n = recvfrom(m_Sock4, reinterpret_cast<char*>(resp), sizeof(resp), 0,
                                 reinterpret_cast<sockaddr*>(&from), &fromLen);
                if (n <= 0) continue;

                uint32_t mappedHostIp = 0;
                uint16_t mappedPort = 0;
                bool hasOtherAddr = false;
                uint32_t otherIpHost = 0;
                uint16_t otherPort = 0;

                if (n >= 24 && memcmp(resp, proto::kMagic, 4) == 0 &&
                    resp[5] == static_cast<uint8_t>(proto::WireMsgType::StunResp) &&
                    memcmp(resp + 8, &reqId, 8) == 0)
                {
                    mappedPort = ReadBE16(resp + 20);
                    mappedHostIp = nat::ReadBE32(resp + 16);
                }
                else
                {
                    auto parsed = nat::ParseRfcStunBindingResponse(resp, static_cast<size_t>(n), rfcReq + 8);
                    if (parsed.valid)
                    {
                        mappedHostIp = parsed.mappedIpHost;
                        mappedPort = parsed.mappedPort;
                        hasOtherAddr = parsed.hasOtherAddress;
                        otherIpHost = parsed.otherIpHost;
                        otherPort = parsed.otherPort;
                    }
                }

                if (mappedPort > 0 && mappedHostIp != 0)
                {
                    if (ClassifyIPv4(mappedHostIp) != IPv4Class::Invalid)
                    {
                        if (firstStunReplyMs == 0)
                        {
                            firstStunReplyMs = NowMillis();
                        }
                        const uint32_t srvIp = ntohl(from.sin_addr.s_addr);
                        const uint16_t srvPort = ntohs(from.sin_port);
                        stunObservations.push_back({srvIp, srvPort, mappedHostIp, mappedPort});
                        if (!m_HasStunKeepaliveAddr)
                        {
                            m_StunKeepaliveAddr = from;
                            m_HasStunKeepaliveAddr = true;
                        }

                        // RFC 5389 OTHER-ADDRESS / CHANGED-ADDRESS probe gives a 2nd independent
                        // STUN server immediately without extra DNS lookup!
                        if (hasOtherAddr && !sentOtherAddrProbe &&
                            (otherIpHost != srvIp || otherPort != srvPort) &&
                            ClassifyIPv4(otherIpHost) == IPv4Class::Public)
                        {
                            sentOtherAddrProbe = true;
                            sockaddr_storage otherSs{};
                            auto* other4 = reinterpret_cast<sockaddr_in*>(&otherSs);
                            other4->sin_family = AF_INET;
                            other4->sin_addr.s_addr = htonl(otherIpHost);
                            other4->sin_port = htons(otherPort);
                            RawSendTo(m_Sock4, otherSs, sizeof(sockaddr_in), rfcReq, sizeof(rfcReq));
                        }
                    }
                    else
                    {
                        OSM_LOG_WARN("Ignored STUN mapped address inside carrier/reserved NAT range");
                    }
                }
            }
        };

        const uint64_t stunStartMs = NowMillis();
        const uint64_t totalStunDeadline = stunStartMs + 950ULL;
        // Wave 0: Resolve primary + 1 distinct public STUN server upfront for instant NAT classification
        size_t wave0Resolved = 0;
        for (size_t i = 0; i < stunTargets.size() && wave0Resolved < 2; ++i)
        {
            if (NowMillis() >= totalStunDeadline) break;
            if (ResolveIPv4(stunTargets[i].host.c_str(), stunTargets[i].port, stunTargets[i].addr4))
            {
                bool dupSrv = false;
                for (size_t j = 0; j < i; ++j)
                {
                    if (stunTargets[j].resolved &&
                        stunTargets[j].addr4.sin_addr.s_addr == stunTargets[i].addr4.sin_addr.s_addr &&
                        stunTargets[j].addr4.sin_port == stunTargets[i].addr4.sin_port)
                    {
                        dupSrv = true;
                        break;
                    }
                }
                if (!dupSrv)
                {
                    stunTargets[i].resolved = true;
                    if (!m_HasStunKeepaliveAddr)
                    {
                        m_StunKeepaliveAddr = stunTargets[i].addr4;
                        m_HasStunKeepaliveAddr = true;
                    }
                    sendStunTo(stunTargets[i]);
                    ++wave0Resolved;
                }
            }
        }
        if (wave0Resolved > 0)
        {
            waitStunReplies((std::min)(NowMillis() + 260ULL, totalStunDeadline), 2);
        }

        // Wave 1: If <2 distinct STUN servers replied (or 0 replied), resolve & query all remaining fallbacks
        if (countDistinctStunServers() < 2 && NowMillis() < totalStunDeadline &&
            (firstStunReplyMs == 0 || NowMillis() < firstStunReplyMs + 180ULL))
        {
            for (size_t i = 0; i < stunTargets.size(); ++i)
            {
                if (NowMillis() >= totalStunDeadline) break;
                if (!stunTargets[i].resolved &&
                    ResolveIPv4(stunTargets[i].host.c_str(), stunTargets[i].port, stunTargets[i].addr4))
                {
                    stunTargets[i].resolved = true;
                    if (!m_HasStunKeepaliveAddr)
                    {
                        m_StunKeepaliveAddr = stunTargets[i].addr4;
                        m_HasStunKeepaliveAddr = true;
                    }
                }
                sendStunTo(stunTargets[i]);
            }
            waitStunReplies((std::min)(NowMillis() + 340ULL, totalStunDeadline), 2);
        }

        // Wave 2: Last-chance retry only if ZERO STUN replies have arrived so far
        if (stunObservations.empty() && NowMillis() < totalStunDeadline)
        {
            for (const auto& t : stunTargets)
            {
                sendStunTo(t);
            }
            waitStunReplies(totalStunDeadline, 1);
        }

        const auto natSummary = nat::ClassifyNatProbes(stunObservations);
        m_LocalNatKind = natSummary.kind;
        m_LocalNatStride = natSummary.stride;
        for (const auto& ep : natSummary.uniqueEndpoints)
        {
            sockaddr_in mapped4{};
            mapped4.sin_family = AF_INET;
            mapped4.sin_addr.s_addr = htonl(ep.ipHost);
            mapped4.sin_port = htons(ep.port);

            CandidateEndpoint srflx;
            memcpy(&srflx.addr, &mapped4, sizeof(sockaddr_in));
            srflx.addrLen = sizeof(sockaddr_in);
            srflx.type = "srflx";
            srflx.tier = 3;
            srflx.natKind = natSummary.kind;
            srflx.portStride = natSummary.stride;

            bool dup = false;
            for (const auto& c : candidates)
            {
                if (IsSameAddr(c.addr, srflx.addr))
                {
                    dup = true;
                    break;
                }
            }
            if (!dup)
            {
                candidates.push_back(srflx);
            }
        }
        if (!natSummary.uniqueEndpoints.empty())
        {
            const char* natLabel = nat::NatMappingKindToString(natSummary.kind);
            OSM_LOG_INFO("STUN NAT probe complete: endpoints=%zu, servers=%zu, nat=%s, stride=%d",
                         natSummary.uniqueEndpoints.size(), natSummary.distinctServers,
                         (natLabel && *natLabel) ? natLabel : "unknown", natSummary.stride);
        }

        {
            sockaddr_in upnpAddr{};
            if (ReadEnvUpnpExternalCandidate(m_LocalPort4, upnpAddr))
            {
                uint32_t upnpHostIp = ntohl(upnpAddr.sin_addr.s_addr);
                if (ClassifyIPv4(upnpHostIp) == IPv4Class::Public)
                {
                    CandidateEndpoint upnpEp;
                    memcpy(&upnpEp.addr, &upnpAddr, sizeof(sockaddr_in));
                    upnpEp.addrLen = sizeof(sockaddr_in);
                    upnpEp.type = "srflx";
                    upnpEp.tier = 3;
                    bool dup = false;
                    for (const auto& c : candidates)
                    {
                        if (IsSameAddr(c.addr, upnpEp.addr))
                        {
                            dup = true;
                            break;
                        }
                    }
                    if (!dup)
                    {
                        candidates.push_back(upnpEp);
                        OSM_LOG_INFO("UPnP IGD mapped external IPv4 candidate injected -> %s",
                                     SockAddrToString(upnpEp.addr).c_str());
                    }
                }
            }
        }

        {
            CandidateEndpoint loopback;
            sockaddr_in lb4{};
            lb4.sin_family = AF_INET;
            inet_pton(AF_INET, "127.0.0.1", &lb4.sin_addr);
            lb4.sin_port = htons(m_LocalPort4);
            memcpy(&loopback.addr, &lb4, sizeof(sockaddr_in));
            loopback.addrLen = sizeof(sockaddr_in);
            loopback.type = "loopback";
            loopback.tier = 1;
            candidates.push_back(loopback);
        }

        outCandidatesJson = BuildCandidatesJson(candidates);
        {
            std::string ts4Str, lan4Str, pub6Str, srflxStr, lbStr;
            for (const auto& c : candidates)
            {
                std::string s = SockAddrToString(c.addr);
                if (c.type == "ts4" && ts4Str.empty()) ts4Str = s;
                else if (c.type == "lan4" && lan4Str.empty()) lan4Str = s;
                else if (c.type == "pub6" && pub6Str.empty()) pub6Str = s;
                else if ((c.type == "srflx" || c.type == "pub4") && srflxStr.empty()) srflxStr = s;
                else if (c.type == "loopback" && lbStr.empty()) lbStr = s;
            }
            std::lock_guard<std::mutex> sl(m_StatsMutex);
            m_LocalEndpointStr = !ts4Str.empty()
                                     ? ts4Str
                                     : (!lan4Str.empty()
                                            ? lan4Str
                                            : (!pub6Str.empty() ? pub6Str : (!srflxStr.empty() ? srflxStr : lbStr)));
        }
        OSM_LOG_INFO("Direct UDP transport bound (v4=%u, v6=%u, hasPubV6=%d), candidates=%s",
                     m_LocalPort4, m_LocalPort6, m_HasPublicV6 ? 1 : 0, outCandidatesJson.c_str());
        return true;
    }

    std::string OsmiumTransport::BuildCandidatesJson(const std::vector<CandidateEndpoint>& list)
    {
        std::ostringstream oss;
        oss << "[";
        for (size_t i = 0; i < list.size(); ++i)
        {
            if (i > 0) oss << ",";
            char ip[INET6_ADDRSTRLEN] = {};
            uint16_t port = 0;
            if (list[i].addr.ss_family == AF_INET)
            {
                const auto* sa4 = reinterpret_cast<const sockaddr_in*>(&list[i].addr);
                inet_ntop(AF_INET, &sa4->sin_addr, ip, sizeof(ip));
                port = ntohs(sa4->sin_port);
            }
            else if (list[i].addr.ss_family == AF_INET6)
            {
                const auto* sa6 = reinterpret_cast<const sockaddr_in6*>(&list[i].addr);
                inet_ntop(AF_INET6, &sa6->sin6_addr, ip, sizeof(ip));
                port = ntohs(sa6->sin6_port);
            }
            oss << "{\"ip\":\"" << ip << "\",\"port\":" << port
                << ",\"type\":\"" << list[i].type << "\"";
            const char* natStr = nat::NatMappingKindToString(list[i].natKind);
            if (natStr && *natStr)
            {
                oss << ",\"nat\":\"" << natStr << "\"";
            }
            if (list[i].portStride != 0)
            {
                oss << ",\"stride\":" << list[i].portStride;
            }
            oss << "}";
        }
        oss << "]";
        return oss.str();
    }

    std::vector<CandidateEndpoint> OsmiumTransport::ParseCandidatesJson(const char* jsonStr)
    {
        std::vector<CandidateEndpoint> result;
        if (!jsonStr) return result;
        std::string s(jsonStr);
        std::regex objRegex(R"(\{[^}]*\})");
        std::regex ipRegex("\"ip\"\\s*:\\s*\"([^\"]+)\"");
        std::regex portRegex("\"port\"\\s*:\\s*(\\d+)");
        std::regex typeRegex("\"type\"\\s*:\\s*\"([^\"]+)\"");
        std::regex natRegex("\"nat\"\\s*:\\s*\"([^\"]+)\"");
        std::regex strideRegex("\"stride\"\\s*:\\s*(-?\\d+)");

        for (std::sregex_iterator it(s.begin(), s.end(), objRegex), end; it != end; ++it)
        {
            std::string obj = it->str();
            std::smatch mIp, mPort, mType, mNat, mStride;
            if (std::regex_search(obj, mIp, ipRegex) && std::regex_search(obj, mPort, portRegex))
            {
                int portVal = std::stoi(mPort[1].str());
                if (portVal <= 0 || portVal > 65535) continue;
                std::string ipStr = mIp[1].str();
                std::string candType = std::regex_search(obj, mType, typeRegex) ? mType[1].str() : "lan4";
                nat::NatMappingKind candNat = std::regex_search(obj, mNat, natRegex)
                                                  ? nat::ParseNatMappingKind(mNat[1].str())
                                                  : nat::NatMappingKind::Unknown;
                int32_t candStride = 0;
                if (std::regex_search(obj, mStride, strideRegex))
                {
                    try { candStride = std::clamp(std::stoi(mStride[1].str()), -64, 64); } catch (...) { candStride = 0; }
                }

                sockaddr_in sa4{};
                if (inet_pton(AF_INET, ipStr.c_str(), &sa4.sin_addr) == 1)
                {
                    uint32_t ipHost = ntohl(sa4.sin_addr.s_addr);
                    if (IsTailscaleIpv4(ipHost) && (candType != "ts4" || !m_PreferTailscale)) continue;
                    IPv4Class cls = ClassifyIPv4(ipHost);
                    if (cls == IPv4Class::Invalid) continue;

                    sa4.sin_family = AF_INET;
                    sa4.sin_port = htons(static_cast<uint16_t>(portVal));
                    CandidateEndpoint ep;
                    memcpy(&ep.addr, &sa4, sizeof(sockaddr_in));
                    ep.addrLen = sizeof(sockaddr_in);
                    ep.type = candType;
                    ep.tier = candType == "ts4" && IsTailscaleIpv4(ipHost)
                        ? 0
                        : ((cls == IPv4Class::Lan || cls == IPv4Class::Loopback) ? 1 : 3);
                    ep.natKind = candNat;
                    ep.portStride = candStride;
                    result.push_back(ep);
                    continue;
                }

                sockaddr_in6 sa6{};
                if (inet_pton(AF_INET6, ipStr.c_str(), &sa6.sin6_addr) == 1)
                {
                    if (!IsPublicDynamicIPv6(sa6.sin6_addr)) continue;
                    const bool isTs6 = IsTailscaleIpv6(sa6.sin6_addr);
                    if (isTs6 && !m_PreferTailscale) continue;
                    sa6.sin6_family = AF_INET6;
                    sa6.sin6_port = htons(static_cast<uint16_t>(portVal));
                    CandidateEndpoint ep;
                    memcpy(&ep.addr, &sa6, sizeof(sockaddr_in6));
                    ep.addrLen = sizeof(sockaddr_in6);
                    ep.type = isTs6 ? "ts6" : "pub6";
                    ep.tier = isTs6 ? 0 : 2;
                    result.push_back(ep);
                }
            }
        }
        return result;
    }

    bool OsmiumTransport::ConnectPeer(
        const uint8_t sessionToken[16],
        proto::PeerRole localRole,
        const char* peerCandidatesJson,
        int32_t punchTimeoutMs,
        int32_t& outTransportRoute,
        std::string& outActiveEndpoint)
    {
        if (m_Sock4 == INVALID_SOCKET || !sessionToken) return false;

        const int32_t attempt = ++m_PunchAttemptCount;
        memcpy(m_SessionToken, sessionToken, 16);
        m_LocalRole = localRole;
        RefreshSessionKeyForRole();
        outTransportRoute = 0;

        u_long nbInit = 1;
        ioctlsocket(m_Sock4, FIONBIO, &nbInit);
        if (m_Sock6 != INVALID_SOCKET)
        {
            ioctlsocket(m_Sock6, FIONBIO, &nbInit);
        }
        if (m_SockTs != INVALID_SOCKET)
        {
            ioctlsocket(m_SockTs, FIONBIO, &nbInit);
        }

        auto peerCandidates = ParseCandidatesJson(peerCandidatesJson);
        const size_t primaryCandCount = peerCandidates.size();
        OSM_LOG_INFO("ConnectPeer start (attempt=%d, role=%d, tsSock=%u, peerCands=%zu, raw=%s)",
                     attempt, static_cast<int>(localRole), m_LocalPortTs, peerCandidates.size(),
                     peerCandidatesJson ? peerCandidatesJson : "null");

        // Collect unique peer public IPv4 egress blades (up to 4) + NAT type/stride hints
        std::vector<nat::PeerNatTarget> birthdayTargets;
        nat::NatMappingKind peerNatKind = nat::NatMappingKind::Unknown;
        for (const auto& c : peerCandidates)
        {
            if (c.tier != 3 || c.addr.ss_family != AF_INET) continue;
            if (c.natKind != nat::NatMappingKind::Unknown && peerNatKind == nat::NatMappingKind::Unknown)
            {
                peerNatKind = c.natKind;
            }
            const auto* sa4 = reinterpret_cast<const sockaddr_in*>(&c.addr);
            const uint32_t ipHost = ntohl(sa4->sin_addr.s_addr);
            bool seenIp = false;
            for (const auto& bt : birthdayTargets)
            {
                if (bt.ipHost == ipHost)
                {
                    seenIp = true;
                    break;
                }
            }
            if (!seenIp && birthdayTargets.size() < 4)
            {
                birthdayTargets.push_back({ipHost, ntohs(sa4->sin_port), c.natKind, c.portStride});
            }
        }

        // Immediate attempt-1 neighbor + stride-guided port prediction for sequential symmetric/CGNAT,
        // expanding to wider strided offsets on attempt >= 2.
        if (!peerCandidates.empty())
        {
            static constexpr int kAttempt1Offsets[] = {1, 2, 3, -1};
            static constexpr int kAttempt2Offsets[] = {-1, 1, 2, -2, 3, -3, 4, -4, 5, 6, 8, -8, 12, -12, 16, -16};
            const int* offsets = (attempt == 1) ? kAttempt1Offsets : kAttempt2Offsets;
            const size_t offsetCount = (attempt == 1)
                                           ? (sizeof(kAttempt1Offsets) / sizeof(kAttempt1Offsets[0]))
                                           : (sizeof(kAttempt2Offsets) / sizeof(kAttempt2Offsets[0]));
            std::vector<CandidateEndpoint> expanded;
            auto appendExpandedPort = [&](const CandidateEndpoint& baseCand, int p)
            {
                if (p < 1024 || p > 65535) return;
                CandidateEndpoint extra = baseCand;
                reinterpret_cast<sockaddr_in*>(&extra.addr)->sin_port = htons(static_cast<uint16_t>(p));
                for (const auto& cur : peerCandidates)
                {
                    if (IsSameAddr(cur.addr, extra.addr)) return;
                }
                for (const auto& cur : expanded)
                {
                    if (IsSameAddr(cur.addr, extra.addr)) return;
                }
                expanded.push_back(extra);
            };
            for (size_t i = 0; i < primaryCandCount; ++i)
            {
                const auto& c = peerCandidates[i];
                if (c.tier != 3 || c.addr.ss_family != AF_INET) continue;
                const auto* baseSa = reinterpret_cast<const sockaddr_in*>(&c.addr);
                const int basePort = ntohs(baseSa->sin_port);
                if (c.natKind == nat::NatMappingKind::SymmetricSequential && c.portStride != 0)
                {
                    const int st = std::clamp(c.portStride, -32, 32);
                    for (int k = 1; k <= 6; ++k)
                    {
                        appendExpandedPort(c, basePort + k * st);
                        if (k <= 3)
                        {
                            appendExpandedPort(c, basePort + k * st + 1);
                            appendExpandedPort(c, basePort + k * st - 1);
                        }
                    }
                }
                for (size_t oi = 0; oi < offsetCount; ++oi)
                {
                    appendExpandedPort(c, basePort + offsets[oi]);
                }
            }
            for (auto& ex : expanded)
            {
                peerCandidates.push_back(std::move(ex));
            }
        }

        bool hasTier0 = false, hasTier1 = false, hasTier2 = false, hasTier3 = false;
        {
            std::string pTs4, pLan4, pPub6, pSrflx;
            for (const auto& c : peerCandidates)
            {
                std::string s = SockAddrToString(c.addr);
                if (c.tier == 0)
                {
                    hasTier0 = true;
                    if (pTs4.empty()) pTs4 = s;
                }
                else if (c.tier == 1)
                {
                    hasTier1 = true;
                    if (pLan4.empty() && c.type != "loopback") pLan4 = s;
                }
                else if (c.tier == 2 && m_Sock6 != INVALID_SOCKET)
                {
                    hasTier2 = true;
                    if (pPub6.empty()) pPub6 = s;
                }
                else if (c.tier == 3)
                {
                    hasTier3 = true;
                    if (pSrflx.empty()) pSrflx = s;
                }
            }
            std::lock_guard<std::mutex> sl(m_StatsMutex);
            m_RemotePeerHintStr = !pTs4.empty()
                                      ? pTs4
                                      : (!pLan4.empty() ? pLan4 : (!pPub6.empty() ? pPub6 : pSrflx));
        }

        if (peerCandidates.empty())
        {
            OSM_LOG_ERROR("No valid direct/P2P peer candidates (carrier NAT/invalid addresses filtered)");
            return false;
        }

        if (attempt >= 2 && m_HasStunKeepaliveAddr)
        {
            uint8_t keepReq[20]{};
            uint64_t reqId = NowMicros();
            keepReq[1] = 0x01;
            keepReq[4] = 0x21;
            keepReq[5] = 0x12;
            keepReq[6] = 0xA4;
            keepReq[7] = 0x42;
            memcpy(keepReq + 8, &reqId, 8);
            memcpy(keepReq + 16, m_NoncePrefix, 4);
            sockaddr_storage stunSs{};
            memcpy(&stunSs, &m_StunKeepaliveAddr, sizeof(sockaddr_in));
            RawSendTo(m_Sock4, stunSs, sizeof(sockaddr_in), keepReq, sizeof(keepReq));
        }

        uint8_t punchPkt[24]{};
        memcpy(punchPkt, proto::kMagic, 4);
        punchPkt[4] = proto::kVersion;
        punchPkt[5] = static_cast<uint8_t>(proto::WireMsgType::Punch);
        punchPkt[6] = static_cast<uint8_t>(localRole);
        memcpy(punchPkt + 8, m_SessionToken, 16);

        uint8_t punchAckPkt[24]{};
        memcpy(punchAckPkt, proto::kMagic, 4);
        punchAckPkt[4] = proto::kVersion;
        punchAckPkt[5] = static_cast<uint8_t>(proto::WireMsgType::PunchAck);
        punchAckPkt[6] = static_cast<uint8_t>(localRole);
        memcpy(punchAckPkt + 8, m_SessionToken, 16);

        const uint64_t tStart = NowMillis();
        const uint64_t tStartTier1 = (attempt == 1 && hasTier0) ? 25ULL : 0ULL;
        const uint64_t tStartTier2 = (attempt == 1 && (hasTier0 || hasTier1)) ? 45ULL : 0ULL;
        const uint64_t tStartTier3 = (attempt == 1) ? (tStartTier2 + (hasTier2 ? 70ULL : 0ULL)) : 0ULL;
        const bool fastAbortSymRand = nat::ShouldFastAbortSymmetricPair(
            m_LocalNatKind, peerNatKind, hasTier0 || hasTier1 || hasTier2);
        const uint64_t effectivePunchBudgetMs = fastAbortSymRand
                                                    ? static_cast<uint64_t>((std::min)(std::max(500, punchTimeoutMs), 900))
                                                    : static_cast<uint64_t>(std::max(500, punchTimeoutMs));
        if (fastAbortSymRand)
        {
            OSM_LOG_INFO("Both peers detected as random-symmetric NAT with no LAN/TS/IPv6 paths; capping blind UDP spray to %llums for fast Relay/WebRTC fallback",
                         static_cast<unsigned long long>(effectivePunchBudgetMs));
        }
        const uint64_t deadline = tStart + effectivePunchBudgetMs;

        uint64_t lastBlastMs = 0;
        uint64_t lastStunKaMs = 0;
        uint64_t ackGraceDeadline = 0;
        bool receivedPunch = false;
        bool receivedAck = false;
        int bestTier = 99;
        uint32_t bestRttMs = UINT32_MAX;
        sockaddr_storage bestPeer{};
        int bestPeerLen = 0;
        SOCKET bestSock = INVALID_SOCKET;
        std::vector<uint64_t> candLastSendUs(peerCandidates.size(), 0ULL);

        // Progressive low-TTL pre-punch steps (opens local NAT pinhole before hitting remote strict firewall)
        static constexpr int kLowTtlSteps[5] = {2, 3, 4, 6, 9};
        int wanBlastCount = 0;

        // fastp2p-grade persistent NAT4 <-> NAT4 Multi-Socket Birthday Attack pool:
        // - Expands to 192 ephemeral sockets (~95%+ Cone <-> Random-Symmetric collision odds)
        // - Persists across Attempt 1 -> Attempt 2 inside m_BirthdaySocks so opened NAT pinholes survive!
        // - Uses stride-guided + 1:1 interleaved CSPRNG random spray across up to 4 multi-egress blades
        // - Micro-burst paced (24 packets / pause) to avoid triggering residential ONT flood limiters.
        std::vector<nat::SprayTarget> birthdaySprayTargets;
        size_t birthdaySprayCursor = 0;
        size_t birthdaySockCursor = 0;
        bool birthdayActivated = !m_BirthdaySocks.empty();

        auto buildBirthdaySchedule = [&]()
        {
            if (birthdayTargets.empty()) return;
            std::vector<nat::SprayTarget> excludeList;
            excludeList.reserve(peerCandidates.size());
            for (const auto& c : peerCandidates)
            {
                if (c.tier == 3 && c.addr.ss_family == AF_INET)
                {
                    const auto* sa4 = reinterpret_cast<const sockaddr_in*>(&c.addr);
                    excludeList.push_back({ntohl(sa4->sin_addr.s_addr), ntohs(sa4->sin_port)});
                }
            }
            std::vector<uint16_t> randWords(1280, 0);
            if (!BCRYPT_SUCCESS(BCryptGenRandom(nullptr, reinterpret_cast<PUCHAR>(randWords.data()),
                                                static_cast<ULONG>(randWords.size() * sizeof(uint16_t)),
                                                BCRYPT_USE_SYSTEM_PREFERRED_RNG)))
            {
                uint64_t seed = NowMicros() ^ static_cast<uint64_t>(GetCurrentProcessId());
                for (auto& rp : randWords)
                {
                    seed = seed * 6364136223846793005ULL + 1442695040888963407ULL;
                    rp = static_cast<uint16_t>(seed >> 33);
                }
            }
            birthdaySprayTargets = nat::BuildSmartBirthdaySpraySchedule(
                birthdayTargets, excludeList, randWords.data(), randWords.size(), 1280);
        };

        if (birthdayActivated)
        {
            buildBirthdaySchedule();
        }

        auto activateBirthdayPool = [&]()
        {
            if (birthdayActivated || birthdayTargets.empty()) return;
            birthdayActivated = true;

            static constexpr size_t kBirthdaySockCount = 192;
            m_BirthdaySocks.reserve(kBirthdaySockCount);
            while (m_BirthdaySocks.size() < kBirthdaySockCount)
            {
                SOCKET bs = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
                if (bs == INVALID_SOCKET) break;
                int bufSz = 128 * 1024;
                setsockopt(bs, SOL_SOCKET, SO_RCVBUF, reinterpret_cast<const char*>(&bufSz), sizeof(bufSz));
                setsockopt(bs, SOL_SOCKET, SO_SNDBUF, reinterpret_cast<const char*>(&bufSz), sizeof(bufSz));
                BOOL newBehavior = FALSE;
                DWORD bytesRet = 0;
                WSAIoctl(bs, SIO_UDP_CONNRESET, &newBehavior, sizeof(newBehavior), nullptr, 0, &bytesRet, nullptr,
                         nullptr);
                sockaddr_in bAddr{};
                bAddr.sin_family = AF_INET;
                bAddr.sin_addr.s_addr = INADDR_ANY;
                bAddr.sin_port = 0;
                if (bind(bs, reinterpret_cast<const sockaddr*>(&bAddr), sizeof(bAddr)) == SOCKET_ERROR)
                {
                    closesocket(bs);
                    continue;
                }
                u_long nb = 1;
                ioctlsocket(bs, FIONBIO, &nb);
                m_BirthdaySocks.push_back(bs);
            }

            buildBirthdaySchedule();

            OSM_LOG_INFO("Symmetric NAT birthday punch activated (persistentPool=%zu sockets, sprayTargets=%zu, egressBlades=%zu, peerNat=%s)",
                         m_BirthdaySocks.size(), birthdaySprayTargets.size(), birthdayTargets.size(),
                         nat::NatMappingKindToString(peerNatKind));
        };

        std::vector<WSAPOLLFD> pollFds;
        pollFds.reserve(208);

        while (!m_Closed.load())
        {
            uint64_t now = NowMillis();
            if (now >= deadline) break;
            if (ackGraceDeadline > 0 && now >= ackGraceDeadline) break;

            uint64_t elapsed = now - tStart;
            const bool peerIsSymmetric =
                peerNatKind == nat::NatMappingKind::SymmetricSequential ||
                peerNatKind == nat::NatMappingKind::SymmetricRandom ||
                peerNatKind == nat::NatMappingKind::MultiEgress ||
                m_LocalNatKind == nat::NatMappingKind::SymmetricSequential ||
                m_LocalNatKind == nat::NatMappingKind::SymmetricRandom ||
                m_LocalNatKind == nat::NatMappingKind::MultiEgress;
            const uint64_t birthdayTriggerMs = peerIsSymmetric ? 180ULL : 420ULL;
            if (!birthdayActivated && hasTier3 && !receivedPunch && (attempt >= 2 || elapsed >= birthdayTriggerMs))
            {
                activateBirthdayPool();
            }

            const uint64_t blastIntervalMs = elapsed < 300ULL ? 20ULL : (elapsed < 1000ULL ? 40ULL : 75ULL);
            if (lastBlastMs == 0 || now - lastBlastMs >= blastIntervalMs)
            {
                lastBlastMs = now;
                bool sentWanThisBlast = false;
                for (size_t idx = 0; idx < peerCandidates.size(); ++idx)
                {
                    const auto& cand = peerCandidates[idx];
                    if (cand.tier == 1 && elapsed < tStartTier1) continue;
                    if (cand.tier == 2 && (elapsed < tStartTier2 || m_Sock6 == INVALID_SOCKET)) continue;
                    if (cand.tier == 3 && elapsed < tStartTier3) continue;

                    SOCKET txSock = (cand.addr.ss_family == AF_INET6)
                                        ? m_Sock6
                                        : ((cand.tier == 0 && m_SockTs != INVALID_SOCKET) ? m_SockTs : m_Sock4);
                    if (txSock == INVALID_SOCKET) continue;

                    if (cand.tier >= 2)
                    {
                        sentWanThisBlast = true;
                        // Progressive low-TTL pre-punch on first 5 WAN blasts for primary endpoints
                        if (wanBlastCount < 5 && idx < primaryCandCount)
                        {
                            RawSendToWithTtl(txSock, cand.addr, cand.addrLen,
                                             punchPkt, sizeof(punchPkt), kLowTtlSteps[wanBlastCount]);
                        }
                        if (wanBlastCount == 0)
                        {
                            // Blast 0 uses low TTL only to open local NAT pinhole cleanly without
                            // tripping strict remote firewalls; full TTL begins immediately on blast 1 (~20ms later).
                            continue;
                        }
                    }

                    candLastSendUs[idx] = NowMicros();
                    RawSendTo(txSock, cand.addr, cand.addrLen, punchPkt, sizeof(punchPkt));
                }
                if (sentWanThisBlast)
                {
                    ++wanBlastCount;
                }

                // Birthday multi-socket outbound pinholes + stride/interleaved-random spray across all egress blades
                if (birthdayActivated && !receivedPunch && !m_BirthdaySocks.empty() && !birthdayTargets.empty())
                {
                    uint32_t microBurstSent = 0;
                    auto paceMicroBurst = [&]()
                    {
                        if (++microBurstSent >= 24U)
                        {
                            microBurstSent = 0;
                            Sleep(1);
                        }
                    };

                    // Rotate 24 sockets per blast (full 192-socket pool opens all pinholes within 8 blasts)
                    const size_t batchSocks = (std::min)(m_BirthdaySocks.size(), static_cast<size_t>(24));
                    for (size_t k = 0; k < batchSocks; ++k)
                    {
                        SOCKET bs = m_BirthdaySocks[(birthdaySockCursor + k) % m_BirthdaySocks.size()];
                        const auto& bt = birthdayTargets[(birthdaySockCursor + k) % birthdayTargets.size()];
                        const int st = (bt.natKind == nat::NatMappingKind::SymmetricSequential && bt.stride != 0)
                                           ? std::clamp(bt.stride, -32, 32)
                                           : 1;
                        const int offs[2] = {0, st};
                        for (int off : offs)
                        {
                            int p = static_cast<int>(bt.basePort) + off;
                            if (p < 1024 || p > 65535) continue;
                            sockaddr_storage dst{};
                            auto* dst4 = reinterpret_cast<sockaddr_in*>(&dst);
                            dst4->sin_family = AF_INET;
                            dst4->sin_addr.s_addr = htonl(bt.ipHost);
                            dst4->sin_port = htons(static_cast<uint16_t>(p));
                            RawSendTo(bs, dst, sizeof(sockaddr_in), punchPkt, sizeof(punchPkt));
                            paceMicroBurst();
                        }
                    }
                    birthdaySockCursor = (birthdaySockCursor + batchSocks) % m_BirthdaySocks.size();

                    if (!birthdaySprayTargets.empty())
                    {
                        const size_t sprayBatch = (std::min)(birthdaySprayTargets.size(), static_cast<size_t>(24));
                        for (size_t k = 0; k < sprayBatch; ++k)
                        {
                            const auto& stg = birthdaySprayTargets[(birthdaySprayCursor + k) % birthdaySprayTargets.size()];
                            sockaddr_storage dst{};
                            auto* dst4 = reinterpret_cast<sockaddr_in*>(&dst);
                            dst4->sin_family = AF_INET;
                            dst4->sin_addr.s_addr = htonl(stg.ipHost);
                            dst4->sin_port = htons(stg.port);
                            SOCKET tx = (k < 12) ? m_Sock4 : m_BirthdaySocks[(birthdaySockCursor + k) % m_BirthdaySocks.size()];
                            RawSendTo(tx, dst, sizeof(sockaddr_in), punchPkt, sizeof(punchPkt));
                            paceMicroBurst();
                        }
                        birthdaySprayCursor = (birthdaySprayCursor + sprayBatch) % birthdaySprayTargets.size();
                    }
                }

                if (m_HasStunKeepaliveAddr && elapsed >= 450ULL && (lastStunKaMs == 0 || now - lastStunKaMs >= 350ULL))
                {
                    lastStunKaMs = now;
                    uint8_t keepReq[20]{};
                    uint64_t reqId = NowMicros();
                    keepReq[1] = 0x01;
                    keepReq[4] = 0x21;
                    keepReq[5] = 0x12;
                    keepReq[6] = 0xA4;
                    keepReq[7] = 0x42;
                    memcpy(keepReq + 8, &reqId, 8);
                    memcpy(keepReq + 16, m_NoncePrefix, 4);
                    sockaddr_storage stunSs{};
                    memcpy(&stunSs, &m_StunKeepaliveAddr, sizeof(sockaddr_in));
                    RawSendTo(m_Sock4, stunSs, sizeof(sockaddr_in), keepReq, sizeof(keepReq));
                }
                if (receivedPunch && bestSock != INVALID_SOCKET)
                {
                    RawSendTo(bestSock, bestPeer, bestPeerLen, punchAckPkt, sizeof(punchAckPkt));
                }
            }

            pollFds.clear();
            if (m_SockTs != INVALID_SOCKET) pollFds.push_back({m_SockTs, POLLRDNORM, 0});
            pollFds.push_back({m_Sock4, POLLRDNORM, 0});
            if (m_Sock6 != INVALID_SOCKET) pollFds.push_back({m_Sock6, POLLRDNORM, 0});
            for (SOCKET bs : m_BirthdaySocks)
            {
                if (bs != INVALID_SOCKET) pollFds.push_back({bs, POLLRDNORM, 0});
            }

            int sel = WSAPoll(pollFds.data(), static_cast<ULONG>(pollFds.size()), 10);
            if (sel > 0)
            {
                for (const auto& pfd : pollFds)
                {
                    if ((pfd.revents & POLLRDNORM) == 0) continue;
                    SOCKET rs = pfd.fd;
                    for (int drain = 0; drain < 32; ++drain)
                    {
                        uint8_t buf[2048];
                        sockaddr_storage from{};
                        int fromLen = sizeof(from);
                        int n = recvfrom(rs, reinterpret_cast<char*>(buf), sizeof(buf), 0,
                                         reinterpret_cast<sockaddr*>(&from), &fromLen);
                        if (n <= 0) break;
                        if (n >= 24 && memcmp(buf, proto::kMagic, 4) == 0 && buf[4] == proto::kVersion)
                        {
                            auto type = static_cast<proto::WireMsgType>(buf[5]);
                            if ((type == proto::WireMsgType::Punch || type == proto::WireMsgType::PunchAck) &&
                                memcmp(buf + 8, m_SessionToken, 16) == 0 &&
                                buf[6] != static_cast<uint8_t>(localRole))
                            {
                                int tier = ClassifySockAddrTier(from, m_PreferTailscale);
                                uint32_t measuredRttMs = 0;
                                const uint64_t rxUs = NowMicros();
                                for (size_t ci = 0; ci < peerCandidates.size(); ++ci)
                                {
                                    if (IsSameAddr(peerCandidates[ci].addr, from))
                                    {
                                        tier = peerCandidates[ci].tier;
                                        if (candLastSendUs[ci] > 0 && rxUs >= candLastSendUs[ci])
                                        {
                                            measuredRttMs = static_cast<uint32_t>(std::clamp<uint64_t>(
                                                (rxUs - candLastSendUs[ci]) / 1000ULL, 1ULL, 2000ULL));
                                        }
                                        break;
                                    }
                                }

                                RawSendTo(rs, from, fromLen, punchAckPkt, sizeof(punchAckPkt));

                                // RTT-aware initial tunnel selection:
                                // - Direct LAN IPv4 with lower/comparable RTT always beats Tailscale DERP.
                                // - Direct IPv6 / IPv4 P2P that is clearly faster (>=10ms lower RTT) beats
                                //   a congested/DERP Tailscale tunnel; otherwise preserve tier priority.
                                auto isBetterInitial = [&](int candTier, uint32_t candRtt, int curTier, uint32_t curRtt) -> bool
                                {
                                    if (curTier >= 99) return true;
                                    const bool candIsTs = (m_PreferTailscale && candTier == 0);
                                    const bool curIsTs = (m_PreferTailscale && curTier == 0);
                                    const bool candIsLan = (candTier == 1);
                                    const bool curIsLan = (curTier == 1);
                                    if (candIsLan && !curIsLan && candRtt > 0 && (curRtt == UINT32_MAX || candRtt <= curRtt + 5U))
                                    {
                                        return true;
                                    }
                                    if (curIsLan && !candIsLan && curRtt > 0 && (candRtt == 0 || curRtt <= candRtt + 5U))
                                    {
                                        return false;
                                    }
                                    if (curIsTs && !candIsTs && candRtt > 0 && curRtt != UINT32_MAX && candRtt + 10U < curRtt)
                                    {
                                        return true;
                                    }
                                    if (candIsTs && !curIsTs && curRtt != UINT32_MAX && candRtt > 0 && curRtt + 10U < candRtt)
                                    {
                                        return false;
                                    }
                                    if (candTier < curTier) return true;
                                    if (candTier == curTier && candRtt > 0 && candRtt < curRtt) return true;
                                    return false;
                                };

                                if (!receivedPunch || isBetterInitial(tier, measuredRttMs, bestTier, bestRttMs))
                                {
                                    bestTier = tier;
                                    if (measuredRttMs > 0) bestRttMs = measuredRttMs;
                                    bestPeer = from;
                                    bestPeerLen = fromLen;
                                    bestSock = rs;
                                    receivedPunch = true;
                                }
                                if (type == proto::WireMsgType::PunchAck)
                                {
                                    if (!receivedAck || isBetterInitial(tier, measuredRttMs, bestTier, bestRttMs))
                                    {
                                        receivedAck = true;
                                        bestTier = tier;
                                        if (measuredRttMs > 0) bestRttMs = measuredRttMs;
                                        bestPeer = from;
                                        bestPeerLen = fromLen;
                                        bestSock = rs;
                                    }
                                    const bool hasDirectAlternatives = hasTier1 || hasTier2 || hasTier3;
                                    const bool wonFastLan = (bestTier == 1 && bestRttMs <= 15U);
                                    if (wonFastLan || (!hasDirectAlternatives && bestTier == 0) ||
                                        (!hasTier0 && !hasTier1 && bestTier == 2))
                                    {
                                        ackGraceDeadline = NowMillis();
                                        break;
                                    }
                                    else if (ackGraceDeadline == 0)
                                    {
                                        // Give LAN/IPv6/IPv4 candidates a brief 120ms RTT-comparison window
                                        // when Tailscale replies first so direct low-RTT routes can win immediately.
                                        ackGraceDeadline = NowMillis() + ((bestTier == 0 && hasDirectAlternatives) ? 120ULL : 65ULL);
                                    }
                                }
                            }
                        }
                    }
                    if (ackGraceDeadline > 0 && NowMillis() >= ackGraceDeadline) break;
                }
            }
        }

        if (!receivedPunch || bestSock == INVALID_SOCKET)
        {
            OSM_LOG_WARN("Direct LAN/IPv6/P2P hole punch did not complete; eligible for cloud relay fallback");
            return false;
        }

        for (int i = 0; i < 3; ++i)
        {
            if (i > 0) Sleep(2);
            RawSendTo(bestSock, bestPeer, bestPeerLen, punchAckPkt, sizeof(punchAckPkt));
        }

        // If a birthday pool socket won the race, upgrade its buffers and transfer ownership to m_Sock4
        const bool wonOnBirthdaySock =
            (bestSock != m_Sock4 && bestSock != m_Sock6 && bestSock != m_SockTs);
        if (wonOnBirthdaySock)
        {
            ConfigureDirectUdpSocket(bestSock);
            sockaddr_in winSa{};
            int winSaLen = sizeof(winSa);
            if (getsockname(bestSock, reinterpret_cast<sockaddr*>(&winSa), &winSaLen) == 0)
            {
                m_LocalPort4 = ntohs(winSa.sin_port);
            }
            if (m_Sock4 != INVALID_SOCKET)
            {
                closesocket(m_Sock4);
            }
            m_Sock4 = bestSock;
            OSM_LOG_INFO("Birthday attack socket won P2P punch (localPort=%u -> peer=%s)",
                         m_LocalPort4, SockAddrToString(bestPeer).c_str());
        }
        // Release all non-winning birthday pool sockets now that direct P2P succeeded.
        ReleaseBirthdayPool(bestSock);

        {
            std::lock_guard<std::mutex> lock(m_PeerAddrMutex);
            m_PeerDirectAddr = bestPeer;
            m_PeerDirectAddrLen = bestPeerLen;
        }
        m_ActiveSock.store(bestSock, std::memory_order_release);
        uint16_t activePort = (bestSock == m_SockTs)
                                  ? m_LocalPortTs
                                  : ((bestSock == m_Sock6) ? m_LocalPort6 : m_LocalPort4);
        m_ActiveLocalPort.store(activePort);
        m_Route.store(RouteFromTier(bestTier));
        m_Connected.store(true);

        // Retain ALL standby UDP sockets (m_Sock4, m_Sock6, m_SockTs) and deduplicated primary peer
        // candidates for live background multi-tunnel RTT probing and seamless mid-session hot-switching.
        m_ProbePaths.clear();
        m_LastPathProbeTickMs = 0;
        m_LastPathProbeSendMs = 0;
        m_LastPathSwitchMs = NowMillis();
        m_LastInterfaceCheckMs = m_LastPathSwitchMs;
        m_PathProbeSeq = 0;
        m_ActiveProbeRttMs = (bestRttMs != UINT32_MAX) ? bestRttMs : 0U;
        m_ActiveProbePongMs = (bestRttMs != UINT32_MAX) ? m_LastPathSwitchMs : 0ULL;

        auto addProbePath = [&](const sockaddr_storage& addr, int addrLen, const std::string& type, int tier)
        {
            if (addrLen <= 0) return;
            for (const auto& existing : m_ProbePaths)
            {
                if (IsSameAddr(existing.addr, addr)) return;
            }
            ProbePathState ps{};
            ps.addr = addr;
            ps.addrLen = addrLen;
            ps.type = type;
            ps.tier = tier;
            ps.route = RouteFromTier(tier);
            ps.candidateId = static_cast<uint32_t>(m_ProbePaths.size() + 1);
            if (IsSameAddr(addr, bestPeer) && bestRttMs != UINT32_MAX)
            {
                ps.smoothedRttMs = static_cast<double>(bestRttMs);
                ps.lastRttMs = bestRttMs;
                ps.lastPongMs = m_LastPathSwitchMs;
                ps.probeSuccessCount = 1;
            }
            m_ProbePaths.push_back(std::move(ps));
        };

        addProbePath(bestPeer, bestPeerLen,
                     bestTier == 0 ? "ts4" : (bestTier == 1 ? "lan4" : (bestTier == 2 ? "pub6" : "srflx")),
                     bestTier);
        for (size_t i = 0; i < primaryCandCount && m_ProbePaths.size() < 12; ++i)
        {
            const auto& c = peerCandidates[i];
            if (c.type == "loopback") continue;
            addProbePath(c.addr, c.addrLen, c.type, c.tier);
        }

        auto configureActiveOrStandbySock = [](SOCKET s, bool isV6)
        {
            if (s == INVALID_SOCKET) return;
            u_long nonBlocking = 1;
            ioctlsocket(s, FIONBIO, &nonBlocking);
            // Keep DSCP at default Best-Effort (0x00 / WMM AC_BE). Marking high-bitrate
            // video UDP sockets with EF (0xB8 / WMM AC_VO) disables A-MPDU aggregation
            // and triggers AP voice-queue policing/drops on Wi-Fi LAN & P2P links.
            int tos = 0;
            if (isV6)
            {
                setsockopt(s, IPPROTO_IPV6, IPV6_TCLASS, reinterpret_cast<const char*>(&tos), sizeof(tos));
            }
            else
            {
                setsockopt(s, IPPROTO_IP, IP_TOS, reinterpret_cast<const char*>(&tos), sizeof(tos));
            }
        };
        configureActiveOrStandbySock(m_Sock4, false);
        configureActiveOrStandbySock(m_Sock6, true);
        configureActiveOrStandbySock(m_SockTs, false);

        // Keep non-Tailscale direct UDP sockets unconnected so recvfrom/sendto immediately
        // accepts peer NAT port rebinds and Wi-Fi<->5G path migrations with 0ms wait. Only pin
        // a single-path Tailscale TUN socket where virtual 100.64/10 addresses stay constant.
        if (m_ProbePaths.size() <= 1 && bestTier == 0)
        {
            if (connect(bestSock, reinterpret_cast<const sockaddr*>(&m_PeerDirectAddr), m_PeerDirectAddrLen) == 0)
            {
                m_UdpConnected.store(true, std::memory_order_release);
            }
            else
            {
                m_UdpConnected.store(false, std::memory_order_release);
            }
        }
        else
        {
            m_UdpConnected.store(false, std::memory_order_release);
        }
        m_LastAuthRxMs.store(NowMillis(), std::memory_order_relaxed);

        outTransportRoute = m_Route.load();
        outActiveEndpoint = SockAddrToString(m_PeerDirectAddr);
        if (m_KcpEnabled.load(std::memory_order_acquire))
        {
            StartKcp();
        }
        const char* routeLabel = outTransportRoute == 5
                                     ? "Tailscale Direct"
                                     : (outTransportRoute == 1
                                            ? "LAN-IPv4 Direct"
                                            : (outTransportRoute == 2 ? "IPv6 Direct" : "IPv4 P2P Direct"));
        OSM_LOG_INFO("%s established with %s (initRtt=%ums, standbyPaths=%zu)",
                     routeLabel, outActiveEndpoint.c_str(),
                     (bestRttMs == UINT32_MAX) ? 0U : bestRttMs,
                     m_ProbePaths.size() > 0 ? (m_ProbePaths.size() - 1) : 0U);
        return true;
    }

    namespace
    {
        bool DeriveDirectionalSubkey(const uint8_t masterKey[32], const char* label, uint8_t outSubkey[32])
        {
            BCRYPT_ALG_HANDLE hAlg = nullptr;
            BCRYPT_HASH_HANDLE hHash = nullptr;
            bool ok = false;

            if (BCRYPT_SUCCESS(
                BCryptOpenAlgorithmProvider(&hAlg, BCRYPT_SHA256_ALGORITHM, nullptr, BCRYPT_ALG_HANDLE_HMAC_FLAG)))
            {
                DWORD objLen = 0, cb = 0;
                if (BCRYPT_SUCCESS(
                        BCryptGetProperty(hAlg, BCRYPT_OBJECT_LENGTH, reinterpret_cast<PUCHAR>(&objLen), sizeof(objLen),
                            &cb, 0)) &&
                    objLen > 0)
                {
                    std::vector<uint8_t> hashObj(objLen, 0);
                    if (BCRYPT_SUCCESS(BCryptCreateHash(
                        hAlg, &hHash, hashObj.data(), objLen,
                        const_cast<PUCHAR>(masterKey), 32, 0)))
                    {
                        if (BCRYPT_SUCCESS(
                                BCryptHashData(hHash, reinterpret_cast<PUCHAR>(const_cast<char*>(label)), static_cast<
                                    ULONG>(strlen(label)), 0)) &&
                            BCRYPT_SUCCESS(BCryptFinishHash(hHash, outSubkey, 32, 0)))
                        {
                            ok = true;
                        }
                        BCryptDestroyHash(hHash);
                    }
                    SecureZeroMemory(hashObj.data(), hashObj.size());
                }
                BCryptCloseAlgorithmProvider(hAlg, 0);
            }
            return ok;
        }
    }

    bool OsmiumTransport::SetSessionKey(const uint8_t aesKey[32])
    {
        if (!aesKey) return false;
        std::lock_guard<std::mutex> lockSend(m_SendMutex);
        std::lock_guard<std::mutex> lockRecv(m_RecvCryptoMutex);

        if (m_EncKey)
        {
            BCryptDestroyKey(m_EncKey);
            m_EncKey = nullptr;
        }
        if (m_DecKey)
        {
            BCryptDestroyKey(m_DecKey);
            m_DecKey = nullptr;
        }
        if (!m_AesAlg)
        {
            NTSTATUS st = BCryptOpenAlgorithmProvider(&m_AesAlg, BCRYPT_AES_ALGORITHM, nullptr, 0);
            if (!BCRYPT_SUCCESS(st))
            {
                OSM_LOG_ERROR("BCryptOpenAlgorithmProvider failed: 0x%08X", st);
                return false;
            }
            st = BCryptSetProperty(
                m_AesAlg,
                BCRYPT_CHAINING_MODE,
                reinterpret_cast<PUCHAR>(const_cast<wchar_t*>(BCRYPT_CHAIN_MODE_GCM)),
                sizeof(BCRYPT_CHAIN_MODE_GCM),
                0);
            if (!BCRYPT_SUCCESS(st))
            {
                OSM_LOG_ERROR("BCryptSetProperty(GCM) failed: 0x%08X", st);
                return false;
            }
        }

        uint8_t c2hKey[32]{};
        uint8_t h2cKey[32]{};
        if (!DeriveDirectionalSubkey(aesKey, "OSM1-C2H-AES256-GCM", c2hKey) ||
            !DeriveDirectionalSubkey(aesKey, "OSM1-H2C-AES256-GCM", h2cKey))
        {
            SecureZeroMemory(c2hKey, sizeof(c2hKey));
            SecureZeroMemory(h2cKey, sizeof(h2cKey));
            return false;
        }

        const uint8_t* encBytes = (m_LocalRole == proto::PeerRole::Host) ? h2cKey : c2hKey;
        const uint8_t* decBytes = (m_LocalRole == proto::PeerRole::Host) ? c2hKey : h2cKey;
        memcpy(m_MasterKey, aesKey, 32);
        m_HasMasterKey = true;
        m_KeyDerivedRole = m_LocalRole;

        DWORD keyObjLen = 0, cbData = 0;
        NTSTATUS stLen = BCryptGetProperty(
            m_AesAlg,
            BCRYPT_OBJECT_LENGTH,
            reinterpret_cast<PUCHAR>(&keyObjLen),
            sizeof(keyObjLen),
            &cbData,
            0);
        if (!BCRYPT_SUCCESS(stLen) || keyObjLen == 0)
        {
            keyObjLen = 1024;
        }

        m_EncKeyObj.assign(keyObjLen, 0);
        m_DecKeyObj.assign(keyObjLen, 0);

        NTSTATUS st1 = BCryptGenerateSymmetricKey(
            m_AesAlg,
            &m_EncKey,
            m_EncKeyObj.data(),
            static_cast<ULONG>(m_EncKeyObj.size()),
            const_cast<PUCHAR>(encBytes),
            32,
            0);
        NTSTATUS st2 = BCryptGenerateSymmetricKey(
            m_AesAlg,
            &m_DecKey,
            m_DecKeyObj.data(),
            static_cast<ULONG>(m_DecKeyObj.size()),
            const_cast<PUCHAR>(decBytes),
            32,
            0);

        SecureZeroMemory(c2hKey, sizeof(c2hKey));
        SecureZeroMemory(h2cKey, sizeof(h2cKey));

        if (!BCRYPT_SUCCESS(st1) || !BCRYPT_SUCCESS(st2))
        {
            OSM_LOG_ERROR("BCryptGenerateSymmetricKey failed: enc=0x%08X dec=0x%08X", st1, st2);
            return false;
        }

        return true;
    }

    void OsmiumTransport::RefreshSessionKeyForRole()
    {
        uint8_t keyCopy[32]{};
        bool needRebind = false;
        {
            std::lock_guard<std::mutex> lockSend(m_SendMutex);
            std::lock_guard<std::mutex> lockRecv(m_RecvCryptoMutex);
            if (m_HasMasterKey && m_KeyDerivedRole != m_LocalRole)
            {
                memcpy(keyCopy, m_MasterKey, 32);
                needRebind = true;
            }
        }
        if (needRebind)
        {
            SetSessionKey(keyCopy);
            SecureZeroMemory(keyCopy, sizeof(keyCopy));
        }
    }

    bool OsmiumTransport::RawSendToWithTtl(SOCKET sock, const sockaddr_storage& target, int addrLen,
                                           const void* data, size_t len, int ttl)
    {
        if (sock == INVALID_SOCKET || m_Closed.load() || addrLen <= 0) return false;
        if (ttl <= 0 || ttl >= 64)
        {
            return RawSendTo(sock, target, addrLen, data, len);
        }

        int prevTtl = 64;
        int optLen = sizeof(prevTtl);
        bool isV6 = (target.ss_family == AF_INET6);
        if (isV6)
        {
            if (getsockopt(sock, IPPROTO_IPV6, IPV6_UNICAST_HOPS, reinterpret_cast<char*>(&prevTtl), &optLen) != 0 ||
                prevTtl <= 0)
            {
                prevTtl = 64;
            }
            setsockopt(sock, IPPROTO_IPV6, IPV6_UNICAST_HOPS, reinterpret_cast<const char*>(&ttl), sizeof(ttl));
        }
        else
        {
            if (getsockopt(sock, IPPROTO_IP, IP_TTL, reinterpret_cast<char*>(&prevTtl), &optLen) != 0 ||
                prevTtl <= 0)
            {
                prevTtl = 64;
            }
            setsockopt(sock, IPPROTO_IP, IP_TTL, reinterpret_cast<const char*>(&ttl), sizeof(ttl));
        }

        bool ok = RawSendTo(sock, target, addrLen, data, len);

        if (isV6)
        {
            setsockopt(sock, IPPROTO_IPV6, IPV6_UNICAST_HOPS, reinterpret_cast<const char*>(&prevTtl), sizeof(prevTtl));
        }
        else
        {
            setsockopt(sock, IPPROTO_IP, IP_TTL, reinterpret_cast<const char*>(&prevTtl), sizeof(prevTtl));
        }
        return ok;
    }

    bool OsmiumTransport::RawSendTo(SOCKET sock, const sockaddr_storage& target, int addrLen, const void* data,
                                    size_t len)
    {
        if (sock == INVALID_SOCKET || m_Closed.load() || addrLen <= 0) return false;
        const char* ptr = reinterpret_cast<const char*>(data);
        int iLen = static_cast<int>(len);
        int sent = sendto(sock, ptr, iLen, 0, reinterpret_cast<const sockaddr*>(&target), addrLen);
        for (int retry = 0; retry < 4 && sent == SOCKET_ERROR && WSAGetLastError() == WSAEWOULDBLOCK; ++retry)
        {
            SwitchToThread();
            sent = sendto(sock, ptr, iLen, 0, reinterpret_cast<const sockaddr*>(&target), addrLen);
        }
        if (sent != iLen)
        {
            const int err = (sent == SOCKET_ERROR) ? WSAGetLastError() : 0;
            m_LastTxErr.store(err, std::memory_order_relaxed);
            const uint64_t cnt = m_TxErrCount.fetch_add(1, std::memory_order_relaxed) + 1;
            if (cnt <= 5 || (cnt % 200) == 0)
            {
                OSM_LOG_WARN("OsmiumTransport RawSendTo failed (count=%llu, len=%d, sent=%d, wsa=%d)",
                             cnt, iLen, sent, err);
            }
            return false;
        }
        return true;
    }

    bool OsmiumTransport::EncryptFrameWithEncKey(const uint8_t* plain, size_t plainLen, uint8_t* outWire,
                                                 size_t& outWireLen)
    {
        if (!m_EncKey) return false;

        outWireLen = sizeof(proto::EncryptedFrameHeader) + plainLen;
        auto* hdr = reinterpret_cast<proto::EncryptedFrameHeader*>(outWire);
        memcpy(hdr->magic, proto::kMagic, 4);
        hdr->version = proto::kVersion;
        hdr->msgType = static_cast<uint8_t>(proto::WireMsgType::EncryptedData);

        const uint64_t seq64 = m_SendSequence.fetch_add(1, std::memory_order_relaxed);
        hdr->flags = static_cast<uint16_t>((seq64 >> 32) & 0xFFFFU);
        hdr->sequence = static_cast<uint32_t>(seq64 & 0xFFFFFFFFULL);

        memcpy(hdr->nonce, m_NoncePrefix, 4);
        hdr->nonce[4] = static_cast<uint8_t>(m_LocalRole);
        for (int i = 0; i < 7; ++i)
        {
            hdr->nonce[5 + i] = static_cast<uint8_t>((seq64 >> (i * 8)) & 0xFFU);
        }

        BCRYPT_AUTHENTICATED_CIPHER_MODE_INFO authInfo;
        BCRYPT_INIT_AUTH_MODE_INFO(authInfo);
        authInfo.pbNonce = hdr->nonce;
        authInfo.cbNonce = sizeof(hdr->nonce);
        authInfo.pbAuthData = reinterpret_cast<PUCHAR>(hdr);
        authInfo.cbAuthData = 12;
        authInfo.pbTag = hdr->tag;
        authInfo.cbTag = sizeof(hdr->tag);

        ULONG cbResult = 0;
        NTSTATUS st = BCryptEncrypt(
            m_EncKey,
            const_cast<PUCHAR>(plain),
            static_cast<ULONG>(plainLen),
            &authInfo,
            nullptr,
            0,
            outWire + sizeof(proto::EncryptedFrameHeader),
            static_cast<ULONG>(plainLen),
            &cbResult,
            0);

        return BCRYPT_SUCCESS(st);
    }

    bool OsmiumTransport::FramePlaintext(const uint8_t* plain, size_t plainLen, uint8_t* outWire, size_t& outWireLen)
    {
        outWireLen = sizeof(proto::EncryptedFrameHeader) + plainLen;
        auto* hdr = reinterpret_cast<proto::EncryptedFrameHeader*>(outWire);
        memset(hdr, 0, sizeof(*hdr));
        memcpy(hdr->magic, proto::kMagic, 4);
        hdr->version = proto::kVersion;
        hdr->msgType = static_cast<uint8_t>(proto::WireMsgType::PlainData);

        const uint64_t seq64 = m_SendSequence.fetch_add(1, std::memory_order_relaxed);
        hdr->flags = static_cast<uint16_t>((seq64 >> 32) & 0xFFFFU);
        hdr->sequence = static_cast<uint32_t>(seq64 & 0xFFFFFFFFULL);
        hdr->nonce[4] = static_cast<uint8_t>(m_LocalRole);
        for (int i = 0; i < 7; ++i)
        {
            hdr->nonce[5 + i] = static_cast<uint8_t>((seq64 >> (i * 8)) & 0xFFU);
        }

        if (plainLen > 0)
        {
            memcpy(outWire + sizeof(proto::EncryptedFrameHeader), plain, plainLen);
        }
        return true;
    }

    bool OsmiumTransport::RecordReceivedSequence(uint64_t seq)
    {
        constexpr uint64_t kWindowBits = 256ULL;
        auto isBitSet = [&](uint64_t b) -> bool
        {
            return (m_RecvWindow[b / 64ULL] & (1ULL << (b % 64ULL))) != 0ULL;
        };

        uint64_t newlyLost = 0;
        if (m_MaxRecvSeq == 0)
        {
            m_FirstRecvSeq = seq;
            m_MaxRecvSeq = seq;
            m_RecvWindow[0] = 1ULL;
            m_RecvWindow[1] = 0ULL;
            m_RecvWindow[2] = 0ULL;
            m_RecvWindow[3] = 0ULL;
        }
        else if (seq > m_MaxRecvSeq)
        {
            const uint64_t adv = seq - m_MaxRecvSeq;
            if (adv >= kWindowBits)
            {
                for (uint64_t b = 0; b < kWindowBits; ++b)
                {
                    if (!isBitSet(b) && m_MaxRecvSeq >= b && (m_MaxRecvSeq - b) >= m_FirstRecvSeq)
                    {
                        newlyLost++;
                    }
                }
                newlyLost += (adv - kWindowBits);
                m_RecvWindow[0] = 1ULL;
                m_RecvWindow[1] = 0ULL;
                m_RecvWindow[2] = 0ULL;
                m_RecvWindow[3] = 0ULL;
            }
            else
            {
                for (uint64_t b = kWindowBits - adv; b < kWindowBits; ++b)
                {
                    if (!isBitSet(b) && m_MaxRecvSeq >= b && (m_MaxRecvSeq - b) >= m_FirstRecvSeq)
                    {
                        newlyLost++;
                    }
                }
                const uint32_t wordShift = static_cast<uint32_t>(adv / 64ULL);
                const uint32_t bitShift = static_cast<uint32_t>(adv % 64ULL);
                uint64_t next[4]{};
                for (uint32_t i = 0; i < 4U; ++i)
                {
                    if (i + wordShift < 4U)
                    {
                        next[i + wordShift] |= (m_RecvWindow[i] << bitShift);
                    }
                    if (bitShift > 0U && i + wordShift + 1U < 4U)
                    {
                        next[i + wordShift + 1U] |= (m_RecvWindow[i] >> (64U - bitShift));
                    }
                }
                memcpy(m_RecvWindow, next, sizeof(m_RecvWindow));
                m_RecvWindow[0] |= 1ULL;
            }
            m_MaxRecvSeq = seq;
            m_MaxRecvSeqAtomic.store(seq, std::memory_order_relaxed);
            if (newlyLost > 0) m_LostPacketCount.fetch_add(newlyLost, std::memory_order_relaxed);
        }
        else
        {
            const uint64_t diff = m_MaxRecvSeq - seq;
            // Cloud Relay (WSS/TLS) and WebRTC (DTLS+SCTP) already provide transport-layer
            // replay protection, and WebRTC shares one sequence space across ordered _ctrlChannel
            // and unordered _mediaChannel: never reject delayed control/click packets when video
            // chunks advance m_MaxRecvSeq by >= 4096 during a brief SCTP retransmission.
            if (!m_RelayMode.load(std::memory_order_acquire))
            {
                if (diff >= 16384)
                {
                    m_SeqRejectCount.fetch_add(1, std::memory_order_relaxed);
                    return false;
                }
                if (diff < kWindowBits)
                {
                    const uint32_t w = static_cast<uint32_t>(diff / 64ULL);
                    const uint64_t bit = 1ULL << (diff % 64ULL);
                    if ((m_RecvWindow[w] & bit) != 0ULL)
                    {
                        m_SeqRejectCount.fetch_add(1, std::memory_order_relaxed);
                        return false;
                    }
                    m_RecvWindow[w] |= bit;
                }
            }
        }

        m_RecvPacketCount.fetch_add(1, std::memory_order_relaxed);

        const uint64_t nowMs = NowMillis();
        if (m_WinStartMs == 0)
        {
            m_WinStartMs = nowMs;
        }
        else if (nowMs - m_WinStartMs >= 1000ULL)
        {
            if (nowMs - m_WinStartMs >= 2000ULL)
            {
                m_PrevWinRecv = 0;
                m_PrevWinLost = 0;
            }
            else
            {
                m_PrevWinRecv = m_WinRecv;
                m_PrevWinLost = m_WinLost;
            }
            m_WinRecv = 0;
            m_WinLost = 0;
            m_WinStartMs = nowMs;
        }
        m_WinRecv += 1;
        m_WinLost += newlyLost;
        const uint64_t winTotal = m_WinRecv + m_PrevWinRecv + m_WinLost + m_PrevWinLost;
        const uint32_t pctX100 = (winTotal > 0)
                                     ? static_cast<uint32_t>((std::min<uint64_t>)(
                                         10000ULL, ((m_WinLost + m_PrevWinLost) * 10000ULL) / winTotal))
                                     : 0U;
        m_RecentLossX100.store(pctX100, std::memory_order_relaxed);
        return true;
    }

    bool OsmiumTransport::UnframePlaintext(const uint8_t* wire, size_t wireLen, std::vector<uint8_t>& outPlain)
    {
        if (wireLen < sizeof(proto::EncryptedFrameHeader)) return false;

        const auto* hdr = reinterpret_cast<const proto::EncryptedFrameHeader*>(wire);
        if (memcmp(hdr->magic, proto::kMagic, 4) != 0 ||
            hdr->version != proto::kVersion ||
            hdr->msgType != static_cast<uint8_t>(proto::WireMsgType::PlainData))
        {
            return false;
        }

        const uint8_t expectedPeerRole = (m_LocalRole == proto::PeerRole::Client)
                                             ? static_cast<uint8_t>(proto::PeerRole::Host)
                                             : static_cast<uint8_t>(proto::PeerRole::Client);
        if (hdr->nonce[4] != expectedPeerRole)
        {
            return false;
        }

        const uint64_t seq = (static_cast<uint64_t>(hdr->flags) << 32) | static_cast<uint64_t>(hdr->sequence);
        if (seq == 0) return false;
        for (int i = 0; i < 6; ++i)
        {
            if (hdr->nonce[5 + i] != static_cast<uint8_t>((seq >> (i * 8)) & 0xFFU))
            {
                return false;
            }
        }

        if (!RecordReceivedSequence(seq)) return false;

        size_t bodyLen = wireLen - sizeof(proto::EncryptedFrameHeader);
        outPlain.resize(bodyLen);
        if (bodyLen > 0)
        {
            memcpy(outPlain.data(), wire + sizeof(proto::EncryptedFrameHeader), bodyLen);
        }
        return true;
    }

    bool OsmiumTransport::DecryptFrame(const uint8_t* wire, size_t wireLen, std::vector<uint8_t>& outPlain)
    {
        if (wireLen < sizeof(proto::EncryptedFrameHeader)) return false;

        const auto* hdr = reinterpret_cast<const proto::EncryptedFrameHeader*>(wire);
        if (memcmp(hdr->magic, proto::kMagic, 4) != 0 ||
            hdr->version != proto::kVersion ||
            hdr->msgType != static_cast<uint8_t>(proto::WireMsgType::EncryptedData))
        {
            m_LastDecryptFailStage.store(1, std::memory_order_relaxed);
            m_DecryptFailCount.fetch_add(1, std::memory_order_relaxed);
            return false;
        }

        const uint8_t expectedPeerRole = (m_LocalRole == proto::PeerRole::Client)
                                             ? static_cast<uint8_t>(proto::PeerRole::Host)
                                             : static_cast<uint8_t>(proto::PeerRole::Client);
        if (hdr->nonce[4] != expectedPeerRole)
        {
            m_LastDecryptFailStage.store(2, std::memory_order_relaxed);
            m_DecryptFailCount.fetch_add(1, std::memory_order_relaxed);
            return false;
        }

        const uint64_t seq = (static_cast<uint64_t>(hdr->flags) << 32) | static_cast<uint64_t>(hdr->sequence);
        if (seq == 0)
        {
            m_LastDecryptFailStage.store(3, std::memory_order_relaxed);
            m_DecryptFailCount.fetch_add(1, std::memory_order_relaxed);
            return false;
        }
        for (int i = 0; i < 6; ++i)
        {
            if (hdr->nonce[5 + i] != static_cast<uint8_t>((seq >> (i * 8)) & 0xFFU))
            {
                m_LastDecryptFailStage.store(3, std::memory_order_relaxed);
                m_DecryptFailCount.fetch_add(1, std::memory_order_relaxed);
                return false;
            }
        }

        size_t cipherLen = wireLen - sizeof(proto::EncryptedFrameHeader);
        outPlain.resize(cipherLen);

        {
            std::lock_guard<std::mutex> lock(m_RecvCryptoMutex);
            if (!m_DecKey)
            {
                m_LastDecryptFailStage.store(4, std::memory_order_relaxed);
                m_DecryptFailCount.fetch_add(1, std::memory_order_relaxed);
                return false;
            }

            BCRYPT_AUTHENTICATED_CIPHER_MODE_INFO authInfo;
            BCRYPT_INIT_AUTH_MODE_INFO(authInfo);
            authInfo.pbNonce = const_cast<PUCHAR>(hdr->nonce);
            authInfo.cbNonce = sizeof(hdr->nonce);
            authInfo.pbAuthData = const_cast<PUCHAR>(wire);
            authInfo.cbAuthData = 12;
            authInfo.pbTag = const_cast<PUCHAR>(hdr->tag);
            authInfo.cbTag = sizeof(hdr->tag);

            ULONG cbResult = 0;
            NTSTATUS st = BCryptDecrypt(
                m_DecKey,
                const_cast<PUCHAR>(wire + sizeof(proto::EncryptedFrameHeader)),
                static_cast<ULONG>(cipherLen),
                &authInfo,
                nullptr,
                0,
                outPlain.data(),
                static_cast<ULONG>(cipherLen),
                &cbResult,
                0);

            if (!BCRYPT_SUCCESS(st))
            {
                m_LastDecryptFailStage.store(5, std::memory_order_relaxed);
                m_LastDecryptNtStatus.store(static_cast<uint32_t>(st), std::memory_order_relaxed);
                const uint64_t cnt = m_DecryptFailCount.fetch_add(1, std::memory_order_relaxed) + 1;
                if (cnt <= 5 || (cnt % 100) == 0)
                {
                    OSM_LOG_WARN("OsmiumTransport BCryptDecrypt failed (count=%llu, st=0x%08X, wireLen=%zu, seq=%llu)",
                                 cnt, static_cast<uint32_t>(st), wireLen, seq);
                }
                return false;
            }
            outPlain.resize(cbResult);
        }

        if (!RecordReceivedSequence(seq))
        {
            m_LastDecryptFailStage.store(6, std::memory_order_relaxed);
            return false;
        }
        return true;
    }

    bool OsmiumTransport::EnableRelay(
        const uint8_t sessionToken[16],
        proto::PeerRole localRole,
        RelaySendFunc sendFn,
        const char* endpointLabel)
    {
        if (!sessionToken || !sendFn || m_Closed.load()) return false;

        StopKcp();
        memcpy(m_SessionToken, sessionToken, 16);
        m_LocalRole = localRole;
        RefreshSessionKeyForRole();

        SOCKET s4 = m_Sock4;
        SOCKET s6 = m_Sock6;
        SOCKET sTs = m_SockTs;
        m_Sock4 = INVALID_SOCKET;
        m_Sock6 = INVALID_SOCKET;
        m_SockTs = INVALID_SOCKET;
        m_LocalPortTs = 0;
        m_TailscaleBindIp4 = 0;
        m_ActiveSock = INVALID_SOCKET;
        m_UdpConnected.store(false, std::memory_order_release);
        m_PunchAttemptCount = 0;
        ReleaseBirthdayPool(INVALID_SOCKET);
        if (s4 != INVALID_SOCKET) closesocket(s4);
        if (s6 != INVALID_SOCKET && s6 != s4) closesocket(s6);
        if (sTs != INVALID_SOCKET && sTs != s4 && sTs != s6) closesocket(sTs);

        {
            std::lock_guard<std::mutex> sl(m_SendMutex);
            if (m_SendSequence.load(std::memory_order_relaxed) == 0)
            {
                m_SendSequence.store(1, std::memory_order_relaxed);
            }
        }
        {
            std::lock_guard<std::mutex> rl(m_RecvCryptoMutex);
            m_FirstRecvSeq = 0;
            m_MaxRecvSeq = 0;
            memset(m_RecvWindow, 0, sizeof(m_RecvWindow));
            m_WinStartMs = 0;
            m_WinRecv = 0;
            m_WinLost = 0;
            m_PrevWinRecv = 0;
            m_PrevWinLost = 0;
            m_RecentLossX100.store(0, std::memory_order_relaxed);
            m_RecvPacketCount.store(0, std::memory_order_relaxed);
            m_LostPacketCount.store(0, std::memory_order_relaxed);
        }
        {
            std::lock_guard<std::mutex> ql(m_RelayRecvMutex);
            m_RelayRecvQueue.clear();
            m_RelayFreePool.clear();
        }
        {
            std::lock_guard<std::mutex> fnl(m_RelaySendMutex);
            m_RelaySendFn = std::move(sendFn);
        }
        {
            std::lock_guard<std::mutex> st(m_StatsMutex);
            m_RelayEndpointStr = (endpointLabel && *endpointLabel) ? endpointLabel : "Cloud Relay (WSS)";
        }

        m_ActiveLocalPort.store(0);
        m_Route.store(static_cast<int32_t>(TransportRoute::CloudRelay));
        m_RelayMode.store(true, std::memory_order_release);
        m_Connected.store(true, std::memory_order_release);
        OSM_LOG_INFO("OsmiumTransport switched to Cloud Relay (WSS) mode");
        return true;
    }

    bool OsmiumTransport::PushRelayPacket(const uint8_t* data, size_t len)
    {
        if (!m_RelayMode.load(std::memory_order_acquire) || m_Closed.load() || !data || len < 8 || len > 32768)
        {
            return false;
        }
        {
            std::lock_guard<std::mutex> ql(m_RelayRecvMutex);
            if (m_RelayRecvQueue.size() >= 8192)
            {
                const uint64_t drops = m_RelayQueueDropCount.fetch_add(1, std::memory_order_relaxed) + 1;
                if (drops <= 5 || (drops % 100) == 0)
                {
                    OSM_LOG_WARN("OsmiumTransport relay recv queue overflow (drops=%llu)", drops);
                }
                auto dropped = std::move(m_RelayRecvQueue.front());
                m_RelayRecvQueue.pop_front();
                if (m_RelayFreePool.size() < 256 && dropped.capacity() <= 36864)
                {
                    dropped.clear();
                    m_RelayFreePool.push_back(std::move(dropped));
                }
            }
            std::vector<uint8_t> buf;
            if (!m_RelayFreePool.empty())
            {
                buf = std::move(m_RelayFreePool.back());
                m_RelayFreePool.pop_back();
            }
            buf.assign(data, data + len);
            m_RelayRecvQueue.push_back(std::move(buf));
        }
        m_RelayRecvCv.notify_one();
        return true;
    }

    bool OsmiumTransport::PushRelayBatch(const uint8_t* batchData, size_t batchLen)
    {
        if (!m_RelayMode.load(std::memory_order_acquire) || m_Closed.load() || !batchData || batchLen < 10)
        {
            return false;
        }

        size_t pushed = 0;
        {
            std::lock_guard<std::mutex> ql(m_RelayRecvMutex);
            size_t pos = 0;
            while (pos + 2 <= batchLen)
            {
                const uint16_t pktLen = static_cast<uint16_t>(batchData[pos]) |
                    (static_cast<uint16_t>(batchData[pos + 1]) << 8);
                pos += 2;
                if (pktLen == 0 || pos + pktLen > batchLen) break;
                if (pktLen < 8 || pktLen > 32768)
                {
                    pos += pktLen;
                    continue;
                }

                if (m_RelayRecvQueue.size() >= 8192)
                {
                    auto dropped = std::move(m_RelayRecvQueue.front());
                    m_RelayRecvQueue.pop_front();
                    if (m_RelayFreePool.size() < 256 && dropped.capacity() <= 36864)
                    {
                        dropped.clear();
                        m_RelayFreePool.push_back(std::move(dropped));
                    }
                }

                std::vector<uint8_t> buf;
                if (!m_RelayFreePool.empty())
                {
                    buf = std::move(m_RelayFreePool.back());
                    m_RelayFreePool.pop_back();
                }
                buf.assign(batchData + pos, batchData + pos + pktLen);
                m_RelayRecvQueue.push_back(std::move(buf));
                pushed++;
                pos += pktLen;
            }
        }

        if (pushed > 0)
        {
            m_RelayRecvCv.notify_one();
            return true;
        }
        return false;
    }

    void OsmiumTransport::SetKcpEnabled(bool enabled)
    {
        m_KcpEnabled.store(enabled, std::memory_order_release);
        if (enabled)
        {
            if (m_Connected.load(std::memory_order_acquire) &&
                !m_RelayMode.load(std::memory_order_acquire) &&
                !m_Closed.load(std::memory_order_acquire))
            {
                StartKcp();
            }
        }
        else
        {
            StopKcp();
        }
    }

    void OsmiumTransport::StartKcp()
    {
        if (m_Closed.load(std::memory_order_acquire) ||
            !m_Connected.load(std::memory_order_acquire) ||
            m_RelayMode.load(std::memory_order_acquire))
        {
            return;
        }

        bool needLaunch = false;
        {
            std::lock_guard<std::mutex> kl(m_KcpMutex);
            const int32_t activeRoute = m_Route.load(std::memory_order_relaxed);
            bool hasTailscaleCandidate =
                (activeRoute == static_cast<int32_t>(TransportRoute::Tailscale));
            for (const auto& pp : m_ProbePaths)
            {
                if (pp.route == static_cast<int32_t>(TransportRoute::Tailscale))
                {
                    hasTailscaleCandidate = true;
                    break;
                }
            }
            // Use 1080B KCP MTU across ALL non-LAN routes (Tailscale, Public IPv6, WAN P2P, Relay)
            // so 1280B TUN/WireGuard, 464XLAT cellular, and PPPoE WAN links never suffer PMTUD blackholes
            // or Windows/Android MTU asymmetry. Keep full 1180B MTU on pure LAN without Tailscale.
            const bool isPureLan =
                (activeRoute == static_cast<int32_t>(TransportRoute::LanIPv4)) && !hasTailscaleCandidate;
            const uint32_t kcpMtu = isPureLan ? proto::kKcpMtu : 1080U;
            const uint32_t auxWnd = isPureLan ? 2048U : 1024U;
            if (!m_KcpCtrl)
            {
                m_KcpCtrl = std::make_unique<kcp::KcpSession>(proto::kKcpConvControl);
                m_KcpCtrl->SetMtu(kcpMtu);
                m_KcpCtrl->SetNoDelay(1, 10, 2, 1);
                m_KcpCtrl->SetMinRto(20);
                m_KcpCtrl->SetWndSize(256, 256);
            }
            if (!m_KcpAux)
            {
                m_KcpAux = std::make_unique<kcp::KcpSession>(proto::kKcpConvAux);
                m_KcpAux->SetMtu(kcpMtu);
                // BBR + RACK congestion control (nocwnd=0); match Android's 1024-seg receive window on
                // WAN/Tailscale to avoid socket buffer overrun while keeping 2048-seg saturation on LAN.
                m_KcpAux->SetNoDelay(1, 5, 3, 0);
                m_KcpAux->SetMinRto(40);
                m_KcpAux->SetWndSize(auxWnd, auxWnd);
                m_KcpAux->SetMaxQueued(auxWnd);
            }
            m_KcpStop = false;
            m_KcpActive.store(true, std::memory_order_release);
            if (!m_KcpPumpThread.joinable())
            {
                needLaunch = true;
            }
        }
        if (needLaunch)
        {
            m_KcpPumpThread = std::thread(&OsmiumTransport::KcpPumpLoop, this);
        }
        m_KcpPumpCv.notify_one();
    }

    void OsmiumTransport::StopKcp()
    {
        m_KcpActive.store(false, std::memory_order_release);
        std::thread pumpToJoin;
        {
            std::lock_guard<std::mutex> kl(m_KcpMutex);
            m_KcpStop = true;
            if (m_KcpPumpThread.joinable())
            {
                pumpToJoin = std::move(m_KcpPumpThread);
            }
        }
        m_KcpPumpCv.notify_all();
        if (pumpToJoin.joinable())
        {
            if (pumpToJoin.get_id() == std::this_thread::get_id())
            {
                pumpToJoin.detach();
            }
            else
            {
                pumpToJoin.join();
            }
        }
        {
            std::lock_guard<std::mutex> kl(m_KcpMutex);
            m_KcpCtrl.reset();
            m_KcpAux.reset();
            m_KcpDeliveredQueue.clear();
        }
    }

    uint32_t OsmiumTransport::EffectiveAuxFlushCap() const
    {
        const uint64_t nowMs = NowMillis();
        const uint64_t lastVidMs = m_LastVideoTxMs.load(std::memory_order_relaxed);
        const bool videoActive = (lastVidMs != 0 && nowMs >= lastVidMs && (nowMs - lastVidMs) < 1500ULL);
        const int32_t route = m_Route.load(std::memory_order_relaxed);
        if (videoActive)
        {
            // Keep bulk KCP micro-bursts tiny while real-time video is streaming so
            // NAT/router queues never tail-drop video frames or spike RTT.
            if (route == static_cast<int32_t>(TransportRoute::LanIPv4)) return 12U;
            if (route == static_cast<int32_t>(TransportRoute::Tailscale)) return 6U;
            return 4U;
        }
        if (route == static_cast<int32_t>(TransportRoute::LanIPv4)) return 64U;
        if (route == static_cast<int32_t>(TransportRoute::Tailscale)) return 32U;
        // WAN P2P (IPv4/IPv6): cap burst size so residential NAT routers (16-64 pkt buffers)
        // and Windows NDIS throttling never tail-drop entire KCP bursts.
        return 16U;
    }

    void OsmiumTransport::SendKcpSegments(const std::vector<std::vector<uint8_t>>& segments, bool allowPacingSleep)
    {
        if (segments.empty() || m_Closed.load(std::memory_order_acquire) || m_RelayMode.load(std::memory_order_acquire))
        {
            return;
        }
        const uint64_t nowMs = NowMillis();
        const uint64_t lastVidMs = m_LastVideoTxMs.load(std::memory_order_relaxed);
        const bool videoActive = (lastVidMs != 0 && nowMs >= lastVidMs && (nowMs - lastVidMs) < 1500ULL);
        const int32_t route = m_Route.load(std::memory_order_relaxed);
        const bool paceWan = allowPacingSleep && (route != static_cast<int32_t>(TransportRoute::LanIPv4));
        const size_t paceStride = videoActive ? 4U : 8U;
        const int paceUs = videoActive
            ? ((route == static_cast<int32_t>(TransportRoute::Tailscale)) ? 260 : 380)
            : ((route == static_cast<int32_t>(TransportRoute::Tailscale)) ? 120 : 180);
        alignas(8) uint8_t pktBuf[sizeof(proto::AppPacketHeader) + 2048];
        size_t sentInBurst = 0;
        for (const auto& seg : segments)
        {
            if (seg.empty()) continue;
            if (paceWan && sentInBurst > 0 && (sentInBurst % paceStride) == 0U)
            {
                std::this_thread::sleep_for(std::chrono::microseconds(paceUs));
            }
            m_KcpTxSegCount.fetch_add(1, std::memory_order_relaxed);
            if (seg.size() <= 2048)
            {
                memset(pktBuf, 0, sizeof(proto::AppPacketHeader));
                memcpy(pktBuf + sizeof(proto::AppPacketHeader), seg.data(), seg.size());
                SendRawEncrypted(proto::AppPacketType::KcpSegment, pktBuf,
                                 sizeof(proto::AppPacketHeader) + seg.size());
            }
            else
            {
                std::vector<uint8_t> dynBuf(sizeof(proto::AppPacketHeader) + seg.size(), 0);
                memcpy(dynBuf.data() + sizeof(proto::AppPacketHeader), seg.data(), seg.size());
                SendRawEncrypted(proto::AppPacketType::KcpSegment, dynBuf.data(), dynBuf.size());
            }
            ++sentInBurst;
        }
    }

    void OsmiumTransport::KcpPumpLoop()
    {
        // Hold 1ms Windows multimedia timer resolution so standalone file transfers
        // without an active video session never suffer 15.6ms timer quantization stalls.
        ScopedTransportHighResTimer highResTimer;
        while (!m_Closed.load(std::memory_order_acquire))
        {
            std::vector<std::vector<uint8_t>> ctrlSegs;
            std::vector<std::vector<uint8_t>> auxSegs;
            {
                std::unique_lock<std::mutex> kl(m_KcpMutex);
                if (m_KcpStop || !m_KcpActive.load(std::memory_order_acquire))
                {
                    break;
                }
                const uint32_t nowMs = static_cast<uint32_t>(NowMillis());
                if (m_KcpCtrl)
                {
                    m_KcpCtrl->Update(nowMs, ctrlSegs, 0U);
                }
                if (m_KcpAux)
                {
                    const uint64_t fullNowMs = NowMillis();
                    const uint64_t lastVidMs = m_LastVideoTxMs.load(std::memory_order_relaxed);
                    const bool videoActive =
                        (lastVidMs != 0 && fullNowMs >= lastVidMs && (fullNowMs - lastVidMs) < 1500ULL);
                    const int32_t route = m_Route.load(std::memory_order_relaxed);
                    const uint32_t yieldCwnd =
                        (route == static_cast<int32_t>(TransportRoute::LanIPv4)) ? 160U : 48U;
                    m_KcpAux->SetVideoYieldMode(videoActive, yieldCwnd);
                    m_KcpAux->Update(nowMs, auxSegs, EffectiveAuxFlushCap());
                }
                if (ctrlSegs.empty() && auxSegs.empty())
                {
                    uint32_t nextMs = nowMs + 10U;
                    if (m_KcpCtrl)
                    {
                        const uint32_t cNext = m_KcpCtrl->Check(nowMs);
                        if (static_cast<int32_t>(cNext - nextMs) < 0) nextMs = cNext;
                    }
                    if (m_KcpAux)
                    {
                        const uint32_t aNext = m_KcpAux->Check(nowMs);
                        if (static_cast<int32_t>(aNext - nextMs) < 0) nextMs = aNext;
                    }
                    const bool auxBusy = m_KcpAux && (m_KcpAux->WaitSnd() > 0 || m_KcpAux->AckCount() > 0);
                    const int32_t diff = static_cast<int32_t>(nextMs - nowMs);
                    const uint32_t sleepMs = static_cast<uint32_t>(
                        std::clamp<int32_t>(diff, auxBusy ? 1 : 2, auxBusy ? 5 : 15));
                    m_KcpPumpCv.wait_for(kl, std::chrono::milliseconds(sleepMs));
                }
            }
            if (!ctrlSegs.empty())
            {
                SendKcpSegments(ctrlSegs, false);
            }
            if (!auxSegs.empty())
            {
                SendKcpSegments(auxSegs, true);
            }
        }
    }

    bool OsmiumTransport::HandleIncomingKcpSegment(
        const uint8_t* segData,
        size_t segLen,
        std::vector<uint8_t>& outPlaintext)
    {
        if (!segData || segLen < kcp::kOverhead || m_RelayMode.load(std::memory_order_acquire))
        {
            return false;
        }
        const uint32_t conv = kcp::ReadConvLE(segData, segLen);
        if (conv != proto::kKcpConvControl && conv != proto::kKcpConvAux)
        {
            return false;
        }
        m_KcpRxSegCount.fetch_add(1, std::memory_order_relaxed);
        if (!m_KcpActive.load(std::memory_order_acquire))
        {
            SetKcpEnabled(true);
        }

        std::vector<std::vector<uint8_t>> ackSegs;
        bool delivered = false;
        {
            std::lock_guard<std::mutex> kl(m_KcpMutex);
            kcp::KcpSession* sess = (conv == proto::kKcpConvControl) ? m_KcpCtrl.get() : m_KcpAux.get();
            if (!sess) return false;
            const uint32_t nowMs = static_cast<uint32_t>(NowMillis());
            if (sess->Input(segData, segLen, nowMs) == 0)
            {
                std::vector<uint8_t> msg;
                while (sess->Recv(msg))
                {
                    if (!msg.empty())
                    {
                        m_KcpDeliveredQueue.push_back(std::move(msg));
                        msg.clear();
                    }
                }
                if (conv == proto::kKcpConvControl)
                {
                    sess->Flush(nowMs, ackSegs, 0U);
                }
                else
                {
                    const uint64_t fullNowMs = NowMillis();
                    const uint64_t lastVidMs = m_LastVideoTxMs.load(std::memory_order_relaxed);
                    const bool videoActive =
                        (lastVidMs != 0 && fullNowMs >= lastVidMs && (fullNowMs - lastVidMs) < 1500ULL);
                    if (videoActive)
                    {
                        // NEVER burst unpaced bulk file segments from the high-priority recv thread
                        // while live video is streaming; only drain pure ACKs when needed and let
                        // paced KcpPumpLoop handle bulk data smoothly.
                        if (sess->AckCount() >= 8U)
                        {
                            sess->Flush(nowMs, ackSegs, 2U);
                        }
                    }
                    else if (sess->AckCount() >= 8U || sess->WaitSnd() > 0)
                    {
                        sess->Flush(nowMs, ackSegs, EffectiveAuxFlushCap());
                    }
                }
            }
            if (!m_KcpDeliveredQueue.empty())
            {
                outPlaintext = std::move(m_KcpDeliveredQueue.front());
                m_KcpDeliveredQueue.pop_front();
                delivered = true;
            }
        }
        if (!ackSegs.empty())
        {
            SendKcpSegments(ackSegs, conv == proto::kKcpConvAux);
        }
        if (conv == proto::kKcpConvControl || conv == proto::kKcpConvAux || !ackSegs.empty())
        {
            m_KcpPumpCv.notify_one();
        }
        return delivered;
    }

    bool OsmiumTransport::SendEncrypted(
        proto::AppPacketType pktType,
        const void* payload,
        size_t payloadLen)
    {
        if (!payload || payloadLen < sizeof(proto::AppPacketHeader)) return false;
        const bool isRelay = m_RelayMode.load(std::memory_order_acquire);
        if (!m_Connected.load() || m_Closed.load() || (!isRelay && m_ActiveSock == INVALID_SOCKET)) return false;

        if (pktType == proto::AppPacketType::VideoChunk || pktType == proto::AppPacketType::VideoFecChunk)
        {
            m_LastVideoTxMs.store(NowMillis(), std::memory_order_relaxed);
        }

        if (!isRelay && m_KcpActive.load(std::memory_order_acquire))
        {
            const uint32_t conv = proto::SelectKcpChannel(pktType, payload, payloadLen);
            if (conv != 0)
            {
                std::vector<uint8_t> appMsg(payloadLen);
                memcpy(appMsg.data(), payload, payloadLen);
                appMsg[0] = static_cast<uint8_t>(pktType);

                std::vector<std::vector<uint8_t>> outSegs;
                bool sent = false;
                bool auxBackpressure = false;
                const uint64_t fullNowMs = NowMillis();
                const uint64_t lastVidMs = m_LastVideoTxMs.load(std::memory_order_relaxed);
                const bool videoActive =
                    (lastVidMs != 0 && fullNowMs >= lastVidMs && (fullNowMs - lastVidMs) < 1500ULL);
                {
                    std::lock_guard<std::mutex> kl(m_KcpMutex);
                    kcp::KcpSession* sess = (conv == proto::kKcpConvControl) ? m_KcpCtrl.get() : m_KcpAux.get();
                    if (sess)
                    {
                        const uint32_t nowMs = static_cast<uint32_t>(fullNowMs);
                        if (conv == proto::kKcpConvControl &&
                            (appMsg[1] & proto::kAppFlagHasActionSeq) == 0 &&
                            proto::IsDroppableStalePress(pktType, appMsg.data(), appMsg.size()) &&
                            sess->IsCongestedStale(nowMs, 48U, 1200U))
                        {
                            return true;
                        }
                        if (sess->Send(appMsg.data(), appMsg.size(), nowMs))
                        {
                            // While video is active, let paced KcpPumpLoop drain bulk conv=2 smoothly
                            // instead of firing unpaced bursts synchronously on the caller thread.
                            if (conv != proto::kKcpConvAux || !videoActive)
                            {
                                sess->Flush(nowMs, outSegs, (conv == proto::kKcpConvAux) ? EffectiveAuxFlushCap() : 0U);
                            }
                            sent = true;
                        }
                        else if (conv == proto::kKcpConvControl)
                        {
                            // Drain pending control segments first and retry once before ever falling
                            // back to raw UDP so mouse/key release events stay strictly ordered in KCP.
                            sess->Flush(nowMs, outSegs, 0U);
                            if (sess->Send(appMsg.data(), appMsg.size(), nowMs))
                            {
                                sess->Flush(nowMs, outSegs, 0U);
                                sent = true;
                            }
                        }
                        else if (conv == proto::kKcpConvAux)
                        {
                            // NEVER fall back to unreliable raw UDP when KCP aux queue is full:
                            // flush pending segments (unless video active -> let paced pump drain)
                            // and return false so AuxTransferChannel applies backpressure.
                            if (!videoActive)
                            {
                                sess->Flush(nowMs, outSegs, EffectiveAuxFlushCap());
                            }
                            auxBackpressure = true;
                        }
                    }
                }
                if (!outSegs.empty())
                {
                    SendKcpSegments(outSegs, conv == proto::kKcpConvAux);
                }
                if (sent)
                {
                    m_KcpPumpCv.notify_one();
                    return true;
                }
                if (auxBackpressure)
                {
                    m_KcpPumpCv.notify_one();
                    return false;
                }
            }
        }

        return SendRawEncrypted(pktType, payload, payloadLen);
    }

    bool OsmiumTransport::SendRawEncrypted(
        proto::AppPacketType pktType,
        const void* payload,
        size_t payloadLen)
    {
        if (!payload || payloadLen < sizeof(proto::AppPacketHeader)) return false;
        const bool isRelay = m_RelayMode.load(std::memory_order_acquire);
        const SOCKET activeSock = m_ActiveSock.load(std::memory_order_acquire);
        if (!m_Connected.load(std::memory_order_acquire) || m_Closed.load(std::memory_order_acquire) ||
            (!isRelay && activeSock == INVALID_SOCKET))
        {
            return false;
        }

        // Classify priority/drop hint for relay & WebRTC P2P transports (zero ABI break):
        //   0        : critical control (Ping/Pong/Input/Auth/Control/IDR)
        //  -1        : real-time audio (bounded low-latency lane, never HoL-blocks control)
        //  INT32_MIN : bulk AuxData (bounded dedicated lane with backpressure; never starves control/audio)
        //  <= -2     : video keyframe (group = -(frameId + 2))
        //  > 0       : droppable video P-frame (group = frameId)
        int32_t dropGroupId = 0;
        if (isRelay)
        {
            if (pktType == proto::AppPacketType::AudioFrame ||
                pktType == proto::AppPacketType::ClientMicAudioFrame)
            {
                dropGroupId = -1;
            }
            else if (pktType == proto::AppPacketType::AuxData)
            {
                dropGroupId = INT32_MIN;
            }
            else if (pktType == proto::AppPacketType::VideoChunk && payloadLen >= sizeof(proto::VideoChunkHeader))
            {
                const auto* vhdr = reinterpret_cast<const proto::VideoChunkHeader*>(payload);
                const uint32_t g = vhdr->frameId & 0x3FFFFFFFU;
                if (vhdr->isKeyFrame == 0)
                {
                    dropGroupId = static_cast<int32_t>(g == 0 ? 1U : g);
                }
                else
                {
                    dropGroupId = -static_cast<int32_t>(g + 2U);
                }
            }
        }

        constexpr size_t kFastStackPlainCap = 17408;
        alignas(16) uint8_t stackPlain[kFastStackPlainCap];
        alignas(16) uint8_t stackWire[sizeof(proto::EncryptedFrameHeader) + kFastStackPlainCap];
        std::vector<uint8_t> dynPlain;
        std::vector<uint8_t> dynWire;

        uint8_t* plainPtr = nullptr;
        uint8_t* wireBuf = nullptr;
        if (payloadLen <= kFastStackPlainCap)
        {
            plainPtr = stackPlain;
            wireBuf = stackWire;
        }
        else
        {
            dynPlain.resize(payloadLen);
            dynWire.resize(sizeof(proto::EncryptedFrameHeader) + payloadLen);
            plainPtr = dynPlain.data();
            wireBuf = dynWire.data();
        }

        memcpy(plainPtr, payload, payloadLen);
        reinterpret_cast<proto::AppPacketHeader*>(plainPtr)->type = static_cast<uint8_t>(pktType);

        size_t wireLen = 0;
        bool ok = false;
        if (isRelay)
        {
            {
                std::lock_guard<std::mutex> lock(m_SendMutex);
                const bool useEncryption = m_EncryptionEnabled.load(std::memory_order_acquire);
                if ((useEncryption && !m_EncKey) || m_Closed.load(std::memory_order_acquire))
                {
                    if (payloadLen <= 256 || pktType == proto::AppPacketType::AuthRequest)
                    {
                        SecureZeroMemory(plainPtr, payloadLen);
                    }
                    return false;
                }
                ok = useEncryption
                         ? EncryptFrameWithEncKey(plainPtr, payloadLen, wireBuf, wireLen)
                         : FramePlaintext(plainPtr, payloadLen, wireBuf, wireLen);
            }
            if (payloadLen <= 256 || pktType == proto::AppPacketType::AuthRequest)
            {
                SecureZeroMemory(plainPtr, payloadLen);
            }
            if (!ok) return false;

            RelaySendFunc fn;
            {
                std::lock_guard<std::mutex> rl(m_RelaySendMutex);
                fn = m_RelaySendFn;
            }
            if (!fn || m_Closed.load(std::memory_order_acquire)) return false;
            return fn(wireBuf, wireLen, dropGroupId);
        }

        // For UDP direct/Tailscale sockets, keep non-blocking send() serialized with wire sequence
        // assignment inside m_SendMutex so concurrent video/KCP/audio/status threads never reorder
        // wire sequence numbers and trigger false packet-loss / AIMD bitrate cuts!
        std::lock_guard<std::mutex> lock(m_SendMutex);
        const bool useEncryption = m_EncryptionEnabled.load(std::memory_order_acquire);
        if ((useEncryption && !m_EncKey) || m_Closed.load(std::memory_order_acquire))
        {
            if (payloadLen <= 256 || pktType == proto::AppPacketType::AuthRequest)
            {
                SecureZeroMemory(plainPtr, payloadLen);
            }
            return false;
        }
        ok = useEncryption
                 ? EncryptFrameWithEncKey(plainPtr, payloadLen, wireBuf, wireLen)
                 : FramePlaintext(plainPtr, payloadLen, wireBuf, wireLen);

        if (payloadLen <= 256 || pktType == proto::AppPacketType::AuthRequest)
        {
            SecureZeroMemory(plainPtr, payloadLen);
        }
        if (!ok)
        {
            return false;
        }

        const SOCKET sendSock = m_ActiveSock.load(std::memory_order_acquire);
        if (sendSock == INVALID_SOCKET || m_Closed.load(std::memory_order_acquire)) return false;

        if (m_UdpConnected.load(std::memory_order_acquire))
        {
            const char* ptr = reinterpret_cast<const char*>(wireBuf);
            const int iLen = static_cast<int>(wireLen);
            int sent = send(sendSock, ptr, iLen, 0);
            for (int retry = 0; retry < 4 && sent == SOCKET_ERROR && WSAGetLastError() == WSAEWOULDBLOCK; ++retry)
            {
                SwitchToThread();
                sent = send(sendSock, ptr, iLen, 0);
            }
            if (sent != iLen)
            {
                const int err = (sent == SOCKET_ERROR) ? WSAGetLastError() : 0;
                m_LastTxErr.store(err, std::memory_order_relaxed);
                const uint64_t cnt = m_TxErrCount.fetch_add(1, std::memory_order_relaxed) + 1;
                if (cnt <= 5 || (cnt % 200) == 0)
                {
                    OSM_LOG_WARN("OsmiumTransport UDP send failed (count=%llu, len=%d, sent=%d, wsa=%d)",
                                 cnt, iLen, sent, err);
                }
                return false;
            }
            return true;
        }

        sockaddr_storage peer{};
        int peerLen = 0;
        {
            std::lock_guard<std::mutex> pl(m_PeerAddrMutex);
            peer = m_PeerDirectAddr;
            peerLen = m_PeerDirectAddrLen;
        }
        return RawSendTo(sendSock, peer, peerLen, wireBuf, wireLen);
    }

    void OsmiumTransport::OpenPathForMigrationIfSilent(SOCKET sock, uint64_t nowMs)
    {
        // Tailscale virtual TUN addresses (100.64.0.0/10) stay constant across physical Wi-Fi/5G
        // transitions; unbinding the connected UDP socket breaks TUN source pinning and churns ports.
        if (m_Route.load(std::memory_order_relaxed) == static_cast<int32_t>(TransportRoute::Tailscale)) return;
        constexpr uint64_t kMigrationSilenceMs = 3000;
        if (!m_UdpConnected.load(std::memory_order_acquire)) return;
        const uint64_t lastMs = m_LastAuthRxMs.load(std::memory_order_relaxed);
        if (lastMs == 0 || nowMs < lastMs || nowMs - lastMs < kMigrationSilenceMs) return;

        // A connected UDP socket drops datagrams from any other source and pins the local address
        // chosen at connect time, so neither a rebinding peer nor our own new interface would ever
        // get through. Dissolve the association (all-zero address) and fall back to sendto/recvfrom.
        m_UdpConnected.store(false, std::memory_order_release);
        sockaddr_storage none{};
        int noneLen = 0;
        {
            std::lock_guard<std::mutex> pl(m_PeerAddrMutex);
            none.ss_family = m_PeerDirectAddr.ss_family;
            noneLen = m_PeerDirectAddrLen;
        }
        connect(sock, reinterpret_cast<const sockaddr*>(&none), noneLen);
        OSM_LOG_WARN("OsmiumTransport peer silent for %llums; direct path open for migration", nowMs - lastMs);
    }

    void OsmiumTransport::AdoptPeerAddress(SOCKET sock, const sockaddr_storage& from, int fromLen, bool allowChange)
    {
        if (fromLen <= 0) return;
        std::string oldEp;
        std::string newEp;
        bool changed = false;
        {
            std::lock_guard<std::mutex> pl(m_PeerAddrMutex);
            if (from.ss_family != m_PeerDirectAddr.ss_family) return;
            oldEp = SockAddrToString(m_PeerDirectAddr);
            newEp = SockAddrToString(from);
            changed = (oldEp != newEp);
            // Only an AEAD-verified packet may move the path; plaintext mode just re-associates.
            if (changed && !allowChange) return;
            if (changed)
            {
                m_PeerDirectAddr = from;
                m_PeerDirectAddrLen = fromLen;
            }
        }
        if (connect(sock, reinterpret_cast<const sockaddr*>(&from), fromLen) == 0)
        {
            m_UdpConnected.store(true, std::memory_order_release);
        }
        if (changed)
        {
            m_Route.store(RouteFromTier(ClassifySockAddrTier(from, m_PreferTailscale)));
            m_PathMigrations.fetch_add(1, std::memory_order_relaxed);
            OSM_LOG_INFO("OsmiumTransport peer path migrated %s -> %s", oldEp.c_str(), newEp.c_str());
        }
        else
        {
            OSM_LOG_INFO("OsmiumTransport peer %s reachable again; direct path re-associated", newEp.c_str());
        }
    }

    SOCKET OsmiumTransport::SocketForCandidateLocked(const sockaddr_storage& addr, int tier) const
    {
        if (addr.ss_family == AF_INET6)
        {
            return m_Sock6;
        }
        if (tier == 0 && m_SockTs != INVALID_SOCKET)
        {
            return m_SockTs;
        }
        return m_Sock4;
    }

    void OsmiumTransport::SwitchActivePath(
        SOCKET newSock,
        const sockaddr_storage& newPeer,
        int newPeerLen,
        int32_t newRoute,
        const char* reason)
    {
        if (newSock == INVALID_SOCKET || newPeerLen <= 0 || m_Closed.load(std::memory_order_acquire)) return;

        std::string oldEp;
        std::string newEp;
        int32_t oldRoute = m_Route.load(std::memory_order_relaxed);
        {
            std::lock_guard<std::mutex> sl(m_SendMutex);
            std::lock_guard<std::mutex> pl(m_PeerAddrMutex);
            oldEp = SockAddrToString(m_PeerDirectAddr);
            newEp = SockAddrToString(newPeer);
            if (m_ActiveSock.load(std::memory_order_relaxed) == newSock && oldEp == newEp)
            {
                return;
            }
            m_PeerDirectAddr = newPeer;
            m_PeerDirectAddrLen = newPeerLen;
            m_ActiveSock.store(newSock, std::memory_order_release);
            m_UdpConnected.store(false, std::memory_order_release);
            uint16_t port = (newSock == m_SockTs)
                                ? m_LocalPortTs
                                : ((newSock == m_Sock6) ? m_LocalPort6 : m_LocalPort4);
            m_ActiveLocalPort.store(port, std::memory_order_relaxed);
            m_Route.store(newRoute, std::memory_order_release);
        }

        m_LastPathSwitchMs = NowMillis();
        m_LastActivePathRxMs = m_LastPathSwitchMs;
        m_PendingHotSwitchSock = INVALID_SOCKET;
        m_PendingHotSwitchStreak = 0;
        m_PathMigrations.fetch_add(1, std::memory_order_relaxed);
        for (auto& p : m_ProbePaths)
        {
            p.betterStreak = 0;
            if (IsSameAddr(p.addr, newPeer) && p.lastRttMs > 0)
            {
                m_ActiveProbeRttMs = p.lastRttMs;
                m_ActiveProbePongMs = p.lastPongMs;
            }
        }
        OSM_LOG_INFO("OsmiumTransport hot-switched tunnel: route %d (%s) -> route %d (%s) [%s]",
                     oldRoute, oldEp.c_str(), newRoute, newEp.c_str(), reason ? reason : "better-path");
    }

    void OsmiumTransport::MaybeRefreshStandbySockets(uint64_t nowMs)
    {
        if (nowMs - m_LastInterfaceCheckMs < 15000ULL) return;
        m_LastInterfaceCheckMs = nowMs;
        if (!m_PreferTailscale || m_SockTs != INVALID_SOCKET) return;

        ULONG bufLen = 16384;
        std::vector<uint8_t> buf(bufLen);
        auto* addrs = reinterpret_cast<IP_ADAPTER_ADDRESSES*>(buf.data());
        ULONG flags = GAA_FLAG_SKIP_ANYCAST | GAA_FLAG_SKIP_MULTICAST | GAA_FLAG_SKIP_DNS_SERVER;
        ULONG ret = GetAdaptersAddresses(AF_INET, flags, nullptr, addrs, &bufLen);
        if (ret == ERROR_BUFFER_OVERFLOW)
        {
            buf.resize(bufLen);
            addrs = reinterpret_cast<IP_ADAPTER_ADDRESSES*>(buf.data());
            ret = GetAdaptersAddresses(AF_INET, flags, nullptr, addrs, &bufLen);
        }
        if (ret != NO_ERROR) return;

        for (auto* cur = addrs; cur != nullptr; cur = cur->Next)
        {
            if (cur->OperStatus != IfOperStatusUp || !IsTailscaleAdapter(cur)) continue;
            for (auto* ua = cur->FirstUnicastAddress; ua != nullptr; ua = ua->Next)
            {
                if (!ua->Address.lpSockaddr || ua->Address.lpSockaddr->sa_family != AF_INET) continue;
                const auto* sa = reinterpret_cast<const sockaddr_in*>(ua->Address.lpSockaddr);
                if (IsTailscaleIpv4(ntohl(sa->sin_addr.s_addr)) && EnsureTailscaleSocket(sa->sin_addr.s_addr))
                {
                    u_long nb = 1;
                    ioctlsocket(m_SockTs, FIONBIO, &nb);
                    OSM_LOG_INFO("OsmiumTransport discovered new Tailscale interface mid-session (localPort=%u)",
                                 m_LocalPortTs);
                    return;
                }
            }
        }
    }

    void OsmiumTransport::HandlePathProbeWire(
        SOCKET recvSock,
        const sockaddr_storage& from,
        int fromLen,
        const uint8_t* buf,
        int n)
    {
        if (n < 40 || memcmp(buf + 8, m_SessionToken, 16) != 0 || buf[6] == static_cast<uint8_t>(m_LocalRole))
        {
            return;
        }
        const auto wireType = static_cast<proto::WireMsgType>(buf[5]);
        if (wireType == proto::WireMsgType::PathProbe)
        {
            uint8_t ack[40]{};
            memcpy(ack, buf, 40);
            ack[5] = static_cast<uint8_t>(proto::WireMsgType::PathProbeAck);
            ack[6] = static_cast<uint8_t>(m_LocalRole);
            RawSendTo(recvSock, from, fromLen, ack, sizeof(ack));
            return;
        }
        if (wireType == proto::WireMsgType::PathProbeAck)
        {
            uint64_t sendTimeUs = 0;
            uint32_t probeSeq = 0;
            uint32_t candId = 0;
            memcpy(&sendTimeUs, buf + 24, 8);
            memcpy(&probeSeq, buf + 32, 4);
            memcpy(&candId, buf + 36, 4);
            (void)probeSeq;
            const uint64_t nowUs = NowMicros();
            if (sendTimeUs == 0 || nowUs < sendTimeUs) return;
            const uint64_t rttUs = nowUs - sendTimeUs;
            if (rttUs > 10000000ULL) return;
            const double rttMs = std::max(0.5, static_cast<double>(rttUs) / 1000.0);
            const uint32_t rttMsU32 = static_cast<uint32_t>(std::max<long>(1L, std::lround(rttMs)));
            const uint64_t nowMs = NowMillis();

            sockaddr_storage curPeer{};
            {
                std::lock_guard<std::mutex> pl(m_PeerAddrMutex);
                curPeer = m_PeerDirectAddr;
            }
            if (IsSameAddr(curPeer, from))
            {
                m_ActiveProbeRttMs = rttMsU32;
                m_ActiveProbePongMs = nowMs;
            }
            for (auto& p : m_ProbePaths)
            {
                if (p.candidateId == candId || IsSameAddr(p.addr, from))
                {
                    p.lastRttMs = rttMsU32;
                    p.smoothedRttMs = (p.probeSuccessCount == 0) ? rttMs : (p.smoothedRttMs * 0.65 + rttMs * 0.35);
                    p.lastPongMs = nowMs;
                    p.probeSuccessCount++;
                    break;
                }
            }
        }
    }

    void OsmiumTransport::EvaluateBestPathAndSwitch(uint64_t nowMs)
    {
        if (m_LocalRole != proto::PeerRole::Client || m_ProbePaths.size() <= 1) return;

        sockaddr_storage curPeer{};
        {
            std::lock_guard<std::mutex> pl(m_PeerAddrMutex);
            curPeer = m_PeerDirectAddr;
        }
        const int32_t curRoute = m_Route.load(std::memory_order_relaxed);
        const uint64_t lastAuthRx = m_LastAuthRxMs.load(std::memory_order_relaxed);
        const uint64_t silentMs = (lastAuthRx > 0 && nowMs > lastAuthRx) ? (nowMs - lastAuthRx) : 0ULL;
        const uint32_t lossX100 = m_RecentLossX100.load(std::memory_order_relaxed);

        double curRttMs = 0.0;
        if (m_ActiveProbePongMs > 0 && nowMs - m_ActiveProbePongMs <= 15000ULL && m_ActiveProbeRttMs > 0)
        {
            curRttMs = static_cast<double>(m_ActiveProbeRttMs);
        }
        else if (GetLastRttMs() > 0)
        {
            curRttMs = static_cast<double>(GetLastRttMs());
        }

        const bool activeSilentFailover = (silentMs >= 2500ULL);
        const bool activeDegraded = (lossX100 >= 300U); // >= 3.0% packet loss
        const bool switchCooldownOk = (m_LastPathSwitchMs == 0 || (nowMs - m_LastPathSwitchMs) >= 12000ULL);

        ProbePathState* bestWinner = nullptr;
        const char* winReason = nullptr;

        for (auto& p : m_ProbePaths)
        {
            if (IsSameAddr(p.addr, curPeer))
            {
                p.betterStreak = 0;
                continue;
            }
            const bool freshPong = (p.lastPongMs > 0 && nowMs >= p.lastPongMs && (nowMs - p.lastPongMs) <= 8000ULL);
            if (!freshPong)
            {
                p.betterStreak = 0;
                continue;
            }

            SOCKET candSock = SocketForCandidateLocked(p.addr, p.tier);
            if (candSock == INVALID_SOCKET)
            {
                p.betterStreak = 0;
                continue;
            }

            if (activeSilentFailover && (nowMs - p.lastPongMs) <= 4000ULL)
            {
                if (!bestWinner || p.smoothedRttMs < bestWinner->smoothedRttMs)
                {
                    bestWinner = &p;
                    winReason = "active-path-silent-failover";
                }
                continue;
            }

            // Tailscale IPv4 (100.64/10) and Tailscale IPv6 (fd7a:115c:a1e0::/48) ride the exact
            // same WireGuard tunnel: never ping-pong proactively between two route-5 Tailscale
            // candidates on minor jitter unless the active path goes silent.
            if (p.route == static_cast<int32_t>(TransportRoute::Tailscale) &&
                curRoute == static_cast<int32_t>(TransportRoute::Tailscale))
            {
                p.betterStreak = 0;
                continue;
            }

            // When on a healthy Tailscale tunnel (IPv4 m_SockTs OR IPv6 fd7a:115c:a1e0::/48),
            // never proactively jump onto public WAN P2P on minor jitter (which caused ping-pong
            // oscillation between Tailscale IPv6 and IPv4 P2P). Only switch off Tailscale if a
            // verified fast LAN path is found, OR Tailscale is visibly stuck on high-RTT DERP
            // (>=60ms) while a much faster direct path exists, OR active Tailscale has >=3% loss.
            const bool activeIsTailscale = (curRoute == static_cast<int32_t>(TransportRoute::Tailscale));
            const bool pinnedOnTsSock =
                activeIsTailscale && (m_ActiveSock.load(std::memory_order_acquire) == m_SockTs && m_SockTs != INVALID_SOCKET);
            if (activeIsTailscale && !activeDegraded)
            {
                const bool verifiedFastLan =
                    (p.route == static_cast<int32_t>(TransportRoute::LanIPv4)) &&
                    (p.smoothedRttMs <= 8.0) &&
                    (curRttMs >= 20.0);
                const bool derpEscape =
                    !pinnedOnTsSock &&
                    (curRttMs >= 60.0) &&
                    (p.smoothedRttMs + 25.0 <= curRttMs) &&
                    (p.smoothedRttMs <= curRttMs * 0.65);
                if (!verifiedFastLan && !derpEscape)
                {
                    p.betterStreak = 0;
                    continue;
                }
            }

            const bool clearlyFaster =
                (curRttMs > 0.0 && (p.smoothedRttMs + 12.0 <= curRttMs) && (p.smoothedRttMs <= curRttMs * 0.78));
            const bool lanUpgrade =
                (p.route == static_cast<int32_t>(TransportRoute::LanIPv4) &&
                 curRoute != static_cast<int32_t>(TransportRoute::LanIPv4) &&
                 (curRttMs <= 0.0 || p.smoothedRttMs <= curRttMs + 2.0));
            const bool lossRecoveryUpgrade =
                (activeDegraded && (curRttMs <= 0.0 || p.smoothedRttMs <= curRttMs + 5.0));

            if (clearlyFaster || lanUpgrade || lossRecoveryUpgrade)
            {
                p.betterStreak = std::min<uint32_t>(p.betterStreak + 1U, 10U);
                if (switchCooldownOk && p.betterStreak >= 3U)
                {
                    if (!bestWinner || p.smoothedRttMs < bestWinner->smoothedRttMs)
                    {
                        bestWinner = &p;
                        winReason = lanUpgrade
                                        ? "lan-tunnel-discovered"
                                        : (lossRecoveryUpgrade ? "active-loss-recovery" : "lower-rtt-tunnel");
                    }
                }
            }
            else
            {
                p.betterStreak = 0;
            }
        }

        if (bestWinner)
        {
            SOCKET newSock = SocketForCandidateLocked(bestWinner->addr, bestWinner->tier);
            if (newSock != INVALID_SOCKET)
            {
                char reasonBuf[96]{};
                snprintf(reasonBuf, sizeof(reasonBuf), "%s, curRtt=%.0fms->newRtt=%.0fms",
                         winReason ? winReason : "better", curRttMs, bestWinner->smoothedRttMs);
                SwitchActivePath(newSock, bestWinner->addr, bestWinner->addrLen, bestWinner->route, reasonBuf);
            }
        }
    }

    void OsmiumTransport::MaybeProbeAlternatePaths(uint64_t nowMs)
    {
        if (m_RelayMode.load(std::memory_order_acquire) || m_ProbePaths.size() <= 1 ||
            !m_Connected.load(std::memory_order_acquire) || m_Closed.load(std::memory_order_acquire))
        {
            return;
        }
        if (nowMs - m_LastPathProbeTickMs < 500ULL) return;
        m_LastPathProbeTickMs = nowMs;

        MaybeRefreshStandbySockets(nowMs);

        // Both Host & Client send probes periodically to keep NAT pinholes open on standby routes;
        // Client evaluates RTT comparisons and initiates seamless hot-switches while Host mirrors.
        const uint32_t curRtt = GetLastRttMs();
        const uint32_t lossX100 = m_RecentLossX100.load(std::memory_order_relaxed);
        const uint64_t lastAuthRx = m_LastAuthRxMs.load(std::memory_order_relaxed);
        const uint64_t silentMs = (lastAuthRx > 0 && nowMs > lastAuthRx) ? (nowMs - lastAuthRx) : 0ULL;
        const uint64_t probeIntervalMs =
            (silentMs >= 1500ULL) ? 1000ULL : ((curRtt >= 55U || lossX100 >= 50U) ? 2000ULL : 5000ULL);

        if (m_LastPathProbeSendMs == 0 || (nowMs - m_LastPathProbeSendMs) >= probeIntervalMs)
        {
            m_LastPathProbeSendMs = nowMs;
            const uint32_t seq = ++m_PathProbeSeq;
            const uint64_t sendUs = NowMicros();

            for (auto& p : m_ProbePaths)
            {
                if (p.unreachableUntilMs > nowMs) continue;
                SOCKET s = SocketForCandidateLocked(p.addr, p.tier);
                if (s == INVALID_SOCKET) continue;
                uint8_t pkt[40]{};
                memcpy(pkt, proto::kMagic, 4);
                pkt[4] = proto::kVersion;
                pkt[5] = static_cast<uint8_t>(proto::WireMsgType::PathProbe);
                pkt[6] = static_cast<uint8_t>(m_LocalRole);
                memcpy(pkt + 8, m_SessionToken, 16);
                memcpy(pkt + 24, &sendUs, 8);
                memcpy(pkt + 32, &seq, 4);
                memcpy(pkt + 36, &p.candidateId, 4);
                if (!RawSendTo(s, p.addr, p.addrLen, pkt, sizeof(pkt)))
                {
                    const int wsa = m_LastTxErr.load(std::memory_order_relaxed);
                    if (wsa == WSAENETUNREACH || wsa == WSAEHOSTUNREACH || wsa == WSAEADDRNOTAVAIL)
                    {
                        // Back off unreachable candidates (e.g. non-routable global IPv6) for 60s
                        // to eliminate continuous WSAENETUNREACH (10051) log spam.
                        p.unreachableUntilMs = nowMs + 60000ULL;
                    }
                }
                p.lastSentMs = nowMs;
            }
        }

        EvaluateBestPathAndSwitch(nowMs);
    }

    int OsmiumTransport::ReceiveEncrypted(std::vector<uint8_t>& outPlaintext, int timeoutMs)
    {
        if (m_Closed.load()) return -1;

        if (!m_RelayMode.load(std::memory_order_acquire) && m_KcpActive.load(std::memory_order_acquire))
        {
            std::lock_guard<std::mutex> kl(m_KcpMutex);
            if (!m_KcpDeliveredQueue.empty())
            {
                outPlaintext = std::move(m_KcpDeliveredQueue.front());
                m_KcpDeliveredQueue.pop_front();
                return static_cast<int>(outPlaintext.size());
            }
        }

        if (m_RelayMode.load(std::memory_order_acquire))
        {
            const bool nonBlocking = (timeoutMs <= 0);
            const auto deadline = nonBlocking
                                      ? std::chrono::steady_clock::time_point{}
                                      : (std::chrono::steady_clock::now() + std::chrono::milliseconds(timeoutMs));
            while (!m_Closed.load())
            {
                std::vector<uint8_t> pkt;
                {
                    std::unique_lock<std::mutex> ql(m_RelayRecvMutex);
                    if (m_RelayRecvQueue.empty())
                    {
                        if (nonBlocking) return 0;
                        if (!m_RelayRecvCv.wait_until(ql, deadline, [this]
                        {
                            return m_Closed.load() || !m_RelayRecvQueue.empty();
                        }))
                        {
                            return 0;
                        }
                    }
                    if (m_Closed.load()) return -1;
                    if (m_RelayRecvQueue.empty()) continue;
                    pkt = std::move(m_RelayRecvQueue.front());
                    m_RelayRecvQueue.pop_front();
                }

                auto recyclePkt = [this](std::vector<uint8_t>& buf)
                {
                    if (buf.capacity() > 0 && buf.capacity() <= 36864)
                    {
                        std::lock_guard<std::mutex> ql(m_RelayRecvMutex);
                        if (m_RelayFreePool.size() < 128)
                        {
                            buf.clear();
                            m_RelayFreePool.push_back(std::move(buf));
                        }
                    }
                };

                if (pkt.size() < 8 || memcmp(pkt.data(), proto::kMagic, 4) != 0)
                {
                    recyclePkt(pkt);
                    continue;
                }
                auto wireType = static_cast<proto::WireMsgType>(pkt[5]);
                if (wireType == proto::WireMsgType::Punch || wireType == proto::WireMsgType::PunchAck)
                {
                    recyclePkt(pkt);
                    continue;
                }

                bool decoded = false;
                if (m_EncryptionEnabled.load(std::memory_order_acquire))
                {
                    decoded = DecryptFrame(pkt.data(), pkt.size(), outPlaintext);
                }
                else
                {
                    decoded = UnframePlaintext(pkt.data(), pkt.size(), outPlaintext);
                }
                recyclePkt(pkt);
                if (decoded)
                {
                    m_LastAuthRxMs.store(NowMillis(), std::memory_order_relaxed);
                    return static_cast<int>(outPlaintext.size());
                }
            }
            return -1;
        }

        const bool nonBlocking = (timeoutMs <= 0);
        uint64_t deadline = 0;
        {
            const uint64_t nowMs = NowMillis();
            SOCKET curActive = m_ActiveSock.load(std::memory_order_acquire);
            if (curActive == INVALID_SOCKET) return -1;
            OpenPathForMigrationIfSilent(curActive, nowMs);
            MaybeProbeAlternatePaths(nowMs);
        }

        auto processWirePacket = [&](SOCKET pktSock, const sockaddr_storage& from, int fromLen,
                                     const uint8_t* buf, int n, bool wasConnected) -> int
        {
            if (n < 8 || memcmp(buf, proto::kMagic, 4) != 0) return 0;
            const auto wireType = static_cast<proto::WireMsgType>(buf[5]);
            if (wireType == proto::WireMsgType::PathProbe || wireType == proto::WireMsgType::PathProbeAck)
            {
                HandlePathProbeWire(pktSock, from, fromLen, buf, n);
                return 0;
            }
            if (wireType == proto::WireMsgType::Punch)
            {
                if (n >= 24 && memcmp(buf + 8, m_SessionToken, 16) == 0 && buf[6] != static_cast<uint8_t>(m_LocalRole))
                {
                    uint8_t ack[24]{};
                    memcpy(ack, proto::kMagic, 4);
                    ack[4] = proto::kVersion;
                    ack[5] = static_cast<uint8_t>(proto::WireMsgType::PunchAck);
                    ack[6] = static_cast<uint8_t>(m_LocalRole);
                    memcpy(ack + 8, m_SessionToken, 16);
                    if (wasConnected)
                    {
                        send(pktSock, reinterpret_cast<const char*>(ack), sizeof(ack), 0);
                    }
                    else
                    {
                        RawSendTo(pktSock, from, fromLen, ack, sizeof(ack));
                    }
                }
                return 0;
            }
            if (wireType == proto::WireMsgType::PunchAck)
            {
                return 0;
            }

            bool decoded = false;
            if (m_EncryptionEnabled.load(std::memory_order_acquire))
            {
                decoded = DecryptFrame(buf, static_cast<size_t>(n), outPlaintext);
            }
            else
            {
                decoded = UnframePlaintext(buf, static_cast<size_t>(n), outPlaintext);
            }
            if (!decoded) return 0;

            const uint64_t rxNowMs = NowMillis();
            m_LastAuthRxMs.store(rxNowMs, std::memory_order_relaxed);
            if (!wasConnected && fromLen > 0)
            {
                const SOCKET curAct = m_ActiveSock.load(std::memory_order_acquire);
                sockaddr_storage curPeer{};
                {
                    std::lock_guard<std::mutex> pl(m_PeerAddrMutex);
                    curPeer = m_PeerDirectAddr;
                }
                if (pktSock != curAct || !IsSameAddr(curPeer, from))
                {
                    if (m_EncryptionEnabled.load(std::memory_order_acquire))
                    {
                        if (pktSock == m_PendingHotSwitchSock && IsSameAddr(m_PendingHotSwitchPeer, from))
                        {
                            m_PendingHotSwitchStreak = std::min<uint32_t>(m_PendingHotSwitchStreak + 1U, 100U);
                        }
                        else
                        {
                            m_PendingHotSwitchSock = pktSock;
                            m_PendingHotSwitchPeer = from;
                            m_PendingHotSwitchStreak = 1U;
                        }

                        const uint64_t activeSilentMs =
                            (m_LastActivePathRxMs > 0 && rxNowMs >= m_LastActivePathRxMs)
                                ? (rxNowMs - m_LastActivePathRxMs)
                                : 0ULL;
                        const bool curIsTs = (m_Route.load(std::memory_order_relaxed) ==
                                              static_cast<int32_t>(TransportRoute::Tailscale));
                        const bool leavingActiveTs =
                            curIsTs && (m_LastActivePathRxMs > 0) && (activeSilentMs < 2500ULL);
                        const bool cooldownOk =
                            (m_LastPathSwitchMs == 0 || rxNowMs < m_LastPathSwitchMs ||
                             (rxNowMs - m_LastPathSwitchMs) >= 1500ULL);
                        const bool activeGoneSilent = (m_LastActivePathRxMs > 0 && activeSilentMs >= 800ULL);
                        // Require either active-path silence or sustained off-path streak after cooldown
                        // so simultaneous in-flight packets across Tailscale & P2P never trigger a
                        // 38Hz tunnel hot-switch ping-pong storm.
                        const bool allowSwitch =
                            activeGoneSilent ||
                            (cooldownOk && !leavingActiveTs && m_PendingHotSwitchStreak >= 3U) ||
                            (cooldownOk && leavingActiveTs && activeSilentMs >= 400ULL &&
                             m_PendingHotSwitchStreak >= 6U);
                        if (allowSwitch)
                        {
                            const int newTier = ClassifySockAddrTier(from, m_PreferTailscale);
                            SwitchActivePath(pktSock, from, fromLen, RouteFromTier(newTier), "peer-initiated-hot-switch");
                        }
                    }
                }
                else
                {
                    m_LastActivePathRxMs = rxNowMs;
                    m_PendingHotSwitchStreak = 0;
                    if (m_ProbePaths.size() <= 1 && !m_UdpConnected.load(std::memory_order_acquire))
                    {
                        AdoptPeerAddress(pktSock, from, fromLen, m_EncryptionEnabled.load(std::memory_order_acquire));
                    }
                }
            }

            if (outPlaintext.size() > sizeof(proto::AppPacketHeader) &&
                static_cast<proto::AppPacketType>(outPlaintext[0]) == proto::AppPacketType::KcpSegment)
            {
                std::vector<uint8_t> kcpRaw = std::move(outPlaintext);
                if (HandleIncomingKcpSegment(
                    kcpRaw.data() + sizeof(proto::AppPacketHeader),
                    kcpRaw.size() - sizeof(proto::AppPacketHeader),
                    outPlaintext))
                {
                    return static_cast<int>(outPlaintext.size());
                }
                return 0;
            }
            return static_cast<int>(outPlaintext.size());
        };

        while (!m_Closed.load())
        {
            const SOCKET activeSock = m_ActiveSock.load(std::memory_order_acquire);
            if (activeSock == INVALID_SOCKET) return -1;
            const bool udpConn = m_UdpConnected.load(std::memory_order_acquire);

            uint8_t buf[4096];
            sockaddr_storage from{};
            int fromLen = sizeof(from);
            int n = udpConn
                        ? recv(activeSock, reinterpret_cast<char*>(buf), sizeof(buf), 0)
                        : recvfrom(activeSock, reinterpret_cast<char*>(buf), sizeof(buf), 0,
                                   reinterpret_cast<sockaddr*>(&from), &fromLen);

            if (n > 0)
            {
                int delivered = processWirePacket(activeSock, from, fromLen, buf, n, udpConn);
                if (delivered > 0) return delivered;
                continue;
            }

            if (n == 0)
            {
                if (m_Closed.load()) return -1;
                continue;
            }

            // n < 0
            int wsaErr = WSAGetLastError();
            if (wsaErr != WSAEWOULDBLOCK)
            {
                m_LastRxErr.store(wsaErr, std::memory_order_relaxed);
                const uint64_t cnt = m_RxErrCount.fetch_add(1, std::memory_order_relaxed) + 1;
                if (cnt <= 5 || (cnt % 200) == 0)
                {
                    OSM_LOG_WARN("OsmiumTransport UDP recv error (count=%llu, wsa=%d, closed=%d)",
                                 cnt, wsaErr, m_Closed.load() ? 1 : 0);
                }
                return m_Closed.load() ? -1 : 0;
            }

            // Active socket drained: drain any standby sockets (PathProbe/PathProbeAck or peer hot-switch!)
            SOCKET standbySocks[3] = {m_Sock4, m_Sock6, m_SockTs};
            bool drainedStandby = false;
            for (SOCKET ss : standbySocks)
            {
                if (ss == INVALID_SOCKET || ss == activeSock) continue;
                for (int k = 0; k < 16; ++k)
                {
                    sockaddr_storage sFrom{};
                    int sFromLen = sizeof(sFrom);
                    int sn = recvfrom(ss, reinterpret_cast<char*>(buf), sizeof(buf), 0,
                                      reinterpret_cast<sockaddr*>(&sFrom), &sFromLen);
                    if (sn <= 0) break;
                    drainedStandby = true;
                    int delivered = processWirePacket(ss, sFrom, sFromLen, buf, sn, false);
                    if (delivered > 0) return delivered;
                }
            }
            if (drainedStandby) continue;

            // Kernel socket buffer is momentarily drained (end of incoming UDP burst):
            // flush any trailing batched KCP Aux ACKs immediately with 0ms timer delay!
            if (m_KcpActive.load(std::memory_order_acquire))
            {
                std::vector<std::vector<uint8_t>> tailAcks;
                {
                    std::lock_guard<std::mutex> kl(m_KcpMutex);
                    if (m_KcpAux && m_KcpAux->AckCount() > 0)
                    {
                        const uint64_t fullNowMs = NowMillis();
                        const uint64_t lastVidMs = m_LastVideoTxMs.load(std::memory_order_relaxed);
                        const bool videoActive =
                            (lastVidMs != 0 && fullNowMs >= lastVidMs && (fullNowMs - lastVidMs) < 1500ULL);
                        m_KcpAux->Flush(static_cast<uint32_t>(fullNowMs), tailAcks,
                                        videoActive ? 2U : EffectiveAuxFlushCap());
                    }
                }
                if (!tailAcks.empty())
                {
                    SendKcpSegments(tailAcks, true);
                }
            }
            if (nonBlocking) return 0;

            const uint64_t now = NowMillis();
            MaybeProbeAlternatePaths(now);
            if (deadline == 0) deadline = now + static_cast<uint64_t>(timeoutMs);
            if (now >= deadline) return 0;

            uint64_t remMs = deadline - now;
            fd_set rfds;
            FD_ZERO(&rfds);
            FD_SET(activeSock, &rfds);
            if (m_Sock4 != INVALID_SOCKET && m_Sock4 != activeSock) FD_SET(m_Sock4, &rfds);
            if (m_Sock6 != INVALID_SOCKET && m_Sock6 != activeSock) FD_SET(m_Sock6, &rfds);
            if (m_SockTs != INVALID_SOCKET && m_SockTs != activeSock) FD_SET(m_SockTs, &rfds);
            timeval tv{};
            tv.tv_sec = static_cast<long>(remMs / 1000);
            tv.tv_usec = static_cast<long>((remMs % 1000) * 1000);

            int sel = select(0, &rfds, nullptr, nullptr, &tv);
            if (sel == 0) return 0;
            if (sel < 0) return m_Closed.load() ? -1 : 0;
        }

        return -1;
    }

    std::string OsmiumTransport::GetActiveEndpointString() const
    {
        if (!m_Connected.load()) return "";
        if (m_RelayMode.load(std::memory_order_acquire))
        {
            std::lock_guard<std::mutex> sl(m_StatsMutex);
            return m_RelayEndpointStr;
        }
        std::lock_guard<std::mutex> lock(m_PeerAddrMutex);
        return SockAddrToString(m_PeerDirectAddr);
    }

    std::string OsmiumTransport::GetLocalEndpointString() const
    {
        std::lock_guard<std::mutex> sl(m_StatsMutex);
        return m_LocalEndpointStr;
    }

    std::string OsmiumTransport::GetRemoteEndpointString() const
    {
        if (m_Connected.load())
        {
            if (m_RelayMode.load(std::memory_order_acquire))
            {
                std::lock_guard<std::mutex> sl(m_StatsMutex);
                return m_RelayEndpointStr;
            }
            std::lock_guard<std::mutex> lock(m_PeerAddrMutex);
            return SockAddrToString(m_PeerDirectAddr);
        }
        std::lock_guard<std::mutex> sl(m_StatsMutex);
        return m_RemotePeerHintStr;
    }

    void OsmiumTransport::GetPacketStats(uint64_t& outReceived, uint64_t& outLost) const
    {
        outReceived = m_RecvPacketCount.load(std::memory_order_relaxed);
        outLost = m_LostPacketCount.load(std::memory_order_relaxed);
    }

    OsmiumTransport::DiagStats OsmiumTransport::GetDiagStats() const
    {
        DiagStats d{};
        d.txErrCount = m_TxErrCount.load(std::memory_order_relaxed);
        d.lastTxErr = m_LastTxErr.load(std::memory_order_relaxed);
        d.rxErrCount = m_RxErrCount.load(std::memory_order_relaxed);
        d.lastRxErr = m_LastRxErr.load(std::memory_order_relaxed);
        d.decryptFailCount = m_DecryptFailCount.load(std::memory_order_relaxed);
        d.lastDecryptFailStage = m_LastDecryptFailStage.load(std::memory_order_relaxed);
        d.lastDecryptNtStatus = m_LastDecryptNtStatus.load(std::memory_order_relaxed);
        d.seqRejectCount = m_SeqRejectCount.load(std::memory_order_relaxed);
        d.relayQueueDropCount = m_RelayQueueDropCount.load(std::memory_order_relaxed);
        d.kcpTxSegs = m_KcpTxSegCount.load(std::memory_order_relaxed);
        d.kcpRxSegs = m_KcpRxSegCount.load(std::memory_order_relaxed);
        d.maxRecvSeq = m_MaxRecvSeqAtomic.load(std::memory_order_relaxed);
        return d;
    }
}
