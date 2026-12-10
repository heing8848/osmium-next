import 'dart:ui' show DisplayFeature, DisplayFeatureState, DisplayFeatureType, PointerDeviceKind;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_miuix/miuix.dart';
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
import 'package:osmium_mobile/ui/session/widgets/session_signals.dart';
import 'package:osmium_mobile/ui/session/widgets/session_view.dart';
import 'package:osmium_mobile/ui/session/widgets/touch_control_layer.dart';
import 'package:osmium_mobile/ui/session/widgets/virtual_keyboard_overlay.dart';

class _FormFactorMockController extends RemoteSessionController {
  _FormFactorMockController({OsmiumSettings? initialSettings})
      : super(
          engine: OsmiumEngine(),
          platformBridge: PlatformBridge(),
          signaling: SignalingClient(),
          initialSettings: initialSettings ?? const OsmiumSettings(),
        );

  final List<Map<String, Object?>> events = [];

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
    events.add({'kind': 'abs', 'x': normX, 'y': normY});
  }

  @override
  void sendAbsoluteMouseReliable(double normX, double normY) {
    events.add({'kind': 'abs_rel', 'x': normX, 'y': normY});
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
    Duration holdDuration = const Duration(milliseconds: 56),
  }) {
    events.add({'kind': 'click', 'button': button});
  }

  @override
  void sendMouseWheel({int dx = 0, int dy = 0}) {
    events.add({'kind': 'wheel', 'dx': dx, 'dy': dy});
  }

  @override
  void sendKey(WinKeySpec key, bool isDown) {
    events.add({'kind': 'key', 'vk': key.vk, 'isDown': isDown});
  }

  @override
  void tapKey(WinKeySpec key) {
    events.add({'kind': 'tapKey', 'vk': key.vk});
  }

  @override
  void sendCombo(List<WinKeySpec> keys) {
    events.add({'kind': 'combo', 'vks': keys.map((k) => k.vk).toList()});
  }

  @override
  void sendSystemAction(int action) {
    events.add({'kind': 'sys', 'action': action});
  }
}

Widget _wrapSession({
  required Size size,
  required List<DisplayFeature> displayFeatures,
  required _FormFactorMockController controller,
  required SessionSignals signals,
  required OsmiumSettings settings,
  ValueChanged<OsmiumSettings>? onSettingsChanged,
}) {
  return MediaQuery(
    data: MediaQueryData(
      size: size,
      displayFeatures: displayFeatures,
    ),
    child: Directionality(
      textDirection: TextDirection.ltr,
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        home: MiuixTheme(
          data: MiuixThemeData(
            colors: OsmiumTheme.darkColors(),
            textStyles: OsmiumTheme.textStyles(),
            brightness: Brightness.dark,
          ),
          child: Scaffold(
            backgroundColor: Colors.black,
            body: SessionView(
              controller: controller,
              signals: signals,
              settings: settings,
              panelOpen: false,
              keyboardMode: KeyboardOverlayMode.none,
              onOpenPanel: () {},
              onClosePanel: () {},
              onToggleControlMode: () {},
              onKeyboardModeChanged: (_) {},
              onSettingsChanged: onSettingsChanged ?? (_) {},
              onDisconnect: () {},
              onRetry: () {},
            ),
          ),
        ),
      ),
    ),
  );
}

void main() {
  group('DeviceLayoutResolver — Phone / Tablet·iPad / Dual-Fold / Tri-Fold', () {
    test('Phone portrait classifies cleanly without side rail or split dock', () {
      final layout = DeviceLayoutResolver.resolve(
        size: const Size(390, 844),
        displayFeatures: const [],
      );
      expect(layout.formFactor, DeviceFormFactor.phone);
      expect(layout.posture, FoldPosture.flat);
      expect(layout.useSideRailNavigation, isFalse);
      expect(layout.isSplitDockActive, isFalse);
      expect(layout.supportsTabletSessionDock, isFalse);
    });

    test('iPad Pro 11" landscape enables Apple tablet rail, grid, and top dock', () {
      final layout = DeviceLayoutResolver.resolve(
        size: const Size(1194, 834),
        displayFeatures: const [],
        isApplePlatform: true,
      );
      expect(layout.formFactor, DeviceFormFactor.tablet);
      expect(layout.isAppleTablet, isTrue);
      expect(layout.useSideRailNavigation, isTrue);
      expect(layout.useExpandedSideRail, isTrue);
      expect(layout.supportsTabletSessionDock, isTrue);
      expect(layout.deviceGridColumns(1060), 3);
      expect(layout.quickLaunchColumns(1060), 8);
      expect(layout.badgeLabel, 'iPad 专属模式');
    });

    test('Dual-Fold half-opened horizontal hinge splits strictly around crease', () {
      const hinge = Rect.fromLTWH(0, 390, 840, 20);
      final layout = DeviceLayoutResolver.resolve(
        size: const Size(840, 800),
        displayFeatures: const [
          DisplayFeature(
            bounds: hinge,
            type: DisplayFeatureType.hinge,
            state: DisplayFeatureState.postureHalfOpened,
          ),
        ],
      );
      expect(layout.formFactor, DeviceFormFactor.foldableDual);
      expect(layout.posture, FoldPosture.tabletopHalfFolded);
      expect(layout.dockPlacement, FoldDockPlacement.bottom);
      expect(layout.isSplitDockActive, isTrue);
      expect(layout.primaryViewportRect.bottom, lessThanOrEqualTo(hinge.top));
      expect(layout.dockViewportRect.top, greaterThanOrEqualTo(hinge.bottom));
      expect(layout.primaryViewportRect.overlaps(hinge), isFalse);
      expect(layout.dockViewportRect.overlaps(hinge), isFalse);
    });

    test('Dual-Fold flat square unfolded turns lower area into smart dock', () {
      final layout = DeviceLayoutResolver.resolve(
        size: const Size(760, 780),
        displayFeatures: const [
          DisplayFeature(
            bounds: Rect.fromLTWH(378, 0, 4, 780),
            type: DisplayFeatureType.fold,
            state: DisplayFeatureState.postureFlat,
          ),
        ],
        squareBottomDock: true,
      );
      expect(layout.formFactor, DeviceFormFactor.foldableDual);
      expect(layout.posture, FoldPosture.squareUnfolded);
      expect(layout.isSplitDockActive, isTrue);
      expect(layout.dockPlacement, FoldDockPlacement.bottom);
    });

    test('Tri-Fold with 2 vertical hinges (right half-opened) enters 2+1 right wing', () {
      const leftHinge = Rect.fromLTWH(376, 0, 8, 760);
      const rightHinge = Rect.fromLTWH(756, 0, 8, 760);
      final layout = DeviceLayoutResolver.resolve(
        size: const Size(1140, 760),
        displayFeatures: const [
          DisplayFeature(
            bounds: leftHinge,
            type: DisplayFeatureType.hinge,
            state: DisplayFeatureState.postureFlat,
          ),
          DisplayFeature(
            bounds: rightHinge,
            type: DisplayFeatureType.hinge,
            state: DisplayFeatureState.postureHalfOpened,
          ),
        ],
      );
      expect(layout.formFactor, DeviceFormFactor.foldableTri);
      expect(layout.posture, FoldPosture.triFoldSplit2Plus1);
      expect(layout.dockPlacement, FoldDockPlacement.right);
      expect(layout.primaryViewportRect.right, lessThanOrEqualTo(rightHinge.left));
      expect(layout.dockViewportRect.left, greaterThanOrEqualTo(rightHinge.right));
      expect(layout.primaryViewportRect.width, greaterThan(layout.dockViewportRect.width));
    });

    test('Tri-Fold with left hinge half-opened places dock on left wing', () {
      const leftHinge = Rect.fromLTWH(376, 0, 8, 760);
      const rightHinge = Rect.fromLTWH(756, 0, 8, 760);
      final layout = DeviceLayoutResolver.resolve(
        size: const Size(1140, 760),
        displayFeatures: const [
          DisplayFeature(
            bounds: leftHinge,
            type: DisplayFeatureType.hinge,
            state: DisplayFeatureState.postureHalfOpened,
          ),
          DisplayFeature(
            bounds: rightHinge,
            type: DisplayFeatureType.hinge,
            state: DisplayFeatureState.postureFlat,
          ),
        ],
      );
      expect(layout.formFactor, DeviceFormFactor.foldableTri);
      expect(layout.dockPlacement, FoldDockPlacement.left);
      expect(layout.dockViewportRect.right, lessThanOrEqualTo(leftHinge.left));
      expect(layout.primaryViewportRect.left, greaterThanOrEqualTo(leftHinge.right));
    });

    test('Tri-Fold fully flat enters 10"+ tablet expanded mode preserving creases', () {
      final layout = DeviceLayoutResolver.resolve(
        size: const Size(1140, 760),
        displayFeatures: const [
          DisplayFeature(
            bounds: Rect.fromLTWH(378, 0, 4, 760),
            type: DisplayFeatureType.fold,
            state: DisplayFeatureState.postureFlat,
          ),
          DisplayFeature(
            bounds: Rect.fromLTWH(758, 0, 4, 760),
            type: DisplayFeatureType.fold,
            state: DisplayFeatureState.postureFlat,
          ),
        ],
      );
      expect(layout.formFactor, DeviceFormFactor.foldableTri);
      expect(layout.posture, FoldPosture.triFoldExpanded);
      expect(layout.supportsTabletSessionDock, isTrue);
      expect(layout.useSideRailNavigation, isTrue);
      expect(layout.avoidCreaseRects.length, 2);
    });

    test('Settings JSON round-trip preserves all 3-form-factor preferences', () {
      const orig = OsmiumSettings(
        formFactorOverride: FormFactorOverride.foldableTriSplit,
        foldableDefaultDockTab: FoldDockTab.trackpad,
        foldableAutoTabletopDock: false,
        foldableSquareBottomDock: false,
        tabletShortcutBarEnabled: false,
        mapCmdToCtrlOnRemote: false,
      );
      final restored = OsmiumSettings.fromJson(orig.toJson());
      expect(restored.formFactorOverride, FormFactorOverride.foldableTriSplit);
      expect(restored.foldableDefaultDockTab, FoldDockTab.trackpad);
      expect(restored.foldableAutoTabletopDock, isFalse);
      expect(restored.foldableSquareBottomDock, isFalse);
      expect(restored.tabletShortcutBarEnabled, isFalse);
      expect(restored.mapCmdToCtrlOnRemote, isFalse);
    });

    test('Apple Cmd-to-Ctrl hardware key mapping translates Command to Win Ctrl', () {
      const cmdDown = KeyDownEvent(
        physicalKey: PhysicalKeyboardKey.metaLeft,
        logicalKey: LogicalKeyboardKey.metaLeft,
        timeStamp: Duration.zero,
      );
      expect(
        PlatformInfo.mapHardwareKey(cmdDown, mapCmdToCtrl: true)?.vk,
        WinKeys.lCtrl.vk,
      );
      expect(
        PlatformInfo.mapHardwareKey(cmdDown, mapCmdToCtrl: false)?.vk,
        WinKeys.lWin.vk,
      );
    });
  });

  group('Virtual-Hinge Widget & Input Dispatch Tests', () {
    testWidgets(
      'Dual-Fold Tabletop renders PC keyboard, trackpad + L/M/R buttons, macros, and collapses cleanly',
      (tester) async {
        const size = Size(840, 800);
        const hinge = Rect.fromLTWH(0, 390, 840, 20);
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        final ctrl = _FormFactorMockController();
        final signals = SessionSignals(ctrl);
        addTearDown(() {
          signals.dispose();
          ctrl.dispose();
        });

        var currentSettings = const OsmiumSettings(enableHaptics: false);
        await tester.pumpWidget(
          StatefulBuilder(
            builder: (context, setState) {
              return _wrapSession(
                size: size,
                displayFeatures: const [
                  DisplayFeature(
                    bounds: hinge,
                    type: DisplayFeatureType.hinge,
                    state: DisplayFeatureState.postureHalfOpened,
                  ),
                ],
                controller: ctrl,
                signals: signals,
                settings: currentSettings,
                onSettingsChanged: (next) =>
                    setState(() => currentSettings = next),
              );
            },
          ),
        );
        await tester.pumpAndSettle();

        expect(find.byKey(const ValueKey('foldableDockRoot')), findsOneWidget);
        expect(find.byKey(const ValueKey('foldableHingeDivider')), findsOneWidget);

        // Verify strict crease clearance for both video pane and dock pane.
        final videoRect = tester.getRect(find.byType(TouchControlLayer));
        final dockRect =
            tester.getRect(find.byKey(const ValueKey('foldableDockRoot')));
        expect(videoRect.bottom, lessThanOrEqualTo(hinge.top));
        expect(dockRect.top, greaterThanOrEqualTo(hinge.bottom));

        // 1. PC Keyboard tab: tap Esc and Ctrl+C
        await tester.tap(find.byKey(const ValueKey('foldableKey_Esc')));
        await tester.pump();
        expect(
          ctrl.events.any((e) => e['kind'] == 'tapKey' && e['vk'] == WinKeys.esc.vk),
          isTrue,
        );

        // 2. Switch to Trackpad tab: drag + L/M/R mouse buttons
        await tester.tap(find.byKey(const ValueKey('foldableDockTab_trackpad')));
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('foldableTrackpadSurface')), findsOneWidget);

        await tester.drag(
          find.byKey(const ValueKey('foldableTrackpadSurface')),
          const Offset(40, 20),
        );
        await tester.pump();
        expect(ctrl.events.any((e) => e['kind'] == 'abs'), isTrue);

        ctrl.events.clear();
        await tester.tap(find.byKey(const ValueKey('foldableMouseMiddle')));
        await tester.tap(find.byKey(const ValueKey('foldableMouseRight')));
        await tester.pump();
        expect(
          ctrl.events.any((e) => e['kind'] == 'btn' && e['button'] == 2 && e['isDown'] == true),
          isTrue,
        );
        expect(
          ctrl.events.any((e) => e['kind'] == 'btn' && e['button'] == 3 && e['isDown'] == true),
          isTrue,
        );

        // 3. Switch to Macros tab: tap Copy macro
        await tester.tap(find.byKey(const ValueKey('foldableDockTab_macros')));
        await tester.pumpAndSettle();
        ctrl.events.clear();
        await tester.tap(find.byKey(const ValueKey('foldableMacro_copy')));
        await tester.pump();
        expect(
          ctrl.events.any((e) => e['kind'] == 'combo'),
          isTrue,
        );

        // 4. Collapse dock & restore
        await tester.tap(find.byKey(const ValueKey('foldableDockCollapse')));
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('foldableDockRoot')), findsNothing);
        expect(find.byKey(const ValueKey('foldableDockRestorePill')), findsOneWidget);

        await tester.tap(find.byKey(const ValueKey('foldableDockRestorePill')));
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('foldableDockRoot')), findsOneWidget);
      },
    );

    testWidgets(
      'Tri-Fold 2+1 dual-hinge renders right 1/3 side-wing dock with zero overflow across all 3 tabs',
      (tester) async {
        const size = Size(1140, 760);
        const rightHinge = Rect.fromLTWH(754, 0, 12, 760);
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        final ctrl = _FormFactorMockController();
        final signals = SessionSignals(ctrl);
        addTearDown(() {
          signals.dispose();
          ctrl.dispose();
        });

        var currentSettings = const OsmiumSettings(enableHaptics: false);
        await tester.pumpWidget(
          StatefulBuilder(
            builder: (context, setState) {
              return _wrapSession(
                size: size,
                displayFeatures: const [
                  DisplayFeature(
                    bounds: Rect.fromLTWH(374, 0, 12, 760),
                    type: DisplayFeatureType.hinge,
                    state: DisplayFeatureState.postureFlat,
                  ),
                  DisplayFeature(
                    bounds: rightHinge,
                    type: DisplayFeatureType.hinge,
                    state: DisplayFeatureState.postureHalfOpened,
                  ),
                ],
                controller: ctrl,
                signals: signals,
                settings: currentSettings,
                onSettingsChanged: (next) =>
                    setState(() => currentSettings = next),
              );
            },
          ),
        );
        await tester.pumpAndSettle();

        final videoRect = tester.getRect(find.byType(TouchControlLayer));
        final dockRect =
            tester.getRect(find.byKey(const ValueKey('foldableDockRoot')));
        expect(videoRect.right, lessThanOrEqualTo(rightHinge.left));
        expect(dockRect.left, greaterThanOrEqualTo(rightHinge.right));

        // Cycle all 3 tabs in narrow side-wing mode to assert zero layout overflow.
        await tester.tap(find.byKey(const ValueKey('foldableDockTab_trackpad')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const ValueKey('foldableDockTab_macros')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const ValueKey('foldableDockTab_keyboard')));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'iPad / Tablet session shows top PC shortcut dock and fixes mouse Right(3)/Middle(2) & trackpad panZoom wheel',
      (tester) async {
        const size = Size(1194, 834);
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        final ctrl = _FormFactorMockController();
        final signals = SessionSignals(ctrl);
        addTearDown(() {
          signals.dispose();
          ctrl.dispose();
        });

        await tester.pumpWidget(
          _wrapSession(
            size: size,
            displayFeatures: const [],
            controller: ctrl,
            signals: signals,
            settings: const OsmiumSettings(
              enableHaptics: false,
              tabletShortcutBarEnabled: true,
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.byKey(const ValueKey('tabletSessionDockBar')), findsOneWidget);

        // Unfold left-thumb PC shortcut card -> Tap Esc shortcut -> close card
        await tester.tap(
          find.byKey(const ValueKey('tabletLeftShortcutToggleBtn')),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const ValueKey('tabletShortcut_Esc')));
        await tester.pump();
        expect(
          ctrl.events.any((e) => e['kind'] == 'tapKey' && e['vk'] == WinKeys.esc.vk),
          isTrue,
        );
        await tester.tap(
          find.byKey(const ValueKey('tabletShortcutCardCloseBtn')),
        );
        await tester.pumpAndSettle();

        // Verify iPadOS / macOS mouse button protocol IDs:
        // Secondary (Right) => 3, Middle => 2 (fixes former swap bug!)
        ctrl.events.clear();
        final center = tester.getCenter(find.byType(TouchControlLayer));
        final rightMouse = await tester.createGesture(
          kind: PointerDeviceKind.mouse,
          buttons: kSecondaryMouseButton,
        );
        await rightMouse.down(center);
        await tester.pump();
        await rightMouse.up();
        await tester.pump();
        expect(
          ctrl.events.any((e) => e['kind'] == 'btn' && e['button'] == 3 && e['isDown'] == true),
          isTrue,
        );

        ctrl.events.clear();
        final middleMouse = await tester.createGesture(
          kind: PointerDeviceKind.mouse,
          buttons: kMiddleMouseButton,
        );
        await middleMouse.down(center);
        await tester.pump();
        await middleMouse.up();
        await tester.pump();
        expect(
          ctrl.events.any((e) => e['kind'] == 'btn' && e['button'] == 2 && e['isDown'] == true),
          isTrue,
        );

        // Verify iPadOS Magic Keyboard / macOS 2-finger trackpad scroll via PanZoom
        ctrl.events.clear();
        tester.binding.handlePointerEvent(
          PointerPanZoomStartEvent(position: center),
        );
        tester.binding.handlePointerEvent(
          PointerPanZoomUpdateEvent(
            position: center,
            pan: const Offset(0, -36),
            panDelta: const Offset(0, -36),
          ),
        );
        tester.binding.handlePointerEvent(
          PointerPanZoomEndEvent(position: center),
        );
        await tester.pump();
        expect(ctrl.events.any((e) => e['kind'] == 'wheel'), isTrue);
      },
    );
  });
}
