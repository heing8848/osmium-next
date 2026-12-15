#pragma once

#include <algorithm>
#include <array>
#include <cstdint>
#include <cstring>
#include <string>
#include <unordered_set>
#include <vector>

namespace osmium::nat
{
    enum class NatMappingKind : uint8_t
    {
        Unknown = 0,
        Cone = 1,
        SymmetricSequential = 2,
        SymmetricRandom = 3,
        MultiEgress = 4
    };

    inline const char* NatMappingKindToString(NatMappingKind kind)
    {
        switch (kind)
        {
        case NatMappingKind::Cone: return "cone";
        case NatMappingKind::SymmetricSequential: return "sym_seq";
        case NatMappingKind::SymmetricRandom: return "sym_rand";
        case NatMappingKind::MultiEgress: return "multi_egress";
        default: return "";
        }
    }

    inline NatMappingKind ParseNatMappingKind(const std::string& text)
    {
        if (text == "cone") return NatMappingKind::Cone;
        if (text == "sym_seq") return NatMappingKind::SymmetricSequential;
        if (text == "sym_rand") return NatMappingKind::SymmetricRandom;
        if (text == "multi_egress") return NatMappingKind::MultiEgress;
        return NatMappingKind::Unknown;
    }

    inline uint16_t ReadBE16(const uint8_t* p)
    {
        return static_cast<uint16_t>((static_cast<uint16_t>(p[0]) << 8) | static_cast<uint16_t>(p[1]));
    }

    inline uint32_t ReadBE32(const uint8_t* p)
    {
        return (static_cast<uint32_t>(p[0]) << 24) |
               (static_cast<uint32_t>(p[1]) << 16) |
               (static_cast<uint32_t>(p[2]) << 8) |
               static_cast<uint32_t>(p[3]);
    }

    inline void WriteBE16(uint8_t* p, uint16_t v)
    {
        p[0] = static_cast<uint8_t>((v >> 8) & 0xFFU);
        p[1] = static_cast<uint8_t>(v & 0xFFU);
    }

    inline void WriteBE32(uint8_t* p, uint32_t v)
    {
        p[0] = static_cast<uint8_t>((v >> 24) & 0xFFU);
        p[1] = static_cast<uint8_t>((v >> 16) & 0xFFU);
        p[2] = static_cast<uint8_t>((v >> 8) & 0xFFU);
        p[3] = static_cast<uint8_t>(v & 0xFFU);
    }

    struct RfcStunParsedReply
    {
        bool valid = false;
        uint32_t mappedIpHost = 0;
        uint16_t mappedPort = 0;
        bool hasOtherAddress = false;
        uint32_t otherIpHost = 0;
        uint16_t otherPort = 0;
    };

    // Parses RFC 5389 STUN Binding Success Response (IPv4):
    // - XOR-MAPPED-ADDRESS (0x0020) / MAPPED-ADDRESS (0x0001)
    // - OTHER-ADDRESS (0x802C) / CHANGED-ADDRESS (0x0005)
    inline RfcStunParsedReply ParseRfcStunBindingResponse(
        const uint8_t* resp,
        size_t len,
        const uint8_t expectedTxId12[12])
    {
        RfcStunParsedReply out{};
        if (!resp || !expectedTxId12 || len < 20) return out;
        if (resp[0] != 0x01 || resp[1] != 0x01) return out;
        if (resp[4] != 0x21 || resp[5] != 0x12 || resp[6] != 0xA4 || resp[7] != 0x42) return out;
        if (std::memcmp(resp + 8, expectedTxId12, 12) != 0) return out;

        const uint16_t attrTotalLen = ReadBE16(resp + 2);
        const size_t limit = (std::min)(len, static_cast<size_t>(20) + static_cast<size_t>(attrTotalLen));
        size_t pos = 20;
        bool hasXorMapped = false;

        while (pos + 4 <= limit)
        {
            const uint16_t attrType = ReadBE16(resp + pos);
            const uint16_t attrLen = ReadBE16(resp + pos + 2);
            const uint8_t* val = resp + pos + 4;
            if (pos + 4 + attrLen > limit) break;

            if (attrType == 0x0020U && attrLen >= 8 && val[1] == 0x01U)
            {
                out.mappedPort = static_cast<uint16_t>(ReadBE16(val + 2) ^ 0x2112U);
                out.mappedIpHost = ReadBE32(val + 4) ^ 0x2112A442U;
                hasXorMapped = (out.mappedPort > 0 && out.mappedIpHost != 0);
                out.valid = hasXorMapped;
            }
            else if (attrType == 0x0001U && attrLen >= 8 && val[1] == 0x01U && !hasXorMapped)
            {
                out.mappedPort = ReadBE16(val + 2);
                out.mappedIpHost = ReadBE32(val + 4);
                out.valid = (out.mappedPort > 0 && out.mappedIpHost != 0);
            }
            else if ((attrType == 0x802CU || attrType == 0x0005U) && attrLen >= 8 && val[1] == 0x01U)
            {
                const uint16_t otherPort = ReadBE16(val + 2);
                const uint32_t otherIp = ReadBE32(val + 4);
                if (otherPort > 0 && otherIp != 0)
                {
                    out.hasOtherAddress = true;
                    out.otherPort = otherPort;
                    out.otherIpHost = otherIp;
                }
            }

            pos += 4 + ((static_cast<size_t>(attrLen) + 3U) & ~static_cast<size_t>(3U));
        }
        return out;
    }

    struct StunObservation
    {
        uint32_t serverIpHost = 0;
        uint16_t serverPort = 0;
        uint32_t mappedIpHost = 0;
        uint16_t mappedPort = 0;
    };

    struct MappedEndpoint
    {
        uint32_t ipHost = 0;
        uint16_t port = 0;
    };

    struct NatProbeSummary
    {
        NatMappingKind kind = NatMappingKind::Unknown;
        int32_t stride = 0;
        size_t distinctServers = 0;
        std::vector<MappedEndpoint> uniqueEndpoints;
    };

    // Classifies NAT mapping behavior from multi-server STUN observations collected on the
    // same local UDP socket (inspired by fastp2p's multi-STUN NAT/stride/multi-egress analysis).
    inline NatProbeSummary ClassifyNatProbes(const std::vector<StunObservation>& observations)
    {
        NatProbeSummary summary{};
        std::vector<StunObservation> distinct;
        distinct.reserve(observations.size());

        for (const auto& ob : observations)
        {
            if (ob.mappedIpHost == 0 || ob.mappedPort == 0) continue;

            bool epSeen = false;
            for (const auto& ep : summary.uniqueEndpoints)
            {
                if (ep.ipHost == ob.mappedIpHost && ep.port == ob.mappedPort)
                {
                    epSeen = true;
                    break;
                }
            }
            if (!epSeen && summary.uniqueEndpoints.size() < 4)
            {
                summary.uniqueEndpoints.push_back({ob.mappedIpHost, ob.mappedPort});
            }

            bool srvSeen = false;
            for (const auto& prev : distinct)
            {
                if (prev.serverIpHost == ob.serverIpHost && prev.serverPort == ob.serverPort)
                {
                    srvSeen = true;
                    break;
                }
            }
            if (!srvSeen)
            {
                distinct.push_back(ob);
            }
        }

        summary.distinctServers = distinct.size();
        if (distinct.size() < 2)
        {
            summary.kind = NatMappingKind::Unknown;
            summary.stride = 0;
            return summary;
        }

        const uint32_t firstIp = distinct[0].mappedIpHost;
        bool multiIp = false;
        for (size_t i = 1; i < distinct.size(); ++i)
        {
            if (distinct[i].mappedIpHost != firstIp)
            {
                multiIp = true;
                break;
            }
        }
        if (multiIp)
        {
            summary.kind = NatMappingKind::MultiEgress;
            summary.stride = 0;
            return summary;
        }

        const uint16_t firstPort = distinct[0].mappedPort;
        bool allSamePort = true;
        for (size_t i = 1; i < distinct.size(); ++i)
        {
            if (distinct[i].mappedPort != firstPort)
            {
                allSamePort = false;
                break;
            }
        }
        if (allSamePort)
        {
            summary.kind = NatMappingKind::Cone;
            summary.stride = 0;
            return summary;
        }

        std::vector<int32_t> deltas;
        deltas.reserve(distinct.size() - 1);
        int posCount = 0;
        int negCount = 0;
        int32_t maxAbsDelta = 0;
        for (size_t i = 1; i < distinct.size(); ++i)
        {
            const int32_t d = static_cast<int32_t>(distinct[i].mappedPort) -
                              static_cast<int32_t>(distinct[i - 1].mappedPort);
            if (d == 0) continue;
            deltas.push_back(d);
            if (d > 0) ++posCount;
            else ++negCount;
            const int32_t ad = d < 0 ? -d : d;
            if (ad > maxAbsDelta) maxAbsDelta = ad;
        }

        // Sequential / low-drift symmetric NAT: monotonic deltas with bounded step |delta| <= 32.
        if (!deltas.empty() && maxAbsDelta <= 32 && (posCount == 0 || negCount == 0))
        {
            std::sort(deltas.begin(), deltas.end());
            int32_t med = deltas[deltas.size() / 2];
            if (med == 0) med = posCount > 0 ? 1 : -1;
            summary.kind = NatMappingKind::SymmetricSequential;
            summary.stride = med;
            return summary;
        }

        summary.kind = NatMappingKind::SymmetricRandom;
        summary.stride = 0;
        return summary;
    }

    struct PeerNatTarget
    {
        uint32_t ipHost = 0;
        uint16_t basePort = 0;
        NatMappingKind natKind = NatMappingKind::Unknown;
        int32_t stride = 0;
    };

    struct SprayTarget
    {
        uint32_t ipHost = 0;
        uint16_t port = 0;
    };

    // Builds a stride-guided + 1:1 interleaved CSPRNG random spray schedule across all peer
    // egress IPs (up to 4 blades) so Attempt 1 immediately hits both sequential strides and
    // random NAT4 ports instead of exhausting hundreds of sequential offsets before trying random.
    inline std::vector<SprayTarget> BuildSmartBirthdaySpraySchedule(
        const std::vector<PeerNatTarget>& targets,
        const std::vector<SprayTarget>& excludeList,
        const uint16_t* randWords,
        size_t randWordCount,
        size_t maxEntries = 1280)
    {
        std::vector<SprayTarget> result;
        if (targets.empty() || maxEntries == 0) return result;
        result.reserve(maxEntries);

        auto makeKey = [](uint32_t ip, uint16_t port) -> uint64_t
        {
            return (static_cast<uint64_t>(ip) << 16) | static_cast<uint64_t>(port);
        };

        std::unordered_set<uint64_t> seen;
        seen.reserve(maxEntries * 2 + excludeList.size() + 64);
        for (const auto& ex : excludeList)
        {
            seen.insert(makeKey(ex.ipHost, ex.port));
        }

        auto tryPushTo = [&](std::vector<SprayTarget>& dst, uint32_t ip, int portVal)
        {
            if (ip == 0 || portVal < 1024 || portVal > 65535) return;
            const uint16_t port = static_cast<uint16_t>(portVal);
            const uint64_t key = makeKey(ip, port);
            if (seen.insert(key).second)
            {
                dst.push_back({ip, port});
            }
        };

        // 1) Priority stride / nearby predicted ports across every egress IP
        std::vector<SprayTarget> predicted;
        predicted.reserve(512);
        const size_t targetCount = (std::min)(targets.size(), static_cast<size_t>(4));
        for (size_t t = 0; t < targetCount; ++t)
        {
            const auto& tg = targets[t];
            if (tg.ipHost == 0 || tg.basePort == 0) continue;

            if (tg.natKind == NatMappingKind::SymmetricSequential && tg.stride != 0)
            {
                const int32_t st = std::clamp(tg.stride, -32, 32);
                for (int k = 1; k <= 48; ++k)
                {
                    const int center = static_cast<int>(tg.basePort) + k * st;
                    tryPushTo(predicted, tg.ipHost, center);
                    if (k <= 16)
                    {
                        tryPushTo(predicted, tg.ipHost, center + 1);
                        tryPushTo(predicted, tg.ipHost, center - 1);
                    }
                }
                for (int k = 1; k <= 8; ++k)
                {
                    tryPushTo(predicted, tg.ipHost, static_cast<int>(tg.basePort) - k * st);
                }
            }
            else
            {
                for (int d = 1; d <= 36; ++d)
                {
                    tryPushTo(predicted, tg.ipHost, static_cast<int>(tg.basePort) + d);
                    tryPushTo(predicted, tg.ipHost, static_cast<int>(tg.basePort) - d);
                }
                for (int d = 38; d <= 128; d += 2)
                {
                    tryPushTo(predicted, tg.ipHost, static_cast<int>(tg.basePort) + d);
                    tryPushTo(predicted, tg.ipHost, static_cast<int>(tg.basePort) - d);
                }
            }
        }

        // 2) Deduplicated random ephemeral ports distributed round-robin across all egress blades
        std::vector<SprayTarget> randomTargets;
        randomTargets.reserve(maxEntries);
        uint64_t lcg = 0x9E3779B97F4A7C15ULL ^ (static_cast<uint64_t>(targets[0].basePort) << 17) ^
                       static_cast<uint64_t>(targets[0].ipHost);
        auto nextRandPort = [&](size_t idx) -> uint16_t
        {
            if (randWords && idx < randWordCount)
            {
                return static_cast<uint16_t>(1024U + (static_cast<uint32_t>(randWords[idx]) % (65535U - 1024U)));
            }
            lcg = lcg * 6364136223846793005ULL + 1442695040888963407ULL;
            return static_cast<uint16_t>(1024U + (static_cast<uint32_t>(lcg >> 33) % (65535U - 1024U)));
        };

        size_t rIdx = 0;
        const size_t maxRandAttempts = maxEntries * 3;
        for (size_t attempt = 0; attempt < maxRandAttempts && randomTargets.size() < maxEntries; ++attempt)
        {
            const auto& tg = targets[attempt % targetCount];
            if (tg.ipHost == 0) continue;
            const uint16_t rp = nextRandPort(rIdx++);
            tryPushTo(randomTargets, tg.ipHost, static_cast<int>(rp));
        }

        // 3) Interleave 1:1 (predicted : random) so Attempt 1 hits BOTH strided and random NAT4
        size_t pi = 0;
        size_t ri = 0;
        while (result.size() < maxEntries && (pi < predicted.size() || ri < randomTargets.size()))
        {
            if (pi < predicted.size() && result.size() < maxEntries)
            {
                result.push_back(predicted[pi++]);
            }
            if (ri < randomTargets.size() && result.size() < maxEntries)
            {
                result.push_back(randomTargets[ri++]);
            }
        }

        return result;
    }

    // Both sides are random-port symmetric NAT with no LAN/Tailscale/IPv6 alternative:
    // direct UDP hole punching has near-zero mathematical odds, so cap blind spray and
    // transition cleanly to Relay/WebRTC instead of burning 3.5-6.5 seconds.
    inline bool ShouldFastAbortSymmetricPair(
        NatMappingKind localNat,
        NatMappingKind peerNat,
        bool hasNonTier3Candidates)
    {
        return !hasNonTier3Candidates &&
               localNat == NatMappingKind::SymmetricRandom &&
               peerNat == NatMappingKind::SymmetricRandom;
    }

    // =========================================================================
    // Zero-Dependency PCP (RFC 6887) & NAT-PMP (RFC 6886) Pure Wire Helpers
    // =========================================================================

    inline void BuildPcpMapRequest(
        uint32_t localIpHost,
        uint16_t internalPort,
        uint16_t suggestedExtPort,
        bool isTcp,
        uint32_t lifetimeSec,
        const uint8_t nonce12[12],
        uint8_t out60[60])
    {
        std::memset(out60, 0, 60);
        out60[0] = 2; // PCP version 2
        out60[1] = 1; // Opcode MAP (request, R=0)
        WriteBE32(out60 + 4, lifetimeSec);
        // Client IPv4-mapped IPv6 address at bytes 8..23 (::ffff:a.b.c.d)
        out60[18] = 0xFF;
        out60[19] = 0xFF;
        WriteBE32(out60 + 20, localIpHost);
        if (nonce12)
        {
            std::memcpy(out60 + 24, nonce12, 12);
        }
        out60[36] = static_cast<uint8_t>(isTcp ? 6U : 17U); // IPPROTO_TCP / IPPROTO_UDP
        WriteBE16(out60 + 40, internalPort);
        WriteBE16(out60 + 42, suggestedExtPort);
        // Suggested external IP: unspecified IPv4-mapped (::ffff:0.0.0.0)
        out60[54] = 0xFF;
        out60[55] = 0xFF;
    }

    inline bool ParsePcpMapResponse(
        const uint8_t* resp,
        size_t len,
        const uint8_t expectedNonce12[12],
        bool isTcp,
        uint16_t expectedInternalPort,
        uint32_t& outExtIpHost,
        uint16_t& outExtPort,
        uint32_t& outLifetimeSec)
    {
        outExtIpHost = 0;
        outExtPort = 0;
        outLifetimeSec = 0;
        if (!resp || !expectedNonce12 || len < 60) return false;
        if (resp[0] != 2 || resp[1] != 0x81U) return false; // Version 2 + MAP response (R=1)
        if (resp[3] != 0) return false;                     // Result code != SUCCESS
        if (std::memcmp(resp + 24, expectedNonce12, 12) != 0) return false;
        if (resp[36] != static_cast<uint8_t>(isTcp ? 6U : 17U)) return false;

        const uint16_t rInt = ReadBE16(resp + 40);
        if (rInt != expectedInternalPort) return false;

        const uint32_t rLife = ReadBE32(resp + 4);
        const uint16_t rExt = ReadBE16(resp + 42);
        if (rLife == 0 || rExt == 0) return false;

        static constexpr uint8_t kV4MappedPrefix[12] = {0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xFF, 0xFF};
        if (std::memcmp(resp + 44, kV4MappedPrefix, 12) != 0) return false;
        const uint32_t extIp = ReadBE32(resp + 56);
        if (extIp == 0) return false;

        outExtIpHost = extIp;
        outExtPort = rExt;
        outLifetimeSec = rLife;
        return true;
    }

    inline void BuildNatPmpPublicAddrRequest(uint8_t out2[2])
    {
        out2[0] = 0; // NAT-PMP version 0
        out2[1] = 0; // Opcode 0 = External Address Request
    }

    inline bool ParseNatPmpPublicAddrResponse(
        const uint8_t* resp,
        size_t len,
        uint32_t& outExtIpHost)
    {
        outExtIpHost = 0;
        if (!resp || len < 12) return false;
        if (resp[0] != 0 || resp[1] != 0x80U) return false;
        if (ReadBE16(resp + 2) != 0) return false; // Result code == SUCCESS
        const uint32_t extIp = ReadBE32(resp + 8);
        if (extIp == 0) return false;
        outExtIpHost = extIp;
        return true;
    }

    inline void BuildNatPmpMapRequest(
        uint16_t internalPort,
        uint16_t suggestedExtPort,
        bool isTcp,
        uint32_t lifetimeSec,
        uint8_t out12[12])
    {
        std::memset(out12, 0, 12);
        out12[0] = 0;                    // NAT-PMP version 0
        out12[1] = isTcp ? 2U : 1U;      // 1 = Map UDP, 2 = Map TCP
        WriteBE16(out12 + 4, internalPort);
        WriteBE16(out12 + 6, suggestedExtPort);
        WriteBE32(out12 + 8, lifetimeSec);
    }

    inline bool ParseNatPmpMapResponse(
        const uint8_t* resp,
        size_t len,
        bool isTcp,
        uint16_t expectedInternalPort,
        uint16_t& outExtPort,
        uint32_t& outLifetimeSec)
    {
        outExtPort = 0;
        outLifetimeSec = 0;
        if (!resp || len < 16) return false;
        if (resp[0] != 0 || resp[1] != static_cast<uint8_t>(isTcp ? 0x82U : 0x81U)) return false;
        if (ReadBE16(resp + 2) != 0) return false; // Result code == SUCCESS
        if (ReadBE16(resp + 8) != expectedInternalPort) return false;
        const uint16_t extPort = ReadBE16(resp + 10);
        const uint32_t life = ReadBE32(resp + 12);
        if (extPort == 0 || life == 0) return false;
        outExtPort = extPort;
        outLifetimeSec = life;
        return true;
    }
}
