<div align="center">
  <a href="https://github.com/heing8848/osmium-next/releases">
    <img src="./assets/osmium_banner.png" alt="Osmium Next — 4K 240FPS Remote Desktop, Tailscale Direct Connect, File Transfer &amp; Message Hub" width="100%" />
  </a>
  <br /><br />
  <img src="./assets/osmium_logo.png" alt="Osmium Next Logo" width="96" />
  <h1>Osmium Next</h1>
  <p>
    <strong>Ultra-latenzarmer 4K-240FPS-Remote-Desktop, Game-Streaming, AI-Agent-Konsole &amp; geräteübergreifende Kollaboration</strong><br />
    <sub>Open-Source-Weiterentwicklung auf Basis des Originalprojekts <a href="https://github.com/OsmiumRemote/Osmium"><strong>Osmium (OsmiumRemote/Osmium)</strong></a></sub>
  </p>

  ![Version](https://img.shields.io/badge/Version-next--2.8-2563EB)
  ![Protocol](https://img.shields.io/badge/Protocol-1.3.0.0-0ea5e9)
  ![Platform](https://img.shields.io/badge/Platform-Windows%2010%2F11%20(x64)%20%7C%20Android%208%2B%20(arm64)-brightgreen)
  ![License](https://img.shields.io/badge/License-MIT-orange)

  <p>
    <a href="./README.md">English</a> |
    <a href="./README-CN.md">简体中文</a> |
    <a href="./README-TW.md">繁體中文</a> |
    <a href="./README-JA.md">日本語</a> |
    <a href="./README-KO.md">한국어</a> |
    <a href="./README-ES.md">Español</a> |
    <a href="./README-FR.md">Français</a> |
    <strong>Deutsch</strong> |
    <a href="./README-PT.md">Português</a> |
    <a href="./README-RU.md">Русский</a>
  </p>
</div>

---

## Danksagung an das Originalprojekt &amp; Einordnung

**Osmium Next** (`heing8848/osmium-next`) basiert als erweiterter Fork auf dem Open-Source-Projekt **[Osmium](https://github.com/OsmiumRemote/Osmium)** (`OsmiumRemote/Osmium`), entwickelt von **Dev. CodeCubist / Osmium Dev Team** unter der **MIT-Lizenz**.

Unser besonderer Dank gilt dem ursprünglichen Entwicklerteam für das leistungsstarke Streaming-Fundament (DXGI / FFmpeg / Opus / SDL3, WinUI-3-Desktop-UI, Flutter-Android-App, WebRTC / KCP / Relay, Protokoll `1.3.0.0` sowie [Osmium Web](https://web.osmiumremote.org) / [OsmiumWeb](https://github.com/OsmiumRemote/OsmiumWeb)).

**Osmium Next** bleibt vollständig kompatibel mit dem Upstream-Signalisierungsprotokoll **`1.3.0.0`** und `api.osmiumremote.org` und erweitert es tiefgreifend um **Kernel-HID-Peripherie für 3D-/PC-Spiele, BBR+RACK-Mehrkanal-Dateiübertragung, fortgeschrittenes NAT-Traversal &amp; Self-Hosting, serverlose Tailscale/LAN-Direktverbindung, virtuelles Hauptdisplay &amp; Remote-USB/USB-IP, Android-Host-Modus, permanente Benachrichtigungssynchronisation und eine AI-Agent-Konsole**.

---

## Funktionsvergleich: Osmium Next vs. Original-Osmium (`OsmiumRemote/Osmium`)

| Bereich | Original **Osmium** (`OsmiumRemote/Osmium`) | **Osmium Next** (`heing8848/osmium-next`) |
|---|---|---|
| **Gaming- &amp; Eingabe-Pipeline** | Host-seitig überwiegend `SendInput`, 3 Standard-Mausmodi, virtuelle Maus bei Bedarf (`1-1`) | **Permanente Dual-Collection USB/IP-HID-Maus (`1-1`: `Col01` relativ + `Col02` absolut, 1000 Hz) + Permanentes 6KRO-HID-Keyboard (`1-4`, 1000 Hz, PS/2 Set 1)**; behebt 600-ms-Leerlauf-Fallback; Bresenham `±64`-Aufteilung; `down → up`-Backend-Bindung; **50-ms-Spielcursor-Erkennung** (pixelweise transparente `HCURSOR`-Prüfung + Center-Warp + ClipCursor); `>=300 Hz` Precision-Touchpad-kompatibles Clipping unter Windows; **Hardware-Maus-Direkttouch**, **Tippen-Halten-Ziehen (Trackpad/QQ)** &amp; **360°-Spielkamera** auf Android |
| **Dateiübertragung &amp; Überlastkontrolle** | Einfacher Dateibrowser &amp; Warteschlange | **BBR-Datenratensteuerung + RACK-Fast-Retransmit-KCP-Engine**; HoL-freie Kanaltrennung (`conv=1` Steuerung/ACK vs. `conv=2` Daten, `2048`-Fenster, Tailscale-sichere `1080B` MTU); verzögerungsfreie Tail-ACKs; **6 parallele Lanes** (`3` während Desktop-Steuerung); **Drag &amp; Drop auf Device Wall**, **Explorer-Kontextmenü** &amp; **Android Share-Sheet** |
| **NAT-Traversal &amp; Ausfallsicherheit** | Standard-ICE/P2P + offizielle Server | **P0+P1-NAT-Punch-Engine**: Nachbarport-Vorhersage in Runde 1 (`+1/+2/+3/-1`), progressives Low-TTL-Pre-Punching (`2→3→4→6→9`), **32-Socket Birthday Attack** für NAT4↔NAT4; **Tailscale / ZeroTier / EasyTier / WireGuard / Nebula / NetBird**-Erkennung ohne Proxy-TUN/Fake-IP-Leaks; **fester UDP-Port (`51200–59999`) + UPnP IGD**; **1-Klick-Netzwerk-Autokonfig** (Firewall + UPnP + WoL); **serverloses `DirectPeerSignaling` (TCP/UDP 47991)** bei Cloud-Ausfall |
| **Self-Hosting &amp; Updates** | Nur offizielle Cloud-Infrastruktur | Eigenständiger **`selfhost-signaling-server.mjs`** + **`coturn.conf.example`**; eigene STUN/TURN-Server (DPAPI-verschlüsselt); CDN-Spiegel &amp; **unbeaufsichtigter Auto-Updater mit automatischem Neustart** |
| **Virtuelles Display &amp; Remote-USB** | Basis-`osmium_vdd` &amp; virtuelles Audio/Maus | **Selbstheilendes `Root\MttVDD`** (`CSConfigFlags=1`-Bereinigung, GPU-Bindung, Crash-Topologie-Journal) für bis zu 5 Monitore + **eigener UMDF2-IddCx-1.4-Treibercode (`native/drivers/osmium_idd`)**; **treiberloses USB-Laufwerks-/Ordner-Mounting** + **natives USB/IP-Passthrough** |
| **Zwei-Wege-Audio &amp; Mikrofon** | Systemaudio + einfaches Mikrofon | Korrigiert `MMDeviceEnumerator`-CLSID &amp; `SET_INTERFACE`-Hänger; filtert fremde virtuelle Mikros; **WAN-robustes Mikrofon** (2x Redundanz, 10 % Inband-FEC, PLC, 50-ms-Jitter-Puffer, 5-ms-Fades) |
| **AI Agents &amp; Gerätesync** | Nicht vorhanden | **AI-Agent-Harness-Konsole** (**Claude Code, Codex, OpenCode, Hermes** inkl. Echtzeit-Freigabe per HTTP-Hook); **permanente Benachrichtigungssynchronisation**; **Live-Gerätewand**; **Android-Host-Modus** |
| **Plattformen** | Windows, Android, Web (`OsmiumWeb`), `mac/` | Fokus auf **Windows 10/11 (x64)** &amp; **Android 8+ (arm64-v8a)**, kompatibel mit Protokoll `1.3.0.0` (`mac/` in diesem Fork ausgelassen; Web-Client via `OsmiumWeb`) |

---

## Funktionsübersicht

- **4K 240 FPS Video &amp; Zwei-Wege-Audio**: Hardware-H.264/HEVC/AV1 (NVENC, AMF, QSV, MediaFoundation, `MediaCodec`), HDR, YUV 4:4:4, wählbare Kodier-/Dekodier-GPU, V-Sync, Frame Pacing, 3-stufiges OSD sowie Opus-48kHz-Audio (Stereo / 5.1 / 7.1) samt ausfallsicherem virtuellem Mikrofon.
- **Gaming-Eingabe (`next-2.0` / `next-2.1`)**: Permanentes USB/IP-HID-Maus-/Tastaturgespann (`1-1` &amp; `1-4`) ohne Injektionsflags (`LLMHF_INJECTED` / `LLKHF_INJECTED`), `>=300 Hz` Touchpad-sichere Erfassung unter Windows (`Ctrl+Alt+Shift+M`), SDL3-Controller-Mapping; unter Android **Hardware-Maus-Direkttouch** (14 ms Hover, sofortiges 6dp-Drag, Linksklick-Halten, 2-Finger-Rechtsklick/Scroll/Pinch, optional Windows-Touch), **Präzisions-Trackpad mit Tap-and-Drag** und **360°-Spielkamera** inkl. WASD-Joystick &amp; Tasten-Overlay.
- **Super Virtual Display &amp; Datenschutz**: Isolierter virtueller Primärmonitor mit Client-Seitenverhältnis, `100%–350%` DPI und automatischer Drehung bei vollem Erhalt physischer Monitore; Multi-Monitor-Umschaltung &amp; Privacy Screen.
- **Dateitransfer, Zwischenablage &amp; USB**: 6-Spur-BBR+RACK-Transfer, Drag &amp; Drop auf Gerätekarten, Explorer-Rechtsklick, Android-Teilen-Menü, Live-Text/Bild-Zwischenablage sowie Remote-USB-Mount &amp; USB/IP.
- **Konnektivität, AI-Konsole &amp; Fernwartung**: NAT-Punching, serverlose Direktverbindung (`47991`), Self-Hosting-Skripte, **Claude Code / Codex / OpenCode / Hermes** Fernsteuerung, ständige Benachrichtigungen, Android-Fernsteuerung, `OsmiumSvc` (UAC/WoL/Power) und `node scripts/network-verify.mjs all`.

---

---

## Schnellstart &amp; Self-Hosting

1. **Download &amp; Installation**: Laden Sie `Osmium-next-*-Windows-Setup.exe` (Windows 10/11 x64) und `Osmium-next-*-Android.apk` (Android 8+ arm64) unter [Releases](https://github.com/heing8848/osmium-next/releases) herunter.
2. **Treiber &amp; Systemdienst**: Bestätigen Sie unter Windows die Administratorrechte für virtuelles Display, USB/IP-HID/Audio (`usbip2_ude.sys`, `Root\MttVDD`), Kontextmenü-Versand und den Systemdienst `OsmiumSvc`.
3. **1-Klick-Netzwerk-Optimierung**: Öffnen Sie **Startseite → Netzwerkbereitschaft** oder **Einstellungen → Netzwerk** auf Windows, um Firewall, UPnP-Portweiterleitung, festen UDP-Port und WoL per einzelnem UAC-Prompt einzurichten.
4. **Eigene Infrastruktur (optional)**:
   ```bash
   node scripts/selfhost-signaling-server.mjs --port 8787 --stun-host turn.example.com --stun-port 3478
   ```
   Richten Sie `coturn` mithilfe von [`scripts/coturn.conf.example`](./scripts/coturn.conf.example) ein und tragen Sie Ihre Server unter **Einstellungen → Netzwerk** ein.

## Kompilierung &amp; Automatisierte Tests

- **Native C++-Engine**: `MSBuild.exe native\osmium-engine\OsmiumEngine.vcxproj /p:Configuration=Release /p:Platform=x64 /m`
- **Windows-App (.NET 8 WinUI 3)**: `dotnet build src\Osmium.App\Osmium.App.csproj -c Release -p:Platform=x64`
- **Android-App (Flutter + NDK 28)**: `cd mobile && flutter analyze && flutter build apk --release --target-platform android-arm64`
- **Automatisierte Prüfsuite**: `node scripts/network-verify.mjs all`

## Technologie-Stack &amp; Lizenz

- **Windows Desktop**: .NET 8, WinUI 3, Windows App SDK
- **Native Core-Engine**: C++20, Direct3D 11 / DXGI, FFmpeg, Opus, SDL3, BBR+RACK KCP, mbedTLS / BCrypt, `usbip2_ude.sys`, `MttVDD` / eigener UMDF2-IddCx-1.4-Treiber (`osmium_idd`)
- **Android Mobile**: Flutter, Kotlin, C++20 NDK, `MediaCodec`, `AAudio`, `MediaProjection`, `AccessibilityService`, `NotificationListenerService`
- Lizenziert unter der **[MIT-Lizenz](./LICENSE)** (Upstream Copyright © 2026 Dev. CodeCubist). Hinweise zu Sicherheit und Support unter [SECURITY.md](./SECURITY.md) und [SUPPORT.md](./SUPPORT.md).
