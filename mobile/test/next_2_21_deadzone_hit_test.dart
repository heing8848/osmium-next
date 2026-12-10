import 'package:flutter/material.dart';
import 'package:flutter_miuix/miuix.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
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
import 'package:osmium_mobile/ui/session/widgets/session_signals.dart';
import 'package:osmium_mobile/ui/session/widgets/session_view.dart';
import 'package:osmium_mobile/ui/session/widgets/virtual_keyboard_overlay.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _HitProbeController extends RemoteSessionController {
  _HitProbeController({OsmiumSettings? initialSettings})
    : super(
        engine: OsmiumEngine(),
        platformBridge: PlatformBridge(),
        signaling: SignalingClient(),
        initialSettings: initialSettings ?? const OsmiumSettings(),
      );

  final List<Offset> mouseMoves = [];
  final List<int> mouseClicks = [];

  @override
  SessionPhase get phase => SessionPhase.streaming;

  @override
  bool get hasReceivedFirstFrame => true;

  @override
  HostSessionStatusDto get hostStatus => const HostSessionStatusDto(
    streamWidth: 1920,
    streamHeight: 1080,
    touchInput: false,
  );

  @override
  void sendAbsoluteMouse(double normX, double normY) {
    mouseMoves.add(Offset(normX, normY));
  }

  @override
  void sendAbsoluteMouseReliable(double normX, double normY) {
    mouseMoves.add(Offset(normX, normY));
  }

  @override
  void sendRelativeMouse(double dx, double dy) {}

  @override
  void sendMouseButton(int button, bool isDown) {}

  @override
  void sendMouseClick(
    int button, {
    Duration holdDuration = const Duration(milliseconds: 56),
  }) {
    mouseClicks.add(button);
  }

  @override
  void sendMouseWheel({int dx = 0, int dy = 0}) {}

  @override
  void sendKey(WinKeySpec key, bool isDown) {}

  @override
  void tapKey(WinKeySpec key) {}

  @override
  void sendCombo(List<WinKeySpec> keys) {}

  @override
  void sendSystemAction(int action) {}
}

Widget _wrapSession(Widget child, {required Size size}) {
  return ProviderScope(
    child: MediaQuery(
      data: MediaQueryData(size: size),
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        home: MiuixTheme(
          data: MiuixThemeData(
            colors: OsmiumTheme.darkColors(),
            textStyles: OsmiumTheme.textStyles(),
            brightness: Brightness.dark,
          ),
          child: Material(type: MaterialType.transparency, child: child),
        ),
      ),
    ),
  );
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  testWidgets(
    'SessionView has ZERO invisible dead zones across full grid (including left menu & active toast area)',
    (tester) async {
      const size = Size(844, 390);
      await tester.binding.setSurfaceSize(size);
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final settings = const OsmiumSettings(
        controlMode: ControlMode.directTouch,
        osdLevel: OsdLevel.off,
        toolbarLayoutStyle: ToolbarLayoutStyle.floatingBubble,
        floatingBubbleAlignX: 0.96,
        floatingBubbleAlignY: 0.92,
      );
      final ctrl = _HitProbeController(initialSettings: settings);
      final signals = SessionSignals(ctrl)
        ..phase.value = SessionPhase.streaming
        ..firstFrame.value = true
        ..video.value = const SessionVideoInfo(
          textureId: 1,
          size: Size(1920, 1080),
        )
        ..hostStatus.value = const HostSessionStatusDto(
          streamWidth: 1920,
          streamHeight: 1080,
          touchInput: false,
        );
      // Actively show a status toast at top-center — must NEVER eat touches!
      ctrl.showHintToast('正在测试状态浮窗穿透');

      await tester.pumpWidget(
        _wrapSession(
          SessionView(
            controller: ctrl,
            signals: signals,
            settings: settings,
            onSettingsChanged: (_) {},
            onToggleControlMode: () {},
            keyboardMode: KeyboardOverlayMode.none,
            onKeyboardModeChanged: (_) {},
            panelOpen: false,
            onOpenPanel: () {},
            onClosePanel: () {},
            onDisconnect: () {},
            onRetry: () {},
          ),
          size: size,
        ),
      );
      await tester.pump(const Duration(milliseconds: 300));

      // Sweep grid including the exact Genshin left-sidebar zone (x=3%..26%, y=29%..38%)
      // and top-center toast zone (x=50%, y=18%).
      final probePoints = <Offset>[
        // Left menu column (exact Genshin 聖遺物/命之座/天賦/資料 region)
        Offset(size.width * 0.08, size.height * 0.22),
        Offset(size.width * 0.12, size.height * 0.28),
        Offset(size.width * 0.10, size.height * 0.34),
        Offset(size.width * 0.20, size.height * 0.34),
        Offset(size.width * 0.12, size.height * 0.40),
        // Top-center where _ToastHost is visibly rendered
        Offset(size.width * 0.50, 62),
        // Full viewport sweep (avoiding only the visible bottom-right floating orb at ~0.96, 0.92)
        for (final fx in [0.15, 0.32, 0.50, 0.68, 0.84])
          for (final fy in [0.15, 0.35, 0.55, 0.75, 0.88])
            if (!(fx > 0.80 && fy > 0.80))
              Offset(size.width * fx, size.height * fy),
      ];

      for (final pt in probePoints) {
        final beforeMoves = ctrl.mouseMoves.length;
        final beforeClicks = ctrl.mouseClicks.length;
        await tester.tapAt(pt);
        await tester.pump(const Duration(milliseconds: 80));
        expect(
          ctrl.mouseMoves.length,
          greaterThan(beforeMoves),
          reason: 'Expected mouse move at $pt (no invisible dead zone)',
        );
        expect(
          ctrl.mouseClicks.length,
          greaterThan(beforeClicks),
          reason: 'Expected left click at $pt (no invisible dead zone)',
        );
      }

      signals.dispose();
    },
  );

  testWidgets(
    'VirtualKeyboardOverlay dismissal ignores pointers immediately during exit animation',
    (tester) async {
      const size = Size(844, 390);
      await tester.binding.setSurfaceSize(size);
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final settings = const OsmiumSettings(
        controlMode: ControlMode.directTouch,
        osdLevel: OsdLevel.off,
        toolbarLayoutStyle: ToolbarLayoutStyle.floatingBubble,
        floatingBubbleAlignX: 0.96,
        floatingBubbleAlignY: -0.92,
      );
      final ctrl = _HitProbeController(initialSettings: settings);
      final signals = SessionSignals(ctrl)
        ..phase.value = SessionPhase.streaming
        ..firstFrame.value = true
        ..video.value = const SessionVideoInfo(
          textureId: 1,
          size: Size(1920, 1080),
        );

      var kbMode = KeyboardOverlayMode.pcFull;
      late StateSetter outerSetState;

      await tester.pumpWidget(
        _wrapSession(
          StatefulBuilder(
            builder: (context, setState) {
              outerSetState = setState;
              return SessionView(
                controller: ctrl,
                signals: signals,
                settings: settings,
                onSettingsChanged: (_) {},
                onToggleControlMode: () {},
                keyboardMode: kbMode,
                onKeyboardModeChanged: (m) => setState(() => kbMode = m),
                panelOpen: false,
                onOpenPanel: () {},
                onClosePanel: () {},
                onDisconnect: () {},
                onRetry: () {},
              );
            },
          ),
          size: size,
        ),
      );
      await tester.pump(const Duration(milliseconds: 300));

      // Dismiss keyboard and tap bottom region MID-ANIMATION (40ms into 180ms slide-out)
      outerSetState(() => kbMode = KeyboardOverlayMode.none);
      await tester.pump(const Duration(milliseconds: 40));

      final beforeClicks = ctrl.mouseClicks.length;
      await tester.tapAt(Offset(size.width * 0.50, size.height * 0.85));
      await tester.pump(const Duration(milliseconds: 80));
      expect(
        ctrl.mouseClicks.length,
        greaterThan(beforeClicks),
        reason: 'Closing keyboard animation must NOT swallow taps in the bottom area',
      );

      signals.dispose();
    },
  );

  test('HostSessionStatusDto parses blockedOverlayProcess and blockedOverlaySeq', () {
    final dto = HostSessionStatusDto.fromJson({
      'activeDisplayIndex': 0,
      'blockedOverlayProcess': 'TextInputHost.exe',
      'blockedOverlaySeq': 3,
    });
    expect(dto.blockedOverlayProcess, 'TextInputHost.exe');
    expect(dto.blockedOverlaySeq, 3);
  });
}
