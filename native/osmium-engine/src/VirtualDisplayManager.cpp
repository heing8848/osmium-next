#include "VirtualDisplayManager.h"
#include "DriverSetupHelper.h"
#include "../../drivers/osmium_idd/OsmiumIddIoctl.h"

#include <setupapi.h>
#include <cfgmgr32.h>
#include <shlobj.h>
#include <sddl.h>
#include <aclapi.h>
#include <dxgi.h>
#include <wrl/client.h>
#include <algorithm>
#include <climits>
#include <cstring>
#include <fstream>
#include <numeric>
#include <queue>
#include <regex>
#include <set>
#include <sstream>
#include <unordered_map>

#pragma comment(lib, "setupapi.lib")
#pragma comment(lib, "cfgmgr32.lib")
#pragma comment(lib, "user32.lib")
#pragma comment(lib, "shell32.lib")
#pragma comment(lib, "advapi32.lib")
#pragma comment(lib, "dxgi.lib")

namespace osmium
{
    namespace
    {
        constexpr int32_t kDpiScaleSteps[] = {100, 125, 150, 175, 200, 225, 250, 300, 350, 400, 450, 500};
        constexpr int kDpiScaleStepCount = static_cast<int>(sizeof(kDpiScaleSteps) / sizeof(kDpiScaleSteps[0]));

        // Windows 10/11 undocumented DisplayConfig per-source DPI packet layout (used by Settings app)
        struct DisplayConfigSourceDpiScaleGet
        {
            DISPLAYCONFIG_DEVICE_INFO_HEADER header;
            int32_t minScaleRel;
            int32_t curScaleRel;
            int32_t maxScaleRel;
        };

        struct DisplayConfigSourceDpiScaleSet
        {
            DISPLAYCONFIG_DEVICE_INFO_HEADER header;
            int32_t scaleRel;
        };

        const wchar_t* const kCompatibleVddHwIds[] = {
            OSMIUM_IDD_HARDWARE_ID,
            L"ROOT\\IddSampleDriver",
            L"ROOT\\MttVDD",
            L"MttVDD",
            L"VirtualDisplayDriver"
        };

        std::string WideToUtf8(const std::wstring& w)
        {
            if (w.empty()) return {};
            int len = WideCharToMultiByte(CP_UTF8, 0, w.c_str(), static_cast<int>(w.size()), nullptr, 0, nullptr, nullptr);
            if (len <= 0) return {};
            std::string out(static_cast<size_t>(len), '\0');
            WideCharToMultiByte(CP_UTF8, 0, w.c_str(), static_cast<int>(w.size()), out.data(), len, nullptr, nullptr);
            return out;
        }

        std::wstring Utf8ToWide(const std::string& s)
        {
            if (s.empty()) return {};
            int len = MultiByteToWideChar(CP_UTF8, 0, s.c_str(), static_cast<int>(s.size()), nullptr, 0);
            if (len <= 0) return {};
            std::wstring out(static_cast<size_t>(len), L'\0');
            MultiByteToWideChar(CP_UTF8, 0, s.c_str(), static_cast<int>(s.size()), out.data(), len);
            return out;
        }

        std::string EscapeJsonStr(const std::string& s)
        {
            std::string out;
            out.reserve(s.size() + 8);
            for (char c : s)
            {
                if (c == '\\') out += "\\\\";
                else if (c == '"') out += "\\\"";
                else if (c == '\n') out += "\\n";
                else if (c == '\r') out += "\\r";
                else out.push_back(c);
            }
            return out;
        }

        std::string UnescapeJsonStr(const std::string& s)
        {
            std::string out;
            out.reserve(s.size());
            for (size_t i = 0; i < s.size(); ++i)
            {
                if (s[i] == '\\' && i + 1 < s.size())
                {
                    ++i;
                    if (s[i] == 'n') out.push_back('\n');
                    else if (s[i] == 'r') out.push_back('\r');
                    else out.push_back(s[i]);
                }
                else
                {
                    out.push_back(s[i]);
                }
            }
            return out;
        }

        bool ContainsInsensitiveW(const std::wstring& hay, const wchar_t* needleLower)
        {
            std::wstring low = hay;
            for (wchar_t& ch : low)
            {
                if (ch >= L'A' && ch <= L'Z') ch = static_cast<wchar_t>(ch - L'A' + L'a');
            }
            return low.find(needleLower) != std::wstring::npos;
        }

        bool IsVirtualDisplayAdapterString(const std::wstring& devIdOrString)
        {
            // Strictly match Osmium-managed virtual display adapters (Osmium IDD / MttVDD / IddSampleDriver).
            // Avoid matching generic "virtual display" so unrelated third-party adapters (e.g. GameViewer/AskLink)
            // are never mistaken for or altered by Osmium.
            return ContainsInsensitiveW(devIdOrString, L"osmiumvirtualdisplay") ||
                   ContainsInsensitiveW(devIdOrString, L"osmium superdisplay") ||
                   ContainsInsensitiveW(devIdOrString, L"iddsampledriver") ||
                   ContainsInsensitiveW(devIdOrString, L"mttvdd") ||
                   ContainsInsensitiveW(devIdOrString, L"vdd by mtt") ||
                   ContainsInsensitiveW(devIdOrString, L"mtt1337");
        }

        int NearestDpiStepIndex(int32_t percent)
        {
            int bestIdx = 0;
            int32_t bestDiff = INT32_MAX;
            for (int i = 0; i < kDpiScaleStepCount; ++i)
            {
                int32_t d = std::abs(kDpiScaleSteps[i] - percent);
                if (d < bestDiff)
                {
                    bestDiff = d;
                    bestIdx = i;
                }
            }
            return bestIdx;
        }

        bool FindSourceAdapterAndId(const wchar_t* gdiDeviceName, LUID& outAdapterId, UINT32& outSourceId)
        {
            if (!gdiDeviceName || !*gdiDeviceName) return false;
            UINT32 pathCount = 0, modeCount = 0;
            if (GetDisplayConfigBufferSizes(QDC_ONLY_ACTIVE_PATHS, &pathCount, &modeCount) != ERROR_SUCCESS ||
                pathCount == 0)
            {
                return false;
            }
            std::vector<DISPLAYCONFIG_PATH_INFO> paths(pathCount);
            std::vector<DISPLAYCONFIG_MODE_INFO> modes(modeCount);
            if (QueryDisplayConfig(QDC_ONLY_ACTIVE_PATHS, &pathCount, paths.data(), &modeCount, modes.data(), nullptr) !=
                ERROR_SUCCESS)
            {
                return false;
            }

            for (UINT32 i = 0; i < pathCount; ++i)
            {
                DISPLAYCONFIG_SOURCE_DEVICE_NAME srcName{};
                srcName.header.type = DISPLAYCONFIG_DEVICE_INFO_GET_SOURCE_NAME;
                srcName.header.size = sizeof(srcName);
                srcName.header.adapterId = paths[i].sourceInfo.adapterId;
                srcName.header.id = paths[i].sourceInfo.id;
                if (DisplayConfigGetDeviceInfo(&srcName.header) == ERROR_SUCCESS &&
                    _wcsicmp(srcName.viewGdiDeviceName, gdiDeviceName) == 0)
                {
                    outAdapterId = paths[i].sourceInfo.adapterId;
                    outSourceId = paths[i].sourceInfo.id;
                    return true;
                }
            }
            return false;
        }

        HANDLE OpenOsmiumIddDeviceHandle()
        {
            HDEVINFO devInfo = SetupDiGetClassDevsW(
                &GUID_DEVINTERFACE_OSMIUM_IDD, nullptr, nullptr, DIGCF_PRESENT | DIGCF_DEVICEINTERFACE);
            if (devInfo == INVALID_HANDLE_VALUE) return INVALID_HANDLE_VALUE;

            SP_DEVICE_INTERFACE_DATA ifData{};
            ifData.cbSize = sizeof(ifData);
            HANDLE handle = INVALID_HANDLE_VALUE;

            if (SetupDiEnumDeviceInterfaces(devInfo, nullptr, &GUID_DEVINTERFACE_OSMIUM_IDD, 0, &ifData))
            {
                DWORD reqBytes = 0;
                SetupDiGetDeviceInterfaceDetailW(devInfo, &ifData, nullptr, 0, &reqBytes, nullptr);
                if (reqBytes >= sizeof(SP_DEVICE_INTERFACE_DETAIL_DATA_W))
                {
                    std::vector<uint8_t> buf(reqBytes, 0);
                    auto* detail = reinterpret_cast<SP_DEVICE_INTERFACE_DETAIL_DATA_W*>(buf.data());
                    detail->cbSize = sizeof(SP_DEVICE_INTERFACE_DETAIL_DATA_W);
                    if (SetupDiGetDeviceInterfaceDetailW(devInfo, &ifData, detail, reqBytes, nullptr, nullptr))
                    {
                        handle = CreateFileW(
                            detail->DevicePath,
                            GENERIC_READ | GENERIC_WRITE,
                            FILE_SHARE_READ | FILE_SHARE_WRITE,
                            nullptr,
                            OPEN_EXISTING,
                            FILE_ATTRIBUTE_NORMAL,
                            nullptr);
                    }
                }
            }

            SetupDiDestroyDeviceInfoList(devInfo);
            return handle;
        }

        constexpr wchar_t kMttVddHwId[] = L"Root\\MttVDD";
        constexpr wchar_t kMttVddInfName[] = L"MttVDD.inf";
        constexpr wchar_t kMttVddRegSubkey[] = L"SOFTWARE\\MikeTheTech\\VirtualDisplayDriver";

        std::wstring GetOsmiumVddDataDir()
        {
            wchar_t commonAppData[MAX_PATH]{};
            if (SUCCEEDED(SHGetFolderPathW(nullptr, CSIDL_COMMON_APPDATA, nullptr, 0, commonAppData)) &&
                commonAppData[0] != L'\0')
            {
                std::wstring osmiumDir = std::wstring(commonAppData) + L"\\Osmium";
                CreateDirectoryW(osmiumDir.c_str(), nullptr);
                std::wstring vddDir = osmiumDir + L"\\vdd";
                CreateDirectoryW(vddDir.c_str(), nullptr);
                return vddDir;
            }
            CreateDirectoryW(L"C:\\VirtualDisplayDriver", nullptr);
            return L"C:\\VirtualDisplayDriver";
        }

        void GrantAuthenticatedUsersModifyOnDir(const std::wstring& dirPath)
        {
            PSECURITY_DESCRIPTOR pSd = nullptr;
            // CRITICAL: WUDFHost.exe (which loads MttVDD.dll) runs as NT AUTHORITY\LOCAL SERVICE (LS),
            // which is NOT a member of Authenticated Users (AU). Include LS + BU + WD so MttVDD.dll
            // can ALWAYS read C:\ProgramData\Osmium\vdd\vdd_settings.xml instead of falling back to defaults!
            if (!ConvertStringSecurityDescriptorToSecurityDescriptorW(
                    L"D:(A;OICI;GA;;;SY)(A;OICI;GA;;;BA)(A;OICI;GA;;;LS)(A;OICI;GRGWSDWD;;;AU)(A;OICI;GR;;;BU)(A;OICI;GR;;;WD)",
                    SDDL_REVISION_1,
                    &pSd,
                    nullptr))
            {
                return;
            }
            PACL pDacl = nullptr;
            BOOL daclPresent = FALSE, daclDefaulted = FALSE;
            if (GetSecurityDescriptorDacl(pSd, &daclPresent, &pDacl, &daclDefaulted) && daclPresent && pDacl)
            {
                SetNamedSecurityInfoW(
                    const_cast<LPWSTR>(dirPath.c_str()),
                    SE_FILE_OBJECT,
                    DACL_SECURITY_INFORMATION | PROTECTED_DACL_SECURITY_INFORMATION,
                    nullptr,
                    nullptr,
                    pDacl,
                    nullptr);
            }
            LocalFree(pSd);
        }

        std::wstring ResolveMttVddConfigDir(bool configureRegistryIfElevated)
        {
            std::wstring preferredDir = GetOsmiumVddDataDir();
            if (configureRegistryIfElevated && DriverSetupHelper::IsProcessElevated())
            {
                GrantAuthenticatedUsersModifyOnDir(preferredDir);
                HKEY hKey = nullptr;
                if (RegCreateKeyExW(HKEY_LOCAL_MACHINE, kMttVddRegSubkey, 0, nullptr, 0,
                                    KEY_READ | KEY_WRITE | KEY_WOW64_64KEY, nullptr, &hKey, nullptr) == ERROR_SUCCESS)
                {
                    RegSetValueExW(
                        hKey,
                        L"VDDPATH",
                        0,
                        REG_SZ,
                        reinterpret_cast<const BYTE*>(preferredDir.c_str()),
                        static_cast<DWORD>((preferredDir.size() + 1) * sizeof(wchar_t)));
                    RegCloseKey(hKey);
                }
                return preferredDir;
            }

            HKEY hKey = nullptr;
            if (RegOpenKeyExW(HKEY_LOCAL_MACHINE, kMttVddRegSubkey, 0,
                              KEY_READ | KEY_WOW64_64KEY, &hKey) == ERROR_SUCCESS)
            {
                wchar_t buf[MAX_PATH]{};
                DWORD cb = sizeof(buf) - sizeof(wchar_t);
                DWORD type = 0;
                if (RegQueryValueExW(hKey, L"VDDPATH", nullptr, &type, reinterpret_cast<BYTE*>(buf), &cb) ==
                        ERROR_SUCCESS &&
                    (type == REG_SZ || type == REG_EXPAND_SZ) && buf[0] != L'\0')
                {
                    RegCloseKey(hKey);
                    std::wstring dir(buf);
                    while (!dir.empty() && (dir.back() == L'\\' || dir.back() == L'/')) dir.pop_back();
                    CreateDirectoryW(dir.c_str(), nullptr);
                    return dir;
                }
                RegCloseKey(hKey);
            }
            return preferredDir;
        }

        std::string EscapeXmlText(const std::string& s)
        {
            std::string out;
            out.reserve(s.size());
            for (char c : s)
            {
                if (c == '&') out += "&amp;";
                else if (c == '<') out += "&lt;";
                else if (c == '>') out += "&gt;";
                else if (c == '"') out += "&quot;";
                else if (c == '\'') out += "&apos;";
                else out.push_back(c);
            }
            return out;
        }

        bool IsNonPhysicalRenderAdapter(const std::wstring& name)
        {
            return name.empty() ||
                   IsVirtualDisplayAdapterString(name) ||
                   ContainsInsensitiveW(name, L"virtual") ||
                   ContainsInsensitiveW(name, L"basic display") ||
                   ContainsInsensitiveW(name, L"basic render") ||
                   ContainsInsensitiveW(name, L"mirror") ||
                   ContainsInsensitiveW(name, L"parsec") ||
                   ContainsInsensitiveW(name, L"gameviewer") ||
                   ContainsInsensitiveW(name, L"spacedesk") ||
                   ContainsInsensitiveW(name, L"sunshine") ||
                   ContainsInsensitiveW(name, L"todesk") ||
                   ContainsInsensitiveW(name, L"oray");
        }

        std::string SelectPreferredMttVddGpuFriendlyName()
        {
            // Prefer DXGI_ADAPTER_DESC::Description for the active primary physical display adapter
            // (matching how MttVDD.dll enumerates DXGI adapters when calling IddCxSetRenderAdapter).
            // Using DXGI avoids GDI DeviceString mismatches on hybrid laptops that previously caused
            // a 4.25-second timeout before falling back to gpu="default".
            std::string primaryPhys;
            std::string anyAttachedPhys;
            std::string anyPhys;
            bool primaryIsIntelIgpu = false;
            bool hasDiscreteGpu = false;

            Microsoft::WRL::ComPtr<IDXGIFactory1> factory;
            if (SUCCEEDED(CreateDXGIFactory1(IID_PPV_ARGS(&factory))) && factory)
            {
                for (UINT a = 0;; ++a)
                {
                    Microsoft::WRL::ComPtr<IDXGIAdapter1> adapter;
                    if (factory->EnumAdapters1(a, &adapter) == DXGI_ERROR_NOT_FOUND) break;
                    DXGI_ADAPTER_DESC1 desc{};
                    if (FAILED(adapter->GetDesc1(&desc))) continue;
                    if ((desc.Flags & DXGI_ADAPTER_FLAG_SOFTWARE) != 0) continue;

                    std::wstring devStr(desc.Description);
                    if (IsNonPhysicalRenderAdapter(devStr)) continue;

                    std::string utf8 = WideToUtf8(devStr);
                    if (utf8.empty()) continue;

                    if ((desc.VendorId == 0x10DE || desc.VendorId == 0x1002) &&
                        desc.DedicatedVideoMemory >= (1024ULL * 1024ULL * 1024ULL))
                    {
                        hasDiscreteGpu = true;
                    }

                    bool hasAttached = false;
                    bool hasPrimary = false;
                    for (UINT o = 0;; ++o)
                    {
                        Microsoft::WRL::ComPtr<IDXGIOutput> output;
                        if (adapter->EnumOutputs(o, &output) == DXGI_ERROR_NOT_FOUND) break;
                        DXGI_OUTPUT_DESC od{};
                        if (SUCCEEDED(output->GetDesc(&od)) && od.AttachedToDesktop)
                        {
                            hasAttached = true;
                            if (od.DesktopCoordinates.left == 0 && od.DesktopCoordinates.top == 0)
                            {
                                hasPrimary = true;
                            }
                        }
                    }

                    if (hasPrimary && primaryPhys.empty())
                    {
                        primaryPhys = utf8;
                        primaryIsIntelIgpu = (desc.VendorId == 0x8086);
                    }
                    else if (hasAttached && anyAttachedPhys.empty()) anyAttachedPhys = utf8;
                    else if (anyPhys.empty()) anyPhys = utf8;
                }
            }

            // On Optimus / hybrid laptops (Intel iGPU driving the laptop panel + discrete NVIDIA/AMD GPU),
            // MttVDD fails to enumerate a CCD target when pinned by name to "Intel(R) Graphics" and falls
            // back after ~14s to gpu="default" (which binds cleanly to the discrete GPU with zero-copy NVENC).
            if (primaryIsIntelIgpu && hasDiscreteGpu)
            {
                return "default";
            }

            if (!primaryPhys.empty()) return primaryPhys;
            if (!anyAttachedPhys.empty()) return anyAttachedPhys;
            if (!anyPhys.empty()) return anyPhys;

            // Fallback to GDI EnumDisplayDevicesW if DXGI enumeration returned nothing
            for (DWORD idx = 0;; ++idx)
            {
                DISPLAY_DEVICEW dd{};
                dd.cb = sizeof(dd);
                if (!EnumDisplayDevicesW(nullptr, idx, &dd, 0)) break;
                if ((dd.StateFlags & DISPLAY_DEVICE_MIRRORING_DRIVER) != 0) continue;

                std::wstring devStr(dd.DeviceString);
                if (IsNonPhysicalRenderAdapter(devStr)) continue;

                std::string utf8 = WideToUtf8(devStr);
                if (utf8.empty()) continue;

                if ((dd.StateFlags & DISPLAY_DEVICE_PRIMARY_DEVICE) != 0 &&
                    (dd.StateFlags & DISPLAY_DEVICE_ATTACHED_TO_DESKTOP) != 0 &&
                    primaryPhys.empty())
                {
                    primaryPhys = utf8;
                }
                else if ((dd.StateFlags & DISPLAY_DEVICE_ATTACHED_TO_DESKTOP) != 0 && anyAttachedPhys.empty())
                {
                    anyAttachedPhys = utf8;
                }
                else if (anyPhys.empty())
                {
                    anyPhys = utf8;
                }
            }

            if (!primaryPhys.empty()) return primaryPhys;
            if (!anyAttachedPhys.empty()) return anyAttachedPhys;
            if (!anyPhys.empty()) return anyPhys;
            return "default";
        }

        std::string BuildMttVddSettingsXmlInternal(
            int monitorCount, int32_t reqW, int32_t reqH, int32_t reqHz, int* outTotalModes,
            const std::string& gpuFriendlyName = "default")
        {
            // Keep total IddCx modes strictly bounded (<= 60 modes; Windows IddCx rejects monitor arrival
            // with -1073741637 once mode count exceeds ~100-128!).
            // Shipped MttVDD v24.12.24 appends <global> refresh rates to every <resolution> (in addition to
            // the per-resolution <refresh_rate>30</refresh_rate>).
            std::set<int32_t> refreshRates = {60, 90, 120, 144};
            if (reqHz >= 31 && reqHz <= 240) refreshRates.insert(reqHz);

            // Always put the requested resolution FIRST in landscape orientation (width >= height).
            // Windows CCD rotates landscape modes cleanly to 90/180/270 for portrait usage.
            std::vector<std::pair<int32_t, int32_t>> modes;
            auto addLandscapeMode = [&](int32_t w, int32_t h)
            {
                if (w <= 0 || h <= 0) return;
                int32_t lw = std::max(w, h) & ~1;
                int32_t lh = std::min(w, h) & ~1;
                if (lw < 640 || lh < 480 || lw > 7680 || lh > 4320) return;
                for (const auto& m : modes)
                {
                    if (m.first == lw && m.second == lh) return;
                }
                modes.emplace_back(lw, lh);
            };
            if (reqW > 0 && reqH > 0)
            {
                addLandscapeMode(reqW, reqH);

                // Pre-populate same-aspect-ratio downscaled tiers (80%, 67%, 50%) so lowering
                // resolution to save bandwidth preserves the controlling device's exact aspect ratio
                // (e.g. 3:2 -> 2592x1728, 2160x1440, 1620x1080) with instant zero-reload switching.
                const int32_t lw = std::max(reqW, reqH) & ~1;
                const int32_t lh = std::min(reqW, reqH) & ~1;
                if (lw >= 1280 && lh >= 720)
                {
                    const int32_t g = std::gcd(lw, lh);
                    const int32_t arW = (g > 0) ? (lw / g) : 0;
                    const int32_t arH = (g > 0) ? (lh / g) : 0;
                    static const double kScaleTiers[] = {0.80, 2.0 / 3.0, 0.50};
                    for (double sc : kScaleTiers)
                    {
                        if (modes.size() >= 4) break;
                        int32_t sw = 0;
                        int32_t sh = 0;
                        if (arW > 0 && arH > 0 && arW <= 32 && arH <= 32)
                        {
                            // Snap to exact even multiple of (arW, arH) for 0% aspect error
                            const int32_t unitStep = ((arW & 1) == 0 && (arH & 1) == 0) ? 1 : 2;
                            int32_t k = static_cast<int32_t>(std::lround((lw * sc) / static_cast<double>(arW)));
                            k = (k / unitStep) * unitStep;
                            if (k >= unitStep)
                            {
                                sw = k * arW;
                                sh = k * arH;
                            }
                        }
                        else
                        {
                            sw = static_cast<int32_t>(std::lround(lw * sc)) & ~1;
                            sh = static_cast<int32_t>(std::lround(lh * sc)) & ~1;
                        }
                        if (sw >= 800 && sh >= 540 && (sw != lw || sh != lh))
                        {
                            addLandscapeMode(sw, sh);
                        }
                    }
                }
            }

            // Compact core set (max 9 total resolutions * max 6 refresh rates <= 54 modes).
            static const std::pair<int32_t, int32_t> kCoreModes[] = {
                {1920, 1080}, {2560, 1440}, {2560, 1600}, {3840, 2160},
                {1280, 720},  {1600, 900},  {1920, 1200}, {3440, 1440}
            };
            for (const auto& cm : kCoreModes)
            {
                if (modes.size() >= 9) break;
                addLandscapeMode(cm.first, cm.second);
            }

            if (outTotalModes)
            {
                *outTotalModes = static_cast<int>(modes.size() * (refreshRates.size() + 1));
            }

            const std::string effectiveGpu = gpuFriendlyName.empty() ? "default" : gpuFriendlyName;
            std::ostringstream oss;
            oss << "<?xml version='1.0' encoding='utf-8'?>\n"
                << "<vdd_settings>\n"
                << "  <monitors>\n"
                << "    <count>" << std::clamp(monitorCount, 1, 4) << "</count>\n"
                << "  </monitors>\n"
                << "  <gpu>\n"
                << "    <friendlyname>" << EscapeXmlText(effectiveGpu) << "</friendlyname>\n"
                << "  </gpu>\n"
                << "  <global>\n";
            for (int32_t hz : refreshRates)
            {
                oss << "    <g_refresh_rate>" << hz << "</g_refresh_rate>\n";
            }
            oss << "  </global>\n"
                << "  <resolutions>\n";
            // Shipped MttVDD v24.12.24 uses 30Hz per-resolution because <global> replicates 60..144Hz to all modes.
            for (const auto& m : modes)
            {
                oss << "    <resolution>\n"
                    << "      <width>" << m.first << "</width>\n"
                    << "      <height>" << m.second << "</height>\n"
                    << "      <refresh_rate>30</refresh_rate>\n"
                    << "    </resolution>\n";
            }
            oss << "  </resolutions>\n"
                << "  <options>\n"
                << "    <CustomEdid>false</CustomEdid>\n"
                << "    <PreventSpoof>false</PreventSpoof>\n"
                << "    <EdidCeaOverride>false</EdidCeaOverride>\n"
                << "    <HardwareCursor>true</HardwareCursor>\n"
                << "    <SDR10bit>false</SDR10bit>\n"
                << "    <HDRPlus>false</HDRPlus>\n"
                << "    <logging>false</logging>\n"
                << "    <debuglogging>false</debuglogging>\n"
                << "  </options>\n"
                << "</vdd_settings>\n";
            return oss.str();
        }

        bool WriteMttVddSettingsXml(const std::wstring& configDir, int monitorCount, int32_t reqW, int32_t reqH,
                                    int32_t reqHz, const std::string& gpuFriendlyNameOverride = {})
        {
            CreateDirectoryW(configDir.c_str(), nullptr);
            std::wstring xmlPath = configDir + L"\\vdd_settings.xml";
            const std::string gpuName = gpuFriendlyNameOverride.empty()
                                            ? SelectPreferredMttVddGpuFriendlyName()
                                            : gpuFriendlyNameOverride;
            int totalModes = 0;
            const std::string body = BuildMttVddSettingsXmlInternal(monitorCount, reqW, reqH, reqHz, &totalModes, gpuName);

            std::ofstream out(xmlPath, std::ios::binary | std::ios::trunc);
            if (!out) return false;
            out.write(body.data(), static_cast<std::streamsize>(body.size()));
            if (out.good())
            {
                OSM_LOG_INFO("Wrote compact MttVDD settings (%dx%d@%dHz first, gpu='%s', totalModes=%d) to %ls",
                             reqW, reqH, reqHz, gpuName.c_str(), totalModes, xmlPath.c_str());
                return true;
            }
            return false;
        }

        constexpr wchar_t kOsmiumSysAgentPipe[] = L"\\\\.\\pipe\\OsmiumSystemAgentPipe";

        bool IsOsmiumSysAgentPipeReachable()
        {
            if (WaitNamedPipeW(kOsmiumSysAgentPipe, 150)) return true;
            return GetLastError() == ERROR_SEM_TIMEOUT;
        }

        bool SendVddServiceCommand(const char* cmd, DWORD waitMs = 2000)
        {
            if (!cmd || !*cmd) return false;
            HANDLE hPipe = CreateFileW(kOsmiumSysAgentPipe, GENERIC_READ | GENERIC_WRITE, 0, nullptr,
                                       OPEN_EXISTING, 0, nullptr);
            if (hPipe == INVALID_HANDLE_VALUE && GetLastError() == ERROR_PIPE_BUSY)
            {
                if (WaitNamedPipeW(kOsmiumSysAgentPipe, waitMs))
                {
                    hPipe = CreateFileW(kOsmiumSysAgentPipe, GENERIC_READ | GENERIC_WRITE, 0, nullptr,
                                        OPEN_EXISTING, 0, nullptr);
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

        bool XmlFileContainsMttMode(const std::wstring& configDir, int32_t landW, int32_t landH)
        {
            std::ifstream in(configDir + L"\\vdd_settings.xml", std::ios::binary);
            if (!in) return false;
            std::ostringstream ss;
            ss << in.rdbuf();
            const std::string xml = ss.str();
            const std::string wTag = "<width>" + std::to_string(landW) + "</width>";
            const std::string hTag = "<height>" + std::to_string(landH) + "</height>";
            size_t pos = 0;
            while ((pos = xml.find(wTag, pos)) != std::string::npos)
            {
                const size_t resEnd = xml.find("</resolution>", pos);
                const size_t hPos = xml.find(hTag, pos);
                if (hPos != std::string::npos && (resEnd == std::string::npos || hPos < resEnd))
                {
                    return true;
                }
                pos += wTag.size();
            }
            return false;
        }

        // Cleanly enables (or PnP-restarts) Root\MttVDD and registers a crash/kill watchdog lease
        // with OsmiumSvc whenever the service is reachable — even when Osmium.exe runs elevated —
        // so force-killing Osmium.exe ALWAYS causes OsmiumSvc to unplug Root\MttVDD immediately.
        // NOTE: Never send RELOAD_DRIVER or SETDISPLAYCOUNT to \\.\pipe\MTTVirtualDisplayPipe — MttVDD v24.12.24
        // crashes in WUDFx02000.dll on those pipe commands.
        bool EnableMttVddCleanly(bool forceRestart = false)
        {
            const char* svcCmd = forceRestart ? "RESTART_VDD" : "ENABLE_VDD";
            const bool svcOk = SendVddServiceCommand(svcCmd, 3500);
            if (svcOk)
            {
                bool running = false;
                uint32_t devStatus = 0, devProblem = 0;
                if (DriverSetupHelper::GetDeviceStatus(
                        kMttVddHwId, &running, &devStatus, &devProblem, &DriverSetupHelper::kDisplayClassGuid) &&
                    running)
                {
                    return true;
                }
                // Wait briefly (25ms poll) for UMDF/PnP start to finish settling after service call
                for (int i = 0; i < 32; ++i)
                {
                    Sleep(25);
                    if (DriverSetupHelper::GetDeviceStatus(
                            kMttVddHwId, &running, &devStatus, &devProblem, &DriverSetupHelper::kDisplayClassGuid) &&
                        running)
                    {
                        return true;
                    }
                }
                OSM_LOG_WARN("OsmiumSvc %s returned OK but Root\\MttVDD is still not running (status=0x%08X, problem=%u)",
                             svcCmd, devStatus, devProblem);
                if (!DriverSetupHelper::IsProcessElevated())
                {
                    return false;
                }
                // Self-heal when running elevated against an older OsmiumSvc that did not clear CSConfigFlags
            }

            if (DriverSetupHelper::IsProcessElevated())
            {
                bool running = false;
                if (!DriverSetupHelper::IsDeviceInstalled(kMttVddHwId, &running, &DriverSetupHelper::kDisplayClassGuid))
                {
                    return false;
                }
                if (forceRestart && running)
                {
                    DriverSetupHelper::SetDeviceEnabled(kMttVddHwId, false, &DriverSetupHelper::kDisplayClassGuid);
                    for (int w = 0; w < 16; ++w)
                    {
                        bool stillRunning = false;
                        DriverSetupHelper::GetDeviceStatus(
                            kMttVddHwId, &stillRunning, nullptr, nullptr, &DriverSetupHelper::kDisplayClassGuid);
                        if (!stillRunning) break;
                        Sleep(25);
                    }
                    Sleep(30);
                }
                else if (!forceRestart && running)
                {
                    return true;
                }
                bool enOk = DriverSetupHelper::SetDeviceEnabled(kMttVddHwId, true, &DriverSetupHelper::kDisplayClassGuid);
                bool nowRunning = false;
                uint32_t devStatus = 0, devProblem = 0;
                DriverSetupHelper::GetDeviceStatus(
                    kMttVddHwId, &nowRunning, &devStatus, &devProblem, &DriverSetupHelper::kDisplayClassGuid);
                if (!nowRunning)
                {
                    OSM_LOG_WARN("Direct elevated SetDeviceEnabled(Root\\MttVDD, true) left device stopped (enOk=%d, status=0x%08X, problem=%u)",
                                 enOk ? 1 : 0, devStatus, devProblem);
                }
                return enOk && nowRunning;
            }

            return false;
        }

        bool RestartMttVddCleanly()
        {
            return EnableMttVddCleanly(true);
        }

        // Physically unplugs Root\MttVDD via PnP disable (and releases OsmiumSvc's PID lease) so
        // DISPLAY\MTT1337 disappears completely from Windows Display Settings, WMI, CCD, and DXGI.
        bool DisableMttVddCleanly()
        {
            bool running = false;
            const bool installed = DriverSetupHelper::IsDeviceInstalled(
                kMttVddHwId, &running, &DriverSetupHelper::kDisplayClassGuid);

            // Always notify OsmiumSvc so any held PID lease is released even if MttVDD is already stopped.
            bool svcOk = SendVddServiceCommand("DISABLE_VDD", 2500);
            if (!installed)
            {
                return true;
            }

            if (!svcOk && running && DriverSetupHelper::IsProcessElevated())
            {
                svcOk = DriverSetupHelper::SetDeviceEnabled(kMttVddHwId, false, &DriverSetupHelper::kDisplayClassGuid);
            }

            if (running)
            {
                for (int i = 0; i < 64; ++i)
                {
                    bool stillRunning = false;
                    if (!DriverSetupHelper::IsDeviceInstalled(
                            kMttVddHwId, &stillRunning, &DriverSetupHelper::kDisplayClassGuid) ||
                        !stillRunning)
                    {
                        OSM_LOG_INFO("Root\\MttVDD physically unplugged (PnP disabled, wait=%dms)", i * 25);
                        return true;
                    }
                    Sleep(25);
                }
                OSM_LOG_WARN("Root\\MttVDD still reported running after disable request (svcOk=%d, elevated=%d)",
                             svcOk ? 1 : 0, DriverSetupHelper::IsProcessElevated() ? 1 : 0);
                return false;
            }

            return true;
        }

        bool QueryCcdConfig(
            UINT32 flags,
            std::vector<DISPLAYCONFIG_PATH_INFO>& outPaths,
            std::vector<DISPLAYCONFIG_MODE_INFO>& outModes)
        {
            outPaths.clear();
            outModes.clear();
            for (int attempt = 0; attempt < 4; ++attempt)
            {
                UINT32 pathCount = 0;
                UINT32 modeCount = 0;
                LONG rc = GetDisplayConfigBufferSizes(flags, &pathCount, &modeCount);
                if (rc != ERROR_SUCCESS || pathCount == 0)
                {
                    return false;
                }
                outPaths.resize(pathCount);
                outModes.resize(modeCount);
                rc = QueryDisplayConfig(flags, &pathCount, outPaths.data(), &modeCount, outModes.data(), nullptr);
                if (rc == ERROR_SUCCESS)
                {
                    outPaths.resize(pathCount);
                    outModes.resize(modeCount);
                    return true;
                }
                if (rc != ERROR_INSUFFICIENT_BUFFER)
                {
                    outPaths.clear();
                    outModes.clear();
                    return false;
                }
            }
            return false;
        }

        std::wstring GetCcdSourceGdiName(const DISPLAYCONFIG_PATH_INFO& path)
        {
            DISPLAYCONFIG_SOURCE_DEVICE_NAME srcName{};
            srcName.header.type = DISPLAYCONFIG_DEVICE_INFO_GET_SOURCE_NAME;
            srcName.header.size = sizeof(srcName);
            srcName.header.adapterId = path.sourceInfo.adapterId;
            srcName.header.id = path.sourceInfo.id;
            if (DisplayConfigGetDeviceInfo(&srcName.header) == ERROR_SUCCESS &&
                srcName.viewGdiDeviceName[0] != L'\0')
            {
                return std::wstring(srcName.viewGdiDeviceName);
            }
            return {};
        }

        std::wstring GetGdiDeviceIdentifiers(const wchar_t* gdiDeviceName)
        {
            if (!gdiDeviceName || !*gdiDeviceName) return {};
            for (DWORD idx = 0;; ++idx)
            {
                DISPLAY_DEVICEW dd{};
                dd.cb = sizeof(dd);
                if (!EnumDisplayDevicesW(nullptr, idx, &dd, 0)) break;
                if (_wcsicmp(dd.DeviceName, gdiDeviceName) == 0)
                {
                    std::wstring ids = std::wstring(dd.DeviceID) + L" " + dd.DeviceString;
                    DISPLAY_DEVICEW mon{};
                    mon.cb = sizeof(mon);
                    if (EnumDisplayDevicesW(dd.DeviceName, 0, &mon, 0))
                    {
                        ids += L" ";
                        ids += mon.DeviceID;
                    }
                    return ids;
                }
            }
            return {};
        }

        bool IsCcdPathOsmiumVirtual(
            const DISPLAYCONFIG_PATH_INFO& path,
            std::wstring* outGdiName = nullptr,
            std::wstring* outFriendly = nullptr)
        {
            std::wstring gdiName = GetCcdSourceGdiName(path);
            if (outGdiName) *outGdiName = gdiName;

            DISPLAYCONFIG_TARGET_DEVICE_NAME tgtName{};
            tgtName.header.type = DISPLAYCONFIG_DEVICE_INFO_GET_TARGET_NAME;
            tgtName.header.size = sizeof(tgtName);
            tgtName.header.adapterId = path.targetInfo.adapterId;
            tgtName.header.id = path.targetInfo.id;
            if (DisplayConfigGetDeviceInfo(&tgtName.header) == ERROR_SUCCESS)
            {
                if (outFriendly) *outFriendly = tgtName.monitorFriendlyDeviceName;
                if (IsVirtualDisplayAdapterString(tgtName.monitorFriendlyDeviceName) ||
                    IsVirtualDisplayAdapterString(tgtName.monitorDevicePath))
                {
                    return true;
                }
            }

            DISPLAYCONFIG_ADAPTER_NAME adapterName{};
            adapterName.header.type = DISPLAYCONFIG_DEVICE_INFO_GET_ADAPTER_NAME;
            adapterName.header.size = sizeof(adapterName);
            adapterName.header.adapterId = path.targetInfo.adapterId;
            if (DisplayConfigGetDeviceInfo(&adapterName.header) == ERROR_SUCCESS)
            {
                if (IsVirtualDisplayAdapterString(adapterName.adapterDevicePath))
                {
                    return true;
                }
            }

            if (!gdiName.empty())
            {
                std::wstring gdiIds = GetGdiDeviceIdentifiers(gdiName.c_str());
                if (IsVirtualDisplayAdapterString(gdiIds))
                {
                    return true;
                }
            }
            return false;
        }

        bool DisplaySupportsMode(const wchar_t* gdiDeviceName, int32_t width, int32_t height, bool nativeOnly = false)
        {
            if (!gdiDeviceName || !*gdiDeviceName || width <= 0 || height <= 0) return false;
            for (DWORD modeNum = 0;; ++modeNum)
            {
                DEVMODEW dm{};
                dm.dmSize = sizeof(dm);
                if (!EnumDisplaySettingsExW(gdiDeviceName, modeNum, &dm, 0)) break;
                if (nativeOnly && (dm.dmFields & DM_DISPLAYORIENTATION) != 0 &&
                    dm.dmDisplayOrientation != DMDO_DEFAULT)
                {
                    continue;
                }
                if (static_cast<int32_t>(dm.dmPelsWidth) == width &&
                    static_cast<int32_t>(dm.dmPelsHeight) == height)
                {
                    return true;
                }
            }
            return false;
        }

        bool MonitorsShareEdge(const DisplayMonitorSnapshot& a, const DisplayMonitorSnapshot& b)
        {
            const int32_t aRight = a.left + a.width;
            const int32_t aBottom = a.top + a.height;
            const int32_t bRight = b.left + b.width;
            const int32_t bBottom = b.top + b.height;

            const bool vertTouch = (aRight == b.left || bRight == a.left) &&
                                   (std::max(a.top, b.top) < std::min(aBottom, bBottom));
            const bool horizTouch = (aBottom == b.top || bBottom == a.top) &&
                                    (std::max(a.left, b.left) < std::min(aRight, bRight));
            return vertTouch || horizTouch;
        }

        std::vector<DisplayMonitorSnapshot> ComputeCompactPhysicalMonitors(
            std::vector<DisplayMonitorSnapshot> list)
        {
            if (list.size() <= 1) return list;

            size_t anchorIdx = 0;
            for (size_t i = 0; i < list.size(); ++i)
            {
                if (list[i].isPrimary)
                {
                    anchorIdx = i;
                    break;
                }
            }

            std::vector<bool> connected(list.size(), false);
            auto expandConnected = [&](size_t seed)
            {
                std::queue<size_t> q;
                if (!connected[seed])
                {
                    connected[seed] = true;
                    q.push(seed);
                }
                while (!q.empty())
                {
                    size_t u = q.front();
                    q.pop();
                    for (size_t v = 0; v < list.size(); ++v)
                    {
                        if (!connected[v] && MonitorsShareEdge(list[u], list[v]))
                        {
                            connected[v] = true;
                            q.push(v);
                        }
                    }
                }
            };

            expandConnected(anchorIdx);

            while (true)
            {
                int32_t cMinX = INT32_MAX, cMinY = INT32_MAX;
                int32_t cMaxX = INT32_MIN, cMaxY = INT32_MIN;
                size_t leftMostIdx = anchorIdx, rightMostIdx = anchorIdx;
                size_t topMostIdx = anchorIdx, bottomMostIdx = anchorIdx;
                size_t connectedCount = 0;

                for (size_t i = 0; i < list.size(); ++i)
                {
                    if (!connected[i]) continue;
                    ++connectedCount;
                    if (list[i].left < cMinX) { cMinX = list[i].left; leftMostIdx = i; }
                    if (list[i].top < cMinY) { cMinY = list[i].top; topMostIdx = i; }
                    if (list[i].left + list[i].width > cMaxX) { cMaxX = list[i].left + list[i].width; rightMostIdx = i; }
                    if (list[i].top + list[i].height > cMaxY) { cMaxY = list[i].top + list[i].height; bottomMostIdx = i; }
                }
                if (connectedCount >= list.size()) break;

                // Pick nearest unvisited monitor to the connected bounding box
                size_t bestSeed = list.size();
                int64_t bestDist = INT64_MAX;
                for (size_t i = 0; i < list.size(); ++i)
                {
                    if (connected[i]) continue;
                    const int32_t r = list[i].left + list[i].width;
                    const int32_t b = list[i].top + list[i].height;
                    int64_t dxGap = 0;
                    if (list[i].left > cMaxX) dxGap = list[i].left - cMaxX;
                    else if (r < cMinX) dxGap = cMinX - r;
                    int64_t dyGap = 0;
                    if (list[i].top > cMaxY) dyGap = list[i].top - cMaxY;
                    else if (b < cMinY) dyGap = cMinY - b;
                    int64_t d = dxGap + dyGap;
                    if (d < bestDist)
                    {
                        bestDist = d;
                        bestSeed = i;
                    }
                }
                if (bestSeed >= list.size()) break;

                // Collect the entire unvisited connected island around bestSeed so monitors on the same
                // side of a gap preserve their exact pairwise relative offsets.
                std::vector<size_t> island;
                std::vector<bool> inIsland(list.size(), false);
                std::queue<size_t> iq;
                inIsland[bestSeed] = true;
                iq.push(bestSeed);
                while (!iq.empty())
                {
                    size_t u = iq.front();
                    iq.pop();
                    island.push_back(u);
                    for (size_t v = 0; v < list.size(); ++v)
                    {
                        if (!connected[v] && !inIsland[v] && MonitorsShareEdge(list[u], list[v]))
                        {
                            inIsland[v] = true;
                            iq.push(v);
                        }
                    }
                }

                int32_t iMinX = INT32_MAX, iMinY = INT32_MAX;
                int32_t iMaxX = INT32_MIN, iMaxY = INT32_MIN;
                for (size_t idx : island)
                {
                    iMinX = std::min(iMinX, list[idx].left);
                    iMinY = std::min(iMinY, list[idx].top);
                    iMaxX = std::max(iMaxX, list[idx].left + list[idx].width);
                    iMaxY = std::max(iMaxY, list[idx].top + list[idx].height);
                }

                int32_t shiftX = 0;
                int32_t shiftY = 0;
                if (iMinX >= cMaxX)
                {
                    shiftX = cMaxX - iMinX;
                    const auto& rm = list[rightMostIdx];
                    if (!(std::max(rm.top, iMinY) < std::min(rm.top + rm.height, iMaxY)))
                    {
                        shiftY = rm.top - iMinY;
                    }
                }
                else if (iMaxX <= cMinX)
                {
                    shiftX = cMinX - iMaxX;
                    const auto& lm = list[leftMostIdx];
                    if (!(std::max(lm.top, iMinY) < std::min(lm.top + lm.height, iMaxY)))
                    {
                        shiftY = lm.top - iMinY;
                    }
                }
                else if (iMinY >= cMaxY)
                {
                    shiftY = cMaxY - iMinY;
                    const auto& bm = list[bottomMostIdx];
                    if (!(std::max(bm.left, iMinX) < std::min(bm.left + bm.width, iMaxX)))
                    {
                        shiftX = bm.left - iMinX;
                    }
                }
                else if (iMaxY <= cMinY)
                {
                    shiftY = cMinY - iMaxY;
                    const auto& tm = list[topMostIdx];
                    if (!(std::max(tm.left, iMinX) < std::min(tm.left + tm.width, iMaxX)))
                    {
                        shiftX = tm.left - iMinX;
                    }
                }
                else
                {
                    // Fallback: dock island flush to the right of connected cluster
                    shiftX = cMaxX - iMinX;
                    shiftY = list[rightMostIdx].top - iMinY;
                }

                for (size_t idx : island)
                {
                    list[idx].left += shiftX;
                    list[idx].top += shiftY;
                    connected[idx] = true;
                }
            }

            return list;
        }

        // Normalize a physical-only monitor list so it is contiguous and its primary is at (0,0).
        void NormalizePhysicalOrigin(std::vector<DisplayMonitorSnapshot>& list)
        {
            if (list.empty()) return;
            list = ComputeCompactPhysicalMonitors(std::move(list));
            size_t primIdx = 0;
            bool foundPrimary = false;
            for (size_t i = 0; i < list.size(); ++i)
            {
                if (list[i].isPrimary)
                {
                    primIdx = i;
                    foundPrimary = true;
                    break;
                }
            }
            if (!foundPrimary)
            {
                // Pick the leftmost monitor as primary
                int32_t minX = INT32_MAX;
                for (size_t i = 0; i < list.size(); ++i)
                {
                    if (list[i].left < minX)
                    {
                        minX = list[i].left;
                        primIdx = i;
                    }
                }
                list[primIdx].isPrimary = true;
            }
            const int32_t ox = list[primIdx].left;
            const int32_t oy = list[primIdx].top;
            if (ox != 0 || oy != 0)
            {
                for (auto& m : list)
                {
                    m.left -= ox;
                    m.top -= oy;
                }
            }
        }

        // Disconnects any active Osmium/MttVDD virtual display path via Windows CCD SetDisplayConfig,
        // leaving all physical displays cleanly contiguous with primary at (0,0).
        // Zero UAC/Admin required; persists cleanly to Windows display database when saveToDatabase=true.
        bool DetachVirtualDisplaysCcd(
            const std::vector<DisplayMonitorSnapshot>* restorePhysical,
            bool saveToDatabase)
        {
            std::vector<DISPLAYCONFIG_PATH_INFO> paths;
            std::vector<DISPLAYCONFIG_MODE_INFO> modes;
            if (!QueryCcdConfig(QDC_ONLY_ACTIVE_PATHS, paths, modes))
            {
                return false;
            }

            std::vector<DISPLAYCONFIG_PATH_INFO> physPaths;
            size_t virtCount = 0;
            for (const auto& p : paths)
            {
                if (IsCcdPathOsmiumVirtual(p))
                {
                    ++virtCount;
                }
                else
                {
                    physPaths.push_back(p);
                }
            }

            const bool hasRestore = (restorePhysical != nullptr && !restorePhysical->empty());
            if (virtCount == 0 && !hasRestore)
            {
                return true; // Already completely clean; avoid any screen flicker
            }

            // When restoring from VirtualOnly projection mode, physical monitors were temporarily
            // deactivated so QDC_ONLY_ACTIVE_PATHS has zero physical paths. Re-discover available
            // physical monitor paths from QDC_ALL_PATHS so we restore the exact physical desktop.
            bool reactivatedFromAllPaths = false;
            if (physPaths.empty())
            {
                std::vector<DISPLAYCONFIG_PATH_INFO> allPaths;
                std::vector<DISPLAYCONFIG_MODE_INFO> allModes;
                if (QueryCcdConfig(QDC_ALL_PATHS, allPaths, allModes))
                {
                    struct TargetKey
                    {
                        LUID adapterId;
                        UINT32 targetId;
                        bool operator==(const TargetKey& o) const
                        {
                            return adapterId.LowPart == o.adapterId.LowPart &&
                                   adapterId.HighPart == o.adapterId.HighPart &&
                                   targetId == o.targetId;
                        }
                    };
                    std::vector<TargetKey> seenTargets;
                    std::vector<std::pair<LUID, UINT32>> usedSources;
                    auto sourceUsed = [&](LUID aid, UINT32 sid) -> bool
                    {
                        for (const auto& s : usedSources)
                        {
                            if (s.first.LowPart == aid.LowPart && s.first.HighPart == aid.HighPart && s.second == sid)
                                return true;
                        }
                        return false;
                    };

                    auto isThirdPartyVirtualPath = [](const DISPLAYCONFIG_PATH_INFO& path) -> bool
                    {
                        DISPLAYCONFIG_ADAPTER_NAME an{};
                        an.header.type = DISPLAYCONFIG_DEVICE_INFO_GET_ADAPTER_NAME;
                        an.header.size = sizeof(an);
                        an.header.adapterId = path.targetInfo.adapterId;
                        if (DisplayConfigGetDeviceInfo(&an.header) == ERROR_SUCCESS)
                        {
                            std::wstring ap(an.adapterDevicePath);
                            if (ContainsInsensitiveW(ap, L"gameviewer") ||
                                ContainsInsensitiveW(ap, L"asklink") ||
                                ContainsInsensitiveW(ap, L"parsec") ||
                                ContainsInsensitiveW(ap, L"spacedesk"))
                            {
                                return true;
                            }
                        }
                        return false;
                    };

                    auto collectAllPathsPass = [&](bool onlyMatchingRestore, bool skipThirdPartyVirt)
                    {
                        for (const auto& p : allPaths)
                        {
                            if (!p.targetInfo.targetAvailable) continue;
                            std::wstring gdi;
                            if (IsCcdPathOsmiumVirtual(p, &gdi)) continue;
                            if (skipThirdPartyVirt && isThirdPartyVirtualPath(p)) continue;
                            if (onlyMatchingRestore && hasRestore)
                            {
                                bool inRestore = false;
                                for (const auto& r : *restorePhysical)
                                {
                                    if (!gdi.empty() && _wcsicmp(r.gdiDeviceName.c_str(), gdi.c_str()) == 0)
                                    {
                                        inRestore = true;
                                        break;
                                    }
                                }
                                if (!inRestore) continue;
                            }
                            TargetKey tk{p.targetInfo.adapterId, p.targetInfo.id};
                            if (std::find(seenTargets.begin(), seenTargets.end(), tk) != seenTargets.end()) continue;
                            if (sourceUsed(p.sourceInfo.adapterId, p.sourceInfo.id)) continue;

                            DISPLAYCONFIG_PATH_INFO rp = p;
                            rp.flags |= DISPLAYCONFIG_PATH_ACTIVE;
                            rp.sourceInfo.modeInfoIdx = DISPLAYCONFIG_PATH_MODE_IDX_INVALID;
                            rp.targetInfo.modeInfoIdx = DISPLAYCONFIG_PATH_MODE_IDX_INVALID;
                            rp.targetInfo.refreshRate.Numerator = 0;
                            rp.targetInfo.refreshRate.Denominator = 0;
                            rp.targetInfo.scanLineOrdering = DISPLAYCONFIG_SCANLINE_ORDERING_UNSPECIFIED;
                            physPaths.push_back(rp);
                            seenTargets.push_back(tk);
                            usedSources.emplace_back(p.sourceInfo.adapterId, p.sourceInfo.id);
                        }
                    };

                    if (hasRestore)
                    {
                        // First pass: restore ONLY the exact physical monitors that were active before the session
                        // (so inactive third-party virtual adapters like GameViewer/AskLink or disabled screens stay off).
                        collectAllPathsPass(/*onlyMatchingRestore=*/true, /*skipThirdPartyVirt=*/false);
                    }
                    if (physPaths.empty())
                    {
                        collectAllPathsPass(/*onlyMatchingRestore=*/false, /*skipThirdPartyVirt=*/true);
                    }
                    if (physPaths.empty())
                    {
                        collectAllPathsPass(/*onlyMatchingRestore=*/false, /*skipThirdPartyVirt=*/false);
                    }
                    reactivatedFromAllPaths = !physPaths.empty();
                }

                if (physPaths.empty())
                {
                    // Ultimate safety net: restore pre-session topology from Windows display database
                    // (which stayed untouched because CommitVirtualDisplayTopologyCcd omits SDC_SAVE_TO_DATABASE).
                    LONG dbRc = SetDisplayConfig(0, nullptr, 0, nullptr, SDC_APPLY | SDC_USE_DATABASE_CURRENT);
                    OSM_LOG_WARN("DetachVirtualDisplaysCcd had no available physical paths; SDC_USE_DATABASE_CURRENT rc=%ld", dbRc);
                    return dbRc == ERROR_SUCCESS;
                }
            }

            // Re-pack modes cleanly for the surviving physical paths (preserving clone-group sharing).
            std::vector<DISPLAYCONFIG_MODE_INFO> newModes;
            std::unordered_map<UINT32, UINT32> modeRemap;
            auto copyMode = [&](UINT32 oldIdx) -> UINT32
            {
                if (oldIdx == DISPLAYCONFIG_PATH_MODE_IDX_INVALID || oldIdx >= modes.size())
                {
                    return DISPLAYCONFIG_PATH_MODE_IDX_INVALID;
                }
                auto it = modeRemap.find(oldIdx);
                if (it != modeRemap.end()) return it->second;
                UINT32 nextIdx = static_cast<UINT32>(newModes.size());
                newModes.push_back(modes[oldIdx]);
                modeRemap[oldIdx] = nextIdx;
                return nextIdx;
            };

            std::vector<DisplayMonitorSnapshot> currentPhysSnaps;
            std::vector<std::wstring> physGdiNames;
            physGdiNames.reserve(physPaths.size());
            for (auto& p : physPaths)
            {
                p.sourceInfo.modeInfoIdx = copyMode(p.sourceInfo.modeInfoIdx);
                p.targetInfo.modeInfoIdx = copyMode(p.targetInfo.modeInfoIdx);
                std::wstring gdi = GetCcdSourceGdiName(p);
                physGdiNames.push_back(gdi);

                if (reactivatedFromAllPaths && p.sourceInfo.modeInfoIdx == DISPLAYCONFIG_PATH_MODE_IDX_INVALID && hasRestore)
                {
                    for (const auto& t : *restorePhysical)
                    {
                        if (_wcsicmp(t.gdiDeviceName.c_str(), gdi.c_str()) == 0)
                        {
                            DISPLAYCONFIG_MODE_INFO sm{};
                            sm.infoType = DISPLAYCONFIG_MODE_INFO_TYPE_SOURCE;
                            sm.id = p.sourceInfo.id;
                            sm.adapterId = p.sourceInfo.adapterId;
                            sm.sourceMode.width = static_cast<UINT32>(std::max(640, t.width));
                            sm.sourceMode.height = static_cast<UINT32>(std::max(480, t.height));
                            sm.sourceMode.pixelFormat = DISPLAYCONFIG_PIXELFORMAT_32BPP;
                            sm.sourceMode.position.x = t.left;
                            sm.sourceMode.position.y = t.top;
                            p.sourceInfo.modeInfoIdx = static_cast<UINT32>(newModes.size());
                            newModes.push_back(sm);
                            p.targetInfo.rotation = static_cast<DISPLAYCONFIG_ROTATION>(std::clamp(t.orientation, 0, 3) + 1);
                            break;
                        }
                    }
                }

                if (p.sourceInfo.modeInfoIdx != DISPLAYCONFIG_PATH_MODE_IDX_INVALID &&
                    p.sourceInfo.modeInfoIdx < newModes.size() &&
                    newModes[p.sourceInfo.modeInfoIdx].infoType == DISPLAYCONFIG_MODE_INFO_TYPE_SOURCE)
                {
                    const auto& sm = newModes[p.sourceInfo.modeInfoIdx].sourceMode;
                    DisplayMonitorSnapshot snap{};
                    snap.gdiDeviceName = gdi;
                    snap.left = sm.position.x;
                    snap.top = sm.position.y;
                    snap.width = static_cast<int32_t>(sm.width);
                    snap.height = static_cast<int32_t>(sm.height);
                    snap.isPrimary = (sm.position.x == 0 && sm.position.y == 0);
                    currentPhysSnaps.push_back(std::move(snap));
                }
            }

            std::vector<DisplayMonitorSnapshot> targetLayout;
            if (hasRestore)
            {
                targetLayout = *restorePhysical;
                NormalizePhysicalOrigin(targetLayout);
            }
            else
            {
                targetLayout = std::move(currentPhysSnaps);
                NormalizePhysicalOrigin(targetLayout);
            }

            // Apply normalized target positions to each surviving physical source mode
            int32_t maxRight = 0;
            for (const auto& t : targetLayout)
            {
                maxRight = std::max(maxRight, t.left + t.width);
            }
            for (size_t i = 0; i < physPaths.size(); ++i)
            {
                UINT32 smIdx = physPaths[i].sourceInfo.modeInfoIdx;
                if (smIdx == DISPLAYCONFIG_PATH_MODE_IDX_INVALID || smIdx >= newModes.size() ||
                    newModes[smIdx].infoType != DISPLAYCONFIG_MODE_INFO_TYPE_SOURCE)
                {
                    continue;
                }
                bool matched = false;
                for (const auto& t : targetLayout)
                {
                    if (_wcsicmp(t.gdiDeviceName.c_str(), physGdiNames[i].c_str()) == 0)
                    {
                        newModes[smIdx].sourceMode.position.x = t.left;
                        newModes[smIdx].sourceMode.position.y = t.top;
                        matched = true;
                        break;
                    }
                }
                if (!matched && hasRestore)
                {
                    // Place any newly connected physical monitor immediately to the right with zero gap
                    newModes[smIdx].sourceMode.position.x = maxRight;
                    newModes[smIdx].sourceMode.position.y = 0;
                    maxRight += static_cast<int32_t>(newModes[smIdx].sourceMode.width);
                }
            }

            UINT32 sdcFlags = SDC_APPLY | SDC_USE_SUPPLIED_DISPLAY_CONFIG | SDC_ALLOW_CHANGES;
            if (saveToDatabase) sdcFlags |= SDC_SAVE_TO_DATABASE;

            LONG rc = SetDisplayConfig(
                static_cast<UINT32>(physPaths.size()), physPaths.data(),
                static_cast<UINT32>(newModes.size()), newModes.data(),
                sdcFlags);

            if (rc != ERROR_SUCCESS && rc != ERROR_ACCESS_DENIED)
            {
                // Fallback: let Windows CCD renegotiate target timings while keeping exact source positions
                std::vector<DISPLAYCONFIG_MODE_INFO> srcOnlyModes;
                std::unordered_map<UINT32, UINT32> srcRemap;
                for (auto& p : physPaths)
                {
                    UINT32 smIdx = p.sourceInfo.modeInfoIdx;
                    if (smIdx != DISPLAYCONFIG_PATH_MODE_IDX_INVALID && smIdx < newModes.size())
                    {
                        auto it = srcRemap.find(smIdx);
                        if (it != srcRemap.end())
                        {
                            p.sourceInfo.modeInfoIdx = it->second;
                        }
                        else
                        {
                            UINT32 ni = static_cast<UINT32>(srcOnlyModes.size());
                            srcOnlyModes.push_back(newModes[smIdx]);
                            srcRemap[smIdx] = ni;
                            p.sourceInfo.modeInfoIdx = ni;
                        }
                    }
                    p.targetInfo.modeInfoIdx = DISPLAYCONFIG_PATH_MODE_IDX_INVALID;
                    p.targetInfo.refreshRate.Numerator = 0;
                    p.targetInfo.refreshRate.Denominator = 0;
                    p.targetInfo.scanLineOrdering = DISPLAYCONFIG_SCANLINE_ORDERING_UNSPECIFIED;
                }
                rc = SetDisplayConfig(
                    static_cast<UINT32>(physPaths.size()), physPaths.data(),
                    static_cast<UINT32>(srcOnlyModes.size()), srcOnlyModes.empty() ? nullptr : srcOnlyModes.data(),
                    sdcFlags);
            }

            if (rc != ERROR_SUCCESS && rc != ERROR_ACCESS_DENIED && reactivatedFromAllPaths)
            {
                // Fallback 2: clear all source/target modes so Windows negotiates native physical modes cleanly
                for (auto& p : physPaths)
                {
                    p.sourceInfo.modeInfoIdx = DISPLAYCONFIG_PATH_MODE_IDX_INVALID;
                    p.targetInfo.modeInfoIdx = DISPLAYCONFIG_PATH_MODE_IDX_INVALID;
                    p.targetInfo.rotation = DISPLAYCONFIG_ROTATION_IDENTITY;
                }
                rc = SetDisplayConfig(
                    static_cast<UINT32>(physPaths.size()), physPaths.data(),
                    0, nullptr,
                    sdcFlags);
            }

            if (rc != ERROR_SUCCESS && reactivatedFromAllPaths)
            {
                // Fallback 3: restore exact pre-session Windows Display Database topology
                rc = SetDisplayConfig(0, nullptr, 0, nullptr, SDC_APPLY | SDC_USE_DATABASE_CURRENT);
                OSM_LOG_WARN("DetachVirtualDisplaysCcd fell back to SDC_USE_DATABASE_CURRENT (rc=%ld)", rc);
            }

            if (rc == ERROR_SUCCESS)
            {
                OSM_LOG_INFO("CCD detached %zu virtual display(s) and restored %zu physical display(s) (reactivated=%d, saveDb=%d)",
                             virtCount, physPaths.size(), reactivatedFromAllPaths ? 1 : 0, saveToDatabase ? 1 : 0);
                return true;
            }
            OSM_LOG_WARN("DetachVirtualDisplaysCcd SetDisplayConfig failed (rc=%ld, virt=%zu, phys=%zu)",
                         rc, virtCount, physPaths.size());
            return false;
        }

        // Read-only probe for an active OR available (targetAvailable == TRUE) Osmium/MttVDD CCD path.
        // Used by single-shot activation so we skip the redundant first SetDisplayConfig (Extend mode)
        // and let CommitVirtualDisplayTopologyCcd activate + size + orient + position in ONE atomic call!
        bool FindVirtualDisplayTargetCcd(std::wstring& outVirtGdi, bool* outAlreadyActive = nullptr)
        {
            outVirtGdi.clear();
            if (outAlreadyActive) *outAlreadyActive = false;

            std::vector<DISPLAYCONFIG_PATH_INFO> activePaths;
            std::vector<DISPLAYCONFIG_MODE_INFO> activeModes;
            if (QueryCcdConfig(QDC_ONLY_ACTIVE_PATHS, activePaths, activeModes))
            {
                for (const auto& p : activePaths)
                {
                    std::wstring gdi;
                    if (IsCcdPathOsmiumVirtual(p, &gdi) && !gdi.empty())
                    {
                        outVirtGdi = gdi;
                        if (outAlreadyActive) *outAlreadyActive = true;
                        return true;
                    }
                }
            }

            std::vector<DISPLAYCONFIG_PATH_INFO> allPaths;
            std::vector<DISPLAYCONFIG_MODE_INFO> allModes;
            if (!QueryCcdConfig(QDC_ALL_PATHS, allPaths, allModes))
            {
                return false;
            }

            const DISPLAYCONFIG_PATH_INFO* bestVirt = nullptr;
            std::wstring bestGdi;
            for (const auto& p : allPaths)
            {
                if (!p.targetInfo.targetAvailable) continue;
                std::wstring gdi;
                if (!IsCcdPathOsmiumVirtual(p, &gdi) || gdi.empty()) continue;
                if (!bestVirt || p.sourceInfo.id < bestVirt->sourceInfo.id)
                {
                    bestVirt = &p;
                    bestGdi = gdi;
                    if (p.sourceInfo.id == 0) break;
                }
            }
            if (bestVirt && !bestGdi.empty())
            {
                outVirtGdi = bestGdi;
                return true;
            }
            return false;
        }

        // Finds an active or available Osmium/MttVDD CCD path and activates it if disconnected.
        bool ActivateVirtualDisplayPathCcd(std::wstring& outVirtGdi)
        {
            outVirtGdi.clear();

            // First check if already active
            std::vector<DISPLAYCONFIG_PATH_INFO> activePaths;
            std::vector<DISPLAYCONFIG_MODE_INFO> activeModes;
            if (QueryCcdConfig(QDC_ONLY_ACTIVE_PATHS, activePaths, activeModes))
            {
                for (const auto& p : activePaths)
                {
                    std::wstring gdi;
                    if (IsCcdPathOsmiumVirtual(p, &gdi) && !gdi.empty())
                    {
                        outVirtGdi = gdi;
                        return true;
                    }
                }
            }

            // Not active yet -> search QDC_ALL_PATHS for an available (targetAvailable == TRUE) virtual path
            std::vector<DISPLAYCONFIG_PATH_INFO> allPaths;
            std::vector<DISPLAYCONFIG_MODE_INFO> allModes;
            if (!QueryCcdConfig(QDC_ALL_PATHS, allPaths, allModes))
            {
                return false;
            }

            const DISPLAYCONFIG_PATH_INFO* bestVirt = nullptr;
            for (const auto& p : allPaths)
            {
                if (!p.targetInfo.targetAvailable) continue;
                if (!IsCcdPathOsmiumVirtual(p)) continue;
                if (!bestVirt || p.sourceInfo.id < bestVirt->sourceInfo.id)
                {
                    bestVirt = &p;
                    if (p.sourceInfo.id == 0) break;
                }
            }
            if (!bestVirt)
            {
                return false;
            }

            DISPLAYCONFIG_PATH_INFO addPath = *bestVirt;
            addPath.flags |= DISPLAYCONFIG_PATH_ACTIVE;
            addPath.sourceInfo.modeInfoIdx = DISPLAYCONFIG_PATH_MODE_IDX_INVALID;
            addPath.targetInfo.modeInfoIdx = DISPLAYCONFIG_PATH_MODE_IDX_INVALID;
            addPath.targetInfo.rotation = DISPLAYCONFIG_ROTATION_IDENTITY;
            addPath.targetInfo.scaling = DISPLAYCONFIG_SCALING_PREFERRED;
            addPath.targetInfo.refreshRate.Numerator = 0;
            addPath.targetInfo.refreshRate.Denominator = 0;
            addPath.targetInfo.scanLineOrdering = DISPLAYCONFIG_SCANLINE_ORDERING_UNSPECIFIED;

            std::vector<DISPLAYCONFIG_PATH_INFO> stagePaths = activePaths;
            stagePaths.push_back(addPath);

            LONG rc = SetDisplayConfig(
                static_cast<UINT32>(stagePaths.size()), stagePaths.data(),
                static_cast<UINT32>(activeModes.size()), activeModes.empty() ? nullptr : activeModes.data(),
                SDC_APPLY | SDC_USE_SUPPLIED_DISPLAY_CONFIG | SDC_ALLOW_CHANGES);

            if (rc != ERROR_SUCCESS && rc != ERROR_ACCESS_DENIED)
            {
                // Retry letting Windows pick modes cleanly for all targets
                std::vector<DISPLAYCONFIG_MODE_INFO> srcOnlyModes;
                std::unordered_map<UINT32, UINT32> srcRemap;
                for (auto& p : stagePaths)
                {
                    UINT32 smIdx = p.sourceInfo.modeInfoIdx;
                    if (smIdx != DISPLAYCONFIG_PATH_MODE_IDX_INVALID && smIdx < activeModes.size())
                    {
                        auto it = srcRemap.find(smIdx);
                        if (it != srcRemap.end())
                        {
                            p.sourceInfo.modeInfoIdx = it->second;
                        }
                        else
                        {
                            UINT32 ni = static_cast<UINT32>(srcOnlyModes.size());
                            srcOnlyModes.push_back(activeModes[smIdx]);
                            srcRemap[smIdx] = ni;
                            p.sourceInfo.modeInfoIdx = ni;
                        }
                    }
                    p.targetInfo.modeInfoIdx = DISPLAYCONFIG_PATH_MODE_IDX_INVALID;
                    p.targetInfo.refreshRate.Numerator = 0;
                    p.targetInfo.refreshRate.Denominator = 0;
                    p.targetInfo.scanLineOrdering = DISPLAYCONFIG_SCANLINE_ORDERING_UNSPECIFIED;
                }
                rc = SetDisplayConfig(
                    static_cast<UINT32>(stagePaths.size()), stagePaths.data(),
                    static_cast<UINT32>(srcOnlyModes.size()), srcOnlyModes.empty() ? nullptr : srcOnlyModes.data(),
                    SDC_APPLY | SDC_USE_SUPPLIED_DISPLAY_CONFIG | SDC_ALLOW_CHANGES);
            }

            if (rc != ERROR_SUCCESS)
            {
                OSM_LOG_WARN("ActivateVirtualDisplayPathCcd SetDisplayConfig failed (rc=%ld)", rc);
                return false;
            }

            for (int attempt = 0; attempt < 40; ++attempt)
            {
                std::vector<DISPLAYCONFIG_PATH_INFO> curPaths;
                std::vector<DISPLAYCONFIG_MODE_INFO> curModes;
                if (QueryCcdConfig(QDC_ONLY_ACTIVE_PATHS, curPaths, curModes))
                {
                    for (const auto& p : curPaths)
                    {
                        std::wstring gdi;
                        if (IsCcdPathOsmiumVirtual(p, &gdi) && !gdi.empty())
                        {
                            outVirtGdi = gdi;
                            return true;
                        }
                    }
                }
                Sleep(25);
            }
            return false;
        }

        // Atomically sets virtual display mode/orientation and commits the chosen projection mode:
        //   projectionMode == 0 (VirtualOnly, default): activates ONLY the virtual display at (0,0)
        //     -> guaranteed Primary, migrates all open windows onto Super Display, and guarantees
        //     all newly launched apps open on Super Display instead of another physical screen.
        //   projectionMode == 1 (Clone / Duplicate): attempts cross-adapter clone with the primary
        //     physical monitor at (0,0), falling back cleanly to VirtualOnly if WDDM rejects clone.
        //   projectionMode == 2 (ExtendPrimary): virtual primary at (0,0) + physical displays shifted right.
        bool CommitVirtualDisplayTopologyCcd(const VirtualDisplayTopologyPlan& plan, int32_t projectionMode = 0)
        {
            std::vector<DISPLAYCONFIG_PATH_INFO> paths;
            std::vector<DISPLAYCONFIG_MODE_INFO> modes;
            if (!QueryCcdConfig(QDC_ONLY_ACTIVE_PATHS, paths, modes))
            {
                return false;
            }

            int virtIdx = -1;
            std::vector<std::wstring> pathGdis(paths.size());
            size_t activePhysCount = 0;
            for (size_t i = 0; i < paths.size(); ++i)
            {
                std::wstring gdi;
                const bool isVirt = IsCcdPathOsmiumVirtual(paths[i], &gdi);
                pathGdis[i] = gdi;
                if (isVirt)
                {
                    if (plan.virtualPrimary.gdiDeviceName.empty() ||
                        _wcsicmp(gdi.c_str(), plan.virtualPrimary.gdiDeviceName.c_str()) == 0)
                    {
                        virtIdx = static_cast<int>(i);
                    }
                }
                else
                {
                    ++activePhysCount;
                }
            }
            if (virtIdx < 0)
            {
                for (size_t i = 0; i < paths.size(); ++i)
                {
                    if (IsCcdPathOsmiumVirtual(paths[i]))
                    {
                        virtIdx = static_cast<int>(i);
                        break;
                    }
                }
            }
            if (virtIdx < 0)
            {
                // Single-shot atomic activation: pull the newly plugged-in inactive virtual path
                // directly from QDC_ALL_PATHS so activation + mode/orientation + VirtualOnly/Extend
                // commit in ONE SetDisplayConfig call (eliminating 1 full DWM modeset & flicker!).
                std::vector<DISPLAYCONFIG_PATH_INFO> allPaths;
                std::vector<DISPLAYCONFIG_MODE_INFO> allModes;
                if (QueryCcdConfig(QDC_ALL_PATHS, allPaths, allModes))
                {
                    const DISPLAYCONFIG_PATH_INFO* bestVirt = nullptr;
                    std::wstring bestGdi;
                    for (const auto& ap : allPaths)
                    {
                        if (!ap.targetInfo.targetAvailable) continue;
                        std::wstring gdi;
                        if (!IsCcdPathOsmiumVirtual(ap, &gdi)) continue;
                        if (!plan.virtualPrimary.gdiDeviceName.empty() &&
                            _wcsicmp(gdi.c_str(), plan.virtualPrimary.gdiDeviceName.c_str()) == 0)
                        {
                            bestVirt = &ap;
                            bestGdi = gdi;
                            break;
                        }
                        if (!bestVirt || ap.sourceInfo.id < bestVirt->sourceInfo.id)
                        {
                            bestVirt = &ap;
                            bestGdi = gdi;
                        }
                    }
                    if (bestVirt)
                    {
                        DISPLAYCONFIG_PATH_INFO addPath = *bestVirt;
                        addPath.flags |= DISPLAYCONFIG_PATH_ACTIVE;
                        addPath.sourceInfo.modeInfoIdx = DISPLAYCONFIG_PATH_MODE_IDX_INVALID;
                        addPath.targetInfo.modeInfoIdx = DISPLAYCONFIG_PATH_MODE_IDX_INVALID;
                        addPath.targetInfo.rotation = DISPLAYCONFIG_ROTATION_IDENTITY;
                        addPath.targetInfo.scaling = DISPLAYCONFIG_SCALING_PREFERRED;
                        addPath.targetInfo.refreshRate.Numerator = 0;
                        addPath.targetInfo.refreshRate.Denominator = 0;
                        addPath.targetInfo.scanLineOrdering = DISPLAYCONFIG_SCANLINE_ORDERING_UNSPECIFIED;
                        virtIdx = static_cast<int>(paths.size());
                        paths.push_back(addPath);
                        pathGdis.push_back(bestGdi);
                    }
                }
            }
            if (virtIdx < 0)
            {
                OSM_LOG_WARN("CommitVirtualDisplayTopologyCcd: virtual path not available in active or all CCD paths");
                return false;
            }

            // If switching from VirtualOnly -> Clone/ExtendPrimary, re-attach available physical paths from QDC_ALL_PATHS.
            const int32_t effProjMode = plan.virtualPrimary.isPrimary ? std::clamp(projectionMode, 0, 2) : 2;
            if (effProjMode != 0 && activePhysCount == 0)
            {
                std::vector<DISPLAYCONFIG_PATH_INFO> allPaths;
                std::vector<DISPLAYCONFIG_MODE_INFO> allModes;
                if (QueryCcdConfig(QDC_ALL_PATHS, allPaths, allModes))
                {
                    struct TargetKey
                    {
                        LUID adapterId;
                        UINT32 targetId;
                        bool operator==(const TargetKey& o) const
                        {
                            return adapterId.LowPart == o.adapterId.LowPart &&
                                   adapterId.HighPart == o.adapterId.HighPart &&
                                   targetId == o.targetId;
                        }
                    };
                    std::vector<TargetKey> seenTargets;
                    std::vector<std::pair<LUID, UINT32>> usedSources;
                    auto sourceUsed = [&](LUID aid, UINT32 sid) -> bool
                    {
                        for (const auto& s : usedSources)
                        {
                            if (s.first.LowPart == aid.LowPart && s.first.HighPart == aid.HighPart && s.second == sid)
                                return true;
                        }
                        return false;
                    };
                    for (const auto& ap : allPaths)
                    {
                        if (!ap.targetInfo.targetAvailable) continue;
                        if (IsCcdPathOsmiumVirtual(ap)) continue;
                        TargetKey tk{ap.targetInfo.adapterId, ap.targetInfo.id};
                        if (std::find(seenTargets.begin(), seenTargets.end(), tk) != seenTargets.end()) continue;
                        if (sourceUsed(ap.sourceInfo.adapterId, ap.sourceInfo.id)) continue;

                        DISPLAYCONFIG_PATH_INFO rp = ap;
                        rp.flags |= DISPLAYCONFIG_PATH_ACTIVE;
                        rp.sourceInfo.modeInfoIdx = DISPLAYCONFIG_PATH_MODE_IDX_INVALID;
                        rp.targetInfo.modeInfoIdx = DISPLAYCONFIG_PATH_MODE_IDX_INVALID;
                        rp.targetInfo.refreshRate.Numerator = 0;
                        rp.targetInfo.refreshRate.Denominator = 0;
                        rp.targetInfo.scanLineOrdering = DISPLAYCONFIG_SCANLINE_ORDERING_UNSPECIFIED;

                        std::wstring gdi = GetCcdSourceGdiName(rp);
                        for (const auto& pm : plan.physicalExtended)
                        {
                            if (_wcsicmp(pm.gdiDeviceName.c_str(), gdi.c_str()) == 0)
                            {
                                DISPLAYCONFIG_MODE_INFO sm{};
                                sm.infoType = DISPLAYCONFIG_MODE_INFO_TYPE_SOURCE;
                                sm.id = rp.sourceInfo.id;
                                sm.adapterId = rp.sourceInfo.adapterId;
                                sm.sourceMode.width = static_cast<UINT32>(std::max(640, pm.width));
                                sm.sourceMode.height = static_cast<UINT32>(std::max(480, pm.height));
                                sm.sourceMode.pixelFormat = DISPLAYCONFIG_PIXELFORMAT_32BPP;
                                sm.sourceMode.position.x = pm.left;
                                sm.sourceMode.position.y = pm.top;
                                rp.sourceInfo.modeInfoIdx = static_cast<UINT32>(modes.size());
                                modes.push_back(sm);
                                rp.targetInfo.rotation = static_cast<DISPLAYCONFIG_ROTATION>(std::clamp(pm.orientation, 0, 3) + 1);
                                break;
                            }
                        }
                        paths.push_back(rp);
                        pathGdis.push_back(gdi);
                        seenTargets.push_back(tk);
                        usedSources.emplace_back(ap.sourceInfo.adapterId, ap.sourceInfo.id);
                    }
                }
            }

            // Ensure the virtual display has a valid source mode slot
            auto& vp = paths[static_cast<size_t>(virtIdx)];
            if (vp.sourceInfo.modeInfoIdx == DISPLAYCONFIG_PATH_MODE_IDX_INVALID ||
                vp.sourceInfo.modeInfoIdx >= modes.size() ||
                modes[vp.sourceInfo.modeInfoIdx].infoType != DISPLAYCONFIG_MODE_INFO_TYPE_SOURCE)
            {
                DISPLAYCONFIG_MODE_INFO sm{};
                sm.infoType = DISPLAYCONFIG_MODE_INFO_TYPE_SOURCE;
                sm.id = vp.sourceInfo.id;
                sm.adapterId = vp.sourceInfo.adapterId;
                sm.sourceMode.pixelFormat = DISPLAYCONFIG_PIXELFORMAT_32BPP;
                vp.sourceInfo.modeInfoIdx = static_cast<UINT32>(modes.size());
                modes.push_back(sm);
            }

            // Verify at least one physical monitor touches the virtual display along a positive edge
            DisplayMonitorSnapshot virtTarget = plan.virtualPrimary;
            std::vector<DisplayMonitorSnapshot> physTargets = plan.physicalExtended;
            if (virtTarget.isPrimary && !physTargets.empty())
            {
                bool anyTouchesVirt = false;
                for (const auto& pm : physTargets)
                {
                    if (MonitorsShareEdge(virtTarget, pm))
                    {
                        anyTouchesVirt = true;
                        break;
                    }
                }
                if (!anyTouchesVirt)
                {
                    // Align the leftmost physical monitor vertically with [0, effH) so Windows CCD accepts the layout
                    size_t leftIdx = 0;
                    for (size_t i = 1; i < physTargets.size(); ++i)
                    {
                        if (physTargets[i].left < physTargets[leftIdx].left) leftIdx = i;
                    }
                    const int32_t fixDy = virtTarget.top - physTargets[leftIdx].top;
                    for (auto& pm : physTargets) pm.top += fixDy;
                }
            }
            else if (!virtTarget.isPrimary && !physTargets.empty())
            {
                bool anyTouchesVirt = false;
                size_t rightIdx = 0;
                for (size_t i = 0; i < physTargets.size(); ++i)
                {
                    if (MonitorsShareEdge(virtTarget, physTargets[i]))
                    {
                        anyTouchesVirt = true;
                        break;
                    }
                    if (physTargets[i].left + physTargets[i].width >
                        physTargets[rightIdx].left + physTargets[rightIdx].width)
                    {
                        rightIdx = i;
                    }
                }
                if (!anyTouchesVirt)
                {
                    virtTarget.left = physTargets[rightIdx].left + physTargets[rightIdx].width;
                    virtTarget.top = physTargets[rightIdx].top;
                }
            }

            // Update virtual source mode (position (0,0) atomically sets Primary in Windows CCD!)
            auto& vsm = modes[vp.sourceInfo.modeInfoIdx].sourceMode;
            vsm.width = static_cast<UINT32>(virtTarget.width);
            vsm.height = static_cast<UINT32>(virtTarget.height);
            vsm.position.x = virtTarget.left;
            vsm.position.y = virtTarget.top;
            vsm.pixelFormat = DISPLAYCONFIG_PIXELFORMAT_32BPP;

            // Update physical source positions (preserving exact physical sizes, orientations, and timings)
            int32_t maxRight = virtTarget.left + virtTarget.width;
            for (const auto& pm : physTargets)
            {
                maxRight = std::max(maxRight, pm.left + pm.width);
            }
            for (size_t i = 0; i < paths.size(); ++i)
            {
                if (static_cast<int>(i) == virtIdx) continue;
                UINT32 smIdx = paths[i].sourceInfo.modeInfoIdx;
                if (smIdx == DISPLAYCONFIG_PATH_MODE_IDX_INVALID || smIdx >= modes.size() ||
                    modes[smIdx].infoType != DISPLAYCONFIG_MODE_INFO_TYPE_SOURCE)
                {
                    continue;
                }
                bool matched = false;
                for (const auto& pm : physTargets)
                {
                    if (_wcsicmp(pm.gdiDeviceName.c_str(), pathGdis[i].c_str()) == 0)
                    {
                        modes[smIdx].sourceMode.position.x = pm.left;
                        modes[smIdx].sourceMode.position.y = pm.top;
                        matched = true;
                        break;
                    }
                }
                if (!matched)
                {
                    modes[smIdx].sourceMode.position.x = maxRight;
                    modes[smIdx].sourceMode.position.y = 0;
                    maxRight += static_cast<int32_t>(modes[smIdx].sourceMode.width);
                }
            }

            // Choose virtual display rotation:
            // Only skip DWM rotation when MttVDD natively exposes the exact portrait dimensions at DMDO_DEFAULT.
            // Because our vdd_settings.xml exposes clean landscape base modes, portrait orientations (1/3) use
            // DISPLAYCONFIG_ROTATION_ROTATE90 / ROTATE270 so Windows CCD never confuses landscape vs portrait modes.
            const bool nativeMatch = DisplaySupportsMode(
                pathGdis[static_cast<size_t>(virtIdx)].c_str(),
                plan.virtualPrimary.width,
                plan.virtualPrimary.height,
                /*nativeOnly=*/true);
            const DISPLAYCONFIG_ROTATION requestedRot =
                static_cast<DISPLAYCONFIG_ROTATION>(std::clamp(plan.virtualPrimary.orientation, 0, 3) + 1);
            const DISPLAYCONFIG_ROTATION primaryRot =
                ((plan.virtualPrimary.orientation == 1 || plan.virtualPrimary.orientation == 3) && nativeMatch)
                    ? DISPLAYCONFIG_ROTATION_IDENTITY
                    : requestedRot;

            auto tryApplyPathSet = [&](std::vector<DISPLAYCONFIG_PATH_INFO> pCopy, int vIndexInCopy,
                                       DISPLAYCONFIG_ROTATION rot, bool specifyHz, bool clearAllTargetModes,
                                       UINT32 extraSdcFlags = 0) -> LONG
            {
                auto& vPath = pCopy[static_cast<size_t>(vIndexInCopy)];
                vPath.flags |= DISPLAYCONFIG_PATH_ACTIVE;
                vPath.targetInfo.modeInfoIdx = DISPLAYCONFIG_PATH_MODE_IDX_INVALID;
                vPath.targetInfo.rotation = rot;
                vPath.targetInfo.scaling = DISPLAYCONFIG_SCALING_PREFERRED;
                if (specifyHz && plan.virtualPrimary.refreshRateHz >= 30)
                {
                    vPath.targetInfo.refreshRate.Numerator = static_cast<UINT32>(plan.virtualPrimary.refreshRateHz);
                    vPath.targetInfo.refreshRate.Denominator = 1;
                    vPath.targetInfo.scanLineOrdering = DISPLAYCONFIG_SCANLINE_ORDERING_PROGRESSIVE;
                }
                else
                {
                    vPath.targetInfo.refreshRate.Numerator = 0;
                    vPath.targetInfo.refreshRate.Denominator = 0;
                    vPath.targetInfo.scanLineOrdering = DISPLAYCONFIG_SCANLINE_ORDERING_UNSPECIFIED;
                }
                if (clearAllTargetModes)
                {
                    for (auto& p : pCopy)
                    {
                        p.targetInfo.modeInfoIdx = DISPLAYCONFIG_PATH_MODE_IDX_INVALID;
                        p.targetInfo.refreshRate.Numerator = 0;
                        p.targetInfo.refreshRate.Denominator = 0;
                        p.targetInfo.scanLineOrdering = DISPLAYCONFIG_SCANLINE_ORDERING_UNSPECIFIED;
                    }
                }

                // Repack modeInfoArray so no unreferenced/orphaned target modes remain
                std::vector<DISPLAYCONFIG_MODE_INFO> mCopy;
                std::unordered_map<UINT32, UINT32> remap;
                auto packIdx = [&](UINT32 oldIdx) -> UINT32
                {
                    if (oldIdx == DISPLAYCONFIG_PATH_MODE_IDX_INVALID || oldIdx >= modes.size())
                    {
                        return DISPLAYCONFIG_PATH_MODE_IDX_INVALID;
                    }
                    auto it = remap.find(oldIdx);
                    if (it != remap.end()) return it->second;
                    UINT32 ni = static_cast<UINT32>(mCopy.size());
                    mCopy.push_back(modes[oldIdx]);
                    remap[oldIdx] = ni;
                    return ni;
                };
                for (auto& p : pCopy)
                {
                    p.sourceInfo.modeInfoIdx = packIdx(p.sourceInfo.modeInfoIdx);
                    p.targetInfo.modeInfoIdx = packIdx(p.targetInfo.modeInfoIdx);
                }

                // Deliberately omit SDC_SAVE_TO_DATABASE so a crash/power loss never leaves a temporary
                // remote virtual display persisted as the machine's permanent primary monitor.
                return SetDisplayConfig(
                    static_cast<UINT32>(pCopy.size()), pCopy.data(),
                    static_cast<UINT32>(mCopy.size()), mCopy.data(),
                    SDC_APPLY | SDC_USE_SUPPLIED_DISPLAY_CONFIG | SDC_ALLOW_CHANGES | extraSdcFlags);
            };

            auto runCascadeOnPaths = [&](const std::vector<DISPLAYCONFIG_PATH_INFO>& basePaths, int vIndexInBase,
                                         UINT32 extraSdcFlags = 0) -> LONG
            {
                LONG rc = tryApplyPathSet(basePaths, vIndexInBase, primaryRot, true, false, extraSdcFlags);
                if (rc != ERROR_SUCCESS && rc != ERROR_ACCESS_DENIED)
                    rc = tryApplyPathSet(basePaths, vIndexInBase, primaryRot, false, false, extraSdcFlags);
                if (rc != ERROR_SUCCESS && rc != ERROR_ACCESS_DENIED && primaryRot != requestedRot)
                    rc = tryApplyPathSet(basePaths, vIndexInBase, requestedRot, false, false, extraSdcFlags);
                if (rc != ERROR_SUCCESS && rc != ERROR_ACCESS_DENIED && requestedRot != DISPLAYCONFIG_ROTATION_IDENTITY)
                    rc = tryApplyPathSet(basePaths, vIndexInBase, DISPLAYCONFIG_ROTATION_IDENTITY, false, false, extraSdcFlags);
                if (rc != ERROR_SUCCESS && rc != ERROR_ACCESS_DENIED)
                    rc = tryApplyPathSet(basePaths, vIndexInBase, primaryRot, false, true, extraSdcFlags);
                return rc;
            };

            // Projection mode 1: Clone / Duplicate (virtual display + primary physical display at (0,0)).
            // If cross-adapter clone is rejected by Windows WDDM/CCD for this resolution, fall back
            // seamlessly to VirtualOnly (mode 0) so all windows still live on the Super Display!
            if (effProjMode == 1 && paths.size() > 1)
            {
                int physPrimaryIdx = -1;
                for (size_t i = 0; i < paths.size(); ++i)
                {
                    if (static_cast<int>(i) == virtIdx) continue;
                    physPrimaryIdx = static_cast<int>(i);
                    break;
                }
                if (physPrimaryIdx >= 0)
                {
                    std::vector<DISPLAYCONFIG_PATH_INFO> clonePaths;
                    clonePaths.push_back(paths[static_cast<size_t>(virtIdx)]);
                    clonePaths.push_back(paths[static_cast<size_t>(physPrimaryIdx)]);
                    // Set both paths to desktop origin (0,0) with matching virtual desktop source size
                    auto origPhysModeIdx = clonePaths[1].sourceInfo.modeInfoIdx;
                    DISPLAYCONFIG_MODE_INFO clonedPhysSource{};
                    clonedPhysSource.infoType = DISPLAYCONFIG_MODE_INFO_TYPE_SOURCE;
                    clonedPhysSource.id = clonePaths[1].sourceInfo.id;
                    clonedPhysSource.adapterId = clonePaths[1].sourceInfo.adapterId;
                    clonedPhysSource.sourceMode.width = static_cast<UINT32>(plan.virtualPrimary.width);
                    clonedPhysSource.sourceMode.height = static_cast<UINT32>(plan.virtualPrimary.height);
                    clonedPhysSource.sourceMode.position.x = 0;
                    clonedPhysSource.sourceMode.position.y = 0;
                    clonedPhysSource.sourceMode.pixelFormat = DISPLAYCONFIG_PIXELFORMAT_32BPP;
                    clonePaths[1].sourceInfo.modeInfoIdx = static_cast<UINT32>(modes.size());
                    modes.push_back(clonedPhysSource);
                    clonePaths[1].targetInfo.modeInfoIdx = DISPLAYCONFIG_PATH_MODE_IDX_INVALID;
                    clonePaths[1].targetInfo.scaling = DISPLAYCONFIG_SCALING_CENTERED;

                    LONG cloneRc = runCascadeOnPaths(clonePaths, 0, SDC_VIRTUAL_MODE_AWARE);
                    if (cloneRc != ERROR_SUCCESS)
                    {
                        clonePaths[1].sourceInfo.modeInfoIdx = origPhysModeIdx;
                        if (origPhysModeIdx != DISPLAYCONFIG_PATH_MODE_IDX_INVALID && origPhysModeIdx < modes.size())
                        {
                            modes[origPhysModeIdx].sourceMode.position.x = 0;
                            modes[origPhysModeIdx].sourceMode.position.y = 0;
                        }
                        cloneRc = runCascadeOnPaths(clonePaths, 0, 0);
                    }
                    if (cloneRc == ERROR_SUCCESS)
                    {
                        OSM_LOG_INFO("CommitVirtualDisplayTopologyCcd: Clone mode active (%dx%d)",
                                     plan.virtualPrimary.width, plan.virtualPrimary.height);
                        return true;
                    }
                    OSM_LOG_INFO("CommitVirtualDisplayTopologyCcd: cross-adapter Clone rejected (rc=%ld); falling back to VirtualOnly single-primary mode",
                                 cloneRc);
                    // Restore phys mode position before falling through
                    modes.pop_back();
                }
            }

            // Projection mode 0 (default) or Clone fallback: VirtualOnly single-primary display.
            if (effProjMode == 0 || effProjMode == 1)
            {
                std::vector<DISPLAYCONFIG_PATH_INFO> vOnlyPaths;
                vOnlyPaths.push_back(paths[static_cast<size_t>(virtIdx)]);
                LONG vOnlyRc = runCascadeOnPaths(vOnlyPaths, 0, 0);
                if (vOnlyRc != ERROR_SUCCESS && vOnlyRc != ERROR_ACCESS_DENIED)
                {
                    vOnlyRc = runCascadeOnPaths(vOnlyPaths, 0, SDC_VIRTUAL_MODE_AWARE);
                }
                if (vOnlyRc == ERROR_SUCCESS)
                {
                    OSM_LOG_INFO("CommitVirtualDisplayTopologyCcd: VirtualOnly primary active (%dx%d@%dHz, orient=%d)",
                                 plan.virtualPrimary.width, plan.virtualPrimary.height,
                                 plan.virtualPrimary.refreshRateHz, plan.virtualPrimary.orientation);
                    return true;
                }
                OSM_LOG_WARN("CommitVirtualDisplayTopologyCcd: VirtualOnly failed (rc=%ld), falling back to ExtendPrimary",
                             vOnlyRc);
            }

            // Projection mode 2 (ExtendPrimary) or fallback from VirtualOnly
            LONG rc = runCascadeOnPaths(paths, virtIdx, 0);
            if (rc != ERROR_SUCCESS && rc != ERROR_ACCESS_DENIED)
            {
                rc = runCascadeOnPaths(paths, virtIdx, SDC_VIRTUAL_MODE_AWARE);
            }
            if (rc != ERROR_SUCCESS)
            {
                OSM_LOG_WARN("CommitVirtualDisplayTopologyCcd SetDisplayConfig failed (rc=%ld, proj=%d, target=%dx%d@%dHz, primary=%d)",
                             rc, effProjMode, plan.virtualPrimary.width, plan.virtualPrimary.height,
                             plan.virtualPrimary.refreshRateHz, plan.virtualPrimary.isPrimary ? 1 : 0);
                return false;
            }
            return true;
        }
    }

    VirtualDisplayManager::~VirtualDisplayManager()
    {
        DeactivateAndRestore();
    }

    bool VirtualDisplayManager::IsDriverAvailable()
    {
        constexpr size_t kHwIdCount = sizeof(kCompatibleVddHwIds) / sizeof(kCompatibleVddHwIds[0]);
        size_t matchedIdx = 0;
        bool running = false;
        if (!DriverSetupHelper::FindFirstInstalledDevice(
                kCompatibleVddHwIds, kHwIdCount, &DriverSetupHelper::kDisplayClassGuid, &matchedIdx, &running))
        {
            return false;
        }
        if (running) return true;
        // If MttVDD was previously disabled/offline, we can cleanly re-enable it via OsmiumSvc or elevation.
        if (_wcsicmp(kCompatibleVddHwIds[matchedIdx], kMttVddHwId) == 0 &&
            (DriverSetupHelper::IsProcessElevated() || IsOsmiumSysAgentPipeReachable()))
        {
            return true;
        }
        // Fallback check if another stopped device matched first while MttVDD is installed offline
        bool mttRunning = false;
        if (DriverSetupHelper::IsDeviceInstalled(kMttVddHwId, &mttRunning, &DriverSetupHelper::kDisplayClassGuid))
        {
            return mttRunning || DriverSetupHelper::IsProcessElevated() || IsOsmiumSysAgentPipeReachable();
        }
        return false;
    }

    bool VirtualDisplayManager::EnsureDriverInstalled()
    {
        bool running = false;
        if (DriverSetupHelper::IsDeviceInstalled(OSMIUM_IDD_HARDWARE_ID, &running) && running)
        {
            return true;
        }

        std::wstring baseDir = DriverSetupHelper::GetDriversBaseDir();
        std::wstring osmInf = baseDir + L"\\osmium_idd\\osmium_idd.inf";
        std::wstring osmDll = baseDir + L"\\osmium_idd\\osmium_idd.dll";
        std::wstring osmCat = baseDir + L"\\osmium_idd\\osmium_idd.cat";
        if (GetFileAttributesW(osmInf.c_str()) != INVALID_FILE_ATTRIBUTES &&
            GetFileAttributesW(osmDll.c_str()) != INVALID_FILE_ATTRIBUTES)
        {
            if (DriverSetupHelper::InstallRootDriver(osmInf, OSMIUM_IDD_HARDWARE_ID, osmCat))
            {
                return true;
            }
        }

        // Signed MttVDD UMDF2 IddCx driver (works on Secure Boot Windows 10/11 without testsigning).
        // Write vdd_settings.xml and ensure ACL grants NT AUTHORITY\LOCAL SERVICE access BEFORE starting/restarting
        // the device, then control desktop attachment via Windows CCD (SetDisplayConfig) so no ghost display lingers!
        std::wstring mttConfigDir = ResolveMttVddConfigDir(true);
        WriteMttVddSettingsXml(mttConfigDir, 1, 1920, 1080, 60);

        auto parkMttVddOffline = []()
        {
            // Detach any auto-attached CCD path first so physical displays stay stable,
            // then physically PnP-disable Root\MttVDD so no ghost 5th monitor exists while idle.
            for (int i = 0; i < 15; ++i)
            {
                std::vector<DISPLAYCONFIG_PATH_INFO> curPaths;
                std::vector<DISPLAYCONFIG_MODE_INFO> curModes;
                if (QueryCcdConfig(QDC_ONLY_ACTIVE_PATHS, curPaths, curModes))
                {
                    bool foundVirt = false;
                    for (const auto& p : curPaths)
                    {
                        if (IsCcdPathOsmiumVirtual(p))
                        {
                            foundVirt = true;
                            break;
                        }
                    }
                    if (foundVirt)
                    {
                        DetachVirtualDisplaysCcd(nullptr, false);
                        break;
                    }
                }
                Sleep(80);
            }
            if (!DisableMttVddCleanly())
            {
                DriverSetupHelper::SetDeviceEnabled(kMttVddHwId, false);
            }
            OSM_LOG_INFO("EnsureDriverInstalled parked Root\\MttVDD in clean PnP-disabled standby state");
        };

        if (DriverSetupHelper::IsDeviceInstalled(kMttVddHwId, &running))
        {
            // Driver is already installed and vdd_settings.xml + ACLs are freshly written;
            // keep Root\MttVDD cleanly disabled until an active remote session requests Super Display.
            if (running)
            {
                parkMttVddOffline();
            }
            return true;
        }

        std::wstring mttInf = baseDir + L"\\mtt_vdd\\MttVDD.inf";
        std::wstring mttDll = baseDir + L"\\mtt_vdd\\MttVDD.dll";
        std::wstring mttCat = baseDir + L"\\mtt_vdd\\mttvdd.cat";
        if (GetFileAttributesW(mttInf.c_str()) != INVALID_FILE_ATTRIBUTES &&
            GetFileAttributesW(mttDll.c_str()) != INVALID_FILE_ATTRIBUTES)
        {
            if (DriverSetupHelper::InstallRootDriver(mttInf, kMttVddHwId, mttCat))
            {
                parkMttVddOffline();
                return true;
            }
        }

        return IsDriverAvailable();
    }

    bool VirtualDisplayManager::DetachIdleVirtualDisplays()
    {
        HANDLE hIdd = OpenOsmiumIddDeviceHandle();
        if (hIdd != INVALID_HANDLE_VALUE)
        {
            DWORD returned = 0;
            DeviceIoControl(hIdd, IOCTL_OSMIUM_IDD_DETACH_MONITOR, nullptr, 0, nullptr, 0, &returned, nullptr);
            CloseHandle(hIdd);
        }

        bool mttRunning = false;
        const bool mttInstalled = DriverSetupHelper::IsDeviceInstalled(
            kMttVddHwId, &mttRunning, &DriverSetupHelper::kDisplayClassGuid);
        bool anyVirtActive = false;
        {
            std::vector<DISPLAYCONFIG_PATH_INFO> curPaths;
            std::vector<DISPLAYCONFIG_MODE_INFO> curModes;
            if (QueryCcdConfig(QDC_ONLY_ACTIVE_PATHS, curPaths, curModes))
            {
                for (const auto& p : curPaths)
                {
                    if (IsCcdPathOsmiumVirtual(p))
                    {
                        anyVirtActive = true;
                        break;
                    }
                }
            }
        }

        if (!anyVirtActive && (!mttInstalled || !mttRunning))
        {
            // Still ensure OsmiumSvc releases any stale PID lease if we ever acquired one.
            return true;
        }

        bool ccdOk = true;
        if (anyVirtActive)
        {
            ccdOk = DetachVirtualDisplaysCcd(nullptr, false);
        }

        bool pnpOk = true;
        if (mttInstalled && mttRunning)
        {
            pnpOk = DisableMttVddCleanly();
        }

        // If CCD had no active paths left after PnP disable, recover from Windows display database.
        std::vector<DISPLAYCONFIG_PATH_INFO> afterPaths;
        std::vector<DISPLAYCONFIG_MODE_INFO> afterModes;
        if (!QueryCcdConfig(QDC_ONLY_ACTIVE_PATHS, afterPaths, afterModes) || afterPaths.empty())
        {
            SetDisplayConfig(0, nullptr, 0, nullptr, SDC_APPLY | SDC_USE_DATABASE_CURRENT);
        }

        return ccdOk && pnpOk;
    }

    std::string VirtualDisplayManager::BuildMttVddSettingsXmlContent(
        int monitorCount, int32_t reqW, int32_t reqH, int32_t reqHz, int* outTotalModes)
    {
        return BuildMttVddSettingsXmlInternal(monitorCount, reqW, reqH, reqHz, outTotalModes);
    }

    std::vector<DisplayMonitorSnapshot> VirtualDisplayManager::CompactPhysicalMonitors(
        const std::vector<DisplayMonitorSnapshot>& monitors)
    {
        return ComputeCompactPhysicalMonitors(monitors);
    }

    bool VirtualDisplayManager::UninstallDriver()
    {
        DetachIddVirtualMonitor();
        bool ok = true;
        if (DriverSetupHelper::IsDeviceInstalled(OSMIUM_IDD_HARDWARE_ID, nullptr))
        {
            ok = DriverSetupHelper::UninstallRootDriver(OSMIUM_IDD_HARDWARE_ID, OSMIUM_IDD_INF_NAME) && ok;
        }
        if (DriverSetupHelper::IsDeviceInstalled(kMttVddHwId, nullptr))
        {
            ok = DriverSetupHelper::UninstallRootDriver(kMttVddHwId, kMttVddInfName) && ok;
        }
        return ok;
    }

    VirtualDisplayTopologyPlan VirtualDisplayManager::ComputeVirtualPrimaryLayout(
        const std::vector<DisplayMonitorSnapshot>& physicalMonitors,
        const VirtualDisplayConfigRequest& request,
        const std::wstring& virtualGdiDeviceName)
    {
        VirtualDisplayTopologyPlan plan;
        int32_t baseW = std::clamp(request.width > 0 ? request.width : 1920, 640, 7680) & ~1;
        int32_t baseH = std::clamp(request.height > 0 ? request.height : 1080, 480, 4320) & ~1;
        const int32_t orient = std::clamp(request.orientation, 0, 3);
        const bool portraitOrient = (orient == 1 || orient == 3);

        // Ensure effective desktop geometry matches requested orientation:
        // If portrait orientation (90/270) is selected with landscape dims (e.g. 1920x1080),
        // effective desktop rect is 1080x1920; if landscape (0/180) with portrait dims, swap back.
        int32_t effW = baseW;
        int32_t effH = baseH;
        if (portraitOrient && effW > effH)
        {
            std::swap(effW, effH);
        }
        else if (!portraitOrient && effH > effW && request.orientation != 0)
        {
            std::swap(effW, effH);
        }

        int32_t dpiPct = kDpiScaleSteps[NearestDpiStepIndex(request.dpiScalePercent > 0 ? request.dpiScalePercent : 100)];
        int32_t hz = std::clamp(request.refreshRateHz > 0 ? request.refreshRateHz : 60, 30, 240);

        plan.virtualPrimary.gdiDeviceName = virtualGdiDeviceName;
        plan.virtualPrimary.width = effW;
        plan.virtualPrimary.height = effH;
        plan.virtualPrimary.refreshRateHz = hz;
        plan.virtualPrimary.orientation = orient;
        plan.virtualPrimary.dpiScalePercent = dpiPct;
        plan.virtualPrimary.isVirtual = true;

        std::vector<DisplayMonitorSnapshot> physOnly;
        physOnly.reserve(physicalMonitors.size());
        for (const auto& m : physicalMonitors)
        {
            if (!m.isVirtual && _wcsicmp(m.gdiDeviceName.c_str(), virtualGdiDeviceName.c_str()) != 0)
            {
                physOnly.push_back(m);
            }
        }

        if (physOnly.empty())
        {
            plan.virtualPrimary.left = 0;
            plan.virtualPrimary.top = 0;
            plan.virtualPrimary.isPrimary = true;
            return plan;
        }

        if (request.makePrimary)
        {
            plan.virtualPrimary.left = 0;
            plan.virtualPrimary.top = 0;
            plan.virtualPrimary.isPrimary = true;

            int32_t minPhysLeft = INT32_MAX;
            int32_t anchorTop = 0;
            for (const auto& m : physOnly)
            {
                minPhysLeft = std::min(minPhysLeft, m.left);
                if (m.isPrimary)
                {
                    anchorTop = m.top;
                }
            }

            // Place the entire physical monitor cluster immediately to the right of [0, effW),
            // shifting every physical monitor by the exact same (shiftX, shiftY) so all pairwise
            // relative positions, sizes, orientations, and DPI scales are 100% preserved!
            plan.uniformShiftX = effW - minPhysLeft;
            plan.uniformShiftY = -anchorTop;

            for (auto m : physOnly)
            {
                m.left += plan.uniformShiftX;
                m.top += plan.uniformShiftY;
                m.isPrimary = false;
                plan.physicalExtended.push_back(std::move(m));
            }
        }
        else
        {
            // Non-primary Extended Second Display mode: place the virtual screen touching the
            // rightmost physical monitor's actual top edge so Windows SetDisplayConfig never
            // rejects asymmetric multi-monitor layouts where primaryTop != rightmostMonitor.top.
            int32_t maxPhysRight = INT32_MIN;
            int32_t rightmostTop = 0;
            bool hasPrimary = false;
            for (const auto& m : physOnly)
            {
                const int32_t rightEdge = m.left + m.width;
                if (rightEdge > maxPhysRight)
                {
                    maxPhysRight = rightEdge;
                    rightmostTop = m.top;
                }
                if (m.isPrimary)
                {
                    hasPrimary = true;
                }
            }
            if (!hasPrimary) physOnly[0].isPrimary = true;

            plan.virtualPrimary.left = maxPhysRight;
            plan.virtualPrimary.top = rightmostTop;
            plan.virtualPrimary.isPrimary = false;
            plan.physicalExtended = std::move(physOnly);
        }

        return plan;
    }

    std::string VirtualDisplayManager::SerializeSnapshotJson(const std::vector<DisplayMonitorSnapshot>& monitors)
    {
        std::ostringstream oss;
        oss << "[";
        for (size_t i = 0; i < monitors.size(); ++i)
        {
            const auto& m = monitors[i];
            if (i > 0) oss << ",";
            oss << "{\"gdi\":\"" << EscapeJsonStr(WideToUtf8(m.gdiDeviceName)) << "\""
                << ",\"adapter\":\"" << EscapeJsonStr(WideToUtf8(m.adapterDeviceId)) << "\""
                << ",\"left\":" << m.left
                << ",\"top\":" << m.top
                << ",\"width\":" << m.width
                << ",\"height\":" << m.height
                << ",\"hz\":" << m.refreshRateHz
                << ",\"orient\":" << m.orientation
                << ",\"dpi\":" << m.dpiScalePercent
                << ",\"primary\":" << (m.isPrimary ? "true" : "false")
                << ",\"virtual\":" << (m.isVirtual ? "true" : "false")
                << "}";
        }
        oss << "]";
        return oss.str();
    }

    std::vector<DisplayMonitorSnapshot> VirtualDisplayManager::ParseSnapshotJson(const std::string& json)
    {
        std::vector<DisplayMonitorSnapshot> out;
        std::regex objRe(R"(\{[^}]*\})");
        auto parseIntField = [](const std::string& obj, const char* key, int32_t defVal) -> int32_t
        {
            std::regex re(std::string("\"") + key + R"("\s*:\s*(-?\d+))");
            std::smatch m;
            return std::regex_search(obj, m, re) ? static_cast<int32_t>(std::stoi(m[1].str())) : defVal;
        };
        auto parseStrField = [](const std::string& obj, const char* key) -> std::string
        {
            std::regex re(std::string("\"") + key + R"re("\s*:\s*"((?:\\.|[^"\\])*)")re");
            std::smatch m;
            return std::regex_search(obj, m, re) ? UnescapeJsonStr(m[1].str()) : std::string{};
        };
        auto parseBoolField = [](const std::string& obj, const char* key) -> bool
        {
            std::regex re(std::string("\"") + key + R"("\s*:\s*(true|false))");
            std::smatch m;
            return std::regex_search(obj, m, re) && m[1].str() == "true";
        };

        for (std::sregex_iterator it(json.begin(), json.end(), objRe), end; it != end; ++it)
        {
            const std::string obj = it->str();
            DisplayMonitorSnapshot snap{};
            snap.gdiDeviceName = Utf8ToWide(parseStrField(obj, "gdi"));
            if (snap.gdiDeviceName.empty()) continue;
            snap.adapterDeviceId = Utf8ToWide(parseStrField(obj, "adapter"));
            snap.left = parseIntField(obj, "left", 0);
            snap.top = parseIntField(obj, "top", 0);
            snap.width = parseIntField(obj, "width", 1920);
            snap.height = parseIntField(obj, "height", 1080);
            snap.refreshRateHz = parseIntField(obj, "hz", 60);
            snap.orientation = parseIntField(obj, "orient", 0);
            snap.dpiScalePercent = parseIntField(obj, "dpi", 100);
            snap.isPrimary = parseBoolField(obj, "primary");
            snap.isVirtual = parseBoolField(obj, "virtual");
            out.push_back(std::move(snap));
        }
        return out;
    }

    std::wstring VirtualDisplayManager::GetRecoveryJournalPath()
    {
        // Store recovery journal in C:\ProgramData\Osmium\vdd (shared ACL for SY/BA/AU) so BOTH
        // user-mode Osmium.exe AND OsmiumSvc / Session-1 SYSTEM agent can read/clean up after a force-kill.
        std::wstring vddDir = GetOsmiumVddDataDir();
        if (!vddDir.empty())
        {
            return vddDir + L"\\active_topology_snapshot.json";
        }
        return L"active_topology_snapshot.json";
    }

    std::wstring VirtualDisplayManager::GetLegacyRecoveryJournalPath()
    {
        wchar_t base[MAX_PATH]{};
        const int csidl = DriverSetupHelper::IsRunningAsSystem() ? CSIDL_COMMON_APPDATA : CSIDL_LOCAL_APPDATA;
        if (SUCCEEDED(SHGetFolderPathW(nullptr, csidl, nullptr, 0, base)) && base[0] != L'\0')
        {
            std::wstring dir = std::wstring(base) + L"\\Osmium";
            return dir + L"\\virtual_display_snapshot.json";
        }
        return {};
    }

    bool VirtualDisplayManager::HasRecoveryJournal()
    {
        std::wstring p = GetRecoveryJournalPath();
        if (!p.empty() && GetFileAttributesW(p.c_str()) != INVALID_FILE_ATTRIBUTES) return true;
        std::wstring leg = GetLegacyRecoveryJournalPath();
        return !leg.empty() && GetFileAttributesW(leg.c_str()) != INVALID_FILE_ATTRIBUTES;
    }

    bool VirtualDisplayManager::QueryMonitorDpiScalePercent(const wchar_t* gdiDeviceName, int32_t& outPercent)
    {
        outPercent = 100;
        LUID adapterId{};
        UINT32 sourceId = 0;
        if (!FindSourceAdapterAndId(gdiDeviceName, adapterId, sourceId)) return false;

        DisplayConfigSourceDpiScaleGet req{};
        req.header.type = static_cast<DISPLAYCONFIG_DEVICE_INFO_TYPE>(-3); // DISPLAYCONFIG_DEVICE_INFO_GET_DPI_SCALE
        req.header.size = sizeof(req);
        req.header.adapterId = adapterId;
        req.header.id = sourceId;
        if (DisplayConfigGetDeviceInfo(&req.header) != ERROR_SUCCESS) return false;

        // minScaleRel is negative offset from recommended index to 100% index:
        // recommendedIdx = -minScaleRel; currentIdx = recommendedIdx + curScaleRel
        int recIdx = std::clamp(-req.minScaleRel, 0, kDpiScaleStepCount - 1);
        int curIdx = std::clamp(recIdx + req.curScaleRel, 0, kDpiScaleStepCount - 1);
        outPercent = kDpiScaleSteps[curIdx];
        return true;
    }

    bool VirtualDisplayManager::ApplyMonitorDpiScalePercent(const wchar_t* gdiDeviceName, int32_t targetPercent)
    {
        LUID adapterId{};
        UINT32 sourceId = 0;
        if (!FindSourceAdapterAndId(gdiDeviceName, adapterId, sourceId)) return false;

        DisplayConfigSourceDpiScaleGet getReq{};
        getReq.header.type = static_cast<DISPLAYCONFIG_DEVICE_INFO_TYPE>(-3);
        getReq.header.size = sizeof(getReq);
        getReq.header.adapterId = adapterId;
        getReq.header.id = sourceId;
        if (DisplayConfigGetDeviceInfo(&getReq.header) != ERROR_SUCCESS) return false;

        int recIdx = std::clamp(-getReq.minScaleRel, 0, kDpiScaleStepCount - 1);
        int targetIdx = NearestDpiStepIndex(targetPercent);
        int32_t rel = std::clamp(targetIdx - recIdx, getReq.minScaleRel, getReq.maxScaleRel);

        DisplayConfigSourceDpiScaleSet setReq{};
        setReq.header.type = static_cast<DISPLAYCONFIG_DEVICE_INFO_TYPE>(-4); // DISPLAYCONFIG_DEVICE_INFO_SET_DPI_SCALE
        setReq.header.size = sizeof(setReq);
        setReq.header.adapterId = adapterId;
        setReq.header.id = sourceId;
        setReq.scaleRel = rel;
        return DisplayConfigSetDeviceInfo(&setReq.header) == ERROR_SUCCESS;
    }

    std::vector<DisplayMonitorSnapshot> VirtualDisplayManager::CaptureCurrentMonitors()
    {
        // Query active CCD paths ONCE and map GDI name -> (adapterId, sourceId) so multi-monitor
        // DPI lookup is O(N) instead of calling QueryDisplayConfig N times (O(N^2)).
        std::unordered_map<std::wstring, std::pair<LUID, UINT32>> sourceMap;
        {
            std::vector<DISPLAYCONFIG_PATH_INFO> ccdPaths;
            std::vector<DISPLAYCONFIG_MODE_INFO> ccdModes;
            if (QueryCcdConfig(QDC_ONLY_ACTIVE_PATHS, ccdPaths, ccdModes))
            {
                for (const auto& p : ccdPaths)
                {
                    std::wstring gdi = GetCcdSourceGdiName(p);
                    if (gdi.empty()) continue;
                    for (wchar_t& ch : gdi)
                    {
                        if (ch >= L'A' && ch <= L'Z') ch = static_cast<wchar_t>(ch - L'A' + L'a');
                    }
                    sourceMap.emplace(std::move(gdi), std::make_pair(p.sourceInfo.adapterId, p.sourceInfo.id));
                }
            }
        }

        std::vector<DisplayMonitorSnapshot> result;
        for (DWORD idx = 0;; ++idx)
        {
            DISPLAY_DEVICEW dd{};
            dd.cb = sizeof(dd);
            if (!EnumDisplayDevicesW(nullptr, idx, &dd, 0)) break;
            if ((dd.StateFlags & DISPLAY_DEVICE_ATTACHED_TO_DESKTOP) == 0) continue;

            DEVMODEW dm{};
            dm.dmSize = sizeof(dm);
            if (!EnumDisplaySettingsExW(dd.DeviceName, ENUM_CURRENT_SETTINGS, &dm, 0)) continue;

            DisplayMonitorSnapshot snap{};
            snap.gdiDeviceName = dd.DeviceName;
            snap.adapterDeviceId = std::wstring(dd.DeviceID) + L" " + dd.DeviceString;
            DISPLAY_DEVICEW mon{};
            mon.cb = sizeof(mon);
            std::wstring monitorId;
            if (EnumDisplayDevicesW(dd.DeviceName, 0, &mon, 0))
            {
                monitorId = mon.DeviceID;
            }
            snap.left = dm.dmPosition.x;
            snap.top = dm.dmPosition.y;
            snap.width = static_cast<int32_t>(dm.dmPelsWidth);
            snap.height = static_cast<int32_t>(dm.dmPelsHeight);
            snap.refreshRateHz = dm.dmDisplayFrequency > 1 ? static_cast<int32_t>(dm.dmDisplayFrequency) : 60;
            snap.orientation = static_cast<int32_t>(dm.dmDisplayOrientation);
            snap.isPrimary = (dd.StateFlags & DISPLAY_DEVICE_PRIMARY_DEVICE) != 0 ||
                             (snap.left == 0 && snap.top == 0);
            snap.isVirtual = IsVirtualDisplayAdapterString(snap.adapterDeviceId) ||
                             IsVirtualDisplayAdapterString(monitorId);

            std::wstring lowGdi = snap.gdiDeviceName;
            for (wchar_t& ch : lowGdi)
            {
                if (ch >= L'A' && ch <= L'Z') ch = static_cast<wchar_t>(ch - L'A' + L'a');
            }
            auto it = sourceMap.find(lowGdi);
            if (it != sourceMap.end())
            {
                DisplayConfigSourceDpiScaleGet req{};
                req.header.type = static_cast<DISPLAYCONFIG_DEVICE_INFO_TYPE>(-3);
                req.header.size = sizeof(req);
                req.header.adapterId = it->second.first;
                req.header.id = it->second.second;
                if (DisplayConfigGetDeviceInfo(&req.header) == ERROR_SUCCESS)
                {
                    int recIdx = std::clamp(-req.minScaleRel, 0, kDpiScaleStepCount - 1);
                    int curIdx = std::clamp(recIdx + req.curScaleRel, 0, kDpiScaleStepCount - 1);
                    snap.dpiScalePercent = kDpiScaleSteps[curIdx];
                }
            }
            else
            {
                QueryMonitorDpiScalePercent(dd.DeviceName, snap.dpiScalePercent);
            }
            result.push_back(std::move(snap));
        }
        return result;
    }

    bool VirtualDisplayManager::ApplyMonitorTopology(const std::vector<DisplayMonitorSnapshot>& desiredMonitors)
    {
        if (desiredMonitors.empty()) return false;
        bool stagedAny = false;

        for (const auto& target : desiredMonitors)
        {
            DEVMODEW dm{};
            dm.dmSize = sizeof(dm);
            if (!EnumDisplaySettingsExW(target.gdiDeviceName.c_str(), ENUM_CURRENT_SETTINGS, &dm, 0))
            {
                EnumDisplaySettingsExW(target.gdiDeviceName.c_str(), ENUM_REGISTRY_SETTINGS, &dm, 0);
                dm.dmSize = sizeof(dm);
            }

            dm.dmFields = DM_POSITION | DM_PELSWIDTH | DM_PELSHEIGHT | DM_DISPLAYORIENTATION | DM_DISPLAYFREQUENCY;
            dm.dmPosition.x = target.left;
            dm.dmPosition.y = target.top;
            dm.dmPelsWidth = static_cast<DWORD>(target.width);
            dm.dmPelsHeight = static_cast<DWORD>(target.height);
            dm.dmDisplayOrientation = static_cast<DWORD>(std::clamp(target.orientation, 0, 3));
            dm.dmDisplayFrequency = static_cast<DWORD>(std::max(30, target.refreshRateHz));

            DWORD flags = CDS_UPDATEREGISTRY | CDS_NORESET;
            if (target.isPrimary) flags |= CDS_SET_PRIMARY;

            LONG rc = ChangeDisplaySettingsExW(target.gdiDeviceName.c_str(), &dm, nullptr, flags, nullptr);
            if (rc != DISP_CHANGE_SUCCESSFUL)
            {
                // Retry without forcing refresh rate if the adapter reports a fixed vSync
                dm.dmFields = DM_POSITION | DM_PELSWIDTH | DM_PELSHEIGHT | DM_DISPLAYORIENTATION;
                rc = ChangeDisplaySettingsExW(target.gdiDeviceName.c_str(), &dm, nullptr, flags, nullptr);
            }
            if (rc == DISP_CHANGE_SUCCESSFUL) stagedAny = true;
        }

        if (!stagedAny) return false;
        LONG commitRc = ChangeDisplaySettingsExW(nullptr, nullptr, nullptr, 0, nullptr);
        return commitRc == DISP_CHANGE_SUCCESSFUL;
    }

    bool VirtualDisplayManager::AttachIddVirtualMonitor(int32_t width, int32_t height, int32_t hz, std::wstring& outGdiName)
    {
        outGdiName.clear();

        HANDLE hIdd = OpenOsmiumIddDeviceHandle();
        if (hIdd != INVALID_HANDLE_VALUE)
        {
            auto before = CaptureCurrentMonitors();
            OsmiumIddMonitorRequest req{};
            req.connectorIndex = 0;
            req.preferredWidth = static_cast<uint32_t>(std::clamp(width, 640, 7680));
            req.preferredHeight = static_cast<uint32_t>(std::clamp(height, 480, 4320));
            req.preferredRefreshHz = static_cast<uint32_t>(std::clamp(hz, 30, 240));
            req.extraModeCount = 2;
            req.extraModes[0] = {req.preferredWidth, req.preferredHeight, req.preferredRefreshHz};
            req.extraModes[1] = {req.preferredHeight, req.preferredWidth, req.preferredRefreshHz};

            DWORD returned = 0;
            BOOL ok = DeviceIoControl(
                hIdd, IOCTL_OSMIUM_IDD_ATTACH_MONITOR, &req, sizeof(req), nullptr, 0, &returned, nullptr);
            CloseHandle(hIdd);
            if (ok)
            {
                // Poll at 25ms up to 2.5s for PnP/DWM to attach the new DXGI/GDI output
                for (int attempt = 0; attempt < 100; ++attempt)
                {
                    if (FindVirtualDisplayTargetCcd(outGdiName) && !outGdiName.empty())
                    {
                        return true;
                    }
                    auto cur = CaptureCurrentMonitors();
                    for (const auto& m : cur)
                    {
                        if (m.isVirtual)
                        {
                            outGdiName = m.gdiDeviceName;
                            return true;
                        }
                        bool existedBefore = false;
                        for (const auto& b : before)
                        {
                            if (_wcsicmp(b.gdiDeviceName.c_str(), m.gdiDeviceName.c_str()) == 0)
                            {
                                existedBefore = true;
                                break;
                            }
                        }
                        if (!existedBefore)
                        {
                            outGdiName = m.gdiDeviceName;
                            return true;
                        }
                    }
                    Sleep(25);
                }
            }
        }

        // Signed MttVDD / IddCx on-demand hot-plug via PnP enable + single-shot Windows CCD.
        // At rest, Root\MttVDD stays PnP-disabled so ZERO ghost 5th monitor exists in Windows.
        // Whenever Super Virtual Display is requested, we write vdd_settings.xml FIRST, then ask
        // OsmiumSvc to ENABLE_VDD (or RESTART_VDD if a new custom resolution is needed) — which also
        // registers a PID watchdog lease so even force-killing Osmium.exe unplugs Root\MttVDD immediately!
        bool mttRunning = false;
        if (DriverSetupHelper::IsDeviceInstalled(kMttVddHwId, &mttRunning, &DriverSetupHelper::kDisplayClassGuid))
        {
            const int32_t reqW = std::clamp(width, 640, 7680) & ~1;
            const int32_t reqH = std::clamp(height, 480, 4320) & ~1;
            const int32_t landW = std::max(reqW, reqH);
            const int32_t landH = std::min(reqW, reqH);

            auto pollVirtualTargetAvailable = [&](int maxAttempts, int sleepMs) -> bool
            {
                for (int attempt = 0; attempt < maxAttempts; ++attempt)
                {
                    if (FindVirtualDisplayTargetCcd(outGdiName) && !outGdiName.empty())
                    {
                        return true;
                    }
                    if (attempt + 1 < maxAttempts) Sleep(sleepMs);
                }
                return false;
            };

            if (mttRunning)
            {
                // Always refresh the OsmiumSvc PID watchdog lease even when MttVDD was already running.
                SendVddServiceCommand("ENABLE_VDD", 2000);

                bool alreadyActive = false;
                if (FindVirtualDisplayTargetCcd(outGdiName, &alreadyActive) && !outGdiName.empty())
                {
                    std::wstring cfgDir = ResolveMttVddConfigDir(false);
                    bool modeSupported = DisplaySupportsMode(outGdiName.c_str(), reqW, reqH) ||
                                         DisplaySupportsMode(outGdiName.c_str(), landW, landH, /*nativeOnly=*/true);
                    if (!modeSupported && !alreadyActive)
                    {
                        // Inactive GDI outputs may report zero EnumDisplaySettingsEx modes before CCD activation;
                        // check whether the already-loaded vdd_settings.xml contains the requested mode.
                        modeSupported = XmlFileContainsMttMode(cfgDir, landW, landH);
                    }
                    if (modeSupported)
                    {
                        return true;
                    }

                    // Custom resolution not yet present in MttVDD's loaded vdd_settings.xml -> write + clean PnP restart
                    OSM_LOG_INFO("MttVDD %ls lacks mode %dx%d; updating vdd_settings.xml and restarting driver via PnP",
                                 outGdiName.c_str(), landW, landH);
                    WriteMttVddSettingsXml(cfgDir, 1, landW, landH, hz);
                    if (EnableMttVddCleanly(/*forceRestart=*/true))
                    {
                        if (pollVirtualTargetAvailable(80, 25))
                        {
                            return true;
                        }
                    }
                    else
                    {
                        OSM_LOG_WARN("MttVDD PnP restart unavailable (OsmiumSvc offline); continuing with existing modes on %ls",
                                     outGdiName.c_str());
                        return true;
                    }
                }
                else
                {
                    // Running device has no CCD target -> refresh XML + PnP restart
                    OSM_LOG_INFO("MttVDD running but CCD target unavailable; restarting via PnP");
                    std::wstring cfgDir = ResolveMttVddConfigDir(false);
                    WriteMttVddSettingsXml(cfgDir, 1, landW, landH, hz);
                    if (EnableMttVddCleanly(/*forceRestart=*/true))
                    {
                        if (pollVirtualTargetAvailable(80, 25))
                        {
                            return true;
                        }
                    }
                }
            }
            else
            {
                // Normal on-demand hot-plug from clean PnP-disabled standby: write exact target mode XML first,
                // then single PnP enable via OsmiumSvc (acquires PID lease) and poll QDC_ALL_PATHS at 25ms
                // so CommitVirtualDisplayTopologyCcd commits everything in ONE atomic SetDisplayConfig!
                const std::string chosenGpu = SelectPreferredMttVddGpuFriendlyName();
                OSM_LOG_INFO("Hot-plugging Root\\MttVDD on demand (%dx%d@%dHz, gpu='%s') via PnP enable",
                             landW, landH, hz, chosenGpu.c_str());
                std::wstring cfgDir = ResolveMttVddConfigDir(false);
                WriteMttVddSettingsXml(cfgDir, 1, landW, landH, hz, chosenGpu);
                if (EnableMttVddCleanly(/*forceRestart=*/false))
                {
                    if (pollVirtualTargetAvailable(72, 25))
                    {
                        return true;
                    }
                    bool afterRun = false;
                    uint32_t devSt = 0, devProb = 0;
                    DriverSetupHelper::GetDeviceStatus(
                        kMttVddHwId, &afterRun, &devSt, &devProb, &DriverSetupHelper::kDisplayClassGuid);
                    OSM_LOG_WARN("Root\\MttVDD enabled but no CCD target appeared within 1.8s (running=%d, status=0x%08X, problem=%u, gpu='%s')",
                                 afterRun ? 1 : 0, devSt, devProb, chosenGpu.c_str());
                    if (afterRun && chosenGpu != "default")
                    {
                        OSM_LOG_INFO("Retrying Root\\MttVDD with gpu='default' via clean PnP restart");
                        WriteMttVddSettingsXml(cfgDir, 1, landW, landH, hz, "default");
                        if (EnableMttVddCleanly(/*forceRestart=*/true))
                        {
                            if (pollVirtualTargetAvailable(80, 25))
                            {
                                return true;
                            }
                        }
                    }
                }
                else
                {
                    bool afterRun = false;
                    uint32_t devSt = 0, devProb = 0;
                    DriverSetupHelper::GetDeviceStatus(
                        kMttVddHwId, &afterRun, &devSt, &devProb, &DriverSetupHelper::kDisplayClassGuid);
                    OSM_LOG_WARN("EnableMttVddCleanly failed (running=%d, status=0x%08X, problem=%u, elevated=%d, svcPipe=%d)",
                                 afterRun ? 1 : 0, devSt, devProb,
                                 DriverSetupHelper::IsProcessElevated() ? 1 : 0,
                                 IsOsmiumSysAgentPipeReachable() ? 1 : 0);
                }
            }
        }

        // Final fallback: activate or inspect any compatible Osmium VDD output
        if (FindVirtualDisplayTargetCcd(outGdiName) && !outGdiName.empty())
        {
            return true;
        }
        if (ActivateVirtualDisplayPathCcd(outGdiName) && !outGdiName.empty())
        {
            return true;
        }
        auto current = CaptureCurrentMonitors();
        for (const auto& m : current)
        {
            if (m.isVirtual)
            {
                outGdiName = m.gdiDeviceName;
                return true;
            }
        }
        return false;
    }

    void VirtualDisplayManager::DetachIddVirtualMonitor()
    {
        DetachIdleVirtualDisplays();
    }

    bool VirtualDisplayManager::ApplyConfiguration(const VirtualDisplayConfigRequest& request, std::string& outErrorCode)
    {
        if (!request.enabled)
        {
            DeactivateAndRestore();
            outErrorCode = "VIRTUAL_DISPLAY_DISABLED";
            return true;
        }

        std::lock_guard<std::mutex> lock(m_Mutex);
        const bool wasActive = m_Active;
        if (!IsDriverAvailable() && !(DriverSetupHelper::IsProcessElevated() && EnsureDriverInstalled()))
        {
            outErrorCode = "VIRTUAL_DISPLAY_DRIVER_MISSING";
            return false;
        }

        bool needWriteRecoveryJournal = false;
        if (!m_HasSavedSnapshot)
        {
            // During a same-account takeover, the prior session kept Root\MttVDD active and
            // preserved the pre-session physical monitor snapshot in the recovery journal.
            // Adopt that saved physical baseline first so we never overwrite it while MttVDD is active!
            auto tryLoadSavedJournal = [](const std::wstring& path, std::vector<DisplayMonitorSnapshot>& outSaved) -> bool
            {
                if (path.empty() || GetFileAttributesW(path.c_str()) == INVALID_FILE_ATTRIBUTES) return false;
                std::ifstream jf(path, std::ios::binary);
                if (!jf) return false;
                std::string json((std::istreambuf_iterator<char>(jf)), std::istreambuf_iterator<char>());
                jf.close();
                outSaved = ParseSnapshotJson(json);
                return !outSaved.empty();
            };
            std::vector<DisplayMonitorSnapshot> journalSaved;
            if (tryLoadSavedJournal(GetRecoveryJournalPath(), journalSaved) ||
                tryLoadSavedJournal(GetLegacyRecoveryJournalPath(), journalSaved))
            {
                m_OriginalPhysicalSnapshot = std::move(journalSaved);
                m_HasSavedSnapshot = true;
                needWriteRecoveryJournal = false;
                OSM_LOG_INFO("Reused %zu physical display(s) from takeover recovery journal",
                             m_OriginalPhysicalSnapshot.size());
            }
            else
            {
                auto initial = CaptureCurrentMonitors();
                m_OriginalPhysicalSnapshot.clear();
                for (const auto& m : initial)
                {
                    if (!m.isVirtual) m_OriginalPhysicalSnapshot.push_back(m);
                }
                // If a lingering virtual display previously sat between physical displays (creating a gap),
                // compact the snapshot now so Windows CCD never rejects the layout for disconnected islands.
                NormalizePhysicalOrigin(m_OriginalPhysicalSnapshot);
                m_HasSavedSnapshot = !m_OriginalPhysicalSnapshot.empty();
                needWriteRecoveryJournal = m_HasSavedSnapshot;
            }
        }

        auto rollbackIfFreshFailure = [&]()
        {
            if (!wasActive)
            {
                OSM_LOG_WARN("Rolling back failed virtual display activation and unplugging Root\\MttVDD");
                DeactivateAndRestoreUnlocked();
            }
        };

        // Preview effective desktop dimensions (including portrait swap) so mode availability is accurate
        const auto previewPlan = ComputeVirtualPrimaryLayout(m_OriginalPhysicalSnapshot, request, L"\\\\.\\DISPLAY_PREVIEW");
        std::wstring virtGdi = m_VirtualGdiDevice;
        if (!AttachIddVirtualMonitor(
                previewPlan.virtualPrimary.width,
                previewPlan.virtualPrimary.height,
                previewPlan.virtualPrimary.refreshRateHz,
                virtGdi) ||
            virtGdi.empty())
        {
            rollbackIfFreshFailure();
            outErrorCode = "VIRTUAL_DISPLAY_ATTACH_FAILED";
            return false;
        }

        // Write recovery journal AFTER AttachIddVirtualMonitor has acquired OsmiumSvc's PID lease
        // so OsmiumSvc's monitorThread can never race and disable Root\MttVDD mid-activation!
        if (needWriteRecoveryJournal)
        {
            std::ofstream jf(GetRecoveryJournalPath(), std::ios::binary | std::ios::trunc);
            if (jf)
            {
                std::string json = SerializeSnapshotJson(m_OriginalPhysicalSnapshot);
                jf.write(json.data(), static_cast<std::streamsize>(json.size()));
            }
        }

        auto plan = ComputeVirtualPrimaryLayout(m_OriginalPhysicalSnapshot, request, virtGdi);

        bool applied = CommitVirtualDisplayTopologyCcd(plan, request.projectionMode);
        if (!applied)
        {
            // Fallback: classic 2-step activation (activate virtual path in Extend mode first, then commit)
            std::wstring activatedGdi;
            if (ActivateVirtualDisplayPathCcd(activatedGdi) && !activatedGdi.empty())
            {
                virtGdi = activatedGdi;
                plan = ComputeVirtualPrimaryLayout(m_OriginalPhysicalSnapshot, request, virtGdi);
                applied = CommitVirtualDisplayTopologyCcd(plan, request.projectionMode);
            }
        }
        if (!applied)
        {
            // Legacy GDI fallback if CCD fails unexpectedly
            std::vector<DisplayMonitorSnapshot> allDesired;
            allDesired.reserve(1 + plan.physicalExtended.size());
            allDesired.push_back(plan.virtualPrimary);
            for (const auto& p : plan.physicalExtended) allDesired.push_back(p);
            applied = ApplyMonitorTopology(allDesired);
        }
        if (!applied)
        {
            rollbackIfFreshFailure();
            outErrorCode = "VIRTUAL_DISPLAY_TOPOLOGY_FAILED";
            return false;
        }

        // Verify Windows actually promoted the virtual display to Primary when requested.
        // Check immediately first (SetDisplayConfig is synchronous), only sleeping on transient lag.
        if (request.makePrimary)
        {
            auto checkPrimary = [&]() -> bool
            {
                auto activeMons = CaptureCurrentMonitors();
                for (const auto& m : activeMons)
                {
                    if (_wcsicmp(m.gdiDeviceName.c_str(), virtGdi.c_str()) == 0)
                    {
                        return m.isPrimary && m.left == 0 && m.top == 0;
                    }
                }
                return false;
            };

            bool primarySettled = checkPrimary();
            for (int w = 0; w < 4 && !primarySettled; ++w)
            {
                Sleep(25);
                primarySettled = checkPrimary();
            }
            if (!primarySettled)
            {
                OSM_LOG_WARN("Virtual display %ls did not settle as primary on first pass; retrying CCD commit",
                             virtGdi.c_str());
                CommitVirtualDisplayTopologyCcd(plan, request.projectionMode);
                primarySettled = checkPrimary();
                for (int w = 0; w < 4 && !primarySettled; ++w)
                {
                    Sleep(30);
                    primarySettled = checkPrimary();
                }
                if (!primarySettled)
                {
                    auto dump = CaptureCurrentMonitors();
                    for (const auto& m : dump)
                    {
                        OSM_LOG_WARN("  Active monitor: %ls (%d,%d) %dx%d primary=%d virt=%d",
                                     m.gdiDeviceName.c_str(), m.left, m.top, m.width, m.height,
                                     m.isPrimary ? 1 : 0, m.isVirtual ? 1 : 0);
                    }
                    rollbackIfFreshFailure();
                    outErrorCode = "VIRTUAL_DISPLAY_PRIMARY_FAILED";
                    return false;
                }
            }
        }

        ApplyMonitorDpiScalePercent(virtGdi.c_str(), plan.virtualPrimary.dpiScalePercent);

        m_VirtualGdiDevice = virtGdi;
        m_CurrentConfig = request;
        m_CurrentConfig.width = plan.virtualPrimary.width;
        m_CurrentConfig.height = plan.virtualPrimary.height;
        m_CurrentConfig.dpiScalePercent = plan.virtualPrimary.dpiScalePercent;
        m_CurrentConfig.orientation = plan.virtualPrimary.orientation;
        m_Active = true;
        outErrorCode = "VIRTUAL_DISPLAY_ACTIVE";
        OSM_LOG_INFO("Virtual primary display active on %ls (%dx%d @ %dHz, DPI=%d%%, orient=%d, proj=%d, primary=%d, physicalBackup=%zu)",
                     virtGdi.c_str(), plan.virtualPrimary.width, plan.virtualPrimary.height,
                     plan.virtualPrimary.refreshRateHz, plan.virtualPrimary.dpiScalePercent,
                     plan.virtualPrimary.orientation, request.projectionMode, plan.virtualPrimary.isPrimary ? 1 : 0,
                     plan.physicalExtended.size());
        return true;
    }

    void VirtualDisplayManager::DeactivateAndRestore()
    {
        std::lock_guard<std::mutex> lock(m_Mutex);
        DeactivateAndRestoreUnlocked();
    }

    void VirtualDisplayManager::DeactivateAndRestoreUnlocked()
    {
        if (!m_Active && !m_HasSavedSnapshot)
        {
            // If a takeover session kept MttVDD alive from the prior session and never touched
            // virtual display itself, restore the original physical topology from the journal now.
            if (HasRecoveryJournal())
            {
                RecoverInterruptedTopologyOnStartup();
                return;
            }
            // Self-heal even if a prior attach failed or a stale MttVDD device remained enabled.
            bool mttRunning = false;
            if (DriverSetupHelper::IsDeviceInstalled(kMttVddHwId, &mttRunning) && mttRunning)
            {
                DetachIdleVirtualDisplays();
            }
            return;
        }

        ClipCursor(nullptr);

        // 1. Detach custom Osmium IDD connector if present.
        HANDLE hIdd = OpenOsmiumIddDeviceHandle();
        if (hIdd != INVALID_HANDLE_VALUE)
        {
            DWORD returned = 0;
            DeviceIoControl(hIdd, IOCTL_OSMIUM_IDD_DETACH_MONITOR, nullptr, 0, nullptr, 0, &returned, nullptr);
            CloseHandle(hIdd);
        }

        // 2. Reactivate original physical monitors BEFORE PnP-disabling MttVDD so physical screens
        // come back immediately with zero black-screen gap. Omit SDC_SAVE_TO_DATABASE here so Windows
        // never records a 5-monitor signature containing MttVDD into the Display Database!
        const auto* restorePtr = (m_HasSavedSnapshot && !m_OriginalPhysicalSnapshot.empty())
                                     ? &m_OriginalPhysicalSnapshot
                                     : nullptr;
        bool preRestored = DetachVirtualDisplaysCcd(restorePtr, /*saveToDatabase=*/false);
        if (!preRestored && restorePtr)
        {
            preRestored = ApplyMonitorTopology(*restorePtr);
        }

        // 3. Physically unplug Root\MttVDD via PnP disable (and release OsmiumSvc PID lease).
        // Even if Step 2 failed with ERROR_ACCESS_DENIED (Lock Screen / UAC), PnP disable via
        // OsmiumSvc (SYSTEM) succeeds unconditionally and removes the 5th monitor from Windows!
        const bool unplugged = DisableMttVddCleanly();

        // 4. Now that Root\MttVDD is physically gone, verify physical monitors match the saved
        // pre-session layout and persist the pure physical topology if needed.
        bool finalRestored = preRestored;
        if (restorePtr)
        {
            Sleep(120);
            auto curMons = CaptureCurrentMonitors();
            auto layoutMatchesSaved = [&]() -> bool
            {
                if (curMons.size() < restorePtr->size()) return false;
                for (const auto& orig : *restorePtr)
                {
                    bool found = false;
                    for (const auto& cm : curMons)
                    {
                        if (!cm.isVirtual &&
                            _wcsicmp(cm.gdiDeviceName.c_str(), orig.gdiDeviceName.c_str()) == 0 &&
                            cm.left == orig.left && cm.top == orig.top &&
                            cm.isPrimary == orig.isPrimary)
                        {
                            found = true;
                            break;
                        }
                    }
                    if (!found) return false;
                }
                return true;
            };

            if (!preRestored || !layoutMatchesSaved())
            {
                finalRestored = DetachVirtualDisplaysCcd(restorePtr, /*saveToDatabase=*/true);
                if (!finalRestored)
                {
                    finalRestored = ApplyMonitorTopology(*restorePtr);
                }
                if (!finalRestored)
                {
                    LONG dbRc = SetDisplayConfig(0, nullptr, 0, nullptr, SDC_APPLY | SDC_USE_DATABASE_CURRENT);
                    finalRestored = (dbRc == ERROR_SUCCESS);
                }
            }

            Sleep(60);
            for (const auto& orig : *restorePtr)
            {
                int32_t curDpi = 0;
                if (!QueryMonitorDpiScalePercent(orig.gdiDeviceName.c_str(), curDpi) ||
                    curDpi != orig.dpiScalePercent)
                {
                    ApplyMonitorDpiScalePercent(orig.gdiDeviceName.c_str(), orig.dpiScalePercent);
                }
            }
            OSM_LOG_INFO("Unplugged virtual display (pnp=%d) and restored %zu physical displays (restored=%d)",
                         unplugged ? 1 : 0, restorePtr->size(), finalRestored ? 1 : 0);
        }
        else
        {
            // Ensure at least one physical monitor is active after unplugging MttVDD
            std::vector<DISPLAYCONFIG_PATH_INFO> curPaths;
            std::vector<DISPLAYCONFIG_MODE_INFO> curModes;
            if (!QueryCcdConfig(QDC_ONLY_ACTIVE_PATHS, curPaths, curModes) || curPaths.empty())
            {
                SetDisplayConfig(0, nullptr, 0, nullptr, SDC_APPLY | SDC_USE_DATABASE_CURRENT);
            }
            finalRestored = true;
        }

        // Only delete the recovery journal once physical display restoration succeeded; if we hit
        // ERROR_ACCESS_DENIED on the Lock Screen, keep the journal so unlock/startup completes restoration.
        if (finalRestored)
        {
            DeleteFileW(GetRecoveryJournalPath().c_str());
            std::wstring leg = GetLegacyRecoveryJournalPath();
            if (!leg.empty()) DeleteFileW(leg.c_str());
        }

        m_Active = false;
        m_HasSavedSnapshot = false;
        m_VirtualGdiDevice.clear();
        m_OriginalPhysicalSnapshot.clear();
        m_CurrentConfig = {};
    }

    bool VirtualDisplayManager::RestoreFromJournalInSession()
    {
        auto tryLoad = [](const std::wstring& path, std::vector<DisplayMonitorSnapshot>& outSaved) -> bool
        {
            if (path.empty() || GetFileAttributesW(path.c_str()) == INVALID_FILE_ATTRIBUTES) return false;
            std::ifstream jf(path, std::ios::binary);
            if (!jf) return false;
            std::string json((std::istreambuf_iterator<char>(jf)), std::istreambuf_iterator<char>());
            jf.close();
            outSaved = ParseSnapshotJson(json);
            return !outSaved.empty();
        };

        std::wstring sharedPath = GetRecoveryJournalPath();
        std::wstring legacyPath = GetLegacyRecoveryJournalPath();
        std::vector<DisplayMonitorSnapshot> saved;
        const bool hasShared = tryLoad(sharedPath, saved);
        const bool hasLegacy = !hasShared && tryLoad(legacyPath, saved);

        ClipCursor(nullptr);

        bool restored = false;
        if (hasShared || hasLegacy)
        {
            OSM_LOG_WARN("Session recovery restoring %zu physical displays after interrupted session", saved.size());
            // Try Windows Display Database first (cleanest when Root\MttVDD is already PnP-disabled),
            // then enforce exact saved positions/primary/DPI from the journal.
            restored = DetachVirtualDisplaysCcd(&saved, /*saveToDatabase=*/true);
            if (!restored)
            {
                restored = ApplyMonitorTopology(saved);
            }
            if (!restored)
            {
                LONG dbRc = SetDisplayConfig(0, nullptr, 0, nullptr, SDC_APPLY | SDC_USE_DATABASE_CURRENT);
                restored = (dbRc == ERROR_SUCCESS);
            }
            if (restored)
            {
                Sleep(80);
                for (const auto& orig : saved)
                {
                    int32_t curDpi = 0;
                    if (!QueryMonitorDpiScalePercent(orig.gdiDeviceName.c_str(), curDpi) ||
                        curDpi != orig.dpiScalePercent)
                    {
                        ApplyMonitorDpiScalePercent(orig.gdiDeviceName.c_str(), orig.dpiScalePercent);
                    }
                }
                DeleteFileW(sharedPath.c_str());
                if (!legacyPath.empty()) DeleteFileW(legacyPath.c_str());
                OSM_LOG_INFO("Session recovery completed cleanly and cleared recovery journal");
            }
            else
            {
                OSM_LOG_WARN("Session recovery deferred (likely locked desktop); keeping journal for unlock retry");
            }
            return restored;
        }

        // No journal -> simply verify at least one physical display is active and no Osmium virtual path lingers.
        return DetachVirtualDisplaysCcd(nullptr, /*saveToDatabase=*/false);
    }

    void VirtualDisplayManager::RecoverInterruptedTopologyOnStartup()
    {
        std::wstring sharedPath = GetRecoveryJournalPath();
        std::wstring legacyPath = GetLegacyRecoveryJournalPath();
        const bool hasJournal =
            (!sharedPath.empty() && GetFileAttributesW(sharedPath.c_str()) != INVALID_FILE_ATTRIBUTES) ||
            (!legacyPath.empty() && GetFileAttributesW(legacyPath.c_str()) != INVALID_FILE_ATTRIBUTES);

        if (hasJournal)
        {
            HANDLE hIdd = OpenOsmiumIddDeviceHandle();
            if (hIdd != INVALID_HANDLE_VALUE)
            {
                DWORD returned = 0;
                DeviceIoControl(hIdd, IOCTL_OSMIUM_IDD_DETACH_MONITOR, nullptr, 0, nullptr, 0, &returned, nullptr);
                CloseHandle(hIdd);
            }

            // First restore physical monitors (no DB save yet), then PnP-disable MttVDD,
            // then finalize physical layout + DPI from journal!
            std::vector<DisplayMonitorSnapshot> saved;
            {
                std::ifstream jf(!sharedPath.empty() && GetFileAttributesW(sharedPath.c_str()) != INVALID_FILE_ATTRIBUTES
                                     ? sharedPath
                                     : legacyPath,
                                 std::ios::binary);
                if (jf)
                {
                    std::string json((std::istreambuf_iterator<char>(jf)), std::istreambuf_iterator<char>());
                    saved = ParseSnapshotJson(json);
                }
            }
            if (!saved.empty())
            {
                DetachVirtualDisplaysCcd(&saved, /*saveToDatabase=*/false);
            }
            DisableMttVddCleanly();
            Sleep(120);
            RestoreFromJournalInSession();
            return;
        }

        // Even with no interrupted-session journal, ensure no idle MttVDD/Osmium virtual monitor is
        // left plugged in when no remote session is active (zero flicker if already PnP-disabled).
        DetachIdleVirtualDisplays();
    }

    bool VirtualDisplayManager::IsActive() const
    {
        std::lock_guard<std::mutex> lock(m_Mutex);
        return m_Active;
    }

    bool VirtualDisplayManager::IsPrimary() const
    {
        std::lock_guard<std::mutex> lock(m_Mutex);
        return m_Active && m_CurrentConfig.makePrimary;
    }

    bool VirtualDisplayManager::IsInputIsolated() const
    {
        std::lock_guard<std::mutex> lock(m_Mutex);
        return m_Active && m_CurrentConfig.isolateInput;
    }

    int32_t VirtualDisplayManager::GetDpiScalePercent() const
    {
        std::lock_guard<std::mutex> lock(m_Mutex);
        return m_Active ? m_CurrentConfig.dpiScalePercent : 100;
    }

    int32_t VirtualDisplayManager::GetOrientation() const
    {
        std::lock_guard<std::mutex> lock(m_Mutex);
        return m_Active ? m_CurrentConfig.orientation : 0;
    }

    std::wstring VirtualDisplayManager::GetVirtualGdiDeviceName() const
    {
        std::lock_guard<std::mutex> lock(m_Mutex);
        return m_VirtualGdiDevice;
    }

    std::string VirtualDisplayManager::GetVirtualGdiDeviceNameUtf8() const
    {
        std::lock_guard<std::mutex> lock(m_Mutex);
        return WideToUtf8(m_VirtualGdiDevice);
    }
}
