import 'package:flutter/material.dart';
import 'package:flutter_miuix/miuix.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:osmium_mobile/core/constants/osmium_constants.dart';
import 'package:osmium_mobile/core/layout/device_form_factor.dart';
import 'package:osmium_mobile/core/models/host_status.dart';
import 'package:osmium_mobile/core/models/osmium_settings.dart';
import 'package:osmium_mobile/core/theme/osmium_theme.dart';
import 'package:osmium_mobile/core/utils/platform_info.dart';
import 'package:osmium_mobile/services/engine/osmium_engine.dart';
import 'package:osmium_mobile/services/engine/platform_bridge.dart';
import 'package:osmium_mobile/services/session/remote_session_controller.dart';
import 'package:osmium_mobile/services/signaling/signaling_client.dart';
import 'package:osmium_mobile/ui/session/widgets/control_panel_sheet.dart';
import 'package:osmium_mobile/ui/session/widgets/floating_session_bubble.dart';
import 'package:osmium_mobile/ui/session/widgets/session_signals.dart';
import 'package:osmium_mobile/ui/session/widgets/session_view.dart';
import 'package:osmium_mobile/ui/session/widgets/tablet_session_dock.dart';
import 'package:osmium_mobile/ui/session/widgets/virtual_keyboard_overlay.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _ProbeController extends RemoteSessionController {
  _ProbeController({OsmiumSettings? initialSettings})
    : super(
        engine: OsmiumEngine(),
        platformBridge: PlatformBridge(),
        signaling: SignalingClient(),
        initialSettings: initialSettings ?? const OsmiumSettings(),
      );

  final List<({bool enabled, int? projectionMode})> vddCalls = [];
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
    hasVirtualDisplayDriver: true,
    virtualDisplayActive: true,
    virtualDisplayPrimary: true,
    virtualDisplayProjectionMode: 0,
    touchInput: false,
  );

  @override
  void configureVirtualDisplay({
    required bool enabled,
    int? width,
    int? height,
    int? dpiPercent,
    int? orientation,
    int? projectionMode,
    bool silentToast = false,
  }) {
    vddCalls.add((enabled: enabled, projectionMode: projectionMode));
  }

  @override
  void sendAbsoluteMouse(double normX, double normY) {
    mouseMoves.add(Offset(normX, normY));
  }

  @override
  void sendAbsoluteMouseReliable(double normX, double normY) {
    mouseMoves.add(Offset(normX, normY));
  }

  @override
  void sendMouseClick(
    int button, {
    Duration holdDuration = const Duration(milliseconds: 56),
  }) {
    mouseClicks.add(button);
  }

  @override
  void sendRelativeMouse(double dx, double dy) {}

  @override
  void sendMouseButton(int button, bool isDown) {}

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

Widget _wrap(Widget child, {required Size size, TargetPlatform? platform}) {
  return ProviderScope(
    child: MediaQuery(
      data: MediaQueryData(size: size),
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: ThemeData(platform: platform ?? TargetPlatform.iOS),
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
    PlatformInfo.applyNativeProfile({
      'os': 'iPadOS',
      'idiom': 'tablet',
      'platform': 'ipados',
    });
  });

  group('next-2.22 Virtual Display Projection Modes (Mirror / Extend / Secondary)', () {
    test('packMakePrimaryFlags matches Windows Host OsmiumEngine bit layout', () {
      // Mode 0: VirtualOnly -> primary=1, proj=0 -> 1
      expect(VirtualDisplayProjectionModes.packMakePrimaryFlags(0), 1);
      // Mode 1: Mirror/Clone -> primary=1, proj=1 -> 3
      expect(VirtualDisplayProjectionModes.packMakePrimaryFlags(1), 3);
      // Mode 2: ExtendPrimary -> primary=1, proj=2 -> 5
      expect(VirtualDisplayProjectionModes.packMakePrimaryFlags(2), 5);
      // Mode 3: ExtendedSecondScreen -> primary=0, proj=2 -> 4
      expect(VirtualDisplayProjectionModes.packMakePrimaryFlags(3), 4);
    });

    test('OsmiumSettings & HostSessionStatusDto persist and parse projectionMode & dock placement', () {
      const s = OsmiumSettings(
        virtualDisplayProjectionMode: VirtualDisplayProjectionModes.mirror,
        tabletDockPlacement: TabletDockPlacement.leftSide,
        tabletLeftWingAlignY: 0.42,
        tabletRightWingAlignY: -0.15,
      );
      final restored = OsmiumSettings.fromJson(s.toJson());
      expect(restored.virtualDisplayProjectionMode, 1);
      expect(restored.tabletDockPlacement, TabletDockPlacement.leftSide);
      expect(restored.tabletLeftWingAlignY, closeTo(0.42, 0.001));
      expect(restored.tabletRightWingAlignY, closeTo(-0.15, 0.001));

      final dtoExplicit = HostSessionStatusDto.fromJson({
        'virtualDisplayActive': true,
        'virtualDisplayPrimary': true,
        'virtualDisplayProjectionMode': 2,
      });
      expect(dtoExplicit.virtualDisplayProjectionMode, 2);

      // Legacy host fallback: active + non-primary implies mode 3 (wireless secondary)
      final dtoLegacySecondary = HostSessionStatusDto.fromJson({
        'virtualDisplayActive': true,
        'virtualDisplayPrimary': false,
      });
      expect(dtoLegacySecondary.virtualDisplayProjectionMode, 3);
    });

    testWidgets('ControlPanelSheet exposes 4 projection modes and dispatches exact mode to host', (
      tester,
    ) async {
      const size = Size(1194, 834);
      await tester.binding.setSurfaceSize(size);
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final ctrl = _ProbeController();
      final signals = SessionSignals(ctrl);
      addTearDown(signals.dispose);
      var settings = const OsmiumSettings(enableVirtualDisplay: false);

      await tester.pumpWidget(
        _wrap(
          StatefulBuilder(
            builder: (context, setState) => Stack(
              children: [
                ControlPanelSheet(
                  controller: ctrl,
                  signals: signals,
                  settings: settings,
                  railInset: 0,
                  visible: true,
                  onSettingsChanged: (next) => setState(() => settings = next),
                  onOpenKeyboard: (_) {},
                  onClose: () {},
                  onDisconnect: () {},
                ),
              ],
            ),
          ),
          size: size,
        ),
      );
      await tester.pump(const Duration(milliseconds: 250));

      final segFinder = find.byKey(
        const ValueKey<String>('vddProjectionModeSegmented'),
      );
      await tester.scrollUntilVisible(
        segFinder,
        240,
        scrollable: find.byType(Scrollable).first,
      );
      expect(segFinder, findsOneWidget);

      await tester.tap(find.text('同步镜像'));
      await tester.pump(const Duration(milliseconds: 80));
      expect(settings.enableVirtualDisplay, isTrue);
      expect(settings.virtualDisplayProjectionMode, 1);
      expect(ctrl.vddCalls.last.enabled, isTrue);
      expect(ctrl.vddCalls.last.projectionMode, 1);

      await tester.tap(find.text('无线副屏'));
      await tester.pump(const Duration(milliseconds: 80));
      expect(settings.virtualDisplayProjectionMode, 3);
      expect(ctrl.vddCalls.last.projectionMode, 3);
    });
  });

  group('next-2.22 Ergonomic Handheld iPad Dual-Thumb Side Wings', () {
    testWidgets(
      'iPad defaults to unobstructed top canvas, dual-thumb lower side wings, hides duplicate bubble, and passes top/center hit-tests',
      (tester) async {
        const size = Size(1194, 834);
        await tester.binding.setSurfaceSize(size);
        addTearDown(() => tester.binding.setSurfaceSize(null));

        var settings = const OsmiumSettings(
          controlMode: ControlMode.directTouch,
          osdLevel: OsdLevel.off,
          tabletShortcutBarEnabled: true,
        );
        final ctrl = _ProbeController(initialSettings: settings);
        final signals = SessionSignals(ctrl)
          ..phase.value = SessionPhase.streaming
          ..firstFrame.value = true
          ..video.value = const SessionVideoInfo(
            textureId: 1,
            size: Size(1920, 1080),
          );
        addTearDown(signals.dispose);

        await tester.pumpWidget(
          _wrap(
            StatefulBuilder(
              builder: (context, setState) => SessionView(
                controller: ctrl,
                signals: signals,
                settings: settings,
                panelOpen: false,
                keyboardMode: KeyboardOverlayMode.none,
                onOpenPanel: () {},
                onClosePanel: () {},
                onToggleControlMode: () {},
                onKeyboardModeChanged: (_) {},
                onSettingsChanged: (next) => setState(() => settings = next),
                onDisconnect: () {},
                onRetry: () {},
              ),
            ),
            size: size,
          ),
        );
        await tester.pump(const Duration(milliseconds: 300));

        // 1. Duplicate FloatingSessionBubble is hidden when ergonomic iPad wings are active
        expect(find.byType(FloatingSessionBubble), findsNothing);

        // 2. Right primary thumb capsule sits near right edge in natural lower-middle thumb zone
        final rightCapsule = tester.getRect(
          find.byKey(const ValueKey<String>('tabletSessionDockBar')),
        );
        expect(rightCapsule.right, greaterThan(size.width - 40));
        expect(rightCapsule.top, greaterThan(size.height * 0.25));
        expect(rightCapsule.width, lessThan(70));

        // 3. Left shortcut thumb tab sits near left edge in natural lower-middle thumb zone
        final leftWing = tester.getRect(
          find.byKey(const ValueKey<String>('tabletLeftShortcutWing')),
        );
        expect(leftWing.left, lessThan(40));
        expect(leftWing.top, greaterThan(size.height * 0.25));
        expect(leftWing.width, lessThan(64));

        // 4. Entire TOP bezel & center canvas have ZERO blocking overlay — taps hit PC directly!
        for (final pt in [
          Offset(size.width * 0.50, 22),
          Offset(size.width * 0.25, 22),
          Offset(size.width * 0.75, 22),
          Offset(size.width * 0.50, size.height * 0.50),
          Offset(size.width * 0.18, size.height * 0.34),
        ]) {
          final before = ctrl.mouseClicks.length;
          await tester.tapAt(pt);
          await tester.pump(const Duration(milliseconds: 80));
          expect(
            ctrl.mouseClicks.length,
            greaterThan(before),
            reason: 'Top/center iPad point $pt must be 100% unobstructed',
          );
        }

        // 5. Left thumb tap unfolds categorized shortcut + projection card right beside left thumb
        await tester.tap(
          find.byKey(const ValueKey<String>('tabletLeftShortcutToggleBtn')),
        );
        await tester.pump(const Duration(milliseconds: 120));
        final cardRect = tester.getRect(
          find.byKey(const ValueKey<String>('tabletErgonomicShortcutCard')),
        );
        expect(cardRect.left, lessThan(120));
        expect(cardRect.top, greaterThan(size.height * 0.20));

        // Quick 1-tap projection switch from inside left thumb card -> Extend mode (2)
        await tester.tap(
          find.byKey(const ValueKey<String>('tabletDockProjBtn_2')),
        );
        await tester.pump(const Duration(milliseconds: 80));
        expect(settings.virtualDisplayProjectionMode, 2);
        expect(ctrl.vddCalls.last.projectionMode, 2);

        // 6. Collapse right capsule -> tucks cleanly into flush edge handle
        await tester.tap(
          find.byKey(const ValueKey<String>('tabletShortcutCardCloseBtn')),
        );
        await tester.pump(const Duration(milliseconds: 60));
        await tester.tap(
          find.byKey(const ValueKey<String>('tabletDockCollapseBtn')),
        );
        await tester.pump(const Duration(milliseconds: 120));
        expect(
          find.byKey(const ValueKey<String>('tabletDockExpandPill')),
          findsOneWidget,
        );
      },
    );

    test('macOS desktop resolves dualThumbSides default to topBar (mouse-driven)', () {
      final macLayout = DeviceLayoutResolver.resolve(
        size: const Size(1440, 900),
        displayFeatures: const [],
        isApplePlatform: false,
        isMacDesktop: true,
      );
      expect(
        TabletSessionDock.resolveEffectivePlacement(
          macLayout,
          const OsmiumSettings(),
        ),
        TabletDockPlacement.topBar,
      );
    });
  });
}
