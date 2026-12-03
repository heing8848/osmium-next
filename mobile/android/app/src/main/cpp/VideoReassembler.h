#pragma once

#include "OsmiumProtocol.h"

#include <cstdint>
#include <map>
#include <vector>

namespace osmium::mobile
{
    struct AssembledVideoFrame
    {
        uint32_t frameId = 0;
        uint8_t codecId = 0;
        bool isKeyFrame = false;
        uint16_t width = 0;
        uint16_t height = 0;
        uint8_t colorFlags = 0;
        uint64_t captureTimeUs = 0;
        std::vector<uint8_t> payload;
    };

    class VideoReassembler
    {
    public:
        void Reset();

        bool PushChunk(
            const proto::VideoChunkHeader* hdr,
            const uint8_t* dataPtr,
            size_t dataBytes,
            uint64_t nowMs,
            AssembledVideoFrame& outFrame);

        // Reed-Solomon parity shard (proto::VideoFecChunk); rebuilds lost data chunks of its block.
        bool PushParity(
            const proto::VideoFecHeader* hdr,
            const uint8_t* dataPtr,
            size_t dataBytes,
            uint64_t nowMs,
            AssembledVideoFrame& outFrame);

        bool PurgeStale(uint64_t nowMs, uint32_t rttMs);

        // Fills a VideoKeyChunkNack for the newest in-flight keyframe whose chunks stopped arriving
        // (and that FEC could not finish). Returns the bytes to send, 0 when nothing is due;
        // outFirstAttempt is set for the first round of that keyframe.
        size_t CollectKeyframeNack(uint64_t nowMs, uint32_t rttMs, proto::VideoKeyChunkNackPayload& out,
                                   bool& outFirstAttempt);

        uint32_t FecRecoveredChunks() const { return m_FecRecoveredChunks; }

    private:
        struct FecBlock
        {
            uint16_t start = 0;
            uint8_t dataCount = 0;
            uint8_t parityCount = 0;
            uint8_t parityReceived = 0;
            std::vector<uint8_t> parityMask;
            std::vector<uint8_t> parity;
        };

        struct PendingFrame
        {
            uint32_t frameId = 0;
            uint16_t totalChunks = 0;
            uint16_t receivedCount = 0;
            uint8_t codecId = 0;
            bool isKeyFrame = false;
            uint16_t width = 0;
            uint16_t height = 0;
            uint8_t colorFlags = 0;
            uint64_t captureTimeUs = 0;
            uint64_t firstSeenMs = 0;
            uint64_t lastChunkMs = 0;
            uint64_t lastNackMs = 0;
            uint8_t nackAttempts = 0;
            uint32_t chunkStride = 0;
            uint32_t lastChunkSize = 0;
            uint32_t frameBytes = 0; // known once an FEC parity shard arrives
            std::vector<uint8_t> receivedMask;
            std::vector<uint8_t> flatBuf;
            std::vector<uint8_t> lastChunkBuf;
            std::vector<FecBlock> fecBlocks;
        };

        PendingFrame* AcquirePending(uint32_t frameId, uint16_t totalChunks, uint8_t codecId, bool isKey,
                                     uint16_t width, uint16_t height, uint8_t colorFlags, uint64_t captureTimeUs,
                                     uint64_t nowMs);
        static bool EnsureStride(PendingFrame& pf, uint32_t stride);
        void TryRecoverBlock(PendingFrame& pf, FecBlock& blk);
        bool Finalize(PendingFrame& pf, AssembledVideoFrame& outFrame);
        bool IsCompleted(uint32_t frameId) const { return frameId != 0 && m_Completed[frameId & 511U] == frameId; }

        std::map<uint32_t, PendingFrame> m_Pending;
        uint32_t m_LastCompletedKeyFrameId = 0;
        // Late chunks/parity of frames that already completed must not reopen a pending slot.
        uint32_t m_Completed[512] = {};
        uint32_t m_FecRecoveredChunks = 0;
        uint32_t m_MaxSeenFrameId = 0;
    };
}
