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

sealed class RecordedInput {
  const RecordedInput();
}

class AbsMoveEvent extends RecordedInput {
  const AbsMoveEvent(this.nx, this.ny);
  final double nx;
  final double ny;
  @override
  String toString() => 'AbsMove(${nx.toStringAsFixed(3)}, ${ny.toStringAsFixed(3)})';
}

class RelMoveEvent extends RecordedInput {
  const RelMoveEvent(this.dx, this.dy);
  final double dx;
  final double dy;
  @override
  String toString() => 'RelMove(${dx.toStringAsFixed(2)}, ${dy.toStringAsFixed(2)})';
}

class ButtonEvent extends RecordedInput {
  const ButtonEvent(this.button, this.isDown);
  final int button;
  final bool isDown;
  @override
  String toString() => 'Button($button, ${isDown ? "DOWN" : "UP"})';
}

class ClickEvent extends RecordedInput {
  const ClickEvent(this.button, this.holdDuration);
  final int button;
  final Duration holdDuration;
  @override
  String toString() => 'Click($button, ${holdDuration.inMilliseconds}ms)';
}

class WheelEvent extends RecordedInput {
  const WheelEvent(this.dx, this.dy);
  final int dx;
  final int dy;
  @override
  String toString() => 'Wheel(dx=$dx, dy=$dy)';
}

class TouchFrameEvent extends RecordedInput {
  const TouchFrameEvent(this.contacts);
  final List<TouchContact> contacts;
  @override
  String toString() =>
      'Touch([${contacts.map((c) => '${c.id}:${c.phase.name}@(${c.x.toStringAsFixed(2)},${c.y.toStringAsFixed(2)})').join(',')}])';
}

class RecordingSessionController extends RemoteSessionController {
  RecordingSessionController({
    HostSessionStatusDto? initialHostStatus,
  }) : _fakeHostStatus = initialHostStatus ??
            const HostSessionStatusDto(
              streamWidth: 1920,
              streamHeight: 1080,
              touchInput: true,
            ),
       super(
         engine: OsmiumEngine(),
         platformBridge: PlatformBridge(),
         signaling: SignalingClient(),
         initialSettings: const OsmiumSettings(),
       );

  final List<RecordedInput> log = <RecordedInput>[];
  HostSessionStatusDto _fakeHostStatus;

  @override
  HostSessionStatusDto get hostStatus => _fakeHostStatus;

  void setFakeHostStatus(HostSessionStatusDto next) {
    _fakeHostStatus = next;
    notifyListeners();
  }

  @override
  void sendAbsoluteMouse(double nx, double ny) {
    log.add(AbsMoveEvent(nx, ny));
  }

  @override
  void sendRelativeMouse(double dx, double dy) {
    log.add(RelMoveEvent(dx, dy));
  }

  @override
  void sendMouseButton(int button, bool isDown) {
    log.add(ButtonEvent(button, isDown));
  }

  @override
  void sendMouseClick(
    int button, {
    Duration holdDuration = const Duration(milliseconds: 48),
  }) {
    log.add(ClickEvent(button, holdDuration));
  }

  @override
  void sendMouseWheel({int dx = 0, int dy = 0}) {
    log.add(WheelEvent(dx, dy));
  }

  @override
  void sendTouch(List<TouchContact> contacts) {
    log.add(TouchFrameEvent(List<TouchContact>.from(contacts)));
  }
}

Future<({
  RecordingSessionController controller,
  SessionSignals signals,
})> _mountTouchLayer(
  WidgetTester tester, {
  ControlMode controlMode = ControlMode.directTouch,
  bool nativeWindowsTouch = false,
  bool directTouchDragMode = false,
  bool autoGameRelative = true,
  bool pinchZoomEnabled = true,
  HostSessionStatusDto? hostStatus,
}) async {
  tester.view.physicalSize = const Size(800, 450);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(() {
    tester.view.resetPhysicalSize();
    tester.view.resetDevicePixelRatio();
  });

  final controller = RecordingSessionController(initialHostStatus: hostStatus);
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
              autoGameRelative: autoGameRelative,
              sensitivity: 1.0,
              magnifierEnabled: true,
              pinchZoomEnabled: pinchZoomEnabled,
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
  return (controller: controller, signals: signals);
}

void main() {
  group('directTouch (default natural scroll + game-compatible clicks)', () {
    testWidgets('1-finger vertical swipe UP scrolls naturally with ZERO left-button press',
        (tester) async {
      final env = await _mountTouchLayer(tester);
      final gesture = await tester.startGesture(const Offset(400, 320));
      await tester.pump(const Duration(milliseconds: 16));
      for (int i = 1; i <= 10; i++) {
        await gesture.moveTo(Offset(400, 320 - i * 16.0));
        await tester.pump(const Duration(milliseconds: 16));
      }
      await gesture.up();
      await tester.pump(const Duration(milliseconds: 100));

      final buttons = env.controller.log.whereType<ButtonEvent>().toList();
      final clicks = env.controller.log.whereType<ClickEvent>().toList();
      final wheels = env.controller.log.whereType<WheelEvent>().toList();
      final absMoves = env.controller.log.whereType<AbsMoveEvent>().toList();

      expect(buttons, isEmpty, reason: 'Vertical swipe must NEVER hold Left Mouse Button!');
      expect(clicks, isEmpty, reason: 'Vertical swipe must NEVER fire a click on release!');
      expect(absMoves, isNotEmpty, reason: 'Must focus cursor at swipe origin before scrolling');
      expect(wheels.length, greaterThanOrEqualTo(5), reason: '160px swipe must emit smooth wheel steps');
      expect(wheels.every((w) => w.dy < 0 && w.dx == 0), isTrue,
          reason: 'Swiping UP must send negative dy (scroll down / natural touch) with zero horizontal jitter');
    });

    testWidgets('1-finger vertical swipe DOWN scrolls UP naturally with ZERO left-button press',
        (tester) async {
      final env = await _mountTouchLayer(tester);
      final gesture = await tester.startGesture(const Offset(400, 100));
      await tester.pump(const Duration(milliseconds: 16));
      for (int i = 1; i <= 8; i++) {
        await gesture.moveTo(Offset(402, 100 + i * 20.0)); // slight 2px horizontal thumb drift
        await tester.pump(const Duration(milliseconds: 16));
      }
      await gesture.up();
      await tester.pump(const Duration(milliseconds: 100));

      final buttons = env.controller.log.whereType<ButtonEvent>().toList();
      final wheels = env.controller.log.whereType<WheelEvent>().toList();

      expect(buttons, isEmpty);
      expect(wheels.length, greaterThanOrEqualTo(5));
      expect(wheels.every((w) => w.dy > 0 && w.dx == 0), isTrue,
          reason: 'Vertical axis lock must suppress minor horizontal thumb drift');
    });

    testWidgets('1-finger horizontal swipe LEFT emits positive HWHEEL (natural scroll right)',
        (tester) async {
      final env = await _mountTouchLayer(tester);
      final gesture = await tester.startGesture(const Offset(500, 225));
      await tester.pump(const Duration(milliseconds: 16));
      for (int i = 1; i <= 6; i++) {
        await gesture.moveTo(Offset(500 - i * 24.0, 225));
        await tester.pump(const Duration(milliseconds: 16));
      }
      await gesture.up();
      await tester.pump(const Duration(milliseconds: 80));

      final buttons = env.controller.log.whereType<ButtonEvent>().toList();
      final wheels = env.controller.log.whereType<WheelEvent>().toList();

      expect(buttons, isEmpty);
      expect(wheels, isNotEmpty);
      expect(wheels.every((w) => w.dx > 0 && w.dy == 0), isTrue);
    });

    testWidgets('short 12px vertical flick emits 1 responsive wheel notch and NO click/hold',
        (tester) async {
      final env = await _mountTouchLayer(tester);
      final gesture = await tester.startGesture(const Offset(400, 250));
      await tester.pump(const Duration(milliseconds: 16));
      await gesture.moveTo(const Offset(400, 238)); // 12px > 8px slop, < 16px step
      await tester.pump(const Duration(milliseconds: 16));
      await gesture.up();
      await tester.pump(const Duration(milliseconds: 80));

      expect(env.controller.log.whereType<ButtonEvent>(), isEmpty);
      expect(env.controller.log.whereType<ClickEvent>(), isEmpty);
      final wheels = env.controller.log.whereType<WheelEvent>().toList();
      expect(wheels.length, 1);
      expect(wheels.first.dy, -120);
    });

    testWidgets('slow 200ms tap does NOT press left-button prematurely and clicks cleanly on lift',
        (tester) async {
      final env = await _mountTouchLayer(tester);
      final gesture = await tester.startGesture(const Offset(200, 150));
      await tester.pump(const Duration(milliseconds: 200));

      // At 200ms (was broken at 70ms/135ms in next-2.1!), NO left-button hold may have fired!
      expect(env.controller.log.whereType<ButtonEvent>(), isEmpty,
          reason: 'Must NOT send premature LeftDown at 200ms!');

      await gesture.up();
      await tester.pump(const Duration(milliseconds: 60));

      final clicks = env.controller.log.whereType<ClickEvent>().toList();
      expect(clicks.length, 1);
      expect(clicks.first.button, 1);
      expect(env.controller.log.whereType<ButtonEvent>(), isEmpty);
    });

    testWidgets('brief 200ms pause then vertical swipe scrolls cleanly without holding left button',
        (tester) async {
      final env = await _mountTouchLayer(tester);
      final gesture = await tester.startGesture(const Offset(400, 300));
      await tester.pump(const Duration(milliseconds: 200));
      expect(env.controller.log.whereType<ButtonEvent>(), isEmpty);

      for (int i = 1; i <= 6; i++) {
        await gesture.moveTo(Offset(400, 300 - i * 20.0));
        await tester.pump(const Duration(milliseconds: 16));
      }
      await gesture.up();
      await tester.pump(const Duration(milliseconds: 60));

      expect(env.controller.log.whereType<ButtonEvent>(), isEmpty);
      expect(env.controller.log.whereType<WheelEvent>(), isNotEmpty);
    });

    testWidgets('quick double-tap lands both clicks on the exact same host pixel',
        (tester) async {
      final env = await _mountTouchLayer(tester);

      final g1 = await tester.startGesture(const Offset(300, 200));
      await tester.pump(const Duration(milliseconds: 30));
      await g1.up();
      await tester.pump(const Duration(milliseconds: 80));

      // Tap #2 6px away (within 14px double-tap slop)
      final g2 = await tester.startGesture(const Offset(306, 202));
      await tester.pump(const Duration(milliseconds: 30));
      await g2.up();
      await tester.pump(const Duration(milliseconds: 80));

      final clicks = env.controller.log.whereType<ClickEvent>().toList();
      final moves = env.controller.log.whereType<AbsMoveEvent>().toList();
      expect(clicks.length, 2);
      expect(clicks.every((c) => c.button == 1), isTrue);
      // Last move before Tap #2 click must equal Tap #1's normalized coord (300/800, 200/450)
      expect(moves.last.nx, closeTo(300.0 / 800.0, 1e-4));
      expect(moves.last.ny, closeTo(200.0 / 450.0, 1e-4));
    });

    testWidgets('long-press (360ms) + release fires Right Click (button=3)',
        (tester) async {
      final env = await _mountTouchLayer(tester);
      final gesture = await tester.startGesture(const Offset(400, 225));
      await tester.pump(const Duration(milliseconds: 360));
      // Armed, not dragging yet -> NO LeftDown sent!
      expect(env.controller.log.whereType<ButtonEvent>(), isEmpty);

      await gesture.up();
      await tester.pump(const Duration(milliseconds: 60));

      final clicks = env.controller.log.whereType<ClickEvent>().toList();
      expect(clicks.length, 1);
      expect(clicks.first.button, 3, reason: 'Long-press release must right-click');
    });

    testWidgets('long-press (360ms) + slide performs Left-Button Drag and releases cleanly',
        (tester) async {
      final env = await _mountTouchLayer(tester);
      final gesture = await tester.startGesture(const Offset(200, 200));
      await tester.pump(const Duration(milliseconds: 360));
      await gesture.moveTo(const Offset(260, 220));
      await tester.pump(const Duration(milliseconds: 20));
      await gesture.moveTo(const Offset(340, 240));
      await tester.pump(const Duration(milliseconds: 20));
      await gesture.up();
      await tester.pump(const Duration(milliseconds: 60));

      final buttons = env.controller.log.whereType<ButtonEvent>().toList();
      final wheels = env.controller.log.whereType<WheelEvent>().toList();
      expect(wheels, isEmpty, reason: 'Hold-to-drag must NOT emit wheel events');
      expect(buttons.length, 2);
      expect(buttons[0].button, 1);
      expect(buttons[0].isDown, isTrue);
      expect(buttons[1].button, 1);
      expect(buttons[1].isDown, isFalse);
    });

    testWidgets('optional directTouchDragMode=true enables instant 1-finger slide drag',
        (tester) async {
      final env = await _mountTouchLayer(tester, directTouchDragMode: true);
      final gesture = await tester.startGesture(const Offset(200, 200));
      await tester.pump(const Duration(milliseconds: 16));
      await gesture.moveTo(const Offset(260, 200));
      await tester.pump(const Duration(milliseconds: 16));
      await gesture.up();
      await tester.pump(const Duration(milliseconds: 60));

      final buttons = env.controller.log.whereType<ButtonEvent>().toList();
      expect(buttons.length, 2);
      expect(buttons[0].isDown, isTrue);
      expect(buttons[1].isDown, isFalse);
      expect(env.controller.log.whereType<WheelEvent>(), isEmpty);
    });

    testWidgets('2-finger tap right-clicks and 2-finger pinch + zoomed 1-finger pan works',
        (tester) async {
      final env = await _mountTouchLayer(tester);

      // 2-finger tap -> Right Click
      final f1 = await tester.startGesture(const Offset(360, 225));
      final f2 = await tester.startGesture(const Offset(440, 225));
      await tester.pump(const Duration(milliseconds: 40));
      await f1.up();
      await f2.up();
      await tester.pump(const Duration(milliseconds: 80));

      final clicks = env.controller.log.whereType<ClickEvent>().toList();
      expect(clicks.length, 1);
      expect(clicks.first.button, 3);
      env.controller.log.clear();

      // Pinch zoom to >1.5x
      final p1 = await tester.startGesture(const Offset(350, 225));
      final p2 = await tester.startGesture(const Offset(450, 225));
      await tester.pump(const Duration(milliseconds: 20));
      await p1.moveTo(const Offset(250, 225));
      await p2.moveTo(const Offset(550, 225));
      await tester.pump(const Duration(milliseconds: 20));
      await p1.moveTo(const Offset(200, 225));
      await p2.moveTo(const Offset(600, 225));
      await tester.pump(const Duration(milliseconds: 20));
      await p1.up();
      await p2.up();
      await tester.pump(const Duration(milliseconds: 60));

      final state = tester.state<TouchControlLayerState>(
        find.byType(TouchControlLayer),
      );
      expect(state.debugZoom, greaterThan(1.3));
      env.controller.log.clear();

      // Zoomed 1-finger quick slide pans locally with ZERO host wheel/button events
      final pan = await tester.startGesture(const Offset(400, 225));
      await tester.pump(const Duration(milliseconds: 16));
      await pan.moveTo(const Offset(340, 185));
      await tester.pump(const Duration(milliseconds: 16));
      await pan.up();
      await tester.pump(const Duration(milliseconds: 40));

      expect(env.controller.log.whereType<ButtonEvent>(), isEmpty);
      expect(env.controller.log.whereType<WheelEvent>(), isEmpty);
      expect(state.debugPan, isNot(Offset.zero));
    });

    testWidgets('nativeWindowsTouch=true forwards PT_TOUCH down -> move -> up cleanly',
        (tester) async {
      final env = await _mountTouchLayer(tester, nativeWindowsTouch: true);
      final g = await tester.startGesture(const Offset(400, 300));
      await tester.pump(const Duration(milliseconds: 16));
      await g.moveTo(const Offset(400, 200));
      await tester.pump(const Duration(milliseconds: 16));
      await g.up();
      await tester.pump(const Duration(milliseconds: 60));

      final frames = env.controller.log.whereType<TouchFrameEvent>().toList();
      expect(frames.length, greaterThanOrEqualTo(3));
      expect(frames.first.contacts.first.phase, TouchPhase.down);
      expect(frames.any((f) => f.contacts.first.phase == TouchPhase.move), isTrue);
      expect(frames.last.contacts.first.phase, TouchPhase.up);
      expect(env.controller.log.whereType<ButtonEvent>(), isEmpty);
    });
  });

  group('precisionMouse (trackpad mode regression prevention)', () {
    testWidgets('tap followed immediately by nearby slide commits tap & moves cursor WITHOUT accidental drag',
        (tester) async {
      final env = await _mountTouchLayer(
        tester,
        controlMode: ControlMode.precisionMouse,
      );

      // Tap #1
      final tap1 = await tester.startGesture(const Offset(400, 225));
      await tester.pump(const Duration(milliseconds: 30));
      await tap1.up();
      await tester.pump(const Duration(milliseconds: 50)); // within 185ms pending window!

      // Immediately touch nearby (10px away) and slide to move cursor
      final slide = await tester.startGesture(const Offset(410, 225));
      await tester.pump(const Duration(milliseconds: 16));
      await slide.moveTo(const Offset(500, 225));
      await tester.pump(const Duration(milliseconds: 16));
      await slide.up();
      await tester.pump(const Duration(milliseconds: 220));

      final buttons = env.controller.log.whereType<ButtonEvent>().toList();
      final clicks = env.controller.log.whereType<ClickEvent>().toList();
      final moves = env.controller.log.whereType<AbsMoveEvent>().toList();

      expect(buttons, isEmpty,
          reason: 'Sliding immediately after tapping in trackpad mode must NEVER hold Left Button!');
      expect(clicks.length, 1, reason: 'Pending Tap #1 must still commit cleanly');
      expect(clicks.first.button, 1);
      expect(moves.length, greaterThanOrEqualTo(2));
    });

    testWidgets('tap then hold 160ms then slide activates intentional Tap-then-Hold-Drag',
        (tester) async {
      final env = await _mountTouchLayer(
        tester,
        controlMode: ControlMode.precisionMouse,
      );

      final tap1 = await tester.startGesture(const Offset(400, 225));
      await tester.pump(const Duration(milliseconds: 30));
      await tap1.up();
      await tester.pump(const Duration(milliseconds: 60));

      final drag = await tester.startGesture(const Offset(404, 225));
      await tester.pump(const Duration(milliseconds: 160)); // holds >= 130ms -> arms drag!
      await drag.moveTo(const Offset(480, 240));
      await tester.pump(const Duration(milliseconds: 20));
      await drag.up();
      await tester.pump(const Duration(milliseconds: 60));

      final buttons = env.controller.log.whereType<ButtonEvent>().toList();
      expect(buttons.length, 2);
      expect(buttons[0].isDown, isTrue);
      expect(buttons[1].isDown, isFalse);
    });
  });

  group('gameRelative (3D free-look 360-degree camera & clicks)', () {
    testWidgets('auto-engages on host smartFullscreenEngaged, emits unbounded relative deltas & zero abs moves',
        (tester) async {
      final env = await _mountTouchLayer(
        tester,
        controlMode: ControlMode.directTouch,
        autoGameRelative: true,
        hostStatus: const HostSessionStatusDto(
          streamWidth: 1920,
          streamHeight: 1080,
          smartFullscreenEngaged: true,
          virtualMouseHardware: true,
        ),
      );

      final look = await tester.startGesture(const Offset(400, 225));
      await tester.pump(const Duration(milliseconds: 16));
      for (int i = 1; i <= 10; i++) {
        await look.moveTo(Offset(400 + i * 35.0, 225));
        await tester.pump(const Duration(milliseconds: 16));
      }
      await look.up();
      await tester.pump(const Duration(milliseconds: 60));

      final rels = env.controller.log.whereType<RelMoveEvent>().toList();
      final abs = env.controller.log.whereType<AbsMoveEvent>().toList();
      expect(abs, isEmpty, reason: '3D game look must NEVER emit absolute mouse moves');
      expect(rels.length, greaterThanOrEqualTo(9));
      expect(rels.every((r) => r.dx > 0), isTrue);
    });

    testWidgets('3D tap durations (80ms, 370ms formerly dead-zone, 420ms) NEVER drop taps',
        (tester) async {
      final env = await _mountTouchLayer(
        tester,
        controlMode: ControlMode.gameRelative,
      );

      // 80ms tap -> Left Click
      final t1 = await tester.startGesture(const Offset(400, 225));
      await tester.pump(const Duration(milliseconds: 80));
      await t1.up();
      await tester.pump(const Duration(milliseconds: 40));

      // 370ms tap (formerly silent dead zone 361..379ms!) -> Left Click
      final t2 = await tester.startGesture(const Offset(400, 225));
      await tester.pump(const Duration(milliseconds: 370));
      await t2.up();
      await tester.pump(const Duration(milliseconds: 40));

      // 420ms tap -> Right Click
      final t3 = await tester.startGesture(const Offset(400, 225));
      await tester.pump(const Duration(milliseconds: 420));
      await t3.up();
      await tester.pump(const Duration(milliseconds: 40));

      final clicks = env.controller.log.whereType<ClickEvent>().toList();
      expect(clicks.length, 3, reason: 'Zero dead zone allowed for 3D taps');
      expect(clicks[0].button, 1);
      expect(clicks[1].button, 1);
      expect(clicks[2].button, 3);
    });

    testWidgets('secondary finger tap fires Left Click while primary finger turns 3D camera',
        (tester) async {
      final env = await _mountTouchLayer(
        tester,
        controlMode: ControlMode.gameRelative,
      );

      final aim = await tester.startGesture(const Offset(300, 225));
      await tester.pump(const Duration(milliseconds: 16));
      await aim.moveTo(const Offset(360, 225));
      await tester.pump(const Duration(milliseconds: 16));

      final fire = await tester.startGesture(const Offset(600, 260));
      await tester.pump(const Duration(milliseconds: 40));
      await aim.moveTo(const Offset(420, 225));
      await fire.up();
      await tester.pump(const Duration(milliseconds: 20));
      await aim.up();
      await tester.pump(const Duration(milliseconds: 40));

      expect(env.controller.log.whereType<RelMoveEvent>(), isNotEmpty);
      final clicks = env.controller.log.whereType<ClickEvent>().toList();
      expect(clicks.length, 1);
      expect(clicks.first.button, 1);
    });

    testWidgets('host exiting 3D lock returns smoothly to directTouch natural scroll',
        (tester) async {
      final env = await _mountTouchLayer(
        tester,
        controlMode: ControlMode.directTouch,
        autoGameRelative: true,
        hostStatus: const HostSessionStatusDto(
          streamWidth: 1920,
          streamHeight: 1080,
          smartFullscreenEngaged: true,
        ),
      );

      // Host unlocks cursor (user pressed ALT/ESC in game)
      env.controller.setFakeHostStatus(
        const HostSessionStatusDto(
          streamWidth: 1920,
          streamHeight: 1080,
          smartFullscreenEngaged: false,
        ),
      );
      await tester.pump();
      env.controller.log.clear();

      // Swipe up now -> must scroll naturally, NOT send relative mouse or LeftDown
      final g = await tester.startGesture(const Offset(400, 300));
      await tester.pump(const Duration(milliseconds: 16));
      await g.moveTo(const Offset(400, 180));
      await tester.pump(const Duration(milliseconds: 16));
      await g.up();
      await tester.pump(const Duration(milliseconds: 60));

      expect(env.controller.log.whereType<RelMoveEvent>(), isEmpty);
      expect(env.controller.log.whereType<ButtonEvent>(), isEmpty);
      expect(env.controller.log.whereType<WheelEvent>(), isNotEmpty);
    });
  });

  group('adversarial edge cases & stress tests', () {
    testWidgets('rapid down-up-down scrolling followed by item tap has ZERO stuck buttons',
        (tester) async {
      final env = await _mountTouchLayer(tester);

      // Swipe UP (scroll down)
      var g = await tester.startGesture(const Offset(400, 340));
      for (int i = 1; i <= 5; i++) {
        await g.moveTo(Offset(400, 340 - i * 24.0));
        await tester.pump(const Duration(milliseconds: 12));
      }
      await g.up();
      await tester.pump(const Duration(milliseconds: 20));

      // Swipe DOWN (scroll up)
      g = await tester.startGesture(const Offset(400, 140));
      for (int i = 1; i <= 5; i++) {
        await g.moveTo(Offset(400, 140 + i * 24.0));
        await tester.pump(const Duration(milliseconds: 12));
      }
      await g.up();
      await tester.pump(const Duration(milliseconds: 20));

      // Tap target item cleanly right after scrolling
      g = await tester.startGesture(const Offset(400, 225));
      await tester.pump(const Duration(milliseconds: 30));
      await g.up();
      await tester.pump(const Duration(milliseconds: 60));

      expect(env.controller.log.whereType<ButtonEvent>(), isEmpty,
          reason: 'Zero ButtonEvent holds allowed during rapid scroll + tap');
      final wheels = env.controller.log.whereType<WheelEvent>().toList();
      expect(wheels.any((w) => w.dy < 0), isTrue);
      expect(wheels.any((w) => w.dy > 0), isTrue);
      final clicks = env.controller.log.whereType<ClickEvent>().toList();
      expect(clicks.length, 1);
      expect(clicks.first.button, 1);
    });

    testWidgets('PointerCancel mid-drag ALWAYS releases Left Mouse Button on host',
        (tester) async {
      final env = await _mountTouchLayer(tester);
      final g = await tester.startGesture(const Offset(250, 225));
      await tester.pump(const Duration(milliseconds: 360)); // arm
      await g.moveTo(const Offset(340, 225)); // enter drag -> LeftDown
      await tester.pump(const Duration(milliseconds: 20));
      await g.cancel(); // Android system gesture interrupts mid-drag
      await tester.pump(const Duration(milliseconds: 40));

      final buttons = env.controller.log.whereType<ButtonEvent>().toList();
      expect(buttons.length, 2, reason: 'Cancel mid-drag must pair LeftDown with LeftUp');
      expect(buttons[0].isDown, isTrue);
      expect(buttons[1].isDown, isFalse);
    });

    testWidgets('2-finger vertical & horizontal scroll uses natural direction without stray right-click',
        (tester) async {
      final env = await _mountTouchLayer(tester);

      // 2-finger swipe UP -> negative dy
      var f1 = await tester.startGesture(const Offset(360, 320));
      var f2 = await tester.startGesture(const Offset(440, 320));
      await tester.pump(const Duration(milliseconds: 16));
      for (int i = 1; i <= 6; i++) {
        await f1.moveTo(Offset(360, 320 - i * 18.0));
        await f2.moveTo(Offset(440, 320 - i * 18.0));
        await tester.pump(const Duration(milliseconds: 16));
      }
      await f1.up();
      await f2.up();
      await tester.pump(const Duration(milliseconds: 60));

      expect(env.controller.log.whereType<ClickEvent>(), isEmpty);
      var wheels = env.controller.log.whereType<WheelEvent>().toList();
      expect(wheels, isNotEmpty);
      expect(wheels.every((w) => w.dy < 0), isTrue);
      env.controller.log.clear();

      // 2-finger swipe LEFT -> positive dx (natural scroll right)
      f1 = await tester.startGesture(const Offset(460, 200));
      f2 = await tester.startGesture(const Offset(460, 260));
      await tester.pump(const Duration(milliseconds: 16));
      for (int i = 1; i <= 6; i++) {
        await f1.moveTo(Offset(460 - i * 22.0, 200));
        await f2.moveTo(Offset(460 - i * 22.0, 260));
        await tester.pump(const Duration(milliseconds: 16));
      }
      await f1.up();
      await f2.up();
      await tester.pump(const Duration(milliseconds: 60));

      expect(env.controller.log.whereType<ClickEvent>(), isEmpty);
      wheels = env.controller.log.whereType<WheelEvent>().toList();
      expect(wheels, isNotEmpty);
      expect(wheels.every((w) => w.dx > 0), isTrue);
    });

    testWidgets('3D game micro-aim drag (2.0px) immediately rotates camera without slop stickiness',
        (tester) async {
      final env = await _mountTouchLayer(
        tester,
        controlMode: ControlMode.gameRelative,
      );
      final g = await tester.startGesture(const Offset(300, 220));
      await tester.pump(const Duration(milliseconds: 16));
      await g.moveTo(const Offset(302.0, 220.0));
      await tester.pump(const Duration(milliseconds: 16));
      await g.up();
      await tester.pump(const Duration(milliseconds: 40));

      final moves = env.controller.log.whereType<RelMoveEvent>().toList();
      expect(moves, isNotEmpty,
          reason: '2.0px logical micro-aim must exceed _gameLookSlop=1.2 and emit immediate relative look');
      expect(moves.first.dx, greaterThan(0));
      expect(env.controller.log.whereType<ClickEvent>(), isEmpty);
    });

    test('OsmiumSettings defaults directTouchDragMode=false and preserves JSON round-trip', () {
      final legacy = OsmiumSettings.fromJson({'controlMode': 0, 'nativeWindowsTouch': false});
      expect(legacy.directTouchDragMode, isFalse);
      expect(legacy.nativeWindowsTouch, isFalse);

      final custom = legacy.copyWith(directTouchDragMode: true);
      final roundTrip = OsmiumSettings.fromJson(custom.toJson());
      expect(roundTrip.directTouchDragMode, isTrue);
    });
  });
}
