<div align="center">
  <a href="https://github.com/heing8848/osmium-next/releases">
    <img src="./assets/osmium_banner.png" alt="Osmium Next — 4K 240FPS 免费开源远程桌面、Tailscale 原生直连、3D 游戏串流、高速文件传输与跨设备信息传递助手" width="100%" />
  </a>

  <br />
  <br />

  <img src="./assets/osmium_logo.png" alt="Osmium Next 图标" width="96" />

  <h1>Osmium Next</h1>

  <p>
    <strong>4K 240FPS 超低延迟远程桌面 · Tailscale 原生直连 · 移动三形态专属优化（手机 / 平板·iPad / 双折·三折叠）· 3D 游戏硬件键鼠 · 满速文件传输</strong><br />
    <sub>基于开源项目 <a href="https://github.com/OsmiumRemote/Osmium"><strong>Osmium (OsmiumRemote/Osmium)</strong></a> 深度重构与增强 · 免费开源替代 <strong>UU 远程 (UU Remote) / ToDesk / 向日葵 (Sunlogin) / Parsec / Moonlight / Sunshine / RustDesk / AnyDesk / TeamViewer</strong></sub>
  </p>

  <p>
    <a href="https://github.com/heing8848/osmium-next/releases/latest"><img src="https://img.shields.io/badge/Version-next--3.0.1-2563EB?style=for-the-badge" alt="最新版本 next-3.0.1" /></a>
    <a href="https://github.com/heing8848/osmium-next/releases"><img src="https://img.shields.io/github/downloads/heing8848/osmium-next/total?style=for-the-badge&color=0891B2&label=Downloads" alt="下载总量" /></a>
    <img src="https://img.shields.io/badge/Protocol-1.3.0.0-0EA5E9?style=for-the-badge" alt="协议 1.3.0.0" />
    <img src="https://img.shields.io/badge/Platform-Windows%20%7C%20macOS(ARM%2BIntel)%20%7C%20iOS%2FiPad%20%7C%20Android%20%7C%20HarmonyOS%20NEXT-10B981?style=for-the-badge" alt="全平台支持 Windows、macOS、iPhone/iPad、Android 与鸿蒙" />
    <a href="./LICENSE"><img src="https://img.shields.io/badge/License-MIT-6366F1?style=for-the-badge" alt="MIT 开源协议" /></a>
  </p>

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

  <p>
    <a href="#全平台下载矩阵">全平台下载</a> ·
    <a href="#移动三形态独立专属优化手机--平板ipad--双折与三折叠">移动三形态专属优化</a> ·
    <a href="#七大核心特色功能next-218">核心特色</a> ·
    <a href="#tailscale-零配置直连教程">Tailscale 教程</a> ·
    <a href="#主流远程桌面横向对比">横向对比</a> ·
    <a href="#常见问题-faq">常见问题</a>
  </p>
</div>

---

## 全平台下载矩阵

| 平台 | 架构 / 设备形态 | 安装包文件名 | 原生核心与说明 |
|---|---|---|---|
| **Windows 10 / 11** | `x64`（主控 + 被控） | `Osmium-next-*-Windows-Setup.exe` | 完整主控与被控、1000Hz USB/IP 硬件键鼠、超级虚拟屏、第二屏幕扩展、隐私控屏与结束锁屏 |
| **Android 8+ / 鸿蒙 4.x** | `arm64-v8a`（**手机 / 安卓平板 / 双折·三折叠**） | `Osmium-next-*-Android.apk` | MediaCodec 硬解 + AAudio + **三形态独立优化（含折叠悬停/2+1 键鼠底座）** + Android 被控 + 跨设备通知镜像 |
| **macOS（Apple Silicon）** | `arm64`（M1 / M2 / M3 / M4） | `Osmium-next-*-macOS-arm64.dmg` | 原生 **VideoToolbox** H.264/HEVC 零拷贝 Metal 渲染 + CoreAudio Opus + 桌面键鼠触控板（含 Cmd→Ctrl） |
| **macOS（Intel）** | `x86_64` | `Osmium-next-*-macOS-x86_64.dmg` | 原生 **VideoToolbox** 硬解 + CoreAudio Opus + 桌面键鼠原生控制 |
| **iOS-iPhone&iPad（iOS / iPadOS 15+）** | `arm64`（**iPhone + iPad 独立大屏形态**） | `Osmium-next-*-iOS-iPhone-iPad.ipa` | 原生 **VideoToolbox** 硬解 + **iPad 人体工学双侧拇指分翼操控 + 手机/平板屏幕投影模式（仅超级屏/镜像/扩展/无线副屏）** + 妙控键盘双指滚轮/Apple Pencil/外接鼠标直通（支持 AltStore / SideStore / TrollStore / Sideloadly 自签安装） |
| **鸿蒙 NEXT（HarmonyOS 5 / 6）** | `arm64-v8a` + `x86_64`（**手机 / 平板 / 双折 Mate X / 三折 Mate XT / `2in1` 电脑**） | `Osmium-next-*-HarmonyOS-NEXT-unsigned.hap` | 纯原生 ArkTS + C++20 NAPI + **OH_VideoDecoder** + **`@ohos.display` 多折态悬停与 2+1 侧翼底座** + **OHAudio**（使用 DevEco Studio 或个人调试证书签名即可安装；鸿蒙 4.x 安装上方 APK） |

> **macOS 首次打开提示**：由于开源免费版 DMG 采用本地 Ad-hoc 签名（无付费苹果公证），首次打开若提示「已损坏或无法验证开发者」，在终端执行 `xattr -dr com.apple.quarantine /Applications/Osmium.app` 即可正常启动。

---

## 为什么选择 Osmium Next？

市面上的远程连接软件往往顾此失彼：主打游戏串流的工具（**UU 远程 / Moonlight / Sunshine / Parsec**）缺少满速文件传输、手机办公交互与跨设备通知协作；主打办公的远控软件（**ToDesk / 向日葵 Sunlogin / RustDesk / AnyDesk / TeamViewer**）则在 3D 游戏中鼠标失灵拖尾、对 Tailscale 组网 MTU 适配差，甚至把高帧率、虚拟显示器与高速传文件锁在付费会员里。

**Osmium Next** 将 **4K 240FPS 3D 游戏级远程连接**、**Tailscale 原生零配置直连**、**BBR+RACK 满速文件传输**、**秒级超级虚拟屏与第二扩展屏**、**被控端隐私防窥与结束自动锁屏** 与 **全天候跨设备信息传递助手（通知镜像 / 双向剪贴板 / 密码 PIN 一键填充 / AI Agent 远程审批）** 融为一体，完全开源免费（MIT 协议），全面覆盖 **Windows 10/11 (x64)**、**macOS (Apple Silicon + Intel)**、**iPhone / iPad (IPA)**、**Android 8+** 与 **鸿蒙 NEXT（手机 / 平板 / 鸿蒙电脑 `2in1`）**。

---

## 移动三形态独立专属优化：手机 · 平板(iPad) · 双折与三折叠

大多数远控软件只是把一套手机界面粗暴等比拉伸到 iPad、安卓平板或折叠屏上，导致大屏空间浪费、折叠屏 16:9 画面上下巨大黑边、按钮压在折痕上或外接键鼠按键错乱。**Osmium Next 的核心优势在于：将移动设备明确划分为「手机 / 平板·iPad / 折叠屏（双折 & 三折）」三大独立形态，每一种形态都有专门设计的布局、操控与硬件外设调优：**

| 移动设备形态 | 典型设备 | Osmium Next 独立专属优化 |
|---|---|---|
| **📱 手机形态（Phone）** | iPhone / 安卓直板机 / 鸿蒙手机 | 单手紧凑悬浮导航与直触滚轮、精细鼠标浮板（左/中/右键 + 滚轮条）、360° 3D 游戏低死区自由视角、**坐标级“仅主动点击输入框才弹出”智能键盘（支持自由设定默认弹出手机输入法或电脑全键盘）**，且支持手动一键开启半屏键鼠底座 |
| **📲 平板 / iPad 形态（Tablet）** | iPad / iPad Pro / 8~14 寸安卓平板 / 鸿蒙 MatePad | **全 6 大页面真正大屏双栏工作区**（左侧常驻展开导航栏、设备墙+右侧实时预览详情检查器、跨设备通知/快速启动/连接/设置双栏分屏，以及**远端电脑+本地平板同屏双栏文件管理器**）；**全界面平板级放大按钮与会话浮层**（顶部 PC 快捷 Dock 一键切换默认手机/电脑键盘、大号鼠标浮板/虚拟 PC 键帽/侧边控制抽屉且零遮挡重叠）；深度适配**妙控键盘双指滚轮、Apple Pencil、外接鼠标左/中/右键直通、隐藏本地双光标与 `Cmd → Ctrl` 映射** |
| **📖 双折叠 & 三折叠形态（Foldable）** | Galaxy Z Fold / 华为 Mate X 双折 / 华为 Mate XT 三折 | 原生接入 Android Jetpack `DisplayFeature` 铰链传感器与鸿蒙 `@ohos.display` 多折态监听，支持 **350ms 折叠切换防抖不断流** 与 **折痕区域零重叠避让**：<br>• **双折半折悬停「迷你笔记本模式」**：上半屏 100% 纯净无遮挡远控画面，下半屏自动展开**三大可一键切换的物理底座**——① **PC 全功能虚拟键盘**（粘滞修饰键 + 方向键 + `F1–F12`）② **高精度大触控板 + 实体左/中/右键与滚轮拖条** ③ **常用快捷键宏面板**（复制粘贴/切窗/桌面/截屏/任务管理器 + 自定义组合键）；<br>• **双折全展方屏智能底座**：近 1:1 / 4:3 屏幕下将 16:9 画面下方黑边区自动变成可收起键鼠底座；<br>• **三折叠「2+1 独立侧翼控制台」**：三屏全展自动切入 10 寸平板大屏模式；单侧微折进入 **2/3 主屏 + 1/3 侧翼独立底座**（支持左/右翼与竖屏底翼） |

> **普通直板机也能体验**：在 **「设置 → 设备形态与折叠屏适配 → 工作区形态」** 或远控会话控制面板内，可直接切换 `自动识别` / `手机模式` / `平板·iPad 大屏` / `双折悬停·迷你本` / `三折 2+1 侧翼控制台`，无需折叠真机也能立即体验与日常使用半屏/侧翼键鼠底座。

---

## 七大核心特色功能（`next-3.0.1`）

### 一、Tailscale 原生直连与零配置内网穿透（免公网 IP）
- **Tailscale IPv4 + IPv6 双栈零级直连**：自动识别 **Tailscale（`100.64.0.0/10` `ts4` 与 `fd7a:115c:a1e0::/48` `ts6`）** 以及 **ZeroTier / EasyTier / WireGuard / Nebula / NetBird** 组网网卡，自动过滤 Clash/Mihomo 代理 TUN 与 `198.18.0.0/15` Fake-IP，无需路由器端口映射。
- **Tailscale 专属流畅传输调优（`next-2.8`）**：
  - 视频分片精准对齐 **`1152B`**（内层 `1276B <= 1280B` WireGuard TUN MTU，零内层分片），低延迟零丢包时 FEC 自动降至 `10%`（总包率降低约 **20%**，大幅减轻 `tailscaled` 压力）；
  - 健康直连软启动码率直达 **`16 Mbps`**（告别 3.5 Mbps 漫长爬坡），VBV 缓冲提升至 **`300 KB`**，收包乱序窗口扩展至 **`256-bit`**，KCP 收包发 ACK 绝不阻塞，彻底消除 38Hz 隧道乒乓震荡。
- **无中心点对点直连 (`DirectPeerSignaling` 端口 `47991`)**：即使公网信令服务器暂时不可达，同一 Tailscale 或局域网内的设备仍可通过本地发现、缓存 IP 或直输 IP 建立 **ECDH P-256 + AES-256-GCM + HMAC-SHA256** 端到端加密直连。
- **P0+P1 全能 NAT 打洞 + 一键配网**：邻近端口预测（`+1/+2/+3/-1`）、低 TTL 预打洞、NAT4↔NAT4 32-Socket 生日攻击、固定 UDP 端口（`51200–59999`）+ UPnP 自动续租，以及 Windows 主页「一键自动配好」（防火墙 + UPnP + 有线网卡 WoL）。

### 二、4K 240FPS 超低延迟 & 3D 游戏级跟手鼠键
- **零拖尾 3D 硬件 HID 键鼠（`next-2.8`）**：基于已签名 `usbip2_ude.sys` 常驻挂载 1000Hz **USB/IP 硬件 HID 鼠标（`1-1`）** 与 **6KRO 硬件 HID 键盘（`1-4`）**，消除 `LLMHF_INJECTED` 注入标记，DirectInput / RawInput 3D 游戏原生响应；采用单包 16-bit 原子相对位移 + **实时 1 深度尾合并**（排队深度从 191 压缩至 `<=1`，100% 保留总转角且严格保序点击/滚轮）+ 单次系统调用合包发送。
- **60Hz 客户端解码追帧（`skipPresent`）**：当 60Hz 笔记本（如 Surface Book）接收主机 90~240fps 串流时，对积压的过渡帧只解码维持参考帧链、跳过冗余 `SwapChain::Present`，根治 250~650ms 画面堆积与每 1.9 秒一次的 IDR 重置卡顿。
- **UU 级 60Hz 独立双 DIB 光标流 & 智能 3D 识别**：独立 60Hz 传输原生 RGBA / 反色硬件光标（零视频编码往返延迟），智能识别 3D 锁视角而不误锁桌面/浏览器；Windows 端 `>=500Hz` 高刷采集并完美兼容 Surface 精密触控板，主机采集端自动提升 D3D11 GPU 调度优先级（`SetGPUThreadPriority`）。
- **手机端三模式 + 办公/游戏全适配**：
  - **硬件鼠标直触（`directTouch`）**：单指自然上下/左右滑动滚轮、轻点即左键、长按 360ms 右键/长按滑动拖拽、双指缩放；可选切回 Windows 原生多点触屏（`PT_TOUCH`）。
  - **精细鼠标指针（`precisionMouse`）**：自带 **悬浮鼠标操作键板**（左键按住拖曳、右键、中键自由方向拖拽、上下滚动滑条），单手也能精准框选拖拽。
  - **360° 游戏自由视角（`gameRelative`）**：`1.2px` 超低起手死区精准微操、副指点射开火、可手动切回桌面覆盖；输入文字时支持 **键盘顶升画面至上半屏**，彻底告别键盘遮挡输入框。

### 三、BBR+RACK 极速文件传输 & 远程 USB 挂载
- **满速无队头阻塞文件传输**：双 KCP 通道分离控制/目录浏览（`conv=1`）与文件数据（`conv=2`，`2048` 窗口），搭载自研 **BBR 速率控制 + RACK 抗乱序快重传**，独立传输默认 **6 并发**（远控同时进行自动避让 3 并发）。
- **像隔空投送一样传文件**：支持 **主页设备墙卡片直接拖拽秒传**、**Windows 资源管理器右键「发送到设备」**、**Android 系统分享菜单一键多图/文件推送**、双栏目录浏览、断点续传与自定义接收路径。
- **免驱远程 U 盘 & 原生 USB/IP 硬件直通**：将本机 U 盘、移动硬盘或任意文件夹零驱动直接映射为远端电脑盘符，或通过 USB/IP 将实体加密狗、手柄、串口设备直通至远端主机。

### 四、跨设备信息传递助手（通知镜像 · 剪贴板 · 密码填充 · AI Agent 控制台）
- **常驻跨设备通知镜像（信息传递助手）**：**无需打开远程桌面画面**，同账号设备即可实时互推 Windows 操作中心通知（`wpndatabase.db`）与 Android 通知栏消息（验证码、微信/工作提醒、系统状态、下载完成通知等）。
- **双向实时剪贴板同步**：文本与高清图片毫秒级双向流转（支持 2–32 MB 上限与防回环保护），手机复制文字/截图、电脑直接 `Ctrl+V` 粘贴。
- **系统密码 / Windows Hello PIN 一键自动填充**：自动识别锁屏界面、UAC 弹窗及 `CredentialUIBroker.exe` Windows 安全性 PIN/密钥框，弹出安全胶囊一键自动填充（凭据经 Windows DPAPI / Android Keystore 加密存储）。
- **AI Agent 远程控制台（Claude Code / Codex / OpenCode / Hermes）**：在手机或副机上随时监控远端电脑的 AI 编程 Agent 会话状态、实时查看思考与工具调用时间线、远程派发或续接任务，并通过内置 HTTP Hook（`127.0.0.1:47621/api/agent/hook`）在手机通知栏第一时间一键审批权限或回答提问。
- **双向高保真虚拟音频与抗丢包麦克风**：Opus 48kHz 音频（立体声 / 5.1 / 7.1，支持虚拟扬声器 `1-3` 静音被控端外放）+ 虚拟麦克风 `1-2`（前帧 2 倍冗余 + 10% Inband FEC，公网语音输入依然清晰）。

### 五、秒级「超级虚拟屏」与多屏隐私保护
- **约 1 秒极速拉起超级屏幕（`next-2.7` / `next-2.8`）**：独立 `virtualDisplayThread` 并发创建，单次原子 `SetDisplayConfig` 一步到位匹配主控端分辨率、DPI（100%–350%）与横竖屏旋转；智能识别 Intel 集显 + NVIDIA/AMD 独显双卡笔记本自动直绑独显零拷贝；驱动探测耗时仅 `6ms`。
- **5 屏零重叠拓扑保护 & 隐私屏**：严格保留全部物理显示器相对位置与刷新率，配合 `OsmiumSvc` 拓扑快照崩溃自愈；支持开启自定义壁纸隐私黑屏与中途多屏热切换；仓库内置自研 **UMDF2 IddCx 1.4 开源虚拟屏驱动源码**（`native/drivers/osmium_idd`）。

### 六、Android 被控模式、多机设备墙与私有化自建
- **电脑控手机 / 手机控手机（Android 被控）**：基于 `MediaProjection` + `MediaCodec` H.264 硬编 + `AccessibilityService` 远程手势与按键。
- **多机实时设备墙 & 无人值守维护**：主页自动/2列/3列实时画面墙、开机自启 `OsmiumSvc` 穿透 UAC/锁屏、局域网 Wake-on-LAN 远程唤醒、远程开关机/休眠、快速启动栏与国内加速镜像静默自动更新。
- **零依赖私有化自建**：内置 [`scripts/selfhost-signaling-server.mjs`](./scripts/selfhost-signaling-server.mjs)（信令 + 二进制中继）与 [`scripts/coturn.conf.example`](./scripts/coturn.conf.example)，一行命令部署专属服务器。

---

## 主流远程桌面横向对比

| 能力维度 | **Osmium Next** | Parsec | Moonlight + Sunshine | RustDesk | ToDesk / UU 远程 |
|---|:---:|:---:|:---:|:---:|:---:|
| **免费开源（MIT 协议）** | **是** | 否 | 是 | 部分 | 否（高阶需付费） |
| **4K 240FPS / HDR / YUV 4:4:4** | **免费全开** | 付费 Warp | 是 | 受限 | 付费会员 |
| **3D 游戏硬件 HID 键鼠（零注入标记）** | **常驻 1000Hz USB/IP** | 虚拟 | 虚拟 | 软件注入 | 仅 UU（付费） |
| **Tailscale 原生直连与 MTU/拥塞专调** | **原生 Tier-0 + 断云直连** | 需手动 | 需手动 | 需手动 | 不支持 |
| **满速多并发文件传输 + 隔空分享** | **BBR+RACK 6 并发** | 无 | 无 | 基础 | 限速 / 付费 |
| **信息传递助手（跨设备通知 + 剪贴板 + AI 审批）** | **常驻免开屏内置** | 无 | 无 | 仅剪贴板 | 仅剪贴板 |
| **秒级超级虚拟屏 + 4+1 多屏零重叠保护** | **免费内置** | 付费 | 需插件 | 受限 | 付费会员 |
| **Windows ↔ Android 双向互控（含控手机）** | **全向支持** | 无手机被控 | 无手机被控 | 支持 | 付费 |
| **移动三形态独立专属优化（手机 / 平板·iPad / 双折·三折叠悬停底座）** | **三形态独立定制 + 2+1 侧翼底座** | 仅手机拉伸 | 仅基础适配 | 仅手机拉伸 | 仅平板拉伸（无折叠底座） |
| **全平台覆盖（含苹果与鸿蒙）** | **Windows / macOS(ARM+Intel) / iPhone&iPad / Android / 鸿蒙 NEXT(手机+平板+折叠+电脑)** | 缺 iOS/鸿蒙 | 多端 | 多端 | 多端（付费） |
| **私有化自建信令与中继** | **单文件 Node.js** | 不支持 | 仅局域网/自配 | 支持 | 企业付费 |

---

## Tailscale 零配置直连教程

1. **安装双端**：前往 [**GitHub Releases**](https://github.com/heing8848/osmium-next/releases) 下载安装最新 `Osmium-next-*-Windows-Setup.exe` 与 `Osmium-next-*-Android.apk`（Windows 安装时建议允许管理员权限以自动部署虚拟屏、USB/IP HID 键鼠声卡与 `OsmiumSvc` 服务）。
2. **开启 Tailscale**：在主控端与被控端同时登录同一 Tailscale 账号（无需公网 IP，无需配置路由器端口转发）。
3. **直接发起远程连接 / 传文件**：Osmium Next 会自动把 Tailscale IPv4（`100.64.x.x`）与 IPv6（`fd7a:...`）识别为 **Tier-0 优先直连隧道**，自动启用 `1152B` 零分片分片与 `16 Mbps` 快速起流；即使云端信令暂时波动，也可经 `47991` 端口直接加密握手。

> **推荐优化**：在 Windows 主页点击一次 **「网络打洞与远程就绪 → 一键配好」**，即可一次性完成防火墙放行、UPnP 自动映射、固定 UDP 端口及有线网卡远程开机（WoL）。

---

## 致谢上游项目

**Osmium Next**（`heing8848/osmium-next`）派生自并致谢开源项目 **[Osmium](https://github.com/OsmiumRemote/Osmium)**（`OsmiumRemote/Osmium`，由 **Dev. CodeCubist / Osmium Dev Team** 以 MIT 协议开源）。本分支完整兼容上游 `1.3.0.0` 信令协议与生态，并在 3D 硬件键鼠、Tailscale 专属调优、60Hz 解码追帧、BBR+RACK 文件传输、秒级超级虚拟屏、跨设备信息传递助手、Android 被控及 AI Agent 控制台等方向持续深度演进。

---

## 编译构建与三层自动化验证

- **原生 C++20 引擎**：`MSBuild.exe native\osmium-engine\OsmiumEngine.vcxproj /p:Configuration=Release /p:Platform=x64 /m`
- **Windows 客户端（.NET 8 + WinUI 3）**：`dotnet build src\Osmium.App\Osmium.App.csproj -c Release -p:Platform=x64`
- **Android 客户端（Flutter + NDK 28）**：`cd mobile && flutter analyze && flutter test -r expanded && flutter build apk --release --target-platform android-arm64`
- **Apple 客户端（macOS ARM64/Intel & iOS-iPhone&iPad IPA）**：通过 [`.github/workflows/build-apple.yml`](./.github/workflows/build-apple.yml) 自动编译（`VideoToolbox` 硬解 + `CoreAudio` + 共享 C++20 引擎）。
- **鸿蒙 NEXT 客户端（手机 / 平板 / `2in1` 鸿蒙电脑 HAP）**：通过 [`.github/workflows/build-harmonyos.yml`](./.github/workflows/build-harmonyos.yml) 从 [`harmonyos/`](./harmonyos) 自动构建（`OH_VideoDecoder` + `OHAudio` + 共享 C++20 NAPI 引擎，双架构 `arm64-v8a` + `x86_64`）。
- **全链路自动化验证**：
  ```powershell
  node scripts/network-verify.mjs all
  ```

---

## 常见问题 FAQ

<details>
<summary><strong>没有公网 IP，用 Tailscale 远程连接打 3D 游戏流畅吗？</strong></summary>

非常流畅。Osmium Next 原生把 Tailscale IPv4/IPv6 作为 Tier-0 直连隧道，并针对 WireGuard 1280B MTU 做了 `1152B` 零分片、10% 轻量化 FEC、16 Mbps 软启动、防隧道乒乓切换与 60Hz 屏幕解码追帧优化，同时通过 1000Hz USB/IP 硬件 HID 鼠标实现零拖尾 3D 瞄准与转向。
</details>

<details>
<summary><strong>不开远程桌面时，可以把 Osmium Next 当作文件传输和信息传递助手使用吗？</strong></summary>

完全可以。你可以直接在主页设备墙把文件拖到目标设备卡片、在 Windows 右键菜单「发送到设备」或通过 Android 分享菜单隔空传文件；开启「跨设备通知同步」与「双向剪贴板」后，手机与电脑的验证码、通知、文字截图以及 Claude Code / Codex 等 AI Agent 审批弹窗都会常驻实时互传。
</details>

<details>
<summary><strong>Windows 安装虚拟屏幕会影响我本来的多显示器排列吗？</strong></summary>

不会。Osmium Next 的超级虚拟屏采用 4+1 多屏零重叠布局算法，保持全部物理显示器原有的分辨率、刷新率与相对偏移不变，并在 `OsmiumSvc` 中写入崩溃恢复快照，断开连接或异常退出后自动还原。
</details>

<details>
<summary><strong>支持自建私有信令服务器和 TURN 中继吗？</strong></summary>

支持。在任意服务器运行 `node scripts/selfhost-signaling-server.mjs --port 8787 --stun-host turn.example.com --stun-port 3478`（可选配合 [`scripts/coturn.conf.example`](./scripts/coturn.conf.example) 部署 `coturn`），再在 Windows 和 Android 客户端的「设置 → 网络」填入自定义地址即可。
</details>

---

## 开源协议与安全反馈

- 基于 **[MIT License](./LICENSE)** 开源（上游版权归 Dev. CodeCubist / Osmium Dev Team 所有）。
- 安全问题请参见 [SECURITY.md](./SECURITY.md)，使用帮助请参见 [SUPPORT.md](./SUPPORT.md)。

## 界面预览

以下图片使用示例设备数据，从 next-3.0.1 客户端界面渲染。点击图片放大。

<p align="center">
  <img src="./docs/media/phone-home.png" alt="手机设备列表" width="32%" />
  <img src="./docs/media/language-picker.png" alt="首次启动语言选择" width="32%" />
</p>

| 平板设备与预览 | macOS 桌面布局 |
|---|---|
| ![平板设备与预览](./docs/media/tablet-home.png) | ![macOS 桌面布局](./docs/media/desktop-home.png) |

**折叠屏辅助面板：在键盘、触控板与快捷键之间切换**

![折叠屏辅助面板：在键盘、触控板与快捷键之间切换](./docs/media/foldable-controls.webp)

[体验不同屏幕布局 →](https://heing8848.github.io/osmium-next/#foldable)
