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
    struct GpuAdapterRecord
    {
        int32_t adapterIndex = -1;
        uint32_t vendorId = 0;
        uint32_t deviceId = 0;
        uint32_t subSysId = 0;
        uint32_t revision = 0;
        LUID luid{};
        uint32_t dedicatedVideoMemoryMb = 0;
        int32_t vendorOrdinal = 0;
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
