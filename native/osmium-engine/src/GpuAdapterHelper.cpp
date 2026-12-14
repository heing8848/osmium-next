#include "GpuAdapterHelper.h"

#include <winternl.h>
#include <d3dkmthk.h>

#include <algorithm>
#include <cctype>
#include <cstdio>
#include <cstring>
#include <unordered_map>

extern "C" {
#include <libavcodec/avcodec.h>
}

#pragma comment(lib, "d3d11.lib")
#pragma comment(lib, "dxgi.lib")

namespace osmium
{
    using Microsoft::WRL::ComPtr;

    namespace
    {
        // Standard Direct3D 11 / DXVA video decoder profile GUIDs (defined explicitly to stay
        // independent of Windows SDK header version variations).
        constexpr GUID kH264VldNoFgtGuid = {
            0x1b81be68, 0xa0c7, 0x11d3, {0xb9, 0x84, 0x00, 0xc0, 0x4f, 0x2e, 0x73, 0xc5}
        };
        constexpr GUID kH264VldFgtGuid = {
            0x1b81be69, 0xa0c7, 0x11d3, {0xb9, 0x84, 0x00, 0xc0, 0x4f, 0x2e, 0x73, 0xc5}
        };
        constexpr GUID kHevcVldMainGuid = {
            0x5b11d51b, 0x2f4c, 0x4452, {0xbc, 0xc3, 0x09, 0xf2, 0xa1, 0x16, 0x0c, 0xc0}
        };
        constexpr GUID kHevcVldMain10Guid = {
            0x107af0e0, 0xef1a, 0x4d19, {0xab, 0xa8, 0x67, 0xa1, 0x63, 0x07, 0x3d, 0x13}
        };
        constexpr GUID kAv1VldProfile0Guid = {
            0xb8be4ccb, 0xcf53, 0x46ba, {0x8d, 0x59, 0xd6, 0xb8, 0xa6, 0xda, 0x5d, 0x2a}
        };

        std::string WideToUtf8Trimmed(const wchar_t* wide)
        {
            if (!wide || !*wide) return {};
            const int needed = WideCharToMultiByte(CP_UTF8, 0, wide, -1, nullptr, 0, nullptr, nullptr);
            if (needed <= 1) return {};
            std::string utf8(static_cast<size_t>(needed - 1), '\0');
            WideCharToMultiByte(CP_UTF8, 0, wide, -1, utf8.data(), needed, nullptr, nullptr);
            return TrimAscii(utf8);
        }

        struct D3dkmtOpenAdapterFromLuid
        {
            LUID AdapterLuid;
            UINT hAdapter;
        };

        struct D3dkmtCloseAdapter
        {
            UINT hAdapter;
        };

        struct D3dkmtQueryAdapterInfo
        {
            UINT hAdapter;
            UINT Type;
            VOID* pPrivateDriverData;
            UINT PrivateDriverDataSize;
        };

        struct D3dkmtAdapterType
        {
            union
            {
                struct
                {
                    UINT RenderSupported : 1;
                    UINT DisplaySupported : 1;
                    UINT SoftwareDevice : 1;
                    UINT PostDevice : 1;
                    UINT HybridDiscrete : 1;
                    UINT HybridIntegrated : 1;
                    UINT IndirectDisplayDevice : 1;
                    UINT Paravirtualized : 1;
                    UINT ACGSupported : 1;
                    UINT SupportSetTimingsFromVidPn : 1;
                    UINT Detachable : 1;
                    UINT ComputeOnly : 1;
                    UINT Prototype : 1;
                    UINT RuntimePowerManagement : 1;
                    UINT Reserved : 18;
                };
                UINT Value;
            };
        };

        bool QueryKmtAdapterType(LUID adapterLuid, D3dkmtAdapterType& outType)
        {
            outType = {};
            using FnOpen = LONG(WINAPI*)(D3dkmtOpenAdapterFromLuid*);
            using FnClose = LONG(WINAPI*)(const D3dkmtCloseAdapter*);
            using FnQuery = LONG(WINAPI*)(const D3dkmtQueryAdapterInfo*);

            static const HMODULE gdi32 = GetModuleHandleW(L"gdi32.dll")
                ? GetModuleHandleW(L"gdi32.dll")
                : LoadLibraryW(L"gdi32.dll");
            static const auto pOpen = gdi32
                ? reinterpret_cast<FnOpen>(GetProcAddress(gdi32, "D3DKMTOpenAdapterFromLuid"))
                : nullptr;
            static const auto pClose = gdi32
                ? reinterpret_cast<FnClose>(GetProcAddress(gdi32, "D3DKMTCloseAdapter"))
                : nullptr;
            static const auto pQuery = gdi32
                ? reinterpret_cast<FnQuery>(GetProcAddress(gdi32, "D3DKMTQueryAdapterInfo"))
                : nullptr;

            if (!pOpen || !pClose || !pQuery) return false;

            D3dkmtOpenAdapterFromLuid openArgs{};
            openArgs.AdapterLuid = adapterLuid;
            if (pOpen(&openArgs) != 0 || openArgs.hAdapter == 0) return false;

            constexpr UINT kKmtQaiTypeAdapterType = 15;
            D3dkmtAdapterType adapterType{};
            D3dkmtQueryAdapterInfo queryArgs{};
            queryArgs.hAdapter = openArgs.hAdapter;
            queryArgs.Type = kKmtQaiTypeAdapterType;
            queryArgs.pPrivateDriverData = &adapterType;
            queryArgs.PrivateDriverDataSize = sizeof(adapterType);

            const LONG status = pQuery(&queryArgs);

            D3dkmtCloseAdapter closeArgs{};
            closeArgs.hAdapter = openArgs.hAdapter;
            pClose(&closeArgs);

            if (status != 0) return false;
            outType = adapterType;
            return true;
        }

        bool IsNonRenderOrVirtualAdapter(LUID adapterLuid)
        {
            D3dkmtAdapterType adapterType{};
            if (!QueryKmtAdapterType(adapterLuid, adapterType)) return false;

            // Filter out Indirect Display Drivers (virtual monitors like Parsec VDD / ToDesk / Oray /
            // DisplayLink), software adapters (WARP), display-only devices, and compute-only devices.
            if (adapterType.SoftwareDevice != 0) return true;
            if (adapterType.IndirectDisplayDevice != 0) return true;
            if (adapterType.RenderSupported == 0) return true;
            if (adapterType.ComputeOnly != 0) return true;
            return false;
        }

        bool IsSoftwareOrNonHardwareAdapter(const DXGI_ADAPTER_DESC1& desc)
        {
            if ((desc.Flags & DXGI_ADAPTER_FLAG_SOFTWARE) != 0) return true;
            if ((desc.Flags & DXGI_ADAPTER_FLAG_REMOTE) != 0) return true;
            // Microsoft Basic Render Driver / WARP
            if (desc.VendorId == 0x1414) return true;
            if (desc.VendorId == 0 || desc.DeviceId == 0) return true;
            if (IsNonRenderOrVirtualAdapter(desc.AdapterLuid)) return true;
            return false;
        }

        bool ParseHexExact(const std::string& s, size_t expectedLen, uint32_t& outVal)
        {
            if (s.size() != expectedLen) return false;
            uint32_t val = 0;
            for (char c : s)
            {
                uint32_t digit = 0;
                if (c >= '0' && c <= '9') digit = static_cast<uint32_t>(c - '0');
                else if (c >= 'a' && c <= 'f') digit = static_cast<uint32_t>(c - 'a' + 10);
                else if (c >= 'A' && c <= 'F') digit = static_cast<uint32_t>(c - 'A' + 10);
                else return false;
                val = (val << 4) | digit;
            }
            outVal = val;
            return true;
        }

        bool ParseDecBounded(const std::string& s, uint32_t maxVal, uint32_t& outVal)
        {
            if (s.empty() || s.size() > 4) return false;
            uint32_t val = 0;
            for (char c : s)
            {
                if (c < '0' || c > '9') return false;
                val = val * 10U + static_cast<uint32_t>(c - '0');
                if (val > maxVal) return false;
            }
            outVal = val;
            return true;
        }

        bool HasCompiledVendorHardwareEncoder(uint32_t vendorId)
        {
            if (vendorId == 0x10DE)
            {
                return avcodec_find_encoder_by_name("hevc_nvenc") != nullptr ||
                    avcodec_find_encoder_by_name("h264_nvenc") != nullptr ||
                    avcodec_find_encoder_by_name("av1_nvenc") != nullptr;
            }
            if (vendorId == 0x1002)
            {
                return avcodec_find_encoder_by_name("hevc_amf") != nullptr ||
                    avcodec_find_encoder_by_name("h264_amf") != nullptr ||
                    avcodec_find_encoder_by_name("av1_amf") != nullptr;
            }
            if (vendorId == 0x8086)
            {
                return avcodec_find_encoder_by_name("hevc_qsv") != nullptr ||
                    avcodec_find_encoder_by_name("h264_qsv") != nullptr ||
                    avcodec_find_encoder_by_name("av1_qsv") != nullptr;
            }
            return false;
        }

        void EnableMultithreadProtection(ID3D11Device* device)
        {
            if (!device) return;
            ComPtr<ID3D10Multithread> mt;
            if (SUCCEEDED(device->QueryInterface(IID_PPV_ARGS(&mt))) && mt)
            {
                mt->SetMultithreadProtected(TRUE);
            }
        }

        bool CheckProfileWithFormat(ID3D11VideoDevice* videoDevice, const GUID& profile, DXGI_FORMAT fmt)
        {
            if (!videoDevice) return false;
            BOOL supported = FALSE;
            if (SUCCEEDED(videoDevice->CheckVideoDecoderFormat(&profile, fmt, &supported)) && supported)
            {
                return true;
            }
            return false;
        }

        void ProbeVideoDecodeCapabilities(ID3D11VideoDevice* videoDevice, GpuAdapterRecord& rec)
        {
            if (!videoDevice) return;
            const UINT count = videoDevice->GetVideoDecoderProfileCount();
            if (count == 0) return;

            bool hasH264Profile = false;
            bool hasHevcMainProfile = false;
            bool hasHevcMain10Profile = false;
            bool hasAv1Profile0 = false;

            for (UINT i = 0; i < count; ++i)
            {
                GUID g{};
                if (FAILED(videoDevice->GetVideoDecoderProfile(i, &g))) continue;
                if (IsEqualGUID(g, kH264VldNoFgtGuid) || IsEqualGUID(g, kH264VldFgtGuid))
                {
                    hasH264Profile = true;
                }
                else if (IsEqualGUID(g, kHevcVldMainGuid))
                {
                    hasHevcMainProfile = true;
                }
                else if (IsEqualGUID(g, kHevcVldMain10Guid))
                {
                    hasHevcMain10Profile = true;
                }
                else if (IsEqualGUID(g, kAv1VldProfile0Guid))
                {
                    hasAv1Profile0 = true;
                }
            }

            if (hasH264Profile)
            {
                rec.supportsDecodeH264 =
                    CheckProfileWithFormat(videoDevice, kH264VldNoFgtGuid, DXGI_FORMAT_NV12) ||
                    CheckProfileWithFormat(videoDevice, kH264VldFgtGuid, DXGI_FORMAT_NV12);
            }
            if (hasHevcMainProfile || hasHevcMain10Profile)
            {
                rec.supportsDecodeHevc =
                    (hasHevcMainProfile && CheckProfileWithFormat(videoDevice, kHevcVldMainGuid, DXGI_FORMAT_NV12)) ||
                    (hasHevcMain10Profile && CheckProfileWithFormat(videoDevice, kHevcVldMain10Guid, DXGI_FORMAT_NV12));
            }
            if (hasHevcMain10Profile)
            {
                rec.supportsDecodeHevc10 =
                    CheckProfileWithFormat(videoDevice, kHevcVldMain10Guid, DXGI_FORMAT_P010);
            }
            if (hasAv1Profile0)
            {
                rec.supportsDecodeAv1 =
                    CheckProfileWithFormat(videoDevice, kAv1VldProfile0Guid, DXGI_FORMAT_NV12);
                rec.supportsDecodeAv1_10 =
                    CheckProfileWithFormat(videoDevice, kAv1VldProfile0Guid, DXGI_FORMAT_P010);
            }

            rec.supportsHardwareDecode =
                rec.supportsDecodeH264 || rec.supportsDecodeHevc || rec.supportsDecodeAv1;
        }
    }

    std::string TrimAscii(const std::string& input)
    {
        size_t start = 0;
        while (start < input.size() && std::isspace(static_cast<unsigned char>(input[start])))
        {
            ++start;
        }
        size_t end = input.size();
        while (end > start && std::isspace(static_cast<unsigned char>(input[end - 1])))
        {
            --end;
        }
        return input.substr(start, end - start);
    }

    bool IsAutoGpuId(const std::string& rawId)
    {
        std::string trimmed = TrimAscii(rawId);
        if (trimmed.empty()) return true;
        std::string lower;
        lower.reserve(trimmed.size());
        for (char c : trimmed) lower.push_back(static_cast<char>(std::tolower(static_cast<unsigned char>(c))));
        return lower == "auto" || lower == "default";
    }

    std::string FormatGpuId(uint32_t vendorId, uint32_t deviceId, uint32_t subSysId, uint32_t revision,
                            uint32_t ordinal)
    {
        char buf[64];
        snprintf(buf, sizeof(buf), "pci:%04x:%04x:%08x:%02x:%u",
                 vendorId & 0xFFFFU,
                 deviceId & 0xFFFFU,
                 subSysId,
                 revision & 0xFFU,
                 ordinal);
        return std::string(buf);
    }

    bool IsValidGpuIdFormat(const std::string& rawId, ParsedGpuId* outParsed)
    {
        std::string s = TrimAscii(rawId);
        if (s.size() < 24 || s.size() > 48) return false;

        // Expected format: pci:<4hex>:<4hex>:<8hex>:<2hex>:<ordinal>
        std::vector<std::string> parts;
        size_t pos = 0;
        while (pos <= s.size())
        {
            size_t next = s.find(':', pos);
            if (next == std::string::npos)
            {
                parts.push_back(s.substr(pos));
                break;
            }
            parts.push_back(s.substr(pos, next - pos));
            pos = next + 1;
        }
        if (parts.size() != 6) return false;

        std::string prefix = parts[0];
        for (char& c : prefix) c = static_cast<char>(std::tolower(static_cast<unsigned char>(c)));
        if (prefix != "pci") return false;

        ParsedGpuId parsed{};
        if (!ParseHexExact(parts[1], 4, parsed.vendorId) ||
            !ParseHexExact(parts[2], 4, parsed.deviceId) ||
            !ParseHexExact(parts[3], 8, parsed.subSysId) ||
            !ParseHexExact(parts[4], 2, parsed.revision) ||
            !ParseDecBounded(parts[5], 31, parsed.ordinal))
        {
            return false;
        }

        // Reject Microsoft WARP / Basic Render Driver or zero PCI IDs as non-compliant.
        if (parsed.vendorId == 0 || parsed.deviceId == 0 || parsed.vendorId == 0x1414)
        {
            return false;
        }

        if (outParsed) *outParsed = parsed;
        return true;
    }

    const char* VendorIdToEncoderTag(uint32_t vendorId)
    {
        if (vendorId == 0x10DE) return "_nvenc";
        if (vendorId == 0x1002) return "_amf";
        if (vendorId == 0x8086) return "_qsv";
        return nullptr;
    }

    bool CheckD3D11VideoDeviceDecodeSupport(
        ID3D11VideoDevice* videoDevice,
        proto::VideoCodecId codecId,
        bool need10Bit)
    {
        if (!videoDevice) return false;
        GpuAdapterRecord probe{};
        ProbeVideoDecodeCapabilities(videoDevice, probe);
        if (codecId == proto::VideoCodecId::H264)
        {
            return !need10Bit && probe.supportsDecodeH264;
        }
        if (codecId == proto::VideoCodecId::HEVC)
        {
            return need10Bit ? probe.supportsDecodeHevc10 : probe.supportsDecodeHevc;
        }
        if (codecId == proto::VideoCodecId::AV1)
        {
            return need10Bit ? probe.supportsDecodeAv1_10 : probe.supportsDecodeAv1;
        }
        return false;
    }

    std::vector<GpuAdapterRecord> EnumerateCompliantGpus()
    {
        std::vector<GpuAdapterRecord> result;

        ComPtr<IDXGIFactory1> factory;
        if (FAILED(CreateDXGIFactory1(IID_PPV_ARGS(&factory))) || !factory)
        {
            return result;
        }

        std::vector<LUID> seenLuids;
        std::unordered_map<std::string, uint32_t> tupleOrdinals;
        std::unordered_map<uint32_t, int32_t> vendorOrdinals;

        const D3D_FEATURE_LEVEL levels[] = {D3D_FEATURE_LEVEL_11_1, D3D_FEATURE_LEVEL_11_0};

        for (UINT idx = 0;; ++idx)
        {
            ComPtr<IDXGIAdapter1> adapter;
            if (factory->EnumAdapters1(idx, &adapter) == DXGI_ERROR_NOT_FOUND) break;
            if (!adapter) continue;

            DXGI_ADAPTER_DESC1 desc{};
            if (FAILED(adapter->GetDesc1(&desc))) continue;
            if (IsSoftwareOrNonHardwareAdapter(desc)) continue;

            const bool duplicateLuid = std::any_of(seenLuids.begin(), seenLuids.end(), [&](LUID seen)
            {
                return LuidsEqual(seen, desc.AdapterLuid);
            });
            if (duplicateLuid) continue;

            std::string name = WideToUtf8Trimmed(desc.Description);
            if (name.empty()) continue;

            // Validate D3D11 >= 11.0 hardware compliance on this adapter.
            ComPtr<ID3D11Device> probeDev;
            ComPtr<ID3D11DeviceContext> probeCtx;
            D3D_FEATURE_LEVEL outLevel{};
            bool hasVideoSupport = false;
            HRESULT hr = D3D11CreateDevice(
                adapter.Get(),
                D3D_DRIVER_TYPE_UNKNOWN,
                nullptr,
                D3D11_CREATE_DEVICE_BGRA_SUPPORT | D3D11_CREATE_DEVICE_VIDEO_SUPPORT,
                levels,
                ARRAYSIZE(levels),
                D3D11_SDK_VERSION,
                &probeDev,
                &outLevel,
                &probeCtx);
            if (SUCCEEDED(hr) && probeDev)
            {
                hasVideoSupport = true;
            }
            else
            {
                hr = D3D11CreateDevice(
                    adapter.Get(),
                    D3D_DRIVER_TYPE_UNKNOWN,
                    nullptr,
                    D3D11_CREATE_DEVICE_BGRA_SUPPORT,
                    levels,
                    ARRAYSIZE(levels),
                    D3D11_SDK_VERSION,
                    &probeDev,
                    &outLevel,
                    &probeCtx);
                if (FAILED(hr) || !probeDev)
                {
                    continue;
                }
            }

            seenLuids.push_back(desc.AdapterLuid);

            char tupleKeyBuf[48];
            snprintf(tupleKeyBuf, sizeof(tupleKeyBuf), "%04x:%04x:%08x:%02x",
                     desc.VendorId & 0xFFFFU, desc.DeviceId & 0xFFFFU, desc.SubSysId, desc.Revision & 0xFFU);
            const uint32_t ordinal = tupleOrdinals[tupleKeyBuf]++;
            const int32_t vendorOrd = vendorOrdinals[desc.VendorId]++;

            GpuAdapterRecord rec{};
            rec.adapterIndex = static_cast<int32_t>(idx);
            rec.vendorId = desc.VendorId;
            rec.deviceId = desc.DeviceId;
            rec.subSysId = desc.SubSysId;
            rec.revision = desc.Revision;
            rec.luid = desc.AdapterLuid;
            rec.dedicatedVideoMemoryMb = static_cast<uint32_t>(
                std::min<uint64_t>(desc.DedicatedVideoMemory / (1024ULL * 1024ULL), UINT32_MAX));
            rec.sharedSystemMemoryMb = static_cast<uint32_t>(
                std::min<uint64_t>(desc.SharedSystemMemory / (1024ULL * 1024ULL), UINT32_MAX));
            rec.vendorOrdinal = vendorOrd;
            rec.isDefault = result.empty();
            rec.id = FormatGpuId(desc.VendorId, desc.DeviceId, desc.SubSysId, desc.Revision, ordinal);
            rec.name = std::move(name);

            D3dkmtAdapterType kmtType{};
            if (QueryKmtAdapterType(desc.AdapterLuid, kmtType))
            {
                if (kmtType.HybridDiscrete != 0)
                {
                    rec.isDiscrete = true;
                    rec.isIntegrated = false;
                }
                else if (kmtType.HybridIntegrated != 0)
                {
                    rec.isIntegrated = true;
                    rec.isDiscrete = false;
                }
            }
            if (!rec.isDiscrete && !rec.isIntegrated)
            {
                if (rec.dedicatedVideoMemoryMb >= 1024)
                {
                    rec.isDiscrete = true;
                }
                else if (rec.vendorId == 0x8086 || rec.vendorId == 0x1002)
                {
                    rec.isIntegrated = true;
                }
            }

            QueryAdapterMemoryUsage(
                rec.luid, rec.dedicatedVideoMemoryMb, rec.sharedSystemMemoryMb, rec.memoryUsage);

            if (hasVideoSupport)
            {
                ComPtr<ID3D11VideoDevice> videoDev;
                if (SUCCEEDED(probeDev.As(&videoDev)) && videoDev)
                {
                    ProbeVideoDecodeCapabilities(videoDev.Get(), rec);
                    rec.supportsHardwareEncode = HasCompiledVendorHardwareEncoder(desc.VendorId);
                }
            }

            result.push_back(std::move(rec));
        }

        return result;
    }

    std::vector<OsmiumGpuInfo> EnumerateGpuInfos()
    {
        auto records = EnumerateCompliantGpus();
        std::vector<OsmiumGpuInfo> out;
        out.reserve(records.size());
        for (const auto& r : records)
        {
            OsmiumGpuInfo info{};
            info.adapterIndex = r.adapterIndex;
            info.vendorId = r.vendorId;
            info.deviceId = r.deviceId;
            info.subSysId = r.subSysId;
            info.revision = r.revision;
            info.luidLow = r.luid.LowPart;
            info.luidHigh = r.luid.HighPart;
            info.dedicatedVideoMemoryMb = r.dedicatedVideoMemoryMb;
            info.supportsHardwareDecode = r.supportsHardwareDecode ? 1 : 0;
            info.supportsHardwareEncode = r.supportsHardwareEncode ? 1 : 0;
            info.isDefault = r.isDefault ? 1 : 0;
            CopyStringSafe(info.id, sizeof(info.id), r.id);
            CopyStringSafe(info.name, sizeof(info.name), r.name);
            out.push_back(info);
        }
        return out;
    }

    bool QueryAdapterMemoryUsage(
        LUID adapterLuid,
        uint32_t dedicatedVideoMemoryMb,
        uint32_t sharedSystemMemoryMb,
        GpuMemoryUsageInfo& outInfo)
    {
        outInfo = {};
        outInfo.localLimitMb = dedicatedVideoMemoryMb;
        outInfo.sharedLimitMb = sharedSystemMemoryMb;

        using FnQueryStats = NTSTATUS(WINAPI*)(const D3DKMT_QUERYSTATISTICS*);
        static const HMODULE gdi32 = GetModuleHandleW(L"gdi32.dll")
            ? GetModuleHandleW(L"gdi32.dll")
            : LoadLibraryW(L"gdi32.dll");
        static const auto pQueryStats = gdi32
            ? reinterpret_cast<FnQueryStats>(GetProcAddress(gdi32, "D3DKMTQueryStatistics"))
            : nullptr;
        if (!pQueryStats) return false;

        D3DKMT_QUERYSTATISTICS adapterQuery{};
        adapterQuery.Type = D3DKMT_QUERYSTATISTICS_ADAPTER;
        adapterQuery.AdapterLuid = adapterLuid;
        if (pQueryStats(&adapterQuery) != 0) return false;

        const ULONG nbSegments = adapterQuery.QueryResult.AdapterInformation.NbSegments;
        if (nbSegments == 0 || nbSegments > 128) return false;

        uint64_t localResidentBytes = 0;
        uint64_t localCommittedBytes = 0;
        uint64_t localLimitBytes = 0;
        uint64_t sharedResidentBytes = 0;
        uint64_t sharedCommittedBytes = 0;
        bool queriedAnySegment = false;

        for (ULONG seg = 0; seg < nbSegments; ++seg)
        {
            D3DKMT_QUERYSTATISTICS segQuery{};
            segQuery.Type = D3DKMT_QUERYSTATISTICS_SEGMENT;
            segQuery.AdapterLuid = adapterLuid;
            segQuery.QuerySegment.SegmentId = seg;
            if (pQueryStats(&segQuery) != 0) continue;

            queriedAnySegment = true;
            const auto& si = segQuery.QueryResult.SegmentInformation;
            const bool isShared = (si.Aperture != 0);
            if (!isShared)
            {
                localResidentBytes += si.BytesResident;
                localCommittedBytes += si.BytesCommitted;
                if (si.CommitLimit > 0 && si.CommitLimit < (1ULL << 46))
                {
                    localLimitBytes += si.CommitLimit;
                }
            }
            else
            {
                sharedResidentBytes += si.BytesResident;
                sharedCommittedBytes += si.BytesCommitted;
            }
        }

        if (!queriedAnySegment) return false;

        constexpr uint64_t kMb = 1024ULL * 1024ULL;
        const uint64_t segLocalLimitMb = localLimitBytes / kMb;
        outInfo.localLimitMb = segLocalLimitMb > 0 ? segLocalLimitMb : static_cast<uint64_t>(dedicatedVideoMemoryMb);
        // On WDDM 2.x/3.x CUDA & DX12 workloads, BytesResident reflects true system-wide occupied VRAM
        // even when BytesCommitted stays low; take the max of resident and committed.
        outInfo.localUsedMb = std::max(localResidentBytes, localCommittedBytes) / kMb;
        outInfo.sharedUsedMb = std::max(sharedResidentBytes, sharedCommittedBytes) / kMb;
        outInfo.sharedLimitMb = sharedSystemMemoryMb;
        outInfo.valid = true;
        return true;
    }

    bool IsGpuUnderVramPressure(const GpuAdapterRecord& gpu)
    {
        if (!gpu.memoryUsage.valid) return false;

        const uint64_t localLimitMb = gpu.memoryUsage.localLimitMb > 0
            ? gpu.memoryUsage.localLimitMb
            : static_cast<uint64_t>(gpu.dedicatedVideoMemoryMb);
        const bool treatAsDiscrete = gpu.isDiscrete || (!gpu.isIntegrated && localLimitMb >= 1024ULL);

        if (treatAsDiscrete)
        {
            if (localLimitMb < 1024ULL) return false;
            const uint64_t localUsedMb = gpu.memoryUsage.localUsedMb;
            const uint64_t localFreeMb = (localLimitMb > localUsedMb) ? (localLimitMb - localUsedMb) : 0ULL;
            const double localRatio = static_cast<double>(localUsedMb) / static_cast<double>(localLimitMb);

            // Discrete VRAM pressure: >=85% occupied, OR <1280 MB free on >=4 GB cards (<512 MB on smaller cards),
            // OR >=78% full while already spilling >=1024 MB into shared system RAM.
            if (localRatio >= 0.85) return true;
            if (localLimitMb >= 4096ULL && localFreeMb < 1280ULL) return true;
            if (localLimitMb < 4096ULL && localFreeMb < 512ULL) return true;
            if (localRatio >= 0.78 && gpu.memoryUsage.sharedUsedMb >= 1024ULL) return true;
            return false;
        }

        // Integrated GPU uses unified system RAM: only mark pressured when shared memory is nearly exhausted.
        const uint64_t sharedLimitMb = gpu.memoryUsage.sharedLimitMb > 0
            ? gpu.memoryUsage.sharedLimitMb
            : static_cast<uint64_t>(gpu.sharedSystemMemoryMb);
        if (sharedLimitMb < 2048ULL) return false;
        const uint64_t sharedUsedMb = gpu.memoryUsage.sharedUsedMb;
        const uint64_t sharedFreeMb = (sharedLimitMb > sharedUsedMb) ? (sharedLimitMb - sharedUsedMb) : 0ULL;
        const double sharedRatio = static_cast<double>(sharedUsedMb) / static_cast<double>(sharedLimitMb);
        return (sharedRatio >= 0.90) || (sharedFreeMb < 1024ULL);
    }

    std::vector<GpuAdapterRecord> OrderEncoderGpusForAuto(
        const std::vector<GpuAdapterRecord>& compliantGpus,
        bool hasCaptureAdapter,
        LUID captureLuid,
        const std::vector<std::string>& excludedGpuIds)
    {
        std::vector<GpuAdapterRecord> ordered;
        ordered.reserve(compliantGpus.size());

        auto isExcluded = [&](const std::string& id) -> bool
        {
            if (id.empty()) return false;
            return std::find(excludedGpuIds.begin(), excludedGpuIds.end(), id) != excludedGpuIds.end();
        };

        auto classifyTier = [&](const GpuAdapterRecord& g) -> int
        {
            if (isExcluded(g.id)) return 2;
            if (IsGpuUnderVramPressure(g)) return 1;
            return 0;
        };

        auto appendIfNew = [&](const GpuAdapterRecord& rec)
        {
            const bool exists = std::any_of(ordered.begin(), ordered.end(), [&](const GpuAdapterRecord& x)
            {
                return LuidsEqual(x.luid, rec.luid);
            });
            if (!exists) ordered.push_back(rec);
        };

        const GpuAdapterRecord* capGpu = hasCaptureAdapter ? FindGpuByLuid(compliantGpus, captureLuid) : nullptr;

        // Tier 0: healthy non-excluded GPUs (preferring discrete NVENC/AMF when VRAM is healthy,
        //         automatically switching to healthy Intel QSV / integrated GPU when dGPU VRAM is full!)
        // Tier 1: VRAM-pressured non-excluded GPUs (fallback on single-GPU systems or if healthy GPUs fail)
        // Tier 2: session-excluded GPUs (last-resort hardware fallback)
        for (int tier = 0; tier <= 2; ++tier)
        {
            if (capGpu && classifyTier(*capGpu) == tier &&
                (capGpu->vendorId == 0x10DE || capGpu->vendorId == 0x1002) && !capGpu->isIntegrated)
            {
                appendIfNew(*capGpu);
            }
            for (const auto& g : compliantGpus)
            {
                if (classifyTier(g) == tier && g.vendorId == 0x10DE && g.isDiscrete) appendIfNew(g);
            }
            for (const auto& g : compliantGpus)
            {
                if (classifyTier(g) == tier && g.vendorId == 0x10DE) appendIfNew(g);
            }
            for (const auto& g : compliantGpus)
            {
                if (classifyTier(g) == tier && g.vendorId == 0x1002 && g.isDiscrete) appendIfNew(g);
            }
            if (capGpu && classifyTier(*capGpu) == tier)
            {
                appendIfNew(*capGpu);
            }
            for (const auto& g : compliantGpus)
            {
                if (classifyTier(g) == tier && g.vendorId == 0x1002) appendIfNew(g);
            }
            for (const auto& g : compliantGpus)
            {
                if (classifyTier(g) == tier && g.vendorId == 0x8086) appendIfNew(g);
            }
            for (const auto& g : compliantGpus)
            {
                if (classifyTier(g) == tier) appendIfNew(g);
            }
        }

        return ordered;
    }

    AutoGpuSwitchDecision EvaluateAutoGpuRuntimeSwitch(
        const AutoGpuRuntimeInput& input,
        uint32_t& consecutiveSlowWindows)
    {
        if (!input.autoMode)
        {
            consecutiveSlowWindows = 0;
            return {false, false, "pinned-gpu"};
        }
        if (!input.isHardwareEncoder)
        {
            consecutiveSlowWindows = 0;
            return {false, false, "non-hw"};
        }
        if (!input.hasAlternateHealthyGpu)
        {
            consecutiveSlowWindows = 0;
            return {false, false, "no-alt-gpu"};
        }
        if (input.switchesSoFar >= 3)
        {
            consecutiveSlowWindows = 0;
            return {false, false, "switch-cap"};
        }
        if (input.lastSwitchMs > 0 && input.nowMs >= input.lastSwitchMs &&
            (input.nowMs - input.lastSwitchMs) < 25000ULL)
        {
            consecutiveSlowWindows = 0;
            return {false, false, "cooldown"};
        }
        if (input.encodedSamples < 3)
        {
            consecutiveSlowWindows = 0;
            return {false, false, "idle-window"};
        }

        const int safeTargetFps = std::max(15, input.targetFps);
        const double frameBudgetMs = 1000.0 / static_cast<double>(safeTargetFps);
        const bool encodeDominatesCapture =
            (input.meanEncodeMs >= input.meanCaptureMs * 1.25) || (input.meanEncodeMs >= 60.0);
        const bool fpsDegraded = input.encodedFps < static_cast<double>(safeTargetFps) * 0.65;
        const bool fpsSeverelyDegraded = input.encodedFps < static_cast<double>(safeTargetFps) * 0.45;

        // Immediate switch (1 window = 5s) when active GPU is VRAM-pressured AND encoding slows down badly.
        if (input.activeGpuVramPressured &&
            input.meanEncodeMs >= std::max(45.0, frameBudgetMs * 2.5) &&
            encodeDominatesCapture)
        {
            consecutiveSlowWindows = 0;
            return {true, true, "vram-pressure-slow-encode"};
        }

        // Immediate switch (1 window = 5s) on severe encode stall even without VRAM pressure (e.g. CUDA/3D queue stall).
        if (input.meanEncodeMs >= 140.0 && fpsSeverelyDegraded && encodeDominatesCapture)
        {
            consecutiveSlowWindows = 0;
            return {true, true, "severe-encode-stall"};
        }

        // Sustained slow-encode switch (2 consecutive 5s windows = 10s).
        if (input.meanEncodeMs >= std::max(38.0, frameBudgetMs * 2.0) &&
            fpsDegraded && encodeDominatesCapture)
        {
            ++consecutiveSlowWindows;
            if (consecutiveSlowWindows >= 2)
            {
                consecutiveSlowWindows = 0;
                return {true, true, "sustained-slow-encode"};
            }
            return {false, true, "slow-window-1"};
        }

        consecutiveSlowWindows = 0;
        return {false, false, "healthy"};
    }

    const GpuAdapterRecord* FindGpuById(const std::vector<GpuAdapterRecord>& gpus, const std::string& rawId)
    {
        ParsedGpuId parsed{};
        if (!IsValidGpuIdFormat(rawId, &parsed)) return nullptr;
        const std::string canonical = FormatGpuId(
            parsed.vendorId, parsed.deviceId, parsed.subSysId, parsed.revision, parsed.ordinal);
        for (const auto& g : gpus)
        {
            if (g.id == canonical) return &g;
        }
        return nullptr;
    }

    const GpuAdapterRecord* FindGpuByLuid(const std::vector<GpuAdapterRecord>& gpus, LUID luid)
    {
        for (const auto& g : gpus)
        {
            if (LuidsEqual(g.luid, luid)) return &g;
        }
        return nullptr;
    }

    bool GetD3D11DeviceAdapterInfo(
        ID3D11Device* device,
        LUID& outLuid,
        uint32_t& outVendorId,
        std::string* outName)
    {
        outLuid = {};
        outVendorId = 0;
        if (outName) outName->clear();
        if (!device) return false;

        ComPtr<IDXGIDevice> dxgiDev;
        if (FAILED(device->QueryInterface(IID_PPV_ARGS(&dxgiDev))) || !dxgiDev) return false;

        ComPtr<IDXGIAdapter> adapter;
        if (FAILED(dxgiDev->GetAdapter(&adapter)) || !adapter) return false;

        DXGI_ADAPTER_DESC desc{};
        if (FAILED(adapter->GetDesc(&desc))) return false;

        outLuid = desc.AdapterLuid;
        outVendorId = desc.VendorId;
        if (outName) *outName = WideToUtf8Trimmed(desc.Description);
        return true;
    }

    bool CreateD3D11DeviceForLuid(
        LUID targetLuid,
        bool requireVideoSupport,
        ComPtr<ID3D11Device>& outDevice,
        ComPtr<ID3D11DeviceContext>& outContext,
        std::string* outAdapterName)
    {
        outDevice.Reset();
        outContext.Reset();
        if (outAdapterName) outAdapterName->clear();

        ComPtr<IDXGIFactory1> factory;
        if (FAILED(CreateDXGIFactory1(IID_PPV_ARGS(&factory))) || !factory)
        {
            return false;
        }

        ComPtr<IDXGIAdapter1> matchedAdapter;
        DXGI_ADAPTER_DESC1 matchedDesc{};
        for (UINT idx = 0;; ++idx)
        {
            ComPtr<IDXGIAdapter1> adapter;
            if (factory->EnumAdapters1(idx, &adapter) == DXGI_ERROR_NOT_FOUND) break;
            if (!adapter) continue;

            DXGI_ADAPTER_DESC1 desc{};
            if (FAILED(adapter->GetDesc1(&desc))) continue;
            if (IsSoftwareOrNonHardwareAdapter(desc)) continue;
            if (LuidsEqual(desc.AdapterLuid, targetLuid))
            {
                matchedAdapter = adapter;
                matchedDesc = desc;
                break;
            }
        }
        if (!matchedAdapter) return false;

        const D3D_FEATURE_LEVEL levels[] = {D3D_FEATURE_LEVEL_11_1, D3D_FEATURE_LEVEL_11_0};
        D3D_FEATURE_LEVEL outLevel{};
        UINT flags = D3D11_CREATE_DEVICE_BGRA_SUPPORT | D3D11_CREATE_DEVICE_VIDEO_SUPPORT;

        HRESULT hr = D3D11CreateDevice(
            matchedAdapter.Get(),
            D3D_DRIVER_TYPE_UNKNOWN,
            nullptr,
            flags,
            levels,
            ARRAYSIZE(levels),
            D3D11_SDK_VERSION,
            &outDevice,
            &outLevel,
            &outContext);

        if (FAILED(hr) && !requireVideoSupport)
        {
            flags = D3D11_CREATE_DEVICE_BGRA_SUPPORT;
            hr = D3D11CreateDevice(
                matchedAdapter.Get(),
                D3D_DRIVER_TYPE_UNKNOWN,
                nullptr,
                flags,
                levels,
                ARRAYSIZE(levels),
                D3D11_SDK_VERSION,
                &outDevice,
                &outLevel,
                &outContext);
        }

        if (FAILED(hr) || !outDevice || !outContext)
        {
            outDevice.Reset();
            outContext.Reset();
            return false;
        }

        if (requireVideoSupport)
        {
            ComPtr<ID3D11VideoDevice> vdev;
            if (FAILED(outDevice.As(&vdev)) || !vdev)
            {
                outDevice.Reset();
                outContext.Reset();
                return false;
            }
        }

        EnableMultithreadProtection(outDevice.Get());
        if (outAdapterName) *outAdapterName = WideToUtf8Trimmed(matchedDesc.Description);
        return true;
    }

    bool CreateD3D11DeviceForDefaultHardware(
        bool requireVideoSupport,
        ComPtr<ID3D11Device>& outDevice,
        ComPtr<ID3D11DeviceContext>& outContext,
        LUID* outLuid,
        std::string* outAdapterName)
    {
        outDevice.Reset();
        outContext.Reset();
        if (outLuid) *outLuid = {};
        if (outAdapterName) outAdapterName->clear();

        const D3D_FEATURE_LEVEL levels[] = {D3D_FEATURE_LEVEL_11_1, D3D_FEATURE_LEVEL_11_0};
        D3D_FEATURE_LEVEL outLevel{};
        UINT flags = D3D11_CREATE_DEVICE_BGRA_SUPPORT | D3D11_CREATE_DEVICE_VIDEO_SUPPORT;

        HRESULT hr = D3D11CreateDevice(
            nullptr,
            D3D_DRIVER_TYPE_HARDWARE,
            nullptr,
            flags,
            levels,
            ARRAYSIZE(levels),
            D3D11_SDK_VERSION,
            &outDevice,
            &outLevel,
            &outContext);

        if (FAILED(hr) && !requireVideoSupport)
        {
            flags = D3D11_CREATE_DEVICE_BGRA_SUPPORT;
            hr = D3D11CreateDevice(
                nullptr,
                D3D_DRIVER_TYPE_HARDWARE,
                nullptr,
                flags,
                levels,
                ARRAYSIZE(levels),
                D3D11_SDK_VERSION,
                &outDevice,
                &outLevel,
                &outContext);
        }

        if (FAILED(hr) || !outDevice || !outContext)
        {
            outDevice.Reset();
            outContext.Reset();
            return false;
        }

        if (requireVideoSupport)
        {
            ComPtr<ID3D11VideoDevice> vdev;
            if (FAILED(outDevice.As(&vdev)) || !vdev)
            {
                outDevice.Reset();
                outContext.Reset();
                return false;
            }
        }

        EnableMultithreadProtection(outDevice.Get());
        LUID luid{};
        uint32_t vendorId = 0;
        std::string name;
        if (GetD3D11DeviceAdapterInfo(outDevice.Get(), luid, vendorId, &name))
        {
            if (outLuid) *outLuid = luid;
            if (outAdapterName) *outAdapterName = std::move(name);
        }
        return true;
    }
}
