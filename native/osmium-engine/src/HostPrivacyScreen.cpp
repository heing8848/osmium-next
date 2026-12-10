#include "HostPrivacyScreen.h"
#include "OsmiumCommon.h"

#include <objidl.h>
#include <gdiplus.h>
#include <algorithm>
#include <atomic>
#include <cmath>
#include <future>
#include <memory>
#include <utility>
#include <vector>

#pragma comment(lib, "gdiplus.lib")

namespace osmium
{
    namespace
    {
        constexpr wchar_t kWindowClass[] = L"OsmiumPrivacyScreen";
        constexpr int kExitHotkey = 1;
        constexpr int kDisconnectHotkey = 2;
        constexpr UINT_PTR kCoverTimer = 1;
        constexpr UINT kMsgLocalDisconnect = WM_APP + 101;

        bool IsDefaultDesktop(HDESK desktop)
        {
            wchar_t name[64]{};
            return desktop && GetUserObjectInformationW(desktop, UOI_NAME, name, sizeof(name), nullptr) &&
                _wcsicmp(name, L"Default") == 0;
        }

        bool CanShowOnInputDesktop()
        {
            if (!IsDefaultDesktop(GetThreadDesktop(GetCurrentThreadId()))) return false;
            HDESK input = OpenInputDesktop(0, FALSE, DESKTOP_READOBJECTS);
            if (!input) return false;
            bool same = IsDefaultDesktop(input);
            CloseDesktop(input);
            return same;
        }

        struct WindowState
        {
            HWND hwnd = nullptr;
            PrivacyScreenMode mode = PrivacyScreenMode::ControlledStatusShield;
            Gdiplus::Image* wallpaper = nullptr;
            Gdiplus::Image* logo = nullptr;
            std::wstring controllerName;
            const std::atomic<bool>* sessionEnded = nullptr;
            std::function<void()> onLocalDisconnect;
            std::vector<RECT> buttonScreenRects;
            int hoveredButtonIdx = -1;
            int pressedButtonIdx = -1;
            bool localDisconnectRequested = false;
        };

        std::atomic<WindowState*> g_ActivePrivacyState{nullptr};
        std::atomic<uint64_t> g_LastRemoteHidMoveMs{0};
        std::atomic<uint64_t> g_LastRemoteHidButtonMs{0};

        void AddRoundedRectPath(Gdiplus::GraphicsPath& path, const Gdiplus::RectF& rect, float radius)
        {
            const float d = std::min({radius * 2.0f, rect.Width, rect.Height});
            if (d <= 0.5f)
            {
                path.AddRectangle(rect);
                return;
            }
            path.AddArc(rect.X, rect.Y, d, d, 180.0f, 90.0f);
            path.AddArc(rect.X + rect.Width - d, rect.Y, d, d, 270.0f, 90.0f);
            path.AddArc(rect.X + rect.Width - d, rect.Y + rect.Height - d, d, d, 0.0f, 90.0f);
            path.AddArc(rect.X, rect.Y + rect.Height - d, d, d, 90.0f, 90.0f);
            path.CloseFigure();
        }

        struct MonitorPaintContext
        {
            Gdiplus::Graphics& graphics;
            WindowState& state;
            RECT windowRect;
        };

        void DrawDisconnectButton(Gdiplus::Graphics& g,
                                  const Gdiplus::RectF& btnLocal,
                                  const RECT& windowRect,
                                  WindowState& state,
                                  float scale,
                                  const wchar_t* label)
        {
            const int btnIdx = static_cast<int>(state.buttonScreenRects.size());
            RECT screenRc{};
            screenRc.left = windowRect.left + static_cast<LONG>(std::floor(btnLocal.X));
            screenRc.top = windowRect.top + static_cast<LONG>(std::floor(btnLocal.Y));
            screenRc.right = windowRect.left + static_cast<LONG>(std::ceil(btnLocal.X + btnLocal.Width));
            screenRc.bottom = windowRect.top + static_cast<LONG>(std::ceil(btnLocal.Y + btnLocal.Height));
            state.buttonScreenRects.push_back(screenRc);

            const bool isPressed = (state.pressedButtonIdx == btnIdx);
            const bool isHovered = (state.hoveredButtonIdx == btnIdx);

            Gdiplus::GraphicsPath btnPath;
            AddRoundedRectPath(btnPath, btnLocal, btnLocal.Height * 0.5f);

            const Gdiplus::Color cTop = isPressed
                ? Gdiplus::Color(255, 185, 28, 28)
                : (isHovered ? Gdiplus::Color(255, 248, 86, 86) : Gdiplus::Color(255, 225, 45, 57));
            const Gdiplus::Color cBot = isPressed
                ? Gdiplus::Color(255, 153, 27, 27)
                : (isHovered ? Gdiplus::Color(255, 220, 38, 38) : Gdiplus::Color(255, 190, 24, 39));
            Gdiplus::LinearGradientBrush btnBrush(
                Gdiplus::PointF(btnLocal.X, btnLocal.Y),
                Gdiplus::PointF(btnLocal.X, btnLocal.Y + btnLocal.Height),
                cTop, cBot);
            g.FillPath(&btnBrush, &btnPath);

            Gdiplus::Pen borderPen(isHovered ? Gdiplus::Color(230, 255, 255, 255) : Gdiplus::Color(90, 255, 255, 255),
                                   std::max(1.0f, 1.5f * scale));
            g.DrawPath(&borderPen, &btnPath);

            Gdiplus::FontFamily fontFamily(L"Microsoft YaHei UI");
            Gdiplus::FontFamily fallbackFamily(L"Segoe UI");
            const Gdiplus::FontFamily* fam = (fontFamily.GetLastStatus() == Gdiplus::Ok) ? &fontFamily : &fallbackFamily;
            Gdiplus::Font btnFont(fam, std::max(12.0f, 15.5f * scale), Gdiplus::FontStyleBold, Gdiplus::UnitPixel);
            Gdiplus::SolidBrush textBrush(Gdiplus::Color(255, 255, 255, 255));
            Gdiplus::StringFormat sf;
            sf.SetAlignment(Gdiplus::StringAlignmentCenter);
            sf.SetLineAlignment(Gdiplus::StringAlignmentCenter);
            g.DrawString(label, -1, &btnFont, btnLocal, &sf, &textBrush);
        }

        void DrawFallbackOsmiumEmblem(Gdiplus::Graphics& g, float cx, float cy, float size)
        {
            const float r = size * 0.42f;
            Gdiplus::RectF ring(cx - r, cy - r, r * 2.0f, r * 2.0f);
            Gdiplus::LinearGradientBrush ringBrush(
                Gdiplus::PointF(ring.X, ring.Y),
                Gdiplus::PointF(ring.X + ring.Width, ring.Y + ring.Height),
                Gdiplus::Color(255, 56, 189, 248),
                Gdiplus::Color(255, 16, 185, 129));
            Gdiplus::Pen ringPen(&ringBrush, std::max(3.0f, size * 0.12f));
            g.DrawEllipse(&ringPen, ring);

            const float ir = size * 0.16f;
            Gdiplus::SolidBrush coreBrush(Gdiplus::Color(230, 226, 232, 240));
            g.FillEllipse(&coreBrush, cx - ir, cy - ir, ir * 2.0f, ir * 2.0f);
        }

        BOOL CALLBACK PaintMonitor(HMONITOR, HDC, LPRECT monitor, LPARAM param)
        {
            auto& ctx = *reinterpret_cast<MonitorPaintContext*>(param);
            auto& g = ctx.graphics;
            auto& state = ctx.state;
            const int w = monitor->right - monitor->left;
            const int h = monitor->bottom - monitor->top;
            if (w <= 0 || h <= 0) return TRUE;

            const float mx = static_cast<float>(monitor->left - ctx.windowRect.left);
            const float my = static_cast<float>(monitor->top - ctx.windowRect.top);
            const float mw = static_cast<float>(w);
            const float mh = static_cast<float>(h);
            const float scale = std::clamp(std::min(mw / 1920.0f, mh / 1080.0f), 0.72f, 2.0f);

            Gdiplus::FontFamily yaheiFamily(L"Microsoft YaHei UI");
            Gdiplus::FontFamily segoeFamily(L"Segoe UI");
            const Gdiplus::FontFamily* fam = (yaheiFamily.GetLastStatus() == Gdiplus::Ok) ? &yaheiFamily : &segoeFamily;

            Gdiplus::StringFormat centerFmt;
            centerFmt.SetAlignment(Gdiplus::StringAlignmentCenter);
            centerFmt.SetLineAlignment(Gdiplus::StringAlignmentCenter);

            if (state.mode == PrivacyScreenMode::CustomWallpaper && state.wallpaper)
            {
                const double imageW = state.wallpaper->GetWidth();
                const double imageH = state.wallpaper->GetHeight();
                const double coverScale = std::max(mw / imageW, mh / imageH);
                const double srcW = mw / coverScale;
                const double srcH = mh / coverScale;
                Gdiplus::RectF dst(mx, my, mw, mh);
                g.DrawImage(state.wallpaper, dst,
                            static_cast<float>((imageW - srcW) / 2.0),
                            static_cast<float>((imageH - srcH) / 2.0),
                            static_cast<float>(srcW), static_cast<float>(srcH), Gdiplus::UnitPixel);

                // Floating dark glass bottom bar so local user can ALWAYS see status & click exit
                const float pillW = std::min(mw - 48.0f, 640.0f * scale);
                const float pillH = 68.0f * scale;
                const float pillX = mx + (mw - pillW) * 0.5f;
                const float pillY = my + mh - pillH - 36.0f * scale;
                Gdiplus::RectF pillRect(pillX, pillY, pillW, pillH);
                Gdiplus::GraphicsPath pillPath;
                AddRoundedRectPath(pillPath, pillRect, 20.0f * scale);
                Gdiplus::SolidBrush pillBg(Gdiplus::Color(210, 12, 18, 30));
                g.FillPath(&pillBg, &pillPath);
                Gdiplus::Pen pillBorder(Gdiplus::Color(70, 148, 163, 184), std::max(1.0f, 1.0f * scale));
                g.DrawPath(&pillBorder, &pillPath);

                const float btnW = 196.0f * scale;
                const float btnH = 42.0f * scale;
                Gdiplus::RectF btnRect(pillX + pillW - btnW - 14.0f * scale,
                                       pillY + (pillH - btnH) * 0.5f, btnW, btnH);
                DrawDisconnectButton(g, btnRect, ctx.windowRect, state, scale, L"脱离被控");

                Gdiplus::Font lblFont(fam, std::max(12.0f, 14.5f * scale), Gdiplus::FontStyleBold, Gdiplus::UnitPixel);
                Gdiplus::Font subFont(fam, std::max(10.0f, 11.5f * scale), Gdiplus::FontStyleRegular, Gdiplus::UnitPixel);
                Gdiplus::SolidBrush whiteBrush(Gdiplus::Color(245, 248, 250, 252));
                Gdiplus::SolidBrush mutedBrush(Gdiplus::Color(200, 148, 163, 184));
                Gdiplus::StringFormat leftFmt;
                leftFmt.SetAlignment(Gdiplus::StringAlignmentNear);
                leftFmt.SetLineAlignment(Gdiplus::StringAlignmentCenter);

                const float textW = std::max(60.0f, btnRect.X - (pillX + 20.0f * scale) - 10.0f * scale);
                g.DrawString(L"此台电脑正在被 Osmium Next 远程控制", -1, &lblFont,
                             Gdiplus::RectF(pillX + 20.0f * scale, pillY + 9.0f * scale, textW, 24.0f * scale),
                             &leftFmt, &whiteBrush);
                g.DrawString(L"Ctrl+Alt+Shift+Q 立即断开 · Ctrl+Alt+Shift+P 退出保护屏", -1, &subFont,
                             Gdiplus::RectF(pillX + 20.0f * scale, pillY + 35.0f * scale, textW, 22.0f * scale),
                             &leftFmt, &mutedBrush);
                return TRUE;
            }

            if (state.mode == PrivacyScreenMode::PureBlack)
            {
                Gdiplus::SolidBrush blackBrush(Gdiplus::Color(255, 0, 0, 0));
                g.FillRectangle(&blackBrush, mx, my, mw, mh);

                // Subtle low-luminance corner safety hint so returning users are never trapped on a black screen
                Gdiplus::Font hintFont(fam, std::max(11.0f, 12.5f * scale), Gdiplus::FontStyleRegular, Gdiplus::UnitPixel);
                Gdiplus::SolidBrush dimBrush(Gdiplus::Color(150, 71, 85, 105));
                Gdiplus::StringFormat rightFmt;
                rightFmt.SetAlignment(Gdiplus::StringAlignmentFar);
                rightFmt.SetLineAlignment(Gdiplus::StringAlignmentFar);
                g.DrawString(L"Osmium Next 隐私黑屏保护中 · Ctrl+Alt+Shift+Q 立即断开控制 · Ctrl+Alt+Shift+P 退出黑屏",
                             -1, &hintFont,
                             Gdiplus::RectF(mx + 24.0f, my + mh - 52.0f * scale, mw - 48.0f, 34.0f * scale),
                             &rightFmt, &dimBrush);
                return TRUE;
            }

            // Default Mode 0: ControlledStatusShield ("正在被控保护屏")
            {
                Gdiplus::LinearGradientBrush bgBrush(
                    Gdiplus::PointF(mx, my),
                    Gdiplus::PointF(mx + mw, my + mh),
                    Gdiplus::Color(255, 8, 12, 22),
                    Gdiplus::Color(255, 15, 23, 42));
                g.FillRectangle(&bgBrush, mx, my, mw, mh);

                // Subtle top ambient accent bar
                Gdiplus::LinearGradientBrush barBrush(
                    Gdiplus::PointF(mx, my),
                    Gdiplus::PointF(mx + mw, my),
                    Gdiplus::Color(200, 14, 165, 233),
                    Gdiplus::Color(200, 16, 185, 129));
                g.FillRectangle(&barBrush, mx, my, mw, std::max(3.0f, 4.0f * scale));

                // Center glass status card
                const float cardW = std::min(mw - 64.0f, 640.0f * scale);
                const float cardH = std::min(mh - 64.0f, 420.0f * scale);
                const float cardX = mx + (mw - cardW) * 0.5f;
                const float cardY = my + (mh - cardH) * 0.5f;
                Gdiplus::RectF cardRect(cardX, cardY, cardW, cardH);
                Gdiplus::GraphicsPath cardPath;
                AddRoundedRectPath(cardPath, cardRect, 24.0f * scale);

                Gdiplus::SolidBrush cardBg(Gdiplus::Color(225, 17, 24, 39));
                g.FillPath(&cardBg, &cardPath);
                Gdiplus::Pen cardBorder(Gdiplus::Color(70, 56, 189, 248), std::max(1.0f, 1.4f * scale));
                g.DrawPath(&cardBorder, &cardPath);

                // Logo emblem
                const float logoSize = 84.0f * scale;
                const float logoX = cardX + (cardW - logoSize) * 0.5f;
                const float logoY = cardY + 34.0f * scale;
                if (state.logo && state.logo->GetWidth() > 0 && state.logo->GetHeight() > 0)
                {
                    g.DrawImage(state.logo, Gdiplus::RectF(logoX, logoY, logoSize, logoSize));
                }
                else
                {
                    DrawFallbackOsmiumEmblem(g, cardX + cardW * 0.5f, logoY + logoSize * 0.5f, logoSize);
                }

                // Brand badge
                Gdiplus::Font brandFont(fam, std::max(12.0f, 14.0f * scale), Gdiplus::FontStyleBold, Gdiplus::UnitPixel);
                Gdiplus::SolidBrush brandBrush(Gdiplus::Color(255, 56, 189, 248));
                g.DrawString(L"OSMIUM NEXT", -1, &brandFont,
                             Gdiplus::RectF(cardX + 24.0f, logoY + logoSize + 10.0f * scale, cardW - 48.0f, 24.0f * scale),
                             &centerFmt, &brandBrush);

                // Primary heading
                Gdiplus::Font titleFont(fam, std::max(20.0f, 30.0f * scale), Gdiplus::FontStyleBold, Gdiplus::UnitPixel);
                Gdiplus::SolidBrush titleBrush(Gdiplus::Color(255, 248, 250, 252));
                g.DrawString(L"此台电脑正在被远程控制", -1, &titleFont,
                             Gdiplus::RectF(cardX + 24.0f, logoY + logoSize + 40.0f * scale, cardW - 48.0f, 44.0f * scale),
                             &centerFmt, &titleBrush);

                // Subtitle with active controller name
                std::wstring subtitle = L"隐私保护屏已开启，本机画面已对旁观者隐藏";
                if (!state.controllerName.empty())
                {
                    subtitle = L"正在由「" + state.controllerName + L"」通过 Osmium Next 远程控制";
                }
                Gdiplus::Font subFont(fam, std::max(12.0f, 15.0f * scale), Gdiplus::FontStyleRegular, Gdiplus::UnitPixel);
                Gdiplus::SolidBrush subBrush(Gdiplus::Color(235, 148, 163, 184));
                g.DrawString(subtitle.c_str(), -1, &subFont,
                             Gdiplus::RectF(cardX + 32.0f, logoY + logoSize + 90.0f * scale, cardW - 64.0f, 32.0f * scale),
                             &centerFmt, &subBrush);

                // Prominent clickable "脱离被控 / 断开远程控制" button
                const float btnW = std::min(cardW - 80.0f, 310.0f * scale);
                const float btnH = 52.0f * scale;
                const float btnX = cardX + (cardW - btnW) * 0.5f;
                const float btnY = cardY + cardH - 122.0f * scale;
                DrawDisconnectButton(g, Gdiplus::RectF(btnX, btnY, btnW, btnH), ctx.windowRect, state, scale,
                                     L"脱离被控 · 立即断开控制");

                // Safety footer hint
                Gdiplus::Font footFont(fam, std::max(11.0f, 12.5f * scale), Gdiplus::FontStyleRegular, Gdiplus::UnitPixel);
                Gdiplus::SolidBrush footBrush(Gdiplus::Color(200, 100, 116, 139));
                g.DrawString(L"使用本机鼠标点击上方按钮即可立即脱离控制  |  紧急快捷键：Ctrl+Alt+Shift+Q 断开 · Ctrl+Alt+Shift+P 退出保护屏",
                             -1, &footFont,
                             Gdiplus::RectF(cardX + 20.0f, cardY + cardH - 52.0f * scale, cardW - 40.0f, 36.0f * scale),
                             &centerFmt, &footBrush);
            }
            return TRUE;
        }

        int HitTestDisconnectButton(const WindowState& state, POINT pt)
        {
            for (size_t i = 0; i < state.buttonScreenRects.size(); ++i)
            {
                if (PtInRect(&state.buttonScreenRects[i], pt) != FALSE)
                {
                    return static_cast<int>(i);
                }
            }
            return -1;
        }

        LRESULT CALLBACK LowLevelMouseProc(int nCode, WPARAM wParam, LPARAM lParam)
        {
            if (nCode == HC_ACTION)
            {
                auto* state = g_ActivePrivacyState.load(std::memory_order_acquire);
                if (state && state->hwnd && !state->buttonScreenRects.empty())
                {
                    const auto* ms = reinterpret_cast<const MSLLHOOKSTRUCT*>(lParam);
                    const bool isButtonMsg = (wParam == WM_LBUTTONDOWN || wParam == WM_LBUTTONUP);
                    const bool isLocalPhysical = HostPrivacyScreen::ShouldInterceptLocalMouseEvent(
                        ms->flags,
                        isButtonMsg,
                        NowMillis(),
                        g_LastRemoteHidMoveMs.load(std::memory_order_acquire),
                        g_LastRemoteHidButtonMs.load(std::memory_order_acquire));
                    if (isLocalPhysical)
                    {
                        const int hit = HitTestDisconnectButton(*state, ms->pt);
                        if (wParam == WM_MOUSEMOVE)
                        {
                            if (hit != state->hoveredButtonIdx)
                            {
                                state->hoveredButtonIdx = hit;
                                InvalidateRect(state->hwnd, nullptr, FALSE);
                            }
                        }
                        else if (wParam == WM_LBUTTONDOWN)
                        {
                            if (hit >= 0)
                            {
                                state->hoveredButtonIdx = hit;
                                state->pressedButtonIdx = hit;
                                InvalidateRect(state->hwnd, nullptr, FALSE);
                                return 1; // Swallow physical click so underlying desktop isn't clicked
                            }
                        }
                        else if (wParam == WM_LBUTTONUP)
                        {
                            if (state->pressedButtonIdx >= 0)
                            {
                                const bool confirmed = (hit == state->pressedButtonIdx);
                                state->pressedButtonIdx = -1;
                                InvalidateRect(state->hwnd, nullptr, FALSE);
                                if (confirmed)
                                {
                                    PostMessageW(state->hwnd, kMsgLocalDisconnect, 0, 0);
                                }
                                return 1;
                            }
                        }
                    }
                }
            }
            return CallNextHookEx(nullptr, nCode, wParam, lParam);
        }

        bool CoverDesktop(HWND window, bool show)
        {
            RECT bounds{};
            GetWindowRect(window, &bounds);
            const int x = GetSystemMetrics(SM_XVIRTUALSCREEN), y = GetSystemMetrics(SM_YVIRTUALSCREEN);
            const int w = GetSystemMetrics(SM_CXVIRTUALSCREEN), h = GetSystemMetrics(SM_CYVIRTUALSCREEN);
            if (w <= 0 || h <= 0) return false;
            const bool moved = bounds.left != x || bounds.top != y || bounds.right != x + w || bounds.bottom != y + h;
            bool needsRaise = false;
            if (!show && !moved)
            {
                for (HWND prev = GetWindow(window, GW_HWNDPREV); prev; prev = GetWindow(prev, GW_HWNDPREV))
                {
                    RECT other{}, overlap{};
                    if (IsWindowVisible(prev) && GetWindowRect(prev, &other) &&
                        IntersectRect(&overlap, &bounds, &other))
                    {
                        needsRaise = true;
                        break;
                    }
                }
            }
            if ((show || moved || needsRaise) &&
                !SetWindowPos(window, HWND_TOPMOST, x, y, w, h, SWP_NOACTIVATE | (show ? SWP_SHOWWINDOW : 0)))
            {
                return false;
            }
            if (moved) InvalidateRect(window, nullptr, FALSE);
            return true;
        }

        LRESULT CALLBACK PrivacyWindowProc(HWND window, UINT message, WPARAM wParam, LPARAM lParam)
        {
            switch (message)
            {
            case WM_NCCREATE:
                SetWindowLongPtrW(window, GWLP_USERDATA,
                                  reinterpret_cast<LONG_PTR>(reinterpret_cast<CREATESTRUCTW*>(lParam)->lpCreateParams));
                break;
            case WM_ERASEBKGND:
                return 1;
            case WM_PAINT:
                {
                    PAINTSTRUCT paint{};
                    HDC dc = BeginPaint(window, &paint);
                    auto* data = reinterpret_cast<WindowState*>(GetWindowLongPtrW(window, GWLP_USERDATA));
                    RECT clientRc{};
                    GetClientRect(window, &clientRc);
                    const int cw = std::max(1, static_cast<int>(clientRc.right - clientRc.left));
                    const int ch = std::max(1, static_cast<int>(clientRc.bottom - clientRc.top));

                    HDC memDc = CreateCompatibleDC(dc);
                    HBITMAP memBmp = memDc ? CreateCompatibleBitmap(dc, cw, ch) : nullptr;
                    HGDIOBJ oldBmp = (memDc && memBmp) ? SelectObject(memDc, memBmp) : nullptr;
                    HDC drawDc = (memDc && memBmp) ? memDc : dc;

                    FillRect(drawDc, &clientRc, static_cast<HBRUSH>(GetStockObject(BLACK_BRUSH)));
                    if (data)
                    {
                        data->buttonScreenRects.clear();
                        Gdiplus::Graphics graphics(drawDc);
                        graphics.SetSmoothingMode(Gdiplus::SmoothingModeHighQuality);
                        graphics.SetTextRenderingHint(Gdiplus::TextRenderingHintClearTypeGridFit);
                        graphics.SetInterpolationMode(Gdiplus::InterpolationModeHighQualityBicubic);
                        RECT winRc{};
                        GetWindowRect(window, &winRc);
                        MonitorPaintContext ctx{graphics, *data, winRc};
                        EnumDisplayMonitors(nullptr, nullptr, PaintMonitor, reinterpret_cast<LPARAM>(&ctx));
                    }

                    if (memDc && memBmp)
                    {
                        BitBlt(dc, 0, 0, cw, ch, memDc, 0, 0, SRCCOPY);
                        SelectObject(memDc, oldBmp);
                        DeleteObject(memBmp);
                        DeleteDC(memDc);
                    }
                    else if (memDc)
                    {
                        DeleteDC(memDc);
                    }
                    EndPaint(window, &paint);
                    return 0;
                }
            case WM_DISPLAYCHANGE:
                if (!CoverDesktop(window, false)) DestroyWindow(window);
                else InvalidateRect(window, nullptr, FALSE);
                return 0;
            case WM_DPICHANGED:
                InvalidateRect(window, nullptr, FALSE);
                return 0;
            case WM_TIMER:
                {
                    auto* data = reinterpret_cast<WindowState*>(GetWindowLongPtrW(window, GWLP_USERDATA));
                    if ((data && data->sessionEnded && data->sessionEnded->load()) || !CoverDesktop(window, false))
                        DestroyWindow(window);
                    return 0;
                }
            case kMsgLocalDisconnect:
                {
                    auto* data = reinterpret_cast<WindowState*>(GetWindowLongPtrW(window, GWLP_USERDATA));
                    if (data)
                    {
                        data->localDisconnectRequested = true;
                    }
                    DestroyWindow(window);
                    return 0;
                }
            case WM_HOTKEY:
                if (wParam == kExitHotkey)
                {
                    DestroyWindow(window);
                }
                else if (wParam == kDisconnectHotkey)
                {
                    auto* data = reinterpret_cast<WindowState*>(GetWindowLongPtrW(window, GWLP_USERDATA));
                    if (data)
                    {
                        data->localDisconnectRequested = true;
                    }
                    DestroyWindow(window);
                }
                return 0;
            case WM_DESTROY:
                UnregisterHotKey(window, kExitHotkey);
                UnregisterHotKey(window, kDisconnectHotkey);
                PostQuitMessage(0);
                return 0;
            }
            return DefWindowProcW(window, message, wParam, lParam);
        }

        struct PrivacyGdiResources
        {
            PrivacyGdiResources(const std::wstring& wallpaperPath, const std::wstring& logoPath)
            {
                Gdiplus::GdiplusStartupInput input;
                if (Gdiplus::GdiplusStartup(&token, &input, nullptr) != Gdiplus::Ok)
                {
                    token = 0;
                    return;
                }
                if (!wallpaperPath.empty())
                {
                    wallpaper.reset(Gdiplus::Image::FromFile(wallpaperPath.c_str(), FALSE));
                    if (!wallpaper || wallpaper->GetLastStatus() != Gdiplus::Ok ||
                        !wallpaper->GetWidth() || !wallpaper->GetHeight())
                    {
                        wallpaper.reset();
                        OSM_LOG_WARN("Privacy screen wallpaper unavailable; falling back to default shield");
                    }
                }
                if (!logoPath.empty())
                {
                    logo.reset(Gdiplus::Image::FromFile(logoPath.c_str(), FALSE));
                    if (!logo || logo->GetLastStatus() != Gdiplus::Ok ||
                        !logo->GetWidth() || !logo->GetHeight())
                    {
                        logo.reset();
                    }
                }
            }

            ~PrivacyGdiResources()
            {
                logo.reset();
                wallpaper.reset();
                if (token) Gdiplus::GdiplusShutdown(token);
            }

            ULONG_PTR token = 0;
            std::unique_ptr<Gdiplus::Image> wallpaper;
            std::unique_ptr<Gdiplus::Image> logo;
        };
    }

    void HostPrivacyScreen::NotifyRemoteHidMouseActivity(bool isButtonEvent)
    {
        const uint64_t nowMs = NowMillis();
        g_LastRemoteHidMoveMs.store(nowMs, std::memory_order_release);
        if (isButtonEvent)
        {
            g_LastRemoteHidButtonMs.store(nowMs, std::memory_order_release);
        }
    }

    // LLMHF_INJECTED filtering + remote HID window check live in HostPrivacyScreen::ShouldInterceptLocalMouseEvent.

    HostPrivacyScreen::~HostPrivacyScreen()
    {
        Hide();
    }

    bool HostPrivacyScreen::Show(std::wstring wallpaperPath, const std::atomic<bool>* sessionEnded)
    {
        PrivacyScreenOptions opts{};
        opts.mode = wallpaperPath.empty()
            ? PrivacyScreenMode::ControlledStatusShield
            : PrivacyScreenMode::CustomWallpaper;
        opts.wallpaperPath = std::move(wallpaperPath);
        return Show(std::move(opts), sessionEnded);
    }

    bool HostPrivacyScreen::Show(PrivacyScreenOptions options, const std::atomic<bool>* sessionEnded)
    {
        if (sessionEnded && sessionEnded->load()) return false;
        if (IsActive()) return true;
        Hide();

        std::promise<DWORD> ready;
        auto started = ready.get_future();
        m_Thread = std::thread([this, opts = std::move(options), sessionEnded, ready = std::move(ready)]() mutable
        {
            SetThreadDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
            if (!CanShowOnInputDesktop())
            {
                ready.set_value(0);
                return;
            }
            PrivacyGdiResources res(opts.wallpaperPath, opts.logoPath);
            if (sessionEnded && sessionEnded->load())
            {
                ready.set_value(0);
                return;
            }

            PrivacyScreenMode effectiveMode = opts.mode;
            if (effectiveMode == PrivacyScreenMode::CustomWallpaper && !res.wallpaper)
            {
                effectiveMode = PrivacyScreenMode::ControlledStatusShield;
            }

            WindowState state{};
            state.mode = effectiveMode;
            state.wallpaper = res.wallpaper.get();
            state.logo = res.logo.get();
            state.controllerName = std::move(opts.controllerName);
            state.sessionEnded = sessionEnded;
            state.onLocalDisconnect = std::move(opts.onLocalDisconnect);

            HINSTANCE instance = GetModuleHandleW(nullptr);
            WNDCLASSW wc{};
            wc.lpfnWndProc = PrivacyWindowProc;
            wc.hInstance = instance;
            wc.lpszClassName = kWindowClass;
            if (!RegisterClassW(&wc))
            {
                ready.set_value(0);
                return;
            }
            HWND window = CreateWindowExW(
                WS_EX_TOPMOST | WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE | WS_EX_LAYERED | WS_EX_TRANSPARENT,
                kWindowClass, L"Osmium Privacy Shield", WS_POPUP, 0, 0, 1, 1, nullptr, nullptr, instance, &state);
            state.hwnd = window;
            DWORD affinity = 0;
            const bool configured = window &&
                SetLayeredWindowAttributes(window, 0, 255, LWA_ALPHA) &&
                SetWindowDisplayAffinity(window, WDA_EXCLUDEFROMCAPTURE) &&
                GetWindowDisplayAffinity(window, &affinity) && affinity == WDA_EXCLUDEFROMCAPTURE &&
                SetTimer(window, kCoverTimer, 250, nullptr);
            if (configured)
            {
                RegisterHotKey(window, kExitHotkey, MOD_CONTROL | MOD_ALT | MOD_SHIFT | MOD_NOREPEAT, 'P');
                RegisterHotKey(window, kDisconnectHotkey, MOD_CONTROL | MOD_ALT | MOD_SHIFT | MOD_NOREPEAT, 'Q');
                m_Active.store(true);
            }

            HHOOK mouseHook = nullptr;
            if (configured && CoverDesktop(window, true))
            {
                UpdateWindow(window);
                if (effectiveMode != PrivacyScreenMode::PureBlack)
                {
                    g_ActivePrivacyState.store(&state, std::memory_order_release);
                    mouseHook = SetWindowsHookExW(WH_MOUSE_LL, LowLevelMouseProc, instance, 0);
                }
                ready.set_value(GetCurrentThreadId());
                MSG msg{};
                while (GetMessageW(&msg, nullptr, 0, 0) > 0) DispatchMessageW(&msg);
            }
            else
            {
                OSM_LOG_WARN("Privacy screen could not be shown (Win32 error %lu, affinity=0x%lx)", GetLastError(),
                             affinity);
                ready.set_value(0);
            }

            if (mouseHook)
            {
                UnhookWindowsHookEx(mouseHook);
            }
            g_ActivePrivacyState.store(nullptr, std::memory_order_release);
            if (IsWindow(window)) DestroyWindow(window);
            m_Active.store(false);
            UnregisterClassW(kWindowClass, instance);

            if (state.localDisconnectRequested && state.onLocalDisconnect)
            {
                OSM_LOG_INFO("Local host user clicked '脱离被控' or pressed Ctrl+Alt+Shift+Q; disconnecting remote session");
                state.onLocalDisconnect();
            }
        });
        m_ThreadId = started.get();
        if (!m_ThreadId) Hide();
        return m_ThreadId != 0;
    }

    void HostPrivacyScreen::Hide()
    {
        if (!m_Thread.joinable()) return;
        if (m_ThreadId) PostThreadMessageW(m_ThreadId, WM_QUIT, 0, 0);
        m_Thread.join();
        m_ThreadId = 0;
    }
}
