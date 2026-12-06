#pragma once

#include "OsmiumCommon.h"
#include <string>

namespace osmium
{
    class DriverSetupHelper
    {
    public:
        // GUID_DEVCLASS_DISPLAY = {4d36e968-e325-11ce-bfc1-08002be10318}
        // Scoping SetupDiGetClassDevsW to Display class drops device lookup latency from ~40-80ms to <2ms.
        static constexpr GUID kDisplayClassGuid = {
            0x4d36e968, 0xe325, 0x11ce, {0xbf, 0xc1, 0x08, 0x00, 0x2b, 0xe1, 0x03, 0x18}
        };

        static bool IsProcessElevated();
        static bool IsRunningAsSystem();

        static std::wstring GetDriversBaseDir();

        static bool IsDeviceInstalled(const wchar_t* hardwareId, bool* outIsRunning = nullptr,
                                      const GUID* classGuid = nullptr);

        static bool GetDeviceStatus(const wchar_t* hardwareId, bool* outIsRunning = nullptr,
                                    uint32_t* outStatus = nullptr, uint32_t* outProblem = nullptr,
                                    const GUID* classGuid = nullptr);

        // Scans a single SetupDi device list (scoped to classGuid when non-null) for any matching hardwareId.
        // Prefers a running match if multiple compatible drivers are installed.
        static bool FindFirstInstalledDevice(const wchar_t* const* hardwareIds, size_t count,
                                             const GUID* classGuid, size_t* outMatchedIndex = nullptr,
                                             bool* outIsRunning = nullptr);

        static bool TrustCatalogSignerCert(const std::wstring& catPath);

        static bool InstallRootDriver(const std::wstring& infPath, const wchar_t* hardwareId,
                                      const std::wstring& catPath = L"");

        static bool SetDeviceEnabled(const wchar_t* hardwareId, bool enable,
                                     const GUID* classGuid = nullptr);

        static bool RemoveDeviceNode(const wchar_t* hardwareId);

        static bool UninstallRootDriver(const wchar_t* hardwareId, const wchar_t* infOriginalNameHint);

        static bool RunElevatedSelfDriverOp(bool install, int waitMs = 60000);
    };
}
