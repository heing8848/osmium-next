#include "AppleSurfaceRegistry.h"

#include <map>
#include <mutex>

namespace
{
    struct RegisteredAppleSurface
    {
        OsmiumAppleFrameCallback callback = nullptr;
        void* userData = nullptr;
    };

    std::mutex g_AppleSurfaceMutex;
    int64_t g_NextAppleSurfaceId = 1;
    std::map<int64_t, RegisteredAppleSurface> g_AppleSurfaces;
}

extern "C"
{
    int64_t OsmiumApple_RegisterSurface(OsmiumAppleFrameCallback callback, void* userData)
    {
        if (!callback) return 0;
        std::lock_guard<std::mutex> lock(g_AppleSurfaceMutex);
        const int64_t id = g_NextAppleSurfaceId++;
        g_AppleSurfaces[id] = RegisteredAppleSurface{callback, userData};
        return id;
    }

    void OsmiumApple_UnregisterSurface(int64_t handleId)
    {
        if (handleId <= 0) return;
        std::lock_guard<std::mutex> lock(g_AppleSurfaceMutex);
        g_AppleSurfaces.erase(handleId);
    }

    int32_t OsmiumApple_DeliverPixelBuffer(int64_t handleId, CVPixelBufferRef pixelBuffer)
    {
        if (handleId <= 0 || !pixelBuffer) return 0;
        // Hold g_AppleSurfaceMutex across the lightweight texture callback so
        // OsmiumApple_UnregisterSurface can never free the Swift texture object
        // while a VideoToolbox callback is mid-invocation.
        std::lock_guard<std::mutex> lock(g_AppleSurfaceMutex);
        auto it = g_AppleSurfaces.find(handleId);
        if (it == g_AppleSurfaces.end() || !it->second.callback) return 0;
        it->second.callback(it->second.userData, pixelBuffer);
        return 1;
    }

    int32_t OsmiumApple_IsSurfaceRegistered(int64_t handleId)
    {
        if (handleId <= 0) return 0;
        std::lock_guard<std::mutex> lock(g_AppleSurfaceMutex);
        return g_AppleSurfaces.find(handleId) != g_AppleSurfaces.end() ? 1 : 0;
    }
}
