#pragma once

#include "OsmiumCommon.h"
#include <atomic>
#include <memory>
#include <vector>

namespace osmium
{
    constexpr uint32_t kSecureCaptureMagic = 0x43534F53; // 'OSSC'
    constexpr uint32_t kSecureCaptureVersion = 1;
    constexpr uint32_t kSecureCaptureMaxPixels = 16U * 1024U * 1024U;
    constexpr uint32_t kSecureCaptureMaxBufferBytes = kSecureCaptureMaxPixels * 4U;

#pragma pack(push, 1)
    struct SecureCaptureHeader
    {
        volatile LONG64 seq; // Odd while metadata/frame is being written.
        uint32_t magic;
        uint32_t version;
        volatile LONG active;
        uint32_t width;
        uint32_t height;
        uint32_t stride;
        int32_t originX;
        int32_t originY;
        uint32_t virtualWidth;
        uint32_t virtualHeight;
        uint64_t timestampUs;
        uint64_t frameSeq;
        uint32_t ownerPid;
        uint32_t reserved;
        int64_t ownerStartTime;
    };
#pragma pack(pop)

    class SecureDesktopCapturePublisher
    {
    public:
        ~SecureDesktopCapturePublisher();
        bool Run(HANDLE stopEvent);

    };

    class SecureDesktopCaptureReader
    {
    public:
        SecureDesktopCaptureReader();
        ~SecureDesktopCaptureReader();
        SecureDesktopCaptureReader(const SecureDesktopCaptureReader&) = delete;
        SecureDesktopCaptureReader& operator=(const SecureDesktopCaptureReader&) = delete;

        bool ReadFrame(std::vector<uint8_t>& pixels, int& width, int& height, int& stride,
                       int cropLeft, int cropTop, int cropRight, int cropBottom,
                       uint64_t& frameSeq, bool& updated, int maxAgeMs = 1500);

    private:
        void Release();
        bool EnsureMapping();

        HANDLE m_Mapping = nullptr;
        const SecureCaptureHeader* m_Header = nullptr;
        const uint8_t* m_Frames = nullptr;
        uint32_t m_Width = 0;
        uint32_t m_Height = 0;
        uint64_t m_LastFrameSeq = 0;
        uint64_t m_LastLogMs = 0;
    };
}
