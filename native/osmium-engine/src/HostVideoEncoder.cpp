#include "HostVideoEncoder.h"
#include "GpuAdapterHelper.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstring>
#include <d3d11_4.h>
#include <dxgi.h>
#include <mutex>
#include <unordered_map>

extern "C" {
#include <libavutil/hwcontext.h>
#include <libavutil/hwcontext_d3d11va.h>
}

namespace osmium
{
    namespace
    {
        struct WorkingEncoderEntry
        {
            std::string ffmpegName;
            std::string gpuId;
        };

        std::mutex g_WorkingEncoderCacheMutex;
        std::unordered_map<std::string, WorkingEncoderEntry> g_WorkingEncoderCache;

        std::string MakeEncoderCacheKey(
            int codecPref,
            int encoderPref,
            bool enableHdr,
            bool enableYuv444,
            const std::string& preferredGpuId,
            bool hasCaptureLuid,
            LUID captureLuid)
        {
            char buf[160];
            snprintf(buf, sizeof(buf), "%d|%d|%d|%d|%s|%d|%08x:%08x",
                     codecPref,
                     encoderPref,
                     enableHdr ? 1 : 0,
                     enableYuv444 ? 1 : 0,
                     preferredGpuId.c_str(),
                     hasCaptureLuid ? 1 : 0,
                     static_cast<uint32_t>(captureLuid.HighPart),
                     captureLuid.LowPart);
            return std::string(buf);
        }

        AVBufferRef* WrapD3D11Device(ID3D11Device* device)
        {
            if (!device) return nullptr;
            ID3D11Multithread* multithread = nullptr;
            ID3D11DeviceContext* immediate = nullptr;
            device->GetImmediateContext(&immediate);
            if (!immediate) return nullptr;
            const HRESULT threadingSupport = immediate->QueryInterface(IID_PPV_ARGS(&multithread));
            immediate->Release();
            if (FAILED(threadingSupport) || !multithread) return nullptr;
            multithread->SetMultithreadProtected(TRUE);
            multithread->Release();

            AVBufferRef* deviceRef = av_hwdevice_ctx_alloc(AV_HWDEVICE_TYPE_D3D11VA);
            if (!deviceRef) return nullptr;
            auto* deviceCtx = reinterpret_cast<AVHWDeviceContext*>(deviceRef->data);
            auto* d3d = static_cast<AVD3D11VADeviceContext*>(deviceCtx->hwctx);
            device->AddRef();
            d3d->device = device;
            if (av_hwdevice_ctx_init(deviceRef) < 0)
            {
                av_buffer_unref(&deviceRef);
                return nullptr;
            }
            return deviceRef;
        }

        AVBufferRef* CreateD3D11Nv12Frames(ID3D11Device* device, int width, int height)
        {
            AVBufferRef* deviceRef = WrapD3D11Device(device);
            if (!deviceRef) return nullptr;
            AVBufferRef* frames = av_hwframe_ctx_alloc(deviceRef);
            av_buffer_unref(&deviceRef);
            if (!frames) return nullptr;

            auto* ctx = reinterpret_cast<AVHWFramesContext*>(frames->data);
            ctx->format = AV_PIX_FMT_D3D11;
            ctx->sw_format = AV_PIX_FMT_NV12;
            ctx->width = width;
            ctx->height = height;
            if (av_hwframe_ctx_init(frames) < 0) av_buffer_unref(&frames);
            return frames;
        }

        AVBufferRef* CreateDerivedEncoderDevice(ID3D11Device* d3dDevice, AVHWDeviceType targetType)
        {
            AVBufferRef* d3dRef = WrapD3D11Device(d3dDevice);
            if (!d3dRef) return nullptr;

            AVBufferRef* derived = nullptr;
            if (av_hwdevice_ctx_create_derived(&derived, targetType, d3dRef, 0) >= 0 && derived)
            {
                av_buffer_unref(&d3dRef);
                return derived;
            }
            if (targetType == AV_HWDEVICE_TYPE_AMF)
            {
                // FFmpeg AMF encoder can also derive internally from an AV_HWDEVICE_TYPE_D3D11VA device.
                return d3dRef;
            }
            av_buffer_unref(&d3dRef);
            return nullptr;
        }

        struct Bt2020Lut
        {
            std::array<int32_t, 1024> yr{}, yg{}, yb{};
            std::array<int32_t, 1024> ur{}, ug{}, ub{};
            std::array<int32_t, 1024> vr{}, vg{}, vb{};
        };

        const Bt2020Lut& GetBt2020Lut()
        {
            static Bt2020Lut lut;
            static std::once_flag once;
            std::call_once(once, []()
            {
                constexpr double scaleQ16 = 65536.0;
                constexpr double yScale = (876.0 / 1023.0) * scaleQ16;
                constexpr double cbScale = (896.0 / (1023.0 * 1.8814)) * scaleQ16;
                constexpr double crScale = (896.0 / (1023.0 * 1.4746)) * scaleQ16;
                for (int i = 0; i < 1024; ++i)
                {
                    double v = static_cast<double>(i);
                    lut.yr[i] = static_cast<int32_t>(std::llround(v * 0.2627 * yScale));
                    lut.yg[i] = static_cast<int32_t>(std::llround(v * 0.6780 * yScale));
                    lut.yb[i] = static_cast<int32_t>(std::llround(v * 0.0593 * yScale));

                    lut.ur[i] = static_cast<int32_t>(std::llround(v * -0.2627 * cbScale));
                    lut.ug[i] = static_cast<int32_t>(std::llround(v * -0.6780 * cbScale));
                    lut.ub[i] = static_cast<int32_t>(std::llround(v * 0.9407 * cbScale));

                    lut.vr[i] = static_cast<int32_t>(std::llround(v * 0.7373 * crScale));
                    lut.vg[i] = static_cast<int32_t>(std::llround(v * -0.6780 * crScale));
                    lut.vb[i] = static_cast<int32_t>(std::llround(v * -0.0593 * crScale));
                }
            });
            return lut;
        }

        // Scans an Annex-B bitstream and extracts H.264 (SPS/PPS) or HEVC (VPS/SPS/PPS)
        // parameter-set NAL units so every IDR keyframe sent to Android/PC decoders is
        // guaranteed to carry inline codec configuration headers.
        bool ExtractAnnexBParamSets(
            proto::VideoCodecId codecId,
            const uint8_t* data,
            size_t len,
            std::vector<uint8_t>& outParamSets)
        {
            if (!data || len < 5) return false;
            if (codecId != proto::VideoCodecId::H264 && codecId != proto::VideoCodecId::HEVC) return false;

            auto findStartCode = [&](size_t from, size_t& scLen) -> size_t
            {
                for (size_t i = from; i + 3 < len; ++i)
                {
                    if (data[i] == 0 && data[i + 1] == 0)
                    {
                        if (data[i + 2] == 1)
                        {
                            scLen = 3;
                            return i;
                        }
                        if (i + 3 < len && data[i + 2] == 0 && data[i + 3] == 1)
                        {
                            scLen = 4;
                            return i;
                        }
                    }
                }
                scLen = 0;
                return len;
            };

            std::vector<uint8_t> collected;
            bool hasSps = false;
            bool hasPps = false;
            size_t scLen = 0;
            size_t pos = findStartCode(0, scLen);
            while (pos < len)
            {
                const size_t nalStart = pos + scLen;
                size_t nextScLen = 0;
                const size_t nextPos = findStartCode(nalStart, nextScLen);
                if (nalStart < nextPos)
                {
                    bool isParam = false;
                    if (codecId == proto::VideoCodecId::H264)
                    {
                        const uint8_t nalType = data[nalStart] & 0x1FU;
                        if (nalType == 7)
                        {
                            isParam = true;
                            hasSps = true;
                        }
                        else if (nalType == 8)
                        {
                            isParam = true;
                            hasPps = true;
                        }
                    }
                    else if (codecId == proto::VideoCodecId::HEVC)
                    {
                        const uint8_t nalType = (data[nalStart] >> 1) & 0x3FU;
                        if (nalType == 32) { isParam = true; }
                        else if (nalType == 33)
                        {
                            isParam = true;
                            hasSps = true;
                        }
                        else if (nalType == 34)
                        {
                            isParam = true;
                            hasPps = true;
                        }
                    }
                    if (isParam)
                    {
                        collected.insert(collected.end(), data + pos, data + nextPos);
                    }
                }
                pos = nextPos;
                scLen = nextScLen;
            }

            if (hasSps && hasPps && !collected.empty())
            {
                outParamSets = std::move(collected);
                return true;
            }
            return false;
        }
    }

    int HostVideoEncoder::ComputeVbvBufferBits(int bitrateKbps, int fps, bool isWanRoute)
    {
        const int64_t bps = static_cast<int64_t>(std::clamp(bitrateKbps, 250, 500000)) * 1000LL;
        const int safeFps = std::max(1, fps);
        if (isWanRoute)
        {
            // Keep WAN/Tailscale VBV compact at low DERP bitrates (12 KB floor at 350-600 kbps)
            // while allowing up to 300 KB (2.4 Mbits) on fast 15-60 Mbps Tailscale/P2P links so
            // high-motion 3D scenes don't crush QP or stutter on VBV starvation.
            const int64_t minFramesVbv = (bps * 3LL) / safeFps;
            const int64_t windowVbv = (bps * 80LL) / 1000LL;
            return static_cast<int>(std::clamp<int64_t>(
                std::max<int64_t>(minFramesVbv, windowVbv), 96000LL, 2400000LL));
        }

        // LAN links tolerate larger bursts, but capping at 4 Mbits (500 KB) still prevents
        // 2 MB NVENC VBR keyframe spikes from flooding Wi-Fi AP queues.
        const int64_t minFramesVbv = (bps * 4LL) / safeFps;
        const int64_t windowVbv = bps / 10LL;
        return static_cast<int>(std::clamp<int64_t>(
            std::max<int64_t>(minFramesVbv, windowVbv), 320000LL, 4000000LL));
    }

    AnnexBFrameInfo HostVideoEncoder::InspectAnnexBFrame(
        proto::VideoCodecId codecId,
        const uint8_t* data,
        size_t len)
    {
        AnnexBFrameInfo info{};
        if (!data || len < 5) return info;
        if (codecId != proto::VideoCodecId::H264 && codecId != proto::VideoCodecId::HEVC) return info;

        auto findStartCode = [&](size_t from, size_t& scLen) -> size_t
        {
            for (size_t i = from; i + 3 < len; ++i)
            {
                if (data[i] == 0 && data[i + 1] == 0)
                {
                    if (data[i + 2] == 1)
                    {
                        scLen = 3;
                        return i;
                    }
                    if (i + 3 < len && data[i + 2] == 0 && data[i + 3] == 1)
                    {
                        scLen = 4;
                        return i;
                    }
                }
            }
            scLen = 0;
            return len;
        };

        bool hasSps = false;
        bool hasPps = false;
        size_t scLen = 0;
        size_t pos = findStartCode(0, scLen);
        while (pos < len)
        {
            const size_t nalStart = pos + scLen;
            size_t nextScLen = 0;
            const size_t nextPos = findStartCode(nalStart, nextScLen);
            if (nalStart < nextPos)
            {
                if (codecId == proto::VideoCodecId::H264)
                {
                    const uint8_t nalType = data[nalStart] & 0x1FU;
                    if (nalType == 5) info.hasIdr = true;
                    else if (nalType == 7) hasSps = true;
                    else if (nalType == 8) hasPps = true;
                }
                else if (codecId == proto::VideoCodecId::HEVC)
                {
                    const uint8_t nalType = (data[nalStart] >> 1) & 0x3FU;
                    if (nalType == 19 || nalType == 20) info.hasIdr = true;
                    else if ((nalType >= 16 && nalType <= 18) || nalType == 21) info.hasCraOrBla = true;
                    else if (nalType == 33) hasSps = true;
                    else if (nalType == 34) hasPps = true;
                }
            }
            pos = nextPos;
            scLen = nextScLen;
        }

        info.hasParamSets = hasSps && hasPps;
        return info;
    }

    HostVideoEncoder::~HostVideoEncoder()
    {
        Shutdown();
    }

    void HostVideoEncoder::ExcludeEncoderForSession(const std::string& ffmpegName)
    {
        if (ffmpegName.empty()) return;
        if (std::find(m_ExcludedEncoders.begin(), m_ExcludedEncoders.end(), ffmpegName) == m_ExcludedEncoders.end())
        {
            m_ExcludedEncoders.push_back(ffmpegName);
        }
        // Invalidate process-wide cache entries referencing this failing encoder so reconnects/reopens don't re-pick it
        std::lock_guard<std::mutex> cl(g_WorkingEncoderCacheMutex);
        for (auto it = g_WorkingEncoderCache.begin(); it != g_WorkingEncoderCache.end();)
        {
            if (it->second.ffmpegName == ffmpegName) it = g_WorkingEncoderCache.erase(it);
            else ++it;
        }
    }

    void HostVideoEncoder::ExcludeGpuForSession(const std::string& gpuId)
    {
        const std::string trimmed = TrimAscii(gpuId);
        if (trimmed.empty()) return;
        if (std::find(m_ExcludedGpuIds.begin(), m_ExcludedGpuIds.end(), trimmed) == m_ExcludedGpuIds.end())
        {
            m_ExcludedGpuIds.push_back(trimmed);
        }
        std::lock_guard<std::mutex> cl(g_WorkingEncoderCacheMutex);
        for (auto it = g_WorkingEncoderCache.begin(); it != g_WorkingEncoderCache.end();)
        {
            if (it->second.gpuId == trimmed) it = g_WorkingEncoderCache.erase(it);
            else ++it;
        }
    }

    bool HostVideoEncoder::QueryActiveGpuMemoryUsage(GpuMemoryUsageInfo& outInfo, bool& outVramPressured) const
    {
        outInfo = {};
        outVramPressured = false;
        if (!m_HasActiveGpuRecord) return false;
        if (!QueryAdapterMemoryUsage(
                m_ActiveGpuRecord.luid,
                m_ActiveGpuRecord.dedicatedVideoMemoryMb,
                m_ActiveGpuRecord.sharedSystemMemoryMb,
                outInfo))
        {
            return false;
        }
        GpuAdapterRecord probe = m_ActiveGpuRecord;
        probe.memoryUsage = outInfo;
        outVramPressured = IsGpuUnderVramPressure(probe);
        return true;
    }

    bool HostVideoEncoder::FindAlternateHealthyHardwareGpu(
        std::string* outGpuId,
        std::string* outGpuName,
        bool allowRecoverExcluded) const
    {
        if (outGpuId) outGpuId->clear();
        if (outGpuName) outGpuName->clear();
        if (m_SessionHwGpus.size() < 2) return false;

        auto isExcluded = [this](const std::string& id)
        {
            return std::find(m_ExcludedGpuIds.begin(), m_ExcludedGpuIds.end(), id) != m_ExcludedGpuIds.end();
        };

        auto scanPass = [&](bool includeExcluded) -> bool
        {
            for (const auto& gpu : m_SessionHwGpus)
            {
                if (!gpu.supportsHardwareEncode || gpu.id.empty() || gpu.id == m_ActiveGpuId) continue;
                const bool excluded = isExcluded(gpu.id);
                if (!includeExcluded && excluded) continue;
                if (includeExcluded && !excluded) continue;

                GpuAdapterRecord probe = gpu;
                QueryAdapterMemoryUsage(
                    probe.luid, probe.dedicatedVideoMemoryMb, probe.sharedSystemMemoryMb, probe.memoryUsage);
                if (!IsGpuUnderVramPressure(probe))
                {
                    if (outGpuId) *outGpuId = probe.id;
                    if (outGpuName) *outGpuName = probe.name;
                    return true;
                }
            }
            return false;
        };

        if (scanPass(false)) return true;
        if (allowRecoverExcluded && scanPass(true)) return true;
        return false;
    }

    void HostVideoEncoder::UpdateBitrate(int bitrateKbps)
    {
        if (!m_CodecCtx || !m_RuntimeBitrate) return;
        const int clamped = std::clamp(bitrateKbps, 250, 500000);
        if (clamped == m_ActiveBitrateKbps) return;
        const int64_t bps = static_cast<int64_t>(clamped) * 1000LL;
        m_CodecCtx->bit_rate = bps;
        m_CodecCtx->rc_max_rate = m_IsWanRoute ? ((bps * 23LL) / 20LL) : ((bps * 6LL) / 5LL);
        // Update rc_buffer_size alongside bit_rate/rc_max_rate: FFmpeg nvenc.c already calls
        // nvEncReconfigureEncoder(resetEncoder=1, forceIDR=1) whenever bit_rate or rc_max_rate
        // changes, so keeping an old huge VBV only prevented congestion cuts from shrinking IDRs.
        // Call-rate throttling/hysteresis in HostVideoLoop prevents frequent NVENC resets.
        m_CodecCtx->rc_buffer_size = ComputeVbvBufferBits(clamped, m_ActiveFps, m_IsWanRoute);
        m_CodecCtx->rc_initial_buffer_occupancy = (m_CodecCtx->rc_buffer_size * 3) / 4;
        m_ActiveBitrateKbps = clamped;
    }

    void HostVideoEncoder::Shutdown()
    {
        m_ConvertedPixelRevision = 0;
        if (m_SwsCtx)
        {
            sws_freeContext(m_SwsCtx);
            m_SwsCtx = nullptr;
        }
        m_SwsSrcFmt = AV_PIX_FMT_NONE;
        if (m_Pkt)
        {
            av_packet_free(&m_Pkt);
        }
        if (m_YuvFrame)
        {
            av_frame_free(&m_YuvFrame);
        }
        av_frame_free(&m_HardwareFrame);
        if (m_CodecCtx)
        {
            avcodec_free_context(&m_CodecCtx);
        }
        if (m_OwnedEncoderDevice)
        {
            m_OwnedEncoderDevice->Release();
            m_OwnedEncoderDevice = nullptr;
        }
        m_HdrActive = false;
        m_PqHdrActive = false;
        m_Yuv444Active = false;
        m_IsNvenc = false;
        m_RuntimeBitrate = false;
        m_PendingForcedPts = -1;
        m_ForcedIdrMissCount = 0;
        m_ConsecutiveForcedIdrMisses = 0;
        m_ActiveGpuName.clear();
        m_ActiveGpuId.clear();
        m_ActiveGpuRecord = {};
        m_HasActiveGpuRecord = false;
        m_CachedParamSets.clear();
    }

    bool HostVideoEncoder::Initialize(
        int srcWidth,
        int srcHeight,
        int outWidth,
        int outHeight,
        int fps,
        int bitrateKbps,
        int codecPreference,
        int encoderPreference,
        bool enableHdr,
        bool enableYuv444,
        ID3D11Device* captureDevice,
        const std::string& preferredGpuId,
        bool allowHardwareFrames,
        bool isWanRoute)
    {
        Shutdown();

        m_SrcWidth = srcWidth;
        m_SrcHeight = srcHeight;
        m_OutWidth = (outWidth > 0 ? outWidth : srcWidth) & ~1;
        m_OutHeight = (outHeight > 0 ? outHeight : srcHeight) & ~1;
        m_OutWidth = std::max(256, m_OutWidth);
        m_OutHeight = std::max(144, m_OutHeight);
        m_Pts = 0;
        m_IsWanRoute = isWanRoute;
        m_HdrActive = false;
        m_Yuv444Active = false;
        m_ForcedIdrMissCount = 0;
        m_ConsecutiveForcedIdrMisses = 0;
        m_ForceIdr.store(true);

        const std::vector<EncoderCandidate> allCandidates = {
            {"av1_nvenc", proto::VideoCodecId::AV1, "AV1", true},
            {"av1_amf", proto::VideoCodecId::AV1, "AV1", true},
            {"av1_qsv", proto::VideoCodecId::AV1, "AV1", true},
            {"av1_mf", proto::VideoCodecId::AV1, "AV1", true},
            {"hevc_nvenc", proto::VideoCodecId::HEVC, "HEVC", true},
            {"hevc_amf", proto::VideoCodecId::HEVC, "HEVC", true},
            {"hevc_qsv", proto::VideoCodecId::HEVC, "HEVC", true},
            {"hevc_mf", proto::VideoCodecId::HEVC, "HEVC", true},
            {"h264_nvenc", proto::VideoCodecId::H264, "H.264", true},
            {"h264_amf", proto::VideoCodecId::H264, "H.264", true},
            {"h264_qsv", proto::VideoCodecId::H264, "H.264", true},
            {"h264_mf", proto::VideoCodecId::H264, "H.264", true},
            {"libopenh264", proto::VideoCodecId::H264, "H.264", false},
            {"libsvtav1", proto::VideoCodecId::AV1, "AV1", false},
        };

        auto matchesCodec = [codecPreference](proto::VideoCodecId cid)
        {
            if (codecPreference == 1) return cid == proto::VideoCodecId::H264;
            if (codecPreference == 2) return cid == proto::VideoCodecId::HEVC;
            if (codecPreference == 3) return cid == proto::VideoCodecId::AV1;
            return true;
        };

        std::vector<EncoderCandidate> ordered;
        for (const auto& c : allCandidates)
        {
            if (!matchesCodec(c.codecId)) continue;
            if (encoderPreference == 1 && !c.isHardware) continue;
            if (encoderPreference == 2 && c.isHardware) continue;
            if (codecPreference == 0 && enableHdr && c.codecId == proto::VideoCodecId::H264) continue;
            if (codecPreference == 0 && !enableHdr && c.codecId == proto::VideoCodecId::AV1) continue;
            ordered.push_back(c);
        }
        if (codecPreference == 0)
        {
            for (const auto& c : allCandidates)
            {
                if (encoderPreference == 1 && !c.isHardware) continue;
                if (encoderPreference == 2 && c.isHardware) continue;
                bool already = (enableHdr && c.codecId != proto::VideoCodecId::H264) || (!enableHdr && c.codecId !=
                    proto::VideoCodecId::AV1);
                if (!already) ordered.push_back(c);
            }
        }

        auto isExcluded = [this](const char* name)
        {
            return std::find(m_ExcludedEncoders.begin(), m_ExcludedEncoders.end(), name) != m_ExcludedEncoders.end();
        };

        LUID captureLuid{};
        uint32_t captureVendorId = 0;
        std::string captureGpuName;
        const bool hasCaptureAdapter = GetD3D11DeviceAdapterInfo(captureDevice, captureLuid, captureVendorId,
                                                                 &captureGpuName);

        const std::string trimmedPreferredGpuId = TrimAscii(preferredGpuId);
        const bool hasCustomGpuRequest = !IsAutoGpuId(trimmedPreferredGpuId);
        const std::string encCacheKey = MakeEncoderCacheKey(
            codecPreference, encoderPreference, enableHdr, enableYuv444,
            hasCustomGpuRequest ? trimmedPreferredGpuId : std::string("auto"),
            hasCaptureAdapter, captureLuid);

        WorkingEncoderEntry cachedEntry{};
        {
            std::lock_guard<std::mutex> cl(g_WorkingEncoderCacheMutex);
            auto it = g_WorkingEncoderCache.find(encCacheKey);
            if (it != g_WorkingEncoderCache.end()) cachedEntry = it->second;
        }

        auto finalizeOpenEncoder = [&](const EncoderCandidate& cand, const std::string& activeGpuId,
                                       const std::string& activeGpuName,
                                       ID3D11Device* ownedDevice,
                                       const GpuAdapterRecord* activeGpuRec = nullptr) -> bool
        {
            if (ownedDevice)
            {
                ownedDevice->AddRef();
                m_OwnedEncoderDevice = ownedDevice;
            }
            m_ActiveGpuId = activeGpuId;
            m_ActiveGpuName = activeGpuName;
            if (activeGpuRec)
            {
                m_ActiveGpuRecord = *activeGpuRec;
                m_HasActiveGpuRecord = true;
            }
            else
            {
                m_ActiveGpuRecord = {};
                m_HasActiveGpuRecord = false;
            }

            if (m_ExcludedGpuIds.empty())
            {
                std::lock_guard<std::mutex> cl(g_WorkingEncoderCacheMutex);
                g_WorkingEncoderCache[encCacheKey] = {cand.ffmpegName, activeGpuId};
            }
            m_YuvFrame = av_frame_alloc();
            if (m_CodecCtx->hw_frames_ctx) m_HardwareFrame = av_frame_alloc();
            if (!m_YuvFrame || (m_CodecCtx->hw_frames_ctx && !m_HardwareFrame))
            {
                Shutdown();
                return false;
            }
            m_YuvFrame->format = m_HardwareFrame ? AV_PIX_FMT_NV12 : m_CodecCtx->pix_fmt;
            m_YuvFrame->width = m_OutWidth;
            m_YuvFrame->height = m_OutHeight;
            m_YuvFrame->color_primaries = m_CodecCtx->color_primaries;
            m_YuvFrame->color_trc = m_CodecCtx->color_trc;
            m_YuvFrame->colorspace = m_CodecCtx->colorspace;
            m_YuvFrame->color_range = m_CodecCtx->color_range;
            if (av_frame_get_buffer(m_YuvFrame, 32) < 0)
            {
                Shutdown();
                return false;
            }

            if (m_PqHdrActive)
            {
                m_HdrColumns.resize(m_OutWidth);
                m_HdrRows.resize(m_OutHeight);
                for (int x = 0; x < m_OutWidth; ++x)
                    m_HdrColumns[x] = static_cast<int>(static_cast<int64_t>(x) * m_SrcWidth / m_OutWidth);
                for (int y = 0; y < m_OutHeight; ++y)
                    m_HdrRows[y] = static_cast<int>(static_cast<int64_t>(y) * m_SrcHeight / m_OutHeight);
                if (AVMasteringDisplayMetadata* mdm =
                    av_mastering_display_metadata_create_side_data(m_YuvFrame))
                {
                    mdm->display_primaries[0][0] = av_make_q(708, 1000);
                    mdm->display_primaries[0][1] = av_make_q(292, 1000);
                    mdm->display_primaries[1][0] = av_make_q(170, 1000);
                    mdm->display_primaries[1][1] = av_make_q(797, 1000);
                    mdm->display_primaries[2][0] = av_make_q(131, 1000);
                    mdm->display_primaries[2][1] = av_make_q(46, 1000);
                    mdm->white_point[0] = av_make_q(3127, 10000);
                    mdm->white_point[1] = av_make_q(3290, 10000);
                    mdm->min_luminance = av_make_q(50, 10000);
                    mdm->max_luminance = av_make_q(1000, 1);
                    mdm->has_primaries = 1;
                    mdm->has_luminance = 1;
                }
                if (AVContentLightMetadata* cll = av_content_light_metadata_create_side_data(m_YuvFrame))
                {
                    cll->MaxCLL = 1000;
                    cll->MaxFALL = 400;
                }
            }

            m_Pkt = av_packet_alloc();
            if (!m_Pkt || (!m_PqHdrActive && !EnsureSwsContext(AV_PIX_FMT_BGRA)))
            {
                Shutdown();
                return false;
            }

            OSM_LOG_INFO(
                "HostVideoEncoder initialized: %s (%s, gpu=%s, %dx%d @ %dfps, %d kbps, vbv=%dB, wan=%d, hdr=%d, pq=%d, yuv444=%d, D3D11 input=%d)",
                m_EncoderName.c_str(), m_CodecName.c_str(),
                m_ActiveGpuName.empty() ? "Auto" : m_ActiveGpuName.c_str(),
                m_OutWidth, m_OutHeight, fps, bitrateKbps,
                m_CodecCtx ? (m_CodecCtx->rc_buffer_size / 8) : 0, m_IsWanRoute ? 1 : 0,
                m_HdrActive ? 1 : 0, m_PqHdrActive ? 1 : 0, m_Yuv444Active ? 1 : 0, m_HardwareFrame ? 1 : 0);
            return true;
        };

        std::vector<EncoderCandidate> vendorHwPasses[2];
        std::vector<EncoderCandidate> mfHwPasses[2];
        std::vector<EncoderCandidate> swPasses[2];
        for (const auto& cand : ordered)
        {
            const int passIdx = isExcluded(cand.ffmpegName) ? 1 : 0;
            if (!cand.isHardware)
            {
                swPasses[passIdx].push_back(cand);
            }
            else if (std::strstr(cand.ffmpegName, "_mf") != nullptr)
            {
                mfHwPasses[passIdx].push_back(cand);
            }
            else
            {
                vendorHwPasses[passIdx].push_back(cand);
            }
        }

        // Phase 1: Hardware encoders on compliant GPUs (user-selected GPU first, then VRAM-aware auto ordering).
        if (encoderPreference != 2)
        {
            const auto compliantGpus = EnumerateCompliantGpus();
            m_SessionHwGpus.clear();
            std::unordered_map<uint32_t, int> vendorGpuCount;
            for (const auto& g : compliantGpus)
            {
                vendorGpuCount[g.vendorId]++;
                if (g.supportsHardwareEncode)
                {
                    m_SessionHwGpus.push_back(g);
                }
            }

            std::vector<GpuAdapterRecord> orderedGpus;
            std::string matchedPreferredGpuId;
            std::string matchedPreferredGpuName;
            bool preferredGpuUnavailable = false;

            auto appendIfNew = [&](const GpuAdapterRecord& rec)
            {
                const bool exists = std::any_of(orderedGpus.begin(), orderedGpus.end(), [&](const GpuAdapterRecord& x)
                {
                    return LuidsEqual(x.luid, rec.luid);
                });
                if (!exists) orderedGpus.push_back(rec);
            };

            if (hasCustomGpuRequest)
            {
                if (!IsValidGpuIdFormat(trimmedPreferredGpuId))
                {
                    preferredGpuUnavailable = true;
                    OSM_LOG_WARN(
                        "HostVideoEncoder: preferred GPU ID '%s' does not match valid specification; automatically falling back to available GPUs",
                        trimmedPreferredGpuId.c_str());
                }
                else if (const GpuAdapterRecord* matched = FindGpuById(compliantGpus, trimmedPreferredGpuId))
                {
                    matchedPreferredGpuId = matched->id;
                    matchedPreferredGpuName = matched->name;
                    appendIfNew(*matched);
                }
                else
                {
                    preferredGpuUnavailable = true;
                    OSM_LOG_WARN(
                        "HostVideoEncoder: preferred GPU '%s' is unavailable or non-compliant; automatically falling back to available GPUs",
                        trimmedPreferredGpuId.c_str());
                }
            }

            // Smart auto GPU ordering: prefers healthy discrete NVENC/AMF when VRAM has headroom,
            // and automatically shifts to healthy Intel QSV / integrated GPU when dGPU VRAM is near full
            // (e.g. local LLM / AI workloads) or excluded after runtime slow-encode detection.
            const auto autoOrderedGpus = OrderEncoderGpusForAuto(
                compliantGpus, hasCaptureAdapter, captureLuid, m_ExcludedGpuIds);
            if (!hasCustomGpuRequest && !autoOrderedGpus.empty())
            {
                for (const auto& g : compliantGpus)
                {
                    if (g.supportsHardwareEncode && IsGpuUnderVramPressure(g) &&
                        !LuidsEqual(g.luid, autoOrderedGpus.front().luid))
                    {
                        OSM_LOG_INFO(
                            "HostVideoEncoder(auto): GPU '%s' under VRAM pressure (local=%llu/%llu MB, shared=%llu MB); prioritizing healthy GPU '%s'",
                            g.name.c_str(),
                            static_cast<unsigned long long>(g.memoryUsage.localUsedMb),
                            static_cast<unsigned long long>(g.memoryUsage.localLimitMb),
                            static_cast<unsigned long long>(g.memoryUsage.sharedUsedMb),
                            autoOrderedGpus.front().name.c_str());
                    }
                }
            }
            for (const auto& g : autoOrderedGpus)
            {
                appendIfNew(g);
            }

            for (int pass = 0; pass < 2; ++pass)
            {
                for (const auto& gpu : orderedGpus)
                {
                    const char* vendorTag = VendorIdToEncoderTag(gpu.vendorId);
                    if (!vendorTag) continue;

                    std::vector<EncoderCandidate> gpuCandidates;
                    for (const auto& cand : vendorHwPasses[pass])
                    {
                        if (std::strstr(cand.ffmpegName, vendorTag) != nullptr)
                        {
                            gpuCandidates.push_back(cand);
                        }
                    }
                    if (gpuCandidates.empty()) continue;

                    // Promote last-known working encoder for this exact GPU & profile for fast reconnects.
                    if (pass == 0 && !cachedEntry.ffmpegName.empty() &&
                        (cachedEntry.gpuId.empty() || cachedEntry.gpuId == gpu.id))
                    {
                        auto it = std::find_if(gpuCandidates.begin(), gpuCandidates.end(),
                                               [&](const EncoderCandidate& c)
                                               {
                                                   return cachedEntry.ffmpegName == c.ffmpegName;
                                               });
                        if (it != gpuCandidates.end() && it != gpuCandidates.begin())
                        {
                            EncoderCandidate fastHit = *it;
                            gpuCandidates.erase(it);
                            gpuCandidates.insert(gpuCandidates.begin(), fastHit);
                        }
                    }

                    const bool isUserPreferred = (!matchedPreferredGpuId.empty() && gpu.id == matchedPreferredGpuId);
                    const bool isCapGpu = (captureDevice != nullptr && hasCaptureAdapter &&
                        LuidsEqual(gpu.luid, captureLuid));

                    Microsoft::WRL::ComPtr<ID3D11Device> createdDevice;
                    Microsoft::WRL::ComPtr<ID3D11DeviceContext> createdContext;
                    ID3D11Device* targetD3dDevice = nullptr;
                    if (isCapGpu)
                    {
                        targetD3dDevice = captureDevice;
                    }
                    else if (CreateD3D11DeviceForLuid(gpu.luid, false, createdDevice, createdContext))
                    {
                        targetD3dDevice = createdDevice.Get();
                    }

                    if (!targetD3dDevice)
                    {
                        if (isUserPreferred && pass == 0)
                        {
                            OSM_LOG_WARN(
                                "HostVideoEncoder: failed to create D3D11 device on preferred GPU '%s'; trying fallback GPUs",
                                gpu.name.c_str());
                        }
                        continue;
                    }

                    EncoderGpuTarget target{};
                    target.device = targetD3dDevice;
                    target.vendorId = gpu.vendorId;
                    target.vendorOrdinal = gpu.vendorOrdinal;
                    target.isCaptureDevice = isCapGpu;
                    target.isUserPreferred = isUserPreferred;
                    target.sameVendorSingleGpu = (vendorGpuCount[gpu.vendorId] <= 1);
                    target.gpuId = gpu.id;
                    target.gpuName = gpu.name;

                    for (const auto& cand : gpuCandidates)
                    {
                        if (TryOpenCandidate(cand, fps, bitrateKbps, enableHdr, enableYuv444,
                                             &target, allowHardwareFrames))
                        {
                            if (hasCustomGpuRequest && !isUserPreferred && !preferredGpuUnavailable)
                            {
                                OSM_LOG_WARN(
                                    "HostVideoEncoder: preferred GPU '%s' (%s) could not encode with requested profile; automatically fell back to GPU '%s' (%s)",
                                    matchedPreferredGpuName.c_str(), matchedPreferredGpuId.c_str(),
                                    gpu.name.c_str(), cand.ffmpegName);
                            }
                            else if (hasCustomGpuRequest && preferredGpuUnavailable)
                            {
                                OSM_LOG_INFO(
                                    "HostVideoEncoder: fallback succeeded on available GPU '%s' (%s)",
                                    gpu.name.c_str(), cand.ffmpegName);
                            }
                            return finalizeOpenEncoder(cand, gpu.id, gpu.name,
                                                       isCapGpu ? nullptr : createdDevice.Get(), &gpu);
                        }
                    }

                    if (isUserPreferred && pass == 0)
                    {
                        OSM_LOG_WARN(
                            "HostVideoEncoder: preferred GPU '%s' (%s) failed to initialize any hardware encoder (codecPref=%d, hdr=%d, yuv444=%d); trying fallback GPUs",
                            gpu.name.c_str(), gpu.id.c_str(), codecPreference,
                            enableHdr ? 1 : 0, enableYuv444 ? 1 : 0);
                    }
                }
            }

            // Phase 2: MediaFoundation hardware fallback if vendor-specific GPU encoders all failed.
            for (int pass = 0; pass < 2; ++pass)
            {
                for (const auto& cand : mfHwPasses[pass])
                {
                    if (TryOpenCandidate(cand, fps, bitrateKbps, enableHdr, enableYuv444, nullptr, false))
                    {
                        if (hasCustomGpuRequest)
                        {
                            OSM_LOG_WARN(
                                "HostVideoEncoder: preferred GPU '%s' unavailable/unsupported; fell back to MediaFoundation (%s)",
                                trimmedPreferredGpuId.c_str(), cand.ffmpegName);
                        }
                        return finalizeOpenEncoder(cand, {}, "MediaFoundation", nullptr);
                    }
                }
            }
        }

        // Phase 3: Software encoders (when encoderPreference is Auto or Force Software).
        if (encoderPreference != 1)
        {
            for (int pass = 0; pass < 2; ++pass)
            {
                for (const auto& cand : swPasses[pass])
                {
                    if (TryOpenCandidate(cand, fps, bitrateKbps, enableHdr, enableYuv444, nullptr, false))
                    {
                        if (hasCustomGpuRequest && encoderPreference != 2)
                        {
                            OSM_LOG_WARN(
                                "HostVideoEncoder: no compatible hardware GPU encoder available; fell back to software encoder %s",
                                cand.ffmpegName);
                        }
                        return finalizeOpenEncoder(cand, {}, "CPU", nullptr);
                    }
                }
            }
        }

        OSM_LOG_ERROR("No suitable video encoder could be initialized");
        return false;
    }

    bool HostVideoEncoder::TryOpenCandidate(const EncoderCandidate& cand, int fps, int bitrateKbps, bool wantHdr,
                                            bool wantYuv444, const EncoderGpuTarget* gpuTarget,
                                            bool allowHardwareFrames, bool compatMode)
    {
        const AVCodec* codec = avcodec_find_encoder_by_name(cand.ffmpegName);
        if (!codec) return false;

        AVCodecContext* ctx = avcodec_alloc_context3(codec);
        if (!ctx) return false;

        ctx->width = m_OutWidth;
        ctx->height = m_OutHeight;
        ctx->time_base = AVRational{1, std::max(1, fps)};
        ctx->framerate = AVRational{std::max(1, fps), 1};
        ctx->bit_rate = static_cast<int64_t>(std::max(250, bitrateKbps)) * 1000LL;
        // Route-aware VBV buffer: keeps LAN IDRs crisp (up to 500 KB VBV) while bounding
        // WAN/Relay IDRs (<= 137.5 KB VBV) so keyframes never overflow ~200-packet WAN queues.
        ctx->rc_max_rate = m_IsWanRoute ? ((ctx->bit_rate * 23LL) / 20LL) : ((ctx->bit_rate * 6LL) / 5LL);
        ctx->rc_buffer_size = ComputeVbvBufferBits(bitrateKbps, fps, m_IsWanRoute);
        ctx->rc_initial_buffer_occupancy = (ctx->rc_buffer_size * 3) / 4;
        // Long periodic GOP (10s instead of 2s) eliminates frequent unsolicited keyframe
        // spikes on Wi-Fi/P2P/Relay while on-demand VideoIdrRequest handles loss recovery.
        ctx->gop_size = std::max(1, fps * 10);
        ctx->max_b_frames = 0;
        ctx->flags |= AV_CODEC_FLAG_LOW_DELAY;

        AVPixelFormat chosenFmt = AV_PIX_FMT_NV12;
        const enum AVPixelFormat* supportedFmts = nullptr;
        int numFmts = 0;
        bool supportsP010 = false, supportsYuv444 = false, supportsYuv444p10 = false;
        bool hasNv12 = false, hasYuv420p = false, supportsD3D11 = false;
        if (avcodec_get_supported_config(ctx, codec, AV_CODEC_CONFIG_PIX_FORMAT, 0,
                                         reinterpret_cast<const void**>(&supportedFmts), &numFmts) >= 0 &&
            supportedFmts && numFmts > 0)
        {
            for (int i = 0; i < numFmts; ++i)
            {
                if (supportedFmts[i] == AV_PIX_FMT_NV12) hasNv12 = true;
                if (supportedFmts[i] == AV_PIX_FMT_D3D11) supportsD3D11 = true;
                if (supportedFmts[i] == AV_PIX_FMT_YUV420P) hasYuv420p = true;
                if (supportedFmts[i] == AV_PIX_FMT_P010LE) supportsP010 = true;
                if (supportedFmts[i] == AV_PIX_FMT_YUV444P) supportsYuv444 = true;
                if (supportedFmts[i] == AV_PIX_FMT_YUV444P10LE) supportsYuv444p10 = true;
            }
            if (wantHdr && wantYuv444 && supportsYuv444p10) chosenFmt = AV_PIX_FMT_YUV444P10LE;
            else if (wantYuv444 && supportsYuv444) chosenFmt = AV_PIX_FMT_YUV444P;
            else if (wantHdr && supportsP010) chosenFmt = AV_PIX_FMT_P010LE;
            else if (hasNv12) chosenFmt = AV_PIX_FMT_NV12;
            else if (hasYuv420p) chosenFmt = AV_PIX_FMT_YUV420P;
            else chosenFmt = supportedFmts[0];
        }
        ctx->pix_fmt = chosenFmt;

        bool hdrUsed = wantHdr && (chosenFmt == AV_PIX_FMT_P010LE || chosenFmt == AV_PIX_FMT_YUV444P10LE);
        bool yuv444Used = (chosenFmt == AV_PIX_FMT_YUV444P || chosenFmt == AV_PIX_FMT_YUV444P10LE);
        if (hdrUsed)
        {
            ctx->color_primaries = AVCOL_PRI_BT2020;
            ctx->color_trc = AVCOL_TRC_SMPTE2084;
            ctx->colorspace = AVCOL_SPC_BT2020_NCL;
            ctx->color_range = AVCOL_RANGE_MPEG;
        }
        else
        {
            ctx->color_primaries = AVCOL_PRI_BT709;
            ctx->color_trc = AVCOL_TRC_BT709;
            ctx->colorspace = AVCOL_SPC_BT709;
            ctx->color_range = AVCOL_RANGE_MPEG;
        }

        std::string name(cand.ffmpegName);
        const bool isNvenc = (name.find("nvenc") != std::string::npos);
        const bool isAmf = (name.find("amf") != std::string::npos);
        const bool isQsv = (name.find("qsv") != std::string::npos);
        if (isNvenc)
        {
            // [PATCH] p3/p2 是偏质量档，1080p 上单帧要 12~13ms，单线程撑不过 60fps。
            // ull（ultra low latency）场景本来就不追画质，直接上 p1（NVENC 最快档）。
            av_opt_set(ctx->priv_data, "preset", "p1", 0);
            av_opt_set(ctx->priv_data, "tune", compatMode ? "ll" : "ull", 0);
            av_opt_set(ctx->priv_data, "rc", "vbr", 0);
            av_opt_set(ctx->priv_data, "zerolatency", "1", 0);
            av_opt_set(ctx->priv_data, "delay", "0", 0);
            if (av_opt_set_int(ctx->priv_data, "forced-idr", 1, 0) < 0)
            {
                av_opt_set(ctx->priv_data, "forced-idr", "1", 0);
            }
            av_opt_set(ctx->priv_data, "b_ref_mode", "disabled", 0);
            // Older GTX GPUs (e.g. Maxwell GTX 9xx HEVC) reject spatial-aq at nvEncInitializeEncoder
            // because FFmpeg does not capability-check spatial AQ; retry without it in compatMode.
            // [PATCH] spatial-aq 每帧多花 2~4ms，ull 低延迟下视觉收益很小，关掉换帧时。
            if (!compatMode)
            {
                av_opt_set(ctx->priv_data, "spatial-aq", "0", 0);
            }
            if (yuv444Used && name == "hevc_nvenc")
            {
                av_opt_set(ctx->priv_data, "profile", "rext", 0);
            }
            else if (hdrUsed && name == "hevc_nvenc")
            {
                av_opt_set(ctx->priv_data, "profile", "main10", 0);
            }
        }
        else if (isAmf)
        {
            av_opt_set(ctx->priv_data, "usage", "ultralowlatency", 0);
            av_opt_set(ctx->priv_data, "quality", "balanced", 0);
            av_opt_set(ctx->priv_data, "rc", "vbr_latency", 0);
            av_opt_set(ctx->priv_data, "vbaq", "1", 0);
            av_opt_set(ctx->priv_data, "header_insertion_mode", "idr", 0);
            av_opt_set_int(ctx->priv_data, "forced_idr", 1, 0);
            if (m_IsWanRoute && (name == "hevc_amf" || name == "h264_amf"))
            {
                // Cap per-AU bits to match WAN VBV so AMF never bursts past WAN queue depth.
                av_opt_set_int(ctx->priv_data, "max_au_size", ctx->rc_buffer_size, 0);
            }
        }
        else if (isQsv)
        {
            av_opt_set(ctx->priv_data, "preset", "veryfast", 0);
            av_opt_set(ctx->priv_data, "async_depth", "1", 0);
            av_opt_set_int(ctx->priv_data, "look_ahead", 0, 0);
            av_opt_set_int(ctx->priv_data, "forced_idr", 1, 0);
            // Do NOT set max_frame_size / max_frame_size_i on QSV: Intel oneVPL HEVC emits
            // bs.FrameType == 0 (FFmpeg AVERROR_INVALIDDATA -1094995529) under tight frame-size caps.
        }
        else if (name.find("_mf") != std::string::npos)
        {
            av_opt_set(ctx->priv_data, "rate_control", "cbr", 0);
            av_opt_set_int(ctx->priv_data, "hw_encoding", 1, 0);
            av_opt_set_int(ctx->priv_data, "low_latency", 1, 0);
            av_opt_set(ctx->priv_data, "scenario", "live_streaming", 0);
        }
        else if (name == "libopenh264")
        {
            av_opt_set(ctx->priv_data, "slice_mode", "auto", 0);
            av_opt_set(ctx->priv_data, "rc_mode", "bitrate", 0);
            av_opt_set_int(ctx->priv_data, "allow_skip_frames", 0, 0);
        }
        else if (name == "libsvtav1")
        {
            av_opt_set_int(ctx->priv_data, "preset", 11, 0);
        }

        bool usedHwFrames = false;
        bool usedDerivedDevice = false;
        if (gpuTarget && gpuTarget->device)
        {
            const bool vendorMatches =
                (isNvenc && gpuTarget->vendorId == 0x10DE) ||
                (isAmf && gpuTarget->vendorId == 0x1002) ||
                (isQsv && gpuTarget->vendorId == 0x8086);
            if (vendorMatches && allowHardwareFrames && supportsD3D11 &&
                chosenFmt == AV_PIX_FMT_NV12 && !wantHdr && !wantYuv444 && (isNvenc || isAmf))
            {
                ctx->hw_frames_ctx = CreateD3D11Nv12Frames(gpuTarget->device, m_OutWidth, m_OutHeight);
                if (ctx->hw_frames_ctx)
                {
                    ctx->pix_fmt = AV_PIX_FMT_D3D11;
                    usedHwFrames = true;
                }
            }

            if (!usedHwFrames && vendorMatches)
            {
                if (isNvenc)
                {
                    av_opt_set_int(ctx->priv_data, "gpu", gpuTarget->vendorOrdinal, 0);
                }
                else if (isAmf)
                {
                    ctx->hw_device_ctx = CreateDerivedEncoderDevice(gpuTarget->device, AV_HWDEVICE_TYPE_AMF);
                    usedDerivedDevice = (ctx->hw_device_ctx != nullptr);
                }
                else if (isQsv)
                {
                    ctx->hw_device_ctx = CreateDerivedEncoderDevice(gpuTarget->device, AV_HWDEVICE_TYPE_QSV);
                    usedDerivedDevice = (ctx->hw_device_ctx != nullptr);
                }
            }
        }

        if (avcodec_open2(ctx, codec, nullptr) < 0)
        {
            avcodec_free_context(&ctx);
            if (isNvenc && !compatMode)
            {
                if (TryOpenCandidate(cand, fps, bitrateKbps, wantHdr, wantYuv444, gpuTarget,
                                     allowHardwareFrames, true))
                {
                    return true;
                }
            }
            if (usedHwFrames && !compatMode)
            {
                if (TryOpenCandidate(cand, fps, bitrateKbps, wantHdr, wantYuv444, gpuTarget, false, false))
                {
                    return true;
                }
            }
            if (usedDerivedDevice && !compatMode && gpuTarget && gpuTarget->sameVendorSingleGpu)
            {
                // Single GPU of this vendor: retry once without explicit derived hw_device_ctx in case
                // a driver prefers self-initializing AMF/oneVPL directly on the sole adapter.
                EncoderGpuTarget unpinned = *gpuTarget;
                unpinned.device = nullptr;
                return TryOpenCandidate(cand, fps, bitrateKbps, wantHdr, wantYuv444, &unpinned, false, true);
            }
            return false;
        }

        m_CodecCtx = ctx;
        m_ActiveFps = std::max(1, fps);
        m_ActiveBitrateKbps = std::max(250, bitrateKbps);
        m_EncoderName = cand.ffmpegName;
        m_CodecName = cand.codecDisplay;
        m_CodecId = cand.codecId;
        m_IsHardware = cand.isHardware;
        m_IsNvenc = isNvenc;
        // FFmpeg qsvenc fails MFXVideoENCODE_Reset (-14 / -22) when VBV/maxrate parameters
        // change in-place mid-stream; HostVideoLoop cleanly reopens non-runtime encoders instead.
        m_RuntimeBitrate = isNvenc;
        m_HdrActive = hdrUsed;
        m_PqHdrActive = hdrUsed;
        m_Yuv444Active = yuv444Used;
        m_CachedParamSets.clear();
        if (ctx->extradata && ctx->extradata_size > 0)
        {
            ExtractAnnexBParamSets(m_CodecId, ctx->extradata, static_cast<size_t>(ctx->extradata_size),
                                   m_CachedParamSets);
        }
        return true;
    }

    bool HostVideoEncoder::EnsureSwsContext(AVPixelFormat srcFmt)
    {
        if (!m_CodecCtx) return false;
        if (m_SwsCtx && m_SwsSrcFmt == srcFmt) return true;
        if (m_SwsCtx)
        {
            sws_freeContext(m_SwsCtx);
            m_SwsCtx = nullptr;
        }
        const int swsFlags = (m_SrcWidth == m_OutWidth && m_SrcHeight == m_OutHeight) ? SWS_POINT : SWS_BILINEAR;
        m_SwsCtx = sws_getContext(
            m_SrcWidth, m_SrcHeight, srcFmt,
            m_OutWidth, m_OutHeight, static_cast<AVPixelFormat>(m_YuvFrame->format),
            swsFlags, nullptr, nullptr, nullptr);
        if (!m_SwsCtx)
        {
            m_SwsSrcFmt = AV_PIX_FMT_NONE;
            return false;
        }
        const int* csCoeff = sws_getCoefficients(m_PqHdrActive ? SWS_CS_BT2020 : SWS_CS_ITU709);
        sws_setColorspaceDetails(m_SwsCtx, csCoeff, 1, csCoeff, 0, 0, 1 << 16, 1 << 16);
        m_SwsSrcFmt = srcFmt;
        return true;
    }

    bool HostVideoEncoder::FillYuvFromRgb10Pq(const uint8_t* rgb10, int srcStride)
    {
        if (!m_CodecCtx || !m_YuvFrame || !rgb10) return false;

        const auto& lut = GetBt2020Lut();

        auto sampleRgb10 = [rgb10, srcStride](int sx, int sy, int& r, int& g, int& b)
        {
            const uint32_t px = *reinterpret_cast<const uint32_t*>(rgb10 + static_cast<size_t>(sy) * srcStride +
                static_cast<size_t>(sx) * 4);
            r = static_cast<int>(px & 0x3FFU);
            g = static_cast<int>((px >> 10) & 0x3FFU);
            b = static_cast<int>((px >> 20) & 0x3FFU);
        };

        if (m_CodecCtx->pix_fmt == AV_PIX_FMT_P010LE)
        {
            for (int y = 0; y < m_OutHeight; ++y)
            {
                const int sy = m_HdrRows[y];
                const uint32_t* srcRow = reinterpret_cast<const uint32_t*>(rgb10 + static_cast<size_t>(sy) * srcStride);
                auto* dstY = reinterpret_cast<uint16_t*>(m_YuvFrame->data[0] + static_cast<size_t>(y) * m_YuvFrame->
                    linesize[0]);
                for (int x = 0; x < m_OutWidth; ++x)
                {
                    uint32_t px = srcRow[m_HdrColumns[x]];
                    int r = static_cast<int>(px & 0x3FFU);
                    int g = static_cast<int>((px >> 10) & 0x3FFU);
                    int b = static_cast<int>((px >> 20) & 0x3FFU);
                    int yVal = 64 + ((lut.yr[r] + lut.yg[g] + lut.yb[b] + 32768) >> 16);
                    dstY[x] = static_cast<uint16_t>(std::clamp(yVal, 64, 940) << 6);
                }
            }

            const int uvH = m_OutHeight / 2;
            const int uvW = m_OutWidth / 2;
            for (int cy = 0; cy < uvH; ++cy)
            {
                const int sy0 = m_HdrRows[cy * 2];
                const int sy1 = m_HdrRows[cy * 2 + 1];
                auto* dstUv = reinterpret_cast<uint16_t*>(m_YuvFrame->data[1] + static_cast<size_t>(cy) * m_YuvFrame->
                    linesize[1]);
                for (int cx = 0; cx < uvW; ++cx)
                {
                    const int sx0 = m_HdrColumns[cx * 2];
                    const int sx1 = m_HdrColumns[cx * 2 + 1];
                    int r0, g0, b0, r1, g1, b1, r2, g2, b2, r3, g3, b3;
                    sampleRgb10(sx0, sy0, r0, g0, b0);
                    sampleRgb10(sx1, sy0, r1, g1, b1);
                    sampleRgb10(sx0, sy1, r2, g2, b2);
                    sampleRgb10(sx1, sy1, r3, g3, b3);
                    int r = (r0 + r1 + r2 + r3 + 2) >> 2;
                    int g = (g0 + g1 + g2 + g3 + 2) >> 2;
                    int b = (b0 + b1 + b2 + b3 + 2) >> 2;
                    int uVal = 512 + ((lut.ur[r] + lut.ug[g] + lut.ub[b] + 32768) >> 16);
                    int vVal = 512 + ((lut.vr[r] + lut.vg[g] + lut.vb[b] + 32768) >> 16);
                    dstUv[cx * 2 + 0] = static_cast<uint16_t>(std::clamp(uVal, 64, 960) << 6);
                    dstUv[cx * 2 + 1] = static_cast<uint16_t>(std::clamp(vVal, 64, 960) << 6);
                }
            }
            return true;
        }

        if (m_CodecCtx->pix_fmt == AV_PIX_FMT_YUV444P10LE)
        {
            for (int y = 0; y < m_OutHeight; ++y)
            {
                const int sy = m_HdrRows[y];
                const uint32_t* srcRow = reinterpret_cast<const uint32_t*>(rgb10 + static_cast<size_t>(sy) * srcStride);
                auto* dstY = reinterpret_cast<uint16_t*>(m_YuvFrame->data[0] + static_cast<size_t>(y) * m_YuvFrame->
                    linesize[0]);
                auto* dstU = reinterpret_cast<uint16_t*>(m_YuvFrame->data[1] + static_cast<size_t>(y) * m_YuvFrame->
                    linesize[1]);
                auto* dstV = reinterpret_cast<uint16_t*>(m_YuvFrame->data[2] + static_cast<size_t>(y) * m_YuvFrame->
                    linesize[2]);
                for (int x = 0; x < m_OutWidth; ++x)
                {
                    uint32_t px = srcRow[m_HdrColumns[x]];
                    int r = static_cast<int>(px & 0x3FFU);
                    int g = static_cast<int>((px >> 10) & 0x3FFU);
                    int b = static_cast<int>((px >> 20) & 0x3FFU);
                    int yVal = 64 + ((lut.yr[r] + lut.yg[g] + lut.yb[b] + 32768) >> 16);
                    int uVal = 512 + ((lut.ur[r] + lut.ug[g] + lut.ub[b] + 32768) >> 16);
                    int vVal = 512 + ((lut.vr[r] + lut.vg[g] + lut.vb[b] + 32768) >> 16);
                    dstY[x] = static_cast<uint16_t>(std::clamp(yVal, 64, 940));
                    dstU[x] = static_cast<uint16_t>(std::clamp(uVal, 64, 960));
                    dstV[x] = static_cast<uint16_t>(std::clamp(vVal, 64, 960));
                }
            }
            return true;
        }

        if (!EnsureSwsContext(AV_PIX_FMT_X2BGR10LE)) return false;
        const uint8_t* srcSlices[4] = {rgb10, nullptr, nullptr, nullptr};
        int srcLinesizes[4] = {srcStride, 0, 0, 0};
        sws_scale(m_SwsCtx, srcSlices, srcLinesizes, 0, m_SrcHeight, m_YuvFrame->data, m_YuvFrame->linesize);
        return true;
    }

    ID3D11Device* HostVideoEncoder::GetD3dInputDevice() const
    {
        if (!m_HardwareFrame) return nullptr;
        auto* frames = reinterpret_cast<AVHWFramesContext*>(m_CodecCtx->hw_frames_ctx->data);
        return static_cast<AVD3D11VADeviceContext*>(frames->device_ctx->hwctx)->device;
    }

    bool HostVideoEncoder::PrepareHardwareFrame(ID3D11Texture2D* nv12Texture)
    {
        av_frame_unref(m_HardwareFrame);
        if (av_hwframe_get_buffer(m_CodecCtx->hw_frames_ctx, m_HardwareFrame, 0) < 0) return false;
        if (nv12Texture)
        {
            auto* frames = reinterpret_cast<AVHWFramesContext*>(m_CodecCtx->hw_frames_ctx->data);
            auto* d3d = static_cast<AVD3D11VADeviceContext*>(frames->device_ctx->hwctx);
            ID3D11Device* textureDevice = nullptr;
            nv12Texture->GetDevice(&textureDevice);
            const bool sameDevice = textureDevice == d3d->device;
            textureDevice->Release();
            if (!sameDevice) return false;
            auto* target = reinterpret_cast<ID3D11Texture2D*>(m_HardwareFrame->data[0]);
            const auto slice = static_cast<UINT>(reinterpret_cast<intptr_t>(m_HardwareFrame->data[1]));
            // The encoder retains its own pooled texture while capture reuses its converter output.
            d3d->lock(d3d->lock_ctx);
            d3d->device_context->CopySubresourceRegion(target, slice, 0, 0, 0, nv12Texture, 0, nullptr);
            d3d->unlock(d3d->lock_ctx);
        }
        else if (av_hwframe_transfer_data(m_HardwareFrame, m_YuvFrame, 0) < 0)
        {
            return false;
        }
        return av_frame_copy_props(m_HardwareFrame, m_YuvFrame) >= 0;
    }

    bool HostVideoEncoder::EncodeFrame(
        const uint8_t* pixels,
        int srcStride,
        AVPixelFormat inputFormat,
        std::vector<EncodedPacket>& outPackets,
        uint64_t pixelRevision,
        ID3D11Texture2D* nv12Texture)
    {
        outPackets.clear();
        if (!m_CodecCtx || !m_YuvFrame || (nv12Texture ? !m_HardwareFrame : !pixels)) return false;

        if (pixelRevision == 0 || pixelRevision != m_ConvertedPixelRevision)
        {
            m_ConvertedPixelRevision = 0;
            if (!nv12Texture && av_frame_make_writable(m_YuvFrame) < 0) return false;

            if (nv12Texture)
            {
                if (!PrepareHardwareFrame(nv12Texture)) return false;
            }
            else if (inputFormat == AV_PIX_FMT_NV12)
            {
                if (!AcceptsNv12()) return false;
                const uint8_t* plane = pixels;
                for (int p = 0; p < 2; ++p)
                {
                    const int rows = p == 0 ? m_OutHeight : m_OutHeight / 2;
                    if (srcStride == m_OutWidth && m_YuvFrame->linesize[p] == m_OutWidth)
                    {
                        const size_t planeBytes = static_cast<size_t>(rows) * static_cast<size_t>(m_OutWidth);
                        std::memcpy(m_YuvFrame->data[p], plane, planeBytes);
                        plane += planeBytes;
                    }
                    else
                    {
                        for (int y = 0; y < rows; ++y)
                        {
                            std::memcpy(m_YuvFrame->data[p] + static_cast<size_t>(y) * m_YuvFrame->linesize[p],
                                        plane, m_OutWidth);
                            plane += srcStride;
                        }
                    }
                }
            }
            else if (inputFormat == AV_PIX_FMT_X2BGR10LE)
            {
                if (!FillYuvFromRgb10Pq(pixels, srcStride)) return false;
            }
            else
            {
                if (!EnsureSwsContext(inputFormat)) return false;
                const uint8_t* srcSlices[4] = {pixels, nullptr, nullptr, nullptr};
                int srcLinesizes[4] = {srcStride, 0, 0, 0};
                if (sws_scale(m_SwsCtx, srcSlices, srcLinesizes, 0, m_SrcHeight,
                              m_YuvFrame->data, m_YuvFrame->linesize) != m_OutHeight)
                {
                    return false;
                }
            }
            if (m_HardwareFrame && !nv12Texture && !PrepareHardwareFrame(nullptr)) return false;
            m_ConvertedPixelRevision = pixelRevision;
        }

        const bool forcedIdr = m_ForceIdr.exchange(false);
        AVFrame* submitFrame = m_HardwareFrame ? m_HardwareFrame : m_YuvFrame;
        submitFrame->pts = m_Pts++;
        if (forcedIdr) m_PendingForcedPts = submitFrame->pts;
        if (forcedIdr)
        {
            submitFrame->pict_type = AV_PICTURE_TYPE_I;
            submitFrame->flags |= AV_FRAME_FLAG_KEY;
        }
        else
        {
            submitFrame->pict_type = AV_PICTURE_TYPE_NONE;
            submitFrame->flags &= ~AV_FRAME_FLAG_KEY;
        }

        auto drainPackets = [&]() -> bool
        {
            while (true)
            {
                int r = avcodec_receive_packet(m_CodecCtx, m_Pkt);
                if (r == AVERROR(EAGAIN) || r == AVERROR_EOF)
                {
                    return true;
                }
                if (r < 0)
                {
                    OSM_LOG_WARN("HostVideoEncoder(%s) avcodec_receive_packet failed: %d", m_EncoderName.c_str(), r);
                    return false;
                }

                EncodedPacket pkt;
                const bool avKey = (m_Pkt->flags & AV_PKT_FLAG_KEY) != 0;
                bool isKey = avKey;
                if (!avKey && (m_CodecId == proto::VideoCodecId::H264 || m_CodecId == proto::VideoCodecId::HEVC))
                {
                    const AnnexBFrameInfo nalInfo = InspectAnnexBFrame(
                        m_CodecId, m_Pkt->data, static_cast<size_t>(m_Pkt->size));
                    if (nalInfo.hasIdr || (nalInfo.hasCraOrBla && m_CodecCtx->max_b_frames == 0))
                    {
                        isKey = true;
                    }
                }
                pkt.isKeyFrame = isKey;
                pkt.codecId = m_CodecId;
                if (isKey)
                {
                    m_ConsecutiveForcedIdrMisses = 0;
                }
                // Hardware encoders return packets one or more frames late, so judge a forced IDR
                // by the packet of the forced frame itself, not by whatever the same call drained.
                if (m_PendingForcedPts >= 0 &&
                    (m_Pkt->pts == AV_NOPTS_VALUE || m_Pkt->pts >= m_PendingForcedPts))
                {
                    m_PendingForcedPts = -1;
                    if (!isKey)
                    {
                        ++m_ForcedIdrMissCount;
                        ++m_ConsecutiveForcedIdrMisses;
                        if (m_ForcedIdrMissCount <= 5 || (m_ForcedIdrMissCount % 25) == 0)
                        {
                            OSM_LOG_WARN(
                                "HostVideoEncoder(%s) forced IDR emitted non-keyframe packet (size=%dB, misses=%u, consec=%u)",
                                m_EncoderName.c_str(), m_Pkt->size, m_ForcedIdrMissCount,
                                m_ConsecutiveForcedIdrMisses);
                        }
                        // Retry up to 3 consecutive misses so transient IDR drops don't stall for a full GOP
                        if (m_ConsecutiveForcedIdrMisses <= 3) m_ForceIdr.store(true);
                    }
                }
                if (pkt.isKeyFrame && (m_CodecId == proto::VideoCodecId::H264 || m_CodecId ==
                    proto::VideoCodecId::HEVC))
                {
                    std::vector<uint8_t> inlinePs;
                    if (ExtractAnnexBParamSets(m_CodecId, m_Pkt->data, static_cast<size_t>(m_Pkt->size), inlinePs))
                    {
                        m_CachedParamSets = std::move(inlinePs);
                        pkt.data.assign(m_Pkt->data, m_Pkt->data + m_Pkt->size);
                    }
                    else if (!m_CachedParamSets.empty())
                    {
                        pkt.data.reserve(m_CachedParamSets.size() + static_cast<size_t>(m_Pkt->size));
                        pkt.data.insert(pkt.data.end(), m_CachedParamSets.begin(), m_CachedParamSets.end());
                        pkt.data.insert(pkt.data.end(), m_Pkt->data, m_Pkt->data + m_Pkt->size);
                    }
                    else
                    {
                        pkt.data.assign(m_Pkt->data, m_Pkt->data + m_Pkt->size);
                    }
                }
                else
                {
                    pkt.data.assign(m_Pkt->data, m_Pkt->data + m_Pkt->size);
                }
                outPackets.push_back(std::move(pkt));
                av_packet_unref(m_Pkt);
            }
        };

        int err = avcodec_send_frame(m_CodecCtx, submitFrame);
        if (err == AVERROR(EAGAIN))
        {
            if (!drainPackets())
            {
                if (forcedIdr) m_ForceIdr.store(true);
                return false;
            }
            err = avcodec_send_frame(m_CodecCtx, submitFrame);
        }
        if (err < 0)
        {
            // Never endlessly re-arm forcedIdr on AVERROR_INVALIDDATA (e.g. oneVPL FrameType:0 trap)
            if (forcedIdr && err != AVERROR_INVALIDDATA) m_ForceIdr.store(true);
            if (err == AVERROR(EAGAIN))
            {
                drainPackets();
                return !outPackets.empty();
            }
            OSM_LOG_WARN("HostVideoEncoder(%s) avcodec_send_frame failed: %d", m_EncoderName.c_str(), err);
            return false;
        }

        if (!drainPackets())
        {
            return false;
        }

        return true;
    }
}
