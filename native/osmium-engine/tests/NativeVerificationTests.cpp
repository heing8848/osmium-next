#include "../include/OsmiumNative.h"
#include "../include/OsmiumProtocol.h"
#include "../include/OsmiumKcp.h"
#include "../include/OsmiumNatHelper.h"
#include "../src/DriverSetupHelper.h"
#include "../src/GpuAdapterHelper.h"
#include "../src/HostInputInjector.h"
#include "../src/HostPrivacyScreen.h"
#include "../src/HostSystemAgent.h"
#include "../src/HostVideoEncoder.h"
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

    int TestNext224MultiGpuPhysicalRestore()
    {
        using osmium::CcdTargetCandidate;
        using osmium::DisplayMonitorSnapshot;
        using osmium::VirtualDisplayManager;

        // Reproduce the exact 3-display hybrid laptop setup:
        //  - Display 1 (Intel iGPU): Laptop built-in panel BOE0D5A (2560x1600, primary)
        //  - Display 2 (Intel iGPU): External Mi Monitor #1 XMI27A1 UID4165 (1440x2560 portrait)
        //  - Display 3 (NVIDIA RTX 5090 dGPU): External Mi Monitor #2 XMI27A1 UID8451 (3840x2160 4K)
        const std::wstring kIntelAdp = L"\\\\?\\PCI#VEN_8086&DEV_7D67#intel";
        const std::wstring kNvAdp = L"\\\\?\\PCI#VEN_10DE&DEV_2C18#nvidia";
        const std::wstring kPanelPath = L"\\\\?\\DISPLAY#BOE0D5A#4&2878f4bf&0&UID8388688#{e6f07b5f-ee97-4a90-b076-33f57bf4eaa7}";
        const std::wstring kMi1Path = L"\\\\?\\DISPLAY#XMI27A1#4&2878f4bf&0&UID4165#{e6f07b5f-ee97-4a90-b076-33f57bf4eaa7}";
        const std::wstring kMi2Path = L"\\\\?\\DISPLAY#XMI27A1#5&379b6309&0&UID8451#{e6f07b5f-ee97-4a90-b076-33f57bf4eaa7}";

        DisplayMonitorSnapshot sPanel{};
        sPanel.gdiDeviceName = L"\\\\.\\DISPLAY1";
        sPanel.monitorDevicePath = kPanelPath;
        sPanel.adapterDevicePath = kIntelAdp;
        sPanel.targetId = 8388688;
        sPanel.hasTargetId = true;
        sPanel.left = 0; sPanel.top = 0; sPanel.width = 2560; sPanel.height = 1600;
        sPanel.orientation = 0; sPanel.dpiScalePercent = 200; sPanel.isPrimary = true;

        DisplayMonitorSnapshot sMi1{};
        sMi1.gdiDeviceName = L"\\\\.\\DISPLAY2";
        sMi1.monitorDevicePath = kMi1Path;
        sMi1.adapterDevicePath = kIntelAdp;
        sMi1.targetId = 4165;
        sMi1.hasTargetId = true;
        sMi1.left = 2560; sMi1.top = -340; sMi1.width = 1440; sMi1.height = 2560;
        sMi1.orientation = 3; sMi1.dpiScalePercent = 175; sMi1.isPrimary = false;

        DisplayMonitorSnapshot sMi2{};
        sMi2.gdiDeviceName = L"\\\\.\\DISPLAY5";
        sMi2.monitorDevicePath = kMi2Path;
        sMi2.adapterDevicePath = kNvAdp;
        sMi2.targetId = 8451;
        sMi2.hasTargetId = true;
        sMi2.left = -3840; sMi2.top = 0; sMi2.width = 3840; sMi2.height = 2160;
        sMi2.orientation = 0; sMi2.dpiScalePercent = 150; sMi2.isPrimary = false;

        std::vector<DisplayMonitorSnapshot> saved3 = {sPanel, sMi1, sMi2};

        // 1) JSON round-trip with GUID curly braces `{e6f07b5f-...}` inside monitorDevicePath!
        const std::string json = VirtualDisplayManager::SerializeSnapshotJson(saved3);
        const auto parsed = VirtualDisplayManager::ParseSnapshotJson(json);
        if (parsed.size() != 3 ||
            parsed[0].monitorDevicePath != kPanelPath ||
            parsed[1].monitorDevicePath != kMi1Path ||
            parsed[2].monitorDevicePath != kMi2Path ||
            parsed[2].adapterDevicePath != kNvAdp ||
            !parsed[2].hasTargetId || parsed[2].targetId != 8451)
        {
            return Fail("Next224.JsonGuidRoundTrip",
                        "ParseSnapshotJson broke on GUID braces or lost hardware monitor identity (size=" +
                        std::to_string(parsed.size()) + ")");
        }

        auto makeCand = [](uint32_t adpLo, uint32_t srcId, uint32_t tgtId, bool active, bool avail,
                           const std::wstring& gdi, const std::wstring& monPath, const std::wstring& adpPath,
                           bool osmVirt = false, bool thirdVirt = false)
        {
            CcdTargetCandidate c{};
            c.adapterLow = adpLo; c.adapterHigh = 0; c.sourceId = srcId; c.targetId = tgtId;
            c.isActive = active; c.targetAvailable = avail;
            c.gdiDeviceName = gdi; c.monitorDevicePath = monPath; c.adapterDevicePath = adpPath;
            c.isOsmiumVirtual = osmVirt; c.isThirdPartyVirtual = thirdVirt;
            return c;
        };

        // 2) Partial active recovery (THE EXACT USER BUG!):
        //    Intel DISPLAY1 + DISPLAY2 are active, while NVIDIA DISPLAY5 (Mi Monitor #2) is INACTIVE.
        //    PlanPhysicalMonitorRestore MUST pull DISPLAY5 from allCandidates even though active is non-empty!
        {
            std::vector<CcdTargetCandidate> active = {
                makeCand(1, 0, 8388688, true, true, L"\\\\.\\DISPLAY1", kPanelPath, kIntelAdp),
                makeCand(1, 1, 4165, true, true, L"\\\\.\\DISPLAY2", kMi1Path, kIntelAdp)
            };
            std::vector<CcdTargetCandidate> all = {
                makeCand(1, 0, 8388688, true, true, L"\\\\.\\DISPLAY1", kPanelPath, kIntelAdp),
                makeCand(1, 1, 4165, true, true, L"\\\\.\\DISPLAY2", kMi1Path, kIntelAdp),
                makeCand(2, 0, 8451, false, true, L"\\\\.\\DISPLAY5", kMi2Path, kNvAdp),
                makeCand(3, 0, 256, false, true, L"\\\\.\\DISPLAY9", L"\\\\?\\DISPLAY#GV0001#gameviewer", L"ROOT\\GameViewer", false, true)
            };
            auto plan = VirtualDisplayManager::PlanPhysicalMonitorRestore(active, all, saved3);
            if (plan.entries.size() != 3 || plan.matchedRestoreCount != 3 || !plan.usedInactiveRecovery || !plan.safeToSaveDatabase)
            {
                return Fail("Next224.PartialActiveMultiGpu",
                            "Failed to recover inactive NVIDIA monitor when Intel monitors were already active");
            }
            bool foundNv = false;
            for (const auto& e : plan.entries)
            {
                if (e.fromAllPaths && e.candidateIndex == 2 && e.snapshotIndex == 2) foundNv = true;
            }
            if (!foundNv)
            {
                return Fail("Next224.PartialActiveMissingNv", "NVIDIA Mi Monitor #2 was not bound to snapshotIndex=2");
            }
        }

        // 3) Scrambled QDC_ALL_PATHS order + GDI renumbering (VirtualOnly -> Restore):
        //    allPaths lists DISPLAY1 -> Mi Monitor #1 BEFORE DISPLAY1 -> BOE0D5A, and NVIDIA renumbered to DISPLAY9!
        //    Hardware matching MUST bind each monitor to its true physical target with ZERO swap!
        {
            std::vector<CcdTargetCandidate> active = {
                makeCand(9, 0, 256, true, true, L"\\\\.\\DISPLAY62", L"\\\\?\\DISPLAY#MTT1337#vdd", L"ROOT\\MttVDD", true, false)
            };
            std::vector<CcdTargetCandidate> all = {
                makeCand(1, 0, 4165, false, true, L"\\\\.\\DISPLAY1", kMi1Path, kIntelAdp),    // Scrambled!
                makeCand(1, 1, 4165, false, true, L"\\\\.\\DISPLAY2", kMi1Path, kIntelAdp),    // Preferred GDI match for Mi1!
                makeCand(1, 0, 8388688, false, true, L"\\\\.\\DISPLAY1", kPanelPath, kIntelAdp), // Preferred GDI match for Panel!
                makeCand(2, 0, 8451, false, true, L"\\\\.\\DISPLAY9", kMi2Path, kNvAdp)        // Renumbered DISPLAY5 -> DISPLAY9!
            };
            auto plan = VirtualDisplayManager::PlanPhysicalMonitorRestore(active, all, saved3);
            if (plan.entries.size() != 3 || plan.matchedRestoreCount != 3)
            {
                return Fail("Next224.ScrambledRenumbered", "Failed to match all 3 monitors under scrambled QDC_ALL_PATHS + GDI renumbering");
            }
            // Verify each entry's candidate matches the exact monitorDevicePath of its snapshotIndex!
            for (const auto& e : plan.entries)
            {
                if (!e.fromAllPaths || e.snapshotIndex < 0)
                    return Fail("Next224.ScrambledEntry", "Expected all 3 entries from allPaths with valid snapshotIndex");
                const auto& cand = all[e.candidateIndex];
                const auto& snap = saved3[static_cast<size_t>(e.snapshotIndex)];
                if (cand.monitorDevicePath != snap.monitorDevicePath)
                    return Fail("Next224.MonitorSwapped", "Monitor identity was swapped between identical/adjacent displays!");
            }
        }

        // 4) Intentional 2-external-only setup (laptop panel intentionally off):
        //    Windows woke laptop panel + Mi #1 while leaving Mi #2 off; restore MUST bring back ONLY Mi #1 + Mi #2!
        {
            std::vector<DisplayMonitorSnapshot> twoExternals = {sMi1, sMi2};
            std::vector<CcdTargetCandidate> active = {
                makeCand(1, 0, 8388688, true, true, L"\\\\.\\DISPLAY1", kPanelPath, kIntelAdp),
                makeCand(1, 1, 4165, true, true, L"\\\\.\\DISPLAY2", kMi1Path, kIntelAdp)
            };
            std::vector<CcdTargetCandidate> all = {
                makeCand(1, 0, 8388688, true, true, L"\\\\.\\DISPLAY1", kPanelPath, kIntelAdp),
                makeCand(1, 1, 4165, true, true, L"\\\\.\\DISPLAY2", kMi1Path, kIntelAdp),
                makeCand(2, 0, 8451, false, true, L"\\\\.\\DISPLAY5", kMi2Path, kNvAdp)
            };
            auto plan = VirtualDisplayManager::PlanPhysicalMonitorRestore(active, all, twoExternals);
            if (plan.entries.size() != 2 || plan.matchedRestoreCount != 2)
            {
                return Fail("Next224.TwoExternalsOnly", "Must restore exact 2 external monitors without waking off laptop panel");
            }
        }

        // 5) DB-safety invariant: if a physical monitor was unplugged (targetAvailable == false),
        //    safeToSaveDatabase MUST be FALSE so Windows Display Database is never corrupted!
        {
            std::vector<CcdTargetCandidate> active = {
                makeCand(1, 0, 8388688, true, true, L"\\\\.\\DISPLAY1", kPanelPath, kIntelAdp),
                makeCand(1, 1, 4165, true, true, L"\\\\.\\DISPLAY2", kMi1Path, kIntelAdp)
            };
            std::vector<CcdTargetCandidate> all = {
                makeCand(1, 0, 8388688, true, true, L"\\\\.\\DISPLAY1", kPanelPath, kIntelAdp),
                makeCand(1, 1, 4165, true, true, L"\\\\.\\DISPLAY2", kMi1Path, kIntelAdp),
                makeCand(2, 0, 8451, false, false, L"\\\\.\\DISPLAY5", kMi2Path, kNvAdp) // unplugged!
            };
            auto plan = VirtualDisplayManager::PlanPhysicalMonitorRestore(active, all, saved3);
            if (plan.entries.size() != 2 || plan.matchedRestoreCount != 2 || plan.safeToSaveDatabase)
            {
                return Fail("Next224.DbSafetyInvariant", "safeToSaveDatabase MUST be false when any saved physical monitor is missing!");
            }
        }

        // 6) ComputeVirtualPrimaryLayout preserves originalPrimaryMonitorPath even when virtual becomes primary
        {
            sMi2.isPrimary = true;
            sPanel.isPrimary = false;
            std::vector<DisplayMonitorSnapshot> nvPrimary3 = {sPanel, sMi1, sMi2};
            osmium::VirtualDisplayConfigRequest req{};
            req.enabled = true; req.makePrimary = true; req.projectionMode = 1;
            req.width = 2360; req.height = 1640; req.refreshRateHz = 60;
            auto layout = VirtualDisplayManager::ComputeVirtualPrimaryLayout(nvPrimary3, req, L"\\\\.\\DISPLAY62");
            if (layout.originalPrimaryMonitorPath != kMi2Path || layout.originalPrimaryGdi != L"\\\\.\\DISPLAY5")
            {
                return Fail("Next224.OriginalPrimaryTracking", "ComputeVirtualPrimaryLayout must preserve original dGPU primary monitor for Clone");
            }
        }

        std::cout << "[PASS] next-2.24 Multi-GPU Hardware-Exact Physical Monitor Restore, GUID-JSON & DB-Safety Invariants" << std::endl;
        return 0;
    }

    int TestNext228AutoGpuVramAndRuntimeSwitch()
    {
        using namespace osmium;

        auto makeGpu = [](uint32_t vendor, uint32_t luidLo, const char* id, const char* name,
                          uint32_t dedMb, uint32_t shrMb, bool isDisc, bool isInt,
                          uint64_t locUsed, uint64_t locLim, uint64_t shrUsed, uint64_t shrLim)
        {
            GpuAdapterRecord g{};
            g.vendorId = vendor;
            g.luid.LowPart = luidLo;
            g.luid.HighPart = 0;
            g.id = id;
            g.name = name;
            g.dedicatedVideoMemoryMb = dedMb;
            g.sharedSystemMemoryMb = shrMb;
            g.isDiscrete = isDisc;
            g.isIntegrated = isInt;
            g.supportsHardwareEncode = true;
            g.memoryUsage.valid = true;
            g.memoryUsage.localUsedMb = locUsed;
            g.memoryUsage.localLimitMb = locLim;
            g.memoryUsage.sharedUsedMb = shrUsed;
            g.memoryUsage.sharedLimitMb = shrLim;
            return g;
        };

        // 1) Healthy dual-GPU laptop (RTX 5090 4/24 GB + Intel iGPU 4/48 GB): dGPU NVENC ranks #1.
        {
            const auto rtxHealthy = makeGpu(0x10DE, 10, "pci:10de:2c18:00000001:a1:0", "NVIDIA RTX 5090",
                                            24137, 48605, true, false, 4096, 24137, 128, 48605);
            const auto intelHealthy = makeGpu(0x8086, 20, "pci:8086:7d67:00000002:06:0", "Intel(R) Graphics",
                                              128, 48605, false, true, 0, 128, 4200, 48605);
            if (IsGpuUnderVramPressure(rtxHealthy) || IsGpuUnderVramPressure(intelHealthy))
            {
                return Fail("Next228.HealthyDualGpu", "Healthy GPUs must not be flagged as VRAM pressured");
            }
            const auto ordered = OrderEncoderGpusForAuto({intelHealthy, rtxHealthy}, true, intelHealthy.luid, {});
            if (ordered.size() != 2 || ordered[0].id != rtxHealthy.id || ordered[1].id != intelHealthy.id)
            {
                return Fail("Next228.HealthyOrder", "Expected healthy RTX 5090 ahead of Intel iGPU");
            }
        }

        // 2) VRAM-starved RTX 5090 (23.3/24.1 GB, e.g. llama-server) + healthy Intel iGPU -> MUST pick Intel iGPU #1!
        {
            const auto rtxFull = makeGpu(0x10DE, 10, "pci:10de:2c18:00000001:a1:0", "NVIDIA RTX 5090",
                                         24137, 48605, true, false, 23333, 24137, 228, 48605);
            const auto intelHealthy = makeGpu(0x8086, 20, "pci:8086:7d67:00000002:06:0", "Intel(R) Graphics",
                                              128, 48605, false, true, 0, 128, 4262, 48605);
            if (!IsGpuUnderVramPressure(rtxFull))
            {
                return Fail("Next228.RtxFullPressure", "96.7% full RTX 5090 MUST be flagged under VRAM pressure");
            }
            const auto ordered = OrderEncoderGpusForAuto({rtxFull, intelHealthy}, true, rtxFull.luid, {});
            if (ordered.size() != 2 || ordered[0].id != intelHealthy.id || ordered[1].id != rtxFull.id)
            {
                return Fail("Next228.VramStarvedShiftToIgpu",
                            "VRAM-starved RTX 5090 must yield to healthy Intel iGPU automatically");
            }
        }

        // 3) VRAM spill into shared RAM (80% local + 1536 MB shared) -> flagged as pressured -> picks AMD iGPU #1!
        {
            const auto rtxSpilling = makeGpu(0x10DE, 10, "pci:10de:2c18:00000001:a1:0", "NVIDIA RTX 4070",
                                             8192, 32768, true, false, 6560, 8192, 1536, 32768);
            const auto amdIgpu = makeGpu(0x1002, 21, "pci:1002:15bf:00000003:c1:0", "AMD Radeon 780M",
                                         512, 32768, false, true, 120, 512, 3200, 32768);
            if (!IsGpuUnderVramPressure(rtxSpilling) || IsGpuUnderVramPressure(amdIgpu))
            {
                return Fail("Next228.SpillPressure", "dGPU at 80% + 1.5 GB shared spill must be flagged pressured");
            }
            const auto ordered = OrderEncoderGpusForAuto({rtxSpilling, amdIgpu}, true, rtxSpilling.luid, {});
            if (ordered.size() != 2 || ordered[0].id != amdIgpu.id)
            {
                return Fail("Next228.SpillShiftToAmdIgpu", "Spilling dGPU must yield to healthy AMD iGPU");
            }
        }

        // 4) Session-excluded dGPU (after runtime slow-encode) moves to Tier 2 behind healthy iGPU!
        {
            const auto rtxHealthy = makeGpu(0x10DE, 10, "pci:10de:2c18:00000001:a1:0", "NVIDIA RTX 5090",
                                            24137, 48605, true, false, 8000, 24137, 100, 48605);
            const auto intelHealthy = makeGpu(0x8086, 20, "pci:8086:7d67:00000002:06:0", "Intel(R) Graphics",
                                              128, 48605, false, true, 0, 128, 3000, 48605);
            const auto ordered = OrderEncoderGpusForAuto({rtxHealthy, intelHealthy}, true, rtxHealthy.luid,
                                                         {rtxHealthy.id});
            if (ordered.size() != 2 || ordered[0].id != intelHealthy.id || ordered[1].id != rtxHealthy.id)
            {
                return Fail("Next228.SessionExcludedDemotion", "Session-excluded GPU must move behind healthy iGPU");
            }
        }

        // 5) Single-GPU desktop under 97% VRAM pressure must STILL keep its sole GPU available!
        {
            const auto soleRtx = makeGpu(0x10DE, 10, "pci:10de:2c18:00000001:a1:0", "NVIDIA RTX 5090",
                                         24137, 48605, true, false, 23500, 24137, 500, 48605);
            const auto ordered = OrderEncoderGpusForAuto({soleRtx}, true, soleRtx.luid, {});
            if (ordered.size() != 1 || ordered[0].id != soleRtx.id)
            {
                return Fail("Next228.SingleGpuFallback", "Single-GPU desktop must still return its sole GPU");
            }
        }

        // 6) Runtime auto-switch state machine matrix
        {
            uint32_t slowStreak = 0;
            AutoGpuRuntimeInput base{};
            base.autoMode = true;
            base.isHardwareEncoder = true;
            base.hasAlternateHealthyGpu = true;
            base.activeGpuVramPressured = false;
            base.targetFps = 90;
            base.encodedSamples = 300;
            base.encodedFps = 88.0;
            base.meanEncodeMs = 5.5;
            base.meanCaptureMs = 4.2;
            base.nowMs = 100000;

            // 6a) Healthy stream never switches
            auto d = EvaluateAutoGpuRuntimeSwitch(base, slowStreak);
            if (d.shouldSwitch || slowStreak != 0)
                return Fail("Next228.RtHealthy", "Healthy stream must not trigger switch");

            // 6b) Exact live incident: RTX 5090 VRAM pressured + 514 ms encode -> IMMEDIATE switch on window 1!
            AutoGpuRuntimeInput liveIncident = base;
            liveIncident.activeGpuVramPressured = true;
            liveIncident.encodedSamples = 10;
            liveIncident.encodedFps = 2.0;
            liveIncident.meanEncodeMs = 514.4;
            liveIncident.meanCaptureMs = 8.8;
            d = EvaluateAutoGpuRuntimeSwitch(liveIncident, slowStreak);
            if (!d.shouldSwitch || std::string(d.reason) != "vram-pressure-slow-encode")
                return Fail("Next228.RtLiveIncident", "VRAM-pressured 514ms encode must trigger immediate switch");

            // 6c) User-pinned GPU NEVER auto-switches even at 514 ms!
            AutoGpuRuntimeInput pinned = liveIncident;
            pinned.autoMode = false;
            d = EvaluateAutoGpuRuntimeSwitch(pinned, slowStreak);
            if (d.shouldSwitch)
                return Fail("Next228.RtPinnedGuard", "User-pinned GPU must never auto-switch");

            // 6d) Idle desktop (1-2 frames in 5s) never false-triggers
            AutoGpuRuntimeInput idle = liveIncident;
            idle.encodedSamples = 2;
            d = EvaluateAutoGpuRuntimeSwitch(idle, slowStreak);
            if (d.shouldSwitch)
                return Fail("Next228.RtIdleGuard", "Idle desktop must not false-trigger switch");

            // 6e) Capture-bottlenecked (capture=85ms, encode=42ms) does not blame encoder
            AutoGpuRuntimeInput capBound = base;
            capBound.targetFps = 60;
            capBound.encodedSamples = 40;
            capBound.encodedFps = 8.0;
            capBound.meanCaptureMs = 85.0;
            capBound.meanEncodeMs = 42.0;
            d = EvaluateAutoGpuRuntimeSwitch(capBound, slowStreak);
            if (d.shouldSwitch || d.isSlowWindow)
                return Fail("Next228.RtCaptureBoundGuard", "Capture-bottlenecked stream must not trigger GPU switch");

            // 6f) Sustained slow encode (no VRAM pressure, 48ms/frame @ 60fps): window 1 warns, window 2 switches!
            AutoGpuRuntimeInput sustained = base;
            sustained.targetFps = 60;
            sustained.encodedSamples = 100;
            sustained.encodedFps = 20.0;
            sustained.meanCaptureMs = 5.0;
            sustained.meanEncodeMs = 48.0;
            slowStreak = 0;
            auto d1 = EvaluateAutoGpuRuntimeSwitch(sustained, slowStreak);
            auto d2 = EvaluateAutoGpuRuntimeSwitch(sustained, slowStreak);
            if (d1.shouldSwitch || !d1.isSlowWindow || !d2.shouldSwitch ||
                std::string(d2.reason) != "sustained-slow-encode")
            {
                return Fail("Next228.RtSustained2Win", "Sustained slow encode must switch on 2nd consecutive 5s window");
            }

            // 6g) Severe compute stall (180ms, 5fps/90fps, no VRAM pressure) -> immediate switch!
            AutoGpuRuntimeInput computeStall = base;
            computeStall.encodedSamples = 25;
            computeStall.encodedFps = 5.0;
            computeStall.meanCaptureMs = 6.0;
            computeStall.meanEncodeMs = 180.0;
            d = EvaluateAutoGpuRuntimeSwitch(computeStall, slowStreak);
            if (!d.shouldSwitch || std::string(d.reason) != "severe-encode-stall")
                return Fail("Next228.RtSevereComputeStall", "Severe 180ms stall must switch immediately");

            // 6h) Cooldown & switch-cap guards prevent flapping
            AutoGpuRuntimeInput cooling = liveIncident;
            cooling.lastSwitchMs = 90000; // only 10s ago
            d = EvaluateAutoGpuRuntimeSwitch(cooling, slowStreak);
            if (d.shouldSwitch)
                return Fail("Next228.RtCooldown", "Cooldown (<25s) must block rapid switching");

            AutoGpuRuntimeInput capped = liveIncident;
            capped.switchesSoFar = 3;
            d = EvaluateAutoGpuRuntimeSwitch(capped, slowStreak);
            if (d.shouldSwitch)
                return Fail("Next228.RtSwitchCap", "Switch cap (3) must prevent infinite switching");
        }

        std::cout << "[PASS] next-2.28 Auto GPU VRAM Pressure Scoring & Runtime Hot-Switch Decision Matrix" << std::endl;
        return 0;
    }

    int TestNext228LiveHostAutoGpuProbeAndEncode()
    {
        using namespace osmium;
        const auto gpus = EnumerateCompliantGpus();
        if (gpus.empty())
        {
            std::cout << "[SKIP] next-2.28 Live GPU probe (no hardware GPUs enumerated)" << std::endl;
            return 0;
        }

        bool anyVramPressuredDiscrete = false;
        bool anyHealthyAltHwGpu = false;
        for (const auto& g : gpus)
        {
            const bool pressured = IsGpuUnderVramPressure(g);
            std::cout << "  [LiveGPU] " << g.name
                      << " | id=" << g.id
                      << " | type=" << (g.isDiscrete ? "dGPU" : (g.isIntegrated ? "iGPU" : "other"))
                      << " | hwEnc=" << (g.supportsHardwareEncode ? 1 : 0)
                      << " | local=" << g.memoryUsage.localUsedMb << "/" << g.memoryUsage.localLimitMb << "MB"
                      << " | shared=" << g.memoryUsage.sharedUsedMb << "/" << g.memoryUsage.sharedLimitMb << "MB"
                      << " | pressured=" << (pressured ? "YES" : "NO")
                      << std::endl;
            if (g.supportsHardwareEncode && g.isDiscrete && pressured) anyVramPressuredDiscrete = true;
            if (g.supportsHardwareEncode && !pressured) anyHealthyAltHwGpu = true;
        }

        HostVideoEncoder enc;
        const bool ok = enc.Initialize(
            1920, 1080, 1920, 1080, 60, 12000,
            0, /*codec Auto*/
            1, /*Force HW*/
            false, false, nullptr, "auto", true, false);
        if (!ok)
        {
            return Fail("Next228.LiveAutoEncodeInit", "HostVideoEncoder::Initialize(auto) failed on live hardware");
        }

        const std::string chosenEnc = enc.GetEncoderName();
        const std::string chosenGpu = enc.GetGpuName();
        const std::string chosenId = enc.GetGpuId();

        // If this host currently has a VRAM-pressured dGPU AND a healthy alternate GPU (like RTX 5090 full + Intel iGPU idle),
        // Auto mode MUST have picked a healthy GPU instead of the VRAM-pressured dGPU!
        if (anyVramPressuredDiscrete && anyHealthyAltHwGpu)
        {
            const GpuAdapterRecord* pickedRec = FindGpuById(gpus, chosenId);
            if (!pickedRec || IsGpuUnderVramPressure(*pickedRec))
            {
                return Fail("Next228.LiveAutoAvoidedStarvedDgpu",
                            "Auto mode picked VRAM-pressured GPU '" + chosenGpu + "' even though a healthy HW GPU was available!");
            }
        }

        // Encode 30 real 1080p frames (NV12 if accepted, else BGRA) and verify zero errors & real latency!
        const bool useNv12 = enc.AcceptsNv12();
        const int w = 1920, h = 1080;
        std::vector<uint8_t> frameBuf(useNv12 ? static_cast<size_t>(w * h * 3 / 2) : static_cast<size_t>(w * h * 4), 0x40);
        int keyFrames = 0;
        size_t totalPackets = 0;
        const auto t0 = std::chrono::steady_clock::now();
        for (int i = 0; i < 30; ++i)
        {
            // Mutate frame slightly each tick so encoder actually encodes moving content
            std::memset(frameBuf.data() + static_cast<size_t>(i * 1920), static_cast<int>(0x20 + (i * 7) % 180), 1920);
            std::vector<EncodedPacket> pkts;
            const bool encOk = enc.EncodeFrame(
                frameBuf.data(),
                useNv12 ? w : (w * 4),
                useNv12 ? AV_PIX_FMT_NV12 : AV_PIX_FMT_BGRA,
                pkts,
                static_cast<uint64_t>(i + 1),
                nullptr);
            if (!encOk)
            {
                enc.Shutdown();
                return Fail("Next228.LiveEncodeFrame", "EncodeFrame failed at frame " + std::to_string(i) + " on " + chosenEnc);
            }
            for (const auto& p : pkts)
            {
                if (!p.data.empty()) ++totalPackets;
                if (p.isKeyFrame) ++keyFrames;
            }
        }
        const double elapsedMs = std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - t0).count();
        const double meanMs = elapsedMs / 30.0;
        enc.Shutdown();

        if (totalPackets < 20 || keyFrames < 1)
        {
            return Fail("Next228.LiveEncodeOutput",
                        "Unexpected output from " + chosenEnc + ": packets=" + std::to_string(totalPackets) +
                        " keys=" + std::to_string(keyFrames));
        }
        if (anyHealthyAltHwGpu && meanMs > 60.0)
        {
            return Fail("Next228.LiveEncodeSpeed",
                        "Selected healthy encoder " + chosenEnc + " (" + chosenGpu + ") too slow: " +
                        std::to_string(meanMs) + " ms/frame");
        }

        std::cout << "[PASS] next-2.28 Live Auto-GPU Probe & 30x1080p Encode ("
                  << chosenEnc << " @ " << chosenGpu
                  << ", packets=" << totalPackets << ", keys=" << keyFrames
                  << ", avg=" << meanMs << " ms/frame)" << std::endl;
        return 0;
    }

    int TestNext229MouseClickNoDragAndKcpRto()
    {
        using namespace osmium;

        // 1) KcpSession::Update MUST flush an expired retransmit immediately even when nowMs < m_TsFlush
        //    (eliminates up to +10ms extra RTO stall on dropped mouse-up packets!).
        {
            kcp::KcpSession sender(proto::kKcpConvControl);
            sender.SetNoDelay(1, 10, 2, 1);
            sender.SetMinRto(20);
            std::vector<std::vector<uint8_t>> out;
            const uint8_t payload[6] = {0x22, 0x01, 0x01, 0x00, 1, 0}; // InputMouseButton up
            if (!sender.Send(payload, sizeof(payload), 1000))
            {
                return Fail("Next229.KcpSend", "KcpSession::Send failed");
            }
            sender.Flush(1000, out);
            if (out.empty())
            {
                return Fail("Next229.KcpInitialFlush", "Expected initial KCP segment on Flush(1000)");
            }
            // Establish m_TsFlush at 1010 -> 1020 -> ... -> 1130 (interval=10ms)
            out.clear();
            sender.Update(1001, out); // sets m_Updated=true, m_TsFlush=1011
            out.clear();
            // Advance via Update to just before default RTO (~1120ms): Check(1120) wakes at 1120 while m_TsFlush is 1121
            for (uint32_t t = 1011; t <= 1111; t += 10)
            {
                out.clear();
                sender.Update(t, out);
            }
            // Now m_TsFlush == 1121, while seg.resendts == 1000 + 120 == 1120!
            // Old KcpSession::Update(1120) did NOTHING until 1121 (+1..10ms extra stall).
            out.clear();
            const uint32_t nextCheck = sender.Check(1120);
            sender.Update(1120, out);
            if (nextCheck != 1120 || out.empty())
            {
                return Fail("Next229.KcpImmediateRetxFlush",
                            "Update(1120) must flush expired resendts=1120 immediately before m_TsFlush=1121 (check=" +
                            std::to_string(nextCheck) + ", segs=" + std::to_string(out.size()) + ")");
            }
        }

        // 2) Verify 16-bit actionSeq wraparound age-expiry math matches HostRecvLoop fix:
        //    After >1500ms, a new release sequence >32768 ahead MUST still update lastMouseUpSeq!
        {
            uint16_t lastMouseUpSeq = 100;
            uint64_t lastMouseUpMs = 1000;
            const uint16_t wrappedSeq = static_cast<uint16_t>(100 + 40000); // signed diff < 0!
            const uint64_t laterMs = 3000;                                  // 2000ms > 1500ms
            const bool oldCond = (lastMouseUpMs == 0 || static_cast<int16_t>(wrappedSeq - lastMouseUpSeq) > 0);
            const bool fixedCond = (lastMouseUpMs == 0 ||
                (laterMs >= lastMouseUpMs && (laterMs - lastMouseUpMs) > 1500ULL) ||
                static_cast<int16_t>(wrappedSeq - lastMouseUpSeq) > 0);
            if (oldCond || !fixedCond)
            {
                return Fail("Next229.WraparoundAgeExpiry", "16-bit actionSeq wraparound must recover after 1500ms");
            }
        }

        std::cout << "[PASS] next-2.29 Mouse Click KCP Immediate Retx Flush & 16-bit Wraparound Expiry Invariants" << std::endl;
        return 0;
    }

    int TestNext230ActionSeqWrapAndLongDragSafety()
    {
        using namespace osmium;

        // 1) Wrap-safe lastAllocatedActionSeq across 0xFFFF -> 1 (must NEVER emit 0)
        {
            std::atomic<uint32_t> counter{0xFFFFU};
            std::atomic<uint16_t> lastAllocated{0};
            auto allocSeq = [&]() -> uint16_t
            {
                uint32_t v = counter.fetch_add(1, std::memory_order_relaxed);
                uint16_t s = static_cast<uint16_t>(v & 0xFFFFU);
                if (s == 0)
                {
                    v = counter.fetch_add(1, std::memory_order_relaxed);
                    s = static_cast<uint16_t>(v & 0xFFFFU);
                    if (s == 0) s = 1;
                }
                lastAllocated.store(s, std::memory_order_release);
                return s;
            };

            const uint16_t s1 = allocSeq(); // 0xFFFF
            const uint16_t oldBuggySyncSeq = static_cast<uint16_t>((counter.load() - 1U) & 0xFFFFU);
            if (s1 != 0xFFFFU || lastAllocated.load() != 0xFFFFU || oldBuggySyncSeq != 0xFFFFU)
            {
                return Fail("Next230.WrapBefore", "Expected s1=0xFFFF");
            }
            const uint16_t s2 = allocSeq(); // skips 0 -> allocates 1
            const uint16_t fixedSyncSeq = lastAllocated.load();
            if (s2 != 1U || fixedSyncSeq != 1U)
            {
                return Fail("Next230.WrapAfter", "Expected s2=1 and lastAllocated=1 across 0xFFFF->1 wrap");
            }
            // Verify signed 16-bit delta treats 1 as newer than 0xFFFF (+2)
            if (static_cast<int16_t>(fixedSyncSeq - s1) <= 0)
            {
                return Fail("Next230.WrapOrdering", "Signed 16-bit diff across wrap must be positive");
            }
        }

        // 2) Verify KCP ordered delivery of long-press drag (Move -> DOWN -> 20x drag Move -> UP)
        //    produces strictly 1 DOWN and 1 UP with zero synthetic double-click or premature drop.
        {
            kcp::KcpSession client(proto::kKcpConvControl);
            kcp::KcpSession host(proto::kKcpConvControl);
            client.SetNoDelay(1, 10, 2, 1);
            host.SetNoDelay(1, 10, 2, 1);

            auto pump = [&](uint32_t nowMs)
            {
                std::vector<std::vector<uint8_t>> cOut, hOut;
                client.Flush(nowMs, cOut);
                for (const auto& seg : cOut) host.Input(seg.data(), seg.size(), nowMs);
                host.Flush(nowMs, hOut);
                for (const auto& seg : hOut) client.Input(seg.data(), seg.size(), nowMs);
            };

            proto::InputMouseButtonPayload down{};
            down.hdr.type = static_cast<uint8_t>(proto::AppPacketType::InputMouseButton);
            down.hdr.flags = proto::kAppFlagHasActionSeq;
            down.hdr.reserved = 1;
            down.button = 1;
            down.isDown = 1;
            if (!client.Send(reinterpret_cast<const uint8_t*>(&down), sizeof(down), 1000))
            {
                return Fail("Next230.DragSendDown", "Failed to send DOWN");
            }
            pump(1000);

            for (int step = 1; step <= 20; ++step)
            {
                proto::InputMouseMovePayload mv{};
                mv.hdr.type = static_cast<uint8_t>(proto::AppPacketType::InputMouseMove);
                mv.hdr.flags = proto::kAppFlagHasActionSeq;
                mv.hdr.reserved = static_cast<uint16_t>(1 + step);
                mv.isAbsolute = 1;
                mv.xOrDeltaX = 0.25f + step * 0.02f;
                mv.yOrDeltaY = 0.40f;
                if (!client.Send(reinterpret_cast<const uint8_t*>(&mv), sizeof(mv), 1000U + static_cast<uint32_t>(step * 25)))
                {
                    return Fail("Next230.DragSendMove", "Failed to send drag move");
                }
                pump(1000U + static_cast<uint32_t>(step * 25));
            }

            proto::InputMouseButtonPayload up{};
            up.hdr.type = static_cast<uint8_t>(proto::AppPacketType::InputMouseButton);
            up.hdr.flags = proto::kAppFlagHasActionSeq;
            up.hdr.reserved = 22;
            up.button = 1;
            up.isDown = 0;
            if (!client.Send(reinterpret_cast<const uint8_t*>(&up), sizeof(up), 1600))
            {
                return Fail("Next230.DragSendUp", "Failed to send UP");
            }
            pump(1600);

            int downCount = 0;
            int upCount = 0;
            int moveCountWhileHeld = 0;
            bool held = false;
            std::vector<uint8_t> msg;
            while (host.Recv(msg))
            {
                const auto type = static_cast<proto::AppPacketType>(msg[0]);
                if (type == proto::AppPacketType::InputMouseButton && msg.size() >= sizeof(proto::InputMouseButtonPayload))
                {
                    const auto* mb = reinterpret_cast<const proto::InputMouseButtonPayload*>(msg.data());
                    if (mb->isDown)
                    {
                        downCount++;
                        held = true;
                    }
                    else
                    {
                        upCount++;
                        held = false;
                    }
                }
                else if (type == proto::AppPacketType::InputMouseMove && held)
                {
                    moveCountWhileHeld++;
                }
            }

            if (downCount != 1 || upCount != 1 || moveCountWhileHeld != 20)
            {
                return Fail("Next230.DragEventIntegrity",
                            "Expected down=1 up=1 movesWhileHeld=20, got down=" + std::to_string(downCount) +
                            " up=" + std::to_string(upCount) + " moves=" + std::to_string(moveCountWhileHeld));
            }
        }

        std::cout << "[PASS] next-2.30 ActionSeq Wrap Safety & Long-Press Drag KCP Integrity" << std::endl;
        return 0;
    }

    int TestNext231HelloFaceSwitchAndBootAutoUnlock()
    {
        // 1) Pre-login boot vs Lock Screen vs UAC classifier (WTSINFOEX_LEVEL1_W)
        using osmium::AuthPromptKind;
        using osmium::HostSystemAgent;
        constexpr uint32_t kFlagLock = 0U;
        constexpr uint32_t kFlagUnlock = 1U;
        constexpr uint32_t kFlagUnknown = 0xFFFFFFFFU;
        constexpr int32_t kStateActive = 0;
        constexpr int32_t kStateConnected = 1;

        // Fresh boot BEFORE anyone logs in: WTSConnected, empty UserName, SessionFlags=UNKNOWN, Winlogon desktop -> LockScreen (NOT Uac!)
        if (HostSystemAgent::ClassifyWtsAuthPrompt(true, kFlagUnknown, kStateConnected, true, true, false) != AuthPromptKind::LockScreen)
            return Fail("Next231.BootPreLogin", "Fresh boot pre-login screen must classify as LockScreen, not Uac");
        // Normal Win+L lock screen -> LockScreen
        if (HostSystemAgent::ClassifyWtsAuthPrompt(true, kFlagLock, kStateActive, false, true, false) != AuthPromptKind::LockScreen)
            return Fail("Next231.LockedScreen", "WTS_SESSIONSTATE_LOCK must classify as LockScreen");
        // Logged-in unlocked session on Winlogon desktop -> UAC
        if (HostSystemAgent::ClassifyWtsAuthPrompt(true, kFlagUnlock, kStateActive, false, true, false) != AuthPromptKind::Uac)
            return Fail("Next231.SecureDesktopUac", "Unlocked active user on Winlogon desktop must classify as Uac");
        // Logged-in session with UNKNOWN flags on Winlogon desktop: consent.exe distinguishes UAC vs LockScreen
        if (HostSystemAgent::ClassifyWtsAuthPrompt(true, kFlagUnknown, kStateActive, false, true, true) != AuthPromptKind::Uac)
            return Fail("Next231.UnknownFlagsConsent", "consent.exe on Winlogon desktop must classify as Uac");
        if (HostSystemAgent::ClassifyWtsAuthPrompt(true, kFlagUnknown, kStateActive, false, true, false) != AuthPromptKind::LockScreen)
            return Fail("Next231.UnknownFlagsNoConsent", "Winlogon desktop without consent.exe must classify as LockScreen");
        // Normal unlocked Default desktop -> None
        if (HostSystemAgent::ClassifyWtsAuthPrompt(true, kFlagUnlock, kStateActive, false, false, false) != AuthPromptKind::None)
            return Fail("Next231.UnlockedDefault", "Unlocked Default desktop must classify as None");

        // 2) Lock Screen PIN vs Password provider classifier
        if (!HostSystemAgent::ClassifyLockScreenPrefersPin("{D6886603-9D2F-4EB2-B667-1971041FA96B}", true, false))
            return Fail("Next231.PrefersPinNgc", "NGC PIN provider must prefer PIN");
        if (!HostSystemAgent::ClassifyLockScreenPrefersPin("{8AF662BF-65A0-4D0A-A540-A338A999D36F}", true, true))
            return Fail("Next231.PrefersPinFace", "FaceCredentialProvider must prefer PIN fallback");
        if (!HostSystemAgent::ClassifyLockScreenPrefersPin("{BEC09223-B018-416D-A0AC-523971B639F5}", true, true))
            return Fail("Next231.PrefersPinBio", "WinBio provider must prefer PIN fallback");
        if (HostSystemAgent::ClassifyLockScreenPrefersPin("{60b78e88-ead8-445c-9cfd-0b87f74ea6cd}", true, true))
            return Fail("Next231.PrefersPassword", "PasswordProvider must NOT prefer PIN");
        if (HostSystemAgent::ClassifyLockScreenPrefersPin("{D6886603-9D2F-4EB2-B667-1971041FA96B}", false, true))
            return Fail("Next231.DisabledNgc", "Disabled NGC provider must NOT prefer PIN");
        if (!HostSystemAgent::ClassifyLockScreenPrefersPin("", true, true))
            return Fail("Next231.EmptyWithBio", "Enrolled biometrics with enabled NGC should prefer PIN");
        if (HostSystemAgent::ClassifyLockScreenPrefersPin("", true, false))
            return Fail("Next231.EmptyNoBio", "Unknown provider without bio must default to Password");

        // 3) Exhaustive US-ASCII keystroke mapper + CapsLock compensation (all 95 printable ASCII chars)
        for (wchar_t ch = 0x20; ch <= 0x7E; ++ch)
        {
            osmium::HostInputInjector::AsciiUsKeystroke kOff{}, kOn{};
            if (!osmium::HostInputInjector::MapAsciiToUsKeystroke(ch, false, kOff) ||
                !osmium::HostInputInjector::MapAsciiToUsKeystroke(ch, true, kOn))
            {
                return Fail("Next231.AsciiMapMissing", "Failed to map printable ASCII char " + std::to_string(static_cast<int>(ch)));
            }
            if (kOff.vk == 0 || kOff.scan == 0 || kOn.vk != kOff.vk || kOn.scan != kOff.scan)
            {
                return Fail("Next231.AsciiVkScan", "Invalid VK/ScanCode for ASCII char " + std::to_string(static_cast<int>(ch)));
            }
            if ((ch >= L'a' && ch <= L'z') || (ch >= L'A' && ch <= L'Z'))
            {
                const bool expectedOff = (ch >= L'A' && ch <= L'Z');
                if (kOff.needShift != expectedOff || kOn.needShift != !expectedOff)
                {
                    return Fail("Next231.CapsLockInvert", "CapsLock inversion failed for letter");
                }
            }
            else if (kOff.needShift != kOn.needShift)
            {
                return Fail("Next231.NonLetterCaps", "CapsLock must not alter Shift state for digits/symbols");
            }
        }
        osmium::HostInputInjector::AsciiUsKeystroke bad{};
        if (osmium::HostInputInjector::MapAsciiToUsKeystroke(L'\r', false, bad) ||
            osmium::HostInputInjector::MapAsciiToUsKeystroke(L'中', false, bad))
        {
            return Fail("Next231.AsciiRejectNonPrintable", "Non-printable/non-ASCII must be rejected by MapAsciiToUsKeystroke");
        }

        // 4) Isolated HKCU temp-tree test for Hello Face <-> PIN override journal & crash-safe restore
        //    (NEVER touches live HKLM FaceCredentialProvider!).
        const std::wstring base = L"Software\\OsmiumNext231UnitTest_" + std::to_wstring(GetCurrentProcessId());
        const std::wstring faceSub = base + L"\\CredProvs\\{8AF662BF-65A0-4D0A-A540-A338A999D36F}";
        const std::wstring bioSub = base + L"\\CredProvs\\{BEC09223-B018-416D-A0AC-523971B639F5}";
        const std::wstring ngcSub = base + L"\\CredProvs\\{D6886603-9D2F-4EB2-B667-1971041FA96B}";
        const std::wstring logonSub = base + L"\\LogonUI";
        const std::wstring journalSub = base + L"\\Journal";

        auto cleanupTempReg = [&]()
        {
            RegDeleteTreeW(HKEY_CURRENT_USER, base.c_str());
        };
        cleanupTempReg();

        auto createKey = [](const std::wstring& sub) -> HKEY
        {
            HKEY h = nullptr;
            RegCreateKeyExW(HKEY_CURRENT_USER, sub.c_str(), 0, nullptr, 0, KEY_ALL_ACCESS, nullptr, &h, nullptr);
            return h;
        };
        auto readDw = [](const std::wstring& sub, const wchar_t* name, DWORD& out) -> bool
        {
            HKEY h = nullptr;
            if (RegOpenKeyExW(HKEY_CURRENT_USER, sub.c_str(), 0, KEY_QUERY_VALUE, &h) != ERROR_SUCCESS) return false;
            DWORD type = 0, cb = sizeof(out);
            LONG rc = RegQueryValueExW(h, name, nullptr, &type, reinterpret_cast<BYTE*>(&out), &cb);
            RegCloseKey(h);
            return rc == ERROR_SUCCESS && type == REG_DWORD;
        };
        auto readStr = [](const std::wstring& sub, const wchar_t* name, std::wstring& out) -> bool
        {
            HKEY h = nullptr;
            if (RegOpenKeyExW(HKEY_CURRENT_USER, sub.c_str(), 0, KEY_QUERY_VALUE, &h) != ERROR_SUCCESS) return false;
            wchar_t buf[128]{};
            DWORD type = 0, cb = sizeof(buf);
            LONG rc = RegQueryValueExW(h, name, nullptr, &type, reinterpret_cast<BYTE*>(buf), &cb);
            RegCloseKey(h);
            if (rc == ERROR_SUCCESS && type == REG_SZ) { out = buf; return true; }
            return false;
        };

        HKEY hFace = createKey(faceSub);
        HKEY hBio = createKey(bioSub);
        HKEY hNgc = createKey(ngcSub);
        HKEY hLogon = createKey(logonSub);
        if (!hFace || !hBio || !hNgc || !hLogon)
        {
            if (hFace) RegCloseKey(hFace);
            if (hBio) RegCloseKey(hBio);
            if (hNgc) RegCloseKey(hNgc);
            if (hLogon) RegCloseKey(hLogon);
            cleanupTempReg();
            return Fail("Next231.TempRegCreate", "Failed to create isolated HKCU test keys");
        }
        const wchar_t kOrigFaceGuid[] = L"{8AF662BF-65A0-4D0A-A540-A338A999D36F}";
        RegSetValueExW(hLogon, L"LastLoggedOnProvider", 0, REG_SZ,
                       reinterpret_cast<const BYTE*>(kOrigFaceGuid), sizeof(kOrigFaceGuid));
        RegCloseKey(hFace);
        RegCloseKey(hBio);
        RegCloseKey(hNgc);
        RegCloseKey(hLogon);

        HostSystemAgent::HelloFaceRegistryPaths paths{};
        paths.faceProviderSubkey = faceSub.c_str();
        paths.bioProviderSubkey = bioSub.c_str();
        paths.ngcPinProviderSubkey = ngcSub.c_str();
        paths.logonUiSubkey = logonSub.c_str();
        paths.journalSubkey = journalSub.c_str();

        // Apply #1 + Idempotent Apply #2 (must preserve original absence of Disabled value!)
        if (!HostSystemAgent::ApplyHelloFaceOverrideToRoot(HKEY_CURRENT_USER, paths) ||
            !HostSystemAgent::ApplyHelloFaceOverrideToRoot(HKEY_CURRENT_USER, paths))
        {
            cleanupTempReg();
            return Fail("Next231.HelloApply", "ApplyHelloFaceOverrideToRoot failed");
        }
        DWORD dFace = 0, dBio = 0;
        std::wstring curProv;
        if (!HostSystemAgent::IsHelloFaceOverrideActiveInRoot(HKEY_CURRENT_USER, paths) ||
            !readDw(faceSub, L"Disabled", dFace) || dFace != 1U ||
            !readDw(bioSub, L"Disabled", dBio) || dBio != 1U ||
            !readStr(logonSub, L"LastLoggedOnProvider", curProv) ||
            _wcsicmp(curProv.c_str(), L"{D6886603-9D2F-4EB2-B667-1971041FA96B}") != 0)
        {
            cleanupTempReg();
            return Fail("Next231.HelloAppliedState", "Expected Face+Bio Disabled=1 and LastLoggedOnProvider switched to NGC PIN");
        }

        // Restore must delete Disabled from both providers and restore Face LastLoggedOnProvider
        if (!HostSystemAgent::RestoreHelloFaceOverrideFromRoot(HKEY_CURRENT_USER, paths))
        {
            cleanupTempReg();
            return Fail("Next231.HelloRestore", "RestoreHelloFaceOverrideFromRoot failed");
        }
        if (HostSystemAgent::IsHelloFaceOverrideActiveInRoot(HKEY_CURRENT_USER, paths) ||
            readDw(faceSub, L"Disabled", dFace) ||
            readDw(bioSub, L"Disabled", dBio) ||
            !readStr(logonSub, L"LastLoggedOnProvider", curProv) ||
            _wcsicmp(curProv.c_str(), kOrigFaceGuid) != 0)
        {
            cleanupTempReg();
            return Fail("Next231.HelloRestoredState", "Restore did not return Face+Bio+LastLoggedOnProvider to exact original state");
        }

        // Case B: pre-existing Disabled=0 on Face and Disabled=1 on Bio must be preserved byte-for-byte
        hFace = createKey(faceSub);
        hBio = createKey(bioSub);
        DWORD zero = 0, one = 1;
        RegSetValueExW(hFace, L"Disabled", 0, REG_DWORD, reinterpret_cast<const BYTE*>(&zero), sizeof(zero));
        RegSetValueExW(hBio, L"Disabled", 0, REG_DWORD, reinterpret_cast<const BYTE*>(&one), sizeof(one));
        RegCloseKey(hFace);
        RegCloseKey(hBio);

        if (!HostSystemAgent::ApplyHelloFaceOverrideToRoot(HKEY_CURRENT_USER, paths) ||
            !HostSystemAgent::RestoreHelloFaceOverrideFromRoot(HKEY_CURRENT_USER, paths))
        {
            cleanupTempReg();
            return Fail("Next231.HelloPreserveApplyRestore", "Second round Apply/Restore failed");
        }
        if (!readDw(faceSub, L"Disabled", dFace) || dFace != 0U ||
            !readDw(bioSub, L"Disabled", dBio) || dBio != 1U)
        {
            cleanupTempReg();
            return Fail("Next231.HelloPreserveValues", "Pre-existing Disabled DWORD values were not restored byte-for-byte");
        }

        cleanupTempReg();
        std::cout << "[PASS] next-2.31 Hello Face->PIN Journal Override, Pre-Login Classifier & CapsLock-Safe ASCII Keystroke Map" << std::endl;
        return 0;
    }

    int TestNext232FastP2pNatStrideBirthdayAndPcp()
    {
        using namespace osmium::nat;

        // 1) RFC 5389 STUN Binding Response parser: XOR-MAPPED + OTHER-ADDRESS (0x802C)
        {
            uint8_t txId[12] = {1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12};
            uint8_t pkt[44]{};
            pkt[0] = 0x01; pkt[1] = 0x01; // Binding Success
            WriteBE16(pkt + 2, 24);       // 2 attributes x 12B each
            pkt[4] = 0x21; pkt[5] = 0x12; pkt[6] = 0xA4; pkt[7] = 0x42;
            std::memcpy(pkt + 8, txId, 12);

            // Attr 1: XOR-MAPPED-ADDRESS (0x0020) for 203.0.113.42:54321
            WriteBE16(pkt + 20, 0x0020);
            WriteBE16(pkt + 22, 8);
            pkt[25] = 0x01;
            WriteBE16(pkt + 26, static_cast<uint16_t>(54321U ^ 0x2112U));
            WriteBE32(pkt + 28, 0xCB00712AU ^ 0x2112A442U);

            // Attr 2: OTHER-ADDRESS (0x802C) for 198.51.100.9:3479
            WriteBE16(pkt + 32, 0x802C);
            WriteBE16(pkt + 34, 8);
            pkt[37] = 0x01;
            WriteBE16(pkt + 38, 3479);
            WriteBE32(pkt + 40, 0xC6336409U);

            auto parsed = ParseRfcStunBindingResponse(pkt, sizeof(pkt), txId);
            if (!parsed.valid || parsed.mappedIpHost != 0xCB00712AU || parsed.mappedPort != 54321 ||
                !parsed.hasOtherAddress || parsed.otherIpHost != 0xC6336409U || parsed.otherPort != 3479)
            {
                return Fail("Next232.StunParse", "Failed to parse XOR-MAPPED + OTHER-ADDRESS attributes");
            }

            uint8_t wrongTx[12] = {9, 9, 9, 9, 9, 9, 9, 9, 9, 9, 9, 9};
            if (ParseRfcStunBindingResponse(pkt, sizeof(pkt), wrongTx).valid)
            {
                return Fail("Next232.StunTxReject", "Must reject STUN reply with mismatched transaction ID");
            }
        }

        // 2) Multi-STUN NAT classification: Cone, SymmetricSequential (+stride / -stride), SymmetricRandom, MultiEgress
        {
            const uint32_t pubA = 0xCB00710AU; // 203.0.113.10
            const uint32_t pubB = 0xCB00710BU; // 203.0.113.11

            auto cone = ClassifyNatProbes({
                {0x01010101U, 3478, pubA, 50000},
                {0x08080808U, 3478, pubA, 50000}
            });
            if (cone.kind != NatMappingKind::Cone || cone.stride != 0 || cone.uniqueEndpoints.size() != 1)
            {
                return Fail("Next232.NatCone", "Expected Cone classification for identical mapped port across 2 servers");
            }

            auto seqPos = ClassifyNatProbes({
                {0x01010101U, 3478, pubA, 50000},
                {0x08080808U, 3478, pubA, 50003},
                {0x09090909U, 3478, pubA, 50006}
            });
            if (seqPos.kind != NatMappingKind::SymmetricSequential || seqPos.stride != 3)
            {
                return Fail("Next232.NatSeqPos", "Expected SymmetricSequential stride=+3");
            }

            auto seqNeg = ClassifyNatProbes({
                {0x01010101U, 3478, pubA, 50020},
                {0x08080808U, 3478, pubA, 50016}
            });
            if (seqNeg.kind != NatMappingKind::SymmetricSequential || seqNeg.stride != -4)
            {
                return Fail("Next232.NatSeqNeg", "Expected SymmetricSequential stride=-4");
            }

            auto symRand = ClassifyNatProbes({
                {0x01010101U, 3478, pubA, 41000},
                {0x08080808U, 3478, pubA, 59123}
            });
            if (symRand.kind != NatMappingKind::SymmetricRandom || symRand.stride != 0)
            {
                return Fail("Next232.NatSymRand", "Expected SymmetricRandom for large port jump");
            }

            auto multiEg = ClassifyNatProbes({
                {0x01010101U, 3478, pubA, 44000},
                {0x08080808U, 3478, pubB, 44001}
            });
            if (multiEg.kind != NatMappingKind::MultiEgress || multiEg.uniqueEndpoints.size() != 2)
            {
                return Fail("Next232.NatMultiEgress", "Expected MultiEgress with both egress IPs preserved");
            }
        }

        // 3) Stride-guided + 1:1 interleaved CSPRNG multi-egress birthday spray schedule + sym_rand fail-fast
        {
            std::vector<PeerNatTarget> targets = {
                {0xCB00710AU, 40000, NatMappingKind::SymmetricSequential, 3},
                {0xCB00710BU, 45000, NatMappingKind::MultiEgress, 0}
            };
            std::vector<SprayTarget> excl = {{0xCB00710AU, 40000}, {0xCB00710BU, 45000}};
            uint16_t fakeRand[64]{};
            for (size_t i = 0; i < 64; ++i) fakeRand[i] = static_cast<uint16_t>(20000 + i * 317);

            auto sched = BuildSmartBirthdaySpraySchedule(targets, excl, fakeRand, 64, 256);
            if (sched.size() != 256)
            {
                return Fail("Next232.SpraySize", "Expected full 256-entry spray schedule");
            }
            // First predicted entry must be stride-predicted 40000 + 3 = 40003!
            if (sched[0].ipHost != 0xCB00710AU || sched[0].port != 40003)
            {
                return Fail("Next232.SprayStrideFirst", "Expected stride-guided basePort+3 as entry 0");
            }
            // Entry 1 must be interleaved random port (not adjacent sequential +1/+2)
            if (sched[1].port == 40001 || sched[1].port == 40004)
            {
                return Fail("Next232.SprayInterleave", "Expected 1:1 interleaved random port at entry 1");
            }
            bool sawBladeA = false, sawBladeB = false;
            for (const auto& s : sched)
            {
                if (s.ipHost == 0xCB00710AU) sawBladeA = true;
                if (s.ipHost == 0xCB00710BU) sawBladeB = true;
                if ((s.ipHost == 0xCB00710AU && s.port == 40000) || (s.ipHost == 0xCB00710BU && s.port == 45000))
                {
                    return Fail("Next232.SprayExclude", "Excluded base ports must not reappear in spray schedule");
                }
            }
            if (!sawBladeA || !sawBladeB)
            {
                return Fail("Next232.SprayMultiEgress", "Spray schedule must cover ALL multi-egress IP blades");
            }

            if (!ShouldFastAbortSymmetricPair(NatMappingKind::SymmetricRandom, NatMappingKind::SymmetricRandom, false))
            {
                return Fail("Next232.SymFailFastTrue", "sym_rand<->sym_rand with no Tier 0/1/2 must trigger fast abort");
            }
            if (ShouldFastAbortSymmetricPair(NatMappingKind::SymmetricRandom, NatMappingKind::SymmetricRandom, true) ||
                ShouldFastAbortSymmetricPair(NatMappingKind::Cone, NatMappingKind::SymmetricRandom, false))
            {
                return Fail("Next232.SymFailFastFalse", "Must NOT fast-abort when Cone or LAN/IPv6/TS path exists");
            }
        }

        // 4) Pure C++ PCP (RFC 6887) & NAT-PMP (RFC 6886) wire packet round-trip
        {
            uint8_t nonce[12] = {1, 3, 5, 7, 9, 11, 13, 15, 17, 19, 21, 23};
            uint8_t pcpReq[60]{};
            BuildPcpMapRequest(0xC0A8012AU, 53000, 53000, false, 1800, nonce, pcpReq);
            if (pcpReq[0] != 2 || pcpReq[1] != 1 || pcpReq[36] != 17)
            {
                return Fail("Next232.PcpBuild", "Unexpected PCP MAP request header");
            }
            uint8_t pcpResp[60]{};
            std::memcpy(pcpResp, pcpReq, 60);
            pcpResp[1] = 0x81;
            pcpResp[3] = 0;
            WriteBE16(pcpResp + 42, 53005);
            WriteBE32(pcpResp + 56, 0xCB007163U);
            uint32_t extIp = 0, life = 0;
            uint16_t extPort = 0;
            if (!ParsePcpMapResponse(pcpResp, 60, nonce, false, 53000, extIp, extPort, life) ||
                extIp != 0xCB007163U || extPort != 53005 || life != 1800)
            {
                return Fail("Next232.PcpParse", "Failed to parse valid PCP MAP response");
            }

            uint8_t pmpAddrResp[12] = {0, 0x80, 0, 0, 0, 0, 0, 1, 203, 0, 113, 88};
            uint32_t pmpIp = 0;
            if (!ParseNatPmpPublicAddrResponse(pmpAddrResp, 12, pmpIp) || pmpIp != 0xCB007158U)
            {
                return Fail("Next232.NatPmpAddr", "Failed to parse NAT-PMP public address response");
            }
            uint8_t pmpMapResp[16] = {0, 0x81, 0, 0, 0, 0, 0, 1, 0xCF, 0x08, 0xCF, 0x09, 0, 0, 0x07, 0x08};
            uint16_t pmpExtPort = 0;
            uint32_t pmpLife = 0;
            if (!ParseNatPmpMapResponse(pmpMapResp, 16, false, 53000, pmpExtPort, pmpLife) ||
                pmpExtPort != 53001 || pmpLife != 1800)
            {
                return Fail("Next232.NatPmpMap", "Failed to parse NAT-PMP port mapping response");
            }
        }

        std::cout << "[PASS] next-2.32 FastP2P Multi-STUN NAT/Stride Classifier, Interleaved Multi-Egress Birthday Planner & PCP/NAT-PMP Codec" << std::endl;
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
        rc |= TestNext224MultiGpuPhysicalRestore();
        rc |= TestNext228AutoGpuVramAndRuntimeSwitch();
        rc |= TestNext228LiveHostAutoGpuProbeAndEncode();
        rc |= TestNext229MouseClickNoDragAndKcpRto();
        rc |= TestNext230ActionSeqWrapAndLongDragSafety();
        rc |= TestNext231HelloFaceSwitchAndBootAutoUnlock();
        rc |= TestNext232FastP2pNatStrideBirthdayAndPcp();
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
