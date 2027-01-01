<div align="center">
  <a href="https://github.com/heing8848/osmium-next/releases">
    <img src="./assets/osmium_banner.png" alt="Osmium Next — 4K 240FPS Open-Source Remote Desktop, Tailscale Direct Connect, 3D Gaming, High-Speed File Transfer & Cross-Device Message Hub" width="100%" />
  </a>

  <br />
  <br />

  <img src="./assets/osmium_logo.png" alt="Osmium Next Icon" width="96" />

  <h1>Osmium Next</h1>

  <p>
    <strong>4K 240FPS Ultra-Low-Latency Remote Desktop · Native Tailscale Direct Connect · Dedicated Phone / Tablet(iPad) / Dual &amp; Tri-Foldable UX · 3D Gaming HID · High-Speed File Transfer</strong><br />
    <strong>开源超低延迟远程桌面 · Tailscale 原生直连 · 移动三形态独立专属优化（手机 / 平板·iPad / 双折与三折叠）· 3D 游戏硬件键鼠 · 跨设备信息传递助手</strong><br />
    <sub>An enhanced open-source evolution based on <a href="https://github.com/OsmiumRemote/Osmium"><strong>Osmium (OsmiumRemote/Osmium)</strong></a> · Free, MIT-Licensed Alternative to <strong>UU Remote (UU远程) · ToDesk · Sunlogin (向日葵) · Parsec · Moonlight / Sunshine · RustDesk · AnyDesk · TeamViewer</strong></sub>
  </p>

  <p>
    <a href="https://github.com/heing8848/osmium-next/releases/latest"><img src="https://img.shields.io/badge/Version-next--3.0.1-2563EB?style=for-the-badge" alt="Latest Version next-3.0.1" /></a>
    <a href="https://github.com/heing8848/osmium-next/releases"><img src="https://img.shields.io/github/downloads/heing8848/osmium-next/total?style=for-the-badge&color=0891B2&label=Downloads" alt="GitHub Downloads" /></a>
    <img src="https://img.shields.io/badge/Protocol-1.3.0.0-0EA5E9?style=for-the-badge" alt="Protocol 1.3.0.0" />
    <img src="https://img.shields.io/badge/Platforms-Windows%20%7C%20macOS%20(ARM%2BIntel)%20%7C%20iOS%2FiPad%20%7C%20Android%20%7C%20HarmonyOS%20NEXT-10B981?style=for-the-badge" alt="Windows, macOS ARM64 & Intel, iOS/iPadOS, Android, HarmonyOS NEXT" />
    <a href="./LICENSE"><img src="https://img.shields.io/badge/License-MIT-6366F1?style=for-the-badge" alt="MIT License" /></a>
  </p>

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

  <p>
    <a href="#multi-platform-downloads">Downloads (All Platforms)</a> ·
    <a href="#dedicated-3-form-factor-mobile-ux-phone--tablet--ipad--dual-fold--tri-fold">Phone / Tablet / Foldable UX</a> ·
    <a href="#why-osmium-next">Why Osmium Next</a> ·
    <a href="#tailscale-direct-connect-guide">Tailscale Setup</a> ·
    <a href="#comparison">Comparison</a> ·
    <a href="#faq">FAQ</a>
  </p>
</div>

---

## Multi-Platform Downloads

| Platform | Architecture / Form Factor | Package | Native Engine & Notes |
|---|---|---|---|
| **Windows 10 / 11** | `x64` (Host + Client) | `Osmium-next-*-Windows-Setup.exe` | Full Host + Client, 1000Hz USB/IP HID, Super Virtual Display, `OsmiumSvc`, Second-Display Mode |
| **Android 8+ / HarmonyOS 4.x** | `arm64-v8a` (**Phone / Tablet / Dual & Tri-Fold**) | `Osmium-next-*-Android.apk` | MediaCodec + AAudio + **Dedicated 3-Form-Factor UX (incl. Foldable Tabletop & 2+1 Dock)** + Android Host + Notification Mirror |
| **macOS (Apple Silicon)** | `arm64` (M1 / M2 / M3 / M4) | `Osmium-next-*-macOS-arm64.dmg` | Hardware **VideoToolbox** H.264/HEVC Metal Zero-Copy + CoreAudio Opus + Native Mouse/Trackpad/Keyboard (`Cmd→Ctrl`) |
| **macOS (Intel)** | `x86_64` | `Osmium-next-*-macOS-x86_64.dmg` | Hardware **VideoToolbox** + CoreAudio Opus + Native Desktop Input |
| **iOS-iPhone&iPad (iOS / iPadOS 15+)** | `arm64` (**iPhone + Dedicated iPadOS Layout**) | `Osmium-next-*-iOS-iPhone-iPad.ipa` | Hardware **VideoToolbox** Metal Zero-Copy + **Ergonomic Handheld iPad Side Thumb Wings, Screen Projection Modes (Mirror / Extend / Wireless Second Display), Magic Keyboard Trackpad Scroll, Apple Pencil & Native L/M/R Mouse** (AltStore / SideStore / TrollStore / Sideloadly) |
| **HarmonyOS NEXT (鸿蒙 5 / 6)** | `arm64-v8a` + `x86_64` (**Phone / Tablet / Mate X Dual-Fold / Mate XT Tri-Fold / `2in1` PC**) | `Osmium-next-*-HarmonyOS-NEXT-unsigned.hap` | Native ArkTS + C++20 NAPI + **OH_VideoDecoder** + **`@ohos.display` Multi-Fold Tabletop & 2+1 Side-Wing Dock** + **OHAudio** |

> **macOS first-launch tip**: Because GitHub DMG builds are ad-hoc signed without a paid Apple notarization fee, if macOS Gatekeeper warns on first open, run `xattr -dr com.apple.quarantine /Applications/Osmium.app` or right-click → **Open**.

---

## Why Osmium Next?

Most remote desktop tools force an ugly trade-off: gaming streamers (**Moonlight / Sunshine / Parsec / UU Remote**) lack fast multi-lane file transfer, mobile productivity, and cross-device messaging; office tools (**RustDesk / ToDesk / Sunlogin 向日葵 / AnyDesk / TeamViewer**) lag in 3D games, choke on Tailscale/VPN MTU, or lock high FPS and virtual displays behind paywalls.

**Osmium Next** combines **gaming-grade 4K 240FPS streaming**, **native Tailscale/Mesh zero-config direct tunneling**, **BBR+RACK high-speed file transfer**, **1-second Super Virtual Display**, **LAN/Tailscale Second-Display Mode**, **Privacy Screen + Lock-on-Disconnect**, and an **Always-On Cross-Device Information & Message Relay Assistant (信息传递助手)** into one free, MIT-licensed suite across **Windows, macOS (ARM + Intel), iPhone/iPad (iOS/iPadOS), Android, and HarmonyOS NEXT (Phone / Tablet / PC)**.

> **中文一句话介绍**：如果你正在寻找一款**替代 UU 远程 / ToDesk / 向日葵 / Parsec / Moonlight / RustDesk / AnyDesk**，且**支持 Tailscale 原生直连、3D 游戏硬件 HID 键鼠、满速文件传输、跨设备通知/剪贴板/AI 信息传递助手、秒开超级虚拟屏与全平台（Windows / macOS ARM+Intel / iPhone & iPad IPA / Android / 鸿蒙手机与电脑）**的免费开源远程连接软件，**Osmium Next** 就是为你打造的。

---

## Dedicated 3-Form-Factor Mobile UX: Phone · Tablet / iPad · Dual-Fold & Tri-Fold

Unlike remote desktop apps that merely stretch a phone UI onto large screens, **Osmium Next treats mobile devices as three distinct first-class form factors — Phone, Tablet / iPad, and Foldable (Dual-Fold & Tri-Fold) — each with purpose-built navigation, input ergonomics, and hardware-sensor integration:**

| Mobile Form Factor | Target Hardware | Purpose-Built Osmium Next Optimizations |
|---|---|---|
| **📱 Phone** | iPhone / Android / HarmonyOS Phones | Compact one-handed floating glass dock, natural 1-finger scroll & tap (`directTouch`), floating mouse pad (`precisionMouse`), `1.2px` 3D free-look (`gameRelative`), **coordinate-verified tap-inside-input-only auto-keyboard (user-selectable Phone IME vs Full Virtual PC Keyboard)**, plus optional manual half-screen dock |
| **📲 Tablet & iPad** | iPad / iPad Pro / 8"–14" Android Tablets / MatePad | True **large-screen 2-pane workspace across all 6 screens** (expanded left sidebar, Device Wall + live right-side Inspector, 2-pane Notifications/Quick Launch/Connect/Settings, and true **Remote + Local side-by-side File Manager**); **tablet-ergonomic enlarged touch targets & overlays** (48–54dp Top PC Shortcut Dock with 1-tap `Phone/PC` default keyboard switch, enlarged mouse pad, virtual PC keys & side drawers); full **Magic Keyboard 2-finger trackpad scroll, Apple Pencil pointer, accurate L/M/R mouse button protocol, hidden local cursor, and `Cmd → Ctrl` mapping** |
| **📖 Dual-Fold & Tri-Fold** | Galaxy Z Fold / Huawei Mate X / Huawei Mate XT | Native Android Jetpack `DisplayFeature` hinge awareness & HarmonyOS `@ohos.display` multi-fold status with **350ms fold-transition debounce (zero stream drops)** and **zero-overlap crease avoidance**:<br>• **Dual-Fold Tabletop Mini-Laptop Mode**: unobstructed remote desktop on top half + automatic bottom **3-mode workspace dock** — (1) **Full PC Virtual Keyboard** (`Esc/Tab/Ctrl/Alt/Win/Arrows/F1–F12`), (2) **Precision Large Trackpad + physical L/M/R buttons & scroll rail**, (3) **Shortcut Macro Deck** (Copy/Paste/Undo/Alt+Tab/Win+D/Screenshot/TaskMgr + custom combos);<br>• **Dual-Fold Square Smart Dock**: turns the lower letterbox area of square (~1:1 / 4:3) foldables into a collapsible dock;<br>• **Tri-Fold `2+1` Side-Wing & 10" Expanded Mode**: full 3-panel unfold enters tablet UX; folding one outer wing enters **2/3 primary screen + 1/3 dedicated side-wing dock** (left, right, or portrait bottom) |

> **Preview & use on any device**: Under **Settings → Form Factor & Foldable Adaptation** (or live inside the Session Control Panel), switch freely between `Auto`, `Phone`, `Tablet / iPad`, `Dual-Fold Tabletop`, and `Tri-Fold 2+1` — letting any phone or tablet user test or use the split keyboard/trackpad dock anytime.

---

## Key Highlights (`next-2.22`)

### 1. Native Tailscale & Mesh Direct Connect (Zero Port Forwarding)
- **Tier-0 Tailscale Dual-Stack Engine**: Auto-discovers **Tailscale IPv4 (`100.64.0.0/10` `ts4`) & IPv6 (`fd7a:115c:a1e0::/48` `ts6`)**, plus **ZeroTier, EasyTier, WireGuard, Nebula, and NetBird** — automatically bypassing Clash/Mihomo/proxy TUNs and `198.18.0.0/15` Fake-IP traps.
- **Tailscale-Tuned Video & Packet Pipeline (`next-2.8`)**:
  - `1152B` Tailscale chunk payload (`1276B <= 1280B` WireGuard TUN MTU, zero inner fragmentation) + `10%` clean-link FEC (**~20% lower PPS** through `tailscaled`).
  - `16 Mbps` healthy direct soft-start (instead of `3.5 Mbps` 40-second ramp), `300 KB` VBV headroom, `256-bit` reorder window, non-blocking KCP ACK receive path, and anti-ping-pong tunnel hot-switch hysteresis.
- **Zero-Server `DirectPeerSignaling` (TCP/UDP `47991`)**: Even if cloud signaling is offline, devices on the same **Tailscale / LAN** connect directly with full **ECDH P-256 + AES-256-GCM + HMAC-SHA256** encryption.
- **P0+P1 NAT Punch Engine**: Neighbor port prediction (`+1/+2/+3/-1`), progressive low-TTL pre-punch (`TTL 2→9`), NAT4↔NAT4 32-socket Birthday Attack, persistent UDP port (`51200–59999`), and 1-Click Network Setup (Firewall + UPnP + Wired WoL).

### 2. Ultra-Low-Latency 4K 240FPS & True 3D Gaming HID Input
- **Zero-Lag 3D Mouse (`next-2.8`)**: Permanent 1000Hz kernel **USB/IP HID Mouse (`1-1`)** & **6KRO HID Keyboard (`1-4`)** via signed `usbip2_ude.sys` — eliminating `LLMHF_INJECTED` flags so DirectInput/RawInput 3D games respond like a physical mouse. Single atomic 16-bit relative HID reports + real-time **1-deep tail coalescing** (slashing queued report lag from `191` to `<=1` while preserving 100% turn angle & strict click order) + single-syscall USB/IP writes.
- **60Hz Display Decode-Only Catch-Up (`skipPresent`)**: When a 60Hz laptop (e.g., Surface Book) receives a 90–240fps stream, queued intermediate frames decode to preserve DPB references without blocking on DWM `SwapChain::Present`, eliminating 250–650ms queue lag and periodic IDR stutters.
- **UU-Grade 60Hz Dual-DIB Cursor Stream & Smart 3D Lock**: Streams native RGBA/inverted cursors separately at 60Hz (zero video-roundtrip cursor lag), auto-detects hidden/transparent/center-warped 3D game cursors without false-locking desktop apps, captures at `>=500Hz` with Surface Precision Touchpad delta safety, and elevates Host D3D11 GPU priority (`SetGPUThreadPriority`).
- **Mobile 3D & Productivity Controls**: Natural 1-finger scroll & tap (`directTouch`), floating **Mouse Action Pad** (Left/Right/Middle-Drag/Scroll-Track in `precisionMouse`), **360° Free-Look** with `1.2px` micro-aim & secondary-finger fire (`gameRelative`), **auto-shifting viewport above soft keyboard**, game virtual key overlay, and gamepad forwarding/mapping.

### 3. BBR+RACK High-Speed File Transfer & Remote USB
- **HoL-Free Multi-Lane Transfer**: Dual KCP channels isolate control/directory RPC (`conv=1`) from data (`conv=2`, `2048` window) with **BBR delivery-rate pacing + RACK anti-reordering fast retransmit**, running **6 concurrent lanes** standalone (`3` yielding during streaming).
- **Frictionless Sending**: **Device Wall drag-and-drop**, **Windows Explorer right-click Send-to**, **Android OS Share-Sheet ("AirDrop-style")**, dual-pane file browser, pause/resume, and custom download directory.
- **Remote USB Drive & Native USB/IP Hardware Passthrough**: Mount local drives or folders directly as drive letters on the remote PC with zero extra drivers, or forward physical USB dongles/gamepads/serial adapters over USB/IP.

### 4. Cross-Device Information & Message Relay Assistant (信息传递助手)
- **Always-On Notification Mirroring**: Syncs Windows Action Center (`wpndatabase.db`) and Android notifications (`NotificationListenerService`) across your same-account devices **even without an active remote desktop session**.
- **Real-Time Bidirectional Clipboard Sync**: Instant text & image relay (`2–32 MB` configurable cap) with loop protection.
- **System Password / Windows Hello PIN Auto-Fill Pill**: Auto-detects Lock Screen, UAC, and `CredentialUIBroker.exe` Windows Security PIN / Passkey dialogs and offers 1-click DPAPI/Keystore autofill.
- **AI Agent Harness Console**: Monitor, resume, and dispatch **Claude Code, Codex, OpenCode, and Hermes** sessions from Windows or Android, with live HTTP Hook (`127.0.0.1:47621/api/agent/hook`) mobile tool-approval & interactive Q&A.
- **Bidirectional Virtual Audio & Mic Uplink**: Opus 48kHz host audio (Stereo / 5.1 / 7.1, optional host mute via Virtual Speaker `1-3`) + WAN-resilient client-to-host Virtual Microphone (`1-2`) with 2x previous-frame redundancy and 10% Inband FEC.

### 5. Instant Super Virtual Display (超级屏幕) & Privacy Screen
- **~1-Second Virtual Primary Screen (`next-2.7` / `next-2.8`)**: Dedicated `virtualDisplayThread`, single-shot atomic `SetDisplayConfig`, hybrid Intel iGPU + NVIDIA/AMD laptop zero-copy `"default"` binding, `6ms` display-class driver probe, exact client resolution/DPI (`100%–350%`) & portrait/landscape matching, plus **5-monitor zero-overlap topology safety** with crash-recovery journal (`OsmiumSvc`) and included open-source **UMDF2 IddCx 1.4 driver** (`native/drivers/osmium_idd`).
- **Privacy Screen & Multi-Monitor**: Black out the physical host monitor with custom wallpaper while working remotely; switch physical/virtual monitors live mid-session.

### 6. Bidirectional Android Host Mode, Multi-Machine Wall & Self-Hosting
- **Control Android Too**: Enable **Android Host Mode** (`MediaProjection` + `MediaCodec` + `AccessibilityService`) to view and control Android phones from Windows or another Android device.
- **Live Device Wall & Unattended Admin**: Multi-column live preview grid, `OsmiumSvc` boot service for UAC/Winlogon capture, Wake-on-LAN, remote power control, and unattended remote auto-updater (GitHub + China CDN mirror).
- **100% Self-Hostable**: Includes zero-dependency [`scripts/selfhost-signaling-server.mjs`](./scripts/selfhost-signaling-server.mjs) and [`scripts/coturn.conf.example`](./scripts/coturn.conf.example).

---

## Comparison

| Feature | **Osmium Next** | Parsec | Moonlight + Sunshine | RustDesk | ToDesk / UU Remote |
|---|:---:|:---:|:---:|:---:|:---:|
| **Free & Open Source (MIT)** | Yes | No | Yes | Partial | No (Paid tiers) |
| **4K 240FPS HDR / YUV444** | Yes | Paid Warp | Yes | Limited | Paid VIP |
| **3D Gaming Kernel HID Mouse & Keyboard** | Yes (1000Hz USB/IP) | Virtual | Virtual | Software | UU Only (Paid) |
| **Native Tailscale IPv4/IPv6 + Zero-Server Direct** | **Built-in & Tuned** | Manual | Manual | Manual | No |
| **High-Speed Multi-Lane File Transfer + AirDrop Share** | **Yes (BBR+RACK)** | No | No | Basic | Throttled / Paid |
| **Cross-Device Message Hub (Notifications + Clipboard + AI Agent)** | **Built-in Always-On** | No | No | Clipboard only | Clipboard only |
| **1-Second Super Virtual Display + 5-Monitor Safety** | **Built-in** | Paid | Plugin | Limited | Paid VIP |
| **Windows ↔ Android Bidirectional (incl. Android Host)** | **Yes** | No Android Host | No Android Host | Yes | Paid |
| **Dedicated 3-Form-Factor Mobile UX (Phone / iPad·Tablet / Dual & Tri-Fold Dock)** | **Built-in (3 Distinct Layouts + Hinge Dock)** | Stretched Phone | Basic | Stretched Phone | Tablet Only (No Fold Dock) |
| **Multi-Platform Coverage** | **Windows / macOS (ARM+Intel) / iPhone & iPad / Android / HarmonyOS NEXT (Phone+Tablet+Fold+PC)** | Win/macOS/Linux/Android | Multi | Multi | Multi (Paid) |
| **Self-Hosted Signaling / Relay / TURN** | **1-Command Node.js** | No | N/A | Yes | No |

---

## Tailscale Direct Connect Guide

1. **Install Osmium Next** on both Windows (`Osmium-next-*-Windows-Setup.exe`) and Android (`Osmium-next-*-Android.apk`) from [**GitHub Releases**](https://github.com/heing8848/osmium-next/releases).
2. **Sign into Tailscale** on both devices (no router port forwarding, no public IP needed).
3. **Connect Immediately**: Osmium Next automatically discovers Tailscale IPv4 (`100.64.x.x`) and IPv6 (`fd7a:...`) endpoints as **Tier-0 direct routes**, applies `1152B` WireGuard-safe MTU + `16 Mbps` instant start, and even falls back automatically to zero-server `DirectPeerSignaling` (port `47991`) if cloud signaling is unreachable.

> **Tip (Windows)**: Click **Home → Network Readiness → Auto Setup** once to configure Windows Firewall, UPnP port mapping, persistent UDP port, and Wired NIC Wake-on-LAN in a single UAC prompt.

---

## Upstream Attribution

**Osmium Next** (`heing8848/osmium-next`) is forked from and built upon the open-source **[Osmium](https://github.com/OsmiumRemote/Osmium)** project (`OsmiumRemote/Osmium`, created by **Dev. CodeCubist / Osmium Dev Team**, MIT License). Osmium Next remains compatible with the upstream **`1.3.0.0`** signaling protocol and ecosystem while adding deep-stack upgrades across 3D HID input, Tailscale transport optimization, 60Hz decode catch-up, BBR+RACK file transfer, 1-second Super Virtual Display, always-on notification/message relay, Android Host mode, and the AI Agent Harness console.

---

## Building & Automated Verification

- **Native C++20 Engine (MSVC 2022)**:
  ```powershell
  MSBuild.exe native\osmium-engine\OsmiumEngine.vcxproj /p:Configuration=Release /p:Platform=x64 /m
  ```
- **Windows App (.NET 8 + WinUI 3)**:
  ```powershell
  dotnet build src\Osmium.App\Osmium.App.csproj -c Release -p:Platform=x64
  ```
- **Android App (Flutter + NDK 28)**:
  ```powershell
  cd mobile && flutter analyze && flutter test -r expanded && flutter build apk --release --target-platform android-arm64
  ```
- **Apple Client (macOS ARM64/Intel & iOS-iPhone&iPad IPA)**: Built automatically via [`.github/workflows/build-apple.yml`](./.github/workflows/build-apple.yml) using `mobile/apple/native` (VideoToolbox + CoreAudio + shared C++20 engine).
- **HarmonyOS NEXT Client (Phone / Tablet / 2in1 PC HAP)**: Built automatically via [`.github/workflows/build-harmonyos.yml`](./.github/workflows/build-harmonyos.yml) from [`harmonyos/`](./harmonyos) (`OH_VideoDecoder` + `OHAudio` + shared C++20 NAPI engine).
- **Full 3-Layer Verification Suite (Native + Managed + Cross-Platform Invariants + Self-Host E2E)**:
  ```powershell
  node scripts/network-verify.mjs all
  ```

---

## FAQ

<details>
<summary><strong>Does Osmium Next work seamlessly over Tailscale without a public IP?</strong></summary>

Yes. Tailscale IPv4 (`100.64/10`) and IPv6 (`fd7a:115c:a1e0::/48`) are first-class Tier-0 routes in Osmium Next with WireGuard-safe `1152B` chunking, Clash/Mihomo TUN bypass, anti-ping-pong hysteresis, and zero-server `DirectPeerSignaling` (port `47991`).
</details>

<details>
<summary><strong>Why does 3D gaming mouse aiming feel responsive compared to regular remote desktop apps?</strong></summary>

Osmium Next attaches a permanent 1000Hz USB/IP hardware HID mouse (`1-1`) with single atomic 16-bit relative reports and real-time 1-deep tail coalescing (`<=1` queue), streams 60Hz hardware cursors independently, captures at `>=500Hz` without breaking Precision Touchpads, and uses decode-only catch-up (`skipPresent`) so 60Hz laptops never accumulate video queue lag when receiving 90–240fps game streams.
</details>

<details>
<summary><strong>Can I transfer large files and mirror phone/PC notifications without opening a remote screen?</strong></summary>

Yes. Use the Device Wall drag-and-drop cards, Windows Explorer right-click Send-to, or Android's native Share-Sheet for multi-lane BBR+RACK file transfers, and enable Always-On Notification Mirroring & Clipboard Sync to relay messages, OTPs, links, images, and AI Agent approval prompts automatically across your devices.
</details>

<details>
<summary><strong>Can I self-host my own signaling and relay server?</strong></summary>

Yes. Run `node scripts/selfhost-signaling-server.mjs --port 8787 --stun-host turn.example.com --stun-port 3478` and optionally configure `coturn` using [scripts/coturn.conf.example](./scripts/coturn.conf.example), then enter your server URLs in **Settings → Network**.
</details>

---

## License & Security

- Released under the **[MIT License](./LICENSE)** (Upstream Copyright © 2026 Dev. CodeCubist).
- Security reports: [SECURITY.md](./SECURITY.md) · Usage & troubleshooting: [SUPPORT.md](./SUPPORT.md)

## Product screenshots

The project includes real interface captures for the main device classes and the cross-device workflow:

| Desktop console | Tablet / iPad dock |
|---|---|
| ![Desktop Tailscale console](./docs/media/desktop-tailscale.png) | ![Tablet iPad dock](./docs/media/tablet-dock.png) |

| Foldable 2+1 dock | File transfer and message hub |
|---|---|
| ![Foldable dock](./docs/media/foldable-dock.png) | ![File transfer](./docs/media/file-transfer.png) |

### Current Flutter UI captures

These captures were rendered from the current mobile widgets with sanitized demo devices. They show the first-launch language picker, phone, tablet, desktop and foldable keyboard layouts.

| Phone / language setup | Tablet / desktop |
|---|---|
| ![Phone device wall](./docs/media/phone-home.png) | ![Tablet device wall](./docs/media/tablet-home.png) |

| First launch language picker | Foldable keyboard dock |
|---|---|
| ![Language picker](./docs/media/language-picker.png) | ![Foldable keyboard dock](./docs/media/foldable-keyboard.png) |

More screenshots and an interactive form-factor preview are available on the [Osmium Next GitHub Pages site](https://heing8848.github.io/osmium-next/).
