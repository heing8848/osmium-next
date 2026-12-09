#pragma once

#include "OsmiumCommon.h"
#include <atomic>
#include <condition_variable>
#include <functional>
#include <mutex>
#include <thread>

namespace osmium
{
    // Watches which control has keyboard focus on the interactive desktop and
    // reports whether it takes text, with the caret normalized to the captured
    // display, so a touch client can raise its keyboard and keep the caret in
    // view. Runs on its own MTA thread: a hung app stalls UI Automation, never
    // the video or input paths.
    class HostTextFocus
    {
    public:
        struct State
        {
            bool active = false;
            bool hasRect = false;
            uint16_t serial = 0;
            float x = 0.0f;
            float y = 0.0f;
            float w = 0.0f;
            float h = 0.0f;
        };

        using Sink = std::function<void(const State&)>;

        HostTextFocus() = default;
        ~HostTextFocus();

        HostTextFocus(const HostTextFocus&) = delete;
        HostTextFocus& operator=(const HostTextFocus&) = delete;

        // Reports the current state at once, then on every change and once a
        // second so a lost packet heals itself.
        void Start(Sink sink);
        void RequestStop();
        void Stop();
        void SetDisplayRect(RECT rect);
        // Triggers an immediate double-probe (+35ms & +115ms) after a remote click/tap.
        // Passing normalized display coordinates [0, 1] enables click hit-testing against
        // the focused editable element so clicks OUTSIDE a permanently-blinking input box
        // (e.g. Antigravity, Codex, WeChat, browser chat) dismiss IME instead of re-raising it.
        void NotifyPointerClick(float normX = -1.0f, float normY = -1.0f);

    private:
        void Run();

        std::thread m_Thread;
        std::mutex m_ControlMutex;
        std::mutex m_Mutex;
        std::condition_variable m_Cv;
        bool m_Stop = false;
        int m_PendingClickProbes = 0;
        uint64_t m_LastClickMs = 0;
        float m_LastClickNormX = -1.0f;
        float m_LastClickNormY = -1.0f;
        RECT m_DisplayRect{0, 0, 1920, 1080};
        Sink m_Sink;
    };
}
