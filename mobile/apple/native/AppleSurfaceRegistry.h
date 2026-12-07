#pragma once

#include <CoreVideo/CoreVideo.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef void (*OsmiumAppleFrameCallback)(void* userData, CVPixelBufferRef pixelBuffer);

// Called from Swift/Obj-C OsmiumAppleBridge when creating/destroying a FlutterTexture.
int64_t OsmiumApple_RegisterSurface(OsmiumAppleFrameCallback callback, void* userData);
void OsmiumApple_UnregisterSurface(int64_t handleId);

// Called internally by AppleVideoDecoder when a decoded CVPixelBuffer is ready.
int32_t OsmiumApple_DeliverPixelBuffer(int64_t handleId, CVPixelBufferRef pixelBuffer);
int32_t OsmiumApple_IsSurfaceRegistered(int64_t handleId);

#ifdef __cplusplus
}
#endif
