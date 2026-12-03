// Osmium Indirect Display Driver (UMDF 2 / IddCx 1.4+)
// Provides a hot-pluggable virtual display output with dynamic custom resolutions/refresh rates
// so remote sessions get an isolated primary virtual monitor without disturbing physical displays.

#include "Driver.h"
#include <algorithm>
#include <cstring>

using Microsoft::WRL::ComPtr;

namespace osmium::idd
{
    namespace
    {
        static const OsmiumIddModeSpec kDefaultModes[] = {
            {1280, 720, 60},
            {1920, 1080, 60},
            {1920, 1080, 120},
            {1920, 1200, 60},
            {2560, 1440, 60},
            {2560, 1440, 120},
            {2560, 1600, 60},
            {2880, 1800, 60},
            {3840, 2160, 60},
            {1080, 1920, 60},
            {1440, 2560, 60},
        };

        void BuildSynthesizedEdid(uint32_t width, uint32_t height, uint32_t hz, uint8_t outEdid[128])
        {
            std::memset(outEdid, 0, 128);
            // Fixed VESA EDID 1.4 header
            outEdid[0] = 0x00;
            outEdid[1] = 0xFF;
            outEdid[2] = 0xFF;
            outEdid[3] = 0xFF;
            outEdid[4] = 0xFF;
            outEdid[5] = 0xFF;
            outEdid[6] = 0xFF;
            outEdid[7] = 0x00;
            // Manufacturer "OSM" (O=15, S=19, M=13 -> 0x3E7D), Product 0x5644 ("VD")
            outEdid[8] = 0x3E;
            outEdid[9] = 0x7D;
            outEdid[10] = 0x44;
            outEdid[11] = 0x56;
            outEdid[12] = 0x01;
            outEdid[16] = 0x01;
            outEdid[17] = 0x24; // Year 2026 (1990 + 36)
            outEdid[18] = 0x01;
            outEdid[19] = 0x04;
            outEdid[20] = 0xA5; // Digital input, 8-bit, DisplayPort
            outEdid[21] = 0x34; // 52 cm
            outEdid[22] = 0x1D; // 29 cm
            outEdid[23] = 0x78; // Gamma 2.2
            outEdid[24] = 0x06; // sRGB, preferred timing in DTD 1

            const uint32_t w = std::clamp<uint32_t>(width, 640, 4095);
            const uint32_t h = std::clamp<uint32_t>(height, 480, 4095);
            const uint32_t r = std::clamp<uint32_t>(hz, 30, 240);
            const uint32_t hBlank = 160;
            const uint32_t vBlank = 45;
            const uint64_t pixelClock10kHz = (static_cast<uint64_t>(w + hBlank) * (h + vBlank) * r) / 10000ULL;
            const uint16_t pclk = static_cast<uint16_t>(std::clamp<uint64_t>(pixelClock10kHz, 1000, 65535));

            uint8_t* dtd = outEdid + 54;
            dtd[0] = static_cast<uint8_t>(pclk & 0xFF);
            dtd[1] = static_cast<uint8_t>((pclk >> 8) & 0xFF);
            dtd[2] = static_cast<uint8_t>(w & 0xFF);
            dtd[3] = static_cast<uint8_t>(hBlank & 0xFF);
            dtd[4] = static_cast<uint8_t>(((w >> 8) & 0x0F) << 4 | ((hBlank >> 8) & 0x0F));
            dtd[5] = static_cast<uint8_t>(h & 0xFF);
            dtd[6] = static_cast<uint8_t>(vBlank & 0xFF);
            dtd[7] = static_cast<uint8_t>(((h >> 8) & 0x0F) << 4 | ((vBlank >> 8) & 0x0F));
            dtd[8] = 48;  // HSync offset
            dtd[9] = 32;  // HSync pulse
            dtd[10] = (3 << 4) | 5;
            dtd[12] = 0x04;
            dtd[13] = 0x1D;
            dtd[14] = 0x21;
            dtd[17] = 0x1E;

            // Monitor Name descriptor "Osmium VDD"
            uint8_t* nameDesc = outEdid + 72;
            nameDesc[3] = 0xFC;
            const char* monName = "Osmium VDD\n  ";
            std::memcpy(nameDesc + 5, monName, 13);

            uint8_t sum = 0;
            for (int i = 0; i < 127; ++i) sum = static_cast<uint8_t>(sum + outEdid[i]);
            outEdid[127] = static_cast<uint8_t>((256 - sum) & 0xFF);
        }

        DISPLAYCONFIG_VIDEO_SIGNAL_INFO MakeSignalInfo(uint32_t w, uint32_t h, uint32_t hz)
        {
            DISPLAYCONFIG_VIDEO_SIGNAL_INFO info{};
            const uint32_t hTotal = w + 160;
            const uint32_t vTotal = h + 45;
            info.pixelRate = static_cast<UINT64>(hTotal) * vTotal * hz;
            info.hSyncFreq.Numerator = static_cast<UINT32>(info.pixelRate);
            info.hSyncFreq.Denominator = hTotal;
            info.vSyncFreq.Numerator = hz;
            info.vSyncFreq.Denominator = 1;
            info.totalSize.cx = hTotal;
            info.totalSize.cy = vTotal;
            info.activeSize.cx = w;
            info.activeSize.cy = h;
            info.scanLineOrdering = DISPLAYCONFIG_SCANLINE_ORDERING_PROGRESSIVE;
            return info;
        }

        ComPtr<ID3D11Device> CreateRenderDevice(LUID adapterLuid)
        {
            ComPtr<IDXGIFactory5> factory;
            if (FAILED(CreateDXGIFactory2(0, IID_PPV_ARGS(&factory)))) return nullptr;
            ComPtr<IDXGIAdapter1> adapter;
            if (FAILED(factory->EnumAdapterByLuid(adapterLuid, IID_PPV_ARGS(&adapter))))
            {
                factory->EnumAdapters1(0, &adapter);
            }
            ComPtr<ID3D11Device> dev;
            D3D_FEATURE_LEVEL fl = D3D_FEATURE_LEVEL_11_0;
            D3D11CreateDevice(adapter.Get(), adapter ? D3D_DRIVER_TYPE_UNKNOWN : D3D_DRIVER_TYPE_HARDWARE,
                              nullptr, D3D11_CREATE_DEVICE_BGRA_SUPPORT, &fl, 1, D3D11_SDK_VERSION, &dev, nullptr, nullptr);
            return dev;
        }

        NTSTATUS AttachOrUpdateMonitor(AdapterContext* ctx, const OsmiumIddMonitorRequest& req)
        {
            std::lock_guard<std::mutex> guard(ctx->lock);
            ctx->connectorIndex = 0;
            ctx->preferredWidth = std::clamp<uint32_t>(req.preferredWidth ? req.preferredWidth : 1920, 640, 7680);
            ctx->preferredHeight = std::clamp<uint32_t>(req.preferredHeight ? req.preferredHeight : 1080, 480, 4320);
            ctx->preferredRefreshHz = std::clamp<uint32_t>(req.preferredRefreshHz ? req.preferredRefreshHz : 60, 30, 240);

            ctx->modes.clear();
            ctx->modes.push_back({ctx->preferredWidth, ctx->preferredHeight, ctx->preferredRefreshHz});
            // Also expose portrait counterpart automatically so DMDO_90/270 and portrait resolutions always succeed
            ctx->modes.push_back({ctx->preferredHeight, ctx->preferredWidth, ctx->preferredRefreshHz});

            const uint32_t extraCount = std::min<uint32_t>(req.extraModeCount, 16);
            for (uint32_t i = 0; i < extraCount; ++i)
            {
                if (req.extraModes[i].width >= 640 && req.extraModes[i].height >= 480)
                {
                    ctx->modes.push_back(req.extraModes[i]);
                }
            }
            for (const auto& def : kDefaultModes)
            {
                bool exists = false;
                for (const auto& m : ctx->modes)
                {
                    if (m.width == def.width && m.height == def.height && m.refreshRateHz == def.refreshRateHz)
                    {
                        exists = true;
                        break;
                    }
                }
                if (!exists) ctx->modes.push_back(def);
            }

            if (ctx->activeMonitor != nullptr)
            {
                IddCxMonitorDeparture(ctx->activeMonitor);
                ctx->activeMonitor = nullptr;
            }

            WDF_OBJECT_ATTRIBUTES monAttrs;
            WDF_OBJECT_ATTRIBUTES_INIT_CONTEXT_TYPE(&monAttrs, MonitorContext);

            uint8_t edid[128];
            BuildSynthesizedEdid(ctx->preferredWidth, ctx->preferredHeight, ctx->preferredRefreshHz, edid);

            IDDCX_MONITOR_INFO monInfo{};
            monInfo.Size = sizeof(monInfo);
            monInfo.MonitorType = DISPLAYCONFIG_OUTPUT_TECHNOLOGY_DISPLAYPORT_EXTERNAL;
            monInfo.ConnectorIndex = 0;
            monInfo.MonitorDescription.Size = sizeof(monInfo.MonitorDescription);
            monInfo.MonitorDescription.Type = IDDCX_MONITOR_DESCRIPTION_TYPE_EDID;
            monInfo.MonitorDescription.DataSize = sizeof(edid);
            monInfo.MonitorDescription.pData = edid;
            CoCreateGuid(&monInfo.MonitorContainerId);

            IDARG_IN_MONITORCREATE createIn{};
            createIn.ObjectAttributes = &monAttrs;
            createIn.pMonitorInfo = &monInfo;

            IDARG_OUT_MONITORCREATE createOut{};
            NTSTATUS status = IddCxMonitorCreate(ctx->adapter, &createIn, &createOut);
            if (!NT_SUCCESS(status)) return status;

            auto* monCtx = GetMonitorContext(createOut.MonitorObject);
            monCtx->adapterCtx = ctx;
            monCtx->connectorIndex = 0;

            IDARG_OUT_MONITORARRIVAL arriveOut{};
            status = IddCxMonitorArrival(createOut.MonitorObject, &arriveOut);
            if (NT_SUCCESS(status))
            {
                ctx->activeMonitor = createOut.MonitorObject;
            }
            return status;
        }
    }

    SwapChainProcessor::SwapChainProcessor(IDDCX_SWAPCHAIN ws, ComPtr<ID3D11Device> dev, HANDLE evt)
        : hSwapChain(ws), d3dDevice(std::move(dev)), availableBufferEvent(evt)
    {
        worker = std::thread([this]() { Run(); });
    }

    SwapChainProcessor::~SwapChainProcessor()
    {
        terminate.store(true);
        if (availableBufferEvent) SetEvent(availableBufferEvent);
        if (worker.joinable()) worker.join();
        if (hSwapChain) WdfObjectDelete(hSwapChain);
    }

    void SwapChainProcessor::Run()
    {
        DWORD taskIdx = 0;
        HANDLE avTask = AvSetMmThreadCharacteristicsW(L"Distribution", &taskIdx);

        ComPtr<IDXGIDevice> dxgiDev;
        if (d3dDevice && SUCCEEDED(d3dDevice.As(&dxgiDev)))
        {
            IDARG_IN_SWAPCHAINSETDEVICE setDev{};
            setDev.pDevice = dxgiDev.Get();
            if (SUCCEEDED(IddCxSwapChainSetDevice(hSwapChain, &setDev)))
            {
                while (!terminate.load())
                {
                    IDARG_OUT_RELEASEANDACQUIREBUFFER buf{};
                    HRESULT hr = IddCxSwapChainReleaseAndAcquireBuffer(hSwapChain, &buf);
                    if (hr == E_PENDING)
                    {
                        if (WaitForSingleObject(availableBufferEvent, 16) == WAIT_FAILED) break;
                        continue;
                    }
                    if (FAILED(hr)) break;
                    IddCxSwapChainFinishedProcessingFrame(hSwapChain);
                }
            }
        }

        if (avTask) AvRevertMmThreadCharacteristics(avTask);
    }
}

extern "C" DRIVER_INITIALIZE DriverEntry;

static EVT_WDF_DRIVER_DEVICE_ADD OsmiumIddDeviceAdd;
static EVT_WDF_IO_QUEUE_IO_DEVICE_CONTROL OsmiumIddIoDeviceControl;
static EVT_IDD_CX_ADAPTER_INIT_FINISHED OsmiumIddAdapterInitFinished;
static EVT_IDD_CX_ADAPTER_COMMIT_MODES OsmiumIddAdapterCommitModes;
static EVT_IDD_CX_PARSE_MONITOR_DESCRIPTION OsmiumIddParseMonitorDescription;
static EVT_IDD_CX_MONITOR_GET_DEFAULT_DESCRIPTION_MODES OsmiumIddGetDefaultModes;
static EVT_IDD_CX_MONITOR_QUERY_TARGET_MODES OsmiumIddQueryTargetModes;
static EVT_IDD_CX_MONITOR_ASSIGN_SWAPCHAIN OsmiumIddAssignSwapChain;
static EVT_IDD_CX_MONITOR_UNASSIGN_SWAPCHAIN OsmiumIddUnassignSwapChain;

extern "C" NTSTATUS DriverEntry(PDRIVER_OBJECT driverObject, PUNICODE_STRING registryPath)
{
    WDF_DRIVER_CONFIG config;
    WDF_DRIVER_CONFIG_INIT(&config, OsmiumIddDeviceAdd);
    return WdfDriverCreate(driverObject, registryPath, WDF_NO_OBJECT_ATTRIBUTES, &config, WDF_NO_HANDLE);
}

static NTSTATUS OsmiumIddDeviceAdd(WDFDRIVER, PWDFDEVICE_INIT pDeviceInit)
{
    IDD_CX_CLIENT_CONFIG iddCfg;
    IDD_CX_CLIENT_CONFIG_INIT(&iddCfg);
    iddCfg.EvtIddCxAdapterInitFinished = OsmiumIddAdapterInitFinished;
    iddCfg.EvtIddCxAdapterCommitModes = OsmiumIddAdapterCommitModes;
    iddCfg.EvtIddCxParseMonitorDescription = OsmiumIddParseMonitorDescription;
    iddCfg.EvtIddCxMonitorGetDefaultDescriptionModes = OsmiumIddGetDefaultModes;
    iddCfg.EvtIddCxMonitorQueryTargetModes = OsmiumIddQueryTargetModes;
    iddCfg.EvtIddCxMonitorAssignSwapChain = OsmiumIddAssignSwapChain;
    iddCfg.EvtIddCxMonitorUnassignSwapChain = OsmiumIddUnassignSwapChain;

    NTSTATUS status = IddCxDeviceInitConfig(pDeviceInit, &iddCfg);
    if (!NT_SUCCESS(status)) return status;

    WDF_OBJECT_ATTRIBUTES devAttrs;
    WDF_OBJECT_ATTRIBUTES_INIT_CONTEXT_TYPE(&devAttrs, osmium::idd::AdapterContext);
    devAttrs.EvtCleanupCallback = [](WDFOBJECT obj)
    {
        auto* ctx = GetAdapterContext(obj);
        ctx->swapChainProcessor.reset();
    };

    WDFDEVICE device = nullptr;
    status = WdfDeviceCreate(&pDeviceInit, &devAttrs, &device);
    if (!NT_SUCCESS(status)) return status;

    status = IddCxDeviceInitialize(device);
    if (!NT_SUCCESS(status)) return status;

    auto* ctx = new (GetAdapterContext(device)) osmium::idd::AdapterContext();
    ctx->wdfDevice = device;

    WDF_IO_QUEUE_CONFIG queueCfg;
    WDF_IO_QUEUE_CONFIG_INIT_DEFAULT_QUEUE(&queueCfg, WdfIoQueueDispatchSequential);
    queueCfg.EvtIoDeviceControl = OsmiumIddIoDeviceControl;
    WDFQUEUE queue = nullptr;
    status = WdfIoQueueCreate(device, &queueCfg, WDF_NO_OBJECT_ATTRIBUTES, &queue);
    if (!NT_SUCCESS(status)) return status;

    return WdfDeviceCreateDeviceInterface(device, &GUID_DEVINTERFACE_OSMIUM_IDD, nullptr);
}

static void OsmiumIddIoDeviceControl(
    WDFQUEUE queue,
    WDFREQUEST request,
    size_t outputBufferLength,
    size_t inputBufferLength,
    ULONG ioControlCode)
{
    WDFDEVICE device = WdfIoQueueGetDevice(queue);
    auto* ctx = GetAdapterContext(device);
    NTSTATUS status = STATUS_INVALID_DEVICE_REQUEST;
    size_t bytesReturned = 0;

    switch (ioControlCode)
    {
    case IOCTL_OSMIUM_IDD_ATTACH_MONITOR:
    case IOCTL_OSMIUM_IDD_UPDATE_MODES:
    {
        OsmiumIddMonitorRequest* req = nullptr;
        if (inputBufferLength >= sizeof(OsmiumIddMonitorRequest) &&
            NT_SUCCESS(WdfRequestRetrieveInputBuffer(request, sizeof(OsmiumIddMonitorRequest),
                                                     reinterpret_cast<PVOID*>(&req), nullptr)))
        {
            status = osmium::idd::AttachOrUpdateMonitor(ctx, *req);
        }
        else
        {
            status = STATUS_BUFFER_TOO_SMALL;
        }
        break;
    }
    case IOCTL_OSMIUM_IDD_DETACH_MONITOR:
    {
        std::lock_guard<std::mutex> guard(ctx->lock);
        ctx->swapChainProcessor.reset();
        if (ctx->activeMonitor != nullptr)
        {
            status = IddCxMonitorDeparture(ctx->activeMonitor);
            ctx->activeMonitor = nullptr;
        }
        else
        {
            status = STATUS_SUCCESS;
        }
        break;
    }
    case IOCTL_OSMIUM_IDD_QUERY_STATE:
    {
        OsmiumIddStateResponse* out = nullptr;
        if (outputBufferLength >= sizeof(OsmiumIddStateResponse) &&
            NT_SUCCESS(WdfRequestRetrieveOutputBuffer(request, sizeof(OsmiumIddStateResponse),
                                                      reinterpret_cast<PVOID*>(&out), nullptr)))
        {
            std::lock_guard<std::mutex> guard(ctx->lock);
            out->version = 1;
            out->monitorAttached = ctx->activeMonitor != nullptr ? 1U : 0U;
            out->connectorIndex = ctx->connectorIndex;
            out->activeWidth = ctx->preferredWidth;
            out->activeHeight = ctx->preferredHeight;
            out->activeRefreshHz = ctx->preferredRefreshHz;
            out->adapterLuidLow = ctx->adapterLuid.LowPart;
            out->adapterLuidHigh = ctx->adapterLuid.HighPart;
            bytesReturned = sizeof(OsmiumIddStateResponse);
            status = STATUS_SUCCESS;
        }
        else
        {
            status = STATUS_BUFFER_TOO_SMALL;
        }
        break;
    }
    default:
        break;
    }

    WdfRequestCompleteWithInformation(request, status, bytesReturned);
}

static NTSTATUS OsmiumIddAdapterInitFinished(IDDCX_ADAPTER adapterObject, const IDARG_IN_ADAPTER_INIT_FINISHED* pInArgs)
{
    if (!NT_SUCCESS(pInArgs->AdapterInitStatus)) return pInArgs->AdapterInitStatus;
    return STATUS_SUCCESS;
}

static NTSTATUS OsmiumIddAdapterCommitModes(IDDCX_ADAPTER, const IDARG_IN_COMMITMODES*)
{
    return STATUS_SUCCESS;
}

static NTSTATUS OsmiumIddParseMonitorDescription(
    const IDARG_IN_PARSEMONITORDESCRIPTION* pInArgs,
    IDARG_OUT_PARSEMONITORDESCRIPTION* pOutArgs)
{
    pOutArgs->MonitorModeBufferOutputCount = 1;
    if (pInArgs->MonitorModeBufferInputCount < 1) return STATUS_SUCCESS;

    uint32_t w = 1920, h = 1080;
    if (pInArgs->MonitorDescription.DataSize >= 128 && pInArgs->MonitorDescription.pData)
    {
        const auto* dtd = static_cast<const uint8_t*>(pInArgs->MonitorDescription.pData) + 54;
        uint32_t parsedW = dtd[2] | (((dtd[4] >> 4) & 0x0F) << 8);
        uint32_t parsedH = dtd[5] | (((dtd[7] >> 4) & 0x0F) << 8);
        if (parsedW >= 640 && parsedH >= 480)
        {
            w = parsedW;
            h = parsedH;
        }
    }

    pInArgs->pMonitorModes[0].Size = sizeof(IDDCX_MONITOR_MODE);
    pInArgs->pMonitorModes[0].Origin = IDDCX_MONITOR_MODE_ORIGIN_MONITORDESCRIPTOR;
    pInArgs->pMonitorModes[0].MonitorVideoSignalInfo = osmium::idd::MakeSignalInfo(w, h, 60);
    pOutArgs->PreferredMonitorModeIdx = 0;
    return STATUS_SUCCESS;
}

static NTSTATUS OsmiumIddGetDefaultModes(
    IDDCX_MONITOR monitorObject,
    const IDARG_IN_GETDEFAULTDESCRIPTIONMODES* pInArgs,
    IDARG_OUT_GETDEFAULTDESCRIPTIONMODES* pOutArgs)
{
    auto* monCtx = GetMonitorContext(monitorObject);
    auto* ctx = monCtx->adapterCtx;
    std::lock_guard<std::mutex> guard(ctx->lock);
    const UINT count = static_cast<UINT>(ctx->modes.size());
    pOutArgs->DefaultMonitorModeBufferOutputCount = count;
    if (pInArgs->DefaultMonitorModeBufferInputCount < count) return STATUS_SUCCESS;

    for (UINT i = 0; i < count; ++i)
    {
        pInArgs->pDefaultMonitorModes[i].Size = sizeof(IDDCX_MONITOR_MODE);
        pInArgs->pDefaultMonitorModes[i].Origin = IDDCX_MONITOR_MODE_ORIGIN_DRIVER;
        pInArgs->pDefaultMonitorModes[i].MonitorVideoSignalInfo =
            osmium::idd::MakeSignalInfo(ctx->modes[i].width, ctx->modes[i].height, ctx->modes[i].refreshRateHz);
    }
    pOutArgs->PreferredMonitorModeIdx = 0;
    return STATUS_SUCCESS;
}

static NTSTATUS OsmiumIddQueryTargetModes(
    IDDCX_MONITOR monitorObject,
    const IDARG_IN_QUERYTARGETMODES* pInArgs,
    IDARG_OUT_QUERYTARGETMODES* pOutArgs)
{
    auto* monCtx = GetMonitorContext(monitorObject);
    auto* ctx = monCtx->adapterCtx;
    std::lock_guard<std::mutex> guard(ctx->lock);
    const UINT count = static_cast<UINT>(ctx->modes.size());
    pOutArgs->TargetModeBufferOutputCount = count;
    if (pInArgs->TargetModeBufferInputCount < count) return STATUS_SUCCESS;

    for (UINT i = 0; i < count; ++i)
    {
        pInArgs->pTargetModes[i].Size = sizeof(IDDCX_TARGET_MODE);
        pInArgs->pTargetModes[i].TargetVideoSignalInfo.targetVideoSignalInfo =
            osmium::idd::MakeSignalInfo(ctx->modes[i].width, ctx->modes[i].height, ctx->modes[i].refreshRateHz);
    }
    return STATUS_SUCCESS;
}

static NTSTATUS OsmiumIddAssignSwapChain(IDDCX_MONITOR monitorObject, const IDARG_IN_SETSWAPCHAIN* pInArgs)
{
    auto* monCtx = GetMonitorContext(monitorObject);
    auto* ctx = monCtx->adapterCtx;
    std::lock_guard<std::mutex> guard(ctx->lock);
    ctx->adapterLuid = pInArgs->RenderAdapterLuid;
    auto dev = osmium::idd::CreateRenderDevice(pInArgs->RenderAdapterLuid);
    if (!dev) return STATUS_DEVICE_DOES_NOT_EXIST;
    ctx->swapChainProcessor = std::make_unique<osmium::idd::SwapChainProcessor>(
        pInArgs->hSwapChain, std::move(dev), pInArgs->hNextSurfaceAvailable);
    return STATUS_SUCCESS;
}

static NTSTATUS OsmiumIddUnassignSwapChain(IDDCX_MONITOR monitorObject)
{
    auto* monCtx = GetMonitorContext(monitorObject);
    auto* ctx = monCtx->adapterCtx;
    std::lock_guard<std::mutex> guard(ctx->lock);
    ctx->swapChainProcessor.reset();
    return STATUS_SUCCESS;
}
