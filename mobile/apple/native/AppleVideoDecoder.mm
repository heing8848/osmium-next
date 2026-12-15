#include "AppleVideoDecoder.h"
#include "AppleSurfaceRegistry.h"
#include "MobileTransport.h"
#include "OsmiumProtocol.h"
#include "PlatformLog.h"

#include <TargetConditionals.h>
#include <algorithm>
#include <cstring>

#define LOGI(...) OSMIUM_LOGI("OsmiumAppleDec", __VA_ARGS__)
#define LOGW(...) OSMIUM_LOGW("OsmiumAppleDec", __VA_ARGS__)
#define LOGE(...) OSMIUM_LOGE("OsmiumAppleDec", __VA_ARGS__)

namespace osmium::mobile
{
    namespace
    {
        struct NalSlice
        {
            const uint8_t* data = nullptr;
            size_t size = 0;
        };

        void SplitAnnexBNals(const uint8_t* buf, size_t len, std::vector<NalSlice>& outNals)
        {
            outNals.clear();
            if (!buf || len < 4) return;

            auto findStartCode = [&](size_t from, size_t& outPrefixLen) -> size_t
            {
                for (size_t i = from; i + 3 <= len; ++i)
                {
                    if (buf[i] == 0 && buf[i + 1] == 0)
                    {
                        if (buf[i + 2] == 1)
                        {
                            outPrefixLen = 3;
                            return i;
                        }
                        if (i + 3 < len && buf[i + 2] == 0 && buf[i + 3] == 1)
                        {
                            outPrefixLen = 4;
                            return i;
                        }
                    }
                }
                return len;
            };

            size_t prefixLen = 0;
            size_t pos = findStartCode(0, prefixLen);
            while (pos < len)
            {
                const size_t nalStart = pos + prefixLen;
                size_t nextPrefix = 0;
                const size_t nextPos = findStartCode(nalStart, nextPrefix);
                if (nextPos > nalStart)
                {
                    outNals.push_back(NalSlice{buf + nalStart, nextPos - nalStart});
                }
                pos = nextPos;
                prefixLen = nextPrefix;
            }
        }
    }

    AppleVideoDecoder::~AppleVideoDecoder()
    {
        Release();
    }

    void AppleVideoDecoder::SetSurfaceHandle(int64_t surfaceHandleId)
    {
        std::lock_guard<std::mutex> lock(m_Mutex);
        const int64_t prev = m_SurfaceHandleId.load(std::memory_order_acquire);
        if (prev == surfaceHandleId && !m_SurfaceStale.load(std::memory_order_acquire))
        {
            return;
        }
        m_SurfaceHandleId.store(surfaceHandleId, std::memory_order_release);
        m_SurfaceStale.store(false, std::memory_order_release);
        if (surfaceHandleId <= 0)
        {
            DestroySessionLocked();
        }
        m_WaitForKeyFrame.store(true, std::memory_order_relaxed);
    }

    void AppleVideoDecoder::Release()
    {
        std::lock_guard<std::mutex> lock(m_Mutex);
        DestroySessionLocked();
        m_SurfaceHandleId.store(0, std::memory_order_release);
        m_Vps.clear();
        m_Sps.clear();
        m_Pps.clear();
    }

    void AppleVideoDecoder::DestroySessionLocked()
    {
        if (m_Session)
        {
            VTDecompressionSessionWaitForAsynchronousFrames(m_Session);
            VTDecompressionSessionInvalidate(m_Session);
            CFRelease(m_Session);
            m_Session = nullptr;
        }
        if (m_FormatDesc)
        {
            CFRelease(m_FormatDesc);
            m_FormatDesc = nullptr;
        }
        m_CodecId.store(0, std::memory_order_relaxed);
    }

    void AppleVideoDecoder::RecoverCodec(bool hardRebuild)
    {
        std::lock_guard<std::mutex> lock(m_Mutex);
        m_WaitForKeyFrame.store(true, std::memory_order_relaxed);
        if (hardRebuild)
        {
            DestroySessionLocked();
            m_Vps.clear();
            m_Sps.clear();
            m_Pps.clear();
        }
    }

    void AppleVideoDecoder::DecompressionCallback(
        void* decompressionOutputRefCon,
        void* sourceFrameRefCon,
        OSStatus status,
        VTDecodeInfoFlags infoFlags,
        CVImageBufferRef imageBuffer,
        CMTime presentationTimeStamp,
        CMTime /*presentationDuration*/)
    {
        if (status != noErr || !imageBuffer || (infoFlags & kVTDecodeInfo_FrameDropped) != 0)
        {
            return;
        }
        auto* frameCtx = static_cast<FrameCallbackContext*>(sourceFrameRefCon);
        auto* self = frameCtx ? frameCtx->self : static_cast<AppleVideoDecoder*>(decompressionOutputRefCon);
        if (!self) return;

        const int64_t handleId = self->m_SurfaceHandleId.load(std::memory_order_acquire);
        if (handleId <= 0) return;

        const size_t pbW = CVPixelBufferGetWidth(imageBuffer);
        const size_t pbH = CVPixelBufferGetHeight(imageBuffer);
        if (pbW > 0 && pbH > 0)
        {
            self->m_SurfaceBufferWidth.store(static_cast<uint32_t>(pbW), std::memory_order_relaxed);
            self->m_SurfaceBufferHeight.store(static_cast<uint32_t>(pbH), std::memory_order_relaxed);
        }

        if (OsmiumApple_DeliverPixelBuffer(handleId, imageBuffer) != 0)
        {
            if (frameCtx)
            {
                frameCtx->rendered++;
                if (CMTIME_IS_NUMERIC(presentationTimeStamp) && presentationTimeStamp.value > 0)
                {
                    frameCtx->lastPtsUs = static_cast<uint64_t>(presentationTimeStamp.value);
                }
            }
        }
        else
        {
            self->m_SurfaceStale.store(true, std::memory_order_release);
        }
    }

    bool AppleVideoDecoder::EnsureSessionLocked(
        uint8_t codecId,
        uint16_t width,
        uint16_t height,
        bool paramSetsChanged)
    {
        const bool isHevc = (static_cast<proto::VideoCodecId>(codecId) == proto::VideoCodecId::HEVC);
        if (isHevc)
        {
            if (m_Vps.empty() || m_Sps.empty() || m_Pps.empty()) return false;
        }
        else
        {
            if (m_Sps.empty() || m_Pps.empty()) return false;
        }

        if (m_Session &&
            m_FormatDesc &&
            !paramSetsChanged &&
            m_CodecId.load(std::memory_order_relaxed) == codecId &&
            m_Width.load(std::memory_order_relaxed) == width &&
            m_Height.load(std::memory_order_relaxed) == height)
        {
            return true;
        }

        CMVideoFormatDescriptionRef newDesc = nullptr;
        OSStatus st = noErr;
        if (isHevc)
        {
            const uint8_t* const ptrs[3] = {m_Vps.data(), m_Sps.data(), m_Pps.data()};
            const size_t sizes[3] = {m_Vps.size(), m_Sps.size(), m_Pps.size()};
            st = CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                kCFAllocatorDefault,
                3,
                ptrs,
                sizes,
                4,
                nullptr,
                &newDesc);
        }
        else
        {
            const uint8_t* const ptrs[2] = {m_Sps.data(), m_Pps.data()};
            const size_t sizes[2] = {m_Sps.size(), m_Pps.size()};
            st = CMVideoFormatDescriptionCreateFromH264ParameterSets(
                kCFAllocatorDefault,
                2,
                ptrs,
                sizes,
                4,
                &newDesc);
        }

        if (st != noErr || !newDesc)
        {
            LOGE("CMVideoFormatDescription create failed (hevc=%d, st=%d)", isHevc ? 1 : 0, static_cast<int>(st));
            return false;
        }

        // Reuse existing VTDecompressionSession if VideoToolbox accepts the new format directly.
        if (m_Session && VTDecompressionSessionCanAcceptFormatDescription(m_Session, newDesc))
        {
            if (m_FormatDesc) CFRelease(m_FormatDesc);
            m_FormatDesc = newDesc;
            m_CodecId.store(codecId, std::memory_order_relaxed);
            m_Width.store(width, std::memory_order_relaxed);
            m_Height.store(height, std::memory_order_relaxed);
            m_SurfaceBufferWidth.store(width, std::memory_order_relaxed);
            m_SurfaceBufferHeight.store(height, std::memory_order_relaxed);
            return true;
        }

        DestroySessionLocked();
        m_FormatDesc = newDesc;

        CFMutableDictionaryRef dstAttrs = CFDictionaryCreateMutable(
            kCFAllocatorDefault,
            4,
            &kCFTypeDictionaryKeyCallBacks,
            &kCFTypeDictionaryValueCallBacks);
        const int32_t pixelFmt = kCVPixelFormatType_32BGRA;
        CFNumberRef pixNum = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt32Type, &pixelFmt);
        CFDictionarySetValue(dstAttrs, kCVPixelBufferPixelFormatTypeKey, pixNum);
        CFRelease(pixNum);

        CFMutableDictionaryRef ioSurfProps = CFDictionaryCreateMutable(
            kCFAllocatorDefault,
            0,
            &kCFTypeDictionaryKeyCallBacks,
            &kCFTypeDictionaryValueCallBacks);
        CFDictionarySetValue(dstAttrs, kCVPixelBufferIOSurfacePropertiesKey, ioSurfProps);
        CFRelease(ioSurfProps);
        CFDictionarySetValue(dstAttrs, kCVPixelBufferMetalCompatibilityKey, kCFBooleanTrue);

        CFMutableDictionaryRef decoderSpec = CFDictionaryCreateMutable(
            kCFAllocatorDefault,
            2,
            &kCFTypeDictionaryKeyCallBacks,
            &kCFTypeDictionaryValueCallBacks);
#if !TARGET_OS_IPHONE
        CFDictionarySetValue(
            decoderSpec,
            kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder,
            kCFBooleanTrue);
#endif

        VTDecompressionOutputCallbackRecord cb{};
        cb.decompressionOutputCallback = &AppleVideoDecoder::DecompressionCallback;
        cb.decompressionOutputRefCon = this;

        st = VTDecompressionSessionCreate(
            kCFAllocatorDefault,
            m_FormatDesc,
            decoderSpec,
            dstAttrs,
            &cb,
            &m_Session);

        CFRelease(decoderSpec);
        CFRelease(dstAttrs);

        if (st != noErr || !m_Session)
        {
            LOGE("VTDecompressionSessionCreate failed (hevc=%d, %ux%u, st=%d)",
                 isHevc ? 1 : 0, width, height, static_cast<int>(st));
            DestroySessionLocked();
            return false;
        }

        VTSessionSetProperty(m_Session, kVTDecompressionPropertyKey_RealTime, kCFBooleanTrue);
        m_CodecId.store(codecId, std::memory_order_relaxed);
        m_Width.store(width, std::memory_order_relaxed);
        m_Height.store(height, std::memory_order_relaxed);
        m_SurfaceBufferWidth.store(width, std::memory_order_relaxed);
        m_SurfaceBufferHeight.store(height, std::memory_order_relaxed);
        LOGI("VideoToolbox session ready (%s %ux%u)", isHevc ? "HEVC" : "H264", width, height);
        return true;
    }

    uint32_t AppleVideoDecoder::DrainPendingOutput(
        uint32_t& outDecodeTimeUs,
        uint64_t* outRenderedCaptureUs)
    {
        outDecodeTimeUs = 0;
        if (outRenderedCaptureUs) *outRenderedCaptureUs = 0;
        return 0;
    }

    uint32_t AppleVideoDecoder::DecodeAndRender(
        const AssembledVideoFrame& frame,
        uint32_t& outDecodeTimeUs,
        bool /*hasBacklog*/,
        uint64_t* outRenderedCaptureUs)
    {
        outDecodeTimeUs = 0;
        if (outRenderedCaptureUs) *outRenderedCaptureUs = 0;
        if (frame.payload.empty()) return 0;

        std::lock_guard<std::mutex> lock(m_Mutex);
        if (m_SurfaceHandleId.load(std::memory_order_acquire) <= 0) return 0;

        const bool isHevc = (static_cast<proto::VideoCodecId>(frame.codecId) == proto::VideoCodecId::HEVC);
        if (static_cast<proto::VideoCodecId>(frame.codecId) == proto::VideoCodecId::AV1)
        {
            // VideoToolbox AV1 decode requires A17/M3+; Osmium mobile negotiates H.264/HEVC.
            return 0;
        }

        std::vector<NalSlice> nals;
        SplitAnnexBNals(frame.payload.data(), frame.payload.size(), nals);
        if (nals.empty()) return 0;

        bool paramSetsChanged = false;
        std::vector<uint8_t> avccBuf;
        avccBuf.reserve(frame.payload.size() + nals.size() * 4);

        for (const auto& nal : nals)
        {
            if (nal.size == 0) continue;
            if (isHevc)
            {
                const uint8_t nalType = (nal.data[0] >> 1) & 0x3F;
                if (nalType == 32)
                {
                    if (m_Vps.size() != nal.size || std::memcmp(m_Vps.data(), nal.data, nal.size) != 0)
                    {
                        m_Vps.assign(nal.data, nal.data + nal.size);
                        paramSetsChanged = true;
                    }
                    continue;
                }
                if (nalType == 33)
                {
                    if (m_Sps.size() != nal.size || std::memcmp(m_Sps.data(), nal.data, nal.size) != 0)
                    {
                        m_Sps.assign(nal.data, nal.data + nal.size);
                        paramSetsChanged = true;
                    }
                    continue;
                }
                if (nalType == 34)
                {
                    if (m_Pps.size() != nal.size || std::memcmp(m_Pps.data(), nal.data, nal.size) != 0)
                    {
                        m_Pps.assign(nal.data, nal.data + nal.size);
                        paramSetsChanged = true;
                    }
                    continue;
                }
                if (nalType == 35 || nalType == 39 || nalType == 40) continue; // AUD/SEI
            }
            else
            {
                const uint8_t nalType = nal.data[0] & 0x1F;
                if (nalType == 7)
                {
                    if (m_Sps.size() != nal.size || std::memcmp(m_Sps.data(), nal.data, nal.size) != 0)
                    {
                        m_Sps.assign(nal.data, nal.data + nal.size);
                        paramSetsChanged = true;
                    }
                    continue;
                }
                if (nalType == 8)
                {
                    if (m_Pps.size() != nal.size || std::memcmp(m_Pps.data(), nal.data, nal.size) != 0)
                    {
                        m_Pps.assign(nal.data, nal.data + nal.size);
                        paramSetsChanged = true;
                    }
                    continue;
                }
                if (nalType == 6 || nalType == 9) continue; // SEI/AUD
            }

            const uint32_t n = static_cast<uint32_t>(nal.size);
            avccBuf.push_back(static_cast<uint8_t>((n >> 24) & 0xFF));
            avccBuf.push_back(static_cast<uint8_t>((n >> 16) & 0xFF));
            avccBuf.push_back(static_cast<uint8_t>((n >> 8) & 0xFF));
            avccBuf.push_back(static_cast<uint8_t>(n & 0xFF));
            avccBuf.insert(avccBuf.end(), nal.data, nal.data + nal.size);
        }

        if (avccBuf.empty()) return 0;

        if (!EnsureSessionLocked(frame.codecId, frame.width, frame.height, paramSetsChanged))
        {
            return 0;
        }

        if (m_WaitForKeyFrame.load(std::memory_order_relaxed))
        {
            if (!frame.isKeyFrame) return 0;
            m_WaitForKeyFrame.store(false, std::memory_order_relaxed);
        }

        const uint64_t t0 = MobileTransport::NowMicros();

        CMBlockBufferRef blockBuf = nullptr;
        OSStatus st = CMBlockBufferCreateWithMemoryBlock(
            kCFAllocatorDefault,
            nullptr,
            avccBuf.size(),
            kCFAllocatorDefault,
            nullptr,
            0,
            avccBuf.size(),
            0,
            &blockBuf);
        if (st != noErr || !blockBuf) return 0;

        st = CMBlockBufferReplaceDataBytes(avccBuf.data(), blockBuf, 0, avccBuf.size());
        if (st != noErr)
        {
            CFRelease(blockBuf);
            return 0;
        }

        CMSampleTimingInfo timing{};
        timing.duration = kCMTimeInvalid;
        timing.decodeTimeStamp = kCMTimeInvalid;
        timing.presentationTimeStamp = frame.captureTimeUs > 0
            ? CMTimeMake(static_cast<int64_t>(frame.captureTimeUs), 1000000)
            : kCMTimeInvalid;

        const size_t sampleSize = avccBuf.size();
        CMSampleBufferRef sampleBuf = nullptr;
        st = CMSampleBufferCreateReady(
            kCFAllocatorDefault,
            blockBuf,
            m_FormatDesc,
            1,
            1,
            &timing,
            1,
            &sampleSize,
            &sampleBuf);
        CFRelease(blockBuf);
        if (st != noErr || !sampleBuf) return 0;

        FrameCallbackContext frameCtx{};
        frameCtx.self = this;
        VTDecodeInfoFlags outFlags = 0;
        // Synchronous decode delivers CVPixelBuffer immediately with zero extra reorder latency.
        st = VTDecompressionSessionDecodeFrame(m_Session, sampleBuf, 0, &frameCtx, &outFlags);
        CFRelease(sampleBuf);

        if (st != noErr)
        {
            LOGW("VTDecompressionSessionDecodeFrame failed (%d); resetting to next IDR", static_cast<int>(st));
            if (st == kVTInvalidSessionErr || st == kVTVideoDecoderMalfunctionErr)
            {
                DestroySessionLocked();
            }
            m_WaitForKeyFrame.store(true, std::memory_order_relaxed);
            return frameCtx.rendered;
        }

        if (frameCtx.rendered > 0)
        {
            outDecodeTimeUs = static_cast<uint32_t>(MobileTransport::NowMicros() - t0);
            if (outRenderedCaptureUs)
            {
                *outRenderedCaptureUs = frameCtx.lastPtsUs > 0 ? frameCtx.lastPtsUs : frame.captureTimeUs;
            }
        }
        return frameCtx.rendered;
    }
}
