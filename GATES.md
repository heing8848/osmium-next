# Gates: Osmium 网络与虚拟屏二次开发

OWNS: src/**, native/osmium-engine/**, native/drivers/osmium_idd/**, mobile/android/**, mobile/lib/**, scripts/**, GATES.md

Scope: 分阶段交付 Tailscale 优先、可配置信令与 TURN、网络诊断、签名 IDD 虚拟主屏、采集/控制协议和 Android 适配；外部服务器、签名证书和真机验证必须有明确证据。

- [ ] G1: 网络配置支持自建信令、STUN/TURN、Tailscale 优先且默认行为兼容
  CHECK: node scripts/network-verify.mjs configuration
  EXPECT: configuration verification passed
  EVIDENCE: pending

- [ ] G2: Tailscale 地址不再被 Windows 与 Android 原生传输拒绝
  CHECK: node scripts/network-verify.mjs tailscale
  EXPECT: tailscale verification passed
  EVIDENCE: pending

- [ ] G3: 连接诊断能区分信令、ICE、候选选择、TURN 中继和最终失败阶段
  CHECK: node scripts/network-verify.mjs diagnostics
  EXPECT: diagnostics verification passed
  EVIDENCE: pending

- [ ] G4: Windows 解决方案和原生引擎在实际工具链下成功构建
  EVIDENCE: pending；已通过 VS2022 MSBuild 完成 native/bin/x64/Release/OsmiumEngine.dll（含 SDL3、Opus、FFmpeg）及 C# 核心模块编译验证，完整 WinUI 3 Osmium.App 打包仍需在安装 .NET 8 SDK 的环境执行 dotnet build Osmium.sln -c Release。

- [ ] G5: Windows 与 Android 客户端在 Tailscale 下完成认证和加密媒体传输
  EVIDENCE: pending；本机已通过 OsmiumEngine.dll 实测 Tailscale 网卡（100.108.91.97，route=5）UDP 打洞与 AES-256-GCM/KCP 握手，跨设备 Windows↔Android 同 tailnet 媒体流仍需双机联调。

- [ ] G6: 跨运营商网络在 P2P 失败后通过自建 TURN 建立加密媒体传输
  EVIDENCE: pending；已交付 scripts/selfhost-signaling-server.mjs、scripts/coturn.conf.example 与 Windows WebRTC/TURN 自动降级实现，需部署至大陆服务器后在跨网环境实测并记录 selected candidate pair。

- [ ] G7: IDD 虚拟屏可签名部署并作为独立主屏，四块物理屏保持扩展拓扑
  EVIDENCE: pending；已交付 native/drivers/osmium_idd（IddCx 1.4 UMDF2）源码、INF 与 scripts/build-and-sign-idd.ps1，需在安装 WDK + 代码签名证书/测试签名后部署到四屏主机验证。

- [ ] G8: 虚拟屏独立分辨率、DPI 缩放和旋转在会话中生效且不影响物理屏
  EVIDENCE: pending；5 屏布局与横竖屏/DPI 参数映射已通过本地自动化回归，需在加载签名 IDD 驱动的四屏真机上验证系统级实时生效。

- [ ] G9: 远程画面与输入只映射虚拟主屏，退出后恢复原显示和鼠标映射
  EVIDENCE: pending；DXGI 按虚拟屏 GDI 名锁定采集、相对/绝对鼠标与触控边界钳制及快照崩溃恢复已合入 OsmiumEngine.dll，需在四屏真机完成端到端回归。

- [ ] G10: Android 网络传输与远程虚拟屏客户端完成构建和端到端回归
  EVIDENCE: pending；Android C++ JNI 与 Flutter 客户端代码已完成适配，需在安装 Flutter SDK + Android NDK 环境执行 flutter build apk --release 并真机联调。

- [ ] G11: 自建信令与二进制中继服务通过双端握手、WebRTC SDP 透传及帧转发测试
  CHECK: node scripts/network-verify.mjs signaling-relay
  EXPECT: signaling-relay verification passed
  EVIDENCE: pending

- [ ] G12: 五屏虚拟主屏零重叠零相对偏移拓扑算法、快照恢复与跨语言 ABI 对齐验证通过
  CHECK: node scripts/network-verify.mjs virtual-display
  EXPECT: virtual-display verification passed
  EVIDENCE: pending
