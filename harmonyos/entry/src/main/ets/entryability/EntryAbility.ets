import { AbilityConstant, UIAbility, Want } from '@kit.AbilityKit';
import { deviceInfo } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { display, window } from '@kit.ArkUI';

const DOMAIN = 0x4F53;
const TAG = 'OsmiumEntry';

export default class EntryAbility extends UIAbility {
  private mainWin: window.Window | null = null;
  private resizeTimerId: number = -1;

  onCreate(_want: Want, _launchParam: AbilityConstant.LaunchParam): void {
    hilog.info(DOMAIN, TAG, 'Osmium Next HarmonyOS NEXT starting');
    AppStorage.setOrCreate<string>('osmium_device_type', deviceInfo.deviceType || 'phone');
    AppStorage.setOrCreate<number>('osmium_win_w', 390);
    AppStorage.setOrCreate<number>('osmium_win_h', 844);
    AppStorage.setOrCreate<number>('osmium_top_inset', 24);
    AppStorage.setOrCreate<number>('osmium_bottom_inset', 16);
    AppStorage.setOrCreate<boolean>('osmium_is_foldable', false);
    AppStorage.setOrCreate<number>('osmium_fold_status', 0);
    AppStorage.setOrCreate<number>('osmium_fold_mode', 0);
  }

  private getDensity(): number {
    try {
      const d = display.getDefaultDisplaySync();
      return d.densityPixels > 0 ? d.densityPixels : 3;
    } catch (_err) {
      return 3;
    }
  }

  private publishFoldState(): void {
    try {
      const foldable = display.isFoldable();
      AppStorage.setOrCreate<boolean>('osmium_is_foldable', foldable);
      if (foldable) {
        const status = Number(display.getFoldStatus());
        const mode = Number(display.getFoldDisplayMode());
        AppStorage.setOrCreate<number>('osmium_fold_status', status);
        AppStorage.setOrCreate<number>('osmium_fold_mode', mode);
      } else {
        AppStorage.setOrCreate<number>('osmium_fold_status', 0);
        AppStorage.setOrCreate<number>('osmium_fold_mode', 0);
      }
    } catch (_err) {
      AppStorage.setOrCreate<boolean>('osmium_is_foldable', false);
    }
  }

  private publishWindowSize(widthPx: number, heightPx: number): void {
    const density = this.getDensity();
    const wVp = Math.max(1, Math.round(widthPx / density));
    const hVp = Math.max(1, Math.round(heightPx / density));
    AppStorage.setOrCreate<number>('osmium_win_w', wVp);
    AppStorage.setOrCreate<number>('osmium_win_h', hVp);
  }

  private publishAvoidAreas(win: window.Window): void {
    try {
      const density = this.getDensity();
      const sys = win.getWindowAvoidArea(window.AvoidAreaType.TYPE_SYSTEM);
      const nav = win.getWindowAvoidArea(window.AvoidAreaType.TYPE_NAVIGATION_INDICATOR);
      const topVp = Math.round(sys.topRect.height / density);
      const bottomVp = Math.round(Math.max(sys.bottomRect.height, nav.bottomRect.height) / density);
      AppStorage.setOrCreate<number>('osmium_top_inset', Math.max(0, topVp));
      AppStorage.setOrCreate<number>('osmium_bottom_inset', Math.max(0, bottomVp));
    } catch (_err) {
      // Safe fallback defaults already set in onCreate
    }
  }

  onWindowStageCreate(windowStage: window.WindowStage): void {
    this.publishFoldState();

    try {
      const win = windowStage.getMainWindowSync();
      this.mainWin = win;
      const rect = win.getWindowProperties().windowRect;
      if (rect.width > 0 && rect.height > 0) {
        this.publishWindowSize(rect.width, rect.height);
      }
      this.publishAvoidAreas(win);

      win.on('windowSizeChange', (size: window.Size) => {
        if (this.resizeTimerId >= 0) {
          clearTimeout(this.resizeTimerId);
        }
        // Debounce dual-fold / tri-fold 1->2->3 screen transitions cleanly.
        this.resizeTimerId = setTimeout(() => {
          this.resizeTimerId = -1;
          this.publishWindowSize(size.width, size.height);
          this.publishFoldState();
        }, 180);
      });

      win.on('avoidAreaChange', () => {
        if (this.mainWin !== null) {
          this.publishAvoidAreas(this.mainWin);
        }
      });
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'Window observer init skipped: %{public}s', JSON.stringify(err));
    }

    try {
      if (display.isFoldable()) {
        display.on('foldStatusChange', (status: display.FoldStatus) => {
          AppStorage.setOrCreate<number>('osmium_fold_status', Number(status));
        });
        display.on('foldDisplayModeChange', (mode: display.FoldDisplayMode) => {
          AppStorage.setOrCreate<number>('osmium_fold_mode', Number(mode));
        });
      }
    } catch (_err) {
      // Non-foldable devices or emulator without hinge sensor
    }

    windowStage.loadContent('pages/Index', (err) => {
      if (err.code) {
        hilog.error(DOMAIN, TAG, 'Failed to load Index page: %{public}s', JSON.stringify(err));
      }
    });
  }

  onWindowStageDestroy(): void {
    if (this.resizeTimerId >= 0) {
      clearTimeout(this.resizeTimerId);
      this.resizeTimerId = -1;
    }
    try {
      if (this.mainWin !== null) {
        this.mainWin.off('windowSizeChange');
        this.mainWin.off('avoidAreaChange');
        this.mainWin = null;
      }
      display.off('foldStatusChange');
      display.off('foldDisplayModeChange');
    } catch (_err) {
      // Best-effort cleanup
    }
  }
}
