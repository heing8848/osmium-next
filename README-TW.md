<div align="center">
  <a href="https://github.com/heing8848/osmium-next/releases">
    <img src="./assets/osmium_banner.png" alt="Osmium Next — 4K 240FPS 開源遠端桌面、Tailscale 原生直連、3D 遊戲串流、高速檔案傳輸與跨裝置訊息傳遞助手" width="100%" />
  </a>

  <br />
  <br />

  <img src="./assets/osmium_logo.png" alt="Osmium Next 圖示" width="96" />

  <h1>Osmium Next</h1>

  <p>
    <strong>4K 240FPS 超低延遲遠端桌面 · Tailscale 原生直連 · 3D 遊戲硬體鍵鼠 · 高速檔案傳輸 · 跨裝置訊息傳遞助手</strong><br />
    <sub>基於開源上游專案 <a href="https://github.com/OsmiumRemote/Osmium"><strong>Osmium (OsmiumRemote/Osmium)</strong></a> 深度重構與強化 · Windows &amp; Android 免費開源遠端協作套件</sub>
  </p>

  <p>
    <a href="https://github.com/heing8848/osmium-next/releases/latest"><img src="https://img.shields.io/badge/Version-next--2.8-2563EB?style=for-the-badge" alt="最新版本 next-2.8" /></a>
    <a href="https://github.com/heing8848/osmium-next/releases"><img src="https://img.shields.io/github/downloads/heing8848/osmium-next/total?style=for-the-badge&color=0891B2&label=Downloads" alt="下載總量" /></a>
    <img src="https://img.shields.io/badge/Protocol-1.3.0.0-0EA5E9?style=for-the-badge" alt="協定 1.3.0.0" />
    <img src="https://img.shields.io/badge/Platform-Windows%2010%2F11%20x64%20%7C%20Android%208%2B-10B981?style=for-the-badge" alt="Windows 與 Android" />
    <a href="./LICENSE"><img src="https://img.shields.io/badge/License-MIT-6366F1?style=for-the-badge" alt="MIT 授權" /></a>
  </p>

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

## 核心特色亮點（`next-2.8`）

1. **Tailscale 原生零配置直連 & 無中心連線**：原生優先排程 **Tailscale IPv4 (`100.64/10`) 與 IPv6 (`fd7a:`)**、ZeroTier、EasyTier、WireGuard 等組網，自動繞過代理 TUN；`1152B` 零分片 MTU、`10%` 輕量 FEC、`16 Mbps` 軟啟動、`256-bit` 亂序視窗與防隧道乒乓滯回；雲端信令離線時仍可經 `DirectPeerSignaling`（`47991`）端對端加密直連。
2. **4K 240FPS 3D 遊戲級硬體 HID 鍵鼠與 60Hz 解碼追幀**：常駐 1000Hz USB/IP 硬體 HID 滑鼠（`1-1` 單封包 16-bit 相對位移 + 實時 1 深度尾合併零拖尾）與 6KRO 鍵盤（`1-4`）；60Hz 雙 DIB 獨立游標流；60Hz 螢幕（如 Surface Book）具備 `skipPresent` 解碼追幀消除 1.9 秒 IDR 卡頓；Windows 端 `>=500Hz` 精密觸控板相容；Android 端具備自然捲動、懸浮滑鼠按鍵板、鍵盤頂升畫面與 `1.2px` 3D 微操。
3. **BBR+RACK 極速檔案傳輸 & 遠端 USB**：雙 KCP 通道隔離控制面與資料面，最高 6 並發滿速；支援裝置牆拖曳秒傳、Windows 右鍵傳送、Android 系統分享隔空傳送、免驅遠端隨身碟/資料夾盤符映射及原生 USB/IP 硬體直通。
4. **跨裝置訊息傳遞助手（通知鏡像 · 剪貼簿 · 密碼填充 · AI Agent 控制台）**：免開遠端畫面即可常駐雙向同步 Windows 與 Android 通知、2–32MB 文字圖片剪貼簿；自動偵測鎖定畫面 / UAC / Windows Hello PIN 一鍵填充；遠端監控並於手機即時核准 **Claude Code / Codex / OpenCode / Hermes**。
5. **秒級「超級虛擬主螢幕」& 多螢幕保護**：獨立 `virtualDisplayThread` + 單次原子 `SetDisplayConfig` 約 1 秒啟用，支援 Intel+NVIDIA/AMD 混合雙顯卡零拷貝直綁、5 螢幕零重疊拓樸與崩潰還原快照、隱私黑屏，以及 Android 被控模式與零依賴自架信令/中繼伺服器。

---

## 快速開始與驗證

- **下載安裝**：前往 [**GitHub Releases**](https://github.com/heing8848/osmium-next/releases) 下載 Windows x64 安裝檔與 Android arm64 APK。
- **完整中文技術指南**：請參閱 [简体中文完整文档](./README-CN.md) 或 [English Documentation](./README.md)。
- **自動化驗證**：`node scripts/network-verify.mjs all`
- **開源授權**：依據 **[MIT License](./LICENSE)** 釋出，致謝上游原專案 [Osmium (OsmiumRemote/Osmium)](https://github.com/OsmiumRemote/Osmium)。
