<div align="center">
  <a href="https://github.com/heing8848/osmium-next/releases">
    <img src="./assets/osmium_banner.png" alt="Osmium Next — 4K 240FPS Remote Desktop, Tailscale Direct Connect, File Transfer &amp; Message Hub" width="100%" />
  </a>
  <br /><br />
  <img src="./assets/osmium_logo.png" alt="Osmium Next Logo" width="96" />
  <h1>Osmium Next</h1>
  <p>
    <strong>Bureau à distance 4K 240 FPS à très faible latence, streaming de jeux, console d'agents IA et collaboration multi-appareils</strong><br />
    <sub>Évolution open-source basée sur le projet original <a href="https://github.com/OsmiumRemote/Osmium"><strong>Osmium (OsmiumRemote/Osmium)</strong></a></sub>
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
    <strong>Français</strong> |
    <a href="./README-DE.md">Deutsch</a> |
    <a href="./README-PT.md">Português</a> |
    <a href="./README-RU.md">Русский</a>
  </p>
</div>

---

## Crédits du projet d'origine et filiation

**Osmium Next** (`heing8848/osmium-next`) est un fork enrichi du projet open-source **[Osmium](https://github.com/OsmiumRemote/Osmium)** (`OsmiumRemote/Osmium`, créé par **Dev. CodeCubist / Osmium Dev Team** sous licence **MIT**).

Nous remercions chaleureusement l'équipe d'origine pour le socle de streaming haute performance (DXGI / FFmpeg / Opus / SDL3, interface WinUI 3, application Android Flutter, transport WebRTC / KCP / Relais, protocole `1.3.0.0`, ainsi que [Osmium Web](https://web.osmiumremote.org) et [OsmiumWeb](https://github.com/OsmiumRemote/OsmiumWeb)).

**Osmium Next** reste entièrement interopérable avec le protocole de signalisation **`1.3.0.0`** et `api.osmiumremote.org`, tout en apportant des refontes majeures : **périphériques HID noyau pour jeux 3D/PC, transfert de fichiers KCP BBR+RACK multi-voies, traversée NAT avancée et auto-hébergement, signalisation directe sans serveur via Tailscale/LAN, écran virtuel principal et montage USB/IP, mode hôte Android, synchronisation permanente des notifications et console distante pour AI Agents**.

---

## Comparaison : Osmium Next vs. Osmium d'origine (`OsmiumRemote/Osmium`)

| Domaine | **Osmium** d'origine (`OsmiumRemote/Osmium`) | **Osmium Next** (`heing8848/osmium-next`) |
|---|---|---|
| **Entrées & Périphériques Gaming** | Principalement `SendInput`, 3 modes de curseur standard, souris virtuelle à la demande (`1-1`) | **Souris HID USB/IP noyau permanente à double collection (`1-1` : `Col01` relative + `Col02` absolue, 1000 Hz) + Clavier HID 6KRO permanent (`1-4`, 1000 Hz, scan codes PS/2 Set 1)** ; correction du repli erroné après 600 ms d'inactivité ; découpage Bresenham `±64` ; verrouillage `down → up` sur le même backend ; **détection de capture du curseur à 50 ms** (bitmap `HCURSOR` transparent pixel par pixel + center-warp + confinement strict) ; capture Windows `>=300 Hz` compatible pavés tactiles de précision ; sur Android : **Tactile direct souris matérielle**, **Appui-glisser style trackpad** et **Caméra relative 360° auto-synchronisée** |
| **Transfert de fichiers & Congestion** | Explorateur et file de transfert basiques | **Moteur KCP BBR (contrôle par débit) + RACK (retransmission rapide tolérante au réordonnancement)** ; double canal sans blocage HoL (`conv=1` contrôle/ACK, `conv=2` données, fenêtre `2048`, MTU `1080B` sûr pour Tailscale) ; ACKs finaux instantanés ; **6 voies simultanées** (`3` en session active) ; **glisser-déposer sur le mur d'appareils**, **menu contextuel Explorateur Windows** et **feuille de partage Android** |
| **Traversée NAT & Résilience réseau** | ICE/P2P standard et relais officiels | **Moteur NAT P0+P1** : prédiction des ports voisins dès le 1er tour (`+1/+2/+3/-1`), pré-perçage progressif à faible TTL (`2→3→4→6→9`), **Birthday Attack sur 32 sockets** pour NAT4↔NAT4 ; découverte **Tailscale / ZeroTier / EasyTier / WireGuard / Nebula / NetBird** avec filtrage des TUN proxy/Fake-IP ; **port UDP persistant (`51200–59999`) + mappage UPnP IGD** ; **configuration réseau en 1 clic** (Pare-feu + UPnP + WoL + démarrage rapide) ; **secours sans serveur `DirectPeerSignaling` (TCP/UDP 47991)** |
| **Auto-hébergement & Mises à jour** | Infrastructure cloud officielle uniquement | Scripts autonomes **`selfhost-signaling-server.mjs`** + **`coturn.conf.example`** ; configuration STUN/TURN personnalisée (chiffrée via DPAPI) ; mise à jour par miroir CDN avec **fermeture sans invite et relance automatique après mise à jour à distance** |
| **Écran virtuel & USB distant** | `osmium_vdd` basique et audio/souris virtuels | **`Root\MttVDD` auto-réparateur** (nettoyage `CSConfigFlags=1`, liaison GPU, journal de reprise après crash) gérant jusqu'à 5 moniteurs sans chevauchement + **sources du pilote UMDF2 IddCx 1.4 (`native/drivers/osmium_idd`)** ; **montage de clés USB/dossiers sans pilote** + **tunnel USB/IP natif** |
| **Audio bidirectionnel & Micro** | Audio hôte + micro basique | Correction du CLSID `MMDeviceEnumerator` et du blocage `SET_INTERFACE` sous `usbip2_ude.sys` ; filtrage des micros virtuels tiers ; **liaison micro résistante aux pertes WAN** (redondance 2x, 10% Inband FEC, PLC, tampon 50 ms et fondu 5 ms) |
| **AI Agents & Synergie** | Absent | **Console distante AI Agent Harness** (**Claude Code, Codex, OpenCode, Hermes** avec approbation mobile en direct via Hook HTTP) ; **miroir permanent de notifications** ; **mur de contrôle multi-PC** ; **mode hôte Android** (`MediaProjection` + `AccessibilityService`) |
| **Plateformes** | Windows, Android, Web (`OsmiumWeb`), `mac/` | Axé sur **Windows 10/11 (x64)** et **Android 8+ (arm64-v8a)**, compatible protocole `1.3.0.0` (`mac/` omis dans ce fork ; client Web maintenu sur `OsmiumWeb`) |

---

## Inventaire complet des fonctionnalités

- **Streaming 4K 240 FPS & Audio Opus 48 kHz** : Encodage/décodage matériel H.264/HEVC/AV1 (NVENC, AMF, QSV, MediaFoundation, `MediaCodec`), HDR, YUV 4:4:4, choix du GPU, V-Sync, Frame Pacing, OSD détaillé et audio stéréo / 5.1 / 7.1 + micro virtuel anti-perte WAN.
- **Saisie Gaming HID & Contrôle mobile (`next-2.0` / `next-2.1`)** : Souris HID relative/absolue (`1-1`) et clavier HID 6KRO (`1-4`) sans indicateur d'injection logicielle ; capture Windows `>=300 Hz` compatible Touchpad (`Ctrl+Alt+Shift+M`) ; Android avec **Tactile direct souris matérielle** (survol 14 ms, glisser-déposer instantané 6 dp, maintien clic gauche, clic droit à deux doigts, Option Tactile natif Windows), **Mode Trackpad** (tapoter-puis-maintenir pour glisser) et **Caméra 360°** avec joystick WASD et boutons de jeu personnalisables.
- **Super Écran Virtuel & Confidentialité** : Écran virtuel isolé adapté à l'écran et au DPI (`100%–350%`) du client sans perturber les écrans physiques, bascule multi-moniteurs et écran noir de confidentialité personnalisé.
- **Transferts 6 voies, Presse-papiers & USB** : Moteur KCP BBR+RACK, glisser-déposer sur les cartes d'appareils, clic droit Windows, menu Partager Android, presse-papiers texte/image temps réel, partage de disques/dossiers et USB/IP natif.
- **Console AI Agents, Notifications, Hôte Android & Services système** : Pilotage de Claude Code / Codex / OpenCode / Hermes, notifications synchronisées hors session, prise en main d'appareils Android, service système `OsmiumSvc` (UAC/Winlogon/WoL/alimentation) et validation automatisée (`node scripts/network-verify.mjs all`).

---

---

## Démarrage rapide & Auto-hébergement

1. **Téléchargement et installation** : Récupérez `Osmium-next-*-Windows-Setup.exe` (Windows 10/11 x64) et `Osmium-next-*-Android.apk` (Android 8+ arm64) depuis [Releases](https://github.com/heing8848/osmium-next/releases).
2. **Pilotes et service système** : Accordez les droits administrateur lors de l'installation Windows pour déployer l'écran virtuel, les périphériques USB/IP (`usbip2_ude.sys`, `Root\MttVDD`), le menu contextuel et le service `OsmiumSvc`.
3. **Optimisation réseau en 1 clic** : Utilisez **Accueil → Préparation réseau** ou **Paramètres → Réseau** sous Windows pour configurer le pare-feu, UPnP, le port UDP persistant et Wake-on-LAN en une seule invite UAC.
4. **Serveur privé (optionnel)** :
   ```bash
   node scripts/selfhost-signaling-server.mjs --port 8787 --stun-host turn.example.com --stun-port 3478
   ```
   Configurez `coturn` via [`scripts/coturn.conf.example`](./scripts/coturn.conf.example), puis renseignez vos adresses dans **Paramètres → Réseau**.

## Compilation & Vérification automatisée

- **Moteur natif C++** : `MSBuild.exe native\osmium-engine\OsmiumEngine.vcxproj /p:Configuration=Release /p:Platform=x64 /m`
- **Client Windows (.NET 8 WinUI 3)** : `dotnet build src\Osmium.App\Osmium.App.csproj -c Release -p:Platform=x64`
- **Client Android (Flutter + NDK 28)** : `cd mobile && flutter analyze && flutter build apk --release --target-platform android-arm64`
- **Tests automatisés** : `node scripts/network-verify.mjs all`

## Stack technique & Licence

- **Windows Desktop** : .NET 8, WinUI 3, Windows App SDK
- **Moteur natif** : C++20, Direct3D 11 / DXGI, FFmpeg, Opus, SDL3, KCP BBR+RACK, mbedTLS / BCrypt, `usbip2_ude.sys`, `MttVDD` / pilote UMDF2 IddCx 1.4 (`osmium_idd`)
- **Mobile Android** : Flutter, Kotlin, C++20 NDK, `MediaCodec`, `AAudio`, `MediaProjection`, `AccessibilityService`, `NotificationListenerService`
- Distribué sous **[Licence MIT](./LICENSE)** (Copyright d'origine © 2026 Dev. CodeCubist). Voir [SECURITY.md](./SECURITY.md) et [SUPPORT.md](./SUPPORT.md).
