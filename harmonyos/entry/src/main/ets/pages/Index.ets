import { KeyCode } from '@kit.InputKit';
import osmium, { SessionStats } from 'libosmium_mobile_engine.so';
import { OsmiumHarmonyClient } from '../services/OsmiumSignaling';

interface KeyMapping {
  vk: number;
  scan: number;
  ext: number;
}

interface QuickKeyDef {
  label: string;
  vk: number;
  scan: number;
  ext: number;
}

interface MacroDef {
  title: string;
  subtitle: string;
  keys: KeyMapping[];
}

interface FormOption {
  id: string;
  label: string;
}

// Form override IDs: 'auto' | 'phone' | 'tablet' | 'foldDual' | 'foldTri'
const FORM_OPTIONS: FormOption[] = [
  { id: 'auto', label: '自动' },
  { id: 'phone', label: '手机' },
  { id: 'tablet', label: '平板' },
  { id: 'foldDual', label: '双折悬停' },
  { id: 'foldTri', label: '三折 2+1' }
];

const KEY_CTRL: KeyMapping = { vk: 0xA2, scan: 0x1D, ext: 0 };
const KEY_ALT: KeyMapping = { vk: 0xA4, scan: 0x38, ext: 0 };
const KEY_SHIFT: KeyMapping = { vk: 0xA0, scan: 0x2A, ext: 0 };
const KEY_WIN: KeyMapping = { vk: 0x5B, scan: 0x5B, ext: 1 };
const KEY_TAB: KeyMapping = { vk: 0x09, scan: 0x0F, ext: 0 };
const KEY_ESC: KeyMapping = { vk: 0x1B, scan: 0x01, ext: 0 };
const KEY_ENTER: KeyMapping = { vk: 0x0D, scan: 0x1C, ext: 0 };
const KEY_BS: KeyMapping = { vk: 0x08, scan: 0x0E, ext: 0 };
const KEY_DEL: KeyMapping = { vk: 0x2E, scan: 0x53, ext: 1 };
const KEY_SPACE: KeyMapping = { vk: 0x20, scan: 0x39, ext: 0 };
const KEY_UP: KeyMapping = { vk: 0x26, scan: 0x48, ext: 1 };
const KEY_DOWN: KeyMapping = { vk: 0x28, scan: 0x50, ext: 1 };
const KEY_LEFT: KeyMapping = { vk: 0x25, scan: 0x4B, ext: 1 };
const KEY_RIGHT: KeyMapping = { vk: 0x27, scan: 0x4D, ext: 1 };
const KEY_F4: KeyMapping = { vk: 0x73, scan: 0x3E, ext: 0 };
const KEY_F5: KeyMapping = { vk: 0x74, scan: 0x3F, ext: 0 };

const DOCK_ROW_1: QuickKeyDef[] = [
  { label: 'Esc', vk: 0x1B, scan: 0x01, ext: 0 },
  { label: 'Tab', vk: 0x09, scan: 0x0F, ext: 0 },
  { label: 'Q', vk: 0x51, scan: 0x10, ext: 0 },
  { label: 'W', vk: 0x57, scan: 0x11, ext: 0 },
  { label: 'E', vk: 0x45, scan: 0x12, ext: 0 },
  { label: 'R', vk: 0x52, scan: 0x13, ext: 0 },
  { label: 'T', vk: 0x54, scan: 0x14, ext: 0 },
  { label: 'Y', vk: 0x59, scan: 0x15, ext: 0 },
  { label: 'U', vk: 0x55, scan: 0x16, ext: 0 },
  { label: 'I', vk: 0x49, scan: 0x17, ext: 0 },
  { label: 'O', vk: 0x4F, scan: 0x18, ext: 0 },
  { label: 'P', vk: 0x50, scan: 0x19, ext: 0 }
];

const DOCK_ROW_2: QuickKeyDef[] = [
  { label: 'A', vk: 0x41, scan: 0x1E, ext: 0 },
  { label: 'S', vk: 0x53, scan: 0x1F, ext: 0 },
  { label: 'D', vk: 0x44, scan: 0x20, ext: 0 },
  { label: 'F', vk: 0x46, scan: 0x21, ext: 0 },
  { label: 'G', vk: 0x47, scan: 0x22, ext: 0 },
  { label: 'H', vk: 0x48, scan: 0x23, ext: 0 },
  { label: 'J', vk: 0x4A, scan: 0x24, ext: 0 },
  { label: 'K', vk: 0x4B, scan: 0x25, ext: 0 },
  { label: 'L', vk: 0x4C, scan: 0x26, ext: 0 },
  { label: '⌫', vk: 0x08, scan: 0x0E, ext: 0 },
  { label: 'Enter', vk: 0x0D, scan: 0x1C, ext: 0 }
];

const DOCK_ROW_3: QuickKeyDef[] = [
  { label: 'Z', vk: 0x5A, scan: 0x2C, ext: 0 },
  { label: 'X', vk: 0x58, scan: 0x2D, ext: 0 },
  { label: 'C', vk: 0x43, scan: 0x2E, ext: 0 },
  { label: 'V', vk: 0x56, scan: 0x2F, ext: 0 },
  { label: 'B', vk: 0x42, scan: 0x30, ext: 0 },
  { label: 'N', vk: 0x4E, scan: 0x31, ext: 0 },
  { label: 'M', vk: 0x4D, scan: 0x32, ext: 0 },
  { label: 'Space', vk: 0x20, scan: 0x39, ext: 0 },
  { label: '←', vk: 0x25, scan: 0x4B, ext: 1 },
  { label: '↑', vk: 0x26, scan: 0x48, ext: 1 },
  { label: '↓', vk: 0x28, scan: 0x50, ext: 1 },
  { label: '→', vk: 0x27, scan: 0x4D, ext: 1 }
];

const COMPACT_KEYS_1: QuickKeyDef[] = [
  { label: 'Esc', vk: KEY_ESC.vk, scan: KEY_ESC.scan, ext: KEY_ESC.ext },
  { label: 'Tab', vk: KEY_TAB.vk, scan: KEY_TAB.scan, ext: KEY_TAB.ext },
  { label: 'Del', vk: KEY_DEL.vk, scan: KEY_DEL.scan, ext: KEY_DEL.ext },
  { label: '⌫', vk: KEY_BS.vk, scan: KEY_BS.scan, ext: KEY_BS.ext }
];

const COMPACT_KEYS_2: QuickKeyDef[] = [
  { label: '←', vk: KEY_LEFT.vk, scan: KEY_LEFT.scan, ext: KEY_LEFT.ext },
  { label: '↑', vk: KEY_UP.vk, scan: KEY_UP.scan, ext: KEY_UP.ext },
  { label: '↓', vk: KEY_DOWN.vk, scan: KEY_DOWN.scan, ext: KEY_DOWN.ext },
  { label: '→', vk: KEY_RIGHT.vk, scan: KEY_RIGHT.scan, ext: KEY_RIGHT.ext }
];

const COMPACT_KEYS_3: QuickKeyDef[] = [
  { label: 'Space', vk: KEY_SPACE.vk, scan: KEY_SPACE.scan, ext: KEY_SPACE.ext },
  { label: 'Enter ↵', vk: KEY_ENTER.vk, scan: KEY_ENTER.scan, ext: KEY_ENTER.ext }
];

const MACRO_LIST: MacroDef[] = [
  { title: '复制', subtitle: 'Ctrl+C', keys: [KEY_CTRL, { vk: 0x43, scan: 0x2E, ext: 0 }] },
  { title: '粘贴', subtitle: 'Ctrl+V', keys: [KEY_CTRL, { vk: 0x56, scan: 0x2F, ext: 0 }] },
  { title: '撤销', subtitle: 'Ctrl+Z', keys: [KEY_CTRL, { vk: 0x5A, scan: 0x2C, ext: 0 }] },
  { title: '全选', subtitle: 'Ctrl+A', keys: [KEY_CTRL, { vk: 0x41, scan: 0x1E, ext: 0 }] },
  { title: '保存', subtitle: 'Ctrl+S', keys: [KEY_CTRL, { vk: 0x53, scan: 0x1F, ext: 0 }] },
  { title: '切窗', subtitle: 'Alt+Tab', keys: [KEY_ALT, KEY_TAB] },
  { title: '桌面', subtitle: 'Win+D', keys: [KEY_WIN, { vk: 0x44, scan: 0x20, ext: 0 }] },
  { title: '截屏', subtitle: 'Win+Shift+S', keys: [KEY_WIN, KEY_SHIFT, { vk: 0x53, scan: 0x1F, ext: 0 }] },
  { title: '关闭', subtitle: 'Alt+F4', keys: [KEY_ALT, KEY_F4] },
  { title: '刷新', subtitle: 'F5', keys: [KEY_F5] }
];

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
      return KEY_ENTER;
    case KeyCode.KEYCODE_DEL:
      return KEY_BS;
    case KeyCode.KEYCODE_FORWARD_DEL:
      return KEY_DEL;
    case KeyCode.KEYCODE_ESCAPE:
      return KEY_ESC;
    case KeyCode.KEYCODE_TAB:
      return KEY_TAB;
    case KeyCode.KEYCODE_SPACE:
      return KEY_SPACE;
    case KeyCode.KEYCODE_CTRL_LEFT:
      return KEY_CTRL;
    case KeyCode.KEYCODE_SHIFT_LEFT:
      return KEY_SHIFT;
    case KeyCode.KEYCODE_ALT_LEFT:
      return KEY_ALT;
    case KeyCode.KEYCODE_DPAD_UP:
      return KEY_UP;
    case KeyCode.KEYCODE_DPAD_DOWN:
      return KEY_DOWN;
    case KeyCode.KEYCODE_DPAD_LEFT:
      return KEY_LEFT;
    case KeyCode.KEYCODE_DPAD_RIGHT:
      return KEY_RIGHT;
    default:
      return null;
  }
}

@Entry
@Component
struct Index {
  @StorageProp('osmium_win_w') winW: number = 390;
  @StorageProp('osmium_win_h') winH: number = 844;
  @StorageProp('osmium_top_inset') topInset: number = 24;
  @StorageProp('osmium_bottom_inset') bottomInset: number = 16;
  @StorageProp('osmium_is_foldable') isFoldable: boolean = false;
  @StorageProp('osmium_fold_status') foldStatus: number = 0;
  @StorageProp('osmium_fold_mode') foldMode: number = 0;
  @StorageProp('osmium_device_type') deviceType: string = 'phone';

  @State targetDeviceId: string = '';
  @State accessCode: string = '';
  @State signalingUrl: string = 'wss://api.osmiumremote.org';
  @State preferTailscale: boolean = true;
  @State formOverride: string = 'auto';
  @State preferredKeyboardMode: string = 'pc'; // 'pc' | 'system'
  @State systemImeVisible: boolean = false;
  @State systemImeDraft: string = '';
  @State dockTab: string = 'keyboard'; // 'keyboard' | 'trackpad' | 'macros'
  @State dockCollapsed: boolean = false;
  @State ctrlSticky: boolean = false;
  @State altSticky: boolean = false;
  @State shiftSticky: boolean = false;
  @State winSticky: boolean = false;

  @State connected: boolean = false;
  @State connecting: boolean = false;
  @State wasDisconnected: boolean = false;
  @State lastConnectedDeviceId: string = '';
  @State statusMessage: string = '就绪 · 手机 / 平板 / 双折·三折叠专属优化';
  @State routeLabel: string = '';
  @State fps: number = 0;
  @State rttMs: number = 0;
  @State bitrateKbps: number = 0;
  @State videoW: number = 1920;
  @State videoH: number = 1080;
  @State muted: boolean = false;

  private client: OsmiumHarmonyClient = new OsmiumHarmonyClient();
  private xComponentController: XComponentController = new XComponentController();
  private surfaceHandleId: number = 0;
  private canvasW: number = 1280;
  private canvasH: number = 720;
  private cursorNormX: number = 0.5;
  private cursorNormY: number = 0.5;
  private lastPadX: number = 0;
  private lastPadY: number = 0;
  private padMoved: boolean = false;

  aboutToDisappear(): void {
    this.releaseStickyModifiers();
    this.client.disconnect();
    if (this.surfaceHandleId > 0) {
      osmium.unregisterSurface(this.surfaceHandleId);
      this.surfaceHandleId = 0;
    }
  }

  private getEffectiveForm(): string {
    if (this.formOverride !== 'auto') {
      return this.formOverride;
    }
    const shortest = Math.min(this.winW, this.winH);
    const longest = Math.max(this.winW, this.winH);
    const aspect = this.winW / Math.max(1, this.winH);
    // HarmonyOS NEXT foldStatus: 3 = HALF_FOLDED; 11..23 = Mate XT tri-fold extended states;
    // foldDisplayMode 4 = COORDINATION.
    const isHalfFolded = this.foldStatus === 3;
    const isTriExtended = this.foldStatus >= 11 || this.foldMode === 4 || (this.isFoldable && longest >= 900);
    if (isTriExtended) {
      return 'foldTri';
    }
    if (this.isFoldable && (isHalfFolded || (shortest >= 540 && aspect >= 0.78 && aspect <= 1.28))) {
      return 'foldDual';
    }
    if (this.deviceType === 'tablet' || this.deviceType === '2in1' || shortest >= 520) {
      return 'tablet';
    }
    return 'phone';
  }

  private isLargeScreen(): boolean {
    return this.getEffectiveForm() !== 'phone';
  }

  private togglePreferredKeyboard(): void {
    if (this.preferredKeyboardMode === 'system') {
      this.systemImeVisible = !this.systemImeVisible;
    } else {
      this.systemImeVisible = false;
      this.dockTab = 'keyboard';
      if (this.isDockActive()) {
        this.dockCollapsed = true;
      } else {
        this.dockCollapsed = false;
        if (this.getEffectiveForm() !== 'foldDual' && this.getEffectiveForm() !== 'foldTri') {
          this.formOverride = this.winW >= this.winH ? 'foldTri' : 'foldDual';
        }
      }
    }
  }

  private getFormBadge(): string {
    const f = this.getEffectiveForm();
    if (f === 'foldTri') {
      return '三折 2+1 专属模式';
    }
    if (f === 'foldDual') {
      return '双折悬停 / 方屏底座';
    }
    if (f === 'tablet') {
      return this.deviceType === '2in1' ? '鸿蒙电脑 (2in1)' : '鸿蒙平板大屏模式';
    }
    return '鸿蒙手机直触模式';
  }

  private isDockActive(): boolean {
    if (this.dockCollapsed) {
      return false;
    }
    const f = this.getEffectiveForm();
    return f === 'foldDual' || f === 'foldTri';
  }

  private isSideWingDock(): boolean {
    return this.getEffectiveForm() === 'foldTri' && this.winW >= this.winH;
  }

  private isWideLayout(): boolean {
    const f = this.getEffectiveForm();
    return (f === 'tablet' || f === 'foldTri' || f === 'foldDual') && this.winW >= 680;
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
          this.wasDisconnected = false;
          this.lastConnectedDeviceId = this.targetDeviceId;
          this.routeLabel = route;
          this.statusMessage = `已连接 (${route})`;
        },
        onStats: (st: SessionStats) => {
          this.fps = st.fps;
          this.rttMs = st.rttMs;
          this.bitrateKbps = st.bitrateKbps;
          if (st.videoWidth > 0 && st.videoHeight > 0) {
            this.videoW = st.videoWidth;
            this.videoH = st.videoHeight;
          }
        },
        onEnded: (reason: string) => {
          this.releaseStickyModifiers();
          this.connecting = false;
          this.connected = false;
          this.wasDisconnected = true;
          this.statusMessage = reason;
        }
      }
    );
  }

  private mapCanvasToVideoNorm(x: number, y: number): [number, number] {
    const cw = Math.max(1, this.canvasW);
    const ch = Math.max(1, this.canvasH);
    const videoAspect = this.videoW > 0 && this.videoH > 0 ? (this.videoW / this.videoH) : (16 / 9);
    const canvasAspect = cw / ch;
    let drawW = cw;
    let drawH = ch;
    let offsetX = 0;
    let offsetY = 0;
    if (canvasAspect > videoAspect) {
      drawW = ch * videoAspect;
      offsetX = (cw - drawW) / 2;
    } else {
      drawH = cw / videoAspect;
      offsetY = (ch - drawH) / 2;
    }
    const nx = Math.max(0, Math.min(1, (x - offsetX) / Math.max(1, drawW)));
    const ny = Math.max(0, Math.min(1, (y - offsetY) / Math.max(1, drawH)));
    return [nx, ny];
  }

  private releaseStickyModifiers(): void {
    const sess = this.client.getSessionHandle();
    if (sess !== 0) {
      if (this.ctrlSticky) {
        osmium.sendKey(sess, KEY_CTRL.vk, KEY_CTRL.scan, 0, KEY_CTRL.ext);
      }
      if (this.altSticky) {
        osmium.sendKey(sess, KEY_ALT.vk, KEY_ALT.scan, 0, KEY_ALT.ext);
      }
      if (this.shiftSticky) {
        osmium.sendKey(sess, KEY_SHIFT.vk, KEY_SHIFT.scan, 0, KEY_SHIFT.ext);
      }
      if (this.winSticky) {
        osmium.sendKey(sess, KEY_WIN.vk, KEY_WIN.scan, 0, KEY_WIN.ext);
      }
    }
    this.ctrlSticky = false;
    this.altSticky = false;
    this.shiftSticky = false;
    this.winSticky = false;
  }

  private toggleModifier(name: string): void {
    const sess = this.client.getSessionHandle();
    if (sess === 0) {
      return;
    }
    if (name === 'ctrl') {
      this.ctrlSticky = !this.ctrlSticky;
      osmium.sendKey(sess, KEY_CTRL.vk, KEY_CTRL.scan, this.ctrlSticky ? 1 : 0, KEY_CTRL.ext);
    } else if (name === 'alt') {
      this.altSticky = !this.altSticky;
      osmium.sendKey(sess, KEY_ALT.vk, KEY_ALT.scan, this.altSticky ? 1 : 0, KEY_ALT.ext);
    } else if (name === 'shift') {
      this.shiftSticky = !this.shiftSticky;
      osmium.sendKey(sess, KEY_SHIFT.vk, KEY_SHIFT.scan, this.shiftSticky ? 1 : 0, KEY_SHIFT.ext);
    } else if (name === 'win') {
      this.winSticky = !this.winSticky;
      osmium.sendKey(sess, KEY_WIN.vk, KEY_WIN.scan, this.winSticky ? 1 : 0, KEY_WIN.ext);
    }
  }

  private tapKey(vk: number, scan: number, ext: number): void {
    const sess = this.client.getSessionHandle();
    if (sess === 0) {
      return;
    }
    osmium.sendKey(sess, vk, scan, 1, ext);
    setTimeout(() => {
      const cur = this.client.getSessionHandle();
      if (cur !== 0) {
        osmium.sendKey(cur, vk, scan, 0, ext);
      }
      if (this.ctrlSticky || this.altSticky || this.shiftSticky || this.winSticky) {
        this.releaseStickyModifiers();
      }
    }, 30);
  }

  private sendMacro(keys: KeyMapping[]): void {
    const sess = this.client.getSessionHandle();
    if (sess === 0 || keys.length === 0) {
      return;
    }
    for (let i = 0; i < keys.length; i++) {
      const k = keys[i];
      osmium.sendKey(sess, k.vk, k.scan, 1, k.ext);
    }
    setTimeout(() => {
      const cur = this.client.getSessionHandle();
      if (cur === 0) {
        return;
      }
      for (let i = keys.length - 1; i >= 0; i--) {
        const k = keys[i];
        osmium.sendKey(cur, k.vk, k.scan, 0, k.ext);
      }
    }, 40);
  }

  @Builder
  buildVideoSurface() {
    Stack() {
      XComponent({
        id: 'osmium_video_surface',
        type: XComponentType.SURFACE,
        controller: this.xComponentController
      })
        .width('100%')
        .height('100%')
        .focusable(true)
        .defaultFocus(true)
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
          const norm = this.mapCanvasToVideoNorm(t.x, t.y);
          this.cursorNormX = norm[0];
          this.cursorNormY = norm[1];
          if (e.type === TouchType.Down) {
            osmium.sendMouseMove(sess, 2, norm[0], norm[1]);
            osmium.sendMouseButton(sess, 1, 1);
          } else if (e.type === TouchType.Move) {
            osmium.sendMouseMove(sess, 1, norm[0], norm[1]);
          } else if (e.type === TouchType.Up || e.type === TouchType.Cancel) {
            osmium.sendMouseMove(sess, 2, norm[0], norm[1]);
            osmium.sendMouseButton(sess, 1, 0);
          }
        })
        .onMouse((e: MouseEvent) => {
          const sess = this.client.getSessionHandle();
          if (!this.connected || sess === 0) {
            return;
          }
          const norm = this.mapCanvasToVideoNorm(e.x, e.y);
          this.cursorNormX = norm[0];
          this.cursorNormY = norm[1];
          osmium.sendMouseMove(sess, e.action === MouseAction.Move ? 1 : 2, norm[0], norm[1]);
          // Osmium protocol: 1 = Left, 2 = Middle, 3 = Right.
          const btn = e.button === MouseButton.Middle ? 2 : (e.button === MouseButton.Right ? 3 : 1);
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

      if (this.connected) {
        Scroll() {
          Row({ space: this.isLargeScreen() ? 8 : 6 }) {
            Text(`${this.routeLabel} · ${this.fps} FPS · ${this.rttMs}ms`)
              .fontSize(this.isLargeScreen() ? 13 : 11)
              .fontColor('#CBD5E1')

            if (this.getEffectiveForm() === 'tablet') {
              Button('Esc')
                .height(38)
                .fontSize(13.5)
                .backgroundColor('#1E293B')
                .onClick(() => this.tapKey(KEY_ESC.vk, KEY_ESC.scan, KEY_ESC.ext))
              Button('Tab')
                .height(38)
                .fontSize(13.5)
                .backgroundColor('#1E293B')
                .onClick(() => this.tapKey(KEY_TAB.vk, KEY_TAB.scan, KEY_TAB.ext))
              Button('Alt+Tab')
                .height(38)
                .fontSize(13.5)
                .backgroundColor('#1E293B')
                .onClick(() => this.sendMacro([KEY_ALT, KEY_TAB]))
            }

            Button(this.preferredKeyboardMode === 'pc' ? '默认:电脑键盘' : '默认:系统键盘')
              .height(this.isLargeScreen() ? 38 : 28)
              .fontSize(this.isLargeScreen() ? 13 : 11)
              .backgroundColor(this.preferredKeyboardMode === 'pc' ? '#2563EB' : '#334155')
              .onClick(() => {
                this.preferredKeyboardMode = this.preferredKeyboardMode === 'pc' ? 'system' : 'pc';
                if (this.preferredKeyboardMode === 'system' && this.isDockActive() && this.dockTab === 'keyboard') {
                  this.dockCollapsed = true;
                  this.systemImeVisible = true;
                }
              })

            Button('键盘')
              .height(this.isLargeScreen() ? 38 : 28)
              .fontSize(this.isLargeScreen() ? 13 : 11)
              .backgroundColor((this.systemImeVisible || (this.isDockActive() && this.dockTab === 'keyboard')) ? '#2563EB' : '#334155')
              .onClick(() => this.togglePreferredKeyboard())

            Button(this.isDockActive() ? '收起底座' : '分屏底座')
              .height(this.isLargeScreen() ? 38 : 28)
              .fontSize(this.isLargeScreen() ? 13 : 11)
              .backgroundColor(this.isDockActive() ? '#2563EB' : '#334155')
              .onClick(() => {
                if (this.isDockActive()) {
                  this.dockCollapsed = true;
                } else {
                  this.dockCollapsed = false;
                  if (this.getEffectiveForm() !== 'foldDual' && this.getEffectiveForm() !== 'foldTri') {
                    this.formOverride = this.winW >= this.winH ? 'foldTri' : 'foldDual';
                  }
                }
              })

            Button(this.muted ? '取消静音' : '静音')
              .height(this.isLargeScreen() ? 38 : 28)
              .fontSize(this.isLargeScreen() ? 13 : 11)
              .backgroundColor('#334155')
              .onClick(() => {
                this.muted = !this.muted;
                osmium.setAudioMute(this.client.getSessionHandle(), this.muted ? 1 : 0);
              })

            Button('超级屏')
              .height(this.isLargeScreen() ? 38 : 28)
              .fontSize(this.isLargeScreen() ? 13 : 11)
              .backgroundColor('#0284C7')
              .onClick(() => {
                osmium.configureVirtualDisplay(this.client.getSessionHandle(), 1, 1, 1920, 1080, 60, 100);
              })

            Button('刷新')
              .height(this.isLargeScreen() ? 38 : 28)
              .fontSize(this.isLargeScreen() ? 13 : 11)
              .backgroundColor('#334155')
              .onClick(() => {
                osmium.requestIdr(this.client.getSessionHandle());
              })

            Button('断开')
              .height(this.isLargeScreen() ? 38 : 28)
              .fontSize(this.isLargeScreen() ? 13 : 11)
              .backgroundColor('#DC2626')
              .onClick(() => {
                this.releaseStickyModifiers();
                this.systemImeVisible = false;
                this.client.disconnect();
                this.connected = false;
                this.wasDisconnected = true;
                this.statusMessage = '已主动断开连接';
              })
          }
          .padding({ left: 12, right: 12, top: this.isLargeScreen() ? 8 : 6, bottom: this.isLargeScreen() ? 8 : 6 })
        }
        .scrollable(ScrollDirection.Horizontal)
        .scrollBar(BarState.Off)
        .backgroundColor('#CC0F172A')
        .borderRadius(999)
        .constraintSize({ maxWidth: '94%' })
        .position({ x: 12, y: Math.max(10, this.topInset + 4) })
      }

      if (this.connected && this.systemImeVisible) {
        Row({ space: 8 }) {
          TextInput({ placeholder: '系统输入法：输入后点发送直达远程电脑…', text: this.systemImeDraft })
            .layoutWeight(1)
            .height(this.isLargeScreen() ? 42 : 36)
            .fontColor('#FFFFFF')
            .placeholderColor('#94A3B8')
            .backgroundColor('#1E293B')
            .borderRadius(10)
            .onChange((v: string) => {
              this.systemImeDraft = v;
            })
            .onSubmit(() => {
              const sess = this.client.getSessionHandle();
              if (sess > 0 && this.systemImeDraft.length > 0) {
                osmium.sendUnicodeText(sess, this.systemImeDraft);
                this.systemImeDraft = '';
              }
            })
          Button('发送')
            .height(this.isLargeScreen() ? 42 : 36)
            .fontSize(this.isLargeScreen() ? 14 : 12)
            .backgroundColor('#2563EB')
            .onClick(() => {
              const sess = this.client.getSessionHandle();
              if (sess > 0 && this.systemImeDraft.length > 0) {
                osmium.sendUnicodeText(sess, this.systemImeDraft);
                this.systemImeDraft = '';
              }
            })
          Button('切电脑键盘')
            .height(this.isLargeScreen() ? 42 : 36)
            .fontSize(this.isLargeScreen() ? 13 : 11.5)
            .backgroundColor('#334155')
            .onClick(() => {
              this.systemImeVisible = false;
              this.preferredKeyboardMode = 'pc';
              this.dockTab = 'keyboard';
              this.dockCollapsed = false;
              if (this.getEffectiveForm() !== 'foldDual' && this.getEffectiveForm() !== 'foldTri') {
                this.formOverride = this.winW >= this.winH ? 'foldTri' : 'foldDual';
              }
            })
          Button('收起')
            .height(this.isLargeScreen() ? 42 : 36)
            .fontSize(this.isLargeScreen() ? 13 : 11.5)
            .backgroundColor('#1E293B')
            .onClick(() => {
              this.systemImeVisible = false;
            })
        }
        .width('96%')
        .padding(10)
        .backgroundColor('#E60F172A')
        .borderRadius(14)
        .position({ x: '2%', y: Math.max(80, this.winH - 86) })
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor('#000000')
  }

  @Builder
  buildKeyRow(keys: QuickKeyDef[]) {
    Row({ space: this.isLargeScreen() ? 6 : 4 }) {
      ForEach(keys, (item: QuickKeyDef) => {
        Button(item.label)
          .layoutWeight(item.label === 'Space' ? 2 : 1)
          .height(this.isLargeScreen() ? 44 : 34)
          .fontSize(this.isLargeScreen() ? 14 : 11)
          .padding({ left: 4, right: 4 })
          .backgroundColor('#1E293B')
          .fontColor('#F8FAFC')
          .borderRadius(8)
          .onClick(() => this.tapKey(item.vk, item.scan, item.ext))
      }, (item: QuickKeyDef) => item.label)
    }
    .width('100%')
  }

  @Builder
  buildFoldableDock() {
    Column({ space: 6 }) {
      // Dock tab bar (PC Keyboard / Precision Trackpad / Shortcut Macros)
      Row({ space: 6 }) {
        Button('PC 键盘')
          .layoutWeight(1)
          .height(this.isLargeScreen() ? 38 : 30)
          .fontSize(this.isLargeScreen() ? 13.5 : 11)
          .backgroundColor(this.dockTab === 'keyboard' ? '#2563EB' : '#1E293B')
          .onClick(() => {
            this.dockTab = 'keyboard';
          })
        Button('大触控板')
          .layoutWeight(1)
          .height(this.isLargeScreen() ? 38 : 30)
          .fontSize(this.isLargeScreen() ? 13.5 : 11)
          .backgroundColor(this.dockTab === 'trackpad' ? '#2563EB' : '#1E293B')
          .onClick(() => {
            this.dockTab = 'trackpad';
          })
        Button('快捷键')
          .layoutWeight(1)
          .height(this.isLargeScreen() ? 38 : 30)
          .fontSize(this.isLargeScreen() ? 13.5 : 11)
          .backgroundColor(this.dockTab === 'macros' ? '#2563EB' : '#1E293B')
          .onClick(() => {
            this.dockTab = 'macros';
          })
      }
      .width('100%')

      if (this.dockTab === 'keyboard') {
        Row({ space: 4 }) {
          Button('Ctrl')
            .layoutWeight(1)
            .height(28)
            .fontSize(11)
            .backgroundColor(this.ctrlSticky ? '#2563EB' : '#334155')
            .onClick(() => this.toggleModifier('ctrl'))
          Button('Alt')
            .layoutWeight(1)
            .height(28)
            .fontSize(11)
            .backgroundColor(this.altSticky ? '#2563EB' : '#334155')
            .onClick(() => this.toggleModifier('alt'))
          Button('Shift')
            .layoutWeight(1)
            .height(28)
            .fontSize(11)
            .backgroundColor(this.shiftSticky ? '#2563EB' : '#334155')
            .onClick(() => this.toggleModifier('shift'))
          Button('Win')
            .layoutWeight(1)
            .height(28)
            .fontSize(11)
            .backgroundColor(this.winSticky ? '#2563EB' : '#334155')
            .onClick(() => this.toggleModifier('win'))
        }
        .width('100%')

        if (this.isSideWingDock()) {
          this.buildKeyRow(COMPACT_KEYS_1)
          this.buildKeyRow(COMPACT_KEYS_2)
          this.buildKeyRow(COMPACT_KEYS_3)
        } else {
          this.buildKeyRow(DOCK_ROW_1)
          this.buildKeyRow(DOCK_ROW_2)
          this.buildKeyRow(DOCK_ROW_3)
        }
      } else if (this.dockTab === 'trackpad') {
        Row({ space: 6 }) {
          Column() {
            Text('高精度触控板 · 滑动移光标 · 轻点左键')
              .fontSize(11)
              .fontColor('#64748B')
          }
          .layoutWeight(1)
          .height('100%')
          .justifyContent(FlexAlign.Center)
          .backgroundColor('#161E2E')
          .borderRadius(12)
          .onTouch((e: TouchEvent) => {
            const sess = this.client.getSessionHandle();
            if (sess === 0 || e.touches.length === 0) {
              return;
            }
            const t = e.touches[0];
            if (e.type === TouchType.Down) {
              this.lastPadX = t.x;
              this.lastPadY = t.y;
              this.padMoved = false;
            } else if (e.type === TouchType.Move) {
              const dx = t.x - this.lastPadX;
              const dy = t.y - this.lastPadY;
              if (Math.abs(dx) > 2 || Math.abs(dy) > 2) {
                this.padMoved = true;
              }
              this.lastPadX = t.x;
              this.lastPadY = t.y;
              this.cursorNormX = Math.max(0, Math.min(1, this.cursorNormX + dx / 260));
              this.cursorNormY = Math.max(0, Math.min(1, this.cursorNormY + dy / 180));
              osmium.sendMouseMove(sess, 1, this.cursorNormX, this.cursorNormY);
            } else if (e.type === TouchType.Up && !this.padMoved) {
              osmium.sendMouseMove(sess, 2, this.cursorNormX, this.cursorNormY);
              osmium.sendMouseButton(sess, 1, 1);
              setTimeout(() => {
                const cur = this.client.getSessionHandle();
                if (cur !== 0) {
                  osmium.sendMouseButton(cur, 1, 0);
                }
              }, 35);
            }
          })

          Column({ space: 6 }) {
            Button('▲')
              .width(34)
              .layoutWeight(1)
              .fontSize(12)
              .backgroundColor('#1E293B')
              .onClick(() => {
                const sess = this.client.getSessionHandle();
                if (sess !== 0) {
                  osmium.sendMouseWheel(sess, 0, 120);
                }
              })
            Button('▼')
              .width(34)
              .layoutWeight(1)
              .fontSize(12)
              .backgroundColor('#1E293B')
              .onClick(() => {
                const sess = this.client.getSessionHandle();
                if (sess !== 0) {
                  osmium.sendMouseWheel(sess, 0, -120);
                }
              })
          }
          .height('100%')
        }
        .width('100%')
        .layoutWeight(1)

        Row({ space: 6 }) {
          Button('左键')
            .layoutWeight(4)
            .height(36)
            .fontSize(12)
            .backgroundColor('#1E293B')
            .onTouch((e: TouchEvent) => {
              const sess = this.client.getSessionHandle();
              if (sess === 0) {
                return;
              }
              if (e.type === TouchType.Down) {
                osmium.sendMouseButton(sess, 1, 1);
              } else if (e.type === TouchType.Up || e.type === TouchType.Cancel) {
                osmium.sendMouseButton(sess, 1, 0);
              }
            })
          Button('中键')
            .layoutWeight(2)
            .height(36)
            .fontSize(12)
            .backgroundColor('#1E293B')
            .onTouch((e: TouchEvent) => {
              const sess = this.client.getSessionHandle();
              if (sess === 0) {
                return;
              }
              if (e.type === TouchType.Down) {
                osmium.sendMouseButton(sess, 2, 1);
              } else if (e.type === TouchType.Up || e.type === TouchType.Cancel) {
                osmium.sendMouseButton(sess, 2, 0);
              }
            })
          Button('右键')
            .layoutWeight(4)
            .height(36)
            .fontSize(12)
            .backgroundColor('#1E293B')
            .onTouch((e: TouchEvent) => {
              const sess = this.client.getSessionHandle();
              if (sess === 0) {
                return;
              }
              if (e.type === TouchType.Down) {
                osmium.sendMouseButton(sess, 3, 1);
              } else if (e.type === TouchType.Up || e.type === TouchType.Cancel) {
                osmium.sendMouseButton(sess, 3, 0);
              }
            })
        }
        .width('100%')
      } else {
        Scroll() {
          Flex({ wrap: FlexWrap.Wrap, justifyContent: FlexAlign.SpaceBetween }) {
            ForEach(MACRO_LIST, (m: MacroDef) => {
              Column({ space: 2 }) {
                Text(m.title)
                  .fontSize(12)
                  .fontWeight(FontWeight.Medium)
                  .fontColor('#F8FAFC')
                Text(m.subtitle)
                  .fontSize(10)
                  .fontColor('#94A3B8')
              }
              .width(this.isSideWingDock() ? '48%' : '23%')
              .padding({ top: 8, bottom: 8, left: 6, right: 6 })
              .margin({ bottom: 6 })
              .backgroundColor('#1E293B')
              .borderRadius(9)
              .onClick(() => this.sendMacro(m.keys))
            }, (m: MacroDef) => m.title)
          }
          .width('100%')
        }
        .layoutWeight(1)
        .scrollBar(BarState.Off)
      }
    }
    .width('100%')
    .height('100%')
    .padding({ left: 10, right: 10, top: 8, bottom: Math.max(8, this.bottomInset) })
    .backgroundColor('#0E131D')
  }

  @Builder
  buildFormSelector() {
    Row({ space: 6 }) {
      ForEach(FORM_OPTIONS, (opt: FormOption) => {
        Button(opt.label)
          .height(28)
          .fontSize(11)
          .padding({ left: 8, right: 8 })
          .backgroundColor(this.formOverride === opt.id ? '#2563EB' : '#1E293B')
          .fontColor(this.formOverride === opt.id ? '#FFFFFF' : '#CBD5E1')
          .borderRadius(8)
          .onClick(() => {
            this.formOverride = opt.id;
            this.dockCollapsed = false;
          })
      }, (opt: FormOption) => opt.id)
    }
  }

  @Builder
  buildConnectFormCard() {
    Column({ space: 14 }) {
      Text('Osmium Next')
        .fontSize(26)
        .fontWeight(FontWeight.Bold)
        .fontColor('#F8FAFC')
      Text(`鸿蒙 NEXT · ${this.getFormBadge()}`)
        .fontSize(12.5)
        .fontColor('#60A5FA')

      Scroll() {
        this.buildFormSelector()
      }
      .scrollable(ScrollDirection.Horizontal)
      .scrollBar(BarState.Off)
      .width('100%')

      TextInput({ placeholder: '输入 9 位被控端设备码', text: this.targetDeviceId })
        .backgroundColor('#1E293B')
        .fontColor('#F8FAFC')
        .placeholderColor('#64748B')
        .borderRadius(12)
        .height(46)
        .onChange((val: string) => {
          this.targetDeviceId = val;
        })

      TextInput({ placeholder: '访问密码（选填）', text: this.accessCode })
        .type(InputType.Password)
        .backgroundColor('#1E293B')
        .fontColor('#F8FAFC')
        .placeholderColor('#64748B')
        .borderRadius(12)
        .height(46)
        .onChange((val: string) => {
          this.accessCode = val;
        })

      TextInput({ placeholder: '信令服务器地址', text: this.signalingUrl })
        .backgroundColor('#1E293B')
        .fontColor('#CBD5E1')
        .placeholderColor('#64748B')
        .borderRadius(12)
        .height(42)
        .onChange((val: string) => {
          this.signalingUrl = val;
        })

      Row({ space: 10 }) {
        Toggle({ type: ToggleType.Switch, isOn: this.preferTailscale })
          .onChange((isOn: boolean) => {
            this.preferTailscale = isOn;
          })
        Text('优先 Tailscale / 局域网零配置直连')
          .fontSize(13.5)
          .fontColor('#E2E8F0')
      }
      .width('100%')

      if (this.wasDisconnected && this.lastConnectedDeviceId.length > 0 && !this.connecting) {
        Column({ space: 8 }) {
          Text(`连接已断开：${this.statusMessage}`)
            .fontSize(12.5)
            .fontColor('#FCA5A5')
            .textAlign(TextAlign.Center)
          Button('重新连接')
            .width('100%')
            .height(44)
            .borderRadius(12)
            .backgroundColor('#059669')
            .fontColor('#FFFFFF')
            .onClick(() => {
              if (this.targetDeviceId.trim().length === 0) {
                this.targetDeviceId = this.lastConnectedDeviceId;
              }
              this.wasDisconnected = false;
              this.startConnect();
            })
        }
        .width('100%')
        .padding(12)
        .backgroundColor('#291820')
        .borderRadius(14)
      }

      Button(this.connecting ? '连接中...' : (this.wasDisconnected ? '重新连接' : '立即连接'))
        .width('100%')
        .height(46)
        .borderRadius(12)
        .backgroundColor('#2563EB')
        .fontColor('#FFFFFF')
        .enabled(!this.connecting)
        .onClick(() => {
          this.wasDisconnected = false;
          this.startConnect();
        })

      Text(this.statusMessage)
        .fontSize(12.5)
        .fontColor('#38BDF8')
        .textAlign(TextAlign.Center)
    }
    .width('100%')
    .padding(22)
    .backgroundColor('#E60F172A')
    .borderRadius(20)
  }

  build() {
    Stack({ alignContent: Alignment.TopStart }) {
      // Single persistent hardware-decoded surface that smoothly resizes when
      // folding/unfolding or toggling the foldable dock (never destroys XComponent).
      Column() {
        this.buildVideoSurface()
      }
      .width(this.connected && this.isDockActive() && this.isSideWingDock() ? '66%' : '100%')
      .height(this.connected && this.isDockActive() && !this.isSideWingDock() ? '54%' : '100%')

      if (this.connected && this.isDockActive()) {
        if (this.isSideWingDock()) {
          // Tri-Fold 2+1 Landscape right 1/3 wing dock
          Column() {
            this.buildFoldableDock()
          }
          .width('34%')
          .height('100%')
          .position({ x: '66%', y: 0 })
        } else {
          // Dual-Fold Tabletop / Square / Portrait 2+1 bottom dock
          Column() {
            this.buildFoldableDock()
          }
          .width('100%')
          .height('46%')
          .position({ x: 0, y: '54%' })
        }
      }

      if (!this.connected) {
        Column() {
          if (this.isWideLayout()) {
            Row({ space: 20 }) {
              Column({ space: 12 }) {
                Text('三形态专属适配')
                  .fontSize(22)
                  .fontWeight(FontWeight.Bold)
                  .fontColor('#F8FAFC')
                Text('• 鸿蒙手机：紧凑单手直触操控')
                  .fontSize(13.5)
                  .fontColor('#CBD5E1')
                Text('• 鸿蒙平板 / 2in1：大屏顶部 PC 快捷键栏 + 键鼠直通')
                  .fontSize(13.5)
                  .fontColor('#CBD5E1')
                Text('• 双折叠 / Mate XT 三折叠：悬停半屏底座 & 2+1 独立侧翼（PC 键盘 / 高精度触控板 / 快捷键宏）')
                  .fontSize(13.5)
                  .fontColor('#CBD5E1')
                Text(`当前窗口：${this.winW}×${this.winH} vp · 折叠硬件：${this.isFoldable ? '已识别' : '标准屏幕'}`)
                  .fontSize(12)
                  .fontColor('#60A5FA')
                  .margin({ top: 6 })
              }
              .layoutWeight(1)
              .alignItems(HorizontalAlign.Start)
              .padding(22)
              .backgroundColor('#CC0F172A')
              .borderRadius(20)

              Column() {
                this.buildConnectFormCard()
              }
              .width(420)
            }
            .width('92%')
            .constraintSize({ maxWidth: 960 })
          } else {
            Column() {
              this.buildConnectFormCard()
            }
            .width('92%')
            .constraintSize({ maxWidth: 440 })
          }
        }
        .width('100%')
        .height('100%')
        .justifyContent(FlexAlign.Center)
        .alignItems(HorizontalAlign.Center)
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor('#0B0F17')
  }
}
