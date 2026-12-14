#pragma once

#include <algorithm>
#include <cstdint>
#include <cstring>
#include <deque>
#include <iterator>
#include <list>
#include <utility>
#include <vector>

namespace osmium::kcp
{
    constexpr uint32_t kOverhead = 24;
    constexpr uint8_t kCmdPush = 81;
    constexpr uint8_t kCmdAck = 82;
    constexpr uint8_t kCmdWask = 83;
    constexpr uint8_t kCmdWins = 84;
    constexpr uint32_t kAskSend = 1;
    constexpr uint32_t kAskTell = 2;
    constexpr uint32_t kRtoNdl = 20;
    constexpr uint32_t kRtoMin = 40;
    constexpr uint32_t kRtoDef = 120;
    constexpr uint32_t kRtoMax = 2000;
    constexpr uint32_t kProbeInit = 500;
    constexpr uint32_t kProbeLimit = 3000;
    constexpr uint32_t kThreshInit = 128;
    constexpr uint32_t kThreshMin = 16;

    inline uint32_t ReadConvLE(const uint8_t* data, size_t len)
    {
        if (!data || len < kOverhead) return 0;
        return static_cast<uint32_t>(data[0]) |
            (static_cast<uint32_t>(data[1]) << 8) |
            (static_cast<uint32_t>(data[2]) << 16) |
            (static_cast<uint32_t>(data[3]) << 24);
    }

    class KcpSession
    {
    public:
        explicit KcpSession(uint32_t conv)
            : m_Conv(conv)
        {
            SetMtu(1180);
        }

        void SetMtu(uint32_t mtu)
        {
            if (mtu < 64) mtu = 64;
            m_Mtu = mtu;
            m_Mss = m_Mtu - kOverhead;
            m_FlushBuf.reserve(m_Mtu);
        }

        void SetNoDelay(int nodelay, int interval, int resend, int nocwnd)
        {
            if (nodelay >= 0)
            {
                m_NoDelay = static_cast<uint32_t>(nodelay);
                m_RxMinRto = m_NoDelay ? kRtoNdl : kRtoMin;
            }
            if (interval >= 0)
            {
                if (interval > 5000) interval = 5000;
                if (interval < 5) interval = 5;
                m_Interval = static_cast<uint32_t>(interval);
            }
            if (resend >= 0)
            {
                m_FastResend = static_cast<uint32_t>(resend);
            }
            if (nocwnd >= 0)
            {
                m_NoCwnd = static_cast<uint32_t>(nocwnd);
            }
        }

        void SetMinRto(uint32_t minRtoMs)
        {
            m_RxMinRto = std::clamp<uint32_t>(minRtoMs, 10U, 500U);
        }

        void SetWndSize(uint32_t sndWnd, uint32_t rcvWnd)
        {
            if (sndWnd > 0) m_SndWnd = sndWnd;
            if (rcvWnd > 0) m_RcvWnd = std::max<uint32_t>(rcvWnd, 128U);
        }

        void SetMaxQueued(size_t maxQueued)
        {
            m_MaxQueued = maxQueued;
        }

        void SetVideoYieldMode(bool yield, uint32_t cwndCap = 48U)
        {
            m_VideoYieldMode = yield;
            m_VideoYieldCwndCap = std::max<uint32_t>(cwndCap, 12U);
            if (yield && m_Cwnd > m_VideoYieldCwndCap)
            {
                m_Cwnd = m_VideoYieldCwndCap;
                m_Ssthresh = m_Cwnd;
                m_Incr = m_Cwnd * m_Mss;
            }
        }

        uint32_t Conv() const { return m_Conv; }

        uint32_t Cwnd() const { return m_Cwnd; }

        uint32_t Rto() const { return m_RxRto; }

        int32_t Srtt() const { return m_RxSrtt; }

        size_t WaitSnd() const { return m_SndBuf.size() + m_SndQueue.size(); }

        size_t AckCount() const { return m_AckList.size(); }

        size_t SndQueueSize() const { return m_SndQueue.size(); }

        bool IsCongestedStale(uint32_t nowMs, size_t maxPending, uint32_t maxNoAckMs) const
        {
            if (WaitSnd() < maxPending) return false;
            if (m_LastAckMs == 0)
            {
                return m_FirstSendMs != 0 && TimeDiff(nowMs, m_FirstSendMs) >= static_cast<int32_t>(maxNoAckMs);
            }
            return TimeDiff(nowMs, m_LastAckMs) >= static_cast<int32_t>(maxNoAckMs);
        }

        bool Send(const uint8_t* data, size_t len, uint32_t nowMs)
        {
            if (!data || len == 0) return false;
            if (m_Mss == 0) return false;
            size_t maxQueued = (m_MaxQueued > 0)
                ? m_MaxQueued
                : std::max<size_t>(static_cast<size_t>(m_SndWnd) * 2U, 4096U);
            if (m_MaxQueued > 0 && m_NoCwnd == 0)
            {
                const uint32_t effWnd = std::min<uint32_t>(m_SndWnd, std::min<uint32_t>(m_RmtWnd, m_Cwnd));
                maxQueued = std::clamp<size_t>(static_cast<size_t>(effWnd) * 2U, 128U, m_MaxQueued);
            }
            if (WaitSnd() >= maxQueued) return false;

            const size_t count = (len <= m_Mss) ? 1U : ((len + m_Mss - 1U) / m_Mss);
            if (count > 127U) return false;

            if (m_FirstSendMs == 0)
            {
                m_FirstSendMs = nowMs;
            }

            size_t offset = 0;
            for (size_t i = 0; i < count; ++i)
            {
                const size_t segLen = std::min<size_t>(len - offset, m_Mss);
                Segment seg;
                seg.conv = m_Conv;
                seg.cmd = kCmdPush;
                seg.frg = static_cast<uint8_t>(count - 1U - i);
                seg.data.assign(data + offset, data + offset + segLen);
                m_SndQueue.push_back(std::move(seg));
                offset += segLen;
            }
            return true;
        }

        int Input(const uint8_t* data, size_t size, uint32_t nowMs)
        {
            if (!data || size < kOverhead) return -1;

            uint32_t newlyAcked = 0;
            uint32_t maxAck = 0;
            uint32_t latestTs = 0;
            int flag = 0;

            size_t pos = 0;
            while (size - pos >= kOverhead)
            {
                const uint8_t* p = data + pos;
                const uint32_t conv = ReadU32(p);
                if (conv != m_Conv) return -1;

                const uint8_t cmd = p[4];
                const uint8_t frg = p[5];
                const uint16_t wnd = ReadU16(p + 6);
                const uint32_t ts = ReadU32(p + 8);
                const uint32_t sn = ReadU32(p + 12);
                const uint32_t una = ReadU32(p + 16);
                const uint32_t len = ReadU32(p + 20);
                pos += kOverhead;

                if (size - pos < len) return -2;
                if (cmd != kCmdPush && cmd != kCmdAck && cmd != kCmdWask && cmd != kCmdWins)
                {
                    return -3;
                }

                m_RmtWnd = wnd;
                newlyAcked += ParseUna(una);
                ShrinkBuf();

                if (cmd == kCmdAck)
                {
                    m_LastAckMs = nowMs;
                    const int32_t rtt = TimeDiff(nowMs, ts);
                    if (rtt >= 0)
                    {
                        UpdateAck(rtt);
                    }
                    newlyAcked += ParseAck(sn);
                    ShrinkBuf();
                    if (flag == 0)
                    {
                        flag = 1;
                        maxAck = sn;
                        latestTs = ts;
                    }
                    else if (TimeDiff(sn, maxAck) > 0)
                    {
                        maxAck = sn;
                        latestTs = ts;
                    }
                }
                else if (cmd == kCmdPush)
                {
                    if (TimeDiff(sn, m_RcvNxt + m_RcvWnd) < 0)
                    {
                        m_AckList.push_back({sn, ts});
                        if (TimeDiff(sn, m_RcvNxt) >= 0)
                        {
                            Segment seg;
                            seg.conv = conv;
                            seg.cmd = cmd;
                            seg.frg = frg;
                            seg.wnd = wnd;
                            seg.ts = ts;
                            seg.sn = sn;
                            seg.una = una;
                            if (len > 0)
                            {
                                seg.data.assign(data + pos, data + pos + len);
                            }
                            ParseData(std::move(seg));
                        }
                    }
                }
                else if (cmd == kCmdWask)
                {
                    m_Probe |= kAskTell;
                }

                pos += len;
            }

            if (flag != 0)
            {
                if (!m_HasMaxAck || TimeDiff(maxAck, m_MaxAckSn) >= 0)
                {
                    m_HasMaxAck = true;
                    m_MaxAckSn = maxAck;
                    m_MaxAckTs = latestTs;
                }
                ParseFastAck(maxAck, latestTs);
            }

            if (newlyAcked > 0)
            {
                m_ConsecutiveTimeouts = 0;
                const uint32_t maxCwnd = std::min<uint32_t>(m_SndWnd, m_RmtWnd);
                UpdateBbrDelivery(newlyAcked, nowMs, maxCwnd);
            }

            return 0;
        }

        bool Recv(std::vector<uint8_t>& outMsg)
        {
            const int peekSize = PeekSize();
            if (peekSize < 0) return false;

            const bool recover = (m_RcvQueue.size() >= m_RcvWnd);
            outMsg.clear();
            outMsg.reserve(static_cast<size_t>(peekSize));

            while (!m_RcvQueue.empty())
            {
                const Segment& seg = m_RcvQueue.front();
                const uint8_t frg = seg.frg;
                if (!seg.data.empty())
                {
                    outMsg.insert(outMsg.end(), seg.data.begin(), seg.data.end());
                }
                m_RcvQueue.pop_front();
                if (frg == 0) break;
            }

            MoveRcvBufToQueue();

            if (m_RcvQueue.size() < m_RcvWnd && recover)
            {
                m_Probe |= kAskTell;
            }
            return true;
        }

        void Update(uint32_t nowMs, std::vector<std::vector<uint8_t>>& outDatagrams, uint32_t maxDataSegments = 0)
        {
            m_Current = nowMs;
            if (!m_Updated)
            {
                m_Updated = true;
                m_TsFlush = m_Current;
            }
            int32_t slap = TimeDiff(m_Current, m_TsFlush);
            if (slap >= 10000 || slap < -10000)
            {
                m_TsFlush = m_Current;
                slap = 0;
            }
            bool hasExpiredRetransmit = false;
            if (slap < 0)
            {
                for (const auto& seg : m_SndBuf)
                {
                    if (TimeDiff(seg.resendts, m_Current) <= 0)
                    {
                        hasExpiredRetransmit = true;
                        break;
                    }
                }
            }
            if (slap >= 0 || hasExpiredRetransmit)
            {
                if (slap >= 0)
                {
                    m_TsFlush += m_Interval;
                    if (TimeDiff(m_Current, m_TsFlush) >= 0)
                    {
                        m_TsFlush = m_Current + m_Interval;
                    }
                }
                Flush(nowMs, outDatagrams, maxDataSegments);
            }
        }

        uint32_t Check(uint32_t nowMs) const
        {
            if (!m_Updated) return nowMs;
            uint32_t tsFlush = m_TsFlush;
            uint32_t tmPacket = 0x7FFFFFFFU;
            if (TimeDiff(nowMs, tsFlush) >= 10000 || TimeDiff(nowMs, tsFlush) < -10000)
            {
                tsFlush = nowMs;
            }
            if (TimeDiff(nowMs, tsFlush) >= 0)
            {
                return nowMs;
            }
            const uint32_t tmFlush = static_cast<uint32_t>(TimeDiff(tsFlush, nowMs));
            for (const auto& seg : m_SndBuf)
            {
                const int32_t diff = TimeDiff(seg.resendts, nowMs);
                if (diff <= 0) return nowMs;
                if (static_cast<uint32_t>(diff) < tmPacket)
                {
                    tmPacket = static_cast<uint32_t>(diff);
                }
            }
            uint32_t minimal = std::min<uint32_t>(tmPacket, tmFlush);
            if (minimal >= m_Interval) minimal = m_Interval;
            return nowMs + minimal;
        }

        void Flush(uint32_t nowMs, std::vector<std::vector<uint8_t>>& outDatagrams, uint32_t maxDataSegments = 0)
        {
            m_Current = nowMs;
            if (!m_Updated)
            {
                m_Updated = true;
                m_TsFlush = m_Current + m_Interval;
            }

            m_FlushBuf.clear();
            const uint16_t wnd = WndUnused();

            auto emitBuf = [&]()
            {
                if (!m_FlushBuf.empty())
                {
                    outDatagrams.emplace_back(m_FlushBuf.begin(), m_FlushBuf.end());
                    m_FlushBuf.clear();
                }
            };

            auto appendSeg = [&](uint8_t cmd, uint8_t frg, uint32_t ts, uint32_t sn, const uint8_t* body, uint32_t len)
            {
                if (m_FlushBuf.size() + kOverhead + len > m_Mtu)
                {
                    emitBuf();
                }
                const size_t start = m_FlushBuf.size();
                m_FlushBuf.resize(start + kOverhead + len);
                uint8_t* p = m_FlushBuf.data() + start;
                WriteU32(p, m_Conv);
                p[4] = cmd;
                p[5] = frg;
                WriteU16(p + 6, wnd);
                WriteU32(p + 8, ts);
                WriteU32(p + 12, sn);
                WriteU32(p + 16, m_RcvNxt);
                WriteU32(p + 20, len);
                if (len > 0 && body)
                {
                    std::memcpy(p + kOverhead, body, len);
                }
            };

            for (const auto& ack : m_AckList)
            {
                appendSeg(kCmdAck, 0, ack.ts, ack.sn, nullptr, 0);
            }
            m_AckList.clear();

            if (m_RmtWnd == 0)
            {
                if (m_ProbeWait == 0)
                {
                    m_ProbeWait = kProbeInit;
                    m_TsProbe = m_Current + m_ProbeWait;
                }
                else if (TimeDiff(m_Current, m_TsProbe) >= 0)
                {
                    if (m_ProbeWait < kProbeInit) m_ProbeWait = kProbeInit;
                    m_ProbeWait += m_ProbeWait / 2U;
                    if (m_ProbeWait > kProbeLimit) m_ProbeWait = kProbeLimit;
                    m_TsProbe = m_Current + m_ProbeWait;
                    m_Probe |= kAskSend;
                }
            }
            else
            {
                m_TsProbe = 0;
                m_ProbeWait = 0;
            }

            if ((m_Probe & kAskSend) != 0)
            {
                appendSeg(kCmdWask, 0, 0, 0, nullptr, 0);
            }
            if ((m_Probe & kAskTell) != 0)
            {
                appendSeg(kCmdWins, 0, 0, 0, nullptr, 0);
            }
            m_Probe = 0;

            uint32_t cwnd = std::min<uint32_t>(m_SndWnd, m_RmtWnd);
            if (m_NoCwnd == 0)
            {
                cwnd = std::min<uint32_t>(m_Cwnd, cwnd);
            }
            if (m_VideoYieldMode && cwnd > m_VideoYieldCwndCap)
            {
                cwnd = m_VideoYieldCwndCap;
            }

            uint32_t unsentBudget = (maxDataSegments > 0) ? maxDataSegments : 0xFFFFFFFFU;
            if (maxDataSegments > 0)
            {
                for (const auto& seg : m_SndBuf)
                {
                    if (seg.xmit == 0 && unsentBudget > 0)
                    {
                        unsentBudget--;
                    }
                }
            }

            while (!m_SndQueue.empty() && unsentBudget > 0 && TimeDiff(m_SndNxt, m_SndUna + cwnd) < 0)
            {
                Segment seg = std::move(m_SndQueue.front());
                m_SndQueue.pop_front();
                seg.conv = m_Conv;
                seg.cmd = kCmdPush;
                seg.wnd = wnd;
                seg.ts = m_Current;
                seg.sn = m_SndNxt++;
                seg.una = m_RcvNxt;
                seg.resendts = m_Current;
                seg.rto = m_RxRto;
                seg.fastack = 0;
                seg.xmit = 0;
                m_SndBuf.push_back(std::move(seg));
                if (maxDataSegments > 0) unsentBudget--;
            }

            const uint32_t resent = (m_FastResend > 0) ? m_FastResend : 0xFFFFFFFFU;
            const uint32_t rtoMin = (m_NoDelay == 0) ? (m_RxRto >> 3) : 0U;
            const int32_t reorderWindowMs = std::clamp<int32_t>(m_RxRttVal * 3 + 8, 10, 45);
            const int32_t fastMinAgeMs =
                std::max<int32_t>(m_RxSrtt, static_cast<int32_t>(m_Interval)) + reorderWindowMs;

            bool change = false;
            bool lost = false;
            uint32_t sentDataCount = 0;

            for (auto& seg : m_SndBuf)
            {
                if (maxDataSegments > 0 && sentDataCount >= maxDataSegments)
                {
                    break;
                }

                bool needSend = false;
                if (seg.xmit == 0)
                {
                    needSend = true;
                    seg.xmit++;
                    seg.rto = m_RxRto;
                    seg.resendts = m_Current + seg.rto + rtoMin;
                }
                else if (TimeDiff(m_Current, seg.resendts) >= 0)
                {
                    needSend = true;
                    seg.xmit++;
                    if (m_NoDelay == 0)
                    {
                        seg.rto += std::max<uint32_t>(seg.rto, m_RxRto);
                    }
                    else
                    {
                        seg.rto += seg.rto / 2U;
                    }
                    if (seg.rto > kRtoMax) seg.rto = kRtoMax;
                    seg.resendts = m_Current + seg.rto;
                    seg.fastack = 0;
                    m_WindowRetrans++;
                    lost = true;
                }
                else if (seg.fastack >= resent &&
                         (m_NoCwnd != 0 ||
                          TimeDiff(m_Current, seg.ts) >= fastMinAgeMs ||
                          (m_HasMaxAck && TimeDiff(m_MaxAckTs, seg.ts) >= reorderWindowMs)))
                {
                    needSend = true;
                    seg.xmit++;
                    seg.fastack = 0;
                    seg.resendts = m_Current + seg.rto;
                    m_WindowRetrans++;
                    change = true;
                }

                if (needSend)
                {
                    seg.ts = m_Current;
                    seg.wnd = wnd;
                    seg.una = m_RcvNxt;
                    appendSeg(
                        seg.cmd,
                        seg.frg,
                        seg.ts,
                        seg.sn,
                        seg.data.empty() ? nullptr : seg.data.data(),
                        static_cast<uint32_t>(seg.data.size()));
                    sentDataCount++;
                }
            }

            emitBuf();

            // BBR-style congestion reaction:
            // Random wireless/WAN packet loss WITHOUT queue buildup must NEVER collapse cwnd
            // (which mathematically caps AIMD to ~0.4 MB/s at 0.5% loss on a 50ms link).
            // Only reduce cwnd on sustained RTO timeouts or high loss + RTT inflation!
            const int32_t recoveryEpochMs = std::max<int32_t>(m_RxSrtt, 40);
            const bool canReduce = (m_LastCongestionMs == 0) ||
                (TimeDiff(m_Current, m_LastCongestionMs) >= recoveryEpochMs);
            if (lost)
            {
                if (canReduce)
                {
                    m_LastCongestionMs = m_Current;
                    m_ConsecutiveTimeouts++;
                    if (m_ConsecutiveTimeouts >= 3U)
                    {
                        // Persistent outage/severe congestion: back off cleanly so shallow NAT buffers drain
                        m_Cwnd = std::max<uint32_t>(cwnd / 2U, 8U);
                    }
                    else
                    {
                        // Isolated tail timeout: trim cleanly without starving WAN links
                        m_Cwnd = std::max<uint32_t>(cwnd * 80U / 100U, 16U);
                    }
                    m_Ssthresh = m_Cwnd;
                    m_Incr = m_Cwnd * m_Mss;
                }
            }
            else if (change && m_NoCwnd == 0)
            {
                if (m_VideoYieldMode)
                {
                    // Yield aggressively before Video AIMD (1.5-3% loss) notices congestion.
                    const bool rttInflated = (m_MinRttMs > 0) &&
                        (m_RxSrtt > m_MinRttMs + std::max<int32_t>(15, m_MinRttMs / 4));
                    const bool anyLoss = (m_WindowDelivered > 12U) &&
                        (m_WindowRetrans * 50U > m_WindowDelivered); // > 2% loss
                    if (canReduce && (rttInflated || anyLoss))
                    {
                        m_LastCongestionMs = m_Current;
                        m_Cwnd = std::max<uint32_t>(cwnd * 65U / 100U, 8U);
                        m_Ssthresh = m_Cwnd;
                        m_Incr = m_Cwnd * m_Mss;
                    }
                }
                else
                {
                    // Trim cwnd on fast-retransmit when RTT is inflated + loss > 10%, OR on sustained
                    // shallow-buffer router tail-drop (> 6% loss even without RTT inflation).
                    const bool rttInflated = (m_MinRttMs > 0) &&
                        (m_RxSrtt > m_MinRttMs + std::max<int32_t>(25, m_MinRttMs / 2));
                    const bool heavyLoss = (m_WindowDelivered > 32U) &&
                        (m_WindowRetrans * 10U > m_WindowDelivered);
                    const bool shallowTailDrop = (m_WindowDelivered > 32U) &&
                        (m_WindowRetrans * 100U > m_WindowDelivered * 6U);
                    if (canReduce && ((rttInflated && heavyLoss) || shallowTailDrop))
                    {
                        m_LastCongestionMs = m_Current;
                        m_Cwnd = std::max<uint32_t>(cwnd * 80U / 100U, 12U);
                        m_Ssthresh = m_Cwnd;
                        m_Incr = m_Cwnd * m_Mss;
                    }
                }
            }
            if (m_Cwnd < 1)
            {
                m_Cwnd = 1;
                m_Incr = m_Mss;
            }
        }

    private:
        struct Segment
        {
            uint32_t conv = 0;
            uint8_t cmd = 0;
            uint8_t frg = 0;
            uint16_t wnd = 0;
            uint32_t ts = 0;
            uint32_t sn = 0;
            uint32_t una = 0;
            uint32_t resendts = 0;
            uint32_t rto = 0;
            uint32_t fastack = 0;
            uint32_t xmit = 0;
            std::vector<uint8_t> data;
        };

        struct AckItem
        {
            uint32_t sn = 0;
            uint32_t ts = 0;
        };

        static int32_t TimeDiff(uint32_t later, uint32_t earlier)
        {
            return static_cast<int32_t>(later - earlier);
        }

        static uint16_t ReadU16(const uint8_t* p)
        {
            return static_cast<uint16_t>(p[0]) | (static_cast<uint16_t>(p[1]) << 8);
        }

        static uint32_t ReadU32(const uint8_t* p)
        {
            return static_cast<uint32_t>(p[0]) |
                (static_cast<uint32_t>(p[1]) << 8) |
                (static_cast<uint32_t>(p[2]) << 16) |
                (static_cast<uint32_t>(p[3]) << 24);
        }

        static void WriteU16(uint8_t* p, uint16_t v)
        {
            p[0] = static_cast<uint8_t>(v & 0xFFU);
            p[1] = static_cast<uint8_t>((v >> 8) & 0xFFU);
        }

        static void WriteU32(uint8_t* p, uint32_t v)
        {
            p[0] = static_cast<uint8_t>(v & 0xFFU);
            p[1] = static_cast<uint8_t>((v >> 8) & 0xFFU);
            p[2] = static_cast<uint8_t>((v >> 16) & 0xFFU);
            p[3] = static_cast<uint8_t>((v >> 24) & 0xFFU);
        }

        uint16_t WndUnused() const
        {
            if (m_RcvQueue.size() < m_RcvWnd)
            {
                return static_cast<uint16_t>(std::min<size_t>(m_RcvWnd - m_RcvQueue.size(), 65535U));
            }
            return 0;
        }

        int PeekSize() const
        {
            if (m_RcvQueue.empty()) return -1;
            const Segment& first = m_RcvQueue.front();
            if (first.frg == 0) return static_cast<int>(first.data.size());
            if (m_RcvQueue.size() < static_cast<size_t>(first.frg) + 1U) return -1;
            size_t total = 0;
            for (const auto& seg : m_RcvQueue)
            {
                total += seg.data.size();
                if (seg.frg == 0) return static_cast<int>(total);
            }
            return -1;
        }

        void UpdateAck(int32_t rtt)
        {
            const int32_t clampedRtt = std::max<int32_t>(rtt, 1);
            if (m_MinRttMs <= 0 || clampedRtt <= m_MinRttMs ||
                TimeDiff(m_Current, m_MinRttStampMs) >= 10000)
            {
                m_MinRttMs = clampedRtt;
                m_MinRttStampMs = m_Current;
            }

            if (m_RxSrtt == 0)
            {
                m_RxSrtt = rtt;
                m_RxRttVal = rtt / 2;
            }
            else
            {
                int32_t delta = rtt - m_RxSrtt;
                if (delta < 0) delta = -delta;
                m_RxRttVal = (3 * m_RxRttVal + delta) / 4;
                m_RxSrtt = (7 * m_RxSrtt + rtt) / 8;
                if (m_RxSrtt < 1) m_RxSrtt = 1;
            }
            const uint32_t rtoMargin = (m_NoCwnd == 0) ? (m_Interval + 15U) : m_Interval;
            const uint32_t rto = static_cast<uint32_t>(m_RxSrtt) +
                std::max<uint32_t>(rtoMargin, static_cast<uint32_t>(4 * m_RxRttVal));
            m_RxRto = std::clamp<uint32_t>(rto, m_RxMinRto, kRtoMax);
        }

        void UpdateBbrDelivery(uint32_t newlyAcked, uint32_t nowMs, uint32_t maxCwnd)
        {
            if (m_NoCwnd != 0 || maxCwnd == 0) return;

            if (m_RateWinStartMs == 0)
            {
                m_RateWinStartMs = nowMs;
            }
            m_WindowDelivered += newlyAcked;

            const int32_t minRtt = std::max<int32_t>(m_MinRttMs > 0 ? m_MinRttMs : m_RxSrtt, 2);
            const int32_t winLenMs = std::max<int32_t>(minRtt, 30);
            const int32_t elapsedMs = TimeDiff(nowMs, m_RateWinStartMs);

            // Fast startup ramp until first full bandwidth window completes or pipe saturates
            if (m_InStartup)
            {
                const uint32_t nextCwnd = std::min<uint32_t>(m_Cwnd + newlyAcked, maxCwnd);
                m_Cwnd = nextCwnd;
                m_Incr = m_Cwnd * m_Mss;
            }

            if (elapsedMs >= winLenMs)
            {
                // Delivery rate in segments per second
                const uint32_t rateSegPerSec = static_cast<uint32_t>(
                    (static_cast<uint64_t>(m_WindowDelivered) * 1000ULL) / static_cast<uint64_t>(elapsedMs));
                const uint32_t lossPermille = (m_WindowDelivered > 0)
                    ? static_cast<uint32_t>((static_cast<uint64_t>(m_WindowRetrans) * 1000ULL) /
                                            static_cast<uint64_t>(m_WindowDelivered + m_WindowRetrans))
                    : 0U;

                m_RateHistory[m_RateHistoryIdx] = rateSegPerSec;
                m_RateHistoryIdx = (m_RateHistoryIdx + 1U) % kRateHistoryLen;
                if (m_RateHistoryCount < kRateHistoryLen) m_RateHistoryCount++;

                uint32_t btlBwSegPerSec = 0;
                for (uint32_t i = 0; i < m_RateHistoryCount; ++i)
                {
                    if (m_RateHistory[i] > btlBwSegPerSec) btlBwSegPerSec = m_RateHistory[i];
                }

                const uint32_t effectiveMaxCwnd = m_VideoYieldMode
                    ? std::min<uint32_t>(maxCwnd, m_VideoYieldCwndCap)
                    : maxCwnd;

                if (m_InStartup)
                {
                    const uint32_t exitLossPermille = m_VideoYieldMode ? 20U : 80U;
                    if ((lossPermille >= exitLossPermille && m_WindowDelivered >= 16U) ||
                        (m_VideoYieldMode && m_Cwnd >= effectiveMaxCwnd))
                    {
                        // BBRv2-style startup exit on real router tail-drop (or early exit while video active)
                        m_InStartup = false;
                    }
                    else if (btlBwSegPerSec > m_StartupPeakBw + m_StartupPeakBw / 5U)
                    {
                        m_StartupPeakBw = btlBwSegPerSec;
                        m_StartupFlatRounds = 0;
                    }
                    else if (m_WindowDelivered >= 32U)
                    {
                        m_StartupFlatRounds++;
                        if (m_StartupFlatRounds >= 3U || m_Cwnd >= effectiveMaxCwnd)
                        {
                            m_InStartup = false;
                        }
                    }
                }

                if (!m_InStartup && btlBwSegPerSec > 0)
                {
                    // BDP = bottleneck_bw * min_rtt
                    const uint32_t bdp = static_cast<uint32_t>(
                        (static_cast<uint64_t>(btlBwSegPerSec) * static_cast<uint64_t>(minRtt)) / 1000ULL);
                    m_BbrCycle = (m_BbrCycle + 1U) % 6U;
                    uint32_t targetCwnd = 0;
                    if (m_VideoYieldMode)
                    {
                        // Scavenger / LEDBAT-style video-yielding BBR: stay below 1.0x BDP and back off
                        // at >=1.5% loss or +15ms RTT inflation so real-time video never loses bitrate.
                        const bool rttInflated = m_RxSrtt > minRtt + std::max<int32_t>(15, minRtt / 4);
                        if (lossPermille >= 15U || rttInflated)
                        {
                            targetCwnd = std::max<uint32_t>((bdp * 5U) / 10U + 4U, 8U);
                        }
                        else if (m_BbrCycle == 0U && lossPermille <= 5U)
                        {
                            targetCwnd = std::max<uint32_t>(bdp + 4U, 12U);
                        }
                        else
                        {
                            targetCwnd = std::max<uint32_t>((bdp * 85U) / 100U + 4U, 10U);
                        }
                        m_Cwnd = std::clamp<uint32_t>(targetCwnd, 8U, effectiveMaxCwnd);
                    }
                    else
                    {
                        // Standalone full-speed ProbeBW cycle: drain cleanly on router drops, cruise at ~1.85x BDP,
                        // and gently probe up to ~2.25x BDP every 6th RTT when loss is low.
                        const bool rttInflated = m_RxSrtt > minRtt + std::max<int32_t>(30, minRtt / 2);
                        if (lossPermille > 60U || (rttInflated && lossPermille > 30U))
                        {
                            targetCwnd = std::max<uint32_t>((bdp * 12U) / 10U + 6U, 12U);
                        }
                        else if (m_BbrCycle == 0U && lossPermille <= 30U)
                        {
                            targetCwnd = std::max<uint32_t>((bdp * 22U) / 10U + 16U, 32U);
                        }
                        else
                        {
                            targetCwnd = std::max<uint32_t>((bdp * 18U) / 10U + 12U, 24U);
                        }
                        m_Cwnd = std::clamp<uint32_t>(targetCwnd, 12U, effectiveMaxCwnd);
                    }
                    m_Ssthresh = m_Cwnd;
                    m_Incr = m_Cwnd * m_Mss;
                }

                m_WindowDelivered = 0;
                m_WindowRetrans = 0;
                m_RateWinStartMs = nowMs;
            }
        }

        void ShrinkBuf()
        {
            if (!m_SndBuf.empty())
            {
                m_SndUna = m_SndBuf.front().sn;
            }
            else
            {
                m_SndUna = m_SndNxt;
            }
        }

        uint32_t ParseAck(uint32_t sn)
        {
            if (TimeDiff(sn, m_SndUna) < 0 || TimeDiff(sn, m_SndNxt) >= 0) return 0;
            for (auto it = m_SndBuf.begin(); it != m_SndBuf.end(); ++it)
            {
                if (it->sn == sn)
                {
                    m_SndBuf.erase(it);
                    return 1;
                }
                if (TimeDiff(sn, it->sn) < 0) break;
            }
            return 0;
        }

        uint32_t ParseUna(uint32_t una)
        {
            uint32_t removed = 0;
            while (!m_SndBuf.empty() && TimeDiff(una, m_SndBuf.front().sn) > 0)
            {
                m_SndBuf.pop_front();
                removed++;
            }
            return removed;
        }

        void ParseFastAck(uint32_t sn, uint32_t ts)
        {
            if (TimeDiff(sn, m_SndUna) < 0 || TimeDiff(sn, m_SndNxt) >= 0) return;
            for (auto& seg : m_SndBuf)
            {
                if (TimeDiff(sn, seg.sn) < 0) break;
                if (seg.xmit > 0 && sn != seg.sn && TimeDiff(ts, seg.ts) >= 0)
                {
                    seg.fastack++;
                }
            }
        }

        void ParseData(Segment&& newSeg)
        {
            const uint32_t sn = newSeg.sn;
            if (TimeDiff(sn, m_RcvNxt + m_RcvWnd) >= 0 || TimeDiff(sn, m_RcvNxt) < 0)
            {
                return;
            }

            bool duplicate = false;
            auto insertPos = m_RcvBuf.end();
            for (auto it = m_RcvBuf.rbegin(); it != m_RcvBuf.rend(); ++it)
            {
                if (it->sn == sn)
                {
                    duplicate = true;
                    break;
                }
                if (TimeDiff(sn, it->sn) > 0)
                {
                    insertPos = it.base();
                    break;
                }
                insertPos = std::prev(it.base());
            }
            if (!duplicate)
            {
                m_RcvBuf.insert(insertPos, std::move(newSeg));
            }

            MoveRcvBufToQueue();
        }

        void MoveRcvBufToQueue()
        {
            while (!m_RcvBuf.empty() && m_RcvQueue.size() < m_RcvWnd)
            {
                if (m_RcvBuf.front().sn == m_RcvNxt)
                {
                    m_RcvQueue.push_back(std::move(m_RcvBuf.front()));
                    m_RcvBuf.pop_front();
                    m_RcvNxt++;
                }
                else
                {
                    break;
                }
            }
        }

        uint32_t m_Conv = 0;
        uint32_t m_Mtu = 1180;
        uint32_t m_Mss = 1156;

        uint32_t m_SndUna = 0;
        uint32_t m_SndNxt = 0;
        uint32_t m_RcvNxt = 0;

        uint32_t m_Ssthresh = kThreshInit;
        int32_t m_RxRttVal = 0;
        int32_t m_RxSrtt = 0;
        uint32_t m_RxRto = kRtoDef;
        uint32_t m_RxMinRto = kRtoMin;

        uint32_t m_SndWnd = 128;
        uint32_t m_RcvWnd = 128;
        uint32_t m_RmtWnd = 128;
        uint32_t m_Cwnd = 64;
        uint32_t m_Probe = 0;
        size_t m_MaxQueued = 0;

        uint32_t m_Current = 0;
        uint32_t m_Interval = 10;
        uint32_t m_TsFlush = 0;
        bool m_Updated = false;

        uint32_t m_NoDelay = 0;
        uint32_t m_TsProbe = 0;
        uint32_t m_ProbeWait = 0;
        uint32_t m_Incr = 0;
        uint32_t m_FastResend = 0;
        uint32_t m_NoCwnd = 0;

        uint32_t m_FirstSendMs = 0;
        uint32_t m_LastAckMs = 0;
        uint32_t m_LastCongestionMs = 0;
        uint32_t m_ConsecutiveTimeouts = 0;
        uint32_t m_MaxAckSn = 0;
        uint32_t m_MaxAckTs = 0;
        bool m_HasMaxAck = false;

        // BBR-style delivery-rate & min-RTT estimator (100% KCP wire-compatible)
        static constexpr uint32_t kRateHistoryLen = 8;
        int32_t m_MinRttMs = 0;
        uint32_t m_MinRttStampMs = 0;
        uint32_t m_RateWinStartMs = 0;
        uint32_t m_WindowDelivered = 0;
        uint32_t m_WindowRetrans = 0;
        uint32_t m_RateHistory[kRateHistoryLen]{};
        uint32_t m_RateHistoryIdx = 0;
        uint32_t m_RateHistoryCount = 0;
        bool m_InStartup = true;
        uint32_t m_StartupPeakBw = 0;
        uint32_t m_StartupFlatRounds = 0;
        uint32_t m_BbrCycle = 0;
        bool m_VideoYieldMode = false;
        uint32_t m_VideoYieldCwndCap = 48U;

        std::deque<Segment> m_SndQueue;
        std::deque<Segment> m_RcvQueue;
        std::list<Segment> m_SndBuf;
        std::list<Segment> m_RcvBuf;
        std::vector<AckItem> m_AckList;
        std::vector<uint8_t> m_FlushBuf;
    };
}
