<div align="center">
  <a href="https://github.com/heing8848/osmium-next/releases">
    <img src="./assets/osmium_banner.png" alt="Osmium Next — 4K 240FPS Remote Desktop, Tailscale Direct Connect, File Transfer &amp; Message Hub" width="100%" />
  </a>
  <br /><br />
  <img src="./assets/osmium_logo.png" alt="Osmium Next Logo" width="96" />
  <h1>Osmium Next</h1>
  <p>
    <strong>4K 240FPS 超低遅延リモートデスクトップ・ゲームストリーミング・AI Agent コンソール・クロスデバイス連携スイート</strong><br />
    <sub>オープンソースのオリジナルプロジェクト <a href="https://github.com/OsmiumRemote/Osmium"><strong>Osmium (OsmiumRemote/Osmium)</strong></a> を基盤とした拡張フォーク</sub>
  </p>

  ![Version](https://img.shields.io/badge/Version-next--2.8-2563EB)
  ![Protocol](https://img.shields.io/badge/Protocol-1.3.0.0-0ea5e9)
  ![Platform](https://img.shields.io/badge/Platform-Windows%2010%2F11%20(x64)%20%7C%20Android%208%2B%20(arm64)-brightgreen)
  ![License](https://img.shields.io/badge/License-MIT-orange)

  <p>
    <a href="./README.md">English</a> |
    <a href="./README-CN.md">简体中文</a> |
    <a href="./README-TW.md">繁體中文</a> |
    <strong>日本語</strong> |
    <a href="./README-KO.md">한국어</a> |
    <a href="./README-ES.md">Español</a> |
    <a href="./README-FR.md">Français</a> |
    <a href="./README-DE.md">Deutsch</a> |
    <a href="./README-PT.md">Português</a> |
    <a href="./README-RU.md">Русский</a>
  </p>
</div>

---

## オリジナルプロジェクトへの謝辞と位置づけ

**Osmium Next**（`heing8848/osmium-next`）は、**Dev. CodeCubist / Osmium Dev Team** により **MIT ライセンス** で公開されているオープンソースプロジェクト **[Osmium](https://github.com/OsmiumRemote/Osmium)**（`OsmiumRemote/Osmium`）から派生し、その強力な基盤の上に構築されています。

クロスプラットフォームの低遅延ストリーミングエンジン（DXGI / FFmpeg / Opus / SDL3、WinUI 3 デスクトップ UI、Flutter Android アプリ、WebRTC / KCP / リレー通信基盤、`1.3.0.0` プロトコル、および [Osmium Web](https://web.osmiumremote.org) / [OsmiumWeb](https://github.com/OsmiumRemote/OsmiumWeb)）を開発したオリジナルチームに深く感謝いたします。

**Osmium Next** はオリジナルの **`1.3.0.0` シグナリングプロトコル** および `api.osmiumremote.org` との互換性を維持しつつ、**3D/PC ゲーム向けカーネル HID マウス・キーボード、BBR+RACK 高速ファイル転送、高度な NAT 越え・セルフホスト対応、サーバーレス Tailscale/LAN 直接シグナリング、仮想プライマリディスプレイとリモート USB パススルー、Android 被制御モード、常時通知ミラーリング、AI Agent 制御コンソール** を全面的に強化しています。

---

## オリジナル版 Osmium (`OsmiumRemote/Osmium`) との機能比較

| 機能カテゴリ | オリジナル版 **Osmium** (`OsmiumRemote/Osmium`) | **Osmium Next** (`heing8848/osmium-next`) |
|---|---|---|
| **ゲーム向け入力・マウス/キーボード** | ホスト側 `SendInput` 中心、標準3モードカーソル、オンデマンド仮想マウス着脱 (`1-1`) | **常駐デュアルコレクション USB/IP ハードウェア HID マウス（`1-1` `Col01` 相対 + `Col02` 絶対、1000Hz）＋ 常駐 6KRO HID キーボード（`1-4`、1000Hz、PS/2 Set 1 配列非依存スキャンコード）**；600ms 待機フォールバック不具合を解消；Bresenham `±64` 分割（高速視点移動対応）；`down → up` 同一バックエンド固定；**50ms ゲームカーソル捕捉検出**（`HCURSOR` 全透過ビットマップ検査 + 中心リセンター検出 + タイトクリップ、可視カーソルゲームでの誤ロックを防止）；Windows 側 `>=300Hz` 高精度タッチパッド互換キャプチャ；Android 側 **ハードウェアマウスダイレクトタッチ**・**タップ＆ホールドドラッグ**・**自動連動 360° ゲーム視点モード** |
| **ファイル転送・輻輳制御** | 基本的なファイルブラウザと転送キュー | **BBR 帯域推定 + RACK 耐パケット順序逆転高速再送 KCP エンジン**；制御用 `conv=1` とデータ用 `conv=2` の二系統分離による HoL ブロッキング解消（`2048` ウィンドウ、Tailscale 安全 `1080B` MTU）；ゼロ遅延末尾 ACK；**最大 6 並列**（画面操作時は 3 並列へ自動譲歩）；**デバイスウォールへの D&D 送信**・**エクスプローラー右クリック送信**・**Android 共有シート直接送信** |
| **NAT トラバーサル・ネットワーク耐障害性** | 標準 ICE / P2P と公式シグナリング・リレー | **P0+P1 NAT パンチエンジン**：初回隣接ポート予測 (`+1/+2/+3/-1`)、段階的低 TTL プリパンチ (`2→3→4→6→9`)、NAT4↔NAT4 **32 ソケットバースデーアタック**と勝者ソケット昇格；**Tailscale / ZeroTier / EasyTier / WireGuard / Nebula / NetBird** 自動検出とプロキシ TUN / Fake-IP (`198.18.0.0/15`) 除外；**固定 UDP ポート (`51200–59999`) + UPnP IGD 自動マッピング**；**ワンクリックネットワーク診断＆自動最適化**（ファイアウォール + UPnP + WoL + 高速スタートアップ無効化）；**サーバーレス `DirectPeerSignaling` (TCP/UDP 47991)** による障害時の LAN/Tailscale 直接接続 |
| **セルフホスト・自動アップデート** | 公式サーバー利用のみ | 依存ライブラリ不要の **`selfhost-signaling-server.mjs`**（WebSocket シグナリング + `/relay`・`/relay-audio`）および **`coturn.conf.example`** を同梱；カスタム STUN/TURN 設定（DPAPI 暗号化）；国内向けミラー自動切替＋**リモート接続中もダイアログなしで強制更新・自動再起動するインストーラー** |
| **仮想ディスプレイ・リモート USB** | 基本的な `osmium_vdd` と仮想音声・マウス | **自己修復機能付き `Root\MttVDD`**（`CSConfigFlags=1` 無効化フラグ自動解除、GPU バインド最適化、クラッシュ時トポロジ復旧ジャーナル）、物理マルチモニターを重なりなく保持する 5 画面レイアウト、**独自署名用 UMDF2 IddCx 1.4 ドライバソース (`native/drivers/osmium_idd`)** 同梱；**ドライバ不要のリモート USB ドライブ/フォルダマウント** ＋ **ネイティブ USB/IP 実機デバイスパススルー** |
| **双方向オーディオ・マイクパススルー** | ホスト音声＋基本マイク転送 | `MMDeviceEnumerator` COM CLSID 不具合および `usbip2_ude.sys` `SET_INTERFACE` 停滞を修正；他社仮想マイク回避；**WAN 耐パケットロスマイクアップリンク**（前フレーム 2x 冗長送信、10% Inband FEC、PLC、シーケンス重複排除、50ms ジッタークッション＆5ms フェード平滑化） |
| **AI Agent・クロスデバイス機能** | なし | **AI Agent Harness リモートコンソール**（**Claude Code / Codex / OpenCode / Hermes** の監視・指示送信・HTTP Hook によるモバイルリアルタイム承認）；**常時クロスデバイス通知ミラーリング**；**マルチマシンライブデバイスウォール**；**Android ホストモード**（PC や別スマホから Android を遠隔操作） |
| **対応プラットフォーム** | Windows, Android, Web (`OsmiumWeb`), `mac/` | **Windows 10/11 (x64)** と **Android 8+ (arm64-v8a)** に特化、プロトコル `1.3.0.0` で相互運用可能（本フォークに `mac/` は含まれず、Web 版は本家 `OsmiumWeb` が管理） |

---

## 全機能・特徴の詳細

### 1. 超低遅延 4K 240FPS 映像・双方向音声ストリーミング
- **H.264 / HEVC / AV1** ハードウェアエンコード/デコード（NVENC、AMD AMF、Intel QSV、MediaFoundation、Android `MediaCodec`）、**HDR**、**YUV 4:4:4** カラー、エンコード/デコード GPU 個別選択、V-Sync・フレームペーシング、3 段階 OSD（シンプル / 標準 / 詳細：HID 状態や通信経路を表示）。
- **双方向 Opus 48kHz オーディオ**（ステレオ / 5.1ch / 7.1ch）、ホストスピーカー自動ミュート、仮想スピーカー (`1-3`) および高耐障害性仮想マイク (`1-2`)。

### 2. ゲーム級ハードウェア HID 入力とクロスプラットフォーム操作性 (`next-2.0` / `next-2.1`)
- **常駐 USB/IP HID マウス (`1-1`) ＆ HID キーボード (`1-4`)**：`LLMHF_INJECTED` / `LLKHF_INJECTED` 注入フラグを出さずカーネル HID ドライバ経由で直接入力し、多くの PC ゲームやアンチチート環境で自然に動作します（UAC/ロック画面のセキュアデスクトップ時は SYSTEM エージェント / `SendInput` へ自動連携）。
- **Windows コントローラー**：Surface Book 等の高精度タッチパッドを阻害する `1×1 ClipCursor` を廃止し、中央セーフクリップ＋`>=300Hz` 相対ポーリング、タイトルバーのワンクリックモード切替、`Ctrl+Alt+Shift+M` ショートカット、マルチゲームパッド＆キーマッパーを備えます。
- **Android コントローラー**：
  - **ハードウェアマウスダイレクトタッチ（既定）**：`>=14ms` ホバー予熱、6dp スライドで即座に左クリックドラッグ、長押しで左ボタンホールド、2 本指タップで右クリック、2 本指スクロール、ピンチズーム（1〜4倍）、隣接 UI 誤吸着を防ぐ 14dp ダブルタップ補正。必要に応じて **Windows ネイティブタッチ (`PT_TOUCH`)** へ切替可能。
  - **精密ポインターモード**：ルーペ付き仮想カーソルに加え、**「軽くタップしてから長押しドラッグ」**（初回の誤ダブルクリック抑止）と長押しドラッグに対応。
  - **360° ゲーム相対カメラモード**：PC 側のカーソルロック検知に応じて自動切替可能、無限 360° 視点回転、マルチタッチ射撃、シーン自動切替フローティングバブル、8 方向 WASD スティック＆カスタム仮想ゲームボタンオーバーレイ、PC フルキーボード・直接 IME ブリッジを搭載。

### 3. スーパー仮想ディスプレイ・マルチモニター・プライバシー画面
- クライアント画面比率・DPI（100%〜350%）・縦横回転に合わせた仮想プライマリモニターを即座に生成（`Root\MttVDD` 自動修復機能 + 独自 `osmium_idd` IddCx 1.4 ソース収録）。物理モニター配置を崩さず復元し、セッション中のモニター切替やカスタム壁紙によるプライバシー画面（ホストカーソル非表示含む）をサポートします。

### 4. BBR+RACK 高速ファイル転送・クリップボード・リモート USB
- 制御とデータを完全分離した 6 並列 KCP 転送、デバイスウォールカードへのドラッグ＆ドロップ送信、Windows 右クリック送信、Android システム共有メニュー送信、双方向テキスト＆画像クリップボード同期に対応。
- 追加ドライバ不要の **USB メモリ・指定フォルダのリモートドライブ文字マウント** と、ドングル・シリアル・ゲームパッド等を通せる **USB/IP 生ハードウェアパススルー** を実装。

### 5. NAT 越え・サーバーレス直結・セルフホスト・自動検証
- 32 ソケットバースデーアタック・Tailscale/ZeroTier 等の仮想 VPN 自動認識・UPnP・1 クリック環境構築に加え、クラウドシグナリング障害時も TCP/UDP `47991` で直接暗号化接続する **DirectPeerSignaling** を搭載。
- `scripts/selfhost-signaling-server.mjs` と `scripts/coturn.conf.example` による完全自前構築、`updates/latest.json` 対応の無人アップデート・自動再起動、および検証スクリプト `node scripts/network-verify.mjs all` を備えています。

### 6. AI Agent コンソール・常時通知連携・Android 被制御モード
- リモート PC 上の **Claude Code / Codex / OpenCode / Hermes** を監視し、プロンプト送信や HTTP Hook 経由のモバイルワンタップ承認に対応。
- デスクトップ配信なしでも同アカウント間で Windows (`wpndatabase.db`) と Android (`NotificationListenerService`) の通知・Agent 承認通知を双方向同期。
- **Android ホストモード** により `MediaProjection` + `MediaCodec` + `AccessibilityService` を用いて Android 端末を他端末から遠隔操作できます。

---

---

## クイックスタート・セルフホスト構成

1. **ダウンロード＆インストール**：[Releases](https://github.com/heing8848/osmium-next/releases) から Windows x64 インストーラ（`Osmium-next-*-Windows-Setup.exe`）と Android ARM64 APK（`Osmium-next-*-Android.apk`）を入手します。
2. **ドライバ・システムサービス**：Windows インストール時に仮想ディスプレイ・仮想オーディオ/USB ドライバ、エクスプローラー右クリック送信、`OsmiumSvc` サービスを有効化できます（管理者権限が必要）。
3. **ワンクリックネットワーク最適化**：Windows ホーム上部の **「ネットワーク診断 / 自動設定」** から 1 回の UAC 承認でファイアウォール、UPnP、有線 NIC WoL を一括設定できます。
4. **セルフホスト（任意）**：
   ```bash
   node scripts/selfhost-signaling-server.mjs --port 8787 --stun-host turn.example.com --stun-port 3478
   ```
   [`scripts/coturn.conf.example`](./scripts/coturn.conf.example) を参考に `coturn` を構築し、双方の「設定 → ネットワーク」に URL を入力します。

## ビルド・自動検証

- **ネイティブ C++ エンジン**：`MSBuild.exe native\osmium-engine\OsmiumEngine.vcxproj /p:Configuration=Release /p:Platform=x64 /m`
- **Windows アプリ (.NET 8 WinUI 3)**：`dotnet build src\Osmium.App\Osmium.App.csproj -c Release -p:Platform=x64`
- **Android アプリ (Flutter + NDK 28)**：`cd mobile && flutter analyze && flutter build apk --release --target-platform android-arm64`
- **統合自動検証スイート**：`node scripts/network-verify.mjs all`

## 技術スタック・ライセンス

- **Windows デスクトップ**：.NET 8, WinUI 3, Windows App SDK
- **ネイティブコアエンジン**：C++20, Direct3D 11 / DXGI, FFmpeg, Opus, SDL3, BBR+RACK KCP, mbedTLS / BCrypt, `usbip2_ude.sys`, `MttVDD` / 独自 UMDF2 IddCx 1.4 (`osmium_idd`)
- **Android モバイル**：Flutter, Kotlin, C++20 NDK, `MediaCodec`, `AAudio`, `MediaProjection`, `AccessibilityService`, `NotificationListenerService`
- **[MIT License](./LICENSE)** の下で公開されています（オリジナル著作権 © 2026 Dev. CodeCubist）。セキュリティ報告は [SECURITY.md](./SECURITY.md)、サポートは [SUPPORT.md](./SUPPORT.md) をご参照ください。
