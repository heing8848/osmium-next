#include "UsbIpVirtualDevices.h"
#include "DriverSetupHelper.h"

#include <cfgmgr32.h>
#include <devioctl.h>
#include <initguid.h>
#include <mmdeviceapi.h>
#include <endpointvolume.h>
#include <functiondiscoverykeys_devpkey.h>
#include <audioclient.h>
#include <objbase.h>
#include <wrl/client.h>

#include <algorithm>
#include <chrono>
#include <cstring>
#include <map>

namespace osmium
{
    using Microsoft::WRL::ComPtr;

    namespace
    {
        constexpr wchar_t kUsbIpUdeHwId[] = L"ROOT\\USBIP_WIN2\\UDE";

        DEFINE_GUID(kGuidDevInterfaceUsbIpVhci,
                    0xB4030C06, 0xDC5F, 0x4FCC, 0x87, 0xEB, 0xE5, 0x51, 0x5A, 0x09, 0x35, 0xC0);

        constexpr CLSID kClsidPolicyConfigClient = {
            0x870af99c, 0x171d, 0x4f9e, {0xaf, 0x0d, 0xe6, 0x3d, 0xf4, 0x0c, 0x2b, 0xc9}
        };
        constexpr IID kIidPolicyConfig = {0xf8679f50, 0x850a, 0x41cf, {0x9c, 0x72, 0x43, 0x0f, 0x29, 0x02, 0x90, 0xc8}};

        enum ERoleShim { eConsoleRole = 0, eMultimediaRole = 1, eCommunicationsRole = 2 };

        interface IPolicyConfigShim : public IUnknown
        {
            virtual HRESULT STDMETHODCALLTYPE GetMixFormat(PCWSTR, void**) = 0;
            virtual HRESULT STDMETHODCALLTYPE GetDeviceFormat(PCWSTR, INT, void**) = 0;
            virtual HRESULT STDMETHODCALLTYPE ResetDeviceFormat(PCWSTR) = 0;
            virtual HRESULT STDMETHODCALLTYPE SetDeviceFormat(PCWSTR, void*, void*) = 0;
            virtual HRESULT STDMETHODCALLTYPE GetProcessingPeriod(PCWSTR, INT, PINT64, PINT64) = 0;
            virtual HRESULT STDMETHODCALLTYPE SetProcessingPeriod(PCWSTR, PINT64) = 0;
            virtual HRESULT STDMETHODCALLTYPE GetShareMode(PCWSTR, void*) = 0;
            virtual HRESULT STDMETHODCALLTYPE SetShareMode(PCWSTR, void*) = 0;
            virtual HRESULT STDMETHODCALLTYPE GetPropertyValue(PCWSTR, const PROPERTYKEY&, PROPVARIANT*) = 0;
            virtual HRESULT STDMETHODCALLTYPE SetPropertyValue(PCWSTR, const PROPERTYKEY&, PROPVARIANT*) = 0;
            virtual HRESULT STDMETHODCALLTYPE SetDefaultEndpoint(PCWSTR wszDeviceId, ERoleShim role) = 0;
            virtual HRESULT STDMETHODCALLTYPE SetEndpointVisibility(PCWSTR, INT) = 0;
        };

        constexpr ULONG kIoctlPluginHardwareOnce = CTL_CODE(FILE_DEVICE_UNKNOWN, 0x806, METHOD_BUFFERED,
                                                            FILE_READ_DATA | FILE_WRITE_DATA);
        constexpr ULONG kIoctlPlugoutHardware = CTL_CODE(FILE_DEVICE_UNKNOWN, 0x801, METHOD_BUFFERED,
                                                         FILE_READ_DATA | FILE_WRITE_DATA);

#pragma pack(push, 8)
        struct UsbipVhciLocation
        {
            char busid[32];
            char service[32];
            char host[1025];
            char _padHost[3]; // usbip2_ude.sys expects serial at offset 0x450 (4-byte aligned after host[1025])
        };

        struct UsbipVhciDeviceConfig
        {
            UsbipVhciLocation location;
            char serial[16];
            uint8_t wsk_events;
            uint8_t _padTail[3]; // total ioctl_usbip_vhci_plugin_hardware size must be 0x464 (1124 bytes)
        };

        struct UsbipIoctlPluginHardware
        {
            ULONG size;
            int port;
            ULONG location_hash;
            UsbipVhciDeviceConfig config;
        };

        struct UsbipIoctlPlugoutHardware
        {
            ULONG size;
            int port;
        };
#pragma pack(pop)

        static_assert(offsetof(UsbipIoctlPluginHardware, config) == 0x0C,
                      "usbip2_ude.sys expects config at offset 0x0C");
        static_assert(offsetof(UsbipIoctlPluginHardware, config) + offsetof(UsbipVhciDeviceConfig, location) +
                      offsetof(UsbipVhciLocation, busid) == 0x0C,
                      "usbip2_ude.sys expects busid at offset 0x0C");
        static_assert(offsetof(UsbipIoctlPluginHardware, config) + offsetof(UsbipVhciDeviceConfig, location) +
                      offsetof(UsbipVhciLocation, service) == 0x2C,
                      "usbip2_ude.sys expects service at offset 0x2C");
        static_assert(offsetof(UsbipIoctlPluginHardware, config) + offsetof(UsbipVhciDeviceConfig, location) +
                      offsetof(UsbipVhciLocation, host) == 0x4C,
                      "usbip2_ude.sys expects host at offset 0x4C");
        static_assert(offsetof(UsbipIoctlPluginHardware, config) + offsetof(UsbipVhciDeviceConfig, serial) == 0x450,
                      "usbip2_ude.sys expects serial at offset 0x450");
        static_assert(offsetof(UsbipIoctlPluginHardware, config) + offsetof(UsbipVhciDeviceConfig, wsk_events) == 0x460,
                      "usbip2_ude.sys expects wsk_events at offset 0x460");
        static_assert(sizeof(UsbipIoctlPluginHardware) == 0x464,
                      "usbip2_ude.sys requires ioctl_usbip_vhci_plugin_hardware == 0x464 (1124) bytes");
        static_assert(sizeof(UsbipIoctlPlugoutHardware) == 8,
                      "usbip2_ude.sys requires ioctl_usbip_vhci_plugout_hardware == 8 bytes");

        constexpr uint16_t kUsbipVersion = 0x0111;
        constexpr uint16_t kOpReqDevlist = 0x8005;
        constexpr uint16_t kOpRepDevlist = 0x0005;
        constexpr uint16_t kOpReqImport = 0x8003;
        constexpr uint16_t kOpRepImport = 0x0003;

        constexpr uint32_t kCmdSubmit = 1;
        constexpr uint32_t kCmdUnlink = 2;
        constexpr uint32_t kRetSubmit = 3;
        constexpr uint32_t kRetUnlink = 4;

        constexpr uint32_t kDirOut = 0;
        constexpr uint32_t kDirIn = 1;

        constexpr uint32_t kUsbSpeedLow = 1;
        constexpr uint32_t kUsbSpeedFull = 2;

#pragma pack(push, 1)
        struct UsbipOpCommon
        {
            uint16_t version;
            uint16_t code;
            uint32_t status;
        };

        struct UsbipUsbDeviceWire
        {
            char path[256];
            char busid[32];
            uint32_t busnum;
            uint32_t devnum;
            uint32_t speed;
            uint16_t idVendor;
            uint16_t idProduct;
            uint16_t bcdDevice;
            uint8_t bDeviceClass;
            uint8_t bDeviceSubClass;
            uint8_t bDeviceProtocol;
            uint8_t bConfigurationValue;
            uint8_t bNumConfigurations;
            uint8_t bNumInterfaces;
        };

        struct UsbipInterfaceWire
        {
            uint8_t bInterfaceClass;
            uint8_t bInterfaceSubClass;
            uint8_t bInterfaceProtocol;
            uint8_t padding;
        };

        struct UsbipHeaderWire
        {
            uint32_t command;
            uint32_t seqnum;
            uint32_t devid;
            uint32_t direction;
            uint32_t ep;

            union
            {
                struct
                {
                    uint32_t transfer_flags;
                    int32_t transfer_buffer_length;
                    int32_t start_frame;
                    int32_t number_of_packets;
                    int32_t interval;
                    uint8_t setup[8];
                } cmd_submit;

                struct
                {
                    int32_t status;
                    int32_t actual_length;
                    int32_t start_frame;
                    int32_t number_of_packets;
                    int32_t error_count;
                } ret_submit;

                struct
                {
                    uint32_t unlink_seqnum;
                    uint8_t pad[24];
                } cmd_unlink;

                struct
                {
                    int32_t status;
                    uint8_t pad[24];
                } ret_unlink;
            };
        };

        struct UsbipIsoPacketWire
        {
            uint32_t offset;
            uint32_t length;
            uint32_t actual_length;
            uint32_t status;
        };
#pragma pack(pop)

        inline uint16_t Swap16(uint16_t v) { return _byteswap_ushort(v); }
        inline uint32_t Swap32(uint32_t v) { return _byteswap_ulong(v); }

        bool RecvExact(SOCKET s, void* buf, size_t len)
        {
            auto* p = static_cast<char*>(buf);
            size_t got = 0;
            while (got < len)
            {
                int r = recv(s, p + got, static_cast<int>(len - got), 0);
                if (r <= 0) return false;
                got += static_cast<size_t>(r);
            }
            return true;
        }

        bool SendExact(SOCKET s, const void* buf, size_t len)
        {
            const auto* p = static_cast<const char*>(buf);
            size_t sent = 0;
            while (sent < len)
            {
                int r = send(s, p + sent, static_cast<int>(len - sent), 0);
                if (r <= 0) return false;
                sent += static_cast<size_t>(r);
            }
            return true;
        }

        std::vector<uint8_t> MakeUsbStringDesc(const std::u16string& text)
        {
            std::vector<uint8_t> out;
            size_t byteLen = 2 + text.size() * 2;
            if (byteLen > 254) byteLen = 254;
            out.resize(byteLen);
            out[0] = static_cast<uint8_t>(byteLen);
            out[1] = 0x03;
            size_t chars = (byteLen - 2) / 2;
            for (size_t i = 0; i < chars; ++i)
            {
                uint16_t ch = static_cast<uint16_t>(text[i]);
                out[2 + i * 2] = static_cast<uint8_t>(ch & 0xFF);
                out[3 + i * 2] = static_cast<uint8_t>((ch >> 8) & 0xFF);
            }
            return out;
        }

        void EnsureWinsockInitialized()
        {
            static std::once_flag s_WsaOnce;
            std::call_once(s_WsaOnce, []()
            {
                WSADATA wsa{};
                const int rc = WSAStartup(MAKEWORD(2, 2), &wsa);
                if (rc != 0)
                {
                    OSM_LOG_ERROR("UsbIpVirtualDevices: WSAStartup failed (err=%d)", rc);
                }
            });
        }

        HANDLE OpenVhciHandle()
        {
            ULONG cch = 0;
            GUID guid = kGuidDevInterfaceUsbIpVhci;
            if (CM_Get_Device_Interface_List_Size(&cch, &guid, nullptr, CM_GET_DEVICE_INTERFACE_LIST_PRESENT) !=
                CR_SUCCESS || cch <= 1)
            {
                return INVALID_HANDLE_VALUE;
            }
            std::wstring multi(cch, L'\0');
            if (CM_Get_Device_Interface_List(&guid, nullptr, multi.data(), cch, CM_GET_DEVICE_INTERFACE_LIST_PRESENT) !=
                CR_SUCCESS || multi[0] == L'\0')
            {
                return INVALID_HANDLE_VALUE;
            }
            return CreateFileW(multi.c_str(), GENERIC_READ | GENERIC_WRITE, FILE_SHARE_READ | FILE_SHARE_WRITE,
                               nullptr, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, nullptr);
        }

        class PcmRingBuffer
        {
        public:
            explicit PcmRingBuffer(size_t capacityBytes) : m_Buf(capacityBytes, 0)
            {
            }

            void Reset()
            {
                std::lock_guard<std::mutex> lock(m_Mutex);
                m_Head = m_Tail = m_Count = 0;
                m_Primed = false;
                m_EmptyStreak = 0;
                m_NeedFadeIn = true;
                m_LastL = 0;
                m_LastR = 0;
            }

            size_t AvailableBytes()
            {
                std::lock_guard<std::mutex> lock(m_Mutex);
                return m_Count;
            }

            // Smooth jitter-cushion write for virtual mic: cap backlog to prevent growing latency
            void WriteCapped(const uint8_t* data, size_t len, size_t maxBacklogBytes)
            {
                if (!data || len == 0 || m_Buf.empty()) return;
                std::lock_guard<std::mutex> lock(m_Mutex);
                const size_t limit = std::min(m_Buf.size(), std::max(len, maxBacklogBytes));
                if (len >= limit)
                {
                    data += (len - limit);
                    len = limit;
                    m_Head = m_Tail = m_Count = 0;
                }
                if (m_Count + len > limit)
                {
                    size_t drop = (m_Count + len) - limit;
                    drop &= ~size_t(3); // keep 4-byte stereo 16-bit frame alignment
                    if (drop > m_Count) drop = m_Count;
                    m_Tail = (m_Tail + drop) % m_Buf.size();
                    m_Count -= drop;
                }
                size_t first = std::min(len, m_Buf.size() - m_Head);
                memcpy(m_Buf.data() + m_Head, data, first);
                if (len > first)
                {
                    memcpy(m_Buf.data(), data + first, len - first);
                }
                m_Head = (m_Head + len) % m_Buf.size();
                m_Count += len;
            }

            // Jitter-buffered read for virtual mic: waits for primeBytes (40ms = 2 Opus frames) before
            // starting playback so WAN packet jitter never causes hard-zero clicks; applies 5ms linear
            // fade-out on underrun and 5ms fade-in on recovery so ASR/voice input never sees harsh pops.
            size_t ReadPrimed(uint8_t* outData, size_t len, size_t primeBytes)
            {
                if (!outData || len == 0) return 0;
                std::lock_guard<std::mutex> lock(m_Mutex);
                auto applyFade = [](uint8_t* pcmBytes, size_t byteLen, bool fadeIn)
                {
                    const size_t totalFrames = byteLen / 4; // 48kHz 16-bit stereo = 4 bytes/frame
                    if (totalFrames < 4) return;
                    constexpr size_t kMaxFadeFrames = 240; // 5ms @ 48kHz
                    const size_t n = std::min(totalFrames, kMaxFadeFrames);
                    auto* s = reinterpret_cast<int16_t*>(pcmBytes);
                    const size_t startFrame = fadeIn ? 0 : (totalFrames - n);
                    for (size_t i = 0; i < n; ++i)
                    {
                        const float g = fadeIn
                            ? (static_cast<float>(i + 1) / static_cast<float>(n))
                            : (static_cast<float>(n - 1 - i) / static_cast<float>(n));
                        const size_t idx = (startFrame + i) * 2;
                        s[idx] = static_cast<int16_t>(static_cast<float>(s[idx]) * g);
                        s[idx + 1] = static_cast<int16_t>(static_cast<float>(s[idx + 1]) * g);
                    }
                };

                if (!m_Primed)
                {
                    if (m_Count < primeBytes)
                    {
                        memset(outData, 0, len);
                        m_LastL = 0;
                        m_LastR = 0;
                        return 0;
                    }
                    m_Primed = true;
                    m_EmptyStreak = 0;
                    m_NeedFadeIn = true;
                }
                if (m_Count < len)
                {
                    size_t toRead = m_Count & ~size_t(3); // preserve 4-byte stereo 16-bit frame alignment
                    if (toRead > 0)
                    {
                        size_t first = std::min(toRead, m_Buf.size() - m_Tail);
                        memcpy(outData, m_Buf.data() + m_Tail, first);
                        if (toRead > first) memcpy(outData + first, m_Buf.data(), toRead - first);
                        m_Tail = (m_Tail + toRead) % m_Buf.size();
                        m_Count -= toRead;
                        if (m_NeedFadeIn)
                        {
                            applyFade(outData, toRead, true);
                            m_NeedFadeIn = false;
                        }
                        applyFade(outData, toRead, false);
                        m_LastL = 0;
                        m_LastR = 0;
                        m_EmptyStreak = 0;
                    }
                    else
                    {
                        m_EmptyStreak++;
                    }
                    m_NeedFadeIn = true;
                    memset(outData + toRead, 0, len - toRead);
                    if (toRead == 0 && (m_LastL != 0 || m_LastR != 0) && len >= 4)
                    {
                        // Smoothly decay previous URB's boundary sample to zero over ~2ms so an underrun
                        // right after an exact-multiple URB never creates a hard step click.
                        const size_t totalFrames = len / 4;
                        const size_t decayFrames = std::min<size_t>(totalFrames, 96);
                        auto* s = reinterpret_cast<int16_t*>(outData);
                        for (size_t i = 0; i < decayFrames; ++i)
                        {
                            const float g = static_cast<float>(decayFrames - 1 - i) / static_cast<float>(decayFrames);
                            s[i * 2] = static_cast<int16_t>(static_cast<float>(m_LastL) * g);
                            s[i * 2 + 1] = static_cast<int16_t>(static_cast<float>(m_LastR) * g);
                        }
                        m_LastL = 0;
                        m_LastR = 0;
                    }
                    if (m_EmptyStreak >= 6)
                    {
                        m_Primed = false;
                    }
                    return toRead;
                }
                m_EmptyStreak = 0;
                size_t first = std::min(len, m_Buf.size() - m_Tail);
                memcpy(outData, m_Buf.data() + m_Tail, first);
                if (len > first) memcpy(outData + first, m_Buf.data(), len - first);
                m_Tail = (m_Tail + len) % m_Buf.size();
                m_Count -= len;
                if (m_NeedFadeIn)
                {
                    applyFade(outData, len, true);
                    m_NeedFadeIn = false;
                }
                if (len >= 4)
                {
                    const auto* s = reinterpret_cast<const int16_t*>(outData);
                    const size_t lastFrame = (len / 4) - 1;
                    m_LastL = s[lastFrame * 2];
                    m_LastR = s[lastFrame * 2 + 1];
                }
                return len;
            }

            void Write(const uint8_t* data, size_t len)
            {
                if (!data || len == 0 || m_Buf.empty()) return;
                std::lock_guard<std::mutex> lock(m_Mutex);
                if (len >= m_Buf.size())
                {
                    data += (len - m_Buf.size());
                    len = m_Buf.size();
                    m_Head = m_Tail = m_Count = 0;
                }
                size_t freeSpace = m_Buf.size() - m_Count;
                if (len > freeSpace)
                {
                    size_t drop = len - freeSpace;
                    m_Tail = (m_Tail + drop) % m_Buf.size();
                    m_Count -= drop;
                }
                size_t first = std::min(len, m_Buf.size() - m_Head);
                memcpy(m_Buf.data() + m_Head, data, first);
                if (len > first)
                {
                    memcpy(m_Buf.data(), data + first, len - first);
                }
                m_Head = (m_Head + len) % m_Buf.size();
                m_Count += len;
            }

            size_t Read(uint8_t* outData, size_t len, bool fillSilenceIfEmpty)
            {
                if (!outData || len == 0) return 0;
                std::lock_guard<std::mutex> lock(m_Mutex);
                size_t toRead = std::min(len, m_Count);
                if (toRead > 0)
                {
                    size_t first = std::min(toRead, m_Buf.size() - m_Tail);
                    memcpy(outData, m_Buf.data() + m_Tail, first);
                    if (toRead > first)
                    {
                        memcpy(outData + first, m_Buf.data(), toRead - first);
                    }
                    m_Tail = (m_Tail + toRead) % m_Buf.size();
                    m_Count -= toRead;
                }
                if (toRead < len && fillSilenceIfEmpty)
                {
                    memset(outData + toRead, 0, len - toRead);
                }
                return toRead;
            }

        private:
            std::mutex m_Mutex;
            std::vector<uint8_t> m_Buf;
            size_t m_Head = 0;
            size_t m_Tail = 0;
            size_t m_Count = 0;
            bool m_Primed = false;
            int m_EmptyStreak = 0;
            bool m_NeedFadeIn = true;
            int16_t m_LastL = 0;
            int16_t m_LastR = 0;
        };
    }

    class UsbIpVirtualDevices::VirtualDeviceBase
    {
    public:
        virtual ~VirtualDeviceBase() = default;
        virtual const char* BusId() const = 0;
        virtual uint32_t DevNum() const = 0;
        virtual uint32_t Speed() const = 0;
        virtual uint16_t Vid() const = 0;
        virtual uint16_t Pid() const = 0;
        virtual uint16_t BcdDevice() const { return 0x0100; }
        virtual uint8_t NumInterfaces() const = 0;
        virtual UsbipInterfaceWire GetInterfaceSummary(uint8_t idx) const = 0;
        virtual void ServeConnection(SOCKET sock, std::atomic<bool>& serverStop) = 0;

        void FillWireDevice(UsbipUsbDeviceWire& u) const
        {
            memset(&u, 0, sizeof(u));
            snprintf(u.path, sizeof(u.path), "/sys/devices/platform/osmium/%s", BusId());
            snprintf(u.busid, sizeof(u.busid), "%s", BusId());
            u.busnum = Swap32(1);
            u.devnum = Swap32(DevNum());
            u.speed = Swap32(Speed());
            u.idVendor = Swap16(Vid());
            u.idProduct = Swap16(Pid());
            u.bcdDevice = Swap16(BcdDevice());
            u.bDeviceClass = 0;
            u.bDeviceSubClass = 0;
            u.bDeviceProtocol = 0;
            u.bConfigurationValue = 1;
            u.bNumConfigurations = 1;
            u.bNumInterfaces = NumInterfaces();
        }
    };

    class UsbIpVirtualDevices::HidMouseDevice final : public VirtualDeviceBase
    {
    public:
        HidMouseDevice()
        {
            // Dual Top-Level Collection HID Mouse (mirroring UU Remote's Col02 + Col03):
            //   Report ID 1 (8 bytes): Relative gaming mouse (5 buttons + 16-bit Rel X/Y + Wheel + AC Pan)
            //   Report ID 2 (6 bytes): Absolute hardware mouse (5 buttons always 0 + 16-bit Abs X/Y 0..32767)
            // Keeping all button edges on Report ID 1 guarantees zero cross-collection stuck buttons while
            // letting primary-display taps/drags move the kernel cursor with hDevice != NULL & no LLMHF_INJECTED.
            m_HidReportDesc = {
                // --- Collection 1: Report ID 1 = Relative Mouse (8 bytes) ---
                0x05, 0x01,       // Usage Page (Generic Desktop)
                0x09, 0x02,       // Usage (Mouse)
                0xA1, 0x01,       // Collection (Application)
                0x85, 0x01,       //   Report ID (1)
                0x09, 0x01,       //   Usage (Pointer)
                0xA1, 0x00,       //   Collection (Physical)
                0x05, 0x09,       //     Usage Page (Button)
                0x19, 0x01,       //     Usage Minimum (1)
                0x29, 0x05,       //     Usage Maximum (5)
                0x15, 0x00,       //     Logical Minimum (0)
                0x25, 0x01,       //     Logical Maximum (1)
                0x95, 0x05,       //     Report Count (5)
                0x75, 0x01,       //     Report Size (1)
                0x81, 0x02,       //     Input (Data, Var, Abs)
                0x95, 0x01,       //     Report Count (1)
                0x75, 0x03,       //     Report Size (3)
                0x81, 0x03,       //     Input (Const, Var, Abs)
                0x05, 0x01,       //     Usage Page (Generic Desktop)
                0x09, 0x30,       //     Usage (X)
                0x09, 0x31,       //     Usage (Y)
                0x16, 0x01, 0x80, //     Logical Minimum (-32767)
                0x26, 0xFF, 0x7F, //     Logical Maximum (32767)
                0x75, 0x10,       //     Report Size (16)
                0x95, 0x02,       //     Report Count (2)
                0x81, 0x06,       //     Input (Data, Var, Rel)
                0x09, 0x38,       //     Usage (Wheel)
                0x15, 0x81,       //     Logical Minimum (-127)
                0x25, 0x7F,       //     Logical Maximum (127)
                0x75, 0x08,       //     Report Size (8)
                0x95, 0x01,       //     Report Count (1)
                0x81, 0x06,       //     Input (Data, Var, Rel)
                0x05, 0x0C,       //     Usage Page (Consumer)
                0x0A, 0x38, 0x02, //     Usage (AC Pan)
                0x15, 0x81,       //     Logical Minimum (-127)
                0x25, 0x7F,       //     Logical Maximum (127)
                0x75, 0x08,       //     Report Size (8)
                0x95, 0x01,       //     Report Count (1)
                0x81, 0x06,       //     Input (Data, Var, Rel)
                0xC0,             //   End Collection (Physical)
                0xC0,             // End Collection (Application)

                // --- Collection 2: Report ID 2 = Absolute Mouse (6 bytes) ---
                0x05, 0x01,       // Usage Page (Generic Desktop)
                0x09, 0x02,       // Usage (Mouse)
                0xA1, 0x01,       // Collection (Application)
                0x85, 0x02,       //   Report ID (2)
                0x09, 0x01,       //   Usage (Pointer)
                0xA1, 0x00,       //   Collection (Physical)
                0x05, 0x09,       //     Usage Page (Button)
                0x19, 0x01,       //     Usage Minimum (1)
                0x29, 0x05,       //     Usage Maximum (5)
                0x15, 0x00,       //     Logical Minimum (0)
                0x25, 0x01,       //     Logical Maximum (1)
                0x95, 0x05,       //     Report Count (5)
                0x75, 0x01,       //     Report Size (1)
                0x81, 0x02,       //     Input (Data, Var, Abs)
                0x95, 0x01,       //     Report Count (1)
                0x75, 0x03,       //     Report Size (3)
                0x81, 0x03,       //     Input (Const, Var, Abs)
                0x05, 0x01,       //     Usage Page (Generic Desktop)
                0x09, 0x30,       //     Usage (X)
                0x09, 0x31,       //     Usage (Y)
                0x15, 0x00,       //     Logical Minimum (0)
                0x26, 0xFF, 0x7F, //     Logical Maximum (32767)
                0x35, 0x00,       //     Physical Minimum (0)
                0x46, 0xFF, 0x7F, //     Physical Maximum (32767)
                0x75, 0x10,       //     Report Size (16)
                0x95, 0x02,       //     Report Count (2)
                0x81, 0x02,       //     Input (Data, Var, Abs)
                0xC0,             //   End Collection (Physical)
                0xC0              // End Collection (Application)
            };

            const uint16_t hidLen = static_cast<uint16_t>(m_HidReportDesc.size());
            m_DeviceDesc = {
                18, 0x01, 0x00, 0x02,
                0x00, 0x00, 0x00, 64,
                0xED, 0xFE, 0x01, 0x10,
                0x00, 0x02, 1, 2, 3, 1
            };

            m_ConfigDesc = {
                9, 0x02, 34, 0, 1, 1, 0, 0xA0, 50,
                9, 0x04, 0, 0, 1, 0x03, 0x00, 0x00, 0,
                9, 0x21, 0x11, 0x01, 0x00, 1, 0x22,
                static_cast<uint8_t>(hidLen & 0xFF), static_cast<uint8_t>((hidLen >> 8) & 0xFF),
                7, 0x05, 0x81, 0x03, 16, 0, 1
            };

            m_Str0 = {4, 0x03, 0x09, 0x04};
            m_Str1 = MakeUsbStringDesc(u"Osmium Virtual Hardware");
            m_Str2 = MakeUsbStringDesc(u"Osmium Virtual HID Mouse");
            m_Str3 = MakeUsbStringDesc(u"OSMMOUSE002");
        }

        const char* BusId() const override { return "1-1"; }
        uint32_t DevNum() const override { return 1; }
        uint32_t Speed() const override { return kUsbSpeedFull; }
        uint16_t Vid() const override { return 0xFEED; }
        uint16_t Pid() const override { return 0x1001; }
        uint16_t BcdDevice() const override { return 0x0200; }
        uint8_t NumInterfaces() const override { return 1; }

        UsbipInterfaceWire GetInterfaceSummary(uint8_t) const override
        {
            return {0x03, 0x00, 0x00, 0};
        }

        void EnqueueReport(const VirtualMouseReport& rpt)
        {
            std::lock_guard<std::mutex> lock(m_QueueMutex);
            // Always coalesce consecutive pure-relative movement reports (identical button state,
            // zero wheel) directly into the queued tail report so 3D camera latency stays <= 1
            // USB poll interval (~1 ms) with 100% angle preservation and strict button/wheel order.
            if (!m_Reports.empty())
            {
                auto& back = m_Reports.back();
                if (rpt.reportId == 1 && back.reportId == 1 &&
                    rpt.wheel == 0 && rpt.hwheel == 0 && (rpt.dx != 0 || rpt.dy != 0) &&
                    back.wheel == 0 && back.hwheel == 0 && back.buttons == rpt.buttons &&
                    (back.dx != 0 || back.dy != 0))
                {
                    back.dx = static_cast<int16_t>(std::clamp<int32_t>(
                        static_cast<int32_t>(back.dx) + static_cast<int32_t>(rpt.dx), -32767, 32767));
                    back.dy = static_cast<int16_t>(std::clamp<int32_t>(
                        static_cast<int32_t>(back.dy) + static_cast<int32_t>(rpt.dy), -32767, 32767));
                    m_QueueCv.notify_all();
                    return;
                }
                if (rpt.reportId == 2 && back.reportId == 2)
                {
                    back = rpt;
                    m_QueueCv.notify_all();
                    return;
                }
            }
            if (m_Reports.size() >= 192)
            {
                auto it = m_Reports.begin();
                while (it != m_Reports.end() && m_Reports.size() >= 192)
                {
                    auto next = std::next(it);
                    if (next == m_Reports.end()) break;
                    if (it->reportId == 1 && next->reportId == 1 &&
                        it->wheel == 0 && it->hwheel == 0 && (it->dx != 0 || it->dy != 0) &&
                        next->buttons == it->buttons && next->wheel == 0 && next->hwheel == 0)
                    {
                        next->dx = static_cast<int16_t>(std::clamp<int32_t>(
                            static_cast<int32_t>(next->dx) + static_cast<int32_t>(it->dx), -32767, 32767));
                        next->dy = static_cast<int16_t>(std::clamp<int32_t>(
                            static_cast<int32_t>(next->dy) + static_cast<int32_t>(it->dy), -32767, 32767));
                        it = m_Reports.erase(it);
                        continue;
                    }
                    if (it->reportId == 2 && next->reportId == 2)
                    {
                        it = m_Reports.erase(it);
                        continue;
                    }
                    ++it;
                }
                while (m_Reports.size() >= 256)
                {
                    // Prefer evicting pure motion reports over button-transition reports so a mouse-up is never lost.
                    auto evictIt = m_Reports.end();
                    for (auto candidate = m_Reports.begin(); candidate != m_Reports.end(); ++candidate)
                    {
                        if (candidate->reportId == 2 ||
                            (candidate->reportId == 1 && candidate->wheel == 0 && candidate->hwheel == 0 &&
                             (candidate->dx != 0 || candidate->dy != 0)))
                        {
                            evictIt = candidate;
                            break;
                        }
                    }
                    if (evictIt != m_Reports.end()) m_Reports.erase(evictIt);
                    else m_Reports.pop_front();
                }
            }
            const bool wasEmpty = m_Reports.empty();
            m_Reports.push_back(rpt);
            if (wasEmpty && m_OldestReportMs &&
                (!m_PendingUrbs || m_PendingUrbs->load(std::memory_order_relaxed) == 0))
            {
                uint64_t expected = 0;
                m_OldestReportMs->compare_exchange_strong(expected, NowMillis(), std::memory_order_relaxed);
            }
            m_QueueCv.notify_all();
        }

        void ClearQueuedReports()
        {
            std::lock_guard<std::mutex> lock(m_QueueMutex);
            m_Reports.clear();
            if (m_OldestReportMs) m_OldestReportMs->store(0, std::memory_order_relaxed);
            if (m_ButtonsState) m_ButtonsState->store(0, std::memory_order_relaxed);
        }

        void SetHealthTrackers(std::atomic<bool>* readyFlag,
                               std::atomic<uint32_t>* pendingUrbs,
                               std::atomic<uint64_t>* oldestReportMs,
                               std::atomic<uint8_t>* buttonsState = nullptr)
        {
            m_ReadyFlag = readyFlag;
            m_PendingUrbs = pendingUrbs;
            m_OldestReportMs = oldestReportMs;
            m_ButtonsState = buttonsState;
        }

        void ServeConnection(SOCKET sock, std::atomic<bool>& serverStop) override
        {
            if (m_ReadyFlag) m_ReadyFlag->store(false);
            if (m_PendingUrbs) m_PendingUrbs->store(0, std::memory_order_relaxed);
            ClearQueuedReports();
            std::mutex writeMutex;
            std::atomic<bool> connStop{false};
            std::mutex pendingMutex;
            std::deque<UsbipHeaderWire> pendingIntIn;

            auto sendReply = [&](const UsbipHeaderWire& req, int32_t status, const uint8_t* payload,
                                 uint32_t payloadLen) -> bool
            {
                UsbipHeaderWire rep{};
                rep.command = Swap32(kRetSubmit);
                rep.seqnum = Swap32(req.seqnum);
                rep.devid = Swap32(req.devid);
                rep.direction = Swap32(req.direction);
                rep.ep = Swap32(req.ep);
                rep.ret_submit.status = Swap32(static_cast<uint32_t>(status));
                rep.ret_submit.actual_length = Swap32(payloadLen);
                rep.ret_submit.start_frame = Swap32(0);
                rep.ret_submit.number_of_packets = Swap32(0xFFFFFFFFU);
                rep.ret_submit.error_count = Swap32(0);

                std::lock_guard<std::mutex> wl(writeMutex);
                if (payloadLen > 0 && payload && payloadLen <= 64)
                {
                    uint8_t combined[sizeof(UsbipHeaderWire) + 64];
                    memcpy(combined, &rep, sizeof(rep));
                    memcpy(combined + sizeof(rep), payload, payloadLen);
                    return SendExact(sock, combined, sizeof(rep) + payloadLen);
                }
                if (!SendExact(sock, &rep, sizeof(rep))) return false;
                if (payloadLen > 0 && payload && !SendExact(sock, payload, payloadLen)) return false;
                return true;
            };

            std::thread intWorker([&]()
            {
                while (!serverStop.load() && !connStop.load())
                {
                    VirtualMouseReport rpt{};
                    UsbipHeaderWire req{};
                    bool haveBoth = false;
                    {
                        std::unique_lock<std::mutex> ql(m_QueueMutex);
                        m_QueueCv.wait_for(ql, std::chrono::milliseconds(20), [&]()
                        {
                            std::lock_guard<std::mutex> pl(pendingMutex);
                            return serverStop.load() || connStop.load() || (!m_Reports.empty() && !pendingIntIn.
                                empty());
                        });
                        if (serverStop.load() || connStop.load()) break;
                        std::lock_guard<std::mutex> pl(pendingMutex);
                        if (!m_Reports.empty() && !pendingIntIn.empty())
                        {
                            rpt = m_Reports.front();
                            m_Reports.pop_front();
                            req = pendingIntIn.front();
                            pendingIntIn.pop_front();
                            if (m_PendingUrbs)
                            {
                                m_PendingUrbs->store(static_cast<uint32_t>(pendingIntIn.size()),
                                                     std::memory_order_relaxed);
                            }
                            if (m_OldestReportMs)
                            {
                                m_OldestReportMs->store(m_Reports.empty() ? 0ULL : NowMillis(),
                                                        std::memory_order_relaxed);
                            }
                            haveBoth = true;
                        }
                    }
                    if (haveBoth)
                    {
                        uint8_t wireRpt[8]{};
                        uint32_t wireLen = 0;
                        if (rpt.reportId == 2)
                        {
                            wireRpt[0] = 2;
                            wireRpt[1] = 0; // Keep all button transitions strictly on Collection 1 (Report ID 1)
                            memcpy(wireRpt + 2, &rpt.absX, 2);
                            memcpy(wireRpt + 4, &rpt.absY, 2);
                            wireLen = 6;
                        }
                        else
                        {
                            wireRpt[0] = 1;
                            wireRpt[1] = rpt.buttons;
                            memcpy(wireRpt + 2, &rpt.dx, 2);
                            memcpy(wireRpt + 4, &rpt.dy, 2);
                            wireRpt[6] = static_cast<uint8_t>(rpt.wheel);
                            wireRpt[7] = static_cast<uint8_t>(rpt.hwheel);
                            wireLen = 8;
                        }
                        uint32_t len = std::min<uint32_t>(wireLen,
                                                          static_cast<uint32_t>(std::max(
                                                              0, req.cmd_submit.transfer_buffer_length)));
                        if (!sendReply(req, 0, wireRpt, len))
                        {
                            connStop.store(true);
                            break;
                        }
                    }
                }
            });

            while (!serverStop.load() && !connStop.load())
            {
                UsbipHeaderWire hdr{};
                if (!RecvExact(sock, &hdr, sizeof(hdr))) break;

                hdr.command = Swap32(hdr.command);
                hdr.seqnum = Swap32(hdr.seqnum);
                hdr.devid = Swap32(hdr.devid);
                hdr.direction = Swap32(hdr.direction);
                hdr.ep = Swap32(hdr.ep);

                if (hdr.command == kCmdSubmit)
                {
                    hdr.cmd_submit.transfer_flags = Swap32(hdr.cmd_submit.transfer_flags);
                    hdr.cmd_submit.transfer_buffer_length = static_cast<int32_t>(Swap32(
                        static_cast<uint32_t>(hdr.cmd_submit.transfer_buffer_length)));
                    hdr.cmd_submit.start_frame = static_cast<int32_t>(Swap32(
                        static_cast<uint32_t>(hdr.cmd_submit.start_frame)));
                    hdr.cmd_submit.number_of_packets = static_cast<int32_t>(Swap32(
                        static_cast<uint32_t>(hdr.cmd_submit.number_of_packets)));
                    hdr.cmd_submit.interval = static_cast<int32_t>(Swap32(
                        static_cast<uint32_t>(hdr.cmd_submit.interval)));

                    std::vector<uint8_t> outPayload;
                    if (hdr.direction == kDirOut && hdr.cmd_submit.transfer_buffer_length > 0)
                    {
                        outPayload.resize(static_cast<size_t>(hdr.cmd_submit.transfer_buffer_length));
                        if (!RecvExact(sock, outPayload.data(), outPayload.size())) break;
                    }

                    if (hdr.ep == 0)
                    {
                        const uint8_t reqType = hdr.cmd_submit.setup[0];
                        const uint8_t req = hdr.cmd_submit.setup[1];
                        const uint16_t wValue = static_cast<uint16_t>(hdr.cmd_submit.setup[2] | (hdr.cmd_submit.setup[3]
                            << 8));
                        const uint16_t wLength = static_cast<uint16_t>(hdr.cmd_submit.setup[6] | (hdr.cmd_submit.setup[
                            7] << 8));

                        std::vector<uint8_t> resp;
                        int32_t status = 0;

                        if ((reqType & 0x60) == 0x00 && req == 0x06)
                        {
                            uint8_t descType = static_cast<uint8_t>(wValue >> 8);
                            uint8_t descIdx = static_cast<uint8_t>(wValue & 0xFF);
                            if (descType == 0x01) resp = m_DeviceDesc;
                            else if (descType == 0x02) resp = m_ConfigDesc;
                            else if (descType == 0x03)
                            {
                                if (descIdx == 0) resp = m_Str0;
                                else if (descIdx == 1) resp = m_Str1;
                                else if (descIdx == 2) resp = m_Str2;
                                else if (descIdx == 3) resp = m_Str3;
                                else status = -32;
                            }
                            else if (descType == 0x22) resp = m_HidReportDesc;
                            else if (descType == 0x21 && m_ConfigDesc.size() >= 27)
                            {
                                resp.assign(m_ConfigDesc.begin() + 18, m_ConfigDesc.begin() + 27);
                            }
                            else
                            {
                                status = -32;
                            }
                        }
                        else if (reqType == 0x80 && req == 0x08)
                        {
                            resp = {1};
                        }
                        else if (reqType == 0x80 && req == 0x00)
                        {
                            resp = {0, 0};
                        }
                        else if (reqType == 0x81 && req == 0x0A)
                        {
                            resp = {0};
                        }
                        else if (reqType == 0xA1 && req == 0x01)
                        {
                            const uint8_t reportId = static_cast<uint8_t>(wValue & 0xFF);
                            if (reportId == 2)
                            {
                                resp = {2, 0, 0, 0, 0, 0};
                            }
                            else
                            {
                                resp = {1, 0, 0, 0, 0, 0, 0, 0};
                            }
                        }
                        else if (reqType == 0xA1 && req == 0x02)
                        {
                            resp = {0}; // GET_IDLE
                        }
                        else if (reqType == 0xA1 && req == 0x03)
                        {
                            resp = {1}; // GET_PROTOCOL (Report)
                        }

                        if (resp.size() > wLength) resp.resize(wLength);
                        if (hdr.direction == kDirOut)
                        {
                            sendReply(hdr, status, nullptr, static_cast<uint32_t>(outPayload.size()));
                        }
                        else
                        {
                            sendReply(hdr, status, resp.empty() ? nullptr : resp.data(),
                                      static_cast<uint32_t>(resp.size()));
                        }
                    }
                    else if (hdr.ep == 1 && hdr.direction == kDirIn)
                    {
                        if (m_ReadyFlag) m_ReadyFlag->store(true);
                        {
                            // Lock m_QueueMutex -> pendingMutex (exact same order as intWorker)
                            // to prevent CV lost-wakeup 20ms stalls between Col02 AbsMove and Col01 ButtonDown!
                            std::lock_guard<std::mutex> ql(m_QueueMutex);
                            std::lock_guard<std::mutex> pl(pendingMutex);
                            pendingIntIn.push_back(hdr);
                            if (m_PendingUrbs)
                            {
                                m_PendingUrbs->store(static_cast<uint32_t>(pendingIntIn.size()),
                                                     std::memory_order_relaxed);
                            }
                        }
                        m_QueueCv.notify_all();
                    }
                    else
                    {
                        sendReply(hdr, -32, nullptr, 0);
                    }
                }
                else if (hdr.command == kCmdUnlink)
                {
                    uint32_t targetSeq = Swap32(hdr.cmd_unlink.unlink_seqnum);
                    bool found = false;
                    {
                        std::lock_guard<std::mutex> pl(pendingMutex);
                        for (auto it = pendingIntIn.begin(); it != pendingIntIn.end(); ++it)
                        {
                            if (it->seqnum == targetSeq)
                            {
                                pendingIntIn.erase(it);
                                found = true;
                                break;
                            }
                        }
                        if (m_PendingUrbs)
                        {
                            m_PendingUrbs->store(static_cast<uint32_t>(pendingIntIn.size()),
                                                 std::memory_order_relaxed);
                        }
                    }
                    UsbipHeaderWire rep{};
                    rep.command = Swap32(kRetUnlink);
                    rep.seqnum = Swap32(hdr.seqnum);
                    rep.ret_unlink.status = Swap32(static_cast<uint32_t>(found ? -104 : 0));
                    std::lock_guard<std::mutex> wl(writeMutex);
                    if (!SendExact(sock, &rep, sizeof(rep))) break;
                }
                else
                {
                    break;
                }
            }

            if (m_ReadyFlag) m_ReadyFlag->store(false);
            if (m_PendingUrbs) m_PendingUrbs->store(0, std::memory_order_relaxed);
            if (m_OldestReportMs) m_OldestReportMs->store(0, std::memory_order_relaxed);
            connStop.store(true);
            m_QueueCv.notify_all();
            if (intWorker.joinable()) intWorker.join();
        }

    private:
        std::vector<uint8_t> m_DeviceDesc, m_ConfigDesc, m_HidReportDesc, m_Str0, m_Str1, m_Str2, m_Str3;
        std::atomic<bool>* m_ReadyFlag = nullptr;
        std::atomic<uint32_t>* m_PendingUrbs = nullptr;
        std::atomic<uint64_t>* m_OldestReportMs = nullptr;
        std::atomic<uint8_t>* m_ButtonsState = nullptr;
        std::mutex m_QueueMutex;
        std::condition_variable m_QueueCv;
        std::deque<VirtualMouseReport> m_Reports;
    };

    class UsbIpVirtualDevices::HidKeyboardDevice final : public VirtualDeviceBase
    {
    public:
        HidKeyboardDevice()
        {
            // Standard USB HID 1.11 Boot+Report Keyboard (8-bit modifiers + reserved + 6KRO keys + 5-bit LEDs).
            // NOTE: Logical Maximum 231 (0xE7) MUST use 2-byte signed 0x26, 0xE7, 0x00 (not 1-byte 0x25, 0xE7
            // which HID parsers interpret as signed -25).
            m_HidReportDesc = {
                0x05, 0x01,       // Usage Page (Generic Desktop)
                0x09, 0x06,       // Usage (Keyboard)
                0xA1, 0x01,       // Collection (Application)
                0x05, 0x07,       //   Usage Page (Keyboard/Keypad)
                0x19, 0xE0,       //   Usage Minimum (Left Control)
                0x29, 0xE7,       //   Usage Maximum (Right GUI)
                0x15, 0x00,       //   Logical Minimum (0)
                0x25, 0x01,       //   Logical Maximum (1)
                0x75, 0x01,       //   Report Size (1)
                0x95, 0x08,       //   Report Count (8)
                0x81, 0x02,       //   Input (Data, Var, Abs)
                0x95, 0x01,       //   Report Count (1)
                0x75, 0x08,       //   Report Size (8)
                0x81, 0x01,       //   Input (Const)
                0x95, 0x05,       //   Report Count (5)
                0x75, 0x01,       //   Report Size (1)
                0x05, 0x08,       //   Usage Page (LEDs)
                0x19, 0x01,       //   Usage Minimum (Num Lock)
                0x29, 0x05,       //   Usage Maximum (Kana)
                0x91, 0x02,       //   Output (Data, Var, Abs)
                0x95, 0x01,       //   Report Count (1)
                0x75, 0x03,       //   Report Size (3)
                0x91, 0x01,       //   Output (Const)
                0x95, 0x06,       //   Report Count (6)
                0x75, 0x08,       //   Report Size (8)
                0x15, 0x00,       //   Logical Minimum (0)
                0x26, 0xE7, 0x00, //   Logical Maximum (231)
                0x05, 0x07,       //   Usage Page (Keyboard/Keypad)
                0x19, 0x00,       //   Usage Minimum (0)
                0x29, 0xE7,       //   Usage Maximum (231)
                0x81, 0x00,       //   Input (Data, Array)
                0xC0              // End Collection
            };

            const uint16_t hidLen = static_cast<uint16_t>(m_HidReportDesc.size());
            m_DeviceDesc = {
                18, 0x01, 0x00, 0x02,
                0x00, 0x00, 0x00, 64,
                0xED, 0xFE, 0x04, 0x10,
                0x00, 0x01, 1, 2, 3, 1
            };

            m_ConfigDesc = {
                9, 0x02, 34, 0, 1, 1, 0, 0xA0, 50,
                9, 0x04, 0, 0, 1, 0x03, 0x01, 0x01, 0,
                9, 0x21, 0x11, 0x01, 0x00, 1, 0x22,
                static_cast<uint8_t>(hidLen & 0xFF), static_cast<uint8_t>((hidLen >> 8) & 0xFF),
                7, 0x05, 0x81, 0x03, 8, 0, 1
            };

            m_Str0 = {4, 0x03, 0x09, 0x04};
            m_Str1 = MakeUsbStringDesc(u"Osmium Virtual Hardware");
            m_Str2 = MakeUsbStringDesc(u"Osmium Virtual HID Keyboard");
            m_Str3 = MakeUsbStringDesc(u"OSMKBD001");
        }

        const char* BusId() const override { return "1-4"; }
        uint32_t DevNum() const override { return 4; }
        uint32_t Speed() const override { return kUsbSpeedFull; }
        uint16_t Vid() const override { return 0xFEED; }
        uint16_t Pid() const override { return 0x1004; }
        uint8_t NumInterfaces() const override { return 1; }

        UsbipInterfaceWire GetInterfaceSummary(uint8_t) const override
        {
            return {0x03, 0x01, 0x01, 0};
        }

        void EnqueueReport(const VirtualKeyboardReport& rpt)
        {
            std::lock_guard<std::mutex> lock(m_QueueMutex);
            while (m_Reports.size() >= 128)
            {
                m_Reports.pop_front();
            }
            const bool wasEmpty = m_Reports.empty();
            m_Reports.push_back(rpt);
            if (wasEmpty && m_OldestReportMs &&
                (!m_PendingUrbs || m_PendingUrbs->load(std::memory_order_relaxed) == 0))
            {
                uint64_t expected = 0;
                m_OldestReportMs->compare_exchange_strong(expected, NowMillis(), std::memory_order_relaxed);
            }
            m_QueueCv.notify_all();
        }

        void ClearQueuedReports()
        {
            std::lock_guard<std::mutex> lock(m_QueueMutex);
            m_Reports.clear();
            if (m_OldestReportMs) m_OldestReportMs->store(0, std::memory_order_relaxed);
            if (m_ButtonsState) m_ButtonsState->store(0, std::memory_order_relaxed);
        }

        void SetHealthTrackers(std::atomic<bool>* readyFlag,
                               std::atomic<uint32_t>* pendingUrbs,
                               std::atomic<uint64_t>* oldestReportMs,
                               std::atomic<uint8_t>* buttonsState = nullptr)
        {
            m_ReadyFlag = readyFlag;
            m_PendingUrbs = pendingUrbs;
            m_OldestReportMs = oldestReportMs;
            m_ButtonsState = buttonsState;
        }

        void ServeConnection(SOCKET sock, std::atomic<bool>& serverStop) override
        {
            if (m_ReadyFlag) m_ReadyFlag->store(false);
            if (m_PendingUrbs) m_PendingUrbs->store(0, std::memory_order_relaxed);
            ClearQueuedReports();
            std::mutex writeMutex;
            std::atomic<bool> connStop{false};
            std::mutex pendingMutex;
            std::deque<UsbipHeaderWire> pendingIntIn;

            auto sendReply = [&](const UsbipHeaderWire& req, int32_t status, const uint8_t* payload,
                                 uint32_t payloadLen) -> bool
            {
                UsbipHeaderWire rep{};
                rep.command = Swap32(kRetSubmit);
                rep.seqnum = Swap32(req.seqnum);
                rep.devid = Swap32(req.devid);
                rep.direction = Swap32(req.direction);
                rep.ep = Swap32(req.ep);
                rep.ret_submit.status = Swap32(static_cast<uint32_t>(status));
                rep.ret_submit.actual_length = Swap32(payloadLen);
                rep.ret_submit.start_frame = Swap32(0);
                rep.ret_submit.number_of_packets = Swap32(0xFFFFFFFFU);
                rep.ret_submit.error_count = Swap32(0);

                std::lock_guard<std::mutex> wl(writeMutex);
                if (payloadLen > 0 && payload && payloadLen <= 64)
                {
                    uint8_t combined[sizeof(UsbipHeaderWire) + 64];
                    memcpy(combined, &rep, sizeof(rep));
                    memcpy(combined + sizeof(rep), payload, payloadLen);
                    return SendExact(sock, combined, sizeof(rep) + payloadLen);
                }
                if (!SendExact(sock, &rep, sizeof(rep))) return false;
                if (payloadLen > 0 && payload && !SendExact(sock, payload, payloadLen)) return false;
                return true;
            };

            std::thread intWorker([&]()
            {
                while (!serverStop.load() && !connStop.load())
                {
                    VirtualKeyboardReport rpt{};
                    UsbipHeaderWire req{};
                    bool haveBoth = false;
                    {
                        std::unique_lock<std::mutex> ql(m_QueueMutex);
                        m_QueueCv.wait_for(ql, std::chrono::milliseconds(20), [&]()
                        {
                            std::lock_guard<std::mutex> pl(pendingMutex);
                            return serverStop.load() || connStop.load() ||
                                   (!m_Reports.empty() && !pendingIntIn.empty());
                        });
                        if (serverStop.load() || connStop.load()) break;
                        std::lock_guard<std::mutex> pl(pendingMutex);
                        if (!m_Reports.empty() && !pendingIntIn.empty())
                        {
                            rpt = m_Reports.front();
                            m_Reports.pop_front();
                            req = pendingIntIn.front();
                            pendingIntIn.pop_front();
                            if (m_PendingUrbs)
                            {
                                m_PendingUrbs->store(static_cast<uint32_t>(pendingIntIn.size()),
                                                     std::memory_order_relaxed);
                            }
                            if (m_OldestReportMs)
                            {
                                m_OldestReportMs->store(m_Reports.empty() ? 0ULL : NowMillis(),
                                                        std::memory_order_relaxed);
                            }
                            haveBoth = true;
                        }
                    }
                    if (haveBoth)
                    {
                        uint8_t wireRpt[8]{};
                        wireRpt[0] = rpt.modifiers;
                        wireRpt[1] = rpt.reserved;
                        memcpy(wireRpt + 2, rpt.keys, 6);
                        uint32_t len = std::min<uint32_t>(sizeof(wireRpt),
                                                          static_cast<uint32_t>(std::max(
                                                              0, req.cmd_submit.transfer_buffer_length)));
                        if (!sendReply(req, 0, wireRpt, len))
                        {
                            connStop.store(true);
                            break;
                        }
                    }
                }
            });

            while (!serverStop.load() && !connStop.load())
            {
                UsbipHeaderWire hdr{};
                if (!RecvExact(sock, &hdr, sizeof(hdr))) break;

                hdr.command = Swap32(hdr.command);
                hdr.seqnum = Swap32(hdr.seqnum);
                hdr.devid = Swap32(hdr.devid);
                hdr.direction = Swap32(hdr.direction);
                hdr.ep = Swap32(hdr.ep);

                if (hdr.command == kCmdSubmit)
                {
                    hdr.cmd_submit.transfer_flags = Swap32(hdr.cmd_submit.transfer_flags);
                    hdr.cmd_submit.transfer_buffer_length = static_cast<int32_t>(Swap32(
                        static_cast<uint32_t>(hdr.cmd_submit.transfer_buffer_length)));
                    hdr.cmd_submit.start_frame = static_cast<int32_t>(Swap32(
                        static_cast<uint32_t>(hdr.cmd_submit.start_frame)));
                    hdr.cmd_submit.number_of_packets = static_cast<int32_t>(Swap32(
                        static_cast<uint32_t>(hdr.cmd_submit.number_of_packets)));
                    hdr.cmd_submit.interval = static_cast<int32_t>(Swap32(
                        static_cast<uint32_t>(hdr.cmd_submit.interval)));

                    std::vector<uint8_t> outPayload;
                    if (hdr.direction == kDirOut && hdr.cmd_submit.transfer_buffer_length > 0)
                    {
                        outPayload.resize(static_cast<size_t>(hdr.cmd_submit.transfer_buffer_length));
                        if (!RecvExact(sock, outPayload.data(), outPayload.size())) break;
                    }

                    if (hdr.ep == 0)
                    {
                        const uint8_t reqType = hdr.cmd_submit.setup[0];
                        const uint8_t req = hdr.cmd_submit.setup[1];
                        const uint16_t wValue = static_cast<uint16_t>(
                            hdr.cmd_submit.setup[2] | (hdr.cmd_submit.setup[3] << 8));
                        const uint16_t wLength = static_cast<uint16_t>(
                            hdr.cmd_submit.setup[6] | (hdr.cmd_submit.setup[7] << 8));

                        std::vector<uint8_t> resp;
                        int32_t status = 0;

                        if ((reqType & 0x60) == 0x00 && req == 0x06)
                        {
                            uint8_t descType = static_cast<uint8_t>(wValue >> 8);
                            uint8_t descIdx = static_cast<uint8_t>(wValue & 0xFF);
                            if (descType == 0x01) resp = m_DeviceDesc;
                            else if (descType == 0x02) resp = m_ConfigDesc;
                            else if (descType == 0x03)
                            {
                                if (descIdx == 0) resp = m_Str0;
                                else if (descIdx == 1) resp = m_Str1;
                                else if (descIdx == 2) resp = m_Str2;
                                else if (descIdx == 3) resp = m_Str3;
                                else status = -32;
                            }
                            else if (descType == 0x22) resp = m_HidReportDesc;
                            else if (descType == 0x21 && m_ConfigDesc.size() >= 27)
                            {
                                resp.assign(m_ConfigDesc.begin() + 18, m_ConfigDesc.begin() + 27);
                            }
                            else
                            {
                                status = -32;
                            }
                        }
                        else if (reqType == 0x80 && req == 0x08)
                        {
                            resp = {1};
                        }
                        else if (reqType == 0x80 && req == 0x00)
                        {
                            resp = {0, 0};
                        }
                        else if (reqType == 0x81 && req == 0x0A)
                        {
                            resp = {0};
                        }
                        else if (reqType == 0xA1 && req == 0x01)
                        {
                            resp.assign(8, 0);
                        }
                        else if (reqType == 0xA1 && req == 0x02)
                        {
                            resp = {0};
                        }
                        else if (reqType == 0xA1 && req == 0x03)
                        {
                            resp = {1};
                        }

                        if (resp.size() > wLength) resp.resize(wLength);
                        if (hdr.direction == kDirOut)
                        {
                            sendReply(hdr, status, nullptr, static_cast<uint32_t>(outPayload.size()));
                        }
                        else
                        {
                            sendReply(hdr, status, resp.empty() ? nullptr : resp.data(),
                                      static_cast<uint32_t>(resp.size()));
                        }
                    }
                    else if (hdr.ep == 1 && hdr.direction == kDirIn)
                    {
                        if (m_ReadyFlag) m_ReadyFlag->store(true);
                        {
                            // Lock m_QueueMutex -> pendingMutex (exact same order as intWorker)
                            // to prevent CV lost-wakeup 20ms stalls between Col02 AbsMove and Col01 ButtonDown!
                            std::lock_guard<std::mutex> ql(m_QueueMutex);
                            std::lock_guard<std::mutex> pl(pendingMutex);
                            pendingIntIn.push_back(hdr);
                            if (m_PendingUrbs)
                            {
                                m_PendingUrbs->store(static_cast<uint32_t>(pendingIntIn.size()),
                                                     std::memory_order_relaxed);
                            }
                        }
                        m_QueueCv.notify_all();
                    }
                    else
                    {
                        sendReply(hdr, -32, nullptr, 0);
                    }
                }
                else if (hdr.command == kCmdUnlink)
                {
                    uint32_t targetSeq = Swap32(hdr.cmd_unlink.unlink_seqnum);
                    bool found = false;
                    {
                        std::lock_guard<std::mutex> pl(pendingMutex);
                        for (auto it = pendingIntIn.begin(); it != pendingIntIn.end(); ++it)
                        {
                            if (it->seqnum == targetSeq)
                            {
                                pendingIntIn.erase(it);
                                found = true;
                                break;
                            }
                        }
                        if (m_PendingUrbs)
                        {
                            m_PendingUrbs->store(static_cast<uint32_t>(pendingIntIn.size()),
                                                 std::memory_order_relaxed);
                        }
                    }
                    UsbipHeaderWire rep{};
                    rep.command = Swap32(kRetUnlink);
                    rep.seqnum = Swap32(hdr.seqnum);
                    rep.ret_unlink.status = Swap32(static_cast<uint32_t>(found ? -104 : 0));
                    std::lock_guard<std::mutex> wl(writeMutex);
                    if (!SendExact(sock, &rep, sizeof(rep))) break;
                }
                else
                {
                    break;
                }
            }

            if (m_ReadyFlag) m_ReadyFlag->store(false);
            if (m_PendingUrbs) m_PendingUrbs->store(0, std::memory_order_relaxed);
            if (m_OldestReportMs) m_OldestReportMs->store(0, std::memory_order_relaxed);
            connStop.store(true);
            m_QueueCv.notify_all();
            if (intWorker.joinable()) intWorker.join();
        }

    private:
        std::vector<uint8_t> m_DeviceDesc, m_ConfigDesc, m_HidReportDesc, m_Str0, m_Str1, m_Str2, m_Str3;
        std::atomic<bool>* m_ReadyFlag = nullptr;
        std::atomic<uint32_t>* m_PendingUrbs = nullptr;
        std::atomic<uint64_t>* m_OldestReportMs = nullptr;
        std::atomic<uint8_t>* m_ButtonsState = nullptr;
        std::mutex m_QueueMutex;
        std::condition_variable m_QueueCv;
        std::deque<VirtualKeyboardReport> m_Reports;
    };

    class UsbIpVirtualDevices::Uac1AudioBase : public UsbIpVirtualDevices::VirtualDeviceBase
    {
    public:
        Uac1AudioBase(bool isMic, const std::u16string& productName, const char* busId, uint32_t devNum, uint16_t pid)
            : m_IsMic(isMic), m_BusId(busId), m_DevNum(devNum), m_Pid(pid), m_Ring(48000 * 4 * 240 / 1000)
        {
            m_DeviceDesc = {
                18, 0x01, 0x10, 0x01,
                0x00, 0x00, 0x00, 64,
                0xFF, 0xFF, static_cast<uint8_t>(pid & 0xFF), static_cast<uint8_t>(pid >> 8),
                0x01, 0x00, 1, 2, 3, 1
            };

            if (m_IsMic)
            {
                m_ConfigDesc = {
                    9, 0x02, 0, 0, 2, 1, 0, 0x80, 50,
                    9, 0x04, 0, 0, 0, 0x01, 0x01, 0x00, 0,
                    9, 0x24, 0x01, 0x00, 0x01, 40, 0, 1, 1,
                    12, 0x24, 0x02, 1, 0x01, 0x02, 0, 2, 0x03, 0x00, 0, 0,
                    10, 0x24, 0x06, 2, 1, 1, 0x03, 0x00, 0x00, 0,
                    9, 0x24, 0x03, 3, 0x01, 0x01, 0, 2, 0,
                    9, 0x04, 1, 0, 0, 0x01, 0x02, 0x00, 0,
                    9, 0x04, 1, 1, 1, 0x01, 0x02, 0x00, 0,
                    7, 0x24, 0x01, 3, 1, 0x01, 0x00,
                    11, 0x24, 0x02, 1, 2, 2, 16, 1, 0x80, 0xBB, 0x00,
                    9, 0x05, 0x82, 0x0D, 0xC0, 0x00, 1, 0, 0,
                    7, 0x25, 0x01, 0, 0, 0, 0
                };
            }
            else
            {
                m_ConfigDesc = {
                    9, 0x02, 0, 0, 2, 1, 0, 0x80, 50,
                    9, 0x04, 0, 0, 0, 0x01, 0x01, 0x00, 0,
                    9, 0x24, 0x01, 0x00, 0x01, 40, 0, 1, 1,
                    12, 0x24, 0x02, 1, 0x01, 0x01, 0, 2, 0x03, 0x00, 0, 0,
                    10, 0x24, 0x06, 2, 1, 1, 0x03, 0x00, 0x00, 0,
                    9, 0x24, 0x03, 3, 0x01, 0x03, 0, 2, 0,
                    9, 0x04, 1, 0, 0, 0x01, 0x02, 0x00, 0,
                    9, 0x04, 1, 1, 1, 0x01, 0x02, 0x00, 0,
                    7, 0x24, 0x01, 1, 1, 0x01, 0x00,
                    11, 0x24, 0x02, 1, 2, 2, 16, 1, 0x80, 0xBB, 0x00,
                    9, 0x05, 0x01, 0x09, 0xC8, 0x00, 1, 0, 0,
                    7, 0x25, 0x01, 0, 0, 0, 0
                };
            }

            uint16_t tot = static_cast<uint16_t>(m_ConfigDesc.size());
            m_ConfigDesc[2] = static_cast<uint8_t>(tot & 0xFF);
            m_ConfigDesc[3] = static_cast<uint8_t>((tot >> 8) & 0xFF);

            m_Str0 = {4, 0x03, 0x09, 0x04};
            m_Str1 = MakeUsbStringDesc(u"Osmium Virtual Audio");
            m_Str2 = MakeUsbStringDesc(productName);
            m_Str3 = MakeUsbStringDesc(m_IsMic ? u"OSMMIC001" : u"OSMSPK001");
        }

        const char* BusId() const override { return m_BusId.c_str(); }
        uint32_t DevNum() const override { return m_DevNum; }
        uint32_t Speed() const override { return kUsbSpeedFull; }
        uint16_t Vid() const override { return 0xFFFF; }
        uint16_t Pid() const override { return m_Pid; }
        uint8_t NumInterfaces() const override { return 2; }

        UsbipInterfaceWire GetInterfaceSummary(uint8_t idx) const override
        {
            if (idx == 0) return {0x01, 0x01, 0x00, 0};
            return {0x01, 0x02, 0x00, 0};
        }

        void PushPcm(const int16_t* samples, size_t frameCount)
        {
            if (!samples || frameCount == 0) return;
            // Cap mic backlog at 160ms (48000*4*160/1000 = 30720 bytes) so WAN bursts don't drift latency
            m_Ring.WriteCapped(reinterpret_cast<const uint8_t*>(samples), frameCount * 4, 48000 * 4 * 160 / 1000);
        }

        size_t PopPcm(int16_t* outSamples, size_t maxFrames)
        {
            if (!outSamples || maxFrames == 0) return 0;
            size_t gotBytes = m_Ring.Read(reinterpret_cast<uint8_t*>(outSamples), maxFrames * 4, false);
            return gotBytes / 4;
        }

        void ServeConnection(SOCKET sock, std::atomic<bool>& serverStop) override
        {
            std::mutex writeMutex;
            std::atomic<bool> connStop{false};
            std::atomic<uint8_t> altSetting{0};
            uint32_t sampleRate = 48000;
            bool muted = false;
            int16_t volume = 0;
            bool loggedFirstIsoIn = false;
            bool loggedFirstMicNonZero = false;

            auto nextIsoDeadline = std::chrono::steady_clock::now();

            auto sendReply = [&](const UsbipHeaderWire& req, int32_t status, uint32_t actualLen,
                                 const uint8_t* payload, const std::vector<UsbipIsoPacketWire>& isoPkts) -> bool
            {
                UsbipHeaderWire rep{};
                rep.command = Swap32(kRetSubmit);
                rep.seqnum = Swap32(req.seqnum);
                rep.devid = Swap32(req.devid);
                rep.direction = Swap32(req.direction);
                rep.ep = Swap32(req.ep);
                rep.ret_submit.status = Swap32(static_cast<uint32_t>(status));
                rep.ret_submit.actual_length = Swap32(actualLen);
                rep.ret_submit.start_frame = Swap32(req.cmd_submit.start_frame);
                rep.ret_submit.number_of_packets = Swap32(static_cast<uint32_t>(req.cmd_submit.number_of_packets));
                rep.ret_submit.error_count = Swap32(0);

                std::lock_guard<std::mutex> wl(writeMutex);
                if (!SendExact(sock, &rep, sizeof(rep))) return false;
                if (payload && actualLen > 0 && !SendExact(sock, payload, actualLen)) return false;
                for (const auto& p : isoPkts)
                {
                    UsbipIsoPacketWire wp{};
                    wp.offset = Swap32(p.offset);
                    wp.length = Swap32(p.length);
                    wp.actual_length = Swap32(p.actual_length);
                    wp.status = Swap32(p.status);
                    if (!SendExact(sock, &wp, sizeof(wp))) return false;
                }
                return true;
            };

            while (!serverStop.load() && !connStop.load())
            {
                UsbipHeaderWire hdr{};
                if (!RecvExact(sock, &hdr, sizeof(hdr))) break;

                hdr.command = Swap32(hdr.command);
                hdr.seqnum = Swap32(hdr.seqnum);
                hdr.devid = Swap32(hdr.devid);
                hdr.direction = Swap32(hdr.direction);
                hdr.ep = Swap32(hdr.ep);

                if (hdr.command == kCmdSubmit)
                {
                    hdr.cmd_submit.transfer_flags = Swap32(hdr.cmd_submit.transfer_flags);
                    hdr.cmd_submit.transfer_buffer_length = static_cast<int32_t>(Swap32(
                        static_cast<uint32_t>(hdr.cmd_submit.transfer_buffer_length)));
                    hdr.cmd_submit.start_frame = static_cast<int32_t>(Swap32(
                        static_cast<uint32_t>(hdr.cmd_submit.start_frame)));
                    hdr.cmd_submit.number_of_packets = static_cast<int32_t>(Swap32(
                        static_cast<uint32_t>(hdr.cmd_submit.number_of_packets)));
                    hdr.cmd_submit.interval = static_cast<int32_t>(Swap32(
                        static_cast<uint32_t>(hdr.cmd_submit.interval)));

                    std::vector<uint8_t> outBuf;
                    if (hdr.direction == kDirOut && hdr.cmd_submit.transfer_buffer_length > 0)
                    {
                        outBuf.resize(static_cast<size_t>(hdr.cmd_submit.transfer_buffer_length));
                        if (!RecvExact(sock, outBuf.data(), outBuf.size())) break;
                    }

                    std::vector<UsbipIsoPacketWire> isoPkts;
                    if (hdr.cmd_submit.number_of_packets > 0 && hdr.cmd_submit.number_of_packets <= 1024)
                    {
                        isoPkts.resize(static_cast<size_t>(hdr.cmd_submit.number_of_packets));
                        if (!RecvExact(sock, isoPkts.data(), isoPkts.size() * sizeof(UsbipIsoPacketWire))) break;
                        for (auto& p : isoPkts)
                        {
                            p.offset = Swap32(p.offset);
                            p.length = Swap32(p.length);
                            p.actual_length = Swap32(p.actual_length);
                            p.status = Swap32(p.status);
                        }
                    }

                    if (hdr.ep == 0)
                    {
                        const uint8_t reqType = hdr.cmd_submit.setup[0];
                        const uint8_t req = hdr.cmd_submit.setup[1];
                        const uint16_t wValue = static_cast<uint16_t>(hdr.cmd_submit.setup[2] | (hdr.cmd_submit.setup[3]
                            << 8));
                        const uint16_t wIndex = static_cast<uint16_t>(hdr.cmd_submit.setup[4] | (hdr.cmd_submit.setup[5]
                            << 8));
                        const uint16_t wLength = static_cast<uint16_t>(hdr.cmd_submit.setup[6] | (hdr.cmd_submit.setup[
                            7] << 8));

                        std::vector<uint8_t> resp;
                        int32_t status = 0;

                        if ((reqType & 0x60) == 0x00)
                        {
                            switch (req)
                            {
                            case 0x06:
                                {
                                    uint8_t dt = static_cast<uint8_t>(wValue >> 8);
                                    uint8_t di = static_cast<uint8_t>(wValue & 0xFF);
                                    if (dt == 0x01) resp = m_DeviceDesc;
                                    else if (dt == 0x02) resp = m_ConfigDesc;
                                    else if (dt == 0x03)
                                    {
                                        if (di == 0) resp = m_Str0;
                                        else if (di == 1) resp = m_Str1;
                                        else if (di == 2) resp = m_Str2;
                                        else if (di == 3) resp = m_Str3;
                                        else status = -32;
                                    }
                                    else status = -32;
                                    break;
                                }
                            case 0x08: resp = {1};
                                break;
                            case 0x09: altSetting.store(0);
                                m_Ring.Reset();
                                break;
                            case 0x0A: resp = {(wIndex == 1) ? altSetting.load() : uint8_t(0)};
                                break;
                            case 0x0B:
                                if ((wIndex & 0xFF) == 1)
                                {
                                    altSetting.store(static_cast<uint8_t>(wValue & 0xFF));
                                    if (altSetting.load() == 0) m_Ring.Reset();
                                }
                                break;
                            case 0x00:
                            case 0x0C: resp = {0, 0};
                                break;
                            default: break;
                            }
                        }
                        else
                        {
                            uint8_t rec = reqType & 0x1F;
                            uint8_t sel = static_cast<uint8_t>(wValue >> 8);
                            if (rec == 0x02 && sel == 0x01)
                            {
                                if (req == 0x01 && outBuf.size() >= 3)
                                {
                                    sampleRate = outBuf[0] | (outBuf[1] << 8) | (outBuf[2] << 16);
                                }
                                else if (req >= 0x81 && req <= 0x84)
                                {
                                    resp = {
                                        static_cast<uint8_t>(sampleRate & 0xFF),
                                        static_cast<uint8_t>((sampleRate >> 8) & 0xFF),
                                        static_cast<uint8_t>((sampleRate >> 16) & 0xFF)
                                    };
                                }
                            }
                            else if (rec == 0x01)
                            {
                                if (sel == 0x01)
                                {
                                    if (req == 0x01 && !outBuf.empty())
                                    {
                                        muted = (outBuf[0] != 0);
                                        OSM_LOG_INFO("Uac1AudioBase(%s): host set feature-unit mute=%d",
                                                     m_BusId.c_str(), muted ? 1 : 0);
                                    }
                                    else if (req == 0x81) resp = {static_cast<uint8_t>(muted ? 1 : 0)};
                                }
                                else if (sel == 0x02)
                                {
                                    if (req == 0x01 && outBuf.size() >= 2)
                                        volume = static_cast<int16_t>(outBuf[0] | (
                                            outBuf[1] << 8));
                                    else if (req == 0x81)
                                        resp = {
                                            static_cast<uint8_t>(volume & 0xFF),
                                            static_cast<uint8_t>((volume >> 8) & 0xFF)
                                        };
                                    else if (req == 0x82)
                                    {
                                        int16_t v = -60 * 256;
                                        resp = {static_cast<uint8_t>(v & 0xFF), static_cast<uint8_t>((v >> 8) & 0xFF)};
                                    }
                                    else if (req == 0x83) resp = {0, 0};
                                    else if (req == 0x84) resp = {0, 1};
                                }
                            }
                        }

                        if (resp.size() > wLength) resp.resize(wLength);
                        if (hdr.direction == kDirOut)
                        {
                            if (!sendReply(hdr, status, static_cast<uint32_t>(outBuf.size()), nullptr, {})) break;
                        }
                        else
                        {
                            if (status == 0 && resp.empty() && wLength > 0 && (reqType & 0x60) != 0x00)
                            {
                                status = -32; // STALL unhandled UAC GET_* selectors instead of returning 0 bytes
                            }
                            if (!sendReply(hdr, status, static_cast<uint32_t>(resp.size()),
                                           resp.empty() ? nullptr : resp.data(), {}))
                                break;
                        }
                    }
                    else
                    {
                        int numMs = std::max(1, static_cast<int>(isoPkts.size()));
                        auto now = std::chrono::steady_clock::now();
                        if (nextIsoDeadline < now - std::chrono::milliseconds(40))
                        {
                            nextIsoDeadline = now;
                        }
                        nextIsoDeadline += std::chrono::milliseconds(numMs);
                        while (!serverStop.load() && !connStop.load())
                        {
                            auto cur = std::chrono::steady_clock::now();
                            if (cur >= nextIsoDeadline) break;
                            auto rem = std::chrono::duration_cast<std::chrono::milliseconds>(nextIsoDeadline - cur);
                            if (rem.count() > 4)
                            {
                                std::this_thread::sleep_for(std::chrono::milliseconds(2));
                            }
                            else
                            {
                                std::this_thread::sleep_until(nextIsoDeadline);
                                break;
                            }
                        }
                        if (serverStop.load() || connStop.load()) break;

                        if (!m_IsMic && hdr.ep == 1 && hdr.direction == kDirOut)
                        {
                            // usbip2_ude.sys handles URB_FUNCTION_SELECT_INTERFACE locally in the UDE
                            // kernel stack and begins ISO OUT streaming on EP1 without forwarding a
                            // SET_INTERFACE (req=0x0B) EP0 packet over TCP. Arrival of an ISO URB on
                            // EP1 proves AltSetting 1 is active (AltSetting 0 exposes no endpoints).
                            if (altSetting.load(std::memory_order_relaxed) == 0)
                            {
                                altSetting.store(1, std::memory_order_relaxed);
                            }
                            const uint32_t totalLen = static_cast<uint32_t>(outBuf.size());
                            if (!isoPkts.empty())
                            {
                                uint32_t rem = totalLen;
                                for (auto& p : isoPkts)
                                {
                                    uint32_t act = 0;
                                    if (p.offset < totalLen)
                                    {
                                        act = std::min(p.length, totalLen - p.offset);
                                        if (!muted && act > 0)
                                        {
                                            m_Ring.Write(outBuf.data() + p.offset, act);
                                        }
                                    }
                                    else if (rem > 0)
                                    {
                                        act = std::min(p.length, rem);
                                        rem -= act;
                                    }
                                    p.actual_length = act;
                                    p.status = 0;
                                }
                            }
                            else if (!muted && !outBuf.empty())
                            {
                                m_Ring.Write(outBuf.data(), outBuf.size());
                            }
                            if (!sendReply(hdr, 0, totalLen, nullptr, isoPkts)) break;
                        }
                        else if (m_IsMic && hdr.ep == 2 && hdr.direction == kDirIn)
                        {
                            // Same as EP1 OUT: usbip2_ude.sys starts ISO IN streaming on EP2 directly
                            // after local UDE SELECT_INTERFACE without sending SET_INTERFACE on EP0.
                            if (altSetting.load(std::memory_order_relaxed) == 0)
                            {
                                altSetting.store(1, std::memory_order_relaxed);
                            }
                            uint32_t totalBytes = 0;
                            if (!isoPkts.empty())
                            {
                                for (const auto& p : isoPkts) totalBytes += p.length;
                                // Defensive guard: if a USB/IP client leaves ISO IN packet lengths at 0,
                                // derive each packet's length from consecutive Offsets & transfer_buffer_length.
                                if (totalBytes == 0 && hdr.cmd_submit.transfer_buffer_length > 0)
                                {
                                    const uint32_t bufLen = static_cast<uint32_t>(hdr.cmd_submit.transfer_buffer_length);
                                    for (size_t i = 0; i < isoPkts.size(); ++i)
                                    {
                                        uint32_t nextOff = (i + 1 < isoPkts.size()) ? isoPkts[i + 1].offset : bufLen;
                                        if (nextOff > isoPkts[i].offset)
                                        {
                                            isoPkts[i].length = nextOff - isoPkts[i].offset;
                                            totalBytes += isoPkts[i].length;
                                        }
                                    }
                                }
                            }
                            else if (hdr.cmd_submit.transfer_buffer_length > 0)
                            {
                                totalBytes = static_cast<uint32_t>(hdr.cmd_submit.transfer_buffer_length);
                            }
                            if (!loggedFirstIsoIn)
                            {
                                loggedFirstIsoIn = true;
                                const uint32_t p0Off = isoPkts.empty() ? 0 : isoPkts[0].offset;
                                const uint32_t p0Len = isoPkts.empty() ? 0 : isoPkts[0].length;
                                OSM_LOG_INFO("Uac1AudioBase(%s): first ISO IN URB (pkts=%zu, totalBytes=%u, pkt0=%u/%u, muted=%d, ringAvail=%zu)",
                                             m_BusId.c_str(), isoPkts.size(), totalBytes, p0Off, p0Len,
                                             muted ? 1 : 0, m_Ring.AvailableBytes());
                            }
                            std::vector<uint8_t> inData(totalBytes, 0);
                            if (!muted && totalBytes > 0)
                            {
                                // Prime with 50ms WAN jitter cushion (9600 bytes = 2.5 Opus frames) so a dropped
                                // packet (+20ms redundancy wait) + 25ms WAN jitter never drains the USB ISO ring.
                                size_t got = m_Ring.ReadPrimed(inData.data(), inData.size(), 48000 * 4 * 50 / 1000);
                                if (!loggedFirstMicNonZero && got >= 4)
                                {
                                    int peak = 0;
                                    const auto* pcm = reinterpret_cast<const int16_t*>(inData.data());
                                    const size_t nSamples = got / 2;
                                    for (size_t i = 0; i < nSamples; ++i)
                                    {
                                        int v = std::abs(static_cast<int>(pcm[i]));
                                        if (v > peak) peak = v;
                                    }
                                    if (peak > 16)
                                    {
                                        loggedFirstMicNonZero = true;
                                        OSM_LOG_INFO("Uac1AudioBase(%s): delivered first non-silent mic PCM to Windows USB audio stack (peak=%d, bytes=%zu, ringAvail=%zu)",
                                                     m_BusId.c_str(), peak, got, m_Ring.AvailableBytes());
                                    }
                                }
                            }
                            for (auto& p : isoPkts)
                            {
                                p.actual_length = p.length;
                                p.status = 0;
                            }
                            if (!sendReply(hdr, 0, totalBytes, inData.empty() ? nullptr : inData.data(),
                                           isoPkts))
                                break;
                        }
                        else
                        {
                            if (!sendReply(hdr, -32, 0, nullptr, isoPkts)) break;
                        }
                    }
                }
                else if (hdr.command == kCmdUnlink)
                {
                    UsbipHeaderWire rep{};
                    rep.command = Swap32(kRetUnlink);
                    rep.seqnum = Swap32(hdr.seqnum);
                    rep.ret_unlink.status = 0;
                    std::lock_guard<std::mutex> wl(writeMutex);
                    if (!SendExact(sock, &rep, sizeof(rep))) break;
                }
                else
                {
                    break;
                }
            }
        }

    private:
        bool m_IsMic = false;
        std::string m_BusId;
        uint32_t m_DevNum = 2;
        uint16_t m_Pid = 0xCA01;
        PcmRingBuffer m_Ring;
        std::vector<uint8_t> m_DeviceDesc, m_ConfigDesc, m_Str0, m_Str1, m_Str2, m_Str3;
    };

    class UsbIpVirtualDevices::UacMicDevice final : public Uac1AudioBase
    {
    public:
        UacMicDevice() : Uac1AudioBase(true, u"Osmium Virtual Microphone", "1-2", 2, 0xCA02)
        {
        }
    };

    class UsbIpVirtualDevices::UacSpeakerDevice final : public Uac1AudioBase
    {
    public:
        UacSpeakerDevice() : Uac1AudioBase(false, u"Osmium Virtual Speaker", "1-3", 3, 0xCA03)
        {
        }
    };

    UsbIpVirtualDevices::~UsbIpVirtualDevices()
    {
        StopAll();
    }

    bool UsbIpVirtualDevices::IsDriverAvailable()
    {
        HANDLE h = OpenVhciHandle();
        if (h != INVALID_HANDLE_VALUE)
        {
            CloseHandle(h);
            return true;
        }
        return false;
    }

    bool UsbIpVirtualDevices::EnsureDriverInstalled()
    {
        if (IsDriverAvailable()) return true;

        std::wstring infPath = DriverSetupHelper::GetDriversBaseDir() + L"\\usbip2_ude\\usbip2_ude.inf";
        std::wstring catPath = DriverSetupHelper::GetDriversBaseDir() + L"\\usbip2_ude\\usbip2_ude.cat";
        if (!DriverSetupHelper::InstallRootDriver(infPath, kUsbIpUdeHwId, catPath))
        {
            return false;
        }
        for (int i = 0; i < 20; ++i)
        {
            Sleep(100);
            if (IsDriverAvailable()) return true;
        }
        return IsDriverAvailable();
    }

    bool UsbIpVirtualDevices::WarmUpVirtualAudioDevices(int timeoutMs)
    {
        if (!IsDriverAvailable())
        {
            OSM_LOG_WARN("WarmUpVirtualAudioDevices skipped: usbip2_ude driver not available");
            return false;
        }

        // Briefly attach both Osmium Virtual Speaker (1-3) and Osmium Virtual Microphone (1-2)
        // WITHOUT changing Windows' default playback/capture endpoints. This triggers Windows PnP
        // to bind usbaudio.sys and register both audio endpoints during setup so first-session
        // activation is instant and reliable.
        UsbIpVirtualDevices warm;
        if (!warm.StartServer())
        {
            OSM_LOG_WARN("WarmUpVirtualAudioDevices: StartServer failed");
            return false;
        }

        // Bind directly into warm.m_SpeakerPort / warm.m_MicPort so warm.StopAll()
        // sends IOCTL plug-out cleanly for both ports instead of detaching port 0.
        const bool spkAttached = warm.AttachBusId("1-3", false, warm.m_SpeakerPort);
        const bool micAttached = warm.AttachBusId("1-2", false, warm.m_MicPort);

        bool spkReady = false;
        bool micReady = false;
        const uint64_t deadlineMs = NowMillis() + static_cast<uint64_t>(std::max(1000, timeoutMs));
        while (NowMillis() < deadlineMs)
        {
            if (spkAttached && !spkReady)
            {
                std::wstring id = FindVirtualAudioEndpointId(L"Osmium Virtual Speaker", false);
                if (!id.empty())
                {
                    EnsureEndpointUnmutedFullVolume(id);
                    spkReady = true;
                }
            }
            if (micAttached && !micReady)
            {
                std::wstring id = FindVirtualAudioEndpointId(L"Osmium Virtual Microphone", true);
                if (!id.empty())
                {
                    EnsureEndpointUnmutedFullVolume(id);
                    micReady = true;
                }
            }
            if ((!spkAttached || spkReady) && (!micAttached || micReady))
            {
                break;
            }
            Sleep(150);
        }

        OSM_LOG_INFO("WarmUpVirtualAudioDevices complete: speakerAttached=%d (port=%d) ready=%d, micAttached=%d (port=%d) ready=%d",
                     spkAttached ? 1 : 0, warm.m_SpeakerPort, spkReady ? 1 : 0,
                     micAttached ? 1 : 0, warm.m_MicPort, micReady ? 1 : 0);

        warm.StopAll();
        return spkReady && micReady;
    }

    std::string UsbIpVirtualDevices::RunVirtualAudioDiagnostic(int timeoutMs)
    {
        const uint64_t t0 = NowMillis();
        const bool isElevated = DriverSetupHelper::IsProcessElevated();
        const bool driverAvailable = IsDriverAvailable();
        bool vhciOpenable = false;
        DWORD vhciError = 0;

        {
            HANDLE h = OpenVhciHandle();
            if (h != INVALID_HANDLE_VALUE)
            {
                vhciOpenable = true;
                CloseHandle(h);
            }
            else
            {
                vhciError = GetLastError();
            }
        }

        bool spkAttached = false;
        bool spkReady = false;
        bool micAttached = false;
        bool micReady = false;
        int spkPort = 0;
        int micPort = 0;

        if (driverAvailable && vhciOpenable)
        {
            UsbIpVirtualDevices probe;
            if (probe.StartServer())
            {
                spkAttached = probe.AttachBusId("1-3", false, probe.m_SpeakerPort);
                micAttached = probe.AttachBusId("1-2", false, probe.m_MicPort);
                spkPort = probe.m_SpeakerPort;
                micPort = probe.m_MicPort;

                const uint64_t deadlineMs = NowMillis() + static_cast<uint64_t>(std::max(1500, timeoutMs));
                while (NowMillis() < deadlineMs)
                {
                    if (spkAttached && !spkReady)
                    {
                        std::wstring id = FindVirtualAudioEndpointId(L"Osmium Virtual Speaker", false);
                        if (!id.empty())
                        {
                            EnsureEndpointUnmutedFullVolume(id);
                            spkReady = true;
                        }
                    }
                    if (micAttached && !micReady)
                    {
                        std::wstring id = FindVirtualAudioEndpointId(L"Osmium Virtual Microphone", true);
                        if (!id.empty())
                        {
                            EnsureEndpointUnmutedFullVolume(id);
                            micReady = true;
                        }
                    }
                    if ((!spkAttached || spkReady) && (!micAttached || micReady))
                    {
                        break;
                    }
                    Sleep(150);
                }

                probe.StopAll();
            }
        }

        const uint64_t elapsedMs = NowMillis() - t0;
        bool hvciEnabled = false;
        {
            HKEY hKey = nullptr;
            if (RegOpenKeyExW(
                    HKEY_LOCAL_MACHINE,
                    L"SYSTEM\\CurrentControlSet\\Control\\DeviceGuard\\Scenarios\\HypervisorEnforcedCodeIntegrity",
                    0, KEY_READ, &hKey) == ERROR_SUCCESS && hKey)
            {
                DWORD val = 0, sz = sizeof(val), type = 0;
                if (RegQueryValueExW(hKey, L"Enabled", nullptr, &type, reinterpret_cast<LPBYTE>(&val), &sz) == ERROR_SUCCESS &&
                    type == REG_DWORD && val != 0)
                {
                    hvciEnabled = true;
                }
                RegCloseKey(hKey);
            }
        }
        bool devNodeInstalled = false;
        bool devNodeRunning = false;
        devNodeInstalled = DriverSetupHelper::IsDeviceInstalled(kUsbIpUdeHwId, &devNodeRunning);
        const char* hint = "OK";
        if (!driverAvailable || !vhciOpenable)
        {
            if (hvciEnabled)
            {
                hint = "HVCI_MEMORY_INTEGRITY_BLOCK";
            }
            else if (devNodeInstalled && !devNodeRunning)
            {
                hint = "DRIVER_NOT_STARTED_OR_REBOOT_NEEDED";
            }
            else
            {
                hint = "DRIVER_NOT_INSTALLED";
            }
        }
        else if (!spkReady || !micReady)
        {
            hint = "ENDPOINT_ENUM_TIMEOUT";
        }

        char json[768];
        snprintf(json, sizeof(json),
                 "{\"driverAvailable\":%s,\"vhciOpenable\":%s,\"vhciError\":%lu,\"isElevated\":%s,"
                 "\"hvciEnabled\":%s,\"devNodeInstalled\":%s,\"devNodeRunning\":%s,\"diagnosticHint\":\"%s\","
                 "\"speakerAttached\":%s,\"speakerPort\":%d,\"speakerEndpointReady\":%s,"
                 "\"micAttached\":%s,\"micPort\":%d,\"micEndpointReady\":%s,\"elapsedMs\":%llu}",
                 driverAvailable ? "true" : "false",
                 vhciOpenable ? "true" : "false",
                 static_cast<unsigned long>(vhciError),
                 isElevated ? "true" : "false",
                 hvciEnabled ? "true" : "false",
                 devNodeInstalled ? "true" : "false",
                 devNodeRunning ? "true" : "false",
                 hint,
                 spkAttached ? "true" : "false",
                 spkPort,
                 spkReady ? "true" : "false",
                 micAttached ? "true" : "false",
                 micPort,
                 micReady ? "true" : "false",
                 static_cast<unsigned long long>(elapsedMs));
        OSM_LOG_INFO("RunVirtualAudioDiagnostic: %s", json);
        return std::string(json);
    }

    bool UsbIpVirtualDevices::AttachRemoteTcpDevice(const char* host, uint16_t port, const char* busId,
                                                    int& outVhciPort, uint32_t* outWin32Error)
    {
        outVhciPort = 0;
        if (outWin32Error) *outWin32Error = 0;
        if (!host || !*host || port == 0 || !busId || !*busId) return false;
        if (!IsDriverAvailable())
        {
            if (outWin32Error) *outWin32Error = ERROR_FILE_NOT_FOUND;
            OSM_LOG_WARN("AttachRemoteTcpDevice(%s): usbip2_ude driver unavailable", busId);
            return false;
        }

        for (int attempt = 0; attempt < 2; ++attempt)
        {
            HANDLE vhci = OpenVhciHandle();
            if (vhci == INVALID_HANDLE_VALUE)
            {
                DWORD err = GetLastError();
                if (outWin32Error) *outWin32Error = err;
                if (attempt == 0)
                {
                    Sleep(150);
                    continue;
                }
                OSM_LOG_WARN("AttachRemoteTcpDevice(%s): OpenVhciHandle failed (err=%lu)", busId, err);
                return false;
            }

            UsbipIoctlPluginHardware req{};
            req.size = sizeof(req);
            snprintf(req.config.location.host, sizeof(req.config.location.host), "%s", host);
            snprintf(req.config.location.service, sizeof(req.config.location.service), "%u", static_cast<unsigned>(port));
            snprintf(req.config.location.busid, sizeof(req.config.location.busid), "%s", busId);
            req.config.wsk_events = 0;

            DWORD bytesRet = 0;
            constexpr DWORD outLen = offsetof(UsbipIoctlPluginHardware, port) + sizeof(req.port);
            BOOL ok = DeviceIoControl(vhci, kIoctlPluginHardwareOnce, &req, sizeof(req), &req, outLen, &bytesRet, nullptr);
            DWORD lastErr = ok ? 0 : GetLastError();
            CloseHandle(vhci);

            if (ok && req.port > 0)
            {
                outVhciPort = req.port;
                if (outWin32Error) *outWin32Error = 0;
                OSM_LOG_INFO("AttachRemoteTcpDevice(%s @ %s:%u) attached on VHCI port %d",
                             busId, host, static_cast<unsigned>(port), outVhciPort);
                return true;
            }

            if (outWin32Error) *outWin32Error = lastErr;
            if (attempt == 0)
            {
                Sleep(200);
            }
        }
        return false;
    }

    bool UsbIpVirtualDevices::DetachVhciPort(int vhciPort)
    {
        if (vhciPort <= 0) return false;
        HANDLE vhci = OpenVhciHandle();
        if (vhci == INVALID_HANDLE_VALUE) return false;
        UsbipIoctlPlugoutHardware req{};
        req.size = sizeof(req);
        req.port = vhciPort;
        DWORD br = 0;
        BOOL ok = DeviceIoControl(vhci, kIoctlPlugoutHardware, &req, sizeof(req), nullptr, 0, &br, nullptr);
        CloseHandle(vhci);
        OSM_LOG_INFO("DetachVhciPort(port=%d) -> ok=%d", vhciPort, ok ? 1 : 0);
        return ok != FALSE;
    }

    bool UsbIpVirtualDevices::UninstallDriver()
    {
        return DriverSetupHelper::UninstallRootDriver(kUsbIpUdeHwId, L"usbip2_ude.inf") && !IsDriverAvailable();
    }

    bool UsbIpVirtualDevices::StartServer()
    {
        if (m_ServerRunning.load()) return true;

        EnsureWinsockInitialized();

        {
            std::lock_guard<std::mutex> dl(m_DeviceMutex);
            if (!m_MouseDev) m_MouseDev = std::make_shared<HidMouseDevice>();
            if (!m_KeyboardDev) m_KeyboardDev = std::make_shared<HidKeyboardDevice>();
            if (!m_MicDev) m_MicDev = std::make_shared<UacMicDevice>();
            if (!m_SpeakerDev) m_SpeakerDev = std::make_shared<UacSpeakerDevice>();
        }

        m_ListenSock = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
        if (m_ListenSock == INVALID_SOCKET)
        {
            OSM_LOG_ERROR("UsbIpVirtualDevices::StartServer socket() failed (wsaErr=%d)", WSAGetLastError());
            return false;
        }

        sockaddr_in addr{};
        addr.sin_family = AF_INET;
        inet_pton(AF_INET, "127.0.0.1", &addr.sin_addr);
        addr.sin_port = 0;

        if (bind(m_ListenSock, reinterpret_cast<const sockaddr*>(&addr), sizeof(addr)) == SOCKET_ERROR ||
            listen(m_ListenSock, 8) == SOCKET_ERROR)
        {
            OSM_LOG_ERROR("UsbIpVirtualDevices::StartServer bind/listen failed (wsaErr=%d)", WSAGetLastError());
            closesocket(m_ListenSock);
            m_ListenSock = INVALID_SOCKET;
            return false;
        }

        int len = sizeof(addr);
        getsockname(m_ListenSock, reinterpret_cast<sockaddr*>(&addr), &len);
        m_ListenPort = ntohs(addr.sin_port);
        m_ServerStop.store(false);
        m_ServerRunning.store(true);
        m_AcceptThread = std::thread(&UsbIpVirtualDevices::AcceptLoop, this);
        OSM_LOG_INFO("UsbIpVirtualDevices server listening on 127.0.0.1:%u", m_ListenPort);
        return true;
    }

    void UsbIpVirtualDevices::StopAll()
    {
        {
            std::lock_guard<std::mutex> ll(m_LifecycleMutex);
            ReleaseAllVirtualInputs();
            m_MouseHidReady.store(false);
            m_MouseActive.store(false);
            m_MousePendingUrbs.store(0, std::memory_order_relaxed);
            m_MouseOldestReportMs.store(0, std::memory_order_relaxed);
            m_KeyboardHidReady.store(false);
            m_KeyboardActive.store(false);
            m_KeyboardPendingUrbs.store(0, std::memory_order_relaxed);
            m_KeyboardOldestReportMs.store(0, std::memory_order_relaxed);
            m_MicAttached.store(false);
            m_MicActive.store(false);
            m_SpeakerActive.store(false);
            RestoreDefaultCaptureDevice();
            RestoreDefaultPlaybackDevice();
            DetachAllOsmiumPorts();
        }

        m_ServerStop.store(true);
        m_ServerRunning.store(false);
        if (m_ListenSock != INVALID_SOCKET)
        {
            closesocket(m_ListenSock);
            m_ListenSock = INVALID_SOCKET;
        }
        if (m_AcceptThread.joinable()) m_AcceptThread.join();

        std::vector<std::thread> toJoin;
        {
            std::lock_guard<std::mutex> tl(m_ConnThreadsMutex);
            for (SOCKET s : m_ActiveSockets)
            {
                if (s != INVALID_SOCKET)
                {
                    shutdown(s, SD_BOTH);
                    closesocket(s);
                }
            }
            m_ActiveSockets.clear();
            toJoin.swap(m_ConnThreads);
        }
        for (auto& t : toJoin)
        {
            if (t.joinable()) t.join();
        }

        std::lock_guard<std::mutex> dl(m_DeviceMutex);
        m_MouseDev.reset();
        m_KeyboardDev.reset();
        m_MicDev.reset();
        m_SpeakerDev.reset();
    }

    void UsbIpVirtualDevices::AcceptLoop()
    {
        while (m_ServerRunning.load())
        {
            SOCKET c = accept(m_ListenSock, nullptr, nullptr);
            if (c == INVALID_SOCKET)
            {
                if (!m_ServerRunning.load()) break;
                Sleep(10);
                continue;
            }
            int nodelay = 1;
            setsockopt(c, IPPROTO_TCP, TCP_NODELAY, reinterpret_cast<const char*>(&nodelay), sizeof(nodelay));

            std::lock_guard<std::mutex> tl(m_ConnThreadsMutex);
            m_ActiveSockets.push_back(c);
            m_ConnThreads.emplace_back(&UsbIpVirtualDevices::HandleClientSocket, this, c);
        }
    }

    void UsbIpVirtualDevices::HandleClientSocket(SOCKET clientSock)
    {
        while (!m_ServerStop.load() && m_ServerRunning.load())
        {
            UsbipOpCommon op{};
            if (!RecvExact(clientSock, &op, sizeof(op))) break;
            op.version = Swap16(op.version);
            op.code = Swap16(op.code);
            op.status = Swap32(op.status);

            if (op.code == kOpReqDevlist)
            {
                uint32_t reserved = 0;
                if (!RecvExact(clientSock, &reserved, 4)) break;

                std::vector<std::shared_ptr<VirtualDeviceBase>> active;
                {
                    std::lock_guard<std::mutex> dl(m_DeviceMutex);
                    if (m_MouseDev) active.push_back(m_MouseDev);
                    if (m_KeyboardDev) active.push_back(m_KeyboardDev);
                    if (m_MicDev) active.push_back(m_MicDev);
                    if (m_SpeakerDev) active.push_back(m_SpeakerDev);
                }

                UsbipOpCommon rep{Swap16(kUsbipVersion), Swap16(kOpRepDevlist), Swap32(0)};
                uint32_t ndev = Swap32(static_cast<uint32_t>(active.size()));
                SendExact(clientSock, &rep, sizeof(rep));
                SendExact(clientSock, &ndev, 4);
                for (const auto& d : active)
                {
                    UsbipUsbDeviceWire wd{};
                    d->FillWireDevice(wd);
                    SendExact(clientSock, &wd, sizeof(wd));
                    for (uint8_t idx = 0; idx < d->NumInterfaces(); ++idx)
                    {
                        auto inf = d->GetInterfaceSummary(idx);
                        SendExact(clientSock, &inf, sizeof(inf));
                    }
                }
            }
            else if (op.code == kOpReqImport)
            {
                char busId[32]{};
                if (!RecvExact(clientSock, busId, sizeof(busId))) break;
                busId[31] = '\0';

                std::shared_ptr<VirtualDeviceBase> chosen;
                {
                    std::lock_guard<std::mutex> dl(m_DeviceMutex);
                    if (m_MouseDev && strcmp(busId, m_MouseDev->BusId()) == 0) chosen = m_MouseDev;
                    else if (m_KeyboardDev && strcmp(busId, m_KeyboardDev->BusId()) == 0) chosen = m_KeyboardDev;
                    else if (m_MicDev && strcmp(busId, m_MicDev->BusId()) == 0) chosen = m_MicDev;
                    else if (m_SpeakerDev && strcmp(busId, m_SpeakerDev->BusId()) == 0) chosen = m_SpeakerDev;
                }

                if (!chosen)
                {
                    UsbipOpCommon rep{Swap16(kUsbipVersion), Swap16(kOpRepImport), Swap32(4)};
                    SendExact(clientSock, &rep, sizeof(rep));
                    break;
                }

                UsbipOpCommon rep{Swap16(kUsbipVersion), Swap16(kOpRepImport), Swap32(0)};
                UsbipUsbDeviceWire wd{};
                chosen->FillWireDevice(wd);
                if (!SendExact(clientSock, &rep, sizeof(rep)) || !SendExact(clientSock, &wd, sizeof(wd))) break;

                OSM_LOG_INFO("USB/IP virtual device attached cleanly: %s", chosen->BusId());
                // CRITICAL: pass m_ServerStop (false while running, true on shutdown), NOT m_ServerRunning!
                chosen->ServeConnection(clientSock, m_ServerStop);
                OSM_LOG_INFO("USB/IP virtual device connection closed: %s", chosen->BusId());
                break;
            }
            else
            {
                break;
            }
        }
        {
            std::lock_guard<std::mutex> tl(m_ConnThreadsMutex);
            auto it = std::find(m_ActiveSockets.begin(), m_ActiveSockets.end(), clientSock);
            if (it != m_ActiveSockets.end())
            {
                m_ActiveSockets.erase(it);
                closesocket(clientSock);
            }
        }
    }

    bool UsbIpVirtualDevices::AttachBusId(const char* busId, bool lowLatency, int& outPort)
    {
        outPort = 0;
        if (!EnsureDriverInstalled())
        {
            OSM_LOG_WARN("UsbIpVirtualDevices::AttachBusId(%s): usbip2_ude driver unavailable", busId);
            return false;
        }
        if (!StartServer())
        {
            OSM_LOG_WARN("UsbIpVirtualDevices::AttachBusId(%s): StartServer failed", busId);
            return false;
        }

        for (int attempt = 0; attempt < 3; ++attempt)
        {
            HANDLE vhci = OpenVhciHandle();
            if (vhci == INVALID_HANDLE_VALUE)
            {
                DWORD err = GetLastError();
                if (attempt < 2)
                {
                    Sleep(200);
                    continue;
                }
                OSM_LOG_WARN("UsbIpVirtualDevices::AttachBusId(%s): OpenVhciHandle failed (err=%lu)", busId, err);
                return false;
            }

            UsbipIoctlPluginHardware req{};
            req.size = sizeof(req);
            snprintf(req.config.location.host, sizeof(req.config.location.host), "127.0.0.1");
            snprintf(req.config.location.service, sizeof(req.config.location.service), "%u", m_ListenPort);
            snprintf(req.config.location.busid, sizeof(req.config.location.busid), "%s", busId);
            req.config.wsk_events = lowLatency ? 1 : 0;

            DWORD bytesRet = 0;
            constexpr DWORD outLen = offsetof(UsbipIoctlPluginHardware, port) + sizeof(req.port);
            BOOL ok = DeviceIoControl(vhci, kIoctlPluginHardwareOnce, &req, sizeof(req), &req, outLen, &bytesRet, nullptr);
            DWORD lastErr = ok ? 0 : GetLastError();
            CloseHandle(vhci);

            if (ok && req.port > 0)
            {
                outPort = req.port;
                OSM_LOG_INFO("UsbIpVirtualDevices::AttachBusId(%s) attached to VHCI port %d", busId, outPort);
                return true;
            }
            if (attempt < 2)
            {
                OSM_LOG_WARN("UsbIpVirtualDevices::AttachBusId(%s) attempt %d failed (ok=%d, port=%d, err=%lu), retrying...",
                             busId, attempt + 1, ok ? 1 : 0, req.port, lastErr);
                Sleep(250);
                continue;
            }
            OSM_LOG_WARN("UsbIpVirtualDevices::AttachBusId(%s) DeviceIoControl failed (ok=%d, port=%d, err=%lu)",
                         busId, ok ? 1 : 0, req.port, lastErr);
        }
        return false;
    }

    void UsbIpVirtualDevices::DetachPort(int& ioPort)
    {
        if (ioPort <= 0) return;
        HANDLE vhci = OpenVhciHandle();
        if (vhci != INVALID_HANDLE_VALUE)
        {
            UsbipIoctlPlugoutHardware req{};
            req.size = sizeof(req);
            req.port = ioPort;
            DWORD br = 0;
            DeviceIoControl(vhci, kIoctlPlugoutHardware, &req, sizeof(req), nullptr, 0, &br, nullptr);
            CloseHandle(vhci);
        }
        ioPort = 0;
    }

    void UsbIpVirtualDevices::DetachAllOsmiumPorts()
    {
        DetachPort(m_MousePort);
        DetachPort(m_KeyboardPort);
        DetachPort(m_MicPort);
        DetachPort(m_SpeakerPort);
    }

    namespace
    {
        // Map Windows VK + PS/2 Set 1 scanCode (+ extended flag) to USB HID Keyboard Usage Page 0x07.
        // Returns true if representable on a standard 104-key USB HID keyboard.
        bool MapWinKeyToHid(uint16_t vk, uint16_t scan, bool ext, uint8_t& outModBit, uint8_t& outUsage)
        {
            outModBit = 0;
            outUsage = 0;

            // Handle modifiers explicitly first so left/right distinction is exact.
            switch (vk)
            {
            case VK_LCONTROL: outModBit = 0x01; return true;
            case VK_LSHIFT:   outModBit = 0x02; return true;
            case VK_LMENU:    outModBit = 0x04; return true;
            case VK_LWIN:     outModBit = 0x08; return true;
            case VK_RCONTROL: outModBit = 0x10; return true;
            case VK_RSHIFT:   outModBit = 0x20; return true;
            case VK_RMENU:    outModBit = 0x40; return true;
            case VK_RWIN:     outModBit = 0x80; return true;
            case VK_CONTROL:  outModBit = ext ? 0x10 : 0x01; return true;
            case VK_SHIFT:    outModBit = (scan == 0x36) ? 0x20 : 0x02; return true;
            case VK_MENU:     outModBit = ext ? 0x40 : 0x04; return true;
            case VK_PAUSE:    outUsage = 0x48; return true;
            case VK_NUMLOCK:  outUsage = 0x53; return true;
            case VK_SNAPSHOT: outUsage = 0x46; return true;
            default: break;
            }

            // Layout-independent PS/2 Set 1 scancode mapping (exact match to physical USB keyboard).
            if (scan != 0 && scan <= 0x7F)
            {
                if (ext)
                {
                    switch (scan)
                    {
                    case 0x1C: outUsage = 0x58; return true; // Numpad Enter
                    case 0x1D: outModBit = 0x10; return true; // RCtrl
                    case 0x35: outUsage = 0x54; return true; // Numpad /
                    case 0x37: outUsage = 0x46; return true; // PrintScreen
                    case 0x38: outModBit = 0x40; return true; // RAlt
                    case 0x47: outUsage = 0x4A; return true; // Home
                    case 0x48: outUsage = 0x52; return true; // Arrow Up
                    case 0x49: outUsage = 0x4B; return true; // Page Up
                    case 0x4B: outUsage = 0x50; return true; // Arrow Left
                    case 0x4D: outUsage = 0x4F; return true; // Arrow Right
                    case 0x4F: outUsage = 0x4D; return true; // End
                    case 0x50: outUsage = 0x51; return true; // Arrow Down
                    case 0x51: outUsage = 0x4E; return true; // Page Down
                    case 0x52: outUsage = 0x49; return true; // Insert
                    case 0x53: outUsage = 0x4C; return true; // Delete
                    case 0x5B: outModBit = 0x08; return true; // LWin
                    case 0x5C: outModBit = 0x80; return true; // RWin
                    case 0x5D: outUsage = 0x65; return true; // Apps / Menu
                    default: break;
                    }
                }
                else
                {
                    switch (scan)
                    {
                    case 0x01: outUsage = 0x29; return true; // Esc
                    case 0x02: outUsage = 0x1E; return true; // 1
                    case 0x03: outUsage = 0x1F; return true; // 2
                    case 0x04: outUsage = 0x20; return true; // 3
                    case 0x05: outUsage = 0x21; return true; // 4
                    case 0x06: outUsage = 0x22; return true; // 5
                    case 0x07: outUsage = 0x23; return true; // 6
                    case 0x08: outUsage = 0x24; return true; // 7
                    case 0x09: outUsage = 0x25; return true; // 8
                    case 0x0A: outUsage = 0x26; return true; // 9
                    case 0x0B: outUsage = 0x27; return true; // 0
                    case 0x0C: outUsage = 0x2D; return true; // -
                    case 0x0D: outUsage = 0x2E; return true; // =
                    case 0x0E: outUsage = 0x2A; return true; // Backspace
                    case 0x0F: outUsage = 0x2B; return true; // Tab
                    case 0x10: outUsage = 0x14; return true; // Q
                    case 0x11: outUsage = 0x1A; return true; // W
                    case 0x12: outUsage = 0x08; return true; // E
                    case 0x13: outUsage = 0x15; return true; // R
                    case 0x14: outUsage = 0x17; return true; // T
                    case 0x15: outUsage = 0x1C; return true; // Y
                    case 0x16: outUsage = 0x18; return true; // U
                    case 0x17: outUsage = 0x0C; return true; // I
                    case 0x18: outUsage = 0x12; return true; // O
                    case 0x19: outUsage = 0x13; return true; // P
                    case 0x1A: outUsage = 0x2F; return true; // [
                    case 0x1B: outUsage = 0x30; return true; // ]
                    case 0x1C: outUsage = 0x28; return true; // Enter
                    case 0x1D: outModBit = 0x01; return true; // LCtrl
                    case 0x1E: outUsage = 0x04; return true; // A
                    case 0x1F: outUsage = 0x16; return true; // S
                    case 0x20: outUsage = 0x07; return true; // D
                    case 0x21: outUsage = 0x09; return true; // F
                    case 0x22: outUsage = 0x0A; return true; // G
                    case 0x23: outUsage = 0x0B; return true; // H
                    case 0x24: outUsage = 0x0D; return true; // J
                    case 0x25: outUsage = 0x0E; return true; // K
                    case 0x26: outUsage = 0x0F; return true; // L
                    case 0x27: outUsage = 0x33; return true; // ;
                    case 0x28: outUsage = 0x34; return true; // '
                    case 0x29: outUsage = 0x35; return true; // `
                    case 0x2A: outModBit = 0x02; return true; // LShift
                    case 0x2B: outUsage = 0x31; return true; // Backslash
                    case 0x2C: outUsage = 0x1D; return true; // Z
                    case 0x2D: outUsage = 0x1B; return true; // X
                    case 0x2E: outUsage = 0x06; return true; // C
                    case 0x2F: outUsage = 0x19; return true; // V
                    case 0x30: outUsage = 0x05; return true; // B
                    case 0x31: outUsage = 0x11; return true; // N
                    case 0x32: outUsage = 0x10; return true; // M
                    case 0x33: outUsage = 0x36; return true; // ,
                    case 0x34: outUsage = 0x37; return true; // .
                    case 0x35: outUsage = 0x38; return true; // /
                    case 0x36: outModBit = 0x20; return true; // RShift
                    case 0x37: outUsage = 0x55; return true; // Numpad *
                    case 0x38: outModBit = 0x04; return true; // LAlt
                    case 0x39: outUsage = 0x2C; return true; // Space
                    case 0x3A: outUsage = 0x39; return true; // CapsLock
                    case 0x3B: outUsage = 0x3A; return true; // F1
                    case 0x3C: outUsage = 0x3B; return true; // F2
                    case 0x3D: outUsage = 0x3C; return true; // F3
                    case 0x3E: outUsage = 0x3D; return true; // F4
                    case 0x3F: outUsage = 0x3E; return true; // F5
                    case 0x40: outUsage = 0x3F; return true; // F6
                    case 0x41: outUsage = 0x40; return true; // F7
                    case 0x42: outUsage = 0x41; return true; // F8
                    case 0x43: outUsage = 0x42; return true; // F9
                    case 0x44: outUsage = 0x43; return true; // F10
                    case 0x46: outUsage = 0x47; return true; // ScrollLock
                    case 0x47: outUsage = 0x5F; return true; // Numpad 7
                    case 0x48: outUsage = 0x60; return true; // Numpad 8
                    case 0x49: outUsage = 0x61; return true; // Numpad 9
                    case 0x4A: outUsage = 0x56; return true; // Numpad -
                    case 0x4B: outUsage = 0x5C; return true; // Numpad 4
                    case 0x4C: outUsage = 0x5D; return true; // Numpad 5
                    case 0x4D: outUsage = 0x5E; return true; // Numpad 6
                    case 0x4E: outUsage = 0x57; return true; // Numpad +
                    case 0x4F: outUsage = 0x59; return true; // Numpad 1
                    case 0x50: outUsage = 0x5A; return true; // Numpad 2
                    case 0x51: outUsage = 0x5B; return true; // Numpad 3
                    case 0x52: outUsage = 0x62; return true; // Numpad 0
                    case 0x53: outUsage = 0x63; return true; // Numpad .
                    case 0x56: outUsage = 0x64; return true; // ISO Backslash
                    case 0x57: outUsage = 0x44; return true; // F11
                    case 0x58: outUsage = 0x45; return true; // F12
                    case 0x64: outUsage = 0x68; return true; // F13
                    case 0x65: outUsage = 0x69; return true; // F14
                    case 0x66: outUsage = 0x6A; return true; // F15
                    case 0x67: outUsage = 0x6B; return true; // F16
                    case 0x68: outUsage = 0x6C; return true; // F17
                    case 0x69: outUsage = 0x6D; return true; // F18
                    case 0x6A: outUsage = 0x6E; return true; // F19
                    case 0x6B: outUsage = 0x6F; return true; // F20
                    case 0x6C: outUsage = 0x70; return true; // F21
                    case 0x6D: outUsage = 0x71; return true; // F22
                    case 0x6E: outUsage = 0x72; return true; // F23
                    case 0x76: outUsage = 0x73; return true; // F24
                    default: break;
                    }
                }
            }

            // Fallback to VK mapping when scanCode == 0.
            if (vk >= 'A' && vk <= 'Z') { outUsage = static_cast<uint8_t>(0x04 + (vk - 'A')); return true; }
            if (vk >= '1' && vk <= '9') { outUsage = static_cast<uint8_t>(0x1E + (vk - '1')); return true; }
            if (vk == '0') { outUsage = 0x27; return true; }
            if (vk >= VK_F1 && vk <= VK_F12) { outUsage = static_cast<uint8_t>(0x3A + (vk - VK_F1)); return true; }
            if (vk >= VK_F13 && vk <= VK_F24) { outUsage = static_cast<uint8_t>(0x68 + (vk - VK_F13)); return true; }
            if (vk >= VK_NUMPAD1 && vk <= VK_NUMPAD9) { outUsage = static_cast<uint8_t>(0x59 + (vk - VK_NUMPAD1)); return true; }

            switch (vk)
            {
            case VK_RETURN:     outUsage = ext ? 0x58 : 0x28; return true;
            case VK_ESCAPE:     outUsage = 0x29; return true;
            case VK_BACK:       outUsage = 0x2A; return true;
            case VK_TAB:        outUsage = 0x2B; return true;
            case VK_SPACE:      outUsage = 0x2C; return true;
            case VK_OEM_MINUS:  outUsage = 0x2D; return true;
            case VK_OEM_PLUS:   outUsage = 0x2E; return true;
            case VK_OEM_4:      outUsage = 0x2F; return true;
            case VK_OEM_6:      outUsage = 0x30; return true;
            case VK_OEM_5:      outUsage = 0x31; return true;
            case VK_OEM_1:      outUsage = 0x33; return true;
            case VK_OEM_7:      outUsage = 0x34; return true;
            case VK_OEM_3:      outUsage = 0x35; return true;
            case VK_OEM_COMMA:  outUsage = 0x36; return true;
            case VK_OEM_PERIOD: outUsage = 0x37; return true;
            case VK_OEM_2:      outUsage = 0x38; return true;
            case VK_CAPITAL:    outUsage = 0x39; return true;
            case VK_SCROLL:     outUsage = 0x47; return true;
            case VK_INSERT:     outUsage = 0x49; return true;
            case VK_HOME:       outUsage = 0x4A; return true;
            case VK_PRIOR:      outUsage = 0x4B; return true;
            case VK_DELETE:     outUsage = 0x4C; return true;
            case VK_END:        outUsage = 0x4D; return true;
            case VK_NEXT:       outUsage = 0x4E; return true;
            case VK_RIGHT:      outUsage = 0x4F; return true;
            case VK_LEFT:       outUsage = 0x50; return true;
            case VK_DOWN:       outUsage = 0x51; return true;
            case VK_UP:         outUsage = 0x52; return true;
            case VK_DIVIDE:     outUsage = 0x54; return true;
            case VK_MULTIPLY:   outUsage = 0x55; return true;
            case VK_SUBTRACT:   outUsage = 0x56; return true;
            case VK_ADD:        outUsage = 0x57; return true;
            case VK_NUMPAD0:    outUsage = 0x62; return true;
            case VK_DECIMAL:    outUsage = 0x63; return true;
            case VK_OEM_102:    outUsage = 0x64; return true;
            case VK_APPS:       outUsage = 0x65; return true;
            default:            return false;
            }
        }
    }

    bool UsbIpVirtualDevices::SetVirtualMouseEnabled(bool enabled)
    {
        std::lock_guard<std::mutex> ll(m_LifecycleMutex);
        if (enabled == m_MouseActive.load()) return true;
        if (!enabled)
        {
            m_MouseHidReady.store(false);
            m_MousePendingUrbs.store(0, std::memory_order_relaxed);
            m_MouseOldestReportMs.store(0, std::memory_order_relaxed);
            std::shared_ptr<HidMouseDevice> dev;
            {
                std::lock_guard<std::mutex> dl(m_DeviceMutex);
                dev = m_MouseDev;
            }
            if (dev && m_MouseButtons.exchange(0) != 0)
            {
                VirtualMouseReport rel{};
                rel.buttons = 0;
                dev->EnqueueReport(rel);
                Sleep(15);
            }
            DetachPort(m_MousePort);
            m_MouseActive.store(false);
            return true;
        }
        if (!StartServer()) return false;
        m_MouseHidReady.store(false);
        m_MousePendingUrbs.store(0, std::memory_order_relaxed);
        m_MouseOldestReportMs.store(0, std::memory_order_relaxed);
        {
            std::lock_guard<std::mutex> dl(m_DeviceMutex);
            if (m_MouseDev)
            {
                m_MouseDev->SetHealthTrackers(&m_MouseHidReady, &m_MousePendingUrbs, &m_MouseOldestReportMs,
                                              &m_MouseButtons);
            }
        }
        m_MouseButtons.store(0);
        int port = 0;
        if (!AttachBusId("1-1", true, port))
        {
            return false;
        }
        m_MousePort = port;
        m_MouseActive.store(true);
        return true;
    }

    bool UsbIpVirtualDevices::HasActiveHidConsumer() const
    {
        if (!m_MouseActive.load() || !m_MouseHidReady.load()) return false;
        // If Windows currently has at least one pending EP1 IN URB waiting on our mouse, the HID
        // stack is actively consuming even if the user hasn't moved the mouse for minutes!
        if (m_MousePendingUrbs.load(std::memory_order_relaxed) > 0) return true;
        const uint64_t oldestMs = m_MouseOldestReportMs.load(std::memory_order_relaxed);
        if (oldestMs > 0)
        {
            const uint64_t nowMs = NowMillis();
            if (nowMs > oldestMs && (nowMs - oldestMs) > 600ULL)
            {
                // Undelivered reports have been sitting in queue >600ms with zero EP1 IN URBs
                // (e.g., UAC/secure desktop switch or USB stall); transparently fall back.
                return false;
            }
        }
        return true;
    }

    void UsbIpVirtualDevices::PushMouseDelta(int32_t dx, int32_t dy)
    {
        if (!m_MouseActive.load() || (dx == 0 && dy == 0)) return;
        std::shared_ptr<HidMouseDevice> dev;
        {
            std::lock_guard<std::mutex> dl(m_DeviceMutex);
            dev = m_MouseDev;
        }
        if (!dev) return;

        // Report ID 1 declares native 16-bit signed relative X/Y (-32767..32767); emit a single
        // atomic HID report instead of splitting into 2-16 chunks that artificially queue up behind
        // USB/IP interrupt polling and cause 3D camera trailing lag.
        VirtualMouseReport rpt{};
        rpt.buttons = m_MouseButtons.load();
        rpt.dx = static_cast<int16_t>(std::clamp(dx, -32767, 32767));
        rpt.dy = static_cast<int16_t>(std::clamp(dy, -32767, 32767));
        dev->EnqueueReport(rpt);
    }

    void UsbIpVirtualDevices::PushMouseAbsolute(uint16_t absX, uint16_t absY)
    {
        if (!m_MouseActive.load()) return;
        std::shared_ptr<HidMouseDevice> dev;
        {
            std::lock_guard<std::mutex> dl(m_DeviceMutex);
            dev = m_MouseDev;
        }
        if (!dev) return;
        VirtualMouseReport rpt{};
        rpt.reportId = 2;
        rpt.buttons = 0;
        rpt.absX = std::min<uint16_t>(absX, 32767U);
        rpt.absY = std::min<uint16_t>(absY, 32767U);
        dev->EnqueueReport(rpt);
    }

    void UsbIpVirtualDevices::PushMouseButton(uint8_t buttonMaskBit, bool isDown)
    {
        uint8_t cur = m_MouseButtons.load();
        while (!m_MouseButtons.compare_exchange_weak(
            cur, isDown ? static_cast<uint8_t>(cur | buttonMaskBit) : static_cast<uint8_t>(cur & ~buttonMaskBit)))
        {
        }
        if (!m_MouseActive.load()) return;
        std::shared_ptr<HidMouseDevice> dev;
        {
            std::lock_guard<std::mutex> dl(m_DeviceMutex);
            dev = m_MouseDev;
        }
        if (!dev) return;
        VirtualMouseReport rpt{};
        rpt.buttons = m_MouseButtons.load();
        dev->EnqueueReport(rpt);
    }

    void UsbIpVirtualDevices::PushMouseWheel(int8_t wheel, int8_t hwheel)
    {
        if (!m_MouseActive.load()) return;
        std::shared_ptr<HidMouseDevice> dev;
        {
            std::lock_guard<std::mutex> dl(m_DeviceMutex);
            dev = m_MouseDev;
        }
        if (!dev) return;
        VirtualMouseReport rpt{};
        rpt.buttons = m_MouseButtons.load();
        rpt.wheel = wheel;
        rpt.hwheel = hwheel;
        dev->EnqueueReport(rpt);
    }

    bool UsbIpVirtualDevices::SetVirtualKeyboardEnabled(bool enabled)
    {
        std::lock_guard<std::mutex> ll(m_LifecycleMutex);
        if (enabled == m_KeyboardActive.load()) return true;
        if (!enabled)
        {
            m_KeyboardHidReady.store(false);
            m_KeyboardPendingUrbs.store(0, std::memory_order_relaxed);
            m_KeyboardOldestReportMs.store(0, std::memory_order_relaxed);
            std::shared_ptr<HidKeyboardDevice> dev;
            {
                std::lock_guard<std::mutex> dl(m_DeviceMutex);
                dev = m_KeyboardDev;
            }
            bool hadKeys = false;
            {
                std::lock_guard<std::mutex> kl(m_KbStateMutex);
                hadKeys = (m_KbModifiers != 0 || !m_KbPressedUsages.empty());
                m_KbModifiers = 0;
                m_KbPressedUsages.clear();
            }
            if (dev && hadKeys)
            {
                VirtualKeyboardReport rel{};
                dev->EnqueueReport(rel);
                Sleep(15);
            }
            DetachPort(m_KeyboardPort);
            m_KeyboardActive.store(false);
            return true;
        }
        if (!StartServer()) return false;
        m_KeyboardHidReady.store(false);
        m_KeyboardPendingUrbs.store(0, std::memory_order_relaxed);
        m_KeyboardOldestReportMs.store(0, std::memory_order_relaxed);
        {
            std::lock_guard<std::mutex> kl(m_KbStateMutex);
            m_KbModifiers = 0;
            m_KbPressedUsages.clear();
        }
        {
            std::lock_guard<std::mutex> dl(m_DeviceMutex);
            if (m_KeyboardDev)
            {
                m_KeyboardDev->SetHealthTrackers(&m_KeyboardHidReady, &m_KeyboardPendingUrbs,
                                                 &m_KeyboardOldestReportMs);
            }
        }
        int port = 0;
        if (!AttachBusId("1-4", true, port))
        {
            return false;
        }
        m_KeyboardPort = port;
        m_KeyboardActive.store(true);
        return true;
    }

    bool UsbIpVirtualDevices::HasActiveKeyboardHidConsumer() const
    {
        if (!m_KeyboardActive.load() || !m_KeyboardHidReady.load()) return false;
        if (m_KeyboardPendingUrbs.load(std::memory_order_relaxed) > 0) return true;
        const uint64_t oldestMs = m_KeyboardOldestReportMs.load(std::memory_order_relaxed);
        if (oldestMs > 0)
        {
            const uint64_t nowMs = NowMillis();
            if (nowMs > oldestMs && (nowMs - oldestMs) > 600ULL)
            {
                return false;
            }
        }
        return true;
    }

    bool UsbIpVirtualDevices::CanMapKeyToHid(uint16_t vkCode, uint16_t scanCode, bool isExtended)
    {
        uint8_t mod = 0;
        uint8_t usage = 0;
        return MapWinKeyToHid(vkCode, scanCode, isExtended, mod, usage);
    }

    bool UsbIpVirtualDevices::PushKeyEvent(uint16_t vkCode, uint16_t scanCode, bool isExtended, bool isDown)
    {
        if (!m_KeyboardActive.load()) return false;
        uint8_t modBit = 0;
        uint8_t usage = 0;
        if (!MapWinKeyToHid(vkCode, scanCode, isExtended, modBit, usage))
        {
            return false;
        }

        std::shared_ptr<HidKeyboardDevice> dev;
        {
            std::lock_guard<std::mutex> dl(m_DeviceMutex);
            dev = m_KeyboardDev;
        }
        if (!dev) return false;

        VirtualKeyboardReport rpt{};
        {
            std::lock_guard<std::mutex> kl(m_KbStateMutex);
            if (modBit != 0)
            {
                if (isDown) m_KbModifiers |= modBit;
                else m_KbModifiers &= static_cast<uint8_t>(~modBit);
            }
            if (usage != 0)
            {
                auto it = std::find(m_KbPressedUsages.begin(), m_KbPressedUsages.end(), usage);
                if (isDown)
                {
                    if (it == m_KbPressedUsages.end())
                    {
                        if (m_KbPressedUsages.size() >= 6)
                        {
                            m_KbPressedUsages.erase(m_KbPressedUsages.begin());
                        }
                        m_KbPressedUsages.push_back(usage);
                    }
                }
                else if (it != m_KbPressedUsages.end())
                {
                    m_KbPressedUsages.erase(it);
                }
            }
            rpt.modifiers = m_KbModifiers;
            for (size_t i = 0; i < m_KbPressedUsages.size() && i < 6; ++i)
            {
                rpt.keys[i] = m_KbPressedUsages[i];
            }
        }
        dev->EnqueueReport(rpt);
        return true;
    }

    void UsbIpVirtualDevices::ReleaseAllVirtualInputs()
    {
        std::shared_ptr<HidMouseDevice> mouseDev;
        std::shared_ptr<HidKeyboardDevice> kbDev;
        {
            std::lock_guard<std::mutex> dl(m_DeviceMutex);
            mouseDev = m_MouseDev;
            kbDev = m_KeyboardDev;
        }
        if (mouseDev && m_MouseActive.load() && m_MouseButtons.exchange(0) != 0)
        {
            VirtualMouseReport rel{};
            mouseDev->EnqueueReport(rel);
        }
        bool hadKeys = false;
        {
            std::lock_guard<std::mutex> kl(m_KbStateMutex);
            hadKeys = (m_KbModifiers != 0 || !m_KbPressedUsages.empty());
            m_KbModifiers = 0;
            m_KbPressedUsages.clear();
        }
        if (kbDev && m_KeyboardActive.load() && hadKeys)
        {
            VirtualKeyboardReport rel{};
            kbDev->EnqueueReport(rel);
        }
    }

    bool UsbIpVirtualDevices::SetVirtualMicEnabled(bool enabled)
    {
        return SetVirtualMicPresence(enabled, enabled);
    }

    bool UsbIpVirtualDevices::SetVirtualMicPresence(bool attachDevice, bool routeDefaultCapture)
    {
        std::lock_guard<std::mutex> ll(m_LifecycleMutex);
        if (!attachDevice)
        {
            RestoreDefaultCaptureDevice();
            DetachPort(m_MicPort);
            m_MicAttached.store(false);
            m_MicActive.store(false);
            return true;
        }

        bool newlyAttached = false;
        if (m_MicPort <= 0)
        {
            int port = 0;
            if (!AttachBusId("1-2", false, port))
            {
                m_MicAttached.store(false);
                m_MicActive.store(false);
                return false;
            }
            m_MicPort = port;
            m_MicAttached.store(true);
            newlyAttached = true;
        }

        if (routeDefaultCapture)
        {
            if (m_MicActive.load()) return true;
            if (!SwitchDefaultCaptureToVirtualMic())
            {
                // Keep the virtual microphone attached instead of detaching it so apps / voice keyboards
                // can still select it manually or receive audio once Windows PnP finishes enumerating.
                OSM_LOG_WARN("SetVirtualMicPresence: could not auto-switch default capture; keeping virtual mic port %d attached", m_MicPort);
                std::wstring virtId = FindVirtualAudioEndpointId(L"Osmium Virtual Microphone", true);
                if (!virtId.empty())
                {
                    EnsureEndpointUnmutedFullVolume(virtId);
                }
                m_MicActive.store(true);
                return true;
            }
            m_MicActive.store(true);
            return true;
        }

        // Keep Osmium Virtual Microphone attached and visible in Windows Sound Input
        // (ready for instant routing or manual per-app selection) without overriding the
        // host's default capture device while client mic forwarding is turned off.
        if (m_MicActive.exchange(false))
        {
            RestoreDefaultCaptureDevice();
        }
        if (newlyAttached)
        {
            // Short bounded standby check (500ms max instead of 3.5s); when the user later enables
            // client mic forwarding, SwitchDefaultCaptureToVirtualMic() guarantees unmuted full volume.
            for (int i = 0; i < 10; ++i)
            {
                std::wstring virtId = FindVirtualAudioEndpointId(L"Osmium Virtual Microphone", true);
                if (!virtId.empty())
                {
                    EnsureEndpointUnmutedFullVolume(virtId);
                    OSM_LOG_INFO("Osmium Virtual Microphone attached in standby mode (endpoint ready)");
                    break;
                }
                Sleep(50);
            }
        }
        return true;
    }

    void UsbIpVirtualDevices::PushMicPcm48kStereo(const int16_t* samples, size_t frameCount)
    {
        if (!m_MicActive.load() && !m_MicAttached.load()) return;
        std::shared_ptr<UacMicDevice> dev;
        {
            std::lock_guard<std::mutex> dl(m_DeviceMutex);
            dev = m_MicDev;
        }
        if (dev)
        {
            dev->PushPcm(samples, frameCount);
        }
    }

    std::wstring UsbIpVirtualDevices::FindVirtualAudioEndpointId(const wchar_t* friendlyMatch, bool isCapture)
    {
        HRESULT hrCom = CoInitializeEx(nullptr, COINIT_MULTITHREADED);
        std::wstring result;
        bool wasDisabled = false;
        const wchar_t* vidPidHint = isCapture ? L"VID_FFFF&PID_CA02" : L"VID_FFFF&PID_CA03";
        auto containsCaseInsensitive = [](const wchar_t* haystack, const wchar_t* needle) -> bool
        {
            if (!haystack || !needle || !*needle) return false;
            std::wstring h(haystack);
            std::wstring n(needle);
            std::transform(h.begin(), h.end(), h.begin(), ::towupper);
            std::transform(n.begin(), n.end(), n.begin(), ::towupper);
            return h.find(n) != std::wstring::npos;
        };
        {
            ComPtr<IMMDeviceEnumerator> en;
            if (SUCCEEDED(CoCreateInstance(__uuidof(MMDeviceEnumerator), nullptr, CLSCTX_ALL, IID_PPV_ARGS(&en))))
            {
                ComPtr<IMMDeviceCollection> col;
                if (SUCCEEDED(en->EnumAudioEndpoints(
                        isCapture ? eCapture : eRender,
                        DEVICE_STATE_ACTIVE | DEVICE_STATE_DISABLED,
                        &col)))
                {
                    UINT count = 0;
                    col->GetCount(&count);
                    for (UINT i = 0; i < count; ++i)
                    {
                        ComPtr<IMMDevice> dev;
                        if (FAILED(col->Item(i, &dev))) continue;
                        DWORD state = 0;
                        dev->GetState(&state);
                        ComPtr<IPropertyStore> ps;
                        if (FAILED(dev->OpenPropertyStore(STGM_READ, &ps))) continue;
                        bool matched = false;
                        PROPVARIANT pv{};
                        PropVariantInit(&pv);
                        if (SUCCEEDED(ps->GetValue(PKEY_Device_FriendlyName, &pv)) && pv.vt == VT_LPWSTR && pv.pwszVal)
                        {
                            if (wcsstr(pv.pwszVal, friendlyMatch) != nullptr)
                            {
                                matched = true;
                            }
                        }
                        PropVariantClear(&pv);

                        if (!matched)
                        {
                            PROPVARIANT pvInst{};
                            PropVariantInit(&pvInst);
                            if (SUCCEEDED(ps->GetValue(PKEY_Device_InstanceId, &pvInst)) &&
                                pvInst.vt == VT_LPWSTR && pvInst.pwszVal &&
                                containsCaseInsensitive(pvInst.pwszVal, vidPidHint))
                            {
                                matched = true;
                            }
                            PropVariantClear(&pvInst);
                        }

                        if (!matched)
                        {
                            PROPVARIANT pvDesc{};
                            PropVariantInit(&pvDesc);
                            if (SUCCEEDED(ps->GetValue(PKEY_Device_DeviceDesc, &pvDesc)) &&
                                pvDesc.vt == VT_LPWSTR && pvDesc.pwszVal &&
                                wcsstr(pvDesc.pwszVal, friendlyMatch) != nullptr)
                            {
                                matched = true;
                            }
                            PropVariantClear(&pvDesc);
                        }

                        if (matched)
                        {
                            LPWSTR id = nullptr;
                            if (SUCCEEDED(dev->GetId(&id)) && id)
                            {
                                result = id;
                                wasDisabled = (state == DEVICE_STATE_DISABLED);
                                CoTaskMemFree(id);
                            }
                        }
                        if (!result.empty() && !wasDisabled) break;
                    }
                }
            }
            if (!result.empty() && wasDisabled)
            {
                ComPtr<IPolicyConfigShim> policy;
                if (SUCCEEDED(CoCreateInstance(kClsidPolicyConfigClient, nullptr, CLSCTX_ALL, kIidPolicyConfig,
                                               reinterpret_cast<void**>(policy.GetAddressOf()))))
                {
                    policy->SetEndpointVisibility(result.c_str(), TRUE);
                    OSM_LOG_INFO("Re-enabled disabled virtual audio endpoint: %ls", friendlyMatch);
                }
            }
        }
        if (SUCCEEDED(hrCom)) CoUninitialize();
        return result;
    }

    bool UsbIpVirtualDevices::SetDefaultAudioEndpointForRole(const std::wstring& deviceId, int role)
    {
        if (deviceId.empty()) return false;
        HRESULT hrCom = CoInitializeEx(nullptr, COINIT_MULTITHREADED);
        bool ok = false;
        {
            ComPtr<IPolicyConfigShim> policy;
            if (SUCCEEDED(
                CoCreateInstance(kClsidPolicyConfigClient, nullptr, CLSCTX_ALL, kIidPolicyConfig,
                                 reinterpret_cast<void**>(policy.GetAddressOf()))))
            {
                ok = SUCCEEDED(policy->SetDefaultEndpoint(deviceId.c_str(), static_cast<ERoleShim>(role)));
            }
        }
        if (SUCCEEDED(hrCom)) CoUninitialize();
        return ok;
    }

    bool UsbIpVirtualDevices::SetDefaultAudioEndpoint(const std::wstring& deviceId)
    {
        if (deviceId.empty()) return false;
        HRESULT hrCom = CoInitializeEx(nullptr, COINIT_MULTITHREADED);
        bool ok = false;
        {
            ComPtr<IPolicyConfigShim> policy;
            if (SUCCEEDED(
                CoCreateInstance(kClsidPolicyConfigClient, nullptr, CLSCTX_ALL, kIidPolicyConfig,
                                 reinterpret_cast<void**>(policy.GetAddressOf()))))
            {
                HRESULT h1 = policy->SetDefaultEndpoint(deviceId.c_str(), eConsoleRole);
                HRESULT h2 = policy->SetDefaultEndpoint(deviceId.c_str(), eMultimediaRole);
                HRESULT h3 = policy->SetDefaultEndpoint(deviceId.c_str(), eCommunicationsRole);
                ok = SUCCEEDED(h1) || SUCCEEDED(h2) || SUCCEEDED(h3);
            }
        }
        if (SUCCEEDED(hrCom)) CoUninitialize();
        return ok;
    }

    void UsbIpVirtualDevices::EnsureEndpointUnmutedFullVolume(const std::wstring& deviceId)
    {
        if (deviceId.empty()) return;
        HRESULT hrCom = CoInitializeEx(nullptr, COINIT_MULTITHREADED);
        {
            ComPtr<IMMDeviceEnumerator> en;
            ComPtr<IMMDevice> dev;
            ComPtr<IAudioEndpointVolume> epVol;
            if (SUCCEEDED(CoCreateInstance(__uuidof(MMDeviceEnumerator), nullptr, CLSCTX_ALL, IID_PPV_ARGS(&en))) &&
                SUCCEEDED(en->GetDevice(deviceId.c_str(), &dev)) && dev &&
                SUCCEEDED(dev->Activate(__uuidof(IAudioEndpointVolume), CLSCTX_ALL, nullptr,
                                        reinterpret_cast<void**>(epVol.GetAddressOf()))) && epVol)
            {
                epVol->SetMute(FALSE, nullptr);
                epVol->SetMasterVolumeLevelScalar(1.0f, nullptr);
            }
        }
        if (SUCCEEDED(hrCom)) CoUninitialize();
    }

    bool UsbIpVirtualDevices::SwitchDefaultCaptureToVirtualMic()
    {
        std::lock_guard<std::mutex> lock(m_AudioPolicyMutex);
        HRESULT hrCom = CoInitializeEx(nullptr, COINIT_MULTITHREADED);
        {
            ComPtr<IMMDeviceEnumerator> en;
            if (SUCCEEDED(CoCreateInstance(__uuidof(MMDeviceEnumerator), nullptr, CLSCTX_ALL, IID_PPV_ARGS(&en))))
            {
                const ERole roles[3] = {eConsole, eMultimedia, eCommunications};
                for (int r = 0; r < 3; ++r)
                {
                    if (!m_OriginalCaptureIds[r].empty()) continue;
                    ComPtr<IMMDevice> def;
                    if (SUCCEEDED(en->GetDefaultAudioEndpoint(eCapture, roles[r], &def)) && def)
                    {
                        LPWSTR id = nullptr;
                        if (SUCCEEDED(def->GetId(&id)) && id)
                        {
                            m_OriginalCaptureIds[r] = id;
                            CoTaskMemFree(id);
                        }
                    }
                }
            }
        }
        if (SUCCEEDED(hrCom)) CoUninitialize();

        std::wstring virtId;
        for (int i = 0; i < 75; ++i)
        {
            virtId = FindVirtualAudioEndpointId(L"Osmium Virtual Microphone", true);
            if (!virtId.empty()) break;
            Sleep(120);
        }
        if (virtId.empty())
        {
            OSM_LOG_WARN("Osmium Virtual Microphone endpoint did not appear within timeout");
            return false;
        }

        for (int r = 0; r < 3; ++r)
        {
            if (m_OriginalCaptureIds[r] == virtId) m_OriginalCaptureIds[r].clear();
        }
        EnsureEndpointUnmutedFullVolume(virtId);
        if (SetDefaultAudioEndpoint(virtId))
        {
            m_DefaultCaptureSwitched.store(true);
            OSM_LOG_INFO("Switched host default capture endpoint to Osmium Virtual Microphone");
            return true;
        }
        return false;
    }

    void UsbIpVirtualDevices::RestoreDefaultCaptureDevice()
    {
        std::lock_guard<std::mutex> lock(m_AudioPolicyMutex);
        if (m_DefaultCaptureSwitched.exchange(false))
        {
            bool anyRestored = false;
            for (int r = 0; r < 3; ++r)
            {
                if (!m_OriginalCaptureIds[r].empty())
                {
                    anyRestored = SetDefaultAudioEndpointForRole(m_OriginalCaptureIds[r], r) || anyRestored;
                }
            }
            if (anyRestored) OSM_LOG_INFO("Restored original host default capture endpoint(s)");
        }
        for (int r = 0; r < 3; ++r) m_OriginalCaptureIds[r].clear();
    }

    bool UsbIpVirtualDevices::SwitchDefaultPlaybackToVirtualSpeaker()
    {
        std::lock_guard<std::mutex> lock(m_AudioPolicyMutex);
        HRESULT hrCom = CoInitializeEx(nullptr, COINIT_MULTITHREADED);
        {
            ComPtr<IMMDeviceEnumerator> en;
            if (SUCCEEDED(CoCreateInstance(__uuidof(MMDeviceEnumerator), nullptr, CLSCTX_ALL, IID_PPV_ARGS(&en))))
            {
                const ERole roles[3] = {eConsole, eMultimedia, eCommunications};
                for (int r = 0; r < 3; ++r)
                {
                    if (!m_OriginalRenderIds[r].empty()) continue;
                    ComPtr<IMMDevice> def;
                    if (SUCCEEDED(en->GetDefaultAudioEndpoint(eRender, roles[r], &def)) && def)
                    {
                        LPWSTR id = nullptr;
                        if (SUCCEEDED(def->GetId(&id)) && id)
                        {
                            m_OriginalRenderIds[r] = id;
                            CoTaskMemFree(id);
                        }
                    }
                }
            }
        }
        if (SUCCEEDED(hrCom)) CoUninitialize();

        std::wstring virtId;
        for (int i = 0; i < 75; ++i)
        {
            virtId = FindVirtualAudioEndpointId(L"Osmium Virtual Speaker", false);
            if (!virtId.empty()) break;
            Sleep(120);
        }
        if (virtId.empty())
        {
            OSM_LOG_WARN("Osmium Virtual Speaker endpoint did not appear within timeout");
            return false;
        }

        for (int r = 0; r < 3; ++r)
        {
            if (m_OriginalRenderIds[r] == virtId) m_OriginalRenderIds[r].clear();
        }
        EnsureEndpointUnmutedFullVolume(virtId);
        if (SetDefaultAudioEndpoint(virtId))
        {
            m_DefaultRenderSwitched.store(true);
            OSM_LOG_INFO("Switched host default playback endpoint to Osmium Virtual Speaker");
            return true;
        }
        return false;
    }

    void UsbIpVirtualDevices::RestoreDefaultPlaybackDevice()
    {
        std::lock_guard<std::mutex> lock(m_AudioPolicyMutex);
        if (m_DefaultRenderSwitched.exchange(false))
        {
            bool anyRestored = false;
            for (int r = 0; r < 3; ++r)
            {
                if (!m_OriginalRenderIds[r].empty())
                {
                    anyRestored = SetDefaultAudioEndpointForRole(m_OriginalRenderIds[r], r) || anyRestored;
                }
            }
            if (anyRestored) OSM_LOG_INFO("Restored original host default playback endpoint(s)");
        }
        for (int r = 0; r < 3; ++r) m_OriginalRenderIds[r].clear();
    }

    bool UsbIpVirtualDevices::SetVirtualSpeakerEnabled(bool enabled)
    {
        std::lock_guard<std::mutex> ll(m_LifecycleMutex);
        if (enabled == m_SpeakerActive.load()) return true;
        if (!enabled)
        {
            RestoreDefaultPlaybackDevice();
            DetachPort(m_SpeakerPort);
            m_SpeakerActive.store(false);
            return true;
        }

        int port = 0;
        if (!AttachBusId("1-3", false, port))
        {
            return false;
        }
        m_SpeakerPort = port;
        if (!SwitchDefaultPlaybackToVirtualSpeaker())
        {
            OSM_LOG_WARN("SetVirtualSpeakerEnabled: virtual speaker endpoint did not come online; rolling back port %d", port);
            DetachPort(m_SpeakerPort);
            m_SpeakerActive.store(false);
            return false;
        }
        m_SpeakerActive.store(true);
        return true;
    }

    size_t UsbIpVirtualDevices::PopSpeakerPcm48kStereo(int16_t* outSamples, size_t maxFrames)
    {
        if (!m_SpeakerActive.load()) return 0;
        std::shared_ptr<UacSpeakerDevice> dev;
        {
            std::lock_guard<std::mutex> dl(m_DeviceMutex);
            dev = m_SpeakerDev;
        }
        if (!dev) return 0;
        return dev->PopPcm(outSamples, maxFrames);
    }
}
