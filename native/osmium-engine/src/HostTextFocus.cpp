#include "HostTextFocus.h"

#include <ole2.h>
#include <UIAutomation.h>

#include <algorithm>
#include <cmath>

#pragma comment(lib, "oleaut32.lib")

namespace osmium
{
    namespace
    {
        constexpr DWORD kPollMs = 150;
        constexpr uint64_t kHeartbeatMs = 1000;
        // A field this tall (a whole editor pane) says nothing about where
        // the caret is, so no rect is reported for it.
        constexpr float kMaxFieldHeight = 0.34f;

        template <typename T>
        void SafeRelease(T*& p)
        {
            if (p)
            {
                p->Release();
                p = nullptr;
            }
        }

        // The first box of a text range, in physical screen pixels.
        bool RangeRect(IUIAutomationTextRange* range, RECT& out)
        {
            SAFEARRAY* boxes = nullptr;
            if (FAILED(range->GetBoundingRectangles(&boxes)) || !boxes) return false;
            bool ok = false;
            LONG lo = 0;
            LONG hi = -1;
            SafeArrayGetLBound(boxes, 1, &lo);
            SafeArrayGetUBound(boxes, 1, &hi);
            double* d = nullptr;
            if (hi - lo + 1 >= 4 && SUCCEEDED(SafeArrayAccessData(boxes, reinterpret_cast<void**>(&d))))
            {
                // left, top, width, height; a collapsed caret may be 0 wide.
                if (d[3] > 0.0)
                {
                    out.left = static_cast<LONG>(std::floor(d[0]));
                    out.top = static_cast<LONG>(std::floor(d[1]));
                    out.right = static_cast<LONG>(std::ceil(d[0] + std::max(1.0, d[2])));
                    out.bottom = static_cast<LONG>(std::ceil(d[1] + d[3]));
                    ok = true;
                }
                SafeArrayUnaccessData(boxes);
            }
            SafeArrayDestroy(boxes);
            return ok;
        }

        IUIAutomationTextRange* CaretRange(IUIAutomationElement* el)
        {
            IUIAutomationTextPattern2* text = nullptr;
            if (FAILED(el->GetCurrentPatternAs(UIA_TextPattern2Id, IID_PPV_ARGS(&text))) || !text) return nullptr;
            BOOL caretActive = FALSE;
            IUIAutomationTextRange* range = nullptr;
            if (FAILED(text->GetCaretRange(&caretActive, &range))) range = nullptr;
            text->Release();
            return range;
        }

        bool CaretRect(IUIAutomationElement* el, RECT& out)
        {
            IUIAutomationTextRange* range = CaretRange(el);
            if (!range) return false;
            bool ok = RangeRect(range, out);
            // Some providers give a collapsed range no box; measure the
            // character at the caret instead.
            if (!ok && SUCCEEDED(range->ExpandToEnclosingUnit(TextUnit_Character)))
            {
                ok = RangeRect(range, out);
            }
            range->Release();
            return ok;
        }

        // -1 when the control exposes no text, else whether its text (at the
        // caret, or over the document) is read-only.
        int TextReadOnly(IUIAutomationElement* el)
        {
            IUIAutomationTextRange* range = CaretRange(el);
            if (!range)
            {
                IUIAutomationTextPattern* text = nullptr;
                if (FAILED(el->GetCurrentPatternAs(UIA_TextPatternId, IID_PPV_ARGS(&text))) || !text) return -1;
                if (FAILED(text->get_DocumentRange(&range))) range = nullptr;
                text->Release();
                if (!range) return -1;
            }
            int readOnly = -1;
            VARIANT v;
            VariantInit(&v);
            if (SUCCEEDED(range->GetAttributeValue(UIA_IsReadOnlyAttributeId, &v)) && v.vt == VT_BOOL)
            {
                readOnly = (v.boolVal != VARIANT_FALSE) ? 1 : 0;
            }
            VariantClear(&v);
            range->Release();
            return readOnly;
        }

        bool IsExplicitlyNonEditableControl(CONTROLTYPEID type)
        {
            switch (type)
            {
            case UIA_ButtonControlTypeId:
            case UIA_CheckBoxControlTypeId:
            case UIA_RadioButtonControlTypeId:
            case UIA_HyperlinkControlTypeId:
            case UIA_ImageControlTypeId:
            case UIA_MenuControlTypeId:
            case UIA_MenuBarControlTypeId:
            case UIA_MenuItemControlTypeId:
            case UIA_ScrollBarControlTypeId:
            case UIA_SliderControlTypeId:
            case UIA_TabControlTypeId:
            case UIA_TabItemControlTypeId:
            case UIA_TitleBarControlTypeId:
            case UIA_ToolBarControlTypeId:
            case UIA_ToolTipControlTypeId:
            case UIA_ThumbControlTypeId:
            case UIA_StatusBarControlTypeId:
            case UIA_HeaderControlTypeId:
            case UIA_HeaderItemControlTypeId:
            case UIA_ListItemControlTypeId:
            case UIA_TreeItemControlTypeId:
            case UIA_TextControlTypeId:
                return true;
            default:
                return false;
            }
        }

        bool IsIbeamCursorActive()
        {
            static const HCURSOR kIbeam = LoadCursorW(nullptr, IDC_IBEAM);
            if (!kIbeam) return false;
            CURSORINFO ci{};
            ci.cbSize = sizeof(ci);
            if (!GetCursorInfo(&ci)) return false;
            return (ci.flags & CURSOR_SHOWING) != 0 && ci.hCursor == kIbeam;
        }

        bool HasActiveTextCaret(IUIAutomationElement* el)
        {
            IUIAutomationTextPattern2* text2 = nullptr;
            if (FAILED(el->GetCurrentPatternAs(UIA_TextPattern2Id, IID_PPV_ARGS(&text2))) || !text2) return false;
            BOOL caretActive = FALSE;
            IUIAutomationTextRange* range = nullptr;
            HRESULT hr = text2->GetCaretRange(&caretActive, &range);
            if (range) range->Release();
            text2->Release();
            return SUCCEEDED(hr) && caretActive != FALSE;
        }

        bool HasTextEditPattern(IUIAutomationElement* el)
        {
            IUIAutomationTextEditPattern* editPat = nullptr;
            if (SUCCEEDED(el->GetCurrentPatternAs(UIA_TextEditPatternId, IID_PPV_ARGS(&editPat))) && editPat)
            {
                editPat->Release();
                return true;
            }
            return false;
        }

        // Returns: 1 = definitely editable, 0 = definitely NOT editable, -1 = ambiguous container
        // (e.g. Chromium/Electron/WeChat/QQ Pane/Custom/Group/Document without explicit read-only).
        int ClassifyUiaEditable(IUIAutomationElement* el)
        {
            BOOL enabled = TRUE;
            if (SUCCEEDED(el->get_CurrentIsEnabled(&enabled)) && !enabled) return 0;

            CONTROLTYPEID type = 0;
            if (FAILED(el->get_CurrentControlType(&type))) return -1;
            if (IsExplicitlyNonEditableControl(type)) return 0;

            // 1. ValuePattern works on Edit, ComboBox, AND custom/ARIA role="textbox" controls.
            IUIAutomationValuePattern* value = nullptr;
            if (SUCCEEDED(el->GetCurrentPatternAs(UIA_ValuePatternId, IID_PPV_ARGS(&value))) && value)
            {
                BOOL readOnly = TRUE;
                HRESULT hr = value->get_CurrentIsReadOnly(&readOnly);
                value->Release();
                if (SUCCEEDED(hr)) return readOnly ? 0 : 1;
            }

            // A drop-down without a writable value pattern only selects from a list.
            if (type == UIA_ComboBoxControlTypeId) return 0;

            // 2. TextReadOnly via TextPattern2/TextPattern.
            const int readOnly = TextReadOnly(el);
            if (readOnly == 1) return 0;
            if (readOnly == 0) return 1;

            // 3. Explicit Edit control or TextEditPattern / active UIA TextPattern2 caret.
            if (type == UIA_EditControlTypeId) return 1;
            if (HasTextEditPattern(el) || HasActiveTextCaret(el)) return 1;

            // 4. Generic host containers (Electron/Chromium/WeChat/QQ/Qt/WinUI canvases) are ambiguous
            //    and should fall through to Win32 caret / post-click I-beam checks.
            if (type == UIA_DocumentControlTypeId || type == UIA_PaneControlTypeId ||
                type == UIA_CustomControlTypeId || type == UIA_GroupControlTypeId ||
                type == UIA_WindowControlTypeId || type == UIA_DataItemControlTypeId)
            {
                return -1;
            }
            return 0;
        }

        // The classic Win32 caret of the foreground thread, for windows UI
        // Automation can't see (elevated apps, Chromium/Electron/Qt/WeChat/custom controls).
        bool Win32Caret(RECT& out, bool& hasRect, HWND& focus)
        {
            hasRect = false;
            focus = nullptr;
            HWND fg = GetForegroundWindow();
            if (!fg) return false;
            GUITHREADINFO gti{};
            gti.cbSize = sizeof(gti);
            if (!GetGUIThreadInfo(GetWindowThreadProcessId(fg, nullptr), &gti)) return false;
            focus = gti.hwndFocus ? gti.hwndFocus : gti.hwndActive;
            const bool hasCaretWindow = (gti.hwndCaret != nullptr);
            const bool hasCaretRect = (gti.rcCaret.bottom > gti.rcCaret.top);
            if (!hasCaretWindow && (gti.flags & GUI_CARETBLINKING) == 0) return false;
            if (hasCaretWindow && hasCaretRect)
            {
                // Caret coordinates are physical only for per-monitor aware windows.
                const DPI_AWARENESS awareness =
                    GetAwarenessFromDpiAwarenessContext(GetWindowDpiAwarenessContext(gti.hwndCaret));
                if (awareness == DPI_AWARENESS_PER_MONITOR_AWARE)
                {
                    POINT tl{gti.rcCaret.left, gti.rcCaret.top};
                    POINT br{gti.rcCaret.right, gti.rcCaret.bottom};
                    if (ClientToScreen(gti.hwndCaret, &tl) && ClientToScreen(gti.hwndCaret, &br) && br.y > tl.y)
                    {
                        out = RECT{tl.x, tl.y, std::max(br.x, tl.x + 1), br.y};
                        hasRect = true;
                    }
                }
            }
            return true;
        }
        bool PointNearRect(POINT pt, const RECT& r, LONG padX, LONG padY)
        {
            return pt.x >= (r.left - padX) && pt.x <= (r.right + padX) &&
                   pt.y >= (r.top - padY) && pt.y <= (r.bottom + padY);
        }

        // Determines whether a user click at physical screen point `clickPt` actually landed
        // inside an editable input field (rather than clicking an unrelated area while a chat
        // or IDE app keeps its bottom input caret persistently blinking).
        bool IsClickInsideEditableTarget(
            IUIAutomation* uia,
            bool hasFieldRect,
            const RECT& fieldRect,
            bool hasCaretBox,
            const RECT& caretBox,
            const RECT& display,
            POINT clickPt,
            bool elementChanged,
            bool caretMoved)
        {
            const float dw = static_cast<float>(display.right - display.left);
            const float dh = static_cast<float>(display.bottom - display.top);
            if (dw <= 0.0f || dh <= 0.0f) return elementChanged || IsIbeamCursorActive();

            // 1. If the focused UIA element has a bounded field rectangle (not a whole-window canvas),
            //    its bounding box is authoritative: a click outside it is NEVER tapping that input.
            if (hasFieldRect && fieldRect.bottom > fieldRect.top && fieldRect.right > fieldRect.left)
            {
                const float fieldH = static_cast<float>(fieldRect.bottom - fieldRect.top) / dh;
                if (fieldH <= 0.45f)
                {
                    return PointNearRect(clickPt, fieldRect, 24, 24);
                }
            }

            // 2. For whole-window / canvas hosts (Electron, Chromium, WeChat, VS Code, terminals),
            //    hit-test the exact UIA element under the click point first.
            if (uia)
            {
                IUIAutomationElement* hitEl = nullptr;
                if (SUCCEEDED(uia->ElementFromPoint(clickPt, &hitEl)) && hitEl)
                {
                    const int hitClass = ClassifyUiaEditable(hitEl);
                    hitEl->Release();
                    if (hitClass == 0) return false;
                    if (hitClass == 1) return true;
                }
            }

            // 3. When a caret box is known (UIA TextPattern2 or Win32 GUITHREADINFO), verify the
            //    click fell within the caret's horizontal input band rather than far above/below it.
            if (hasCaretBox && caretBox.bottom > caretBox.top)
            {
                const LONG padY = std::max<LONG>(70, static_cast<LONG>(dh * 0.095f));
                if (clickPt.y < (caretBox.top - padY) || clickPt.y > (caretBox.bottom + padY))
                {
                    return false;
                }
                const LONG padX = std::max<LONG>(180, static_cast<LONG>(dw * 0.25f));
                return caretMoved || elementChanged || IsIbeamCursorActive() ||
                       PointNearRect(clickPt, caretBox, padX, padY);
            }

            // 4. Fallback when neither bounded field rect nor caret rect exists:
            //    only treat as an input tap if focus moved or the cursor is an I-beam.
            return elementChanged || IsIbeamCursorActive();
        }
    }

    HostTextFocus::~HostTextFocus()
    {
        Stop();
    }

    void HostTextFocus::Start(Sink sink)
    {
        std::lock_guard<std::mutex> control(m_ControlMutex);
        if (m_Thread.joinable()) return;
        m_Sink = std::move(sink);
        {
            std::lock_guard<std::mutex> lock(m_Mutex);
            m_Stop = false;
        }
        m_Thread = std::thread(&HostTextFocus::Run, this);
    }

    void HostTextFocus::RequestStop()
    {
        {
            std::lock_guard<std::mutex> lock(m_Mutex);
            m_Stop = true;
        }
        m_Cv.notify_all();
    }

    void HostTextFocus::Stop()
    {
        RequestStop();
        std::lock_guard<std::mutex> control(m_ControlMutex);
        if (m_Thread.joinable())
        {
            if (m_Thread.get_id() == std::this_thread::get_id()) m_Thread.detach();
            else m_Thread.join();
        }
    }

    void HostTextFocus::SetDisplayRect(RECT rect)
    {
        std::lock_guard<std::mutex> lock(m_Mutex);
        m_DisplayRect = rect;
    }

    void HostTextFocus::NotifyPointerClick(float normX, float normY)
    {
        {
            std::lock_guard<std::mutex> lock(m_Mutex);
            if (m_Stop) return;
            // Schedule 2 quick follow-up probes (+35ms and +110ms) so apps finish moving focus.
            m_PendingClickProbes = 2;
            m_LastClickMs = NowMillis();
            m_LastClickNormX = normX;
            m_LastClickNormY = normY;
        }
        m_Cv.notify_all();
    }

    void HostTextFocus::Run()
    {
        SetThreadDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
        const HRESULT coHr = CoInitializeEx(nullptr, COINIT_MULTITHREADED);

        IUIAutomation* uia = nullptr;
        if (FAILED(CoCreateInstance(__uuidof(CUIAutomation8), nullptr, CLSCTX_INPROC_SERVER, IID_PPV_ARGS(&uia))))
        {
            uia = nullptr;
            if (FAILED(CoCreateInstance(__uuidof(CUIAutomation), nullptr, CLSCTX_INPROC_SERVER,
                IID_PPV_ARGS(&uia))))
            {
                uia = nullptr;
            }
        }
        if (uia)
        {
            IUIAutomation2* uia2 = nullptr;
            if (SUCCEEDED(uia->QueryInterface(IID_PPV_ARGS(&uia2))) && uia2)
            {
                // A hung app answers late, and a late answer is worth less
                // than the next poll.
                uia2->put_ConnectionTimeout(1000);
                uia2->put_TransactionTimeout(1000);
                uia2->Release();
            }
        }
        else
        {
            OSM_LOG_WARN("Text focus: UI Automation unavailable, using the Win32 caret only");
        }

        IUIAutomationElement* lastFocus = nullptr;
        HWND lastHwnd = nullptr;
        uint16_t serial = 0;
        State sent{};
        bool haveSent = false;
        uint64_t lastSendMs = 0;
        bool lastIbeamSticky = false;
        uint64_t lastHandledClickMs = 0;
        bool dismissedByOutsideClick = false;
        RECT prevCaretBox{};
        bool hadPrevCaretBox = false;

        for (;;)
        {
            RECT display{};
            int clickProbes = 0;
            uint64_t clickMs = 0;
            float clickNormX = -1.0f;
            float clickNormY = -1.0f;
            {
                std::lock_guard<std::mutex> lock(m_Mutex);
                if (m_Stop) break;
                display = m_DisplayRect;
                clickProbes = m_PendingClickProbes;
                clickMs = m_LastClickMs;
                clickNormX = m_LastClickNormX;
                clickNormY = m_LastClickNormY;
                if (m_PendingClickProbes > 0) --m_PendingClickProbes;
            }

            const uint64_t probeNowMs = NowMillis();
            const bool recentClick = (clickMs > 0 && probeNowMs >= clickMs && (probeNowMs - clickMs) <= 450ULL);
            const bool isNewClickEvent = (clickMs > 0 && clickMs != lastHandledClickMs);

            State next{};
            RECT box{};
            bool hasBox = false;
            bool fieldBox = false;
            RECT uiaFieldRect{};
            bool hasUiaFieldRect = false;
            RECT rawCaretBox{};
            bool hasRawCaretBox = false;
            bool elementChanged = false;

            IUIAutomationElement* focus = nullptr;
            int uiaClass = -1;
            if (uia && SUCCEEDED(uia->GetFocusedElement(&focus)) && focus)
            {
                BOOL same = FALSE;
                if (!lastFocus || FAILED(uia->CompareElements(focus, lastFocus, &same)) || !same)
                {
                    ++serial;
                    elementChanged = true;
                    SafeRelease(lastFocus);
                    lastFocus = focus;
                    lastFocus->AddRef();
                }
                lastHwnd = nullptr;
                uiaClass = ClassifyUiaEditable(focus);
                next.active = (uiaClass == 1);
                if (next.active)
                {
                    if (SUCCEEDED(focus->get_CurrentBoundingRectangle(&uiaFieldRect)) &&
                        uiaFieldRect.bottom > uiaFieldRect.top &&
                        uiaFieldRect.right > uiaFieldRect.left)
                    {
                        hasUiaFieldRect = true;
                    }
                    hasRawCaretBox = CaretRect(focus, rawCaretBox);
                    if (hasRawCaretBox)
                    {
                        box = rawCaretBox;
                        hasBox = true;
                        fieldBox = false;
                    }
                    else if (hasUiaFieldRect)
                    {
                        box = uiaFieldRect;
                        hasBox = true;
                        fieldBox = true;
                    }
                }
                focus->Release();
            }
            else
            {
                SafeRelease(lastFocus);
            }

            // Fallback #1: Win32 GUITHREADINFO caret ALWAYS runs when UIA returned false or ambiguous
            // (previously unreachable whenever UIA returned a generic Pane/Custom/Document wrapper!).
            if (!next.active)
            {
                HWND caretHwnd = nullptr;
                RECT caretBox{};
                bool hasCaretBox = false;
                if (Win32Caret(caretBox, hasCaretBox, caretHwnd))
                {
                    next.active = true;
                    if (hasCaretBox)
                    {
                        rawCaretBox = caretBox;
                        hasRawCaretBox = true;
                        box = caretBox;
                        hasBox = true;
                        fieldBox = false;
                    }
                    if (!lastFocus && caretHwnd != lastHwnd)
                    {
                        ++serial;
                        elementChanged = true;
                        lastHwnd = caretHwnd;
                    }
                }
                else if (!lastFocus && caretHwnd != lastHwnd)
                {
                    ++serial;
                    elementChanged = true;
                    lastHwnd = caretHwnd;
                }
            }

            // Fallback #2: Post-click I-beam cursor check for Chromium/Electron/WeChat/QQ canvas inputs
            // whose UIA wrapper is ambiguous (uiaClass == -1) and which draw software carets without Win32 caret.
            if (!next.active && uiaClass == -1)
            {
                const bool ibeam = IsIbeamCursorActive();
                if ((recentClick && ibeam) || (lastIbeamSticky && !recentClick && ibeam))
                {
                    next.active = true;
                    lastIbeamSticky = true;
                }
                else if (recentClick && !ibeam)
                {
                    lastIbeamSticky = false;
                }
            }
            else
            {
                lastIbeamSticky = false;
            }

            const float dw = static_cast<float>(display.right - display.left);
            const float dh = static_cast<float>(display.bottom - display.top);

            const bool caretMoved = hasRawCaretBox && hadPrevCaretBox &&
                (std::abs(rawCaretBox.top - prevCaretBox.top) > 4 ||
                 std::abs(rawCaretBox.left - prevCaretBox.left) > 4);
            if (hasRawCaretBox)
            {
                prevCaretBox = rawCaretBox;
                hadPrevCaretBox = true;
            }
            else if (!next.active)
            {
                hadPrevCaretBox = false;
            }

            // Evaluate click hit-test on a fresh pointer click:
            // - Clicking INSIDE the editable field clears outside-click suppression and bumps serial
            //   so touch clients reliably open/re-open IME.
            // - Clicking OUTSIDE a permanently-blinking input box (e.g. clicking the top toolbar or
            //   message pane while a bottom chat box stays focused) suppresses `active` immediately
            //   so mobile keyboards dismiss on tap #1 and NEVER pop back up on subsequent outside taps.
            if (isNewClickEvent && clickProbes <= 1)
            {
                lastHandledClickMs = clickMs;
                POINT clickPt{};
                bool hasClickPt = false;
                if (clickNormX >= 0.0f && clickNormX <= 1.0f &&
                    clickNormY >= 0.0f && clickNormY <= 1.0f &&
                    dw > 0.0f && dh > 0.0f)
                {
                    clickPt.x = display.left + static_cast<LONG>(std::lround(clickNormX * dw));
                    clickPt.y = display.top + static_cast<LONG>(std::lround(clickNormY * dh));
                    hasClickPt = true;
                }
                else if (GetCursorPos(&clickPt))
                {
                    hasClickPt = true;
                }

                if (next.active)
                {
                    const bool clickHitInput = !hasClickPt || IsClickInsideEditableTarget(
                        uia, hasUiaFieldRect, uiaFieldRect, hasRawCaretBox, rawCaretBox,
                        display, clickPt, elementChanged, caretMoved);
                    if (clickHitInput)
                    {
                        dismissedByOutsideClick = false;
                        if (!elementChanged)
                        {
                            ++serial;
                        }
                    }
                    else
                    {
                        dismissedByOutsideClick = true;
                        next.active = false;
                        if (!elementChanged)
                        {
                            ++serial;
                        }
                    }
                }
                else
                {
                    dismissedByOutsideClick = false;
                    if (!elementChanged)
                    {
                        ++serial;
                    }
                }
            }
            else
            {
                if (elementChanged)
                {
                    dismissedByOutsideClick = false;
                }
                if (dismissedByOutsideClick)
                {
                    next.active = false;
                }
            }

            RECT visible{};
            if (next.active && hasBox && dw > 0.0f && dh > 0.0f && IntersectRect(&visible, &box, &display))
            {
                next.x = static_cast<float>(box.left - display.left) / dw;
                next.y = static_cast<float>(box.top - display.top) / dh;
                next.w = static_cast<float>(box.right - box.left) / dw;
                next.h = static_cast<float>(box.bottom - box.top) / dh;
                next.hasRect = !(fieldBox && next.h > kMaxFieldHeight);
                if (!next.hasRect) next.x = next.y = next.w = next.h = 0.0f;
            }
            next.serial = serial;

            const uint64_t now = NowMillis();
            const bool changed = !haveSent || next.active != sent.active || next.serial != sent.serial ||
                next.hasRect != sent.hasRect || std::fabs(next.y - sent.y) > 0.01f ||
                std::fabs(next.h - sent.h) > 0.01f || std::fabs(next.x - sent.x) > 0.05f;
            if (changed || now - lastSendMs >= kHeartbeatMs)
            {
                if (m_Sink) m_Sink(next);
                sent = next;
                haveSent = true;
                lastSendMs = now;
            }

            const DWORD waitMs = (clickProbes > 0) ? 45 : kPollMs;
            std::unique_lock<std::mutex> lock(m_Mutex);
            m_Cv.wait_for(lock, std::chrono::milliseconds(waitMs), [this]
            {
                return m_Stop || m_PendingClickProbes > 0;
            });
            // Small settle delay when woken right on click so Windows processes the mouse-up first.
            if (!m_Stop && m_PendingClickProbes == 2)
            {
                m_Cv.wait_for(lock, std::chrono::milliseconds(35), [this] { return m_Stop; });
            }
        }

        SafeRelease(lastFocus);
        SafeRelease(uia);
        if (SUCCEEDED(coHr)) CoUninitialize();
    }
}
