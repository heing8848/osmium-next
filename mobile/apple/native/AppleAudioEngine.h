#pragma once

#include "OsmiumProtocol.h"
#include <AudioToolbox/AudioToolbox.h>
#include <opus.h>

#include <atomic>
#include <cstdint>
#include <functional>
#include <mutex>
#include <vector>

namespace osmium::mobile
{
    class AppleAudioEngine
    {
    public:
        using MicFrameCallback = std::function<void(
            const uint8_t* opusData,
            uint16_t payloadBytes,
            uint16_t sampleRate,
            uint8_t channels,
            uint16_t sampleCount)>;

        AppleAudioEngine() = default;
        ~AppleAudioEngine();

        AppleAudioEngine(const AppleAudioEngine&) = delete;
        AppleAudioEngine& operator=(const AppleAudioEngine&) = delete;

        void SetMuted(bool muted);
        bool IsMuted() const { return m_Muted.load(std::memory_order_relaxed); }

        void PushOpusFrame(
            const uint8_t* data,
            uint16_t bytes,
            uint16_t sampleRate,
            uint8_t channels,
            uint16_t sampleCount,
            uint32_t sequence,
            uint64_t captureTimeUs = 0,
            uint8_t flags = 0,
            const uint8_t* redundantData = nullptr,
            uint16_t redundantBytes = 0);

        void NotifyVideoFrameRendered(uint64_t hostCaptureTimeUs, uint64_t clientRenderTimeUs);
        void RecordClockOffset(int64_t clockOffsetUs, uint32_t rttUs);
        void GetAudioTelemetry(uint16_t& outLossPermille, uint16_t& outJitterMs, uint16_t& outBufferMs) const;

        bool StartMicCapture(MicFrameCallback callback);
        void StopMicCapture();
        void StopAll();

    private:
        static constexpr uint32_t kRingFrames = 32768;
        static constexpr uint32_t kRingFrameMask = kRingFrames - 1;
        static constexpr int kPlayQueueBuffers = 3;
        static constexpr int kMicQueueBuffers = 3;

        bool EnsurePlaybackLocked(uint16_t sampleRate, uint8_t channels);
        void StopPlaybackLocked();
        void ConfigureAudioSessionForIos(bool withMic);

        static void PlaybackOutputCallback(
            void* inUserData,
            AudioQueueRef inAQ,
            AudioQueueBufferRef inBuffer);

        static void MicInputCallback(
            void* inUserData,
            AudioQueueRef inAQ,
            AudioQueueBufferRef inBuffer,
            const AudioTimeStamp* inStartTime,
            UInt32 inNumberPacketDescriptions,
            const AudioStreamPacketDescription* inPacketDescs);

        std::mutex m_PlayMutex;
        OpusDecoder* m_Decoder = nullptr;
        AudioQueueRef m_PlayQueue = nullptr;
        AudioQueueBufferRef m_PlayBuffers[kPlayQueueBuffers]{};
        uint16_t m_PlaySampleRate = 0;
        std::atomic<uint8_t> m_PlayChannels{2};
        std::atomic<bool> m_Muted{false};
        std::atomic<bool> m_PlayRunning{false};

        std::vector<float> m_PcmRing;
        alignas(64) std::atomic<uint32_t> m_RingReadFrame{0};
        alignas(64) std::atomic<uint32_t> m_RingWriteFrame{0};
        std::vector<float> m_DecodeScratch;
        uint32_t m_LastSeq = 0;
        bool m_HasLastSeq = false;
        std::atomic<uint16_t> m_TelemetryBufferMs{0};

        std::mutex m_MicMutex;
        OpusEncoder* m_Encoder = nullptr;
        AudioQueueRef m_MicQueue = nullptr;
        AudioQueueBufferRef m_MicBuffers[kMicQueueBuffers]{};
        MicFrameCallback m_MicCb;
        std::atomic<bool> m_MicRunning{false};
        std::vector<int16_t> m_MicAccum;
        size_t m_MicReadPos = 0;
        uint8_t m_MicOutBuf[1024]{};
    };
}
