import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_miuix/miuix.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:osmium_mobile/core/models/host_status.dart';
import 'package:osmium_mobile/core/models/osmium_settings.dart';
import 'package:osmium_mobile/core/models/session_scenarios.dart';
import 'package:osmium_mobile/core/theme/osmium_theme.dart';
import 'package:osmium_mobile/services/engine/osmium_engine.dart';
import 'package:osmium_mobile/services/engine/platform_bridge.dart';
import 'package:osmium_mobile/services/session/community_relay_connection.dart';
import 'package:osmium_mobile/services/session/remote_session_controller.dart';
import 'package:osmium_mobile/services/signaling/signaling_client.dart';
import 'package:osmium_mobile/ui/session/widgets/session_signals.dart';
import 'package:osmium_mobile/ui/session/widgets/session_view.dart';
import 'package:osmium_mobile/ui/session/widgets/virtual_keyboard_overlay.dart';

class _Next214MockController extends RemoteSessionController {
  _Next214MockController({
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

  final HostSessionStatusDto _mockStatus;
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

class _FakeRelaySignaling extends SignalingClient {
  final StreamController<RelayFallbackEvent> fallbackCtrl =
      StreamController<RelayFallbackEvent>.broadcast();
  final StreamController<RelayQueueStatus> queueCtrl =
      StreamController<RelayQueueStatus>.broadcast();
  final List<String> sentStatuses = [];
  final List<String> sentFallbacks = [];

  @override
  SignalingConnectionState get state => SignalingConnectionState.connected;

  @override
  Stream<RelayFallbackEvent> get relayFallbackStream => fallbackCtrl.stream;

  @override
  Stream<RelayQueueStatus> get relayQueueStream => queueCtrl.stream;

  @override
  RelayFallbackEvent latestRelayRoute(RelayFallbackEvent fallback) => fallback;

  @override
  bool sendRelayRouteStatus(RelayFallbackEvent route, String status) {
    sentStatuses.add('${route.routeId}:$status');
    return true;
  }

  @override
  bool sendRelayFallback({
    required String sessionId,
    String channel = 'video',
  }) {
    sentFallbacks.add('$sessionId:$channel');
    return true;
  }

  void disposeFake() {
    unawaited(fallbackCtrl.close());
    unawaited(queueCtrl.close());
  }
}

Future<void> _pumpSessionView(
  WidgetTester tester, {
  required _Next214MockController controller,
  required SessionSignals signals,
  required ValueNotifier<KeyboardOverlayMode> kbMode,
}) async {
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
}

void main() {
  group('next-2.14 Touch Mode IME strictly tap-inside-input-only', () {
    testWidgets(
      'Permanently blinking bottom input NEVER pops IME when tapping or dragging elsewhere, and dismisses when tapping outside',
      (tester) async {
        tester.view.physicalSize = const Size(800, 450);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        final controller = _Next214MockController(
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

        await _pumpSessionView(
          tester,
          controller: controller,
          signals: signals,
          kbMode: kbMode,
        );

        // App (e.g. Antigravity / Codex / WeChat) keeps bottom input box focused & blinking
        // WITHOUT the user tapping it. Keyboard MUST NOT auto-pop.
        const bottomCaret = Rect.fromLTWH(0.32, 0.84, 0.002, 0.035);
        controller.setMockAppContext(
          const HostAppContext(exe: 'antigravity.exe', caretActive: true),
        );
        controller.setMockTextFocus(
          const HostTextFocus(active: true, serial: 1, caret: bottomCaret),
        );
        await tester.pump(const Duration(milliseconds: 350));
        expect(
          kbMode.value,
          KeyboardOverlayMode.none,
          reason: 'Background blinking caret without a user tap must never open IME',
        );

        // User taps at the TOP of the screen (y = 70/450 = 0.155).
        // Even if an older host bumps serial while bottom caret keeps blinking,
        // IME MUST stay closed!
        await tester.tapAt(const Offset(400, 70));
        await tester.pump(const Duration(milliseconds: 40));
        controller.setMockTextFocus(
          const HostTextFocus(active: true, serial: 2, caret: bottomCaret),
        );
        controller.setMockAppContext(
          const HostAppContext(
            exe: 'antigravity.exe',
            title: 'chat',
            caretActive: true,
          ),
        );
        await tester.pump(const Duration(milliseconds: 350));
        expect(
          kbMode.value,
          KeyboardOverlayMode.none,
          reason: 'Tapping top of screen while bottom input blinks must NEVER open IME',
        );

        // User scrolls / drags in the middle of the screen -> MUST stay closed.
        await tester.dragFrom(const Offset(400, 220), const Offset(0, -100));
        await tester.pump(const Duration(milliseconds: 350));
        expect(
          kbMode.value,
          KeyboardOverlayMode.none,
          reason: 'Scrolling/dragging while bottom input blinks must NEVER open IME',
        );

        // User ACTIVELY taps inside the bottom input box (x=520/800=0.65, y=382/450=0.849) ->
        // Keyboard MUST open!
        await tester.tapAt(const Offset(520, 382));
        await tester.pump(const Duration(milliseconds: 40));
        controller.setMockTextFocus(
          const HostTextFocus(active: true, serial: 3, caret: bottomCaret),
        );
        await tester.pump(const Duration(milliseconds: 40));
        expect(
          kbMode.value,
          KeyboardOverlayMode.systemIme,
          reason: 'Actively tapping inside the bottom input box must open IME',
        );

        // User taps at the TOP of the screen while keyboard is open AND the remote app
        // stubbornly keeps the bottom caret blinking (active: true, caret: bottomCaret).
        // Keyboard MUST dismiss!
        await tester.tapAt(const Offset(360, 75));
        await tester.pump(const Duration(milliseconds: 40));
        controller.setMockTextFocus(
          const HostTextFocus(active: true, serial: 4, caret: bottomCaret),
        );
        await tester.pump(const Duration(milliseconds: 300));
        expect(
          kbMode.value,
          KeyboardOverlayMode.none,
          reason: 'Tapping outside a persistently blinking bottom input must dismiss IME',
        );

        // User taps AGAIN at the top of the screen -> Keyboard MUST stay closed!
        await tester.tapAt(const Offset(240, 100));
        await tester.pump(const Duration(milliseconds: 40));
        controller.setMockTextFocus(
          const HostTextFocus(active: true, serial: 5, caret: bottomCaret),
        );
        await tester.pump(const Duration(milliseconds: 300));
        expect(
          kbMode.value,
          KeyboardOverlayMode.none,
          reason: 'Subsequent taps at the top of screen must NOT re-open IME',
        );

        // User actively taps back inside the bottom input box -> Keyboard opens again!
        await tester.tapAt(const Offset(480, 385));
        await tester.pump(const Duration(milliseconds: 300));
        expect(
          kbMode.value,
          KeyboardOverlayMode.systemIme,
          reason: 'Re-tapping inside the bottom input box must open IME again',
        );

        await tester.pump(const Duration(milliseconds: 450));
      },
    );

    testWidgets(
      'Bounded input field rect rejects same-row taps in left sidebar and accepts taps inside the box',
      (tester) async {
        tester.view.physicalSize = const Size(800, 450);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        final controller = _Next214MockController(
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

        await _pumpSessionView(
          tester,
          controller: controller,
          signals: signals,
          kbMode: kbMode,
        );

        const fieldBox = Rect.fromLTWH(0.30, 0.78, 0.55, 0.12);
        controller.setMockTextFocus(
          const HostTextFocus(active: true, serial: 1, caret: fieldBox),
        );
        await tester.pump(const Duration(milliseconds: 50));

        // Tap left sidebar at the exact same vertical height (x=64/800=0.08, y=370/450=0.822)
        await tester.tapAt(const Offset(64, 370));
        await tester.pump(const Duration(milliseconds: 320));
        expect(
          kbMode.value,
          KeyboardOverlayMode.none,
          reason: 'Tapping sidebar outside horizontal field bounds must not open IME',
        );

        // Tap directly inside the input box (x=480/800=0.60, y=370/450=0.822)
        await tester.tapAt(const Offset(480, 370));
        await tester.pump(const Duration(milliseconds: 320));
        expect(
          kbMode.value,
          KeyboardOverlayMode.systemIme,
          reason: 'Tapping inside bounded input box must open IME',
        );

        await tester.pump(const Duration(milliseconds: 450));
      },
    );
  });

  group('next-2.14 Non-Tailscale disconnect & relay recovery resilience', () {
    test('Transient network disconnects are auto-reconnectable while deliberate disconnects are terminal', () {
      expect(
        RemoteSessionController.isTransientMidSessionDisconnectReason(
          'Connection timed out',
        ),
        isTrue,
      );
      expect(
        RemoteSessionController.isTransientMidSessionDisconnectReason(
          'Transport closed',
        ),
        isTrue,
      );
      expect(
        RemoteSessionController.isTransientMidSessionDisconnectReason(
          'Client connection timed out',
        ),
        isTrue,
      );
      expect(
        RemoteSessionController.isTransientMidSessionDisconnectReason(
          '连接已断开',
        ),
        isTrue,
      );

      // Deliberate host/user/takeover/auth endings must NEVER trigger auto-reconnect:
      expect(
        RemoteSessionController.isTransientMidSessionDisconnectReason(
          'Host stopped session',
        ),
        isFalse,
      );
      expect(
        RemoteSessionController.isTransientMidSessionDisconnectReason(
          'Host disconnected',
        ),
        isFalse,
      );
      expect(
        RemoteSessionController.isTransientMidSessionDisconnectReason(
          'Host user exited remote control',
        ),
        isFalse,
      );
      expect(
        RemoteSessionController.isTransientMidSessionDisconnectReason(
          '已被您的另一台设备接管',
        ),
        isFalse,
      );
      expect(
        RemoteSessionController.isTransientMidSessionDisconnectReason(
          '用户主动断开',
        ),
        isFalse,
      );
      expect(
        RemoteSessionController.isTransientMidSessionDisconnectReason(
          '访问码校验失败',
        ),
        isFalse,
      );
    });

    test('CommunityRelayConnection enters recovery instead of permanently closing on mid-session unavailable', () async {
      final sig = _FakeRelaySignaling();
      addTearDown(sig.disposeFake);

      var openCount = 0;
      var closeCount = 0;
      final conn = CommunityRelayConnection(
        sig,
        (route, cancelled, lost) async {
          openCount++;
          return true;
        },
        () {
          closeCount++;
        },
      );
      addTearDown(conn.close);

      const route1 = RelayFallbackEvent(
        routeId: 'route-1',
        sessionId: 'SID123',
        channel: 'video',
        relayToken: 'tok-1',
        relayPath: 'wss://relay1.example.com:2445/relay',
      );
      final started = await conn.start(route1);
      expect(started, isTrue);
      expect(openCount, 1);

      // Simulate server announcing node unavailable mid-session while connected:
      // Must enter recovery & request replacement instead of permanently closing!
      sig.fallbackCtrl.add(
        const RelayFallbackEvent(
          routeId: '',
          unavailable: true,
          sessionId: 'SID123',
          channel: 'video',
          relayToken: '',
          relayPath: '',
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(sig.sentStatuses, contains('route-1:failed'));
      expect(sig.sentFallbacks, contains('SID123:video'));

      // Replacement route arrives -> seamlessly switches to route-2!
      const route2 = RelayFallbackEvent(
        routeId: 'route-2',
        sessionId: 'SID123',
        channel: 'video',
        relayToken: 'tok-2',
        relayPath: 'wss://relay2.example.com:2445/relay',
      );
      sig.fallbackCtrl.add(route2);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(openCount, 2);
      expect(sig.sentStatuses, contains('route-2:ready'));
      expect(closeCount, greaterThanOrEqualTo(2));
    });
  });
}
