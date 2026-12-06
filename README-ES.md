<div align="center">
  <a href="https://github.com/heing8848/osmium-next/releases">
    <img src="./assets/osmium_banner.png" alt="Osmium Next — 4K 240FPS Remote Desktop, Tailscale Direct Connect, File Transfer &amp; Message Hub" width="100%" />
  </a>
  <br /><br />
  <img src="./assets/osmium_logo.png" alt="Osmium Next Logo" width="96" />
  <h1>Osmium Next</h1>
  <p>
    <strong>Escritorio remoto 4K a 240 FPS de latencia ultrabaja, streaming de videojuegos, consola remota de AI Agents y colaboración multidispositivo</strong><br />
    <sub>Evolución de código abierto basada en el proyecto original <a href="https://github.com/OsmiumRemote/Osmium"><strong>Osmium (OsmiumRemote/Osmium)</strong></a></sub>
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
    <strong>Español</strong> |
    <a href="./README-FR.md">Français</a> |
    <a href="./README-DE.md">Deutsch</a> |
    <a href="./README-PT.md">Português</a> |
    <a href="./README-RU.md">Русский</a>
  </p>
</div>

---

## Reconocimiento al proyecto original y relación

**Osmium Next** (`heing8848/osmium-next`) es un fork mejorado y basado en el proyecto de código abierto **[Osmium](https://github.com/OsmiumRemote/Osmium)** (`OsmiumRemote/Osmium`, creado por **Dev. CodeCubist / Osmium Dev Team** bajo la **Licencia MIT**).

Agradecemos sinceramente al equipo original por desarrollar la arquitectura base de streaming de baja latencia (DXGI / FFmpeg / Opus / SDL3, cliente WinUI 3, app Android en Flutter, pila WebRTC / KCP / Relay, protocolo `1.3.0.0` y el ecosistema oficial incluyendo [Osmium Web](https://web.osmiumremote.org) y [OsmiumWeb](https://github.com/OsmiumRemote/OsmiumWeb)).

**Osmium Next** mantiene total compatibilidad con el protocolo de señalización **`1.3.0.0`** y `api.osmiumremote.org`, añadiendo profundas mejoras en **periféricos HID a nivel de kernel para juegos 3D/PC, transferencia de archivos BBR+RACK de múltiples carriles, penetración NAT y autoalojamiento, conexión directa sin servidor vía Tailscale/LAN, pantalla virtual principal con montaje USB remoto, modo anfitrión en Android, sincronización permanente de notificaciones y consola de AI Agents**.

---

## Comparativa: Osmium Next vs. Osmium original (`OsmiumRemote/Osmium`)

| Área | **Osmium** original (`OsmiumRemote/Osmium`) | **Osmium Next** (`heing8848/osmium-next`) |
|---|---|---|
| **Entrada y periféricos Gaming** | Basado principalmente en `SendInput`, 3 modos de cursor estándar y conexión bajo demanda (`1-1`) | **Ratón HID USB/IP de doble colección permanente (`1-1`: `Col01` relativo + `Col02` absoluto, 1000 Hz) + Teclado HID 6KRO permanente (`1-4`, 1000 Hz, códigos PS/2 Set 1)**; corrige el fallo de retorno tras 600 ms inactivo; segmentación Bresenham `±64`; bloqueo `down → up` en el mismo backend; **detección de bloqueo de cursor a 50 ms** (`HCURSOR` transparente píxel a píxel + center-warp + recorte estricto); bloqueo seguro para touchpads de precisión a `>=300 Hz` en Windows; **Toque directo con ratón físico**, **tocar-mantener-arrastrar estilo trackpad/QQ** y **cámara relativa 360° automática** en Android |
| **Transferencia de archivos y congestión** | Explorador de archivos y cola básicos | **Motor KCP con ritmo BBR + retransmisión rápida RACK antidesorden**; separación sin bloqueo HoL entre control/ACK (`conv=1`) y datos (`conv=2`, ventana `2048`, MTU `1080B` seguro para Tailscale); ACKs finales sin demora; **6 carriles simultáneos** (`3` en sesión remota); **arrastrar y soltar al muro de dispositivos**, **clic derecho en Explorador de Windows** y **Hoja de compartir de Android** |
| **NAT Traversal y resiliencia de red** | ICE/P2P estándar y señalización/relay oficiales | **Motor NAT P0+P1**: predicción de puertos vecinos en 1.ª ronda (`+1/+2/+3/-1`), pre-punch con TTL progresivo (`2→3→4→6→9`), **Ataque de Cumpleaños con 32 sockets** para NAT4↔NAT4; detección de **Tailscale / ZeroTier / EasyTier / WireGuard / Nebula / NetBird** filtrando TUNs proxy y Fake-IP; **puerto UDP fijo (`51200–59999`) + UPnP IGD automático**; **configuración en 1 clic** (Firewall + UPnP + WoL + inicio rápido); **`DirectPeerSignaling` sin servidor (TCP/UDP 47991)** ante caídas en la nube |
| **Autoalojamiento y actualizaciones** | Solo servidores oficiales en la nube | Incluye **`selfhost-signaling-server.mjs`** sin dependencias externas + **`coturn.conf.example`**; STUN/TURN personalizados cifrados con DPAPI; actualizaciones vía GitHub con **espejo CDN y reinstalación desatendida con reinicio automático en sesión remota** |
| **Pantalla virtual y USB remoto** | `osmium_vdd` básico y audio/ratón virtuales | **`Root\MttVDD` autorreparable** (limpieza de `CSConfigFlags=1`, enlace GPU y diario de recuperación tras fallos) para topologías de hasta 5 monitores + **código fuente del controlador UMDF2 IddCx 1.4 (`native/drivers/osmium_idd`)**; **montaje de unidades USB/carpetas sin drivers** + **túnel USB/IP nativo para hardware físico** |
| **Audio bidireccional y micrófono** | Audio del sistema + reenvío básico de mic | Corrige CLSID de `MMDeviceEnumerator` y bloqueo `SET_INTERFACE` en `usbip2_ude.sys`; evita micrófonos virtuales de terceros; **micrófono resistente a pérdida WAN** (redundancia 2x del frame anterior, 10% Inband FEC, PLC, buffer de 50 ms con fundido de 5 ms) |
| **AI Agents y flujos multidispositivo** | No disponible | **Consola remota de AI Agent Harness** (**Claude Code, Codex, OpenCode, Hermes** con aprobaciones móviles en tiempo real vía HTTP Hook); **espejo permanente de notificaciones**; **Muro de dispositivos en vivo**; **Modo anfitrión en Android** (`MediaProjection` + `AccessibilityService`) |
| **Plataformas** | Windows, Android, Web (`OsmiumWeb`), `mac/` | Enfocado en **Windows 10/11 (x64)** y **Android 8+ (arm64-v8a)** con interoperabilidad en protocolo `1.3.0.0` (`mac/` omitido en este fork; cliente Web mantenido en `OsmiumWeb`) |

---

## Todas las funciones y características

### 1. Streaming de vídeo 4K 240 FPS y audio bidireccional
- Códecs por hardware **H.264, HEVC y AV1** (NVENC, AMF, QSV, MediaFoundation, Android `MediaCodec`), soporte **HDR**, **YUV 4:4:4**, selección independiente de GPU de codificación/decodificación, V-Sync, Frame Pacing y telemetría OSD en 3 niveles.
- Audio **Opus a 48 kHz** (estéreo, 5.1, 7.1 en Windows), silenciado automático de altavoces del host (`1-3`) y micrófono virtual (`1-2`) con protección frente a pérdida de paquetes WAN.

### 2. Periféricos HID de nivel gaming y control móvil (`next-2.0` / `next-2.1`)
- **Ratón (`1-1`) y Teclado (`1-4`) HID permanentes por kernel**: Sin marcas `LLMHF_INJECTED` ni `LLKHF_INJECTED` en el escritorio predeterminado; máxima compatibilidad con juegos DirectInput/RawInput y software protegido.
- **Cliente Windows**: Captura relativa a `>=300 Hz` con caja de recorte centrada compatible con touchpads de precisión (como Surface Book), interruptor rápido en barra superior y atajo `Ctrl+Alt+Shift+M`. Soporte multijugador de mandos SDL3 y mapeador integrado.
- **Cliente Android**:
  - **Toque directo con ratón físico (predeterminado)**: Precalentamiento hover `>=14 ms`, arrastre instantáneo tras 6 dp, pulsación sostenida para mantener clic izquierdo, toque con dos dedos para clic derecho, desplazamiento con dos dedos, pellizco para zoom (`1x–4x`) y ajuste de doble toque a `14 dp` (con opción para activar **Windows Native Touch**).
  - **Puntero de precisión**: Lupa de puntería y gesto **Tocar-Mantener-Arrastrar** sin dobles clics accidentales.
  - **Cámara relativa 360°**: Cambio automático al detectar bloqueo de cursor 3D en PC, apuntado continuo, disparo multitáctil, burbuja flotante contextual por aplicación, joystick WASD de 8 direcciones, botones virtuales personalizables y teclado completo con puente IME directo.

### 3. Super Pantalla Virtual, Multimonitor y Privacidad
- Genera un monitor virtual principal adaptado a la proporción, DPI (`100%–350%`) y orientación del cliente manteniendo intactos los monitores físicos y restaurando la topología al desconectar. Incluye cambio rápido entre monitores y **Pantalla de Privacidad** con fondo personalizado.

### 4. Transferencia BBR+RACK, Portapapeles y USB Remoto
- Transferencia a **6 carriles** sin bloqueo HoL, envío arrastrando a tarjetas del muro de dispositivos, menú contextual del Explorador de Windows, envío múltiple desde el menú Compartir de Android, portapapeles de texto e imágenes en tiempo real (`2–32 MB`), y montaje remoto de memorias USB / carpetas o passthrough USB/IP nativo (`usbip2_ude.sys`).

### 5. Conectividad P2P extrema, AI Agent Harness y Modo Anfitrión Android
- Perforación NAT P0+P1, autoalojamiento completo (`selfhost-signaling-server.mjs` + `coturn.conf.example`), conexión directa `DirectPeerSignaling` sin servidor (puerto `47991`), servicio de arranque `OsmiumSvc` (UAC/Winlogon/WoL/Energía remota), actualizaciones silenciosas sin interrupciones, consola remota para **Claude Code / Codex / OpenCode / Hermes**, notificaciones permanentes entre dispositivos y control remoto hacia teléfonos Android.

---

---

## Inicio rápido y autoalojamiento

1. **Descargar e instalar**: Obtén `Osmium-next-*-Windows-Setup.exe` (Windows 10/11 x64) y `Osmium-next-*-Android.apk` (Android 8.0+ arm64) desde [Releases](https://github.com/heing8848/osmium-next/releases).
2. **Controladores y servicio**: Concede permisos de administrador durante la instalación en Windows para desplegar la pantalla virtual, audio/HID USB/IP (`usbip2_ude.sys`, `Root\MttVDD`), menú contextual y el servicio `OsmiumSvc`.
3. **Configuración de red en 1 clic**: Abre **Inicio → Preparación de red** o **Ajustes → Red** en Windows para configurar firewall, UPnP, puerto UDP persistente y Wake-on-LAN en una sola autorización UAC.
4. **Infraestructura propia (opcional)**:
   ```bash
   node scripts/selfhost-signaling-server.mjs --port 8787 --stun-host turn.example.com --stun-port 3478
   ```
   Configura `coturn` usando [`scripts/coturn.conf.example`](./scripts/coturn.conf.example) e introduce tus URLs en **Ajustes → Red** en Windows y Android.

## Compilación y verificación automatizada

- **Motor nativo C++**: `MSBuild.exe native\osmium-engine\OsmiumEngine.vcxproj /p:Configuration=Release /p:Platform=x64 /m`
- **Aplicación Windows (.NET 8 + WinUI 3)**: `dotnet build src\Osmium.App\Osmium.App.csproj -c Release -p:Platform=x64`
- **Aplicación Android (Flutter + NDK 28)**: `cd mobile && flutter analyze && flutter build apk --release --target-platform android-arm64`
- **Suite de pruebas e invariantes**: `node scripts/network-verify.mjs all`

## Arquitectura técnica y licencia

- **Escritorio Windows**: .NET 8, WinUI 3, Windows App SDK
- **Motor nativo**: C++20, Direct3D 11 / DXGI, FFmpeg, Opus, SDL3, KCP BBR+RACK, mbedTLS / BCrypt, `usbip2_ude.sys`, `MttVDD` / controlador UMDF2 IddCx 1.4 (`osmium_idd`)
- **Móvil Android**: Flutter, Kotlin, C++20 NDK, `MediaCodec`, `AAudio`, `MediaProjection`, `AccessibilityService`, `NotificationListenerService`
- Distribuido bajo la **[Licencia MIT](./LICENSE)** (Copyright original © 2026 Dev. CodeCubist). Consulta [SECURITY.md](./SECURITY.md) y [SUPPORT.md](./SUPPORT.md) para reportes de seguridad o soporte.
