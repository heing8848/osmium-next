#include "AppleSurfaceRegistry.h"
#include "OsmiumMobileApi.h"

#include <cstdio>
#include <cstring>

static void DummyFrameCallback(void* /*userData*/, CVPixelBufferRef /*pb*/) {}

int main()
{
    uint8_t clientPub[256]{};
    int32_t clientPubLen = static_cast<int32_t>(sizeof(clientPub));
    void* clientKey = nullptr;
    if (!OsmiumMobile_GenerateKeyPair(clientPub, &clientPubLen, &clientKey) || !clientKey || clientPubLen <= 0)
    {
        std::fprintf(stderr, "FAIL: GenerateKeyPair(client)\n");
        return 1;
    }

    uint8_t hostPub[256]{};
    int32_t hostPubLen = static_cast<int32_t>(sizeof(hostPub));
    void* hostKey = nullptr;
    if (!OsmiumMobile_GenerateKeyPair(hostPub, &hostPubLen, &hostKey) || !hostKey || hostPubLen <= 0)
    {
        std::fprintf(stderr, "FAIL: GenerateKeyPair(host)\n");
        return 2;
    }

    const uint8_t token[16] = {1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16};
    const uint8_t nonce[8] = {0xAA, 0xBB, 0xCC, 0xDD, 0x11, 0x22, 0x33, 0x44};

    uint8_t clientAes[32]{};
    uint8_t clientTag[32]{};
    uint8_t hostAes[32]{};
    uint8_t hostTag[32]{};

    if (!OsmiumMobile_DeriveSessionMaterial(
            clientKey, hostPub, hostPubLen, token, nonce, 8, "OSMIUM123", clientAes, clientTag))
    {
        std::fprintf(stderr, "FAIL: DeriveSessionMaterial(client)\n");
        return 3;
    }
    if (!OsmiumMobile_DeriveHostSessionMaterial(
            hostKey, clientPub, clientPubLen, token, nonce, 8, "osmium123 ", hostAes, hostTag))
    {
        std::fprintf(stderr, "FAIL: DeriveHostSessionMaterial(host)\n");
        return 4;
    }
    if (std::memcmp(clientAes, hostAes, 32) != 0 || std::memcmp(clientTag, hostTag, 32) != 0)
    {
        std::fprintf(stderr, "FAIL: Client/Host derived material mismatch\n");
        return 5;
    }

    uint8_t audioKey[32]{};
    if (!OsmiumMobile_DeriveAudioKey(clientAes, audioKey))
    {
        std::fprintf(stderr, "FAIL: DeriveAudioKey\n");
        return 6;
    }

    OsmiumMobile_DestroyKeyPair(clientKey);
    OsmiumMobile_DestroyKeyPair(hostKey);

    void* tx = nullptr;
    char candJson[8192]{};
    if (!OsmiumMobile_CreateTransportEx(nullptr, 0, 1, &tx, candJson, static_cast<int32_t>(sizeof(candJson))) || !tx)
    {
        std::fprintf(stderr, "FAIL: CreateTransportEx(relay)\n");
        return 7;
    }
    if (!OsmiumMobile_SetTransportKey(tx, clientAes) ||
        !OsmiumMobile_SetTransportEncryption(tx, 1) ||
        !OsmiumMobile_SetTransportKcpEnabled(tx, 1))
    {
        std::fprintf(stderr, "FAIL: Transport crypto/KCP config\n");
        return 8;
    }
    OsmiumMobile_DestroyTransport(tx);

    const int64_t surfId = OsmiumApple_RegisterSurface(&DummyFrameCallback, nullptr);
    if (surfId <= 0 || !OsmiumApple_IsSurfaceRegistered(surfId))
    {
        std::fprintf(stderr, "FAIL: Surface registry\n");
        return 9;
    }
    OsmiumApple_UnregisterSurface(surfId);
    if (OsmiumApple_IsSurfaceRegistered(surfId))
    {
        std::fprintf(stderr, "FAIL: Surface unregister\n");
        return 10;
    }

    OsmiumMobileStats statsCheck{};
    statsCheck.surfaceBufferWidth = 1920;
    statsCheck.surfaceBufferHeight = 1088;
    statsCheck.cropWidth = 1920;
    statsCheck.cropHeight = 1080;
    if (statsCheck.surfaceBufferHeight != 1088 || statsCheck.cropHeight != 1080)
    {
        std::fprintf(stderr, "FAIL: Stats crop ABI\n");
        return 11;
    }

    std::printf("OSMIUM_APPLE_ABI_SMOKE_TEST_OK (pubLen=%d, surfId=%lld, statsBytes=%zu)\n",
                clientPubLen, static_cast<long long>(surfId), sizeof(OsmiumMobileStats));
    return 0;
}
