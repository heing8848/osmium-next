#pragma once

#include "OsmiumCommon.h"
#include <mutex>
#include <string>
#include <vector>

namespace osmium
{
    struct DisplayMonitorSnapshot
    {
        std::wstring gdiDeviceName;     // e.g. \\.\DISPLAY1 (volatile across PnP/hot-plug)
        std::wstring adapterDeviceId;   // Hardware ID from EnumDisplayDevicesW
        int32_t left = 0;
        int32_t top = 0;
        int32_t width = 1920;
        int32_t height = 1080;
        int32_t refreshRateHz = 60;
        int32_t orientation = 0;        // DMDO_DEFAULT(0), DMDO_90(1), DMDO_180(2), DMDO_270(3)
        int32_t dpiScalePercent = 100;
        bool isPrimary = false;
        bool isVirtual = false;
        std::wstring monitorDevicePath; // Stable CCD monitorDevicePath (unique per physical port + EDID)
        std::wstring adapterDevicePath; // Stable CCD adapterDevicePath (unique per GPU adapter)
        uint32_t targetId = 0;          // Stable CCD path.targetInfo.id
        bool hasTargetId = false;
    };

    struct CcdTargetCandidate
    {
        uint32_t adapterLow = 0;
        int32_t adapterHigh = 0;
        uint32_t sourceId = 0;
        uint32_t targetId = 0;
        bool isActive = false;
        bool targetAvailable = false;
        bool isOsmiumVirtual = false;
        bool isThirdPartyVirtual = false;
        std::wstring gdiDeviceName;
        std::wstring monitorDevicePath;
        std::wstring adapterDevicePath;
    };

    struct PhysicalRestorePlan
    {
        // Entries with fromAllPaths==false index into activeCandidates;
        // entries with fromAllPaths==true index into allCandidates.
        struct SelectedEntry
        {
            bool fromAllPaths = false;
            size_t candidateIndex = 0;
            int snapshotIndex = -1;
        };
        std::vector<SelectedEntry> entries;
        size_t matchedRestoreCount = 0;
        bool usedInactiveRecovery = false;
        bool safeToSaveDatabase = false;
    };

    struct VirtualDisplayConfigRequest
    {
        bool enabled = false;
        bool makePrimary = true;
        bool isolateInput = true;
        int32_t width = 1920;
        int32_t height = 1080;
        int32_t refreshRateHz = 60;
        int32_t dpiScalePercent = 100;
        int32_t orientation = 0; // 0=Landscape, 1=Portrait(90), 2=LandscapeFlipped(180), 3=PortraitFlipped(270)
        int32_t projectionMode = 0; // 0=VirtualOnly (single primary, all apps on super display), 1=Clone, 2=ExtendPrimary
    };

    struct VirtualDisplayTopologyPlan
    {
        DisplayMonitorSnapshot virtualPrimary;
        std::vector<DisplayMonitorSnapshot> physicalExtended;
        std::wstring originalPrimaryMonitorPath;
        std::wstring originalPrimaryGdi;
        int32_t uniformShiftX = 0;
        int32_t uniformShiftY = 0;
    };

    class VirtualDisplayManager
    {
    public:
        VirtualDisplayManager() = default;
        ~VirtualDisplayManager();

        VirtualDisplayManager(const VirtualDisplayManager&) = delete;
        VirtualDisplayManager& operator=(const VirtualDisplayManager&) = delete;

        static bool IsDriverAvailable();
        static bool EnsureDriverInstalled();
        static bool UninstallDriver();
        static void RecoverInterruptedTopologyOnStartup();
        static bool RestoreFromJournalInSession();
        static bool DetachIdleVirtualDisplays();
        static bool RestoreAllPhysicalDisplays();
        static bool HasRecoveryJournal();
        static std::string BuildMttVddSettingsXmlContent(
            int monitorCount, int32_t reqW, int32_t reqH, int32_t reqHz, int* outTotalModes = nullptr);

        // Hardware-exact matching & multi-GPU physical monitor restoration planner (pure & testable).
        // Ensures partial active subsets (e.g., iGPU monitors active while dGPU external monitor is
        // disconnected) ALWAYS recover missing physical monitors from QDC_ALL_PATHS and never swap
        // identical monitor models or overwrite Windows's display database with incomplete layouts.
        static int ScoreSnapshotCandidateMatch(
            const DisplayMonitorSnapshot& snap,
            const CcdTargetCandidate& cand);
        static PhysicalRestorePlan PlanPhysicalMonitorRestore(
            const std::vector<CcdTargetCandidate>& activeCandidates,
            const std::vector<CcdTargetCandidate>& allCandidates,
            const std::vector<DisplayMonitorSnapshot>& restorePhysical);

        // Closes any horizontal/vertical gap left behind if a virtual monitor sat between physical monitors.
        // Leaves already-contiguous physical monitor layouts completely untouched.
        static std::vector<DisplayMonitorSnapshot> CompactPhysicalMonitors(
            const std::vector<DisplayMonitorSnapshot>& monitors);

        // Pure deterministic layout planner: places the virtual display as primary at (0,0)
        // while keeping all N physical displays active in extended mode with 100% preserved
        // pairwise relative offsets, resolutions, orientations, and DPI scales, and zero overlap.
        static VirtualDisplayTopologyPlan ComputeVirtualPrimaryLayout(
            const std::vector<DisplayMonitorSnapshot>& physicalMonitors,
            const VirtualDisplayConfigRequest& request,
            const std::wstring& virtualGdiDeviceName = L"\\\\.\\DISPLAY_OSMIUM_VDD");

        static std::string SerializeSnapshotJson(const std::vector<DisplayMonitorSnapshot>& monitors);
        static std::vector<DisplayMonitorSnapshot> ParseSnapshotJson(const std::string& json);

        bool ApplyConfiguration(const VirtualDisplayConfigRequest& request, std::string& outErrorCode);
        void DeactivateAndRestore();

        bool IsActive() const;
        bool IsPrimary() const;
        bool IsInputIsolated() const;
        int32_t GetDpiScalePercent() const;
        int32_t GetOrientation() const;
        std::wstring GetVirtualGdiDeviceName() const;
        std::string GetVirtualGdiDeviceNameUtf8() const;

    private:
        static std::wstring GetRecoveryJournalPath();
        static std::wstring GetLegacyRecoveryJournalPath();
        void DeactivateAndRestoreUnlocked();
        static std::vector<DisplayMonitorSnapshot> CaptureCurrentMonitors();
        static bool QueryMonitorDpiScalePercent(const wchar_t* gdiDeviceName, int32_t& outPercent);
        static bool ApplyMonitorDpiScalePercent(const wchar_t* gdiDeviceName, int32_t targetPercent);
        static bool ApplyMonitorTopology(const std::vector<DisplayMonitorSnapshot>& desiredMonitors,
                                         bool updateRegistry = false);
        static bool AttachIddVirtualMonitor(int32_t width, int32_t height, int32_t hz, std::wstring& outGdiName);
        static void DetachIddVirtualMonitor();

        mutable std::mutex m_Mutex;
        bool m_Active = false;
        bool m_HasSavedSnapshot = false;
        VirtualDisplayConfigRequest m_CurrentConfig{};
        std::wstring m_VirtualGdiDevice;
        std::vector<DisplayMonitorSnapshot> m_OriginalPhysicalSnapshot;
    };
}
