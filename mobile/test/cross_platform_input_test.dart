import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_miuix/miuix.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:osmium_mobile/core/models/osmium_settings.dart';
import 'package:osmium_mobile/core/theme/osmium_theme.dart';
import 'package:osmium_mobile/core/utils/platform_info.dart';
import 'package:osmium_mobile/services/engine/osmium_engine.dart';
import 'package:osmium_mobile/services/engine/platform_bridge.dart';
import 'package:osmium_mobile/services/session/remote_session_controller.dart';
import 'package:osmium_mobile/services/signaling/signaling_client.dart';
import 'package:osmium_mobile/ui/session/widgets/session_signals.dart';
import 'package:osmium_mobile/ui/session/widgets/touch_control_layer.dart';

class _RecordingSessionController extends RemoteSessionController {
  _RecordingSessionController()
    : super(
        engine: OsmiumEngine(),
        platformBridge: PlatformBridge(),
        signaling: SignalingClient(),
        initialSettings: const OsmiumSettings(),
      );

  final List<(double, double, bool)> absMoves = [];
  final List<(int, bool)> buttons = [];
  final List<(int, int)> wheels = [];

  @override
  void sendAbsoluteMouse(double nx, double ny) {
    absMoves.add((nx, ny, false));
  }

  @override
  void sendAbsoluteMouseReliable(double nx, double ny) {
    absMoves.add((nx, ny, true));
  }

  @override
  void sendMouseButton(int button, bool isDown) {
    buttons.add((button, isDown));
  }

  @override
  void sendMouseWheel({int dx = 0, int dy = 0}) {
    wheels.add((dx, dy));
  }
}

void main() {
  test('PlatformInfo maps physical keyboard keys to Windows VK & scan codes', () {
    const keyW = KeyDownEvent(
      physicalKey: PhysicalKeyboardKey.keyW,
      logicalKey: LogicalKeyboardKey.keyW,
      timeStamp: Duration.zero,
    );
    const keyCtrl = KeyDownEvent(
      physicalKey: PhysicalKeyboardKey.controlLeft,
      logicalKey: LogicalKeyboardKey.controlLeft,
      timeStamp: Duration.zero,
    );
    const keyDel = KeyDownEvent(
      physicalKey: PhysicalKeyboardKey.delete,
      logicalKey: LogicalKeyboardKey.delete,
      timeStamp: Duration.zero,
    );

    final wSpec = PlatformInfo.mapHardwareKey(keyW);
    final ctrlSpec = PlatformInfo.mapHardwareKey(keyCtrl);
    final delSpec = PlatformInfo.mapHardwareKey(keyDel);

    expect(wSpec?.vk, 0x57);
    expect(wSpec?.scan, 0x11);
    expect(wSpec?.isExtended, false);
    expect(ctrlSpec?.vk, 0xA2);
    expect(delSpec?.vk, 0x2E);
    expect(delSpec?.isExtended, true);
    expect(PlatformInfo.osDisplayName, isNotEmpty);
    expect(PlatformInfo.defaultDeviceName, isNotEmpty);
  });

  testWidgets(
    'TouchControlLayer forwards desktop mouse hover, right-click, drag, and wheel',
    (tester) async {
      final controller = _RecordingSessionController();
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
                  videoReveal: const AlwaysStoppedAnimation(1.0),
                  controlMode: ControlMode.directTouch,
                  sensitivity: 1.0,
                  magnifierEnabled: false,
                  enableHaptics: false,
                  onUserInteraction: () {},
                ),
              ),
            ),
          ),
        ),
      );

      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: const Offset(200, 150));
      await tester.pump();
      await mouse.moveTo(const Offset(400, 225));
      await tester.pump();

      expect(controller.absMoves, isNotEmpty);
      expect(controller.absMoves.last.$1, closeTo(0.5, 0.02));
      expect(controller.absMoves.last.$2, closeTo(0.5, 0.02));

      // Right-click down & up maps to Osmium protocol button 3 (HostInputInjector: 1=L, 2=M, 3=R).
      final rightMouse = await tester.createGesture(
        kind: PointerDeviceKind.mouse,
        buttons: kSecondaryMouseButton,
      );
      await rightMouse.down(const Offset(400, 225));
      await tester.pump();
      await rightMouse.up();
      await tester.pump();

      expect(controller.buttons, contains((3, true)));
      expect(controller.buttons, contains((3, false)));

      // Middle-click down & up maps to Osmium protocol button 2.
      final middleMouse = await tester.createGesture(
        kind: PointerDeviceKind.mouse,
        buttons: kMiddleMouseButton,
      );
      await middleMouse.down(const Offset(400, 225));
      await tester.pump();
      await middleMouse.up();
      await tester.pump();

      expect(controller.buttons, contains((2, true)));
      expect(controller.buttons, contains((2, false)));

      // Mouse scroll wheel / trackpad two-finger scroll.
      final center = const Offset(400, 225);
      tester.binding.handlePointerEvent(
        PointerScrollEvent(
          position: center,
          scrollDelta: const Offset(0, 40),
        ),
      );
      await tester.pump();

      expect(controller.wheels, isNotEmpty);
      expect(controller.wheels.last.$2, lessThan(0));
    },
  );
}
