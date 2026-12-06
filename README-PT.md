<div align="center">
  <a href="https://github.com/heing8848/osmium-next/releases">
    <img src="./assets/osmium_banner.png" alt="Osmium Next — 4K 240FPS Remote Desktop, Tailscale Direct Connect, File Transfer &amp; Message Hub" width="100%" />
  </a>
  <br /><br />
  <img src="./assets/osmium_logo.png" alt="Osmium Next Logo" width="96" />
  <h1>Osmium Next</h1>
  <p>
    <strong>Área de trabalho remota 4K 240 FPS de latência ultrabaixa, streaming de jogos, console de AI Agents e colaboração entre dispositivos</strong><br />
    <sub>Evolução open-source baseada no projeto original <a href="https://github.com/OsmiumRemote/Osmium"><strong>Osmium (OsmiumRemote/Osmium)</strong></a></sub>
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
    <a href="./README-DE.md">Deutsch</a> |
    <strong>Português</strong> |
    <a href="./README-RU.md">Русский</a>
  </p>
</div>

---

## Créditos ao projeto original e relação

**Osmium Next** (`heing8848/osmium-next`) é um fork aprimorado baseado no projeto open-source **[Osmium](https://github.com/OsmiumRemote/Osmium)** (`OsmiumRemote/Osmium`), criado por **Dev. CodeCubist / Osmium Dev Team** sob a **Licença MIT**.

Agradecemos imensamente à equipe original pela base de streaming de baixa latência (DXGI / FFmpeg / Opus / SDL3, cliente desktop WinUI 3, app Android em Flutter, pilha WebRTC / KCP / Relay, protocolo `1.3.0.0` e ecossistema oficial com [Osmium Web](https://web.osmiumremote.org) / [OsmiumWeb](https://github.com/OsmiumRemote/OsmiumWeb)).

O **Osmium Next** mantém total compatibilidade com o protocolo de sinalização **`1.3.0.0`** e `api.osmiumremote.org`, introduzindo grandes avanços em **periféricos HID a nível de kernel para jogos 3D/PC, transferência de arquivos KCP BBR+RACK em múltiplas vias, perfuração NAT e auto-hospedagem, conexão direta sem servidor via Tailscale/LAN, monitor virtual principal e USB/IP remoto, modo anfitrião Android, espelhamento contínuo de notificações e console de AI Agents**.

---

## Comparação: Osmium Next vs. Osmium original (`OsmiumRemote/Osmium`)

| Categoria | **Osmium** original (`OsmiumRemote/Osmium`) | **Osmium Next** (`heing8848/osmium-next`) |
|---|---|---|
| **Entrada e periféricos Gaming** | Baseado em `SendInput`, 3 modos de cursor padrão, mouse virtual sob demanda (`1-1`) | **Mouse HID USB/IP permanente de coleção dupla (`1-1`: `Col01` relativo + `Col02` absoluto, 1000 Hz) + Teclado HID 6KRO permanente (`1-4`, 1000 Hz, scan codes PS/2 Set 1)**; corrige recuo após 600 ms inativo; divisão Bresenham `±64`; trava `down → up` no mesmo backend; **detecção de captura de cursor em 50 ms** (`HCURSOR` transparente pixel a pixel + center-warp + recorte estrito); captura `>=300 Hz` segura para Touchpads de precisão no Windows; no Android: **Toque direto com mouse de hardware**, **Tocar-segurar-arrastar estilo trackpad/QQ** e **Câmera relativa 360° automática** |
| **Transferência de arquivos e congestionamento** | Explorador e fila simples | **Motor KCP com controle de taxa BBR + retransmissão rápida RACK**; isolamento sem bloqueio HoL (`conv=1` controle/ACK vs. `conv=2` dados, janela `2048`, MTU `1080B` seguro para Tailscale); ACKs imediatos; **6 fluxos paralelos** (`3` em sessão remota); **arrastar e soltar no mural de dispositivos**, **clique direito no Explorer** e **compartilhamento nativo do Android** |
| **NAT Traversal e resiliência** | ICE/P2P padrão + infraestrutura oficial | **Motor NAT P0+P1**: previsão de portas vizinhas na 1.ª rodada (`+1/+2/+3/-1`), pré-abertura com TTL progressivo (`2→3→4→6→9`), **Ataque de Aniversário com 32 sockets** (NAT4↔NAT4); suporte a **Tailscale / ZeroTier / EasyTier / WireGuard / Nebula / NetBird** filtrando TUNs de proxy/Fake-IP; **porta UDP persistente (`51200–59999`) + UPnP IGD**; **configuração em 1 clique**; **fallback sem servidor `DirectPeerSignaling` (TCP/UDP 47991)** |
| **Auto-hospedagem e atualizações** | Apenas servidores oficiais | Inclui **`selfhost-signaling-server.mjs`** sem dependências + **`coturn.conf.example`**; STUN/TURN personalizados com credenciais DPAPI; atualizador com espelho CDN e **instalação silenciosa com reinício automático durante sessões remotas** |
| **Monitor Virtual e USB Remoto** | `osmium_vdd` básico e áudio/mouse virtuais | **`Root\MttVDD` autorreparável** (limpeza de `CSConfigFlags=1`, vinculação de GPU, recuperação de topologia após queda) para até 5 monitores + **código-fonte do driver UMDF2 IddCx 1.4 (`native/drivers/osmium_idd`)**; **montagem de pendrives/pastas sem driver** + **passthrough USB/IP nativo** |
| **Áudio bidirecional e Microfone** | Áudio do sistema + microfone básico | Corrige CLSID `MMDeviceEnumerator` e bloqueio `SET_INTERFACE`; ignora microfones virtuais de terceiros; **microfone resistente a perdas WAN** (redundância 2x, 10% Inband FEC, PLC, buffer de 50 ms com fade suave de 5 ms) |
| **AI Agents e multidispositivo** | Inexistente | **Console remoto AI Agent Harness** (**Claude Code, Codex, OpenCode, Hermes** com aprovação no celular em tempo real via HTTP Hook); **espelho permanente de notificações**; **Mural de dispositivos ao vivo**; **Modo anfitrião Android** (`MediaProjection` + `AccessibilityService`) |
| **Plataformas** | Windows, Android, Web (`OsmiumWeb`), `mac/` | Focado em **Windows 10/11 (x64)** e **Android 8+ (arm64-v8a)**, compatível com o protocolo `1.3.0.0` (`mac/` omitido neste fork; Web mantido no `OsmiumWeb`) |

---

## Principais Recursos

- **Vídeo 4K 240 FPS e Áudio Opus 48 kHz**: Codificação/decodificação por hardware H.264/HEVC/AV1 (NVENC, AMF, QSV, MediaFoundation, `MediaCodec`), HDR, YUV 4:4:4, escolha de GPU, V-Sync, Frame Pacing, OSD completo e áudio estéreo/5.1/7.1 + microfone virtual blindado para WAN.
- **Entrada Gaming HID (`next-2.0` / `next-2.1`)**: Mouse HID relativo/absoluto (`1-1`) e teclado HID 6KRO (`1-4`) em nível de kernel sem flags de injeção; captura Windows `>=300 Hz` amigável a touchpads (`Ctrl+Alt+Shift+M`), controle SDL3 com mapeador; Android com **Toque Direto com Mouse de Hardware** (hover de 14 ms, arrasto imediato após 6 dp, clique direito com 2 dedos, opção Windows Touch), **Trackpad Tocar-e-Arrastar** e **Câmera 360°** com joystick WASD e botões flutuantes.
- **Super Monitor Virtual e Privacidade**: Monitor virtual isolado ajustado à proporção e DPI (`100%–350%`) do cliente sem afetar telas físicas, troca rápida de monitores e tela preta de privacidade.
- **Transferência 6 vias, Área de Transferência e USB**: KCP BBR+RACK sem bloqueio HoL, envio por arrastar no mural/Explorer/Android Share, sincronização instantânea de texto e imagens (`2–32 MB`), além de montagem de unidades USB e túnel USB/IP.
- **Conectividade P2P, Console de AI Agents e Modo Anfitrião Android**: Perfuração NAT de 32 sockets, auto-hospedagem completa, conexão direta sem servidor (`47991`), monitoramento e aprovação de **Claude Code / Codex / OpenCode / Hermes**, notificações contínuas, controle remoto de celulares Android, serviço `OsmiumSvc` e suíte `node scripts/network-verify.mjs all`.

---

---

## Início Rápido e Auto-hospedagem

1. **Baixar e instalar**: Obtenha `Osmium-next-*-Windows-Setup.exe` (Windows 10/11 x64) e `Osmium-next-*-Android.apk` (Android 8+ arm64) em [Releases](https://github.com/heing8848/osmium-next/releases).
2. **Drivers e serviço**: Conceda privilégios de Administrador no Windows para instalar tela virtual, USB/IP HID/áudio (`usbip2_ude.sys`, `Root\MttVDD`), menu de contexto no Explorer e o serviço `OsmiumSvc`.
3. **Configuração de rede em 1 clique**: Acesse **Início → Prontidão de Rede** ou **Configurações → Rede** no Windows para configurar Firewall, UPnP, porta UDP fixa e Wake-on-LAN com um único prompt UAC.
4. **Infraestrutura própria (opcional)**:
   ```bash
   node scripts/selfhost-signaling-server.mjs --port 8787 --stun-host turn.example.com --stun-port 3478
   ```
   Configure o `coturn` com [`scripts/coturn.conf.example`](./scripts/coturn.conf.example) e insira suas URLs personalizadas em **Configurações → Rede**.

## Compilação e Verificação Automatizada

- **Motor nativo C++**: `MSBuild.exe native\osmium-engine\OsmiumEngine.vcxproj /p:Configuration=Release /p:Platform=x64 /m`
- **App Windows (.NET 8 WinUI 3)**: `dotnet build src\Osmium.App\Osmium.App.csproj -c Release -p:Platform=x64`
- **App Android (Flutter + NDK 28)**: `cd mobile && flutter analyze && flutter build apk --release --target-platform android-arm64`
- **Suíte de verificação E2E**: `node scripts/network-verify.mjs all`

## Arquitetura e Licença

- **Desktop Windows**: .NET 8, WinUI 3, Windows App SDK
- **Motor Nativo**: C++20, Direct3D 11 / DXGI, FFmpeg, Opus, SDL3, KCP BBR+RACK, mbedTLS / BCrypt, `usbip2_ude.sys`, `MttVDD` / driver UMDF2 IddCx 1.4 (`osmium_idd`)
- **Mobile Android**: Flutter, Kotlin, C++20 NDK, `MediaCodec`, `AAudio`, `MediaProjection`, `AccessibilityService`, `NotificationListenerService`
- Licenciado sob a **[Licença MIT](./LICENSE)** (Direitos autorais originais © 2026 Dev. CodeCubist). Consulte [SECURITY.md](./SECURITY.md) e [SUPPORT.md](./SUPPORT.md).
