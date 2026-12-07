#include "OhosAudioEngine.h"
#include "PlatformLog.h"

#include <algorithm>
#include <cstring>

#define LOGI(...) OSMIUM_LOGI("OsmiumOhosAudio", __VA_ARGS__)
#define LOGW(...) OSMIUM_LOGW("OsmiumOhosAudio", __VA_ARGS__)
#define LOGE(...) OSMIUM_LOGE("OsmiumOhosAudio", __VA_ARGS__)

namespace osmium::mobile
{
    OhosAudioEngine::~OhosAudioEngine()
    {
        StopAll();
    }

    void OhosAudioEngine::SetMuted(bool muted)
    {
        m_Muted.store(muted, std::memory_order_relaxed);
        if (muted)
        {
            const uint32_t w = m_RingWriteFrame.load(std::memory_order_acquire);
            m_RingReadFrame.store(w, std::memory_order_release);
        }
    }

    void OhosAudioEngine::NotifyVideoFrameRendered(uint64_t /*hostCaptureTimeUs*/, uint64_t /*clientRenderTimeUs*/)
    {
    }

    void OhosAudioEngine::RecordClockOffset(int64_t /*clockOffsetUs*/, uint32_t /*rttUs*/)
    {
    }

    void OhosAudioEngine::GetAudioTelemetry(
        uint16_t& outLossPermille,
        uint16_t& outJitterMs,
        uint16_t& outBufferMs) const
    {
        outLossPermille = 0;
        outJitterMs = 8;
        outBufferMs = m_TelemetryBufferMs.load(std::memory_order_relaxed);
    }

    int32_t OhosAudioEngine::OnWriteData(
        OH_AudioRenderer* /*renderer*/,
        void* userData,
        void* buffer,
        int32_t length)
    {
        auto* self = static_cast<OhosAudioEngine*>(userData);
        if (!self || !buffer || length <= 0) return 0;

        const uint8_t ch = std::max<uint8_t>(1, self->m_PlayChannels.load(std::memory_order_relaxed));
        const uint32_t framesWanted = static_cast<uint32_t>(length) / (sizeof(float) * ch);
        auto* out = static_cast<float*>(buffer);

        if (self->m_Muted.load(std::memory_order_relaxed) || !self->m_PlayRunning.load(std::memory_order_acquire))
        {
            std::memset(out, 0, static_cast<size_t>(length));
            return 0;
        }

        uint32_t r = self->m_RingReadFrame.load(std::memory_order_relaxed);
        const uint32_t w = self->m_RingWriteFrame.load(std::memory_order_acquire);
        const uint32_t avail = w - r;
        const uint32_t toRead = std::min(framesWanted, avail);

        for (uint32_t i = 0; i < toRead; ++i)
        {
            const uint32_t slot = ((r + i) & kRingFrameMask) * 2;
            for (uint8_t c = 0; c < ch; ++c)
            {
                out[i * ch + c] = self->m_PcmRing[slot + std::min<uint8_t>(c, 1)];
            }
        }
        if (toRead < framesWanted)
        {
            std::memset(out + toRead * ch, 0, (framesWanted - toRead) * sizeof(float) * ch);
        }
        self->m_RingReadFrame.store(r + toRead, std::memory_order_release);
        const uint32_t sr = std::max<uint32_t>(8000, self->m_PlaySampleRate);
        self->m_TelemetryBufferMs.store(
            static_cast<uint16_t>(((avail - toRead) * 1000U) / sr),
            std::memory_order_relaxed);
        return 0;
    }

    bool OhosAudioEngine::EnsurePlaybackLocked(uint16_t sampleRate, uint8_t channels)
    {
        const uint16_t sr = (sampleRate == 48000 || sampleRate == 24000 || sampleRate == 16000) ? sampleRate : 48000;
        const uint8_t ch = (channels == 1) ? 1 : 2;
        if (m_Renderer && m_Decoder && m_PlaySampleRate == sr && m_PlayChannels.load(std::memory_order_relaxed) == ch)
        {
            return true;
        }

        StopPlaybackLocked();

        int opusErr = OPUS_OK;
        m_Decoder = opus_decoder_create(sr, ch, &opusErr);
        if (!m_Decoder || opusErr != OPUS_OK)
        {
            LOGE("opus_decoder_create failed (%d)", opusErr);
            m_Decoder = nullptr;
            return false;
        }

        m_PcmRing.assign(kRingFrames * 2, 0.0f);
        m_DecodeScratch.resize(5760 * 2, 0.0f);
        m_RingReadFrame.store(0, std::memory_order_release);
        m_RingWriteFrame.store(0, std::memory_order_release);
        m_PlaySampleRate = sr;
        m_PlayChannels.store(ch, std::memory_order_release);

        OH_AudioStreamBuilder* builder = nullptr;
        if (OH_AudioStreamBuilder_Create(&builder, AUDIOSTREAM_TYPE_RENDERER) != AUDIOSTREAM_SUCCESS || !builder)
        {
            StopPlaybackLocked();
            return false;
        }
        OH_AudioStreamBuilder_SetSamplingRate(builder, sr);
        OH_AudioStreamBuilder_SetChannelCount(builder, ch);
        OH_AudioStreamBuilder_SetSampleFormat(builder, AUDIOSTREAM_SAMPLE_F32LE);
        OH_AudioStreamBuilder_SetEncodingType(builder, AUDIOSTREAM_ENCODING_TYPE_RAW);
        OH_AudioStreamBuilder_SetRendererInfo(builder, AUDIOSTREAM_USAGE_GAME);
        OH_AudioStreamBuilder_SetLatencyMode(builder, AUDIOSTREAM_LATENCY_MODE_FAST);

        OH_AudioRenderer_Callbacks cbs{};
        cbs.OH_AudioRenderer_OnWriteData = &OhosAudioEngine::OnWriteData;
        OH_AudioStreamBuilder_SetRendererCallback(builder, cbs, this);

        OH_AudioStream_Result res = OH_AudioStreamBuilder_GenerateRenderer(builder, &m_Renderer);
        OH_AudioStreamBuilder_Destroy(builder);
        if (res != AUDIOSTREAM_SUCCESS || !m_Renderer)
        {
            LOGE("OH_AudioStreamBuilder_GenerateRenderer failed (%d)", static_cast<int>(res));
            StopPlaybackLocked();
            return false;
        }

        m_PlayRunning.store(true, std::memory_order_release);
        if (OH_AudioRenderer_Start(m_Renderer) != AUDIOSTREAM_SUCCESS)
        {
            LOGE("OH_AudioRenderer_Start failed");
            StopPlaybackLocked();
            return false;
        }
        LOGI("OHAudio playback started (%u Hz, %u ch)", sr, ch);
        return true;
    }

    void OhosAudioEngine::StopPlaybackLocked()
    {
        m_PlayRunning.store(false, std::memory_order_release);
        if (m_Renderer)
        {
            OH_AudioRenderer_Stop(m_Renderer);
            OH_AudioRenderer_Release(m_Renderer);
            m_Renderer = nullptr;
        }
        if (m_Decoder)
        {
            opus_decoder_destroy(m_Decoder);
            m_Decoder = nullptr;
        }
        m_PlaySampleRate = 0;
        m_HasLastSeq = false;
    }

    void OhosAudioEngine::PushOpusFrame(
        const uint8_t* data,
        uint16_t bytes,
        uint16_t sampleRate,
        uint8_t channels,
        uint16_t sampleCount,
        uint32_t sequence,
        uint64_t /*captureTimeUs*/,
        uint8_t /*flags*/,
        const uint8_t* redundantData,
        uint16_t redundantBytes)
    {
        if (!data || bytes == 0 || m_Muted.load(std::memory_order_relaxed)) return;

        std::lock_guard<std::mutex> lock(m_PlayMutex);
        if (!EnsurePlaybackLocked(sampleRate, channels)) return;

        const uint8_t ch = m_PlayChannels.load(std::memory_order_relaxed);
        const int maxFrames = std::clamp<int>(sampleCount > 0 ? sampleCount : 960, 120, 5760);

        auto decodeAndPush = [&](const uint8_t* pkt, uint16_t pktLen)
        {
            int decoded = opus_decode_float(
                m_Decoder,
                pkt,
                static_cast<opus_int32>(pktLen),
                m_DecodeScratch.data(),
                maxFrames,
                0);
            if (decoded <= 0) return;

            uint32_t w = m_RingWriteFrame.load(std::memory_order_relaxed);
            const uint32_t r = m_RingReadFrame.load(std::memory_order_acquire);
            const uint32_t used = w - r;
            const uint32_t maxKeep = (m_PlaySampleRate * 180U) / 1000U;
            if (used > maxKeep)
            {
                m_RingReadFrame.store(w - (m_PlaySampleRate * 40U) / 1000U, std::memory_order_release);
            }
            for (int i = 0; i < decoded; ++i)
            {
                const uint32_t slot = ((w + static_cast<uint32_t>(i)) & kRingFrameMask) * 2;
                const float l = std::clamp(m_DecodeScratch[i * ch], -1.0f, 1.0f);
                const float rSample = (ch >= 2) ? std::clamp(m_DecodeScratch[i * ch + 1], -1.0f, 1.0f) : l;
                m_PcmRing[slot] = l;
                m_PcmRing[slot + 1] = rSample;
            }
            m_RingWriteFrame.store(w + static_cast<uint32_t>(decoded), std::memory_order_release);
        };

        if (m_HasLastSeq && sequence == m_LastSeq + 2 && redundantData && redundantBytes > 0)
        {
            decodeAndPush(redundantData, redundantBytes);
        }
        decodeAndPush(data, bytes);
        m_LastSeq = sequence;
        m_HasLastSeq = true;
    }

    int32_t OhosAudioEngine::OnReadData(
        OH_AudioCapturer* /*capturer*/,
        void* userData,
        void* buffer,
        int32_t length)
    {
        auto* self = static_cast<OhosAudioEngine*>(userData);
        if (!self || !buffer || length <= 0 || !self->m_MicRunning.load(std::memory_order_acquire)) return 0;

        const size_t samples = static_cast<size_t>(length) / sizeof(int16_t);
        const auto* pcm = static_cast<const int16_t*>(buffer);
        self->m_MicAccum.insert(self->m_MicAccum.end(), pcm, pcm + samples);
        constexpr size_t kFrameSamples = 960;
        while (self->m_MicAccum.size() - self->m_MicReadPos >= kFrameSamples)
        {
            if (self->m_Encoder && self->m_MicCb)
            {
                int encoded = opus_encode(
                    self->m_Encoder,
                    self->m_MicAccum.data() + self->m_MicReadPos,
                    static_cast<int>(kFrameSamples),
                    self->m_MicOutBuf,
                    static_cast<opus_int32>(sizeof(self->m_MicOutBuf)));
                if (encoded > 0)
                {
                    self->m_MicCb(
                        self->m_MicOutBuf,
                        static_cast<uint16_t>(encoded),
                        48000,
                        1,
                        static_cast<uint16_t>(kFrameSamples));
                }
            }
            self->m_MicReadPos += kFrameSamples;
        }
        if (self->m_MicReadPos >= 4096)
        {
            self->m_MicAccum.erase(
                self->m_MicAccum.begin(),
                self->m_MicAccum.begin() + static_cast<std::ptrdiff_t>(self->m_MicReadPos));
            self->m_MicReadPos = 0;
        }
        return 0;
    }

    bool OhosAudioEngine::StartMicCapture(MicFrameCallback callback)
    {
        std::lock_guard<std::mutex> lock(m_MicMutex);
        if (m_MicRunning.load(std::memory_order_acquire))
        {
            m_MicCb = std::move(callback);
            return true;
        }

        int err = OPUS_OK;
        m_Encoder = opus_encoder_create(48000, 1, OPUS_APPLICATION_VOIP, &err);
        if (!m_Encoder || err != OPUS_OK)
        {
            m_Encoder = nullptr;
            return false;
        }
        opus_encoder_ctl(m_Encoder, OPUS_SET_BITRATE(32000));
        opus_encoder_ctl(m_Encoder, OPUS_SET_INBAND_FEC(1));
        opus_encoder_ctl(m_Encoder, OPUS_SET_PACKET_LOSS_PERC(10));

        m_MicCb = std::move(callback);
        m_MicAccum.clear();
        m_MicReadPos = 0;

        OH_AudioStreamBuilder* builder = nullptr;
        if (OH_AudioStreamBuilder_Create(&builder, AUDIOSTREAM_TYPE_CAPTURER) != AUDIOSTREAM_SUCCESS || !builder)
        {
            opus_encoder_destroy(m_Encoder);
            m_Encoder = nullptr;
            return false;
        }
        OH_AudioStreamBuilder_SetSamplingRate(builder, 48000);
        OH_AudioStreamBuilder_SetChannelCount(builder, 1);
        OH_AudioStreamBuilder_SetSampleFormat(builder, AUDIOSTREAM_SAMPLE_S16LE);
        OH_AudioStreamBuilder_SetEncodingType(builder, AUDIOSTREAM_ENCODING_TYPE_RAW);
        OH_AudioStreamBuilder_SetCapturerInfo(builder, AUDIOSTREAM_SOURCE_TYPE_VOICE_COMMUNICATION);

        OH_AudioCapturer_Callbacks cbs{};
        cbs.OH_AudioCapturer_OnReadData = &OhosAudioEngine::OnReadData;
        OH_AudioStreamBuilder_SetCapturerCallback(builder, cbs, this);

        OH_AudioStream_Result res = OH_AudioStreamBuilder_GenerateCapturer(builder, &m_Capturer);
        OH_AudioStreamBuilder_Destroy(builder);
        if (res != AUDIOSTREAM_SUCCESS || !m_Capturer)
        {
            opus_encoder_destroy(m_Encoder);
            m_Encoder = nullptr;
            return false;
        }

        m_MicRunning.store(true, std::memory_order_release);
        if (OH_AudioCapturer_Start(m_Capturer) != AUDIOSTREAM_SUCCESS)
        {
            StopMicCapture();
            return false;
        }
        return true;
    }

    void OhosAudioEngine::StopMicCapture()
    {
        std::lock_guard<std::mutex> lock(m_MicMutex);
        m_MicRunning.store(false, std::memory_order_release);
        if (m_Capturer)
        {
            OH_AudioCapturer_Stop(m_Capturer);
            OH_AudioCapturer_Release(m_Capturer);
            m_Capturer = nullptr;
        }
        if (m_Encoder)
        {
            opus_encoder_destroy(m_Encoder);
            m_Encoder = nullptr;
        }
        m_MicCb = nullptr;
        m_MicAccum.clear();
        m_MicReadPos = 0;
    }

    void OhosAudioEngine::StopAll()
    {
        StopMicCapture();
        std::lock_guard<std::mutex> lock(m_PlayMutex);
        StopPlaybackLocked();
    }
}
