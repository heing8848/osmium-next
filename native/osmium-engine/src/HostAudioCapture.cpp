#include "HostAudioCapture.h"
#include "UsbIpVirtualDevices.h"

extern "C" {
#include <libavutil/opt.h>
}

#include <algorithm>
#include <cmath>
#include <cstring>

#pragma comment(lib, "ole32.lib")

namespace osmium
{
    using Microsoft::WRL::ComPtr;

    namespace
    {
        // Smooth soft-knee limiter above 0.92f so transient Windows mixer overshoots
        // never hard-clip into crackling artifacts.
        inline float SoftLimitSample(float x)
        {
            const float ax = std::fabs(x);
            if (ax <= 0.92f) return x;
            const float excess = ax - 0.92f;
            const float shaped = 0.92f + 0.075f * std::tanh(excess / 0.075f);
            return (x < 0.0f) ? -shaped : shaped;
        }
    }

    HostAudioCapture::~HostAudioCapture()
    {
        Stop();
    }

    void HostAudioCapture::SetTargetBitrateKbps(int kbps)
    {
        int clamped = std::clamp(kbps, 64, 320);
        m_TargetBitrateKbps.store(clamped, std::memory_order_release);
    }

    void HostAudioCapture::SetExpectedLossPerc(int perc)
    {
        int clamped = std::clamp(perc, 0, 30);
        m_ExpectedLossPerc.store(clamped, std::memory_order_release);
    }

    bool HostAudioCapture::Start(EncodedAudioCallback callback)
    {
        std::lock_guard<std::mutex> lock(m_LifecycleMutex);
        m_StopFlag.store(true, std::memory_order_release);
        if (m_Thread.joinable())
        {
            if (m_Thread.get_id() == std::this_thread::get_id()) m_Thread.detach();
            else m_Thread.join();
        }
        if (m_Swr)
        {
            swr_free(&m_Swr);
            m_Swr = nullptr;
        }
        if (m_Opus)
        {
            opus_encoder_destroy(m_Opus);
            m_Opus = nullptr;
        }
        m_Callback = std::move(callback);
        m_StopFlag.store(false, std::memory_order_release);
        m_Thread = std::thread(&HostAudioCapture::CaptureThreadProc, this);
        return true;
    }

    void HostAudioCapture::Stop()
    {
        m_StopFlag.store(true, std::memory_order_release);
        std::lock_guard<std::mutex> lock(m_LifecycleMutex);
        if (m_Thread.joinable())
        {
            if (m_Thread.get_id() == std::this_thread::get_id()) m_Thread.detach();
            else m_Thread.join();
        }
        if (m_Swr)
        {
            swr_free(&m_Swr);
            m_Swr = nullptr;
        }
        if (m_Opus)
        {
            opus_encoder_destroy(m_Opus);
            m_Opus = nullptr;
        }
        ShutdownMicDecoder();
    }

    void HostAudioCapture::ShutdownMicDecoder()
    {
        std::lock_guard<std::mutex> lock(m_MicDecMutex);
        if (m_MicOpus)
        {
            opus_decoder_destroy(m_MicOpus);
            m_MicOpus = nullptr;
        }
        m_HasMicExpectedSeq = false;
        m_MicExpectedSeq = 0;
        m_LastMicPktMs = 0;
        m_MicRecoveredRedundant = 0;
        m_MicRecoveredFec = 0;
        m_MicConcealedPlc = 0;
        m_MicDroppedLate = 0;
        m_MicPcmBuf.clear();
        m_LoggedFirstMicPkt.store(false, std::memory_order_relaxed);
        m_LoggedFirstMicNonSilent.store(false, std::memory_order_relaxed);
        m_LoggedMicDrop.store(false, std::memory_order_relaxed);
        m_LoggedFirstMicRecovery.store(false, std::memory_order_relaxed);
    }

    void HostAudioCapture::PushClientMicOpus(
        const uint8_t* opusData,
        int len,
        int sampleRate,
        int channels,
        int sampleCount,
        uint32_t sequence,
        uint8_t flags,
        const uint8_t* redundantData,
        int redundantBytes)
    {
        if (!opusData || len <= 0)
        {
            return;
        }
        if (!m_VirtualDevices ||
            (!m_VirtualDevices->IsVirtualMicActive() && !m_VirtualDevices->IsVirtualMicAttached()))
        {
            if (!m_LoggedMicDrop.exchange(true, std::memory_order_relaxed))
            {
                OSM_LOG_WARN("HostAudioCapture dropped client mic Opus frame (%dB): virtual mic not attached yet", len);
            }
            return;
        }

        std::lock_guard<std::mutex> lock(m_MicDecMutex);
        const int normRate = (sampleRate > 0) ? sampleRate : 48000;
        const int normCh = (channels == 1) ? 1 : 2;
        if (!m_MicOpus || normRate != m_MicSampleRate || normCh != m_MicChannels)
        {
            if (m_MicOpus)
            {
                opus_decoder_destroy(m_MicOpus);
                m_MicOpus = nullptr;
            }
            int err = OPUS_OK;
            m_MicOpus = opus_decoder_create(normRate, normCh, &err);
            if (!m_MicOpus || err != OPUS_OK)
            {
                OSM_LOG_WARN("HostAudioCapture opus_decoder_create(mic, %dHz, %dch) failed: %d",
                             normRate, normCh, err);
                m_MicOpus = nullptr;
                return;
            }
            m_MicSampleRate = normRate;
            m_MicChannels = normCh;
            m_HasMicExpectedSeq = false;
        }

        const int frameSamples = (sampleCount > 0 && sampleCount <= 2880) ? sampleCount : 960;
        const int maxSamples = std::max(frameSamples, 1920);
        if (static_cast<int>(m_MicPcmBuf.size()) < maxSamples * 2)
        {
            m_MicPcmBuf.resize(static_cast<size_t>(maxSamples) * 2);
        }

        auto emitDecoded = [&](int decoded)
        {
            if (decoded <= 0) return;
            if (m_MicChannels == 1)
            {
                for (int i = decoded - 1; i >= 0; --i)
                {
                    int16_t s = m_MicPcmBuf[static_cast<size_t>(i)];
                    m_MicPcmBuf[static_cast<size_t>(i) * 2] = s;
                    m_MicPcmBuf[static_cast<size_t>(i) * 2 + 1] = s;
                }
            }

            if (!m_LoggedFirstMicPkt.load(std::memory_order_relaxed) ||
                !m_LoggedFirstMicNonSilent.load(std::memory_order_relaxed))
            {
                int peak = 0;
                for (int i = 0; i < decoded * 2; ++i)
                {
                    int v = std::abs(static_cast<int>(m_MicPcmBuf[static_cast<size_t>(i)]));
                    if (v > peak) peak = v;
                }
                if (!m_LoggedFirstMicPkt.exchange(true, std::memory_order_relaxed))
                {
                    OSM_LOG_INFO("HostAudioCapture received first client mic Opus frame (seq=%u, %d Hz, %d ch, %d samples, peak=%d, micActive=%d, hasRed=%d)",
                                 sequence, m_MicSampleRate, m_MicChannels, decoded, peak,
                                 m_VirtualDevices->IsVirtualMicActive() ? 1 : 0,
                                 (redundantData && redundantBytes > 0) ? 1 : 0);
                }
                if (peak > 16 && !m_LoggedFirstMicNonSilent.exchange(true, std::memory_order_relaxed))
                {
                    OSM_LOG_INFO("HostAudioCapture decoded first non-silent client mic frame (peak=%d, %d Hz, %d ch)",
                                 peak, m_MicSampleRate, m_MicChannels);
                }
            }

            m_VirtualDevices->PushMicPcm48kStereo(m_MicPcmBuf.data(), static_cast<size_t>(decoded));
        };

        const uint64_t nowMs = NowMillis();
        const bool isStreamStart = (flags & proto::kAudioFlagStreamStart) != 0;
        const bool hasRedundant = ((flags & proto::kAudioFlagHasPrevRedundant) != 0) &&
                                  redundantData != nullptr && redundantBytes > 0 && redundantBytes <= 1350;
        const bool idleGap = (m_LastMicPktMs > 0) && (nowMs >= m_LastMicPktMs + 800ULL);
        m_LastMicPktMs = nowMs;

        if (!m_HasMicExpectedSeq || isStreamStart || idleGap)
        {
            m_HasMicExpectedSeq = true;
            m_MicExpectedSeq = sequence;
        }

        const int32_t diff = static_cast<int32_t>(sequence - m_MicExpectedSeq);
        if (diff < 0)
        {
            // Out-of-order / duplicate packet: if far behind (>32 frames), assume sender restarted seq.
            if (diff < -32)
            {
                m_MicExpectedSeq = sequence;
            }
            else
            {
                m_MicDroppedLate++;
                return;
            }
        }
        else if (diff > 0)
        {
            if (diff <= 4)
            {
                // Conceal intermediate missing frames (seq - diff .. seq - 2) with Opus PLC
                for (int32_t m = 0; m < diff - 1; ++m)
                {
                    int plcDecoded = opus_decode(m_MicOpus, nullptr, 0, m_MicPcmBuf.data(), frameSamples, 0);
                    emitDecoded(plcDecoded);
                    m_MicConcealedPlc++;
                }

                // Recover the immediately preceding missing frame (seq - 1):
                // prefer bit-exact piggybacked redundant frame, else Opus Inband FEC.
                int recDecoded = 0;
                if (hasRedundant)
                {
                    recDecoded = opus_decode(m_MicOpus, redundantData, redundantBytes, m_MicPcmBuf.data(), maxSamples, 0);
                    if (recDecoded > 0) m_MicRecoveredRedundant++;
                }
                else
                {
                    recDecoded = opus_decode(m_MicOpus, opusData, len, m_MicPcmBuf.data(), frameSamples, 1);
                    if (recDecoded > 0) m_MicRecoveredFec++;
                }
                if (recDecoded > 0)
                {
                    emitDecoded(recDecoded);
                    if (!m_LoggedFirstMicRecovery.exchange(true, std::memory_order_relaxed))
                    {
                        OSM_LOG_INFO("HostAudioCapture recovered missing client mic frame (gap=%d, mode=%s, seq=%u)",
                                     diff, hasRedundant ? "prev-redundant" : "opus-fec", sequence);
                    }
                }
                else
                {
                    int plcDecoded = opus_decode(m_MicOpus, nullptr, 0, m_MicPcmBuf.data(), frameSamples, 0);
                    emitDecoded(plcDecoded);
                    m_MicConcealedPlc++;
                }
            }
            else if (diff > 24)
            {
                // Large sequence jump (e.g. sender restarted): resync cleanly without long synthetic PLC.
                m_MicExpectedSeq = sequence;
            }
            else
            {
                // Moderate burst gap (5..24 frames): conceal up to 2 frames + recover seq-1 if redundant available.
                for (int m = 0; m < 2; ++m)
                {
                    int plcDecoded = opus_decode(m_MicOpus, nullptr, 0, m_MicPcmBuf.data(), frameSamples, 0);
                    emitDecoded(plcDecoded);
                    m_MicConcealedPlc++;
                }
                if (hasRedundant)
                {
                    int recDecoded = opus_decode(m_MicOpus, redundantData, redundantBytes, m_MicPcmBuf.data(), maxSamples, 0);
                    if (recDecoded > 0)
                    {
                        emitDecoded(recDecoded);
                        m_MicRecoveredRedundant++;
                    }
                }
            }
        }

        int decoded = opus_decode(m_MicOpus, opusData, len, m_MicPcmBuf.data(), maxSamples, 0);
        emitDecoded(decoded);
        m_MicExpectedSeq = sequence + 1;
    }

    void HostAudioCapture::CaptureThreadProc()
    {
        // Deliberately avoid registering with Windows MMCSS ("Pro Audio") here:
        // keeping an MMCSS audio task active activates Windows NDIS NetworkThrottlingIndex
        // (10 pkt/ms cap) even while the host is silent.
        SetThreadPriority(GetCurrentThread(), THREAD_PRIORITY_ABOVE_NORMAL);
        HRESULT hrCom = CoInitializeEx(nullptr, COINIT_MULTITHREADED);

        int opusErr = OPUS_OK;
        // OPUS_APPLICATION_AUDIO preserves full stereo music/game psychacoustic fidelity
        // (instead of RESTRICTED_LOWDELAY which degraded timbre and broke FEC).
        m_Opus = opus_encoder_create(48000, 2, OPUS_APPLICATION_AUDIO, &opusErr);
        if (!m_Opus || opusErr != OPUS_OK)
        {
            OSM_LOG_ERROR("opus_encoder_create failed: %d", opusErr);
            if (SUCCEEDED(hrCom)) CoUninitialize();
            return;
        }
        int appliedBitrateKbps = m_TargetBitrateKbps.load(std::memory_order_acquire);
        int appliedLossPerc = m_ExpectedLossPerc.load(std::memory_order_acquire);
        opus_encoder_ctl(m_Opus, OPUS_SET_BITRATE(appliedBitrateKbps * 1000));
        opus_encoder_ctl(m_Opus, OPUS_SET_COMPLEXITY(8));
        opus_encoder_ctl(m_Opus, OPUS_SET_MAX_BANDWIDTH(OPUS_BANDWIDTH_FULLBAND));
        opus_encoder_ctl(m_Opus, OPUS_SET_VBR(1));
        opus_encoder_ctl(m_Opus, OPUS_SET_VBR_CONSTRAINT(1));
        opus_encoder_ctl(m_Opus, OPUS_SET_INBAND_FEC(1));
        opus_encoder_ctl(m_Opus, OPUS_SET_PACKET_LOSS_PERC(appliedLossPerc));
        // Disable DTX so soft music passages / reverb tails never produce artificial gaps.
        opus_encoder_ctl(m_Opus, OPUS_SET_DTX(0));

        ComPtr<IMMDeviceEnumerator> enumerator;
        ComPtr<IMMDevice> device;
        ComPtr<IAudioClient> audioClient;
        ComPtr<IAudioCaptureClient> captureClient;
        WAVEFORMATEX* mixFmt = nullptr;
        std::wstring activeRenderDeviceId;
        uint64_t lastEndpointCheckMs = 0;
        HANDLE pollTimer = CreateWaitableTimerExW(nullptr, nullptr, 0x00000002 /*HIGH_RESOLUTION*/, TIMER_ALL_ACCESS);
        if (!pollTimer)
        {
            pollTimer = CreateWaitableTimerExW(nullptr, nullptr, 0, TIMER_ALL_ACCESS);
        }

        auto initWasapiLoopback = [&]() -> bool
        {
            if (mixFmt)
            {
                CoTaskMemFree(mixFmt);
                mixFmt = nullptr;
            }
            captureClient.Reset();
            if (audioClient)
            {
                audioClient->Stop();
                audioClient.Reset();
            }
            device.Reset();
            if (m_Swr)
            {
                swr_free(&m_Swr);
                m_Swr = nullptr;
            }

            if (FAILED(CoCreateInstance(__uuidof(MMDeviceEnumerator), nullptr, CLSCTX_ALL, IID_PPV_ARGS(&enumerator)))
                ||
                FAILED(enumerator->GetDefaultAudioEndpoint(eRender, eConsole, &device)) ||
                FAILED(
                    device->Activate(__uuidof(IAudioClient), CLSCTX_ALL, nullptr, reinterpret_cast<void**>(audioClient.
                        GetAddressOf()))) ||
                FAILED(audioClient->GetMixFormat(&mixFmt)) || !mixFmt)
            {
                return false;
            }

            activeRenderDeviceId.clear();
            {
                LPWSTR wid = nullptr;
                if (SUCCEEDED(device->GetId(&wid)) && wid)
                {
                    activeRenderDeviceId = wid;
                    CoTaskMemFree(wid);
                }
            }

            // Use a 100ms WASAPI loopback ring buffer (zero extra latency — WASAPI still
            // delivers packets every ~10ms engine period — while eliminating Windows loopback
            // DATA_DISCONTINUITY drops under scheduling jitter).
            if (FAILED(audioClient->Initialize(
                AUDCLNT_SHAREMODE_SHARED, AUDCLNT_STREAMFLAGS_LOOPBACK, 1000000, 0, mixFmt, nullptr)))
            {
                return false;
            }

            if (FAILED(audioClient->GetService(IID_PPV_ARGS(&captureClient))))
            {
                return false;
            }

            AVChannelLayout outLayout{}, inLayout{};
            av_channel_layout_default(&outLayout, 2);
            bool layoutSet = false;
            if (mixFmt->wFormatTag == WAVE_FORMAT_EXTENSIBLE)
            {
                const auto* ext = reinterpret_cast<const WAVEFORMATEXTENSIBLE*>(mixFmt);
                if (ext->dwChannelMask != 0 &&
                    av_channel_layout_from_mask(&inLayout, ext->dwChannelMask) == 0 &&
                    inLayout.nb_channels == mixFmt->nChannels)
                {
                    layoutSet = true;
                }
            }
            if (!layoutSet)
            {
                av_channel_layout_default(&inLayout, mixFmt->nChannels);
            }

            AVSampleFormat inSampleFmt = AV_SAMPLE_FMT_FLT;
            if (mixFmt->wFormatTag == WAVE_FORMAT_PCM ||
                (mixFmt->wFormatTag == WAVE_FORMAT_EXTENSIBLE &&
                    reinterpret_cast<const WAVEFORMATEXTENSIBLE*>(mixFmt)->SubFormat == KSDATAFORMAT_SUBTYPE_PCM))
            {
                inSampleFmt = (mixFmt->wBitsPerSample == 16) ? AV_SAMPLE_FMT_S16 : AV_SAMPLE_FMT_S32;
            }

            if (swr_alloc_set_opts2(&m_Swr, &outLayout, AV_SAMPLE_FMT_FLT, 48000,
                                    &inLayout, inSampleFmt, static_cast<int>(mixFmt->nSamplesPerSec), 0, nullptr) < 0)
            {
                return false;
            }
            // Do NOT set rematrix_maxval=1.0 on 5.1/7.1 endpoints (e.g. Steam/Boom 8ch): normalizing
            // worst-case 8ch sum attenuates stereo FL/FR by ~14 dB; SoftLimitSample() below prevents clipping.
            if (swr_init(m_Swr) < 0)
            {
                swr_free(&m_Swr);
                m_Swr = nullptr;
                return false;
            }

            if (FAILED(audioClient->Start()))
            {
                return false;
            }

            OSM_LOG_INFO("WASAPI loopback audio capture started (%u Hz, %u ch -> 48kHz Opus AUDIO %d kbps 20ms)",
                         mixFmt->nSamplesPerSec, mixFmt->nChannels, appliedBitrateKbps);
            return true;
        };

        bool wasapiReady = initWasapiLoopback();
        if (!wasapiReady)
        {
            OSM_LOG_WARN("WASAPI loopback endpoint initially unavailable");
        }

        constexpr int kFrameSamples = 960;
        constexpr size_t kFrameFloats = static_cast<size_t>(kFrameSamples) * 2;
        constexpr uint32_t kSilenceTailFrames = 75; // 1500ms trailing silence avoids re-priming during speech pauses
        std::vector<int16_t> vspkPcm(kFrameSamples * 2);
        std::vector<float> encodeFloatFrame(kFrameFloats);
        size_t vspkHave = 0;
        uint64_t vspkLastAudioMs = 0;
        bool loggedFirstVspkAudio = false;
        std::vector<float> pcmFifo;
        pcmFifo.reserve(kFrameFloats * 8);
        size_t fifoReadPos = 0;
        std::vector<float> resampled(4096 * 2);
        uint8_t opusBuf[1500]{};
        uint8_t prevOpusBuf[1500]{};
        int prevOpusLen = 0;
        bool prevVirtualMode = false;
        bool streamActive = false;
        uint32_t consecutiveSilentFrames = kSilenceTailFrames;

        auto applyDynamicEncoderParams = [&]()
        {
            const int desiredKbps = m_TargetBitrateKbps.load(std::memory_order_acquire);
            if (desiredKbps != appliedBitrateKbps)
            {
                appliedBitrateKbps = desiredKbps;
                opus_encoder_ctl(m_Opus, OPUS_SET_BITRATE(appliedBitrateKbps * 1000));
            }
            const int desiredLoss = m_ExpectedLossPerc.load(std::memory_order_acquire);
            if (desiredLoss != appliedLossPerc)
            {
                appliedLossPerc = desiredLoss;
                opus_encoder_ctl(m_Opus, OPUS_SET_PACKET_LOSS_PERC(appliedLossPerc));
            }
        };

        auto emitEncodedFloatFrame = [&](const float* srcFloats, uint64_t captureTimeUs, bool frameSilent)
        {
            if (m_Paused.load(std::memory_order_acquire))
            {
                streamActive = false;
                prevOpusLen = 0;
                consecutiveSilentFrames = kSilenceTailFrames;
                return;
            }

            if (!frameSilent)
            {
                consecutiveSilentFrames = 0;
            }
            else if (consecutiveSilentFrames < kSilenceTailFrames)
            {
                consecutiveSilentFrames++;
            }

            const bool shouldEmit = (!frameSilent || consecutiveSilentFrames <= kSilenceTailFrames) &&
                                    (streamActive || !frameSilent);
            if (!shouldEmit)
            {
                streamActive = false;
                prevOpusLen = 0;
                return;
            }

            applyDynamicEncoderParams();

            for (size_t i = 0; i < kFrameFloats; ++i)
            {
                encodeFloatFrame[i] = SoftLimitSample(srcFloats[i]);
            }

            int encoded = opus_encode_float(
                m_Opus,
                encodeFloatFrame.data(),
                kFrameSamples,
                opusBuf,
                sizeof(opusBuf));

            if (encoded > 0 && m_Callback)
            {
                uint8_t aFlags = 0;
                if (!streamActive)
                {
                    aFlags |= proto::kAudioFlagStreamStart;
                    prevOpusLen = 0;
                }
                const bool isTailEnd = (frameSilent && consecutiveSilentFrames == kSilenceTailFrames);
                if (isTailEnd)
                {
                    aFlags |= proto::kAudioFlagSilenceEnd;
                }

                const uint8_t* redPtr = nullptr;
                int redLen = 0;
                if (m_RedundancyEnabled.load(std::memory_order_acquire) &&
                    prevOpusLen > 0 &&
                    (aFlags & proto::kAudioFlagStreamStart) == 0 &&
                    (encoded + prevOpusLen) <= 1320)
                {
                    aFlags |= proto::kAudioFlagHasPrevRedundant;
                    redPtr = prevOpusBuf;
                    redLen = prevOpusLen;
                }

                m_Callback(opusBuf, encoded, kFrameSamples, captureTimeUs, aFlags, redPtr, redLen);

                if (isTailEnd)
                {
                    streamActive = false;
                    prevOpusLen = 0;
                }
                else
                {
                    streamActive = true;
                    if (encoded <= static_cast<int>(sizeof(prevOpusBuf)))
                    {
                        memcpy(prevOpusBuf, opusBuf, static_cast<size_t>(encoded));
                        prevOpusLen = encoded;
                    }
                    else
                    {
                        prevOpusLen = 0;
                    }
                }
            }
        };

        auto waitShort = [&](int ms)
        {
            if (pollTimer)
            {
                LARGE_INTEGER due{};
                due.QuadPart = -static_cast<LONGLONG>(ms) * 10000LL;
                if (SetWaitableTimer(pollTimer, &due, 0, nullptr, nullptr, FALSE))
                {
                    WaitForSingleObject(pollTimer, static_cast<DWORD>(ms + 5));
                    return;
                }
            }
            Sleep(static_cast<DWORD>(ms));
        };

        while (!m_StopFlag.load(std::memory_order_acquire))
        {
            bool virtSpeakerActive = m_VirtualDevices &&
                m_VirtualDevices->IsVirtualSpeakerActive() &&
                m_VirtualDevices->IsHostPlaybackRoutedToVirtualSpeaker();

            if (virtSpeakerActive)
            {
                if (!prevVirtualMode)
                {
                    prevVirtualMode = true;
                    // Stop & release idle WASAPI loopback client while reading directly from Virtual Speaker
                    if (audioClient) audioClient->Stop();
                    captureClient.Reset();
                    audioClient.Reset();
                    activeRenderDeviceId.clear();
                    wasapiReady = false;
                    pcmFifo.clear();
                    fifoReadPos = 0;
                    vspkHave = 0;
                    vspkLastAudioMs = NowMillis();
                    streamActive = false;
                    prevOpusLen = 0;
                    consecutiveSilentFrames = kSilenceTailFrames;
                    OSM_LOG_INFO(
                        "HostAudioCapture reading directly from Osmium Virtual Speaker USB/IP sink (host muted)");
                }

                size_t need = static_cast<size_t>(kFrameSamples) - vspkHave;
                size_t got = m_VirtualDevices->PopSpeakerPcm48kStereo(vspkPcm.data() + vspkHave * 2, need);
                vspkHave += got;
                if (got > 0)
                {
                    vspkLastAudioMs = NowMillis();
                }

                if (vspkHave >= static_cast<size_t>(kFrameSamples))
                {
                    const uint64_t nowUs = NowMicros();
                    const uint64_t captureTimeUs = (nowUs > 20000ULL) ? (nowUs - 20000ULL) : nowUs;
                    bool frameSilent = true;
                    for (size_t i = 0; i < kFrameFloats; ++i)
                    {
                        float f = static_cast<float>(vspkPcm[i]) / 32768.0f;
                        encodeFloatFrame[i] = f;
                        if (frameSilent && std::fabs(f) > 3e-5f)
                        {
                            frameSilent = false;
                        }
                    }
                    vspkHave = 0;
                    if (!frameSilent && !loggedFirstVspkAudio)
                    {
                        loggedFirstVspkAudio = true;
                        OSM_LOG_INFO("HostAudioCapture captured first non-silent audio frame from Osmium Virtual Speaker USB/IP sink");
                    }
                    emitEncodedFloatFrame(encodeFloatFrame.data(), captureTimeUs, frameSilent);
                }
                else
                {
                    const uint64_t nowMs = NowMillis();
                    if (streamActive && (nowMs - vspkLastAudioMs) >= 60ULL)
                    {
                        // Windows stopped ISO OUT (Alt 0 / app paused): emit clean silence tail so
                        // client receives kAudioFlagSilenceEnd without PLC stalls or leftover fragments.
                        vspkHave = 0;
                        std::fill(encodeFloatFrame.begin(), encodeFloatFrame.end(), 0.0f);
                        const uint64_t nowUs = NowMicros();
                        const uint64_t captureTimeUs = (nowUs > 20000ULL) ? (nowUs - 20000ULL) : nowUs;
                        emitEncodedFloatFrame(encodeFloatFrame.data(), captureTimeUs, true);
                        waitShort(18);
                    }
                    else
                    {
                        waitShort(4);
                    }
                }
                continue;
            }

            if (prevVirtualMode)
            {
                prevVirtualMode = false;
                vspkHave = 0;
                streamActive = false;
                prevOpusLen = 0;
                consecutiveSilentFrames = kSilenceTailFrames;
                Sleep(120);
                wasapiReady = initWasapiLoopback();
            }

            if (!wasapiReady || !captureClient)
            {
                Sleep(200);
                wasapiReady = initWasapiLoopback();
                continue;
            }

            UINT32 packetLength = 0;
            if (FAILED(captureClient->GetNextPacketSize(&packetLength)))
            {
                wasapiReady = initWasapiLoopback();
                Sleep(30);
                continue;
            }

            if (packetLength == 0)
            {
                const uint64_t nowMs = NowMillis();
                if (nowMs - lastEndpointCheckMs >= 1500ULL && enumerator)
                {
                    lastEndpointCheckMs = nowMs;
                    ComPtr<IMMDevice> curDef;
                    if (SUCCEEDED(enumerator->GetDefaultAudioEndpoint(eRender, eConsole, &curDef)) && curDef)
                    {
                        LPWSTR wid = nullptr;
                        if (SUCCEEDED(curDef->GetId(&wid)) && wid)
                        {
                            std::wstring newId(wid);
                            CoTaskMemFree(wid);
                            if (!newId.empty() && newId != activeRenderDeviceId)
                            {
                                OSM_LOG_INFO("Host default render endpoint changed; rebinding WASAPI loopback");
                                wasapiReady = initWasapiLoopback();
                                continue;
                            }
                        }
                    }
                }
                waitShort(3);
                continue;
            }

            while (packetLength > 0 && !m_StopFlag.load(std::memory_order_acquire))
            {
                BYTE* pData = nullptr;
                UINT32 numFrames = 0;
                DWORD flags = 0;
                if (FAILED(captureClient->GetBuffer(&pData, &numFrames, &flags, nullptr, nullptr)))
                {
                    break;
                }
                const uint64_t captureNowUs = NowMicros();

                if (numFrames > 0)
                {
                    if (m_Paused.load(std::memory_order_acquire))
                    {
                        pcmFifo.clear();
                        fifoReadPos = 0;
                        streamActive = false;
                        prevOpusLen = 0;
                        consecutiveSilentFrames = kSilenceTailFrames;
                    }
                    else if (flags & AUDCLNT_BUFFERFLAGS_SILENT)
                    {
                        if (streamActive || consecutiveSilentFrames < kSilenceTailFrames)
                        {
                            size_t outCount = static_cast<size_t>((uint64_t(numFrames) * 48000ULL) / mixFmt->nSamplesPerSec);
                            pcmFifo.insert(pcmFifo.end(), outCount * 2, 0.0f);
                        }
                    }
                    else
                    {
                        const uint8_t* inPtr[1] = {pData};
                        int maxOut = static_cast<int>(swr_get_out_samples(m_Swr, static_cast<int>(numFrames))) + 64;
                        if (static_cast<int>(resampled.size()) < maxOut * 2)
                        {
                            resampled.resize(static_cast<size_t>(maxOut) * 2);
                        }
                        uint8_t* outPtr[1] = {reinterpret_cast<uint8_t*>(resampled.data())};
                        int converted = swr_convert(m_Swr, outPtr, maxOut, inPtr, static_cast<int>(numFrames));
                        if (converted > 0)
                        {
                            pcmFifo.insert(pcmFifo.end(), resampled.data(),
                                           resampled.data() + static_cast<size_t>(converted) * 2);
                        }
                    }
                }

                captureClient->ReleaseBuffer(numFrames);

                // Click-free crossfade backlog trim only if WASAPI delivered a severe late burst (> 120ms).
                const size_t avail = pcmFifo.size() - fifoReadPos;
                if (avail > kFrameFloats * 6)
                {
                    const size_t targetPos = pcmFifo.size() - kFrameFloats * 2;
                    constexpr size_t kCrossfadeSamples = 192; // 4ms @ 48kHz
                    if (targetPos >= fifoReadPos + kCrossfadeSamples * 2 &&
                        targetPos + kCrossfadeSamples * 2 <= pcmFifo.size())
                    {
                        for (size_t s = 0; s < kCrossfadeSamples; ++s)
                        {
                            const float alpha = static_cast<float>(s) / static_cast<float>(kCrossfadeSamples);
                            const size_t oldIdx = fifoReadPos + s * 2;
                            const size_t newIdx = targetPos + s * 2;
                            pcmFifo[newIdx] = pcmFifo[oldIdx] * (1.0f - alpha) + pcmFifo[newIdx] * alpha;
                            pcmFifo[newIdx + 1] = pcmFifo[oldIdx + 1] * (1.0f - alpha) + pcmFifo[newIdx + 1] * alpha;
                        }
                    }
                    fifoReadPos = targetPos;
                }

                while (pcmFifo.size() - fifoReadPos >= kFrameFloats)
                {
                    const float* framePtr = pcmFifo.data() + fifoReadPos;
                    const uint64_t remainingSamples = static_cast<uint64_t>((pcmFifo.size() - fifoReadPos) / 2);
                    const uint64_t offsetUs = (remainingSamples * 1000000ULL) / 48000ULL;
                    const uint64_t frameCaptureUs = (captureNowUs > offsetUs) ? (captureNowUs - offsetUs) : captureNowUs;

                    bool frameSilent = true;
                    for (size_t i = 0; i < kFrameFloats; i += 2)
                    {
                        if (std::fabs(framePtr[i]) > 3e-5f || std::fabs(framePtr[i + 1]) > 3e-5f)
                        {
                            frameSilent = false;
                            break;
                        }
                    }

                    emitEncodedFloatFrame(framePtr, frameCaptureUs, frameSilent);
                    fifoReadPos += kFrameFloats;
                }

                if (fifoReadPos == pcmFifo.size())
                {
                    pcmFifo.clear();
                    fifoReadPos = 0;
                }
                else if (fifoReadPos >= kFrameFloats * 4)
                {
                    pcmFifo.erase(pcmFifo.begin(), pcmFifo.begin() + static_cast<ptrdiff_t>(fifoReadPos));
                    fifoReadPos = 0;
                }

                if (FAILED(captureClient->GetNextPacketSize(&packetLength))) break;
            }
        }

        if (pollTimer) CloseHandle(pollTimer);
        if (mixFmt) CoTaskMemFree(mixFmt);
        captureClient.Reset();
        if (audioClient) audioClient->Stop();
        audioClient.Reset();
        device.Reset();
        enumerator.Reset();
        if (SUCCEEDED(hrCom)) CoUninitialize();
    }
}
