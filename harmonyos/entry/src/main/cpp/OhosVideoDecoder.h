#pragma once

#include "VideoReassembler.h"

#include <multimedia/player_framework/native_avbuffer.h>
#include <multimedia/player_framework/native_avcodec_base.h>
#include <multimedia/player_framework/native_avcodec_videodecoder.h>
#include <native_window/external_window.h>

#include <atomic>
#include <condition_variable>
#include <cstdint>
#include <deque>
#include <mutex>

namespace osmium::mobile
{
    int64_t RegisterOhosSurfaceFromId(uint64_t surfaceId);
    void UnregisterOhosSurface(int64_t handleId);

    class OhosVideoDecoder
    {
    public:
        OhosVideoDecoder() = default;
        ~OhosVideoDecoder();

        OhosVideoDecoder(const OhosVideoDecoder&) = delete;
        OhosVideoDecoder& operator=(const OhosVideoDecoder&) = delete;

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
        uint32_t GetSurfaceBufferWidth() const { return m_Width.load(std::memory_order_relaxed); }
        uint32_t GetSurfaceBufferHeight() const { return m_Height.load(std::memory_order_relaxed); }
        uint32_t GetCropLeft() const { return 0; }
        uint32_t GetCropTop() const { return 0; }
        uint32_t GetCropWidth() const { return m_Width.load(std::memory_order_relaxed); }
        uint32_t GetCropHeight() const { return m_Height.load(std::memory_order_relaxed); }
        uint8_t GetCodecId() const { return m_CodecId.load(std::memory_order_relaxed); }
        bool IsWaitingForKeyFrame() const { return m_WaitForKeyFrame.load(std::memory_order_relaxed); }
        bool HasSurface() const { return m_HasSurface.load(std::memory_order_acquire); }
        bool HasInFlightFrames() const { return m_InFlightFrames.load(std::memory_order_relaxed) > 0; }
        bool IsSurfaceStale() const { return m_SurfaceStale.load(std::memory_order_acquire); }
        void ResyncAtNextKeyFrame() { m_WaitForKeyFrame.store(true, std::memory_order_relaxed); }

    private:
        struct InputSlot
        {
            uint32_t index = 0;
            OH_AVBuffer* buffer = nullptr;
        };

        bool EnsureConfiguredLocked(uint8_t codecId, uint16_t width, uint16_t height);
        void DestroyCodecLocked();
        static const char* CodecMimeFromId(uint8_t codecId);

        static void OnCodecError(OH_AVCodec* codec, int32_t errorCode, void* userData);
        static void OnStreamChanged(OH_AVCodec* codec, OH_AVFormat* format, void* userData);
        static void OnNeedInputBuffer(OH_AVCodec* codec, uint32_t index, OH_AVBuffer* buffer, void* userData);
        static void OnNewOutputBuffer(OH_AVCodec* codec, uint32_t index, OH_AVBuffer* buffer, void* userData);

        std::mutex m_Mutex;
        OHNativeWindow* m_Window = nullptr;
        int64_t m_SurfaceHandleId = 0;
        OH_AVCodec* m_Codec = nullptr;

        std::mutex m_InputMutex;
        std::condition_variable m_InputCv;
        std::deque<InputSlot> m_InputQueue;

        std::atomic<bool> m_HasSurface{false};
        std::atomic<bool> m_SurfaceStale{false};
        std::atomic<bool> m_WaitForKeyFrame{true};
        std::atomic<bool> m_CodecError{false};
        std::atomic<int32_t> m_InFlightFrames{0};
        std::atomic<uint32_t> m_RenderedSincePoll{0};
        std::atomic<uint64_t> m_LastRenderedPtsUs{0};
        std::atomic<uint8_t> m_CodecId{0};
        std::atomic<uint32_t> m_Width{0};
        std::atomic<uint32_t> m_Height{0};
    };
}
