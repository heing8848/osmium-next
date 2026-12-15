#pragma once

#include "OsmiumCommon.h"
#include "OsmiumKcp.h"
#include "OsmiumNatHelper.h"
#include "OsmiumProtocol.h"

#include <bcrypt.h>
#include <atomic>
#include <condition_variable>
#include <deque>
#include <functional>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

namespace osmium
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

    using RelaySendFunc = std::function<bool(const uint8_t* data, size_t len, int32_t dropGroupId)>;

    struct CandidateEndpoint
    {
        sockaddr_storage addr{};
        int addrLen = 0;
        std::string type;
        int tier = 3;
        nat::NatMappingKind natKind = nat::NatMappingKind::Unknown;
        int32_t portStride = 0;
    };

    class OsmiumTransport
    {
    public:
        OsmiumTransport();
        ~OsmiumTransport();

        OsmiumTransport(const OsmiumTransport&) = delete;
        OsmiumTransport& operator=(const OsmiumTransport&) = delete;

        bool InitializeAndProbeStun(
            const char* stunHost,
            uint16_t stunPort,
            std::string& outCandidatesJson);
        bool RefreshCandidates(
            const char* stunHost,
            uint16_t stunPort,
            std::string& outCandidatesJson);
        void SetPreferTailscale(bool enabled) { m_PreferTailscale = enabled; }

        bool ConnectPeer(
            const uint8_t sessionToken[16],
            proto::PeerRole localRole,
            const char* peerCandidatesJson,
            int32_t punchTimeoutMs,
            int32_t& outTransportRoute,
            std::string& outActiveEndpoint);

        bool EnableRelay(
            const uint8_t sessionToken[16],
            proto::PeerRole localRole,
            RelaySendFunc sendFn,
            const char* endpointLabel);

        bool PushRelayPacket(const uint8_t* data, size_t len);
        bool PushRelayBatch(const uint8_t* batchData, size_t batchLen);

        bool SetSessionKey(const uint8_t aesKey[32]);
        void SetEncryptionEnabled(bool enabled) { m_EncryptionEnabled.store(enabled, std::memory_order_release); }
        bool IsEncryptionEnabled() const { return m_EncryptionEnabled.load(std::memory_order_acquire); }
        void SetKcpEnabled(bool enabled);
        bool IsKcpActive() const { return m_KcpActive.load(std::memory_order_acquire); }
        // proto::kPeerCap* bits exchanged in the auth handshake.
        void SetPeerCaps(uint8_t caps) { m_PeerCaps.store(caps, std::memory_order_release); }
        uint8_t GetPeerCaps() const { return m_PeerCaps.load(std::memory_order_acquire); }

        bool SendEncrypted(
            proto::AppPacketType pktType,
            const void* payload,
            size_t payloadLen);

        int ReceiveEncrypted(
            std::vector<uint8_t>& outPlaintext,
            int timeoutMs);

        void Close();
        bool IsConnected() const
        {
            return m_Connected.load(std::memory_order_acquire) && !m_Closed.load(std::memory_order_acquire);
        }

        int32_t GetTransportRoute() const { return m_Route.load(); }
        std::string GetActiveEndpointString() const;
        std::string GetLocalEndpointString() const;
        std::string GetRemoteEndpointString() const;
        uint16_t GetLocalPort() const { return m_ActiveLocalPort.load(); }

        void RecordRttMs(uint32_t rttMs)
        {
            m_LastRttMs.store(rttMs, std::memory_order_relaxed);
            m_RttSampleSeq.fetch_add(1, std::memory_order_release);
        }
        uint32_t GetLastRttMs() const { return m_LastRttMs.load(std::memory_order_relaxed); }
        uint64_t GetLastAuthRxMs() const { return m_LastAuthRxMs.load(std::memory_order_relaxed); }
        uint32_t GetPathMigrationCount() const { return m_PathMigrations.load(std::memory_order_relaxed); }
        uint64_t GetRttSampleSeq() const { return m_RttSampleSeq.load(std::memory_order_acquire); }
        void GetPacketStats(uint64_t& outReceived, uint64_t& outLost) const;
        uint32_t GetRecentLossPercentX100() const { return m_RecentLossX100.load(std::memory_order_relaxed); }

        struct DiagStats
        {
            uint64_t txErrCount = 0;
            int32_t lastTxErr = 0;
            uint64_t rxErrCount = 0;
            int32_t lastRxErr = 0;
            uint64_t decryptFailCount = 0;
            int32_t lastDecryptFailStage = 0;
            uint32_t lastDecryptNtStatus = 0;
            uint64_t seqRejectCount = 0;
            uint64_t relayQueueDropCount = 0;
            uint64_t kcpTxSegs = 0;
            uint64_t kcpRxSegs = 0;
            uint64_t maxRecvSeq = 0;
        };
        DiagStats GetDiagStats() const;

    private:
        bool ResolveIPv4(const char* host, uint16_t port, sockaddr_in& outAddr);
        std::vector<CandidateEndpoint> ParseCandidatesJson(const char* jsonStr);
        std::string BuildCandidatesJson(const std::vector<CandidateEndpoint>& list);
        bool RawSendTo(SOCKET sock, const sockaddr_storage& target, int addrLen, const void* data, size_t len);
        bool RawSendToWithTtl(SOCKET sock, const sockaddr_storage& target, int addrLen, const void* data, size_t len, int ttl);
        // Path migration (QUIC-style): after a silent spell the direct socket is disassociated, so a
        // peer whose NAT mapping or network changed is re-adopted from the address its next
        // authenticated (AEAD-verified, replay-checked) packet arrives from.
        void OpenPathForMigrationIfSilent(SOCKET sock, uint64_t nowMs);
        void AdoptPeerAddress(SOCKET sock, const sockaddr_storage& from, int fromLen, bool allowChange);
        SOCKET SocketForCandidateLocked(const sockaddr_storage& addr, int tier) const;
        void MaybeProbeAlternatePaths(uint64_t nowMs);
        void MaybeRefreshStandbySockets(uint64_t nowMs);
        void HandlePathProbeWire(SOCKET recvSock, const sockaddr_storage& from, int fromLen, const uint8_t* buf, int n);
        void SwitchActivePath(SOCKET newSock, const sockaddr_storage& newPeer, int newPeerLen, int32_t newRoute, const char* reason);
        void EvaluateBestPathAndSwitch(uint64_t nowMs);
        bool EncryptFrameWithEncKey(const uint8_t* plain, size_t plainLen, uint8_t* outWire, size_t& outWireLen);
        bool FramePlaintext(const uint8_t* plain, size_t plainLen, uint8_t* outWire, size_t& outWireLen);
        bool DecryptFrame(const uint8_t* wire, size_t wireLen, std::vector<uint8_t>& outPlain);
        bool UnframePlaintext(const uint8_t* wire, size_t wireLen, std::vector<uint8_t>& outPlain);
        bool RecordReceivedSequence(uint64_t seq);
        void RefreshSessionKeyForRole();
        bool SendRawEncrypted(proto::AppPacketType pktType, const void* payload, size_t payloadLen);
        uint32_t EffectiveAuxFlushCap() const;
        void SendKcpSegments(const std::vector<std::vector<uint8_t>>& segments, bool allowPacingSleep = false);
        bool HandleIncomingKcpSegment(const uint8_t* segData, size_t segLen, std::vector<uint8_t>& outPlaintext);
        void StartKcp();
        void StopKcp();
        void KcpPumpLoop();

        bool EnsureTailscaleSocket(uint32_t ipNetOrder);
        void ReleaseBirthdayPool(SOCKET keepSock = INVALID_SOCKET);

        struct ProbePathState
        {
            sockaddr_storage addr{};
            int addrLen = 0;
            std::string type;
            int tier = 3;
            int32_t route = 0;
            uint32_t candidateId = 0;
            double smoothedRttMs = 0.0;
            uint32_t lastRttMs = 0;
            uint64_t lastSentMs = 0;
            uint64_t lastPongMs = 0;
            uint64_t unreachableUntilMs = 0;
            uint32_t betterStreak = 0;
            uint32_t probeSuccessCount = 0;
        };

        std::vector<ProbePathState> m_ProbePaths;
        uint64_t m_LastPathProbeTickMs = 0;
        uint64_t m_LastPathProbeSendMs = 0;
        uint64_t m_LastPathSwitchMs = 0;
        uint64_t m_LastActivePathRxMs = 0;
        SOCKET m_PendingHotSwitchSock = INVALID_SOCKET;
        sockaddr_storage m_PendingHotSwitchPeer{};
        uint32_t m_PendingHotSwitchStreak = 0;
        uint64_t m_LastInterfaceCheckMs = 0;
        uint32_t m_PathProbeSeq = 0;
        uint32_t m_ActiveProbeRttMs = 0;
        uint64_t m_ActiveProbePongMs = 0;

        SOCKET m_Sock4 = INVALID_SOCKET;
        SOCKET m_Sock6 = INVALID_SOCKET;
        SOCKET m_SockTs = INVALID_SOCKET;
        std::atomic<SOCKET> m_ActiveSock{INVALID_SOCKET};
        uint16_t m_LocalPort4 = 0;
        uint16_t m_LocalPort6 = 0;
        uint16_t m_LocalPortTs = 0;
        uint32_t m_TailscaleBindIp4 = 0;
        std::atomic<uint16_t> m_ActiveLocalPort{0};
        bool m_HasPublicV6 = false;
        bool m_PreferTailscale = true;
        sockaddr_in m_StunKeepaliveAddr{};
        bool m_HasStunKeepaliveAddr = false;
        int32_t m_PunchAttemptCount = 0;
        std::vector<SOCKET> m_BirthdaySocks;
        nat::NatMappingKind m_LocalNatKind = nat::NatMappingKind::Unknown;
        int32_t m_LocalNatStride = 0;

        uint8_t m_SessionToken[16]{};
        proto::PeerRole m_LocalRole = proto::PeerRole::Client;

        sockaddr_storage m_PeerDirectAddr{};
        int m_PeerDirectAddrLen = 0;
        mutable std::mutex m_PeerAddrMutex; // guards m_PeerDirectAddr against migration while unconnected
        std::atomic<uint64_t> m_LastAuthRxMs{0};
        std::atomic<uint32_t> m_PathMigrations{0};
        std::atomic<int32_t> m_Route{0};
        std::atomic<bool> m_Connected{false};
        std::atomic<bool> m_UdpConnected{false};
        std::atomic<bool> m_Closed{false};
        std::atomic<bool> m_EncryptionEnabled{true};

        BCRYPT_ALG_HANDLE m_AesAlg = nullptr;
        BCRYPT_KEY_HANDLE m_EncKey = nullptr;
        BCRYPT_KEY_HANDLE m_DecKey = nullptr;
        std::vector<uint8_t> m_EncKeyObj;
        std::vector<uint8_t> m_DecKeyObj;
        uint8_t m_MasterKey[32]{};
        bool m_HasMasterKey = false;
        proto::PeerRole m_KeyDerivedRole = proto::PeerRole::Client;

        std::mutex m_SendMutex;
        std::mutex m_RecvCryptoMutex;

        std::atomic<uint64_t> m_SendSequence{1};
        uint8_t m_NoncePrefix[4]{};
        std::atomic<uint32_t> m_LastRttMs{0};
        std::atomic<uint64_t> m_RttSampleSeq{0};

        std::string m_LocalEndpointStr;
        std::string m_RemotePeerHintStr;
        mutable std::mutex m_StatsMutex;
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
        std::atomic<uint64_t> m_TxErrCount{0};
        std::atomic<int32_t> m_LastTxErr{0};
        std::atomic<uint64_t> m_RxErrCount{0};
        std::atomic<int32_t> m_LastRxErr{0};
        std::atomic<uint64_t> m_DecryptFailCount{0};
        std::atomic<int32_t> m_LastDecryptFailStage{0};
        std::atomic<uint32_t> m_LastDecryptNtStatus{0};
        std::atomic<uint64_t> m_SeqRejectCount{0};
        std::atomic<uint64_t> m_RelayQueueDropCount{0};
        std::atomic<uint64_t> m_KcpTxSegCount{0};
        std::atomic<uint64_t> m_KcpRxSegCount{0};
        std::atomic<uint64_t> m_MaxRecvSeqAtomic{0};

        std::atomic<bool> m_RelayMode{false};
        std::mutex m_RelaySendMutex;
        RelaySendFunc m_RelaySendFn;
        std::mutex m_RelayRecvMutex;
        std::condition_variable m_RelayRecvCv;
        std::deque<std::vector<uint8_t>> m_RelayRecvQueue;
        std::vector<std::vector<uint8_t>> m_RelayFreePool;
        std::string m_RelayEndpointStr;

        std::atomic<bool> m_KcpEnabled{false};
        std::atomic<bool> m_KcpActive{false};
        std::atomic<uint64_t> m_LastVideoTxMs{0};
        std::atomic<uint8_t> m_PeerCaps{0};
        std::mutex m_KcpMutex;
        std::condition_variable m_KcpPumpCv;
        bool m_KcpStop = false;
        std::unique_ptr<kcp::KcpSession> m_KcpCtrl;
        std::unique_ptr<kcp::KcpSession> m_KcpAux;
        std::deque<std::vector<uint8_t>> m_KcpDeliveredQueue;
        std::thread m_KcpPumpThread;
    };
}
