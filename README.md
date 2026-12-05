<div align="center">
  <img src="./assets/osmium_logo.svg" alt="Osmium Next Logo" width="128" />
  <h1>Osmium Next</h1>
  <p>
    <strong>Low-latency 4K 240FPS remote desktop, game streaming, AI Agent remote console, and cross-device collaboration suite</strong><br />
    <sub>An enhanced open-source evolution based on the upstream <a href="https://github.com/OsmiumRemote/Osmium"><strong>Osmium (OsmiumRemote/Osmium)</strong></a> project</sub>
  </p>

  ![Version](https://img.shields.io/badge/Version-next--2.1-blue)
  ![Protocol](https://img.shields.io/badge/Protocol-1.3.0.0-0ea5e9)
  ![Platform](https://img.shields.io/badge/Platform-Windows%2010%2F11%20(x64)%20%7C%20Android%208%2B%20(arm64)-brightgreen)
  ![License](https://img.shields.io/badge/License-MIT-orange)

  <p>
    <strong>English</strong> |
    <a href="./README-CN.md">简体中文</a> |
    <a href="./README-TW.md">繁體中文</a> |
    <a href="./README-JA.md">日本語</a> |
    <a href="./README-KO.md">한국어</a> |
    <a href="./README-ES.md">Español</a> |
    <a href="./README-FR.md">Français</a> |
    <a href="./README-DE.md">Deutsch</a> |
    <a href="./README-PT.md">Português</a> |
    <a href="./README-RU.md">Русский</a>
  </p>
</div>

---

## Upstream Attribution & Relationship

**Osmium Next** (`heing8848/osmium-next`) is forked from and built upon the open-source **[Osmium](https://github.com/OsmiumRemote/Osmium)** project (`OsmiumRemote/Osmium`, created by **Dev. CodeCubist / Osmium Dev Team** under the **MIT License**).

We gratefully acknowledge the upstream team for building the core cross-platform low-latency streaming engine (DXGI/FFmpeg/Opus/SDL3, WinUI 3 desktop UI, Flutter Android client, WebRTC/KCP/Relay stack, protocol `1.3.0.0`, and the official ecosystem including [Osmium Web](https://web.osmiumremote.org) / [OsmiumWeb](https://github.com/OsmiumRemote/OsmiumWeb)).

**Osmium Next** remains compatible with the upstream **`1.3.0.0`** signaling protocol and `api.osmiumremote.org`, while introducing major deep-stack upgrades for **3D/PC gaming peripherals (USB/IP kernel HID mouse & keyboard), BBR+RACK multi-lane file transfer, NAT traversal & self-hosting, zero-server Tailscale/LAN direct signaling, remote USB/display virtualization, bidirectional Android host control, always-on notification mirroring, and an AI Agent Harness console.**

---

## Osmium Next vs. Upstream Osmium (`OsmiumRemote/Osmium`)

| Dimension | Upstream **Osmium** (`OsmiumRemote/Osmium`) | **Osmium Next** (`heing8848/osmium-next`) |
|---|---|---|
| **Gaming & Input Pipeline** | Host `SendInput`, standard 3-mode cursor handling, on-demand virtual mouse plug/unplug (`1-1`) | **Permanent Dual-Collection USB/IP HID Mouse (`1-1` `Col01` rel + `Col02` abs, 1000Hz) + Permanent 6KRO HID Keyboard (`1-4`, 1000Hz, PS/2 Set 1 scan codes)**; fixes 600ms idle consumer drop bug; Bresenham `±64` chunk splitting; same-backend `down → up` button lock; 50ms smart game-cursor detector (`HCURSOR` per-pixel transparent bitmap scan + `SetCursorPos` center-warp + tight clip); `>=300Hz` Touchpad-safe centered clip box on Windows; **Hardware Mouse Direct Touch** + **QQ/Trackpad Tap-then-Hold Drag** + **360° Game Relative Camera** with auto-sync on Android |
| **File Transfer & Congestion Control** | Basic file browser & transfer queue | **BBR delivery-rate pacing + RACK anti-reordering fast retransmit KCP engine**; dual KCP channels (`conv=1` control/RPC/ACKs isolated from `conv=2` bulk data, `2048` window, Tailscale-safe `1080B` MTU); zero-delay trailing UDP ACKs; **6 concurrent lanes** standalone (`3` yielding); **Device Wall Drag-and-Drop**, **Windows Explorer right-click Send-to**, **Android OS Share-Sheet ("AirDrop-style")**, custom receive folder |
| **NAT Traversal & Network Resilience** | Standard ICE/P2P + official signaling/relay | **P0+P1 NAT Punch Engine**: 1st-round neighbor port prediction (`+1/+2/+3/-1`), progressive low-TTL pre-punch (`2→3→4→6→9`), NAT4↔NAT4 **32-socket Birthday Attack** with winning-socket promotion; multi-VPN NIC discovery (Tailscale, ZeroTier, EasyTier, WireGuard, Nebula, NetBird) while filtering proxy TUNs & Fake-IP (`198.18.0.0/15`); **persistent UDP port (`51200–59999`) + UPnP IGD auto-mapping**; **1-Click Network Readiness Auto-Config** (Firewall + UPnP + Wired NIC WoL + Fast Startup off); **Zero-server `DirectPeerSignaling` (TCP/UDP 47991)** over Tailscale/LAN during signaling outages |
| **Self-Hosting & Update Mirrors** | Official cloud signaling/relay only | Built-in zero-dependency **`selfhost-signaling-server.mjs`** (WebSocket signaling + binary `/relay` & `/relay-audio`), **`coturn.conf.example`**, custom STUN/TURN/Signaling settings, DPAPI-encrypted TURN secrets, GitHub manifest updater with **China CDN mirror (`ghfast.top`) + unattended remote auto-relaunch installer** |
| **Virtual Display & USB Peripherals** | `osmium_vdd` + USB/IP virtual mouse/audio | **Self-healing `MttVDD`** (`CSConfigFlags` auto-recovery, GPU binding in `vdd_settings.xml`, `OsmiumSvc` lease/crash topology journal), 5-monitor zero-overlap virtual primary layout + included **custom UMDF2 IddCx 1.4 driver source (`native/drivers/osmium_idd`)**; **Driverless USB Drive / Folder Mapping** (`RemoteUsbDriveService`) + **Native USB/IP Hardware Passthrough** (`RemoteUsbIpTunnelService`) |
| **Virtual Mic & Audio Uplink** | Host audio + basic mic passthrough | Fixes `MMDeviceEnumerator` COM CLSID bug & `usbip2_ude.sys` `SET_INTERFACE` stall; filters third-party virtual mics; **WAN-resilient mic uplink** with 2x previous-frame Opus redundancy, 10% Inband FEC, PLC, sequence deduplication, 50ms jitter prime cushion & 5ms fade smoothing |
| **AI Agent & Cross-Device Workflows** | — | **AI Agent Harness Console** (monitors/dispatches/resumes **Claude Code, Codex, OpenCode, Hermes** with HTTP Hook live mobile approval & question answering); **Always-On Notification Mirroring** (`wpndatabase.db` + Android `NotificationListenerService`); **Multi-Machine Live Device Wall**; **Android Host Mode** (`MediaProjection` + `MediaCodec` + `AccessibilityService`) |
| **Platform Focus** | Windows, Android, Web (`OsmiumWeb`), `mac/` | Focused on **Windows 10/11 (x64)** & **Android 8+ (arm64-v8a)**; interoperates with upstream's protocol `1.3.0.0` ecosystem (`mac/` is omitted in this fork; Web client is upstream's `OsmiumWeb`) |

---

## Complete Feature & Architecture Guide

### 1. Ultra-Low-Latency Video & Bidirectional Audio
- **4K+ up to 240 FPS Streaming**: Hardware-accelerated **H.264, HEVC, and AV1** encoding/decoding (NVENC, AMD AMF, Intel QSV, MediaFoundation, software fallback, and Android `MediaCodec`), with **HDR** and **YUV 4:4:4** chroma mode.
- **Multi-GPU & Frame Control**: Independent encode/decode GPU selection, V-Sync, Frame Pacing, dynamic bitrate (`500 kbps – 500 Mbps` on host), Live Screen vs. Wallpaper device preview cards, and 3-tier OSD telemetry (Compact / Standard / Detailed showing codec, FPS, RTT, route, and HID hardware status).
- **Bidirectional Virtual Audio**:
  - **Host → Controller**: Opus 48 kHz audio (Stereo / 5.1 / 7.1 on Windows), optional host speaker muting via USB/IP Virtual Speaker (`1-3`), and mute-on-focus-loss.
  - **Controller → Host Virtual Microphone**: Streams client mic via Opus (`OPUS_SIGNAL_VOICE`, 10% Inband FEC, 2x previous-frame piggyback redundancy) into the host's kernel USB/IP Virtual Microphone (`1-2`) with 50ms jitter cushioning, fade-smoothed underrun recovery, and automatic physical-mic preference.

### 2. Gaming-Grade Virtual HID Peripherals & Cross-Platform Input (`next-2.0` / `next-2.1`)
- **Permanent Kernel USB/IP HID Mouse (`1-1`) & Keyboard (`1-4`)**:
  - Reuses signed `usbip2_ude.sys` to expose a persistent 1000Hz **dual-collection HID mouse** (`Report ID 1`: relative 5-button + vertical/horizontal wheel; `Report ID 2`: `0..32767` absolute hardware pointer) and a 1000Hz **6KRO HID keyboard** (PS/2 Set 1 scan codes mapped layout-independently to HID Usage `0x07`).
  - Eliminates Windows `LLMHF_INJECTED` / `LLKHF_INJECTED` injection flags on the default desktop so 3D games, DirectInput/RawInput engines, and protected UI menus respond natively.
  - Features Bresenham `±64`/report flick splitting (`mouse_section_split`), sub-pixel remainder accumulation, strict `down → up` same-backend routing, pre-click KCP FIFO coordinate ordering, 6ms cross-collection landing sync, and stale held-key/button reconciliation.
- **50ms Smart Game Cursor Detection & Windows Capture**:
  - Polls every **50ms (20Hz)** across all modes for hidden cursors, **100% transparent `HCURSOR` bitmaps** (Unity/Unreal/DX), tight `ClipCursor` (`<=16×16`), and `SetCursorPos` Center-Warp behavior — without false-locking visible-cursor DX fullscreen, MOBA, or strategy games.
  - Windows client replaces destructive `1×1 ClipCursor` with a **centered safe clip box + silent recentering** (compatible with Surface Book Precision Touchpads and high-DPI mice), captures at **`>=300Hz`**, and puts a quick toggle pill (`Ctrl+Alt+Shift+M`) in the session title bar.
- **Android Mobile Touch, Trackpad & 360° Gaming Controls**:
  - **`ControlMode.directTouch` (Default: Hardware Mouse Direct Touch)**: Immediate cursor move + `>=14ms` hover pre-warm before click, instant `6dp` slide-to-drag with Left Button held, press-and-hold Left Button without Windows touch rings, two-finger tap right-click, two-finger scroll, pinch-to-zoom (`1x–4x`), and tight `14dp` double-tap snap. Optionally switchable to **Windows Native Touch** (`PT_TOUCH`).
  - **`ControlMode.precisionMouse` (Virtual Trackpad)**: Precision pointer with crosshair magnifier + **QQ-Remote / laptop-trackpad Tap-then-Hold-Drag** (tap-intercept `<=185ms` to avoid accidental double-click + follow-up hold `180ms` drag), plus standard long-press drag & right-click.
  - **`ControlMode.gameRelative` (360° Relative Camera)**: Unbounded 360° camera rotation (manual or auto-switched when the host game locks the cursor), low-slop precision aiming + flick acceleration curve, secondary-finger tap-to-fire, and top status badge to toggle back to desktop anytime.
  - **Scenario-Aware Floating Bubble & Game Key Overlay**: Adapts quick actions automatically to foreground Windows app categories (General, Gaming, Typing, Coding, Browser, Media) with 8-way WASD swipe-hold joystick, draggable virtual keys (`pressCanDrag`, `pressAndLock`), custom combos, and full PC keyboard + race-free system IME bridge.
- **Gamepad Support**: Multi-controller forwarding, ABXY face-button swap, gamepad-to-mouse mode, background input, and built-in **Gamepad Mapper** (`GamepadMapperPage`).

### 3. Super Virtual Display, Multi-Monitor & Privacy Screen
- **Super Virtual Display**: Creates an isolated virtual primary monitor (`Root\MttVDD` with automatic `CSConfigFlags` self-healing & GPU XML binding, plus included **custom UMDF2 IddCx 1.4 driver source** in `native/drivers/osmium_idd`) matched to the client's exact aspect ratio, resolution, DPI (`100%–350%`), and auto-orientation, while preserving all physical monitors overlap-free and restoring topology automatically via a recovery journal.
- **Multi-Monitor & Privacy Screen**: Hot-switch host displays mid-session; black out the host screen with custom wallpaper and hide the local host cursor when host authorization is enabled.

### 4. High-Speed File Transfer, Clipboard & Remote USB
- **BBR+RACK HoL-Free File Transfer**:
  - Dual KCP channels isolate control/ACK/directory RPC (`conv=1`) from data chunks (`conv=2`, window `2048`, Tailscale-safe `1080B` MTU) with zero-delay trailing UDP ACKs and **6 concurrent transfer lanes** (`3` yielding while streaming video, up to `12`).
  - Supports **Windows Home Device Wall drag-and-drop**, **Windows Explorer context-menu send**, **Android OS Share-Sheet multi-file push**, dual-pane browsing, pause/resume/cancel, custom receive folder, and auto bandwidth yielding.
- **Bidirectional Real-Time Clipboard**: Text & image synchronization (`2–32 MB` configurable cap) with loop suppression.
- **Remote USB Storage & Native USB/IP Tunnel**: Mount client flash drives, external disks, or arbitrary folders directly as drive letters on the remote PC with zero extra drivers, OR forward raw USB devices (security dongles, gamepads, serial ports, hardware keys) over USB/IP (`usbip2_ude.sys`).

### 5. NAT Traversal, Zero-Server Direct Connect & Self-Hosting
- **P0+P1 NAT Punch Engine**: Parallel neighbor port prediction (`+1/+2/+3/-1`), progressive low-TTL pre-punch (`TTL 2→3→4→6→9`), NAT4↔NAT4 32-socket Birthday Attack with winning-socket promotion, and automatic Tailscale / ZeroTier / EasyTier / WireGuard / Nebula / NetBird discovery.
- **Auto Network Readiness & UPnP**: Persists a dedicated UDP port (`51200–59999`), auto-maps UPnP IGD router leases, diagnoses Firewall / UPnP / Channels / WoL in one screen, and offers **1-Click Network Setup** (Firewall + WoL NIC properties + Fast Startup disable).
- **Zero-Server `DirectPeerSignaling` (TCP/UDP 47991)**: Connects directly over Tailscale, LAN discovery, cached peer IPs, or direct IP entry even when cloud signaling (`api.osmiumremote.org`) is unreachable, verified via HMAC-SHA256 + full ECDH P-256 + AES-256-GCM encryption.
- **Self-Hosting Ready**: Deploy `scripts/selfhost-signaling-server.mjs` and `scripts/coturn.conf.example` on any server with custom signaling, STUN, TURN, and DPAPI-protected credentials.

### 6. AI Agent Harness Console, Always-On Notifications & Android Host Mode
- **AI Agent Harness Console (Windows & Android)**: Discovers and monitors local or remote **Claude Code**, **Codex**, **OpenCode**, and **Hermes** sessions (`awaiting approval` / `awaiting answer` / `tool call` / `thinking` / `running` / `idle`), views execution timelines, dispatches/resumes prompts remotely, and exposes a local HTTP Hook bridge (`127.0.0.1:47621/api/agent/hook`) for live mobile approval and interactive Q&A.
- **Always-On Cross-Device Notification Mirroring**: Mirrors notifications across same-account devices even without an active desktop session (Windows Action Center `wpndatabase.db` + Android `NotificationListenerService`), delivering instant alerts for Agent approval requests.
- **Multi-Machine Live Device Wall & Android Host Mode**: Monitor all online same-account machines in an Auto / 2-column / 3-column live preview grid, or turn on **Android Host Mode** (`MediaProjection` + `MediaCodec` H.264 + `AccessibilityService`) to remotely view and control an Android phone from Windows or another Android phone.
- **Unattended Admin, Power & Auto-Updates**: `OsmiumSvc` boot service for UAC/Winlogon capture & input, Wake-on-LAN, remote shutdown/restart/sleep/lock, Quick Launch app shortcuts, and an **unattended remote-friendly updater** (`updates/latest.json` via China CDN mirror + GitHub fallback) that force-updates without blocking dialogs and relaunches `Osmium.exe` automatically as the desktop user.

---

## Quick Start & Self-Hosting

1. **Install on Windows & Android**: Download `Osmium-next-*-Windows-Setup.exe` (Windows 10 2004+ / 11 x64) and `Osmium-next-*-Android.apk` (Android 8.0+ arm64) from [Releases](https://github.com/heing8848/osmium-next/releases).
2. **Enable Optional Components**: Grant Administrator privileges during Windows install to deploy virtual display, USB/IP HID/Audio drivers (`usbip2_ude.sys`, `Root\MttVDD`), Explorer context-menu send, and the `OsmiumSvc` boot service.
3. **One-Click Network Optimization (Recommended)**: Open **Home → Network Readiness ("Auto Setup")** or **Settings → Network** on Windows to configure Firewall rules, UPnP port mapping, persistent UDP port, and Wired NIC Wake-on-LAN in a single UAC prompt.
4. **Optional Self-Hosted Signaling / TURN Relay**:
   ```bash
   node scripts/selfhost-signaling-server.mjs --port 8787 --stun-host turn.example.com --stun-port 3478
   ```
   Configure `coturn` using [scripts/coturn.conf.example](./scripts/coturn.conf.example), then enter your custom Signaling, STUN, and TURN URLs in **Settings → Network** on Windows and Android.

---

## Building & Automated Verification

- **Native Engine (C++ / MSVC 2022)**:
  ```powershell
  MSBuild.exe native\osmium-engine\OsmiumEngine.vcxproj /p:Configuration=Release /p:Platform=x64 /m
  ```
- **Windows App (.NET 8 + WinUI 3)**:
  ```powershell
  dotnet build src\Osmium.App\Osmium.App.csproj -c Release -p:Platform=x64
  ```
- **Android App (Flutter + NDK 28)**:
  ```powershell
  cd mobile
  flutter analyze
  flutter build apk --release --target-platform android-arm64
  ```
- **Automated Verification Suite**:
  ```powershell
  node scripts/network-verify.mjs all
  ```
  Verifies network config & DPAPI/SecureStorage serialization, Tailscale CGNAT & live `OsmiumEngine.dll` UDP punch + ECDH/AES-256-GCM/KCP handshake, `DirectPeerSignaling` E2E handshake & spoof rejection, connection diagnostics, C#↔C++ ABI & 5-monitor virtual display topology, `osmium_idd` sources, and self-hosted signaling/relay E2E.

---

## Architecture Stack

- **Windows Desktop**: .NET 8, WinUI 3, Windows App SDK
- **Native Core Engine**: C++20, Direct3D 11 / DXGI, FFmpeg, Opus, SDL3, custom BBR+RACK KCP, mbedTLS / BCrypt, `usbip2_ude.sys` USB/IP virtual peripherals, `MttVDD` / custom UMDF2 IddCx 1.4 (`osmium_idd`)
- **Android Mobile**: Flutter, Kotlin, C++20 NDK, `MediaCodec`, `AAudio`, `MediaProjection`, `AccessibilityService`, `NotificationListenerService`

## License & Security

- Released under the **[MIT License](./LICENSE)** (Upstream Copyright © 2026 Dev. CodeCubist).
- Please follow [SECURITY.md](./SECURITY.md) for security disclosures and [SUPPORT.md](./SUPPORT.md) for usage help.
