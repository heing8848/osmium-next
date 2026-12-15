#include "HostSystemAgent.h"
#include "HostInputInjector.h"
#include "DriverSetupHelper.h"
#include "SecureDesktopCapture.h"
#include "VirtualDisplayManager.h"

#include <wtsapi32.h>
#include <userenv.h>
#include <shellapi.h>
#include <objbase.h>
#include <sddl.h>
#include <aclapi.h>
#include <shlobj.h>
#include <shlwapi.h>
#include <dwmapi.h>
#include <imm.h>
#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstring>
#include <memory>
#include <mutex>
#include <thread>
#include <unordered_map>
#include <vector>

#pragma comment(lib, "wtsapi32.lib")
#pragma comment(lib, "userenv.lib")
#pragma comment(lib, "shell32.lib")
#pragma comment(lib, "advapi32.lib")
#pragma comment(lib, "shlwapi.lib")
#pragma comment(lib, "dwmapi.lib")
#pragma comment(lib, "imm32.lib")

namespace osmium
{
    namespace
    {
        constexpr wchar_t kSasPolicySubkey[] = L"SOFTWARE\\Microsoft\\Windows\\CurrentVersion\\Policies\\System";
        constexpr wchar_t kSasPolicyValue[] = L"SoftwareSASGeneration";
        constexpr wchar_t kServiceName[] = L"OsmiumSvc";
        constexpr wchar_t kServiceDisplayName[] = L"Osmium System Agent";
        constexpr wchar_t kServiceDescription[] =
            L"Provides elevated input injection and secure-desktop support for Osmium Remote Desktop.";
        constexpr wchar_t kOneShotSvcName[] = L"OsmiumSasOnceSvc";
        constexpr wchar_t kSysPipeName[] = L"\\\\.\\pipe\\OsmiumSystemAgentPipe";

        using PfnSendSAS = VOID(WINAPI*)(BOOL AsUser);

        PfnSendSAS ResolveSendSas()
        {
            static HMODULE s_SasMod = LoadLibraryW(L"sas.dll");
            if (!s_SasMod) return nullptr;
            return reinterpret_cast<PfnSendSAS>(GetProcAddress(s_SasMod, "SendSAS"));
        }

        std::wstring NormalizeWin32Path(std::wstring path)
        {
            if (path.rfind(L"\\\\?\\", 0) == 0)
            {
                path.erase(0, 4);
            }
            return path;
        }

        std::wstring GetCurrentExePath()
        {
            std::vector<wchar_t> buf(MAX_PATH, L'\0');
            for (;;)
            {
                DWORD len = GetModuleFileNameW(nullptr, buf.data(), static_cast<DWORD>(buf.size()));
                if (len == 0) return {};
                if (len < buf.size() - 1)
                {
                    return NormalizeWin32Path(std::wstring(buf.data(), len));
                }
                if (buf.size() >= 32768) return {};
                buf.resize(buf.size() * 2, L'\0');
            }
        }

        std::wstring GetParentDir(const std::wstring& path)
        {
            size_t pos = path.find_last_of(L"\\/");
            return (pos == std::wstring::npos) ? std::wstring() : path.substr(0, pos);
        }

        bool AreSameFile(const std::wstring& pathA, const std::wstring& pathB)
        {
            if (pathA.empty() || pathB.empty()) return false;
            if (_wcsicmp(pathA.c_str(), pathB.c_str()) == 0) return true;

            auto getFileId = [](const std::wstring& p, BY_HANDLE_FILE_INFORMATION& outInfo) -> bool
            {
                HANDLE h = CreateFileW(
                    p.c_str(),
                    0,
                    FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                    nullptr,
                    OPEN_EXISTING,
                    FILE_ATTRIBUTE_NORMAL,
                    nullptr);
                if (h == INVALID_HANDLE_VALUE) return false;
                BOOL ok = GetFileInformationByHandle(h, &outInfo);
                CloseHandle(h);
                return ok != FALSE;
            };

            BY_HANDLE_FILE_INFORMATION infoA{}, infoB{};
            if (!getFileId(pathA, infoA) || !getFileId(pathB, infoB)) return false;
            return infoA.dwVolumeSerialNumber == infoB.dwVolumeSerialNumber &&
                infoA.nFileIndexHigh == infoB.nFileIndexHigh &&
                infoA.nFileIndexLow == infoB.nFileIndexLow;
        }

        std::wstring ExtractExePathFromServiceBinPath(const wchar_t* binPath)
        {
            if (!binPath || !*binPath) return {};
            const wchar_t* p = binPath;
            while (*p == L' ' || *p == L'\t') ++p;
            if (*p == L'"')
            {
                ++p;
                const wchar_t* end = wcschr(p, L'"');
                if (end && end > p)
                {
                    return NormalizeWin32Path(std::wstring(p, end));
                }
                return NormalizeWin32Path(std::wstring(p));
            }
            const wchar_t* end = p;
            while (*end && *end != L' ' && *end != L'\t') ++end;
            return NormalizeWin32Path(std::wstring(p, end));
        }

        bool IsAuthorizedPipeClient(HANDLE pipe, DWORD* outClientSessionId = nullptr, DWORD* outClientPid = nullptr)
        {
            ULONG clientPid = 0;
            if (!GetNamedPipeClientProcessId(pipe, &clientPid) || clientPid == 0)
            {
                return false;
            }

            DWORD clientSid = 0;
            if (!ProcessIdToSessionId(clientPid, &clientSid))
            {
                return false;
            }
            if (outClientSessionId) *outClientSessionId = clientSid;
            if (outClientPid) *outClientPid = clientPid;

            HANDLE hProc = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, clientPid);
            if (!hProc)
            {
                return false;
            }

            std::vector<wchar_t> clientPath(1024, L'\0');
            DWORD len = static_cast<DWORD>(clientPath.size());
            BOOL ok = QueryFullProcessImageNameW(hProc, 0, clientPath.data(), &len);
            if (!ok && GetLastError() == ERROR_INSUFFICIENT_BUFFER)
            {
                clientPath.resize(32768, L'\0');
                len = static_cast<DWORD>(clientPath.size());
                ok = QueryFullProcessImageNameW(hProc, 0, clientPath.data(), &len);
            }
            CloseHandle(hProc);
            if (!ok || len == 0)
            {
                return false;
            }

            std::wstring normalizedClient = NormalizeWin32Path(std::wstring(clientPath.data(), len));
            std::wstring selfPath = GetCurrentExePath();
            return AreSameFile(normalizedClient, selfPath);
        }

        std::wstring GetInputAgentStopEventName(DWORD sessionId)
        {
            return L"Global\\OsmiumInputAgentStop_" + std::to_wstring(sessionId);
        }

        PSECURITY_DESCRIPTOR CreatePipeSecurityDescriptor()
        {
            PSECURITY_DESCRIPTOR pSd = nullptr;
            ConvertStringSecurityDescriptorToSecurityDescriptorW(
                L"D:(A;;GA;;;SY)(A;;GA;;;BA)(A;;GRGW;;;AU)",
                SDDL_REVISION_1,
                &pSd,
                nullptr);
            return pSd;
        }

        PSECURITY_DESCRIPTOR CreateSystemOnlySecurityDescriptor()
        {
            PSECURITY_DESCRIPTOR pSd = nullptr;
            ConvertStringSecurityDescriptorToSecurityDescriptorW(
                L"D:(A;;GA;;;SY)(A;;GA;;;BA)",
                SDDL_REVISION_1,
                &pSd,
                nullptr);
            return pSd;
        }

        void EnableProcessPrivilege(const wchar_t* privName)
        {
            HANDLE token = nullptr;
            if (!OpenProcessToken(GetCurrentProcess(), TOKEN_ADJUST_PRIVILEGES | TOKEN_QUERY, &token))
            {
                return;
            }
            LUID luid{};
            if (LookupPrivilegeValueW(nullptr, privName, &luid))
            {
                TOKEN_PRIVILEGES tp{};
                tp.PrivilegeCount = 1;
                tp.Privileges[0].Luid = luid;
                tp.Privileges[0].Attributes = SE_PRIVILEGE_ENABLED;
                AdjustTokenPrivileges(token, FALSE, &tp, sizeof(tp), nullptr, nullptr);
            }
            CloseHandle(token);
        }

        void EnsureSoftwareSasPolicyForService()
        {
            HKEY hKey = nullptr;
            if (RegCreateKeyExW(HKEY_LOCAL_MACHINE, kSasPolicySubkey, 0, nullptr, 0, KEY_READ | KEY_WRITE, nullptr,
                                &hKey, nullptr) != ERROR_SUCCESS)
            {
                return;
            }
            DWORD val = 0;
            DWORD sz = sizeof(val);
            DWORD type = 0;
            if (RegQueryValueExW(hKey, kSasPolicyValue, nullptr, &type, reinterpret_cast<LPBYTE>(&val), &sz) !=
                ERROR_SUCCESS || type != REG_DWORD)
            {
                val = 0;
            }
            DWORD desired = val | 3;
            RegSetValueExW(hKey, kSasPolicyValue, 0, REG_DWORD, reinterpret_cast<const BYTE*>(&desired),
                           sizeof(desired));
            RegCloseKey(hKey);
        }

        bool WaitConnectNamedPipe(HANDLE pipe, HANDLE stopEvent)
        {
            HANDLE ev = CreateEventW(nullptr, TRUE, FALSE, nullptr);
            if (!ev) return false;

            OVERLAPPED ov{};
            ov.hEvent = ev;
            BOOL ok = ConnectNamedPipe(pipe, &ov);
            if (ok)
            {
                CloseHandle(ev);
                return true;
            }

            DWORD err = GetLastError();
            if (err == ERROR_PIPE_CONNECTED)
            {
                CloseHandle(ev);
                return true;
            }

            if (err != ERROR_IO_PENDING)
            {
                CloseHandle(ev);
                return false;
            }

            HANDLE handles[2] = {stopEvent, ev};
            DWORD waitRes = WaitForMultipleObjects(stopEvent ? 2 : 1, stopEvent ? handles : &ev, FALSE, INFINITE);
            bool connected = false;
            if ((stopEvent && waitRes == WAIT_OBJECT_0 + 1) || (!stopEvent && waitRes == WAIT_OBJECT_0))
            {
                DWORD dummy = 0;
                connected = GetOverlappedResult(pipe, &ov, &dummy, FALSE) != FALSE;
            }
            else
            {
                CancelIo(pipe);
                WaitForSingleObject(ev, 500);
            }

            CloseHandle(ev);
            return connected;
        }

        bool ReadPipeWithStop(HANDLE pipe, void* buf, DWORD bufSize, DWORD* outRead, HANDLE stopEvent,
                              DWORD timeoutMs = INFINITE)
        {
            if (outRead) *outRead = 0;
            HANDLE ev = CreateEventW(nullptr, TRUE, FALSE, nullptr);
            if (!ev) return false;

            OVERLAPPED ov{};
            ov.hEvent = ev;
            DWORD bytesRead = 0;
            BOOL ok = ReadFile(pipe, buf, bufSize, &bytesRead, &ov);
            if (ok)
            {
                if (outRead) *outRead = bytesRead;
                CloseHandle(ev);
                return true;
            }

            DWORD err = GetLastError();
            if (err != ERROR_IO_PENDING)
            {
                CloseHandle(ev);
                return false;
            }

            HANDLE handles[2] = {stopEvent, ev};
            DWORD waitRes = WaitForMultipleObjects(stopEvent ? 2 : 1, stopEvent ? handles : &ev, FALSE, timeoutMs);
            bool success = false;
            if ((stopEvent && waitRes == WAIT_OBJECT_0 + 1) || (!stopEvent && waitRes == WAIT_OBJECT_0))
            {
                if (GetOverlappedResult(pipe, &ov, &bytesRead, FALSE))
                {
                    if (outRead) *outRead = bytesRead;
                    success = true;
                }
            }
            else
            {
                CancelIo(pipe);
                WaitForSingleObject(ev, 500);
            }

            CloseHandle(ev);
            return success;
        }

        bool WritePipeWithTimeout(HANDLE pipe, const void* buf, DWORD len, DWORD timeoutMs = 2000)
        {
            HANDLE ev = CreateEventW(nullptr, TRUE, FALSE, nullptr);
            if (!ev) return false;

            OVERLAPPED ov{};
            ov.hEvent = ev;
            DWORD written = 0;
            BOOL ok = WriteFile(pipe, buf, len, &written, &ov);
            if (ok)
            {
                CloseHandle(ev);
                return written == len;
            }

            DWORD err = GetLastError();
            if (err != ERROR_IO_PENDING)
            {
                CloseHandle(ev);
                return false;
            }

            bool success = false;
            if (WaitForSingleObject(ev, timeoutMs) == WAIT_OBJECT_0)
            {
                success = GetOverlappedResult(pipe, &ov, &written, FALSE) != FALSE && written == len;
            }
            else
            {
                CancelIo(pipe);
                WaitForSingleObject(ev, 500);
            }

            CloseHandle(ev);
            return success;
        }

        void SetPerMonitorV2DpiAwareness()
        {
            using PfnSetDpiCtx = BOOL(WINAPI*)(DPI_AWARENESS_CONTEXT);
            HMODULE hUser32 = GetModuleHandleW(L"user32.dll");
            if (!hUser32) return;
            auto fn = reinterpret_cast<PfnSetDpiCtx>(GetProcAddress(hUser32, "SetProcessDpiAwarenessContext"));
            if (fn)
            {
                fn(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
            }
        }

        bool RunElevatedSelfArg(const wchar_t* arg, DWORD waitMs = 30000)
        {
            std::wstring exePath = GetCurrentExePath();
            if (exePath.empty()) return false;

            SHELLEXECUTEINFOW sei{};
            sei.cbSize = sizeof(sei);
            sei.fMask = SEE_MASK_NOCLOSEPROCESS;
            sei.lpVerb = L"runas";
            sei.lpFile = exePath.c_str();
            sei.lpParameters = arg;
            sei.nShow = SW_HIDE;

            if (!ShellExecuteExW(&sei) || !sei.hProcess)
            {
                return false;
            }

            DWORD waitRes = WaitForSingleObject(sei.hProcess, waitMs);
            DWORD exitCode = 1;
            if (waitRes == WAIT_OBJECT_0)
            {
                GetExitCodeProcess(sei.hProcess, &exitCode);
            }
            CloseHandle(sei.hProcess);
            return waitRes == WAIT_OBJECT_0 && exitCode == 0;
        }

        bool GetCurrentInputDesktopName(std::wstring& outName)
        {
            outName.clear();
            HDESK hDesk = OpenInputDesktop(0, FALSE, DESKTOP_READOBJECTS);
            if (!hDesk) return false;
            wchar_t name[128]{};
            DWORD needed = 0;
            BOOL ok = GetUserObjectInformationW(hDesk, UOI_NAME, name, sizeof(name), &needed);
            CloseDesktop(hDesk);
            if (ok)
            {
                outName = name;
                return true;
            }
            return false;
        }

        void SendKeyVk(WORD vk, bool down, bool extended = false)
        {
            INPUT in{};
            in.type = INPUT_KEYBOARD;
            in.ki.wVk = vk;
            in.ki.wScan = static_cast<WORD>(MapVirtualKeyW(vk, MAPVK_VK_TO_VSC));
            in.ki.dwFlags = (down ? 0 : KEYEVENTF_KEYUP) | (extended ? KEYEVENTF_EXTENDEDKEY : 0);
            SendInput(1, &in, sizeof(INPUT));
        }
    }

    HostSystemAgent::~HostSystemAgent()
    {
        ResetOnDisconnect();
    }

    bool HostSystemAgent::IsNonDefaultInputDesktop()
    {
        HDESK hRead = OpenInputDesktop(0, FALSE, DESKTOP_READOBJECTS);
        if (!hRead)
        {
            // From a non-SYSTEM process, OpenInputDesktop fails with ERROR_ACCESS_DENIED when
            // Windows switches to the UAC / Winlogon secure desktop.
            return GetLastError() == ERROR_ACCESS_DENIED;
        }
        wchar_t inName[128]{};
        DWORD inNeeded = 0;
        const BOOL haveIn = GetUserObjectInformationW(hRead, UOI_NAME, inName, sizeof(inName), &inNeeded);
        CloseDesktop(hRead);
        return haveIn && inName[0] != L'\0' && _wcsicmp(inName, L"Default") != 0;
    }

    bool HostSystemAgent::SyncThreadDesktopToInput(HDESK* inOutLastDesk, bool forceRebind)
    {
        HDESK curThreadDesk = GetThreadDesktop(GetCurrentThreadId());
        wchar_t curName[128]{};
        DWORD curNeeded = 0;
        BOOL haveCur = curThreadDesk &&
            GetUserObjectInformationW(curThreadDesk, UOI_NAME, curName, sizeof(curName), &curNeeded);

        HDESK hRead = OpenInputDesktop(0, FALSE, DESKTOP_READOBJECTS);
        if (!hRead) return false;
        wchar_t inName[128]{};
        DWORD inNeeded = 0;
        BOOL haveIn = GetUserObjectInformationW(hRead, UOI_NAME, inName, sizeof(inName), &inNeeded);
        CloseDesktop(hRead);

        if (!forceRebind && haveCur && haveIn && _wcsicmp(curName, inName) == 0)
        {
            return true;
        }

        // Request full desktop access (required on Winlogon/UAC secure desktops for SendInput + cursor updates).
        HDESK hDesk = OpenInputDesktop(0, FALSE, GENERIC_ALL);
        if (!hDesk)
        {
            hDesk = OpenInputDesktop(0, FALSE,
                                     DESKTOP_CREATEMENU | DESKTOP_CREATEWINDOW | DESKTOP_ENUMERATE |
                                     DESKTOP_HOOKCONTROL | DESKTOP_JOURNALPLAYBACK | DESKTOP_JOURNALRECORD |
                                     DESKTOP_READOBJECTS | DESKTOP_SWITCHDESKTOP | DESKTOP_WRITEOBJECTS);
        }
        if (!hDesk)
        {
            hDesk = OpenInputDesktop(0, FALSE, DESKTOP_READOBJECTS | DESKTOP_WRITEOBJECTS);
        }
        if (!hDesk) return false;

        BOOL ok = SetThreadDesktop(hDesk);
        if (inOutLastDesk)
        {
            if (ok)
            {
                // Only close the previously held desktop AFTER SetThreadDesktop has switched away
                // from it (closing an active thread desktop returns ERROR_BUSY).
                if (*inOutLastDesk && *inOutLastDesk != hDesk)
                {
                    CloseDesktop(*inOutLastDesk);
                }
                *inOutLastDesk = hDesk;
            }
            else
            {
                CloseDesktop(hDesk);
            }
        }
        else
        {
            CloseDesktop(hDesk);
        }
        return ok != FALSE;
    }

    namespace
    {
        struct TabletKeyboardPolicyState
        {
            std::mutex mutex;
            bool modifiedReg = false;
            bool hadOrigAutoInvoke = false;
            DWORD origAutoInvoke = 1;
            uint64_t lastToggleMs = 0;
        };

        TabletKeyboardPolicyState& GetTabletKeyboardPolicyState()
        {
            static TabletKeyboardPolicyState state;
            return state;
        }

        constexpr wchar_t kTabletTipRegSubkey[] = L"Software\\Microsoft\\TabletTip\\1.7";
        constexpr wchar_t kAutoInvokeValueName[] = L"EnableDesktopModeAutoInvoke";

        void ApplyTabletAutoInvokeRegistryLocked(TabletKeyboardPolicyState& st, bool suppress)
        {
            HKEY hKey = nullptr;
            if (suppress)
            {
                if (RegCreateKeyExW(HKEY_CURRENT_USER, kTabletTipRegSubkey, 0, nullptr, 0,
                                    KEY_QUERY_VALUE | KEY_SET_VALUE, nullptr, &hKey, nullptr) != ERROR_SUCCESS)
                {
                    return;
                }
                if (!st.modifiedReg)
                {
                    DWORD val = 0, type = 0, cb = sizeof(val);
                    if (RegQueryValueExW(hKey, kAutoInvokeValueName, nullptr, &type,
                                         reinterpret_cast<BYTE*>(&val), &cb) == ERROR_SUCCESS &&
                        type == REG_DWORD)
                    {
                        st.hadOrigAutoInvoke = true;
                        st.origAutoInvoke = val;
                    }
                    else
                    {
                        st.hadOrigAutoInvoke = false;
                        st.origAutoInvoke = 1;
                    }
                    st.modifiedReg = true;
                }
                DWORD zero = 0;
                RegSetValueExW(hKey, kAutoInvokeValueName, 0, REG_DWORD,
                               reinterpret_cast<const BYTE*>(&zero), sizeof(zero));
                RegCloseKey(hKey);
            }
            else if (st.modifiedReg)
            {
                if (RegOpenKeyExW(HKEY_CURRENT_USER, kTabletTipRegSubkey, 0,
                                  KEY_SET_VALUE, &hKey) == ERROR_SUCCESS)
                {
                    if (st.hadOrigAutoInvoke)
                    {
                        RegSetValueExW(hKey, kAutoInvokeValueName, 0, REG_DWORD,
                                       reinterpret_cast<const BYTE*>(&st.origAutoInvoke), sizeof(st.origAutoInvoke));
                    }
                    else
                    {
                        RegDeleteValueW(hKey, kAutoInvokeValueName);
                    }
                    RegCloseKey(hKey);
                }
                st.modifiedReg = false;
            }
        }

        // Accurate Windows 10/11 touch keyboard visibility via IFrameworkInputPane (works with TextInputHost.exe).
        bool QueryTouchKeyboardVisibleCom()
        {
            struct IFrameworkInputPaneShim : IUnknown
            {
                virtual HRESULT STDMETHODCALLTYPE Advise(IUnknown*, IUnknown*, DWORD*) = 0;
                virtual HRESULT STDMETHODCALLTYPE AdviseWithHWND(HWND, IUnknown*, DWORD*) = 0;
                virtual HRESULT STDMETHODCALLTYPE Unadvise(DWORD) = 0;
                virtual HRESULT STDMETHODCALLTYPE Location(RECT*) = 0;
            };
            static const GUID clsidFrameworkInputPane = {
                0xD5120AA3, 0x46BA, 0x44C5, {0x82, 0x2D, 0xCA, 0x80, 0x92, 0xC1, 0xFC, 0x72}};
            static const GUID iidFrameworkInputPane = {
                0x5752238B, 0x24F0, 0x495A, {0x82, 0xF1, 0x2F, 0xD5, 0x93, 0x05, 0x67, 0x96}};

            IFrameworkInputPaneShim* pane = nullptr;
            HRESULT hr = CoCreateInstance(clsidFrameworkInputPane, nullptr, CLSCTX_INPROC_SERVER,
                                          iidFrameworkInputPane, reinterpret_cast<void**>(&pane));
            if (FAILED(hr) || !pane)
            {
                // Fallback for older shells where IFrameworkInputPane isn't registered
                HWND kb = FindWindowW(L"IPTip_Main_Window", nullptr);
                if (!kb || !IsWindowVisible(kb)) return false;
                RECT rc{};
                return GetWindowRect(kb, &rc) && (rc.right - rc.left) > 32 && (rc.bottom - rc.top) > 32;
            }
            RECT rc{};
            hr = pane->Location(&rc);
            pane->Release();
            return SUCCEEDED(hr) && (rc.right - rc.left) > 32 && (rc.bottom - rc.top) > 32;
        }

        bool ToggleTouchKeyboardCom()
        {
            struct ITipInvocation : IUnknown
            {
                virtual HRESULT STDMETHODCALLTYPE Toggle(HWND) = 0;
            };
            static const GUID clsidUiHostNoLaunch = {
                0x4ce576fa, 0x83dc, 0x4f88, {0x95, 0x1c, 0x9d, 0x07, 0x82, 0xb4, 0xe3, 0x76}};
            static const GUID iidTipInvocation = {
                0x37c994e7, 0x432b, 0x4834, {0xa2, 0xf7, 0xdc, 0xe1, 0xf1, 0x3b, 0x83, 0x4b}};

            ITipInvocation* invocation = nullptr;
            HRESULT hr = CoCreateInstance(clsidUiHostNoLaunch, nullptr,
                                          CLSCTX_INPROC_SERVER | CLSCTX_LOCAL_SERVER,
                                          iidTipInvocation, reinterpret_cast<void**>(&invocation));
            bool ok = SUCCEEDED(hr) && invocation && SUCCEEDED(invocation->Toggle(GetDesktopWindow()));
            if (invocation) invocation->Release();
            return ok;
        }
    }

    bool HostSystemAgent::SetTabletKeyboardEnabled(bool enabled)
    {
        auto& st = GetTabletKeyboardPolicyState();
        std::lock_guard<std::mutex> lock(st.mutex);

        // Save/update HKCU\Software\Microsoft\TabletTip\1.7\EnableDesktopModeAutoInvoke so
        // Windows stops auto-summoning the built-in touch keyboard while suppressed, and
        // restores the user's preference when re-enabled or on disconnect.
        ApplyTabletAutoInvokeRegistryLocked(st, !enabled);

        if (enabled)
        {
            // Enabling the switch allows Windows' tablet keyboard again; never force-pop it over the screen.
            return true;
        }

        HRESULT hr = CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);
        const bool initializedCom = SUCCEEDED(hr);
        if (FAILED(hr) && hr != RPC_E_CHANGED_MODE)
        {
            return true;
        }

        bool ok = true;
        if (QueryTouchKeyboardVisibleCom())
        {
            const uint64_t nowMs = NowMillis();
            if (st.lastToggleMs == 0 || (nowMs - st.lastToggleMs) >= 600)
            {
                ok = ToggleTouchKeyboardCom();
                st.lastToggleMs = nowMs;
            }
        }
        if (initializedCom) CoUninitialize();
        return ok;
    }

    void HostSystemAgent::SuppressTabletKeyboardIfVisible()
    {
        auto& st = GetTabletKeyboardPolicyState();
        std::lock_guard<std::mutex> lock(st.mutex);
        const uint64_t nowMs = NowMillis();
        if (st.lastToggleMs != 0 && (nowMs - st.lastToggleMs) < 600) return;

        HRESULT hr = CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);
        const bool initializedCom = SUCCEEDED(hr);
        if (FAILED(hr) && hr != RPC_E_CHANGED_MODE) return;

        if (QueryTouchKeyboardVisibleCom())
        {
            ToggleTouchKeyboardCom();
            st.lastToggleMs = nowMs;
        }
        if (initializedCom) CoUninitialize();
    }

    void HostSystemAgent::RestoreTabletKeyboardPolicy()
    {
        auto& st = GetTabletKeyboardPolicyState();
        std::lock_guard<std::mutex> lock(st.mutex);
        ApplyTabletAutoInvokeRegistryLocked(st, false);
    }

    bool HostSystemAgent::IsSessionLocked()
    {
        const AuthPromptKind kind = QueryAuthPromptKind();
        return kind == AuthPromptKind::LockScreen;
    }

    const char* HostSystemAgent::AuthPromptKindToString(AuthPromptKind kind)
    {
        switch (kind)
        {
        case AuthPromptKind::LockScreen: return "lock_screen";
        case AuthPromptKind::CredentialUi: return "credential_ui";
        case AuthPromptKind::Uac: return "uac";
        default: return "none";
        }
    }

    namespace
    {
        std::string QueryProcessBaseNameUtf8Early(DWORD pid)
        {
            if (pid == 0) return {};
            HANDLE hProc = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, pid);
            if (!hProc) return {};
            wchar_t path[MAX_PATH * 2]{};
            DWORD len = ARRAYSIZE(path);
            std::string out;
            if (QueryFullProcessImageNameW(hProc, 0, path, &len) && len > 0)
            {
                const wchar_t* base = wcsrchr(path, L'\\');
                const wchar_t* nameW = base ? (base + 1) : path;
                int n = WideCharToMultiByte(CP_UTF8, 0, nameW, -1, nullptr, 0, nullptr, nullptr);
                if (n > 1)
                {
                    out.resize(static_cast<size_t>(n - 1));
                    WideCharToMultiByte(CP_UTF8, 0, nameW, -1, out.data(), n - 1, nullptr, nullptr);
                }
            }
            CloseHandle(hProc);
            return out;
        }
        bool IsConsentExeRunningInSession(DWORD targetSessionId)
        {
            PWTS_PROCESS_INFOW procs = nullptr;
            DWORD count = 0;
            if (!WTSEnumerateProcessesW(WTS_CURRENT_SERVER_HANDLE, 0, 1, &procs, &count) || !procs)
            {
                return false;
            }
            bool found = false;
            for (DWORD i = 0; i < count; ++i)
            {
                if (procs[i].SessionId == targetSessionId && procs[i].pProcessName &&
                    _wcsicmp(procs[i].pProcessName, L"consent.exe") == 0)
                {
                    found = true;
                    break;
                }
            }
            WTSFreeMemory(procs);
            return found;
        }

        bool ReadRegDword(HKEY root, const wchar_t* subkey, const wchar_t* valueName, DWORD& outVal)
        {
            outVal = 0;
            HKEY hKey = nullptr;
            if (RegOpenKeyExW(root, subkey, 0, KEY_QUERY_VALUE | KEY_WOW64_64KEY, &hKey) != ERROR_SUCCESS)
            {
                return false;
            }
            DWORD type = 0;
            DWORD cb = sizeof(outVal);
            const LONG rc = RegQueryValueExW(hKey, valueName, nullptr, &type,
                                             reinterpret_cast<BYTE*>(&outVal), &cb);
            RegCloseKey(hKey);
            return rc == ERROR_SUCCESS && type == REG_DWORD;
        }

        bool ReadRegStringW(HKEY root, const wchar_t* subkey, const wchar_t* valueName, std::wstring& outVal)
        {
            outVal.clear();
            HKEY hKey = nullptr;
            if (RegOpenKeyExW(root, subkey, 0, KEY_QUERY_VALUE | KEY_WOW64_64KEY, &hKey) != ERROR_SUCCESS)
            {
                return false;
            }
            DWORD type = 0;
            DWORD cb = 0;
            if (RegQueryValueExW(hKey, valueName, nullptr, &type, nullptr, &cb) != ERROR_SUCCESS ||
                (type != REG_SZ && type != REG_EXPAND_SZ) || cb < sizeof(wchar_t))
            {
                RegCloseKey(hKey);
                return false;
            }
            std::vector<wchar_t> buf(cb / sizeof(wchar_t) + 2, L'\0');
            if (RegQueryValueExW(hKey, valueName, nullptr, &type,
                                 reinterpret_cast<BYTE*>(buf.data()), &cb) != ERROR_SUCCESS)
            {
                RegCloseKey(hKey);
                return false;
            }
            RegCloseKey(hKey);
            outVal = buf.data();
            return true;
        }

        bool RegKeyExists(HKEY root, const wchar_t* subkey)
        {
            HKEY hKey = nullptr;
            if (RegOpenKeyExW(root, subkey, 0, KEY_QUERY_VALUE | KEY_WOW64_64KEY, &hKey) != ERROR_SUCCESS)
            {
                return false;
            }
            RegCloseKey(hKey);
            return true;
        }

        std::string WideToUtf8Simple(const std::wstring& w)
        {
            if (w.empty()) return {};
            int n = WideCharToMultiByte(CP_UTF8, 0, w.c_str(), static_cast<int>(w.size()),
                                        nullptr, 0, nullptr, nullptr);
            if (n <= 0) return {};
            std::string out(static_cast<size_t>(n), '\0');
            WideCharToMultiByte(CP_UTF8, 0, w.c_str(), static_cast<int>(w.size()),
                                out.data(), n, nullptr, nullptr);
            return out;
        }

        bool WriteRegDword(HKEY hKey, const wchar_t* valueName, DWORD val)
        {
            return RegSetValueExW(hKey, valueName, 0, REG_DWORD,
                                  reinterpret_cast<const BYTE*>(&val), sizeof(val)) == ERROR_SUCCESS;
        }

        bool WriteRegStringW(HKEY hKey, const wchar_t* valueName, const std::wstring& val)
        {
            const DWORD cb = static_cast<DWORD>((val.size() + 1) * sizeof(wchar_t));
            return RegSetValueExW(hKey, valueName, 0, REG_SZ,
                                  reinterpret_cast<const BYTE*>(val.c_str()), cb) == ERROR_SUCCESS;
        }

        constexpr wchar_t kFaceProviderGuidW[] = L"{8AF662BF-65A0-4D0A-A540-A338A999D36F}";
        constexpr wchar_t kBioProviderGuidW[] = L"{BEC09223-B018-416D-A0AC-523971B639F5}";
        constexpr wchar_t kNgcPinProviderGuidW[] = L"{D6886603-9D2F-4EB2-B667-1971041FA96B}";

        struct RemoteHelloFaceClientState
        {
            std::mutex mutex;
            int activeRefs = 0;
            bool applied = false;
            bool appliedViaService = false;
        };

        RemoteHelloFaceClientState& GetRemoteHelloFaceClientState()
        {
            static RemoteHelloFaceClientState st;
            return st;
        }

        bool SendSystemServiceSimpleCommand(const char* cmd, DWORD timeoutMs = 2500)
        {
            if (!cmd || !*cmd) return false;
            HANDLE hPipe = CreateFileW(kSysPipeName, GENERIC_READ | GENERIC_WRITE, 0, nullptr, OPEN_EXISTING, 0, nullptr);
            if (hPipe == INVALID_HANDLE_VALUE && GetLastError() == ERROR_PIPE_BUSY)
            {
                if (WaitNamedPipeW(kSysPipeName, std::min<DWORD>(timeoutMs, 2000)))
                {
                    hPipe = CreateFileW(kSysPipeName, GENERIC_READ | GENERIC_WRITE, 0, nullptr, OPEN_EXISTING, 0, nullptr);
                }
            }
            if (hPipe == INVALID_HANDLE_VALUE)
            {
                return false;
            }

            DWORD mode = PIPE_READMODE_MESSAGE;
            SetNamedPipeHandleState(hPipe, &mode, nullptr, nullptr);

            DWORD written = 0;
            BOOL ok = WriteFile(hPipe, cmd, static_cast<DWORD>(strlen(cmd)), &written, nullptr);
            char reply[32]{};
            DWORD rd = 0;
            if (ok)
            {
                ok = ReadFile(hPipe, reply, sizeof(reply) - 1, &rd, nullptr);
            }
            CloseHandle(hPipe);
            return ok && rd >= 2 && strncmp(reply, "OK", 2) == 0;
        }
    }

    AuthPromptKind HostSystemAgent::QueryAuthPromptKind()
    {
        DWORD sessionId = WTSGetActiveConsoleSessionId();
        bool wtsQueried = false;
        uint32_t sessionFlags = 0xFFFFFFFFU;
        int32_t sessionState = -1;
        bool userNameEmpty = true;
        LPWSTR buf = nullptr;
        DWORD bytes = 0;
        if (sessionId != 0xFFFFFFFF &&
            WTSQuerySessionInformationW(WTS_CURRENT_SERVER_HANDLE, sessionId, WTSSessionInfoEx, &buf, &bytes) && buf)
        {
            if (bytes >= sizeof(WTSINFOEXW))
            {
                const auto* ex = reinterpret_cast<const WTSINFOEXW*>(buf);
                if (ex->Level == 1)
                {
                    wtsQueried = true;
                    sessionFlags = static_cast<uint32_t>(ex->Data.WTSInfoExLevel1.SessionFlags);
                    sessionState = static_cast<int32_t>(ex->Data.WTSInfoExLevel1.SessionState);
                    userNameEmpty = (ex->Data.WTSInfoExLevel1.UserName[0] == L'\0');
                }
            }
            WTSFreeMemory(buf);
        }

        const bool nonDefaultDesk = IsNonDefaultInputDesktop();
        const bool needConsentCheck =
            nonDefaultDesk &&
            (!wtsQueried || (sessionFlags != WTS_SESSIONSTATE_LOCK &&
                             sessionFlags != WTS_SESSIONSTATE_UNLOCK &&
                             !userNameEmpty &&
                             sessionState == static_cast<int32_t>(WTSActive)));
        const bool consentRunning = needConsentCheck && (sessionId != 0xFFFFFFFF) &&
                                    IsConsentExeRunningInSession(sessionId);

        const AuthPromptKind wtsKind = ClassifyWtsAuthPrompt(
            wtsQueried, sessionFlags, sessionState, userNameEmpty, nonDefaultDesk, consentRunning);
        if (wtsKind != AuthPromptKind::None)
        {
            return wtsKind;
        }

        // Check Default-desktop security/credential prompts (Windows Hello PIN / Passkey /
        // CredentialUIBroker.exe / non-dimmed UAC consent.exe / LockApp).
        HWND fg = GetForegroundWindow();
        if (fg)
        {
            DWORD fgPid = 0;
            GetWindowThreadProcessId(fg, &fgPid);
            std::string exe = QueryProcessBaseNameUtf8Early(fgPid);
            for (char& ch : exe)
            {
                if (ch >= 'A' && ch <= 'Z') ch = static_cast<char>(ch - 'A' + 'a');
            }
            if (exe == "credentialuibroker.exe" ||
                exe == "windows.ui.creddialoghost.exe" ||
                exe == "authhost.exe")
            {
                return AuthPromptKind::CredentialUi;
            }
            if (exe == "consent.exe")
            {
                return AuthPromptKind::Uac;
            }
            if (exe == "logonui.exe" || exe == "lockapp.exe")
            {
                return AuthPromptKind::LockScreen;
            }

            wchar_t cls[96]{};
            if (GetClassNameW(fg, cls, ARRAYSIZE(cls)) > 0)
            {
                if (_wcsicmp(cls, L"Credential Dialog Xaml Host") == 0)
                {
                    return AuthPromptKind::CredentialUi;
                }
            }
        }
        return AuthPromptKind::None;
    }

    bool HostSystemAgent::QueryLockScreenPrefersPin()
    {
        const HelloFaceRegistryPaths paths{};
        bool ngcEnabled = RegKeyExists(HKEY_LOCAL_MACHINE, paths.ngcPinProviderSubkey);
        DWORD ngcDisabled = 0;
        if (ngcEnabled && ReadRegDword(HKEY_LOCAL_MACHINE, paths.ngcPinProviderSubkey, L"Disabled", ngcDisabled) &&
            ngcDisabled != 0)
        {
            ngcEnabled = false;
        }

        std::wstring lastProvW;
        ReadRegStringW(HKEY_LOCAL_MACHINE, paths.logonUiSubkey, L"LastLoggedOnProvider", lastProvW);

        bool hasBio = false;
        std::wstring sidW;
        if (ReadRegStringW(HKEY_LOCAL_MACHINE, paths.logonUiSubkey, L"SelectedUserSID", sidW) && !sidW.empty())
        {
            std::wstring bioSubkey = L"SOFTWARE\\Microsoft\\Windows\\CurrentVersion\\WinBio\\AccountInfo\\" + sidW;
            DWORD enrolled = 0;
            if (ReadRegDword(HKEY_LOCAL_MACHINE, bioSubkey.c_str(), L"EnrolledFactors", enrolled) && enrolled != 0)
            {
                hasBio = true;
            }
        }

        return ClassifyLockScreenPrefersPin(WideToUtf8Simple(lastProvW), ngcEnabled, hasBio);
    }

    bool HostSystemAgent::IsHelloFaceOverrideActiveInRoot(HKEY rootKey, const HelloFaceRegistryPaths& paths)
    {
        DWORD active = 0;
        return ReadRegDword(rootKey, paths.journalSubkey, L"Active", active) && active != 0;
    }

    bool HostSystemAgent::ApplyHelloFaceOverrideToRoot(HKEY rootKey, const HelloFaceRegistryPaths& paths)
    {
        if (!paths.faceProviderSubkey || !paths.journalSubkey) return false;

        const bool faceExists = RegKeyExists(rootKey, paths.faceProviderSubkey);
        const bool bioExists = paths.bioProviderSubkey && RegKeyExists(rootKey, paths.bioProviderSubkey);
        if (!faceExists && !bioExists)
        {
            return false;
        }

        HKEY hJournal = nullptr;
        if (RegCreateKeyExW(rootKey, paths.journalSubkey, 0, nullptr, 0,
                            KEY_QUERY_VALUE | KEY_SET_VALUE | KEY_WOW64_64KEY,
                            nullptr, &hJournal, nullptr) != ERROR_SUCCESS)
        {
            return false;
        }

        DWORD alreadyActive = 0;
        {
            DWORD type = 0, cb = sizeof(alreadyActive);
            if (RegQueryValueExW(hJournal, L"Active", nullptr, &type,
                                 reinterpret_cast<BYTE*>(&alreadyActive), &cb) != ERROR_SUCCESS ||
                type != REG_DWORD)
            {
                alreadyActive = 0;
            }
        }

        bool changeLastProvider = false;
        if (alreadyActive == 0)
        {
            // Snapshot original pre-session values into write-ahead journal BEFORE mutating any provider key.
            DWORD faceOrig = 0;
            const bool faceHad = faceExists && ReadRegDword(rootKey, paths.faceProviderSubkey, L"Disabled", faceOrig);
            DWORD bioOrig = 0;
            const bool bioHad = bioExists && ReadRegDword(rootKey, paths.bioProviderSubkey, L"Disabled", bioOrig);

            std::wstring origLastProv;
            if (paths.logonUiSubkey && paths.ngcPinProviderSubkey &&
                ReadRegStringW(rootKey, paths.logonUiSubkey, L"LastLoggedOnProvider", origLastProv))
            {
                bool ngcOk = RegKeyExists(rootKey, paths.ngcPinProviderSubkey);
                DWORD ngcDis = 0;
                if (ngcOk && ReadRegDword(rootKey, paths.ngcPinProviderSubkey, L"Disabled", ngcDis) && ngcDis != 0)
                {
                    ngcOk = false;
                }
                if (ngcOk && (_wcsicmp(origLastProv.c_str(), kFaceProviderGuidW) == 0 ||
                              _wcsicmp(origLastProv.c_str(), kBioProviderGuidW) == 0))
                {
                    changeLastProvider = true;
                }
            }

            WriteRegDword(hJournal, L"FaceTouched", faceExists ? 1U : 0U);
            WriteRegDword(hJournal, L"FaceHadDisabled", faceHad ? 1U : 0U);
            WriteRegDword(hJournal, L"FaceOrigDisabled", faceOrig);
            WriteRegDword(hJournal, L"BioTouched", bioExists ? 1U : 0U);
            WriteRegDword(hJournal, L"BioHadDisabled", bioHad ? 1U : 0U);
            WriteRegDword(hJournal, L"BioOrigDisabled", bioOrig);
            WriteRegDword(hJournal, L"ChangedLastProvider", changeLastProvider ? 1U : 0U);
            if (changeLastProvider)
            {
                WriteRegStringW(hJournal, L"OrigLastProvider", origLastProv);
            }
            else
            {
                RegDeleteValueW(hJournal, L"OrigLastProvider");
            }
            WriteRegDword(hJournal, L"Active", 1U);
            RegFlushKey(hJournal);
        }
        else
        {
            DWORD ch = 0, type = 0, cb = sizeof(ch);
            if (RegQueryValueExW(hJournal, L"ChangedLastProvider", nullptr, &type,
                                 reinterpret_cast<BYTE*>(&ch), &cb) == ERROR_SUCCESS &&
                type == REG_DWORD)
            {
                changeLastProvider = (ch != 0);
            }
        }
        RegCloseKey(hJournal);

        bool anyWritten = false;
        auto disableProvider = [&](const wchar_t* subkey) -> bool
        {
            HKEY hProv = nullptr;
            if (RegOpenKeyExW(rootKey, subkey, 0, KEY_SET_VALUE | KEY_WOW64_64KEY, &hProv) != ERROR_SUCCESS)
            {
                return false;
            }
            const bool ok = WriteRegDword(hProv, L"Disabled", 1U);
            RegCloseKey(hProv);
            return ok;
        };

        if (faceExists && disableProvider(paths.faceProviderSubkey))
        {
            anyWritten = true;
        }
        if (bioExists && disableProvider(paths.bioProviderSubkey))
        {
            anyWritten = true;
        }
        if (changeLastProvider && paths.logonUiSubkey)
        {
            HKEY hLogon = nullptr;
            if (RegOpenKeyExW(rootKey, paths.logonUiSubkey, 0, KEY_SET_VALUE | KEY_WOW64_64KEY, &hLogon) == ERROR_SUCCESS)
            {
                WriteRegStringW(hLogon, L"LastLoggedOnProvider", kNgcPinProviderGuidW);
                RegCloseKey(hLogon);
            }
        }
        if (!anyWritten && alreadyActive == 0)
        {
            // Roll back Active flag if we lacked permission to modify either provider key.
            if (RegOpenKeyExW(rootKey, paths.journalSubkey, 0, KEY_SET_VALUE | KEY_WOW64_64KEY, &hJournal) == ERROR_SUCCESS)
            {
                WriteRegDword(hJournal, L"Active", 0U);
                RegCloseKey(hJournal);
            }
        }
        return anyWritten;
    }

    bool HostSystemAgent::RestoreHelloFaceOverrideFromRoot(HKEY rootKey, const HelloFaceRegistryPaths& paths)
    {
        if (!paths.journalSubkey) return false;
        HKEY hJournal = nullptr;
        if (RegOpenKeyExW(rootKey, paths.journalSubkey, 0,
                          KEY_QUERY_VALUE | KEY_SET_VALUE | KEY_WOW64_64KEY, &hJournal) != ERROR_SUCCESS)
        {
            return true; // No override journal exists -> already clean.
        }

        auto readLocalDword = [&](const wchar_t* name, DWORD defVal) -> DWORD
        {
            DWORD val = defVal, type = 0, cb = sizeof(val);
            if (RegQueryValueExW(hJournal, name, nullptr, &type, reinterpret_cast<BYTE*>(&val), &cb) == ERROR_SUCCESS &&
                type == REG_DWORD)
            {
                return val;
            }
            return defVal;
        };

        const DWORD active = readLocalDword(L"Active", 0U);
        if (active == 0U)
        {
            RegCloseKey(hJournal);
            return true;
        }

        const bool faceTouched = readLocalDword(L"FaceTouched", 1U) != 0U;
        const bool faceHad = readLocalDword(L"FaceHadDisabled", 0U) != 0U;
        const DWORD faceOrig = readLocalDword(L"FaceOrigDisabled", 0U);
        const bool bioTouched = readLocalDword(L"BioTouched", 0U) != 0U;
        const bool bioHad = readLocalDword(L"BioHadDisabled", 0U) != 0U;
        const DWORD bioOrig = readLocalDword(L"BioOrigDisabled", 0U);
        const bool changedLastProv = readLocalDword(L"ChangedLastProvider", 0U) != 0U;

        std::wstring origLastProv;
        if (changedLastProv)
        {
            ReadRegStringW(rootKey, paths.journalSubkey, L"OrigLastProvider", origLastProv);
        }

        bool allOk = true;
        auto restoreProvider = [&](const wchar_t* subkey, bool hadVal, DWORD origVal) -> bool
        {
            if (!subkey) return true;
            HKEY hProv = nullptr;
            LONG openRc = RegOpenKeyExW(rootKey, subkey, 0, KEY_SET_VALUE | KEY_WOW64_64KEY, &hProv);
            if (openRc == ERROR_FILE_NOT_FOUND) return true;
            if (openRc != ERROR_SUCCESS) return false;
            bool ok = false;
            if (hadVal)
            {
                ok = WriteRegDword(hProv, L"Disabled", origVal);
            }
            else
            {
                LONG delRc = RegDeleteValueW(hProv, L"Disabled");
                ok = (delRc == ERROR_SUCCESS || delRc == ERROR_FILE_NOT_FOUND);
            }
            RegCloseKey(hProv);
            return ok;
        };

        if (faceTouched && !restoreProvider(paths.faceProviderSubkey, faceHad, faceOrig))
        {
            allOk = false;
        }
        if (bioTouched && !restoreProvider(paths.bioProviderSubkey, bioHad, bioOrig))
        {
            allOk = false;
        }
        if (changedLastProv && !origLastProv.empty() && paths.logonUiSubkey)
        {
            HKEY hLogon = nullptr;
            if (RegOpenKeyExW(rootKey, paths.logonUiSubkey, 0, KEY_SET_VALUE | KEY_WOW64_64KEY, &hLogon) == ERROR_SUCCESS)
            {
                WriteRegStringW(hLogon, L"LastLoggedOnProvider", origLastProv);
                RegCloseKey(hLogon);
            }
        }

        if (allOk)
        {
            WriteRegDword(hJournal, L"Active", 0U);
            RegDeleteValueW(hJournal, L"OrigLastProvider");
            RegFlushKey(hJournal);
        }
        RegCloseKey(hJournal);
        return allOk;
    }

    bool HostSystemAgent::SetRemoteHelloFaceSuppressed(bool suppress)
    {
        auto& st = GetRemoteHelloFaceClientState();
        std::lock_guard<std::mutex> lock(st.mutex);

        if (suppress)
        {
            st.activeRefs++;
            if (st.applied)
            {
                return true;
            }
            if (SendSystemServiceSimpleCommand("ENABLE_HELLO_PIN_OVERRIDE", 2500))
            {
                st.applied = true;
                st.appliedViaService = true;
                OSM_LOG_INFO("Remote Hello Face -> PIN/Password switch enabled via OsmiumSvc");
                return true;
            }
            if (DriverSetupHelper::IsProcessElevated())
            {
                const HelloFaceRegistryPaths paths{};
                if (ApplyHelloFaceOverrideToRoot(HKEY_LOCAL_MACHINE, paths))
                {
                    st.applied = true;
                    st.appliedViaService = false;
                    OSM_LOG_INFO("Remote Hello Face -> PIN/Password switch enabled directly (elevated)");
                    return true;
                }
            }
            st.activeRefs--;
            OSM_LOG_WARN("Remote Hello Face -> PIN/Password switch unavailable (OsmiumSvc inactive & process not elevated)");
            return false;
        }
        else
        {
            if (st.activeRefs > 0)
            {
                st.activeRefs--;
            }
            if (st.activeRefs > 0)
            {
                return true; // Another active interactive session in this process still owns the override.
            }
            if (!st.applied)
            {
                return true;
            }

            bool restored = false;
            if (st.appliedViaService)
            {
                restored = SendSystemServiceSimpleCommand("DISABLE_HELLO_PIN_OVERRIDE", 2500);
            }
            if (!restored && DriverSetupHelper::IsProcessElevated())
            {
                const HelloFaceRegistryPaths paths{};
                restored = RestoreHelloFaceOverrideFromRoot(HKEY_LOCAL_MACHINE, paths);
            }
            st.applied = false;
            st.appliedViaService = false;
            OSM_LOG_INFO("Remote Hello Face restored to original state (ok=%d)", restored ? 1 : 0);
            return restored;
        }
    }

    bool HostSystemAgent::IsRemoteHelloFaceSuppressed()
    {
        {
            auto& st = GetRemoteHelloFaceClientState();
            std::lock_guard<std::mutex> lock(st.mutex);
            if (st.applied) return true;
        }
        const HelloFaceRegistryPaths paths{};
        return IsHelloFaceOverrideActiveInRoot(HKEY_LOCAL_MACHINE, paths);
    }

    bool HostSystemAgent::RestoreRemoteHelloFaceIfOrphaned()
    {
        auto& st = GetRemoteHelloFaceClientState();
        std::lock_guard<std::mutex> lock(st.mutex);
        if (st.activeRefs > 0) return true;

        const HelloFaceRegistryPaths paths{};
        if (!IsHelloFaceOverrideActiveInRoot(HKEY_LOCAL_MACHINE, paths))
        {
            return true;
        }
        // Try service first (no-op if another live PID holds a lease!), else direct restore if elevated.
        if (SendSystemServiceSimpleCommand("DISABLE_HELLO_PIN_OVERRIDE", 1500))
        {
            return true;
        }
        if (DriverSetupHelper::IsProcessElevated())
        {
            return RestoreHelloFaceOverrideFromRoot(HKEY_LOCAL_MACHINE, paths);
        }
        return false;
    }

    namespace
    {
        struct SmartCursorDetectorState
        {
            std::mutex mutex;
            HCURSOR lastCursor = nullptr;
            bool lastCursorTransparent = false;
            uint32_t lastCursorHash = 0;
            uint16_t lastCursorW = 0;
            uint16_t lastCursorH = 0;
            int16_t lastCursorHotX = 0;
            int16_t lastCursorHotY = 0;
            uint16_t lastCursorNativeW = 0;
            uint16_t lastCursorNativeH = 0;
            uint64_t lastCursorRenderMs = 0;
            std::vector<uint8_t> lastCursorBgra;

            HDC blackDc = nullptr;
            HBITMAP blackBmp = nullptr;
            HGDIOBJ blackOld = nullptr;
            uint32_t* blackBits = nullptr;
            HDC whiteDc = nullptr;
            HBITMAP whiteBmp = nullptr;
            HGDIOBJ whiteOld = nullptr;
            uint32_t* whiteBits = nullptr;
            int dibSize = 0;

            uint64_t lastInjectMs = 0;
            bool lastInjectAbs = false;
            int32_t lastInjectDx = 0;
            int32_t lastInjectDy = 0;
            int32_t lastInjectTargetX = 0;
            int32_t lastInjectTargetY = 0;

            HWND lastFgHwnd = nullptr;
            std::string lastFgExe;
            int warpStreak = 0;
            uint64_t lastWarpMs = 0;
            bool centerWarpLocked = false;
            int freeMoveStreak = 0;

            bool smoothedLocked = false;
            int lockStreak = 0;
            int hiddenAfterMoveStreak = 0;
            int unlockStreak = 0;
            HCURSOR lockedCursorHandle = nullptr;
            std::string lastLockReason = "none";
            uint64_t lastEvalMs = 0;

            uint64_t lastDxgiUpdateMs = 0;
            bool dxgiSeen = false;
            bool dxgiVisible = true;
            bool dxgiTransparent = false;

            ~SmartCursorDetectorState()
            {
                if (blackDc)
                {
                    if (blackOld) SelectObject(blackDc, blackOld);
                    DeleteDC(blackDc);
                }
                if (blackBmp) DeleteObject(blackBmp);
                if (whiteDc)
                {
                    if (whiteOld) SelectObject(whiteDc, whiteOld);
                    DeleteDC(whiteDc);
                }
                if (whiteBmp) DeleteObject(whiteBmp);
            }

            bool EnsureDualDibsLocked(int minSize)
            {
                const int target = std::clamp(minSize, 32, 128);
                if (dibSize >= target && blackDc && whiteDc && blackBits && whiteBits)
                {
                    return true;
                }
                if (blackDc)
                {
                    if (blackOld) SelectObject(blackDc, blackOld);
                    DeleteDC(blackDc);
                    blackDc = nullptr;
                    blackOld = nullptr;
                }
                if (blackBmp) { DeleteObject(blackBmp); blackBmp = nullptr; blackBits = nullptr; }
                if (whiteDc)
                {
                    if (whiteOld) SelectObject(whiteDc, whiteOld);
                    DeleteDC(whiteDc);
                    whiteDc = nullptr;
                    whiteOld = nullptr;
                }
                if (whiteBmp) { DeleteObject(whiteBmp); whiteBmp = nullptr; whiteBits = nullptr; }
                dibSize = 0;

                HDC screenDc = GetDC(nullptr);
                if (!screenDc) return false;

                BITMAPINFO bmi{};
                bmi.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
                bmi.bmiHeader.biWidth = target;
                bmi.bmiHeader.biHeight = -target; // top-down
                bmi.bmiHeader.biPlanes = 1;
                bmi.bmiHeader.biBitCount = 32;
                bmi.bmiHeader.biCompression = BI_RGB;

                blackDc = CreateCompatibleDC(screenDc);
                whiteDc = CreateCompatibleDC(screenDc);
                void* bPtr = nullptr;
                void* wPtr = nullptr;
                blackBmp = blackDc ? CreateDIBSection(blackDc, &bmi, DIB_RGB_COLORS, &bPtr, nullptr, 0) : nullptr;
                whiteBmp = whiteDc ? CreateDIBSection(whiteDc, &bmi, DIB_RGB_COLORS, &wPtr, nullptr, 0) : nullptr;
                ReleaseDC(nullptr, screenDc);

                if (!blackDc || !whiteDc || !blackBmp || !whiteBmp || !bPtr || !wPtr)
                {
                    if (blackDc) { DeleteDC(blackDc); blackDc = nullptr; }
                    if (blackBmp) { DeleteObject(blackBmp); blackBmp = nullptr; }
                    if (whiteDc) { DeleteDC(whiteDc); whiteDc = nullptr; }
                    if (whiteBmp) { DeleteObject(whiteBmp); whiteBmp = nullptr; }
                    return false;
                }

                blackOld = SelectObject(blackDc, blackBmp);
                whiteOld = SelectObject(whiteDc, whiteBmp);
                blackBits = static_cast<uint32_t*>(bPtr);
                whiteBits = static_cast<uint32_t*>(wPtr);
                dibSize = target;
                return true;
            }
        };

        SmartCursorDetectorState& GetSmartCursorDetectorState()
        {
            static SmartCursorDetectorState st;
            return st;
        }

        std::string QueryProcessBaseNameUtf8(DWORD pid)
        {
            if (pid == 0) return {};
            HANDLE hProc = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, pid);
            if (!hProc) return {};
            wchar_t path[MAX_PATH]{};
            DWORD len = ARRAYSIZE(path);
            std::string out;
            if (QueryFullProcessImageNameW(hProc, 0, path, &len) && len > 0)
            {
                const wchar_t* base = wcsrchr(path, L'\\');
                const wchar_t* nameW = base ? (base + 1) : path;
                int n = WideCharToMultiByte(CP_UTF8, 0, nameW, -1, nullptr, 0, nullptr, nullptr);
                if (n > 1)
                {
                    out.resize(static_cast<size_t>(n - 1));
                    WideCharToMultiByte(CP_UTF8, 0, nameW, -1, out.data(), n - 1, nullptr, nullptr);
                }
            }
            CloseHandle(hProc);
            return out;
        }

        uint32_t HashCursorShape(uint16_t w, uint16_t h, int16_t hx, int16_t hy,
                                 uint16_t nw, uint16_t nh, const std::vector<uint8_t>& bgra)
        {
            uint32_t hval = 2166136261u;
            auto mix = [&](const void* p, size_t n)
            {
                const auto* bytes = static_cast<const uint8_t*>(p);
                for (size_t i = 0; i < n; ++i)
                {
                    hval ^= bytes[i];
                    hval *= 16777619u;
                }
            };
            mix(&w, sizeof(w));
            mix(&h, sizeof(h));
            mix(&hx, sizeof(hx));
            mix(&hy, sizeof(hy));
            mix(&nw, sizeof(nw));
            mix(&nh, sizeof(nh));
            if (!bgra.empty()) mix(bgra.data(), bgra.size());
            return hval == 0 ? 1u : hval;
        }

        // Renders HCURSOR onto black + white 32bpp DIBs via DrawIconEx (matching UU Remote's
        // cursor_capture_module + cursor_shape_helper), recovering exact premultiplied BGRA
        // for custom game cursors, monochrome XOR cursors (e.g. I-beam), AND detecting
        // invisible / near-zero-alpha (maxAlpha <= 16) 3D game cursors reliably.
        bool RenderCursorDualBackgroundLocked(
            SmartCursorDetectorState& st,
            HCURSOR hCursor,
            bool& outTransparent,
            uint16_t& outW,
            uint16_t& outH,
            int16_t& outHotX,
            int16_t& outHotY,
            uint16_t& outNativeW,
            uint16_t& outNativeH,
            uint32_t& outHash,
            std::vector<uint8_t>& outBgra)
        {
            outTransparent = true;
            outW = 0;
            outH = 0;
            outHotX = 0;
            outHotY = 0;
            outNativeW = 0;
            outNativeH = 0;
            outHash = 0;
            outBgra.clear();

            if (!hCursor) return true;

            ICONINFO ii{};
            if (!GetIconInfo(hCursor, &ii))
            {
                return false;
            }

            int natW = GetSystemMetrics(SM_CXCURSOR);
            int natH = GetSystemMetrics(SM_CYCURSOR);
            if (natW <= 0) natW = 32;
            if (natH <= 0) natH = 32;

            BITMAP bm{};
            if (ii.hbmColor && GetObjectW(ii.hbmColor, sizeof(bm), &bm) > 0 && bm.bmWidth > 0 && bm.bmHeight > 0)
            {
                natW = bm.bmWidth;
                natH = bm.bmHeight;
            }
            else if (ii.hbmMask && GetObjectW(ii.hbmMask, sizeof(bm), &bm) > 0 && bm.bmWidth > 0 && bm.bmHeight > 0)
            {
                natW = bm.bmWidth;
                natH = ii.hbmColor ? bm.bmHeight : std::max(1, static_cast<int>(bm.bmHeight / 2));
            }
            const int rawHotX = static_cast<int>(ii.xHotspot);
            const int rawHotY = static_cast<int>(ii.yHotspot);

            if (ii.hbmColor) DeleteObject(ii.hbmColor);
            if (ii.hbmMask) DeleteObject(ii.hbmMask);

            const int drawW = std::clamp(natW, 16, 128);
            const int drawH = std::clamp(natH, 16, 128);
            if (!st.EnsureDualDibsLocked(std::max(drawW, drawH)))
            {
                return false;
            }

            const int stride = st.dibSize;
            for (int y = 0; y < drawH; ++y)
            {
                std::memset(st.blackBits + static_cast<size_t>(y) * stride, 0x00, static_cast<size_t>(drawW) * 4);
                std::memset(st.whiteBits + static_cast<size_t>(y) * stride, 0xFF, static_cast<size_t>(drawW) * 4);
            }

            const BOOL okB = DrawIconEx(st.blackDc, 0, 0, hCursor, drawW, drawH, 0, nullptr, DI_NORMAL);
            const BOOL okW = DrawIconEx(st.whiteDc, 0, 0, hCursor, drawW, drawH, 0, nullptr, DI_NORMAL);
            if (!okB || !okW)
            {
                return false;
            }
            GdiFlush();

            std::vector<uint8_t> fullBgra(static_cast<size_t>(drawW) * static_cast<size_t>(drawH) * 4, 0);
            std::vector<uint8_t> xorMask(static_cast<size_t>(drawW) * static_cast<size_t>(drawH), 0);
            bool anyXor = false;
            int maxAlpha = 0;

            for (int y = 0; y < drawH; ++y)
            {
                const uint32_t* bRow = st.blackBits + static_cast<size_t>(y) * stride;
                const uint32_t* wRow = st.whiteBits + static_cast<size_t>(y) * stride;
                for (int x = 0; x < drawW; ++x)
                {
                    const uint32_t bp = bRow[x];
                    const uint32_t wp = wRow[x];
                    const int bB = static_cast<int>(bp & 0xFF);
                    const int bG = static_cast<int>((bp >> 8) & 0xFF);
                    const int bR = static_cast<int>((bp >> 16) & 0xFF);
                    const int wB = static_cast<int>(wp & 0xFF);
                    const int wG = static_cast<int>((wp >> 8) & 0xFF);
                    const int wR = static_cast<int>((wp >> 16) & 0xFF);

                    const size_t idx = static_cast<size_t>(y) * drawW + x;
                    const size_t o = idx * 4;
                    const int dB = wB - bB;
                    const int dG = wG - bG;
                    const int dR = wR - bR;
                    if (dB >= 0 && dG >= 0 && dR >= 0)
                    {
                        const int invA = (dR + dG + dB + 1) / 3;
                        const int a = std::clamp(255 - invA, 0, 255);
                        if (a > maxAlpha) maxAlpha = a;
                        fullBgra[o + 0] = static_cast<uint8_t>(std::min(bB, a));
                        fullBgra[o + 1] = static_cast<uint8_t>(std::min(bG, a));
                        fullBgra[o + 2] = static_cast<uint8_t>(std::min(bR, a));
                        fullBgra[o + 3] = static_cast<uint8_t>(a);
                    }
                    else
                    {
                        // Monochrome XOR/inverted pixel (e.g., Windows IDC_IBEAM caret).
                        anyXor = true;
                        xorMask[idx] = 1;
                        maxAlpha = 255;
                        fullBgra[o + 0] = 245;
                        fullBgra[o + 1] = 245;
                        fullBgra[o + 2] = 245;
                        fullBgra[o + 3] = 255;
                    }
                }
            }

            if (anyXor)
            {
                // Paint a subtle 1px dark halo around XOR pixels so I-beams remain legible on white & dark surfaces.
                for (int y = 0; y < drawH; ++y)
                {
                    for (int x = 0; x < drawW; ++x)
                    {
                        const size_t idx = static_cast<size_t>(y) * drawW + x;
                        if (xorMask[idx] != 0 || fullBgra[idx * 4 + 3] >= 128) continue;
                        bool nearXor = false;
                        for (int dy = -1; dy <= 1 && !nearXor; ++dy)
                        {
                            const int ny = y + dy;
                            if (ny < 0 || ny >= drawH) continue;
                            for (int dx = -1; dx <= 1; ++dx)
                            {
                                const int nx = x + dx;
                                if (nx < 0 || nx >= drawW) continue;
                                if (xorMask[static_cast<size_t>(ny) * drawW + nx] != 0)
                                {
                                    nearXor = true;
                                    break;
                                }
                            }
                        }
                        if (nearXor)
                        {
                            const size_t o = idx * 4;
                            fullBgra[o + 0] = 20;
                            fullBgra[o + 1] = 20;
                            fullBgra[o + 2] = 20;
                            fullBgra[o + 3] = 220;
                        }
                    }
                }
            }

            // Match UU Remote's cursor_state_sender alpha > 16 visibility threshold so 100% transparent
            // or alpha=1..16 invisible game cursors are reliably detected as hidden.
            outTransparent = (maxAlpha <= 16);
            outNativeW = static_cast<uint16_t>(std::clamp(natW, 1, 256));
            outNativeH = static_cast<uint16_t>(std::clamp(natH, 1, 256));

            if (outTransparent)
            {
                return true;
            }

            constexpr int kMaxWireDim = 64;
            int dstW = drawW;
            int dstH = drawH;
            if (drawW > kMaxWireDim || drawH > kMaxWireDim)
            {
                const double scale = std::min(static_cast<double>(kMaxWireDim) / drawW,
                                              static_cast<double>(kMaxWireDim) / drawH);
                dstW = std::clamp(static_cast<int>(std::lround(drawW * scale)), 1, kMaxWireDim);
                dstH = std::clamp(static_cast<int>(std::lround(drawH * scale)), 1, kMaxWireDim);
                outBgra.assign(static_cast<size_t>(dstW) * static_cast<size_t>(dstH) * 4, 0);
                for (int y = 0; y < dstH; ++y)
                {
                    const int sy0 = (y * drawH) / dstH;
                    const int sy1 = std::max(sy0 + 1, ((y + 1) * drawH) / dstH);
                    for (int x = 0; x < dstW; ++x)
                    {
                        const int sx0 = (x * drawW) / dstW;
                        const int sx1 = std::max(sx0 + 1, ((x + 1) * drawW) / dstW);
                        int sumB = 0, sumG = 0, sumR = 0, sumA = 0, cnt = 0;
                        for (int sy = sy0; sy < sy1 && sy < drawH; ++sy)
                        {
                            for (int sx = sx0; sx < sx1 && sx < drawW; ++sx)
                            {
                                const size_t so = (static_cast<size_t>(sy) * drawW + sx) * 4;
                                sumB += fullBgra[so + 0];
                                sumG += fullBgra[so + 1];
                                sumR += fullBgra[so + 2];
                                sumA += fullBgra[so + 3];
                                ++cnt;
                            }
                        }
                        if (cnt > 0)
                        {
                            const size_t doff = (static_cast<size_t>(y) * dstW + x) * 4;
                            const int a = std::clamp(sumA / cnt, 0, 255);
                            outBgra[doff + 0] = static_cast<uint8_t>(std::min(sumB / cnt, a));
                            outBgra[doff + 1] = static_cast<uint8_t>(std::min(sumG / cnt, a));
                            outBgra[doff + 2] = static_cast<uint8_t>(std::min(sumR / cnt, a));
                            outBgra[doff + 3] = static_cast<uint8_t>(a);
                        }
                    }
                }
            }
            else
            {
                outBgra = std::move(fullBgra);
            }

            outW = static_cast<uint16_t>(dstW);
            outH = static_cast<uint16_t>(dstH);
            outHotX = static_cast<int16_t>(std::clamp<int>(
                static_cast<int>(std::lround(static_cast<double>(rawHotX) * dstW / std::max(1, natW))),
                0, std::max(0, dstW - 1)));
            outHotY = static_cast<int16_t>(std::clamp<int>(
                static_cast<int>(std::lround(static_cast<double>(rawHotY) * dstH / std::max(1, natH))),
                0, std::max(0, dstH - 1)));
            outHash = HashCursorShape(outW, outH, outHotX, outHotY, outNativeW, outNativeH, outBgra);
            return true;
        }
    }

    void HostSystemAgent::NotifyInjectedMouseMove(bool isAbsolute, int32_t dx, int32_t dy,
                                                  int32_t screenX, int32_t screenY)
    {
        auto& st = GetSmartCursorDetectorState();
        std::lock_guard<std::mutex> lock(st.mutex);
        st.lastInjectMs = NowMillis();
        st.lastInjectAbs = isAbsolute;
        st.lastInjectDx = dx;
        st.lastInjectDy = dy;
        st.lastInjectTargetX = screenX;
        st.lastInjectTargetY = screenY;
    }

    void HostSystemAgent::NotifyDxgiPointerState(bool seen, bool visible, bool transparent)
    {
        auto& st = GetSmartCursorDetectorState();
        std::lock_guard<std::mutex> lock(st.mutex);
        st.lastDxgiUpdateMs = NowMillis();
        st.dxgiSeen = seen;
        st.dxgiVisible = visible;
        st.dxgiTransparent = transparent;
    }

    void HostSystemAgent::ResetSmartCursorDetector()
    {
        auto& st = GetSmartCursorDetectorState();
        std::lock_guard<std::mutex> lock(st.mutex);
        st.lastCursor = nullptr;
        st.lastCursorTransparent = false;
        st.lastCursorHash = 0;
        st.lastCursorW = 0;
        st.lastCursorH = 0;
        st.lastCursorHotX = 0;
        st.lastCursorHotY = 0;
        st.lastCursorNativeW = 0;
        st.lastCursorNativeH = 0;
        st.lastCursorRenderMs = 0;
        st.lastCursorBgra.clear();
        st.lastInjectMs = 0;
        st.lastFgHwnd = nullptr;
        st.lastFgExe.clear();
        st.warpStreak = 0;
        st.lastWarpMs = 0;
        st.centerWarpLocked = false;
        st.freeMoveStreak = 0;
        st.smoothedLocked = false;
        st.lockStreak = 0;
        st.hiddenAfterMoveStreak = 0;
        st.unlockStreak = 0;
        st.lockedCursorHandle = nullptr;
        st.lastLockReason = "none";
        st.lastEvalMs = 0;
        st.lastDxgiUpdateMs = 0;
        st.dxgiSeen = false;
        st.dxgiVisible = true;
        st.dxgiTransparent = false;
    }

    namespace
    {
        struct BlockedOverlayNoticeState
        {
            std::mutex mutex;
            bool pending = false;
            std::string processName;
            std::string reason;
            std::string lastNotifiedProcess;
            uint64_t lastNotifiedMs = 0;
            uint64_t lastLogMs = 0;
        };

        BlockedOverlayNoticeState& GetBlockedOverlayNoticeState()
        {
            static BlockedOverlayNoticeState s_State;
            return s_State;
        }

        bool IsIgnoredShellOverlayClass(const wchar_t* cls)
        {
            if (!cls || !*cls) return false;
            return _wcsicmp(cls, L"Shell_TrayWnd") == 0 ||
                   _wcsicmp(cls, L"Shell_SecondaryTrayWnd") == 0 ||
                   _wcsicmp(cls, L"Progman") == 0 ||
                   _wcsicmp(cls, L"WorkerW") == 0 ||
                   _wcsicmp(cls, L"OsmiumPrivacyScreen") == 0 ||
                   _wcsicmp(cls, L"NotifyIconOverflowWindow") == 0 ||
                   _wcsicmp(cls, L"#32768") == 0;
        }
    }

    bool HostSystemAgent::InspectInvisibleBlockingWindowAtPoint(POINT screenPt,
                                                                HWND foregroundHwnd,
                                                                InvisibleOverlayInfo& outInfo)
    {
        outInfo = InvisibleOverlayInfo{};
        HWND hit = WindowFromPoint(screenPt);
        if (!hit || !IsWindow(hit)) return false;
        HWND root = GetAncestor(hit, GA_ROOT);
        if (!root || !IsWindow(root)) root = hit;

        const bool visible = (IsWindowVisible(root) != FALSE);
        const bool sameFg = (foregroundHwnd != nullptr &&
                             (root == foregroundHwnd || GetAncestor(foregroundHwnd, GA_ROOT) == root));

        wchar_t clsW[128]{};
        GetClassNameW(root, clsW, ARRAYSIZE(clsW));
        const bool shellChrome = IsIgnoredShellOverlayClass(clsW);

        const LONG_PTR exStyle = GetWindowLongPtrW(root, GWL_EXSTYLE);
        DWORD affinity = 0;
        const bool hasAffinity = (GetWindowDisplayAffinity(root, &affinity) != FALSE);
        DWORD cloaked = 0;
        if (FAILED(DwmGetWindowAttribute(root, DWMWA_CLOAKED, &cloaked, sizeof(cloaked))))
        {
            cloaked = 0;
        }
        BYTE alpha = 255;
        DWORD lwaFlags = 0;
        const bool gotLwa = ((exStyle & WS_EX_LAYERED) != 0) &&
                            (GetLayeredWindowAttributes(root, nullptr, &alpha, &lwaFlags) != FALSE);
        const bool hasAlpha = gotLwa && ((lwaFlags & LWA_ALPHA) != 0);

        if (!ClassifyInvisibleOverlay(visible, sameFg, static_cast<uint64_t>(exStyle),
                                      hasAffinity ? affinity : 0U, cloaked, hasAlpha, alpha, shellChrome))
        {
            return false;
        }

        outInfo.detected = true;
        outInfo.captureExcluded = hasAffinity && ((affinity & WDA_EXCLUDEFROMCAPTURE) == WDA_EXCLUDEFROMCAPTURE);
        outInfo.cloaked = (cloaked != 0);
        outInfo.zeroAlpha = ((exStyle & WS_EX_LAYERED) != 0) && hasAlpha && (alpha <= 4);
        outInfo.rootHwnd = root;
        GetWindowRect(root, &outInfo.rect);
        DWORD pid = 0;
        GetWindowThreadProcessId(root, &pid);
        outInfo.pid = pid;
        outInfo.isSelfProcess = (pid == GetCurrentProcessId());
        outInfo.processName = QueryProcessBaseNameUtf8Early(pid);

        int n = WideCharToMultiByte(CP_UTF8, 0, clsW, -1, nullptr, 0, nullptr, nullptr);
        if (n > 1)
        {
            outInfo.className.resize(static_cast<size_t>(n - 1));
            WideCharToMultiByte(CP_UTF8, 0, clsW, -1, outInfo.className.data(), n - 1, nullptr, nullptr);
        }
        return true;
    }

    bool HostSystemAgent::TryMitigateGhostOverlayAtPoint(POINT screenPt)
    {
        InvisibleOverlayInfo info{};
        if (!InspectInvisibleBlockingWindowAtPoint(screenPt, GetForegroundWindow(), info) || !info.detected)
        {
            return false;
        }

        const char* reason = info.cloaked ? "cloaked"
                           : (info.zeroAlpha ? "zero_alpha" : "capture_excluded");
        const uint64_t nowMs = NowMillis();
        bool recovered = false;

        if (info.isSelfProcess && info.rootHwnd)
        {
            ShowWindowAsync(info.rootHwnd, SW_HIDE);
            recovered = true;
        }
        else if ((info.cloaked || info.zeroAlpha) && info.rootHwnd)
        {
            // Non-destructive z-order recovery for genuinely invisible Windows ghost frames
            // (e.g. DWM-cloaked TextInputHost / 0-alpha dead overlays sitting over games/apps).
            SetWindowPos(info.rootHwnd, HWND_BOTTOM, 0, 0, 0, 0,
                         SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE | SWP_ASYNCWINDOWPOS);
            recovered = true;
        }

        auto& ns = GetBlockedOverlayNoticeState();
        std::lock_guard<std::mutex> lock(ns.mutex);
        if (ns.lastLogMs == 0 || (nowMs - ns.lastLogMs) >= 3000ULL)
        {
            ns.lastLogMs = nowMs;
            OSM_LOG_WARN("[GhostOverlay] Remote click at (%ld,%ld) hit invisible host window: exe=%s cls=%s rect=[%ld,%ld,%ld,%ld] reason=%s recovered=%d",
                         screenPt.x, screenPt.y,
                         info.processName.empty() ? "<unknown>" : info.processName.c_str(),
                         info.className.empty() ? "<none>" : info.className.c_str(),
                         info.rect.left, info.rect.top, info.rect.right, info.rect.bottom,
                         reason, recovered ? 1 : 0);
        }

        // Only surface a client toast for unrecoverable capture-excluded third-party overlays
        // (e.g. local screen recorder/privacy/AI bars invisible in DXGI capture).
        if (!recovered && !info.processName.empty())
        {
            const bool sameProcRecent = (info.processName == ns.lastNotifiedProcess) &&
                                        (ns.lastNotifiedMs != 0 && (nowMs - ns.lastNotifiedMs) < 20000ULL);
            if (!sameProcRecent)
            {
                ns.pending = true;
                ns.processName = info.processName;
                ns.reason = reason;
                ns.lastNotifiedProcess = info.processName;
                ns.lastNotifiedMs = nowMs;
            }
        }
        return recovered;
    }

    bool HostSystemAgent::ConsumeRecentBlockedOverlayNotice(std::string& outProcess, std::string& outReason)
    {
        auto& ns = GetBlockedOverlayNoticeState();
        std::lock_guard<std::mutex> lock(ns.mutex);
        if (!ns.pending) return false;
        outProcess = ns.processName;
        outReason = ns.reason;
        ns.pending = false;
        return true;
    }

    bool HostSystemAgent::CaptureHostCursorSnapshot(RECT targetDisplayRect,
                                                    uint32_t lastSentShapeHash,
                                                    HostCursorSnapshot& outSnap)
    {
        outSnap = HostCursorSnapshot{};
        const uint64_t nowMs = NowMillis();
        auto& st = GetSmartCursorDetectorState();

        const int dispW = std::max(1L, targetDisplayRect.right - targetDisplayRect.left);
        const int dispH = std::max(1L, targetDisplayRect.bottom - targetDisplayRect.top);
        outSnap.hostDispW = static_cast<uint16_t>(std::clamp(dispW, 1, 65535));
        outSnap.hostDispH = static_cast<uint16_t>(std::clamp(dispH, 1, 65535));

        // Never treat lock screen / UAC secure desktop as a 3D game cursor lock;
        // fall back to video-composited cursor so UAC prompts stay 100% clickable.
        if (IsNonDefaultInputDesktop() || IsSessionLocked())
        {
            std::lock_guard<std::mutex> lock(st.mutex);
            st.centerWarpLocked = false;
            st.warpStreak = 0;
            st.smoothedLocked = false;
            st.unlockStreak = 0;
            st.lockedCursorHandle = nullptr;
            st.lastLockReason = "secure_desktop";
            st.lastEvalMs = nowMs;
            outSnap.visible = false;
            outSnap.locked3D = false;
            outSnap.useVideoCursor = true;
            outSnap.lockReason = "secure_desktop";
            return true;
        }

        HWND fg = GetForegroundWindow();
        bool fgIsNonShell = false;
        bool fgIsSelf = false;
        DWORD fgPid = 0;
        if (fg)
        {
            GetWindowThreadProcessId(fg, &fgPid);
            fgIsSelf = (fgPid == GetCurrentProcessId());

            wchar_t cls[64]{};
            GetClassNameW(fg, cls, ARRAYSIZE(cls));
            fgIsNonShell = !fgIsSelf &&
                _wcsicmp(cls, L"Progman") != 0 &&
                _wcsicmp(cls, L"WorkerW") != 0 &&
                _wcsicmp(cls, L"Shell_TrayWnd") != 0 &&
                _wcsicmp(cls, L"Shell_SecondaryTrayWnd") != 0 &&
                _wcsicmp(cls, L"Windows.UI.Core.CoreWindow") != 0;
        }

        CURSORINFO ci{};
        ci.cbSize = sizeof(ci);
        const bool ciOk = (GetCursorInfo(&ci) != FALSE);
        constexpr DWORD kCursorSuppressed = 0x00000002;
        const bool cursorSuppressed = ciOk && ((ci.flags & kCursorSuppressed) != 0);
        const bool ciShowing = ciOk && ((ci.flags & CURSOR_SHOWING) != 0) && (ci.hCursor != nullptr);

        POINT pos = ciOk ? ci.ptScreenPos : POINT{targetDisplayRect.left + dispW / 2, targetDisplayRect.top + dispH / 2};
        if (!ciOk)
        {
            GetCursorPos(&pos);
        }
        outSnap.normX = std::clamp(
            static_cast<float>(pos.x - targetDisplayRect.left) / static_cast<float>(std::max(1, dispW - 1)),
            0.0f, 1.0f);
        outSnap.normY = std::clamp(
            static_cast<float>(pos.y - targetDisplayRect.top) / static_cast<float>(std::max(1, dispH - 1)),
            0.0f, 1.0f);

        bool cursorTransparent = false;
        uint32_t curHash = 0;
        uint16_t curW = 0, curH = 0, curNatW = 0, curNatH = 0;
        int16_t curHotX = 0, curHotY = 0;

        {
            std::lock_guard<std::mutex> lock(st.mutex);
            if (fg != st.lastFgHwnd)
            {
                st.lastFgHwnd = fg;
                st.lastFgExe = QueryProcessBaseNameUtf8(fgPid);
                st.warpStreak = 0;
                st.centerWarpLocked = false;
                st.freeMoveStreak = 0;
                st.lockStreak = 0;
                st.hiddenAfterMoveStreak = 0;
            }
            outSnap.fgProcessName = st.lastFgExe;

            if (ciShowing)
            {
                const bool needRender =
                    (ci.hCursor != st.lastCursor) ||
                    (st.lastCursorRenderMs == 0) ||
                    (nowMs >= st.lastCursorRenderMs && (nowMs - st.lastCursorRenderMs) >= 250ULL);
                if (needRender)
                {
                    bool tr = false;
                    uint16_t w = 0, h = 0, nw = 0, nh = 0;
                    int16_t hx = 0, hy = 0;
                    uint32_t hash = 0;
                    std::vector<uint8_t> bgra;
                    if (RenderCursorDualBackgroundLocked(st, ci.hCursor, tr, w, h, hx, hy, nw, nh, hash, bgra))
                    {
                        st.lastCursor = ci.hCursor;
                        st.lastCursorTransparent = tr;
                        st.lastCursorW = w;
                        st.lastCursorH = h;
                        st.lastCursorHotX = hx;
                        st.lastCursorHotY = hy;
                        st.lastCursorNativeW = nw;
                        st.lastCursorNativeH = nh;
                        st.lastCursorHash = hash;
                        st.lastCursorBgra = std::move(bgra);
                        st.lastCursorRenderMs = nowMs;
                    }
                }
                cursorTransparent = st.lastCursorTransparent;
                curHash = st.lastCursorHash;
                curW = st.lastCursorW;
                curH = st.lastCursorH;
                curHotX = st.lastCursorHotX;
                curHotY = st.lastCursorHotY;
                curNatW = st.lastCursorNativeW;
                curNatH = st.lastCursorNativeH;
            }
            else
            {
                cursorTransparent = true;
            }
        }

        // Collect tiered 3D-camera cursor-lock signals (eliminating false positives on normal
        // maximized desktop apps, typing-vanish SPI_GETMOUSEVANISH, Electron SetCursor(NULL),
        // touch CURSOR_SUPPRESSED, multi-monitor DXGI pointers, and software-composited cursors).
        Smart3DDecisionInput dec{};
        dec.hasForeground = (fg != nullptr);
        dec.fgIsSelf = fgIsSelf;
        dec.fgIsNonShell = fgIsNonShell;
        dec.isSystemAuthPrompt = IsSystemAuthOrShellExe(outSnap.fgProcessName);
        dec.isKnownDesktopApp = IsKnownDesktopNonGameExe(outSnap.fgProcessName);
        dec.cursorSuppressed = cursorSuppressed;
        dec.ciOk = ciOk;
        dec.ciShowing = ciShowing;
        dec.cursorTransparent = cursorTransparent;

        bool dxgiSeen = false;
        bool dxgiVisible = true;
        bool dxgiTransparent = false;
        uint64_t dxgiAgeMs = UINT64_MAX;
        uint64_t injectAgeMs = UINT64_MAX;
        {
            std::lock_guard<std::mutex> lock(st.mutex);
            dxgiSeen = st.dxgiSeen;
            dxgiVisible = st.dxgiVisible;
            dxgiTransparent = st.dxgiTransparent;
            if (st.lastDxgiUpdateMs != 0 && nowMs >= st.lastDxgiUpdateMs) dxgiAgeMs = nowMs - st.lastDxgiUpdateMs;
            if (st.lastInjectMs != 0 && nowMs >= st.lastInjectMs) injectAgeMs = nowMs - st.lastInjectMs;
        }
        const bool cursorOnTargetDisplay =
            pos.x >= targetDisplayRect.left && pos.x < targetDisplayRect.right &&
            pos.y >= targetDisplayRect.top && pos.y < targetDisplayRect.bottom;
        // Ignore DXGI !visible when GetCursorInfo clearly reports an opaque visible cursor (software
        // composited cursor on MttVDD / HDR / MPO overlays) or cursor is on another monitor.
        dec.dxgiUsable = dxgiSeen && dxgiAgeMs <= 4000ULL && cursorOnTargetDisplay && !(ciShowing && !cursorTransparent);
        dec.dxgiVisible = dxgiVisible;
        dec.dxgiTransparent = dxgiTransparent;
        dec.recentMouseMove = (injectAgeMs <= 1200ULL);

        // Foreground window geometry & fullscreen classification
        RECT fgRect{};
        bool hasFgRect = (fg != nullptr && GetWindowRect(fg, &fgRect) != FALSE);
        if (fg && hasFgRect)
        {
            const LONG style = GetWindowLongW(fg, GWL_STYLE);
            dec.hasCaption = ((style & WS_CAPTION) == WS_CAPTION);
            HMONITOR hMon = MonitorFromWindow(fg, MONITOR_DEFAULTTONEAREST);
            MONITORINFO mi{};
            mi.cbSize = sizeof(mi);
            if (hMon && GetMonitorInfoW(hMon, &mi))
            {
                // True fullscreen covers rcMonitor (including taskbar), unlike a maximized desktop
                // app (e.g. Antigravity IDE / Chrome) whose bottom stops at mi.rcWork.bottom.
                dec.coversFullMonitor =
                    (fgRect.left <= mi.rcMonitor.left + 2) &&
                    (fgRect.top <= mi.rcMonitor.top + 2) &&
                    (fgRect.right >= mi.rcMonitor.right - 2) &&
                    (fgRect.bottom >= mi.rcMonitor.bottom - 2);
            }
            QUERY_USER_NOTIFICATION_STATE quns = QUNS_NOT_PRESENT;
            dec.d3dFullscreen =
                SUCCEEDED(SHQueryUserNotificationState(&quns)) && quns == QUNS_RUNNING_D3D_FULL_SCREEN;
        }

        // ClipCursor checks (tight pin <= 32x32 OR window-confined clip strictly smaller than virtual screen)
        if (fg && !fgIsSelf)
        {
            RECT clip{};
            if (GetClipCursor(&clip))
            {
                const int clipW = clip.right - clip.left;
                const int clipH = clip.bottom - clip.top;
                const int vw = GetSystemMetrics(SM_CXVIRTUALSCREEN);
                const int vh = GetSystemMetrics(SM_CYVIRTUALSCREEN);
                if (clipW > 0 && clipH > 0)
                {
                    if (clipW <= 32 && clipH <= 32)
                    {
                        if (!hasFgRect ||
                            (clip.left >= fgRect.left - 32 && clip.top >= fgRect.top - 32 &&
                             clip.right <= fgRect.right + 32 && clip.bottom <= fgRect.bottom + 32))
                        {
                            dec.tightClip = true;
                        }
                    }
                    else if ((clipW < vw - 4 || clipH < vh - 4) && hasFgRect)
                    {
                        const bool withinFg =
                            clip.left >= fgRect.left - 16 && clip.top >= fgRect.top - 16 &&
                            clip.right <= fgRect.right + 16 && clip.bottom <= fgRect.bottom + 16;
                        if (withinFg)
                        {
                            dec.hasWindowConfinedClip = true;
                        }
                    }
                }
            }
        }

        // Signal 4: Center-Warp detection for games calling SetCursorPos(center) without hiding cursor.
        if (fg && fgIsNonShell && !dec.isSystemAuthPrompt)
        {
            RECT cr{};
            if (GetClientRect(fg, &cr) && (cr.right - cr.left) >= 320 && (cr.bottom - cr.top) >= 240)
            {
                POINT tl{cr.left, cr.top};
                POINT br{cr.right, cr.bottom};
                ClientToScreen(fg, &tl);
                ClientToScreen(fg, &br);
                const LONG winCx = (tl.x + br.x) / 2;
                const LONG winCy = (tl.y + br.y) / 2;
                const LONG dispCx = (targetDisplayRect.left + targetDisplayRect.right) / 2;
                const LONG dispCy = (targetDisplayRect.top + targetDisplayRect.bottom) / 2;

                const bool nearWinCenter = (std::abs(pos.x - winCx) <= 16 && std::abs(pos.y - winCy) <= 16);
                const bool nearDispCenter = (std::abs(pos.x - dispCx) <= 16 && std::abs(pos.y - dispCy) <= 16);
                const bool nearAnyCenter = nearWinCenter || nearDispCenter;

                std::lock_guard<std::mutex> lock(st.mutex);
                const bool recentMoveAway =
                    st.lastInjectMs != 0 && (nowMs - st.lastInjectMs) <= 250ULL &&
                    ((!st.lastInjectAbs && (std::abs(st.lastInjectDx) + std::abs(st.lastInjectDy)) >= 6) ||
                     (st.lastInjectAbs &&
                      std::abs(st.lastInjectTargetX - winCx) + std::abs(st.lastInjectTargetY - winCy) > 24 &&
                      std::abs(st.lastInjectTargetX - dispCx) + std::abs(st.lastInjectTargetY - dispCy) > 24));

                if (nearAnyCenter && recentMoveAway)
                {
                    if (st.lastWarpMs != 0 && (nowMs - st.lastWarpMs) <= 600ULL)
                    {
                        st.warpStreak = std::min(st.warpStreak + 1, 10);
                    }
                    else
                    {
                        st.warpStreak = 1;
                    }
                    st.lastWarpMs = nowMs;
                    st.freeMoveStreak = 0;
                    if (st.warpStreak >= 2)
                    {
                        st.centerWarpLocked = true;
                    }
                }
                else if (st.centerWarpLocked)
                {
                    const LONG distWin = std::abs(pos.x - winCx) + std::abs(pos.y - winCy);
                    const LONG distDisp = std::abs(pos.x - dispCx) + std::abs(pos.y - dispCy);
                    if (std::min(distWin, distDisp) > 48)
                    {
                        if (++st.freeMoveStreak >= 3)
                        {
                            st.centerWarpLocked = false;
                            st.warpStreak = 0;
                            st.freeMoveStreak = 0;
                        }
                    }
                    else
                    {
                        st.freeMoveStreak = 0;
                    }
                }

                dec.centerWarpLocked = st.centerWarpLocked;
            }
        }

        const bool anyHiddenNow =
            !cursorSuppressed &&
            ((ciOk && (!ciShowing || cursorTransparent)) ||
             (dec.dxgiUsable && (!dec.dxgiVisible || dec.dxgiTransparent)));

        // Smooth lock/unlock with 3-tick (~48ms) entry debounce & fast 2-tick (~32ms) ALT-reveal unlock.
        {
            std::lock_guard<std::mutex> lock(st.mutex);
            if (anyHiddenNow && dec.recentMouseMove)
            {
                st.hiddenAfterMoveStreak = std::min(st.hiddenAfterMoveStreak + 1, 20);
            }
            else if (!anyHiddenNow)
            {
                st.hiddenAfterMoveStreak = 0;
            }
            dec.hiddenAfterMoveStreak = st.hiddenAfterMoveStreak;

            const char* rawReason = "none";
            const bool rawLocked = EvaluateSmart3DLockDecision(dec, rawReason);

            st.lastEvalMs = nowMs;
            if (rawLocked)
            {
                st.unlockStreak = 0;
                st.lockStreak = std::min(st.lockStreak + 1, 10);
                if (st.smoothedLocked || st.lockStreak >= 3)
                {
                    st.smoothedLocked = true;
                    st.lockedCursorHandle = ciOk ? ci.hCursor : nullptr;
                    st.lastLockReason = rawReason;
                }
            }
            else if (st.smoothedLocked)
            {
                st.lockStreak = 0;
                const bool explicitOpaqueCursorReveal =
                    ciShowing && !cursorTransparent && (ci.hCursor != st.lockedCursorHandle || st.lockedCursorHandle == nullptr);
                const int neededTicks = explicitOpaqueCursorReveal ? 2 : 6;
                if (++st.unlockStreak >= neededTicks)
                {
                    st.smoothedLocked = false;
                    st.unlockStreak = 0;
                    st.lockedCursorHandle = nullptr;
                    st.lastLockReason = "none";
                }
            }
            else
            {
                st.lockStreak = 0;
                st.lastLockReason = "none";
            }

            outSnap.locked3D = st.smoothedLocked;
            outSnap.lockReason = st.lastLockReason;
            // On MttVDD virtual displays / HDR / MPO overlays, DWM software-composites the pointer directly
            // into the captured desktop frame and reports DXGI PointerPosition.Visible == FALSE while
            // GetCursorInfo still reports an opaque visible cursor. In that case the cursor is ALREADY
            // baked into the video stream — instruct the client to hide both its local OS cursor and its
            // XAML overlay so there is never a double-cursor or fast-movement ghost trail!
            const bool dwmBakedCursor =
                !outSnap.locked3D &&
                dxgiSeen && dxgiAgeMs <= 4000ULL && !dxgiVisible &&
                ciShowing && !cursorTransparent && cursorOnTargetDisplay;
            if (dwmBakedCursor)
            {
                outSnap.useVideoCursor = true;
                outSnap.visible = false;
            }
            else
            {
                outSnap.useVideoCursor = false;
                outSnap.visible = !outSnap.locked3D && ciShowing && !cursorTransparent && curW > 0 && curH > 0;
            }
            if (outSnap.visible)
            {
                outSnap.width = curW;
                outSnap.height = curH;
                outSnap.hotX = curHotX;
                outSnap.hotY = curHotY;
                outSnap.nativeWidth = curNatW;
                outSnap.nativeHeight = curNatH;
                outSnap.shapeHash = curHash;
                if (curHash != lastSentShapeHash && !st.lastCursorBgra.empty())
                {
                    outSnap.hasImage = true;
                    outSnap.bgraPixels = st.lastCursorBgra;
                }
            }
        }

        return true;
    }

    bool HostSystemAgent::IsSmartFullscreenOrCursorLocked(RECT targetDisplayRect)
    {
        auto& st = GetSmartCursorDetectorState();
        const uint64_t nowMs = NowMillis();
        {
            std::lock_guard<std::mutex> lock(st.mutex);
            if (st.lastEvalMs != 0 && nowMs >= st.lastEvalMs && (nowMs - st.lastEvalMs) <= 80ULL)
            {
                return st.smoothedLocked;
            }
        }
        HostCursorSnapshot snap;
        CaptureHostCursorSnapshot(targetDisplayRect, 0, snap);
        return snap.locked3D;
    }

    bool HostSystemAgent::EnsureSoftwareSasPolicyEnabled()
    {
        HKEY hKey = nullptr;
        if (RegCreateKeyExW(HKEY_LOCAL_MACHINE, kSasPolicySubkey, 0, nullptr, 0, KEY_READ | KEY_WRITE, nullptr, &hKey,
                            nullptr) != ERROR_SUCCESS)
        {
            return false;
        }

        DWORD val = 0;
        DWORD sz = sizeof(val);
        DWORD type = 0;
        if (RegQueryValueExW(hKey, kSasPolicyValue, nullptr, &type, reinterpret_cast<LPBYTE>(&val), &sz) ==
            ERROR_SUCCESS &&
            type == REG_DWORD)
        {
            if (!m_ModifiedSasReg)
            {
                m_HadOrigSasVal = true;
                m_OrigSasVal = val;
            }
        }
        else
        {
            if (!m_ModifiedSasReg)
            {
                m_HadOrigSasVal = false;
                m_OrigSasVal = 0;
            }
        }

        DWORD desired = val | 3;
        LSTATUS st = RegSetValueExW(hKey, kSasPolicyValue, 0, REG_DWORD, reinterpret_cast<const BYTE*>(&desired),
                                    sizeof(desired));
        RegCloseKey(hKey);
        if (st == ERROR_SUCCESS)
        {
            m_ModifiedSasReg = true;
            return true;
        }
        return false;
    }

    void HostSystemAgent::RestoreSoftwareSasPolicy()
    {
        if (!m_ModifiedSasReg) return;
        HKEY hKey = nullptr;
        if (RegOpenKeyExW(HKEY_LOCAL_MACHINE, kSasPolicySubkey, 0, KEY_WRITE, &hKey) == ERROR_SUCCESS)
        {
            if (m_HadOrigSasVal)
            {
                RegSetValueExW(hKey, kSasPolicyValue, 0, REG_DWORD, reinterpret_cast<const BYTE*>(&m_OrigSasVal),
                               sizeof(m_OrigSasVal));
            }
            else
            {
                RegDeleteValueW(hKey, kSasPolicyValue);
            }
            RegCloseKey(hKey);
        }
        m_ModifiedSasReg = false;
    }

    bool HostSystemAgent::InvokeSasViaLocalSystemHelper()
    {
        HANDLE hPipe = CreateFileW(kSysPipeName, GENERIC_READ | GENERIC_WRITE, 0, nullptr, OPEN_EXISTING, 0, nullptr);
        if (hPipe != INVALID_HANDLE_VALUE)
        {
            const char cmd[] = "SAS";
            DWORD written = 0;
            BOOL ok = WriteFile(hPipe, cmd, 3, &written, nullptr);
            char reply[32]{};
            DWORD rd = 0;
            if (ok) ReadFile(hPipe, reply, sizeof(reply) - 1, &rd, nullptr);
            CloseHandle(hPipe);
            return ok && strncmp(reply, "OK", 2) == 0;
        }

        if (!DriverSetupHelper::IsProcessElevated()) return false;

        wchar_t exePath[MAX_PATH]{};
        GetModuleFileNameW(nullptr, exePath, MAX_PATH);
        std::wstring binCmd = std::wstring(L"\"") + exePath + L"\" --sas-once";

        SC_HANDLE scm = OpenSCManagerW(nullptr, nullptr, SC_MANAGER_CREATE_SERVICE);
        if (!scm) return false;

        SC_HANDLE svc = OpenServiceW(scm, kOneShotSvcName, SERVICE_ALL_ACCESS);
        if (!svc)
        {
            svc = CreateServiceW(
                scm, kOneShotSvcName, L"Osmium One-Shot SAS Helper",
                SERVICE_ALL_ACCESS, SERVICE_WIN32_OWN_PROCESS, SERVICE_DEMAND_START,
                SERVICE_ERROR_IGNORE, binCmd.c_str(), nullptr, nullptr, nullptr, nullptr, nullptr);
        }
        bool started = false;
        if (svc)
        {
            if (StartServiceW(svc, 0, nullptr) || GetLastError() == ERROR_SERVICE_ALREADY_RUNNING)
            {
                started = true;
                Sleep(450);
            }
            DeleteService(svc);
            CloseServiceHandle(svc);
        }
        CloseServiceHandle(scm);
        return started;
    }

    bool HostSystemAgent::SendCtrlAltDel()
    {
        EnsureSoftwareSasPolicyEnabled();

        if (DriverSetupHelper::IsRunningAsSystem())
        {
            auto fn = ResolveSendSas();
            if (fn)
            {
                fn(FALSE);
                OSM_LOG_INFO("Sent SAS (Ctrl+Alt+Del) natively via LocalSystem");
                return true;
            }
        }

        if (InvokeSasViaLocalSystemHelper())
        {
            OSM_LOG_INFO("Sent SAS (Ctrl+Alt+Del) via LocalSystem helper");
            return true;
        }

        if (auto fn = ResolveSendSas())
        {
            fn(TRUE);
            OSM_LOG_INFO("Triggered SendSAS(TRUE) fallback");
            return true;
        }
        return false;
    }

    bool HostSystemAgent::OpenTaskManager()
    {
        wchar_t sysDir[MAX_PATH]{};
        GetSystemDirectoryW(sysDir, MAX_PATH);
        std::wstring taskMgrPath = std::wstring(sysDir) + L"\\taskmgr.exe";

        if (DriverSetupHelper::IsRunningAsSystem())
        {
            DWORD sid = WTSGetActiveConsoleSessionId();
            HANDLE userToken = nullptr;
            if (WTSQueryUserToken(sid, &userToken))
            {
                LPVOID env = nullptr;
                CreateEnvironmentBlock(&env, userToken, FALSE);

                STARTUPINFOW si{};
                si.cb = sizeof(si);
                wchar_t desk[] = L"winsta0\\default";
                si.lpDesktop = desk;
                PROCESS_INFORMATION pi{};
                BOOL ok = CreateProcessAsUserW(
                    userToken, taskMgrPath.c_str(), nullptr, nullptr, nullptr, FALSE,
                    CREATE_UNICODE_ENVIRONMENT, env, sysDir, &si, &pi);
                if (ok)
                {
                    CloseHandle(pi.hThread);
                    CloseHandle(pi.hProcess);
                }
                if (env) DestroyEnvironmentBlock(env);
                CloseHandle(userToken);
                if (ok) return true;
            }
        }

        SHELLEXECUTEINFOW sei{};
        sei.cbSize = sizeof(sei);
        sei.lpVerb = L"open";
        sei.lpFile = taskMgrPath.c_str();
        sei.nShow = SW_SHOWNORMAL;
        if (ShellExecuteExW(&sei))
        {
            return true;
        }

        SyncThreadDesktopToInput();
        SendKeyVk(VK_LCONTROL, true);
        SendKeyVk(VK_LSHIFT, true);
        SendKeyVk(VK_ESCAPE, true);
        SendKeyVk(VK_ESCAPE, false);
        SendKeyVk(VK_LSHIFT, false);
        SendKeyVk(VK_LCONTROL, false);
        return true;
    }

    void HostSystemAgent::ResetOnDisconnect()
    {
        RestoreSoftwareSasPolicy();
    }

    namespace
    {
        SERVICE_STATUS_HANDLE g_SvcStatusHandle = nullptr;
        HANDLE g_SvcStopEvent = nullptr;
        HANDLE g_SvcSessionKickEvent = nullptr;

        void ReportSvcStatus(DWORD state, DWORD exitCode = NO_ERROR, DWORD waitHint = 0,
                             bool acceptSessionChange = false)
        {
            if (!g_SvcStatusHandle) return;
            SERVICE_STATUS st{};
            st.dwServiceType = SERVICE_WIN32_OWN_PROCESS;
            st.dwCurrentState = state;
            st.dwWin32ExitCode = exitCode;
            st.dwWaitHint = waitHint;
            st.dwControlsAccepted = (state == SERVICE_RUNNING)
                                        ? (SERVICE_ACCEPT_STOP | SERVICE_ACCEPT_SHUTDOWN |
                                            (acceptSessionChange ? SERVICE_ACCEPT_SESSIONCHANGE : 0))
                                        : 0;
            SetServiceStatus(g_SvcStatusHandle, &st);
        }

        class SessionAgentSupervisor
        {
        public:
            SessionAgentSupervisor()
            {
                m_Job = CreateJobObjectW(nullptr, nullptr);
                if (m_Job)
                {
                    JOBOBJECT_EXTENDED_LIMIT_INFORMATION jeli{};
                    jeli.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
                    SetInformationJobObject(m_Job, JobObjectExtendedLimitInformation, &jeli, sizeof(jeli));
                }
            }

            ~SessionAgentSupervisor()
            {
                StopAll();
                if (m_Job)
                {
                    CloseHandle(m_Job);
                    m_Job = nullptr;
                }
            }

            bool EnsureAgentForSession(DWORD sessionId)
            {
                if (sessionId == 0 || sessionId == 0xFFFFFFFF)
                {
                    return false;
                }

                std::lock_guard<std::mutex> lock(m_Mutex);
                auto it = m_Agents.find(sessionId);
                if (it != m_Agents.end())
                {
                    if (it->second.hProcess && WaitForSingleObject(it->second.hProcess, 0) == WAIT_TIMEOUT)
                    {
                        return true;
                    }
                    if (it->second.hProcess) CloseHandle(it->second.hProcess);
                    if (it->second.hStopEvent) CloseHandle(it->second.hStopEvent);
                    m_Agents.erase(it);
                }

                std::wstring stopName = GetInputAgentStopEventName(sessionId);
                PSECURITY_DESCRIPTOR pSd = CreateSystemOnlySecurityDescriptor();
                SECURITY_ATTRIBUTES sa{};
                sa.nLength = sizeof(sa);
                sa.lpSecurityDescriptor = pSd;
                HANDLE hStop = CreateEventW(pSd ? &sa : nullptr, TRUE, FALSE, stopName.c_str());
                if (pSd) LocalFree(pSd);
                if (hStop)
                {
                    // Ensure any leftover instance from a previous service run isn't kept signaled.
                    ResetEvent(hStop);
                }

                EnableProcessPrivilege(SE_TCB_NAME);
                EnableProcessPrivilege(SE_ASSIGNPRIMARYTOKEN_NAME);
                EnableProcessPrivilege(SE_INCREASE_QUOTA_NAME);

                HANDLE selfToken = nullptr;
                if (!OpenProcessToken(
                    GetCurrentProcess(),
                    TOKEN_DUPLICATE | TOKEN_ASSIGN_PRIMARY | TOKEN_QUERY | TOKEN_ADJUST_DEFAULT |
                    TOKEN_ADJUST_SESSIONID,
                    &selfToken))
                {
                    OSM_LOG_ERROR("OsmiumSvc OpenProcessToken failed (err=%lu)", GetLastError());
                    if (hStop) CloseHandle(hStop);
                    return false;
                }

                HANDLE dupToken = nullptr;
                BOOL dupOk = DuplicateTokenEx(
                    selfToken,
                    MAXIMUM_ALLOWED,
                    nullptr,
                    SecurityIdentification,
                    TokenPrimary,
                    &dupToken);
                CloseHandle(selfToken);
                if (!dupOk || !dupToken)
                {
                    OSM_LOG_ERROR("OsmiumSvc DuplicateTokenEx failed (err=%lu)", GetLastError());
                    if (hStop) CloseHandle(hStop);
                    return false;
                }

                if (!SetTokenInformation(dupToken, TokenSessionId, &sessionId, sizeof(sessionId)))
                {
                    OSM_LOG_ERROR("OsmiumSvc SetTokenInformation(Session=%lu) failed (err=%lu)",
                                  sessionId, GetLastError());
                    CloseHandle(dupToken);
                    if (hStop) CloseHandle(hStop);
                    return false;
                }

                // Grant TokenUIAccess=1 so the SYSTEM input agent bypasses UIPI on UAC (consent.exe)
                // and other High/System UIAccess windows on the Winlogon secure desktop!
                DWORD uiAccess = 1;
                const BOOL uiAccessSet = SetTokenInformation(dupToken, TokenUIAccess, &uiAccess, sizeof(uiAccess));
                if (!uiAccessSet)
                {
                    OSM_LOG_WARN("OsmiumSvc SetTokenInformation(TokenUIAccess=1) failed (err=%lu)", GetLastError());
                }

                std::wstring exePath = GetCurrentExePath();
                std::wstring exeDir = GetParentDir(exePath);
                std::wstring cmdLine = L"\"" + exePath + L"\" --input-agent";
                std::vector<wchar_t> cmdBuf(cmdLine.begin(), cmdLine.end());
                cmdBuf.push_back(L'\0');

                STARTUPINFOW si{};
                si.cb = sizeof(si);
                wchar_t desktop[] = L"winsta0\\default";
                si.lpDesktop = desktop;

                PROCESS_INFORMATION pi{};
                BOOL created = CreateProcessAsUserW(
                    dupToken,
                    exePath.c_str(),
                    cmdBuf.data(),
                    nullptr,
                    nullptr,
                    FALSE,
                    CREATE_NO_WINDOW | NORMAL_PRIORITY_CLASS,
                    nullptr,
                    exeDir.empty() ? nullptr : exeDir.c_str(),
                    &si,
                    &pi);
                DWORD createErr = created ? 0 : GetLastError();
                if (!created && uiAccessSet)
                {
                    OSM_LOG_WARN("OsmiumSvc CreateProcessAsUserW with UIAccess=1 failed (err=%lu), retrying with UIAccess=0",
                                 createErr);
                    DWORD zeroUi = 0;
                    SetTokenInformation(dupToken, TokenUIAccess, &zeroUi, sizeof(zeroUi));
                    created = CreateProcessAsUserW(
                        dupToken,
                        exePath.c_str(),
                        cmdBuf.data(),
                        nullptr,
                        nullptr,
                        FALSE,
                        CREATE_NO_WINDOW | NORMAL_PRIORITY_CLASS,
                        nullptr,
                        exeDir.empty() ? nullptr : exeDir.c_str(),
                        &si,
                        &pi);
                    createErr = created ? 0 : GetLastError();
                }
                CloseHandle(dupToken);

                if (!created)
                {
                    OSM_LOG_WARN("OsmiumSvc CreateProcessAsUserW(--input-agent, session=%lu) failed (err=%lu)",
                                 sessionId, createErr);
                    if (hStop) CloseHandle(hStop);
                    return false;
                }

                if (m_Job)
                {
                    AssignProcessToJobObject(m_Job, pi.hProcess);
                }
                CloseHandle(pi.hThread);

                AgentEntry entry{};
                entry.hProcess = pi.hProcess;
                entry.hStopEvent = hStop;
                m_Agents[sessionId] = entry;

                OSM_LOG_INFO("OsmiumSvc launched SYSTEM input agent pid=%lu in session=%lu",
                             pi.dwProcessId, sessionId);
                return true;
            }

            bool WaitPipeReady(DWORD sessionId, DWORD timeoutMs)
            {
                std::wstring pipeName = HostSystemAgent::GetInputAgentPipeName(sessionId);
                const uint64_t deadline = NowMillis() + timeoutMs;
                while (NowMillis() <= deadline)
                {
                    if (WaitNamedPipeW(pipeName.c_str(), 100))
                    {
                        return true;
                    }
                    DWORD err = GetLastError();
                    if (err == ERROR_SEM_TIMEOUT)
                    {
                        return true;
                    }
                    Sleep(50);
                }
                return false;
            }

            void StopAll()
            {
                std::vector<HANDLE> procs;
                {
                    std::lock_guard<std::mutex> lock(m_Mutex);
                    for (auto& kv : m_Agents)
                    {
                        if (kv.second.hStopEvent) SetEvent(kv.second.hStopEvent);
                        if (kv.second.hProcess) procs.push_back(kv.second.hProcess);
                    }
                }

                if (!procs.empty())
                {
                    DWORD count = static_cast<DWORD>(std::min<size_t>(procs.size(), MAXIMUM_WAIT_OBJECTS));
                    WaitForMultipleObjects(count, procs.data(), TRUE, 2000);
                }

                std::lock_guard<std::mutex> lock(m_Mutex);
                for (auto& kv : m_Agents)
                {
                    if (kv.second.hProcess)
                    {
                        if (WaitForSingleObject(kv.second.hProcess, 0) == WAIT_TIMEOUT)
                        {
                            TerminateProcess(kv.second.hProcess, 0);
                        }
                        CloseHandle(kv.second.hProcess);
                    }
                    if (kv.second.hStopEvent)
                    {
                        CloseHandle(kv.second.hStopEvent);
                    }
                }
                m_Agents.clear();
            }

        private:
            struct AgentEntry
            {
                HANDLE hProcess = nullptr;
                HANDLE hStopEvent = nullptr;
            };

            HANDLE m_Job = nullptr;
            std::mutex m_Mutex;
            std::unordered_map<DWORD, AgentEntry> m_Agents;
        };

        VOID WINAPI OneShotSasCtrlHandler(DWORD ctrl)
        {
            if (ctrl == SERVICE_CONTROL_STOP || ctrl == SERVICE_CONTROL_SHUTDOWN)
            {
                ReportSvcStatus(SERVICE_STOPPED);
            }
        }

        VOID WINAPI OneShotSasServiceMain(DWORD, LPWSTR*)
        {
            g_SvcStatusHandle = RegisterServiceCtrlHandlerW(kOneShotSvcName, OneShotSasCtrlHandler);
            ReportSvcStatus(SERVICE_RUNNING);

            EnsureSoftwareSasPolicyForService();
            if (auto fn = ResolveSendSas())
            {
                fn(FALSE);
            }

            ReportSvcStatus(SERVICE_STOPPED);
        }

        DWORD WINAPI SystemSvcCtrlHandlerEx(DWORD ctrl, DWORD eventType, LPVOID, LPVOID)
        {
            if (ctrl == SERVICE_CONTROL_STOP || ctrl == SERVICE_CONTROL_SHUTDOWN)
            {
                ReportSvcStatus(SERVICE_STOP_PENDING, NO_ERROR, 3000);
                if (g_SvcStopEvent) SetEvent(g_SvcStopEvent);
                return NO_ERROR;
            }
            if (ctrl == SERVICE_CONTROL_SESSIONCHANGE)
            {
                if (eventType == WTS_CONSOLE_CONNECT ||
                    eventType == WTS_REMOTE_CONNECT ||
                    eventType == WTS_SESSION_LOGON ||
                    eventType == WTS_SESSION_UNLOCK)
                {
                    if (g_SvcSessionKickEvent) SetEvent(g_SvcSessionKickEvent);
                }
                return NO_ERROR;
            }
            if (ctrl == SERVICE_CONTROL_INTERROGATE)
            {
                return NO_ERROR;
            }
            return ERROR_CALL_NOT_IMPLEMENTED;
        }

        class VddLeaseManager
        {
        public:
            VddLeaseManager()
            {
                m_ChangedEvent = CreateEventW(nullptr, FALSE, FALSE, nullptr);
            }

            ~VddLeaseManager()
            {
                std::lock_guard<std::mutex> lock(m_Mutex);
                for (auto& kv : m_Leases)
                {
                    if (kv.second.hProc) CloseHandle(kv.second.hProc);
                }
                m_Leases.clear();
                if (m_ChangedEvent)
                {
                    CloseHandle(m_ChangedEvent);
                    m_ChangedEvent = nullptr;
                }
            }

            HANDLE ChangedEvent() const { return m_ChangedEvent; }

            void AcquireLease(DWORD pid, DWORD sessionId)
            {
                if (pid == 0) return;
                std::lock_guard<std::mutex> lock(m_Mutex);
                auto it = m_Leases.find(pid);
                if (it != m_Leases.end())
                {
                    if (sessionId != 0) it->second.sessionId = sessionId;
                    return;
                }
                HANDLE hProc = OpenProcess(SYNCHRONIZE, FALSE, pid);
                if (!hProc)
                {
                    OSM_LOG_WARN("OsmiumSvc VddLeaseManager OpenProcess(pid=%lu) failed (err=%lu)", pid, GetLastError());
                    return;
                }
                m_Leases[pid] = LeaseEntry{hProc, sessionId};
                if (m_ChangedEvent) SetEvent(m_ChangedEvent);
                OSM_LOG_INFO("OsmiumSvc acquired VDD watchdog lease for pid=%lu (session=%lu, total=%zu)",
                             pid, sessionId, m_Leases.size());
            }

            void ReleaseLease(DWORD pid)
            {
                std::lock_guard<std::mutex> lock(m_Mutex);
                auto it = m_Leases.find(pid);
                if (it != m_Leases.end())
                {
                    if (it->second.hProc) CloseHandle(it->second.hProc);
                    m_Leases.erase(it);
                    if (m_ChangedEvent) SetEvent(m_ChangedEvent);
                    OSM_LOG_INFO("OsmiumSvc released VDD watchdog lease for pid=%lu (remaining=%zu)",
                                 pid, m_Leases.size());
                }
            }

            bool PruneDeadLeases(std::vector<DWORD>& outDeadPids, DWORD& outLastSessionId)
            {
                outDeadPids.clear();
                outLastSessionId = 0;
                std::lock_guard<std::mutex> lock(m_Mutex);
                for (auto it = m_Leases.begin(); it != m_Leases.end();)
                {
                    if (!it->second.hProc || WaitForSingleObject(it->second.hProc, 0) == WAIT_OBJECT_0)
                    {
                        outDeadPids.push_back(it->first);
                        if (it->second.sessionId != 0) outLastSessionId = it->second.sessionId;
                        if (it->second.hProc) CloseHandle(it->second.hProc);
                        it = m_Leases.erase(it);
                    }
                    else
                    {
                        ++it;
                    }
                }
                return m_Leases.empty();
            }

            bool HasAnyLiveLease()
            {
                std::vector<DWORD> dead;
                DWORD lastSid = 0;
                return !PruneDeadLeases(dead, lastSid);
            }

            void FillWaitHandles(HANDLE stopEvent, std::vector<HANDLE>& outHandles)
            {
                outHandles.clear();
                if (stopEvent) outHandles.push_back(stopEvent);
                if (m_ChangedEvent) outHandles.push_back(m_ChangedEvent);
                std::lock_guard<std::mutex> lock(m_Mutex);
                for (const auto& kv : m_Leases)
                {
                    if (kv.second.hProc && outHandles.size() < MAXIMUM_WAIT_OBJECTS)
                    {
                        outHandles.push_back(kv.second.hProc);
                    }
                }
            }

        private:
            struct LeaseEntry
            {
                HANDLE hProc = nullptr;
                DWORD sessionId = 0;
            };

            std::mutex m_Mutex;
            std::unordered_map<DWORD, LeaseEntry> m_Leases;
            HANDLE m_ChangedEvent = nullptr;
        };

        void EnsureVddDirectoryAcl()
        {
            static std::once_flag s_VddAclOnce;
            std::call_once(s_VddAclOnce, []()
            {
                // Ensure WUDFHost (NT AUTHORITY\LOCAL SERVICE) can always read C:\ProgramData\Osmium\vdd\vdd_settings.xml
                // and both user-mode Osmium.exe and SYSTEM agents can read/write active_topology_snapshot.json.
                wchar_t commonAppData[MAX_PATH]{};
                if (SUCCEEDED(SHGetFolderPathW(nullptr, CSIDL_COMMON_APPDATA, nullptr, 0, commonAppData)) &&
                    commonAppData[0] != L'\0')
                {
                    std::wstring vddDir = std::wstring(commonAppData) + L"\\Osmium\\vdd";
                    CreateDirectoryW((std::wstring(commonAppData) + L"\\Osmium").c_str(), nullptr);
                    CreateDirectoryW(vddDir.c_str(), nullptr);
                    PSECURITY_DESCRIPTOR pVddSd = nullptr;
                    if (ConvertStringSecurityDescriptorToSecurityDescriptorW(
                            L"D:(A;OICI;GA;;;SY)(A;OICI;GA;;;BA)(A;OICI;GA;;;LS)(A;OICI;GRGWSDWD;;;AU)(A;OICI;GR;;;BU)(A;OICI;GR;;;WD)",
                            SDDL_REVISION_1, &pVddSd, nullptr))
                    {
                        PACL pDacl = nullptr;
                        BOOL daclPresent = FALSE, daclDefaulted = FALSE;
                        if (GetSecurityDescriptorDacl(pVddSd, &daclPresent, &pDacl, &daclDefaulted) &&
                            daclPresent && pDacl)
                        {
                            SetNamedSecurityInfoW(
                                const_cast<LPWSTR>(vddDir.c_str()),
                                SE_FILE_OBJECT,
                                DACL_SECURITY_INFORMATION | PROTECTED_DACL_SECURITY_INFORMATION,
                                nullptr, nullptr, pDacl, nullptr);
                        }
                        LocalFree(pVddSd);
                    }
                }
            });
        }

        bool TriggerSessionDisplayRestore(SessionAgentSupervisor& supervisor, DWORD sessionId)
        {
            DWORD targetSid = (sessionId != 0 && sessionId != 0xFFFFFFFF) ? sessionId : WTSGetActiveConsoleSessionId();
            if (targetSid == 0 || targetSid == 0xFFFFFFFF) return false;
            if (!supervisor.EnsureAgentForSession(targetSid)) return false;
            if (!supervisor.WaitPipeReady(targetSid, 2000)) return false;

            std::wstring pipeName = HostSystemAgent::GetInputAgentPipeName(targetSid);
            HANDLE hPipe = CreateFileW(pipeName.c_str(), GENERIC_READ | GENERIC_WRITE, 0, nullptr,
                                       OPEN_EXISTING, 0, nullptr);
            if (hPipe == INVALID_HANDLE_VALUE && GetLastError() == ERROR_PIPE_BUSY)
            {
                if (WaitNamedPipeW(pipeName.c_str(), 1500))
                {
                    hPipe = CreateFileW(pipeName.c_str(), GENERIC_READ | GENERIC_WRITE, 0, nullptr,
                                        OPEN_EXISTING, 0, nullptr);
                }
            }
            if (hPipe == INVALID_HANDLE_VALUE) return false;

            DWORD mode = PIPE_READMODE_MESSAGE;
            SetNamedPipeHandleState(hPipe, &mode, nullptr, nullptr);

            AgentInputMsgHeader hdr{};
            hdr.magic = kAgentInputMagic;
            hdr.op = static_cast<uint8_t>(AgentInputOp::RestoreDisplayTopology);
            hdr.payloadLen = 0;

            DWORD written = 0;
            BOOL ok = WriteFile(hPipe, &hdr, sizeof(hdr), &written, nullptr);
            char reply[16]{};
            DWORD rd = 0;
            if (ok)
            {
                ok = ReadFile(hPipe, reply, sizeof(reply) - 1, &rd, nullptr);
            }
            CloseHandle(hPipe);
            return ok && rd >= 2 && strncmp(reply, "OK", 2) == 0;
        }

        VOID WINAPI SystemSvcMain(DWORD, LPWSTR*)
        {
            g_SvcStatusHandle = RegisterServiceCtrlHandlerExW(kServiceName, SystemSvcCtrlHandlerEx, nullptr);
            g_SvcStopEvent = CreateEventW(nullptr, TRUE, FALSE, nullptr);
            g_SvcSessionKickEvent = CreateEventW(nullptr, FALSE, TRUE, nullptr);
            ReportSvcStatus(SERVICE_RUNNING, NO_ERROR, 0, true);

            SessionAgentSupervisor supervisor;
            VddLeaseManager vddLeases;
            std::mutex vddPnpMutex;
            VddLeaseManager helloFaceLeases;
            std::mutex helloFaceMutex;

            auto restoreIdleHelloFaceLocked = [&](const char* reason)
            {
                std::lock_guard<std::mutex> hfLock(helloFaceMutex);
                if (helloFaceLeases.HasAnyLiveLease()) return;
                const HostSystemAgent::HelloFaceRegistryPaths paths{};
                if (HostSystemAgent::IsHelloFaceOverrideActiveInRoot(HKEY_LOCAL_MACHINE, paths))
                {
                    const bool ok = HostSystemAgent::RestoreHelloFaceOverrideFromRoot(HKEY_LOCAL_MACHINE, paths);
                    OSM_LOG_INFO("OsmiumSvc (%s): restored Windows Hello Face credential providers (ok=%d)",
                                 reason, ok ? 1 : 0);
                }
            };

            auto disableIdleMttVddLocked = [&](const char* reason)
            {
                std::lock_guard<std::mutex> pnpLock(vddPnpMutex);
                if (vddLeases.HasAnyLiveLease()) return;
                bool running = false;
                if (DriverSetupHelper::IsDeviceInstalled(L"Root\\MttVDD", &running, &DriverSetupHelper::kDisplayClassGuid) && running)
                {
                    bool disOk = DriverSetupHelper::SetDeviceEnabled(L"Root\\MttVDD", false, &DriverSetupHelper::kDisplayClassGuid);
                    OSM_LOG_WARN("OsmiumSvc (%s): physically unplugged idle Root\\MttVDD (ok=%d)",
                                 reason, disOk ? 1 : 0);
                }
            };

            std::thread monitorThread([&]()
            {
                HANDLE waitHandles[2] = {g_SvcStopEvent, g_SvcSessionKickEvent};
                while (WaitForSingleObject(g_SvcStopEvent, 0) == WAIT_TIMEOUT)
                {
                    DWORD activeSid = WTSGetActiveConsoleSessionId();
                    if (activeSid != 0 && activeSid != 0xFFFFFFFF)
                    {
                        supervisor.EnsureAgentForSession(activeSid);
                        // If no Osmium.exe holds a VDD lease and an interrupted recovery journal remains
                        // (e.g. force-kill happened while PC was locked or before login), complete recovery now.
                        if (!vddLeases.HasAnyLiveLease() && VirtualDisplayManager::HasRecoveryJournal())
                        {
                            disableIdleMttVddLocked("journal-recovery");
                            Sleep(250);
                            TriggerSessionDisplayRestore(supervisor, activeSid);
                        }
                    }
                    DWORD w = WaitForMultipleObjects(2, waitHandles, FALSE, 1500);
                    if (w == WAIT_OBJECT_0)
                    {
                        break;
                    }
                }
            });

            std::thread vddWatchdogThread([&]()
            {
                // Startup / reboot hygiene: never allow an orphaned Root\MttVDD to linger plugged in
                // when OsmiumSvc starts with zero active host leases.
                if (WaitForSingleObject(g_SvcStopEvent, 400) == WAIT_TIMEOUT)
                {
                    disableIdleMttVddLocked("service-startup");
                    if (!vddLeases.HasAnyLiveLease() && VirtualDisplayManager::HasRecoveryJournal())
                    {
                        Sleep(300);
                        TriggerSessionDisplayRestore(supervisor, WTSGetActiveConsoleSessionId());
                    }
                }

                std::vector<HANDLE> waitHandles;
                while (WaitForSingleObject(g_SvcStopEvent, 0) == WAIT_TIMEOUT)
                {
                    vddLeases.FillWaitHandles(g_SvcStopEvent, waitHandles);
                    DWORD w = WaitForMultipleObjects(
                        static_cast<DWORD>(waitHandles.size()),
                        waitHandles.data(),
                        FALSE,
                        INFINITE);
                    if (w == WAIT_OBJECT_0 || w == WAIT_FAILED)
                    {
                        break;
                    }

                    std::vector<DWORD> deadPids;
                    DWORD lastSid = 0;
                    const bool nowEmpty = vddLeases.PruneDeadLeases(deadPids, lastSid);
                    if (!deadPids.empty() && nowEmpty)
                    {
                        OSM_LOG_WARN("OsmiumSvc detected unexpected exit/force-kill of VDD lease holder (pid=%lu); unplugging Root\\MttVDD",
                                     deadPids.front());
                        disableIdleMttVddLocked("lease-holder-exited");
                        Sleep(350);
                        TriggerSessionDisplayRestore(supervisor, lastSid);
                    }
                }
            });

            std::thread helloFaceWatchdogThread([&]()
            {
                // Startup / reboot / crash hygiene: immediately restore Windows Hello Face if an
                // interrupted remote session left the journal active with zero live host leases.
                if (WaitForSingleObject(g_SvcStopEvent, 250) == WAIT_TIMEOUT)
                {
                    restoreIdleHelloFaceLocked("service-startup");
                }

                std::vector<HANDLE> waitHandles;
                while (WaitForSingleObject(g_SvcStopEvent, 0) == WAIT_TIMEOUT)
                {
                    helloFaceLeases.FillWaitHandles(g_SvcStopEvent, waitHandles);
                    DWORD w = WaitForMultipleObjects(
                        static_cast<DWORD>(waitHandles.size()),
                        waitHandles.data(),
                        FALSE,
                        INFINITE);
                    if (w == WAIT_OBJECT_0 || w == WAIT_FAILED)
                    {
                        break;
                    }

                    std::vector<DWORD> deadPids;
                    DWORD lastSid = 0;
                    const bool nowEmpty = helloFaceLeases.PruneDeadLeases(deadPids, lastSid);
                    if (!deadPids.empty() && nowEmpty)
                    {
                        OSM_LOG_WARN("OsmiumSvc detected exit of HelloFace lease holder (pid=%lu); restoring Windows Hello Face",
                                     deadPids.front());
                        restoreIdleHelloFaceLocked("lease-holder-exited");
                    }
                }
            });

            PSECURITY_DESCRIPTOR pSd = CreatePipeSecurityDescriptor();
            SECURITY_ATTRIBUTES sa{};
            sa.nLength = sizeof(sa);
            sa.lpSecurityDescriptor = pSd;

            std::atomic<int> activePipeWorkers{0};

            auto handlePipeClient = [&](HANDLE pipe)
            {
                DWORD clientSid = 0;
                DWORD clientPid = 0;
                if (!IsAuthorizedPipeClient(pipe, &clientSid, &clientPid))
                {
                    OSM_LOG_WARN("OsmiumSvc rejected unauthorized client on control pipe (pid=%lu)", clientPid);
                    DisconnectNamedPipe(pipe);
                    CloseHandle(pipe);
                    return;
                }

                char buf[512]{};
                DWORD rd = 0;
                if (ReadPipeWithStop(pipe, buf, sizeof(buf) - 1, &rd, g_SvcStopEvent, 2000) && rd > 0)
                {
                    std::string cmd(buf, rd);
                    bool ok = false;
                    if (cmd == "PING")
                    {
                        ok = true;
                    }
                    else if (cmd == "SAS")
                    {
                        EnsureSoftwareSasPolicyForService();
                        if (auto fn = ResolveSendSas())
                        {
                            fn(FALSE);
                            ok = true;
                        }
                    }
                    else if (cmd == "ENSURE_INPUT_AGENT")
                    {
                        DWORD targetSid = (clientSid != 0) ? clientSid : WTSGetActiveConsoleSessionId();
                        if (targetSid != 0 && targetSid != 0xFFFFFFFF && supervisor.EnsureAgentForSession(targetSid))
                        {
                            ok = supervisor.WaitPipeReady(targetSid, 2000);
                        }
                    }
                    else if (cmd == "ENABLE_VDD")
                    {
                        EnsureVddDirectoryAcl();
                        std::lock_guard<std::mutex> pnpLock(vddPnpMutex);
                        vddLeases.AcquireLease(clientPid, clientSid);
                        bool wasRunning = false;
                        bool nowRunning = false;
                        uint32_t devStatus = 0, devProblem = 0;
                        if (DriverSetupHelper::GetDeviceStatus(
                                L"Root\\MttVDD", &wasRunning, &devStatus, &devProblem,
                                &DriverSetupHelper::kDisplayClassGuid))
                        {
                            if (wasRunning)
                            {
                                nowRunning = true;
                                ok = true;
                            }
                            else
                            {
                                bool enOk = DriverSetupHelper::SetDeviceEnabled(
                                    L"Root\\MttVDD", true, &DriverSetupHelper::kDisplayClassGuid);
                                DriverSetupHelper::GetDeviceStatus(
                                    L"Root\\MttVDD", &nowRunning, &devStatus, &devProblem,
                                    &DriverSetupHelper::kDisplayClassGuid);
                                ok = enOk && nowRunning;
                            }
                        }
                        OSM_LOG_INFO("OsmiumSvc ENABLE_VDD completed (pid=%lu, wasRunning=%d, nowRunning=%d, status=0x%08X, problem=%u, ok=%d)",
                                     clientPid, wasRunning ? 1 : 0, nowRunning ? 1 : 0, devStatus, devProblem, ok ? 1 : 0);
                    }
                    else if (cmd == "DISABLE_VDD")
                    {
                        std::lock_guard<std::mutex> pnpLock(vddPnpMutex);
                        vddLeases.ReleaseLease(clientPid);
                        if (!vddLeases.HasAnyLiveLease())
                        {
                            bool running = false;
                            if (DriverSetupHelper::IsDeviceInstalled(
                                    L"Root\\MttVDD", &running, &DriverSetupHelper::kDisplayClassGuid) && running)
                            {
                                ok = DriverSetupHelper::SetDeviceEnabled(
                                    L"Root\\MttVDD", false, &DriverSetupHelper::kDisplayClassGuid);
                            }
                            else
                            {
                                ok = true;
                            }
                        }
                        else
                        {
                            ok = true;
                        }
                        OSM_LOG_INFO("OsmiumSvc DISABLE_VDD completed (pid=%lu, ok=%d)",
                                     clientPid, ok ? 1 : 0);
                    }
                    else if (cmd == "RESTART_VDD")
                    {
                        EnsureVddDirectoryAcl();
                        std::lock_guard<std::mutex> pnpLock(vddPnpMutex);
                        vddLeases.AcquireLease(clientPid, clientSid);

                        // Clean PnP disable+enable of Root\MttVDD reloads vdd_settings.xml and recovers from any
                        // prior UMDF offline state WITHOUT calling MttVDD's crashing RELOAD_DRIVER pipe handler.
                        bool disOk = DriverSetupHelper::SetDeviceEnabled(
                            L"Root\\MttVDD", false, &DriverSetupHelper::kDisplayClassGuid);
                        for (int w = 0; w < 16; ++w)
                        {
                            bool stillRunning = false;
                            DriverSetupHelper::GetDeviceStatus(
                                L"Root\\MttVDD", &stillRunning, nullptr, nullptr,
                                &DriverSetupHelper::kDisplayClassGuid);
                            if (!stillRunning) break;
                            Sleep(25);
                        }
                        Sleep(30);
                        bool enOk = DriverSetupHelper::SetDeviceEnabled(
                            L"Root\\MttVDD", true, &DriverSetupHelper::kDisplayClassGuid);
                        bool nowRunning = false;
                        uint32_t devStatus = 0, devProblem = 0;
                        DriverSetupHelper::GetDeviceStatus(
                            L"Root\\MttVDD", &nowRunning, &devStatus, &devProblem,
                            &DriverSetupHelper::kDisplayClassGuid);
                        ok = enOk && nowRunning;
                        OSM_LOG_INFO("OsmiumSvc RESTART_VDD completed (pid=%lu, disable=%d, enable=%d, nowRunning=%d, status=0x%08X, problem=%u)",
                                     clientPid, disOk ? 1 : 0, enOk ? 1 : 0, nowRunning ? 1 : 0, devStatus, devProblem);
                    }
                    else if (cmd == "ENSURE_WEBCLIENT")
                    {
                        // Raise WebClient file size limit to 4GB (default 50MB blocks large files on remote USB drives)
                        HKEY hWcKey = nullptr;
                        if (RegOpenKeyExW(HKEY_LOCAL_MACHINE,
                                          L"SYSTEM\\CurrentControlSet\\Services\\WebClient\\Parameters",
                                          0, KEY_QUERY_VALUE | KEY_SET_VALUE, &hWcKey) == ERROR_SUCCESS)
                        {
                            DWORD curLimit = 0, cb = sizeof(curLimit), type = 0;
                            if (RegQueryValueExW(hWcKey, L"FileSizeLimitInBytes", nullptr, &type,
                                                 reinterpret_cast<BYTE*>(&curLimit), &cb) != ERROR_SUCCESS ||
                                type != REG_DWORD || curLimit < 0x80000000u)
                            {
                                DWORD maxLimit = 0xFFFFFFFFu;
                                RegSetValueExW(hWcKey, L"FileSizeLimitInBytes", 0, REG_DWORD,
                                               reinterpret_cast<const BYTE*>(&maxLimit), sizeof(maxLimit));
                            }
                            RegCloseKey(hWcKey);
                        }

                        SC_HANDLE scm = OpenSCManagerW(nullptr, nullptr, SC_MANAGER_CONNECT);
                        if (scm)
                        {
                            SC_HANDLE wcSvc = OpenServiceW(
                                scm, L"WebClient", SERVICE_QUERY_STATUS | SERVICE_QUERY_CONFIG | SERVICE_CHANGE_CONFIG | SERVICE_START);
                            if (wcSvc)
                            {
                                DWORD needed = 0;
                                QueryServiceConfigW(wcSvc, nullptr, 0, &needed);
                                if (needed > 0)
                                {
                                    std::vector<uint8_t> cfgBuf(needed);
                                    auto* cfg = reinterpret_cast<QUERY_SERVICE_CONFIGW*>(cfgBuf.data());
                                    if (QueryServiceConfigW(wcSvc, cfg, needed, &needed) &&
                                        cfg->dwStartType == SERVICE_DISABLED)
                                    {
                                        ChangeServiceConfigW(wcSvc, SERVICE_NO_CHANGE, SERVICE_DEMAND_START,
                                                             SERVICE_NO_CHANGE, nullptr, nullptr, nullptr,
                                                             nullptr, nullptr, nullptr, nullptr);
                                    }
                                }

                                SERVICE_STATUS_PROCESS ssp{};
                                DWORD cbNeeded = 0;
                                if (QueryServiceStatusEx(wcSvc, SC_STATUS_PROCESS_INFO,
                                                         reinterpret_cast<LPBYTE>(&ssp), sizeof(ssp), &cbNeeded))
                                {
                                    if (ssp.dwCurrentState == SERVICE_RUNNING)
                                    {
                                        ok = true;
                                    }
                                    else
                                    {
                                        if (ssp.dwCurrentState == SERVICE_STOPPED)
                                        {
                                            StartServiceW(wcSvc, 0, nullptr);
                                        }
                                        const uint64_t dl = NowMillis() + 5000ULL;
                                        while (NowMillis() < dl)
                                        {
                                            Sleep(120);
                                            if (QueryServiceStatusEx(wcSvc, SC_STATUS_PROCESS_INFO,
                                                                     reinterpret_cast<LPBYTE>(&ssp), sizeof(ssp), &cbNeeded) &&
                                                ssp.dwCurrentState == SERVICE_RUNNING)
                                            {
                                                ok = true;
                                                break;
                                            }
                                        }
                                    }
                                }
                                CloseServiceHandle(wcSvc);
                            }
                            CloseServiceHandle(scm);
                        }
                        OSM_LOG_INFO("OsmiumSvc ENSURE_WEBCLIENT completed (ok=%d)", ok ? 1 : 0);
                    }
                    else if (cmd == "ENABLE_HELLO_PIN_OVERRIDE")
                    {
                        std::lock_guard<std::mutex> hfLock(helloFaceMutex);
                        const HostSystemAgent::HelloFaceRegistryPaths paths{};
                        ok = HostSystemAgent::ApplyHelloFaceOverrideToRoot(HKEY_LOCAL_MACHINE, paths);
                        if (ok)
                        {
                            helloFaceLeases.AcquireLease(clientPid, clientSid);
                        }
                        OSM_LOG_INFO("OsmiumSvc ENABLE_HELLO_PIN_OVERRIDE completed (pid=%lu, ok=%d)",
                                     clientPid, ok ? 1 : 0);
                    }
                    else if (cmd == "DISABLE_HELLO_PIN_OVERRIDE")
                    {
                        std::lock_guard<std::mutex> hfLock(helloFaceMutex);
                        helloFaceLeases.ReleaseLease(clientPid);
                        if (!helloFaceLeases.HasAnyLiveLease())
                        {
                            const HostSystemAgent::HelloFaceRegistryPaths paths{};
                            ok = HostSystemAgent::RestoreHelloFaceOverrideFromRoot(HKEY_LOCAL_MACHINE, paths);
                        }
                        else
                        {
                            ok = true;
                        }
                        OSM_LOG_INFO("OsmiumSvc DISABLE_HELLO_PIN_OVERRIDE completed (pid=%lu, ok=%d)",
                                     clientPid, ok ? 1 : 0);
                    }
                    SecureZeroMemory(cmd.data(), cmd.size());
                    const char* rep = ok ? "OK" : "ERR";
                    WritePipeWithTimeout(pipe, rep, static_cast<DWORD>(strlen(rep)), 2000);
                }

                DisconnectNamedPipe(pipe);
                CloseHandle(pipe);
            };

            while (WaitForSingleObject(g_SvcStopEvent, 0) == WAIT_TIMEOUT)
            {
                HANDLE pipe = CreateNamedPipeW(
                    kSysPipeName,
                    PIPE_ACCESS_DUPLEX | FILE_FLAG_OVERLAPPED,
                    PIPE_TYPE_MESSAGE | PIPE_READMODE_MESSAGE | PIPE_WAIT,
                    8, 1024, 1024, 0, pSd ? &sa : nullptr);
                if (pipe == INVALID_HANDLE_VALUE)
                {
                    if (WaitForSingleObject(g_SvcStopEvent, 250) == WAIT_OBJECT_0) break;
                    continue;
                }

                if (!WaitConnectNamedPipe(pipe, g_SvcStopEvent))
                {
                    CloseHandle(pipe);
                    if (WaitForSingleObject(g_SvcStopEvent, 0) == WAIT_OBJECT_0) break;
                    continue;
                }

                // Dispatch each pipe client concurrently so slow commands (ENSURE_INPUT_AGENT up to 2s,
                // ENSURE_WEBCLIENT up to 5s) never head-of-line block ENABLE_VDD / RESTART_VDD!
                activePipeWorkers.fetch_add(1, std::memory_order_acq_rel);
                std::thread([&handlePipeClient, &activePipeWorkers, pipe]()
                {
                    handlePipeClient(pipe);
                    activePipeWorkers.fetch_sub(1, std::memory_order_acq_rel);
                }).detach();
            }

            // Wait for any in-flight pipe worker threads before destroying supervisor/vddLeases/vddPnpMutex.
            const uint64_t drainDeadline = NowMillis() + 4000ULL;
            while (activePipeWorkers.load(std::memory_order_acquire) > 0 && NowMillis() < drainDeadline)
            {
                Sleep(10);
            }

            if (helloFaceWatchdogThread.joinable())
            {
                helloFaceWatchdogThread.join();
            }
            if (vddWatchdogThread.joinable())
            {
                vddWatchdogThread.join();
            }
            if (monitorThread.joinable())
            {
                monitorThread.join();
            }
            {
                // Service stopping / system shutting down: always restore Windows Hello Face cleanly.
                std::lock_guard<std::mutex> hfLock(helloFaceMutex);
                const HostSystemAgent::HelloFaceRegistryPaths paths{};
                if (HostSystemAgent::IsHelloFaceOverrideActiveInRoot(HKEY_LOCAL_MACHINE, paths))
                {
                    HostSystemAgent::RestoreHelloFaceOverrideFromRoot(HKEY_LOCAL_MACHINE, paths);
                }
            }
            {
                // Service stopping/system shutting down: ensure Root\MttVDD is parked disabled.
                std::lock_guard<std::mutex> pnpLock(vddPnpMutex);
                bool running = false;
                if (DriverSetupHelper::IsDeviceInstalled(
                        L"Root\\MttVDD", &running, &DriverSetupHelper::kDisplayClassGuid) && running)
                {
                    DriverSetupHelper::SetDeviceEnabled(
                        L"Root\\MttVDD", false, &DriverSetupHelper::kDisplayClassGuid);
                }
            }
            supervisor.StopAll();

            if (pSd) LocalFree(pSd);
            if (g_SvcSessionKickEvent)
            {
                CloseHandle(g_SvcSessionKickEvent);
                g_SvcSessionKickEvent = nullptr;
            }
            if (g_SvcStopEvent)
            {
                CloseHandle(g_SvcStopEvent);
                g_SvcStopEvent = nullptr;
            }
            ReportSvcStatus(SERVICE_STOPPED);
        }

        struct InputAgentWorker
        {
            std::thread th;
            std::atomic<bool> done{false};
        };

        void ServeInputAgentClient(HANDLE pipe, HANDLE stopEvent, std::atomic<bool>* doneFlag)
        {
            // Dedicated non-COM thread with no windows/hooks so SetThreadDesktop can freely switch
            // between Default and Winlogon (UAC / Lock Screen) desktops.
            HostInputInjector injector(/*allowAgentForwarding=*/false);
            std::vector<uint8_t> msgBuf(sizeof(AgentInputMsgHeader) + 65536);

            while (WaitForSingleObject(stopEvent, 0) == WAIT_TIMEOUT)
            {
                DWORD bytesRead = 0;
                if (!ReadPipeWithStop(pipe, msgBuf.data(), static_cast<DWORD>(msgBuf.size()), &bytesRead, stopEvent))
                {
                    break;
                }
                if (bytesRead < sizeof(AgentInputMsgHeader))
                {
                    continue;
                }

                const auto* hdr = reinterpret_cast<const AgentInputMsgHeader*>(msgBuf.data());
                if (hdr->magic != kAgentInputMagic ||
                    hdr->payloadLen > 65536 ||
                    bytesRead != sizeof(AgentInputMsgHeader) + hdr->payloadLen)
                {
                    continue;
                }

                const uint8_t* payload = msgBuf.data() + sizeof(AgentInputMsgHeader);
                switch (static_cast<AgentInputOp>(hdr->op))
                {
                case AgentInputOp::Ping:
                    WritePipeWithTimeout(pipe, "OK", 2, 1000);
                    break;
                case AgentInputOp::SetDisplayRect:
                    if (hdr->payloadLen == sizeof(RECT))
                    {
                        RECT rect{};
                        memcpy(&rect, payload, sizeof(RECT));
                        injector.SetTargetDisplayRect(rect);
                    }
                    break;
                case AgentInputOp::InjectPacket:
                    if (hdr->payloadLen >= sizeof(proto::AppPacketHeader))
                    {
                        injector.InjectPacket(payload, hdr->payloadLen);
                    }
                    break;
                case AgentInputOp::ReleaseAllInputs:
                    injector.ReleaseAllInputs();
                    break;
                case AgentInputOp::SetConfineRelative:
                    if (hdr->payloadLen == sizeof(uint8_t))
                    {
                        injector.SetConfineRelativeToTargetRect(payload[0] != 0);
                    }
                    break;
                case AgentInputOp::RestoreDisplayTopology:
                    {
                        HostSystemAgent::SyncThreadDesktopToInput(nullptr, true);
                        bool restored = VirtualDisplayManager::RestoreFromJournalInSession();
                        const char* rep = restored ? "OK" : "ERR";
                        WritePipeWithTimeout(pipe, rep, static_cast<DWORD>(strlen(rep)), 2000);
                    }
                    break;
                default:
                    break;
                }
            }

            injector.ReleaseAllInputs();
            DisconnectNamedPipe(pipe);
            CloseHandle(pipe);
            if (doneFlag) doneFlag->store(true);
        }
    }

    std::wstring HostSystemAgent::GetInputAgentPipeName(DWORD sessionId)
    {
        return L"\\\\.\\pipe\\OsmiumInputAgentPipe_" + std::to_wstring(sessionId);
    }

    bool HostSystemAgent::RequestServiceEnsureInputAgent(DWORD timeoutMs)
    {
        HANDLE hPipe = CreateFileW(kSysPipeName, GENERIC_READ | GENERIC_WRITE, 0, nullptr, OPEN_EXISTING, 0, nullptr);
        if (hPipe == INVALID_HANDLE_VALUE && GetLastError() == ERROR_PIPE_BUSY)
        {
            if (WaitNamedPipeW(kSysPipeName, timeoutMs))
            {
                hPipe = CreateFileW(kSysPipeName, GENERIC_READ | GENERIC_WRITE, 0, nullptr, OPEN_EXISTING, 0, nullptr);
            }
        }
        if (hPipe == INVALID_HANDLE_VALUE)
        {
            return false;
        }

        DWORD mode = PIPE_READMODE_MESSAGE;
        SetNamedPipeHandleState(hPipe, &mode, nullptr, nullptr);

        static constexpr char kCmd[] = "ENSURE_INPUT_AGENT";
        DWORD written = 0;
        BOOL ok = WriteFile(hPipe, kCmd, static_cast<DWORD>(sizeof(kCmd) - 1), &written, nullptr);
        char reply[32]{};
        DWORD rd = 0;
        if (ok)
        {
            ok = ReadFile(hPipe, reply, sizeof(reply) - 1, &rd, nullptr);
        }
        CloseHandle(hPipe);
        return ok && rd >= 2 && strncmp(reply, "OK", 2) == 0;
    }

    bool HostSystemAgent::RequestServiceRestartVirtualDisplay(DWORD timeoutMs)
    {
        HANDLE hPipe = CreateFileW(kSysPipeName, GENERIC_READ | GENERIC_WRITE, 0, nullptr, OPEN_EXISTING, 0, nullptr);
        if (hPipe == INVALID_HANDLE_VALUE && GetLastError() == ERROR_PIPE_BUSY)
        {
            if (WaitNamedPipeW(kSysPipeName, std::min<DWORD>(timeoutMs, 2000)))
            {
                hPipe = CreateFileW(kSysPipeName, GENERIC_READ | GENERIC_WRITE, 0, nullptr, OPEN_EXISTING, 0, nullptr);
            }
        }
        if (hPipe == INVALID_HANDLE_VALUE)
        {
            return false;
        }

        const char cmd[] = "RESTART_VDD";
        DWORD written = 0;
        BOOL ok = WriteFile(hPipe, cmd, static_cast<DWORD>(sizeof(cmd) - 1), &written, nullptr);
        char reply[32]{};
        DWORD rd = 0;
        if (ok)
        {
            ReadFile(hPipe, reply, sizeof(reply) - 1, &rd, nullptr);
        }
        CloseHandle(hPipe);
        return ok && rd >= 2 && strncmp(reply, "OK", 2) == 0;
    }

    bool HostSystemAgent::EnsureWebClientServiceRunning(DWORD timeoutMs)
    {
        // 1. Fast check: is WebClient already running?
        SC_HANDLE scm = OpenSCManagerW(nullptr, nullptr, SC_MANAGER_CONNECT);
        if (scm)
        {
            SC_HANDLE svc = OpenServiceW(scm, L"WebClient", SERVICE_QUERY_STATUS);
            if (svc)
            {
                SERVICE_STATUS_PROCESS ssp{};
                DWORD cb = 0;
                const bool running =
                    QueryServiceStatusEx(svc, SC_STATUS_PROCESS_INFO, reinterpret_cast<LPBYTE>(&ssp), sizeof(ssp), &cb) &&
                    ssp.dwCurrentState == SERVICE_RUNNING;
                CloseServiceHandle(svc);
                if (running)
                {
                    CloseServiceHandle(scm);
                    return true;
                }
            }
            CloseServiceHandle(scm);
        }

        // 2. Ask OsmiumSvc (SYSTEM) to enable & start WebClient cleanly with zero UAC prompt
        HANDLE hPipe = CreateFileW(kSysPipeName, GENERIC_READ | GENERIC_WRITE, 0, nullptr, OPEN_EXISTING, 0, nullptr);
        if (hPipe == INVALID_HANDLE_VALUE && GetLastError() == ERROR_PIPE_BUSY)
        {
            if (WaitNamedPipeW(kSysPipeName, std::min<DWORD>(timeoutMs, 2000)))
            {
                hPipe = CreateFileW(kSysPipeName, GENERIC_READ | GENERIC_WRITE, 0, nullptr, OPEN_EXISTING, 0, nullptr);
            }
        }
        if (hPipe != INVALID_HANDLE_VALUE)
        {
            const char cmd[] = "ENSURE_WEBCLIENT";
            DWORD written = 0;
            BOOL ok = WriteFile(hPipe, cmd, static_cast<DWORD>(sizeof(cmd) - 1), &written, nullptr);
            char reply[32]{};
            DWORD rd = 0;
            if (ok)
            {
                ReadFile(hPipe, reply, sizeof(reply) - 1, &rd, nullptr);
            }
            CloseHandle(hPipe);
            if (ok && rd >= 2 && strncmp(reply, "OK", 2) == 0)
            {
                return true;
            }
        }

        // 3. Direct SCM start fallback (succeeds if current process is elevated)
        scm = OpenSCManagerW(nullptr, nullptr, SC_MANAGER_CONNECT);
        if (!scm) return false;
        bool started = false;
        SC_HANDLE svc = OpenServiceW(scm, L"WebClient", SERVICE_QUERY_STATUS | SERVICE_START);
        if (svc)
        {
            StartServiceW(svc, 0, nullptr);
            const uint64_t dl = NowMillis() + static_cast<uint64_t>(std::max<DWORD>(1000, timeoutMs));
            while (NowMillis() < dl)
            {
                SERVICE_STATUS_PROCESS ssp{};
                DWORD cb = 0;
                if (QueryServiceStatusEx(svc, SC_STATUS_PROCESS_INFO, reinterpret_cast<LPBYTE>(&ssp), sizeof(ssp), &cb) &&
                    ssp.dwCurrentState == SERVICE_RUNNING)
                {
                    started = true;
                    break;
                }
                Sleep(120);
            }
            CloseServiceHandle(svc);
        }
        CloseServiceHandle(scm);
        return started;
    }

    int HostSystemAgent::RunInputAgentMain()
    {
        SetPerMonitorV2DpiAwareness();

        DWORD mySid = 0;
        if (!ProcessIdToSessionId(GetCurrentProcessId(), &mySid))
        {
            return static_cast<int>(GetLastError());
        }

        PSECURITY_DESCRIPTOR pStopSd = CreateSystemOnlySecurityDescriptor();
        SECURITY_ATTRIBUTES stopSa{};
        stopSa.nLength = sizeof(stopSa);
        stopSa.lpSecurityDescriptor = pStopSd;
        std::wstring stopName = GetInputAgentStopEventName(mySid);
        HANDLE stopEvent = CreateEventW(pStopSd ? &stopSa : nullptr, TRUE, FALSE, stopName.c_str());
        if (pStopSd) LocalFree(pStopSd);
        if (!stopEvent)
        {
            return static_cast<int>(GetLastError());
        }

        PSECURITY_DESCRIPTOR pPipeSd = CreatePipeSecurityDescriptor();
        SECURITY_ATTRIBUTES pipeSa{};
        pipeSa.nLength = sizeof(pipeSa);
        pipeSa.lpSecurityDescriptor = pPipeSd;

        std::wstring pipeName = GetInputAgentPipeName(mySid);
        std::vector<std::unique_ptr<InputAgentWorker>> workers;

        auto pruneFinishedWorkers = [&]()
        {
            for (auto it = workers.begin(); it != workers.end();)
            {
                if ((*it)->done.load())
                {
                    if ((*it)->th.joinable()) (*it)->th.join();
                    it = workers.erase(it);
                }
                else
                {
                    ++it;
                }
            }
        };

        OSM_LOG_INFO("Osmium SYSTEM input agent listening on session=%lu", mySid);

        // Capture runs on its own thread so secure-desktop GDI work never delays pipe workers.
        std::thread secureCaptureThread([stopEvent]()
        {
            SecureDesktopCapturePublisher publisher;
            publisher.Run(stopEvent);
        });

        while (WaitForSingleObject(stopEvent, 0) == WAIT_TIMEOUT)
        {
            pruneFinishedWorkers();

            HANDLE pipe = CreateNamedPipeW(
                pipeName.c_str(),
                PIPE_ACCESS_DUPLEX | FILE_FLAG_OVERLAPPED,
                PIPE_TYPE_MESSAGE | PIPE_READMODE_MESSAGE | PIPE_WAIT,
                PIPE_UNLIMITED_INSTANCES,
                65536,
                65536,
                0,
                pPipeSd ? &pipeSa : nullptr);
            if (pipe == INVALID_HANDLE_VALUE)
            {
                if (WaitForSingleObject(stopEvent, 250) == WAIT_OBJECT_0) break;
                continue;
            }

            if (!WaitConnectNamedPipe(pipe, stopEvent))
            {
                CloseHandle(pipe);
                if (WaitForSingleObject(stopEvent, 0) == WAIT_OBJECT_0) break;
                continue;
            }

            DWORD clientSid = 0;
            DWORD clientPid = 0;
            if (!IsAuthorizedPipeClient(pipe, &clientSid, &clientPid) || clientSid != mySid)
            {
                OSM_LOG_WARN("Input agent rejected unauthorized client (pid=%lu, clientSid=%lu, mySid=%lu)",
                             clientPid, clientSid, mySid);
                DisconnectNamedPipe(pipe);
                CloseHandle(pipe);
                continue;
            }

            auto worker = std::make_unique<InputAgentWorker>();
            auto* donePtr = &worker->done;
            worker->th = std::thread([pipe, stopEvent, donePtr]()
            {
                ServeInputAgentClient(pipe, stopEvent, donePtr);
            });
            workers.push_back(std::move(worker));
        }

        if (secureCaptureThread.joinable()) secureCaptureThread.join();

        for (auto& w : workers)
        {
            if (w->th.joinable()) w->th.join();
        }
        workers.clear();

        if (pPipeSd) LocalFree(pPipeSd);
        CloseHandle(stopEvent);
        return 0;
    }

    bool HostSystemAgent::InstallSystemService()
    {
        if (!DriverSetupHelper::IsProcessElevated())
        {
            return RunElevatedSelfArg(L"--install-service", 30000);
        }

        std::wstring exePath = GetCurrentExePath();
        if (exePath.empty()) return false;
        std::wstring binCmd = L"\"" + exePath + L"\" --service";

        SC_HANDLE scm = OpenSCManagerW(nullptr, nullptr, SC_MANAGER_ALL_ACCESS);
        if (!scm)
        {
            OSM_LOG_ERROR("InstallSystemService OpenSCManagerW failed (err=%lu)", GetLastError());
            return false;
        }

        SC_HANDLE svc = OpenServiceW(scm, kServiceName, SERVICE_ALL_ACCESS);
        if (svc)
        {
            SERVICE_STATUS st{};
            if (QueryServiceStatus(svc, &st) && st.dwCurrentState != SERVICE_STOPPED)
            {
                ControlService(svc, SERVICE_CONTROL_STOP, &st);
                const uint64_t deadline = NowMillis() + 8000;
                while (NowMillis() < deadline)
                {
                    if (!QueryServiceStatus(svc, &st) || st.dwCurrentState == SERVICE_STOPPED) break;
                    Sleep(150);
                }
            }

            if (!ChangeServiceConfigW(
                svc,
                SERVICE_WIN32_OWN_PROCESS,
                SERVICE_AUTO_START,
                SERVICE_ERROR_NORMAL,
                binCmd.c_str(),
                nullptr,
                nullptr,
                nullptr,
                L"LocalSystem",
                nullptr,
                kServiceDisplayName))
            {
                OSM_LOG_ERROR("InstallSystemService ChangeServiceConfigW failed (err=%lu)", GetLastError());
                CloseServiceHandle(svc);
                CloseServiceHandle(scm);
                return false;
            }
        }
        else
        {
            svc = CreateServiceW(
                scm,
                kServiceName,
                kServiceDisplayName,
                SERVICE_ALL_ACCESS,
                SERVICE_WIN32_OWN_PROCESS,
                SERVICE_AUTO_START,
                SERVICE_ERROR_NORMAL,
                binCmd.c_str(),
                nullptr,
                nullptr,
                nullptr,
                nullptr,
                nullptr);
            if (!svc)
            {
                OSM_LOG_ERROR("InstallSystemService CreateServiceW failed (err=%lu)", GetLastError());
                CloseServiceHandle(scm);
                return false;
            }
        }

        SERVICE_DESCRIPTIONW desc{};
        desc.lpDescription = const_cast<LPWSTR>(kServiceDescription);
        ChangeServiceConfig2W(svc, SERVICE_CONFIG_DESCRIPTION, &desc);

        SC_ACTION actions[3] = {
            {SC_ACTION_RESTART, 2000},
            {SC_ACTION_RESTART, 2000},
            {SC_ACTION_RESTART, 5000}
        };
        SERVICE_FAILURE_ACTIONSW fa{};
        fa.dwResetPeriod = 60;
        fa.cActions = 3;
        fa.lpsaActions = actions;
        ChangeServiceConfig2W(svc, SERVICE_CONFIG_FAILURE_ACTIONS, &fa);

        bool started = StartServiceW(svc, 0, nullptr) != FALSE || GetLastError() == ERROR_SERVICE_ALREADY_RUNNING;
        bool running = false;
        if (started)
        {
            const uint64_t deadline = NowMillis() + 10000;
            while (NowMillis() < deadline)
            {
                SERVICE_STATUS st{};
                if (QueryServiceStatus(svc, &st))
                {
                    if (st.dwCurrentState == SERVICE_RUNNING)
                    {
                        running = true;
                        break;
                    }
                    if (st.dwCurrentState == SERVICE_STOPPED)
                    {
                        break;
                    }
                }
                Sleep(150);
            }
        }
        else
        {
            OSM_LOG_ERROR("InstallSystemService StartServiceW failed (err=%lu)", GetLastError());
        }

        CloseServiceHandle(svc);
        CloseServiceHandle(scm);
        return running;
    }

    bool HostSystemAgent::UninstallSystemService()
    {
        if (!DriverSetupHelper::IsProcessElevated())
        {
            return RunElevatedSelfArg(L"--uninstall-service", 30000);
        }

        SC_HANDLE scm = OpenSCManagerW(nullptr, nullptr, SC_MANAGER_CONNECT);
        if (!scm) return false;

        SC_HANDLE svc = OpenServiceW(scm, kServiceName, SERVICE_STOP | SERVICE_QUERY_STATUS | DELETE);
        if (!svc)
        {
            DWORD err = GetLastError();
            CloseServiceHandle(scm);
            return err == ERROR_SERVICE_DOES_NOT_EXIST;
        }

        SERVICE_STATUS st{};
        if (QueryServiceStatus(svc, &st) && st.dwCurrentState != SERVICE_STOPPED)
        {
            ControlService(svc, SERVICE_CONTROL_STOP, &st);
            const uint64_t deadline = NowMillis() + 8000;
            while (NowMillis() < deadline)
            {
                if (!QueryServiceStatus(svc, &st) || st.dwCurrentState == SERVICE_STOPPED) break;
                Sleep(150);
            }
        }

        BOOL delOk = DeleteService(svc);
        DWORD delErr = delOk ? 0 : GetLastError();
        CloseServiceHandle(svc);
        CloseServiceHandle(scm);
        return delOk != FALSE || delErr == ERROR_SERVICE_MARKED_FOR_DELETE;
    }

    bool HostSystemAgent::IsSystemServiceRunning()
    {
        SC_HANDLE scm = OpenSCManagerW(nullptr, nullptr, SC_MANAGER_CONNECT);
        if (!scm) return false;

        bool canQueryConfig = true;
        SC_HANDLE svc = OpenServiceW(scm, kServiceName, SERVICE_QUERY_STATUS | SERVICE_QUERY_CONFIG);
        if (!svc)
        {
            canQueryConfig = false;
            svc = OpenServiceW(scm, kServiceName, SERVICE_QUERY_STATUS);
        }
        if (!svc)
        {
            CloseServiceHandle(scm);
            return false;
        }

        SERVICE_STATUS st{};
        bool running = QueryServiceStatus(svc, &st) && st.dwCurrentState == SERVICE_RUNNING;
        if (running && canQueryConfig)
        {
            DWORD needed = 0;
            QueryServiceConfigW(svc, nullptr, 0, &needed);
            if (needed > 0)
            {
                std::vector<uint8_t> buf(needed);
                auto* cfg = reinterpret_cast<QUERY_SERVICE_CONFIGW*>(buf.data());
                if (QueryServiceConfigW(svc, cfg, needed, &needed) && cfg->lpBinaryPathName)
                {
                    std::wstring svcExe = ExtractExePathFromServiceBinPath(cfg->lpBinaryPathName);
                    std::wstring myExe = GetCurrentExePath();
                    if (!svcExe.empty() && !myExe.empty() && !AreSameFile(svcExe, myExe))
                    {
                        running = false;
                    }
                }
            }
        }

        CloseServiceHandle(svc);
        CloseServiceHandle(scm);
        return running;
    }

    int HostSystemAgent::RunOneShotSasServiceMain()
    {
        SERVICE_TABLE_ENTRYW tbl[] = {
            {const_cast<LPWSTR>(kOneShotSvcName), OneShotSasServiceMain},
            {nullptr, nullptr}
        };
        return StartServiceCtrlDispatcherW(tbl) ? 0 : static_cast<int>(GetLastError());
    }

    HostSystemAgent::HostImeState HostSystemAgent::QueryForegroundImeState()
    {
        const bool capsLock = (GetKeyState(VK_CAPITAL) & 0x0001) != 0;
        HWND fg = GetForegroundWindow();
        if (!fg)
        {
            return ClassifyImeState(0x0409, false, 0, capsLock, false, false);
        }

        DWORD fgPid = 0;
        DWORD fgTid = GetWindowThreadProcessId(fg, &fgPid);
        HWND focusHwnd = fg;
        if (fgTid != 0)
        {
            GUITHREADINFO gti{};
            gti.cbSize = sizeof(gti);
            if (GetGUIThreadInfo(fgTid, &gti))
            {
                if (gti.hwndFocus)
                {
                    focusHwnd = gti.hwndFocus;
                    DWORD focusTid = GetWindowThreadProcessId(focusHwnd, nullptr);
                    if (focusTid != 0) fgTid = focusTid;
                }
                else if (gti.hwndActive)
                {
                    focusHwnd = gti.hwndActive;
                }
            }
        }

        HKL hkl = GetKeyboardLayout(fgTid);
        const uint16_t langId = static_cast<uint16_t>(reinterpret_cast<uintptr_t>(hkl) & 0xFFFFU);

        bool imeOpen = false;
        uint32_t convMode = 0;
        bool immQueryOk = false;
        bool convQueryOk = false;

        HWND imeWnd = ImmGetDefaultIMEWnd(focusHwnd);
        if (!imeWnd && focusHwnd != fg)
        {
            imeWnd = ImmGetDefaultIMEWnd(fg);
        }
        if (imeWnd)
        {
            constexpr WPARAM kImcGetConversionMode = 0x0001;
            constexpr WPARAM kImcGetOpenStatus = 0x0005;
            DWORD_PTR openRes = 0;
            if (SendMessageTimeoutW(
                    imeWnd, WM_IME_CONTROL, kImcGetOpenStatus, 0,
                    SMTO_ABORTIFHUNG | SMTO_BLOCK, 15, &openRes) != 0)
            {
                immQueryOk = true;
                imeOpen = (openRes != 0);
            }
            DWORD_PTR convRes = 0;
            if (SendMessageTimeoutW(
                    imeWnd, WM_IME_CONTROL, kImcGetConversionMode, 0,
                    SMTO_ABORTIFHUNG | SMTO_BLOCK, 15, &convRes) != 0)
            {
                immQueryOk = true;
                convQueryOk = true;
                convMode = static_cast<uint32_t>(convRes);
            }
        }

        return ClassifyImeState(langId, imeOpen, convMode, capsLock, immQueryOk, convQueryOk);
    }

    int HostSystemAgent::RunSystemServiceMain()
    {
        SERVICE_TABLE_ENTRYW tbl[] = {
            {const_cast<LPWSTR>(kServiceName), SystemSvcMain},
            {nullptr, nullptr}
        };
        return StartServiceCtrlDispatcherW(tbl) ? 0 : static_cast<int>(GetLastError());
    }
}
