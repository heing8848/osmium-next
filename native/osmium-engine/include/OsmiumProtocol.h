#pragma once

#include <stddef.h>
#include <stdint.h>

namespace osmium::proto
{
    constexpr uint8_t kMagic[4] = {'O', 'S', 'M', '1'};
    constexpr uint8_t kVersion = 2;

    enum class WireMsgType : uint8_t
    {
        StunReq = 0x01,
        StunResp = 0x02,
        Punch = 0x06,
        PunchAck = 0x07,
        PathProbe = 0x08,
        PathProbeAck = 0x09,
        EncryptedData = 0x10,
        PlainData = 0x11
    };

    enum class PeerRole : uint8_t
    {
        Client = 1,
        Host = 2
    };

    enum class AppPacketType : uint8_t
    {
        AuthRequest = 0x10,
        AuthResponse = 0x11,
        Ping = 0x12,
        Pong = 0x13,
        Disconnect = 0x14,

        VideoChunk = 0x20,
        VideoIdrRequest = 0x21,
        AudioFrame = 0x22,
        ClientMicAudioFrame = 0x23,
        AudioPing = 0x24,
        AudioPong = 0x25,
        AudioControl = 0x26,
        VideoKeyChunkNack = 0x27,
        VideoFecChunk = 0x28,

        InputKey = 0x30,
        InputMouseMove = 0x31,
        InputMouseButton = 0x32,
        InputMouseWheel = 0x33,
        InputUnicodeText = 0x34,
        InputGamepad = 0x35,
        ControlFeedback = 0x36,
        InputTouch = 0x37,

        ControlSwitchDisplay = 0x38,
        ControlVideoParams = 0x39,
        ControlMouseMode = 0x3A,
        ControlTextFocus = 0x3B,
        ControlVirtualAudio = 0x3C,
        ControlSystemAction = 0x3D,
        HostTextFocus = 0x3E,
        HostStatusJson = 0x3F,
        AuxData = 0x40,
        InputStateSync = 0x41,
        ControlVirtualDisplay = 0x42,
        HostCursorShape = 0x43,
        KcpSegment = 0x50
    };

    enum class VideoCodecId : uint8_t
    {
        H264 = 1,
        HEVC = 2,
        AV1 = 3
    };

    constexpr uint8_t kVideoFlagHdr = 0x01;
    constexpr uint8_t kVideoFlagYuv444 = 0x02;
    constexpr uint8_t kAppFlagHasActionSeq = 0x01;
    // Ping telemetry packed into PingPongPayload::hdr (zero wire-format break,
    // bit 0 always 0 so legacy hosts never misread it as kAppFlagHasActionSeq):
    //   hdr.flags    = kPingFlagHasTelemetry | ((min(lossStep02Pct, 63)) << 1)  (0.2% units, 0..12.6%)
    //   hdr.reserved = min(lastRttMs, 65535)
    constexpr uint8_t kPingFlagHasTelemetry = 0x80;
    // Capability bits carried in AuthRequestPayload::hdr.flags (client) and AuthResponsePayload::hdr.flags
    // (host). Legacy peers send zero and ignore them. Bit 0 stays clear: hosts read it as
    // kAppFlagHasActionSeq on other packet types.
    constexpr uint8_t kPeerCapVideoFec = 0x80;
    constexpr uint8_t kPeerCapInputStateSync = 0x40;
    constexpr uint8_t kPeerCapCursorStream = 0x20;
    // Standalone File-Transfer / Aux-Only channel: host runs headless AuxData loop with zero
    // DXGI capture, zero video encoding, zero audio capture, zero virtual display, and zero HID/input.
    constexpr uint8_t kPeerCapAuxOnly = 0x10;
    constexpr uint8_t kLocalPeerCaps = kPeerCapVideoFec | kPeerCapInputStateSync | kPeerCapCursorStream;

    constexpr uint8_t kCursorFlagVisible = 0x01;
    constexpr uint8_t kCursorFlagHasImage = 0x02;
    constexpr uint8_t kCursorFlagLocked3D = 0x04;
    constexpr uint8_t kCursorFlagUseVideoCursor = 0x08;
    constexpr uint8_t kCursorFlagRleCompressed = 0x10;

    // AudioFrameHeader::hdr.flags bits (protocol v2, independent audio transport)
    constexpr uint8_t kAudioFlagStreamStart = 0x01;
    constexpr uint8_t kAudioFlagSilenceEnd = 0x02;
    constexpr uint8_t kAudioFlagHasPrevRedundant = 0x04;
    // AudioFrameHeader::codecFlags bits
    constexpr uint8_t kAudioCodecFlagOpusAudioMode = 0x01;
    // AudioPingPongPayload::hdr.flags bits
    constexpr uint8_t kAudioPingFlagHasTelemetry = 0x01;

    enum class MouseModeId : int32_t
    {
        HostMouse = 0,
        VirtualMouse = 1,
        SmartMode = 2
    };

    enum class SystemActionId : int32_t
    {
        SendCtrlAltDel = 1,
        OpenTaskManager = 2,
        LockWorkstation = 3,
        InstallVirtualDrivers = 4,
        UninstallVirtualDrivers = 5,
        EnablePrivacyScreen = 6,
        DisablePrivacyScreen = 7,
        RestartHost = 8,
        ShutdownHost = 9,
        EnableTabletKeyboard = 10,
        DisableTabletKeyboard = 11
    };

#pragma pack(push, 1)

    struct EncryptedFrameHeader
    {
        uint8_t magic[4];
        uint8_t version;
        uint8_t msgType;
        uint16_t flags;
        uint32_t sequence;
        uint8_t nonce[12];
        uint8_t tag[16];
    };

    struct AppPacketHeader
    {
        uint8_t type;
        uint8_t flags;
        uint16_t reserved;
    };

    struct AuthRequestPayload
    {
        AppPacketHeader hdr;
        uint8_t authTag[32];
        int32_t desiredWidth;
        int32_t desiredHeight;
        int32_t desiredFps;
        int32_t desiredBitrateKbps;
        int32_t codecPreference;
        int32_t enableHdr;
    };

    struct AuthResponsePayload
    {
        AppPacketHeader hdr;
        int32_t accepted;
        int32_t errorCode;
        char message[96];
    };

    struct PingPongPayload
    {
        AppPacketHeader hdr;
        uint64_t timestampUs;
        uint64_t hostTimeUs;
    };

    struct VideoChunkHeader
    {
        AppPacketHeader hdr;
        uint32_t frameId;
        uint16_t chunkIndex;
        uint16_t totalChunks;
        uint8_t codecId;
        uint8_t isKeyFrame;
        uint16_t width;
        uint16_t height;
        uint8_t colorFlags;
        uint8_t reserved3;
        uint64_t captureTimeUs;
    };

    constexpr uint16_t kMaxNackChunksPerPacket = 64;

    struct VideoKeyChunkNackPayload
    {
        AppPacketHeader hdr;
        uint32_t frameId;
        uint16_t totalChunks;
        uint16_t missingCount;
        uint16_t missingIndices[kMaxNackChunksPerPacket];
    };

    constexpr size_t kVideoKeyChunkNackHeaderSize = sizeof(AppPacketHeader) + 8;

    // Reed-Solomon parity shard for one FEC block of a video frame (see OsmiumFec.h). Data shards
    // stay ordinary VideoChunk packets, so clients that ignore this type keep working unchanged.
    // Block b covers data chunks [blockStart, blockStart + blockDataCount); every data shard is
    // shardBytes long, the frame's final chunk zero-padded. Frame metadata is repeated so a frame
    // whose first data chunk was lost can still be created and rebuilt from parity.
    struct VideoFecHeader
    {
        AppPacketHeader hdr;
        uint32_t frameId;
        uint16_t totalChunks;
        uint16_t blockStart;
        uint8_t blockDataCount;
        uint8_t blockParityCount;
        uint8_t parityIndex;
        uint8_t codecId;
        uint8_t isKeyFrame;
        uint8_t colorFlags;
        uint16_t width;
        uint16_t height;
        uint16_t shardBytes;
        uint32_t frameBytes;
        uint64_t captureTimeUs;
    };

    struct AudioFrameHeader
    {
        AppPacketHeader hdr;
        uint32_t sequence;
        uint64_t captureTimeUs;
        uint16_t sampleRate;
        uint8_t channels;
        uint8_t codecFlags;
        uint16_t sampleCount;
        uint16_t payloadBytes;
        uint16_t redundantBytes;
        uint16_t reserved2;
    };

    struct AudioPingPongPayload
    {
        AppPacketHeader hdr;
        uint64_t clientTimeUs;
        uint64_t hostTimeUs;
        uint16_t audioLossPermille;
        uint16_t playoutBufferMs;
    };

    struct AudioControlPayload
    {
        AppPacketHeader hdr;
        uint8_t muted;
        uint8_t qualityPreset;
        uint16_t targetBitrateKbps;
    };

    struct InputKeyPayload
    {
        AppPacketHeader hdr;
        uint16_t vkCode;
        uint16_t scanCode;
        uint8_t isDown;
        uint8_t isExtended;
        uint16_t reserved2;
    };

    struct InputMouseMovePayload
    {
        AppPacketHeader hdr;
        uint8_t isAbsolute;
        uint8_t reserved2[3];
        float xOrDeltaX;
        float yOrDeltaY;
    };

    struct InputMouseButtonPayload
    {
        AppPacketHeader hdr;
        uint8_t button;
        uint8_t isDown;
        uint16_t reserved2;
    };

    struct InputMouseWheelPayload
    {
        AppPacketHeader hdr;
        int16_t deltaX;
        int16_t deltaY;
    };

    enum class ControlFeedbackStatus : uint8_t
    {
        Failed = 0,
        Applied = 1
    };

    // Application-level acknowledgement for an input packet carrying
    // AppPacketHeader::reserved as its actionSeq (zero is never acknowledged).
    struct ControlFeedbackPayload
    {
        AppPacketHeader hdr;
        uint16_t actionSeq;
        uint8_t status;
        uint8_t reserved2;
    };

    // Client's full held-input state, sent periodically over raw UDP (independent of the KCP
    // control lane). lastActionSeq is the newest action sequence the client had allocated when the
    // snapshot was taken; the host applies it (release-only) unless it already executed a newer
    // action, so a lost or stalled key/button-up can never leave the host stuck.
    struct InputStateSyncPayload
    {
        AppPacketHeader hdr;
        uint16_t lastActionSeq;
        uint8_t mouseButtons; // bit (n-1) set while InputMouseButtonPayload::button n is held
        uint8_t reserved2;
        uint8_t heldKeys[32]; // bitmap of held VK codes
    };

    struct InputGamepadPayload
    {
        AppPacketHeader hdr;
        uint8_t controllerIndex;
        uint8_t connected;
        uint16_t buttonsMask;
        uint8_t leftTrigger;
        uint8_t rightTrigger;
        int16_t leftThumbX;
        int16_t leftThumbY;
        int16_t rightThumbX;
        int16_t rightThumbY;
    };

    enum class TouchPhase : uint8_t
    {
        Down = 1,
        Move = 2,
        Up = 3,
        Cancel = 4
    };

    constexpr uint8_t kMaxTouchContacts = 10;

    struct InputTouchContact
    {
        uint8_t id;
        uint8_t phase;
        uint16_t reserved;
        float x;
        float y;
    };

    struct InputTouchPayload
    {
        AppPacketHeader hdr;
        uint8_t count;
        uint8_t reserved2;
        uint16_t seq;
        InputTouchContact contacts[kMaxTouchContacts];
    };

    constexpr size_t kInputTouchHeaderSize = sizeof(AppPacketHeader) + 4;

    struct ControlSwitchDisplayPayload
    {
        AppPacketHeader hdr;
        int32_t displayIndex;
    };

    struct ControlVideoParamsPayload
    {
        AppPacketHeader hdr;
        int32_t targetWidth;
        int32_t targetHeight;
        int32_t fps;
        int32_t bitrateKbps;
        int32_t enableHdr;
        int32_t enableYuv444;
    };

    struct ControlMouseModePayload
    {
        AppPacketHeader hdr;
        int32_t mouseMode;
        int32_t hideHostCursor;
        int32_t reserved2;
    };

    struct ControlVirtualAudioPayload
    {
        AppPacketHeader hdr;
        int32_t virtualSpeakerEnabled;
        int32_t virtualMicEnabled;
    };

    struct ControlSystemActionPayload
    {
        AppPacketHeader hdr;
        int32_t action;
    };

    struct ControlTextFocusPayload
    {
        AppPacketHeader hdr;
        int32_t enabled;
    };

    struct ControlVirtualDisplayPayload
    {
        AppPacketHeader hdr;
        uint8_t enabled;
        uint8_t makePrimary;
        uint8_t isolateInput;
        uint8_t orientation; // 0=Landscape, 1=Portrait(90), 2=LandscapeFlipped(180), 3=PortraitFlipped(270)
        int32_t width;
        int32_t height;
        int32_t refreshRate;
        int32_t dpiScalePercent;
    };

    struct HostTextFocusPayload
    {
        AppPacketHeader hdr;
        uint8_t active;
        uint8_t hasRect;
        uint16_t serial;
        float x;
        float y;
        float w;
        float h;
    };

    // Real-time host cursor shape & visibility stream (mirrors UU Remote's cursor_state_sender):
    // carries visibility, 3D-lock state, normalized host cursor coordinates, and optional
    // premultiplied BGRA (or RLE-compressed BGRA) pixel data for zero-latency custom game cursors.
    struct HostCursorShapeHeader
    {
        AppPacketHeader hdr;
        uint8_t cursorFlags;
        uint8_t reserved2;
        uint16_t width;
        uint16_t height;
        int16_t hotX;
        int16_t hotY;
        uint16_t nativeWidth;
        uint16_t nativeHeight;
        uint16_t hostDispW;
        uint16_t hostDispH;
        uint32_t shapeHash;
        float normX;
        float normY;
        uint32_t payloadBytes;
    };

#pragma pack(pop)

    constexpr size_t kMaxVideoChunkPayload = 1240;
    constexpr size_t kMaxLanVideoChunkPayload = 1380;
    constexpr size_t kMaxWanVideoChunkPayload = 1152;
    // Tailscale TUN MTU is 1280 bytes; matching WAN payload (1152B) keeps inner IPv6+UDP+FEC at
    // 1276 bytes (<= 1280B TUN MTU, zero inner fragmentation) while cutting Tailscale PPS by ~11%.
    constexpr size_t kMaxTailscaleVideoChunkPayload = 1152;
    constexpr size_t kMaxRelayVideoChunkPayload = 16384;
    static_assert(kMaxWanVideoChunkPayload + sizeof(EncryptedFrameHeader) + sizeof(VideoChunkHeader) + 48 <= 1280,
                  "WAN video datagrams must fit the minimum IPv6 MTU");
    static_assert(kMaxWanVideoChunkPayload + sizeof(EncryptedFrameHeader) + sizeof(VideoFecHeader) + 48 <= 1280,
                  "WAN FEC parity datagrams must fit the minimum IPv6 MTU");
    static_assert(kMaxTailscaleVideoChunkPayload + sizeof(EncryptedFrameHeader) + sizeof(VideoFecHeader) + 48 <= 1280,
                  "Tailscale video/FEC datagrams must fit the 1280-byte WireGuard TUN MTU");
    static_assert(kMaxLanVideoChunkPayload + sizeof(EncryptedFrameHeader) + sizeof(VideoFecHeader) + 28 <= 1500,
                  "LAN FEC parity datagrams must fit a 1500-byte IPv4 MTU");
    constexpr size_t kMaxAuxDataPayload = 32768;

    constexpr uint32_t kKcpConvControl = 1;
    constexpr uint32_t kKcpConvAux = 2;
    constexpr uint32_t kKcpMtu = 1180;

    inline uint32_t SelectKcpChannel(AppPacketType type, const void* payload, size_t len)
    {
        switch (type)
        {
        case AppPacketType::InputKey:
        case AppPacketType::InputMouseButton:
        case AppPacketType::InputMouseWheel:
        case AppPacketType::InputUnicodeText:
        case AppPacketType::ControlSwitchDisplay:
        case AppPacketType::ControlVideoParams:
        case AppPacketType::ControlMouseMode:
        case AppPacketType::ControlTextFocus:
        case AppPacketType::ControlVirtualAudio:
        case AppPacketType::ControlSystemAction:
        case AppPacketType::ControlVirtualDisplay:
        case AppPacketType::AudioControl:
        case AppPacketType::ControlFeedback:
        case AppPacketType::HostTextFocus:
        case AppPacketType::HostStatusJson:
        case AppPacketType::HostCursorShape:
            return kKcpConvControl;

        // Latency-critical, idempotent video recovery packets bypass KCP so a single lost
        // control segment or zero-window stall can NEVER deadlock IDR/NACK recovery!
        case AppPacketType::VideoIdrRequest:
        case AppPacketType::VideoKeyChunkNack:
            return 0;

        // Pre-click absolute mouse positioning stamped with kAppFlagHasActionSeq rides KCP
        // control channel in strict FIFO order right ahead of InputMouseButton so taps/clicks
        // never fire at stale cursor coordinates under UDP loss or reordering.
        case AppPacketType::InputMouseMove:
            if (payload && len >= sizeof(AppPacketHeader) &&
                (reinterpret_cast<const AppPacketHeader*>(payload)->flags & kAppFlagHasActionSeq) != 0)
            {
                return kKcpConvControl;
            }
            return 0;

        case AppPacketType::InputTouch:
            if (payload && len >= kInputTouchHeaderSize)
            {
                const auto* tp = reinterpret_cast<const InputTouchPayload*>(payload);
                if (tp->count == 0)
                {
                    return kKcpConvControl;
                }
                const size_t maxContacts =
                    (len - kInputTouchHeaderSize) / sizeof(InputTouchContact);
                const size_t n = tp->count < maxContacts ? tp->count : maxContacts;
                for (size_t i = 0; i < n; ++i)
                {
                    if (tp->contacts[i].phase != static_cast<uint8_t>(TouchPhase::Move))
                    {
                        return kKcpConvControl;
                    }
                }
            }
            return 0;

        case AppPacketType::AuxData:
            // Route small/control AuxData messages (TransferAck, Start, StartAck, Cancel,
            // KeepAlive, FeatureConfig, BandwidthProfile, HostContext) over kKcpConvControl
            // so ACKs, directory-browsing handshakes, and pause/cancel commands never HoL-block
            // behind bulk KindTransferChunk (kind=12) segments in kKcpConvAux.
            // 100% backward-compatible: both conv=1 and conv=2 deliver into m_KcpDeliveredQueue
            // on all existing Windows and Android peers.
            if (payload && len > sizeof(AppPacketHeader))
            {
                const uint8_t auxKind = reinterpret_cast<const uint8_t*>(payload)[sizeof(AppPacketHeader)];
                if (auxKind != 12U)
                {
                    return kKcpConvControl;
                }
            }
            return kKcpConvAux;

        default:
            return 0;
        }
    }

    inline bool IsDroppableStalePress(AppPacketType type, const void* payload, size_t len)
    {
        if (!payload) return false;
        if (type == AppPacketType::InputKey && len >= sizeof(InputKeyPayload))
        {
            return reinterpret_cast<const InputKeyPayload*>(payload)->isDown != 0;
        }
        if (type == AppPacketType::InputMouseButton && len >= sizeof(InputMouseButtonPayload))
        {
            return reinterpret_cast<const InputMouseButtonPayload*>(payload)->isDown != 0;
        }
        if (type == AppPacketType::InputMouseWheel)
        {
            return true;
        }
        return false;
    }
}
