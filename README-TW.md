<div align="center">
  <img src="./assets/osmium_logo.svg" alt="Osmium Next Logo" width="128" />
  <h1>Osmium Next</h1>
  <p>
    <strong>4K 240FPS 超低延遲遠端桌面、遊戲串流、AI Agent 遠端控制台與跨裝置協作套件</strong><br />
    <sub>基於開源上游專案 <a href="https://github.com/OsmiumRemote/Osmium"><strong>Osmium (OsmiumRemote/Osmium)</strong></a> 深度重構與強化</sub>
  </p>

  ![Version](https://img.shields.io/badge/Version-next--2.1-blue)
  ![Protocol](https://img.shields.io/badge/Protocol-1.3.0.0-0ea5e9)
  ![Platform](https://img.shields.io/badge/Platform-Windows%2010%2F11%20(x64)%20%7C%20Android%208%2B%20(arm64)-brightgreen)
  ![License](https://img.shields.io/badge/License-MIT-orange)

  <p>
    <a href="./README.md">English</a> |
    <a href="./README-CN.md">简体中文</a> |
    <strong>繁體中文</strong> |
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

## 致謝上游原專案與專案關係

**Osmium Next**（`heing8848/osmium-next`）分支自並建基於開源專案 **[Osmium](https://github.com/OsmiumRemote/Osmium)**（`OsmiumRemote/Osmium`，由 **Dev. CodeCubist / Osmium Dev Team** 依據 **MIT 授權條款** 發布）。

由衷感謝上游原專案團隊打造的高效能跨平台遠端串流基礎架構（DXGI / FFmpeg / Opus / SDL3、WinUI 3 桌面介面、Flutter Android 用戶端、WebRTC / KCP / 中繼架構、`1.3.0.0` 通訊協定以及 [Osmium Web](https://web.osmiumremote.org) / [OsmiumWeb](https://github.com/OsmiumRemote/OsmiumWeb) 等生態系）。

**Osmium Next** 維持與上游 **`1.3.0.0` 信令協定**及 `api.osmiumremote.org` 生態的相容性，並針對 **3D/PC 遊戲核心級硬體鍵鼠、BBR+RACK 高速檔案傳輸、NAT 穿透打洞與自架部署、無中心 Tailscale/LAN 直連、超級虛擬主螢幕與遠端 USB 穿透、Android 被控、常駐跨裝置通知同步以及 AI Agent 控制台** 進行了全面升級。

---

## 與上游原專案 Osmium (`OsmiumRemote/Osmium`) 核心對比

| 功能維度 | 上游原專案 **Osmium** (`OsmiumRemote/Osmium`) | **Osmium Next** (`heing8848/osmium-next`) |
|---|---|---|
| **遊戲與鍵鼠輸入管線** | 主機端主要採用 `SendInput`，標準三模式游標控制，依需求熱插拔虛擬滑鼠 (`1-1`) | **常駐雙集合 USB/IP 核心硬體 HID 滑鼠（`1-1` `Col01` 相對 + `Col02` 絕對，1000Hz）+ 常駐 6KRO 硬體 HID 鍵盤（`1-4`，1000Hz，PS/2 Set 1 與鍵盤配置無關之掃描碼）**；修正 600ms 閒置誤判退回 Bug；Bresenham `±64` 大位移分段；`down → up` 同後端鎖定防卡鍵；**50ms 遊戲鎖視角偵測**（全透明 `HCURSOR` 位元圖掃描 + 中心回彈 + 緊鎖定）；Windows 端 `>=300Hz` 精密觸控板相容鎖鼠；Android 端重做 **硬體滑鼠直觸**、**點按再拖曳** 與 **360° 遊戲相對視角自動切換** |
| **檔案傳輸與擁塞控制** | 基礎檔案瀏覽器與傳輸佇列 | 自研 **BBR 交付速率控制 + RACK 抗亂序快速重傳 KCP 引擎**；雙 KCP 通道隔離控制指令與檔案資料塊（`conv=1` 控制/ACK，`conv=2` 資料，`2048` 視窗，Tailscale 安全 `1080B` MTU）；接收端零延遲尾端 ACK；**6 並發滿速 / 3 並發智慧退讓**；支援 **首頁裝置牆拖曳秒傳**、**檔案總管右鍵傳送** 與 **Android 系統分享隔空傳送** |
| **NAT 穿透與網路韌性** | 標準 ICE / P2P 與官方信令中繼 | **P0+P1 NAT 打洞引擎**：首輪相鄰連接埠預測 (`+1/+2/+3/-1`)、漸進低 TTL 預打洞 (`2→3→4→6→9`)、NAT4↔NAT4 **32-Socket 生日攻擊**與勝出 Socket 晉升；自動偵測 **Tailscale / ZeroTier / EasyTier / WireGuard / Nebula / NetBird** 並過濾代理 TUN 與 Fake-IP (`198.18.0.0/15`)；**固定 UDP 連接埠 (`51200–59999`) + UPnP IGD 自動對映續租**；**一鍵網路自動配好**；**無中心 `DirectPeerSignaling`（TCP/UDP 47991）** 在信令斷線時透過 Tailscale/LAN 直連 |
| **私有化部署與自動更新** | 僅連接官方雲端服務 | 內建零相依 **`selfhost-signaling-server.mjs`** 與 **`coturn.conf.example`**；支援自訂信令、STUN/TURN（DPAPI 加密）；內建 **加速鏡像更新與無彈窗自動重啟安裝器**（遠控更新後自動拉起桌面程式恢復連線） |
| **虛擬顯示與遠端 USB** | 基礎 `osmium_vdd` 與虛擬音訊/滑鼠 | **可自癒 `Root\MttVDD`**（自動修復 `CSConfigFlags=1` 停用旗標與 GPU 綁定 + 崩潰拓撲復原日誌），支援 5 螢幕零重疊擴展與內附 **自研 UMDF2 IddCx 1.4 驅動源碼 (`native/drivers/osmium_idd`)**；新增 **免驅 USB 隨身碟/資料夾遠端盤符掛載** 與 **原生 USB/IP 硬體穿透** |
| **雙向虛擬音訊與麥克風** | 主機音效 + 基礎麥克風透傳 | 修復 `MMDeviceEnumerator` CLSID 與 `SET_INTERFACE` 阻塞；過濾第三方虛擬麥克風；**廣域網路抗封包遺失麥克風上行**（前幀 2x 冗餘、10% Inband FEC、PLC、序號去重與 50ms 緩衝平滑） |
| **AI Agent 與跨裝置協同** | 無 | **AI Agent Harness 遠端控制台**（支援 **Claude Code、Codex、OpenCode、Hermes** 監控、派送任務與 HTTP Hook 手機即時審批）；**跨裝置常駐通知同步**；**多機即時裝置牆**；**Android 被控模式** |
| **支援平台** | Windows、Android、Web (`OsmiumWeb`)、`mac/` | 專注 **Windows 10/11 (x64)** 與 **Android 8+ (arm64-v8a)**，相容上游 `1.3.0.0` 協定（本分支未含 `mac/`，網頁端由上游 `OsmiumWeb` 維護） |

---

## 完整功能與技術特色

### 1. 4K 240FPS 串流與雙向音訊
- **H.264 / HEVC / AV1 硬體編解碼**：支援 NVENC、AMD AMF、Intel QSV、MediaFoundation 與 Android `MediaCodec`，提供 HDR 與 YUV 4:4:4 色彩空間、獨立編解碼 GPU 指定、垂直同步 / 幀步調與三段式 OSD 即時監控。
- **雙向虛擬音訊（`usbip2_ude.sys`）**：Opus 48kHz 音訊串流（支援立體聲 / 5.1 / 7.1）、被控端外放靜音；手機/PC 主控麥克風透過 2x 冗餘 + FEC/PLC 穩健透傳至被控端虛擬麥克風。

### 2. 遊戲級硬體 HID 鍵鼠與跨平台操控 (`next-2.0` / `next-2.1`)
- **常駐 USB/IP HID 滑鼠（`1-1` 相對+絕對雙集合）與鍵盤（`1-4` 6KRO）**：消除 Windows `LLMHF_INJECTED` / `LLKHF_INJECTED` 注入標記，原生地支援各類 3D 遊戲、反作弊與受保護視窗。
- **50ms 遊戲鎖鼠偵測與 Windows 端**：結合隱藏游標、全透明 `HCURSOR` 點陣檢查、`<=16×16` 緊鎖定與中心回彈偵測；Windows 主控端採用精密觸控板相容的置中安全鎖框與 `>=300Hz` 高刷採樣（快捷鍵 `Ctrl+Alt+Shift+M`）。
- **Android 端三種觸控/滑鼠模式**：
  - **硬體滑鼠直觸（預設）**：≥14ms 懸停預熱、滑過 6dp 零等待左鍵拖曳、長按蓄力持續左鍵、雙指右鍵、雙指滾輪、雙指縮放與 14dp 精準雙擊吸附，並可選開「Windows 原生觸屏」。
  - **精細滑鼠指標**：放大鏡精準對位 + 經典 **「輕點一下再按住拖曳」**（攔截首擊防誤雙擊）與長按 320ms 拖曳。
  - **360° 遊戲相對視角**：自動感應電腦鎖視角切換無邊界轉向，支援主指瞄準 + 副指點擊開火與遊戲虛擬按鍵覆蓋層（8 向 WASD 搖桿、可拖視按鍵、自訂組合鍵、零競態輸入法直連）。

### 3. 超級虛擬主螢幕、多螢幕與隱私螢幕
- 依用戶端裝置螢幕比例動態建立隔離虛擬主螢幕（`100%–350%` DPI 與自動橫直向旋轉），完整保留所有實體延伸螢幕且零重疊，中斷連線自動復原原始拓撲；支援多螢幕切換與自訂桌布隱私螢幕。

### 4. BBR+RACK 檔案傳輸、剪貼簿與遠端 USB
- **6 並發無隊頭阻塞傳輸**：控制指令/目錄查詢與資料分流（`conv=1` / `conv=2`），支援 Windows 裝置牆拖曳傳送、右鍵選單傳送、Android 分享選單直傳與斷點暫停續傳。
- **雙向即時剪貼簿**：文字與圖片同步（2–32 MB 可調上限）。
- **遠端 USB 隨身碟 / 資料夾掛載與 USB/IP 穿透**：免驅將本機隨身碟或資料夾掛載為遠端電腦磁碟機代號，或透過 USB/IP 原樣穿透加密狗、手把與序列埠等實體硬體。

### 5. NAT 打洞、無中心直連與私有化部署
- **P0+P1 打洞 + 32-Socket 生日攻擊**：結合鄰近埠預測、低 TTL 預打洞、Tailscale / ZeroTier / EasyTier / WireGuard / Nebula / NetBird 自動組網與一鍵配置防火牆/UPnP/WoL。
- **無中心 `DirectPeerSignaling` (47991)**：雲端信令中斷時仍可經 Tailscale 或區域網路完成 ECDH P-256 + AES-256-GCM 加密直連。
- **自架腳本**：附帶零相依 [`scripts/selfhost-signaling-server.mjs`](./scripts/selfhost-signaling-server.mjs) 與 [`scripts/coturn.conf.example`](./scripts/coturn.conf.example)。

### 6. AI Agent 控制台、通知同步、Android 被控與無人值守
- **AI Agent Harness 控制台**：遠端檢視、派送並即時手機審批 **Claude Code / Codex / OpenCode / Hermes**（內建 Hook 橋接端口 `47621`）。
- **常駐跨裝置通知同步 & Android 被控**：同帳號裝置免開遠端畫面即可互推系統通知與 Agent 審批；支援 Windows/Android 遠端控制已授權的 Android 手機。
- **無人值守與遠控友好更新**：`OsmiumSvc` 開機服務支援 UAC/登入桌面捕獲、WoL 喚醒與遠端電源控制，並支援自動關閉重啟的無人值守遠端更新。

---

---

## 快速上手與私有化部署

1. **下載安裝**：前往 [Releases](https://github.com/heing8848/osmium-next/releases) 下載對應版本的 Windows x64 安裝包（`Osmium-next-*-Windows-Setup.exe`）與 Android ARM64 APK（`Osmium-next-*-Android.apk`）。
2. **驅動與系統服務**：Windows 安裝時依需求勾選虛擬螢幕/虛擬音效卡/外設驅動、檔案總管右鍵傳送選單及 `OsmiumSvc` 系統服務（需系統管理員權限）。
3. **一鍵自動配網（推薦）**：於 Windows 首頁頂部點擊 **「網路打洞與遠端就緒 → 一鍵配好」**，單次 UAC 授權即可完成防火牆放行、UPnP 對映與有線網卡 WoL 設定。
4. **私有化部署自架信令與 TURN（選用）**：
   ```bash
   node scripts/selfhost-signaling-server.mjs --port 8787 --stun-host turn.example.com --stun-port 3478
   ```
   依 [`scripts/coturn.conf.example`](./scripts/coturn.conf.example) 部署 `coturn` 後，於雙端「設定 → 網路」填入自訂信令、STUN 與 TURN 位址。

## 建置與自動化驗證

- **原生 C++ 引擎**：`MSBuild.exe native\osmium-engine\OsmiumEngine.vcxproj /p:Configuration=Release /p:Platform=x64 /m`
- **Windows 用戶端 (.NET 8 WinUI 3)**：`dotnet build src\Osmium.App\Osmium.App.csproj -c Release -p:Platform=x64`
- **Android 用戶端 (Flutter + NDK 28)**：`cd mobile && flutter analyze && flutter build apk --release --target-platform android-arm64`
- **全鏈路自動化驗證**：`node scripts/network-verify.mjs all`

## 技術架構與授權條款

- **Windows 桌面端**：.NET 8、WinUI 3、Windows App SDK
- **原生核心引擎**：C++20、Direct3D 11 / DXGI、FFmpeg、Opus、SDL3、BBR+RACK KCP、mbedTLS / BCrypt、`usbip2_ude.sys`、`MttVDD` / 自研 UMDF2 IddCx 1.4 (`osmium_idd`)
- **Android 行動端**：Flutter、Kotlin、C++20 NDK、`MediaCodec`、`AAudio`、`MediaProjection`、`AccessibilityService`、`NotificationListenerService`
- 本專案依 **[MIT License](./LICENSE)** 授權（上游原創版權 © 2026 Dev. CodeCubist）。安全問題回報與支援指南請見 [SECURITY.md](./SECURITY.md) 與 [SUPPORT.md](./SUPPORT.md)。
