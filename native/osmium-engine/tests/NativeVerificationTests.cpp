#include "../include/OsmiumNative.h"
#include "../include/OsmiumProtocol.h"
#include "../src/VirtualDisplayManager.h"
#include "../../drivers/osmium_idd/OsmiumIddIoctl.h"

#include <cassert>
#include <cstddef>
#include <cstdint>
#include <cstring>
#include <iostream>
#include <string>
#include <thread>
#include <vector>

namespace
{
    bool RectsOverlap(int32_t ax, int32_t ay, int32_t aw, int32_t ah,
                      int32_t bx, int32_t by, int32_t bw, int32_t bh)
    {
        return ax < (bx + bw) && (ax + aw) > bx &&
               ay < (by + bh) && (ay + ah) > by;
    }

    int Fail(const char* checkName, const std::string& detail)
    {
        std::cerr << "[FAIL] " << checkName << ": " << detail << std::endl;
        return 1;
    }

    int TestAbiAndProtocolLayout()
    {
        if (sizeof(OsmiumHostConfig) != 80)
        {
            return Fail("ABI.OsmiumHostConfig.Size",
                        "expected 80, got " + std::to_string(sizeof(OsmiumHostConfig)));
        }
        if (offsetof(OsmiumHostConfig, preferredEncoderGpuId) != 48)
        {
            return Fail("ABI.OsmiumHostConfig.preferredEncoderGpuId",
                        "expected 48, got " + std::to_string(offsetof(OsmiumHostConfig, preferredEncoderGpuId)));
        }
        if (offsetof(OsmiumHostConfig, enableVirtualDisplay) != 56)
        {
            return Fail("ABI.OsmiumHostConfig.enableVirtualDisplay",
                        "expected 56, got " + std::to_string(offsetof(OsmiumHostConfig, enableVirtualDisplay)));
        }
        if (offsetof(OsmiumHostConfig, virtualDisplayOrientation) != 72)
        {
            return Fail("ABI.OsmiumHostConfig.virtualDisplayOrientation",
                        "expected 72, got " + std::to_string(offsetof(OsmiumHostConfig, virtualDisplayOrientation)));
        }
        if (static_cast<uint8_t>(osmium::proto::AppPacketType::ControlVirtualDisplay) != 0x42)
        {
            return Fail("Protocol.ControlVirtualDisplay", "expected packet type 0x42");
        }
        if (sizeof(osmium::proto::ControlVirtualDisplayPayload) != 24)
        {
            return Fail("Protocol.ControlVirtualDisplayPayload.Size",
                        "expected 24, got " + std::to_string(sizeof(osmium::proto::ControlVirtualDisplayPayload)));
        }
        if (osmium::proto::SelectKcpChannel(osmium::proto::AppPacketType::ControlVirtualDisplay, nullptr, 0) !=
            osmium::proto::kKcpConvControl)
        {
            return Fail("Protocol.SelectKcpChannel", "ControlVirtualDisplay must route via reliable KCP control");
        }
        if (static_cast<uint8_t>(osmium::proto::AppPacketType::ControlFeedback) != 0x36 ||
            static_cast<uint8_t>(osmium::proto::ControlFeedbackStatus::Applied) != 1 ||
            sizeof(osmium::proto::ControlFeedbackPayload) != 8 ||
            offsetof(osmium::proto::ControlFeedbackPayload, actionSeq) != 4 ||
            offsetof(osmium::proto::ControlFeedbackPayload, status) != 6)
        {
            return Fail("Protocol.ControlFeedbackPayload", "expected type 0x36, Applied=1, 8B with actionSeq/status");
        }
        osmium::proto::ControlFeedbackPayload feedback{};
        if (osmium::proto::SelectKcpChannel(osmium::proto::AppPacketType::ControlFeedback, &feedback, sizeof(feedback)) !=
            osmium::proto::kKcpConvControl)
        {
            return Fail("Protocol.ControlFeedbackPayload.Channel", "ACK must use reliable KCP control");
        }
        if (sizeof(OsmiumIddMonitorRequest) != 212 || sizeof(OsmiumIddStateResponse) != 32)
        {
            return Fail("IDD.IoctlStructSize", "unexpected IOCTL struct size");
        }
        std::cout << "[PASS] ABI & Protocol Layout (OsmiumHostConfig=80B, ControlVirtualDisplay=0x42/24B, ControlFeedback=0x36/8B, IDD IOCTL=212B/32B)" << std::endl;
        return 0;
    }

    int TestFiveMonitorVirtualPrimaryTopology()
    {
        using namespace osmium;

        // Simulate user's exact 4-physical-screen setup:
        // 1 built-in laptop panel + 3 external monitors with mixed negative/positive coordinates,
        // portrait rotation, and per-monitor DPI scaling (100%..200%).
        std::vector<DisplayMonitorSnapshot> physical(4);

        physical[0].gdiDeviceName = L"\\\\.\\DISPLAY1";
        physical[0].adapterDeviceId = L"PCI\\VEN_8086&DEV_A780";
        physical[0].left = 0;
        physical[0].top = 0;
        physical[0].width = 2560;
        physical[0].height = 1600;
        physical[0].refreshRateHz = 120;
        physical[0].orientation = 0;
        physical[0].dpiScalePercent = 150;
        physical[0].isPrimary = true;

        physical[1].gdiDeviceName = L"\\\\.\\DISPLAY2";
        physical[1].adapterDeviceId = L"PCI\\VEN_10DE&DEV_2684_EXT1";
        physical[1].left = 2560;
        physical[1].top = -280;
        physical[1].width = 3840;
        physical[1].height = 2160;
        physical[1].refreshRateHz = 144;
        physical[1].orientation = 0;
        physical[1].dpiScalePercent = 200;
        physical[1].isPrimary = false;

        physical[2].gdiDeviceName = L"\\\\.\\DISPLAY3";
        physical[2].adapterDeviceId = L"PCI\\VEN_10DE&DEV_2684_EXT2";
        physical[2].left = -1080;
        physical[2].top = -320;
        physical[2].width = 1080;
        physical[2].height = 1920;
        physical[2].refreshRateHz = 60;
        physical[2].orientation = 1; // Portrait 90 deg
        physical[2].dpiScalePercent = 100;
        physical[2].isPrimary = false;

        physical[3].gdiDeviceName = L"\\\\.\\DISPLAY4";
        physical[3].adapterDeviceId = L"PCI\\VEN_10DE&DEV_2684_EXT3";
        physical[3].left = 0;
        physical[3].top = 1600;
        physical[3].width = 2560;
        physical[3].height = 1440;
        physical[3].refreshRateHz = 165;
        physical[3].orientation = 0;
        physical[3].dpiScalePercent = 125;
        physical[3].isPrimary = false;

        for (int orientCase = 0; orientCase < 2; ++orientCase)
        {
            VirtualDisplayConfigRequest req{};
            req.enabled = true;
            req.makePrimary = true;
            req.isolateInput = true;
            req.width = 2560;
            req.height = 1600;
            req.refreshRateHz = 120;
            req.dpiScalePercent = 175;
            req.orientation = orientCase; // 0 = Landscape (2560x1600), 1 = Portrait (swapped 1600x2560)

            const auto plan = VirtualDisplayManager::ComputeVirtualPrimaryLayout(
                physical, req, L"\\\\.\\DISPLAY5_OSMIUM_VDD");

            const int32_t expectedVirtW = (orientCase == 1) ? 1600 : 2560;
            const int32_t expectedVirtH = (orientCase == 1) ? 2560 : 1600;

            if (!plan.virtualPrimary.isPrimary || !plan.virtualPrimary.isVirtual)
                return Fail("Topology.VirtualFlags", "virtual display must be marked primary + virtual");
            if (plan.virtualPrimary.left != 0 || plan.virtualPrimary.top != 0)
                return Fail("Topology.VirtualOrigin", "virtual primary display must be anchored at (0,0)");
            if (plan.virtualPrimary.width != expectedVirtW || plan.virtualPrimary.height != expectedVirtH)
                return Fail("Topology.VirtualDimensions", "unexpected virtual dimensions for orientation");
            if (plan.virtualPrimary.dpiScalePercent != 175)
                return Fail("Topology.VirtualDpi", "expected virtual DPI 175%");
            if (plan.physicalExtended.size() != 4)
                return Fail("Topology.PhysicalCount", "all 4 physical displays must remain active in extended mode");

            for (size_t i = 0; i < plan.physicalExtended.size(); ++i)
            {
                const auto& m = plan.physicalExtended[i];
                const auto& orig = physical[i];
                if (m.isPrimary)
                    return Fail("Topology.PhysicalNonPrimary", "physical display remained marked primary");
                if (m.width != orig.width || m.height != orig.height ||
                    m.refreshRateHz != orig.refreshRateHz ||
                    m.orientation != orig.orientation ||
                    m.dpiScalePercent != orig.dpiScalePercent)
                {
                    return Fail("Topology.PhysicalModePreserved", "physical display resolution/Hz/orientation/DPI changed");
                }
                if (RectsOverlap(0, 0, plan.virtualPrimary.width, plan.virtualPrimary.height,
                                 m.left, m.top, m.width, m.height))
                {
                    return Fail("Topology.NoOverlapWithVirtual", "physical display overlaps virtual primary display");
                }
            }

            // Verify 100% preserved pairwise relative vectors across all C(4,2) = 6 physical monitor pairs
            for (size_t i = 0; i < physical.size(); ++i)
            {
                for (size_t j = i + 1; j < physical.size(); ++j)
                {
                    const int32_t origDx = physical[j].left - physical[i].left;
                    const int32_t origDy = physical[j].top - physical[i].top;
                    const int32_t newDx = plan.physicalExtended[j].left - plan.physicalExtended[i].left;
                    const int32_t newDy = plan.physicalExtended[j].top - plan.physicalExtended[i].top;
                    if (origDx != newDx || origDy != newDy)
                    {
                        return Fail("Topology.PairwiseRelativeOffsets",
                                    "pairwise offset changed between physical monitors " +
                                    std::to_string(i) + " and " + std::to_string(j));
                    }
                }
            }
        }

        // Verify crash-recovery snapshot JSON round-trip
        const std::string json = VirtualDisplayManager::SerializeSnapshotJson(physical);
        const auto restored = VirtualDisplayManager::ParseSnapshotJson(json);
        if (restored.size() != physical.size())
        {
            return Fail("Snapshot.RoundTripCount",
                        "expected 4 monitors, got " + std::to_string(restored.size()));
        }
        for (size_t i = 0; i < physical.size(); ++i)
        {
            if (restored[i].gdiDeviceName != physical[i].gdiDeviceName ||
                restored[i].left != physical[i].left ||
                restored[i].top != physical[i].top ||
                restored[i].width != physical[i].width ||
                restored[i].height != physical[i].height ||
                restored[i].refreshRateHz != physical[i].refreshRateHz ||
                restored[i].orientation != physical[i].orientation ||
                restored[i].dpiScalePercent != physical[i].dpiScalePercent ||
                restored[i].isPrimary != physical[i].isPrimary)
            {
                return Fail("Snapshot.RoundTripField",
                            "snapshot mismatch at monitor index " + std::to_string(i));
            }
        }

        // Verify gap-compaction closes disconnected islands (e.g. if a lingering virtual display sat
        // between DISPLAY2 [3840..5760) and DISPLAY5 [7040..10880)) while leaving contiguous layouts intact.
        {
            const auto untouched = VirtualDisplayManager::CompactPhysicalMonitors(physical);
            for (size_t i = 0; i < physical.size(); ++i)
            {
                if (untouched[i].left != physical[i].left || untouched[i].top != physical[i].top)
                {
                    return Fail("Topology.CompactContiguousUntouched",
                                "contiguous physical monitor shifted unexpectedly at index " + std::to_string(i));
                }
            }

            std::vector<DisplayMonitorSnapshot> gapped = {
                {L"\\\\.\\DISPLAY1", L"PCI\\VEN_8086", 0, 0, 3840, 2160, 60, 0, 150, true, false},
                {L"\\\\.\\DISPLAY2", L"PCI\\VEN_8086", 3840, 0, 1920, 1080, 60, 0, 100, false, false},
                {L"\\\\.\\DISPLAY5", L"PCI\\VEN_10DE", 7040, 0, 3840, 2160, 60, 0, 150, false, false}
            };
            const auto compacted = VirtualDisplayManager::CompactPhysicalMonitors(gapped);
            if (compacted.size() != 3 ||
                compacted[0].left != 0 || compacted[1].left != 3840 || compacted[2].left != 5760)
            {
                return Fail("Topology.CompactGapClosed",
                            "expected DISPLAY5 compacted from 7040 to 5760, got " +
                            std::to_string(compacted.size() == 3 ? compacted[2].left : -1));
            }
        }

        std::cout << "[PASS] 5-Monitor Virtual Primary Layout (4 physical + 1 virtual primary, landscape & portrait, 0 overlap, 100% pairwise offsets, gap compaction & snapshot round-trip)" << std::endl;
        return 0;
    }

    int TestLiveEngineExportsAndEncryptedLoopback()
    {
        if (!Osmium_Init(nullptr, nullptr))
        {
            return Fail("Engine.Init", "Osmium_Init returned 0");
        }

        // Query virtual display driver availability (returns 0 or 1 cleanly without crashing)
        const int32_t vddAvail = Osmium_IsVirtualDisplayDriverAvailable();
        if (vddAvail != 0 && vddAvail != 1)
        {
            Osmium_Shutdown();
            return Fail("Engine.IsVirtualDisplayDriverAvailable", "unexpected return value");
        }

        void* hostTransport = nullptr;
        void* clientTransport = nullptr;
        char hostCandidates[8192]{};
        char clientCandidates[8192]{};

        // Pass non-empty local dummy STUN ("127.0.0.1", port 0 -> bind UDP sockets without external STUN timeout)
        // Wait: port 0 with non-null stunHost or port 9? Let's check: stunPort == 0 && stunHost == nullptr creates relay-only;
        // stunHost = "127.0.0.1", stunPort = 9 binds real local UDP sockets & gathers LAN/Tailscale candidates!
        if (!Osmium_CreateTransport("127.0.0.1", 9, 1, &hostTransport, hostCandidates, sizeof(hostCandidates)) ||
            hostTransport == nullptr)
        {
            Osmium_Shutdown();
            return Fail("Engine.CreateHostTransport", "Osmium_CreateTransport failed for host");
        }

        if (!Osmium_CreateTransport("127.0.0.1", 9, 1, &clientTransport, clientCandidates, sizeof(clientCandidates)) ||
            clientTransport == nullptr)
        {
            Osmium_DestroyTransport(hostTransport);
            Osmium_Shutdown();
            return Fail("Engine.CreateClientTransport", "Osmium_CreateTransport failed for client");
        }

        if (std::strlen(hostCandidates) < 2 || hostCandidates[0] != '[')
        {
            Osmium_DestroyTransport(clientTransport);
            Osmium_DestroyTransport(hostTransport);
            Osmium_Shutdown();
            return Fail("Engine.CandidatesJson", "expected JSON array of gathered local candidates");
        }

        // Verify loopback P2P hole punch + AES-256-GCM + KCP authentication if local IPv4 candidate is present
        if (std::strstr(hostCandidates, "\"port\":") != nullptr &&
            std::strstr(clientCandidates, "\"port\":") != nullptr)
        {
            uint8_t sessionToken[16]{};
            uint8_t aesKey[32]{};
            uint8_t authTag[32]{};
            for (int i = 0; i < 16; ++i) sessionToken[i] = static_cast<uint8_t>(0x10 + i);
            for (int i = 0; i < 32; ++i)
            {
                aesKey[i] = static_cast<uint8_t>(0x30 + i);
                authTag[i] = static_cast<uint8_t>(0x70 + i);
            }

            int32_t hostOk = 0;
            int32_t clientOk = 0;
            int32_t hostRoute = 0;
            int32_t clientRoute = 0;
            char hostEp[128]{};
            char clientEp[128]{};

            std::thread tHost([&]() {
                hostOk = Osmium_ConnectPeerP2P(
                    hostTransport, sessionToken, 1, clientCandidates, 2500,
                    &hostRoute, hostEp, sizeof(hostEp));
            });
            std::thread tClient([&]() {
                clientOk = Osmium_ConnectPeerP2P(
                    clientTransport, sessionToken, 2, hostCandidates, 2500,
                    &clientRoute, clientEp, sizeof(clientEp));
            });
            tHost.join();
            tClient.join();

            if (!hostOk || !clientOk)
            {
                Osmium_DestroyTransport(clientTransport);
                Osmium_DestroyTransport(hostTransport);
                Osmium_Shutdown();
                return Fail("Engine.ConnectPeerP2P", "localhost UDP P2P punch failed");
            }

            Osmium_SetTransportKey(hostTransport, aesKey);
            Osmium_SetTransportKey(clientTransport, aesKey);
            Osmium_SetTransportEncryption(hostTransport, 1);
            Osmium_SetTransportEncryption(clientTransport, 1);
            Osmium_SetTransportKcpEnabled(hostTransport, 1);
            Osmium_SetTransportKcpEnabled(clientTransport, 1);

            OsmiumClientConfig reqProfile{};
            reqProfile.targetWidth = 2560;
            reqProfile.targetHeight = 1600;
            reqProfile.fps = 120;
            reqProfile.bitrateKbps = 24000;
            reqProfile.codecPreference = 2;

            OsmiumClientConfig negotiated{};
            int32_t authHostOk = 0;
            int32_t authClientOk = 0;

            std::thread tAuthHost([&]() {
                authHostOk = Osmium_WaitClientAuthHost(
                    hostTransport, authTag, nullptr, 0, 3000, &negotiated);
            });
            std::thread tAuthClient([&]() {
                authClientOk = Osmium_AuthenticateClient(
                    clientTransport, authTag, &reqProfile, 3000);
            });
            tAuthHost.join();
            tAuthClient.join();

            if (authHostOk != 1 || authClientOk != 1 ||
                negotiated.targetWidth != 2560 || negotiated.targetHeight != 1600 || negotiated.fps != 120)
            {
                Osmium_DestroyTransport(clientTransport);
                Osmium_DestroyTransport(hostTransport);
                Osmium_Shutdown();
                return Fail("Engine.EncryptedAuthHandshake",
                            "AES-256-GCM + KCP authentication handshake failed");
            }

            std::cout << "[PASS] Live OsmiumEngine.dll UDP Punch (route=" << clientRoute
                      << ", ep=" << clientEp << ") + AES-256-GCM/KCP Auth Handshake" << std::endl;
        }

        Osmium_DestroyTransport(clientTransport);
        Osmium_DestroyTransport(hostTransport);
        Osmium_Shutdown();
        return 0;
    }
}

int main(int argc, char** argv)
{
    std::string mode = (argc > 1 && argv[1] != nullptr) ? argv[1] : "all";
    int rc = 0;

    if (mode == "all" || mode == "abi" || mode == "virtual-display")
    {
        rc |= TestAbiAndProtocolLayout();
        rc |= TestFiveMonitorVirtualPrimaryTopology();
    }
    if (mode == "all" || mode == "transport" || mode == "tailscale")
    {
        rc |= TestLiveEngineExportsAndEncryptedLoopback();
    }

    if (rc == 0)
    {
        std::cout << "NATIVE VERIFY OK (" << mode << ")" << std::endl;
    }
    return rc;
}
