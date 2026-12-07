import { KeyCode } from '@kit.InputKit';
import osmium, { SessionStats } from 'libosmium_mobile_engine.so';
import { OsmiumHarmonyClient } from '../services/OsmiumSignaling';

interface KeyMapping {
  vk: number;
  scan: number;
  ext: number;
}

function mapOhosKeyToWin(keyCode: number): KeyMapping | null {
  if (keyCode >= KeyCode.KEYCODE_A && keyCode <= KeyCode.KEYCODE_Z) {
    const idx = keyCode - KeyCode.KEYCODE_A;
    const vk = 0x41 + idx;
    const scans: number[] = [
      0x1E, 0x30, 0x2E, 0x20, 0x12, 0x21, 0x22, 0x23, 0x17, 0x24, 0x25, 0x26, 0x32,
      0x31, 0x18, 0x19, 0x10, 0x13, 0x1F, 0x14, 0x16, 0x2F, 0x11, 0x2D, 0x15, 0x2C
    ];
    return { vk, scan: scans[idx], ext: 0 };
  }
  if (keyCode >= KeyCode.KEYCODE_0 && keyCode <= KeyCode.KEYCODE_9) {
    const d = keyCode - KeyCode.KEYCODE_0;
    return { vk: 0x30 + d, scan: d === 0 ? 0x0B : (0x01 + d), ext: 0 };
  }
  switch (keyCode) {
    case KeyCode.KEYCODE_ENTER:
      return { vk: 0x0D, scan: 0x1C, ext: 0 };
    case KeyCode.KEYCODE_DEL:
      return { vk: 0x08, scan: 0x0E, ext: 0 };
    case KeyCode.KEYCODE_ESCAPE:
      return { vk: 0x1B, scan: 0x01, ext: 0 };
    case KeyCode.KEYCODE_TAB:
      return { vk: 0x09, scan: 0x0F, ext: 0 };
    case KeyCode.KEYCODE_SPACE:
      return { vk: 0x20, scan: 0x39, ext: 0 };
    case KeyCode.KEYCODE_CTRL_LEFT:
      return { vk: 0xA2, scan: 0x1D, ext: 0 };
    case KeyCode.KEYCODE_SHIFT_LEFT:
      return { vk: 0xA0, scan: 0x2A, ext: 0 };
    case KeyCode.KEYCODE_ALT_LEFT:
      return { vk: 0xA4, scan: 0x38, ext: 0 };
    case KeyCode.KEYCODE_DPAD_UP:
      return { vk: 0x26, scan: 0x48, ext: 1 };
    case KeyCode.KEYCODE_DPAD_DOWN:
      return { vk: 0x28, scan: 0x50, ext: 1 };
    case KeyCode.KEYCODE_DPAD_LEFT:
      return { vk: 0x25, scan: 0x4B, ext: 1 };
    case KeyCode.KEYCODE_DPAD_RIGHT:
      return { vk: 0x27, scan: 0x4D, ext: 1 };
    default:
      return null;
  }
}

@Entry
@Component
struct Index {
  @State targetDeviceId: string = '';
  @State accessCode: string = '';
  @State signalingUrl: string = 'wss://api.osmiumremote.org';
  @State preferTailscale: boolean = true;
  @State connected: boolean = false;
  @State connecting: boolean = false;
  @State statusMessage: string = '就绪 · 支持鸿蒙手机 / 平板 / 鸿蒙电脑 (2in1)';
  @State routeLabel: string = '';
  @State fps: number = 0;
  @State rttMs: number = 0;
  @State bitrateKbps: number = 0;
  @State muted: boolean = false;

  private client: OsmiumHarmonyClient = new OsmiumHarmonyClient();
  private xComponentController: XComponentController = new XComponentController();
  private surfaceHandleId: number = 0;
  private canvasW: number = 1280;
  private canvasH: number = 720;

  aboutToDisappear(): void {
    this.client.disconnect();
    if (this.surfaceHandleId > 0) {
      osmium.unregisterSurface(this.surfaceHandleId);
      this.surfaceHandleId = 0;
    }
  }

  private startConnect(): void {
    this.connecting = true;
    this.statusMessage = '正在初始化会话...';
    this.client.connect(
      {
        signalingUrl: this.signalingUrl,
        targetDeviceId: this.targetDeviceId,
        accessCode: this.accessCode,
        width: 1920,
        height: 1080,
        fps: 60,
        bitrateKbps: 16000,
        preferTailscale: this.preferTailscale
      },
      {
        onPhase: (_phase: string, detail: string) => {
          this.statusMessage = detail;
        },
        onConnected: (_sessionHandle: number, route: string) => {
          this.connecting = false;
          this.connected = true;
          this.routeLabel = route;
          this.statusMessage = `已连接 (${route})`;
        },
        onStats: (st: SessionStats) => {
          this.fps = st.fps;
          this.rttMs = st.rttMs;
          this.bitrateKbps = st.bitrateKbps;
        },
        onEnded: (reason: string) => {
          this.connecting = false;
          this.connected = false;
          this.statusMessage = reason;
        }
      }
    );
  }

  build() {
    Stack() {
      // Fullscreen Hardware-Decoded Remote Desktop Surface (Phone / Tablet / HarmonyOS PC 2in1)
      XComponent({
        id: 'osmium_video_surface',
        type: XComponentType.SURFACE,
        controller: this.xComponentController
      })
        .width('100%')
        .height('100%')
        .onLoad(() => {
          const sid = this.xComponentController.getXComponentSurfaceId();
          this.surfaceHandleId = osmium.registerSurfaceId(sid);
          this.client.setSurfaceHandle(this.surfaceHandleId);
        })
        .onAreaChange((_oldArea: Area, newArea: Area) => {
          const w = Number(newArea.width);
          const h = Number(newArea.height);
          if (w > 1 && h > 1) {
            this.canvasW = w;
            this.canvasH = h;
          }
        })
        .onTouch((e: TouchEvent) => {
          const sess = this.client.getSessionHandle();
          if (!this.connected || sess === 0 || e.touches.length === 0) {
            return;
          }
          const t = e.touches[0];
          const nx = Math.max(0, Math.min(1, t.x / Math.max(1, this.canvasW)));
          const ny = Math.max(0, Math.min(1, t.y / Math.max(1, this.canvasH)));
          if (e.type === TouchType.Down) {
            osmium.sendMouseMove(sess, 2, nx, ny);
            osmium.sendMouseButton(sess, 1, 1);
          } else if (e.type === TouchType.Move) {
            osmium.sendMouseMove(sess, 1, nx, ny);
          } else if (e.type === TouchType.Up || e.type === TouchType.Cancel) {
            osmium.sendMouseMove(sess, 2, nx, ny);
            osmium.sendMouseButton(sess, 1, 0);
          }
        })
        .onMouse((e: MouseEvent) => {
          const sess = this.client.getSessionHandle();
          if (!this.connected || sess === 0) {
            return;
          }
          const nx = Math.max(0, Math.min(1, e.x / Math.max(1, this.canvasW)));
          const ny = Math.max(0, Math.min(1, e.y / Math.max(1, this.canvasH)));
          osmium.sendMouseMove(sess, e.action === MouseAction.Move ? 1 : 2, nx, ny);
          const btn = e.button === MouseButton.Right ? 2 : (e.button === MouseButton.Middle ? 3 : 1);
          if (e.action === MouseAction.Press) {
            osmium.sendMouseButton(sess, btn, 1);
          } else if (e.action === MouseAction.Release) {
            osmium.sendMouseButton(sess, btn, 0);
          }
        })
        .onKeyEvent((e: KeyEvent) => {
          const sess = this.client.getSessionHandle();
          if (!this.connected || sess === 0) {
            return;
          }
          const mapped = mapOhosKeyToWin(e.keyCode);
          if (mapped !== null) {
            osmium.sendKey(sess, mapped.vk, mapped.scan, e.type === KeyType.Down ? 1 : 0, mapped.ext);
          }
        })

      if (!this.connected) {
        Column({ space: 16 }) {
          Text('Osmium Next')
            .fontSize(28)
            .fontWeight(FontWeight.Bold)
            .fontColor('#F8FAFC')
          Text('鸿蒙 NEXT 原生客户端 · 支持手机 / 平板 / 鸿蒙电脑 (2in1)')
            .fontSize(13)
            .fontColor('#94A3B8')

          TextInput({ placeholder: '输入 9 位被控端设备码', text: this.targetDeviceId })
            .backgroundColor('#1E293B')
            .fontColor('#F8FAFC')
            .placeholderColor('#64748B')
            .borderRadius(12)
            .height(48)
            .onChange((val: string) => {
              this.targetDeviceId = val;
            })

          TextInput({ placeholder: '访问密码（选填）', text: this.accessCode })
            .type(InputType.Password)
            .backgroundColor('#1E293B')
            .fontColor('#F8FAFC')
            .placeholderColor('#64748B')
            .borderRadius(12)
            .height(48)
            .onChange((val: string) => {
              this.accessCode = val;
            })

          TextInput({ placeholder: '信令服务器地址', text: this.signalingUrl })
            .backgroundColor('#1E293B')
            .fontColor('#CBD5E1')
            .placeholderColor('#64748B')
            .borderRadius(12)
            .height(44)
            .onChange((val: string) => {
              this.signalingUrl = val;
            })

          Row({ space: 10 }) {
            Toggle({ type: ToggleType.Switch, isOn: this.preferTailscale })
              .onChange((isOn: boolean) => {
                this.preferTailscale = isOn;
              })
            Text('优先 Tailscale / 局域网零配置直连')
              .fontSize(14)
              .fontColor('#E2E8F0')
          }
          .width('100%')

          Button(this.connecting ? '连接中...' : '立即连接')
            .width('100%')
            .height(48)
            .borderRadius(12)
            .backgroundColor('#2563EB')
            .fontColor('#FFFFFF')
            .enabled(!this.connecting)
            .onClick(() => {
              this.startConnect();
            })

          Text(this.statusMessage)
            .fontSize(13)
            .fontColor('#38BDF8')
            .textAlign(TextAlign.Center)
        }
        .width('90%')
        .constraintSize({ maxWidth: 440 })
        .padding(24)
        .backgroundColor('#E60F172A')
        .borderRadius(20)
      } else {
        // Compact Floating OSD + Controls Bar
        Row({ space: 10 }) {
          Text(`${this.routeLabel} · ${this.fps} FPS · ${this.rttMs} ms · ${Math.round(this.bitrateKbps / 1000)} Mbps`)
            .fontSize(12)
            .fontColor('#E2E8F0')

          Button(this.muted ? '取消静音' : '静音')
            .height(30)
            .fontSize(12)
            .backgroundColor('#334155')
            .onClick(() => {
              this.muted = !this.muted;
              osmium.setAudioMute(this.client.getSessionHandle(), this.muted ? 1 : 0);
            })

          Button('超级屏')
            .height(30)
            .fontSize(12)
            .backgroundColor('#0284C7')
            .onClick(() => {
              osmium.configureVirtualDisplay(this.client.getSessionHandle(), 1, 1, 1920, 1080, 60, 100);
            })

          Button('刷新')
            .height(30)
            .fontSize(12)
            .backgroundColor('#334155')
            .onClick(() => {
              osmium.requestIdr(this.client.getSessionHandle());
            })

          Button('断开')
            .height(30)
            .fontSize(12)
            .backgroundColor('#DC2626')
            .onClick(() => {
              this.client.disconnect();
              this.connected = false;
              this.statusMessage = '已主动断开连接';
            })
        }
        .padding({ left: 14, right: 14, top: 8, bottom: 8 })
        .backgroundColor('#CC0F172A')
        .borderRadius(999)
        .position({ x: 16, y: 16 })
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor('#0B0F17')
  }
}
