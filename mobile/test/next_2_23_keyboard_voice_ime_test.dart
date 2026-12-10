import 'package:flutter/material.dart';
import 'package:flutter_miuix/miuix.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:osmium_mobile/core/constants/osmium_constants.dart';
import 'package:osmium_mobile/core/layout/device_form_factor.dart';
import 'package:osmium_mobile/core/models/host_status.dart';
import 'package:osmium_mobile/core/models/osmium_settings.dart';
import 'package:osmium_mobile/core/models/session_scenarios.dart';
import 'package:osmium_mobile/core/theme/osmium_theme.dart';
import 'package:osmium_mobile/services/engine/osmium_engine.dart';
import 'package:osmium_mobile/services/engine/platform_bridge.dart';
import 'package:osmium_mobile/services/session/remote_session_controller.dart';
import 'package:osmium_mobile/services/signaling/signaling_client.dart';
import 'package:osmium_mobile/ui/session/widgets/session_signals.dart';
import 'package:osmium_mobile/ui/session/widgets/virtual_keyboard_overlay.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _KbProbeController extends RemoteSessionController {
  _KbProbeController()
    : super(
        engine: OsmiumEngine(),
        platformBridge: PlatformBridge(),
        signaling: SignalingClient(),
        initialSettings: const OsmiumSettings(),
      );

  final List<({int vk, bool down})> keyEvents = [];
  final List<Offset> relMoves = [];
  final List<({int btn, bool down})> mouseBtnEvents = [];
  final List<String> unicodeTexts = [];

  @override
  void sendKey(WinKeySpec key, bool isDown) {
    keyEvents.add((vk: key.vk, down: isDown));
  }

  @override
  void tapKey(WinKeySpec key) {
    keyEvents.add((vk: key.vk, down: true));
    keyEvents.add((vk: key.vk, down: false));
  }

  @override
  void sendRelativeMouse(double dx, double dy) {
    relMoves.add(Offset(dx, dy));
  }

  @override
  void sendMouseButton(int button, bool isDown) {
    mouseBtnEvents.add((btn: button, down: isDown));
  }

  @override
  void sendUnicodeText(String text) {
    unicodeTexts.add(text);
  }
}

Widget _wrapKb(Widget child, {Size size = const Size(1194, 834)}) {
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
          child: Scaffold(
            backgroundColor: Colors.black,
            body: Stack(fit: StackFit.expand, children: [child]),
          ),
        ),
      ),
    ),
  );
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('next-2.23 Unrestricted Custom Combos, Icons & Special Buttons', () {
    test('Supports modifier-only Ctrl+Win, 5-key unlimited combos, and custom icons', () {
      // 1. Modifier-only Ctrl+Win (previously impossible!)
      const ctrlWin = CustomKeyCombo(
        id: 'voice_hold',
        label: '豆包语音',
        keys: ['Ctrl', 'Win'],
        iconId: 'waveform',
      );
      expect(ctrlWin.isValid, isTrue);
      expect(ctrlWin.resolveKeys().map((k) => k.vk).toList(), [
        WinKeys.lCtrl.vk,
        WinKeys.lWin.vk,
      ]);
      expect(ctrlWin.resolvedIcon, Icons.graphic_eq_rounded);

      final rtCtrlWin = CustomKeyCombo.fromJson(ctrlWin.toJson());
      expect(rtCtrlWin.keys, ['Ctrl', 'Win']);
      expect(rtCtrlWin.iconId, 'waveform');
      expect(rtCtrlWin.label, '豆包语音');

      // 2. 5-key simultaneous combo (zero artificial count cap!)
      const fiveKey = CustomKeyCombo(
        id: 'five_keys',
        label: '',
        keys: ['Ctrl', 'Shift', 'Alt', 'Win', 'K'],
        iconId: 'bolt',
      );
      expect(fiveKey.isValid, isTrue);
      expect(fiveKey.displayLabel, 'Ctrl+Shift+Alt+Win+K');
      expect(fiveKey.resolveKeys().length, 5);
      final rtFive = CustomKeyCombo.fromJson(fiveKey.toJson());
      expect(rtFive.resolveKeys().length, 5);

      // 3. Built-in Chinese voice special button survives settings serialization
      final settings = OsmiumSettings(
        customKeyCombos: [
          ...CustomKeyCombo.defaultCombos,
          ctrlWin,
          fiveKey,
        ],
      );
      final restored = OsmiumSettings.fromJson(settings.toJson());
      expect(
        restored.effectiveKeyCombos.any(
          (c) => c.actionType == CustomButtonActionType.localChineseVoice,
        ),
        isTrue,
      );
      expect(
        restored.effectiveKeyCombos.any(
          (c) => c.id == 'voice_hold' && c.iconId == 'waveform',
        ),
        isTrue,
      );
      expect(
        restored.effectiveKeyCombos.any((c) => c.id == 'five_keys'),
        isTrue,
      );
    });
  });

  group('next-2.23 Apple iOS Dictation Hardening (DirectImeBridge)', () {
    test('Ignores U+FFFC live dictation placeholders and commits clean Chinese without garbage or duplication', () {
      final commits = <String>[];
      var backspaces = 0;
      final bridge = DirectImeBridge(
        isAppleIos: true,
        onCommitText: commits.add,
        onBackspace: (n) => backspaces += n,
        onEnter: () {},
      );

      // Simulate iOS Dictation: active U+FFFC placeholder with unstable hypothesis
      bridge.updateEditingValue(
        const TextEditingValue(
          text: '\u200B\u200B\uFFFC',
          selection: TextSelection.collapsed(offset: 3),
        ),
      );
      bridge.updateEditingValue(
        const TextEditingValue(
          text: '\u200B\u200B今天天\uFFFC',
          selection: TextSelection.collapsed(offset: 6),
        ),
      );
      // Zero unstable partial garbage sent while dictation waveform placeholder is active!
      expect(commits, isEmpty);
      expect(backspaces, 0);

      // Dictation finishes and replaces placeholder with clean final Chinese sentence
      bridge.updateEditingValue(
        const TextEditingValue(
          text: '\u200B\u200B今天天气真不错，适合出门！',
          selection: TextSelection.collapsed(offset: 14),
        ),
      );
      expect(commits, ['今天天气真不错，适合出门！']);
      expect(backspaces, 0);

      // Second utterance appended cleanly (no mid-pause sentinel wipe!)
      bridge.updateEditingValue(
        const TextEditingValue(
          text: '\u200B\u200B今天天气真不错，适合出门！我们去公园吧',
          selection: TextSelection.collapsed(offset: 20),
        ),
      );
      expect(commits, ['今天天气真不错，适合出门！', '我们去公园吧']);
      expect(backspaces, 0);
    });
  });

  group('next-2.23 PC Keyboard Hold/Repeat, Physical Layout, Top Tools & Live Host IME', () {
    testWidgets(
      'Holdable Backspace auto-repeats on long press, Ctrl+Win combo holds until lift, and top bar switches Arrows/Numpad/Touchpad',
      (tester) async {
        const size = Size(1194, 834);
        await tester.binding.setSurfaceSize(size);
        addTearDown(() => tester.binding.setSurfaceSize(null));

        final ctrl = _KbProbeController();
        final signals = SessionSignals(ctrl);
        addTearDown(signals.dispose);

        final layout = DeviceLayoutResolver.resolve(
          size: size,
          displayFeatures: const [],
          isApplePlatform: true,
        );

        var combos = <CustomKeyCombo>[
          ...CustomKeyCombo.defaultCombos,
          const CustomKeyCombo(
            id: 'hold_ctrl_win',
            label: '按住语音',
            keys: ['Ctrl', 'Win'],
            iconId: 'waveform',
          ),
        ];

        await tester.pumpWidget(
          _wrapKb(
            StatefulBuilder(
              builder: (context, setState) => VirtualKeyboardOverlay(
                mode: KeyboardOverlayMode.pcFull,
                opacity: 0.9,
                controller: ctrl,
                signals: signals,
                layout: layout,
                customCombos: combos,
                onCustomCombosChanged: (next) => setState(() => combos = next),
                onModeChanged: (_) {},
              ),
            ),
            size: size,
          ),
        );
        await tester.pump(const Duration(milliseconds: 260));

        // 1. Physical ANSI layout: Tab/Caps/Shift/Ctrl/Win/Alt/Backspace/Enter present; NO arrows crammed on QWERTY
        expect(find.byKey(const ValueKey<String>('pcKey_Tab')), findsOneWidget);
        expect(find.byKey(const ValueKey<String>('pcKey_CapsLock')), findsOneWidget);
        expect(find.byKey(const ValueKey<String>('pcKey_Backspace')), findsOneWidget);
        expect(find.byKey(const ValueKey<String>('navKey_Up')), findsNothing);

        // 2. Hold Backspace for 600ms -> initial KeyDown + multiple auto-repeat KeyDowns + guaranteed KeyUp on release
        final bkspCenter = tester.getCenter(
          find.byKey(const ValueKey<String>('pcKey_Backspace')),
        );
        final holdGesture = await tester.startGesture(bkspCenter);
        await tester.pump(const Duration(milliseconds: 600));
        final downsWhileHeld = ctrl.keyEvents
            .where((e) => e.vk == WinKeys.backspace.vk && e.down)
            .length;
        expect(downsWhileHeld, greaterThanOrEqualTo(3));
        await holdGesture.up();
        await tester.pump();
        expect(ctrl.keyEvents.last, (vk: WinKeys.backspace.vk, down: false));

        // 3. Hold Ctrl+Win custom combo -> holds BOTH lCtrl & lWin down until finger releases!
        ctrl.keyEvents.clear();
        final comboFinder = find.byKey(
          const ValueKey<String>('vkCustomBtn_hold_ctrl_win'),
        );
        await tester.ensureVisible(comboFinder);
        final comboHold = await tester.startGesture(tester.getCenter(comboFinder));
        await tester.pump(const Duration(milliseconds: 200));
        expect(ctrl.keyEvents, [
          (vk: WinKeys.lCtrl.vk, down: true),
          (vk: WinKeys.lWin.vk, down: true),
        ]);
        await comboHold.up();
        await tester.pump();
        expect(ctrl.keyEvents.sublist(2), [
          (vk: WinKeys.lWin.vk, down: false),
          (vk: WinKeys.lCtrl.vk, down: false),
        ]);

        // 4. Switch top bar -> Arrows panel
        await tester.tap(find.byKey(const ValueKey<String>('vkTabArrows')));
        await tester.pump(const Duration(milliseconds: 80));
        expect(find.byKey(const ValueKey<String>('pcArrowsPanel')), findsOneWidget);
        expect(find.byKey(const ValueKey<String>('navKey_Up')), findsOneWidget);

        // 5. Switch top bar -> Numpad panel & press Numpad 7
        ctrl.keyEvents.clear();
        await tester.tap(find.byKey(const ValueKey<String>('vkTabNumpad')));
        await tester.pump(const Duration(milliseconds: 80));
        expect(find.byKey(const ValueKey<String>('pcNumpadPanel')), findsOneWidget);
        await tester.tap(find.byKey(const ValueKey<String>('numKey_7')));
        await tester.pump();
        expect(
          ctrl.keyEvents.any((e) => e.vk == WinKeys.numpad7.vk && e.down),
          isTrue,
        );

        // 6. Switch top bar -> Mini-Touchpad & verify relative mouse drag
        await tester.tap(find.byKey(const ValueKey<String>('vkTabTouchpad')));
        await tester.pump(const Duration(milliseconds: 80));
        expect(
          find.byKey(const ValueKey<String>('pcMiniTouchpadPanel')),
          findsOneWidget,
        );
        final padCenter = tester.getCenter(
          find.byKey(const ValueKey<String>('pcMiniTouchpadPanel')),
        );
        await tester.dragFrom(padCenter, const Offset(30, -18));
        await tester.pump();
        expect(ctrl.relMoves, isNotEmpty);
      },
    );

    testWidgets(
      'Virtual PC keyboard dynamically adapts punctuation, case & Space/Enter labels to Host Chinese/English/CapsLock state',
      (tester) async {
        const size = Size(1194, 834);
        await tester.binding.setSurfaceSize(size);
        addTearDown(() => tester.binding.setSurfaceSize(null));

        final ctrl = _KbProbeController();
        final signals = SessionSignals(ctrl);
        addTearDown(signals.dispose);

        final layout = DeviceLayoutResolver.resolve(
          size: size,
          displayFeatures: const [],
          isApplePlatform: true,
        );

        await tester.pumpWidget(
          _wrapKb(
            VirtualKeyboardOverlay(
              mode: KeyboardOverlayMode.pcFull,
              opacity: 0.9,
              controller: ctrl,
              signals: signals,
              layout: layout,
              onModeChanged: (_) {},
            ),
            size: size,
          ),
        );
        await tester.pump(const Duration(milliseconds: 260));

        // 1. Host switches to Chinese IME + Chinese native punctuation
        signals.hostStatus.value = const HostSessionStatusDto(
          hasImeState: true,
          imeChineseMode: true,
          imeNativePunctuation: true,
          imeCapsLock: false,
          imeLangTag: 'zh-CN',
        );
        await tester.pump(const Duration(milliseconds: 60));

        expect(find.text('中文 · 空格'), findsOneWidget);
        expect(find.text('回车'), findsOneWidget);
        expect(find.text('，'), findsOneWidget);
        expect(find.text('。'), findsOneWidget);
        expect(find.text('【'), findsOneWidget);
        expect(find.text('】'), findsOneWidget);
        expect(find.text('a'), findsOneWidget);

        // 2. Host switches to English mode + CapsLock ON
        signals.hostStatus.value = const HostSessionStatusDto(
          hasImeState: true,
          imeChineseMode: false,
          imeNativePunctuation: false,
          imeCapsLock: true,
          imeLangTag: 'en-US',
        );
        await tester.pump(const Duration(milliseconds: 60));

        expect(find.text('English · Space'), findsOneWidget);
        expect(find.text('Enter'), findsOneWidget);
        expect(find.text('，'), findsNothing);
        expect(find.text('。'), findsNothing);
        expect(find.text('A'), findsOneWidget);
      },
    );
  });
}
