import 'package:flutter/material.dart';
import 'package:flutter_miuix/miuix.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:osmium_mobile/core/constants/osmium_constants.dart';
import 'package:osmium_mobile/core/models/host_status.dart';
import 'package:osmium_mobile/core/models/osmium_settings.dart';
import 'package:osmium_mobile/core/models/session_scenarios.dart';
import 'package:osmium_mobile/core/theme/osmium_theme.dart';
import 'package:osmium_mobile/services/engine/osmium_engine.dart';
import 'package:osmium_mobile/services/engine/platform_bridge.dart';
import 'package:osmium_mobile/services/session/remote_session_controller.dart';
import 'package:osmium_mobile/services/signaling/signaling_client.dart';
import 'package:osmium_mobile/services/storage/secure_storage_service.dart';
import 'package:osmium_mobile/ui/session/widgets/session_signals.dart';
import 'package:osmium_mobile/ui/session/widgets/session_view.dart';
import 'package:osmium_mobile/ui/session/widgets/touch_control_layer.dart';
import 'package:osmium_mobile/ui/session/widgets/virtual_keyboard_overlay.dart';

class _InMemorySecureStorage extends SecureStorageService {
  final Map<String, PeerWindowsCredential> creds = {};

  @override
  Future<PeerWindowsCredential> loadPeerWindowsCredential(
    String deviceId,
  ) async {
    return creds[deviceId] ?? const PeerWindowsCredential();
  }

  @override
  Future<void> savePeerWindowsCredential(
    String deviceId,
    PeerWindowsCredential cred,
  ) async {
    if (!cred.hasAny) {
      creds.remove(deviceId);
    } else {
      creds[deviceId] = cred;
    }
  }

  @override
  Future<void> clearPeerWindowsCredential(String deviceId) async {
    creds.remove(deviceId);
  }
}

class _RecordedEvent {
  const _RecordedEvent(this.kind, this.detail);
  final String kind;
  final Map<String, Object?> detail;
}

class _Next26RecordingController extends RemoteSessionController {
  _Next26RecordingController({
    HostSessionStatusDto? initialHostStatus,
    SessionPhase initialPhase = SessionPhase.streaming,
  }) : _mockStatus =
           initialHostStatus ??
           const HostSessionStatusDto(
             streamWidth: 1600,
             streamHeight: 900,
             touchInput: true,
           ),
       _mockPhase = initialPhase,
       super(
         engine: OsmiumEngine(),
         platformBridge: PlatformBridge(),
         signaling: SignalingClient(),
         initialSettings: const OsmiumSettings(),
       );

  HostSessionStatusDto _mockStatus;
  final SessionPhase _mockPhase;
  HostAppContext _mockAppContext = const HostAppContext();
  final List<_RecordedEvent> log = [];

  @override
  SessionPhase get phase => _mockPhase;

  @override
  HostSessionStatusDto get hostStatus => _mockStatus;

  @override
  HostAppContext get appContext => _mockAppContext;

  void setMockHostStatus(HostSessionStatusDto next) {
    _mockStatus = next;
    notifyListeners();
  }

  void setMockAppContext(HostAppContext next) {
    _mockAppContext = next;
    notifyListeners();
  }

  @override
  void sendAbsoluteMouse(double normX, double normY) {
    log.add(_RecordedEvent('abs', {'x': normX, 'y': normY}));
  }

  @override
  void sendRelativeMouse(double dx, double dy) {
    log.add(_RecordedEvent('rel', {'dx': dx, 'dy': dy}));
  }

  @override
  void sendMouseButton(int button, bool isDown) {
    log.add(_RecordedEvent('btn', {'button': button, 'isDown': isDown}));
  }

  @override
  void sendMouseClick(
    int button, {
    Duration holdDuration = const Duration(milliseconds: 48),
  }) {
    log.add(_RecordedEvent('click', {'button': button}));
  }

  @override
  void sendMouseWheel({int dx = 0, int dy = 0}) {
    log.add(_RecordedEvent('wheel', {'dx': dx, 'dy': dy}));
  }

  @override
  void tapKey(WinKeySpec key) {
    log.add(_RecordedEvent('key', {'vk': key.vk}));
  }

  @override
  void sendUnicodeText(String text) {
    log.add(_RecordedEvent('unicode', {'text': text}));
  }

  @override
  Future<bool> sendWindowsCredential({
    required String secret,
    required bool wakeLockScreen,
    bool pressEnter = true,
    bool isAuto = false,
  }) async {
    log.add(
      _RecordedEvent('cred', {
        'secret': secret,
        'wakeLockScreen': wakeLockScreen,
        'pressEnter': pressEnter,
        'isAuto': isAuto,
      }),
    );
    if (wakeLockScreen) tapKey(WinKeys.backspace);
    sendUnicodeText(pressEnter ? '$secret\r' : secret);
    return true;
  }
}

void main() {
  group('Mobile touch mode keyboard viewport shifting', () {
    testWidgets(
      'tapping near bottom without host UIA caret lifts screen clearly above keyboard and keeps coordinates accurate',
      (tester) async {
        tester.view.physicalSize = const Size(800, 450);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        final controller = _Next26RecordingController();
        final signals = SessionSignals(controller);
        final keyboardBar = ValueNotifier<double>(0.0);
        final insetNotifier = ValueNotifier<double>(0.0);
        addTearDown(() {
          tester.view.resetViewInsets();
          keyboardBar.dispose();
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
                        controlMode: ControlMode.directTouch,
                        sensitivity: 1.0,
                        magnifierEnabled: true,
                        enableHaptics: false,
                        onUserInteraction: () {},
                        keyboardBar: keyboardBar,
                        keyboardOpen: imeInset > 0,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();

        // 1. Tap near bottom (y = 420 / 450 -> normY ~ 0.933) with NO host caret!
        await tester.tapAt(const Offset(400, 420));
        await tester.pump(const Duration(milliseconds: 80));

        final state = tester.state<TouchControlLayerState>(
          find.byType(TouchControlLayer),
        );
        expect(state.debugLift, 0.0);

        // 2. Soft keyboard opens taking bottom half (225px) -> viewport MUST lift!
        insetNotifier.value = 225.0;
        await tester.pump();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));

        expect(
          state.debugLift,
          greaterThan(180.0),
          reason:
              'Bottom typing area must lift cleanly above the soft keyboard even without host UIA caret!',
        );

        // 3. Tapping the lifted spot where y=420 moved to (420 - lift) hits the exact same normY!
        controller.log.clear();
        final liftedY = 420.0 - state.debugLift;
        await tester.tapAt(Offset(400, liftedY));
        await tester.pump(const Duration(milliseconds: 80));

        final absAfterLift = controller.log
            .where((e) => e.kind == 'abs')
            .toList();
        expect(absAfterLift, isNotEmpty);
        final normY = absAfterLift.last.detail['y']! as double;
        expect(
          normY,
          closeTo(420.0 / 450.0, 0.02),
          reason: 'Touch coordinates must stay 100% accurate while lifted',
        );

        // 4. Closing soft keyboard smoothly restores lift back to 0.0
        insetNotifier.value = 0.0;
        await tester.pump();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(state.debugLift, closeTo(0.0, 0.5));
      },
    );

    testWidgets(
      'tapping near top of screen does NOT needlessly shift viewport when keyboard opens',
      (tester) async {
        tester.view.physicalSize = const Size(800, 450);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        final controller = _Next26RecordingController();
        final signals = SessionSignals(controller);
        final insetNotifier = ValueNotifier<double>(0.0);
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
                    body: TouchControlLayer(
                      controller: controller,
                      signals: signals,
                      videoReveal: const AlwaysStoppedAnimation<double>(1.0),
                      controlMode: ControlMode.directTouch,
                      sensitivity: 1.0,
                      magnifierEnabled: true,
                      enableHaptics: false,
                      onUserInteraction: () {},
                      keyboardOpen: imeInset > 0,
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();

        await tester.tapAt(const Offset(400, 80));
        await tester.pump(const Duration(milliseconds: 80));

        insetNotifier.value = 225.0;
        await tester.pump();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));

        final state = tester.state<TouchControlLayerState>(
          find.byType(TouchControlLayer),
        );
        expect(state.debugLift, 0.0);
      },
    );
  });

  group('Mobile Mouse Mode (precisionMouse) Floating Action Pad', () {
    Future<_Next26RecordingController> mountMouseMode(
      WidgetTester tester,
    ) async {
      tester.view.physicalSize = const Size(800, 450);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      final controller = _Next26RecordingController();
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
                  magnifierEnabled: true,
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
      return controller;
    }

    testWidgets(
      'Left button hold + 2nd finger move performs smooth multi-touch drag without stray click',
      (tester) async {
        final controller = await mountMouseMode(tester);

        final leftBtn = find.byKey(TouchControlLayer.mousePadLeftKey);
        expect(leftBtn, findsOneWidget);

        // Thumb 1 holds Left button down
        final f1 = await tester.startGesture(tester.getCenter(leftBtn));
        await tester.pump(const Duration(milliseconds: 50));

        // Finger 2 drags across the canvas
        final f2 = await tester.startGesture(const Offset(500, 220));
        await tester.pump(const Duration(milliseconds: 16));
        for (int i = 1; i <= 5; i++) {
          await f2.moveTo(Offset(500 + i * 16.0, 220 + i * 6.0));
          await tester.pump(const Duration(milliseconds: 16));
        }
        await f2.up();
        await tester.pump(const Duration(milliseconds: 20));
        await f1.up();
        await tester.pump(const Duration(milliseconds: 60));

        final btns = controller.log.where((e) => e.kind == 'btn').toList();
        final clicks = controller.log.where((e) => e.kind == 'click').toList();
        final moves = controller.log.where((e) => e.kind == 'abs').toList();

        expect(
          btns.length,
          2,
          reason: 'Must emit exactly LeftDown followed by LeftUp',
        );
        expect(btns[0].detail, {'button': 1, 'isDown': true});
        expect(btns[1].detail, {'button': 1, 'isDown': false});
        expect(clicks, isEmpty, reason: 'No conflicting canvas tap click');
        expect(
          moves.length,
          greaterThanOrEqualTo(4),
          reason: '2nd finger must move cursor continuously while LMB is held',
        );
      },
    );

    testWidgets(
      'Right button and Middle button (wheel press) support tap and hold-drag cleanly',
      (tester) async {
        final controller = await mountMouseMode(tester);

        // Quick tap Middle button -> triggers browser/Windows 4-way AutoScroll
        final midBtn = find.byKey(TouchControlLayer.mousePadMiddleKey);
        expect(midBtn, findsOneWidget);
        final gMid = await tester.startGesture(tester.getCenter(midBtn));
        await tester.pump(const Duration(milliseconds: 15));
        await gMid.up();
        await tester.pump(const Duration(milliseconds: 60));

        var btns = controller.log.where((e) => e.kind == 'btn').toList();
        expect(btns.length, 2);
        expect(btns[0].detail, {'button': 2, 'isDown': true});
        expect(btns[1].detail, {'button': 2, 'isDown': false});
        controller.log.clear();

        // Hold Right button + 2nd finger move -> right-button drag
        final rightBtn = find.byKey(TouchControlLayer.mousePadRightKey);
        final f1 = await tester.startGesture(tester.getCenter(rightBtn));
        await tester.pump(const Duration(milliseconds: 50));
        final f2 = await tester.startGesture(const Offset(520, 200));
        await tester.pump(const Duration(milliseconds: 16));
        await f2.moveTo(const Offset(600, 240));
        await tester.pump(const Duration(milliseconds: 16));
        await f2.up();
        await f1.cancel(); // Even PointerCancel must release Right button!
        await tester.pump(const Duration(milliseconds: 40));

        btns = controller.log.where((e) => e.kind == 'btn').toList();
        expect(btns.length, 2);
        expect(btns[0].detail, {'button': 3, 'isDown': true});
        expect(btns[1].detail, {'button': 3, 'isDown': false});
      },
    );

    testWidgets(
      'Vertical scroll strip dragging & up/down nudges emit continuous proportional wheel events',
      (tester) async {
        final controller = await mountMouseMode(tester);

        final strip = find.byKey(TouchControlLayer.mousePadScrollStripKey);
        expect(strip, findsOneWidget);

        // Drag scroll strip DOWN -> negative dy (scroll down)
        final center = tester.getCenter(strip);
        var g = await tester.startGesture(center);
        for (int i = 1; i <= 5; i++) {
          await g.moveTo(Offset(center.dx, center.dy + i * 12.0));
          await tester.pump(const Duration(milliseconds: 16));
        }
        await g.up();
        await tester.pump(const Duration(milliseconds: 30));

        var wheels = controller.log.where((e) => e.kind == 'wheel').toList();
        expect(wheels.length, greaterThanOrEqualTo(3));
        expect(wheels.every((w) => (w.detail['dy']! as int) < 0), isTrue);
        controller.log.clear();

        // Drag scroll strip UP -> positive dy (scroll up)
        g = await tester.startGesture(center);
        for (int i = 1; i <= 4; i++) {
          await g.moveTo(Offset(center.dx, center.dy - i * 12.0));
          await tester.pump(const Duration(milliseconds: 16));
        }
        await g.up();
        await tester.pump(const Duration(milliseconds: 30));

        wheels = controller.log.where((e) => e.kind == 'wheel').toList();
        expect(wheels.length, greaterThanOrEqualTo(2));
        expect(wheels.every((w) => (w.detail['dy']! as int) > 0), isTrue);
        controller.log.clear();

        // Tap ▲ and ▼ nudges
        await tester.tap(find.byKey(TouchControlLayer.mousePadWheelUpKey));
        await tester.tap(find.byKey(TouchControlLayer.mousePadWheelDownKey));
        await tester.pump(const Duration(milliseconds: 30));
        wheels = controller.log.where((e) => e.kind == 'wheel').toList();
        expect(wheels.map((w) => w.detail['dy']), [120, -120]);
      },
    );
  });

  group('System Password / Windows Security PIN Autofill Pill & Models', () {
    test('HostSessionStatusDto parses authPromptKind and credentialPromptActive', () {
      final credDto = HostSessionStatusDto.fromJson({
        'screenLocked': false,
        'credentialPromptActive': true,
        'authPromptKind': 'credential_ui',
      });
      expect(credDto.screenLocked, isFalse);
      expect(credDto.credentialPromptActive, isTrue);
      expect(credDto.authPromptKind, 'credential_ui');
      expect(credDto.hasAuthPrompt, isTrue);
    });

    test('PeerWindowsCredential resolves PIN for CredentialUI and Password for LockScreen', () {
      const cred = PeerWindowsCredential(
        password: 'WinPassword!1',
        pin: '246810',
        autoUnlockOnLockScreen: true,
      );
      expect(cred.resolveSecret(preferPin: true), '246810');
      expect(cred.resolveSecret(preferPin: false), 'WinPassword!1');
      final roundTrip = PeerWindowsCredential.fromJson(cred.toJson());
      expect(roundTrip.password, 'WinPassword!1');
      expect(roundTrip.pin, '246810');
      expect(roundTrip.autoUnlockOnLockScreen, isTrue);
    });

    testWidgets(
      'SessionView displays autofill pill on Windows Security PIN prompt and fills WITHOUT VK_SPACE',
      (tester) async {
        tester.view.physicalSize = const Size(800, 450);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        final storage = _InMemorySecureStorage();
        await storage.savePeerWindowsCredential(
          '200866630',
          const PeerWindowsCredential(password: 'Pass123', pin: '654321'),
        );

        final controller = _Next26RecordingController(
          initialHostStatus: const HostSessionStatusDto(
            streamWidth: 1600,
            streamHeight: 900,
            credentialPromptActive: true,
            authPromptKind: 'credential_ui',
          ),
        );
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
                body: SessionView(
                  controller: controller,
                  signals: signals,
                  settings: const OsmiumSettings(),
                  secureStorage: storage,
                  targetDeviceId: '200866630',
                  targetDeviceName: 'ALFRED-MECHREVO',
                  panelOpen: false,
                  keyboardMode: KeyboardOverlayMode.none,
                  onOpenPanel: () {},
                  onClosePanel: () {},
                  onToggleControlMode: () {},
                  onKeyboardModeChanged: (_) {},
                  onSettingsChanged: (_) {},
                  onDisconnect: () {},
                  onRetry: () {},
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 60));

        final pill = find.byKey(SessionView.authPromptPillKey);
        expect(pill, findsOneWidget);
        expect(find.textContaining('一键填 PIN'), findsOneWidget);

        // Tap the pill -> MUST send PIN without waking with VK_SPACE!
        await tester.tap(find.textContaining('一键填 PIN'));
        await tester.pump(const Duration(milliseconds: 50));

        final creds = controller.log.where((e) => e.kind == 'cred').toList();
        expect(creds.length, 1);
        expect(creds.first.detail['secret'], '654321');
        expect(creds.first.detail['wakeLockScreen'], isFalse);

        final keys = controller.log.where((e) => e.kind == 'key').toList();
        expect(
          keys.any((k) => k.detail['vk'] == WinKeys.space.vk),
          isFalse,
          reason: 'Must NEVER inject VK_SPACE into CredentialUIBroker PIN box!',
        );

        // Drain the hint toast auto-dismiss timer before teardown.
        await tester.pump(const Duration(seconds: 4));
      },
    );

    testWidgets(
      'SessionView fallback detects CredentialUIBroker.exe even on older hosts without authPromptKind',
      (tester) async {
        tester.view.physicalSize = const Size(800, 450);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        final controller = _Next26RecordingController(
          initialHostStatus: const HostSessionStatusDto(
            streamWidth: 1600,
            streamHeight: 900,
          ),
        );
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
                body: SessionView(
                  controller: controller,
                  signals: signals,
                  settings: const OsmiumSettings(),
                  panelOpen: false,
                  keyboardMode: KeyboardOverlayMode.none,
                  onOpenPanel: () {},
                  onClosePanel: () {},
                  onToggleControlMode: () {},
                  onKeyboardModeChanged: (_) {},
                  onSettingsChanged: (_) {},
                  onDisconnect: () {},
                  onRetry: () {},
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        expect(find.byKey(SessionView.authPromptPillKey), findsNothing);

        // Foreground app switches to CredentialUIBroker.exe -> pill pops up!
        controller.setMockAppContext(
          const HostAppContext(exe: 'CredentialUIBroker.exe'),
        );
        await tester.pump();
        expect(find.byKey(SessionView.authPromptPillKey), findsOneWidget);
      },
    );

    test('OsmiumSettings persists showPrecisionMousePad & mousePadAlign round-trip', () {
      final defaults = OsmiumSettings.fromJson(const {});
      expect(defaults.showPrecisionMousePad, isTrue);
      expect(defaults.mousePadAlignX, closeTo(-0.92, 0.001));
      expect(defaults.mousePadAlignY, closeTo(0.72, 0.001));

      final custom = defaults.copyWith(
        showPrecisionMousePad: false,
        mousePadAlignX: 0.45,
        mousePadAlignY: -0.35,
      );
      final rt = OsmiumSettings.fromJson(custom.toJson());
      expect(rt.showPrecisionMousePad, isFalse);
      expect(rt.mousePadAlignX, closeTo(0.45, 0.001));
      expect(rt.mousePadAlignY, closeTo(-0.35, 0.001));
    });

    testWidgets(
      'Manual 切桌面 override stays active across smartFullscreenEngaged oscillations for same desktop exe',
      (tester) async {
        tester.view.physicalSize = const Size(800, 450);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        final controller = _Next26RecordingController(
          initialHostStatus: const HostSessionStatusDto(
            streamWidth: 1600,
            streamHeight: 900,
            smartFullscreenEngaged: true,
          ),
        );
        controller.setMockAppContext(
          const HostAppContext(exe: 'Antigravity.exe'),
        );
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
                body: TouchControlLayer(
                  controller: controller,
                  signals: signals,
                  videoReveal: const AlwaysStoppedAnimation<double>(1.0),
                  controlMode: ControlMode.directTouch,
                  autoGameRelative: true,
                  sensitivity: 1.0,
                  magnifierEnabled: true,
                  enableHaptics: false,
                  onUserInteraction: () {},
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        expect(find.text('切桌面'), findsOneWidget);

        // User taps 切桌面
        await tester.tap(find.text('切桌面'));
        await tester.pump();
        expect(find.text('恢复视角'), findsOneWidget);

        // Host oscillates smartFullscreenEngaged false -> true while still in Antigravity.exe
        controller.setMockHostStatus(
          const HostSessionStatusDto(
            streamWidth: 1600,
            streamHeight: 900,
            smartFullscreenEngaged: false,
          ),
        );
        await tester.pump();
        controller.setMockHostStatus(
          const HostSessionStatusDto(
            streamWidth: 1600,
            streamHeight: 900,
            smartFullscreenEngaged: true,
          ),
        );
        await tester.pump();

        // Must STILL stay in desktop mode (恢复视角 shown, NOT re-hijacked!)
        expect(find.text('恢复视角'), findsOneWidget);

        // Switching to a real 3D game exe re-enables automatic 3D view!
        controller.setMockHostStatus(
          const HostSessionStatusDto(
            streamWidth: 1600,
            streamHeight: 900,
            smartFullscreenEngaged: false,
          ),
        );
        controller.setMockAppContext(
          const HostAppContext(exe: 'GenshinImpact.exe'),
        );
        await tester.pump();
        controller.setMockHostStatus(
          const HostSessionStatusDto(
            streamWidth: 1600,
            streamHeight: 900,
            smartFullscreenEngaged: true,
          ),
        );
        await tester.pump();
        expect(find.text('切桌面'), findsOneWidget);
      },
    );
  });
}
