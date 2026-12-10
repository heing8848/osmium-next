import 'package:flutter/material.dart';
import 'package:flutter_miuix/miuix.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:osmium_mobile/core/constants/osmium_constants.dart';
import 'package:osmium_mobile/core/layout/device_form_factor.dart';
import 'package:osmium_mobile/core/models/host_status.dart';
import 'package:osmium_mobile/core/models/osmium_settings.dart';
import 'package:osmium_mobile/core/theme/osmium_theme.dart';
import 'package:osmium_mobile/services/engine/osmium_engine.dart';
import 'package:osmium_mobile/services/engine/platform_bridge.dart';
import 'package:osmium_mobile/services/session/remote_session_controller.dart';
import 'package:osmium_mobile/services/signaling/signaling_client.dart';
import 'package:osmium_mobile/ui/connect/connect_tab.dart';
import 'package:osmium_mobile/ui/devices/devices_tab.dart';
import 'package:osmium_mobile/ui/me/me_tab.dart';
import 'package:osmium_mobile/ui/notifications/notifications_tab.dart';
import 'package:osmium_mobile/ui/quick_launch/quick_launch_tab.dart';
import 'package:osmium_mobile/ui/session/widgets/control_panel_sheet.dart';
import 'package:osmium_mobile/ui/session/widgets/session_signals.dart';
import 'package:osmium_mobile/ui/session/widgets/session_view.dart';
import 'package:osmium_mobile/ui/session/widgets/touch_control_layer.dart';
import 'package:osmium_mobile/ui/session/widgets/virtual_keyboard_overlay.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _TestSessionController extends RemoteSessionController {
  _TestSessionController({OsmiumSettings? initialSettings})
    : super(
        engine: OsmiumEngine(),
        platformBridge: PlatformBridge(),
        signaling: SignalingClient(),
        initialSettings: initialSettings ?? const OsmiumSettings(),
      );

  final List<String> toasts = [];
  final List<int> tappedVks = [];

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
  void showHintToast(String message) {
    toasts.add(message);
  }

  @override
  void sendAbsoluteMouse(double normX, double normY) {}

  @override
  void sendAbsoluteMouseReliable(double normX, double normY) {}

  @override
  void sendRelativeMouse(double dx, double dy) {}

  @override
  void sendMouseButton(int button, bool isDown) {}

  @override
  void sendMouseClick(
    int button, {
    Duration holdDuration = const Duration(milliseconds: 56),
  }) {}

  @override
  void sendMouseWheel({int dx = 0, int dy = 0}) {}

  @override
  void sendKey(WinKeySpec key, bool isDown) {}

  @override
  void tapKey(WinKeySpec key) {
    tappedVks.add(key.vk);
  }

  @override
  void sendCombo(List<WinKeySpec> keys) {}

  @override
  void sendSystemAction(int action) {}
}

Widget _wrapApp(Widget child, {required Size size}) {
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
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  group('PreferredKeyboardType — settings persistence & switching', () {
    test('OsmiumSettings JSON round-trip preserves preferredKeyboardType', () {
      const def = OsmiumSettings();
      expect(def.preferredKeyboardType, PreferredKeyboardType.systemIme);

      const pcPref = OsmiumSettings(
        preferredKeyboardType: PreferredKeyboardType.pcVirtual,
      );
      final restored = OsmiumSettings.fromJson(pcPref.toJson());
      expect(restored.preferredKeyboardType, PreferredKeyboardType.pcVirtual);
    });

    testWidgets(
      'Touch Mode tapping input raises Virtual PC Keyboard when pcVirtual is selected and lowers on outside tap',
      (tester) async {
        const viewport = Size(1194, 834);
        tester.view.physicalSize = viewport;
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        final ctrl = _TestSessionController();
        final signals = SessionSignals(ctrl);
        signals.phase.value = SessionPhase.streaming;
        signals.firstFrame.value = true;
        signals.hostStatus.value = const HostSessionStatusDto(
          streamWidth: 1920,
          streamHeight: 1080,
          touchInput: false,
        );
        signals.textFocus.value = const HostTextFocus(
          active: true,
          serial: 1,
          caret: Rect.fromLTWH(0.20, 0.80, 0.60, 0.08),
        );

        KeyboardOverlayMode kbMode = KeyboardOverlayMode.none;
        OsmiumSettings settings = const OsmiumSettings(
          controlMode: ControlMode.directTouch,
          autoShowIme: true,
          preferredKeyboardType: PreferredKeyboardType.pcVirtual,
        );
        late StateSetter outerSetState;

        await tester.pumpWidget(
          _wrapApp(
            StatefulBuilder(
              builder: (context, setState) {
                outerSetState = setState;
                return Scaffold(
                  backgroundColor: Colors.black,
                  body: SessionView(
                    controller: ctrl,
                    signals: signals,
                    settings: settings,
                    panelOpen: false,
                    keyboardMode: kbMode,
                    onOpenPanel: () {},
                    onClosePanel: () {},
                    onToggleControlMode: () {},
                    onKeyboardModeChanged: (m) =>
                        outerSetState(() => kbMode = m),
                    onSettingsChanged: (s) => outerSetState(() => settings = s),
                    onDisconnect: () {},
                    onRetry: () {},
                  ),
                );
              },
            ),
            size: viewport,
          ),
        );
        // Wait for ConnectTransitionOverlay 160ms fade-out to complete.
        await tester.pump(const Duration(milliseconds: 300));

        // Tap inside the editable input box (letterboxed 16:9 frame y ~0.77)
        await tester.tapAt(
          Offset(viewport.width * 0.50, viewport.height * 0.77),
        );
        await tester.pump(const Duration(milliseconds: 320));
        expect(kbMode, KeyboardOverlayMode.pcFull);

        // Tap far outside the input box (below top dock, above PC keyboard) -> lowers PC keyboard
        await tester.tapAt(
          Offset(viewport.width * 0.50, viewport.height * 0.25),
        );
        await tester.pump(const Duration(milliseconds: 320));
        expect(kbMode, KeyboardOverlayMode.none);

        signals.dispose();
      },
    );

    testWidgets(
      'Tablet top dock toggles preferred keyboard & opens chosen keyboard',
      (tester) async {
        const viewport = Size(1194, 834);
        tester.view.physicalSize = viewport;
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        final ctrl = _TestSessionController();
        final signals = SessionSignals(ctrl);
        signals.phase.value = SessionPhase.streaming;
        signals.firstFrame.value = true;
        signals.hostStatus.value = const HostSessionStatusDto(
          streamWidth: 1920,
          streamHeight: 1080,
        );

        KeyboardOverlayMode kbMode = KeyboardOverlayMode.none;
        OsmiumSettings settings = const OsmiumSettings(
          preferredKeyboardType: PreferredKeyboardType.systemIme,
          tabletShortcutBarEnabled: true,
        );
        late StateSetter outerSetState;

        await tester.pumpWidget(
          _wrapApp(
            StatefulBuilder(
              builder: (context, setState) {
                outerSetState = setState;
                return Scaffold(
                  backgroundColor: Colors.black,
                  body: SessionView(
                    controller: ctrl,
                    signals: signals,
                    settings: settings,
                    panelOpen: false,
                    keyboardMode: kbMode,
                    onOpenPanel: () {},
                    onClosePanel: () {},
                    onToggleControlMode: () {},
                    onKeyboardModeChanged: (m) =>
                        outerSetState(() => kbMode = m),
                    onSettingsChanged: (s) => outerSetState(() => settings = s),
                    onDisconnect: () {},
                    onRetry: () {},
                  ),
                );
              },
            ),
            size: viewport,
          ),
        );
        // Wait for ConnectTransitionOverlay 160ms fade-out to complete.
        await tester.pump(const Duration(milliseconds: 300));

        // Open left-thumb ergonomic shortcut card -> switch default keyboard from Tablet -> PC
        await tester.tap(
          find.byKey(const ValueKey<String>('tabletLeftShortcutToggleBtn')),
        );
        await tester.pump(const Duration(milliseconds: 120));
        expect(find.text('默认:平板'), findsOneWidget);
        await tester.tap(find.byKey(const ValueKey<String>('tabletDockKbPrefBtn')));
        await tester.pump(const Duration(milliseconds: 60));
        expect(settings.preferredKeyboardType, PreferredKeyboardType.pcVirtual);
        expect(find.text('默认:电脑'), findsOneWidget);

        // Close shortcut card so right-thumb keyboard button is directly tappable
        await tester.tap(
          find.byKey(const ValueKey<String>('tabletShortcutCardCloseBtn')),
        );
        await tester.pump(const Duration(milliseconds: 60));

        // Tap keyboard button -> opens Virtual PC Keyboard (pcFull)
        await tester.tap(find.byKey(const ValueKey<String>('tabletDockKeyboardBtn')));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(kbMode, KeyboardOverlayMode.pcFull);

        // Inside PC keyboard, 1-tap switch goes to systemIme
        await tester.tap(find.byKey(const ValueKey<String>('vkSwitchModeBtn')));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(kbMode, KeyboardOverlayMode.systemIme);

        signals.dispose();
      },
    );

    testWidgets('ControlPanelSheet exposes preferred keyboard segmented control', (
      tester,
    ) async {
      const viewport = Size(1194, 834);
      tester.view.physicalSize = viewport;
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      final ctrl = _TestSessionController();
      final signals = SessionSignals(ctrl);
      OsmiumSettings settings = const OsmiumSettings();
      late StateSetter outerSetState;

      await tester.pumpWidget(
        _wrapApp(
          StatefulBuilder(
            builder: (context, setState) {
              outerSetState = setState;
              return Scaffold(
                backgroundColor: Colors.black,
                body: Stack(
                  children: [
                    ControlPanelSheet(
                      controller: ctrl,
                      signals: signals,
                      settings: settings,
                      visible: true,
                      onSettingsChanged: (s) => outerSetState(() => settings = s),
                      onOpenKeyboard: (_) {},
                      onClose: () {},
                      onDisconnect: () {},
                    ),
                  ],
                ),
              );
            },
          ),
          size: viewport,
        ),
      );
      await tester.pump(const Duration(milliseconds: 300));

      final segFinder = find.byKey(
        const ValueKey<String>('controlPanelPreferredKeyboardSeg'),
      );
      expect(segFinder, findsOneWidget);
      await tester.ensureVisible(segFinder);
      await tester.tap(
        find.descendant(of: segFinder, matching: find.text('电脑键盘')),
      );
      await tester.pump();
      expect(settings.preferredKeyboardType, PreferredKeyboardType.pcVirtual);

      signals.dispose();
    });
  });

  group('Tablet detection & DeviceUiMetrics sizing', () {
    test('8.7"-8.8" Android tablet (533x853) is detected as tablet, not phone', () {
      final layout = DeviceLayoutResolver.resolve(
        size: const Size(853, 533),
        displayFeatures: const [],
      );
      expect(layout.formFactor, DeviceFormFactor.tablet);
      expect(layout.supportsTabletSessionDock, isTrue);
      expect(layout.useSideRailNavigation, isTrue);
      expect(layout.ui.isLargeUi, isTrue);
      expect(layout.ui.tabletDockKeyHeight, greaterThanOrEqualTo(36));
      expect(layout.ui.mouseButtonSize, greaterThanOrEqualTo(58));
    });

    test('iPad 50/50 Split View (592x834) stays Apple tablet', () {
      final layout = DeviceLayoutResolver.resolve(
        size: const Size(592, 834),
        displayFeatures: const [],
        isApplePlatform: true,
      );
      expect(layout.formFactor, DeviceFormFactor.tablet);
      expect(layout.isAppleTablet, isTrue);
      expect(layout.supportsTabletSessionDock, isTrue);
    });

    test('Android tablet split-screen (640x760) is NOT hijacked into foldableDual', () {
      final layout = DeviceLayoutResolver.resolve(
        size: const Size(640, 760),
        displayFeatures: const [],
        isApplePlatform: false,
      );
      expect(layout.formFactor, DeviceFormFactor.tablet);
      expect(layout.isSplitDockActive, isFalse);
    });

    test('Tablet UI metrics are strictly larger than Phone UI metrics', () {
      final phone = DeviceLayoutResolver.resolve(
        size: const Size(390, 844),
        displayFeatures: const [],
      ).ui;
      final tablet = DeviceLayoutResolver.resolve(
        size: const Size(1194, 834),
        displayFeatures: const [],
        isApplePlatform: true,
      ).ui;

      expect(tablet.topBarHeight, greaterThan(phone.topBarHeight));
      expect(tablet.primaryButtonHeight, greaterThan(phone.primaryButtonHeight));
      expect(tablet.cardActionHeight, greaterThan(phone.cardActionHeight));
      expect(tablet.quickLaunchTileSize, greaterThan(phone.quickLaunchTileSize));
      expect(tablet.floatingOrbSize, greaterThan(phone.floatingOrbSize));
      expect(tablet.mouseButtonSize, greaterThan(phone.mouseButtonSize));
      expect(tablet.mouseScrollWidth, greaterThan(phone.mouseScrollWidth));
      expect(tablet.pcKeyHeight, greaterThan(phone.pcKeyHeight));
      expect(tablet.sessionDrawerWidth, greaterThan(phone.sessionDrawerWidth));
      expect(tablet.fileDrawerWidth, greaterThan(phone.fileDrawerWidth));
      expect(tablet.tabletDockKeyHeight, greaterThanOrEqualTo(38));
      expect(tablet.tabletDockIconBtnWidth, greaterThanOrEqualTo(42));
    });
  });

  group('Tablet real rendered layout, button sizing & overlap safety', () {
    testWidgets(
      'SessionView on iPad 1194x834 renders scaled dock, larger mouse buttons, and zero overlap with auth pill',
      (tester) async {
        const viewport = Size(1194, 834);
        tester.view.physicalSize = viewport;
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        final ctrl = _TestSessionController();
        final signals = SessionSignals(ctrl);
        signals.phase.value = SessionPhase.streaming;
        signals.firstFrame.value = true;
        signals.hostStatus.value = const HostSessionStatusDto(
          streamWidth: 1920,
          streamHeight: 1080,
          authPromptKind: 'credential_ui',
        );

        await tester.pumpWidget(
          _wrapApp(
            Scaffold(
              backgroundColor: Colors.black,
              body: SessionView(
                controller: ctrl,
                signals: signals,
                settings: const OsmiumSettings(
                  controlMode: ControlMode.precisionMouse,
                  showPrecisionMousePad: true,
                  tabletShortcutBarEnabled: true,
                ),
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
            size: viewport,
          ),
        );
        await tester.pump(const Duration(milliseconds: 300));

        // Verify Tablet Ergonomic Right Thumb Dock sits in handheld side thumb zone (NOT top!)
        final dockRect = tester.getRect(
          find.byKey(const ValueKey<String>('tabletSessionDockBar')),
        );
        expect(dockRect.top, greaterThan(viewport.height * 0.25));
        expect(dockRect.right, greaterThan(viewport.width - 40));

        // Open left thumb shortcut card -> Esc key is tablet-sized (>= 38dp)
        await tester.tap(
          find.byKey(const ValueKey<String>('tabletLeftShortcutToggleBtn')),
        );
        await tester.pump(const Duration(milliseconds: 120));
        final escRect = tester.getRect(
          find.byKey(const ValueKey<String>('tabletShortcut_Esc')),
        );
        expect(escRect.height, greaterThanOrEqualTo(38));

        // Verify Auth Prompt Pill sits cleanly at top with ZERO overlap against side thumb wings!
        final authRect = tester.getRect(find.byKey(SessionView.authPromptPillKey));
        expect(authRect.overlaps(dockRect), isFalse);

        // Verify Precision Mouse overlay buttons are tablet-sized (>= 60dp)
        final leftMouseSize = tester.getSize(
          find.byKey(TouchControlLayer.mousePadLeftKey),
        );
        final scrollUpSize = tester.getSize(
          find.byKey(TouchControlLayer.mousePadWheelUpKey),
        );
        expect(leftMouseSize.width, greaterThanOrEqualTo(60));
        expect(leftMouseSize.height, greaterThanOrEqualTo(60));
        expect(scrollUpSize.width, greaterThanOrEqualTo(42));
        expect(scrollUpSize.height, greaterThanOrEqualTo(32));

        expect(tester.takeException(), isNull);
        signals.dispose();
      },
    );

    testWidgets(
      'Settings (MeTab), ConnectTab, and NotificationsTab render true 2-pane tablet layouts at 1194x834',
      (tester) async {
        const viewport = Size(1194, 834);
        tester.view.physicalSize = viewport;
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        // 1. Settings 2-pane layout + preferred keyboard option immediately visible
        await tester.pumpWidget(
          _wrapApp(const MeTab(bottomInset: 0), size: viewport),
        );
        await tester.pump(const Duration(milliseconds: 100));
        expect(find.byKey(const ValueKey<String>('meTabletTwoPane')), findsOneWidget);
        expect(
          find.byKey(const ValueKey<String>('settingsPreferredKeyboardPref')),
          findsOneWidget,
        );
        expect(tester.takeException(), isNull);

        // 2. Connect 2-column layout
        await tester.pumpWidget(
          _wrapApp(
            ConnectTab(onConnect: (_, {sourceKey}) {}, bottomInset: 0),
            size: viewport,
          ),
        );
        await tester.pump(const Duration(milliseconds: 100));
        expect(
          find.byKey(const ValueKey<String>('connectTabletTwoPane')),
          findsOneWidget,
        );
        expect(tester.takeException(), isNull);

        // 3. Notifications 2-pane layout
        await tester.pumpWidget(
          _wrapApp(const NotificationsTab(bottomInset: 0), size: viewport),
        );
        await tester.pump(const Duration(milliseconds: 100));
        expect(
          find.byKey(const ValueKey<String>('notificationsTabletTwoPane')),
          findsOneWidget,
        );
        expect(tester.takeException(), isNull);

        // 4. DevicesTab renders cleanly at tablet width with enlarged header buttons
        await tester.pumpWidget(
          _wrapApp(
            DevicesTab(
              onConnect: (_, {sourceKey}) {},
              onOpenConnect: () {},
              bottomInset: 0,
            ),
            size: viewport,
          ),
        );
        await tester.pump(const Duration(milliseconds: 100));
        expect(tester.takeException(), isNull);

        // 5. QuickLaunchTab renders cleanly at tablet width
        await tester.pumpWidget(
          _wrapApp(
            QuickLaunchTab(onConnect: (_, {sourceKey}) {}, bottomInset: 0),
            size: viewport,
          ),
        );
        await tester.pump(const Duration(milliseconds: 100));
        expect(tester.takeException(), isNull);
      },
    );
  });
}
