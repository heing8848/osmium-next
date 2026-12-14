import 'dart:ffi' hide Size;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_miuix/miuix.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:osmium_mobile/core/models/host_status.dart';
import 'package:osmium_mobile/core/models/osmium_settings.dart';
import 'package:osmium_mobile/core/theme/osmium_theme.dart';
import 'package:osmium_mobile/services/engine/osmium_engine.dart';
import 'package:osmium_mobile/services/engine/platform_bridge.dart';
import 'package:osmium_mobile/services/session/remote_session_controller.dart';
import 'package:osmium_mobile/services/signaling/signaling_client.dart';
import 'package:osmium_mobile/ui/session/widgets/session_signals.dart';
import 'package:osmium_mobile/ui/session/widgets/touch_control_layer.dart';

class _SpyEngine extends OsmiumEngine {
  final List<String> ops = <String>[];

  @override
  SessionStatsSnapshot getStats(Pointer<Void>? session) =>
      const SessionStatsSnapshot();

  @override
  void sendMouseMove(
    Pointer<Void>? session, {
    required bool absolute,
    required double x,
    required double y,
    bool reliable = false,
  }) {
    ops.add(
      absolute
          ? 'move(${reliable ? "rel" : "abs"},${x.toStringAsFixed(2)},${y.toStringAsFixed(2)})'
          : 'delta(${x.toStringAsFixed(1)},${y.toStringAsFixed(1)})',
    );
  }

  @override
  void sendMouseButton(
    Pointer<Void>? session, {
    required int button,
    required bool isDown,
  }) {
    ops.add('btn($button,${isDown ? "down" : "up"})');
  }
}

class _SpyController extends RemoteSessionController {
  _SpyController(this.spyEngine)
      : super(
          engine: spyEngine,
          platformBridge: PlatformBridge(),
          signaling: SignalingClient(),
          initialSettings: const OsmiumSettings(),
        ) {
    attachTestSessionHandleForTest(
      Pointer<Void>.fromAddress(0x1000),
      startPipelines: false,
    );
  }

  final _SpyEngine spyEngine;

  @override
  HostSessionStatusDto get hostStatus => const HostSessionStatusDto(
        streamWidth: 1920,
        streamHeight: 1080,
        touchInput: true,
      );
}

Future<({
  _SpyEngine engine,
  _SpyController controller,
  SessionSignals signals,
})> _mountLayer(
  WidgetTester tester, {
  ControlMode controlMode = ControlMode.directTouch,
}) async {
  tester.view.physicalSize = const Size(800, 450);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(() {
    tester.view.resetPhysicalSize();
    tester.view.resetDevicePixelRatio();
  });

  final engine = _SpyEngine();
  final controller = _SpyController(engine);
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
              nativeWindowsTouch: false,
              directTouchDragMode: false,
              autoGameRelative: true,
              sensitivity: 1.0,
              magnifierEnabled: true,
              pinchZoomEnabled: true,
              enableHaptics: false,
              onUserInteraction: () {},
              showBottomDock: false,
            ),
          ),
        ),
      ),
    ),
  );
  await tester.pump();
  return (engine: engine, controller: controller, signals: signals);
}

void main() {
  testWidgets(
    'M1: sendMouseClick followed immediately by move flushes LeftUp BEFORE moving cursor (never drags)',
    (tester) async {
      final engine = _SpyEngine();
      final controller = _SpyController(engine);
      addTearDown(controller.dispose);

      // Simulate single click followed 5ms later by cursor move (e.g. precision tap-then-slide
      // or rapid tap A -> touch B).
      controller.sendMouseClick(1);
      controller.sendAbsoluteMouse(0.75, 0.25);

      expect(
        engine.ops,
        equals(<String>[
          'btn(1,down)',
          'btn(1,up)',
          'move(abs,0.75,0.25)',
        ]),
      );

      engine.ops.clear();
      controller.sendMouseClick(1);
      controller.sendAbsoluteMouseReliable(0.30, 0.80);
      expect(
        engine.ops,
        equals(<String>[
          'btn(1,down)',
          'btn(1,up)',
          'move(rel,0.30,0.80)',
        ]),
      );

      engine.ops.clear();
      controller.sendMouseClick(3);
      controller.sendRelativeMouse(12.0, -4.0);
      expect(
        engine.ops,
        equals(<String>[
          'btn(3,down)',
          'btn(3,up)',
          'delta(12.0,-4.0)',
        ]),
      );

      // Drain internal 1200ms diagnostic timer cleanly.
      await tester.pump(const Duration(milliseconds: 1300));
    },
  );

  testWidgets(
    'M3: external physical mouse stationary single click emits clean down+up with zero redundant pre-up move, and releases on lifecycle pause',
    (tester) async {
      final env = await _mountLayer(tester);

      // 1) Stationary physical mouse click (down -> 0.5px jitter -> up)
      final mouse = await tester.createGesture(
        kind: PointerDeviceKind.mouse,
        buttons: kPrimaryMouseButton,
      );
      await mouse.down(const Offset(400, 225));
      await tester.pump(const Duration(milliseconds: 12));
      await mouse.up();
      await tester.pump();

      expect(
        env.engine.ops,
        equals(<String>[
          'move(rel,0.50,0.50)',
          'btn(1,down)',
          'btn(1,up)',
        ]),
      );

      // 2) Physical mouse pressed, then app goes inactive mid-click -> MUST release LMB!
      env.engine.ops.clear();
      await mouse.down(const Offset(200, 150));
      await tester.pump();
      expect(env.engine.ops.contains('btn(1,down)'), isTrue);
      expect(env.engine.ops.contains('btn(1,up)'), isFalse);

      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await tester.pump();
      expect(env.engine.ops.last, equals('btn(1,up)'));

      // Clean up gesture device
      await mouse.up();
      await tester.pump();
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();
    },
  );

  testWidgets(
    'M3b: stylus tap/drag preserves LMB across PointerMove(buttons=0) and releases cleanly on PointerUp',
    (tester) async {
      final env = await _mountLayer(tester);

      final stylus = await tester.createGesture(
        kind: PointerDeviceKind.stylus,
        buttons: 0,
      );
      await stylus.down(const Offset(300, 200));
      await tester.pump();
      await stylus.moveTo(const Offset(340, 210));
      await tester.pump();
      // Should NOT have prematurely released LMB during stylus move!
      expect(env.engine.ops.where((e) => e == 'btn(1,down)').length, 1);
      expect(env.engine.ops.where((e) => e == 'btn(1,up)').length, 0);

      await stylus.up();
      await tester.pump();
      expect(env.engine.ops.last, equals('btn(1,up)'));
    },
  );

  testWidgets(
    'M2: floating mouse dock quick-tap (<24ms) never leaks stuck button on lifecycle pause and rapid double-tap never merges into long-press',
    (tester) async {
      final env = await _mountLayer(tester, controlMode: ControlMode.precisionMouse);
      final leftCenter = tester.getCenter(find.byKey(TouchControlLayer.mousePadLeftKey));

      // M2a: quick-tap (<24ms) followed immediately by lifecycle pause -> MUST still send btn(1,up)!
      final g1 = await tester.startGesture(leftCenter);
      await tester.pump(const Duration(milliseconds: 6));
      await g1.up();
      await tester.pump(const Duration(milliseconds: 2));
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await tester.pump();
      expect(env.engine.ops.where((e) => e == 'btn(1,down)').length, 1);
      expect(env.engine.ops.where((e) => e == 'btn(1,up)').length, 1);

      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();

      // M2b: rapid double-tap (<24ms gap) -> MUST emit [down, up, down, up], NEVER [down, down, up]!
      env.engine.ops.clear();
      final t1 = await tester.startGesture(leftCenter);
      await tester.pump(const Duration(milliseconds: 6));
      await t1.up();
      await tester.pump(const Duration(milliseconds: 4));

      final t2 = await tester.startGesture(leftCenter);
      await tester.pump(const Duration(milliseconds: 30));
      await t2.up();
      await tester.pump(const Duration(milliseconds: 40));

      final btnOps = env.engine.ops.where((e) => e.startsWith('btn(')).toList();
      expect(
        btnOps,
        equals(<String>['btn(1,down)', 'btn(1,up)', 'btn(1,down)', 'btn(1,up)']),
      );
    },
  );
}
