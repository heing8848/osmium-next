#include "HostInputInjector.h"
#include "HostPrivacyScreen.h"
#include "HostSystemAgent.h"
#include "DriverSetupHelper.h"
#include "UsbIpVirtualDevices.h"

#include <algorithm>
#include <cmath>
#include <cstring>
#include <thread>
#include <vector>

namespace osmium
{
    HostInputInjector::HostInputInjector(bool allowAgentForwarding)
        : m_AllowAgentForwarding(allowAgentForwarding)
    {
    }

    HostInputInjector::~HostInputInjector()
    {
        {
            std::lock_guard<std::mutex> lock(m_AgentMutex);
            CloseAgentPipeLocked();
        }
        if (m_LastInputDesk)
        {
            CloseDesktop(m_LastInputDesk);
            m_LastInputDesk = nullptr;
        }
    }

    void HostInputInjector::SetTargetDisplayRect(RECT rect)
    {
        {
            std::lock_guard<std::mutex> lock(m_RectMutex);
            m_DisplayRect = rect;
            if (m_Touch) m_Touch->SetTargetDisplayRect(rect);
        }
        m_AgentRectDirty.store(true);
    }

    void HostInputInjector::SetConfineRelativeToTargetRect(bool confine)
    {
        const bool prev = m_ConfineRelativeToRect.exchange(confine);
        if (prev != confine)
        {
            m_AgentConfineDirty.store(true);
        }
    }

    bool HostInputInjector::IsTargetDisplayPrimary() const
    {
        RECT disp{};
        {
            std::lock_guard<std::mutex> lock(m_RectMutex);
            disp = m_DisplayRect;
        }
        const int dispW = std::max(1L, disp.right - disp.left);
        const int dispH = std::max(1L, disp.bottom - disp.top);
        const int primW = std::max(1, GetSystemMetrics(SM_CXSCREEN));
        const int primH = std::max(1, GetSystemMetrics(SM_CYSCREEN));
        return disp.left == 0 && disp.top == 0 && dispW == primW && dispH == primH;
    }

    bool HostInputInjector::ShouldUseVirtualMouseForButtons() const
    {
        if (!m_VirtualDevices || !m_VirtualDevices->HasActiveHidConsumer())
        {
            return false;
        }
        if (HostSystemAgent::IsNonDefaultInputDesktop())
        {
            return false;
        }
        // On non-primary / extended displays in desktop (absolute) mode, InputMouseMove(abs=1)
        // cannot use single-screen Col02 HID and routes through the SYSTEM Agent pipe / SendInput.
        // Mouse buttons MUST stay on the same backend so ButtonDown never overtakes an in-flight
        // Named Pipe absolute move (which otherwise turns single clicks into cross-screen drags!).
        if (!m_UseVirtualMouse.load(std::memory_order_relaxed) && !IsTargetDisplayPrimary())
        {
            return false;
        }
        // Always route primary-display & 3D relative mouse clicks/wheel through kernel USB/IP HID
        // Mouse (1-1 Col01) once active so anti-cheat / DirectInput / RawInput games receive real
        // hardware mouse clicks with hDevice != NULL and zero LLMHF_INJECTED flag.
        return true;
    }

    bool HostInputInjector::ShouldUseVirtualKeyboard(const proto::InputKeyPayload& pkt) const
    {
        return m_VirtualDevices &&
               m_VirtualDevices->HasActiveKeyboardHidConsumer() &&
               UsbIpVirtualDevices::CanMapKeyToHid(pkt.vkCode, pkt.scanCode, pkt.isExtended != 0);
    }

    bool HostInputInjector::WillUseVirtualMouse(const uint8_t* data, size_t len) const
    {
        if (!m_VirtualDevices || !m_VirtualDevices->HasActiveHidConsumer())
        {
            return false;
        }
        if (HostSystemAgent::IsNonDefaultInputDesktop())
        {
            return false;
        }
        if (!data || len < sizeof(proto::AppPacketHeader))
        {
            return false;
        }

        const auto* hdr = reinterpret_cast<const proto::AppPacketHeader*>(data);
        switch (static_cast<proto::AppPacketType>(hdr->type))
        {
        case proto::AppPacketType::InputMouseMove:
            if (len >= sizeof(proto::InputMouseMovePayload))
            {
                const auto* pkt = reinterpret_cast<const proto::InputMouseMovePayload*>(data);
                // Relative moves always route through 1-1 Col01; absolute moves on the primary
                // display (including Super Virtual Display) route through 1-1 Col02 hardware HID.
                return !pkt->isAbsolute || IsTargetDisplayPrimary();
            }
            return false;
        case proto::AppPacketType::InputMouseButton:
            return len >= sizeof(proto::InputMouseButtonPayload) && ShouldUseVirtualMouseForButtons();
        case proto::AppPacketType::InputMouseWheel:
            return len >= sizeof(proto::InputMouseWheelPayload) && ShouldUseVirtualMouseForButtons();
        default:
            return false;
        }
    }

    void HostInputInjector::CloseAgentPipeLocked()
    {
        if (m_AgentPipe != INVALID_HANDLE_VALUE)
        {
            CloseHandle(m_AgentPipe);
            m_AgentPipe = INVALID_HANDLE_VALUE;
        }
    }

    bool HostInputInjector::EnsureAgentConnectedLocked()
    {
        if (!m_AllowAgentForwarding)
        {
            return false;
        }

        static const bool s_RunningAsSystem = DriverSetupHelper::IsRunningAsSystem();
        if (s_RunningAsSystem)
        {
            return false;
        }

        if (m_AgentPipe != INVALID_HANDLE_VALUE)
        {
            return true;
        }

        const uint64_t nowMs = NowMillis();
        if (m_LastAgentProbeMs != 0 && (nowMs - m_LastAgentProbeMs) < 1500)
        {
            return false;
        }
        m_LastAgentProbeMs = nowMs;

        DWORD mySid = 0;
        if (!ProcessIdToSessionId(GetCurrentProcessId(), &mySid))
        {
            return false;
        }

        std::wstring pipeName = HostSystemAgent::GetInputAgentPipeName(mySid);
        auto tryOpenPipe = [&]() -> HANDLE
        {
            HANDLE h = CreateFileW(
                pipeName.c_str(),
                GENERIC_READ | GENERIC_WRITE,
                0,
                nullptr,
                OPEN_EXISTING,
                FILE_FLAG_OVERLAPPED,
                nullptr);
            if (h == INVALID_HANDLE_VALUE && GetLastError() == ERROR_PIPE_BUSY)
            {
                if (WaitNamedPipeW(pipeName.c_str(), 100))
                {
                    h = CreateFileW(
                        pipeName.c_str(),
                        GENERIC_READ | GENERIC_WRITE,
                        0,
                        nullptr,
                        OPEN_EXISTING,
                        FILE_FLAG_OVERLAPPED,
                        nullptr);
                }
            }
            return h;
        };

        HANDLE h = tryOpenPipe();
        if (h == INVALID_HANDLE_VALUE)
        {
            // Never block HostRecvLoop waiting for SCM/service pipe; kick off agent startup
            // asynchronously and fall back to local SendInput immediately for this packet.
            static std::atomic<bool> s_AgentEnsureInFlight{false};
            bool expected = false;
            if (s_AgentEnsureInFlight.compare_exchange_strong(expected, true, std::memory_order_acq_rel))
            {
                std::thread([]()
                {
                    HostSystemAgent::RequestServiceEnsureInputAgent(1500);
                    s_AgentEnsureInFlight.store(false, std::memory_order_release);
                }).detach();
            }
            return false;
        }

        DWORD mode = PIPE_READMODE_MESSAGE;
        SetNamedPipeHandleState(h, &mode, nullptr, nullptr);
        m_AgentPipe = h;
        m_AgentRectDirty.store(true);
        m_AgentConfineDirty.store(true);
        m_LoggedAgentErr = false;
        OSM_LOG_INFO("HostInputInjector connected to SYSTEM input agent (session=%lu)", mySid);
        return true;
    }

    bool HostInputInjector::SendAgentMessageLocked(AgentInputOp op, const void* payload, size_t payloadLen)
    {
        if (m_AgentPipe == INVALID_HANDLE_VALUE || payloadLen > 65536)
        {
            return false;
        }

        const size_t totalLen = sizeof(AgentInputMsgHeader) + payloadLen;
        AgentInputMsgHeader hdr{};
        hdr.magic = kAgentInputMagic;
        hdr.op = static_cast<uint8_t>(op);
        hdr.payloadLen = static_cast<uint32_t>(payloadLen);

        uint8_t stackBuf[512];
        std::vector<uint8_t> heapBuf;
        uint8_t* buf = stackBuf;
        if (totalLen > sizeof(stackBuf))
        {
            heapBuf.resize(totalLen);
            buf = heapBuf.data();
        }

        memcpy(buf, &hdr, sizeof(hdr));
        if (payloadLen > 0 && payload)
        {
            memcpy(buf + sizeof(hdr), payload, payloadLen);
        }

        // Bounded overlapped write (max 60ms) so a stalled SYSTEM agent pipe can NEVER
        // deadlock HostRecvLoop and freeze clicks/input while video keeps streaming.
        OVERLAPPED ov{};
        ov.hEvent = CreateEventW(nullptr, TRUE, FALSE, nullptr);
        DWORD written = 0;
        BOOL ok = WriteFile(m_AgentPipe, buf, static_cast<DWORD>(totalLen), &written, ov.hEvent ? &ov : nullptr);
        DWORD err = ok ? ERROR_SUCCESS : GetLastError();
        if (!ok && err == ERROR_IO_PENDING && ov.hEvent)
        {
            DWORD wr = WaitForSingleObject(ov.hEvent, 60);
            if (wr == WAIT_OBJECT_0)
            {
                ok = GetOverlappedResult(m_AgentPipe, &ov, &written, FALSE);
                err = ok ? ERROR_SUCCESS : GetLastError();
            }
            else
            {
                CancelIoEx(m_AgentPipe, &ov);
                GetOverlappedResult(m_AgentPipe, &ov, &written, TRUE);
                ok = FALSE;
                err = ERROR_TIMEOUT;
            }
        }
        if (ov.hEvent)
        {
            CloseHandle(ov.hEvent);
        }
        if (!ok || written != static_cast<DWORD>(totalLen))
        {
            CloseAgentPipeLocked();
            if (!m_LoggedAgentErr)
            {
                m_LoggedAgentErr = true;
                OSM_LOG_WARN("HostInputInjector write to SYSTEM input agent failed (err=%lu), falling back locally",
                             err);
            }
            const uint64_t nowMs = NowMillis();
            m_LastAgentProbeMs = (nowMs > 1200) ? (nowMs - 1200) : 0;
            return false;
        }
        return true;
    }

    bool HostInputInjector::TryForwardPacketToAgent(const uint8_t* data, size_t len)
    {
        std::lock_guard<std::mutex> lock(m_AgentMutex);
        if (!EnsureAgentConnectedLocked())
        {
            return false;
        }

        if (m_AgentRectDirty.exchange(false))
        {
            RECT rect{};
            {
                std::lock_guard<std::mutex> rlock(m_RectMutex);
                rect = m_DisplayRect;
            }
            if (!SendAgentMessageLocked(AgentInputOp::SetDisplayRect, &rect, sizeof(rect)))
            {
                m_AgentRectDirty.store(true);
                return false;
            }
        }

        if (m_AgentConfineDirty.exchange(false))
        {
            uint8_t confineByte = m_ConfineRelativeToRect.load() ? 1 : 0;
            if (!SendAgentMessageLocked(AgentInputOp::SetConfineRelative, &confineByte, sizeof(confineByte)))
            {
                m_AgentConfineDirty.store(true);
                return false;
            }
        }

        return SendAgentMessageLocked(AgentInputOp::InjectPacket, data, len);
    }

    bool HostInputInjector::TryForwardReleaseAllToAgent()
    {
        std::lock_guard<std::mutex> lock(m_AgentMutex);
        if (!EnsureAgentConnectedLocked())
        {
            return false;
        }
        return SendAgentMessageLocked(AgentInputOp::ReleaseAllInputs, nullptr, 0);
    }

    void HostInputInjector::InjectPacket(const uint8_t* data, size_t len)
    {
        if (!m_Enabled.load() || !data || len < sizeof(proto::AppPacketHeader)) return;

        const auto* hdr = reinterpret_cast<const proto::AppPacketHeader*>(data);
        const auto pktType = static_cast<proto::AppPacketType>(hdr->type);
        const bool isInputPkt =
            pktType == proto::AppPacketType::InputKey ||
            pktType == proto::AppPacketType::InputMouseMove ||
            pktType == proto::AppPacketType::InputMouseButton ||
            pktType == proto::AppPacketType::InputMouseWheel ||
            pktType == proto::AppPacketType::InputUnicodeText ||
            pktType == proto::AppPacketType::InputTouch;

        if (!isInputPkt) return;

        if (pktType == proto::AppPacketType::InputKey && len >= sizeof(proto::InputKeyPayload))
        {
            InjectKey(*reinterpret_cast<const proto::InputKeyPayload*>(data));
            return;
        }
        if (pktType == proto::AppPacketType::InputMouseButton && len >= sizeof(proto::InputMouseButtonPayload))
        {
            InjectMouseButton(*reinterpret_cast<const proto::InputMouseButtonPayload*>(data));
            return;
        }

        if (m_AllowAgentForwarding && !WillUseVirtualMouse(data, len))
        {
            if (TryForwardPacketToAgent(data, len))
            {
                return;
            }
        }

        switch (pktType)
        {
        case proto::AppPacketType::InputMouseMove:
            if (len >= sizeof(proto::InputMouseMovePayload))
            {
                HandleMouseMove(*reinterpret_cast<const proto::InputMouseMovePayload*>(data));
            }
            break;
        case proto::AppPacketType::InputMouseWheel:
            if (len >= sizeof(proto::InputMouseWheelPayload))
            {
                HandleMouseWheel(*reinterpret_cast<const proto::InputMouseWheelPayload*>(data));
            }
            break;
        case proto::AppPacketType::InputUnicodeText:
            HandleUnicodeText(data, len);
            break;
        case proto::AppPacketType::InputTouch:
            HandleTouch(data, len);
            break;
        default:
            break;
        }
    }

    namespace
    {
        uint8_t HidButtonBit(uint8_t button)
        {
            switch (button)
            {
            case 1: return 0x01;
            case 3: return 0x02;
            case 2: return 0x04;
            case 4: return 0x08;
            case 5: return 0x10;
            default: return 0;
            }
        }
    }

    HeldInputRoute HostInputInjector::RouteMouseButton(const proto::InputMouseButtonPayload& pkt,
                                                       HeldInputRoute forced)
    {
        const uint8_t hidBit = HidButtonBit(pkt.button);
        const bool useHid = (forced == HeldInputRoute::None)
                                ? ShouldUseVirtualMouseForButtons()
                                : (forced == HeldInputRoute::VirtualHid);
        if (useHid && hidBit != 0 && m_VirtualDevices)
        {
            // Ensure a freshly pushed Col02 absolute hardware move has landed in win32k before
            // Col01 fires button-down OR drag-release button-up (prevents sub-millisecond
            // cross-collection thread races that misplace clicks or drag drops).
            // Never spin when in 3D/relative mode (where the game constantly re-centers the cursor).
            if (!m_UseVirtualMouse.load(std::memory_order_relaxed))
            {
                RECT disp{};
                {
                    std::lock_guard<std::mutex> lock(m_RectMutex);
                    disp = m_DisplayRect;
                }
                if (!HostSystemAgent::IsSmartFullscreenOrCursorLocked(disp))
                {
                    const uint64_t lastAbsMs = m_LastHidAbsMoveMs.load(std::memory_order_relaxed);
                    if (lastAbsMs != 0 && (NowMillis() - lastAbsMs) <= 20ULL)
                    {
                        const int32_t tx = m_LastHidAbsTargetX.load(std::memory_order_relaxed);
                        const int32_t ty = m_LastHidAbsTargetY.load(std::memory_order_relaxed);
                        for (int waitIter = 0; waitIter < 8; ++waitIter)
                        {
                            POINT cur{};
                            if (!GetCursorPos(&cur) ||
                                (std::abs(cur.x - tx) <= 4 && std::abs(cur.y - ty) <= 4))
                            {
                                break;
                            }
                            Sleep(1);
                        }
                    }
                    if (pkt.button == 1 && pkt.isDown != 0)
                    {
                        POINT curPt{};
                        if (GetCursorPos(&curPt))
                        {
                            HostSystemAgent::TryMitigateGhostOverlayAtPoint(curPt);
                        }
                    }
                }
            }
            HostPrivacyScreen::NotifyRemoteHidMouseActivity(true);
            m_VirtualDevices->PushMouseButton(hidBit, pkt.isDown != 0);
            return HeldInputRoute::VirtualHid;
        }
        if (forced != HeldInputRoute::Local && m_AllowAgentForwarding &&
            TryForwardPacketToAgent(reinterpret_cast<const uint8_t*>(&pkt), sizeof(pkt)))
        {
            return HeldInputRoute::Agent;
        }
        if (HandleMouseButtonLocal(pkt))
        {
            return HeldInputRoute::Local;
        }
        // Release safety net: if a click focused an elevated window (UIPI blocking local SendInput UP)
        // or the Agent pipe stalled on button-up, ALWAYS escalate release through Agent and/or Virtual HID
        // so a single click can NEVER leave a mouse button permanently stuck down!
        if (!pkt.isDown && forced == HeldInputRoute::Local && m_AllowAgentForwarding &&
            TryForwardPacketToAgent(reinterpret_cast<const uint8_t*>(&pkt), sizeof(pkt)))
        {
            return HeldInputRoute::Agent;
        }
        // UU-style fallback: if user-mode SendInput returned 0 (elevated / protected game window),
        // transparently promote to hardware Virtual HID Mouse when active (always allowed for releases).
        if ((forced == HeldInputRoute::None || !pkt.isDown) && hidBit != 0 && m_VirtualDevices &&
            m_VirtualDevices->HasActiveHidConsumer())
        {
            HostPrivacyScreen::NotifyRemoteHidMouseActivity(true);
            m_VirtualDevices->PushMouseButton(hidBit, pkt.isDown != 0);
            return HeldInputRoute::VirtualHid;
        }
        return HeldInputRoute::None;
    }

    HeldInputRoute HostInputInjector::RouteKey(const proto::InputKeyPayload& pkt, HeldInputRoute forced)
    {
        const bool useHid = (forced == HeldInputRoute::None)
                                ? ShouldUseVirtualKeyboard(pkt)
                                : (forced == HeldInputRoute::VirtualHid);
        if (useHid && m_VirtualDevices &&
            m_VirtualDevices->PushKeyEvent(pkt.vkCode, pkt.scanCode, pkt.isExtended != 0, pkt.isDown != 0))
        {
            return HeldInputRoute::VirtualHid;
        }
        if (forced != HeldInputRoute::Local && m_AllowAgentForwarding &&
            TryForwardPacketToAgent(reinterpret_cast<const uint8_t*>(&pkt), sizeof(pkt)))
        {
            return HeldInputRoute::Agent;
        }
        HandleKey(pkt);
        return HeldInputRoute::Local;
    }

    void HostInputInjector::InjectMouseButton(const proto::InputMouseButtonPayload& pkt)
    {
        const int idx = static_cast<int>(pkt.button) - 1;
        if (idx < 0 || idx >= 8)
        {
            RouteMouseButton(pkt, HeldInputRoute::None);
            return;
        }
        if (pkt.isDown)
        {
            HeldInputRoute prevHeld = HeldInputRoute::None;
            {
                std::lock_guard<std::mutex> lock(m_HeldMutex);
                prevHeld = m_HeldButtons[idx];
            }
            const HeldInputRoute route = RouteMouseButton(pkt, HeldInputRoute::None);
            if (!m_LoggedFirstButton)
            {
                m_LoggedFirstButton = true;
                OSM_LOG_INFO("Host mouse button active (btn=%u, route=%d)", pkt.button, static_cast<int>(route));
            }
            if (prevHeld != HeldInputRoute::None && prevHeld != route)
            {
                proto::InputMouseButtonPayload rel{};
                rel.button = pkt.button;
                rel.isDown = 0;
                RouteMouseButton(rel, prevHeld);
            }
            std::lock_guard<std::mutex> lock(m_HeldMutex);
            m_HeldButtons[idx] = (route != HeldInputRoute::None) ? route : HeldInputRoute::Local;
            return;
        }
        HeldInputRoute held = HeldInputRoute::None;
        {
            std::lock_guard<std::mutex> lock(m_HeldMutex);
            held = m_HeldButtons[idx];
        }
        // Nothing we pressed: a duplicate/late release (already reconciled) or a button the local
        // host user is holding; injecting it would only produce a stray button-up.
        if (held == HeldInputRoute::None) return;
        const HeldInputRoute releasedVia = RouteMouseButton(pkt, held);
        if (releasedVia != HeldInputRoute::None)
        {
            std::lock_guard<std::mutex> lock(m_HeldMutex);
            if (m_HeldButtons[idx] == held)
            {
                m_HeldButtons[idx] = HeldInputRoute::None;
            }
        }
    }

    void HostInputInjector::InjectKey(const proto::InputKeyPayload& pkt)
    {
        if (pkt.vkCode >= 256)
        {
            RouteKey(pkt, HeldInputRoute::None);
            return;
        }
        if (pkt.isDown)
        {
            const HeldInputRoute route = RouteKey(pkt, HeldInputRoute::None);
            std::lock_guard<std::mutex> lock(m_HeldMutex);
            m_HeldKeys[pkt.vkCode] = {route, pkt.isExtended, pkt.scanCode};
            return;
        }
        HeldInputRoute held = HeldInputRoute::None;
        {
            std::lock_guard<std::mutex> lock(m_HeldMutex);
            held = m_HeldKeys[pkt.vkCode].route;
            m_HeldKeys[pkt.vkCode] = {};
        }
        if (held == HeldInputRoute::None) return;
        RouteKey(pkt, held);
    }

    void HostInputInjector::ReconcileHeldInput(uint8_t heldButtons, const uint8_t* heldKeys32)
    {
        HeldInputRoute buttons[8]{};
        HeldKey keys[256]{};
        bool any = false;
        {
            std::lock_guard<std::mutex> lock(m_HeldMutex);
            for (int i = 0; i < 8; ++i)
            {
                if (m_HeldButtons[i] != HeldInputRoute::None && (heldButtons & (1U << i)) == 0)
                {
                    buttons[i] = m_HeldButtons[i];
                    m_HeldButtons[i] = HeldInputRoute::None;
                    any = true;
                }
            }
            for (int vk = 0; vk < 256; ++vk)
            {
                const bool clientHeld = heldKeys32 && (heldKeys32[vk >> 3] & (1U << (vk & 7))) != 0;
                if (m_HeldKeys[vk].route != HeldInputRoute::None && !clientHeld)
                {
                    keys[vk] = m_HeldKeys[vk];
                    m_HeldKeys[vk] = {};
                    any = true;
                }
            }
        }
        if (!any) return;

        for (int i = 0; i < 8; ++i)
        {
            if (buttons[i] == HeldInputRoute::None) continue;
            proto::InputMouseButtonPayload up{};
            up.hdr.type = static_cast<uint8_t>(proto::AppPacketType::InputMouseButton);
            up.button = static_cast<uint8_t>(i + 1);
            up.isDown = 0;
            RouteMouseButton(up, buttons[i]);
            OSM_LOG_INFO("HostInputInjector released stale mouse button %d (route=%d)", i + 1,
                         static_cast<int>(buttons[i]));
        }
        for (int vk = 0; vk < 256; ++vk)
        {
            if (keys[vk].route == HeldInputRoute::None) continue;
            proto::InputKeyPayload up{};
            up.hdr.type = static_cast<uint8_t>(proto::AppPacketType::InputKey);
            up.vkCode = static_cast<uint16_t>(vk);
            up.scanCode = keys[vk].scanCode;
            up.isExtended = keys[vk].isExtended;
            up.isDown = 0;
            RouteKey(up, keys[vk].route);
            OSM_LOG_INFO("HostInputInjector released stale key vk=0x%02X (route=%d)", vk,
                         static_cast<int>(keys[vk].route));
        }
    }

    void HostInputInjector::ReleaseHeldInput()
    {
        ReconcileHeldInput(0, nullptr);
    }

    bool HostInputInjector::HasHeldInput() const
    {
        std::lock_guard<std::mutex> lock(m_HeldMutex);
        for (const auto route : m_HeldButtons)
        {
            if (route != HeldInputRoute::None) return true;
        }
        for (const auto& key : m_HeldKeys)
        {
            if (key.route != HeldInputRoute::None) return true;
        }
        return false;
    }

    void HostInputInjector::ReleaseAllInputs()
    {
        ReleaseHeldInput();
        if (m_VirtualDevices)
        {
            m_VirtualDevices->ReleaseAllVirtualInputs();
        }
        {
            std::lock_guard<std::mutex> lock(m_RectMutex);
            if (m_Touch) m_Touch->ReleaseAll();
        }

        if (m_AllowAgentForwarding && TryForwardReleaseAllToAgent())
        {
            if (m_LastInputDesk)
            {
                CloseDesktop(m_LastInputDesk);
                m_LastInputDesk = nullptr;
            }
            return;
        }

        HostSystemAgent::SyncThreadDesktopToInput(&m_LastInputDesk);

        const WORD modifiers[] = {VK_LCONTROL, VK_RCONTROL, VK_LSHIFT, VK_RSHIFT, VK_LMENU, VK_RMENU, VK_LWIN, VK_RWIN};
        for (WORD vk : modifiers)
        {
            if (GetAsyncKeyState(vk) & 0x8000)
            {
                INPUT in{};
                in.type = INPUT_KEYBOARD;
                in.ki.wVk = vk;
                in.ki.dwFlags = KEYEVENTF_KEYUP | ((vk == VK_RCONTROL || vk == VK_RMENU || vk == VK_LWIN || vk ==
                                                       VK_RWIN)
                                                       ? KEYEVENTF_EXTENDEDKEY
                                                       : 0);
                SendInput(1, &in, sizeof(INPUT));
            }
        }
        if (m_LastInputDesk)
        {
            CloseDesktop(m_LastInputDesk);
            m_LastInputDesk = nullptr;
        }
    }

    namespace
    {
        UINT SendInputWithDesktopRetry(INPUT& input, HDESK* lastDesk)
        {
            UINT sent = SendInput(1, &input, sizeof(INPUT));
            if (sent == 0)
            {
                // Force a fresh OpenInputDesktop + SetThreadDesktop rebind (never CloseDesktop
                // before SetThreadDesktop, which fails with ERROR_BUSY on the active desktop).
                HostSystemAgent::SyncThreadDesktopToInput(lastDesk, /*forceRebind=*/true);
                sent = SendInput(1, &input, sizeof(INPUT));
            }
            return sent;
        }
    }

    void HostInputInjector::HandleKey(const proto::InputKeyPayload& pkt)
    {
        HostSystemAgent::SyncThreadDesktopToInput(&m_LastInputDesk);

        INPUT input{};
        input.type = INPUT_KEYBOARD;
        input.ki.wVk = pkt.vkCode;
        input.ki.wScan = pkt.scanCode;
        if (pkt.scanCode == 0 && pkt.vkCode != 0)
        {
            input.ki.wScan = static_cast<WORD>(MapVirtualKeyW(pkt.vkCode, MAPVK_VK_TO_VSC));
        }
        DWORD flags = 0;
        if (!pkt.isDown) flags |= KEYEVENTF_KEYUP;
        if (pkt.isExtended) flags |= KEYEVENTF_EXTENDEDKEY;
        input.ki.dwFlags = flags;
        SendInputWithDesktopRetry(input, &m_LastInputDesk);
    }

    void HostInputInjector::HandleMouseMove(const proto::InputMouseMovePayload& pkt)
    {
        const bool confineRel = m_ConfineRelativeToRect.load();
        if (!pkt.isAbsolute)
        {
            m_LastRelativeMoveMs.store(NowMillis(), std::memory_order_relaxed);
            m_RelAccumX += static_cast<double>(pkt.xOrDeltaX);
            m_RelAccumY += static_cast<double>(pkt.yOrDeltaY);
            const int32_t dx = static_cast<int32_t>(std::lround(m_RelAccumX));
            const int32_t dy = static_cast<int32_t>(std::lround(m_RelAccumY));
            m_RelAccumX -= static_cast<double>(dx);
            m_RelAccumY -= static_cast<double>(dy);
            if (dx == 0 && dy == 0) return;

            HostSystemAgent::NotifyInjectedMouseMove(false, dx, dy, 0, 0);

            if (m_VirtualDevices && m_VirtualDevices->HasActiveHidConsumer())
            {
                HostPrivacyScreen::NotifyRemoteHidMouseActivity(false);
                m_VirtualDevices->PushMouseDelta(dx, dy);
                if (!m_LoggedFirstRelMove)
                {
                    m_LoggedFirstRelMove = true;
                    OSM_LOG_INFO("Host mouse relative input active (abs=0, path=USBIP-HID-Col01)");
                }
                if (confineRel)
                {
                    RECT disp{};
                    {
                        std::lock_guard<std::mutex> lock(m_RectMutex);
                        disp = m_DisplayRect;
                    }
                    // Never fight a 3D game's cursor lock/recenter with SetCursorPos clamping.
                    if (!HostSystemAgent::IsSmartFullscreenOrCursorLocked(disp))
                    {
                        POINT pt{};
                        if (GetCursorPos(&pt))
                        {
                            LONG maxX = std::max<LONG>(disp.left, disp.right - 1);
                            LONG maxY = std::max<LONG>(disp.top, disp.bottom - 1);
                            LONG cx = std::clamp<LONG>(pt.x, disp.left, maxX);
                            LONG cy = std::clamp<LONG>(pt.y, disp.top, maxY);
                            if (cx != pt.x || cy != pt.y)
                            {
                                SetCursorPos(cx, cy);
                            }
                        }
                    }
                }
                return;
            }

            // Fallback when USB/IP driver is unavailable: single-call SendInput relative move
            // for normal/fast flicks (only chunk extreme >1024px synthetic jumps).
            HostSystemAgent::SyncThreadDesktopToInput(&m_LastInputDesk);
            constexpr int32_t kMaxStep = 1024;
            const int32_t maxAbs = std::max(std::abs(dx), std::abs(dy));
            const int32_t chunks = (maxAbs <= kMaxStep) ? 1 : std::clamp((maxAbs + kMaxStep - 1) / kMaxStep, 2, 8);
            int32_t prevX = 0;
            int32_t prevY = 0;
            UINT totalSent = 0;
            for (int32_t i = 1; i <= chunks; ++i)
            {
                const int32_t curX = (dx * i) / chunks;
                const int32_t curY = (dy * i) / chunks;
                const LONG stepX = static_cast<LONG>(curX - prevX);
                const LONG stepY = static_cast<LONG>(curY - prevY);
                prevX = curX;
                prevY = curY;
                if (stepX == 0 && stepY == 0) continue;
                INPUT input{};
                input.type = INPUT_MOUSE;
                input.mi.dx = stepX;
                input.mi.dy = stepY;
                input.mi.dwFlags = MOUSEEVENTF_MOVE;
                totalSent += SendInputWithDesktopRetry(input, &m_LastInputDesk);
            }
            if (totalSent == 0 && !m_LoggedSendErr)
            {
                m_LoggedSendErr = true;
                OSM_LOG_WARN("Host SendInput(mouse move rel) failed (err=%lu)", GetLastError());
            }
            else if (totalSent > 0 && !m_LoggedFirstMove)
            {
                m_LoggedFirstMove = true;
                OSM_LOG_INFO("Host mouse input active (abs=0, fallback=SendInput)");
            }
            return;
        }

        HostSystemAgent::SyncThreadDesktopToInput(&m_LastInputDesk);

        INPUT input{};
        input.type = INPUT_MOUSE;
        m_RelAccumX = 0.0;
        m_RelAccumY = 0.0;
        RECT disp{};
        {
            std::lock_guard<std::mutex> lock(m_RectMutex);
            disp = m_DisplayRect;
        }
        int dispW = std::max(1L, disp.right - disp.left);
        int dispH = std::max(1L, disp.bottom - disp.top);
        int vx = GetSystemMetrics(SM_XVIRTUALSCREEN);
        int vy = GetSystemMetrics(SM_YVIRTUALSCREEN);
        int vw = std::max(1, GetSystemMetrics(SM_CXVIRTUALSCREEN));
        int vh = std::max(1, GetSystemMetrics(SM_CYVIRTUALSCREEN));

        double nx = std::clamp(static_cast<double>(pkt.xOrDeltaX), 0.0, 1.0);
        double ny = std::clamp(static_cast<double>(pkt.yOrDeltaY), 0.0, 1.0);
        double targetScreenX = disp.left + nx * static_cast<double>(std::max(1, dispW - 1));
        double targetScreenY = disp.top + ny * static_cast<double>(std::max(1, dispH - 1));
        const int32_t targetPxX = static_cast<int32_t>(std::lround(targetScreenX));
        const int32_t targetPxY = static_cast<int32_t>(std::lround(targetScreenY));

        HostSystemAgent::NotifyInjectedMouseMove(true, 0, 0, targetPxX, targetPxY);

        const int primW = std::max(1, GetSystemMetrics(SM_CXSCREEN));
        const int primH = std::max(1, GetSystemMetrics(SM_CYSCREEN));
        const bool isPrimaryDisplay =
            (disp.left == 0 && disp.top == 0 && dispW == primW && dispH == primH);

        if (isPrimaryDisplay && m_VirtualDevices && m_VirtualDevices->HasActiveHidConsumer() &&
            !HostSystemAgent::IsNonDefaultInputDesktop())
        {
            const uint16_t hidX = static_cast<uint16_t>(std::clamp<long>(
                static_cast<long>(std::lround(nx * 32767.0)), 0L, 32767L));
            const uint16_t hidY = static_cast<uint16_t>(std::clamp<long>(
                static_cast<long>(std::lround(ny * 32767.0)), 0L, 32767L));
            HostPrivacyScreen::NotifyRemoteHidMouseActivity(false);
            m_VirtualDevices->PushMouseAbsolute(hidX, hidY);
            m_LastHidAbsTargetX.store(targetPxX, std::memory_order_relaxed);
            m_LastHidAbsTargetY.store(targetPxY, std::memory_order_relaxed);
            m_LastHidAbsMoveMs.store(NowMillis(), std::memory_order_relaxed);

            // Keep cached UAC/secure-desktop coordinates fresh in case desktop switches.
            m_HasLastAbsPos = true;
            m_LastAbsDx = static_cast<LONG>(std::clamp<long>(
                static_cast<long>(std::lround(nx * 65535.0)), 0L, 65535L));
            m_LastAbsDy = static_cast<LONG>(std::clamp<long>(
                static_cast<long>(std::lround(ny * 65535.0)), 0L, 65535L));
            m_LastAbsVirtualDesk = false;

            if (!m_LoggedFirstMove)
            {
                m_LoggedFirstMove = true;
                OSM_LOG_INFO("Host mouse input active (abs=1, path=USBIP-HID-Col02)");
            }
            return;
        }

        const bool multiMon = (vx != 0 || vy != 0 || vw != dispW || vh != dispH || disp.left != 0 || disp.top != 0);
        if (multiMon)
        {
            LONG absX = static_cast<LONG>(std::lround(
                ((targetScreenX - vx) * 65535.0) / static_cast<double>(std::max(1, vw - 1))));
            LONG absY = static_cast<LONG>(std::lround(
                ((targetScreenY - vy) * 65535.0) / static_cast<double>(std::max(1, vh - 1))));
            input.mi.dx = std::clamp(absX, 0L, 65535L);
            input.mi.dy = std::clamp(absY, 0L, 65535L);
            input.mi.dwFlags = MOUSEEVENTF_MOVE | MOUSEEVENTF_ABSOLUTE | MOUSEEVENTF_VIRTUALDESK;
            m_HasLastAbsPos = true;
            m_LastAbsDx = input.mi.dx;
            m_LastAbsDy = input.mi.dy;
            m_LastAbsVirtualDesk = true;
        }
        else
        {
            LONG absX = static_cast<LONG>(std::lround(
                (targetScreenX * 65535.0) / static_cast<double>(std::max(1, dispW - 1))));
            LONG absY = static_cast<LONG>(std::lround(
                (targetScreenY * 65535.0) / static_cast<double>(std::max(1, dispH - 1))));
            input.mi.dx = std::clamp(absX, 0L, 65535L);
            input.mi.dy = std::clamp(absY, 0L, 65535L);
            input.mi.dwFlags = MOUSEEVENTF_MOVE | MOUSEEVENTF_ABSOLUTE;
            m_HasLastAbsPos = true;
            m_LastAbsDx = input.mi.dx;
            m_LastAbsDy = input.mi.dy;
            m_LastAbsVirtualDesk = false;
        }

        UINT sent = SendInputWithDesktopRetry(input, &m_LastInputDesk);
        if (sent == 0)
        {
            DWORD err = GetLastError();
            if (!m_LoggedSendErr)
            {
                m_LoggedSendErr = true;
                OSM_LOG_WARN("Host SendInput(mouse move) failed (err=%lu, abs=1)", err);
            }
            SetCursorPos(static_cast<int>(std::lround(targetScreenX)),
                         static_cast<int>(std::lround(targetScreenY)));
        }
        else if (!m_LoggedFirstMove)
        {
            m_LoggedFirstMove = true;
            OSM_LOG_INFO("Host mouse input active (abs=1)");
        }
    }

    bool HostInputInjector::HandleMouseButtonLocal(const proto::InputMouseButtonPayload& pkt)
    {
        HostSystemAgent::SyncThreadDesktopToInput(&m_LastInputDesk);

        if (pkt.button == 1 && pkt.isDown != 0 && !m_UseVirtualMouse.load(std::memory_order_relaxed))
        {
            POINT curPt{};
            if (GetCursorPos(&curPt))
            {
                HostSystemAgent::TryMitigateGhostOverlayAtPoint(curPt);
            }
        }

        INPUT input{};
        input.type = INPUT_MOUSE;

        switch (pkt.button)
        {
        case 1: input.mi.dwFlags = pkt.isDown ? MOUSEEVENTF_LEFTDOWN : MOUSEEVENTF_LEFTUP;
            break;
        case 2: input.mi.dwFlags = pkt.isDown ? MOUSEEVENTF_MIDDLEDOWN : MOUSEEVENTF_MIDDLEUP;
            break;
        case 3: input.mi.dwFlags = pkt.isDown ? MOUSEEVENTF_RIGHTDOWN : MOUSEEVENTF_RIGHTUP;
            break;
        case 4: input.mi.dwFlags = pkt.isDown ? MOUSEEVENTF_XDOWN : MOUSEEVENTF_XUP;
            input.mi.mouseData = XBUTTON1;
            break;
        case 5: input.mi.dwFlags = pkt.isDown ? MOUSEEVENTF_XDOWN : MOUSEEVENTF_XUP;
            input.mi.mouseData = XBUTTON2;
            break;
        default: return true;
        }

        // On UAC / Winlogon secure desktop, pair button transitions with the last absolute cursor
        // coordinate so clicks are guaranteed to land on the intended Yes/No/Close button.
        if (m_HasLastAbsPos && HostSystemAgent::IsNonDefaultInputDesktop())
        {
            input.mi.dx = m_LastAbsDx;
            input.mi.dy = m_LastAbsDy;
            input.mi.dwFlags |= MOUSEEVENTF_MOVE | MOUSEEVENTF_ABSOLUTE |
                                (m_LastAbsVirtualDesk ? MOUSEEVENTF_VIRTUALDESK : 0);
        }

        if (SendInputWithDesktopRetry(input, &m_LastInputDesk) == 0)
        {
            if (!m_LoggedSendErr)
            {
                m_LoggedSendErr = true;
                OSM_LOG_WARN("Host SendInput(mouse button %u) failed (err=%lu)", pkt.button, GetLastError());
            }
            return false;
        }
        return true;
    }

    void HostInputInjector::HandleMouseWheel(const proto::InputMouseWheelPayload& pkt)
    {
        if (ShouldUseVirtualMouseForButtons())
        {
            m_WheelAccumY += static_cast<int32_t>(pkt.deltaY);
            int32_t stepsY = m_WheelAccumY / WHEEL_DELTA;
            m_WheelAccumY -= stepsY * WHEEL_DELTA;

            m_WheelAccumX += static_cast<int32_t>(pkt.deltaX);
            int32_t stepsX = m_WheelAccumX / WHEEL_DELTA;
            m_WheelAccumX -= stepsX * WHEEL_DELTA;

            if (stepsY != 0 || stepsX != 0)
            {
                m_VirtualDevices->PushMouseWheel(
                    static_cast<int8_t>(std::clamp<int32_t>(stepsY, -127, 127)),
                    static_cast<int8_t>(std::clamp<int32_t>(stepsX, -127, 127)));
            }
            return;
        }

        HostSystemAgent::SyncThreadDesktopToInput(&m_LastInputDesk);

        if (pkt.deltaY != 0)
        {
            INPUT input{};
            input.type = INPUT_MOUSE;
            input.mi.dwFlags = MOUSEEVENTF_WHEEL;
            input.mi.mouseData = static_cast<DWORD>(static_cast<int32_t>(pkt.deltaY));
            SendInputWithDesktopRetry(input, &m_LastInputDesk);
        }
        if (pkt.deltaX != 0)
        {
            INPUT input{};
            input.type = INPUT_MOUSE;
            input.mi.dwFlags = MOUSEEVENTF_HWHEEL;
            input.mi.mouseData = static_cast<DWORD>(static_cast<int32_t>(pkt.deltaX));
            SendInputWithDesktopRetry(input, &m_LastInputDesk);
        }
    }

    bool HostInputInjector::MapAsciiToUsKeystroke(wchar_t ch, bool capsLockOn, AsciiUsKeystroke& out)
    {
        out = AsciiUsKeystroke{};
        if (ch < 0x20 || ch > 0x7E) return false;

        if (ch == L' ')
        {
            out.vk = VK_SPACE;
            out.scan = 0x39;
            out.needShift = false;
            return true;
        }

        static constexpr uint16_t kLetterScans[26] = {
            0x1E, // A
            0x30, // B
            0x2E, // C
            0x20, // D
            0x12, // E
            0x21, // F
            0x22, // G
            0x23, // H
            0x17, // I
            0x24, // J
            0x25, // K
            0x26, // L
            0x32, // M
            0x31, // N
            0x18, // O
            0x19, // P
            0x10, // Q
            0x13, // R
            0x1F, // S
            0x14, // T
            0x16, // U
            0x2F, // V
            0x11, // W
            0x2D, // X
            0x15, // Y
            0x2C  // Z
        };
        if (ch >= L'a' && ch <= L'z')
        {
            const size_t idx = static_cast<size_t>(ch - L'a');
            out.vk = static_cast<uint16_t>('A' + idx);
            out.scan = kLetterScans[idx];
            out.needShift = capsLockOn;
            return true;
        }
        if (ch >= L'A' && ch <= L'Z')
        {
            const size_t idx = static_cast<size_t>(ch - L'A');
            out.vk = static_cast<uint16_t>('A' + idx);
            out.scan = kLetterScans[idx];
            out.needShift = !capsLockOn;
            return true;
        }

        static constexpr uint16_t kDigitScans[10] = {
            0x0B, // 0
            0x02, // 1
            0x03, // 2
            0x04, // 3
            0x05, // 4
            0x06, // 5
            0x07, // 6
            0x08, // 7
            0x09, // 8
            0x0A  // 9
        };
        if (ch >= L'0' && ch <= L'9')
        {
            const size_t idx = static_cast<size_t>(ch - L'0');
            out.vk = static_cast<uint16_t>('0' + idx);
            out.scan = kDigitScans[idx];
            out.needShift = false;
            return true;
        }

        static constexpr wchar_t kShiftedDigits[10] = {
            L')', L'!', L'@', L'#', L'$', L'%', L'^', L'&', L'*', L'('
        };
        for (size_t i = 0; i < 10; ++i)
        {
            if (ch == kShiftedDigits[i])
            {
                out.vk = static_cast<uint16_t>('0' + i);
                out.scan = kDigitScans[i];
                out.needShift = true;
                return true;
            }
        }

        struct OemEntry
        {
            wchar_t unshifted;
            wchar_t shifted;
            uint16_t vk;
            uint16_t scan;
        };
        static constexpr OemEntry kOems[] = {
            {L'`',  L'~', VK_OEM_3,      0x29},
            {L'-',  L'_', VK_OEM_MINUS,  0x0C},
            {L'=',  L'+', VK_OEM_PLUS,   0x0D},
            {L'[',  L'{', VK_OEM_4,      0x1A},
            {L']',  L'}', VK_OEM_6,      0x1B},
            {L'\\', L'|', VK_OEM_5,      0x2B},
            {L';',  L':', VK_OEM_1,      0x27},
            {L'\'', L'"', VK_OEM_7,      0x28},
            {L',',  L'<', VK_OEM_COMMA,  0x33},
            {L'.',  L'>', VK_OEM_PERIOD, 0x34},
            {L'/',  L'?', VK_OEM_2,      0x35}
        };
        for (const auto& e : kOems)
        {
            if (ch == e.unshifted || ch == e.shifted)
            {
                out.vk = e.vk;
                out.scan = e.scan;
                out.needShift = (ch == e.shifted);
                return true;
            }
        }
        return false;
    }

    void HostInputInjector::HandleUnicodeText(const uint8_t* data, size_t len)
    {
        if (len <= sizeof(proto::AppPacketHeader)) return;
        HostSystemAgent::SyncThreadDesktopToInput(&m_LastInputDesk);

        const char* utf8 = reinterpret_cast<const char*>(data + sizeof(proto::AppPacketHeader));
        int utf8Len = static_cast<int>(len - sizeof(proto::AppPacketHeader));

        int wlen = MultiByteToWideChar(CP_UTF8, 0, utf8, utf8Len, nullptr, 0);
        if (wlen <= 0) return;
        std::wstring wide(static_cast<size_t>(wlen), L'\0');
        MultiByteToWideChar(CP_UTF8, 0, utf8, utf8Len, wide.data(), wlen);

        const bool isAuthPrompt =
            (HostSystemAgent::QueryAuthPromptKind() != AuthPromptKind::None) ||
            HostSystemAgent::IsNonDefaultInputDesktop();

        auto isAllAsciiOrControl = [&](const std::wstring& text) -> bool
        {
            for (wchar_t ch : text)
            {
                if (ch != L'\r' && ch != L'\n' && ch != L'\t' && (ch < 0x20 || ch > 0x7E))
                {
                    return false;
                }
            }
            return true;
        };

        auto isAuthPromptStillActive = []() -> bool
        {
            return (HostSystemAgent::QueryAuthPromptKind() != AuthPromptKind::None) ||
                   HostSystemAgent::IsNonDefaultInputDesktop();
        };

        // On Lock Screen / Boot Login (LogonUI.exe), UAC (consent.exe), and Windows Security
        // (CredentialUIBroker.exe), 0ms KEYEVENTF_UNICODE bursts are frequently dropped or scrambled
        // on the Winlogon secure desktop, and repeated digits (e.g. "88"/"11") coalesce on USB HID.
        // Inject paced, CapsLock-compensated hardware VK+ScanCode keystrokes instead.
        if (isAuthPrompt && !wide.empty() && wide.size() <= 128 && isAllAsciiOrControl(wide))
        {
            const bool capsLockOn = (GetKeyState(VK_CAPITAL) & 0x0001) != 0;
            constexpr WORD kLShiftScan = 0x2A;
            constexpr WORD kReturnScan = 0x1C;
            constexpr WORD kTabScan = 0x0F;

            const bool useVirtualHid = (m_VirtualDevices != nullptr && m_VirtualDevices->HasActiveKeyboardHidConsumer());
            auto emitKey = [&](WORD vk, WORD scan, bool down)
            {
                if (useVirtualHid)
                {
                    m_VirtualDevices->PushKeyEvent(vk, scan, false, down);
                }
                else
                {
                    INPUT in{};
                    in.type = INPUT_KEYBOARD;
                    in.ki.wVk = vk;
                    in.ki.wScan = scan;
                    in.ki.dwFlags = down ? 0 : KEYEVENTF_KEYUP;
                    SendInputWithDesktopRetry(in, &m_LastInputDesk);
                }
            };

            wchar_t prevCh = 0;
            for (size_t i = 0; i < wide.size(); ++i)
            {
                const wchar_t ch = wide[i];
                if (ch == L'\r' || ch == L'\n')
                {
                    if (ch == L'\r' && i + 1 < wide.size() && wide[i + 1] == L'\n') ++i;
                    // Give LogonUI / Windows Hello PIN time to settle and auto-submit if PIN length matched.
                    // If the prompt already dismissed (PIN auto-unlocked), skip Enter so no stray Enter hits desktop!
                    Sleep(200);
                    if (isAuthPromptStillActive())
                    {
                        emitKey(VK_RETURN, kReturnScan, true);
                        Sleep(22);
                        emitKey(VK_RETURN, kReturnScan, false);
                    }
                    prevCh = 0;
                    continue;
                }
                if (ch == L'\t')
                {
                    emitKey(VK_TAB, kTabScan, true);
                    Sleep(14);
                    emitKey(VK_TAB, kTabScan, false);
                    Sleep(12);
                    prevCh = ch;
                    continue;
                }

                AsciiUsKeystroke ks{};
                if (!MapAsciiToUsKeystroke(ch, capsLockOn, ks))
                {
                    continue;
                }
                if (ch == prevCh)
                {
                    // Extra gap between repeated identical keys (e.g. "11", "88") prevents LogonUI/HID coalescing.
                    Sleep(24);
                }
                if (ks.needShift)
                {
                    emitKey(VK_LSHIFT, kLShiftScan, true);
                    Sleep(10);
                }
                emitKey(ks.vk, ks.scan, true);
                Sleep(14);
                emitKey(ks.vk, ks.scan, false);
                Sleep(12);
                if (ks.needShift)
                {
                    emitKey(VK_LSHIFT, kLShiftScan, false);
                    Sleep(10);
                }
                else
                {
                    Sleep(8);
                }
                prevCh = ch;
            }
            OSM_LOG_INFO("HandleUnicodeText: paced auth ASCII injection done (len=%zu, caps=%d, via=%s)",
                         wide.size(), capsLockOn ? 1 : 0, useVirtualHid ? "VirtualHID" : "SendInput");
            return;
        }

        // Non-ASCII password during auth prompt: pace KEYEVENTF_UNICODE per character instead of 0ms bursts.
        if (isAuthPrompt && !wide.empty() && wide.size() <= 128)
        {
            constexpr WORD kReturnScan = 0x1C;
            constexpr WORD kTabScan = 0x0F;
            for (size_t i = 0; i < wide.size(); ++i)
            {
                const wchar_t ch = wide[i];
                if (ch == L'\r' || ch == L'\n')
                {
                    if (ch == L'\r' && i + 1 < wide.size() && wide[i + 1] == L'\n') ++i;
                    Sleep(200);
                    if (isAuthPromptStillActive())
                    {
                        INPUT d{};
                        d.type = INPUT_KEYBOARD;
                        d.ki.wVk = VK_RETURN;
                        d.ki.wScan = kReturnScan;
                        SendInputWithDesktopRetry(d, &m_LastInputDesk);
                        Sleep(22);
                        d.ki.dwFlags = KEYEVENTF_KEYUP;
                        SendInputWithDesktopRetry(d, &m_LastInputDesk);
                    }
                    continue;
                }
                if (ch == L'\t')
                {
                    INPUT d{};
                    d.type = INPUT_KEYBOARD;
                    d.ki.wVk = VK_TAB;
                    d.ki.wScan = kTabScan;
                    SendInputWithDesktopRetry(d, &m_LastInputDesk);
                    Sleep(14);
                    d.ki.dwFlags = KEYEVENTF_KEYUP;
                    SendInputWithDesktopRetry(d, &m_LastInputDesk);
                    Sleep(12);
                    continue;
                }
                INPUT d{};
                d.type = INPUT_KEYBOARD;
                d.ki.wScan = ch;
                d.ki.dwFlags = KEYEVENTF_UNICODE;
                SendInputWithDesktopRetry(d, &m_LastInputDesk);
                Sleep(14);
                d.ki.dwFlags = KEYEVENTF_UNICODE | KEYEVENTF_KEYUP;
                SendInputWithDesktopRetry(d, &m_LastInputDesk);
                Sleep(14);
            }
            return;
        }

        std::vector<INPUT> inputs;
        inputs.reserve(wide.size() * 2);

        auto pushVkTap = [&](WORD vk)
        {
            const WORD scan = static_cast<WORD>(MapVirtualKeyW(vk, MAPVK_VK_TO_VSC));
            INPUT down{};
            down.type = INPUT_KEYBOARD;
            down.ki.wVk = vk;
            down.ki.wScan = scan;
            inputs.push_back(down);

            INPUT up = down;
            up.ki.dwFlags = KEYEVENTF_KEYUP;
            inputs.push_back(up);
        };

        for (size_t i = 0; i < wide.size(); ++i)
        {
            const wchar_t ch = wide[i];
            if (ch == L'\r')
            {
                if (i + 1 < wide.size() && wide[i + 1] == L'\n') ++i;
                pushVkTap(VK_RETURN);
                continue;
            }
            if (ch == L'\n')
            {
                pushVkTap(VK_RETURN);
                continue;
            }
            if (ch == L'\t')
            {
                pushVkTap(VK_TAB);
                continue;
            }

            // Emit UTF-16 surrogate pairs in proper [high_down, low_down, high_up, low_up] order
            // so emoji and supplementary CJK characters inject cleanly into Win32/Electron apps.
            if (ch >= 0xD800 && ch <= 0xDBFF && i + 1 < wide.size() &&
                wide[i + 1] >= 0xDC00 && wide[i + 1] <= 0xDFFF)
            {
                const wchar_t lo = wide[++i];
                INPUT d1{};
                d1.type = INPUT_KEYBOARD;
                d1.ki.wScan = ch;
                d1.ki.dwFlags = KEYEVENTF_UNICODE;
                INPUT d2{};
                d2.type = INPUT_KEYBOARD;
                d2.ki.wScan = lo;
                d2.ki.dwFlags = KEYEVENTF_UNICODE;
                INPUT u1 = d1;
                u1.ki.dwFlags = KEYEVENTF_UNICODE | KEYEVENTF_KEYUP;
                INPUT u2 = d2;
                u2.ki.dwFlags = KEYEVENTF_UNICODE | KEYEVENTF_KEYUP;
                inputs.push_back(d1);
                inputs.push_back(d2);
                inputs.push_back(u1);
                inputs.push_back(u2);
                continue;
            }

            INPUT down{};
            down.type = INPUT_KEYBOARD;
            down.ki.wScan = ch;
            down.ki.dwFlags = KEYEVENTF_UNICODE;
            inputs.push_back(down);

            INPUT up = down;
            up.ki.dwFlags = KEYEVENTF_UNICODE | KEYEVENTF_KEYUP;
            inputs.push_back(up);
        }

        // Send in small batches with desktop-rebind retry so stale UAC/Winlogon desktops
        // or partial SendInput queue pressure never silently drop symbols or characters.
        size_t pos = 0;
        constexpr size_t kBatchInputs = 16;
        while (pos < inputs.size())
        {
            const UINT batch = static_cast<UINT>(std::min<size_t>(kBatchInputs, inputs.size() - pos));
            UINT sent = SendInput(batch, inputs.data() + pos, sizeof(INPUT));
            if (sent == 0)
            {
                HostSystemAgent::SyncThreadDesktopToInput(&m_LastInputDesk, /*forceRebind=*/true);
                sent = SendInput(batch, inputs.data() + pos, sizeof(INPUT));
                if (sent == 0)
                {
                    OSM_LOG_WARN("HandleUnicodeText SendInput failed (err=%lu, remaining=%zu)",
                                 GetLastError(), inputs.size() - pos);
                    break;
                }
            }
            pos += sent;
        }
    }

    void HostInputInjector::HandleTouch(const uint8_t* data, size_t len)
    {
        HostTouchInjector* touch = nullptr;
        {
            std::lock_guard<std::mutex> lock(m_RectMutex);
            if (!m_Touch)
            {
                if (!HostTouchInjector::IsSupported()) return;
                m_Touch = std::make_unique<HostTouchInjector>();
                m_Touch->SetTargetDisplayRect(m_DisplayRect);
            }
            touch = m_Touch.get();
        }
        touch->Submit(data, len);
    }
}
