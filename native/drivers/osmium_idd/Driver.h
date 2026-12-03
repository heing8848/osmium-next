#pragma once

#include <windows.h>
#include <bugcodes.h>
#include <wudfwdm.h>
#include <wdf.h>
#include <iddcx.h>
#include <dxgi1_5.h>
#include <d3d11_2.h>
#include <avrt.h>
#include <wrl.h>
#include <atomic>
#include <memory>
#include <mutex>
#include <thread>
#include <vector>

#include "OsmiumIddIoctl.h"

namespace osmium::idd
{
    struct SwapChainProcessor
    {
        IDDCX_SWAPCHAIN hSwapChain = nullptr;
        Microsoft::WRL::ComPtr<ID3D11Device> d3dDevice;
        HANDLE availableBufferEvent = nullptr;
        std::atomic<bool> terminate{false};
        std::thread worker;

        SwapChainProcessor(IDDCX_SWAPCHAIN ws, Microsoft::WRL::ComPtr<ID3D11Device> dev, HANDLE evt);
        ~SwapChainProcessor();
        void Run();
    };

    struct AdapterContext
    {
        WDFDEVICE wdfDevice = nullptr;
        IDDCX_ADAPTER adapter = nullptr;
        LUID adapterLuid{};
        std::mutex lock;
        IDDCX_MONITOR activeMonitor = nullptr;
        uint32_t connectorIndex = 0;
        uint32_t preferredWidth = 1920;
        uint32_t preferredHeight = 1080;
        uint32_t preferredRefreshHz = 60;
        std::vector<OsmiumIddModeSpec> modes;
        std::unique_ptr<SwapChainProcessor> swapChainProcessor;
    };

    struct MonitorContext
    {
        AdapterContext* adapterCtx = nullptr;
        uint32_t connectorIndex = 0;
    };
}

WDF_DECLARE_CONTEXT_TYPE_WITH_NAME(osmium::idd::AdapterContext, GetAdapterContext);
WDF_DECLARE_CONTEXT_TYPE_WITH_NAME(osmium::idd::MonitorContext, GetMonitorContext);
