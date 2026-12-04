#pragma once

#include "OsmiumCommon.h"
#include "OsmiumProtocol.h"
#include <audioclient.h>
#include <mmdeviceapi.h>
#include <wrl/client.h>
#include <opus.h>

extern "C" {
#include <libswresample/swresample.h>
}

#include <atomic>
#include <functional>
#include <mutex>
#include <thread>
#include <vector>

namespace osmium
{
    class UsbIpVirtualDevices;

    class HostAudioCapture
    {
    public:
        HostAudioCapture() = default;
        ~HostAudioCapture();

        using EncodedAudioCallback = std::function<void(
            const uint8_t* opusData,
            int bytes,
            int sampleCount,
            uint64_t captureTimeUs,
            uint8_t audioFlags,
            const uint8_t* prevOpusData,
            int prevBytes)>;

        void SetVirtualDevices(UsbIpVirtualDevices* virtualDevices) { m_VirtualDevices = virtualDevices; }

        bool Start(EncodedAudioCallback callback);
        void RequestStop() { m_StopFlag.store(true, std::memory_order_release); }
        void Stop();

        void SetPaused(bool paused) { m_Paused.store(paused, std::memory_order_release); }
        void SetTargetBitrateKbps(int kbps);
        void SetRedundancyEnabled(bool enabled) { m_RedundancyEnabled.store(enabled, std::memory_order_release); }
        void SetExpectedLossPerc(int perc);

        void PushClientMicOpus(
            const uint8_t* opusData,
            int len,
            int sampleRate,
            int channels,
            int sampleCount,
            uint32_t sequence = 0,
            uint8_t flags = 0,
            const uint8_t* redundantData = nullptr,
            int redundantBytes = 0);

    private:
        void CaptureThreadProc();
        void ShutdownMicDecoder();

        UsbIpVirtualDevices* m_VirtualDevices = nullptr;
        std::mutex m_LifecycleMutex;
        EncodedAudioCallback m_Callback;
        std::thread m_Thread;
        std::atomic<bool> m_StopFlag{false};
        std::atomic<bool> m_Paused{false};
        std::atomic<int> m_TargetBitrateKbps{192};
        std::atomic<bool> m_RedundancyEnabled{true};
        std::atomic<int> m_ExpectedLossPerc{5};

        OpusEncoder* m_Opus = nullptr;
        SwrContext* m_Swr = nullptr;

        std::mutex m_MicDecMutex;
        OpusDecoder* m_MicOpus = nullptr;
        int m_MicSampleRate = 48000;
        int m_MicChannels = 2;
        bool m_HasMicExpectedSeq = false;
        uint32_t m_MicExpectedSeq = 0;
        uint64_t m_LastMicPktMs = 0;
        uint64_t m_MicRecoveredRedundant = 0;
        uint64_t m_MicRecoveredFec = 0;
        uint64_t m_MicConcealedPlc = 0;
        uint64_t m_MicDroppedLate = 0;
        std::vector<int16_t> m_MicPcmBuf;
        std::atomic<bool> m_LoggedFirstMicPkt{false};
        std::atomic<bool> m_LoggedFirstMicNonSilent{false};
        std::atomic<bool> m_LoggedMicDrop{false};
        std::atomic<bool> m_LoggedFirstMicRecovery{false};
    };
}
