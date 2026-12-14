#pragma once

#include "OsmiumCommon.h"
#include "OsmiumProtocol.h"

#include <d3d11_4.h>
#include <dxgi1_6.h>
#include <wrl/client.h>

#include <cstdint>
#include <string>
#include <vector>

namespace osmium
{
    struct GpuMemoryUsageInfo
    {
        bool valid = false;
        uint64_t localUsedMb = 0;      // System-wide resident/committed dedicated VRAM (MB)
        uint64_t localLimitMb = 0;     // Dedicated VRAM capacity (MB)
        uint64_t sharedUsedMb = 0;     // System-wide resident/committed shared GPU memory (MB)
        uint64_t sharedLimitMb = 0;    // DXGI shared system memory limit (MB)

        double LocalUsageRatio() const
        {
            return localLimitMb > 0 ? static_cast<double>(localUsedMb) / static_cast<double>(localLimitMb) : 0.0;
        }

        uint64_t LocalFreeMb() const
        {
            return localLimitMb > localUsedMb ? (localLimitMb - localUsedMb) : 0ULL;
        }

        double SharedUsageRatio() const
        {
            return sharedLimitMb > 0 ? static_cast<double>(sharedUsedMb) / static_cast<double>(sharedLimitMb) : 0.0;
        }

        uint64_t SharedFreeMb() const
        {
            return sharedLimitMb > sharedUsedMb ? (sharedLimitMb - sharedUsedMb) : 0ULL;
        }
    };

    struct AutoGpuRuntimeInput
    {
        bool autoMode = true;
        bool isHardwareEncoder = true;
        bool hasAlternateHealthyGpu = false;
        bool activeGpuVramPressured = false;
        int targetFps = 60;
        uint32_t encodedSamples = 0;
        double encodedFps = 0.0;
        double meanEncodeMs = 0.0;
        double meanCaptureMs = 0.0;
        uint64_t nowMs = 0;
        uint64_t lastSwitchMs = 0;
        uint32_t switchesSoFar = 0;
    };

    struct AutoGpuSwitchDecision
    {
        bool shouldSwitch = false;
        bool isSlowWindow = false;
        const char* reason = "ok";
    };

    struct GpuAdapterRecord
    {
        int32_t adapterIndex = -1;
        uint32_t vendorId = 0;
        uint32_t deviceId = 0;
        uint32_t subSysId = 0;
        uint32_t revision = 0;
        LUID luid{};
        uint32_t dedicatedVideoMemoryMb = 0;
        uint32_t sharedSystemMemoryMb = 0;
        int32_t vendorOrdinal = 0;
        bool isIntegrated = false;
        bool isDiscrete = false;
        GpuMemoryUsageInfo memoryUsage{};
        bool supportsHardwareDecode = false;
        bool supportsDecodeH264 = false;
        bool supportsDecodeHevc = false;
        bool supportsDecodeHevc10 = false;
        bool supportsDecodeAv1 = false;
        bool supportsDecodeAv1_10 = false;
        bool supportsHardwareEncode = false;
        bool isDefault = false;
        std::string id;
        std::string name;
    };

    struct ParsedGpuId
    {
        uint32_t vendorId = 0;
        uint32_t deviceId = 0;
        uint32_t subSysId = 0;
        uint32_t revision = 0;
        uint32_t ordinal = 0;
    };

    inline bool LuidsEqual(LUID a, LUID b)
    {
        return a.LowPart == b.LowPart && a.HighPart == b.HighPart;
    }

    std::string TrimAscii(const std::string& input);
    bool IsAutoGpuId(const std::string& rawId);
    bool IsValidGpuIdFormat(const std::string& rawId, ParsedGpuId* outParsed = nullptr);
    std::string FormatGpuId(uint32_t vendorId, uint32_t deviceId, uint32_t subSysId, uint32_t revision,
                            uint32_t ordinal);
    const char* VendorIdToEncoderTag(uint32_t vendorId);

    std::vector<GpuAdapterRecord> EnumerateCompliantGpus();
    std::vector<OsmiumGpuInfo> EnumerateGpuInfos();

    bool QueryAdapterMemoryUsage(
        LUID adapterLuid,
        uint32_t dedicatedVideoMemoryMb,
        uint32_t sharedSystemMemoryMb,
        GpuMemoryUsageInfo& outInfo);

    bool IsGpuUnderVramPressure(const GpuAdapterRecord& gpu);

    std::vector<GpuAdapterRecord> OrderEncoderGpusForAuto(
        const std::vector<GpuAdapterRecord>& compliantGpus,
        bool hasCaptureAdapter,
        LUID captureLuid,
        const std::vector<std::string>& excludedGpuIds = {});

    AutoGpuSwitchDecision EvaluateAutoGpuRuntimeSwitch(
        const AutoGpuRuntimeInput& input,
        uint32_t& consecutiveSlowWindows);

    const GpuAdapterRecord* FindGpuById(const std::vector<GpuAdapterRecord>& gpus, const std::string& rawId);
    const GpuAdapterRecord* FindGpuByLuid(const std::vector<GpuAdapterRecord>& gpus, LUID luid);

    bool GetD3D11DeviceAdapterInfo(
        ID3D11Device* device,
        LUID& outLuid,
        uint32_t& outVendorId,
        std::string* outName = nullptr);

    bool CheckD3D11VideoDeviceDecodeSupport(
        ID3D11VideoDevice* videoDevice,
        proto::VideoCodecId codecId,
        bool need10Bit);

    bool CreateD3D11DeviceForLuid(
        LUID targetLuid,
        bool requireVideoSupport,
        Microsoft::WRL::ComPtr<ID3D11Device>& outDevice,
        Microsoft::WRL::ComPtr<ID3D11DeviceContext>& outContext,
        std::string* outAdapterName = nullptr);

    bool CreateD3D11DeviceForDefaultHardware(
        bool requireVideoSupport,
        Microsoft::WRL::ComPtr<ID3D11Device>& outDevice,
        Microsoft::WRL::ComPtr<ID3D11DeviceContext>& outContext,
        LUID* outLuid = nullptr,
        std::string* outAdapterName = nullptr);
}
