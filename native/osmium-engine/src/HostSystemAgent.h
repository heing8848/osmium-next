#pragma once

#include "OsmiumCommon.h"
#include <cstdint>
#include <string>
#include <vector>

namespace osmium
{
    struct HostCursorSnapshot
    {
        bool visible = true;
        bool locked3D = false;
        bool useVideoCursor = false;
        bool hasImage = false;
        uint16_t width = 0;
        uint16_t height = 0;
        int16_t hotX = 0;
        int16_t hotY = 0;
        uint16_t nativeWidth = 0;
        uint16_t nativeHeight = 0;
        uint16_t hostDispW = 0;
        uint16_t hostDispH = 0;
        uint32_t shapeHash = 0;
        float normX = 0.5f;
        float normY = 0.5f;
        std::string lockReason;
        std::string fgProcessName;
        std::vector<uint8_t> bgraPixels; // width * height * 4 premultiplied BGRA (only populated when image changed or requested)
    };
    constexpr uint32_t kAgentInputMagic = 0x494D534Fu; // 'OSMI'

    enum class AgentInputOp : uint8_t
    {
        Ping = 1,
        SetDisplayRect = 2,
        InjectPacket = 3,
        ReleaseAllInputs = 4,
        SetConfineRelative = 5,
        RestoreDisplayTopology = 6
    };

#pragma pack(push, 1)
    struct AgentInputMsgHeader
    {
        uint32_t magic;
        uint8_t op;
        uint8_t reserved[3];
        uint32_t payloadLen;
    };
#pragma pack(pop)

    class HostSystemAgent
    {
    public:
        HostSystemAgent() = default;
        ~HostSystemAgent();

        static bool SyncThreadDesktopToInput(HDESK* inOutLastDesk = nullptr, bool forceRebind = false);
        static bool IsNonDefaultInputDesktop();
        static bool IsSessionLocked();
        static bool IsSmartFullscreenOrCursorLocked(RECT targetDisplayRect);
        static bool CaptureHostCursorSnapshot(RECT targetDisplayRect,
                                              uint32_t lastSentShapeHash,
                                              HostCursorSnapshot& outSnap);
        static void NotifyInjectedMouseMove(bool isAbsolute, int32_t dx, int32_t dy, int32_t screenX, int32_t screenY);
        static void NotifyDxgiPointerState(bool seen, bool visible, bool transparent);
        static void ResetSmartCursorDetector();
        static bool SetTabletKeyboardEnabled(bool enabled);
        static void SuppressTabletKeyboardIfVisible();
        static void RestoreTabletKeyboardPolicy();

        bool SendCtrlAltDel();
        bool OpenTaskManager();

        void ResetOnDisconnect();

        static int RunSystemServiceMain();
        static int RunOneShotSasServiceMain();
        static int RunInputAgentMain();

        static bool InstallSystemService();
        static bool UninstallSystemService();
        static bool IsSystemServiceRunning();

        static std::wstring GetInputAgentPipeName(DWORD sessionId);
        static bool RequestServiceEnsureInputAgent(DWORD timeoutMs = 2000);
        static bool RequestServiceRestartVirtualDisplay(DWORD timeoutMs = 8000);
        static bool EnsureWebClientServiceRunning(DWORD timeoutMs = 6000);

    private:
        bool EnsureSoftwareSasPolicyEnabled();
        void RestoreSoftwareSasPolicy();
        bool InvokeSasViaLocalSystemHelper();

        bool m_ModifiedSasReg = false;
        bool m_HadOrigSasVal = false;
        DWORD m_OrigSasVal = 0;
    };
}
