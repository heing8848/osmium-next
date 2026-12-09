import 'package:flutter/material.dart';
import 'package:flutter_miuix/miuix.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:osmium_mobile/core/models/host_status.dart';
import 'package:osmium_mobile/core/models/mirrored_notification.dart';
import 'package:osmium_mobile/core/models/osmium_settings.dart';
import 'package:osmium_mobile/core/models/session_scenarios.dart';
import 'package:osmium_mobile/core/theme/osmium_theme.dart';
import 'package:osmium_mobile/services/engine/osmium_engine.dart';
import 'package:osmium_mobile/services/engine/platform_bridge.dart';
import 'package:osmium_mobile/services/session/remote_session_controller.dart';
import 'package:osmium_mobile/services/signaling/signaling_client.dart';
import 'package:osmium_mobile/ui/session/widgets/session_signals.dart';
import 'package:osmium_mobile/ui/session/widgets/session_view.dart';
import 'package:osmium_mobile/ui/session/widgets/touch_control_layer.dart';
import 'package:osmium_mobile/ui/session/widgets/virtual_keyboard_overlay.dart';

class _Next210MockController extends RemoteSessionController {
  _Next210MockController({
    OsmiumSettings? initialSettings,
    HostSessionStatusDto? initialHostStatus,
  }) : _mockStatus =
           initialHostStatus ??
           const HostSessionStatusDto(
             streamWidth: 1600,
             streamHeight: 900,
             touchInput: false,
           ),
       super(
         engine: OsmiumEngine(),
         platformBridge: PlatformBridge(),
         signaling: SignalingClient(),
         initialSettings: initialSettings ?? const OsmiumSettings(),
       );

  HostSessionStatusDto _mockStatus;
  HostTextFocus _mockTextFocus = const HostTextFocus();
  HostAppContext _mockAppContext = const HostAppContext();
  final List<Map<String, Object?>> events = [];

  @override
  SessionPhase get phase => SessionPhase.streaming;

  @override
  bool get hasReceivedFirstFrame => true;

  @override
  HostSessionStatusDto get hostStatus => _mockStatus;

  @override
  HostTextFocus get textFocus => _mockTextFocus;

  @override
  HostAppContext get appContext => _mockAppContext;

  void setMockHostStatus(HostSessionStatusDto next) {
    _mockStatus = next;
    notifyListeners();
  }

  void setMockTextFocus(HostTextFocus next) {
    _mockTextFocus = next;
    notifyListeners();
  }

  void setMockAppContext(HostAppContext next) {
    _mockAppContext = next;
    notifyListeners();
  }

  @override
  void sendAbsoluteMouse(double normX, double normY) {
    events.add({'kind': 'abs', 'x': normX, 'y': normY});
  }

  @override
  void sendRelativeMouse(double dx, double dy) {
    events.add({'kind': 'rel', 'dx': dx, 'dy': dy});
  }

  @override
  void sendMouseButton(int button, bool isDown) {
    events.add({'kind': 'btn', 'button': button, 'isDown': isDown});
  }

  @override
  void sendMouseClick(
    int button, {
    Duration holdDuration = const Duration(milliseconds: 48),
  }) {
    events.add({'kind': 'click', 'button': button});
  }

  @override
  void sendMouseWheel({int dx = 0, int dy = 0}) {
    events.add({'kind': 'wheel', 'dx': dx, 'dy': dy});
  }
}

void main() {
  group('next-2.10 Settings persistence & migration', () {
    test('v1 settings auto-migrate autoShowIme to true while preserving user opt-out in v2+', () {
      final legacyV1 = OsmiumSettings.fromJson({
        'autoShowIme': false,
        'enableAudio': false,
      });
      expect(legacyV1.settingsSchemaVersion, greaterThanOrEqualTo(3));
      expect(legacyV1.autoShowIme, isTrue);
      expect(legacyV1.enableAudio, isFalse);

      final explicitV2Off = OsmiumSettings.fromJson({
        'settingsSchemaVersion': 2,
        'autoShowIme': false,
      });
      expect(explicitV2Off.settingsSchemaVersion, greaterThanOrEqualTo(3));
      expect(explicitV2Off.autoShowIme, isFalse);
    });

    test('All session state memories & safe advanced options round-trip cleanly without turnPassword leak', () {
      const custom = OsmiumSettings(
        enableAudio: false,
        enableVirtualMic: true,
        autoShowIme: true,
        scrollSensitivity: 1.65,
        reverseScrollDirection: true,
        osdAlignX: -0.75,
        osdAlignY: 0.42,
        edgeRailFolded: true,
        mousePadCollapsed: true,
        pointerCaptureEnabled: true,
        autoPrivacyScreen: true,
        manualScenarioId: 'coding',
        fileTransferThreads: 10,
        fileTransferBandwidthProfileMode: 1,
        fileTransferBufferSizeKb: 512,
        fileTransferWindowScale: 2,
        fileTransferMultiThreadMinMb: 8,
        notificationHistoryLimit: 300,
        autoExtractOtp: false,
        turnPassword: 'top-secret-password',
      );
      final json = custom.toJson();
      expect(json.containsKey('turnPassword'), isFalse);

      final rt = OsmiumSettings.fromJson(json);
      expect(rt.enableAudio, isFalse);
      expect(rt.enableVirtualMic, isTrue);
      expect(rt.scrollSensitivity, closeTo(1.65, 0.001));
      expect(rt.reverseScrollDirection, isTrue);
      expect(rt.osdAlignX, closeTo(-0.75, 0.001));
      expect(rt.osdAlignY, closeTo(0.42, 0.001));
      expect(rt.edgeRailFolded, isTrue);
      expect(rt.mousePadCollapsed, isTrue);
      expect(rt.pointerCaptureEnabled, isTrue);
      expect(rt.autoPrivacyScreen, isTrue);
      expect(rt.manualScenarioId, 'coding');
      expect(rt.fileTransferThreads, 10);
      expect(rt.fileTransferBandwidthProfileMode, 1);
      expect(rt.fileTransferBufferSizeKb, 512);
      expect(rt.fileTransferWindowScale, 2);
      expect(rt.fileTransferMultiThreadMinMb, 8);
      expect(rt.notificationHistoryLimit, 300);
      expect(rt.autoExtractOtp, isFalse);
    });
  });

  group('next-2.10 Touch Mode smartphone auto-keyboard & tap-outside dismiss', () {
    testWidgets(
      'DirectTouch opens IME on editable tap, re-opens on re-tap, and dismisses immediately on tap outside',
      (tester) async {
        tester.view.physicalSize = const Size(800, 450);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        final controller = _Next210MockController(
          initialSettings: const OsmiumSettings(
            controlMode: ControlMode.directTouch,
            autoShowIme: true,
          ),
        );
        final signals = SessionSignals(controller);
        final kbMode = ValueNotifier<KeyboardOverlayMode>(
          KeyboardOverlayMode.none,
        );
        addTearDown(() {
          kbMode.dispose();
          signals.dispose();
          controller.dispose();
        });

        await tester.pumpWidget(
          MaterialApp(
            home: MiuixTheme(
              data: MiuixThemeData(
                colors: OsmiumTheme.darkColors(),
                textStyles: OsmiumTheme.textStyles(),
                brightness: Brightness.dark,
              ),
              child: ValueListenableBuilder<KeyboardOverlayMode>(
                valueListenable: kbMode,
                builder: (context, mode, _) => Scaffold(
                  body: SessionView(
                    controller: controller,
                    signals: signals,
                    settings: const OsmiumSettings(
                      controlMode: ControlMode.directTouch,
                      autoShowIme: true,
                    ),
                    panelOpen: false,
                    keyboardMode: mode,
                    onOpenPanel: () {},
                    onClosePanel: () {},
                    onToggleControlMode: () {},
                    onKeyboardModeChanged: (next) => kbMode.value = next,
                    onSettingsChanged: (_) {},
                    onDisconnect: () {},
                    onRetry: () {},
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 260));

        // 1. User taps editable text box -> host reports HostTextFocus(active: true, serial: 1)
        controller.events.clear();
        await tester.tapAt(const Offset(400, 320));
        await tester.pump(const Duration(milliseconds: 50));
        expect(
          controller.events.any((e) => e['kind'] == 'abs'),
          isTrue,
          reason: 'Tap must reach TouchControlLayer (not blocked by connect overlay)',
        );
        controller.setMockTextFocus(
          const HostTextFocus(
            active: true,
            serial: 1,
            caret: Rect.fromLTWH(0.5, 0.72, 0.002, 0.04),
          ),
        );
        await tester.pump(const Duration(milliseconds: 30));
        expect(kbMode.value, KeyboardOverlayMode.systemIme);

        // 2. User manually hides keyboard via back button, then re-taps the SAME focused textbox
        //    (even if host keeps the same serial, the tap fallback re-opens IME cleanly!)
        kbMode.value = KeyboardOverlayMode.none;
        await tester.pump();
        await tester.tapAt(const Offset(420, 320));
        await tester.pump(const Duration(milliseconds: 280));
        expect(kbMode.value, KeyboardOverlayMode.systemIme);

        // 3. User taps OUTSIDE editable area -> host reports HostTextFocus(active: false)
        //    Keyboard MUST dismiss immediately (within 30ms, no 240ms lag).
        await tester.tapAt(const Offset(180, 120));
        await tester.pump(const Duration(milliseconds: 50));
        controller.setMockTextFocus(
          const HostTextFocus(active: false, serial: 2),
        );
        await tester.pump(const Duration(milliseconds: 30));
        expect(kbMode.value, KeyboardOverlayMode.none);
        // Drain any remaining timers cleanly before teardown.
        await tester.pump(const Duration(milliseconds: 450));
      },
    );

    testWidgets(
      'Mouse Mode (precisionMouse) does NOT auto-pop keyboard on HostTextFocus',
      (tester) async {
        tester.view.physicalSize = const Size(800, 450);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        final controller = _Next210MockController(
          initialSettings: const OsmiumSettings(
            controlMode: ControlMode.precisionMouse,
            autoShowIme: true,
          ),
        );
        final signals = SessionSignals(controller);
        final kbMode = ValueNotifier<KeyboardOverlayMode>(
          KeyboardOverlayMode.none,
        );
        addTearDown(() {
          kbMode.dispose();
          signals.dispose();
          controller.dispose();
        });

        await tester.pumpWidget(
          MaterialApp(
            home: MiuixTheme(
              data: MiuixThemeData(
                colors: OsmiumTheme.darkColors(),
                textStyles: OsmiumTheme.textStyles(),
                brightness: Brightness.dark,
              ),
              child: Scaffold(
                body: SessionView(
                  controller: controller,
                  signals: signals,
                  settings: const OsmiumSettings(
                    controlMode: ControlMode.precisionMouse,
                    autoShowIme: true,
                  ),
                  panelOpen: false,
                  keyboardMode: kbMode.value,
                  onOpenPanel: () {},
                  onClosePanel: () {},
                  onToggleControlMode: () {},
                  onKeyboardModeChanged: (next) => kbMode.value = next,
                  onSettingsChanged: (_) {},
                  onDisconnect: () {},
                  onRetry: () {},
                ),
              ),
            ),
          ),
        );
        await tester.pump();

        controller.setMockTextFocus(
          const HostTextFocus(
            active: true,
            serial: 1,
            caret: Rect.fromLTWH(0.5, 0.8, 0.002, 0.04),
          ),
        );
        await tester.pump(const Duration(milliseconds: 300));
        expect(kbMode.value, KeyboardOverlayMode.none);
      },
    );
  });

  group('next-2.10 Mouse Mode cursor-following viewport & icon-only controls', () {
    testWidgets(
      'In Mouse Mode with keyboard open, moving cursor DOWN lifts viewport and moving UP lowers lift smoothly (not locked to host caret)',
      (tester) async {
        tester.view.physicalSize = const Size(800, 450);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        final controller = _Next210MockController();
        // Host reports an active caret pinned near the bottom (y = 0.90)
        controller.setMockTextFocus(
          const HostTextFocus(
            active: true,
            serial: 1,
            caret: Rect.fromLTWH(0.5, 0.90, 0.002, 0.04),
          ),
        );
        final signals = SessionSignals(controller);
        final insetNotifier = ValueNotifier<double>(225.0);
        addTearDown(() {
          insetNotifier.dispose();
          signals.dispose();
          controller.dispose();
        });

        await tester.pumpWidget(
          MaterialApp(
            home: ValueListenableBuilder<double>(
              valueListenable: insetNotifier,
              builder: (context, imeInset, _) => MediaQuery(
                data: MediaQuery.of(context).copyWith(
                  viewInsets: EdgeInsets.only(bottom: imeInset),
                ),
                child: MiuixTheme(
                  data: MiuixThemeData(
                    colors: OsmiumTheme.darkColors(),
                    textStyles: OsmiumTheme.textStyles(),
                    brightness: Brightness.dark,
                  ),
                  child: Scaffold(
                    resizeToAvoidBottomInset: false,
                    body: SizedBox(
                      width: 800,
                      height: 450,
                      child: TouchControlLayer(
                        controller: controller,
                        signals: signals,
                        videoReveal: const AlwaysStoppedAnimation<double>(1.0),
                        controlMode: ControlMode.precisionMouse,
                        sensitivity: 1.0,
                        magnifierEnabled: false,
                        enableHaptics: false,
                        onUserInteraction: () {},
                        keyboardOpen: imeInset > 0,
                        showPrecisionMousePad: true,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 260));

        final state = tester.state<TouchControlLayerState>(
          find.byType(TouchControlLayer),
        );

        // Move virtual cursor DOWN toward the bottom half (keyboard-covered area)
        var g = await tester.startGesture(const Offset(400, 100));
        for (int i = 1; i <= 6; i++) {
          await g.moveTo(Offset(400, 100 + i * 28.0));
          await tester.pump(const Duration(milliseconds: 16));
        }
        await g.up();
        await tester.pump(const Duration(milliseconds: 260));
        final liftedWhenCursorLow = state.debugLift;
        expect(
          liftedWhenCursorLow,
          greaterThan(100.0),
          reason:
              'Moving mouse cursor near bottom with keyboard open must lift viewport so cursor stays visible',
        );

        // Now move virtual cursor UP toward the top of the screen!
        // Even though HostTextFocus caret is STILL at y=0.90, Mouse Mode MUST follow the cursor up!
        g = await tester.startGesture(const Offset(400, 210));
        for (int i = 1; i <= 8; i++) {
          await g.moveTo(Offset(400, 210 - i * 24.0));
          await tester.pump(const Duration(milliseconds: 16));
        }
        await g.up();
        await tester.pump(const Duration(milliseconds: 300));
        expect(
          state.debugLift,
          lessThan(liftedWhenCursorLow - 60.0),
          reason:
              'Moving mouse cursor UP must smoothly pan back to reveal the upper portion of the desktop!',
        );
      },
    );

    testWidgets(
      'Compact floating mouse controls are strictly icon-only (zero text labels) and keep all interactive keys',
      (tester) async {
        tester.view.physicalSize = const Size(800, 450);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        final controller = _Next210MockController();
        final signals = SessionSignals(controller);
        addTearDown(() {
          signals.dispose();
          controller.dispose();
        });

        await tester.pumpWidget(
          MaterialApp(
            home: MiuixTheme(
              data: MiuixThemeData(
                colors: OsmiumTheme.darkColors(),
                textStyles: OsmiumTheme.textStyles(),
                brightness: Brightness.dark,
              ),
              child: Scaffold(
                body: SizedBox(
                  width: 800,
                  height: 450,
                  child: TouchControlLayer(
                    controller: controller,
                    signals: signals,
                    videoReveal: const AlwaysStoppedAnimation<double>(1.0),
                    controlMode: ControlMode.precisionMouse,
                    sensitivity: 1.0,
                    magnifierEnabled: false,
                    enableHaptics: false,
                    onUserInteraction: () {},
                    showPrecisionMousePad: true,
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();

        expect(find.byKey(TouchControlLayer.mousePadLeftKey), findsOneWidget);
        expect(find.byKey(TouchControlLayer.mousePadRightKey), findsOneWidget);
        expect(find.byKey(TouchControlLayer.mousePadMiddleKey), findsOneWidget);
        expect(
          find.byKey(TouchControlLayer.mousePadScrollStripKey),
          findsOneWidget,
        );
        expect(
          find.byKey(TouchControlLayer.mousePadWheelUpKey),
          findsOneWidget,
        );
        expect(
          find.byKey(TouchControlLayer.mousePadWheelDownKey),
          findsOneWidget,
        );

        // Verify zero bulky text labels remain on the floating mouse controls
        expect(find.text('鼠标按键'), findsNothing);
        expect(find.text('左键'), findsNothing);
        expect(find.text('右键'), findsNothing);
        expect(find.text('中键'), findsNothing);
        expect(find.text('滚动'), findsNothing);
      },
    );
  });

  group('next-2.10 MirroredNotificationItem model & OTP extractor', () {
    test('extracts verification codes and round-trips JSON cleanly', () {
      expect(
        MirroredNotificationItem.extractOtpCode(
          '登录验证',
          '您的登录验证码为 849201，5分钟内有效',
        ),
        '849201',
      );
      expect(
        MirroredNotificationItem.extractOtpCode(
          'Security',
          'Your verification code is 7319',
        ),
        '7319',
      );
      expect(
        MirroredNotificationItem.extractOtpCode('会议提醒', '今天下午三点开会'),
        '',
      );

      final item = MirroredNotificationItem(
        id: 'ntf-1',
        direction: 'incoming',
        kind: 'notification',
        appName: '微信',
        title: '登录验证',
        body: '您的验证码是 558812',
        sourceDeviceId: '200866630',
        sourceDeviceName: 'ALFRED-MECHREVO',
        transportLabel: '直连',
        otpCode: '558812',
        timestampMs: 1796570000000,
        isRead: false,
      );
      final rt = MirroredNotificationItem.fromJson(item.toJson());
      expect(rt.id, 'ntf-1');
      expect(rt.appName, '微信');
      expect(rt.otpCode, '558812');
      expect(rt.isRead, isFalse);
      expect(rt.sourceDeviceName, 'ALFRED-MECHREVO');
    });
  });
}
