#include "VideoReassembler.h"
#include "OsmiumFec.h"

#include <algorithm>
#include <cstring>

namespace osmium::mobile
{
    void VideoReassembler::Reset()
    {
        m_Pending.clear();
        m_LastCompletedKeyFrameId = 0;
        m_MaxSeenFrameId = 0;
        std::memset(m_Completed, 0, sizeof(m_Completed));
    }

    VideoReassembler::PendingFrame* VideoReassembler::AcquirePending(
        uint32_t frameId, uint16_t totalChunks, uint8_t codecId, bool isKey, uint16_t width, uint16_t height,
        uint8_t colorFlags, uint64_t captureTimeUs, uint64_t nowMs)
    {
        if (frameId > m_MaxSeenFrameId) m_MaxSeenFrameId = frameId;
        if (m_Pending.find(frameId) == m_Pending.end())
        {
            // Keep enough in-flight reassembly slots for high-FPS streams (64 frames ~= 267ms at 240fps)
            // and prefer evicting non-keyframes first so tiny P-frames cannot evict an in-flight IDR.
            constexpr size_t kMaxPendingReasmFrames = 64;
            while (m_Pending.size() >= kMaxPendingReasmFrames)
            {
                auto victim = m_Pending.end();
                for (auto it = m_Pending.begin(); it != m_Pending.end(); ++it)
                {
                    if (!it->second.isKeyFrame)
                    {
                        victim = it;
                        break;
                    }
                }
                if (victim == m_Pending.end())
                {
                    victim = m_Pending.begin();
                }
                m_Pending.erase(victim);
            }
        }

        auto& pf = m_Pending[frameId];
        if (pf.totalChunks == 0)
        {
            pf.frameId = frameId;
            pf.totalChunks = totalChunks;
            pf.codecId = codecId;
            pf.isKeyFrame = isKey;
            pf.width = width;
            pf.height = height;
            pf.colorFlags = colorFlags;
            pf.captureTimeUs = captureTimeUs;
            pf.firstSeenMs = nowMs;
            pf.receivedMask.assign(totalChunks, 0);
        }
        if (pf.totalChunks != totalChunks) return nullptr;
        pf.lastChunkMs = nowMs;
        return &pf;
    }

    bool VideoReassembler::EnsureStride(PendingFrame& pf, uint32_t stride)
    {
        if (pf.chunkStride != 0) return pf.chunkStride == stride;
        if (stride == 0 || stride > 32768) return false;
        pf.chunkStride = stride;
        pf.flatBuf.resize(static_cast<size_t>(pf.totalChunks) * pf.chunkStride);
        if (!pf.lastChunkBuf.empty())
        {
            const size_t lastOff = static_cast<size_t>(pf.totalChunks - 1) * pf.chunkStride;
            if (pf.lastChunkBuf.size() > pf.chunkStride)
            {
                pf.flatBuf.resize(lastOff + pf.lastChunkBuf.size());
            }
            std::memcpy(pf.flatBuf.data() + lastOff, pf.lastChunkBuf.data(), pf.lastChunkBuf.size());
            pf.lastChunkSize = static_cast<uint32_t>(pf.lastChunkBuf.size());
            pf.lastChunkBuf.clear();
        }
        return true;
    }

    void VideoReassembler::TryRecoverBlock(PendingFrame& pf, FecBlock& blk)
    {
        if (pf.chunkStride == 0 || pf.frameBytes == 0) return;
        const int k = blk.dataCount;
        const int m = blk.parityCount;
        int missing = 0;
        for (int i = 0; i < k; ++i)
        {
            if (pf.receivedMask[blk.start + i] == 0) ++missing;
        }
        if (missing == 0 || blk.parityReceived < missing) return;

        const size_t stride = pf.chunkStride;
        if (pf.flatBuf.size() != static_cast<size_t>(pf.totalChunks) * stride) return;

        uint8_t* shards[fec::kMaxBlockShards];
        uint8_t present[fec::kMaxBlockShards];
        for (int i = 0; i < k; ++i)
        {
            shards[i] = pf.flatBuf.data() + static_cast<size_t>(blk.start + i) * stride;
            present[i] = pf.receivedMask[blk.start + i];
        }
        for (int j = 0; j < m; ++j)
        {
            shards[k + j] = blk.parity.data() + static_cast<size_t>(j) * stride;
            present[k + j] = blk.parityMask[j];
        }
        if (!fec::Reconstruct(shards, present, k, m, stride)) return;

        for (int i = 0; i < k; ++i)
        {
            const uint16_t ci = static_cast<uint16_t>(blk.start + i);
            if (pf.receivedMask[ci] != 0) continue;
            pf.receivedMask[ci] = 1;
            pf.receivedCount++;
            if (ci + 1 == pf.totalChunks)
            {
                pf.lastChunkSize = pf.frameBytes - static_cast<uint32_t>((pf.totalChunks - 1) * stride);
            }
        }
        m_FecRecoveredChunks += static_cast<uint32_t>(missing);
    }

    bool VideoReassembler::Finalize(PendingFrame& pf, AssembledVideoFrame& outFrame)
    {
        const uint32_t frameId = pf.frameId;
        const size_t finalSize = static_cast<size_t>(pf.totalChunks - 1) * pf.chunkStride + pf.lastChunkSize;
        pf.flatBuf.resize(finalSize);

        outFrame.frameId = frameId;
        outFrame.codecId = pf.codecId;
        outFrame.isKeyFrame = pf.isKeyFrame;
        outFrame.width = pf.width;
        outFrame.height = pf.height;
        outFrame.colorFlags = pf.colorFlags;
        outFrame.captureTimeUs = pf.captureTimeUs;
        outFrame.payload = std::move(pf.flatBuf);
        m_Completed[frameId & 511U] = frameId;

        if (outFrame.isKeyFrame)
        {
            m_LastCompletedKeyFrameId = frameId;
            for (auto it = m_Pending.begin(); it != m_Pending.end();)
            {
                if (it->first < frameId) it = m_Pending.erase(it);
                else ++it;
            }
        }
        m_Pending.erase(frameId);
        return true;
    }

    bool VideoReassembler::PushChunk(
        const proto::VideoChunkHeader* hdr,
        const uint8_t* dataPtr,
        size_t dataBytes,
        uint64_t nowMs,
        AssembledVideoFrame& outFrame)
    {
        if (!hdr || hdr->totalChunks == 0 || hdr->chunkIndex >= hdr->totalChunks || dataBytes == 0)
            return false;
        const bool isKey = hdr->isKeyFrame != 0;
        // Only keyframes are sent twice (redundant IDR pass). Suppress an
        // already-completed keyframe; keep inter frames that finish behind a
        // higher id so the decode gate can put them back in order instead of
        // turning packet reordering into a permanent gap.
        if ((isKey && hdr->frameId <= m_LastCompletedKeyFrameId) || IsCompleted(hdr->frameId))
        {
            return false;
        }

        if (hdr->totalChunks == 1)
        {
            outFrame.frameId = hdr->frameId;
            outFrame.codecId = hdr->codecId;
            outFrame.isKeyFrame = isKey;
            outFrame.width = hdr->width;
            outFrame.height = hdr->height;
            outFrame.colorFlags = hdr->colorFlags;
            outFrame.captureTimeUs = hdr->captureTimeUs;
            outFrame.payload.assign(dataPtr, dataPtr + dataBytes);
            m_Completed[hdr->frameId & 511U] = hdr->frameId;
            m_Pending.erase(hdr->frameId); // parity may have opened a slot first

            if (isKey)
            {
                m_LastCompletedKeyFrameId = hdr->frameId;
                for (auto it = m_Pending.begin(); it != m_Pending.end();)
                {
                    if (it->first < hdr->frameId) it = m_Pending.erase(it);
                    else ++it;
                }
            }
            return true;
        }

        PendingFrame* pfp = AcquirePending(hdr->frameId, hdr->totalChunks, hdr->codecId, isKey, hdr->width,
                                           hdr->height, hdr->colorFlags, hdr->captureTimeUs, nowMs);
        if (!pfp) return false;
        auto& pf = *pfp;
        if (pf.receivedMask[hdr->chunkIndex]) return false;

        const bool isLastChunk = (hdr->chunkIndex == pf.totalChunks - 1);
        if (!isLastChunk)
        {
            if (dataBytes > 32768 || !EnsureStride(pf, static_cast<uint32_t>(dataBytes))) return false;
            const size_t offset = static_cast<size_t>(hdr->chunkIndex) * pf.chunkStride;
            if (offset + dataBytes > pf.flatBuf.size())
            {
                pf.flatBuf.resize(offset + dataBytes);
            }
            std::memcpy(pf.flatBuf.data() + offset, dataPtr, dataBytes);
        }
        else
        {
            if (pf.chunkStride == 0)
            {
                pf.lastChunkBuf.assign(dataPtr, dataPtr + dataBytes);
                pf.lastChunkSize = static_cast<uint32_t>(dataBytes);
            }
            else
            {
                const size_t lastOff = static_cast<size_t>(pf.totalChunks - 1) * pf.chunkStride;
                if (dataBytes > pf.chunkStride)
                {
                    pf.flatBuf.resize(lastOff + dataBytes);
                }
                std::memcpy(pf.flatBuf.data() + lastOff, dataPtr, dataBytes);
                pf.lastChunkSize = static_cast<uint32_t>(dataBytes);
            }
        }

        pf.receivedMask[hdr->chunkIndex] = 1;
        pf.receivedCount++;

        if (pf.receivedCount != pf.totalChunks)
        {
            for (auto& blk : pf.fecBlocks)
            {
                if (hdr->chunkIndex >= blk.start && hdr->chunkIndex < blk.start + blk.dataCount)
                {
                    TryRecoverBlock(pf, blk);
                    break;
                }
            }
        }
        if (pf.receivedCount != pf.totalChunks)
        {
            return false;
        }
        return Finalize(pf, outFrame);
    }

    bool VideoReassembler::PushParity(
        const proto::VideoFecHeader* hdr,
        const uint8_t* dataPtr,
        size_t dataBytes,
        uint64_t nowMs,
        AssembledVideoFrame& outFrame)
    {
        if (!hdr) return false;
        const int k = hdr->blockDataCount;
        const int m = hdr->blockParityCount;
        const size_t stride = hdr->shardBytes;
        const size_t total = hdr->totalChunks;
        if (total == 0 || !fec::IsValidBlock(k, m) || hdr->parityIndex >= m ||
            static_cast<size_t>(hdr->blockStart) + static_cast<size_t>(k) > total ||
            stride == 0 || stride > 32768 || dataBytes != stride ||
            hdr->frameBytes <= (total - 1) * stride || hdr->frameBytes > total * stride)
        {
            return false;
        }
        const bool isKey = hdr->isKeyFrame != 0;
        if ((isKey && hdr->frameId <= m_LastCompletedKeyFrameId) || IsCompleted(hdr->frameId))
        {
            return false;
        }

        PendingFrame* pfp = AcquirePending(hdr->frameId, hdr->totalChunks, hdr->codecId, isKey, hdr->width,
                                           hdr->height, hdr->colorFlags, hdr->captureTimeUs, nowMs);
        if (!pfp) return false;
        auto& pf = *pfp;
        if (!EnsureStride(pf, static_cast<uint32_t>(stride)) ||
            (pf.frameBytes != 0 && pf.frameBytes != hdr->frameBytes))
        {
            return false;
        }
        pf.frameBytes = hdr->frameBytes;

        FecBlock* blk = nullptr;
        for (auto& b : pf.fecBlocks)
        {
            if (b.start == hdr->blockStart)
            {
                blk = &b;
                break;
            }
        }
        if (!blk)
        {
            pf.fecBlocks.emplace_back();
            blk = &pf.fecBlocks.back();
            blk->start = hdr->blockStart;
            blk->dataCount = static_cast<uint8_t>(k);
            blk->parityCount = static_cast<uint8_t>(m);
            blk->parityMask.assign(static_cast<size_t>(m), 0);
            blk->parity.assign(static_cast<size_t>(m) * stride, 0);
        }
        else if (blk->dataCount != k || blk->parityCount != m)
        {
            return false;
        }
        if (blk->parityMask[hdr->parityIndex] != 0) return false;

        std::memcpy(blk->parity.data() + static_cast<size_t>(hdr->parityIndex) * stride, dataPtr, stride);
        blk->parityMask[hdr->parityIndex] = 1;
        blk->parityReceived++;

        TryRecoverBlock(pf, *blk);
        if (pf.receivedCount != pf.totalChunks)
        {
            return false;
        }
        return Finalize(pf, outFrame);
    }

    size_t VideoReassembler::CollectKeyframeNack(uint64_t nowMs, uint32_t rttMs,
                                                 proto::VideoKeyChunkNackPayload& out, bool& outFirstAttempt)
    {
        // Same timing as the desktop client: NACK once the keyframe goes idle (sooner when newer
        // frames already overtook it), retry after about one RTT, at most 5 rounds; use a conservative
        // 250ms initial RTT estimate before the first Pong arrives and support high-RTT DERP relays.
        const uint64_t rtt = (rttMs > 0) ? static_cast<uint64_t>(rttMs) : 250ULL;
        const uint64_t reorderTriggerMs = std::clamp<uint64_t>(rtt / 6ULL + 15ULL, 20ULL, 80ULL);
        const uint64_t stallTriggerMs = std::clamp<uint64_t>(rtt / 3ULL + 50ULL, 70ULL, 600ULL);
        const uint64_t nackRetryMs = std::clamp<uint64_t>(rtt + 150ULL, 120ULL, 5000ULL);
        outFirstAttempt = false;

        for (auto it = m_Pending.rbegin(); it != m_Pending.rend(); ++it)
        {
            auto& pf = it->second;
            if (!pf.isKeyFrame || pf.totalChunks < 2 || pf.receivedCount >= pf.totalChunks) continue;
            if (pf.nackAttempts >= 5) return 0;
            const uint64_t idleMs = (nowMs >= pf.lastChunkMs) ? (nowMs - pf.lastChunkMs) : 0ULL;
            const bool newerFrameArrived = (m_MaxSeenFrameId > it->first);
            if (!((newerFrameArrived && idleMs >= reorderTriggerMs) || idleMs >= stallTriggerMs)) return 0;
            if (pf.lastNackMs != 0 && nowMs >= pf.lastNackMs && (nowMs - pf.lastNackMs) < nackRetryMs) return 0;

            out = {};
            out.hdr.type = static_cast<uint8_t>(proto::AppPacketType::VideoKeyChunkNack);
            out.frameId = it->first;
            out.totalChunks = pf.totalChunks;
            uint16_t count = 0;
            for (uint16_t ci = 0; ci < pf.totalChunks && count < proto::kMaxNackChunksPerPacket; ++ci)
            {
                if (pf.receivedMask[ci] == 0) out.missingIndices[count++] = ci;
            }
            if (count == 0) return 0;
            out.missingCount = count;
            pf.lastNackMs = nowMs;
            pf.nackAttempts++;
            outFirstAttempt = (pf.nackAttempts == 1);
            return proto::kVideoKeyChunkNackHeaderSize + static_cast<size_t>(count) * sizeof(uint16_t);
        }
        return 0;
    }

    bool VideoReassembler::PurgeStale(uint64_t nowMs, uint32_t rttMs)
    {
        const uint64_t effRtt = (rttMs > 0) ? static_cast<uint64_t>(rttMs) : 250ULL;
        const uint64_t pTimeoutMs = std::clamp<uint64_t>(effRtt * 3ULL + 100ULL, 180ULL, 3000ULL);
        const uint64_t keyTimeoutMs = std::clamp<uint64_t>(effRtt * 3ULL + 1000ULL, 1200ULL, 12000ULL);
        bool purged = false;
        for (auto it = m_Pending.begin(); it != m_Pending.end();)
        {
            const uint64_t timeoutMs = it->second.isKeyFrame ? keyTimeoutMs : pTimeoutMs;
            // Measure keyframe staleness from lastChunkMs (with 2x hard ceiling from firstSeenMs)
            // so active high-RTT/DERP NACK repairs are not aborted mid-flight.
            const uint64_t refMs = (it->second.isKeyFrame && it->second.lastChunkMs > it->second.firstSeenMs)
                                       ? it->second.lastChunkMs
                                       : it->second.firstSeenMs;
            const bool hardExpired = it->second.isKeyFrame &&
                                     nowMs > it->second.firstSeenMs &&
                                     (nowMs - it->second.firstSeenMs) > (timeoutMs * 2ULL);
            if (hardExpired || (nowMs > refMs && (nowMs - refMs) > timeoutMs))
            {
                it = m_Pending.erase(it);
                purged = true;
            }
            else
            {
                ++it;
            }
        }
        return purged;
    }
}
