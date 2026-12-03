#pragma once

#include <stdint.h>

#ifdef _WIN32
#include <initguid.h>
#include <winioctl.h>

// {A9E472D1-6B8F-4E2A-9D55-1F8C3B7E90A1}
DEFINE_GUID(GUID_DEVINTERFACE_OSMIUM_IDD,
    0xa9e472d1, 0x6b8f, 0x4e2a, 0x9d, 0x55, 0x1f, 0x8c, 0x3b, 0x7e, 0x90, 0xa1);

#define OSMIUM_IDD_HARDWARE_ID L"ROOT\\OsmiumVirtualDisplay"
#define OSMIUM_IDD_INF_NAME    L"osmium_idd.inf"

#define FILE_DEVICE_OSMIUM_IDD 0x8942

#define IOCTL_OSMIUM_IDD_ATTACH_MONITOR \
    CTL_CODE(FILE_DEVICE_OSMIUM_IDD, 0x801, METHOD_BUFFERED, FILE_ANY_ACCESS)

#define IOCTL_OSMIUM_IDD_UPDATE_MODES \
    CTL_CODE(FILE_DEVICE_OSMIUM_IDD, 0x802, METHOD_BUFFERED, FILE_ANY_ACCESS)

#define IOCTL_OSMIUM_IDD_DETACH_MONITOR \
    CTL_CODE(FILE_DEVICE_OSMIUM_IDD, 0x803, METHOD_BUFFERED, FILE_ANY_ACCESS)

#define IOCTL_OSMIUM_IDD_QUERY_STATE \
    CTL_CODE(FILE_DEVICE_OSMIUM_IDD, 0x804, METHOD_BUFFERED, FILE_ANY_ACCESS)

#pragma pack(push, 1)

typedef struct OsmiumIddModeSpec
{
    uint32_t width;
    uint32_t height;
    uint32_t refreshRateHz;
} OsmiumIddModeSpec;

typedef struct OsmiumIddMonitorRequest
{
    uint32_t connectorIndex;
    uint32_t preferredWidth;
    uint32_t preferredHeight;
    uint32_t preferredRefreshHz;
    uint32_t extraModeCount;
    OsmiumIddModeSpec extraModes[16];
} OsmiumIddMonitorRequest;

typedef struct OsmiumIddStateResponse
{
    uint32_t version;
    uint32_t monitorAttached;
    uint32_t connectorIndex;
    uint32_t activeWidth;
    uint32_t activeHeight;
    uint32_t activeRefreshHz;
    uint32_t adapterLuidLow;
    int32_t adapterLuidHigh;
} OsmiumIddStateResponse;

#pragma pack(pop)
#endif
