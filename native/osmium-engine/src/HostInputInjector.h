#pragma once

#include "OsmiumCommon.h"
#include "OsmiumProtocol.h"
#include "HostSystemAgent.h"
#include "HostTouchInjector.h"
#include <atomic>
#include <memory>
#include <mutex>

namespace osmium
{
    class UsbIpVirtualDevices;

    // Which backend injected a held key/button. A release must leave through the same backend:
    // a SendInput LEFTDOWN followed by a virtual-HID "up" (Smart mouse mode flipping mid-drag)
    // never releases anything on the host.
    enum class HeldInputRoute : uint8_t
    {
        None = 0,
        Local = 1,
        Agent = 2,
        VirtualHid = 3
    };

    class HostInputInjector
    {
    public:
        explicit HostInputInjector(bool allowAgentForwarding = true);
        ~HostInputInjector();

        HostInputInjector(const HostInputInjector&) = delete;
        HostInputInjector& operator=(const HostInputInjector&) = delete;

        void SetTargetDisplayRect(RECT rect);
        void SetConfineRelativeToTargetRect(bool confine);
        void SetEnabled(bool enabled) { m_Enabled = enabled; }
        void SetVirtualDevices(UsbIpVirtualDevices* virtualDevices) { m_VirtualDevices = virtualDevices; }
        void SetVirtualMousePreferred(bool preferred) { m_UseVirtualMouse.store(preferred); }

        void InjectPacket(const uint8_t* data, size_t len);
        void ReleaseAllInputs();

        // Releases every key/button this injector pressed that the client snapshot no longer holds.
        // heldButtons bit (n-1) = InputMouseButtonPayload::button n; heldKeys = 256-bit VK bitmap.
        void ReconcileHeldInput(uint8_t heldButtons, const uint8_t* heldKeys32);
        void ReleaseHeldInput();
        bool HasHeldInput() const;

        struct AsciiUsKeystroke
        {
            uint16_t vk = 0;
            uint16_t scan = 0;
            bool needShift = false;
        };

        // Pure, layout-independent US-101 ASCII -> (VK, ScanCode, Shift) mapper with CapsLock compensation.
        // Used during Lock Screen / UAC / CredentialUI password & PIN injection so background thread
        // keyboard layouts, Chinese IMEs, or an active CapsLock LED can never corrupt credentials.
        static bool MapAsciiToUsKeystroke(wchar_t ch, bool capsLockOn, AsciiUsKeystroke& out);

    private:
        bool IsTargetDisplayPrimary() const;
        bool WillUseVirtualMouse(const uint8_t* data, size_t len) const;
        bool ShouldUseVirtualMouseForButtons() const;
        bool ShouldUseVirtualKeyboard(const proto::InputKeyPayload& pkt) const;
        bool EnsureAgentConnectedLocked();
        void CloseAgentPipeLocked();
        bool SendAgentMessageLocked(AgentInputOp op, const void* payload, size_t payloadLen);
        bool TryForwardPacketToAgent(const uint8_t* data, size_t len);
        bool TryForwardReleaseAllToAgent();

        void InjectKey(const proto::InputKeyPayload& pkt);
        void InjectMouseButton(const proto::InputMouseButtonPayload& pkt);
        HeldInputRoute RouteKey(const proto::InputKeyPayload& pkt, HeldInputRoute forced);
        HeldInputRoute RouteMouseButton(const proto::InputMouseButtonPayload& pkt, HeldInputRoute forced);

        void HandleKey(const proto::InputKeyPayload& pkt);
        void HandleMouseMove(const proto::InputMouseMovePayload& pkt);
        bool HandleMouseButtonLocal(const proto::InputMouseButtonPayload& pkt);
        void HandleMouseWheel(const proto::InputMouseWheelPayload& pkt);
        void HandleUnicodeText(const uint8_t* data, size_t len);
        void HandleTouch(const uint8_t* data, size_t len);

        RECT m_DisplayRect{0, 0, 1920, 1080};
        std::unique_ptr<HostTouchInjector> m_Touch;
        mutable std::mutex m_RectMutex;
        std::atomic<bool> m_Enabled{true};
        std::atomic<bool> m_UseVirtualMouse{false};
        std::atomic<bool> m_ConfineRelativeToRect{false};
        std::atomic<uint64_t> m_LastRelativeMoveMs{0};
        std::atomic<uint64_t> m_LastHidAbsMoveMs{0};
        std::atomic<int32_t> m_LastHidAbsTargetX{0};
        std::atomic<int32_t> m_LastHidAbsTargetY{0};
        UsbIpVirtualDevices* m_VirtualDevices = nullptr;
        HDESK m_LastInputDesk = nullptr;
        int32_t m_WheelAccumX = 0;
        int32_t m_WheelAccumY = 0;
        double m_RelAccumX = 0.0;
        double m_RelAccumY = 0.0;
        bool m_HasLastAbsPos = false;
        LONG m_LastAbsDx = 0;
        LONG m_LastAbsDy = 0;
        bool m_LastAbsVirtualDesk = false;
        bool m_LoggedFirstMove = false;
        bool m_LoggedFirstRelMove = false;
        bool m_LoggedFirstButton = false;
        bool m_LoggedSendErr = false;

        bool m_AllowAgentForwarding = true;
        std::mutex m_AgentMutex;
        HANDLE m_AgentPipe = INVALID_HANDLE_VALUE;
        uint64_t m_LastAgentProbeMs = 0;
        std::atomic<bool> m_AgentRectDirty{true};
        std::atomic<bool> m_AgentConfineDirty{true};
        bool m_LoggedAgentErr = false;

        struct HeldKey
        {
            HeldInputRoute route = HeldInputRoute::None;
            uint8_t isExtended = 0;
            uint16_t scanCode = 0;
        };

        mutable std::mutex m_HeldMutex;
        HeldInputRoute m_HeldButtons[8]{};
        HeldKey m_HeldKeys[256]{};
    };
}
