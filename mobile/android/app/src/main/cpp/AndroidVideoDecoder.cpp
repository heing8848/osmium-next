#include "AndroidVideoDecoder.h"
#include "MobileTransport.h"

#include <android/log.h>
#include <media/NdkMediaFormat.h>
#include <algorithm>
#include <cstring>

#define LOGI(...) __android_log_print(ANDROID_LOG_INFO, "OsmiumVideoDec", __VA_ARGS__)
#define LOGW(...) __android_log_print(ANDROID_LOG_WARN, "OsmiumVideoDec", __VA_ARGS__)
#define LOGE(...) __android_log_print(ANDROID_LOG_ERROR, "OsmiumVideoDec", __VA_ARGS__)

namespace osmium::mobile
{
    AndroidVideoDecoder::~AndroidVideoDecoder()
    {
        Release();
    }

    const char* AndroidVideoDecoder::CodecMimeFromId(uint8_t codecId)
    {
        switch (static_cast<proto::VideoCodecId>(codecId))
        {
            case proto::VideoCodecId::H264: return "video/avc";
            case proto::VideoCodecId::HEVC: return "video/hevc";
            case proto::VideoCodecId::AV1:  return "video/av01";
            default: return "video/avc";
        }
    }

    void AndroidVideoDecoder::SetSurface(ANativeWindow* window)
    {
        std::lock_guard<std::mutex> lock(m_Mutex);
        if (m_Window == window && !m_SurfaceStale.load(std::memory_order_acquire))
        {
            return;
        }

        DestroyCodecLocked();
        if (m_Window)
        {
            ANativeWindow_release(m_Window);
            m_Window = nullptr;
        }
        if (window)
        {
            ANativeWindow_acquire(window);
            m_Window = window;
        }
        m_HasSurface.store(m_Window != nullptr, std::memory_order_release);
        m_SurfaceStale.store(false, std::memory_order_release);
        m_WaitForKeyFrame.store(true, std::memory_order_relaxed);
    }

    void AndroidVideoDecoder::Release()
    {
        std::lock_guard<std::mutex> lock(m_Mutex);
        DestroyCodecLocked();
        if (m_Window)
        {
            ANativeWindow_release(m_Window);
            m_Window = nullptr;
        }
        m_HasSurface.store(false, std::memory_order_release);
    }

    void AndroidVideoDecoder::DestroyCodecLocked()
    {
        if (m_Codec)
        {
            AMediaCodec_stop(m_Codec);
            AMediaCodec_delete(m_Codec);
            m_Codec = nullptr;
        }
        m_CodecId.store(0, std::memory_order_relaxed);
        m_ConfiguredMaxInput = 0;
        m_ConsecutiveNoOutput = 0;
        m_FlushAttempts = 0;
        m_InFlightFrames.store(0, std::memory_order_relaxed);
    }

    void AndroidVideoDecoder::RecoverCodec(bool hardRebuild)
    {
        std::lock_guard<std::mutex> lock(m_Mutex);
        m_WaitForKeyFrame.store(true, std::memory_order_relaxed);
        if (!m_Codec) return;

        if (!hardRebuild && m_FlushAttempts < 2)
        {
            media_status_t st = AMediaCodec_flush(m_Codec);
            if (st == AMEDIA_OK)
            {
                m_FlushAttempts++;
                m_ConsecutiveNoOutput = 0;
                m_InFlightFrames.store(0, std::memory_order_relaxed);
                LOGW("AMediaCodec flushed for stall recovery (attempt=%u)", m_FlushAttempts);
                return;
            }
            LOGW("AMediaCodec_flush failed (%d); forcing full codec rebuild", static_cast<int>(st));
        }

        LOGW("Destroying AMediaCodec for clean rebuild (hard=%d, flushes=%u)",
             hardRebuild ? 1 : 0, m_FlushAttempts);
        if (!hardRebuild && m_FlushAttempts >= 2)
        {
            // If low-latency mode wedged repeatedly on this SoC, fall back to standard mode.
            m_ForceStandardMode = true;
        }
        DestroyCodecLocked();
    }

    bool AndroidVideoDecoder::EnsureConfiguredLocked(
        uint8_t codecId,
        uint16_t width,
        uint16_t height,
        size_t minInputBytes)
    {
        if (!m_Window || width == 0 || height == 0) return false;

        if (m_Codec &&
            m_CodecId.load(std::memory_order_relaxed) == codecId &&
            m_Width.load(std::memory_order_relaxed) == width &&
            m_Height.load(std::memory_order_relaxed) == height &&
            (m_ConfiguredMaxInput == 0 || minInputBytes <= m_ConfiguredMaxInput))
        {
            return true;
        }

        DestroyCodecLocked();

        const char* mime = CodecMimeFromId(codecId);
        const int32_t maxInputSize = static_cast<int32_t>(std::clamp<size_t>(
            std::max<size_t>({
                static_cast<size_t>(4 * 1024 * 1024),
                static_cast<size_t>(width) * static_cast<size_t>(height) * 2,
                minInputBytes * 2
            }),
            static_cast<size_t>(2 * 1024 * 1024),
            static_cast<size_t>(16 * 1024 * 1024)));

        auto tryConfigure = [&](int profile) -> bool
        {
            m_Codec = AMediaCodec_createDecoderByType(mime);
            if (!m_Codec)
            {
                LOGE("Failed to create AMediaCodec for %s", mime);
                return false;
            }

            AMediaFormat* fmt = AMediaFormat_new();
            AMediaFormat_setString(fmt, AMEDIAFORMAT_KEY_MIME, mime);
            AMediaFormat_setInt32(fmt, AMEDIAFORMAT_KEY_WIDTH, width);
            AMediaFormat_setInt32(fmt, AMEDIAFORMAT_KEY_HEIGHT, height);
            AMediaFormat_setInt32(fmt, AMEDIAFORMAT_KEY_MAX_WIDTH, std::max<int32_t>(3840, width));
            AMediaFormat_setInt32(fmt, AMEDIAFORMAT_KEY_MAX_HEIGHT, std::max<int32_t>(2160, height));
            if (profile <= 1)
            {
                AMediaFormat_setInt32(fmt, AMEDIAFORMAT_KEY_MAX_INPUT_SIZE, maxInputSize);
            }
            if (profile == 0)
            {
                AMediaFormat_setInt32(fmt, "low-latency", 1);
                AMediaFormat_setInt32(fmt, "priority", 0);
                // Keep mobile video hardware decoder clocks at high throughput (60-120fps)
                // instead of throttling down to 30fps power-saving clocks.
                AMediaFormat_setInt32(fmt, "operating-rate", 240);
                AMediaFormat_setInt32(fmt, "vendor.qti-ext-dec-low-latency.enable", 1);
                AMediaFormat_setInt32(fmt, "vendor.low-latency.enable", 1);
                AMediaFormat_setInt32(fmt, "vendor.rtc-ext-dec-low-latency.enable", 1);
            }

            media_status_t st = AMediaCodec_configure(m_Codec, fmt, m_Window, nullptr, 0);
            AMediaFormat_delete(fmt);
            if (st != AMEDIA_OK)
            {
                AMediaCodec_delete(m_Codec);
                m_Codec = nullptr;
                return false;
            }

            st = AMediaCodec_start(m_Codec);
            if (st != AMEDIA_OK)
            {
                LOGW("AMediaCodec_start failed for %s (profile=%d, st=%d)", mime, profile, static_cast<int>(st));
                AMediaCodec_delete(m_Codec);
                m_Codec = nullptr;
                return false;
            }
            return true;
        };

        bool configured = false;
        int usedProfile = -1;
        const int startProfile = m_ForceStandardMode ? 1 : 0;
        for (int profile = startProfile; profile <= 2; ++profile)
        {
            if (tryConfigure(profile))
            {
                configured = true;
                usedProfile = profile;
                break;
            }
            LOGW("AMediaCodec configure/start failed for %s (profile=%d); trying fallback", mime, profile);
        }

        if (!configured)
        {
            LOGE("AMediaCodec failed all configure profiles for %s (%ux%u)", mime, width, height);
            m_SurfaceStale.store(true, std::memory_order_release);
            return false;
        }

        m_CodecId.store(codecId, std::memory_order_relaxed);
        m_Width.store(width, std::memory_order_relaxed);
        m_Height.store(height, std::memory_order_relaxed);
        m_SurfaceBufferWidth.store(width, std::memory_order_relaxed);
        m_SurfaceBufferHeight.store(height, std::memory_order_relaxed);
        m_CropLeft.store(0, std::memory_order_relaxed);
        m_CropTop.store(0, std::memory_order_relaxed);
        m_CropWidth.store(width, std::memory_order_relaxed);
        m_CropHeight.store(height, std::memory_order_relaxed);
        m_NeedWindowGeometryRefresh = true;
        m_ConfiguredMaxInput = (usedProfile <= 1) ? static_cast<size_t>(maxInputSize) : 0;
        m_ConsecutiveNoOutput = 0;
        m_FlushAttempts = 0;
        m_InFlightFrames.store(0, std::memory_order_relaxed);
        m_WaitForKeyFrame.store(true, std::memory_order_relaxed);
        LOGI("AMediaCodec started: %s %ux%u (profile=%d, maxIn=%d)", mime, width, height, usedProfile, maxInputSize);
        return true;
    }

    uint32_t AndroidVideoDecoder::DrainOutputsLocked(int64_t firstTimeoutUs, bool& outFatalError, uint64_t& outLastPtsUs)
    {
        outFatalError = false;
        if (!m_Codec) return 0;

        uint32_t rendered = 0;
        AMediaCodecBufferInfo info{};
        for (int spin = 0; spin < 16; ++spin)
        {
            ssize_t outIdx = AMediaCodec_dequeueOutputBuffer(m_Codec, &info, spin == 0 ? firstTimeoutUs : 0);
            if (outIdx >= 0)
            {
                media_status_t relSt = AMediaCodec_releaseOutputBuffer(m_Codec, static_cast<size_t>(outIdx), true);
                int32_t curInFlight = m_InFlightFrames.load(std::memory_order_relaxed);
                if (curInFlight > 0) m_InFlightFrames.store(curInFlight - 1, std::memory_order_relaxed);
                if (relSt == AMEDIA_OK)
                {
                    ++rendered;
                    if (m_NeedWindowGeometryRefresh && m_Window)
                    {
                        m_NeedWindowGeometryRefresh = false;
                        const int32_t winW = ANativeWindow_getWidth(m_Window);
                        const int32_t winH = ANativeWindow_getHeight(m_Window);
                        const int32_t cRightEnd = static_cast<int32_t>(
                            m_CropLeft.load(std::memory_order_relaxed) +
                            m_CropWidth.load(std::memory_order_relaxed));
                        const int32_t cBottomEnd = static_cast<int32_t>(
                            m_CropTop.load(std::memory_order_relaxed) +
                            m_CropHeight.load(std::memory_order_relaxed));
                        if (cRightEnd > 0 && cBottomEnd > 0 &&
                            winW >= cRightEnd && winW <= cRightEnd + 128 &&
                            winH >= cBottomEnd && winH <= cBottomEnd + 128)
                        {
                            const uint32_t curBufW = m_SurfaceBufferWidth.load(std::memory_order_relaxed);
                            const uint32_t curBufH = m_SurfaceBufferHeight.load(std::memory_order_relaxed);
                            if (static_cast<uint32_t>(winW) > curBufW)
                            {
                                m_SurfaceBufferWidth.store(static_cast<uint32_t>(winW), std::memory_order_relaxed);
                            }
                            if (static_cast<uint32_t>(winH) > curBufH)
                            {
                                m_SurfaceBufferHeight.store(static_cast<uint32_t>(winH), std::memory_order_relaxed);
                            }
                        }
                    }
                    if (info.presentationTimeUs > 0)
                    {
                        outLastPtsUs = static_cast<uint64_t>(info.presentationTimeUs);
                    }
                }
                else
                {
                    LOGW("AMediaCodec_releaseOutputBuffer failed (%d); marking surface/codec for recovery",
                         static_cast<int>(relSt));
                    m_SurfaceStale.store(true, std::memory_order_release);
                    outFatalError = true;
                    break;
                }
            }
            else if (outIdx == AMEDIACODEC_INFO_TRY_AGAIN_LATER)
            {
                break;
            }
            else if (outIdx == AMEDIACODEC_INFO_OUTPUT_FORMAT_CHANGED)
            {
                // The output format reports the aligned HardwareBuffer size (e.g. 1920x1080 -> 1920x1088,
                // 960x432 -> 960x448 on Qualcomm/MTK) plus the inclusive crop rect. Never overwrite
                // m_Width/m_Height (or every next frame looks like a resolution change); instead expose
                // the aligned buffer geometry & crop rect so Flutter's ImageReaderSurfaceProducer can
                // crop away the codec alignment padding and keep touch/cursor coordinates pixel-exact.
                AMediaFormat* outFmt = AMediaCodec_getOutputFormat(m_Codec);
                if (outFmt)
                {
                    int32_t fmtW = 0, fmtH = 0;
                    AMediaFormat_getInt32(outFmt, AMEDIAFORMAT_KEY_WIDTH, &fmtW);
                    AMediaFormat_getInt32(outFmt, AMEDIAFORMAT_KEY_HEIGHT, &fmtH);

                    int32_t cLeft = 0, cTop = 0, cRight = -1, cBottom = -1;
                    const bool hasCrop =
                        AMediaFormat_getInt32(outFmt, "crop-left", &cLeft) &&
                        AMediaFormat_getInt32(outFmt, "crop-top", &cTop) &&
                        AMediaFormat_getInt32(outFmt, "crop-right", &cRight) &&
                        AMediaFormat_getInt32(outFmt, "crop-bottom", &cBottom) &&
                        cRight >= cLeft && cBottom >= cTop;

                    const uint32_t streamW = m_Width.load(std::memory_order_relaxed);
                    const uint32_t streamH = m_Height.load(std::memory_order_relaxed);
                    const int32_t cropLeft = hasCrop ? std::max<int32_t>(0, cLeft) : 0;
                    const int32_t cropTop = hasCrop ? std::max<int32_t>(0, cTop) : 0;
                    const int32_t cropW = hasCrop
                        ? (cRight - cLeft + 1)
                        : (streamW > 0 ? static_cast<int32_t>(streamW) : fmtW);
                    const int32_t cropH = hasCrop
                        ? (cBottom - cTop + 1)
                        : (streamH > 0 ? static_cast<int32_t>(streamH) : fmtH);

                    int32_t bufW = std::max<int32_t>(fmtW, cropLeft + cropW);
                    int32_t bufH = std::max<int32_t>(fmtH, cropTop + cropH);
                    if (m_Window && cropW > 0 && cropH > 0)
                    {
                        const int32_t winW = ANativeWindow_getWidth(m_Window);
                        const int32_t winH = ANativeWindow_getHeight(m_Window);
                        if (winW >= cropLeft + cropW && winW <= cropLeft + cropW + 128 &&
                            winH >= cropTop + cropH && winH <= cropTop + cropH + 128)
                        {
                            bufW = std::max<int32_t>(bufW, winW);
                            bufH = std::max<int32_t>(bufH, winH);
                        }
                    }

                    if (bufW > 0 && bufH > 0 && cropW > 0 && cropH > 0)
                    {
                        m_SurfaceBufferWidth.store(static_cast<uint32_t>(bufW), std::memory_order_relaxed);
                        m_SurfaceBufferHeight.store(static_cast<uint32_t>(bufH), std::memory_order_relaxed);
                        m_CropLeft.store(static_cast<uint32_t>(cropLeft), std::memory_order_relaxed);
                        m_CropTop.store(static_cast<uint32_t>(cropTop), std::memory_order_relaxed);
                        m_CropWidth.store(static_cast<uint32_t>(cropW), std::memory_order_relaxed);
                        m_CropHeight.store(static_cast<uint32_t>(cropH), std::memory_order_relaxed);
                    }
                    m_NeedWindowGeometryRefresh = true;

                    LOGI("Output format: fmt=%dx%d buf=%dx%d crop=[%d,%d %dx%d] (stream %ux%u)",
                         fmtW, fmtH, bufW, bufH, cropLeft, cropTop, cropW, cropH, streamW, streamH);
                    AMediaFormat_delete(outFmt);
                }
            }
            else if (outIdx == AMEDIACODEC_INFO_OUTPUT_BUFFERS_CHANGED)
            {
                continue;
            }
            else
            {
                LOGW("AMediaCodec_dequeueOutputBuffer error (%zd); rebuilding codec", outIdx);
                outFatalError = true;
                break;
            }
        }
        return rendered;
    }

    uint32_t AndroidVideoDecoder::DrainPendingOutput(uint32_t& outDecodeTimeUs, uint64_t* outRenderedCaptureUs)
    {
        outDecodeTimeUs = 0;
        if (outRenderedCaptureUs) *outRenderedCaptureUs = 0;
        std::lock_guard<std::mutex> lock(m_Mutex);
        if (!m_Codec || m_InFlightFrames.load(std::memory_order_relaxed) <= 0) return 0;

        uint64_t t0 = MobileTransport::NowMicros();
        bool fatalError = false;
        uint64_t lastPtsUs = 0;
        uint32_t rendered = DrainOutputsLocked(0, fatalError, lastPtsUs);
        if (outRenderedCaptureUs && lastPtsUs > 0) *outRenderedCaptureUs = lastPtsUs;
        if (fatalError)
        {
            DestroyCodecLocked();
            m_WaitForKeyFrame.store(true, std::memory_order_relaxed);
            return rendered;
        }
        if (rendered > 0)
        {
            m_ConsecutiveNoOutput = 0;
            m_FlushAttempts = 0;
            outDecodeTimeUs = static_cast<uint32_t>(MobileTransport::NowMicros() - t0);
        }
        return rendered;
    }

    uint32_t AndroidVideoDecoder::DecodeAndRender(
        const AssembledVideoFrame& frame,
        uint32_t& outDecodeTimeUs,
        bool hasBacklog,
        uint64_t* outRenderedCaptureUs)
    {
        outDecodeTimeUs = 0;
        if (outRenderedCaptureUs) *outRenderedCaptureUs = 0;
        if (frame.payload.empty()) return 0;

        std::lock_guard<std::mutex> lock(m_Mutex);
        if (!EnsureConfiguredLocked(frame.codecId, frame.width, frame.height, frame.payload.size()))
        {
            return 0;
        }

        if (m_WaitForKeyFrame.load(std::memory_order_relaxed))
        {
            if (!frame.isKeyFrame) return 0;
            m_WaitForKeyFrame.store(false, std::memory_order_relaxed);
        }

        uint64_t t0 = MobileTransport::NowMicros();
        bool fatalError = false;
        uint64_t lastPtsUs = 0;

        // Drain any ready output surfaces BEFORE dequeuing an input buffer so the
        // hardware codec never stalls on a full output ring and silently drops a P-frame.
        uint32_t rendered = DrainOutputsLocked(0, fatalError, lastPtsUs);
        if (fatalError)
        {
            if (outRenderedCaptureUs && lastPtsUs > 0) *outRenderedCaptureUs = lastPtsUs;
            DestroyCodecLocked();
            m_WaitForKeyFrame.store(true, std::memory_order_relaxed);
            return rendered;
        }

        ssize_t inIdx = AMediaCodec_dequeueInputBuffer(m_Codec, 8000);
        if (inIdx < 0 && inIdx != AMEDIACODEC_INFO_TRY_AGAIN_LATER)
        {
            if (outRenderedCaptureUs && lastPtsUs > 0) *outRenderedCaptureUs = lastPtsUs;
            LOGW("AMediaCodec_dequeueInputBuffer fatal error (%zd); rebuilding codec", inIdx);
            DestroyCodecLocked();
            m_WaitForKeyFrame.store(true, std::memory_order_relaxed);
            return rendered;
        }
        if (inIdx < 0)
        {
            rendered += DrainOutputsLocked(2000, fatalError, lastPtsUs);
            if (fatalError)
            {
                if (outRenderedCaptureUs && lastPtsUs > 0) *outRenderedCaptureUs = lastPtsUs;
                DestroyCodecLocked();
                m_WaitForKeyFrame.store(true, std::memory_order_relaxed);
                return rendered;
            }
            inIdx = AMediaCodec_dequeueInputBuffer(m_Codec, 4000);
            if (inIdx < 0)
            {
                if (outRenderedCaptureUs && lastPtsUs > 0) *outRenderedCaptureUs = lastPtsUs;
                if (inIdx != AMEDIACODEC_INFO_TRY_AGAIN_LATER)
                {
                    LOGW("AMediaCodec_dequeueInputBuffer retry error (%zd); rebuilding codec", inIdx);
                    DestroyCodecLocked();
                }
                else if (++m_ConsecutiveNoOutput >= 6)
                {
                    LOGW("AMediaCodec input ring wedged (%u consecutive); rebuilding codec", m_ConsecutiveNoOutput);
                    DestroyCodecLocked();
                }
                m_WaitForKeyFrame.store(true, std::memory_order_relaxed);
                return rendered;
            }
        }

        size_t inCap = 0;
        uint8_t* inBuf = AMediaCodec_getInputBuffer(m_Codec, static_cast<size_t>(inIdx), &inCap);
        if (!inBuf || frame.payload.size() > inCap)
        {
            if (outRenderedCaptureUs && lastPtsUs > 0) *outRenderedCaptureUs = lastPtsUs;
            AMediaCodec_queueInputBuffer(m_Codec, static_cast<size_t>(inIdx), 0, 0, 0, 0);
            if (m_ConfiguredMaxInput > 0 && frame.payload.size() > m_ConfiguredMaxInput && frame.payload.size() <= (16 * 1024 * 1024))
            {
                LOGW("AMediaCodec input buffer too small (%zu > %zu); rebuilding codec with larger max-input-size",
                     frame.payload.size(), inCap);
                DestroyCodecLocked();
            }
            else
            {
                LOGW("AMediaCodec dropping oversized frame (%zu > %zu, configuredMax=%zu) without thrashing codec",
                     frame.payload.size(), inCap, m_ConfiguredMaxInput);
            }
            m_WaitForKeyFrame.store(true, std::memory_order_relaxed);
            return rendered;
        }

        std::memcpy(inBuf, frame.payload.data(), frame.payload.size());
        uint32_t flags = frame.isKeyFrame ? 1u : 0u; // BUFFER_FLAG_KEY_FRAME
        int64_t ptsUs = static_cast<int64_t>(frame.captureTimeUs > 0 ? frame.captureTimeUs : 0);
        media_status_t qSt = AMediaCodec_queueInputBuffer(
            m_Codec,
            static_cast<size_t>(inIdx),
            0,
            frame.payload.size(),
            ptsUs,
            flags);
        if (qSt != AMEDIA_OK)
        {
            if (outRenderedCaptureUs && lastPtsUs > 0) *outRenderedCaptureUs = lastPtsUs;
            LOGW("AMediaCodec_queueInputBuffer failed (%d); rebuilding codec", static_cast<int>(qSt));
            DestroyCodecLocked();
            m_WaitForKeyFrame.store(true, std::memory_order_relaxed);
            return rendered;
        }
        m_InFlightFrames.fetch_add(1, std::memory_order_relaxed);

        rendered += DrainOutputsLocked(hasBacklog ? 0 : 4000, fatalError, lastPtsUs);
        if (outRenderedCaptureUs && lastPtsUs > 0) *outRenderedCaptureUs = lastPtsUs;
        if (fatalError)
        {
            DestroyCodecLocked();
            m_WaitForKeyFrame.store(true, std::memory_order_relaxed);
            return rendered;
        }

        if (rendered > 0)
        {
            m_ConsecutiveNoOutput = 0;
            m_FlushAttempts = 0;
            outDecodeTimeUs = static_cast<uint32_t>(MobileTransport::NowMicros() - t0);
        }
        else
        {
            m_ConsecutiveNoOutput++;
            if (m_ConsecutiveNoOutput >= 8)
            {
                if (m_FlushAttempts < 1 && AMediaCodec_flush(m_Codec) == AMEDIA_OK)
                {
                    m_FlushAttempts++;
                    m_ConsecutiveNoOutput = 0;
                    m_InFlightFrames.store(0, std::memory_order_relaxed);
                    m_WaitForKeyFrame.store(true, std::memory_order_relaxed);
                    LOGW("AMediaCodec produced no output for 8 frames; flushed and requesting IDR");
                }
                else
                {
                    LOGW("AMediaCodec still produced no output after flush; rebuilding codec");
                    m_ForceStandardMode = true;
                    DestroyCodecLocked();
                    m_WaitForKeyFrame.store(true, std::memory_order_relaxed);
                }
            }
        }
        return rendered;
    }
}
