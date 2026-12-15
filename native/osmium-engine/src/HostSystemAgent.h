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

    enum class AuthPromptKind : uint8_t
    {
        None = 0,
        LockScreen = 1,
        CredentialUi = 2,
        Uac = 3
    };

    struct Smart3DDecisionInput
    {
        bool hasForeground = false;
        bool fgIsSelf = false;
        bool fgIsNonShell = false;
        bool isSystemAuthPrompt = false;
        bool isKnownDesktopApp = false;
        bool cursorSuppressed = false;
        bool ciOk = false;
        bool ciShowing = true;
        bool cursorTransparent = false;
        bool dxgiUsable = false;
        bool dxgiVisible = true;
        bool dxgiTransparent = false;
        bool tightClip = false;
        bool centerWarpLocked = false;
        bool hasWindowConfinedClip = false;
        bool d3dFullscreen = false;
        bool coversFullMonitor = false;
        bool hasCaption = true;
        bool recentMouseMove = false;
        int hiddenAfterMoveStreak = 0;
    };

    class HostSystemAgent
    {
    public:
        HostSystemAgent() = default;
        ~HostSystemAgent();

        static bool SyncThreadDesktopToInput(HDESK* inOutLastDesk = nullptr, bool forceRebind = false);
        static bool IsNonDefaultInputDesktop();
        static bool IsSessionLocked();
        static AuthPromptKind ClassifyWtsAuthPrompt(bool wtsQueried,
                                                    uint32_t sessionFlags,
                                                    int32_t sessionState,
                                                    bool userNameEmpty,
                                                    bool isNonDefaultDesktop,
                                                    bool consentExeRunning)
        {
            constexpr uint32_t kWtsSessionFlagsLock = 0U;   // WTS_SESSIONSTATE_LOCK
            constexpr uint32_t kWtsSessionFlagsUnlock = 1U; // WTS_SESSIONSTATE_UNLOCK
            constexpr int32_t kWtsStateActive = 0;          // WTSActive
            if (wtsQueried)
            {
                if (sessionFlags == kWtsSessionFlagsLock)
                {
                    return AuthPromptKind::LockScreen;
                }
                // Pre-login boot screen: active console session exists in WTSConnected / empty UserName
                // with SessionFlags == WTS_SESSIONSTATE_UNKNOWN (0xFFFFFFFF), NEVER an unlocked UAC prompt.
                if (userNameEmpty || sessionState != kWtsStateActive)
                {
                    return AuthPromptKind::LockScreen;
                }
                if (isNonDefaultDesktop)
                {
                    if (consentExeRunning || sessionFlags == kWtsSessionFlagsUnlock)
                    {
                        return AuthPromptKind::Uac;
                    }
                    return AuthPromptKind::LockScreen;
                }
                return AuthPromptKind::None;
            }
            if (isNonDefaultDesktop)
            {
                return consentExeRunning ? AuthPromptKind::Uac : AuthPromptKind::LockScreen;
            }
            return AuthPromptKind::None;
        }
        static bool ClassifyLockScreenPrefersPin(const std::string& lastProviderGuid,
                                                 bool ngcPinProviderEnabled,
                                                 bool hasEnrolledBiometrics)
        {
            if (!ngcPinProviderEnabled) return false;
            std::string norm;
            norm.reserve(lastProviderGuid.size());
            for (char ch : lastProviderGuid)
            {
                if (ch == ' ' || ch == '\t' || ch == '\r' || ch == '\n') continue;
                if (ch >= 'A' && ch <= 'Z') norm.push_back(static_cast<char>(ch - 'A' + 'a'));
                else norm.push_back(ch);
            }
            if (norm == "{d6886603-9d2f-4eb2-b667-1971041fa96b}" || // NGC Credential Provider (Windows Hello PIN)
                norm == "{8af662bf-65a0-4d0a-a540-a338a999d36f}" || // FaceCredentialProvider (falls back to PIN)
                norm == "{bec09223-b018-416d-a0ac-523971b639f5}" || // WinBio Credential Provider (falls back to PIN)
                norm == "{cb82ea12-9f71-446d-89e1-8d0924e1256e}")   // Legacy PINLogonProvider
            {
                return true;
            }
            if (norm == "{60b78e88-ead8-445c-9cfd-0b87f74ea6cd}" || // PasswordProvider
                norm == "{f8a0b131-5f68-486c-8040-7e8fc3c85bb6}")   // WLIDCredentialProvider
            {
                return false;
            }
            return hasEnrolledBiometrics;
        }
        static AuthPromptKind QueryAuthPromptKind();
        static bool QueryLockScreenPrefersPin();
        static const char* AuthPromptKindToString(AuthPromptKind kind);
        static bool IsSystemAuthOrShellExe(const std::string& exeNameUtf8)
        {
            if (exeNameUtf8.empty()) return false;
            std::string lower = exeNameUtf8;
            for (char& ch : lower)
            {
                if (ch >= 'A' && ch <= 'Z') ch = static_cast<char>(ch - 'A' + 'a');
            }
            static const char* const kSysExes[] = {
                "credentialuibroker.exe",
                "windows.ui.creddialoghost.exe",
                "authhost.exe",
                "consent.exe",
                "lockapp.exe",
                "logonui.exe",
                "searchhost.exe",
                "shellexperiencehost.exe",
                "startmenuexperiencehost.exe",
                "textinputhost.exe",
                "explorer.exe"
            };
            for (const char* name : kSysExes)
            {
                if (lower == name) return true;
            }
            return false;
        }
        static bool IsKnownDesktopNonGameExe(const std::string& exeNameUtf8)
        {
            if (exeNameUtf8.empty()) return false;
            std::string lower = exeNameUtf8;
            for (char& ch : lower)
            {
                if (ch >= 'A' && ch <= 'Z') ch = static_cast<char>(ch - 'A' + 'a');
            }
            static const char* const kDesktopExes[] = {
                "antigravity.exe",
                "opencode.exe",
                "codex.exe",
                "claude.exe",
                "code.exe",
                "cursor.exe",
                "windsurf.exe",
                "devenv.exe",
                "idea64.exe",
                "pycharm64.exe",
                "clion64.exe",
                "rider64.exe",
                "chrome.exe",
                "msedge.exe",
                "firefox.exe",
                "brave.exe",
                "opera.exe",
                "vivaldi.exe",
                "electron.exe",
                "wechat.exe",
                "weixin.exe",
                "qq.exe",
                "feishu.exe",
                "lark.exe",
                "dingtalk.exe",
                "slack.exe",
                "discord.exe",
                "telegram.exe",
                "vlc.exe",
                "mpv.exe",
                "potplayermini64.exe",
                "potplayermini.exe",
                "bilibili.exe",
                "windowsterminal.exe",
                "cmd.exe",
                "powershell.exe",
                "pwsh.exe",
                "notepad.exe",
                "notepad++.exe",
                "mspaint.exe",
                "mstsc.exe",
                "osmium.exe",
                "explorer.exe"
            };
            for (const char* name : kDesktopExes)
            {
                if (lower == name) return true;
            }
            return false;
        }
        static bool EvaluateSmart3DLockDecision(const Smart3DDecisionInput& in, const char*& outReason)
        {
            outReason = "none";
            if (in.cursorSuppressed || !in.hasForeground || in.fgIsSelf || !in.fgIsNonShell || in.isSystemAuthPrompt)
            {
                return false;
            }
            if (in.tightClip)
            {
                outReason = "tight_clip";
                return true;
            }
            if (in.centerWarpLocked)
            {
                outReason = "center_warp";
                return true;
            }
            const bool ciHidden = in.ciOk && !in.ciShowing;
            const bool ciTrans = in.ciOk && in.ciShowing && in.cursorTransparent;
            const bool dxgiHidden = in.dxgiUsable && !in.dxgiVisible;
            const bool dxgiTrans = in.dxgiUsable && in.dxgiTransparent;
            const bool anyHiddenOrTrans = ciHidden || ciTrans || dxgiHidden || dxgiTrans;
            if (!anyHiddenOrTrans)
            {
                return false;
            }
            if (in.hasWindowConfinedClip && !in.isKnownDesktopApp)
            {
                outReason = dxgiTrans ? "dxgi_transparent_clip"
                                      : (ciTrans ? "ci_transparent_clip"
                                                 : (dxgiHidden ? "dxgi_hidden_clip" : "ci_hidden_clip"));
                return true;
            }
            const bool trueFullscreenGame =
                !in.isKnownDesktopApp &&
                (in.d3dFullscreen || (in.coversFullMonitor && !in.hasCaption));
            if (trueFullscreenGame && (in.d3dFullscreen || (in.recentMouseMove && in.hiddenAfterMoveStreak >= 4)))
            {
                outReason = dxgiTrans ? "dxgi_transparent_fs"
                                      : (ciTrans ? "ci_transparent_fs"
                                                 : (dxgiHidden ? "dxgi_hidden_fs" : "ci_hidden_fs"));
                return true;
            }
            return false;
        }
        static bool IsSmartFullscreenOrCursorLocked(RECT targetDisplayRect);
        static bool CaptureHostCursorSnapshot(RECT targetDisplayRect,
                                              uint32_t lastSentShapeHash,
                                              HostCursorSnapshot& outSnap);
        static void NotifyInjectedMouseMove(bool isAbsolute, int32_t dx, int32_t dy, int32_t screenX, int32_t screenY);
        static void NotifyDxgiPointerState(bool seen, bool visible, bool transparent);
        static void ResetSmartCursorDetector();

        struct InvisibleOverlayInfo
        {
            bool detected = false;
            bool captureExcluded = false;
            bool cloaked = false;
            bool zeroAlpha = false;
            bool isSelfProcess = false;
            HWND rootHwnd = nullptr;
            DWORD pid = 0;
            RECT rect{};
            std::string processName;
            std::string className;
        };

        // Pure classification helper for invisible / capture-excluded blocking overlays.
        static bool ClassifyInvisibleOverlay(bool isVisible,
                                             bool isSameAsForeground,
                                             uint64_t exStyle,
                                             uint32_t displayAffinity,
                                             uint32_t dwmCloaked,
                                             bool hasLayeredAlpha,
                                             uint8_t layeredAlpha,
                                             bool isShellChrome)
        {
            if (!isVisible || isSameAsForeground || isShellChrome) return false;
            constexpr uint64_t kExTransparent = 0x00000020ULL;
            constexpr uint64_t kExLayered = 0x00080000ULL;
            constexpr uint32_t kWdaExcludeFromCapture = 0x00000011U;
            if ((exStyle & kExTransparent) != 0) return false;
            const bool captureExcluded = (displayAffinity & kWdaExcludeFromCapture) == kWdaExcludeFromCapture;
            const bool cloaked = (dwmCloaked != 0);
            const bool zeroAlpha = ((exStyle & kExLayered) != 0) && hasLayeredAlpha && (layeredAlpha <= 4);
            return captureExcluded || cloaked || zeroAlpha;
        }
        static bool InspectInvisibleBlockingWindowAtPoint(POINT screenPt,
                                                          HWND foregroundHwnd,
                                                          InvisibleOverlayInfo& outInfo);
        static bool TryMitigateGhostOverlayAtPoint(POINT screenPt);
        static bool ConsumeRecentBlockedOverlayNotice(std::string& outProcess, std::string& outReason);

        struct HostImeState
        {
            bool chineseMode = false;
            bool nativePunctuation = false;
            bool capsLock = false;
            std::string langTag = "en-US";

            bool operator==(const HostImeState& o) const
            {
                return chineseMode == o.chineseMode &&
                       nativePunctuation == o.nativePunctuation &&
                       capsLock == o.capsLock &&
                       langTag == o.langTag;
            }
            bool operator!=(const HostImeState& o) const { return !(*this == o); }
        };

        // Pure testable classifier for Windows HKL + IMM32 IME conversion mode + CapsLock.
        static HostImeState ClassifyImeState(uint16_t langId,
                                             bool imeOpen,
                                             uint32_t conversionMode,
                                             bool capsLock,
                                             bool immQueryOk,
                                             bool convQueryOk = true)
        {
            HostImeState out{};
            out.capsLock = capsLock;
            const uint16_t primary = static_cast<uint16_t>(langId & 0x03FFU);
            const uint16_t sub = static_cast<uint16_t>((langId >> 10) & 0x003FU);
            constexpr uint16_t kLangChinese = 0x04;
            constexpr uint16_t kLangEnglish = 0x09;
            constexpr uint16_t kLangJapanese = 0x11;
            constexpr uint16_t kLangKorean = 0x12;
            constexpr uint32_t kImeCmodeNative = 0x0001U;
            constexpr uint32_t kImeCmodeFullshape = 0x0008U;
            constexpr uint32_t kImeCmodeSymbol = 0x0400U;

            if (primary == kLangChinese)
            {
                out.langTag = (sub == 0x01 || sub == 0x03 || sub == 0x05) ? "zh-TW" : "zh-CN";
                if (immQueryOk)
                {
                    if (convQueryOk)
                    {
                        const bool nativeActive = (conversionMode & kImeCmodeNative) != 0;
                        out.chineseMode = imeOpen && nativeActive && !capsLock;
                        out.nativePunctuation =
                            out.chineseMode &&
                            (((conversionMode & kImeCmodeSymbol) != 0) ||
                             ((conversionMode & kImeCmodeFullshape) != 0) ||
                             (conversionMode == kImeCmodeNative));
                    }
                    else
                    {
                        out.chineseMode = imeOpen && !capsLock;
                        out.nativePunctuation = out.chineseMode;
                    }
                }
                else
                {
                    out.chineseMode = false;
                    out.nativePunctuation = false;
                }
            }
            else if (primary == kLangJapanese)
            {
                out.langTag = "ja-JP";
                out.chineseMode = false;
                out.nativePunctuation = false;
            }
            else if (primary == kLangKorean)
            {
                out.langTag = "ko-KR";
                out.chineseMode = false;
                out.nativePunctuation = false;
            }
            else if (primary == kLangEnglish || primary == 0)
            {
                out.langTag = "en-US";
            }
            else
            {
                out.langTag = "other";
            }
            return out;
        }
        static HostImeState QueryForegroundImeState();

        static bool SetTabletKeyboardEnabled(bool enabled);
        static void SuppressTabletKeyboardIfVisible();
        static void RestoreTabletKeyboardPolicy();

        struct HelloFaceRegistryPaths
        {
            const wchar_t* faceProviderSubkey =
                L"SOFTWARE\\Microsoft\\Windows\\CurrentVersion\\Authentication\\Credential Providers\\{8AF662BF-65A0-4D0A-A540-A338A999D36F}";
            const wchar_t* bioProviderSubkey =
                L"SOFTWARE\\Microsoft\\Windows\\CurrentVersion\\Authentication\\Credential Providers\\{BEC09223-B018-416D-A0AC-523971B639F5}";
            const wchar_t* ngcPinProviderSubkey =
                L"SOFTWARE\\Microsoft\\Windows\\CurrentVersion\\Authentication\\Credential Providers\\{D6886603-9D2F-4EB2-B667-1971041FA96B}";
            const wchar_t* logonUiSubkey =
                L"SOFTWARE\\Microsoft\\Windows\\CurrentVersion\\Authentication\\LogonUI";
            const wchar_t* journalSubkey =
                L"SOFTWARE\\Osmium\\HelloFaceOverride";
        };
        static bool ApplyHelloFaceOverrideToRoot(HKEY rootKey, const HelloFaceRegistryPaths& paths);
        static bool RestoreHelloFaceOverrideFromRoot(HKEY rootKey, const HelloFaceRegistryPaths& paths);
        static bool IsHelloFaceOverrideActiveInRoot(HKEY rootKey, const HelloFaceRegistryPaths& paths);

        static bool SetRemoteHelloFaceSuppressed(bool suppress);
        static bool IsRemoteHelloFaceSuppressed();
        static bool RestoreRemoteHelloFaceIfOrphaned();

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
