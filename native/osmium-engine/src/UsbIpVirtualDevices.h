#pragma once

#include "OsmiumCommon.h"

#include <atomic>
#include <condition_variable>
#include <cstdint>
#include <deque>
#include <functional>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

namespace osmium
{
    struct VirtualMouseReport
    {
        uint8_t reportId = 1; // 1 = Relative Mouse (Col01), 2 = Absolute Mouse (Col02)
        uint8_t buttons = 0;
        int16_t dx = 0;
        int16_t dy = 0;
        uint16_t absX = 0;
        uint16_t absY = 0;
        int8_t wheel = 0;
        int8_t hwheel = 0;
    };

    struct VirtualKeyboardReport
    {
        uint8_t modifiers = 0;
        uint8_t reserved = 0;
        uint8_t keys[6] = {};
    };

    class UsbIpVirtualDevices
    {
    public:
        UsbIpVirtualDevices() = default;
        ~UsbIpVirtualDevices();

        UsbIpVirtualDevices(const UsbIpVirtualDevices&) = delete;
        UsbIpVirtualDevices& operator=(const UsbIpVirtualDevices&) = delete;

        static bool IsDriverAvailable();
        static bool EnsureDriverInstalled();
        static bool WarmUpVirtualAudioDevices(int timeoutMs = 15000);
        static std::string RunVirtualAudioDiagnostic(int timeoutMs = 8000);
        static bool AttachRemoteTcpDevice(const char* host, uint16_t port, const char* busId,
                                          int& outVhciPort, uint32_t* outWin32Error = nullptr);
        static bool DetachVhciPort(int vhciPort);
        static bool UninstallDriver();

        bool StartServer();
        void StopAll();

        bool SetVirtualMouseEnabled(bool enabled);
        bool IsVirtualMouseActive() const { return m_MouseActive.load(); }
        bool HasActiveHidConsumer() const;
        void PushMouseDelta(int32_t dx, int32_t dy);
        void PushMouseAbsolute(uint16_t absX, uint16_t absY);
        void PushMouseButton(uint8_t buttonMaskBit, bool isDown);
        void PushMouseWheel(int8_t wheel, int8_t hwheel);

        bool SetVirtualKeyboardEnabled(bool enabled);
        bool IsVirtualKeyboardActive() const { return m_KeyboardActive.load(); }
        bool HasActiveKeyboardHidConsumer() const;
        static bool CanMapKeyToHid(uint16_t vkCode, uint16_t scanCode, bool isExtended);
        bool PushKeyEvent(uint16_t vkCode, uint16_t scanCode, bool isExtended, bool isDown);
        void ReleaseAllVirtualInputs();

        bool SetVirtualMicEnabled(bool enabled);
        bool SetVirtualMicPresence(bool attachDevice, bool routeDefaultCapture);
        bool IsVirtualMicActive() const { return m_MicActive.load(); }
        bool IsVirtualMicAttached() const { return m_MicAttached.load(); }
        void PushMicPcm48kStereo(const int16_t* samples, size_t frameCount);

        bool SetVirtualSpeakerEnabled(bool enabled);
        bool IsVirtualSpeakerActive() const { return m_SpeakerActive.load(); }
        size_t PopSpeakerPcm48kStereo(int16_t* outSamples, size_t maxFrames);
        bool IsHostPlaybackRoutedToVirtualSpeaker() const { return m_DefaultRenderSwitched.load(); }

    private:
        struct PendingMouseSubmit;
        class VirtualDeviceBase;
        class HidMouseDevice;
        class HidKeyboardDevice;
        class Uac1AudioBase;
        class UacMicDevice;
        class UacSpeakerDevice;

        void AcceptLoop();
        void HandleClientSocket(SOCKET clientSock);

        bool AttachBusId(const char* busId, bool lowLatency, int& outPort);
        void DetachPort(int& ioPort);
        void DetachAllOsmiumPorts();

        bool SwitchDefaultPlaybackToVirtualSpeaker();
        void RestoreDefaultPlaybackDevice();
        bool SwitchDefaultCaptureToVirtualMic();
        void RestoreDefaultCaptureDevice();
        static std::wstring FindVirtualAudioEndpointId(const wchar_t* friendlyMatch, bool isCapture);
        static bool SetDefaultAudioEndpoint(const std::wstring& deviceId);
        static bool SetDefaultAudioEndpointForRole(const std::wstring& deviceId, int role);
        static void EnsureEndpointUnmutedFullVolume(const std::wstring& deviceId);

        std::atomic<bool> m_ServerRunning{false};
        std::atomic<bool> m_ServerStop{false};
        SOCKET m_ListenSock = INVALID_SOCKET;
        uint16_t m_ListenPort = 0;
        std::thread m_AcceptThread;

        std::mutex m_ConnThreadsMutex;
        std::vector<std::thread> m_ConnThreads;
        std::vector<SOCKET> m_ActiveSockets;

        std::mutex m_DeviceMutex;
        std::shared_ptr<HidMouseDevice> m_MouseDev;
        std::shared_ptr<HidKeyboardDevice> m_KeyboardDev;
        std::shared_ptr<UacMicDevice> m_MicDev;
        std::shared_ptr<UacSpeakerDevice> m_SpeakerDev;

        std::mutex m_LifecycleMutex;
        int m_MousePort = 0;
        int m_KeyboardPort = 0;
        int m_MicPort = 0;
        int m_SpeakerPort = 0;

        std::atomic<bool> m_MouseActive{false};
        std::atomic<bool> m_MouseHidReady{false};
        std::atomic<uint32_t> m_MousePendingUrbs{0};
        std::atomic<uint64_t> m_MouseOldestReportMs{0};

        std::atomic<bool> m_KeyboardActive{false};
        std::atomic<bool> m_KeyboardHidReady{false};
        std::atomic<uint32_t> m_KeyboardPendingUrbs{0};
        std::atomic<uint64_t> m_KeyboardOldestReportMs{0};

        std::atomic<bool> m_MicAttached{false};
        std::atomic<bool> m_MicActive{false};
        std::atomic<bool> m_SpeakerActive{false};
        std::atomic<uint8_t> m_MouseButtons{0};

        std::mutex m_KbStateMutex;
        uint8_t m_KbModifiers = 0;
        std::vector<uint8_t> m_KbPressedUsages;

        std::mutex m_AudioPolicyMutex;
        std::wstring m_OriginalRenderIds[3];
        std::wstring m_OriginalCaptureIds[3];
        std::atomic<bool> m_DefaultRenderSwitched{false};
        std::atomic<bool> m_DefaultCaptureSwitched{false};
    };
}
