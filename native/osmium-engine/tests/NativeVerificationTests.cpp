#include "../include/OsmiumNative.h"
#include "../include/OsmiumProtocol.h"
#include "../include/OsmiumKcp.h"
#include "../src/DriverSetupHelper.h"
#include "../src/HostPrivacyScreen.h"
#include "../src/HostSystemAgent.h"
#include "../src/VirtualDisplayManager.h"
#include "../../drivers/osmium_idd/OsmiumIddIoctl.h"

#include <cassert>
#include <chrono>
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
        if (static_cast<uint8_t>(osmium::proto::AppPacketType::HostCursorShape) != 0x43 ||
            sizeof(osmium::proto::HostCursorShapeHeader) != 38 ||
            (osmium::proto::kLocalPeerCaps & osmium::proto::kPeerCapCursorStream) == 0)
        {
            return Fail("Protocol.HostCursorShape", "expected type 0x43, 38B header, and kPeerCapCursorStream advertised");
        }
        if (osmium::proto::SelectKcpChannel(osmium::proto::AppPacketType::HostCursorShape, nullptr, 0) !=
            osmium::proto::kKcpConvControl)
        {
            return Fail("Protocol.HostCursorShape.Channel", "HostCursorShape must route via reliable KCP control");
        }
        if (sizeof(OsmiumRemoteCursorInfo) != 80 ||
            offsetof(OsmiumRemoteCursorInfo, shapeHash) != 48 ||
            offsetof(OsmiumRemoteCursorInfo, normX) != 52 ||
            offsetof(OsmiumRemoteCursorInfo, normY) != 56 ||
            offsetof(OsmiumRemoteCursorInfo, bgraPixels) != 64 ||
            offsetof(OsmiumRemoteCursorInfo, bgraBytes) != 72)
        {
            return Fail("ABI.OsmiumRemoteCursorInfo",
                        "expected 80B (shapeHash=48, normX=52, normY=56, bgraPixels=64, bgraBytes=72), got size=" +
                        std::to_string(sizeof(OsmiumRemoteCursorInfo)) +
                        " bgraPixels=" + std::to_string(offsetof(OsmiumRemoteCursorInfo, bgraPixels)));
        }
        std::cout << "[PASS] ABI & Protocol Layout (OsmiumHostConfig=80B, OsmiumRemoteCursorInfo=80B, HostCursorShape=0x43/38B, ControlVirtualDisplay=0x42/24B, ControlFeedback=0x36/8B, IDD IOCTL=212B/32B)" << std::endl;
        return 0;
    }

    int TestDualDibCursorExtraction()
    {
        auto makeRgbaCursor = [](uint8_t r, uint8_t g, uint8_t b, uint8_t a) -> HCURSOR
        {
            constexpr int kSz = 32;
            BITMAPV5HEADER bi{};
            bi.bV5Size = sizeof(bi);
            bi.bV5Width = kSz;
            bi.bV5Height = -kSz;
            bi.bV5Planes = 1;
            bi.bV5BitCount = 32;
            bi.bV5Compression = BI_BITFIELDS;
            bi.bV5RedMask = 0x00FF0000;
            bi.bV5GreenMask = 0x0000FF00;
            bi.bV5BlueMask = 0x000000FF;
            bi.bV5AlphaMask = 0xFF000000;

            HDC hdc = GetDC(nullptr);
            void* bits = nullptr;
            HBITMAP hColor = CreateDIBSection(hdc, reinterpret_cast<BITMAPINFO*>(&bi), DIB_RGB_COLORS, &bits, nullptr, 0);
            ReleaseDC(nullptr, hdc);
            if (!hColor || !bits) return nullptr;

            auto* px = static_cast<uint32_t*>(bits);
            std::memset(px, 0, kSz * kSz * 4);
            // Draw an 8x8 central square with premultiplied ARGB
            const uint32_t pb = (static_cast<uint32_t>(b) * a + 127U) / 255U;
            const uint32_t pg = (static_cast<uint32_t>(g) * a + 127U) / 255U;
            const uint32_t pr = (static_cast<uint32_t>(r) * a + 127U) / 255U;
            const uint32_t val = pb | (pg << 8) | (pr << 16) | (static_cast<uint32_t>(a) << 24);
            for (int y = 8; y < 16; ++y)
            {
                for (int x = 8; x < 16; ++x)
                {
                    px[y * kSz + x] = val;
                }
            }

            // Standard Win32 transparent AND-mask (all 1-bits = transparent background)
            std::vector<uint8_t> maskBits(static_cast<size_t>(kSz) * (kSz / 8), 0xFF);
            HBITMAP hMask = CreateBitmap(kSz, kSz, 1, 1, maskBits.data());
            ICONINFO ii{};
            ii.fIcon = FALSE;
            ii.xHotspot = 8;
            ii.yHotspot = 8;
            ii.hbmColor = hColor;
            ii.hbmMask = hMask;
            HCURSOR hc = CreateIconIndirect(&ii);
            DeleteObject(hColor);
            if (hMask) DeleteObject(hMask);
            return hc;
        };

        auto makeMonochromeXorCursor = []() -> HCURSOR
        {
            constexpr int kSz = 32;
            constexpr int kRowBytes = kSz / 8;
            // Double-height 1bpp bitmap: top kSz rows = AND mask (all 1 = preserve bg),
            // bottom kSz rows = XOR mask (1 at central vertical bar = invert bg, like IDC_IBEAM).
            std::vector<uint8_t> mono(static_cast<size_t>(kSz * 2) * kRowBytes, 0x00);
            std::memset(mono.data(), 0xFF, static_cast<size_t>(kSz) * kRowBytes);
            for (int y = 6; y < 26; ++y)
            {
                mono[static_cast<size_t>(kSz + y) * kRowBytes + 2] = 0x80; // x = 16
            }
            HBITMAP hMask = CreateBitmap(kSz, kSz * 2, 1, 1, mono.data());
            ICONINFO ii{};
            ii.fIcon = FALSE;
            ii.xHotspot = 16;
            ii.yHotspot = 16;
            ii.hbmColor = nullptr;
            ii.hbmMask = hMask;
            HCURSOR hc = CreateIconIndirect(&ii);
            if (hMask) DeleteObject(hMask);
            return hc;
        };

        auto measureMaxAlphaDualDib = [](HCURSOR hc) -> int
        {
            constexpr int kSz = 32;
            BITMAPINFO bmi{};
            bmi.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
            bmi.bmiHeader.biWidth = kSz;
            bmi.bmiHeader.biHeight = -kSz;
            bmi.bmiHeader.biPlanes = 1;
            bmi.bmiHeader.biBitCount = 32;
            bmi.bmiHeader.biCompression = BI_RGB;

            HDC screenDc = GetDC(nullptr);
            HDC bDc = CreateCompatibleDC(screenDc);
            HDC wDc = CreateCompatibleDC(screenDc);
            void* bPtr = nullptr;
            void* wPtr = nullptr;
            HBITMAP bBmp = CreateDIBSection(bDc, &bmi, DIB_RGB_COLORS, &bPtr, nullptr, 0);
            HBITMAP wBmp = CreateDIBSection(wDc, &bmi, DIB_RGB_COLORS, &wPtr, nullptr, 0);
            ReleaseDC(nullptr, screenDc);

            HGDIOBJ bOld = SelectObject(bDc, bBmp);
            HGDIOBJ wOld = SelectObject(wDc, wBmp);
            std::memset(bPtr, 0x00, kSz * kSz * 4);
            std::memset(wPtr, 0xFF, kSz * kSz * 4);
            DrawIconEx(bDc, 0, 0, hc, kSz, kSz, 0, nullptr, DI_NORMAL);
            DrawIconEx(wDc, 0, 0, hc, kSz, kSz, 0, nullptr, DI_NORMAL);
            GdiFlush();

            const auto* bp = static_cast<const uint32_t*>(bPtr);
            const auto* wp = static_cast<const uint32_t*>(wPtr);
            int maxAlpha = 0;
            for (int i = 0; i < kSz * kSz; ++i)
            {
                const int dB = static_cast<int>(wp[i] & 0xFF) - static_cast<int>(bp[i] & 0xFF);
                const int dG = static_cast<int>((wp[i] >> 8) & 0xFF) - static_cast<int>((bp[i] >> 8) & 0xFF);
                const int dR = static_cast<int>((wp[i] >> 16) & 0xFF) - static_cast<int>((bp[i] >> 16) & 0xFF);
                const int a = (dB >= 0 && dG >= 0 && dR >= 0) ? (255 - (dR + dG + dB + 1) / 3) : 255;
                if (a > maxAlpha) maxAlpha = a;
            }

            SelectObject(bDc, bOld);
            SelectObject(wDc, wOld);
            DeleteDC(bDc);
            DeleteDC(wDc);
            DeleteObject(bBmp);
            DeleteObject(wBmp);
            return maxAlpha;
        };

        HCURSOR cOpaque = makeRgbaCursor(255, 200, 40, 255);
        HCURSOR cNearTrans = makeRgbaCursor(255, 255, 255, 10);
        HCURSOR cZeroTrans = makeRgbaCursor(255, 255, 255, 0);
        HCURSOR cMonoXor = makeMonochromeXorCursor();
        if (!cOpaque || !cNearTrans || !cZeroTrans || !cMonoXor)
        {
            if (cOpaque) DestroyCursor(cOpaque);
            if (cNearTrans) DestroyCursor(cNearTrans);
            if (cZeroTrans) DestroyCursor(cZeroTrans);
            if (cMonoXor) DestroyCursor(cMonoXor);
            return Fail("Cursor.CreateTestCursors", "CreateIconIndirect failed");
        }

        const int aOpaque = measureMaxAlphaDualDib(cOpaque);
        const int aNear = measureMaxAlphaDualDib(cNearTrans);
        const int aZero = measureMaxAlphaDualDib(cZeroTrans);
        const int aMonoXor = measureMaxAlphaDualDib(cMonoXor);
        DestroyCursor(cOpaque);
        DestroyCursor(cNearTrans);
        DestroyCursor(cZeroTrans);
        DestroyCursor(cMonoXor);

        if (aOpaque < 240)
            return Fail("Cursor.DualDib.Opaque", "expected opaque alpha >= 240, got " + std::to_string(aOpaque));
        if (aNear > 16)
            return Fail("Cursor.DualDib.NearTransparent", "expected alpha <= 16 (UU hidden threshold), got " + std::to_string(aNear));
        if (aZero > 16)
            return Fail("Cursor.DualDib.ZeroTransparent", "expected alpha == 0, got " + std::to_string(aZero));
        if (aMonoXor < 240)
            return Fail("Cursor.DualDib.MonoXor", "expected monochrome XOR cursor visible (255), got " + std::to_string(aMonoXor));

        // Verify newly exported cursor-stream APIs link and are null-handle safe.
        Osmium_ClientSetCursorCallback(nullptr, nullptr);
        Osmium_ClientSetCursorCaptured(nullptr, 1);
        Osmium_ClientSetCursorCaptured(nullptr, 0);

        std::cout << "[PASS] Dual-DIB Cursor Extraction & UU alpha<=16 Transparency Threshold (opaque=" << aOpaque
                  << ", nearTrans=" << aNear << ", zeroTrans=" << aZero << ", monoXor=" << aMonoXor
                  << ") + Cursor API Exports" << std::endl;
        return 0;
    }

    int TestSmart3DDecisionMatrixAndKcpBackoff()
    {
        using osmium::HostSystemAgent;
        using osmium::Smart3DDecisionInput;
        const char* reason = nullptr;

        // 1. Maximized Antigravity IDE with taskbar visible & SPI_GETMOUSEVANISH (!ciShowing) -> MUST NOT lock!
        {
            Smart3DDecisionInput in{};
            in.hasForeground = true;
            in.fgIsNonShell = true;
            in.isKnownDesktopApp = HostSystemAgent::IsKnownDesktopNonGameExe("Antigravity.exe");
            in.ciOk = true;
            in.ciShowing = false;
            in.coversFullMonitor = false;
            in.hasCaption = true;
            if (!in.isKnownDesktopApp) return Fail("Smart3D.KnownDesktop", "Antigravity.exe must be classified desktop");
            if (HostSystemAgent::EvaluateSmart3DLockDecision(in, reason))
                return Fail("Smart3D.AntigravityIdleVanish", std::string("false lock: ") + reason);
        }

        // 2. Chrome maximized with CSS cursor:none (transparent) -> MUST NOT lock!
        {
            Smart3DDecisionInput in{};
            in.hasForeground = true;
            in.fgIsNonShell = true;
            in.isKnownDesktopApp = HostSystemAgent::IsKnownDesktopNonGameExe("chrome.exe");
            in.ciOk = true;
            in.ciShowing = true;
            in.cursorTransparent = true;
            in.coversFullMonitor = false;
            if (HostSystemAgent::EvaluateSmart3DLockDecision(in, reason))
                return Fail("Smart3D.ChromeTransparent", std::string("false lock: ") + reason);
        }

        // 3. Touch cursor suppression (CURSOR_SUPPRESSED) even on a fullscreen game -> MUST NOT lock!
        {
            Smart3DDecisionInput in{};
            in.hasForeground = true;
            in.fgIsNonShell = true;
            in.cursorSuppressed = true;
            in.ciOk = true;
            in.ciShowing = false;
            in.d3dFullscreen = true;
            if (HostSystemAgent::EvaluateSmart3DLockDecision(in, reason))
                return Fail("Smart3D.CursorSuppressed", std::string("false lock on touch suppression: ") + reason);
        }

        // 4. Windows Security CredentialUIBroker.exe -> MUST NOT lock!
        {
            Smart3DDecisionInput in{};
            in.hasForeground = true;
            in.fgIsNonShell = true;
            in.isSystemAuthPrompt = HostSystemAgent::IsSystemAuthOrShellExe("CredentialUIBroker.exe");
            in.ciOk = true;
            in.ciShowing = false;
            if (!in.isSystemAuthPrompt) return Fail("Smart3D.CredUiFlag", "CredentialUIBroker.exe must be auth prompt");
            if (HostSystemAgent::EvaluateSmart3DLockDecision(in, reason))
                return Fail("Smart3D.CredentialUi", std::string("false lock on CredentialUI: ") + reason);
        }

        // 5. Fullscreen VLC video player hiding cursor idle -> MUST NOT lock!
        {
            Smart3DDecisionInput in{};
            in.hasForeground = true;
            in.fgIsNonShell = true;
            in.isKnownDesktopApp = HostSystemAgent::IsKnownDesktopNonGameExe("vlc.exe");
            in.ciOk = true;
            in.ciShowing = false;
            in.coversFullMonitor = true;
            in.hasCaption = false;
            in.recentMouseMove = true;
            in.hiddenAfterMoveStreak = 10;
            if (HostSystemAgent::EvaluateSmart3DLockDecision(in, reason))
                return Fail("Smart3D.VlcFullscreen", std::string("false lock on VLC: ") + reason);
        }

        // 6. Real D3D exclusive fullscreen 3D game (GenshinImpact.exe) -> MUST lock!
        {
            Smart3DDecisionInput in{};
            in.hasForeground = true;
            in.fgIsNonShell = true;
            in.isKnownDesktopApp = HostSystemAgent::IsKnownDesktopNonGameExe("GenshinImpact.exe");
            in.ciOk = true;
            in.ciShowing = false;
            in.d3dFullscreen = true;
            if (!HostSystemAgent::EvaluateSmart3DLockDecision(in, reason))
                return Fail("Smart3D.D3DFullscreenGame", "failed to lock on D3D fullscreen 3D game");
        }

        // 7. Borderless fullscreen 3D game hiding cursor after mouse move -> MUST lock!
        {
            Smart3DDecisionInput in{};
            in.hasForeground = true;
            in.fgIsNonShell = true;
            in.isKnownDesktopApp = HostSystemAgent::IsKnownDesktopNonGameExe("Valorant-Win64-Shipping.exe");
            in.ciOk = true;
            in.ciShowing = false;
            in.coversFullMonitor = true;
            in.hasCaption = false;
            in.recentMouseMove = true;
            in.hiddenAfterMoveStreak = 4;
            if (!HostSystemAgent::EvaluateSmart3DLockDecision(in, reason))
                return Fail("Smart3D.BorderlessGame", "failed to lock on borderless fullscreen 3D game");
        }

        // 8. Windowed 3D game calling ClipCursor to its client rect -> MUST lock!
        {
            Smart3DDecisionInput in{};
            in.hasForeground = true;
            in.fgIsNonShell = true;
            in.isKnownDesktopApp = HostSystemAgent::IsKnownDesktopNonGameExe("StarRail.exe");
            in.ciOk = true;
            in.ciShowing = true;
            in.cursorTransparent = true;
            in.hasWindowConfinedClip = true;
            if (!HostSystemAgent::EvaluateSmart3DLockDecision(in, reason))
                return Fail("Smart3D.WindowedGameClip", "failed to lock on windowed 3D game with ClipCursor");
        }

        // 9. WebGL FPS in Chrome using Pointer Lock (tight 1x1 ClipCursor) -> MUST lock!
        {
            Smart3DDecisionInput in{};
            in.hasForeground = true;
            in.fgIsNonShell = true;
            in.isKnownDesktopApp = HostSystemAgent::IsKnownDesktopNonGameExe("chrome.exe");
            in.tightClip = true;
            if (!HostSystemAgent::EvaluateSmart3DLockDecision(in, reason))
                return Fail("Smart3D.ChromeWebGlPointerLock", "failed to lock on browser Pointer Lock tight_clip");
        }

        // 10. KCP WAN micro-burst cap & RTO retention verification
        {
            osmium::kcp::KcpSession kcp(osmium::proto::kKcpConvAux);
            kcp.SetMtu(1080U);
            kcp.SetNoDelay(1, 5, 3, 0);
            kcp.SetMinRto(40);
            kcp.SetWndSize(1024, 1024);
            std::vector<uint8_t> chunk(15360, 0x5A);
            std::vector<std::vector<uint8_t>> segs;
            uint32_t t = 1000;
            kcp.Send(chunk.data(), chunk.size(), t);
            kcp.Flush(t, segs, 16U);
            if (segs.size() > 16U)
                return Fail("Kcp.FlushCap", "expected capped micro-burst <= 16 segments");
            for (int r = 0; r < 5; ++r)
            {
                t += 500;
                segs.clear();
                kcp.Update(t, segs, 16U);
            }
            if (kcp.WaitSnd() == 0)
                return Fail("Kcp.RetransmitRetained", "unacked segments should remain in flight");
        }

        std::cout << "[PASS] Smart 3D Game Detection Matrix (9 desktop/game scenarios) + KCP WAN Micro-Burst Cap" << std::endl;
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

    int TestVirtualDisplayFastLookupAndDriverProbe()
    {
        // Read-only test: NEVER mutates desktop display topology or PnP state.
        // Verifies display-class-scoped SetupDi lookup is fast and functional.
        const wchar_t* const hwIds[] = {
            OSMIUM_IDD_HARDWARE_ID,
            L"ROOT\\MttVDD",
            L"MttVDD",
        };
        const auto t0 = std::chrono::steady_clock::now();
        size_t matchedIdx = 0;
        bool running = false;
        const bool found = osmium::DriverSetupHelper::FindFirstInstalledDevice(
            hwIds, 3, &osmium::DriverSetupHelper::kDisplayClassGuid, &matchedIdx, &running);
        const bool avail = osmium::VirtualDisplayManager::IsDriverAvailable();
        const auto elapsedMs = std::chrono::duration_cast<std::chrono::milliseconds>(
            std::chrono::steady_clock::now() - t0).count();

        if (elapsedMs > 500)
        {
            return Fail("VirtualDisplay.FastDisplayClassProbe",
                        "Display-class SetupDi probe unexpectedly slow: " + std::to_string(elapsedMs) + "ms");
        }

        int totalModes = 0;
        const std::string xml = osmium::VirtualDisplayManager::BuildMttVddSettingsXmlContent(
            1, 2400, 1080, 120, &totalModes);
        if (xml.find("<width>2400</width>") == std::string::npos ||
            xml.find("<height>1080</height>") == std::string::npos ||
            totalModes <= 0 || totalModes > 60)
        {
            return Fail("VirtualDisplay.CompactMttXml",
                        "Expected 2400x1080 in compact XML with <=60 modes, got totalModes=" + std::to_string(totalModes));
        }

        std::cout << "[PASS] Display-Class Fast Probe (" << elapsedMs << "ms, found=" << (found ? 1 : 0)
                  << ", avail=" << (avail ? 1 : 0) << ") + Compact MttVDD XML (" << totalModes << " modes)"
                  << std::endl;
        return 0;
    }

    int TestNext28MouseMtuAndReorderInvariants()
    {
        // 1) Tailscale MTU budget check (<= 1280B inner IPv6+UDP WireGuard TUN MTU)
        constexpr size_t kTsWireFecBytes =
            osmium::proto::kMaxTailscaleVideoChunkPayload +
            sizeof(osmium::proto::EncryptedFrameHeader) +
            sizeof(osmium::proto::VideoFecHeader) + 48;
        if (osmium::proto::kMaxTailscaleVideoChunkPayload != 1152 || kTsWireFecBytes > 1280)
        {
            return Fail("Next28.TailscaleMtu",
                        "Expected kMaxTailscaleVideoChunkPayload=1152 fitting <=1280B MTU, got wire=" +
                        std::to_string(kTsWireFecBytes));
        }

        // 2) 256-bit sequence reorder window simulation (exact mirror of OsmiumTransport/MobileTransport)
        uint64_t win[4]{};
        uint64_t firstSeq = 0;
        uint64_t maxSeq = 0;
        uint64_t totalLost = 0;
        auto recordSeq = [&](uint64_t seq) -> bool
        {
            constexpr uint64_t kBits = 256ULL;
            auto isSet = [&](uint64_t b) { return (win[b / 64ULL] & (1ULL << (b % 64ULL))) != 0ULL; };
            uint64_t newlyLost = 0;
            if (maxSeq == 0)
            {
                firstSeq = maxSeq = seq;
                win[0] = 1ULL;
                return true;
            }
            if (seq > maxSeq)
            {
                const uint64_t adv = seq - maxSeq;
                if (adv >= kBits)
                {
                    for (uint64_t b = 0; b < kBits; ++b)
                        if (!isSet(b) && maxSeq >= b && (maxSeq - b) >= firstSeq) newlyLost++;
                    newlyLost += (adv - kBits);
                    win[0] = 1ULL; win[1] = win[2] = win[3] = 0ULL;
                }
                else
                {
                    for (uint64_t b = kBits - adv; b < kBits; ++b)
                        if (!isSet(b) && maxSeq >= b && (maxSeq - b) >= firstSeq) newlyLost++;
                    const uint32_t ws = static_cast<uint32_t>(adv / 64ULL);
                    const uint32_t bs = static_cast<uint32_t>(adv % 64ULL);
                    uint64_t next[4]{};
                    for (uint32_t i = 0; i < 4U; ++i)
                    {
                        if (i + ws < 4U) next[i + ws] |= (win[i] << bs);
                        if (bs > 0U && i + ws + 1U < 4U) next[i + ws + 1U] |= (win[i] >> (64U - bs));
                    }
                    memcpy(win, next, sizeof(win));
                    win[0] |= 1ULL;
                }
                maxSeq = seq;
                totalLost += newlyLost;
                return true;
            }
            const uint64_t diff = maxSeq - seq;
            if (diff < kBits)
            {
                const uint32_t w = static_cast<uint32_t>(diff / 64ULL);
                const uint64_t bit = 1ULL << (diff % 64ULL);
                if ((win[w] & bit) != 0ULL) return false;
                win[w] |= bit;
            }
            return true;
        };

        // Deliver seq 1..10, then jump to 130 (120-pkt keyframe reorder), then deliver 11..129
        for (uint64_t s = 1; s <= 10; ++s) recordSeq(s);
        if (!recordSeq(130)) return Fail("Next28.ReorderJump", "seq 130 rejected");
        for (uint64_t s = 11; s <= 129; ++s)
        {
            if (!recordSeq(s)) return Fail("Next28.ReorderFill", "delayed seq rejected");
        }
        if (recordSeq(50)) return Fail("Next28.DupReject", "duplicate seq 50 was accepted");
        if (totalLost != 0) return Fail("Next28.ZeroFalseLoss", "120-packet reorder falsely reported loss");
        // Now skip seq 131 permanently and advance 300 packets -> must report exactly 1 lost packet
        for (uint64_t s = 132; s <= 431; ++s) recordSeq(s);
        if (totalLost != 1)
        {
            return Fail("Next28.TrueLossCount",
                        "expected exactly 1 true lost packet (seq 131), got " + std::to_string(totalLost));
        }

        // 3) HID pure-relative tail coalescing & strict button-boundary simulation
        struct SimHid { uint8_t id; uint8_t btn; int16_t dx; int16_t dy; int8_t wh; int8_t hwh; };
        std::vector<SimHid> q;
        auto enq = [&](SimHid r)
        {
            if (!q.empty())
            {
                auto& b = q.back();
                if (r.id == 1 && b.id == 1 && r.wh == 0 && r.hwh == 0 && (r.dx != 0 || r.dy != 0) &&
                    b.wh == 0 && b.hwh == 0 && b.btn == r.btn && (b.dx != 0 || b.dy != 0))
                {
                    b.dx = static_cast<int16_t>(std::clamp<int32_t>(b.dx + r.dx, -32767, 32767));
                    b.dy = static_cast<int16_t>(std::clamp<int32_t>(b.dy + r.dy, -32767, 32767));
                    return;
                }
            }
            q.push_back(r);
        };
        for (int i = 0; i < 50; ++i) enq({1, 0, 12, -5, 0, 0});
        enq({1, 1, 0, 0, 0, 0}); // LeftDown
        for (int i = 0; i < 20; ++i) enq({1, 1, 7, 3, 0, 0});
        if (q.size() != 3 || q[0].dx != 600 || q[0].dy != -250 || q[1].btn != 1 || q[2].dx != 140 || q[2].dy != 60)
        {
            return Fail("Next28.HidCoalesce", "HID tail coalescing or click boundary failed");
        }

        std::cout << "[PASS] next-2.8 Tailscale MTU (" << kTsWireFecBytes
                  << "B <= 1280B), 256-bit Reorder Window (0 false loss, exact true loss) & HID 1-deep Coalescing"
                  << std::endl;
        return 0;
    }

    int TestNext29SecondDisplayAndPrivacyExport()
    {
        // 1) Asymmetric multi-monitor Extended Second Display (makePrimary=false) edge-touch invariant:
        //    Mon0 Primary (0, 0, 1920x1080), Mon1 Rightmost (1920, -400, 2560x1440).
        //    Extended Second Display MUST touch Mon1 at left=4480, top=-400 (NOT primaryTop=0 where a
        //    small height could float off-edge and get rejected by Windows SetDisplayConfig!).
        std::vector<osmium::DisplayMonitorSnapshot> asymPhys;
        osmium::DisplayMonitorSnapshot m0{};
        m0.gdiDeviceName = L"\\\\.\\DISPLAY1";
        m0.left = 0; m0.top = 0; m0.width = 1920; m0.height = 1080; m0.isPrimary = true;
        asymPhys.push_back(m0);

        osmium::DisplayMonitorSnapshot m1{};
        m1.gdiDeviceName = L"\\\\.\\DISPLAY2";
        m1.left = 1920; m1.top = -400; m1.width = 2560; m1.height = 1440; m1.isPrimary = false;
        asymPhys.push_back(m1);

        osmium::VirtualDisplayConfigRequest extReq{};
        extReq.enabled = true;
        extReq.makePrimary = false;
        extReq.projectionMode = 2;
        extReq.isolateInput = false;
        extReq.width = 2560;
        extReq.height = 1600;
        extReq.refreshRateHz = 120;
        extReq.dpiScalePercent = 150;

        const auto extPlan = osmium::VirtualDisplayManager::ComputeVirtualPrimaryLayout(
            asymPhys, extReq, L"\\\\.\\DISPLAY3");
        if (!extPlan.virtualPrimary.isVirtual || extPlan.virtualPrimary.isPrimary ||
            extPlan.virtualPrimary.left != 4480 || extPlan.virtualPrimary.top != -400 ||
            extPlan.physicalExtended.size() != 2 || !extPlan.physicalExtended[0].isPrimary)
        {
            return Fail("Next29.ExtendedSecondDisplayTopology",
                        "Expected non-primary second display at (4480,-400), got (" +
                        std::to_string(extPlan.virtualPrimary.left) + "," +
                        std::to_string(extPlan.virtualPrimary.top) + ") primary=" +
                        std::to_string(extPlan.virtualPrimary.isPrimary ? 1 : 0));
        }

        // 2) Verify Osmium_HostConfigurePrivacyScreen is cleanly exported by OsmiumEngine.dll
        HMODULE hMod = GetModuleHandleW(L"OsmiumEngine.dll");
        if (!hMod) hMod = LoadLibraryW(L"OsmiumEngine.dll");
        if (!hMod || !GetProcAddress(hMod, "Osmium_HostConfigurePrivacyScreen"))
        {
            return Fail("Next29.PrivacyScreenExport",
                        "Osmium_HostConfigurePrivacyScreen export missing from OsmiumEngine.dll");
        }

        std::cout << "[PASS] next-2.9 Extended Second Display Edge-Touch Topology (4480,-400) & Privacy Shield DLL Export"
                  << std::endl;
        return 0;
    }

    int TestNext218AuxOnlyFileChannelIsolation()
    {
        if (osmium::proto::kPeerCapAuxOnly != 0x10 || (osmium::proto::kLocalPeerCaps & osmium::proto::kPeerCapAuxOnly) != 0)
        {
            return Fail("Next218.PeerCapAuxOnlyBit",
                        "kPeerCapAuxOnly must be 0x10 and excluded from default desktop kLocalPeerCaps");
        }

        HMODULE hMod = GetModuleHandleW(L"OsmiumEngine.dll");
        if (!hMod) hMod = LoadLibraryW(L"OsmiumEngine.dll");
        if (!hMod ||
            !GetProcAddress(hMod, "Osmium_IsTransportAuxOnly") ||
            !GetProcAddress(hMod, "Osmium_StartHostAuxOnly"))
        {
            return Fail("Next218.AuxOnlyExports",
                        "Osmium_IsTransportAuxOnly / Osmium_StartHostAuxOnly export missing from OsmiumEngine.dll");
        }

        if (!Osmium_Init(nullptr, nullptr))
        {
            return Fail("Next218.Init", "Osmium_Init failed");
        }

        void* hostTransport = nullptr;
        void* clientTransport = nullptr;
        char hostCandidates[8192]{};
        char clientCandidates[8192]{};
        if (!Osmium_CreateTransport("127.0.0.1", 9, 1, &hostTransport, hostCandidates, sizeof(hostCandidates)) ||
            !Osmium_CreateTransport("127.0.0.1", 9, 1, &clientTransport, clientCandidates, sizeof(clientCandidates)))
        {
            if (clientTransport) Osmium_DestroyTransport(clientTransport);
            if (hostTransport) Osmium_DestroyTransport(hostTransport);
            Osmium_Shutdown();
            return Fail("Next218.CreateTransport", "failed to create loopback transports");
        }

        if (std::strstr(hostCandidates, "\"port\":") != nullptr &&
            std::strstr(clientCandidates, "\"port\":") != nullptr)
        {
            uint8_t sessionToken[16]{};
            uint8_t aesKey[32]{};
            uint8_t authTag[32]{};
            for (int i = 0; i < 16; ++i) sessionToken[i] = static_cast<uint8_t>(0x21 + i);
            for (int i = 0; i < 32; ++i)
            {
                aesKey[i] = static_cast<uint8_t>(0x41 + i);
                authTag[i] = static_cast<uint8_t>(0x81 + i);
            }

            int32_t hostOk = 0, clientOk = 0, hostRoute = 0, clientRoute = 0;
            char hostEp[128]{}, clientEp[128]{};
            std::thread tH([&]() {
                hostOk = Osmium_ConnectPeerP2P(hostTransport, sessionToken, 1, clientCandidates, 2500, &hostRoute, hostEp, sizeof(hostEp));
            });
            std::thread tC([&]() {
                clientOk = Osmium_ConnectPeerP2P(clientTransport, sessionToken, 2, hostCandidates, 2500, &clientRoute, clientEp, sizeof(clientEp));
            });
            tH.join();
            tC.join();

            if (!hostOk || !clientOk)
            {
                Osmium_DestroyTransport(clientTransport);
                Osmium_DestroyTransport(hostTransport);
                Osmium_Shutdown();
                return Fail("Next218.LoopbackPunch", "localhost P2P punch failed");
            }

            Osmium_SetTransportKey(hostTransport, aesKey);
            Osmium_SetTransportKey(clientTransport, aesKey);
            Osmium_SetTransportEncryption(hostTransport, 1);
            Osmium_SetTransportEncryption(clientTransport, 1);
            Osmium_SetTransportKcpEnabled(hostTransport, 1);
            Osmium_SetTransportKcpEnabled(clientTransport, 1);

            OsmiumClientConfig auxProfile{};
            auxProfile.targetWidth = 320;
            auxProfile.targetHeight = 180;
            auxProfile.fps = 2;
            auxProfile.bitrateKbps = 64;

            OsmiumClientConfig negotiated{};
            int32_t authHostOk = 0, authClientOk = 0;
            std::thread tAH([&]() {
                authHostOk = Osmium_WaitClientAuthHost(hostTransport, authTag, nullptr, 0, 3000, &negotiated);
            });
            std::thread tAC([&]() {
                authClientOk = Osmium_AuthenticateClient(clientTransport, authTag, &auxProfile, 3000);
            });
            tAH.join();
            tAC.join();

            if (authHostOk != 1 || authClientOk != 1 || Osmium_IsTransportAuxOnly(hostTransport) != 1)
            {
                Osmium_DestroyTransport(clientTransport);
                Osmium_DestroyTransport(hostTransport);
                Osmium_Shutdown();
                return Fail("Next218.AuxOnlyAuthFlag",
                            "Osmium_IsTransportAuxOnly did not detect kPeerCapAuxOnly on host transport");
            }

            static std::atomic<bool> sHostGotAux{false};
            static std::atomic<bool> sClientGotAux{false};
            sHostGotAux.store(false);
            sClientGotAux.store(false);

            OsmiumHostCallbacks hostCbs{};
            hostCbs.onAuxData = [](const uint8_t* data, int32_t len) {
                if (data && len == 10 && std::memcmp(data, "C2H_FILEOK", 10) == 0)
                {
                    sHostGotAux.store(true);
                }
            };
            OsmiumClientCallbacks clientCbs{};
            clientCbs.onAuxData = [](const uint8_t* data, int32_t len) {
                if (data && len == 10 && std::memcmp(data, "H2C_FILEOK", 10) == 0)
                {
                    sClientGotAux.store(true);
                }
            };

            void* hostHandle = nullptr;
            void* clientHandle = nullptr;
            if (!Osmium_StartHostAuxOnly(hostTransport, &hostCbs, &hostHandle) || !hostHandle ||
                !Osmium_StartClientAuxOnly(clientTransport, &clientCbs, &clientHandle) || !clientHandle)
            {
                if (clientHandle) Osmium_StopClientEmbedded(clientHandle);
                if (hostHandle) Osmium_StopHostSession(hostHandle);
                Osmium_DestroyTransport(clientTransport);
                Osmium_DestroyTransport(hostTransport);
                Osmium_Shutdown();
                return Fail("Next218.StartAuxOnlySessions", "failed to start headless host/client aux-only channels");
            }

            const uint8_t c2h[10] = {'C','2','H','_','F','I','L','E','O','K'};
            const uint8_t h2c[10] = {'H','2','C','_','F','I','L','E','O','K'};
            for (int i = 0; i < 40 && (!sHostGotAux.load() || !sClientGotAux.load()); ++i)
            {
                if (!sHostGotAux.load()) Osmium_ClientSendAuxData(clientHandle, c2h, 10);
                if (!sClientGotAux.load()) Osmium_HostSendAuxData(hostHandle, h2c, 10);
                Sleep(25);
            }

            Osmium_StopClientEmbedded(clientHandle);
            Osmium_StopHostSession(hostHandle);

            if (!sHostGotAux.load() || !sClientGotAux.load())
            {
                Osmium_DestroyTransport(clientTransport);
                Osmium_DestroyTransport(hostTransport);
                Osmium_Shutdown();
                return Fail("Next218.AuxOnlyRoundTrip",
                            "bidirectional AuxData over headless Osmium_StartHostAuxOnly failed");
            }
        }

        Osmium_DestroyTransport(clientTransport);
        Osmium_DestroyTransport(hostTransport);
        Osmium_Shutdown();
        std::cout << "[PASS] next-2.18 Headless Aux-Only File Channel Isolation (kPeerCapAuxOnly=0x10, Osmium_StartHostAuxOnly bidirectional AuxData, zero VDD/DXGI/Audio/HID)"
                  << std::endl;
        return 0;
    }

    int TestNext220CleanDisconnectAndSilenceProbe()
    {
        // 1) Verify newly exported next-2.20 APIs exist in OsmiumEngine.dll and are null-safe.
        HMODULE hMod = GetModuleHandleW(L"OsmiumEngine.dll");
        if (!hMod) hMod = LoadLibraryW(L"OsmiumEngine.dll");
        if (!hMod ||
            !GetProcAddress(hMod, "Osmium_CloseTransport") ||
            !GetProcAddress(hMod, "Osmium_HostGetPeerSilenceMs"))
        {
            return Fail("Next220.Exports",
                        "Osmium_CloseTransport / Osmium_HostGetPeerSilenceMs export missing from OsmiumEngine.dll");
        }
        Osmium_CloseTransport(nullptr);
        if (Osmium_HostGetPeerSilenceMs(nullptr) != -1)
        {
            return Fail("Next220.NullSilence", "Osmium_HostGetPeerSilenceMs(nullptr) must return -1");
        }

        if (!Osmium_Init(nullptr, nullptr))
        {
            return Fail("Next220.Init", "Osmium_Init failed");
        }

        void* hostTransport = nullptr;
        void* clientTransport = nullptr;
        char hostCandidates[8192]{};
        char clientCandidates[8192]{};
        if (!Osmium_CreateTransport("127.0.0.1", 9, 1, &hostTransport, hostCandidates, sizeof(hostCandidates)) ||
            !Osmium_CreateTransport("127.0.0.1", 9, 1, &clientTransport, clientCandidates, sizeof(clientCandidates)))
        {
            if (clientTransport) Osmium_DestroyTransport(clientTransport);
            if (hostTransport) Osmium_DestroyTransport(hostTransport);
            Osmium_Shutdown();
            return Fail("Next220.CreateTransport", "failed to create loopback transports");
        }

        if (std::strstr(hostCandidates, "\"port\":") != nullptr &&
            std::strstr(clientCandidates, "\"port\":") != nullptr)
        {
            uint8_t sessionToken[16]{};
            uint8_t aesKey[32]{};
            uint8_t authTag[32]{};
            for (int i = 0; i < 16; ++i) sessionToken[i] = static_cast<uint8_t>(0x31 + i);
            for (int i = 0; i < 32; ++i)
            {
                aesKey[i] = static_cast<uint8_t>(0x51 + i);
                authTag[i] = static_cast<uint8_t>(0x91 + i);
            }

            int32_t hostOk = 0, clientOk = 0, hostRoute = 0, clientRoute = 0;
            char hostEp[128]{}, clientEp[128]{};
            std::thread tH([&]() {
                hostOk = Osmium_ConnectPeerP2P(hostTransport, sessionToken, 1, clientCandidates, 2500, &hostRoute, hostEp, sizeof(hostEp));
            });
            std::thread tC([&]() {
                clientOk = Osmium_ConnectPeerP2P(clientTransport, sessionToken, 2, hostCandidates, 2500, &clientRoute, clientEp, sizeof(clientEp));
            });
            tH.join();
            tC.join();

            if (!hostOk || !clientOk)
            {
                Osmium_DestroyTransport(clientTransport);
                Osmium_DestroyTransport(hostTransport);
                Osmium_Shutdown();
                return Fail("Next220.LoopbackPunch", "localhost P2P punch failed");
            }

            Osmium_SetTransportKey(hostTransport, aesKey);
            Osmium_SetTransportKey(clientTransport, aesKey);
            Osmium_SetTransportEncryption(hostTransport, 1);
            Osmium_SetTransportEncryption(clientTransport, 1);
            Osmium_SetTransportKcpEnabled(hostTransport, 1);
            Osmium_SetTransportKcpEnabled(clientTransport, 1);

            OsmiumClientConfig auxProfile{};
            auxProfile.targetWidth = 320;
            auxProfile.targetHeight = 180;
            auxProfile.fps = 2;
            auxProfile.bitrateKbps = 64;

            OsmiumClientConfig negotiated{};
            int32_t authHostOk = 0, authClientOk = 0;
            std::thread tAH([&]() {
                authHostOk = Osmium_WaitClientAuthHost(hostTransport, authTag, nullptr, 0, 3000, &negotiated);
            });
            std::thread tAC([&]() {
                authClientOk = Osmium_AuthenticateClient(clientTransport, authTag, &auxProfile, 3000);
            });
            tAH.join();
            tAC.join();
            if (authHostOk != 1 || authClientOk != 1)
            {
                Osmium_DestroyTransport(clientTransport);
                Osmium_DestroyTransport(hostTransport);
                Osmium_Shutdown();
                return Fail("Next220.Auth", "loopback auth failed");
            }

            static std::atomic<int> sHostEndedCount{0};
            static std::atomic<bool> sHostGotPing{false};
            sHostEndedCount.store(0);
            sHostGotPing.store(false);

            OsmiumHostCallbacks hostCbs{};
            hostCbs.onAuxData = [](const uint8_t* data, int32_t len) {
                if (data && len == 4 && std::memcmp(data, "PING", 4) == 0)
                {
                    sHostGotPing.store(true);
                }
            };
            hostCbs.onEnded = [](int32_t, const char*) {
                sHostEndedCount.fetch_add(1, std::memory_order_acq_rel);
            };
            OsmiumClientCallbacks clientCbs{};

            void* hostHandle = nullptr;
            void* clientHandle = nullptr;
            if (!Osmium_StartHostAuxOnly(hostTransport, &hostCbs, &hostHandle) || !hostHandle ||
                !Osmium_StartClientAuxOnly(clientTransport, &clientCbs, &clientHandle) || !clientHandle)
            {
                if (clientHandle) Osmium_StopClientEmbedded(clientHandle);
                if (hostHandle) Osmium_StopHostSession(hostHandle);
                Osmium_DestroyTransport(clientTransport);
                Osmium_DestroyTransport(hostTransport);
                Osmium_Shutdown();
                return Fail("Next220.StartSessions", "failed to start aux-only loopback sessions");
            }

            const uint8_t ping[4] = {'P', 'I', 'N', 'G'};
            for (int i = 0; i < 40 && !sHostGotPing.load(); ++i)
            {
                Osmium_ClientSendAuxData(clientHandle, ping, 4);
                Sleep(15);
            }
            if (!sHostGotPing.load())
            {
                Osmium_StopClientEmbedded(clientHandle);
                Osmium_StopHostSession(hostHandle);
                Osmium_DestroyTransport(clientTransport);
                Osmium_DestroyTransport(hostTransport);
                Osmium_Shutdown();
                return Fail("Next220.AuxPing", "host did not receive initial aux packet");
            }

            const int64_t freshSilence = Osmium_HostGetPeerSilenceMs(hostHandle);
            if (freshSilence < 0 || freshSilence > 1000)
            {
                Osmium_StopClientEmbedded(clientHandle);
                Osmium_StopHostSession(hostHandle);
                Osmium_DestroyTransport(clientTransport);
                Osmium_DestroyTransport(hostTransport);
                Osmium_Shutdown();
                return Fail("Next220.FreshSilence",
                            "expected fresh silence in [0,1000]ms, got " + std::to_string(freshSilence));
            }

            // Close transport abruptly (simulating relay/WebRTC socket drop) and verify
            // HostAuxOnlyRecvLoop wakes up immediately (< 500ms) and fires onEnded strictly once.
            const uint64_t closeStart = GetTickCount64();
            Osmium_CloseTransport(hostTransport);
            for (int i = 0; i < 60 && sHostEndedCount.load() == 0; ++i)
            {
                Sleep(10);
            }
            const uint64_t wakeElapsedMs = GetTickCount64() - closeStart;
            Sleep(60);

            const int endedCount = sHostEndedCount.load();
            Osmium_StopClientEmbedded(clientHandle);
            Osmium_StopHostSession(hostHandle);

            if (endedCount != 1)
            {
                Osmium_DestroyTransport(clientTransport);
                Osmium_DestroyTransport(hostTransport);
                Osmium_Shutdown();
                return Fail("Next220.SingleOnEnded",
                            "expected onEnded strictly once after Osmium_CloseTransport, got " + std::to_string(endedCount));
            }
            if (wakeElapsedMs > 600)
            {
                Osmium_DestroyTransport(clientTransport);
                Osmium_DestroyTransport(hostTransport);
                Osmium_Shutdown();
                return Fail("Next220.FastWakeup",
                            "Osmium_CloseTransport wakeup too slow: " + std::to_string(wakeElapsedMs) + "ms");
            }

            // 2) Verify Osmium_CloseTransport also aborts Osmium_WaitClientAuthHost promptly (-1).
            void* authHostTx = nullptr;
            char authCand[4096]{};
            if (Osmium_CreateTransport("127.0.0.1", 9, 1, &authHostTx, authCand, sizeof(authCand)) && authHostTx)
            {
                int32_t authRes = 99;
                const uint64_t t0 = GetTickCount64();
                std::thread tWait([&]() {
                    OsmiumClientConfig outCfg{};
                    authRes = Osmium_WaitClientAuthHost(authHostTx, authTag, nullptr, 0, 4000, &outCfg);
                });
                Sleep(80);
                Osmium_CloseTransport(authHostTx);
                tWait.join();
                const uint64_t authAbortMs = GetTickCount64() - t0;
                Osmium_DestroyTransport(authHostTx);
                if (authRes == 1 || authAbortMs > 1200)
                {
                    Osmium_DestroyTransport(clientTransport);
                    Osmium_DestroyTransport(hostTransport);
                    Osmium_Shutdown();
                    return Fail("Next220.AuthAbort",
                                "WaitClientAuthHost did not abort promptly on CloseTransport: res=" +
                                std::to_string(authRes) + " elapsed=" + std::to_string(authAbortMs) + "ms");
                }
            }
        }

        Osmium_DestroyTransport(clientTransport);
        Osmium_DestroyTransport(hostTransport);
        Osmium_Shutdown();
        std::cout << "[PASS] next-2.20 Clean Disconnect & Peer Silence Probe (Osmium_HostGetPeerSilenceMs, Osmium_CloseTransport fast wakeup, strictly-single onEnded, auth abort)"
                  << std::endl;
        return 0;
    }

    int TestNext221DeadZonePrivacyAndGhostOverlay()
    {
        // 1) Privacy screen WH_MOUSE_LL must NOT intercept remote USB/IP kernel HID mouse clicks
        //    (flags == 0) arriving within the remote HID delivery window, while still allowing
        //    genuine local physical mouse clicks outside the window.
        if (osmium::HostPrivacyScreen::ShouldInterceptLocalMouseEvent(0x01, true, 1000, 0, 0))
            return Fail("Next221.PrivacyLlmhfInjected", "LLMHF_INJECTED click must never be intercepted");
        if (osmium::HostPrivacyScreen::ShouldInterceptLocalMouseEvent(0, true, 1050, 1050, 1000))
            return Fail("Next221.PrivacyRemoteHidClick", "remote USB/IP HID click (50ms window) must never be swallowed");
        if (osmium::HostPrivacyScreen::ShouldInterceptLocalMouseEvent(0, false, 1080, 1000, 0))
            return Fail("Next221.PrivacyRemoteHidMove", "remote USB/IP HID move (80ms window) must never be intercepted");
        if (!osmium::HostPrivacyScreen::ShouldInterceptLocalMouseEvent(0, true, 1500, 1000, 1000))
            return Fail("Next221.PrivacyLocalPhysicalClick", "genuine physical local click after 500ms must still work");

        // 2) Invisible / capture-excluded / cloaked / zero-alpha ghost overlay classifier
        constexpr uint64_t kExTopmost = 0x00000008ULL;
        constexpr uint64_t kExTransparent = 0x00000020ULL;
        constexpr uint64_t kExLayered = 0x00080000ULL;
        constexpr uint32_t kWdaExclude = 0x00000011U;

        if (!osmium::HostSystemAgent::ClassifyInvisibleOverlay(true, false, kExTopmost, kWdaExclude, 0, false, 255, false))
            return Fail("Next221.GhostCaptureExcluded", "WDA_EXCLUDEFROMCAPTURE non-transparent window must be detected");
        if (!osmium::HostSystemAgent::ClassifyInvisibleOverlay(true, false, kExTopmost, 0, 2, false, 255, false))
            return Fail("Next221.GhostCloaked", "DWMWA_CLOAKED non-transparent window must be detected");
        if (!osmium::HostSystemAgent::ClassifyInvisibleOverlay(true, false, kExTopmost | kExLayered, 0, 0, true, 0, false))
            return Fail("Next221.GhostZeroAlpha", "0-alpha non-transparent layered window must be detected");
        if (osmium::HostSystemAgent::ClassifyInvisibleOverlay(true, false, kExTopmost | kExTransparent, kWdaExclude, 2, true, 0, false))
            return Fail("Next221.GhostTransparentIgnored", "WS_EX_TRANSPARENT click-through window must NOT be flagged");
        if (osmium::HostSystemAgent::ClassifyInvisibleOverlay(true, false, kExTopmost, 0, 0, true, 255, false))
            return Fail("Next221.GhostNormalVisibleIgnored", "normal visible opaque window must NOT be flagged");
        if (osmium::HostSystemAgent::ClassifyInvisibleOverlay(true, true, kExTopmost, kWdaExclude, 2, true, 0, false))
            return Fail("Next221.GhostSameForegroundIgnored", "foreground window itself must NOT be flagged");
        if (osmium::HostSystemAgent::ClassifyInvisibleOverlay(true, false, kExTopmost, kWdaExclude, 2, true, 0, true))
            return Fail("Next221.GhostShellIgnored", "Windows shell chrome must NOT be flagged");

        // 3) OpenCode / Codex / Claude desktop tools must be classified as non-games
        if (!osmium::HostSystemAgent::IsKnownDesktopNonGameExe("OpenCode.exe") ||
            !osmium::HostSystemAgent::IsKnownDesktopNonGameExe("codex.exe"))
            return Fail("Next221.DesktopNonGameExes", "OpenCode.exe/codex.exe must be known desktop non-games");

        std::cout << "[PASS] next-2.21 Dead-Zone Privacy HID Passthrough & Ghost Overlay Classifier" << std::endl;
        return 0;
    }

    int TestNext223HostImeStateClassifier()
    {
        constexpr uint16_t kZhCn = 0x0804;
        constexpr uint16_t kZhTw = 0x0404;
        constexpr uint16_t kEnUs = 0x0409;
        constexpr uint32_t kNative = 0x0001U;
        constexpr uint32_t kFullshape = 0x0008U;
        constexpr uint32_t kSymbol = 0x0400U;

        // 1) Simplified Chinese IME open + native + symbol punctuation -> Chinese mode + Chinese punctuation
        auto s1 = osmium::HostSystemAgent::ClassifyImeState(kZhCn, true, kNative | kSymbol, false, true, true);
        if (!s1.chineseMode || !s1.nativePunctuation || s1.capsLock || s1.langTag != "zh-CN")
            return Fail("Next223.ZhCnNativeSymbol", "expected zh-CN chineseMode=true nativePunctuation=true");

        // 2) Chinese IME open + native + ASCII punctuation (conversionMode has extra non-symbol bits) -> Chinese mode, English punctuation
        auto s2 = osmium::HostSystemAgent::ClassifyImeState(kZhCn, true, kNative | 0x0020U, false, true, true);
        if (!s2.chineseMode || s2.nativePunctuation || s2.langTag != "zh-CN")
            return Fail("Next223.ZhCnAsciiPunct", "expected zh-CN chineseMode=true nativePunctuation=false");

        // 3) Chinese IME toggled to English mode (native bit cleared) -> English mode
        auto s3 = osmium::HostSystemAgent::ClassifyImeState(kZhCn, true, 0x0000U, false, true, true);
        if (s3.chineseMode || s3.nativePunctuation || s3.langTag != "zh-CN")
            return Fail("Next223.ZhCnEnglishSubmode", "expected zh-CN English submode to report chineseMode=false");

        // 4) CapsLock active forces English uppercase even while Chinese IME is open
        auto s4 = osmium::HostSystemAgent::ClassifyImeState(kZhCn, true, kNative | kSymbol | kFullshape, true, true, true);
        if (s4.chineseMode || s4.nativePunctuation || !s4.capsLock)
            return Fail("Next223.CapsLockOverridesChinese", "CapsLock must override Chinese IME into English uppercase");

        // 5) Traditional Chinese (zh-TW) with convQueryOk=false falls back cleanly to imeOpen
        auto s5 = osmium::HostSystemAgent::ClassifyImeState(kZhTw, true, 0, false, true, false);
        if (!s5.chineseMode || !s5.nativePunctuation || s5.langTag != "zh-TW")
            return Fail("Next223.ZhTwFallback", "expected zh-TW fallback when conversion query unavailable");

        // 6) English US keyboard layout -> en-US, chineseMode=false
        auto s6 = osmium::HostSystemAgent::ClassifyImeState(kEnUs, false, 0, false, false, false);
        if (s6.chineseMode || s6.nativePunctuation || s6.capsLock || s6.langTag != "en-US")
            return Fail("Next223.EnUs", "expected en-US English mode");

        // 7) Japanese / Korean / IMM-unavailable fallback must never falsely claim Chinese punctuation
        auto s7 = osmium::HostSystemAgent::ClassifyImeState(0x0411, true, kNative | kSymbol, false, true, true);
        if (s7.chineseMode || s7.nativePunctuation || s7.langTag != "ja-JP")
            return Fail("Next223.JaJp", "expected ja-JP non-Chinese classification");
        auto s8 = osmium::HostSystemAgent::ClassifyImeState(kZhCn, false, 0, false, false, false);
        if (s8.chineseMode || s8.nativePunctuation || s8.langTag != "zh-CN")
            return Fail("Next223.ImmUnavailable", "IMM-unavailable query must safely default chineseMode=false");

        std::cout << "[PASS] next-2.23 Host IME Language/Punctuation/CapsLock Classifier (zh-CN/zh-TW/en-US/ja-JP + CapsLock + ASCII/Native punct)" << std::endl;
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
        rc |= TestDualDibCursorExtraction();
        rc |= TestSmart3DDecisionMatrixAndKcpBackoff();
        rc |= TestFiveMonitorVirtualPrimaryTopology();
        rc |= TestVirtualDisplayFastLookupAndDriverProbe();
        rc |= TestNext28MouseMtuAndReorderInvariants();
        rc |= TestNext29SecondDisplayAndPrivacyExport();
        rc |= TestNext221DeadZonePrivacyAndGhostOverlay();
        rc |= TestNext223HostImeStateClassifier();
    }
    if (mode == "all" || mode == "transport" || mode == "tailscale")
    {
        rc |= TestLiveEngineExportsAndEncryptedLoopback();
        rc |= TestNext218AuxOnlyFileChannelIsolation();
        rc |= TestNext220CleanDisconnectAndSilenceProbe();
    }

    if (rc == 0)
    {
        std::cout << "NATIVE VERIFY OK (" << mode << ")" << std::endl;
    }
    return rc;
}
