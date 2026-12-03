#include "SecureDesktopCapture.h"

#include <aclapi.h>
#include <sddl.h>
#include <wtsapi32.h>
#include <algorithm>
#include <cmath>
#include <cstring>
#include <utility>

#pragma comment(lib, "advapi32.lib")
#pragma comment(lib, "user32.lib")
#pragma comment(lib, "gdi32.lib")
#pragma comment(lib, "wtsapi32.lib")

namespace osmium
{
    namespace
    {
        constexpr uint64_t kCaptureIntervalMs = 33;
        constexpr uint64_t kRetryIntervalMs = 1000;
        constexpr uint64_t kLogIntervalMs = 5000;

        std::wstring MappingName(DWORD sessionId)
        {
            return L"Global\\OsmiumSecureCapture_" + std::to_wstring(sessionId);
        }

        int64_t ProcessStartTime(HANDLE process)
        {
            FILETIME creation{}, exit{}, kernel{}, user{};
            if (!GetProcessTimes(process, &creation, &exit, &kernel, &user)) return 0;
            LARGE_INTEGER value{};
            value.LowPart = creation.dwLowDateTime;
            value.HighPart = creation.dwHighDateTime;
            return value.QuadPart;
        }

        bool IsOwnerAlive(const SecureCaptureHeader* header)
        {
            HANDLE process = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, header->ownerPid);
            if (!process) return false;
            const int64_t start = ProcessStartTime(process);
            CloseHandle(process);
            return start != 0 && start == header->ownerStartTime;
        }

        bool DesktopName(HDESK desk, std::wstring& name)
        {
            wchar_t buffer[256]{};
            DWORD needed = 0;
            if (!GetUserObjectInformationW(desk, UOI_NAME, buffer, sizeof(buffer), &needed)) return false;
            name = buffer;
            return true;
        }

        bool OpenNonDefaultInputDesktop(HDESK& desk, std::wstring& outName)
        {
            desk = nullptr;
            outName.clear();
            HDESK input = OpenInputDesktop(0, FALSE, DESKTOP_READOBJECTS);
            if (!input) return false;
            std::wstring name;
            const bool nonDefault = DesktopName(input, name) && _wcsicmp(name.c_str(), L"Default") != 0;
            CloseDesktop(input);
            if (!nonDefault) return false;

            constexpr DWORD access = DESKTOP_CREATEWINDOW | DESKTOP_ENUMERATE |
                DESKTOP_READOBJECTS | DESKTOP_WRITEOBJECTS;
            desk = OpenInputDesktop(0, FALSE, access);
            if (!desk) return false;
            outName = std::move(name);
            return true;
        }

        PSECURITY_DESCRIPTOR CreateMappingSecurityDescriptor(DWORD sessionId)
        {
            // SYSTEM and Administrators have full control; authenticated users in this session
            // (and the active interactive user SID when available) have read-only access so
            // Osmium.exe can always map the secure-desktop bridge even on lock/boot screens.
            std::wstring sddl = L"D:(A;;GA;;;SY)(A;;GA;;;BA)(A;;GR;;;AU)";
            HANDLE userToken = nullptr;
            if (WTSQueryUserToken(sessionId, &userToken))
            {
                DWORD bytes = 0;
                GetTokenInformation(userToken, TokenUser, nullptr, 0, &bytes);
                if (bytes != 0)
                {
                    std::vector<uint8_t> buffer(bytes);
                    if (GetTokenInformation(userToken, TokenUser, buffer.data(), bytes, &bytes))
                    {
                        const auto* user = reinterpret_cast<const TOKEN_USER*>(buffer.data());
                        LPWSTR sid = nullptr;
                        if (ConvertSidToStringSidW(user->User.Sid, &sid))
                        {
                            sddl += L"(A;;GR;;;" + std::wstring(sid) + L")";
                            LocalFree(sid);
                        }
                    }
                }
                CloseHandle(userToken);
            }

            PSECURITY_DESCRIPTOR descriptor = nullptr;
            if (!ConvertStringSecurityDescriptorToSecurityDescriptorW(sddl.c_str(), SDDL_REVISION_1,
                                                                      &descriptor, nullptr))
            {
                return nullptr;
            }
            PACL dacl = nullptr;
            BOOL present = FALSE, defaulted = FALSE;
            if (GetSecurityDescriptorDacl(descriptor, &present, &dacl, &defaulted) && present)
            {
                SetSecurityDescriptorDacl(descriptor, TRUE, dacl, FALSE);
            }
            return descriptor;
        }

        void LogFailure(const char* operation, DWORD error, uint64_t& lastLogMs)
        {
            const uint64_t now = NowMillis();
            if (lastLogMs != 0 && now - lastLogMs < kLogIntervalMs) return;
            lastLogMs = now;
            OSM_LOG_WARN("Secure desktop capture %s failed (err=%lu)", operation, error);
        }

        struct DeskHandles
        {
            HDESK input = nullptr;
            HDESK original = nullptr;
            ~DeskHandles()
            {
                if (input)
                {
                    SetThreadDesktop(original);
                    CloseDesktop(input);
                }
            }
        };

        struct DcHandles
        {
            HDC screen = nullptr;
            HDC memory = nullptr;
            HBITMAP bitmap = nullptr;
            HGDIOBJ oldBitmap = nullptr;
            HDC fullDc = nullptr;
            HBITMAP fullBitmap = nullptr;
            HGDIOBJ oldFullBitmap = nullptr;
            int fullW = 0;
            int fullH = 0;
            DcHandles() = default;
            DcHandles(DcHandles&& other) noexcept
                : screen(std::exchange(other.screen, nullptr)), memory(std::exchange(other.memory, nullptr)),
                  bitmap(std::exchange(other.bitmap, nullptr)), oldBitmap(std::exchange(other.oldBitmap, nullptr)),
                  fullDc(std::exchange(other.fullDc, nullptr)), fullBitmap(std::exchange(other.fullBitmap, nullptr)),
                  oldFullBitmap(std::exchange(other.oldFullBitmap, nullptr)),
                  fullW(std::exchange(other.fullW, 0)), fullH(std::exchange(other.fullH, 0)) {}
            DcHandles& operator=(DcHandles&& other) noexcept
            {
                if (this != &other)
                {
                    Reset();
                    screen = std::exchange(other.screen, nullptr);
                    memory = std::exchange(other.memory, nullptr);
                    bitmap = std::exchange(other.bitmap, nullptr);
                    oldBitmap = std::exchange(other.oldBitmap, nullptr);
                    fullDc = std::exchange(other.fullDc, nullptr);
                    fullBitmap = std::exchange(other.fullBitmap, nullptr);
                    oldFullBitmap = std::exchange(other.oldFullBitmap, nullptr);
                    fullW = std::exchange(other.fullW, 0);
                    fullH = std::exchange(other.fullH, 0);
                }
                return *this;
            }
            DcHandles(const DcHandles&) = delete;
            DcHandles& operator=(const DcHandles&) = delete;
            void Reset()
            {
                if (fullDc && oldFullBitmap) SelectObject(fullDc, oldFullBitmap);
                if (fullBitmap) DeleteObject(fullBitmap);
                if (fullDc) DeleteDC(fullDc);
                if (memory && oldBitmap) SelectObject(memory, oldBitmap);
                if (bitmap) DeleteObject(bitmap);
                if (memory) DeleteDC(memory);
                if (screen) ReleaseDC(nullptr, screen);
                screen = nullptr;
                memory = nullptr;
                bitmap = nullptr;
                oldBitmap = nullptr;
                fullDc = nullptr;
                fullBitmap = nullptr;
                oldFullBitmap = nullptr;
                fullW = 0;
                fullH = 0;
            }
            ~DcHandles()
            {
                Reset();
            }
        };

        void DrawSecureDesktopCursor(HDC targetDc, int originX, int originY)
        {
            CURSORINFO ci{};
            ci.cbSize = sizeof(ci);
            if (!GetCursorInfo(&ci) || !(ci.flags & CURSOR_SHOWING) || !ci.hCursor) return;

            int hotX = 0;
            int hotY = 0;
            ICONINFO ii{};
            if (GetIconInfo(ci.hCursor, &ii))
            {
                hotX = static_cast<int>(ii.xHotspot);
                hotY = static_cast<int>(ii.yHotspot);
                if (ii.hbmMask) DeleteObject(ii.hbmMask);
                if (ii.hbmColor) DeleteObject(ii.hbmColor);
            }
            DrawIconEx(targetDc,
                       ci.ptScreenPos.x - originX - hotX,
                       ci.ptScreenPos.y - originY - hotY,
                       ci.hCursor, 0, 0, 0, nullptr, DI_NORMAL);
        }
    }

    SecureDesktopCapturePublisher::~SecureDesktopCapturePublisher() = default;

    bool SecureDesktopCapturePublisher::Run(HANDLE stopEvent)
    {
        SetThreadDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
        DWORD sessionId = 0;
        if (!ProcessIdToSessionId(GetCurrentProcessId(), &sessionId))
        {
            OSM_LOG_WARN("Secure desktop capture cannot resolve session (err=%lu)", GetLastError());
            return false;
        }

        const std::wstring name = MappingName(sessionId);
        SECURITY_ATTRIBUTES attributes{};
        attributes.nLength = sizeof(attributes);
        PSECURITY_DESCRIPTOR descriptor = CreateMappingSecurityDescriptor(sessionId);
        if (!descriptor)
        {
            OSM_LOG_WARN("Secure desktop capture cannot create mapping ACL (err=%lu)", GetLastError());
            return false;
        }
        attributes.lpSecurityDescriptor = descriptor;
        const size_t frameBytes = static_cast<size_t>(kSecureCaptureMaxBufferBytes);
        const size_t mappingBytes = sizeof(SecureCaptureHeader) + frameBytes * 2;
        HANDLE mapping = CreateFileMappingW(INVALID_HANDLE_VALUE, descriptor ? &attributes : nullptr,
                                            PAGE_READWRITE, 0, static_cast<DWORD>(mappingBytes), name.c_str());
        DWORD createError = GetLastError();
        PACL dacl = nullptr;
        BOOL daclPresent = FALSE, daclDefaulted = FALSE;
        if (GetSecurityDescriptorDacl(descriptor, &daclPresent, &dacl, &daclDefaulted) && daclPresent)
        {
            SetNamedSecurityInfoW(const_cast<LPWSTR>(name.c_str()), SE_KERNEL_OBJECT,
                                  DACL_SECURITY_INFORMATION | PROTECTED_DACL_SECURITY_INFORMATION,
                                  nullptr, nullptr, dacl, nullptr);
        }
        LocalFree(descriptor);
        if (!mapping)
        {
            OSM_LOG_WARN("Secure desktop capture CreateFileMapping failed (err=%lu)", createError);
            return false;
        }
        const bool mappingExisted = createError == ERROR_ALREADY_EXISTS;

        auto* header = static_cast<SecureCaptureHeader*>(MapViewOfFile(
            mapping, FILE_MAP_ALL_ACCESS, 0, 0, mappingBytes));
        if (!header)
        {
            const DWORD error = GetLastError();
            CloseHandle(mapping);
            OSM_LOG_WARN("Secure desktop capture MapViewOfFile failed (err=%lu)", error);
            return false;
        }
        if (mappingExisted)
        {
            if (header->magic == kSecureCaptureMagic && header->version == kSecureCaptureVersion &&
                header->ownerPid != GetCurrentProcessId() && IsOwnerAlive(header))
            {
                OSM_LOG_WARN("Secure desktop capture mapping already has a live publisher; refusing duplicate");
                UnmapViewOfFile(header);
                CloseHandle(mapping);
                return false;
            }
            // A previous agent may have crashed. Reinitialize the persistent mapping.
        }
        header->magic = kSecureCaptureMagic;
        header->version = kSecureCaptureVersion;
        header->ownerPid = GetCurrentProcessId();
        HANDLE process = GetCurrentProcess();
        header->ownerStartTime = ProcessStartTime(process);
        header->active = 0;
        header->seq = 0;
        auto* frames = reinterpret_cast<uint8_t*>(header + 1);

        DeskHandles desks;
        DcHandles dc;
        std::wstring attachedDeskName;
        BITMAPINFO bmi{};
        void* bits = nullptr;
        uint32_t width = 0, height = 0;
        int originX = 0, originY = 0, virtualWidth = 0, virtualHeight = 0;
        bool active = false;
        bool warnedOpenDesktop = false;
        uint64_t frameSeq = 0;
        uint64_t lastLogMs = 0;
        uint64_t nextAttemptMs = 0;
        auto publishInactive = [&]()
        {
            if (!active) return;
            InterlockedIncrement64(&header->seq);
            InterlockedExchange(&header->active, 0);
            InterlockedIncrement64(&header->seq);
            active = false;
        };

        while (WaitForSingleObject(stopEvent, 0) == WAIT_TIMEOUT)
        {
            const uint64_t nowMs = NowMillis();
            if (nowMs < nextAttemptMs)
            {
                WaitForSingleObject(stopEvent, static_cast<DWORD>(std::min<uint64_t>(kCaptureIntervalMs,
                                                                                     nextAttemptMs - nowMs)));
                continue;
            }

            HDESK input = nullptr;
            std::wstring inputDeskName;
            if (!OpenNonDefaultInputDesktop(input, inputDeskName))
            {
                const bool wasActive = active;
                publishInactive();
                // Release GDI handles and detach from secure desktop cleanly when input returns to Default.
                if (desks.input)
                {
                    dc.Reset();
                    width = height = 0;
                    bits = nullptr;
                    if (desks.original) SetThreadDesktop(desks.original);
                    CloseDesktop(desks.input);
                    desks.input = nullptr;
                    attachedDeskName.clear();
                }
                nextAttemptMs = nowMs + (wasActive ? 0 : 120);
                if (warnedOpenDesktop && wasActive)
                {
                    lastLogMs = NowMillis();
                    OSM_LOG_INFO("Secure desktop capture inactive; input returned to Default");
                    warnedOpenDesktop = false;
                }
                if (input) CloseDesktop(input);
                continue;
            }
            if (desks.input && !attachedDeskName.empty() &&
                _wcsicmp(inputDeskName.c_str(), attachedDeskName.c_str()) == 0)
            {
                CloseDesktop(input);
            }
            else
            {
                // Release any GDI DCs bound to the previous desktop before calling SetThreadDesktop.
                dc.Reset();
                width = height = 0;
                bits = nullptr;
                // No windows have ever been created on this thread, so desktop switching is permitted.
                HDESK previous = desks.input;
                if (!desks.original) desks.original = GetThreadDesktop(GetCurrentThreadId());
                if (!SetThreadDesktop(input))
                {
                    const DWORD error = GetLastError();
                    CloseDesktop(input);
                    LogFailure("SetThreadDesktop", error, lastLogMs);
                    nextAttemptMs = nowMs + kRetryIntervalMs;
                    continue;
                }
                if (previous) CloseDesktop(previous);
                desks.input = input;
                attachedDeskName = inputDeskName;
                warnedOpenDesktop = true;
                lastLogMs = NowMillis();
                OSM_LOG_INFO("Secure desktop capture active; publishing desktop '%ls'", attachedDeskName.c_str());
            }

            originX = GetSystemMetrics(SM_XVIRTUALSCREEN);
            originY = GetSystemMetrics(SM_YVIRTUALSCREEN);
            virtualWidth = GetSystemMetrics(SM_CXVIRTUALSCREEN);
            virtualHeight = GetSystemMetrics(SM_CYVIRTUALSCREEN);
            if (virtualWidth <= 0 || virtualHeight <= 0)
            {
                publishInactive();
                nextAttemptMs = nowMs + kRetryIntervalMs;
                continue;
            }

            const uint64_t pixelCount = static_cast<uint64_t>(virtualWidth) * static_cast<uint64_t>(virtualHeight);
            double scale = 1.0;
            if (pixelCount > kSecureCaptureMaxPixels)
            {
                scale = std::sqrt(static_cast<double>(kSecureCaptureMaxPixels) / static_cast<double>(pixelCount));
            }
            const uint32_t nextWidth = std::max(1U, static_cast<uint32_t>(virtualWidth * scale));
            const uint32_t nextHeight = std::max(1U, static_cast<uint32_t>(virtualHeight * scale));
            if (!dc.screen)
            {
                dc.screen = GetDC(nullptr);
                if (!dc.screen)
                {
                    LogFailure("GetDC", GetLastError(), lastLogMs);
                    publishInactive();
                    nextAttemptMs = nowMs + kRetryIntervalMs;
                    continue;
                }
            }
            if (!dc.bitmap || nextWidth != width || nextHeight != height)
            {
                DcHandles replacement;
                replacement.screen = dc.screen;
                dc.screen = nullptr;
                replacement.memory = CreateCompatibleDC(replacement.screen);
                bmi.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
                bmi.bmiHeader.biWidth = static_cast<LONG>(nextWidth);
                bmi.bmiHeader.biHeight = -static_cast<LONG>(nextHeight);
                bmi.bmiHeader.biPlanes = 1;
                bmi.bmiHeader.biBitCount = 32;
                bmi.bmiHeader.biCompression = BI_RGB;
                replacement.bitmap = CreateDIBSection(replacement.screen, &bmi, DIB_RGB_COLORS,
                                                      &bits, nullptr, 0);
                if (!replacement.memory || !replacement.bitmap || !bits)
                {
                    LogFailure("CreateDIBSection", GetLastError(), lastLogMs);
                    publishInactive();
                    nextAttemptMs = nowMs + kRetryIntervalMs;
                    continue;
                }
                replacement.oldBitmap = SelectObject(replacement.memory, replacement.bitmap);
                if (!replacement.oldBitmap)
                {
                    LogFailure("SelectObject", GetLastError(), lastLogMs);
                    publishInactive();
                    nextAttemptMs = nowMs + kRetryIntervalMs;
                    continue;
                }
                dc = std::move(replacement);
                width = nextWidth;
                height = nextHeight;
            }

            BOOL blitted = FALSE;
            if (width == static_cast<uint32_t>(virtualWidth) && height == static_cast<uint32_t>(virtualHeight))
            {
                blitted = BitBlt(dc.memory, 0, 0, static_cast<int>(width), static_cast<int>(height),
                                 dc.screen, originX, originY, SRCCOPY | CAPTUREBLT);
                if (blitted)
                {
                    DrawSecureDesktopCursor(dc.memory, originX, originY);
                }
            }
            else
            {
                // Direct StretchBlt from a screen HDC fails on WDDM; always BitBlt 1:1 into a
                // compatible memory bitmap first, draw the cursor, then StretchBlt memory-to-memory.
                if (!dc.fullDc || !dc.fullBitmap || dc.fullW != virtualWidth || dc.fullH != virtualHeight)
                {
                    if (dc.fullDc && dc.oldFullBitmap) SelectObject(dc.fullDc, dc.oldFullBitmap);
                    if (dc.fullBitmap) DeleteObject(dc.fullBitmap);
                    if (dc.fullDc) DeleteDC(dc.fullDc);
                    dc.fullDc = CreateCompatibleDC(dc.screen);
                    dc.fullBitmap = dc.fullDc ? CreateCompatibleBitmap(dc.screen, virtualWidth, virtualHeight) : nullptr;
                    dc.oldFullBitmap = (dc.fullDc && dc.fullBitmap) ? SelectObject(dc.fullDc, dc.fullBitmap) : nullptr;
                    dc.fullW = dc.oldFullBitmap ? virtualWidth : 0;
                    dc.fullH = dc.oldFullBitmap ? virtualHeight : 0;
                }
                if (dc.fullDc && dc.fullBitmap && dc.oldFullBitmap)
                {
                    blitted = BitBlt(dc.fullDc, 0, 0, virtualWidth, virtualHeight,
                                     dc.screen, originX, originY, SRCCOPY | CAPTUREBLT);
                    if (blitted)
                    {
                        DrawSecureDesktopCursor(dc.fullDc, originX, originY);
                        SetStretchBltMode(dc.memory, HALFTONE);
                        SetBrushOrgEx(dc.memory, 0, 0, nullptr);
                        blitted = StretchBlt(dc.memory, 0, 0, static_cast<int>(width), static_cast<int>(height),
                                             dc.fullDc, 0, 0, virtualWidth, virtualHeight, SRCCOPY);
                    }
                }
            }
            if (!blitted)
            {
                LogFailure("BitBlt", GetLastError(), lastLogMs);
                dc.Reset();
                width = height = 0;
                bits = nullptr;
                publishInactive();
                nextAttemptMs = nowMs + kRetryIntervalMs;
                continue;
            }
            GdiFlush();

            // GDI does not initialize the alpha byte of a 32-bit DIB; frames are opaque BGRA.
            auto* pixelBytes = static_cast<uint8_t*>(bits);
            const size_t opaquePixelCount = static_cast<size_t>(width) * height;
            for (size_t pixel = 0; pixel < opaquePixelCount; ++pixel) pixelBytes[pixel * 4 + 3] = 0xFF;
            auto* destination = frames + (frameSeq % 2) * frameBytes;
            memcpy(destination, bits, static_cast<size_t>(width) * height * 4);
            ++frameSeq;
            InterlockedIncrement64(&header->seq);
            header->width = width;
            header->height = height;
            header->stride = width * 4;
            header->originX = originX;
            header->originY = originY;
            header->virtualWidth = static_cast<uint32_t>(virtualWidth);
            header->virtualHeight = static_cast<uint32_t>(virtualHeight);
            header->timestampUs = NowMicros();
            header->frameSeq = frameSeq;
            InterlockedExchange(&header->active, 1);
            InterlockedIncrement64(&header->seq);
            active = true;
            nextAttemptMs = nowMs + kCaptureIntervalMs;
            if (WaitForSingleObject(stopEvent, 0) == WAIT_OBJECT_0) break;
            WaitForSingleObject(stopEvent, static_cast<DWORD>(std::min<uint64_t>(kCaptureIntervalMs,
                                                                                 nextAttemptMs - NowMillis())));
        }

        publishInactive();
        // Close all GDI objects before leaving the secure desktop, and always restore Default.
        dc = {};
        UnmapViewOfFile(header);
        CloseHandle(mapping);
        return true;
    }

    SecureDesktopCaptureReader::SecureDesktopCaptureReader() = default;

    SecureDesktopCaptureReader::~SecureDesktopCaptureReader()
    {
        Release();
    }

    void SecureDesktopCaptureReader::Release()
    {
        if (m_Header) UnmapViewOfFile(m_Header);
        if (m_Mapping) CloseHandle(m_Mapping);
        m_Header = nullptr;
        m_Frames = nullptr;
        m_Mapping = nullptr;
        m_Width = m_Height = 0;
        m_LastFrameSeq = 0;
    }

    bool SecureDesktopCaptureReader::EnsureMapping()
    {
        if (m_Header) return true;
        DWORD sessionId = 0;
        if (!ProcessIdToSessionId(GetCurrentProcessId(), &sessionId))
        {
            LogFailure("reader ProcessIdToSessionId", GetLastError(), m_LastLogMs);
            return false;
        }
        const std::wstring name = MappingName(sessionId);
        HANDLE mapping = OpenFileMappingW(FILE_MAP_READ, FALSE, name.c_str());
        if (!mapping)
        {
            const DWORD error = GetLastError();
            if (error != ERROR_FILE_NOT_FOUND) LogFailure("reader OpenFileMapping", error, m_LastLogMs);
            return false;
        }
        const size_t bytes = sizeof(SecureCaptureHeader) + static_cast<size_t>(kSecureCaptureMaxBufferBytes) * 2;
        const auto* header = static_cast<const SecureCaptureHeader*>(MapViewOfFile(mapping, FILE_MAP_READ, 0, 0, bytes));
        if (!header)
        {
            const DWORD error = GetLastError();
            CloseHandle(mapping);
            LogFailure("reader MapViewOfFile", error, m_LastLogMs);
            return false;
        }
        m_Mapping = mapping;
        m_Header = header;
        m_Frames = reinterpret_cast<const uint8_t*>(header + 1);
        return true;
    }

    bool SecureDesktopCaptureReader::ReadFrame(std::vector<uint8_t>& pixels, int& width, int& height, int& stride,
                                               int cropLeft, int cropTop, int cropRight, int cropBottom,
                                               uint64_t& frameSeq, bool& updated, int maxAgeMs)
    {
        pixels.clear();
        width = height = stride = 0;
        updated = false;
        if (!EnsureMapping())
        {
            m_LastFrameSeq = 0;
            return false;
        }

        // m_Header is mapped FILE_MAP_READ (PAGE_READONLY). NEVER use InterlockedCompareExchange*
        // (lock cmpxchg performs a write bus cycle and faults 0xC0000005 on read-only pages!).
        // Use pure atomic acquire loads (ReadAcquire64 / ReadAcquire) + MemoryBarrier for seqlock,
        // with a short retry loop so transient publisher writes never flap capture off.
        const uint64_t now = NowMicros();
        for (int attempt = 0; attempt < 4; ++attempt)
        {
            const int64_t seq = ReadAcquire64(&m_Header->seq);
            if ((seq & 1) != 0)
            {
                Sleep(1);
                continue;
            }
            const SecureCaptureHeader snapshot = *m_Header;
            MemoryBarrier();
            if (ReadAcquire64(&m_Header->seq) != seq)
            {
                Sleep(1);
                continue;
            }
            if (snapshot.magic != kSecureCaptureMagic || snapshot.version != kSecureCaptureVersion ||
                !ReadAcquire(&m_Header->active) ||
                snapshot.width == 0 || snapshot.height == 0 || snapshot.stride < snapshot.width * 4 ||
                snapshot.width > kSecureCaptureMaxPixels / snapshot.height ||
                snapshot.virtualWidth == 0 || snapshot.virtualHeight == 0 || snapshot.ownerPid == 0)
            {
                m_LastFrameSeq = 0;
                return false;
            }
            if (now < snapshot.timestampUs || now - snapshot.timestampUs > static_cast<uint64_t>(maxAgeMs) * 1000ULL)
            {
                return false;
            }

            // Mapping coordinates cover the whole virtual screen; crop to the selected monitor.
            const double scaleX = static_cast<double>(snapshot.width) / snapshot.virtualWidth;
            const double scaleY = static_cast<double>(snapshot.height) / snapshot.virtualHeight;
            const int left = std::clamp(static_cast<int>((cropLeft - snapshot.originX) * scaleX),
                                        0, static_cast<int>(snapshot.width));
            const int top = std::clamp(static_cast<int>((cropTop - snapshot.originY) * scaleY),
                                       0, static_cast<int>(snapshot.height));
            const int right = std::clamp(static_cast<int>((cropRight - snapshot.originX) * scaleX),
                                         0, static_cast<int>(snapshot.width));
            const int bottom = std::clamp(static_cast<int>((cropBottom - snapshot.originY) * scaleY),
                                          0, static_cast<int>(snapshot.height));
            if (right <= left || bottom <= top) return false;

            const int outWidth = right - left;
            const int outHeight = bottom - top;
            const size_t rowBytes = static_cast<size_t>(outWidth) * 4;
            const uint8_t* source = m_Frames + (snapshot.frameSeq % 2) * static_cast<size_t>(kSecureCaptureMaxBufferBytes) +
                static_cast<size_t>(top) * snapshot.stride + static_cast<size_t>(left) * 4;
            if (ReadAcquire64(&m_Header->seq) != seq)
            {
                Sleep(1);
                continue;
            }
            pixels.resize(rowBytes * outHeight);
            for (int row = 0; row < outHeight; ++row)
            {
                memcpy(pixels.data() + static_cast<size_t>(row) * rowBytes,
                       source + static_cast<size_t>(row) * snapshot.stride, rowBytes);
            }
            // A slow reader can be lapped by the publisher's second buffer. Reject any
            // copy that overlapped a write and retry briefly instead of flapping capture.
            MemoryBarrier();
            if (ReadAcquire64(&m_Header->seq) != seq ||
                m_Header->frameSeq != snapshot.frameSeq)
            {
                Sleep(1);
                continue;
            }
            width = outWidth;
            height = outHeight;
            stride = outWidth * 4;
            frameSeq = snapshot.frameSeq;
            updated = frameSeq != m_LastFrameSeq;
            m_LastFrameSeq = frameSeq;
            m_Width = snapshot.width;
            m_Height = snapshot.height;
            return true;
        }
        return false;
    }
}
