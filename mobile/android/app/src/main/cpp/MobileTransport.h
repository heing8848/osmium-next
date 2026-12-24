#pragma once

#include "MobileCrypto.h"
#include "OsmiumKcp.h"
#include "OsmiumNatHelper.h"
#include "OsmiumProtocol.h"

#include <atomic>
#include <condition_variable>
#include <cstdint>
#include <deque>
#include <memory>
#include <mutex>
#include <netinet/in.h>
#include <string>
#include <sys/socket.h>
#include <thread>
#include <vector>

namespace osmium::mobile
{
    enum class TransportRoute : int32_t
    {
        Unknown = 0,
        LanIPv4 = 1,
        PublicIPv6 = 2,
        P2pIPv4 = 3,
        CloudRelay = 4,
        Tailscale = 5
    };

    struct CandidateEndpoint
    {
        sockaddr_storage addr{};
        socklen_t addrLen = 0;
        std::string type;
        int tier = 3;
        nat::NatMappingKind natKind = nat::NatMappingKind::Unknown;
        int32_t portStride = 0;
    };

    struct RelayOutgoingPacket
    {
        std::vector<uint8_t> data;
        bool isDroppable = false;
    };

    class MobileTransport
    {
    public:
        MobileTransport();
        ~MobileTransport();

        MobileTransport(const MobileTransport&) = delete;
        MobileTransport& operator=(const MobileTransport&) = delete;

        void SetPreferTailscale(bool prefer) { m_PreferTailscale.store(prefer, std::memory_order_release); }
        bool GetPreferTailscale() const { return m_PreferTailscale.load(std::memory_order_acquire); }
        void SetLocalRole(proto::PeerRole role) { m_LocalRole = role; }
        proto::PeerRole GetLocalRole() const { return m_LocalRole; }
        proto::PeerRole ExpectedRemoteRole() const
        {
            return m_LocalRole == proto::PeerRole::Host ? proto::PeerRole::Client : proto::PeerRole::Host;
        }
        bool IsRelayMode() const { return m_RelayMode.load(std::memory_order_acquire); }

        bool InitializeAndProbeStun(
            const char* stunHost,
            uint16_t stunPort,
            std::string& outCandidatesJson);

        // Re-enumerates local interfaces without replacing bound UDP sockets.
        bool RefreshCandidates(std::string& outCandidatesJson);

        bool ConnectPeerP2P(
            const uint8_t sessionToken[16],
            const char* peerCandidatesJson,
            int32_t punchTimeoutMs,
            int32_t& outTransportRoute,
            std::string& outActiveEndpoint);

        bool EnableRelay(
            const uint8_t sessionToken[16],
            const char* label);

        void PushRelayBatch(const uint8_t* batch, size_t len);
        int32_t PollRelayOutgoing(uint8_t* outBuf, int32_t bufCap, int32_t* outIsDroppable);

        bool SetSessionKey(const uint8_t aesKey[32]);
        void SetEncryptionEnabled(bool enabled) { m_EncryptionEnabled.store(enabled, std::memory_order_release); }
        bool IsEncryptionEnabled() const { return m_EncryptionEnabled.load(std::memory_order_acquire); }
        void SetKcpEnabled(bool enabled);
        bool IsKcpActive() const { return m_KcpActive.load(std::memory_order_acquire); }

        bool SendEncrypted(proto::AppPacketType type, const void* appPayload, size_t len);
        int ReceiveEncrypted(std::vector<uint8_t>& outPlain, int timeoutMs);

        int32_t AuthenticateClient(
            const uint8_t authTag[32],
            int32_t desiredWidth,
            int32_t desiredHeight,
            int32_t desiredFps,
            int32_t desiredBitrateKbps,
            int32_t codecPreference,
            int32_t enableHdr,
            int32_t timeoutMs,
            std::string& outError);

        void Close();
        // Fast non-blocking I/O cancellation safe to call from UI threads and OS
        // emergency lifecycle hooks: sets closed state and wakes any poll()/CV waits
        // without joining background threads or closing FDs currently in use.
        void CancelIo();
        // Signals that the OS switched network interfaces (e.g. Wi-Fi <-> 5G / VPN).
        // Wakes RecvLoop immediately so the UDP socket rebinds onto the new route.
        void NotifyNetworkChanged();
        // Returns true when direct UDP has been completely silent after a network
        // switch or repeated post-rebind route errors, indicating an unrecoverable
        // path change (e.g. LAN -> 5G) that should trigger fast reconnect.
        bool ShouldAbortForNetworkSwitch(uint64_t nowMs, uint64_t effectiveRxMs) const;
        bool IsConnected() const
        {
            return m_Connected.load(std::memory_order_acquire) && !m_Closed.load(std::memory_order_acquire);
        }

        int32_t GetRoute() const { return m_Route.load(std::memory_order_relaxed); }
        void RecordRttMs(uint32_t rttMs)
        {
            m_RttMs.store(rttMs, std::memory_order_relaxed);
            m_RttSampleSeq.fetch_add(1, std::memory_order_release);
        }
        uint32_t GetRttMs() const { return m_RttMs.load(std::memory_order_relaxed); }
        uint64_t GetLastAuthRxMs() const { return m_LastAuthRxMs.load(std::memory_order_relaxed); }
        uint64_t GetRttSampleSeq() const { return m_RttSampleSeq.load(std::memory_order_acquire); }
        uint32_t GetPacketLossPercentX100() const;

        static uint64_t NowMillis();
        static uint64_t NowMicros();

    private:
        bool ResolveIPv4(const char* host, uint16_t port, sockaddr_in& outAddr);
        void ReleaseBirthdayPool(int keepSock = -1);
        bool RawSendTo(int sock, const sockaddr_storage& target, socklen_t addrLen, const void* data, size_t len);
        bool RawSendToWithTtl(int sock, const sockaddr_storage& target, socklen_t addrLen, const void* data, size_t len, int ttl);
        // Path migration: on fatal routing errors (Wi-Fi <-> 5G / VPN switch) or sustained
        // silence, rebind a fresh unconnected UDP socket so Android netd routes packets over
        // the new active interface and the Host seamlessly adopts our new IP:port.
        void OpenPathForMigrationIfSilent(int sock, uint64_t nowMs);
        bool RebindUdpSocketForMigration(uint64_t nowMs, const char* reason);
        void AdoptPeerAddress(int sock, const sockaddr_storage& from, socklen_t fromLen, bool allowChange);
        void WakeIo();
        void DrainWakePipe();
        bool EncryptFrame(const uint8_t* plain, size_t plainLen, uint8_t* outWire, size_t& outWireLen);
        bool FramePlaintext(const uint8_t* plain, size_t plainLen, uint8_t* outWire, size_t& outWireLen);
        bool DecryptFrame(const uint8_t* wire, size_t wireLen, std::vector<uint8_t>& outPlain);
        bool UnframePlaintext(const uint8_t* wire, size_t wireLen, std::vector<uint8_t>& outPlain);
        bool RecordReceivedSequence(uint64_t seq);
        bool SendRawEncrypted(proto::AppPacketType type, const void* appPayload, size_t len);
        uint32_t EffectiveAuxFlushCap() const;
        void SendKcpSegments(const std::vector<std::vector<uint8_t>>& segments, bool allowPacingSleep = false);
        bool HandleIncomingKcpSegment(const uint8_t* segData, size_t segLen, std::vector<uint8_t>& outPlain);
        void StartKcp();
        void StopKcp();
        void KcpPumpLoop();

        std::vector<CandidateEndpoint> GatherLocalCandidates();
        static std::string BuildCandidatesJson(const std::vector<CandidateEndpoint>& list);
        static std::vector<CandidateEndpoint> ParseCandidatesJson(const char* jsonStr, bool preferTailscale = true);
        static std::string SockAddrToString(const sockaddr_storage& ss);

        int m_Sock4 = -1;
        int m_Sock6 = -1;
        int m_WakePipe[2]{-1, -1};
        std::atomic<int> m_ActiveSock{-1};
        std::atomic<bool> m_UdpConnected{false};
        uint16_t m_LocalPort4 = 0;
        uint16_t m_LocalPort6 = 0;
        std::vector<CandidateEndpoint> m_SrflxCandidates;
        sockaddr_in m_StunKeepaliveAddr{};
        bool m_HasStunKeepaliveAddr = false;
        int32_t m_PunchAttemptCount = 0;
        std::vector<int> m_BirthdaySocks;
        nat::NatMappingKind m_LocalNatKind = nat::NatMappingKind::Unknown;
        int32_t m_LocalNatStride = 0;
        sockaddr_storage m_PeerAddr{};
        socklen_t m_PeerAddrLen = 0;
        std::mutex m_PeerAddrMutex; // guards m_PeerAddr against migration while unconnected
        std::atomic<uint64_t> m_LastAuthRxMs{0};
        std::atomic<bool> m_SocketNeedsRebind{false};
        std::atomic<uint64_t> m_LastSocketRebindMs{0};
        std::atomic<bool> m_NetworkChangedHint{false};
        std::atomic<uint64_t> m_NetworkChangedAtMs{0};
        std::atomic<uint32_t> m_ConsecutiveRouteErrors{0};
        std::atomic<uint32_t> m_PostRebindRouteErrors{0};
        std::atomic<uint32_t> m_RebindsWithoutRx{0};

        uint8_t m_SessionToken[16]{};
        uint8_t m_NoncePrefix[4]{};
        proto::PeerRole m_LocalRole = proto::PeerRole::Client;

        std::atomic<bool> m_Closed{false};
        std::atomic<bool> m_Connected{false};
        std::atomic<bool> m_RelayMode{false};
        std::atomic<bool> m_EncryptionEnabled{true};
        std::atomic<bool> m_PreferTailscale{true};
        std::atomic<int32_t> m_Route{0};
        std::atomic<uint32_t> m_RttMs{0};
        std::atomic<uint64_t> m_RttSampleSeq{0};

        std::mutex m_SendMutex;
        std::mutex m_RecvCryptoMutex;
        Aes256GcmContext m_EncCtx;
        Aes256GcmContext m_DecCtx;
        std::atomic<uint64_t> m_SendSequence{1};

        uint64_t m_FirstRecvSeq = 0;
        uint64_t m_MaxRecvSeq = 0;
        uint64_t m_RecvWindow[4]{};
        uint64_t m_WinStartMs = 0;
        uint64_t m_WinRecv = 0;
        uint64_t m_WinLost = 0;
        uint64_t m_PrevWinRecv = 0;
        uint64_t m_PrevWinLost = 0;
        std::atomic<uint32_t> m_RecentLossX100{0};
        std::atomic<uint64_t> m_RecvPacketCount{0};
        std::atomic<uint64_t> m_LostPacketCount{0};

        std::mutex m_RelayRecvMutex;
        std::condition_variable m_RelayRecvCv;
        std::deque<std::vector<uint8_t>> m_RelayRecvQueue;

        std::mutex m_RelaySendMutex;
        std::deque<RelayOutgoingPacket> m_RelayHighSendQueue;
        std::deque<RelayOutgoingPacket> m_RelayAudioSendQueue;
        std::deque<RelayOutgoingPacket> m_RelayDropSendQueue;

        std::atomic<bool> m_KcpEnabled{false};
        std::atomic<bool> m_KcpActive{false};
        std::mutex m_KcpMutex;
        std::condition_variable m_KcpPumpCv;
        bool m_KcpStop = false;
        std::unique_ptr<kcp::KcpSession> m_KcpCtrl;
        std::unique_ptr<kcp::KcpSession> m_KcpAux;
        std::deque<std::vector<uint8_t>> m_KcpDeliveredQueue;
        std::thread m_KcpPumpThread;
    };
}
