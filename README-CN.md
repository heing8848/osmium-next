<div align="center">
  <img src="./assets/osmium_logo.svg" alt="Osmium Next Logo" width="128" />
  <h1>Osmium Next</h1>
  <p>
    <strong>4K 240FPS 超低延迟远程桌面、游戏串流、AI Agent 远程控制台与跨设备协同套件</strong><br />
    <sub>基于开源上游项目 <a href="https://github.com/OsmiumRemote/Osmium"><strong>Osmium (OsmiumRemote/Osmium)</strong></a> 深度重构与增强</sub>
  </p>

  ![Version](https://img.shields.io/badge/Version-next--2.1-blue)
  ![Protocol](https://img.shields.io/badge/Protocol-1.3.0.0-0ea5e9)
  ![Platform](https://img.shields.io/badge/Platform-Windows%2010%2F11%20(x64)%20%7C%20Android%208%2B%20(arm64)-brightgreen)
  ![License](https://img.shields.io/badge/License-MIT-orange)

  <p>
    <a href="./README.md">English</a> |
    <strong>简体中文</strong> |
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

## 致谢上游原项目与项目关系

**Osmium Next**（`heing8848/osmium-next`）派生自并基于开源项目 **[Osmium](https://github.com/OsmiumRemote/Osmium)**（`OsmiumRemote/Osmium`，由 **Dev. CodeCubist / Osmium Dev Team** 以 **MIT 协议** 开源）。

衷心感谢上游原项目团队打造的跨平台低延迟串流底座（DXGI / FFmpeg / Opus / SDL3、WinUI 3 桌面界面、Flutter Android 客户端、WebRTC / KCP / 中继体系、`1.3.0.0` 协议及 [Osmium Web 网页端](https://web.osmiumremote.org) / [OsmiumWeb 仓库](https://github.com/OsmiumRemote/OsmiumWeb) 等生态）。

**Osmium Next** 在完全兼容上游 **`1.3.0.0` 信令协议**与 `api.osmiumremote.org` 生态的同时，围绕 **3D/PC 游戏内核级键鼠外设、BBR+RACK 高速文件传输、极端 NAT 穿透打洞与私有化自建、无中心 Tailscale/LAN 直连、超级虚拟主屏与远程 U 盘/USB 直通、Android 被控、常驻跨设备通知同步以及 AI Agent 远程控制台** 进行了系统性深度重构与扩展。

---

## 与上游原项目 Osmium (`OsmiumRemote/Osmium`) 核心对比

| 能力维度 | 上游原项目 **Osmium** (`OsmiumRemote/Osmium`) | **Osmium Next** (`heing8848/osmium-next`) |
|---|---|---|
| **游戏与键鼠输入管线** | 主机端主要使用 `SendInput`，常规三模式光标处理，按需热插拔虚拟鼠标 (`1-1`) | **常驻双集合 USB/IP 内核硬件 HID 鼠标（`1-1` `Col01` 相对 + `Col02` 绝对，1000Hz）+ 常驻 6KRO 硬件 HID 键盘（`1-4`，1000Hz，PS/2 Set 1 布局无关扫描码）**；根治 600ms 静置退回 `SendInput` 的 Bug；Bresenham `±64` 甩枪分段拆分；`down → up` 同后端锁定防卡键；**50ms 游戏锁视角检测**（`HCURSOR` 逐像素全透明位图检测 + `SetCursorPos` 中心回弹 + 紧锁定，不误锁可见光标游戏）；Windows 端 `>=300Hz` 且适配精密触控板的中心安全框锁鼠；Android 端重做 **硬件鼠标直触**、**QQ/触控板式轻点再按住拖拽** 与 **360° 游戏相对视角自动联动** |
| **文件传输与拥塞控制** | 基础文件浏览器与传输队列 | 自研 **BBR 交付速率控制 + RACK 抗乱序快重传 KCP 引擎**；控制面与数据面双通道隔离无队头阻塞（`conv=1` 控制/RPC/ACK，`conv=2` 数据块，`2048` 窗口，Tailscale 安全 `1080B` MTU）；接收端突发零延迟尾部 ACK；**6 并发满速 / 3 并发避让**；支持 **主页设备墙卡片拖拽秒传**、**Windows 资源管理器右键发送**、**Android 系统分享菜单隔空投送**、自定义接收目录 |
| **NAT 穿透打洞与网络韧性** | 标准 ICE / P2P 与官方信令中继 | **P0+P1 NAT 打洞引擎**：首轮邻近端口预测 (`+1/+2/+3/-1`)、渐进低 TTL 预打洞 (`2→3→4→6→9`)、NAT4↔NAT4 **32-Socket 生日攻击**与获胜 Socket 自动晋升；自动识别 **Tailscale / ZeroTier / EasyTier / WireGuard / Nebula / NetBird** 并过滤代理 TUN 与 `198.18.0.0/15` Fake-IP；**固定直连 UDP 端口 (`51200–59999`) + UPnP IGD 自动端口映射续租**；**网络打洞与就绪体检 + 一键自动配好**（防火墙 + UPnP + 有线网卡 WoL + 关闭快速启动）；**无中心 `DirectPeerSignaling`（TCP/UDP 47991）** 在云端信令宕机时经 Tailscale/局域网直连 |
| **私有化部署与自动更新** | 仅连接官方云端信令与中继 | 内置零依赖 **`selfhost-signaling-server.mjs`**（WebSocket 信令 + 二进制 `/relay`、`/relay-audio`）与 **`coturn.conf.example`**；支持自定义信令、STUN/TURN（DPAPI 加密凭据）；GitHub Release 更新接入 **国内 CDN 镜像 (`ghfast.top`)**，支持 **远程操控无弹窗静默升级并自动重启恢复** |
| **超级虚拟屏与远程 USB** | 基础 `osmium_vdd` 与虚拟键鼠/音频 | **可自愈 `Root\MttVDD`**（自动清除硬件配置级 `CSConfigFlags=1` 禁用标记、按活跃物理 GPU 生成 `vdd_settings.xml`、OsmiumSvc 租约防竞态与崩溃恢复日志），支持 5 屏零重叠拓扑保持与内附 **自研签名 UMDF2 IddCx 1.4 驱动源码 (`native/drivers/osmium_idd`)**；新增 **免驱 U 盘/文件夹远端盘符映射** 与 **原生 USB/IP 硬件直通** |
| **双向虚拟音频与麦克风上行** | 系统声音播放 + 基础麦克风透传 | 根治 `MMDeviceEnumerator` COM CLSID 错误与 `usbip2_ude.sys` `SET_INTERFACE` 阻塞；自动避开第三方虚拟麦；新增 **广域网抗丢包麦克风上行**（前一帧 2x 精确冗余捎带、`OPUS_SIGNAL_VOICE`、10% Inband FEC、PLC、序号去重与 50ms 抖动缓冲/5ms 淡入淡出） |
| **AI Agent 与跨设备协同** | 无 | **AI Agent Harness 远程控制台**（监控/派发/续接 **Claude Code、Codex、OpenCode、Hermes**，HTTP Hook 手机实时审批与问答）；**跨设备常驻通知同步**（无需开启桌面流即可互推通知与 Agent 审批）；**多机实时设备墙**；**Android 被控模式**（支持电脑控手机、手机控手机） |
| **平台范围** | Windows、Android、Web (`OsmiumWeb`)、`mac/` | 聚焦 **Windows 10/11 (x64)** 与 **Android 8+ (arm64-v8a)**，协议完全兼容上游 `1.3.0.0` 生态（本分支未包含 `mac/`，Web 端由上游 `OsmiumWeb` 独立维护） |

---

## 全量功能与特性详解

### 一、4K 240FPS 超低延迟音视频串流
- **全格式硬解硬编**：支持 **H.264 / HEVC / AV1** 硬件编码与解码（NVIDIA NVENC、AMD AMF、Intel QSV、MediaFoundation 及软解回退；Android 端基于 `MediaCodec` 零拷贝渲染），支持 **HDR** 与 **YUV 4:4:4** 原彩模式。
- **精细化显示控制**：支持 10–240 FPS、自定义编码/解码 GPU 选择、垂直同步与帧节奏控制、主机侧码率上限解锁（高达 500 Mbps）、三档悬浮统计 OSD（简洁 / 标准 / 详细，实时展示编码、帧率、RTT、链路类型及 HID 键鼠硬件状态）。
- **双向高保真音频**：
  - 被控电脑 → 主控端：Opus 48kHz 串流（支持立体声 / 5.1 / 7.1 声道），可选连接时自动静音被控端外放或失焦静音。
  - 主控端 → 被控电脑虚拟麦克风（`1-2`）：自带前帧 2 倍冗余纠错、Inband FEC 与 50ms 抗抖动平滑缓冲，在公网丢包与 Wi-Fi 抖动下依然保证语音输入（ASR）与通话清晰稳定。

### 二、游戏级虚拟 HID 键鼠与全平台操控体验 (`next-2.0` / `next-2.1`)
- **宿主机常驻 USB/IP 硬件 HID 鼠标（`1-1`）与 HID 键盘（`1-4`）**：
  - 基于已签名 `usbip2_ude.sys` 在会话建立即常驻挂载 1000Hz **双集合 HID 鼠标**（`Report ID 1`：5 键+16 位相对位移+双轴滚轮；`Report ID 2`：`0..32767` 硬件绝对指针）与 1000Hz **6 键无冲 HID 键盘**（PS/2 Set 1 扫描码直译 HID Usage `0x07`，与系统输入法/键盘布局无关）。
  - 在默认桌面下彻底消除 `LLMHF_INJECTED` / `LLKHF_INJECTED` 软件注入标记，兼容 DirectInput/RawInput 3D 游戏与受保护界面；支持 ±64 Bresenham 零误差甩枪分段、亚像素微动累积、按键按下到抬起同后端锁定与断线防卡键自动同步。
- **50ms 高精度游戏光标锁定检测 & Windows 端**：
  - 20Hz 检测光标隐藏、`HCURSOR` 逐像素全透明位图（命中 Unity / Unreal / DX 游戏）、`<=16×16` 紧锁定及 `SetCursorPos` 中心回弹（Center-Warp），同时避免在可见光标游戏（MOBA / 策略 / 卡牌 / 窗口全屏）里误锁视角。
  - Windows 主控端用**画面中心安全框 + 漂移静默回中**替代破坏精密触控板（如 Surface Book）的 `1×1 ClipCursor`；锁鼠态放开至 **≥300Hz** 高刷采集，顶部工具栏提供显眼的一键模式切换按钮与 `Ctrl+Alt+Shift+M` 快捷键。
- **Android 端三大操控模式与游戏虚拟按键**：
  1. **硬件鼠标直触（`directTouch` 默认）**：按下即移动并保证 ≥14ms Hover 预热后再点按，零延迟直接滑屏左键拖拽（拖卡牌/装备/地图/滑块）、原地按住持续蓄力/左键不弹触摸圈、双指点右键、双指滑动滚轮、双指捏合缩放（1x–4x），双击吸附收紧至 `14dp` 防止相邻技能误触；支持一键切回 **Windows 原生多点触屏 (`PT_TOUCH`)**。
  2. **精细鼠标指针（`precisionMouse`）**：虚拟光标与高精度十字放大镜，新增对标 QQ 远程/笔记本触控板的 **「点一下再按住拉动」**（拦截首击防止标题栏误双击/文件误打开）与 **「长按 320ms 抓取拖拽 / 轻点右键」**。
  3. **360° 游戏相对视角（`gameRelative`）**：支持随宿主机 3D 锁视角状态自动切换，滑屏无边界 360° 转向（带精准低死区微动与急转加速曲线），支持主指瞄准+副指点射、顶部状态胶囊一键切回桌面。
  - **场景化智能悬浮球 & 游戏悬浮键**：随远端前台窗口自动切换快捷键组（通用 / 游戏 / 输入 / 编程 / 浏览 / 影音），内置多点触控 8 向 WASD 摇杆、可自定义拖拽编辑的虚拟按键（支持「边按边拖视角」与「点击锁定」）、自定义电脑组合键与零竞态系统输入法直桥。
- **手柄映射**：多手柄透传、ABXY 键值互换、手柄模拟鼠标、后台手柄支持及内置 **手柄键位映射器**。

### 三、超级虚拟主屏、多屏与隐私屏
- **超级虚拟主屏**：一键启用隔离的虚拟主显示器，按手机/副机屏幕比例自动下发定制分辨率、DPI 缩放（100%–350%）与横竖屏自适应旋转；支持多物理屏零重叠扩展保留拓扑并在崩溃/断开后自动还原；内置 `Root\MttVDD` 自动自愈逻辑及自定义 **UMDF2 IddCx 1.4 开源虚拟屏驱动源码**（`native/drivers/osmium_idd`）。
- **多屏切换 & 隐私屏**：会话中一键切换显示器；开启隐私屏后在被控主机显示自定义壁纸并隐藏实体鼠标指针。

### 四、BBR+RACK 极速文件传输、剪贴板与远程 USB
- **高速无队头阻塞文件传输**：
  - 双 KCP 通道分离控制/目录浏览/ACK（`conv=1`）与数据块（`conv=2`，`2048` 窗口，Tailscale 安全 `1080B` MTU），配合 **BBR 速率估计 + RACK 抗乱序快重传**，彻底解决弱网/Tailscale 掉速与目录读取超时；独立传输默认 **6 并发**（远控共存智能避让 **3 并发**，最高可配 `12` 并发）。
  - 支持 **主页设备墙卡片拖拽秒传**、**Windows 资源管理器右键菜单发送**、**Android 系统分享菜单隔空发送多图/文件**、双栏文件管理与自定义保存路径。
- **双向实时剪贴板**：支持文本与图片双向即时同步，内置防回环去重与大小上限设置（2–32 MB）。
- **远程 USB 磁盘与 USB/IP 硬件直通**：
  - **免驱存储映射**：将主控端 U 盘、移动硬盘或指定本地文件夹直接映射为被控电脑盘符，无需额外驱动。
  - **原生 USB/IP 直通**：借助 `usbip2_ude.sys`（配合可选开源 `usbipd-win`）将加密狗、硬件 Key、手柄、串口等物理 USB 设备原样接入被控电脑。

### 五、P0+P1 NAT 穿透、无中心直连与私有化部署
- **全能打洞引擎**：首轮并发邻近端口预测（`+1/+2/+3/-1`）、渐进低 TTL 预打洞（`TTL 2→3→4→6→9`）、NAT4↔NAT4 32-Socket 生日攻击，以及 **Tailscale / ZeroTier / EasyTier / WireGuard / Nebula / NetBird** 多组网自动发现（自动过滤代理 TUN 与 `198.18.0.0/15`）。
- **一键网络就绪与 UPnP**：自动持久分配 `51200–59999` UDP 端口并管理 UPnP IGD 路由器映射续租；一键配置 Windows 防火墙规则、有线网卡 Wake-on-LAN 与关闭快速启动。
- **无中心点对点直连 (`DirectPeerSignaling` TCP/UDP 47991)**：当云端信令暂时异常（502/503）或断网仅余局域网/Tailscale 时，自动通过组网在线表、缓存 IP、LAN 广播或直输 IP 发起 ECDH P-256 + AES-256-GCM 端到端加密连接（同账号基于本地派生 HMAC-SHA256 免密验证）。
- **私有化自建服务**：提供零依赖 [`scripts/selfhost-signaling-server.mjs`](./scripts/selfhost-signaling-server.mjs)（WebSocket 信令 + 二进制视频/音频中继）与 [`scripts/coturn.conf.example`](./scripts/coturn.conf.example) 跨运营商部署模板。

### 六、AI Agent 控制台、常驻通知同步、Android 被控与无人值守
- **AI Agent Harness 远程控制台（Windows & Android）**：自动扫描本机或远端电脑上的 **Claude Code**、**Codex**、**OpenCode** 与 **Hermes** 会话，实时展示运行状态与工具调用/推理时间线，支持远程输入提示词新建或续接任务，并通过内置 HTTP Hook（`127.0.0.1:47621/api/agent/hook`）在手机端实时一键审批工具权限或回答 Agent 提问。
- **跨设备常驻通知同步**：无需开启远程画面，Windows 操作中心通知（读取 `wpndatabase.db`）与 Android 通知栏（`NotificationListenerService`）即可在同账号设备间双向镜像，并第一时间推送 AI Agent 审批提醒。
- **全向设备互控 — Android 被控模式**：手机端一键开启被控后（基于 `MediaProjection` + `MediaCodec` H.264 硬件编码 + `AccessibilityService` 远程手势与系统按键），可用 Windows 电脑或另一台 Android 手机远程控制该手机。
- **多机设备墙 & 无人值守远程自愈更新**：主页「我的设备墙」多列实时画面总览；支持 `OsmiumSvc` 开机自启捕获 UAC/锁屏桌面、远程电源（WoL/关机/重启/睡眠/锁屏）、应用快速启动，以及支持国内加速镜像、**免弹窗强制更新并在升级完成后自动拉起桌面主程序**的远控友好型更新器。

---

## 快速上手与私有化部署

1. **下载安装**：前往 [Releases](https://github.com/heing8848/osmium-next/releases) 下载对应版本的 Windows x64 安装包与 Android ARM64 APK。
2. **驱动与系统服务**：Windows 安装时按需勾选「虚拟屏/虚拟声卡/外设驱动」「右键发送菜单」与「系统辅助服务」（需管理员权限）。
3. **一键自动配网（推荐）**：打开 Windows 主页顶部的 **「网络打洞与远程就绪 → 一键配好」**，单次 UAC 授权即可配齐防火墙、UPnP 映射与网卡 WoL。
4. **私有化部署自建信令与 TURN（可选）**：
   ```bash
   node scripts/selfhost-signaling-server.mjs --port 8787 --stun-host turn.example.com --stun-port 3478
   ```
   参考 [`scripts/coturn.conf.example`](./scripts/coturn.conf.example) 部署 `coturn` 后，在双端「设置 → 网络」填入自建信令与 STUN/TURN 地址即可。

---

## 编译构建与自动化验证

- **原生 C++ 引擎**：`MSBuild.exe native\osmium-engine\OsmiumEngine.vcxproj /p:Configuration=Release /p:Platform=x64 /m`
- **Windows 客户端 (.NET 8 WinUI 3)**：`dotnet build src\Osmium.App\Osmium.App.csproj -c Release -p:Platform=x64`
- **Android 客户端 (Flutter + NDK 28)**：`cd mobile && flutter analyze && flutter build apk --release --target-platform android-arm64`
- **全链路自动化验证**：
  ```powershell
  node scripts/network-verify.mjs all
  ```
  自动校验配置与 DPAPI/SecureStorage 隔离、Tailscale CGNAT 与本机 `OsmiumEngine.dll` 实测打洞加密握手、无中心 `DirectPeerSignaling` E2E 握手与防伪造拦截、诊断状态机、C#/C++ ABI 与 5 屏虚拟拓扑算法，以及自建信令/中继全流程。

---

## 技术栈与开源协议

- **Windows 桌面端**：.NET 8、WinUI 3、Windows App SDK
- **原生核心引擎**：C++20、Direct3D 11 / DXGI、FFmpeg、Opus、SDL3、自研 BBR+RACK KCP、mbedTLS / BCrypt、`usbip2_ude.sys`、`MttVDD` / 自研 UMDF2 IddCx 1.4 (`osmium_idd`)
- **Android 移动端**：Flutter、Kotlin、C++20 NDK、`MediaCodec`、`AAudio`、`MediaProjection`、`AccessibilityService`
- **开源许可**：遵循 **[MIT License](./LICENSE)**（上游版权归 Dev. CodeCubist / Osmium Dev Team 所有）。安全漏洞与问题反馈请参阅 [SECURITY.md](./SECURITY.md) 与 [SUPPORT.md](./SUPPORT.md)。
