import 'package:flutter/material.dart';
import 'package:flutter_miuix/miuix.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:osmium_mobile/core/models/host_status.dart';
import 'package:osmium_mobile/core/models/osmium_settings.dart';
import 'package:osmium_mobile/core/models/session_scenarios.dart';
import 'package:osmium_mobile/core/theme/osmium_theme.dart';
import 'package:osmium_mobile/services/engine/osmium_engine.dart';
import 'package:osmium_mobile/services/engine/platform_bridge.dart';
import 'package:osmium_mobile/services/session/remote_session_controller.dart';
import 'package:osmium_mobile/services/signaling/signaling_client.dart';
import 'package:osmium_mobile/ui/session/widgets/floating_session_bubble.dart';
import 'package:osmium_mobile/ui/session/widgets/session_signals.dart';
import 'package:osmium_mobile/ui/session/widgets/touch_control_layer.dart';

class _GameTouchEvent {
  const _GameTouchEvent(this.kind, {this.nx, this.ny, this.button, this.isDown, this.dx, this.dy, this.holdMs});
  final String kind;
  final double? nx;
  final double? ny;
  final int? button;
  final bool? isDown;
  final int? dx;
  final int? dy;
  final int? holdMs;

  @override
  String toString() =>
      '_GameTouchEvent($kind, nx=$nx, ny=$ny, btn=$button, down=$isDown, dx=$dx, dy=$dy, holdMs=$holdMs)';
}

class _GameTouchController extends RemoteSessionController {
  _GameTouchController({
    HostAppContext initialAppContext = HostAppContext.empty,
  }) : _fakeAppContext = initialAppContext,
       super(
         engine: OsmiumEngine(),
         platformBridge: PlatformBridge(),
         signaling: SignalingClient(),
         initialSettings: const OsmiumSettings(),
       );

  final List<_GameTouchEvent> events = <_GameTouchEvent>[];
  HostAppContext _fakeAppContext;

  @override
  HostSessionStatusDto get hostStatus => const HostSessionStatusDto(
    streamWidth: 1920,
    streamHeight: 1080,
    touchInput: true,
    virtualMouseHardware: true,
  );

  @override
  HostAppContext get appContext => _fakeAppContext;

  void setFakeAppContext(HostAppContext next) {
    _fakeAppContext = next;
    notifyListeners();
  }

  @override
  void sendAbsoluteMouse(double normX, double normY) {
    events.add(_GameTouchEvent('abs', nx: normX, ny: normY));
  }

  @override
  void sendAbsoluteMouseReliable(double normX, double normY) {
    events.add(_GameTouchEvent('abs_reliable', nx: normX, ny: normY));
  }

  @override
  void sendMouseButton(int button, bool isDown) {
    events.add(_GameTouchEvent('btn', button: button, isDown: isDown));
  }

  @override
  void sendMouseClick(
    int button, {
    Duration holdDuration = const Duration(milliseconds: 56),
  }) {
    events.add(
      _GameTouchEvent('click', button: button, holdMs: holdDuration.inMilliseconds),
    );
  }

  @override
  void sendMouseWheel({int dx = 0, int dy = 0}) {
    events.add(_GameTouchEvent('wheel', dx: dx, dy: dy));
  }

  @override
  void sendTouch(List<TouchContact> contacts) {
    events.add(const _GameTouchEvent('pt_touch'));
  }
}

Future<({
  _GameTouchController controller,
  SessionSignals signals,
})> _mountGameTouchLayer(
  WidgetTester tester, {
  HostAppContext appContext = HostAppContext.empty,
  ControlMode controlMode = ControlMode.directTouch,
  bool nativeWindowsTouch = false,
  bool directTouchDragMode = false,
  bool autoGameDirectTouch = true,
  bool gameOverlayEnabled = false,
}) async {
  tester.view.physicalSize = const Size(800, 450);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(() {
    tester.view.resetPhysicalSize();
    tester.view.resetDevicePixelRatio();
  });

  final controller = _GameTouchController(initialAppContext: appContext);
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
              controlMode: controlMode,
              nativeWindowsTouch: nativeWindowsTouch,
              directTouchDragMode: directTouchDragMode,
              autoGameDirectTouch: autoGameDirectTouch,
              gameOverlayEnabled: gameOverlayEnabled,
              sensitivity: 1.0,
              magnifierEnabled: true,
              pinchZoomEnabled: true,
              enableHaptics: false,
              onUserInteraction: () {},
              showBottomDock: false,
              showPrecisionMousePad: true,
            ),
          ),
        ),
      ),
    ),
  );
  await tester.pump();
  return (controller: controller, signals: signals);
}

void main() {
  const starRailCtx = HostAppContext(
    exe: 'StarRail.exe',
    title: '崩坏：星穹铁道',
    category: 'gaming',
  );
  const chromeCtx = HostAppContext(
    exe: 'chrome.exe',
    title: 'Google Chrome',
    category: 'browser',
  );

  group('next-2.12 Smart Game-Aware Direct Touch (StarRail / Unity / Auto-Chess)', () {
    testWidgets(
      'In a PC game (StarRail.exe), 1-finger slide auto-engages instant Hardware Mouse Left-Button Drag even when legacy nativeWindowsTouch=true',
      (tester) async {
        final env = await _mountGameTouchLayer(
          tester,
          appContext: starRailCtx,
          nativeWindowsTouch: true,
          directTouchDragMode: false,
          autoGameDirectTouch: true,
        );

        final state = tester.state<TouchControlLayerState>(
          find.byType(TouchControlLayer),
        );
        expect(state.debugEffectiveDirectDragMode, isTrue);
        expect(state.debugEffectiveNativeWindowsTouch, isFalse);

        // Drag a character card from bench (220, 380) onto battlefield slot (420, 210)
        final g = await tester.startGesture(const Offset(220, 380));
        await tester.pump(const Duration(milliseconds: 24));
        await g.moveTo(const Offset(300, 300));
        await tester.pump(const Duration(milliseconds: 16));
        await g.moveTo(const Offset(420, 210));
        await tester.pump(const Duration(milliseconds: 16));
        await g.up();
        await tester.pump(const Duration(milliseconds: 60));

        final events = env.controller.events;
        expect(
          events.where((e) => e.kind == 'pt_touch'),
          isEmpty,
          reason: 'PC games must bypass Windows PT_TOUCH (which hides cursor & breaks Unity drag/hover)',
        );
        expect(
          events.where((e) => e.kind == 'wheel'),
          isEmpty,
          reason: '1-finger slide in a PC game must drag with Left Button, NOT scroll mouse wheel',
        );

        final buttons = events.where((e) => e.kind == 'btn').toList();
        expect(buttons.length, 2);
        expect(buttons[0].button, 1);
        expect(buttons[0].isDown, isTrue);
        expect(buttons[1].button, 1);
        expect(buttons[1].isDown, isFalse);

        // First touchdown move and final drop move MUST both use reliable KCP path!
        expect(events.first.kind, 'abs_reliable');
        expect(events.first.nx, closeTo(220.0 / 800.0, 1e-3));
        expect(events.first.ny, closeTo(380.0 / 450.0, 1e-3));

        final upIdx = events.lastIndexWhere((e) => e.kind == 'btn' && e.isDown == false);
        expect(upIdx, greaterThan(0));
        expect(events[upIdx - 1].kind, 'abs_reliable');
        expect(events[upIdx - 1].nx, closeTo(420.0 / 800.0, 1e-3));
        expect(events[upIdx - 1].ny, closeTo(210.0 / 450.0, 1e-3));
      },
    );

    testWidgets(
      'In a PC game, ultra-fast 8ms tap waits >=24ms hover before firing a 56ms Left Click (reliable Unity 30fps registration)',
      (tester) async {
        final env = await _mountGameTouchLayer(tester, appContext: starRailCtx);

        final g = await tester.startGesture(const Offset(520, 180));
        await tester.pump(const Duration(milliseconds: 8));
        await g.up();

        // Immediately on lift (<24ms hover), click is deferred briefly so game gets >=1 hover frame
        await tester.pump(const Duration(milliseconds: 4));
        expect(env.controller.events.where((e) => e.kind == 'abs_reliable'), isNotEmpty);

        await tester.pump(const Duration(milliseconds: 40));
        final clicks = env.controller.events.where((e) => e.kind == 'click').toList();
        expect(clicks.length, 1);
        expect(clicks.first.button, 1);
        expect(clicks.first.holdMs, 56);
      },
    );

    testWidgets(
      'In a PC game, 2-finger slide still scrolls smoothly with ZERO Left-Button drag',
      (tester) async {
        final env = await _mountGameTouchLayer(tester, appContext: starRailCtx);

        final f1 = await tester.startGesture(const Offset(360, 320));
        final f2 = await tester.startGesture(const Offset(440, 320));
        await tester.pump(const Duration(milliseconds: 16));
        for (int i = 1; i <= 5; i++) {
          await f1.moveTo(Offset(360, 320 - i * 18.0));
          await f2.moveTo(Offset(440, 320 - i * 18.0));
          await tester.pump(const Duration(milliseconds: 16));
        }
        await f1.up();
        await f2.up();
        await tester.pump(const Duration(milliseconds: 60));

        expect(env.controller.events.where((e) => e.kind == 'btn'), isEmpty);
        final wheels = env.controller.events.where((e) => e.kind == 'wheel').toList();
        expect(wheels, isNotEmpty);
        expect(wheels.every((w) => (w.dy ?? 0) < 0), isTrue);
      },
    );

    testWidgets(
      'Switching foreground from StarRail.exe back to Chrome auto-restores 1-finger natural wheel scrolling with ZERO LeftDown',
      (tester) async {
        final env = await _mountGameTouchLayer(tester, appContext: starRailCtx);
        final state = tester.state<TouchControlLayerState>(
          find.byType(TouchControlLayer),
        );
        expect(state.debugEffectiveDirectDragMode, isTrue);

        // User Alt-Tabs to Chrome
        env.controller.setFakeAppContext(chromeCtx);
        await tester.pump();
        expect(state.debugEffectiveDirectDragMode, isFalse);
        env.controller.events.clear();

        final g = await tester.startGesture(const Offset(400, 320));
        await tester.pump(const Duration(milliseconds: 16));
        for (int i = 1; i <= 6; i++) {
          await g.moveTo(Offset(400, 320 - i * 20.0));
          await tester.pump(const Duration(milliseconds: 16));
        }
        await g.up();
        await tester.pump(const Duration(milliseconds: 60));

        expect(env.controller.events.where((e) => e.kind == 'btn'), isEmpty);
        expect(env.controller.events.where((e) => e.kind == 'wheel'), isNotEmpty);
      },
    );
  });

  group('next-2.12 Settings v3 migration, Precision Mouse collision guard & Bubble toggle', () {
    test('Schema v2->v3 migrates legacy nativeWindowsTouch=true to false once while preserving v3 opt-in', () {
      final legacyV2 = OsmiumSettings.fromJson({
        'settingsSchemaVersion': 2,
        'nativeWindowsTouch': true,
      });
      expect(legacyV2.settingsSchemaVersion, greaterThanOrEqualTo(3));
      expect(legacyV2.nativeWindowsTouch, isFalse);
      expect(legacyV2.autoGameDirectTouch, isTrue);

      final explicitV3On = OsmiumSettings.fromJson({
        'settingsSchemaVersion': 3,
        'nativeWindowsTouch': true,
        'autoGameDirectTouch': false,
      });
      expect(explicitV3On.settingsSchemaVersion, greaterThanOrEqualTo(3));
      expect(explicitV3On.nativeWindowsTouch, isTrue);
      expect(explicitV3On.autoGameDirectTouch, isFalse);
    });

    testWidgets(
      'precisionMouse hides right-edge Middle+Scroll pill when GameOverlayLayer is active and sends reliable drop position on Left button release',
      (tester) async {
        final env = await _mountGameTouchLayer(
          tester,
          controlMode: ControlMode.precisionMouse,
          gameOverlayEnabled: true,
        );

        // Left/Right bottom buttons remain accessible; right-edge Middle+Scroll hidden to avoid fire/aim overlap
        expect(find.byKey(TouchControlLayer.mousePadLeftKey), findsOneWidget);
        expect(find.byKey(TouchControlLayer.mousePadRightKey), findsOneWidget);
        expect(find.byKey(TouchControlLayer.mousePadMiddleKey), findsNothing);
        expect(find.byKey(TouchControlLayer.mousePadScrollStripKey), findsNothing);

        // Multi-touch press Left button -> release -> verify reliable move precedes BOTH down and up
        final leftCenter = tester.getCenter(find.byKey(TouchControlLayer.mousePadLeftKey));
        final press = await tester.startGesture(leftCenter);
        await tester.pump(const Duration(milliseconds: 60));
        await press.up();
        await tester.pump(const Duration(milliseconds: 60));

        final relMoves = env.controller.events.where((e) => e.kind == 'abs_reliable').toList();
        final buttons = env.controller.events.where((e) => e.kind == 'btn').toList();
        expect(relMoves.length, greaterThanOrEqualTo(2));
        expect(buttons.length, 2);
        expect(buttons[0].isDown, isTrue);
        expect(buttons[1].isDown, isFalse);
      },
    );

    testWidgets(
      'FloatingSessionBubble gaming scenario exposes 1-tap 单指拖拽/单指滚轮 toggle without force-enabling FPS virtual keys',
      (tester) async {
        tester.view.physicalSize = const Size(900, 500);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        final controller = _GameTouchController(initialAppContext: starRailCtx);
        final signals = SessionSignals(controller);
        final keyboardBar = ValueNotifier<double>(0);
        OsmiumSettings currentSettings = const OsmiumSettings(
          autoGameDirectTouch: true,
          gameOverlayEnabled: false,
        );
        addTearDown(() {
          keyboardBar.dispose();
          signals.dispose();
          controller.dispose();
        });

        late StateSetter outerSetState;
        await tester.pumpWidget(
          MaterialApp(
            home: StatefulBuilder(
              builder: (context, setState) {
                outerSetState = setState;
                return Scaffold(
                  body: FloatingSessionBubble(
                    visible: true,
                    controller: controller,
                    signals: signals,
                    settings: currentSettings,
                    keyboardBar: keyboardBar,
                    panelOpen: false,
                    filePanelOpen: false,
                    activeTransferCount: 0,
                    onOpenPanel: () {},
                    onClosePanel: () {},
                    onOpenFileTransfer: () {},
                    onCloseFileTransfer: () {},
                    onToggleControlMode: () {},
                    onOpenKeyboard: (_) {},
                    onSettingsChanged: (next) {
                      outerSetState(() => currentSettings = next);
                    },
                  ),
                );
              },
            ),
          ),
        );
        await tester.pump();

        // Tap the floating 游戏 orb to open the gaming scenario panel
        await tester.tap(find.text('游戏'));
        await tester.pumpAndSettle();

        expect(find.text('单指拖拽'), findsOneWidget);
        expect(currentSettings.gameOverlayEnabled, isFalse);

        // Tap 单指拖拽 -> switches to 单指滚轮 (autoGameDirectTouch = false)
        await tester.tap(find.text('单指拖拽'));
        await tester.pumpAndSettle();
        expect(currentSettings.autoGameDirectTouch, isFalse);
        expect(find.text('单指滚轮'), findsOneWidget);

        // Tapping the 游戏 scenario chip must NOT force-enable FPS WASD overlay
        await tester.tap(find.text('游戏').last);
        await tester.pumpAndSettle();
        expect(currentSettings.gameOverlayEnabled, isFalse);

        // Drain the 2s hint-toast timer created by showHintToast() cleanly before teardown
        await tester.pump(const Duration(seconds: 3));
      },
    );
  });
}
