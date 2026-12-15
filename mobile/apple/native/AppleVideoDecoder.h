#pragma once

#include "VideoReassembler.h"

#include <CoreMedia/CoreMedia.h>
#include <CoreVideo/CoreVideo.h>
#include <VideoToolbox/VideoToolbox.h>

#include <atomic>
#include <cstdint>
#include <mutex>
#include <vector>

namespace osmium::mobile
{
    class AppleVideoDecoder
    {
    public:
        AppleVideoDecoder() = default;
        ~AppleVideoDecoder();

        AppleVideoDecoder(const AppleVideoDecoder&) = delete;
        AppleVideoDecoder& operator=(const AppleVideoDecoder&) = delete;

        void SetSurfaceHandle(int64_t surfaceHandleId);
        void Release();

        uint32_t DecodeAndRender(
            const AssembledVideoFrame& frame,
            uint32_t& outDecodeTimeUs,
            bool hasBacklog = false,
            uint64_t* outRenderedCaptureUs = nullptr);

        uint32_t DrainPendingOutput(
            uint32_t& outDecodeTimeUs,
            uint64_t* outRenderedCaptureUs = nullptr);

        void RecoverCodec(bool hardRebuild);

        uint32_t GetWidth() const { return m_Width.load(std::memory_order_relaxed); }
        uint32_t GetHeight() const { return m_Height.load(std::memory_order_relaxed); }
        uint32_t GetSurfaceBufferWidth() const { return m_SurfaceBufferWidth.load(std::memory_order_relaxed); }
        uint32_t GetSurfaceBufferHeight() const { return m_SurfaceBufferHeight.load(std::memory_order_relaxed); }
        uint32_t GetCropLeft() const { return 0; }
        uint32_t GetCropTop() const { return 0; }
        uint32_t GetCropWidth() const { return m_Width.load(std::memory_order_relaxed); }
        uint32_t GetCropHeight() const { return m_Height.load(std::memory_order_relaxed); }
        uint8_t GetCodecId() const { return m_CodecId.load(std::memory_order_relaxed); }
        bool IsWaitingForKeyFrame() const { return m_WaitForKeyFrame.load(std::memory_order_relaxed); }
        bool HasSurface() const { return m_SurfaceHandleId.load(std::memory_order_acquire) > 0; }
        bool HasInFlightFrames() const { return false; }
        bool IsSurfaceStale() const { return m_SurfaceStale.load(std::memory_order_acquire); }
        void ResyncAtNextKeyFrame() { m_WaitForKeyFrame.store(true, std::memory_order_relaxed); }

    private:
        struct FrameCallbackContext
        {
            AppleVideoDecoder* self = nullptr;
            uint32_t rendered = 0;
            uint64_t lastPtsUs = 0;
        };

        void DestroySessionLocked();
        bool EnsureSessionLocked(uint8_t codecId, uint16_t width, uint16_t height, bool paramSetsChanged);

        static void DecompressionCallback(
            void* decompressionOutputRefCon,
            void* sourceFrameRefCon,
            OSStatus status,
            VTDecodeInfoFlags infoFlags,
            CVImageBufferRef imageBuffer,
            CMTime presentationTimeStamp,
            CMTime presentationDuration);

        std::mutex m_Mutex;
        std::atomic<int64_t> m_SurfaceHandleId{0};
        std::atomic<bool> m_SurfaceStale{false};
        std::atomic<bool> m_WaitForKeyFrame{true};
        std::atomic<uint8_t> m_CodecId{0};
        std::atomic<uint32_t> m_Width{0};
        std::atomic<uint32_t> m_Height{0};
        std::atomic<uint32_t> m_SurfaceBufferWidth{0};
        std::atomic<uint32_t> m_SurfaceBufferHeight{0};

        CMFormatDescriptionRef m_FormatDesc = nullptr;
        VTDecompressionSessionRef m_Session = nullptr;

        std::vector<uint8_t> m_Vps;
        std::vector<uint8_t> m_Sps;
        std::vector<uint8_t> m_Pps;
    };
}
