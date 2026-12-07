#include "OhosVideoDecoder.h"
#include "MobileTransport.h"
#include "OsmiumProtocol.h"
#include "PlatformLog.h"

#include <multimedia/player_framework/native_avformat.h>
#include <algorithm>
#include <chrono>
#include <cstring>
#include <map>

#define LOGI(...) OSMIUM_LOGI("OsmiumOhosDec", __VA_ARGS__)
#define LOGW(...) OSMIUM_LOGW("OsmiumOhosDec", __VA_ARGS__)
#define LOGE(...) OSMIUM_LOGE("OsmiumOhosDec", __VA_ARGS__)

namespace osmium::mobile
{
    namespace
    {
        std::mutex g_OhosSurfaceMutex;
        int64_t g_NextOhosSurfaceId = 1;
        std::map<int64_t, OHNativeWindow*> g_OhosSurfaces;

        OHNativeWindow* AcquireOhosSurface(int64_t handleId)
        {
            if (handleId <= 0) return nullptr;
            std::lock_guard<std::mutex> lock(g_OhosSurfaceMutex);
            auto it = g_OhosSurfaces.find(handleId);
            if (it == g_OhosSurfaces.end() || !it->second) return nullptr;
            OH_NativeWindow_NativeObjectReference(it->second);
            return it->second;
        }
    }

    int64_t RegisterOhosSurfaceFromId(uint64_t surfaceId)
    {
        OHNativeWindow* win = nullptr;
        int32_t rc = OH_NativeWindow_CreateNativeWindowFromSurfaceId(surfaceId, &win);
        if (rc != 0 || !win)
        {
            LOGE("CreateNativeWindowFromSurfaceId(%llu) failed (%d)",
                 static_cast<unsigned long long>(surfaceId), rc);
            return 0;
        }
        std::lock_guard<std::mutex> lock(g_OhosSurfaceMutex);
        const int64_t handle = g_NextOhosSurfaceId++;
        g_OhosSurfaces[handle] = win;
        LOGI("Registered OHNativeWindow handle=%lld (surfaceId=%llu)",
             static_cast<long long>(handle), static_cast<unsigned long long>(surfaceId));
        return handle;
    }

    void UnregisterOhosSurface(int64_t handleId)
    {
        OHNativeWindow* win = nullptr;
        {
            std::lock_guard<std::mutex> lock(g_OhosSurfaceMutex);
            auto it = g_OhosSurfaces.find(handleId);
            if (it != g_OhosSurfaces.end())
            {
                win = it->second;
                g_OhosSurfaces.erase(it);
            }
        }
        if (win)
        {
            OH_NativeWindow_DestroyNativeWindow(win);
            LOGI("Unregistered OHNativeWindow handle=%lld", static_cast<long long>(handleId));
        }
    }

    OhosVideoDecoder::~OhosVideoDecoder()
    {
        Release();
    }

    const char* OhosVideoDecoder::CodecMimeFromId(uint8_t codecId)
    {
        switch (static_cast<proto::VideoCodecId>(codecId))
        {
            case proto::VideoCodecId::HEVC: return OH_AVCODEC_MIMETYPE_VIDEO_HEVC;
            case proto::VideoCodecId::H264:
            default: return OH_AVCODEC_MIMETYPE_VIDEO_AVC;
        }
    }

    void OhosVideoDecoder::SetSurfaceHandle(int64_t surfaceHandleId)
    {
        std::lock_guard<std::mutex> lock(m_Mutex);
        if (m_SurfaceHandleId == surfaceHandleId && !m_SurfaceStale.load(std::memory_order_acquire))
        {
            return;
        }
        DestroyCodecLocked();
        if (m_Window)
        {
            OH_NativeWindow_NativeObjectUnreference(m_Window);
            m_Window = nullptr;
        }
        m_SurfaceHandleId = surfaceHandleId;
        m_Window = AcquireOhosSurface(surfaceHandleId);
        m_HasSurface.store(m_Window != nullptr, std::memory_order_release);
        m_SurfaceStale.store(false, std::memory_order_release);
        m_WaitForKeyFrame.store(true, std::memory_order_relaxed);
    }

    void OhosVideoDecoder::Release()
    {
        std::lock_guard<std::mutex> lock(m_Mutex);
        DestroyCodecLocked();
        if (m_Window)
        {
            OH_NativeWindow_NativeObjectUnreference(m_Window);
            m_Window = nullptr;
        }
        m_SurfaceHandleId = 0;
        m_HasSurface.store(false, std::memory_order_release);
    }

    void OhosVideoDecoder::DestroyCodecLocked()
    {
        if (m_Codec)
        {
            OH_VideoDecoder_Stop(m_Codec);
            OH_VideoDecoder_Destroy(m_Codec);
            m_Codec = nullptr;
        }
        {
            std::lock_guard<std::mutex> il(m_InputMutex);
            m_InputQueue.clear();
        }
        m_InputCv.notify_all();
        m_CodecId.store(0, std::memory_order_relaxed);
        m_CodecError.store(false, std::memory_order_release);
        m_InFlightFrames.store(0, std::memory_order_relaxed);
    }

    void OhosVideoDecoder::RecoverCodec(bool hardRebuild)
    {
        std::lock_guard<std::mutex> lock(m_Mutex);
        m_WaitForKeyFrame.store(true, std::memory_order_relaxed);
        if (!m_Codec) return;
        if (!hardRebuild && OH_VideoDecoder_Flush(m_Codec) == AV_ERR_OK &&
            OH_VideoDecoder_Start(m_Codec) == AV_ERR_OK)
        {
            {
                std::lock_guard<std::mutex> il(m_InputMutex);
                m_InputQueue.clear();
            }
            m_InFlightFrames.store(0, std::memory_order_relaxed);
            m_CodecError.store(false, std::memory_order_release);
            return;
        }
        DestroyCodecLocked();
    }

    void OhosVideoDecoder::OnCodecError(OH_AVCodec* /*codec*/, int32_t errorCode, void* userData)
    {
        auto* self = static_cast<OhosVideoDecoder*>(userData);
        if (!self) return;
        LOGW("OH_VideoDecoder error (%d); scheduling rebuild", errorCode);
        self->m_CodecError.store(true, std::memory_order_release);
        self->m_InputCv.notify_all();
    }

    void OhosVideoDecoder::OnStreamChanged(OH_AVCodec* /*codec*/, OH_AVFormat* format, void* /*userData*/)
    {
        if (!format) return;
        int32_t w = 0;
        int32_t h = 0;
        OH_AVFormat_GetIntValue(format, OH_MD_KEY_WIDTH, &w);
        OH_AVFormat_GetIntValue(format, OH_MD_KEY_HEIGHT, &h);
        LOGI("OH_VideoDecoder output stream changed: %dx%d", w, h);
    }

    void OhosVideoDecoder::OnNeedInputBuffer(
        OH_AVCodec* /*codec*/,
        uint32_t index,
        OH_AVBuffer* buffer,
        void* userData)
    {
        auto* self = static_cast<OhosVideoDecoder*>(userData);
        if (!self || !buffer) return;
        {
            std::lock_guard<std::mutex> il(self->m_InputMutex);
            self->m_InputQueue.push_back(InputSlot{index, buffer});
        }
        self->m_InputCv.notify_one();
    }

    void OhosVideoDecoder::OnNewOutputBuffer(
        OH_AVCodec* codec,
        uint32_t index,
        OH_AVBuffer* buffer,
        void* userData)
    {
        auto* self = static_cast<OhosVideoDecoder*>(userData);
        if (!self || !codec) return;
        OH_AVCodecBufferAttr attr{};
        if (buffer)
        {
            OH_AVBuffer_GetBufferAttr(buffer, &attr);
        }
        OH_AVErrCode st = OH_VideoDecoder_RenderOutputBuffer(codec, index);
        int32_t inflight = self->m_InFlightFrames.load(std::memory_order_relaxed);
        if (inflight > 0) self->m_InFlightFrames.fetch_sub(1, std::memory_order_relaxed);
        if (st == AV_ERR_OK)
        {
            self->m_RenderedSincePoll.fetch_add(1, std::memory_order_relaxed);
            if (attr.pts > 0)
            {
                self->m_LastRenderedPtsUs.store(static_cast<uint64_t>(attr.pts), std::memory_order_relaxed);
            }
        }
        else
        {
            self->m_SurfaceStale.store(true, std::memory_order_release);
        }
    }

    bool OhosVideoDecoder::EnsureConfiguredLocked(uint8_t codecId, uint16_t width, uint16_t height)
    {
        if (!m_Window || width == 0 || height == 0) return false;

        if (m_Codec &&
            !m_CodecError.load(std::memory_order_acquire) &&
            m_CodecId.load(std::memory_order_relaxed) == codecId &&
            m_Width.load(std::memory_order_relaxed) == width &&
            m_Height.load(std::memory_order_relaxed) == height)
        {
            return true;
        }

        DestroyCodecLocked();

        const char* mime = CodecMimeFromId(codecId);
        m_Codec = OH_VideoDecoder_CreateByMime(mime);
        if (!m_Codec)
        {
            LOGE("OH_VideoDecoder_CreateByMime(%s) failed", mime);
            return false;
        }

        OH_AVCodecCallback cb{};
        cb.onError = &OhosVideoDecoder::OnCodecError;
        cb.onStreamChanged = &OhosVideoDecoder::OnStreamChanged;
        cb.onNeedInputBuffer = &OhosVideoDecoder::OnNeedInputBuffer;
        cb.onNewOutputBuffer = &OhosVideoDecoder::OnNewOutputBuffer;
        if (OH_VideoDecoder_RegisterCallback(m_Codec, cb, this) != AV_ERR_OK)
        {
            LOGE("OH_VideoDecoder_RegisterCallback failed");
            DestroyCodecLocked();
            return false;
        }

        OH_AVFormat* fmt = OH_AVFormat_Create();
        OH_AVFormat_SetIntValue(fmt, OH_MD_KEY_WIDTH, width);
        OH_AVFormat_SetIntValue(fmt, OH_MD_KEY_HEIGHT, height);
        OH_AVFormat_SetDoubleValue(fmt, OH_MD_KEY_FRAME_RATE, 120.0);
        OH_AVFormat_SetIntValue(fmt, OH_MD_KEY_VIDEO_ENABLE_LOW_LATENCY, 1);

        OH_AVErrCode st = OH_VideoDecoder_Configure(m_Codec, fmt);
        OH_AVFormat_Destroy(fmt);
        if (st != AV_ERR_OK)
        {
            // Retry without low-latency hint on older/software OHOS codecs.
            OH_AVFormat* fallbackFmt = OH_AVFormat_Create();
            OH_AVFormat_SetIntValue(fallbackFmt, OH_MD_KEY_WIDTH, width);
            OH_AVFormat_SetIntValue(fallbackFmt, OH_MD_KEY_HEIGHT, height);
            st = OH_VideoDecoder_Configure(m_Codec, fallbackFmt);
            OH_AVFormat_Destroy(fallbackFmt);
            if (st != AV_ERR_OK)
            {
                LOGE("OH_VideoDecoder_Configure failed (%d)", static_cast<int>(st));
                DestroyCodecLocked();
                return false;
            }
        }

        if (OH_VideoDecoder_SetSurface(m_Codec, m_Window) != AV_ERR_OK ||
            OH_VideoDecoder_Prepare(m_Codec) != AV_ERR_OK ||
            OH_VideoDecoder_Start(m_Codec) != AV_ERR_OK)
        {
            LOGE("OH_VideoDecoder SetSurface/Prepare/Start failed");
            DestroyCodecLocked();
            m_SurfaceStale.store(true, std::memory_order_release);
            return false;
        }

        m_CodecId.store(codecId, std::memory_order_relaxed);
        m_Width.store(width, std::memory_order_relaxed);
        m_Height.store(height, std::memory_order_relaxed);
        m_WaitForKeyFrame.store(true, std::memory_order_relaxed);
        LOGI("OH_VideoDecoder started (%s %ux%u)", mime, width, height);
        return true;
    }

    uint32_t OhosVideoDecoder::DrainPendingOutput(
        uint32_t& outDecodeTimeUs,
        uint64_t* outRenderedCaptureUs)
    {
        outDecodeTimeUs = 0;
        const uint32_t rendered = m_RenderedSincePoll.exchange(0, std::memory_order_relaxed);
        if (outRenderedCaptureUs)
        {
            *outRenderedCaptureUs = rendered > 0 ? m_LastRenderedPtsUs.load(std::memory_order_relaxed) : 0;
        }
        return rendered;
    }

    uint32_t OhosVideoDecoder::DecodeAndRender(
        const AssembledVideoFrame& frame,
        uint32_t& outDecodeTimeUs,
        bool /*hasBacklog*/,
        uint64_t* outRenderedCaptureUs)
    {
        outDecodeTimeUs = 0;
        if (outRenderedCaptureUs) *outRenderedCaptureUs = 0;
        if (frame.payload.empty()) return 0;

        std::lock_guard<std::mutex> lock(m_Mutex);
        if (!EnsureConfiguredLocked(frame.codecId, frame.width, frame.height))
        {
            return 0;
        }

        if (m_WaitForKeyFrame.load(std::memory_order_relaxed))
        {
            if (!frame.isKeyFrame) return 0;
            m_WaitForKeyFrame.store(false, std::memory_order_relaxed);
        }

        const uint64_t t0 = MobileTransport::NowMicros();
        InputSlot slot{};
        {
            std::unique_lock<std::mutex> il(m_InputMutex);
            bool ready = m_InputCv.wait_for(
                il,
                std::chrono::milliseconds(12),
                [this]() { return !m_InputQueue.empty() || m_CodecError.load(std::memory_order_acquire); });
            if (!ready || m_CodecError.load(std::memory_order_acquire) || m_InputQueue.empty())
            {
                if (m_CodecError.load(std::memory_order_acquire))
                {
                    DestroyCodecLocked();
                    m_WaitForKeyFrame.store(true, std::memory_order_relaxed);
                }
                return DrainPendingOutput(outDecodeTimeUs, outRenderedCaptureUs);
            }
            slot = m_InputQueue.front();
            m_InputQueue.pop_front();
        }

        uint8_t* dst = OH_AVBuffer_GetAddr(slot.buffer);
        const int32_t cap = OH_AVBuffer_GetCapacity(slot.buffer);
        if (!dst || cap < static_cast<int32_t>(frame.payload.size()))
        {
            LOGW("OH_AVBuffer too small (%d < %zu)", cap, frame.payload.size());
            m_WaitForKeyFrame.store(true, std::memory_order_relaxed);
            return DrainPendingOutput(outDecodeTimeUs, outRenderedCaptureUs);
        }

        std::memcpy(dst, frame.payload.data(), frame.payload.size());
        OH_AVCodecBufferAttr attr{};
        attr.pts = static_cast<int64_t>(frame.captureTimeUs);
        attr.size = static_cast<int32_t>(frame.payload.size());
        attr.offset = 0;
        attr.flags = frame.isKeyFrame ? AVCODEC_BUFFER_FLAGS_SYNC_FRAME : AVCODEC_BUFFER_FLAGS_NONE;
        OH_AVBuffer_SetBufferAttr(slot.buffer, &attr);

        if (OH_VideoDecoder_PushInputBuffer(m_Codec, slot.index) != AV_ERR_OK)
        {
            DestroyCodecLocked();
            m_WaitForKeyFrame.store(true, std::memory_order_relaxed);
            return 0;
        }
        m_InFlightFrames.fetch_add(1, std::memory_order_relaxed);

        const uint32_t rendered = m_RenderedSincePoll.exchange(0, std::memory_order_relaxed);
        if (rendered > 0)
        {
            outDecodeTimeUs = static_cast<uint32_t>(MobileTransport::NowMicros() - t0);
            if (outRenderedCaptureUs)
            {
                *outRenderedCaptureUs = m_LastRenderedPtsUs.load(std::memory_order_relaxed);
            }
        }
        return rendered;
    }
}
