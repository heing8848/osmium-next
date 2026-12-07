#include "AppleAudioEngine.h"
#include "PlatformLog.h"

#include <TargetConditionals.h>
#if TARGET_OS_IPHONE
#import <AVFoundation/AVFoundation.h>
#endif

#include <algorithm>
#include <cmath>
#include <cstring>

#define LOGI(...) OSMIUM_LOGI("OsmiumAppleAudio", __VA_ARGS__)
#define LOGW(...) OSMIUM_LOGW("OsmiumAppleAudio", __VA_ARGS__)
#define LOGE(...) OSMIUM_LOGE("OsmiumAppleAudio", __VA_ARGS__)

namespace osmium::mobile
{
    AppleAudioEngine::~AppleAudioEngine()
    {
        StopAll();
    }

    void AppleAudioEngine::ConfigureAudioSessionForIos(bool withMic)
    {
#if TARGET_OS_IPHONE
        @autoreleasepool
        {
            AVAudioSession* session = [AVAudioSession sharedInstance];
            NSError* err = nil;
            AVAudioSessionCategory category = withMic
                ? AVAudioSessionCategoryPlayAndRecord
                : AVAudioSessionCategoryPlayback;
            AVAudioSessionCategoryOptions opts = AVAudioSessionCategoryOptionMixWithOthers;
            if (withMic)
            {
                opts |= AVAudioSessionCategoryOptionDefaultToSpeaker |
                        AVAudioSessionCategoryOptionAllowBluetooth |
                        AVAudioSessionCategoryOptionAllowBluetoothA2DP;
            }
            [session setCategory:category withOptions:opts error:&err];
            [session setPreferredSampleRate:48000.0 error:nil];
            [session setPreferredIOBufferDuration:0.01 error:nil];
            [session setActive:YES error:&err];
            if (err)
            {
                LOGW("AVAudioSession configure warning: %s", err.localizedDescription.UTF8String);
            }
        }
#else
        (void)withMic;
#endif
    }

    void AppleAudioEngine::SetMuted(bool muted)
    {
        m_Muted.store(muted, std::memory_order_relaxed);
        if (muted)
        {
            const uint32_t w = m_RingWriteFrame.load(std::memory_order_acquire);
            m_RingReadFrame.store(w, std::memory_order_release);
        }
    }

    void AppleAudioEngine::NotifyVideoFrameRendered(uint64_t /*hostCaptureTimeUs*/, uint64_t /*clientRenderTimeUs*/)
    {
    }

    void AppleAudioEngine::RecordClockOffset(int64_t /*clockOffsetUs*/, uint32_t /*rttUs*/)
    {
    }

    void AppleAudioEngine::GetAudioTelemetry(
        uint16_t& outLossPermille,
        uint16_t& outJitterMs,
        uint16_t& outBufferMs) const
    {
        outLossPermille = 0;
        outJitterMs = 8;
        outBufferMs = m_TelemetryBufferMs.load(std::memory_order_relaxed);
    }

    void AppleAudioEngine::PlaybackOutputCallback(
        void* inUserData,
        AudioQueueRef inAQ,
        AudioQueueBufferRef inBuffer)
    {
        auto* self = static_cast<AppleAudioEngine*>(inUserData);
        if (!self || !inBuffer) return;

        const uint8_t ch = std::max<uint8_t>(1, self->m_PlayChannels.load(std::memory_order_relaxed));
        const uint32_t framesWanted = inBuffer->mAudioDataBytesCapacity / (sizeof(float) * ch);
        auto* out = static_cast<float*>(inBuffer->mAudioData);
        inBuffer->mAudioDataByteSize = framesWanted * sizeof(float) * ch;

        if (self->m_Muted.load(std::memory_order_relaxed) || !self->m_PlayRunning.load(std::memory_order_acquire))
        {
            std::memset(out, 0, inBuffer->mAudioDataByteSize);
        }
        else
        {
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
                std::memset(
                    out + toRead * ch,
                    0,
                    (framesWanted - toRead) * sizeof(float) * ch);
            }
            self->m_RingReadFrame.store(r + toRead, std::memory_order_release);
            const uint32_t sr = std::max<uint32_t>(8000, self->m_PlaySampleRate);
            self->m_TelemetryBufferMs.store(
                static_cast<uint16_t>(((avail - toRead) * 1000U) / sr),
                std::memory_order_relaxed);
        }

        if (self->m_PlayRunning.load(std::memory_order_acquire))
        {
            AudioQueueEnqueueBuffer(inAQ, inBuffer, 0, nullptr);
        }
    }

    bool AppleAudioEngine::EnsurePlaybackLocked(uint16_t sampleRate, uint8_t channels)
    {
        const uint16_t sr = (sampleRate == 48000 || sampleRate == 24000 || sampleRate == 16000) ? sampleRate : 48000;
        const uint8_t ch = (channels == 1) ? 1 : 2;

        if (m_PlayQueue && m_Decoder && m_PlaySampleRate == sr && m_PlayChannels.load(std::memory_order_relaxed) == ch)
        {
            return true;
        }

        StopPlaybackLocked();
        ConfigureAudioSessionForIos(m_MicRunning.load(std::memory_order_acquire));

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

        AudioStreamBasicDescription fmt{};
        fmt.mSampleRate = static_cast<Float64>(sr);
        fmt.mFormatID = kAudioFormatLinearPCM;
        fmt.mFormatFlags = kLinearPCMFormatFlagIsFloat | kLinearPCMFormatFlagIsPacked;
        fmt.mFramesPerPacket = 1;
        fmt.mChannelsPerFrame = ch;
        fmt.mBitsPerChannel = 32;
        fmt.mBytesPerFrame = sizeof(float) * ch;
        fmt.mBytesPerPacket = fmt.mBytesPerFrame;

        OSStatus st = AudioQueueNewOutput(
            &fmt,
            &AppleAudioEngine::PlaybackOutputCallback,
            this,
            nullptr,
            nullptr,
            0,
            &m_PlayQueue);
        if (st != noErr || !m_PlayQueue)
        {
            LOGE("AudioQueueNewOutput failed (%d)", static_cast<int>(st));
            StopPlaybackLocked();
            return false;
        }

        m_PlayRunning.store(true, std::memory_order_release);
        const UInt32 framesPerBuf = std::max<UInt32>(240, sr / 100); // 10ms chunks
        const UInt32 bufBytes = framesPerBuf * fmt.mBytesPerFrame;
        for (int i = 0; i < kPlayQueueBuffers; ++i)
        {
            st = AudioQueueAllocateBuffer(m_PlayQueue, bufBytes, &m_PlayBuffers[i]);
            if (st != noErr || !m_PlayBuffers[i])
            {
                StopPlaybackLocked();
                return false;
            }
            std::memset(m_PlayBuffers[i]->mAudioData, 0, bufBytes);
            m_PlayBuffers[i]->mAudioDataByteSize = bufBytes;
            AudioQueueEnqueueBuffer(m_PlayQueue, m_PlayBuffers[i], 0, nullptr);
        }

        st = AudioQueueStart(m_PlayQueue, nullptr);
        if (st != noErr)
        {
            LOGE("AudioQueueStart(play) failed (%d)", static_cast<int>(st));
            StopPlaybackLocked();
            return false;
        }

        LOGI("Apple AudioQueue playback started (%u Hz, %u ch)", sr, ch);
        return true;
    }

    void AppleAudioEngine::StopPlaybackLocked()
    {
        m_PlayRunning.store(false, std::memory_order_release);
        if (m_PlayQueue)
        {
            AudioQueueStop(m_PlayQueue, true);
            AudioQueueDispose(m_PlayQueue, true);
            m_PlayQueue = nullptr;
            for (int i = 0; i < kPlayQueueBuffers; ++i) m_PlayBuffers[i] = nullptr;
        }
        if (m_Decoder)
        {
            opus_decoder_destroy(m_Decoder);
            m_Decoder = nullptr;
        }
        m_PlaySampleRate = 0;
        m_HasLastSeq = false;
    }

    void AppleAudioEngine::PushOpusFrame(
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
            const uint32_t maxKeep = (m_PlaySampleRate * 180U) / 1000U; // cap drift at 180ms
            if (used > maxKeep)
            {
                m_RingReadFrame.store(w - (m_PlaySampleRate * 40U) / 1000U, std::memory_order_release);
            }
            for (int i = 0; i < decoded; ++i)
            {
                const uint32_t slot = ((w + static_cast<uint32_t>(i)) & kRingFrameMask) * 2;
                const float l = std::clamp(m_DecodeScratch[i * ch], -1.0f, 1.0f);
                const float rSample = (ch >= 2)
                    ? std::clamp(m_DecodeScratch[i * ch + 1], -1.0f, 1.0f)
                    : l;
                m_PcmRing[slot] = l;
                m_PcmRing[slot + 1] = rSample;
            }
            m_RingWriteFrame.store(w + static_cast<uint32_t>(decoded), std::memory_order_release);
        };

        // Recover a single dropped packet using host-piggybacked previous redundant frame.
        if (m_HasLastSeq && sequence == m_LastSeq + 2 && redundantData && redundantBytes > 0)
        {
            decodeAndPush(redundantData, redundantBytes);
        }
        decodeAndPush(data, bytes);
        m_LastSeq = sequence;
        m_HasLastSeq = true;
    }

    void AppleAudioEngine::MicInputCallback(
        void* inUserData,
        AudioQueueRef inAQ,
        AudioQueueBufferRef inBuffer,
        const AudioTimeStamp* /*inStartTime*/,
        UInt32 /*inNumberPacketDescriptions*/,
        const AudioStreamPacketDescription* /*inPacketDescs*/)
    {
        auto* self = static_cast<AppleAudioEngine*>(inUserData);
        if (!self || !inBuffer || !self->m_MicRunning.load(std::memory_order_acquire)) return;

        const size_t samples = inBuffer->mAudioDataByteSize / sizeof(int16_t);
        if (samples > 0)
        {
            const auto* pcm = static_cast<const int16_t*>(inBuffer->mAudioData);
            self->m_MicAccum.insert(self->m_MicAccum.end(), pcm, pcm + samples);
            constexpr size_t kFrameSamples = 960; // 20ms @ 48kHz mono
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
        }

        if (self->m_MicRunning.load(std::memory_order_acquire))
        {
            AudioQueueEnqueueBuffer(inAQ, inBuffer, 0, nullptr);
        }
    }

    bool AppleAudioEngine::StartMicCapture(MicFrameCallback callback)
    {
        std::lock_guard<std::mutex> lock(m_MicMutex);
        if (m_MicRunning.load(std::memory_order_acquire))
        {
            m_MicCb = std::move(callback);
            return true;
        }

        ConfigureAudioSessionForIos(true);

        int err = OPUS_OK;
        m_Encoder = opus_encoder_create(48000, 1, OPUS_APPLICATION_VOIP, &err);
        if (!m_Encoder || err != OPUS_OK)
        {
            LOGE("opus_encoder_create failed (%d)", err);
            m_Encoder = nullptr;
            return false;
        }
        opus_encoder_ctl(m_Encoder, OPUS_SET_BITRATE(32000));
        opus_encoder_ctl(m_Encoder, OPUS_SET_INBAND_FEC(1));
        opus_encoder_ctl(m_Encoder, OPUS_SET_PACKET_LOSS_PERC(10));

        m_MicCb = std::move(callback);
        m_MicAccum.clear();
        m_MicReadPos = 0;

        AudioStreamBasicDescription fmt{};
        fmt.mSampleRate = 48000.0;
        fmt.mFormatID = kAudioFormatLinearPCM;
        fmt.mFormatFlags = kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked;
        fmt.mFramesPerPacket = 1;
        fmt.mChannelsPerFrame = 1;
        fmt.mBitsPerChannel = 16;
        fmt.mBytesPerFrame = sizeof(int16_t);
        fmt.mBytesPerPacket = sizeof(int16_t);

        OSStatus st = AudioQueueNewInput(
            &fmt,
            &AppleAudioEngine::MicInputCallback,
            this,
            nullptr,
            nullptr,
            0,
            &m_MicQueue);
        if (st != noErr || !m_MicQueue)
        {
            LOGE("AudioQueueNewInput failed (%d)", static_cast<int>(st));
            opus_encoder_destroy(m_Encoder);
            m_Encoder = nullptr;
            return false;
        }

        m_MicRunning.store(true, std::memory_order_release);
        const UInt32 bufBytes = 960 * sizeof(int16_t);
        for (int i = 0; i < kMicQueueBuffers; ++i)
        {
            st = AudioQueueAllocateBuffer(m_MicQueue, bufBytes, &m_MicBuffers[i]);
            if (st != noErr || !m_MicBuffers[i])
            {
                m_MicRunning.store(false, std::memory_order_release);
                AudioQueueDispose(m_MicQueue, true);
                m_MicQueue = nullptr;
                opus_encoder_destroy(m_Encoder);
                m_Encoder = nullptr;
                return false;
            }
            AudioQueueEnqueueBuffer(m_MicQueue, m_MicBuffers[i], 0, nullptr);
        }

        st = AudioQueueStart(m_MicQueue, nullptr);
        if (st != noErr)
        {
            LOGE("AudioQueueStart(mic) failed (%d)", static_cast<int>(st));
            m_MicRunning.store(false, std::memory_order_release);
            AudioQueueDispose(m_MicQueue, true);
            m_MicQueue = nullptr;
            opus_encoder_destroy(m_Encoder);
            m_Encoder = nullptr;
            return false;
        }

        LOGI("Apple AudioQueue mic capture started (48000 Hz mono)");
        return true;
    }

    void AppleAudioEngine::StopMicCapture()
    {
        std::lock_guard<std::mutex> lock(m_MicMutex);
        m_MicRunning.store(false, std::memory_order_release);
        if (m_MicQueue)
        {
            AudioQueueStop(m_MicQueue, true);
            AudioQueueDispose(m_MicQueue, true);
            m_MicQueue = nullptr;
            for (int i = 0; i < kMicQueueBuffers; ++i) m_MicBuffers[i] = nullptr;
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

    void AppleAudioEngine::StopAll()
    {
        StopMicCapture();
        std::lock_guard<std::mutex> lock(m_PlayMutex);
        StopPlaybackLocked();
    }
}
