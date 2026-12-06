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

    private:
        std::thread m_Thread;
        unsigned long m_ThreadId = 0;
        std::atomic<bool> m_Active{false};
    };
}
