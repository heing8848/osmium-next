#include "MobileTransport.h"
#include "PlatformLog.h"

#include <arpa/inet.h>
#include <cerrno>
#include <chrono>
#include <cstring>
#include <fcntl.h>
#include <ifaddrs.h>
#include <net/if.h>
#include <netdb.h>
#include <netinet/in.h>
#include <poll.h>
#include <regex>
#include <sched.h>
#include <sstream>
#include <unistd.h>
#include <unordered_map>

#define LOGI(...) OSMIUM_LOGI("OsmiumTransport", __VA_ARGS__)
#define LOGW(...) OSMIUM_LOGW("OsmiumTransport", __VA_ARGS__)
#define LOGE(...) OSMIUM_LOGE("OsmiumTransport", __VA_ARGS__)

namespace osmium::mobile
{
    namespace
    {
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
                return std::memcmp(&a6->sin6_addr, &b6->sin6_addr, sizeof(in6_addr)) == 0 &&
                       a6->sin6_port == b6->sin6_port;
            }
            return false;
        }

        enum class IPv4Class { Invalid, Loopback, Lan, Tailscale, Public };

        bool IsTailscaleIpv4(uint32_t ipHost)
        {
            return (ipHost & 0xFFC00000U) == 0x64400000U; // 100.64.0.0/10
        }

        bool IsDirectMeshInterface(const ifaddrs* ifa)
        {
            if (!ifa || !ifa->ifa_name || !*ifa->ifa_name) return false;
            std::string name(ifa->ifa_name);
            for (char& ch : name)
            {
                if (ch >= 'A' && ch <= 'Z') ch = static_cast<char>(ch - 'A' + 'a');
            }
            return name.rfind("zt", 0) == 0 ||
                   name.rfind("wg", 0) == 0 ||
                   name.rfind("easytier", 0) == 0 ||
                   name.rfind("nebula", 0) == 0 ||
                   name.rfind("wt", 0) == 0;
        }

        bool IsTailscaleInterface(const ifaddrs* ifa)
        {
            if (!ifa || !ifa->ifa_name || !*ifa->ifa_name) return false;
            std::string name(ifa->ifa_name);
            for (char& ch : name)
            {
                if (ch >= 'A' && ch <= 'Z') ch = static_cast<char>(ch - 'A' + 'a');
            }
            // Never classify cellular/464XLAT CGNAT interfaces (100.64/10) as Tailscale.
            if (name.find("rmnet") != std::string::npos ||
                name.find("ccmni") != std::string::npos ||
                name.find("clat") != std::string::npos ||
                name.find("pdp") != std::string::npos ||
                name.find("wwan") != std::string::npos ||
                name.find("wlan") != std::string::npos ||
                name.find("eth") != std::string::npos)
            {
                return false;
            }
            return name.rfind("tailscale", 0) == 0 ||
                   name.rfind("tun", 0) == 0 ||
                   name.rfind("utun", 0) == 0 ||
                   IsDirectMeshInterface(ifa);
        }

        IPv4Class ClassifyIPv4(uint32_t ipHost, bool allowTailscale = false)
        {
            if ((ipHost >> 24) == 0 || ipHost >= 0xE0000000U) return IPv4Class::Invalid;
            if ((ipHost >> 24) == 127) return IPv4Class::Loopback;
            if (IsTailscaleIpv4(ipHost)) return allowTailscale ? IPv4Class::Tailscale : IPv4Class::Invalid;
            if ((ipHost >> 16) == 0xA9FEU) return IPv4Class::Invalid;             // 169.254/16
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
            const uint8_t* b = a6.s6_addr;
            return b[0] == 0xFD && b[1] == 0x7A &&
                   b[2] == 0x11 && b[3] == 0x5C &&
                   b[4] == 0xA1 && b[5] == 0xE0;
        }

        bool IsPublicDynamicIPv6(const in6_addr& a6)
        {
            const uint8_t* b = a6.s6_addr;
            // Allow Tailscale IPv6 ULA prefix (fd7a:115c:a1e0::/48)
            if (IsTailscaleIpv6(a6)) return true;
            if ((b[0] & 0xE0) != 0x20) return false;
            if (b[0] == 0x20 && b[1] == 0x01 && b[2] == 0x00 && b[3] == 0x00) return false;
            if (b[0] == 0x20 && b[1] == 0x02) return false;
            if (b[0] == 0x20 && b[1] == 0x01 && b[2] == 0x0D && b[3] == 0xB8) return false;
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
                auto cls = ClassifyIPv4(ipHost, preferTailscale);
                if (cls == IPv4Class::Tailscale) return 0;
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

        void ConfigureUdpBuffers(int sock)
        {
            int rcvBuf = 4 * 1024 * 1024;
            int sndBuf = 2 * 1024 * 1024;
            setsockopt(sock, SOL_SOCKET, SO_RCVBUF, &rcvBuf, sizeof(rcvBuf));
            setsockopt(sock, SOL_SOCKET, SO_SNDBUF, &sndBuf, sizeof(sndBuf));
        }

        struct CachedIpv4Dns
        {
            in_addr addr{};
            uint64_t expiresMs = 0;
        };

        std::mutex g_StunDnsCacheMutex;
        std::unordered_map<std::string, CachedIpv4Dns> g_StunDnsCache;
    }

    uint64_t MobileTransport::NowMillis()
    {
        using namespace std::chrono;
        return static_cast<uint64_t>(
            duration_cast<milliseconds>(steady_clock::now().time_since_epoch()).count());
    }

    uint64_t MobileTransport::NowMicros()
    {
        using namespace std::chrono;
        return static_cast<uint64_t>(
            duration_cast<microseconds>(steady_clock::now().time_since_epoch()).count());
    }

    MobileTransport::MobileTransport()
    {
        if (!RandomBytes(m_NoncePrefix, sizeof(m_NoncePrefix)))
        {
            uint64_t t = NowMicros();
            std::memcpy(m_NoncePrefix, &t, sizeof(m_NoncePrefix));
        }
        if (::pipe(m_WakePipe) == 0)
        {
            for (int i = 0; i < 2; ++i)
            {
                int fl = fcntl(m_WakePipe[i], F_GETFL, 0);
                if (fl >= 0) fcntl(m_WakePipe[i], F_SETFL, fl | O_NONBLOCK);
                int fdFl = fcntl(m_WakePipe[i], F_GETFD, 0);
                if (fdFl >= 0) fcntl(m_WakePipe[i], F_SETFD, fdFl | FD_CLOEXEC);
            }
        }
        else
        {
            m_WakePipe[0] = -1;
            m_WakePipe[1] = -1;
        }
    }

    MobileTransport::~MobileTransport()
    {
        Close();
        if (m_WakePipe[0] >= 0) { ::close(m_WakePipe[0]); m_WakePipe[0] = -1; }
        if (m_WakePipe[1] >= 0) { ::close(m_WakePipe[1]); m_WakePipe[1] = -1; }
    }

    void MobileTransport::WakeIo()
    {
        const int wfd = m_WakePipe[1];
        if (wfd >= 0)
        {
            uint8_t b = 1;
            ssize_t ignored = ::write(wfd, &b, 1);
            (void)ignored;
        }
    }

    void MobileTransport::DrainWakePipe()
    {
        const int rfd = m_WakePipe[0];
        if (rfd < 0) return;
        uint8_t buf[64];
        while (::read(rfd, buf, sizeof(buf)) > 0)
        {
        }
    }

    void MobileTransport::CancelIo()
    {
        m_Closed.store(true, std::memory_order_release);
        m_Connected.store(false, std::memory_order_release);
        m_KcpActive.store(false, std::memory_order_release);
        m_RelayRecvCv.notify_all();
        m_KcpPumpCv.notify_all();
        WakeIo();
    }

    void MobileTransport::NotifyNetworkChanged()
    {
        if (m_Closed.load(std::memory_order_acquire) || m_RelayMode.load(std::memory_order_acquire))
        {
            return;
        }
        m_NetworkChangedHint.store(true, std::memory_order_release);
        m_NetworkChangedAtMs.store(NowMillis(), std::memory_order_release);
        m_SocketNeedsRebind.store(true, std::memory_order_release);
        WakeIo();
    }

    bool MobileTransport::ShouldAbortForNetworkSwitch(uint64_t nowMs, uint64_t effectiveRxMs) const
    {
        if (m_Closed.load(std::memory_order_acquire) || m_RelayMode.load(std::memory_order_acquire))
        {
            return false;
        }
        if (nowMs < effectiveRxMs) return false;
        const uint64_t silentMs = nowMs - effectiveRxMs;
        if (silentMs < 4000ULL) return false;

        const uint64_t netChgMs = m_NetworkChangedAtMs.load(std::memory_order_acquire);
        if (netChgMs > 0 && nowMs >= netChgMs && (nowMs - netChgMs) >= 3200ULL)
        {
            return true;
        }
        const uint32_t rebinds = m_RebindsWithoutRx.load(std::memory_order_acquire);
        const uint32_t postErrs = m_PostRebindRouteErrors.load(std::memory_order_acquire);
        if (rebinds >= 2U && postErrs >= 4U)
        {
            return true;
        }
        return false;
    }

    void MobileTransport::Close()
    {
        CancelIo();
        StopKcp();

        int s4 = -1;
        int s6 = -1;
        {
            std::lock_guard<std::mutex> sl(m_SendMutex);
            s4 = m_Sock4;
            s6 = m_Sock6;
            m_Sock4 = -1;
            m_Sock6 = -1;
            m_ActiveSock.store(-1, std::memory_order_release);
            m_UdpConnected.store(false, std::memory_order_release);
            m_PunchAttemptCount = 0;
            ReleaseBirthdayPool(-1);
        }
        if (s4 >= 0) ::close(s4);
        if (s6 >= 0 && s6 != s4) ::close(s6);
    }

    void MobileTransport::ReleaseBirthdayPool(int keepSock)
    {
        for (int s : m_BirthdaySocks)
        {
            if (s >= 0 && s != keepSock && s != m_Sock4 && s != m_Sock6)
            {
                ::close(s);
            }
        }
        m_BirthdaySocks.clear();
    }

    namespace
    {
        bool QueryDirectUdpDnsA(const char* host, in_addr& outAddr)
        {
            if (!host || !*host) return false;
            const size_t hostLen = std::strlen(host);
            if (hostLen == 0 || hostLen > 253) return false;

            uint8_t query[512]{};
            uint16_t txId = static_cast<uint16_t>((MobileTransport::NowMicros() ^ static_cast<uint64_t>(getpid())) & 0xFFFFU);
            if (txId == 0) txId = 0x5A3CU;
            nat::WriteBE16(query, txId);
            nat::WriteBE16(query + 2, 0x0100U); // RD=1
            nat::WriteBE16(query + 4, 1U);      // QDCOUNT=1

            int pos = 12;
            const char* p = host;
            while (*p)
            {
                const char* dot = std::strchr(p, '.');
                const size_t labelLen = dot ? static_cast<size_t>(dot - p) : std::strlen(p);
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
                std::memcpy(query + pos, p, labelLen);
                pos += static_cast<int>(labelLen);
                if (!dot) break;
                p = dot + 1;
            }
            query[pos++] = 0;
            nat::WriteBE16(query + pos, 1U); // QTYPE=A
            pos += 2;
            nat::WriteBE16(query + pos, 1U); // QCLASS=IN
            pos += 2;

            static constexpr const char* kDirectDns[] = {"223.5.5.5", "119.29.29.29", "1.1.1.1"};
            for (const char* dnsIp : kDirectDns)
            {
                int s = ::socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
                if (s < 0) continue;
                sockaddr_in dst{};
                dst.sin_family = AF_INET;
                dst.sin_port = htons(53);
                inet_pton(AF_INET, dnsIp, &dst.sin_addr);

                bool resolved = false;
                if (::sendto(s, query, static_cast<size_t>(pos), 0,
                             reinterpret_cast<const sockaddr*>(&dst), sizeof(dst)) == pos)
                {
                    pollfd pfd{s, POLLIN, 0};
                    if (::poll(&pfd, 1, 250) > 0 && (pfd.revents & POLLIN) != 0)
                    {
                        uint8_t resp[512]{};
                        sockaddr_in from{};
                        socklen_t fromLen = sizeof(from);
                        ssize_t n = ::recvfrom(s, resp, sizeof(resp), 0,
                                               reinterpret_cast<sockaddr*>(&from), &fromLen);
                        if (n >= 12 && nat::ReadBE16(resp) == txId && (nat::ReadBE16(resp + 2) & 0x800FU) == 0x8000U)
                        {
                            const uint16_t qd = nat::ReadBE16(resp + 4);
                            const uint16_t an = nat::ReadBE16(resp + 6);
                            int rpos = 12;
                            auto skipName = [&](int& idx) -> bool
                            {
                                int guard = 0;
                                while (idx < n && guard++ < 128)
                                {
                                    uint8_t len = resp[idx];
                                    if (len == 0) { ++idx; return true; }
                                    if ((len & 0xC0U) == 0xC0U)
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
                                if (!skipName(rpos) || rpos + 4 > n) { ok = false; break; }
                                rpos += 4;
                            }
                            for (uint16_t i = 0; ok && i < an && rpos < n; ++i)
                            {
                                if (!skipName(rpos) || rpos + 10 > n) break;
                                const uint16_t rrType = nat::ReadBE16(resp + rpos);
                                const uint16_t rrClass = nat::ReadBE16(resp + rpos + 2);
                                const uint16_t rdLen = nat::ReadBE16(resp + rpos + 8);
                                rpos += 10;
                                if (rpos + rdLen > n) break;
                                if (rrType == 1 && rrClass == 1 && rdLen == 4)
                                {
                                    in_addr cand{};
                                    std::memcpy(&cand, resp + rpos, 4);
                                    const uint32_t ipHost = ntohl(cand.s_addr);
                                    if (ClassifyIPv4(ipHost) != IPv4Class::Invalid)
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
                ::close(s);
                if (resolved) return true;
            }
            return false;
        }

        // Fast 120ms best-effort PCP (RFC 6887) + NAT-PMP (RFC 6886) UDP mapping probe to the
        // LAN /24 gateway (.1) so iOS/macOS/Android behind OpenWrt/UniFi/pfSense/Apple routers
        // also gets public Cone mappings without any external dependencies.
        bool TryFastPcpOrNatPmpUdpMap(uint32_t localLanIpHost, uint16_t localUdpPort,
                                      uint32_t& outExtIpHost, uint16_t& outExtPort)
        {
            outExtIpHost = 0;
            outExtPort = 0;
            if (localLanIpHost == 0 || localUdpPort == 0) return false;
            const uint32_t gwIpHost = (localLanIpHost & 0xFFFFFF00U) | 1U;
            if (gwIpHost == localLanIpHost) return false;

            int s = ::socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
            if (s < 0) return false;
            sockaddr_in gw{};
            gw.sin_family = AF_INET;
            gw.sin_addr.s_addr = htonl(gwIpHost);
            gw.sin_port = htons(5351);

            uint8_t nonce[12]{};
            if (!RandomBytes(nonce, sizeof(nonce)))
            {
                const uint64_t t = MobileTransport::NowMicros();
                std::memcpy(nonce, &t, 8);
                std::memcpy(nonce + 8, &localUdpPort, 2);
            }

            uint8_t pcpReq[60]{};
            nat::BuildPcpMapRequest(localLanIpHost, localUdpPort, localUdpPort, false, 1800, nonce, pcpReq);
            if (::sendto(s, pcpReq, sizeof(pcpReq), 0, reinterpret_cast<const sockaddr*>(&gw), sizeof(gw)) == sizeof(pcpReq))
            {
                pollfd pfd{s, POLLIN, 0};
                if (::poll(&pfd, 1, 70) > 0 && (pfd.revents & POLLIN) != 0)
                {
                    uint8_t resp[256]{};
                    sockaddr_in from{};
                    socklen_t flen = sizeof(from);
                    ssize_t n = ::recvfrom(s, resp, sizeof(resp), 0, reinterpret_cast<sockaddr*>(&from), &flen);
                    uint32_t life = 0;
                    if (n >= 60 && from.sin_addr.s_addr == gw.sin_addr.s_addr &&
                        nat::ParsePcpMapResponse(resp, static_cast<size_t>(n), nonce, false, localUdpPort,
                                                 outExtIpHost, outExtPort, life) &&
                        ClassifyIPv4(outExtIpHost) == IPv4Class::Public)
                    {
                        ::close(s);
                        return true;
                    }
                }
            }

            uint8_t pmpAddrReq[2]{};
            nat::BuildNatPmpPublicAddrRequest(pmpAddrReq);
            if (::sendto(s, pmpAddrReq, sizeof(pmpAddrReq), 0, reinterpret_cast<const sockaddr*>(&gw), sizeof(gw)) == sizeof(pmpAddrReq))
            {
                pollfd pfd{s, POLLIN, 0};
                if (::poll(&pfd, 1, 50) > 0 && (pfd.revents & POLLIN) != 0)
                {
                    uint8_t resp[64]{};
                    sockaddr_in from{};
                    socklen_t flen = sizeof(from);
                    ssize_t n = ::recvfrom(s, resp, sizeof(resp), 0, reinterpret_cast<sockaddr*>(&from), &flen);
                    uint32_t pubIp = 0;
                    if (n >= 12 && from.sin_addr.s_addr == gw.sin_addr.s_addr &&
                        nat::ParseNatPmpPublicAddrResponse(resp, static_cast<size_t>(n), pubIp) &&
                        ClassifyIPv4(pubIp) == IPv4Class::Public)
                    {
                        uint8_t pmpMapReq[12]{};
                        nat::BuildNatPmpMapRequest(localUdpPort, localUdpPort, false, 1800, pmpMapReq);
                        if (::sendto(s, pmpMapReq, sizeof(pmpMapReq), 0,
                                     reinterpret_cast<const sockaddr*>(&gw), sizeof(gw)) == sizeof(pmpMapReq))
                        {
                            pollfd pfd2{s, POLLIN, 0};
                            if (::poll(&pfd2, 1, 50) > 0 && (pfd2.revents & POLLIN) != 0)
                            {
                                uint8_t mresp[64]{};
                                flen = sizeof(from);
                                ssize_t mn = ::recvfrom(s, mresp, sizeof(mresp), 0, reinterpret_cast<sockaddr*>(&from), &flen);
                                uint32_t life = 0;
                                if (mn >= 16 && from.sin_addr.s_addr == gw.sin_addr.s_addr &&
                                    nat::ParseNatPmpMapResponse(mresp, static_cast<size_t>(mn), false,
                                                                localUdpPort, outExtPort, life))
                                {
                                    outExtIpHost = pubIp;
                                    ::close(s);
                                    return true;
                                }
                            }
                        }
                    }
                }
            }

            ::close(s);
            return false;
        }
    }

    bool MobileTransport::ResolveIPv4(const char* host, uint16_t port, sockaddr_in& outAddr)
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
        bool foundReal = false;
        if (getaddrinfo(host, nullptr, &hints, &res) == 0 && res)
        {
            for (addrinfo* cur = res; cur != nullptr; cur = cur->ai_next)
            {
                if (cur->ai_family != AF_INET || !cur->ai_addr) continue;
                auto* ipv4 = reinterpret_cast<sockaddr_in*>(cur->ai_addr);
                const uint32_t ipHost = ntohl(ipv4->sin_addr.s_addr);
                // Reject Clash/Mihomo/sing-box/Shadowrocket TUN Fake-IP (198.18.0.0/15)
                if ((ipHost & 0xFFFE0000U) == 0xC6120000U) continue;
                outAddr.sin_addr = ipv4->sin_addr;
                foundReal = true;
                break;
            }
            freeaddrinfo(res);
        }
        // Fallback: bypass Fake-IP proxy DNS with direct raw UDP DNS A lookup (matches Windows!)
        if (!foundReal)
        {
            foundReal = QueryDirectUdpDnsA(host, outAddr.sin_addr);
        }
        if (!foundReal)
        {
            return false;
        }
        {
            std::lock_guard<std::mutex> dl(g_StunDnsCacheMutex);
            g_StunDnsCache[key] = CachedIpv4Dns{outAddr.sin_addr, NowMillis() + 300000ULL};
        }
        return true;
    }

    bool MobileTransport::InitializeAndProbeStun(
        const char* stunHost,
        uint16_t stunPort,
        std::string& outCandidatesJson)
    {
        m_Sock4 = ::socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
        if (m_Sock4 < 0)
        {
            LOGE("Failed to create IPv4 UDP socket: %d", errno);
            return false;
        }
        ConfigureUdpBuffers(m_Sock4);

        sockaddr_in bindAddr4{};
        bindAddr4.sin_family = AF_INET;
        bindAddr4.sin_addr.s_addr = INADDR_ANY;
        bindAddr4.sin_port = 0;
        if (::bind(m_Sock4, reinterpret_cast<const sockaddr*>(&bindAddr4), sizeof(bindAddr4)) != 0)
        {
            LOGE("Failed to bind IPv4 UDP socket: %d", errno);
            Close();
            return false;
        }
        socklen_t len4 = sizeof(bindAddr4);
        ::getsockname(m_Sock4, reinterpret_cast<sockaddr*>(&bindAddr4), &len4);
        m_LocalPort4 = ntohs(bindAddr4.sin_port);

        m_Sock6 = ::socket(AF_INET6, SOCK_DGRAM, IPPROTO_UDP);
        if (m_Sock6 >= 0)
        {
            int v6Only = 1;
            setsockopt(m_Sock6, IPPROTO_IPV6, IPV6_V6ONLY, &v6Only, sizeof(v6Only));
            ConfigureUdpBuffers(m_Sock6);
            sockaddr_in6 bindAddr6{};
            bindAddr6.sin6_family = AF_INET6;
            bindAddr6.sin6_addr = in6addr_any;
            bindAddr6.sin6_port = 0;
            if (::bind(m_Sock6, reinterpret_cast<const sockaddr*>(&bindAddr6), sizeof(bindAddr6)) != 0)
            {
                ::close(m_Sock6);
                m_Sock6 = -1;
            }
            else
            {
                socklen_t len6 = sizeof(bindAddr6);
                ::getsockname(m_Sock6, reinterpret_cast<sockaddr*>(&bindAddr6), &len6);
                m_LocalPort6 = ntohs(bindAddr6.sin6_port);
            }
        }

        std::vector<CandidateEndpoint> candidates;
        uint32_t primaryLanIpHost = 0;

        // Enumerate local interfaces via getifaddrs
        ifaddrs* ifap = nullptr;
        if (getifaddrs(&ifap) == 0 && ifap)
        {
            const bool preferTsNow = m_PreferTailscale.load(std::memory_order_relaxed);
            for (ifaddrs* ifa = ifap; ifa != nullptr; ifa = ifa->ifa_next)
            {
                if (!ifa->ifa_addr) continue;
                if ((ifa->ifa_flags & IFF_UP) == 0 || (ifa->ifa_flags & IFF_LOOPBACK) != 0) continue;

                if (ifa->ifa_addr->sa_family == AF_INET)
                {
                    auto* sa4 = reinterpret_cast<sockaddr_in*>(ifa->ifa_addr);
                    uint32_t ipHost = ntohl(sa4->sin_addr.s_addr);
                    const bool isMesh = IsDirectMeshInterface(ifa);
                    const bool isTunLike = IsTailscaleInterface(ifa);
                    const bool allowTs = preferTsNow && isTunLike;
                    IPv4Class cls = ClassifyIPv4(ipHost, allowTs);
                    if (cls == IPv4Class::Invalid || cls == IPv4Class::Loopback) continue;
                    // Never advertise Clash/sing-box/VPN tun0 RFC1918 addresses (e.g. 172.19.0.1) as LAN candidates!
                    if (isTunLike && !isMesh && cls != IPv4Class::Tailscale) continue;

                    CandidateEndpoint ep;
                    std::memcpy(&ep.addr, sa4, sizeof(sockaddr_in));
                    reinterpret_cast<sockaddr_in*>(&ep.addr)->sin_port = htons(m_LocalPort4);
                    ep.addrLen = sizeof(sockaddr_in);
                    if (cls == IPv4Class::Tailscale)
                    {
                        ep.type = "ts4";
                        ep.tier = 0;
                    }
                    else if (cls == IPv4Class::Lan)
                    {
                        ep.type = "lan4";
                        ep.tier = 1;
                        if (primaryLanIpHost == 0 && !isTunLike && !isMesh)
                        {
                            primaryLanIpHost = ipHost;
                        }
                    }
                    else
                    {
                        ep.type = "pub4";
                        ep.tier = 3;
                    }
                    candidates.push_back(ep);
                }
                else if (ifa->ifa_addr->sa_family == AF_INET6 && m_Sock6 >= 0)
                {
                    auto* sa6 = reinterpret_cast<sockaddr_in6*>(ifa->ifa_addr);
                    if (!IsPublicDynamicIPv6(sa6->sin6_addr)) continue;
                    const bool isTs6 = IsTailscaleIpv6(sa6->sin6_addr);
                    if (isTs6 && !preferTsNow) continue;

                    CandidateEndpoint ep;
                    sockaddr_in6 clean6{};
                    clean6.sin6_family = AF_INET6;
                    clean6.sin6_addr = sa6->sin6_addr;
                    clean6.sin6_port = htons(m_LocalPort6);
                    std::memcpy(&ep.addr, &clean6, sizeof(sockaddr_in6));
                    ep.addrLen = sizeof(sockaddr_in6);
                    ep.type = isTs6 ? "ts6" : "pub6";
                    ep.tier = isTs6 ? 0 : 2;
                    candidates.push_back(ep);
                }
            }
            freeifaddrs(ifap);
        }

        // Fast multi-STUN NAT classification + stride + multi-egress CGNAT probing (same logic as Windows!)
        struct StunTarget
        {
            std::string host;
            uint16_t port;
            bool tryBothFormats;
            sockaddr_in addr4{};
            bool resolved = false;
        };
        std::vector<StunTarget> stunTargets;
        if (stunHost && *stunHost && stunPort > 0)
        {
            stunTargets.push_back({stunHost, stunPort, stunPort != 19302});
        }
        stunTargets.push_back({"stun.miwifi.com", 3478, false});
        stunTargets.push_back({"stun.qq.com", 3478, false});
        stunTargets.push_back({"stun.l.google.com", 19302, false});

        uint64_t reqId = NowMicros();
        uint8_t osmReq[16]{};
        std::memcpy(osmReq, proto::kMagic, 4);
        osmReq[4] = 1;
        osmReq[5] = static_cast<uint8_t>(proto::WireMsgType::StunReq);
        std::memcpy(osmReq + 8, &reqId, 8);

        uint8_t rfcReq[20]{};
        rfcReq[0] = 0x00; rfcReq[1] = 0x01; // Binding Request
        rfcReq[4] = 0x21; rfcReq[5] = 0x12; rfcReq[6] = 0xA4; rfcReq[7] = 0x42; // Magic Cookie
        RandomBytes(rfcReq + 8, 12);

        auto sendStunTo = [&](const StunTarget& target)
        {
            if (!target.resolved) return;
            sockaddr_storage stunSs{};
            std::memcpy(&stunSs, &target.addr4, sizeof(sockaddr_in));
            RawSendTo(m_Sock4, stunSs, sizeof(sockaddr_in), rfcReq, sizeof(rfcReq));
            if (target.tryBothFormats)
            {
                RawSendTo(m_Sock4, stunSs, sizeof(sockaddr_in), osmReq, sizeof(osmReq));
            }
        };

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
                uint64_t remU64 = waitDeadlineMs - nowMs;
                if (firstStunReplyMs > 0)
                {
                    uint64_t graceEnd = firstStunReplyMs + 180ULL;
                    if (graceEnd <= nowMs) break;
                    remU64 = std::min(remU64, graceEnd - nowMs);
                }
                int remMs = static_cast<int>(remU64);
                if (remMs <= 0) break;
                pollfd pfd{m_Sock4, POLLIN, 0};
                if (::poll(&pfd, 1, remMs) <= 0) break;

                uint8_t resp[512]{};
                sockaddr_in from{};
                socklen_t fromLen = sizeof(from);
                ssize_t n = ::recvfrom(m_Sock4, resp, sizeof(resp), 0,
                                       reinterpret_cast<sockaddr*>(&from), &fromLen);
                if (n <= 0) continue;

                uint32_t mappedHostIp = 0;
                uint16_t mappedPort = 0;
                bool hasOtherAddr = false;
                uint32_t otherIpHost = 0;
                uint16_t otherPort = 0;

                if (n >= 24 && std::memcmp(resp, proto::kMagic, 4) == 0 &&
                    resp[5] == static_cast<uint8_t>(proto::WireMsgType::StunResp) &&
                    std::memcmp(resp + 8, &reqId, 8) == 0)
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

                if (mappedPort > 0 && mappedHostIp != 0 && ClassifyIPv4(mappedHostIp) != IPv4Class::Invalid)
                {
                    if (firstStunReplyMs == 0) firstStunReplyMs = NowMillis();
                    const uint32_t srvIp = ntohl(from.sin_addr.s_addr);
                    const uint16_t srvPort = ntohs(from.sin_port);
                    stunObservations.push_back({srvIp, srvPort, mappedHostIp, mappedPort});
                    if (!m_HasStunKeepaliveAddr)
                    {
                        m_StunKeepaliveAddr = from;
                        m_HasStunKeepaliveAddr = true;
                    }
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
            }
        };

        const uint64_t totalStunDeadline = NowMillis() + 950ULL;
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
            waitStunReplies(std::min<uint64_t>(NowMillis() + 260ULL, totalStunDeadline), 2);
        }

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
            waitStunReplies(std::min<uint64_t>(NowMillis() + 340ULL, totalStunDeadline), 2);
        }

        if (stunObservations.empty() && NowMillis() < totalStunDeadline)
        {
            for (const auto& target : stunTargets)
            {
                sendStunTo(target);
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
            std::memcpy(&srflx.addr, &mapped4, sizeof(sockaddr_in));
            srflx.addrLen = sizeof(sockaddr_in);
            srflx.type = "srflx";
            srflx.tier = 3;
            srflx.natKind = natSummary.kind;
            srflx.portStride = natSummary.stride;
            bool dup = false;
            for (const auto& c : candidates)
            {
                if (IsSameAddr(c.addr, srflx.addr)) { dup = true; break; }
            }
            if (!dup) candidates.push_back(srflx);
        }

        // Best-effort 120ms PCP/NAT-PMP router mapping on Wi-Fi/Ethernet LAN gateways
        if (primaryLanIpHost != 0 && m_LocalPort4 > 0)
        {
            uint32_t pcpExtIp = 0;
            uint16_t pcpExtPort = 0;
            if (TryFastPcpOrNatPmpUdpMap(primaryLanIpHost, m_LocalPort4, pcpExtIp, pcpExtPort))
            {
                sockaddr_in mapped4{};
                mapped4.sin_family = AF_INET;
                mapped4.sin_addr.s_addr = htonl(pcpExtIp);
                mapped4.sin_port = htons(pcpExtPort);
                CandidateEndpoint pcpEp;
                std::memcpy(&pcpEp.addr, &mapped4, sizeof(sockaddr_in));
                pcpEp.addrLen = sizeof(sockaddr_in);
                pcpEp.type = "srflx";
                pcpEp.tier = 3;
                pcpEp.natKind = nat::NatMappingKind::Cone;
                bool dup = false;
                for (const auto& c : candidates)
                {
                    if (IsSameAddr(c.addr, pcpEp.addr)) { dup = true; break; }
                }
                if (!dup)
                {
                    candidates.push_back(pcpEp);
                    LOGI("PCP/NAT-PMP mapped external IPv4 candidate -> %s", SockAddrToString(pcpEp.addr).c_str());
                }
            }
        }

        // Windows always advertises a loopback candidate so same-machine /
        // emulator peers can hole-punch without NAT. Omitting it made the
        // Android client unreachable from a host running on the same box.
        {
            CandidateEndpoint loopback;
            sockaddr_in lb4{};
            lb4.sin_family = AF_INET;
            inet_pton(AF_INET, "127.0.0.1", &lb4.sin_addr);
            lb4.sin_port = htons(m_LocalPort4);
            std::memcpy(&loopback.addr, &lb4, sizeof(sockaddr_in));
            loopback.addrLen = sizeof(sockaddr_in);
            loopback.type = "loopback";
            loopback.tier = 1;
            candidates.push_back(loopback);
        }

        m_SrflxCandidates.clear();
        for (const auto& candidate : candidates)
        {
            if (candidate.type == "srflx") m_SrflxCandidates.push_back(candidate);
        }
        outCandidatesJson = BuildCandidatesJson(candidates);
        LOGI("UDP bound (v4=%u, v6=%u), candidates=%s", m_LocalPort4, m_LocalPort6, outCandidatesJson.c_str());
        return true;
    }

    std::vector<CandidateEndpoint> MobileTransport::GatherLocalCandidates()
    {
        std::vector<CandidateEndpoint> candidates;
        ifaddrs* ifap = nullptr;
        if (getifaddrs(&ifap) != 0 || !ifap) return candidates;
        for (ifaddrs* ifa = ifap; ifa != nullptr; ifa = ifa->ifa_next)
        {
            if (!ifa->ifa_addr ||
                (ifa->ifa_flags & IFF_UP) == 0 || (ifa->ifa_flags & IFF_LOOPBACK) != 0) continue;
            if (ifa->ifa_addr->sa_family == AF_INET)
            {
                auto* sa4 = reinterpret_cast<sockaddr_in*>(ifa->ifa_addr);
                const bool isMesh = IsDirectMeshInterface(ifa);
                const bool isTunLike = IsTailscaleInterface(ifa);
                const bool allowTs = m_PreferTailscale.load(std::memory_order_relaxed) && isTunLike;
                const IPv4Class cls = ClassifyIPv4(ntohl(sa4->sin_addr.s_addr), allowTs);
                if (cls == IPv4Class::Invalid || cls == IPv4Class::Loopback) continue;
                // Keep Clash/Mihomo generic tun0 RFC1918 out, while allowing explicit mesh (zt/wg/easytier/nebula)
                if (isTunLike && !isMesh && cls != IPv4Class::Tailscale) continue;

                CandidateEndpoint ep;
                std::memcpy(&ep.addr, sa4, sizeof(sockaddr_in));
                reinterpret_cast<sockaddr_in*>(&ep.addr)->sin_port = htons(m_LocalPort4);
                ep.addrLen = sizeof(sockaddr_in);
                ep.type = cls == IPv4Class::Tailscale ? "ts4" : (cls == IPv4Class::Lan ? "lan4" : "pub4");
                ep.tier = cls == IPv4Class::Tailscale ? 0 : (cls == IPv4Class::Lan ? 1 : 3);
                candidates.push_back(ep);
            }
            else if (ifa->ifa_addr->sa_family == AF_INET6 && m_Sock6 >= 0)
            {
                auto* sa6 = reinterpret_cast<sockaddr_in6*>(ifa->ifa_addr);
                if (!IsPublicDynamicIPv6(sa6->sin6_addr)) continue;
                const bool isTs6 = IsTailscaleIpv6(sa6->sin6_addr);
                CandidateEndpoint ep;
                sockaddr_in6 clean6{};
                clean6.sin6_family = AF_INET6;
                clean6.sin6_addr = sa6->sin6_addr;
                clean6.sin6_port = htons(m_LocalPort6);
                std::memcpy(&ep.addr, &clean6, sizeof(sockaddr_in6));
                ep.addrLen = sizeof(sockaddr_in6);
                ep.type = isTs6 ? "ts6" : "pub6";
                ep.tier = isTs6 ? 0 : 2;
                candidates.push_back(ep);
            }
        }
        freeifaddrs(ifap);
        return candidates;
    }

    bool MobileTransport::RefreshCandidates(std::string& outCandidatesJson)
    {
        if (m_Closed.load(std::memory_order_acquire) || m_RelayMode.load(std::memory_order_acquire) ||
            IsConnected() || m_Sock4 < 0)
        {
            return false;
        }
        auto candidates = GatherLocalCandidates();
        for (const auto& srflx : m_SrflxCandidates) candidates.push_back(srflx);
        sockaddr_in lb4{};
        lb4.sin_family = AF_INET;
        inet_pton(AF_INET, "127.0.0.1", &lb4.sin_addr);
        lb4.sin_port = htons(m_LocalPort4);
        CandidateEndpoint loopback;
        std::memcpy(&loopback.addr, &lb4, sizeof(sockaddr_in));
        loopback.addrLen = sizeof(sockaddr_in);
        loopback.type = "loopback";
        loopback.tier = 1;
        candidates.push_back(loopback);
        outCandidatesJson = BuildCandidatesJson(candidates);
        return true;
    }

    std::string MobileTransport::SockAddrToString(const sockaddr_storage& ss)
    {
        char ip[INET6_ADDRSTRLEN]{};
        if (ss.ss_family == AF_INET)
        {
            const auto* sa4 = reinterpret_cast<const sockaddr_in*>(&ss);
            inet_ntop(AF_INET, &sa4->sin_addr, ip, sizeof(ip));
            return std::string(ip) + ":" + std::to_string(ntohs(sa4->sin_port));
        }
        if (ss.ss_family == AF_INET6)
        {
            const auto* sa6 = reinterpret_cast<const sockaddr_in6*>(&ss);
            inet_ntop(AF_INET6, &sa6->sin6_addr, ip, sizeof(ip));
            return "[" + std::string(ip) + "]:" + std::to_string(ntohs(sa6->sin6_port));
        }
        return {};
    }

    std::string MobileTransport::BuildCandidatesJson(const std::vector<CandidateEndpoint>& list)
    {
        std::ostringstream oss;
        oss << "[";
        for (size_t i = 0; i < list.size(); ++i)
        {
            if (i > 0) oss << ",";
            char ip[INET6_ADDRSTRLEN]{};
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
            oss << "{\"ip\":\"" << ip << "\",\"port\":" << port << ",\"type\":\"" << list[i].type << "\"";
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

    std::vector<CandidateEndpoint> MobileTransport::ParseCandidatesJson(const char* jsonStr, bool preferTailscale)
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
            if (!std::regex_search(obj, mIp, ipRegex) || !std::regex_search(obj, mPort, portRegex))
                continue;
            std::string ipStr = mIp[1].str();
            int portVal = std::atoi(mPort[1].str().c_str());
            if (portVal <= 0 || portVal > 65535) continue;
            std::string typeStr = std::regex_search(obj, mType, typeRegex) ? mType[1].str() : "";
            nat::NatMappingKind candNat = std::regex_search(obj, mNat, natRegex)
                                              ? nat::ParseNatMappingKind(mNat[1].str())
                                              : nat::NatMappingKind::Unknown;
            int32_t candStride = 0;
            if (std::regex_search(obj, mStride, strideRegex))
            {
                candStride = std::clamp(std::atoi(mStride[1].str().c_str()), -64, 64);
            }

            sockaddr_in sa4{};
            if (inet_pton(AF_INET, ipStr.c_str(), &sa4.sin_addr) == 1)
            {
                uint32_t ipHost = ntohl(sa4.sin_addr.s_addr);
                const bool isTs = preferTailscale && typeStr == "ts4" && IsTailscaleIpv4(ipHost);
                IPv4Class cls = ClassifyIPv4(ipHost, isTs);
                if (cls == IPv4Class::Invalid) continue;
                sa4.sin_family = AF_INET;
                sa4.sin_port = htons(static_cast<uint16_t>(portVal));
                CandidateEndpoint ep;
                std::memcpy(&ep.addr, &sa4, sizeof(sockaddr_in));
                ep.addrLen = sizeof(sockaddr_in);
                if (cls == IPv4Class::Tailscale)
                {
                    ep.type = "ts4";
                    ep.tier = 0;
                }
                else
                {
                    ep.type = typeStr.empty() ? (cls == IPv4Class::Lan ? "lan4" : "srflx") : typeStr;
                    ep.tier = (cls == IPv4Class::Lan || cls == IPv4Class::Loopback) ? 1 : 3;
                }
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
                if (isTs6 && !preferTailscale) continue;
                sa6.sin6_family = AF_INET6;
                sa6.sin6_port = htons(static_cast<uint16_t>(portVal));
                CandidateEndpoint ep;
                std::memcpy(&ep.addr, &sa6, sizeof(sockaddr_in6));
                ep.addrLen = sizeof(sockaddr_in6);
                ep.type = isTs6 ? "ts6" : "pub6";
                ep.tier = isTs6 ? 0 : 2;
                result.push_back(ep);
            }
        }
        return result;
    }

    bool MobileTransport::ConnectPeerP2P(
        const uint8_t sessionToken[16],
        const char* peerCandidatesJson,
        int32_t punchTimeoutMs,
        int32_t& outTransportRoute,
        std::string& outActiveEndpoint)
    {
        if (m_Sock4 < 0 || !sessionToken) return false;
        const int32_t attempt = ++m_PunchAttemptCount;
        std::memcpy(m_SessionToken, sessionToken, 16);
        outTransportRoute = 0;

        auto setNonBlock = [](int s)
        {
            if (s < 0) return;
            int f = fcntl(s, F_GETFL, 0);
            if (f >= 0) fcntl(s, F_SETFL, f | O_NONBLOCK);
        };
        setNonBlock(m_Sock4);
        setNonBlock(m_Sock6);

        const bool preferTs = m_PreferTailscale.load(std::memory_order_relaxed);
        auto peerCandidates = ParseCandidatesJson(peerCandidatesJson, preferTs);
        if (peerCandidates.empty())
        {
            LOGW("No valid peer candidates for direct P2P");
            return false;
        }
        const size_t primaryCandCount = peerCandidates.size();

        // Collect up to 4 unique peer public IPv4 egress blades + NAT type/stride hints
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
                if (bt.ipHost == ipHost) { seenIp = true; break; }
            }
            if (!seenIp && birthdayTargets.size() < 4)
            {
                birthdayTargets.push_back({ipHost, ntohs(sa4->sin_port), c.natKind, c.portStride});
            }
        }

        // Immediate attempt-1 stride-guided + neighbor port prediction, wider offsets on attempt >= 2
        {
            static constexpr int kAttempt1Offsets[] = {1, 2, 3, -1};
            static constexpr int kAttempt2Offsets[] = {-1, 1, 2, -2, 3, -3, 4, -4, 5, 6, 8, -8, 12, -12, 16, -16};
            const int* offsets = (attempt == 1) ? kAttempt1Offsets : kAttempt2Offsets;
            const size_t offsetCount = (attempt == 1)
                                           ? (sizeof(kAttempt1Offsets) / sizeof(kAttempt1Offsets[0]))
                                           : (sizeof(kAttempt2Offsets) / sizeof(kAttempt2Offsets[0]));
            std::vector<CandidateEndpoint> expanded;
            auto appendExpanded = [&](const CandidateEndpoint& baseCand, int p)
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
                        appendExpanded(c, basePort + k * st);
                        if (k <= 3)
                        {
                            appendExpanded(c, basePort + k * st + 1);
                            appendExpanded(c, basePort + k * st - 1);
                        }
                    }
                }
                for (size_t oi = 0; oi < offsetCount; ++oi)
                {
                    appendExpanded(c, basePort + offsets[oi]);
                }
            }
            for (auto& ex : expanded)
            {
                peerCandidates.push_back(std::move(ex));
            }
        }

        bool hasTier0 = false, hasTier1 = false, hasTier2 = false, hasTier3 = false;
        for (const auto& c : peerCandidates)
        {
            if (c.tier == 0) hasTier0 = true;
            else if (c.tier == 1) hasTier1 = true;
            else if (c.tier == 2 && m_Sock6 >= 0) hasTier2 = true;
            else if (c.tier == 3) hasTier3 = true;
        }

        uint8_t punchPkt[24]{};
        std::memcpy(punchPkt, proto::kMagic, 4);
        punchPkt[4] = proto::kVersion;
        punchPkt[5] = static_cast<uint8_t>(proto::WireMsgType::Punch);
        punchPkt[6] = static_cast<uint8_t>(m_LocalRole);
        std::memcpy(punchPkt + 8, m_SessionToken, 16);

        uint8_t punchAckPkt[24]{};
        std::memcpy(punchAckPkt, proto::kMagic, 4);
        punchAckPkt[4] = proto::kVersion;
        punchAckPkt[5] = static_cast<uint8_t>(proto::WireMsgType::PunchAck);
        punchAckPkt[6] = static_cast<uint8_t>(m_LocalRole);
        std::memcpy(punchAckPkt + 8, m_SessionToken, 16);

        const uint64_t tStart = NowMillis();
        const uint64_t tStartTier1 = (attempt == 1 && hasTier0) ? 25ULL : 0ULL;
        const uint64_t tStartTier2 = (attempt == 1) ? (tStartTier1 + (hasTier1 ? 35ULL : 0ULL)) : 0ULL;
        const uint64_t tStartTier3 = (attempt == 1) ? (tStartTier2 + (hasTier2 ? 70ULL : 0ULL)) : 0ULL;
        const bool fastAbortSymRand = nat::ShouldFastAbortSymmetricPair(
            m_LocalNatKind, peerNatKind, hasTier0 || hasTier1 || hasTier2);
        const uint64_t effectiveBudgetMs = fastAbortSymRand
                                               ? static_cast<uint64_t>(std::min(std::max(500, punchTimeoutMs), 900))
                                               : static_cast<uint64_t>(std::max(500, punchTimeoutMs));
        if (fastAbortSymRand)
        {
            LOGI("Both peers are random-symmetric NAT with no LAN/TS/IPv6 paths; capping blind UDP punch to %llums",
                 static_cast<unsigned long long>(effectiveBudgetMs));
        }
        const uint64_t deadline = tStart + effectiveBudgetMs;

        uint64_t lastBlastMs = 0;
        uint64_t lastStunKeepaliveMs = 0;
        uint64_t ackGraceDeadline = 0;
        bool receivedPunch = false;
        bool receivedAck = false;
        int bestTier = 99;
        uint32_t bestRttMs = UINT32_MAX;
        sockaddr_storage bestPeer{};
        socklen_t bestPeerLen = 0;
        int bestSock = -1;
        std::vector<uint64_t> candLastSendUs(peerCandidates.size(), 0ULL);

        static constexpr int kLowTtlSteps[5] = {2, 3, 4, 6, 9};
        int wanBlastCount = 0;

        // fastp2p-grade persistent 128-socket micro-burst birthday pool (survives Attempt 1 -> Attempt 2!)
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
            std::vector<uint16_t> randWords(1024, 0);
            if (!RandomBytes(reinterpret_cast<uint8_t*>(randWords.data()),
                             randWords.size() * sizeof(uint16_t)))
            {
                uint64_t seed = NowMicros();
                for (auto& rp : randWords)
                {
                    seed = seed * 6364136223846793005ULL + 1442695040888963407ULL;
                    rp = static_cast<uint16_t>(seed >> 33);
                }
            }
            birthdaySprayTargets = nat::BuildSmartBirthdaySpraySchedule(
                birthdayTargets, excludeList, randWords.data(), randWords.size(), 1024);
        };

        if (birthdayActivated)
        {
            buildBirthdaySchedule();
        }

        auto activateBirthdayPool = [&]()
        {
            if (birthdayActivated || birthdayTargets.empty()) return;
            birthdayActivated = true;

            static constexpr size_t kBirthdaySockCount = 128;
            m_BirthdaySocks.reserve(kBirthdaySockCount);
            while (m_BirthdaySocks.size() < kBirthdaySockCount)
            {
                int bs = ::socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
                if (bs < 0) break;
                int bufSz = 96 * 1024;
                setsockopt(bs, SOL_SOCKET, SO_RCVBUF, &bufSz, sizeof(bufSz));
                setsockopt(bs, SOL_SOCKET, SO_SNDBUF, &bufSz, sizeof(bufSz));
                sockaddr_in bAddr{};
                bAddr.sin_family = AF_INET;
                bAddr.sin_addr.s_addr = INADDR_ANY;
                bAddr.sin_port = 0;
                if (::bind(bs, reinterpret_cast<const sockaddr*>(&bAddr), sizeof(bAddr)) != 0)
                {
                    ::close(bs);
                    continue;
                }
                setNonBlock(bs);
                m_BirthdaySocks.push_back(bs);
            }

            buildBirthdaySchedule();
            LOGI("Symmetric NAT birthday punch activated (persistentPool=%zu sockets, sprayTargets=%zu, egressBlades=%zu, peerNat=%s)",
                 m_BirthdaySocks.size(), birthdaySprayTargets.size(), birthdayTargets.size(),
                 nat::NatMappingKindToString(peerNatKind));
        };

        std::vector<pollfd> pollFds;
        pollFds.reserve(136);

        while (!m_Closed.load(std::memory_order_acquire))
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

            const uint64_t blastInterval = elapsed < 300ULL ? 20ULL : (elapsed < 1000ULL ? 40ULL : 75ULL);
            if (lastBlastMs == 0 || now - lastBlastMs >= blastInterval)
            {
                lastBlastMs = now;
                bool sentWanThisBlast = false;
                for (size_t idx = 0; idx < peerCandidates.size(); ++idx)
                {
                    const auto& cand = peerCandidates[idx];
                    if (cand.tier == 1 && elapsed < tStartTier1) continue;
                    if (cand.tier == 2 && (elapsed < tStartTier2 || m_Sock6 < 0)) continue;
                    if (cand.tier == 3 && elapsed < tStartTier3) continue;
                    int txSock = (cand.addr.ss_family == AF_INET6) ? m_Sock6 : m_Sock4;
                    if (txSock < 0) continue;

                    if (cand.tier >= 2)
                    {
                        sentWanThisBlast = true;
                        if (wanBlastCount < 5 && idx < primaryCandCount)
                        {
                            RawSendToWithTtl(txSock, cand.addr, cand.addrLen,
                                             punchPkt, sizeof(punchPkt), kLowTtlSteps[wanBlastCount]);
                        }
                        if (wanBlastCount == 0) continue;
                    }
                    candLastSendUs[idx] = NowMicros();
                    RawSendTo(txSock, cand.addr, cand.addrLen, punchPkt, sizeof(punchPkt));
                }
                if (sentWanThisBlast) ++wanBlastCount;

                if (birthdayActivated && !receivedPunch && !m_BirthdaySocks.empty() && !birthdayTargets.empty())
                {
                    uint32_t microBurstSent = 0;
                    auto paceMicroBurst = [&]()
                    {
                        if (++microBurstSent >= 24U)
                        {
                            microBurstSent = 0;
                            usleep(750);
                        }
                    };

                    const size_t batchSocks = std::min(m_BirthdaySocks.size(), static_cast<size_t>(16));
                    for (size_t k = 0; k < batchSocks; ++k)
                    {
                        int bs = m_BirthdaySocks[(birthdaySockCursor + k) % m_BirthdaySocks.size()];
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
                        const size_t sprayBatch = std::min(birthdaySprayTargets.size(), static_cast<size_t>(20));
                        for (size_t k = 0; k < sprayBatch; ++k)
                        {
                            const auto& stg = birthdaySprayTargets[(birthdaySprayCursor + k) % birthdaySprayTargets.size()];
                            sockaddr_storage dst{};
                            auto* dst4 = reinterpret_cast<sockaddr_in*>(&dst);
                            dst4->sin_family = AF_INET;
                            dst4->sin_addr.s_addr = htonl(stg.ipHost);
                            dst4->sin_port = htons(stg.port);
                            int tx = (k < 10) ? m_Sock4 : m_BirthdaySocks[(birthdaySockCursor + k) % m_BirthdaySocks.size()];
                            RawSendTo(tx, dst, sizeof(sockaddr_in), punchPkt, sizeof(punchPkt));
                            paceMicroBurst();
                        }
                        birthdaySprayCursor = (birthdaySprayCursor + sprayBatch) % birthdaySprayTargets.size();
                    }
                }

                if (m_HasStunKeepaliveAddr && (attempt >= 2 || elapsed >= 450ULL) &&
                    (lastStunKeepaliveMs == 0 || now - lastStunKeepaliveMs >= 350ULL))
                {
                    lastStunKeepaliveMs = now;
                    uint8_t rfcKa[20]{};
                    uint64_t kaId = NowMicros();
                    rfcKa[0] = 0x00;
                    rfcKa[1] = 0x01;
                    rfcKa[4] = 0x21;
                    rfcKa[5] = 0x12;
                    rfcKa[6] = 0xA4;
                    rfcKa[7] = 0x42;
                    std::memcpy(rfcKa + 8, &kaId, 8);
                    std::memcpy(rfcKa + 16, m_SessionToken, 4);
                    sockaddr_storage stunSs{};
                    std::memcpy(&stunSs, &m_StunKeepaliveAddr, sizeof(sockaddr_in));
                    RawSendTo(m_Sock4, stunSs, sizeof(sockaddr_in), rfcKa, sizeof(rfcKa));
                }
                if (receivedPunch && bestSock >= 0)
                {
                    RawSendTo(bestSock, bestPeer, bestPeerLen, punchAckPkt, sizeof(punchAckPkt));
                }
            }

            pollFds.clear();
            pollFds.push_back({m_Sock4, POLLIN, 0});
            if (m_Sock6 >= 0) pollFds.push_back({m_Sock6, POLLIN, 0});
            for (int bs : m_BirthdaySocks)
            {
                if (bs >= 0) pollFds.push_back({bs, POLLIN, 0});
            }

            int sel = ::poll(pollFds.data(), static_cast<nfds_t>(pollFds.size()), 12);
            if (sel > 0)
            {
                for (size_t i = 0; i < pollFds.size(); ++i)
                {
                    if ((pollFds[i].revents & POLLIN) == 0) continue;
                    int rs = pollFds[i].fd;
                    for (int drain = 0; drain < 32; ++drain)
                    {
                        uint8_t buf[2048];
                        sockaddr_storage from{};
                        socklen_t fromLen = sizeof(from);
                        ssize_t n = ::recvfrom(rs, buf, sizeof(buf), 0,
                                               reinterpret_cast<sockaddr*>(&from), &fromLen);
                        if (n <= 0) break;
                        if (n >= 24 && std::memcmp(buf, proto::kMagic, 4) == 0 && buf[4] == proto::kVersion)
                        {
                            auto type = static_cast<proto::WireMsgType>(buf[5]);
                            if ((type == proto::WireMsgType::Punch || type == proto::WireMsgType::PunchAck) &&
                                std::memcmp(buf + 8, m_SessionToken, 16) == 0 &&
                                buf[6] != static_cast<uint8_t>(m_LocalRole))
                            {
                                int tier = ClassifySockAddrTier(from, preferTs);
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

                                // RTT-aware candidate selection (parity with Windows OsmiumTransport):
                                // direct low-RTT LAN/IPv6/IPv4 P2P beats a higher-RTT Tailscale DERP path!
                                auto isBetterInitial = [&](int candTier, uint32_t candRtt, int curTier, uint32_t curRtt) -> bool
                                {
                                    if (curTier >= 99) return true;
                                    const bool candIsTs = (preferTs && candTier == 0);
                                    const bool curIsTs = (preferTs && curTier == 0);
                                    const bool candIsLan = (candTier == 1);
                                    const bool curIsLan = (curTier == 1);
                                    if (candIsLan && !curIsLan && candRtt > 0 && (curRtt == UINT32_MAX || candRtt <= curRtt + 5U))
                                        return true;
                                    if (curIsLan && !candIsLan && curRtt > 0 && (candRtt == 0 || curRtt <= candRtt + 5U))
                                        return false;
                                    if (curIsTs && !candIsTs && candRtt > 0 && curRtt != UINT32_MAX && candRtt + 10U < curRtt)
                                        return true;
                                    if (candIsTs && !curIsTs && curRtt != UINT32_MAX && candRtt > 0 && curRtt + 10U < candRtt)
                                        return false;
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

        if (!receivedPunch || bestSock < 0)
        {
            LOGW("P2P punch attempt %d did not complete within %llums (keeping %zu birthday sockets for retry)",
                 attempt, static_cast<unsigned long long>(effectiveBudgetMs), m_BirthdaySocks.size());
            return false;
        }

        for (int i = 0; i < 3; ++i)
        {
            if (i > 0) usleep(2000);
            RawSendTo(bestSock, bestPeer, bestPeerLen, punchAckPkt, sizeof(punchAckPkt));
        }

        const bool wonOnBirthdaySock = (bestSock != m_Sock4 && bestSock != m_Sock6);
        if (wonOnBirthdaySock)
        {
            ConfigureUdpBuffers(bestSock);
            sockaddr_in winSa{};
            socklen_t winSaLen = sizeof(winSa);
            if (::getsockname(bestSock, reinterpret_cast<sockaddr*>(&winSa), &winSaLen) == 0)
            {
                m_LocalPort4 = ntohs(winSa.sin_port);
            }
            if (m_Sock4 >= 0) ::close(m_Sock4);
            m_Sock4 = bestSock;
            LOGI("Birthday attack socket won P2P punch (localPort=%u -> peer=%s)",
                 m_LocalPort4, SockAddrToString(bestPeer).c_str());
        }
        // Release all non-winning birthday pool sockets now that direct P2P succeeded.
        ReleaseBirthdayPool(bestSock);

        m_ActiveSock.store(bestSock, std::memory_order_release);
        m_PeerAddr = bestPeer;
        m_PeerAddrLen = bestPeerLen;
        m_Route.store(RouteFromTier(bestTier), std::memory_order_release);
        m_Connected.store(true, std::memory_order_release);

        if (bestSock == m_Sock4 && m_Sock6 >= 0) { ::close(m_Sock6); m_Sock6 = -1; }
        else if (bestSock == m_Sock6 && m_Sock4 >= 0) { ::close(m_Sock4); m_Sock4 = -1; }

        setNonBlock(bestSock);

        // Keep DSCP at default Best-Effort (0x00 / WMM AC_BE). Marking UDP sockets with
        // EF (0xB8 / WMM AC_VO) disables A-MPDU aggregation on Android Wi-Fi drivers and
        // routers, causing periodic latency spikes and packet bursts to drop.
        int tos = 0;
        if (m_PeerAddr.ss_family == AF_INET6)
            setsockopt(bestSock, IPPROTO_IPV6, IPV6_TCLASS, &tos, sizeof(tos));
        else
            setsockopt(bestSock, IPPROTO_IP, IP_TOS, &tos, sizeof(tos));

        // Never call ::connect() on Android/Linux UDP sockets: a connected UDP socket caches
        // the initial interface route (failing permanently with ENETUNREACH/EPERM on Wi-Fi<->5G
        // or VPN transitions), turns transient ICMP unreachable into sticky ECONNREFUSED, and
        // drops packets if the peer's NAT port shifts. Unconnected sendto/recvfrom lets both
        // sides migrate paths transparently on the very first AEAD-verified packet.
        m_UdpConnected.store(false, std::memory_order_release);
        m_SocketNeedsRebind.store(false, std::memory_order_release);
        m_LastSocketRebindMs.store(NowMillis(), std::memory_order_relaxed);
        m_LastAuthRxMs.store(NowMillis(), std::memory_order_relaxed);

        if (m_KcpEnabled.load(std::memory_order_acquire))
        {
            StartKcp();
        }

        outTransportRoute = m_Route.load(std::memory_order_relaxed);
        outActiveEndpoint = SockAddrToString(m_PeerAddr);
        LOGI("P2P connected route=%d endpoint=%s", outTransportRoute, outActiveEndpoint.c_str());
        return true;
    }

    bool MobileTransport::EnableRelay(const uint8_t sessionToken[16], const char* label)
    {
        if (!sessionToken || m_Closed.load(std::memory_order_acquire)) return false;
        StopKcp();
        std::memcpy(m_SessionToken, sessionToken, 16);

        int s4 = -1;
        int s6 = -1;
        {
            std::lock_guard<std::mutex> sl(m_SendMutex);
            s4 = m_Sock4;
            s6 = m_Sock6;
            m_Sock4 = -1;
            m_Sock6 = -1;
            m_ActiveSock.store(-1, std::memory_order_release);
            m_UdpConnected.store(false, std::memory_order_release);
            m_PunchAttemptCount = 0;
            ReleaseBirthdayPool(-1);
        }
        if (s4 >= 0) ::close(s4);
        if (s6 >= 0 && s6 != s4) ::close(s6);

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
            std::memset(m_RecvWindow, 0, sizeof(m_RecvWindow));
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
        }
        {
            std::lock_guard<std::mutex> ql(m_RelaySendMutex);
            m_RelayHighSendQueue.clear();
            m_RelayAudioSendQueue.clear();
            m_RelayDropSendQueue.clear();
        }

        m_RelayMode.store(true, std::memory_order_release);
        m_Route.store(static_cast<int32_t>(TransportRoute::CloudRelay), std::memory_order_release);
        m_Connected.store(true, std::memory_order_release);
        LOGI("Cloud Relay enabled: %s", label ? label : "WSS");
        return true;
    }

    void MobileTransport::PushRelayBatch(const uint8_t* batch, size_t len)
    {
        if (!batch || len < 2 || m_Closed.load(std::memory_order_acquire)) return;
        size_t pos = 0;
        {
            std::lock_guard<std::mutex> lock(m_RelayRecvMutex);
            while (pos + 2 <= len)
            {
                uint16_t pktLen = static_cast<uint16_t>(batch[pos]) |
                                  (static_cast<uint16_t>(batch[pos + 1]) << 8);
                pos += 2;
                if (pktLen == 0 || pos + pktLen > len) break;
                if (m_RelayRecvQueue.size() > 8192)
                {
                    m_RelayRecvQueue.pop_front();
                }
                m_RelayRecvQueue.emplace_back(batch + pos, batch + pos + pktLen);
                pos += pktLen;
            }
        }
        m_RelayRecvCv.notify_one();
    }

    int32_t MobileTransport::PollRelayOutgoing(uint8_t* outBuf, int32_t bufCap, int32_t* outIsDroppable)
    {
        std::lock_guard<std::mutex> lock(m_RelaySendMutex);
        auto* q = !m_RelayHighSendQueue.empty()
                      ? &m_RelayHighSendQueue
                      : (!m_RelayAudioSendQueue.empty()
                             ? &m_RelayAudioSendQueue
                             : (!m_RelayDropSendQueue.empty() ? &m_RelayDropSendQueue : nullptr));
        if (!q) return 0;
        const auto& front = q->front();
        int32_t len = static_cast<int32_t>(front.data.size());
        if (len > bufCap)
        {
            return -len;
        }
        std::memcpy(outBuf, front.data.data(), front.data.size());
        if (outIsDroppable) *outIsDroppable = front.isDroppable ? 1 : 0;
        q->pop_front();
        return len;
    }

    bool MobileTransport::SetSessionKey(const uint8_t aesKey[32])
    {
        if (!aesKey) return false;
        std::lock_guard<std::mutex> lockSend(m_SendMutex);
        std::lock_guard<std::mutex> lockRecv(m_RecvCryptoMutex);

        uint8_t c2hKey[32]{};
        uint8_t h2cKey[32]{};
        if (!DeriveDirectionalSubkey(aesKey, "OSM1-C2H-AES256-GCM", c2hKey) ||
            !DeriveDirectionalSubkey(aesKey, "OSM1-H2C-AES256-GCM", h2cKey))
        {
            return false;
        }

        bool ok = (m_LocalRole == proto::PeerRole::Host)
                      ? (m_EncCtx.SetKey(h2cKey) && m_DecCtx.SetKey(c2hKey))
                      : (m_EncCtx.SetKey(c2hKey) && m_DecCtx.SetKey(h2cKey));
        std::memset(c2hKey, 0, sizeof(c2hKey));
        std::memset(h2cKey, 0, sizeof(h2cKey));
        return ok;
    }

    bool MobileTransport::RawSendToWithTtl(int sock, const sockaddr_storage& target, socklen_t addrLen,
                                           const void* data, size_t len, int ttl)
    {
        if (sock < 0 || m_Closed.load(std::memory_order_acquire) || addrLen <= 0) return false;
        if (ttl <= 0 || ttl >= 64)
        {
            return RawSendTo(sock, target, addrLen, data, len);
        }

        int prevTtl = 64;
        socklen_t optLen = sizeof(prevTtl);
        bool isV6 = (target.ss_family == AF_INET6);
        if (isV6)
        {
            if (::getsockopt(sock, IPPROTO_IPV6, IPV6_UNICAST_HOPS, &prevTtl, &optLen) != 0 || prevTtl <= 0)
            {
                prevTtl = 64;
            }
            ::setsockopt(sock, IPPROTO_IPV6, IPV6_UNICAST_HOPS, &ttl, sizeof(ttl));
        }
        else
        {
            if (::getsockopt(sock, IPPROTO_IP, IP_TTL, &prevTtl, &optLen) != 0 || prevTtl <= 0)
            {
                prevTtl = 64;
            }
            ::setsockopt(sock, IPPROTO_IP, IP_TTL, &ttl, sizeof(ttl));
        }

        bool ok = RawSendTo(sock, target, addrLen, data, len);

        if (isV6)
        {
            ::setsockopt(sock, IPPROTO_IPV6, IPV6_UNICAST_HOPS, &prevTtl, sizeof(prevTtl));
        }
        else
        {
            ::setsockopt(sock, IPPROTO_IP, IP_TTL, &prevTtl, sizeof(prevTtl));
        }
        return ok;
    }

    bool MobileTransport::RawSendTo(int sock, const sockaddr_storage& target, socklen_t addrLen,
                                    const void* data, size_t len)
    {
        if (sock < 0 || m_Closed.load(std::memory_order_acquire) || addrLen <= 0) return false;
        ssize_t sent = ::sendto(sock, data, len, 0,
                                reinterpret_cast<const sockaddr*>(&target), addrLen);
        if (sent < 0 && (errno == EAGAIN || errno == EWOULDBLOCK))
        {
            usleep(200);
            sent = ::sendto(sock, data, len, 0,
                            reinterpret_cast<const sockaddr*>(&target), addrLen);
        }
        return sent == static_cast<ssize_t>(len);
    }

    bool MobileTransport::EncryptFrame(const uint8_t* plain, size_t plainLen, uint8_t* outWire, size_t& outWireLen)
    {
        if (!m_EncCtx.IsInitialized()) return false;
        outWireLen = sizeof(proto::EncryptedFrameHeader) + plainLen;
        auto* hdr = reinterpret_cast<proto::EncryptedFrameHeader*>(outWire);
        std::memcpy(hdr->magic, proto::kMagic, 4);
        hdr->version = proto::kVersion;
        hdr->msgType = static_cast<uint8_t>(proto::WireMsgType::EncryptedData);

        const uint64_t seq64 = m_SendSequence.fetch_add(1, std::memory_order_relaxed);
        hdr->flags = static_cast<uint16_t>((seq64 >> 32) & 0xFFFFU);
        hdr->sequence = static_cast<uint32_t>(seq64 & 0xFFFFFFFFULL);

        std::memcpy(hdr->nonce, m_NoncePrefix, 4);
        hdr->nonce[4] = static_cast<uint8_t>(m_LocalRole);
        for (int i = 0; i < 7; ++i)
        {
            hdr->nonce[5 + i] = static_cast<uint8_t>((seq64 >> (i * 8)) & 0xFFU);
        }

        return m_EncCtx.Encrypt(
            hdr->nonce,
            outWire,
            12,
            plain,
            plainLen,
            outWire + sizeof(proto::EncryptedFrameHeader),
            hdr->tag);
    }

    bool MobileTransport::FramePlaintext(const uint8_t* plain, size_t plainLen, uint8_t* outWire, size_t& outWireLen)
    {
        outWireLen = sizeof(proto::EncryptedFrameHeader) + plainLen;
        auto* hdr = reinterpret_cast<proto::EncryptedFrameHeader*>(outWire);
        std::memset(hdr, 0, sizeof(*hdr));
        std::memcpy(hdr->magic, proto::kMagic, 4);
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
            std::memcpy(outWire + sizeof(proto::EncryptedFrameHeader), plain, plainLen);
        }
        return true;
    }

    bool MobileTransport::RecordReceivedSequence(uint64_t seq)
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
                std::memcpy(m_RecvWindow, next, sizeof(m_RecvWindow));
                m_RecvWindow[0] |= 1ULL;
            }
            if (newlyLost > 0) m_LostPacketCount.fetch_add(newlyLost, std::memory_order_relaxed);
            m_MaxRecvSeq = seq;
        }
        else
        {
            const uint64_t diff = m_MaxRecvSeq - seq;
            // In Cloud Relay mode, Windows assigns wire sequences before enqueueing into 4
            // priority queues (ctrl/audio/video/aux), so older aux/video frames can legitimately
            // arrive behind newer ctrl packets; match Windows OsmiumTransport by bypassing
            // replay-window drop over TLS-authenticated WebSocket relay.
            if (!m_RelayMode.load(std::memory_order_relaxed))
            {
                // Tolerate deep reordering up to 16384 packets across video + multi-lane file transfer.
                if (diff >= 16384) return false;
                if (diff < kWindowBits)
                {
                    const uint32_t w = static_cast<uint32_t>(diff / 64ULL);
                    const uint64_t bit = 1ULL << (diff % 64ULL);
                    if ((m_RecvWindow[w] & bit) != 0ULL) return false;
                    m_RecvWindow[w] |= bit;
                }
            }
        }
        m_RecvPacketCount.fetch_add(1, std::memory_order_relaxed);

        // Live 1-2 second sliding window loss rate (0.01% units) for HUD & host congestion feedback.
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
                                     ? static_cast<uint32_t>(std::min<uint64_t>(
                                           10000ULL, ((m_WinLost + m_PrevWinLost) * 10000ULL) / winTotal))
                                     : 0U;
        m_RecentLossX100.store(pctX100, std::memory_order_relaxed);
        return true;
    }

    bool MobileTransport::DecryptFrame(const uint8_t* wire, size_t wireLen, std::vector<uint8_t>& outPlain)
    {
        if (wireLen < sizeof(proto::EncryptedFrameHeader)) return false;
        const auto* hdr = reinterpret_cast<const proto::EncryptedFrameHeader*>(wire);
        if (std::memcmp(hdr->magic, proto::kMagic, 4) != 0 ||
            hdr->version != proto::kVersion ||
            hdr->msgType != static_cast<uint8_t>(proto::WireMsgType::EncryptedData))
        {
            return false;
        }
        if (hdr->nonce[4] != static_cast<uint8_t>(ExpectedRemoteRole())) return false;

        const uint64_t seq = (static_cast<uint64_t>(hdr->flags) << 32) | static_cast<uint64_t>(hdr->sequence);
        if (seq == 0) return false;
        for (int i = 0; i < 6; ++i)
        {
            if (hdr->nonce[5 + i] != static_cast<uint8_t>((seq >> (i * 8)) & 0xFFU)) return false;
        }

        size_t cipherLen = wireLen - sizeof(proto::EncryptedFrameHeader);
        outPlain.resize(cipherLen);
        {
            std::lock_guard<std::mutex> lock(m_RecvCryptoMutex);
            if (!m_DecCtx.Decrypt(
                    hdr->nonce,
                    wire,
                    12,
                    wire + sizeof(proto::EncryptedFrameHeader),
                    cipherLen,
                    hdr->tag,
                    outPlain.data()))
            {
                return false;
            }
        }
        return RecordReceivedSequence(seq);
    }

    bool MobileTransport::UnframePlaintext(const uint8_t* wire, size_t wireLen, std::vector<uint8_t>& outPlain)
    {
        if (wireLen < sizeof(proto::EncryptedFrameHeader)) return false;
        const auto* hdr = reinterpret_cast<const proto::EncryptedFrameHeader*>(wire);
        if (std::memcmp(hdr->magic, proto::kMagic, 4) != 0 ||
            hdr->version != proto::kVersion ||
            hdr->msgType != static_cast<uint8_t>(proto::WireMsgType::PlainData))
        {
            return false;
        }
        if (hdr->nonce[4] != static_cast<uint8_t>(ExpectedRemoteRole())) return false;

        const uint64_t seq = (static_cast<uint64_t>(hdr->flags) << 32) | static_cast<uint64_t>(hdr->sequence);
        if (seq == 0) return false;
        for (int i = 0; i < 6; ++i)
        {
            if (hdr->nonce[5 + i] != static_cast<uint8_t>((seq >> (i * 8)) & 0xFFU)) return false;
        }
        if (!RecordReceivedSequence(seq)) return false;

        size_t bodyLen = wireLen - sizeof(proto::EncryptedFrameHeader);
        outPlain.resize(bodyLen);
        if (bodyLen > 0)
        {
            std::memcpy(outPlain.data(), wire + sizeof(proto::EncryptedFrameHeader), bodyLen);
        }
        return true;
    }

    void MobileTransport::SetKcpEnabled(bool enabled)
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

    void MobileTransport::StartKcp()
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
            const bool isPureLan = (activeRoute == static_cast<int32_t>(TransportRoute::LanIPv4));
            const uint32_t kcpMtu = isPureLan ? proto::kKcpMtu : 1080U;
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
                // BBR + RACK congestion control (nocwnd=0) with 1024-seg window & bounded queue
                // saturates LAN & 50ms+ Tailscale/WAN links without bufferbloat stalls.
                m_KcpAux->SetNoDelay(1, 5, 3, 0);
                m_KcpAux->SetMinRto(40);
                m_KcpAux->SetWndSize(1024, 1024);
                m_KcpAux->SetMaxQueued(1024U);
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
            m_KcpPumpThread = std::thread(&MobileTransport::KcpPumpLoop, this);
        }
        m_KcpPumpCv.notify_one();
    }

    void MobileTransport::StopKcp()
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

    uint32_t MobileTransport::EffectiveAuxFlushCap() const
    {
        const int32_t route = m_Route.load(std::memory_order_relaxed);
        if (route == static_cast<int32_t>(TransportRoute::LanIPv4)) return 64U;
        if (route == static_cast<int32_t>(TransportRoute::Tailscale)) return 32U;
        return 16U;
    }

    void MobileTransport::SendKcpSegments(const std::vector<std::vector<uint8_t>>& segments, bool allowPacingSleep)
    {
        if (segments.empty() || m_Closed.load(std::memory_order_acquire) || m_RelayMode.load(std::memory_order_acquire))
        {
            return;
        }
        const int32_t route = m_Route.load(std::memory_order_relaxed);
        const bool paceWan = allowPacingSleep && (route != static_cast<int32_t>(TransportRoute::LanIPv4));
        const int paceUs = (route == static_cast<int32_t>(TransportRoute::Tailscale)) ? 120 : 180;
        alignas(8) uint8_t pktBuf[sizeof(proto::AppPacketHeader) + 2048];
        size_t sentInBurst = 0;
        for (const auto& seg : segments)
        {
            if (seg.empty()) continue;
            if (paceWan && sentInBurst > 0 && (sentInBurst % 8U) == 0U)
            {
                std::this_thread::sleep_for(std::chrono::microseconds(paceUs));
            }
            if (seg.size() <= 2048)
            {
                std::memset(pktBuf, 0, sizeof(proto::AppPacketHeader));
                std::memcpy(pktBuf + sizeof(proto::AppPacketHeader), seg.data(), seg.size());
                SendRawEncrypted(proto::AppPacketType::KcpSegment, pktBuf,
                                 sizeof(proto::AppPacketHeader) + seg.size());
            }
            else
            {
                std::vector<uint8_t> dynBuf(sizeof(proto::AppPacketHeader) + seg.size(), 0);
                std::memcpy(dynBuf.data() + sizeof(proto::AppPacketHeader), seg.data(), seg.size());
                SendRawEncrypted(proto::AppPacketType::KcpSegment, dynBuf.data(), dynBuf.size());
            }
            ++sentInBurst;
        }
    }

    void MobileTransport::KcpPumpLoop()
    {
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

    bool MobileTransport::HandleIncomingKcpSegment(
        const uint8_t* segData,
        size_t segLen,
        std::vector<uint8_t>& outPlain)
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
                else if (sess->AckCount() >= 8U || sess->WaitSnd() > 0)
                {
                    sess->Flush(nowMs, ackSegs, EffectiveAuxFlushCap());
                }
            }
            if (!m_KcpDeliveredQueue.empty())
            {
                outPlain = std::move(m_KcpDeliveredQueue.front());
                m_KcpDeliveredQueue.pop_front();
                delivered = true;
            }
        }
        if (!ackSegs.empty())
        {
            SendKcpSegments(ackSegs, conv == proto::kKcpConvAux);
        }
        if (conv == proto::kKcpConvControl || !ackSegs.empty())
        {
            m_KcpPumpCv.notify_one();
        }
        return delivered;
    }

    bool MobileTransport::SendEncrypted(proto::AppPacketType type, const void* appPayload, size_t len)
    {
        if (!m_Connected.load(std::memory_order_acquire) || m_Closed.load(std::memory_order_acquire))
            return false;
        if (!appPayload || len < sizeof(proto::AppPacketHeader)) return false;

        if (!m_RelayMode.load(std::memory_order_acquire) && m_KcpActive.load(std::memory_order_acquire))
        {
            const uint32_t conv = proto::SelectKcpChannel(type, appPayload, len);
            if (conv != 0)
            {
                std::vector<uint8_t> appMsg(len);
                std::memcpy(appMsg.data(), appPayload, len);
                appMsg[0] = static_cast<uint8_t>(type);

                std::vector<std::vector<uint8_t>> outSegs;
                bool sent = false;
                bool auxBackpressure = false;
                {
                    std::lock_guard<std::mutex> kl(m_KcpMutex);
                    kcp::KcpSession* sess = (conv == proto::kKcpConvControl) ? m_KcpCtrl.get() : m_KcpAux.get();
                    if (sess)
                    {
                        const uint32_t nowMs = static_cast<uint32_t>(NowMillis());
                        if (conv == proto::kKcpConvControl &&
                            (appMsg[1] & proto::kAppFlagHasActionSeq) == 0 &&
                            proto::IsDroppableStalePress(type, appMsg.data(), appMsg.size()) &&
                            sess->IsCongestedStale(nowMs, 48U, 1200U))
                        {
                            return true;
                        }
                        if (sess->Send(appMsg.data(), appMsg.size(), nowMs))
                        {
                            // Cap synchronous flush burst on caller threads (KcpPumpLoop handles
                            // remaining queued retransmits) so network drops never stall callers.
                            const uint32_t syncCap = (conv == proto::kKcpConvAux) ? EffectiveAuxFlushCap() : 8U;
                            sess->Flush(nowMs, outSegs, syncCap);
                            sent = true;
                        }
                        else if (conv == proto::kKcpConvControl)
                        {
                            // Drain pending control segments and retry once so mouse/key releases
                            // stay strictly ordered inside KCP instead of falling back to raw UDP.
                            sess->Flush(nowMs, outSegs, 8U);
                            if (sess->Send(appMsg.data(), appMsg.size(), nowMs))
                            {
                                sess->Flush(nowMs, outSegs, 8U);
                                sent = true;
                            }
                        }
                        else if (conv == proto::kKcpConvAux)
                        {
                            // NEVER fall back to unreliable raw UDP when KCP aux queue is full:
                            // flush pending segments and return false for clean backpressure.
                            sess->Flush(nowMs, outSegs, EffectiveAuxFlushCap());
                            auxBackpressure = true;
                        }
                    }
                }
                if (!outSegs.empty())
                {
                    // Never sleep_for() on SendEncrypted caller threads (Dart UI / SendThread);
                    // WAN pacing sleeps run exclusively inside KcpPumpLoop.
                    SendKcpSegments(outSegs, false);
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

        return SendRawEncrypted(type, appPayload, len);
    }

    bool MobileTransport::SendRawEncrypted(proto::AppPacketType type, const void* appPayload, size_t len)
    {
        if (!m_Connected.load(std::memory_order_acquire) || m_Closed.load(std::memory_order_acquire))
            return false;
        if (!appPayload || len < sizeof(proto::AppPacketHeader)) return false;

        constexpr size_t kFastStackPlainCap = 2048;
        alignas(16) uint8_t stackPlain[kFastStackPlainCap];
        alignas(16) uint8_t stackWire[sizeof(proto::EncryptedFrameHeader) + kFastStackPlainCap];
        std::vector<uint8_t> dynPlain;
        std::vector<uint8_t> dynWire;

        uint8_t* plainPtr = nullptr;
        uint8_t* wirePtr = nullptr;
        if (len <= kFastStackPlainCap)
        {
            plainPtr = stackPlain;
            wirePtr = stackWire;
        }
        else
        {
            dynPlain.resize(len);
            dynWire.resize(sizeof(proto::EncryptedFrameHeader) + len);
            plainPtr = dynPlain.data();
            wirePtr = dynWire.data();
        }

        std::memcpy(plainPtr, appPayload, len);
        plainPtr[0] = static_cast<uint8_t>(type);

        size_t wireLen = 0;
        bool ok = false;
        if (m_RelayMode.load(std::memory_order_acquire))
        {
            {
                std::lock_guard<std::mutex> lock(m_SendMutex);
                ok = m_EncryptionEnabled.load(std::memory_order_acquire)
                         ? EncryptFrame(plainPtr, len, wirePtr, wireLen)
                         : FramePlaintext(plainPtr, len, wirePtr, wireLen);
            }
            if (!ok) return false;
            const bool isAudio = (type == proto::AppPacketType::AudioFrame ||
                                  type == proto::AppPacketType::ClientMicAudioFrame);
            const bool droppable = (type == proto::AppPacketType::VideoChunk ||
                                    type == proto::AppPacketType::VideoFecChunk);
            std::vector<uint8_t> wireVec(wirePtr, wirePtr + wireLen);
            std::lock_guard<std::mutex> ql(m_RelaySendMutex);
            if (isAudio)
            {
                while (m_RelayAudioSendQueue.size() >= 8)
                {
                    m_RelayAudioSendQueue.pop_front();
                }
                m_RelayAudioSendQueue.push_back({std::move(wireVec), true});
            }
            else if (droppable)
            {
                if (m_RelayDropSendQueue.size() > 128)
                {
                    m_RelayDropSendQueue.pop_front();
                }
                m_RelayDropSendQueue.push_back({std::move(wireVec), true});
            }
            else
            {
                if (type == proto::AppPacketType::AuxData && m_RelayHighSendQueue.size() >= 1024)
                {
                    return false;
                }
                m_RelayHighSendQueue.push_back({std::move(wireVec), false});
            }
            return true;
        }

        // Keep UDP send() serialized with wire sequence assignment inside m_SendMutex
        // to eliminate multi-threaded wire sequence reordering & false loss spikes!
        std::lock_guard<std::mutex> lock(m_SendMutex);
        ok = m_EncryptionEnabled.load(std::memory_order_acquire)
                 ? EncryptFrame(plainPtr, len, wirePtr, wireLen)
                 : FramePlaintext(plainPtr, len, wirePtr, wireLen);
        if (!ok) return false;

        const int activeSock = m_ActiveSock.load(std::memory_order_acquire);
        if (activeSock < 0 || m_Closed.load(std::memory_order_acquire)) return false;

        if (m_UdpConnected.load(std::memory_order_acquire))
        {
            ssize_t sent = ::send(activeSock, wirePtr, wireLen, 0);
            for (int retry = 0; retry < 4 && sent < 0 && (errno == EAGAIN || errno == EWOULDBLOCK); ++retry)
            {
                sched_yield();
                sent = ::send(activeSock, wirePtr, wireLen, 0);
            }
            return sent == static_cast<ssize_t>(wireLen);
        }

        sockaddr_storage peer{};
        socklen_t peerLen = 0;
        {
            std::lock_guard<std::mutex> pl(m_PeerAddrMutex);
            peer = m_PeerAddr;
            peerLen = m_PeerAddrLen;
        }
        ssize_t sent = ::sendto(activeSock, wirePtr, wireLen, 0,
                                reinterpret_cast<const sockaddr*>(&peer), peerLen);
        for (int retry = 0; retry < 4 && sent < 0 && (errno == EAGAIN || errno == EWOULDBLOCK); ++retry)
        {
            sched_yield();
            sent = ::sendto(activeSock, wirePtr, wireLen, 0,
                            reinterpret_cast<const sockaddr*>(&peer), peerLen);
        }
        if (sent < 0)
        {
            const int err = errno;
            if (err == ENETUNREACH || err == EHOSTUNREACH || err == ENETDOWN ||
                err == EADDRNOTAVAIL || err == EPERM || err == EINVAL || err == ECONNREFUSED)
            {
                m_ConsecutiveRouteErrors.fetch_add(1, std::memory_order_relaxed);
                if (m_RebindsWithoutRx.load(std::memory_order_relaxed) > 0)
                {
                    m_PostRebindRouteErrors.fetch_add(1, std::memory_order_relaxed);
                }
                if (!m_SocketNeedsRebind.exchange(true, std::memory_order_acq_rel))
                {
                    WakeIo();
                }
            }
            return false;
        }
        m_ConsecutiveRouteErrors.store(0, std::memory_order_relaxed);
        return sent == static_cast<ssize_t>(wireLen);
    }

    bool MobileTransport::RebindUdpSocketForMigration(uint64_t nowMs, const char* reason)
    {
        if (m_Closed.load(std::memory_order_acquire) || m_RelayMode.load(std::memory_order_acquire))
        {
            return false;
        }
        const bool forcedByOsHint = m_NetworkChangedHint.exchange(false, std::memory_order_acq_rel);
        const bool isRouteError = (reason && std::strcmp(reason, "send-route-error") == 0);
        const uint64_t minCooldownMs = forcedByOsHint ? 350ULL : (isRouteError ? 1500ULL : 4000ULL);
        const uint64_t lastRebind = m_LastSocketRebindMs.load(std::memory_order_relaxed);
        if (lastRebind > 0 && nowMs >= lastRebind && (nowMs - lastRebind) < minCooldownMs)
        {
            if (forcedByOsHint)
            {
                m_NetworkChangedHint.store(true, std::memory_order_release);
            }
            return false;
        }

        int family = AF_INET;
        {
            std::lock_guard<std::mutex> pl(m_PeerAddrMutex);
            family = (m_PeerAddr.ss_family == AF_INET6) ? AF_INET6 : AF_INET;
        }

        int newSock = ::socket(family, SOCK_DGRAM, IPPROTO_UDP);
        if (newSock < 0) return false;

        if (family == AF_INET6)
        {
            int v6Only = 1;
            setsockopt(newSock, IPPROTO_IPV6, IPV6_V6ONLY, &v6Only, sizeof(v6Only));
        }
        ConfigureUdpBuffers(newSock);

        sockaddr_storage bindAddr{};
        socklen_t bindLen = 0;
        if (family == AF_INET6)
        {
            auto* b6 = reinterpret_cast<sockaddr_in6*>(&bindAddr);
            b6->sin6_family = AF_INET6;
            b6->sin6_addr = in6addr_any;
            b6->sin6_port = 0;
            bindLen = sizeof(sockaddr_in6);
        }
        else
        {
            auto* b4 = reinterpret_cast<sockaddr_in*>(&bindAddr);
            b4->sin_family = AF_INET;
            b4->sin_addr.s_addr = INADDR_ANY;
            b4->sin_port = 0;
            bindLen = sizeof(sockaddr_in);
        }
        if (::bind(newSock, reinterpret_cast<const sockaddr*>(&bindAddr), bindLen) != 0)
        {
            ::close(newSock);
            return false;
        }

        int flags = fcntl(newSock, F_GETFL, 0);
        if (flags >= 0) fcntl(newSock, F_SETFL, flags | O_NONBLOCK);
        int tos = 0;
        if (family == AF_INET6)
            setsockopt(newSock, IPPROTO_IPV6, IPV6_TCLASS, &tos, sizeof(tos));
        else
            setsockopt(newSock, IPPROTO_IP, IP_TOS, &tos, sizeof(tos));

        int oldSock = -1;
        {
            std::lock_guard<std::mutex> sl(m_SendMutex);
            if (m_Closed.load(std::memory_order_acquire) || m_RelayMode.load(std::memory_order_acquire))
            {
                ::close(newSock);
                return false;
            }
            oldSock = m_ActiveSock.exchange(newSock, std::memory_order_acq_rel);
            if (family == AF_INET6)
            {
                m_Sock6 = newSock;
            }
            else
            {
                m_Sock4 = newSock;
            }
            m_UdpConnected.store(false, std::memory_order_release);
            m_SocketNeedsRebind.store(false, std::memory_order_release);
            m_LastSocketRebindMs.store(nowMs, std::memory_order_relaxed);
            m_RebindsWithoutRx.fetch_add(1, std::memory_order_relaxed);
        }
        if (oldSock >= 0 && oldSock != newSock)
        {
            ::close(oldSock);
        }
        LOGW("Rebound UDP socket for path migration (reason=%s, family=%d, route=%d, rebinds=%u)",
             reason ? reason : "unknown", family, m_Route.load(std::memory_order_relaxed),
             m_RebindsWithoutRx.load(std::memory_order_relaxed));
        return true;
    }

    void MobileTransport::OpenPathForMigrationIfSilent(int /*sock*/, uint64_t nowMs)
    {
        if (m_Closed.load(std::memory_order_acquire) || m_RelayMode.load(std::memory_order_acquire))
        {
            return;
        }
        if (m_SocketNeedsRebind.load(std::memory_order_acquire))
        {
            RebindUdpSocketForMigration(nowMs, "send-route-error");
            return;
        }
        constexpr uint64_t kMigrationSilenceMs = 4500ULL;
        const uint64_t lastRx = m_LastAuthRxMs.load(std::memory_order_relaxed);
        if (lastRx > 0 && nowMs >= lastRx && (nowMs - lastRx) >= kMigrationSilenceMs)
        {
            RebindUdpSocketForMigration(nowMs, "udp-silence");
        }
    }

    void MobileTransport::AdoptPeerAddress(int /*sock*/, const sockaddr_storage& from, socklen_t fromLen, bool allowChange)
    {
        if (fromLen == 0) return;
        bool changed = false;
        std::string oldEp;
        std::string newEp;
        {
            std::lock_guard<std::mutex> pl(m_PeerAddrMutex);
            if (from.ss_family != m_PeerAddr.ss_family) return;
            oldEp = SockAddrToString(m_PeerAddr);
            newEp = SockAddrToString(from);
            changed = (oldEp != newEp);
            if (changed && !allowChange) return;
            if (changed)
            {
                m_PeerAddr = from;
                m_PeerAddrLen = fromLen;
            }
        }
        if (changed)
        {
            m_Route.store(
                RouteFromTier(ClassifySockAddrTier(from, m_PreferTailscale.load(std::memory_order_relaxed))),
                std::memory_order_release);
            LOGI("Peer path migrated %s -> %s", oldEp.c_str(), newEp.c_str());
        }
    }

    int MobileTransport::ReceiveEncrypted(std::vector<uint8_t>& outPlain, int timeoutMs)
    {
        if (m_Closed.load(std::memory_order_acquire)) return -1;

        if (!m_RelayMode.load(std::memory_order_acquire) && m_KcpActive.load(std::memory_order_acquire))
        {
            std::lock_guard<std::mutex> kl(m_KcpMutex);
            if (!m_KcpDeliveredQueue.empty())
            {
                outPlain = std::move(m_KcpDeliveredQueue.front());
                m_KcpDeliveredQueue.pop_front();
                return 1;
            }
        }

        if (m_RelayMode.load(std::memory_order_acquire))
        {
            std::vector<uint8_t> wire;
            {
                std::unique_lock<std::mutex> lock(m_RelayRecvMutex);
                if (m_RelayRecvQueue.empty())
                {
                    if (timeoutMs <= 0) return 0;
                    m_RelayRecvCv.wait_for(
                        lock,
                        std::chrono::milliseconds(timeoutMs),
                        [this] { return !m_RelayRecvQueue.empty() || m_Closed.load(std::memory_order_acquire); });
                }
                if (m_Closed.load(std::memory_order_acquire)) return -1;
                if (m_RelayRecvQueue.empty()) return 0;
                wire = std::move(m_RelayRecvQueue.front());
                m_RelayRecvQueue.pop_front();
            }
            bool ok = m_EncryptionEnabled.load(std::memory_order_acquire)
                          ? DecryptFrame(wire.data(), wire.size(), outPlain)
                          : UnframePlaintext(wire.data(), wire.size(), outPlain);
            if (ok)
            {
                m_LastAuthRxMs.store(NowMillis(), std::memory_order_relaxed);
                return 1;
            }
            return 0;
        }

        int activeSock = m_ActiveSock.load(std::memory_order_acquire);
        if (activeSock < 0) return -1;
        OpenPathForMigrationIfSilent(activeSock, NowMillis());
        activeSock = m_ActiveSock.load(std::memory_order_acquire);
        if (activeSock < 0) return -1;
        const bool udpConn = m_UdpConnected.load(std::memory_order_acquire);
        const bool nonBlocking = (timeoutMs <= 0);
        uint64_t deadline = 0;
        while (!m_Closed.load(std::memory_order_acquire))
        {
            uint8_t wireBuf[32768];
            sockaddr_storage from{};
            socklen_t fromLen = sizeof(from);
            ssize_t n = udpConn
                            ? ::recv(activeSock, wireBuf, sizeof(wireBuf), 0)
                            : ::recvfrom(activeSock, wireBuf, sizeof(wireBuf), 0,
                                         reinterpret_cast<sockaddr*>(&from), &fromLen);
            if (n < 0)
            {
                if (errno != EAGAIN && errno != EWOULDBLOCK)
                {
                    return m_Closed.load(std::memory_order_acquire) ? -1 : 0;
                }
                // Socket buffer drained (end of UDP burst): flush trailing KCP Aux ACKs immediately.
                if (m_KcpActive.load(std::memory_order_acquire))
                {
                    std::vector<std::vector<uint8_t>> tailAcks;
                    {
                        std::lock_guard<std::mutex> kl(m_KcpMutex);
                        if (m_KcpAux && m_KcpAux->AckCount() > 0)
                        {
                            m_KcpAux->Flush(static_cast<uint32_t>(NowMillis()), tailAcks, EffectiveAuxFlushCap());
                        }
                    }
                    if (!tailAcks.empty())
                    {
                        SendKcpSegments(tailAcks, true);
                    }
                }
                if (nonBlocking) return 0;
                const uint64_t now = NowMillis();
                if (deadline == 0) deadline = now + static_cast<uint64_t>(timeoutMs);
                if (now >= deadline) return 0;
                int rem = std::min<int>(static_cast<int>(deadline - now), 15);
                pollfd pfds[2]{};
                pfds[0] = {activeSock, POLLIN, 0};
                nfds_t nfds = 1;
                if (m_WakePipe[0] >= 0)
                {
                    pfds[1] = {m_WakePipe[0], POLLIN, 0};
                    nfds = 2;
                }
                int sel = ::poll(pfds, nfds, std::max(1, rem));
                if (sel == 0) return 0;
                if (sel < 0) return m_Closed.load(std::memory_order_acquire) ? -1 : 0;
                if (nfds == 2 && (pfds[1].revents & POLLIN) != 0)
                {
                    DrainWakePipe();
                    if (m_Closed.load(std::memory_order_acquire)) return -1;
                    if (m_SocketNeedsRebind.load(std::memory_order_acquire) ||
                        m_NetworkChangedHint.load(std::memory_order_acquire))
                    {
                        OpenPathForMigrationIfSilent(activeSock, NowMillis());
                        activeSock = m_ActiveSock.load(std::memory_order_acquire);
                        if (activeSock < 0) return -1;
                    }
                    continue;
                }
                if ((pfds[0].revents & (POLLERR | POLLNVAL | POLLHUP)) != 0)
                {
                    if (m_Closed.load(std::memory_order_acquire)) return -1;
                    m_SocketNeedsRebind.store(true, std::memory_order_release);
                    OpenPathForMigrationIfSilent(activeSock, NowMillis());
                    activeSock = m_ActiveSock.load(std::memory_order_acquire);
                    if (activeSock < 0) return -1;
                    return 0;
                }
                continue;
            }
            if (n == 0) continue;
            if (n >= 24 && std::memcmp(wireBuf, proto::kMagic, 4) == 0 && wireBuf[4] == proto::kVersion)
            {
                auto wireType = static_cast<proto::WireMsgType>(wireBuf[5]);
                if (wireType == proto::WireMsgType::Punch &&
                    std::memcmp(wireBuf + 8, m_SessionToken, 16) == 0 &&
                    wireBuf[6] != static_cast<uint8_t>(m_LocalRole))
                {
                    uint8_t ack[24]{};
                    std::memcpy(ack, proto::kMagic, 4);
                    ack[4] = proto::kVersion;
                    ack[5] = static_cast<uint8_t>(proto::WireMsgType::PunchAck);
                    ack[6] = static_cast<uint8_t>(m_LocalRole);
                    std::memcpy(ack + 8, m_SessionToken, 16);
                    if (udpConn)
                    {
                        ::send(activeSock, ack, sizeof(ack), 0);
                    }
                    else
                    {
                        RawSendTo(activeSock, from, fromLen, ack, sizeof(ack));
                    }
                    continue;
                }
                if (wireType == proto::WireMsgType::PunchAck)
                {
                    continue;
                }
                if (wireType == proto::WireMsgType::PathProbe &&
                    n >= 40 &&
                    std::memcmp(wireBuf + 8, m_SessionToken, 16) == 0 &&
                    wireBuf[6] != static_cast<uint8_t>(m_LocalRole))
                {
                    uint8_t ack[40]{};
                    std::memcpy(ack, wireBuf, 40);
                    ack[5] = static_cast<uint8_t>(proto::WireMsgType::PathProbeAck);
                    ack[6] = static_cast<uint8_t>(m_LocalRole);
                    if (udpConn)
                    {
                        ::send(activeSock, ack, sizeof(ack), 0);
                    }
                    else
                    {
                        RawSendTo(activeSock, from, fromLen, ack, sizeof(ack));
                    }
                    continue;
                }
                if (wireType == proto::WireMsgType::PathProbeAck)
                {
                    continue;
                }
            }

            bool ok = m_EncryptionEnabled.load(std::memory_order_acquire)
                          ? DecryptFrame(wireBuf, static_cast<size_t>(n), outPlain)
                          : UnframePlaintext(wireBuf, static_cast<size_t>(n), outPlain);
            if (!ok) continue;
            m_LastAuthRxMs.store(NowMillis(), std::memory_order_relaxed);
            m_RebindsWithoutRx.store(0, std::memory_order_relaxed);
            m_ConsecutiveRouteErrors.store(0, std::memory_order_relaxed);
            m_PostRebindRouteErrors.store(0, std::memory_order_relaxed);
            m_NetworkChangedAtMs.store(0, std::memory_order_release);
            if (!udpConn && fromLen > 0)
            {
                bool peerChanged = false;
                {
                    std::lock_guard<std::mutex> pl(m_PeerAddrMutex);
                    peerChanged = !IsSameAddr(from, m_PeerAddr);
                }
                if (peerChanged)
                {
                    AdoptPeerAddress(activeSock, from, fromLen, m_EncryptionEnabled.load(std::memory_order_acquire));
                }
            }

            if (outPlain.size() > sizeof(proto::AppPacketHeader) &&
                static_cast<proto::AppPacketType>(outPlain[0]) == proto::AppPacketType::KcpSegment)
            {
                std::vector<uint8_t> kcpRaw = std::move(outPlain);
                if (HandleIncomingKcpSegment(
                        kcpRaw.data() + sizeof(proto::AppPacketHeader),
                        kcpRaw.size() - sizeof(proto::AppPacketHeader),
                        outPlain))
                {
                    return 1;
                }
                continue;
            }
            return 1;
        }
        return -1;
    }

    int32_t MobileTransport::AuthenticateClient(
        const uint8_t authTag[32],
        int32_t desiredWidth,
        int32_t desiredHeight,
        int32_t desiredFps,
        int32_t desiredBitrateKbps,
        int32_t codecPreference,
        int32_t enableHdr,
        int32_t timeoutMs,
        std::string& outError)
    {
        proto::AuthRequestPayload req{};
        req.hdr.type = static_cast<uint8_t>(proto::AppPacketType::AuthRequest);
        const bool isAuxOnlyProfile =
            (desiredWidth == 320 && desiredHeight == 180 &&
             desiredFps > 0 && desiredFps <= 2 &&
             desiredBitrateKbps > 0 && desiredBitrateKbps <= 64);
        req.hdr.flags = isAuxOnlyProfile
            ? proto::kPeerCapAuxOnly
            : (proto::kPeerCapVideoFec | proto::kPeerCapInputStateSync);
        if (authTag) std::memcpy(req.authTag, authTag, 32);
        req.desiredWidth = desiredWidth;
        req.desiredHeight = desiredHeight;
        req.desiredFps = desiredFps;
        req.desiredBitrateKbps = desiredBitrateKbps;
        req.codecPreference = codecPreference;
        req.enableHdr = enableHdr;

        uint64_t deadline = NowMillis() + static_cast<uint64_t>(std::max(1000, timeoutMs));
        uint64_t lastSend = 0;
        int sendCount = 0;

        std::vector<uint8_t> plain;
        while (!m_Closed.load(std::memory_order_acquire) && NowMillis() < deadline)
        {
            uint64_t now = NowMillis();
            const uint64_t retryInterval = (sendCount < 5) ? 35ULL : 80ULL;
            if (lastSend == 0 || now - lastSend >= retryInterval)
            {
                SendEncrypted(proto::AppPacketType::AuthRequest, &req, sizeof(req));
                lastSend = now;
                sendCount++;
            }

            int r = ReceiveEncrypted(plain, 25);
            if (r < 0)
            {
                outError = "Transport closed during authentication";
                return 0;
            }
            if (r == 0 || plain.size() < sizeof(proto::AppPacketHeader)) continue;

            auto type = static_cast<proto::AppPacketType>(plain[0]);
            if (type == proto::AppPacketType::AuthResponse &&
                plain.size() >= sizeof(proto::AuthResponsePayload))
            {
                const auto* resp = reinterpret_cast<const proto::AuthResponsePayload*>(plain.data());
                if (resp->accepted != 0)
                {
                    LOGI("Client authenticated with host");
                    return 1;
                }
                char msgBuf[97]{};
                std::memcpy(msgBuf, resp->message, 96);
                outError = msgBuf[0] ? std::string(msgBuf) : "Host rejected authentication";
                return -1;
            }
        }
        outError = "Timed out waiting for host authentication response";
        return 0;
    }

    uint32_t MobileTransport::GetPacketLossPercentX100() const
    {
        return m_RecentLossX100.load(std::memory_order_relaxed);
    }
}
