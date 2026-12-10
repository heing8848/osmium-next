#pragma once

#include <atomic>
#include <cstdint>
#include <functional>
#include <string>
#include <thread>

namespace osmium
{
    enum class PrivacyScreenMode : int32_t
    {
        ControlledStatusShield = 0, // Branded "此台电脑正在被远程控制" shield + clickable local "脱离被控" button
        PureBlack = 1,              // Pure black cover + subtle bottom-right emergency hotkey hint
        CustomWallpaper = 2         // Custom wallpaper + subtle floating "脱离被控" pill
    };

    struct PrivacyScreenOptions
    {
        PrivacyScreenMode mode = PrivacyScreenMode::ControlledStatusShield;
        std::wstring wallpaperPath;
        std::wstring logoPath;
        std::wstring controllerName;
        std::function<void()> onLocalDisconnect;
    };

    class HostPrivacyScreen
    {
    public:
        ~HostPrivacyScreen();

        bool Show(std::wstring wallpaperPath, const std::atomic<bool>* sessionEnded = nullptr);
        bool Show(PrivacyScreenOptions options, const std::atomic<bool>* sessionEnded = nullptr);
        void Hide();
        bool IsActive() const { return m_Active.load(); }
        const std::atomic<bool>& ActiveFlag() const { return m_Active; }

        // Marks recent remote USB/IP kernel HID mouse activity so the local-only WH_MOUSE_LL
        // disconnect button hook never swallows remote clicks (kernel HID packets have LLMHF_INJECTED == 0).
        static void NotifyRemoteHidMouseActivity(bool isButtonEvent);
        static bool ShouldInterceptLocalMouseEvent(uint32_t hookFlags,
                                                   bool isButtonEvent,
                                                   uint64_t nowMs,
                                                   uint64_t lastRemoteMoveMs,
                                                   uint64_t lastRemoteButtonMs)
        {
            constexpr uint32_t kLlmhfInjected = 0x00000001U;
            constexpr uint32_t kLlmhfLowerIlInjected = 0x00000002U;
            if ((hookFlags & (kLlmhfInjected | kLlmhfLowerIlInjected)) != 0)
            {
                return false;
            }
            if (isButtonEvent)
            {
                if (lastRemoteButtonMs != 0 && nowMs >= lastRemoteButtonMs && (nowMs - lastRemoteButtonMs) <= 220ULL)
                {
                    return false;
                }
            }
            else
            {
                if (lastRemoteMoveMs != 0 && nowMs >= lastRemoteMoveMs && (nowMs - lastRemoteMoveMs) <= 120ULL)
                {
                    return false;
                }
            }
            return true;
        }

    private:
        std::thread m_Thread;
        unsigned long m_ThreadId = 0;
        std::atomic<bool> m_Active{false};
    };
}
