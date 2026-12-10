import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';

import '../../../core/constants/osmium_constants.dart';
import '../../../core/layout/device_form_factor.dart';
import '../../../core/models/host_status.dart';
import '../../../core/models/osmium_settings.dart';
import '../../../core/models/session_scenarios.dart';
import '../../../core/theme/osmium_motion.dart';
import '../../../core/theme/osmium_theme.dart';
import '../../../core/utils/platform_info.dart';
import '../../../services/session/remote_session_controller.dart';
import 'session_signals.dart';

enum KeyboardOverlayMode { none, systemIme, pcFull }

enum _PcPanelTab { qwerty, arrows, numpad, touchpad }

/// Resolves live adaptive PC keycap labels synchronized with the remote Windows
/// host's active input language (Chinese / English), native punctuation mode,
/// CapsLock LED state, and live Shift state.
class PcKeycapResolver {
  PcKeycapResolver._();

  static const Map<String, ({String en, String enShift, String zh, String zhShift})>
  _punctMap = {
    '`': (en: '`', enShift: '~', zh: '·', zhShift: '～'),
    '1': (en: '1', enShift: '!', zh: '1', zhShift: '！'),
    '2': (en: '2', enShift: '@', zh: '2', zhShift: '@'),
    '3': (en: '3', enShift: '#', zh: '3', zhShift: '#'),
    '4': (en: '4', enShift: '\$', zh: '4', zhShift: '￥'),
    '5': (en: '5', enShift: '%', zh: '5', zhShift: '%'),
    '6': (en: '6', enShift: '^', zh: '6', zhShift: '……'),
    '7': (en: '7', enShift: '&', zh: '7', zhShift: '&'),
    '8': (en: '8', enShift: '*', zh: '8', zhShift: '*'),
    '9': (en: '9', enShift: '(', zh: '9', zhShift: '（'),
    '0': (en: '0', enShift: ')', zh: '0', zhShift: '）'),
    '-': (en: '-', enShift: '_', zh: '-', zhShift: '——'),
    '=': (en: '=', enShift: '+', zh: '=', zhShift: '+'),
    '[': (en: '[', enShift: '{', zh: '【', zhShift: '「'),
    ']': (en: ']', enShift: '}', zh: '】', zhShift: '」'),
    '\\': (en: '\\', enShift: '|', zh: '、', zhShift: '｜'),
    ';': (en: ';', enShift: ':', zh: '；', zhShift: '：'),
    '\'': (en: '\'', enShift: '"', zh: '‘’', zhShift: '“”'),
    ',': (en: ',', enShift: '<', zh: '，', zhShift: '《'),
    '.': (en: '.', enShift: '>', zh: '。', zhShift: '》'),
    '/': (en: '/', enShift: '?', zh: '、', zhShift: '？'),
  };

  static ({String primary, String? secondary}) resolve(
    String baseKey, {
    required bool chineseMode,
    required bool nativePunctuation,
    required bool shiftActive,
    required bool capsLockActive,
  }) {
    if (baseKey.length == 1) {
      final code = baseKey.codeUnitAt(0);
      if (code >= 0x41 && code <= 0x5A) {
        final upper = capsLockActive ^ shiftActive;
        return (
          primary: upper ? baseKey : baseKey.toLowerCase(),
          secondary: null,
        );
      }
    }
    final entry = _punctMap[baseKey];
    if (entry != null) {
      final useZh = chineseMode && nativePunctuation;
      final normal = useZh ? entry.zh : entry.en;
      final shifted = useZh ? entry.zhShift : entry.enShift;
      if (shiftActive) {
        return (primary: shifted, secondary: normal);
      }
      return (primary: normal, secondary: shifted);
    }
    return (primary: baseKey, secondary: null);
  }
}

/// Adaptive virtual PC keyboard + compact system IME overlay:
/// - True hardware press-hold & typematic auto-repeat on all PC keys.
/// - Authentic physical 5-row ANSI keyboard layout (Tab/Caps/Shift/Ctrl/Win/Alt/
///   Backspace/Enter in their real positions; zero arrows crammed bottom-right).
/// - Top utility bar with switchable Arrows, Numpad, and Mini-Touchpad panels,
///   real-time PC input language (`中`/`EN` & `CapsLock`) sync, native Chinese
///   voice input, and unrestricted customizable special/combo buttons with icons.
/// - Apple iOS/iPadOS Dictation-safe direct system IME bridge (strips U+FFFC
///   dictation placeholders and prevents sentinel buffer desynchronization).
class VirtualKeyboardOverlay extends StatefulWidget {
  const VirtualKeyboardOverlay({
    super.key,
    required this.mode,
    required this.opacity,
    required this.controller,
    required this.onModeChanged,
    this.signals,
    this.customCombos = CustomKeyCombo.defaultCombos,
    this.onCustomCombosChanged,
    this.visibleHeight,
    this.layout,
    this.preferredKeyboardType = PreferredKeyboardType.systemIme,
    this.onPreferredKeyboardTypeChanged,
  });

  final KeyboardOverlayMode mode;
  final double opacity;
  final RemoteSessionController controller;
  final SessionSignals? signals;
  final ValueChanged<KeyboardOverlayMode> onModeChanged;
  final List<CustomKeyCombo> customCombos;
  final ValueChanged<List<CustomKeyCombo>>? onCustomCombosChanged;
  final ValueNotifier<double>? visibleHeight;
  final DeviceLayoutMetrics? layout;
  final PreferredKeyboardType preferredKeyboardType;
  final ValueChanged<PreferredKeyboardType>? onPreferredKeyboardTypeChanged;

  @override
  State<VirtualKeyboardOverlay> createState() => _VirtualKeyboardOverlayState();
}

class _VirtualKeyboardOverlayState extends State<VirtualKeyboardOverlay>
    with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  final TextEditingController _imeCtrl = TextEditingController();
  final FocusNode _imeFocus = FocusNode();
  late final DirectImeBridge _directIme;

  /// Explicit sticky combo mode:
  /// - false: Shift/Ctrl/Alt/Win act like physical keys (press & hold down while
  ///   touching; release on lift).
  /// - true ("组合键"): tapping Ctrl/Alt/Shift/Win latches it down until the
  ///   next non-modifier key tap or manual uncheck.
  bool _comboMode = false;
  bool _ctrlSticky = false;
  bool _altSticky = false;
  bool _shiftSticky = false;
  bool _winSticky = false;

  /// Live physically held modifiers (even when _comboMode is false).
  bool _shiftHeld = false;
  bool _ctrlHeld = false;
  bool _altHeld = false;
  bool _winHeld = false;

  bool _fnRow = false;
  _PcPanelTab _activeTab = _PcPanelTab.qwerty;
  Timer? _modifierReleaseTimer;

  /// Optimistic local fallback when talking to an older host without IME state.
  bool _optimisticChineseMode = false;
  bool _optimisticCapsLock = false;

  /// Native Chinese voice recognition session state.
  StreamSubscription<Map<String, dynamic>>? _voiceSub;
  bool _voiceListening = false;
  String _voicePartialText = '';
  bool _voiceFallbackPrompt = false;

  /// Sentinel-free draft/dictation box mode.
  bool _draftMode = false;
  bool _sawImeVisible = false;

  late KeyboardOverlayMode _shownMode;
  late final AnimationController _reveal;
  final GlobalKey _barKey = GlobalKey();
  double _barHeight = 0;

  bool get _effectiveChineseMode {
    final host = widget.signals?.hostStatus.value ?? widget.controller.hostStatus;
    if (host.hasImeState) return host.imeChineseMode;
    return _optimisticChineseMode;
  }

  bool get _effectiveNativePunctuation {
    final host = widget.signals?.hostStatus.value ?? widget.controller.hostStatus;
    if (host.hasImeState) return host.imeNativePunctuation;
    return _optimisticChineseMode;
  }

  bool get _effectiveCapsLock {
    final host = widget.signals?.hostStatus.value ?? widget.controller.hostStatus;
    if (host.hasImeState) return host.imeCapsLock;
    return _optimisticCapsLock;
  }

  bool get _effectiveShiftVisual => _shiftSticky || _shiftHeld;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    HardwareKeyboard.instance.addHandler(_handleHardwareKey);
    _directIme = DirectImeBridge(
      isAppleIos: PlatformInfo.isIOS,
      onCommitText: _emitDirectText,
      onBackspace: (count) {
        if (count > 0) {
          widget.controller.tapKeyRepeat(WinKeys.backspace, count);
        }
      },
      onEnter: () => _tapPcKey(WinKeys.enter),
    );
    _shownMode = widget.mode;
    _reveal =
        AnimationController(
            vsync: this,
            duration: const Duration(milliseconds: 240),
            reverseDuration: const Duration(milliseconds: 180),
          )
          ..addListener(_publishHeight)
          ..addStatusListener((status) {
            if (status == AnimationStatus.dismissed && mounted) {
              setState(() => _shownMode = KeyboardOverlayMode.none);
            }
          });
    if (widget.mode != KeyboardOverlayMode.none) {
      _reveal.value = 1;
      if (widget.mode == KeyboardOverlayMode.systemIme) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted &&
              widget.mode == KeyboardOverlayMode.systemIme &&
              !_draftMode) {
            _directIme.open();
          }
        });
      }
    }
  }

  bool _handleHardwareKey(KeyEvent event) {
    if (!mounted || widget.mode != KeyboardOverlayMode.systemIme || _draftMode) {
      return false;
    }
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return false;
    }
    if (DateTime.now().millisecondsSinceEpoch - _directIme.lastEditMs < 40) {
      return false;
    }
    final logical = event.logicalKey;
    if (logical == LogicalKeyboardKey.backspace) {
      widget.controller.tapKey(WinKeys.backspace);
      return true;
    }
    if (logical == LogicalKeyboardKey.enter ||
        logical == LogicalKeyboardKey.numpadEnter) {
      _directIme.flushComposing();
      widget.controller.tapKey(WinKeys.enter);
      return true;
    }
    if (logical == LogicalKeyboardKey.tab) {
      _directIme.flushComposing();
      widget.controller.tapKey(WinKeys.tab);
      return true;
    }
    if (logical == LogicalKeyboardKey.escape) {
      widget.controller.tapKey(WinKeys.esc);
      return true;
    }
    if (logical == LogicalKeyboardKey.arrowLeft) {
      widget.controller.tapKey(WinKeys.arrowLeft);
      return true;
    }
    if (logical == LogicalKeyboardKey.arrowRight) {
      widget.controller.tapKey(WinKeys.arrowRight);
      return true;
    }
    if (logical == LogicalKeyboardKey.arrowUp) {
      widget.controller.tapKey(WinKeys.arrowUp);
      return true;
    }
    if (logical == LogicalKeyboardKey.arrowDown) {
      widget.controller.tapKey(WinKeys.arrowDown);
      return true;
    }
    final ch = event.character;
    if (ch != null && ch.isNotEmpty && ch.codeUnitAt(0) >= 0x20) {
      _emitDirectText(ch);
      return true;
    }
    return false;
  }

  @override
  void didChangeMetrics() {
    super.didChangeMetrics();
    if (!mounted || widget.mode != KeyboardOverlayMode.systemIme || _draftMode) {
      return;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || widget.mode != KeyboardOverlayMode.systemIme || _draftMode) {
        return;
      }
      final inset = MediaQuery.viewInsetsOf(context).bottom;
      if (inset > 80) {
        _sawImeVisible = true;
      } else if (_sawImeVisible && inset < 12) {
        _sawImeVisible = false;
        widget.onModeChanged(KeyboardOverlayMode.none);
      }
    });
  }

  double get _shown =>
      Curves.easeOutCubic.transform(_reveal.value.clamp(0.0, 1.0));

  bool get _isCompactImePill =>
      _shownMode == KeyboardOverlayMode.systemIme && !_draftMode;

  void _publishHeight() {
    final notifier = widget.visibleHeight;
    if (notifier == null) return;
    if (SchedulerBinding.instance.schedulerPhase ==
        SchedulerPhase.persistentCallbacks) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _publishHeight();
      });
      return;
    }
    notifier.value = _isCompactImePill ? 0.0 : (_barHeight * _shown);
  }

  void _measureBar(Duration _) {
    if (!mounted) return;
    final height = _isCompactImePill
        ? 0.0
        : (_barKey.currentContext?.size?.height ?? 0.0);
    if (height == _barHeight) return;
    _barHeight = height;
    _publishHeight();
  }

  @override
  void didUpdateWidget(covariant VirtualKeyboardOverlay oldWidget) {
    super.didUpdateWidget(oldWidget);

    if (oldWidget.mode == KeyboardOverlayMode.pcFull &&
        widget.mode != KeyboardOverlayMode.pcFull) {
      _modifierReleaseTimer?.cancel();
      _modifierReleaseTimer = null;
      _releaseAllModifiers();
      _stopVoiceInput(cancel: true);
    }

    if (widget.mode != KeyboardOverlayMode.none) {
      if (_shownMode != widget.mode) {
        setState(() => _shownMode = widget.mode);
      }
      if (!_reveal.isCompleted) {
        if (OsmiumMotion.reduced(context)) {
          _reveal.value = 1;
        } else {
          _reveal.forward();
        }
      }
    } else if (oldWidget.mode != KeyboardOverlayMode.none) {
      _modifierReleaseTimer?.cancel();
      _modifierReleaseTimer = null;
      _releaseAllModifiers();
      _stopVoiceInput(cancel: true);
      _sawImeVisible = false;
      if (_draftMode) {
        _draftMode = false;
      }
      if (OsmiumMotion.reduced(context)) {
        _reveal.value = 0;
      } else {
        _reveal.reverse();
      }
    }

    if (widget.mode == KeyboardOverlayMode.systemIme &&
        oldWidget.mode != KeyboardOverlayMode.systemIme) {
      _sawImeVisible = false;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || widget.mode != KeyboardOverlayMode.systemIme) return;
        if (_draftMode) {
          _imeFocus.requestFocus();
        } else {
          _directIme.open();
        }
      });
    } else if (widget.mode != KeyboardOverlayMode.systemIme &&
        oldWidget.mode == KeyboardOverlayMode.systemIme) {
      _directIme.close();
      _imeFocus.unfocus();
      _draftMode = false;
      _sawImeVisible = false;
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    HardwareKeyboard.instance.removeHandler(_handleHardwareKey);
    _modifierReleaseTimer?.cancel();
    _modifierReleaseTimer = null;
    _voiceSub?.cancel();
    _voiceSub = null;
    if (_voiceListening) {
      unawaited(widget.controller.platformBridge.stopVoiceInput(cancel: true));
    }
    _directIme.close();
    _reveal.dispose();
    _releaseAllModifiers();
    _imeCtrl.dispose();
    _imeFocus.dispose();
    super.dispose();
  }

  // =========================================================================
  // Native Chinese Voice Input + Clean Sentinel-Free Fallback
  // =========================================================================

  Future<void> _toggleLocalChineseVoice() async {
    if (_voiceListening) {
      await _stopVoiceInput(cancel: false);
      return;
    }
    OsmiumHaptics.selection();
    _voiceSub?.cancel();
    _voiceSub = widget.controller.platformBridge.voiceEvents.listen((event) {
      if (!mounted) return;
      final type = (event['type'] ?? '').toString();
      final text = (event['text'] ?? '').toString().trim();
      if (type == 'ready') {
        setState(() {
          _voiceListening = true;
          _voicePartialText = '';
          _voiceFallbackPrompt = false;
        });
      } else if (type == 'partial') {
        setState(() {
          _voiceListening = true;
          _voicePartialText = text;
        });
      } else if (type == 'final') {
        final toSend = text.isNotEmpty ? text : _voicePartialText.trim();
        setState(() {
          _voiceListening = false;
          _voicePartialText = '';
        });
        if (toSend.isNotEmpty) {
          OsmiumHaptics.confirm();
          _emitDirectText(toSend);
          widget.controller.showHintToast('语音已发送：$toSend');
        }
      } else if (type == 'error') {
        final code = (event['code'] ?? '').toString();
        setState(() {
          _voiceListening = false;
          _voicePartialText = '';
        });
        if (code == 'permission_denied' || code == 'mic_denied') {
          widget.controller.showHintToast('请在系统设置允许麦克风与语音识别权限，或改绑电脑听写快捷键');
        } else if (code == 'unavailable') {
          // Graceful fallback to clean zero-sentinel staging input box
          setState(() => _voiceFallbackPrompt = true);
          _openCleanDraftDictation();
        } else if (code == 'no_speech') {
          widget.controller.showHintToast('未检测到说话内容');
        }
      }
    });

    setState(() {
      _voiceListening = true;
      _voicePartialText = '';
      _voiceFallbackPrompt = false;
    });
    final ok = await widget.controller.platformBridge.startVoiceInput(
      locale: 'zh-CN',
    );
    if (!ok && mounted) {
      setState(() {
        _voiceListening = false;
        _voiceFallbackPrompt = true;
      });
      _openCleanDraftDictation();
    }
  }

  Future<void> _stopVoiceInput({required bool cancel}) async {
    if (!_voiceListening) return;
    final pending = _voicePartialText.trim();
    setState(() {
      _voiceListening = false;
      if (cancel) _voicePartialText = '';
    });
    await widget.controller.platformBridge.stopVoiceInput(cancel: cancel);
    if (!cancel && pending.isNotEmpty && mounted) {
      // Wait briefly for native final callback; if platform didn't emit final, commit cached partial cleanly.
      Future<void>.delayed(const Duration(milliseconds: 520), () {
        if (!mounted || _voicePartialText.isEmpty) return;
        final fallback = _voicePartialText.trim();
        setState(() => _voicePartialText = '');
        if (fallback.isNotEmpty) {
          _emitDirectText(fallback);
        }
      });
    }
  }

  void _openCleanDraftDictation() {
    if (!_draftMode) {
      _toggleDraftMode();
    }
    widget.controller.showHintToast('已打开纯净听写框（无零宽字符干扰，可用系统语音输入后一键发送）');
  }

  void _toggleDraftMode() {
    OsmiumHaptics.selection();
    final next = !_draftMode;
    setState(() => _draftMode = next);
    if (next) {
      _directIme.close();
      if (widget.mode != KeyboardOverlayMode.systemIme) {
        widget.onModeChanged(KeyboardOverlayMode.systemIme);
      }
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted &&
            widget.mode == KeyboardOverlayMode.systemIme &&
            _draftMode) {
          _imeFocus.requestFocus();
        }
      });
    } else {
      _imeFocus.unfocus();
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted &&
            widget.mode == KeyboardOverlayMode.systemIme &&
            !_draftMode) {
          _directIme.open();
        }
      });
    }
  }

  void _emitDirectText(String text) {
    if (text.isEmpty) return;
    final normalized = text.replaceAll('\r\n', '\n').replaceAll('\r', '\n');
    final parts = normalized.split('\n');
    for (var i = 0; i < parts.length; i++) {
      final chunk = parts[i];
      if (chunk.isNotEmpty) {
        if ((_ctrlSticky || _altSticky || _winSticky) && chunk.length == 1) {
          final spec = WinKeys.byLabel[chunk.toUpperCase()];
          if (spec != null) {
            _tapPcKey(spec);
          } else {
            widget.controller.sendUnicodeText(chunk);
          }
        } else {
          widget.controller.sendUnicodeText(chunk);
        }
      }
      if (i < parts.length - 1) {
        _tapPcKey(WinKeys.enter);
      }
    }
  }

  // =========================================================================
  // Key Press, Hold, Repeat, Modifiers & Custom Special Buttons
  // =========================================================================

  void _toggleComboMode() {
    OsmiumHaptics.selection();
    setState(() {
      _comboMode = !_comboMode;
      if (!_comboMode) {
        _modifierReleaseTimer?.cancel();
        _modifierReleaseTimer = null;
        _releaseAllModifiers();
      }
    });
  }

  void _onModifierDown(String name, WinKeySpec spec) {
    OsmiumHaptics.selection();
    if (_comboMode) {
      _modifierReleaseTimer?.cancel();
      _modifierReleaseTimer = null;
      setState(() {
        switch (name) {
          case 'ctrl':
            _ctrlSticky = !_ctrlSticky;
            widget.controller.sendKey(spec, _ctrlSticky);
            break;
          case 'alt':
            _altSticky = !_altSticky;
            widget.controller.sendKey(spec, _altSticky);
            break;
          case 'shift':
            _shiftSticky = !_shiftSticky;
            widget.controller.sendKey(spec, _shiftSticky);
            break;
          case 'win':
            _winSticky = !_winSticky;
            widget.controller.sendKey(spec, _winSticky);
            break;
        }
      });
      return;
    }

    // Physical hold mode: push modifier down immediately & hold until finger lifts!
    widget.controller.sendKey(spec, true);
    setState(() {
      switch (name) {
        case 'ctrl':
          _ctrlHeld = true;
          break;
        case 'alt':
          _altHeld = true;
          break;
        case 'shift':
          _shiftHeld = true;
          break;
        case 'win':
          _winHeld = true;
          break;
      }
    });
  }

  void _onModifierUp(String name, WinKeySpec spec) {
    if (_comboMode) return;
    widget.controller.sendKey(spec, false);
    if (!mounted) return;
    setState(() {
      switch (name) {
        case 'ctrl':
          _ctrlHeld = false;
          break;
        case 'alt':
          _altHeld = false;
          break;
        case 'shift':
          _shiftHeld = false;
          break;
        case 'win':
          _winHeld = false;
          break;
      }
    });
  }

  void _releaseAllModifiers() {
    if (_ctrlSticky || _ctrlHeld) {
      widget.controller.sendKey(WinKeys.lCtrl, false);
      widget.controller.sendKey(WinKeys.rCtrl, false);
    }
    if (_altSticky || _altHeld) {
      widget.controller.sendKey(WinKeys.lAlt, false);
      widget.controller.sendKey(WinKeys.rAlt, false);
    }
    if (_shiftSticky || _shiftHeld) {
      widget.controller.sendKey(WinKeys.lShift, false);
      widget.controller.sendKey(WinKeys.rShift, false);
    }
    if (_winSticky || _winHeld) {
      widget.controller.sendKey(WinKeys.lWin, false);
    }
    _ctrlSticky = false;
    _altSticky = false;
    _shiftSticky = false;
    _winSticky = false;
    _ctrlHeld = false;
    _altHeld = false;
    _shiftHeld = false;
    _winHeld = false;
  }

  void _scheduleStickyReleaseIfNeeded() {
    if (_ctrlSticky || _altSticky || _shiftSticky || _winSticky) {
      _modifierReleaseTimer?.cancel();
      _modifierReleaseTimer = Timer(const Duration(milliseconds: 60), () {
        _modifierReleaseTimer = null;
        if (mounted) {
          setState(_releaseAllModifiers);
        }
      });
    }
  }

  void _tapPcKey(WinKeySpec key) {
    if (key.vk == WinKeys.enter.vk) {
      OsmiumHaptics.confirm();
    } else {
      OsmiumHaptics.selection();
    }
    widget.controller.tapKey(key);
    if (key.vk == WinKeys.capsLock.vk) {
      setState(() => _optimisticCapsLock = !_optimisticCapsLock);
    }
    _scheduleStickyReleaseIfNeeded();
  }

  void _onHoldKeyDown(WinKeySpec key) {
    if (key.vk == WinKeys.enter.vk) {
      OsmiumHaptics.confirm();
    } else {
      OsmiumHaptics.selection();
    }
    widget.controller.sendKey(key, true);
    if (key.vk == WinKeys.capsLock.vk) {
      setState(() => _optimisticCapsLock = !_optimisticCapsLock);
    }
  }

  void _onHoldKeyRepeat(WinKeySpec key) {
    // Windows SendInput does not generate hardware typematic repeat on its own,
    // so repeating KeyDown while held delivers authentic OS-rate hold/repeat
    // (continuous Backspace deletion, cursor movement, typing, and sustained hold).
    widget.controller.sendKey(key, true);
  }

  void _onHoldKeyUp(WinKeySpec key) {
    widget.controller.sendKey(key, false);
    _scheduleStickyReleaseIfNeeded();
  }

  void _toggleHostChineseEnglish() {
    OsmiumHaptics.selection();
    // Standard Windows Chinese IME toggle (single Shift tap)
    widget.controller.tapKey(WinKeys.lShift);
    setState(() {
      _optimisticChineseMode = !_optimisticChineseMode;
    });
  }

  void _executeSpecialComboTap(CustomKeyCombo combo) {
    switch (combo.actionType) {
      case CustomButtonActionType.localChineseVoice:
        unawaited(_toggleLocalChineseVoice());
        return;
      case CustomButtonActionType.pcVoiceTyping:
        OsmiumHaptics.selection();
        widget.controller.sendCombo([WinKeys.lWin, WinKeys.byLabel['H']!]);
        widget.controller.showHintToast('已触发电脑语音听写 (Win+H)');
        return;
      case CustomButtonActionType.systemAction:
        OsmiumHaptics.selection();
        switch (combo.specialActionId) {
          case 'toggleIme':
            _toggleHostChineseEnglish();
            break;
          case 'switchLayout':
            widget.controller.sendCombo([WinKeys.lWin, WinKeys.space]);
            break;
          case 'screenshot':
            widget.controller.sendCombo([
              WinKeys.lWin,
              WinKeys.lShift,
              WinKeys.byLabel['S']!,
            ]);
            break;
          case 'showDesktop':
            widget.controller.sendCombo([WinKeys.lWin, WinKeys.byLabel['D']!]);
            break;
          case 'taskManager':
            widget.controller.sendSystemAction(2);
            break;
          case 'lockScreen':
            widget.controller.sendSystemAction(3);
            break;
          case 'paste':
            widget.controller.sendCombo([
              WinKeys.lCtrl,
              WinKeys.byLabel['V']!,
            ]);
            break;
        }
        return;
      case CustomButtonActionType.keyCombo:
        // Handled via press-and-hold on _CustomButtonChip!
        final keys = combo.resolveKeys();
        if (keys.isNotEmpty) {
          OsmiumHaptics.selection();
          widget.controller.sendCombo(keys);
        }
        return;
    }
  }

  void _submitImeText() {
    final text = _imeCtrl.text;
    if (text.isNotEmpty) {
      OsmiumHaptics.confirm();
      _emitDirectText(text);
      _imeCtrl.clear();
    }
  }

  // =========================================================================
  // Build
  // =========================================================================

  @override
  Widget build(BuildContext context) {
    WidgetsBinding.instance.addPostFrameCallback(_measureBar);
    if (_shownMode == KeyboardOverlayMode.none) return const SizedBox.shrink();

    final hostListenable = widget.signals?.hostStatus;
    if (hostListenable != null) {
      return ValueListenableBuilder<HostSessionStatusDto>(
        valueListenable: hostListenable,
        builder: (context, _, _) => _buildKeyboardShell(context),
      );
    }
    return _buildKeyboardShell(context);
  }

  Widget _buildKeyboardShell(BuildContext context) {
    final bottomInset = MediaQuery.viewInsetsOf(context).bottom;
    final bottomPad = MediaQuery.paddingOf(context).bottom;
    final rightPad = MediaQuery.paddingOf(context).right;
    final isIme = _shownMode == KeyboardOverlayMode.systemIme;

    final ui = (widget.layout ?? DeviceLayoutResolver.of(context)).ui;
    final isLarge = ui.isLargeUi;
    final currentAsPref = isIme
        ? PreferredKeyboardType.systemIme
        : PreferredKeyboardType.pcVirtual;
    final isCurrentDefault = widget.preferredKeyboardType == currentAsPref;

    // Minimalist floating corner pill while system IME is active.
    if (isIme && !_draftMode) {
      return AnimatedBuilder(
        animation: _reveal,
        builder: (context, child) {
          return Positioned(
            right: math.max(rightPad, isLarge ? 14.0 : 8.0),
            bottom: bottomInset + (isLarge ? 10.0 : 6.0),
            child: IgnorePointer(
              ignoring: widget.mode == KeyboardOverlayMode.none || _shown < 0.05,
              child: Opacity(
                opacity: _shown.clamp(0.0, 1.0),
                child: Transform.translate(
                  offset: Offset(0, (1 - _shown) * 16),
                  child: child,
                ),
              ),
            ),
          );
        },
        child: Material(
          color: Colors.transparent,
          child: Container(
            padding: EdgeInsets.symmetric(
              horizontal: isLarge ? 10 : 6,
              vertical: isLarge ? 6 : 4,
            ),
            decoration: BoxDecoration(
              color: Color.fromRGBO(
                13,
                17,
                25,
                (widget.opacity * 0.86).clamp(0.55, 0.88),
              ),
              borderRadius: BorderRadius.circular(isLarge ? 22 : 18),
              border: Border.all(
                color: OsmiumColors.sessionGlassBorder,
                width: 0.8,
              ),
              boxShadow: const [
                BoxShadow(
                  color: Color(0x4D000000),
                  blurRadius: 10,
                  offset: Offset(0, 3),
                ),
              ],
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                GestureDetector(
                  key: const ValueKey<String>('imeVoiceBtn'),
                  behavior: HitTestBehavior.opaque,
                  onTap: () => unawaited(_toggleLocalChineseVoice()),
                  child: Container(
                    padding: EdgeInsets.symmetric(
                      horizontal: isLarge ? 10 : 8,
                      vertical: isLarge ? 8 : 5,
                    ),
                    decoration: BoxDecoration(
                      color: _voiceListening
                          ? const Color(0xFFEF4444).withValues(alpha: 0.28)
                          : Colors.white.withValues(alpha: 0.10),
                      borderRadius: BorderRadius.circular(isLarge ? 16 : 13),
                    ),
                    child: Icon(
                      _voiceListening ? Icons.stop_rounded : Icons.mic_rounded,
                      size: isLarge ? 18 : 15,
                      color: _voiceListening
                          ? const Color(0xFFFCA5A5)
                          : Colors.white,
                    ),
                  ),
                ),
                SizedBox(width: isLarge ? 6 : 4),
                GestureDetector(
                  key: const ValueKey<String>('imeSwitchToPcBtn'),
                  behavior: HitTestBehavior.opaque,
                  onTap: () {
                    OsmiumHaptics.selection();
                    widget.onModeChanged(KeyboardOverlayMode.pcFull);
                  },
                  child: Container(
                    padding: EdgeInsets.symmetric(
                      horizontal: isLarge ? 14 : 10,
                      vertical: isLarge ? 8 : 5,
                    ),
                    decoration: BoxDecoration(
                      color: OsmiumColors.accentOnGlass.withValues(alpha: 0.24),
                      borderRadius: BorderRadius.circular(isLarge ? 16 : 13),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          Icons.keyboard_rounded,
                          size: isLarge ? 18 : 14,
                          color: OsmiumColors.accentOnGlass,
                        ),
                        SizedBox(width: isLarge ? 6 : 5),
                        Text(
                          '切到电脑键盘',
                          style: TextStyle(
                            fontFamily: OsmiumTheme.fontFamily,
                            fontSize: isLarge ? 14 : 12,
                            fontWeight: FontWeight.w600,
                            color: OsmiumColors.accentOnGlass,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                if (widget.onPreferredKeyboardTypeChanged != null) ...[
                  SizedBox(width: isLarge ? 6 : 4),
                  GestureDetector(
                    key: const ValueKey<String>('vkSetDefaultBtn'),
                    behavior: HitTestBehavior.opaque,
                    onTap: () {
                      OsmiumHaptics.selection();
                      widget.onPreferredKeyboardTypeChanged!(
                        isCurrentDefault
                            ? PreferredKeyboardType.pcVirtual
                            : PreferredKeyboardType.systemIme,
                      );
                    },
                    child: Container(
                      padding: EdgeInsets.symmetric(
                        horizontal: isLarge ? 11 : 8,
                        vertical: isLarge ? 8 : 5,
                      ),
                      decoration: BoxDecoration(
                        color: isCurrentDefault
                            ? Colors.white.withValues(alpha: 0.12)
                            : OsmiumColors.accentOnGlass.withValues(alpha: 0.16),
                        borderRadius: BorderRadius.circular(isLarge ? 16 : 13),
                      ),
                      child: Text(
                        isCurrentDefault
                            ? '默认:${widget.layout?.deviceNoun ?? PlatformInfo.deviceShortNoun}'
                            : '设为默认',
                        style: TextStyle(
                          fontFamily: OsmiumTheme.fontFamily,
                          fontSize: isLarge ? 13 : 11,
                          fontWeight: FontWeight.w600,
                          color: isCurrentDefault
                              ? Colors.white70
                              : OsmiumColors.accentOnGlass,
                        ),
                      ),
                    ),
                  ),
                ],
                SizedBox(width: isLarge ? 6 : 4),
                GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: () {
                    OsmiumHaptics.selection();
                    widget.onModeChanged(KeyboardOverlayMode.none);
                  },
                  child: Padding(
                    padding: EdgeInsets.symmetric(
                      horizontal: isLarge ? 10 : 6,
                      vertical: isLarge ? 8 : 4,
                    ),
                    child: Icon(
                      Icons.keyboard_hide_rounded,
                      size: isLarge ? 22 : 16,
                      color: Colors.white70,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    }

    // Expanded PC keyboard panel (or clean sentinel-free dictation/draft box).
    return AnimatedBuilder(
      animation: _reveal,
      builder: (context, child) {
        return Positioned(
          left: 0,
          right: 0,
          bottom: isIme ? bottomInset : 0.0,
          child: IgnorePointer(
            ignoring: widget.mode == KeyboardOverlayMode.none || _shown < 0.05,
            child: RepaintBoundary(
              child: FractionalTranslation(
                translation: Offset(0, 1 - _shown),
                child: child,
              ),
            ),
          ),
        );
      },
      child: Material(
        key: _barKey,
        color: Colors.transparent,
        child: Container(
          padding: EdgeInsets.only(
            bottom: isIme ? (isLarge ? 10 : 6) : bottomPad + (isLarge ? 10 : 6),
            top: isLarge ? 8 : 6,
            left: isLarge ? 12 : 6,
            right: isLarge ? 12 : 6,
          ),
          decoration: BoxDecoration(
            color: Color.fromRGBO(
              13,
              17,
              25,
              (widget.opacity * 0.90).clamp(0.62, 0.92),
            ),
            border: Border(
              top: BorderSide(
                color: OsmiumColors.sessionGlassBorder,
                width: 0.75,
              ),
            ),
          ),
          child: Center(
            child: ConstrainedBox(
              constraints: BoxConstraints(
                maxWidth: isLarge ? 1160 : double.infinity,
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  _buildTopUtilityBar(
                    ui: ui,
                    isIme: isIme,
                    isLarge: isLarge,
                    currentAsPref: currentAsPref,
                    isCurrentDefault: isCurrentDefault,
                  ),
                  if (_voiceListening) ...[
                    SizedBox(height: isLarge ? 7 : 5),
                    _buildLiveVoiceBanner(isLarge),
                  ],
                  if (isIme && _draftMode) ...[
                    SizedBox(height: isLarge ? 8 : 6),
                    _buildDraftDictationBar(ui, isLarge),
                  ] else if (!isIme) ...[
                    SizedBox(height: isLarge ? 7 : 5),
                    switch (_activeTab) {
                      _PcPanelTab.qwerty => _buildPhysicalAnsiKeyboard(ui),
                      _PcPanelTab.arrows => _buildArrowsNavigationPanel(ui),
                      _PcPanelTab.numpad => _buildNumpadPanel(ui),
                      _PcPanelTab.touchpad => _buildMiniTouchpadPanel(ui),
                    },
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildTopUtilityBar({
    required DeviceUiMetrics ui,
    required bool isIme,
    required bool isLarge,
    required PreferredKeyboardType currentAsPref,
    required bool isCurrentDefault,
  }) {
    final zhMode = _effectiveChineseMode;
    final capsOn = _effectiveCapsLock;

    return SizedBox(
      height: ui.pcModBarHeight,
      child: Row(
        children: [
          if (!isIme) ...[
            // Live Host IME language state indicator + 1-tap toggle
            GestureDetector(
              key: const ValueKey<String>('vkImeStateBtn'),
              behavior: HitTestBehavior.opaque,
              onTap: _toggleHostChineseEnglish,
              child: Container(
                margin: EdgeInsets.only(right: isLarge ? 6 : 4),
                padding: EdgeInsets.symmetric(
                  horizontal: isLarge ? 10 : 7,
                  vertical: isLarge ? 5 : 4,
                ),
                decoration: BoxDecoration(
                  color: zhMode
                      ? const Color(0xFF2B6DF8).withValues(alpha: 0.30)
                      : Colors.white.withValues(alpha: 0.10),
                  borderRadius: BorderRadius.circular(isLarge ? 9 : 7),
                  border: Border.all(
                    color: zhMode
                        ? const Color(0xFF7CB0FF).withValues(alpha: 0.65)
                        : OsmiumColors.sessionGlassHairline,
                    width: 0.85,
                  ),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      zhMode ? '中' : 'EN',
                      style: TextStyle(
                        fontFamily: OsmiumTheme.fontFamily,
                        fontSize: isLarge ? 13 : 11.5,
                        fontWeight: FontWeight.w700,
                        color: zhMode
                            ? const Color(0xFFD6E6FF)
                            : Colors.white.withValues(alpha: 0.88),
                      ),
                    ),
                    if (capsOn) ...[
                      const SizedBox(width: 4),
                      Container(
                        width: 6,
                        height: 6,
                        decoration: const BoxDecoration(
                          color: Color(0xFF4ADE80),
                          shape: BoxShape.circle,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),

            // Switchable Sub-Panels right in Top Bar: Keyboard / Arrows / Numpad / Touchpad
            _panelTabBtn(
              key: const ValueKey<String>('vkTabQwerty'),
              icon: Icons.keyboard_alt_outlined,
              tooltip: '主键盘',
              active: _activeTab == _PcPanelTab.qwerty,
              large: isLarge,
              onTap: () => setState(() => _activeTab = _PcPanelTab.qwerty),
            ),
            _panelTabBtn(
              key: const ValueKey<String>('vkTabArrows'),
              icon: Icons.open_with_rounded,
              tooltip: '方向与导航键',
              active: _activeTab == _PcPanelTab.arrows,
              large: isLarge,
              onTap: () => setState(() => _activeTab = _PcPanelTab.arrows),
            ),
            _panelTabBtn(
              key: const ValueKey<String>('vkTabNumpad'),
              icon: Icons.dialpad_rounded,
              tooltip: '数字小键盘',
              active: _activeTab == _PcPanelTab.numpad,
              large: isLarge,
              onTap: () => setState(() => _activeTab = _PcPanelTab.numpad),
            ),
            _panelTabBtn(
              key: const ValueKey<String>('vkTabTouchpad'),
              icon: Icons.touch_app_rounded,
              tooltip: '迷你触控板',
              active: _activeTab == _PcPanelTab.touchpad,
              large: isLarge,
              onTap: () => setState(() => _activeTab = _PcPanelTab.touchpad),
            ),

            // Sticky combo mode toggle
            GestureDetector(
              key: const ValueKey<String>('vkComboToggleBtn'),
              behavior: HitTestBehavior.opaque,
              onTap: _toggleComboMode,
              child: Container(
                margin: EdgeInsets.only(right: isLarge ? 6 : 4),
                padding: EdgeInsets.symmetric(
                  horizontal: isLarge ? 9 : 6,
                  vertical: isLarge ? 5 : 4,
                ),
                decoration: BoxDecoration(
                  color: _comboMode
                      ? OsmiumColors.accentOnGlass.withValues(alpha: 0.28)
                      : Colors.white.withValues(alpha: 0.08),
                  borderRadius: BorderRadius.circular(isLarge ? 9 : 7),
                  border: Border.all(
                    color: _comboMode
                        ? OsmiumColors.accentOnGlass
                        : OsmiumColors.sessionGlassHairline,
                    width: 0.85,
                  ),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      _comboMode
                          ? Icons.check_box_rounded
                          : Icons.check_box_outline_blank_rounded,
                      size: isLarge ? 16 : 14,
                      color: _comboMode
                          ? OsmiumColors.accentOnGlass
                          : Colors.white70,
                    ),
                    const SizedBox(width: 3),
                    Text(
                      '组合',
                      style: TextStyle(
                        fontFamily: OsmiumTheme.fontFamily,
                        fontSize: isLarge ? 12.5 : 11,
                        fontWeight: FontWeight.w600,
                        color: _comboMode
                            ? OsmiumColors.accentOnGlass
                            : Colors.white70,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],

          // Horizontally scrollable Custom Special / Voice / Unlimited Combo Buttons
          Expanded(
            child: ListView(
              scrollDirection: Axis.horizontal,
              children: [
                for (final combo in widget.customCombos)
                  _CustomButtonChip(
                    key: ValueKey<String>('vkCustomBtn_${combo.id}'),
                    combo: combo,
                    large: isLarge,
                    active: combo.actionType ==
                            CustomButtonActionType.localChineseVoice &&
                        _voiceListening,
                    onKeyComboDown: combo.actionType ==
                            CustomButtonActionType.keyCombo
                        ? () {
                            final keys = combo.resolveKeys();
                            if (keys.isEmpty) return;
                            OsmiumHaptics.selection();
                            for (final k in keys) {
                              widget.controller.sendKey(k, true);
                            }
                          }
                        : null,
                    onKeyComboUp: combo.actionType ==
                            CustomButtonActionType.keyCombo
                        ? () {
                            final keys = combo.resolveKeys();
                            for (var i = keys.length - 1; i >= 0; i--) {
                              widget.controller.sendKey(keys[i], false);
                            }
                          }
                        : null,
                    onSpecialTap: combo.actionType !=
                            CustomButtonActionType.keyCombo
                        ? () => _executeSpecialComboTap(combo)
                        : null,
                  ),
                if (widget.onCustomCombosChanged != null) ...[
                  _KeyChip(
                    key: const ValueKey<String>('vkAddComboBtn'),
                    label: '+ 按钮',
                    accent: true,
                    large: isLarge,
                    onTap: () => _openComboEditor(),
                  ),
                  _KeyChip(
                    key: const ValueKey<String>('vkManageCombosBtn'),
                    icon: Icons.edit_outlined,
                    label: '',
                    large: isLarge,
                    margin: EdgeInsets.zero,
                    onTap: _openComboManagerSheet,
                  ),
                ],
              ],
            ),
          ),

          if (widget.onPreferredKeyboardTypeChanged != null)
            _KeyChip(
              key: const ValueKey<String>('vkSetDefaultBtn'),
              label: isCurrentDefault
                  ? (isIme
                        ? '默认:${widget.layout?.deviceNoun ?? PlatformInfo.deviceShortNoun}'
                        : '默认:电脑')
                  : '设为默认',
              active: isCurrentDefault,
              large: isLarge,
              margin: EdgeInsets.only(left: isLarge ? 6 : 4),
              onTap: () {
                OsmiumHaptics.selection();
                widget.onPreferredKeyboardTypeChanged!(currentAsPref);
              },
            ),
          _KeyChip(
            key: const ValueKey<String>('vkSwitchModeBtn'),
            label: isIme
                ? '电脑键盘'
                : (widget.layout?.systemKeyboardShortLabel ??
                      PlatformInfo.systemKeyboardShortLabel),
            accent: true,
            large: isLarge,
            margin: EdgeInsets.only(left: isLarge ? 6 : 4),
            onTap: () {
              if (isIme) {
                _draftMode = false;
                widget.onModeChanged(KeyboardOverlayMode.pcFull);
              } else {
                widget.onModeChanged(KeyboardOverlayMode.systemIme);
              }
            },
          ),
          _KeyChip(
            label: '待发',
            active: _draftMode,
            large: isLarge,
            margin: EdgeInsets.only(left: isLarge ? 6 : 4),
            onTap: _toggleDraftMode,
          ),
          _KeyChip(
            label: '收起',
            large: isLarge,
            margin: EdgeInsets.only(left: isLarge ? 6 : 4),
            onTap: () => widget.onModeChanged(KeyboardOverlayMode.none),
          ),
        ],
      ),
    );
  }

  Widget _panelTabBtn({
    Key? key,
    required IconData icon,
    required String tooltip,
    required bool active,
    required bool large,
    required VoidCallback onTap,
  }) {
    return Tooltip(
      message: tooltip,
      child: GestureDetector(
        key: key,
        behavior: HitTestBehavior.opaque,
        onTap: () {
          OsmiumHaptics.selection();
          onTap();
        },
        child: Container(
          width: large ? 38 : 30,
          margin: EdgeInsets.only(right: large ? 5 : 3),
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: active
                ? OsmiumColors.accentOnGlass.withValues(alpha: 0.28)
                : Colors.white.withValues(alpha: 0.08),
            borderRadius: BorderRadius.circular(large ? 9 : 7),
            border: Border.all(
              color: active
                  ? OsmiumColors.accentOnGlass
                  : OsmiumColors.sessionGlassHairline,
              width: 0.75,
            ),
          ),
          child: Icon(
            icon,
            size: large ? 19 : 16,
            color: active ? OsmiumColors.accentOnGlass : Colors.white70,
          ),
        ),
      ),
    );
  }

  Widget _buildLiveVoiceBanner(bool isLarge) {
    return Container(
      key: const ValueKey<String>('vkLiveVoiceBanner'),
      padding: EdgeInsets.symmetric(
        horizontal: isLarge ? 12 : 10,
        vertical: isLarge ? 8 : 6,
      ),
      decoration: BoxDecoration(
        color: const Color(0xFFEF4444).withValues(alpha: 0.16),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(
          color: const Color(0xFFF87171).withValues(alpha: 0.45),
          width: 0.85,
        ),
      ),
      child: Row(
        children: [
          Container(
            width: 9,
            height: 9,
            decoration: const BoxDecoration(
              color: Color(0xFFEF4444),
              shape: BoxShape.circle,
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              _voicePartialText.isEmpty
                  ? '正在聆听中文语音… 说完点击「发送」'
                  : _voicePartialText,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontFamily: OsmiumTheme.fontFamily,
                fontSize: isLarge ? 14 : 12.5,
                fontWeight: FontWeight.w600,
                color: Colors.white,
              ),
            ),
          ),
          const SizedBox(width: 8),
          GestureDetector(
            onTap: () => unawaited(_stopVoiceInput(cancel: true)),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
              decoration: BoxDecoration(
                color: Colors.white.withValues(alpha: 0.10),
                borderRadius: BorderRadius.circular(8),
              ),
              child: const Text(
                '取消',
                style: TextStyle(fontSize: 12, color: Colors.white70),
              ),
            ),
          ),
          const SizedBox(width: 6),
          GestureDetector(
            onTap: () => unawaited(_stopVoiceInput(cancel: false)),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 5),
              decoration: BoxDecoration(
                color: OsmiumColors.accentOnGlass,
                borderRadius: BorderRadius.circular(8),
              ),
              child: const Text(
                '发送',
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w700,
                  color: Color(0xFF002438),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildDraftDictationBar(DeviceUiMetrics ui, bool isLarge) {
    return Row(
      children: [
        Expanded(
          child: Container(
            height: ui.pcModBarHeight,
            padding: EdgeInsets.symmetric(horizontal: isLarge ? 14 : 10),
            decoration: BoxDecoration(
              color: Colors.white.withValues(alpha: 0.08),
              borderRadius: BorderRadius.circular(isLarge ? 9 : 7),
              border: Border.all(
                color: OsmiumColors.sessionGlassHairline,
                width: 0.75,
              ),
            ),
            child: TextField(
              controller: _imeCtrl,
              focusNode: _imeFocus,
              autocorrect: false,
              style: TextStyle(
                fontFamily: OsmiumTheme.fontFamily,
                fontSize: isLarge ? 15 : 14,
                color: Colors.white,
              ),
              decoration: InputDecoration(
                border: InputBorder.none,
                isDense: true,
                hintText: _voiceFallbackPrompt
                    ? '纯净听写框：可用系统键盘语音输入后点发送'
                    : '待发内容 / 纯净语音听写',
                hintStyle: TextStyle(
                  color: Colors.white38,
                  fontSize: isLarge ? 14 : 13,
                ),
              ),
              textInputAction: TextInputAction.send,
              onSubmitted: (_) => _submitImeText(),
            ),
          ),
        ),
        SizedBox(width: isLarge ? 8 : 6),
        _ActionPill(
          icon: Icons.backspace_outlined,
          size: ui.pcModBarHeight,
          onTap: () => _tapPcKey(WinKeys.backspace),
        ),
        SizedBox(width: isLarge ? 8 : 6),
        _ActionPill(
          icon: Icons.keyboard_return_rounded,
          size: ui.pcModBarHeight,
          onTap: () => _tapPcKey(WinKeys.enter),
        ),
        SizedBox(width: isLarge ? 8 : 6),
        _ActionPill(
          icon: Icons.send_rounded,
          size: ui.pcModBarHeight,
          primary: true,
          onTap: _submitImeText,
        ),
      ],
    );
  }

  // =========================================================================
  // Panel 1: Authentic Physical 5-Row ANSI PC Keyboard (Live IME + Hold/Repeat)
  // =========================================================================

  Widget _buildPhysicalAnsiKeyboard(DeviceUiMetrics ui) {
    final keyH = ui.pcKeyHeight;
    final keyFont = ui.pcKeyFontSize;
    final rowGap = ui.isLargeUi ? 5.5 : 4.0;
    final colGap = ui.isLargeUi ? 3.0 : 1.8;
    final zhMode = _effectiveChineseMode;
    final zhPunct = _effectiveNativePunctuation;
    final shiftActive = _effectiveShiftVisual;
    final capsOn = _effectiveCapsLock;

    Widget adaptiveKey(
      String baseKey, {
      int flex = 10,
      bool repeatable = true,
      bool accent = false,
      bool active = false,
      Key? widgetKey,
    }) {
      final spec = resolveNamedWinKey(baseKey);
      final resolved = PcKeycapResolver.resolve(
        baseKey,
        chineseMode: zhMode,
        nativePunctuation: zhPunct,
        shiftActive: shiftActive,
        capsLockActive: capsOn,
      );
      return Expanded(
        flex: flex,
        child: Padding(
          padding: EdgeInsets.symmetric(horizontal: colGap),
          child: _HoldablePcKey(
            key: widgetKey ?? ValueKey<String>('pcKey_$baseKey'),
            label: resolved.primary,
            subLabel: ui.isLargeUi ? resolved.secondary : null,
            height: keyH,
            fontSize: keyFont,
            accent: accent,
            active: active,
            repeatable: repeatable,
            onKeyDown: spec != null ? () => _onHoldKeyDown(spec) : null,
            onKeyRepeat: spec != null ? () => _onHoldKeyRepeat(spec) : null,
            onKeyUp: spec != null ? () => _onHoldKeyUp(spec) : null,
          ),
        ),
      );
    }

    Widget modKey({
      required Key widgetKey,
      required String label,
      required String modName,
      required WinKeySpec spec,
      required bool active,
      required int flex,
    }) {
      return Expanded(
        flex: flex,
        child: Padding(
          padding: EdgeInsets.symmetric(horizontal: colGap),
          child: _HoldablePcKey(
            key: widgetKey,
            label: label,
            height: keyH,
            fontSize: keyFont - 1.5,
            active: active,
            repeatable: false,
            onKeyDown: () => _onModifierDown(modName, spec),
            onKeyUp: () => _onModifierUp(modName, spec),
          ),
        ),
      );
    }

    final row1Keys = _fnRow
        ? const [
            'Esc',
            'F1',
            'F2',
            'F3',
            'F4',
            'F5',
            'F6',
            'F7',
            'F8',
            'F9',
            'F10',
            'F11',
            'F12',
          ]
        : const [
            '`',
            '1',
            '2',
            '3',
            '4',
            '5',
            '6',
            '7',
            '8',
            '9',
            '0',
            '-',
            '=',
          ];

    return Column(
      key: const ValueKey<String>('pcAnsiKeyboardGrid'),
      mainAxisSize: MainAxisSize.min,
      children: [
        // Row 1: ` 1..0 - = Backspace (or Esc F1..F12 Del when Fn active)
        Padding(
          padding: EdgeInsets.only(bottom: rowGap),
          child: Row(
            children: [
              for (final k in row1Keys)
                adaptiveKey(k, flex: 10, repeatable: !_fnRow),
              Expanded(
                flex: 16,
                child: Padding(
                  padding: EdgeInsets.symmetric(horizontal: colGap),
                  child: _HoldablePcKey(
                    key: ValueKey<String>(
                      _fnRow ? 'pcKey_Del' : 'pcKey_Backspace',
                    ),
                    label: _fnRow ? 'Del' : '⌫',
                    height: keyH,
                    fontSize: keyFont,
                    repeatable: true,
                    onKeyDown: () => _onHoldKeyDown(
                      _fnRow ? WinKeys.delete : WinKeys.backspace,
                    ),
                    onKeyRepeat: () => _onHoldKeyRepeat(
                      _fnRow ? WinKeys.delete : WinKeys.backspace,
                    ),
                    onKeyUp: () => _onHoldKeyUp(
                      _fnRow ? WinKeys.delete : WinKeys.backspace,
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),

        // Row 2: Tab Q W E R T Y U I O P [ ] \
        Padding(
          padding: EdgeInsets.only(bottom: rowGap),
          child: Row(
            children: [
              Expanded(
                flex: 14,
                child: Padding(
                  padding: EdgeInsets.symmetric(horizontal: colGap),
                  child: _HoldablePcKey(
                    key: const ValueKey<String>('pcKey_Tab'),
                    label: 'Tab',
                    height: keyH,
                    fontSize: keyFont - 1.5,
                    repeatable: true,
                    onKeyDown: () => _onHoldKeyDown(WinKeys.tab),
                    onKeyRepeat: () => _onHoldKeyRepeat(WinKeys.tab),
                    onKeyUp: () => _onHoldKeyUp(WinKeys.tab),
                  ),
                ),
              ),
              for (final k in const [
                'Q',
                'W',
                'E',
                'R',
                'T',
                'Y',
                'U',
                'I',
                'O',
                'P',
                '[',
                ']',
                '\\',
              ])
                adaptiveKey(k, flex: 10),
            ],
          ),
        ),

        // Row 3: Caps A S D F G H J K L ; ' Enter
        Padding(
          padding: EdgeInsets.only(bottom: rowGap),
          child: Row(
            children: [
              Expanded(
                flex: 16,
                child: Padding(
                  padding: EdgeInsets.symmetric(horizontal: colGap),
                  child: _HoldablePcKey(
                    key: const ValueKey<String>('pcKey_CapsLock'),
                    label: 'Caps',
                    height: keyH,
                    fontSize: keyFont - 1.5,
                    active: capsOn,
                    ledOn: capsOn,
                    repeatable: false,
                    onKeyDown: () => _onHoldKeyDown(WinKeys.capsLock),
                    onKeyUp: () => _onHoldKeyUp(WinKeys.capsLock),
                  ),
                ),
              ),
              for (final k in const [
                'A',
                'S',
                'D',
                'F',
                'G',
                'H',
                'J',
                'K',
                'L',
                ';',
                '\'',
              ])
                adaptiveKey(k, flex: 10),
              Expanded(
                flex: 19,
                child: Padding(
                  padding: EdgeInsets.symmetric(horizontal: colGap),
                  child: _HoldablePcKey(
                    key: const ValueKey<String>('pcKey_Enter'),
                    label: zhMode ? '回车' : 'Enter',
                    height: keyH,
                    fontSize: keyFont - 1.0,
                    accent: true,
                    repeatable: true,
                    onKeyDown: () => _onHoldKeyDown(WinKeys.enter),
                    onKeyRepeat: () => _onHoldKeyRepeat(WinKeys.enter),
                    onKeyUp: () => _onHoldKeyUp(WinKeys.enter),
                  ),
                ),
              ),
            ],
          ),
        ),

        // Row 4: Shift Z X C V B N M , . / Shift
        Padding(
          padding: EdgeInsets.only(bottom: rowGap),
          child: Row(
            children: [
              modKey(
                widgetKey: const ValueKey<String>('pcKey_LShift'),
                label: 'Shift',
                modName: 'shift',
                spec: WinKeys.lShift,
                active: _shiftSticky || _shiftHeld,
                flex: 19,
              ),
              for (final k in const [
                'Z',
                'X',
                'C',
                'V',
                'B',
                'N',
                'M',
                ',',
                '.',
                '/',
              ])
                adaptiveKey(k, flex: 10),
              modKey(
                widgetKey: const ValueKey<String>('pcKey_RShift'),
                label: 'Shift',
                modName: 'shift',
                spec: WinKeys.rShift,
                active: _shiftSticky || _shiftHeld,
                flex: 19,
              ),
            ],
          ),
        ),

        // Row 5: Real Physical Bottom Row (ZERO arrows crammed here!)
        Row(
          children: [
            modKey(
              widgetKey: const ValueKey<String>('pcKey_LCtrl'),
              label: 'Ctrl',
              modName: 'ctrl',
              spec: WinKeys.lCtrl,
              active: _ctrlSticky || _ctrlHeld,
              flex: 14,
            ),
            modKey(
              widgetKey: const ValueKey<String>('pcKey_LWin'),
              label: 'Win',
              modName: 'win',
              spec: WinKeys.lWin,
              active: _winSticky || _winHeld,
              flex: 12,
            ),
            modKey(
              widgetKey: const ValueKey<String>('pcKey_LAlt'),
              label: 'Alt',
              modName: 'alt',
              spec: WinKeys.lAlt,
              active: _altSticky || _altHeld,
              flex: 12,
            ),
            Expanded(
              flex: 42,
              child: Padding(
                padding: EdgeInsets.symmetric(horizontal: colGap),
                child: _HoldablePcKey(
                  key: const ValueKey<String>('pcKey_Space'),
                  label: zhMode ? '中文 · 空格' : 'English · Space',
                  height: keyH,
                  fontSize: keyFont - 1.5,
                  repeatable: true,
                  onKeyDown: () => _onHoldKeyDown(WinKeys.space),
                  onKeyRepeat: () => _onHoldKeyRepeat(WinKeys.space),
                  onKeyUp: () => _onHoldKeyUp(WinKeys.space),
                ),
              ),
            ),
            Expanded(
              flex: 13,
              child: Padding(
                padding: EdgeInsets.symmetric(horizontal: colGap),
                child: _HoldablePcKey(
                  key: const ValueKey<String>('pcKey_ImeToggle'),
                  label: zhMode ? '中/英' : 'EN/中',
                  height: keyH,
                  fontSize: keyFont - 2.0,
                  active: zhMode,
                  repeatable: false,
                  onKeyDown: _toggleHostChineseEnglish,
                  onKeyUp: () {},
                ),
              ),
            ),
            modKey(
              widgetKey: const ValueKey<String>('pcKey_RAlt'),
              label: 'Alt',
              modName: 'alt',
              spec: WinKeys.rAlt,
              active: _altSticky || _altHeld,
              flex: 11,
            ),
            Expanded(
              flex: 11,
              child: Padding(
                padding: EdgeInsets.symmetric(horizontal: colGap),
                child: _HoldablePcKey(
                  key: const ValueKey<String>('pcKey_Fn'),
                  label: 'Fn',
                  height: keyH,
                  fontSize: keyFont - 1.5,
                  active: _fnRow,
                  repeatable: false,
                  onKeyDown: () {
                    OsmiumHaptics.selection();
                    setState(() => _fnRow = !_fnRow);
                  },
                  onKeyUp: () {},
                ),
              ),
            ),
            modKey(
              widgetKey: const ValueKey<String>('pcKey_RCtrl'),
              label: 'Ctrl',
              modName: 'ctrl',
              spec: WinKeys.rCtrl,
              active: _ctrlSticky || _ctrlHeld,
              flex: 13,
            ),
          ],
        ),
      ],
    );
  }

  // =========================================================================
  // Panel 2: Spacious Arrows & Navigation Panel (Accessed from Top Bar)
  // =========================================================================

  Widget _buildArrowsNavigationPanel(DeviceUiMetrics ui) {
    final keyH = ui.pcKeyHeight * 1.12;
    final keyFont = ui.pcKeyFontSize;
    final gap = ui.isLargeUi ? 8.0 : 5.0;

    Widget navKey(String label, WinKeySpec spec, {bool accent = false}) {
      return Expanded(
        child: _HoldablePcKey(
          key: ValueKey<String>('navKey_$label'),
          label: label,
          height: keyH,
          fontSize: keyFont,
          accent: accent,
          repeatable: true,
          onKeyDown: () => _onHoldKeyDown(spec),
          onKeyRepeat: () => _onHoldKeyRepeat(spec),
          onKeyUp: () => _onHoldKeyUp(spec),
        ),
      );
    }

    return Container(
      key: const ValueKey<String>('pcArrowsPanel'),
      padding: EdgeInsets.symmetric(vertical: gap * 0.5),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          // Left: Navigation & Editing keys
          Expanded(
            flex: 5,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  children: [
                    navKey('Esc', WinKeys.esc),
                    SizedBox(width: gap),
                    navKey('Home', WinKeys.home),
                    SizedBox(width: gap),
                    navKey('PgUp', WinKeys.pageUp),
                  ],
                ),
                SizedBox(height: gap),
                Row(
                  children: [
                    navKey('Ins', WinKeys.insert),
                    SizedBox(width: gap),
                    navKey('End', WinKeys.end),
                    SizedBox(width: gap),
                    navKey('PgDn', WinKeys.pageDown),
                  ],
                ),
                SizedBox(height: gap),
                Row(
                  children: [
                    navKey('PrtSc', WinKeys.printScreen),
                    SizedBox(width: gap),
                    navKey('Del', WinKeys.delete),
                    SizedBox(width: gap),
                    navKey('⌫', WinKeys.backspace),
                  ],
                ),
              ],
            ),
          ),
          SizedBox(width: gap * 2),
          // Right: Large ergonomic inverted-T Arrows (true hold + repeat)
          Expanded(
            flex: 5,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  children: [
                    const Spacer(),
                    Expanded(
                      flex: 2,
                      child: _HoldablePcKey(
                        key: const ValueKey<String>('navKey_Up'),
                        label: '↑',
                        height: keyH * 1.15,
                        fontSize: keyFont + 4,
                        accent: true,
                        repeatable: true,
                        onKeyDown: () => _onHoldKeyDown(WinKeys.arrowUp),
                        onKeyRepeat: () => _onHoldKeyRepeat(WinKeys.arrowUp),
                        onKeyUp: () => _onHoldKeyUp(WinKeys.arrowUp),
                      ),
                    ),
                    const Spacer(),
                  ],
                ),
                SizedBox(height: gap),
                Row(
                  children: [
                    Expanded(
                      child: _HoldablePcKey(
                        key: const ValueKey<String>('navKey_Left'),
                        label: '←',
                        height: keyH * 1.15,
                        fontSize: keyFont + 4,
                        accent: true,
                        repeatable: true,
                        onKeyDown: () => _onHoldKeyDown(WinKeys.arrowLeft),
                        onKeyRepeat: () => _onHoldKeyRepeat(WinKeys.arrowLeft),
                        onKeyUp: () => _onHoldKeyUp(WinKeys.arrowLeft),
                      ),
                    ),
                    SizedBox(width: gap),
                    Expanded(
                      child: _HoldablePcKey(
                        key: const ValueKey<String>('navKey_Down'),
                        label: '↓',
                        height: keyH * 1.15,
                        fontSize: keyFont + 4,
                        accent: true,
                        repeatable: true,
                        onKeyDown: () => _onHoldKeyDown(WinKeys.arrowDown),
                        onKeyRepeat: () => _onHoldKeyRepeat(WinKeys.arrowDown),
                        onKeyUp: () => _onHoldKeyUp(WinKeys.arrowDown),
                      ),
                    ),
                    SizedBox(width: gap),
                    Expanded(
                      child: _HoldablePcKey(
                        key: const ValueKey<String>('navKey_Right'),
                        label: '→',
                        height: keyH * 1.15,
                        fontSize: keyFont + 4,
                        accent: true,
                        repeatable: true,
                        onKeyDown: () => _onHoldKeyDown(WinKeys.arrowRight),
                        onKeyRepeat: () => _onHoldKeyRepeat(WinKeys.arrowRight),
                        onKeyUp: () => _onHoldKeyUp(WinKeys.arrowRight),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  // =========================================================================
  // Panel 3: Full Desktop Numpad (Accessed from Top Bar)
  // =========================================================================

  Widget _buildNumpadPanel(DeviceUiMetrics ui) {
    final keyH = ui.pcKeyHeight;
    final keyFont = ui.pcKeyFontSize + 1;
    final gap = ui.isLargeUi ? 6.0 : 4.5;

    Widget numKey(
      String label,
      WinKeySpec spec, {
      int flex = 1,
      bool accent = false,
      bool repeatable = true,
    }) {
      return Expanded(
        flex: flex,
        child: _HoldablePcKey(
          key: ValueKey<String>('numKey_$label'),
          label: label,
          height: keyH,
          fontSize: keyFont,
          accent: accent,
          repeatable: repeatable,
          onKeyDown: () => _onHoldKeyDown(spec),
          onKeyRepeat: () => _onHoldKeyRepeat(spec),
          onKeyUp: () => _onHoldKeyUp(spec),
        ),
      );
    }

    return Center(
      child: ConstrainedBox(
        key: const ValueKey<String>('pcNumpadPanel'),
        constraints: BoxConstraints(maxWidth: ui.isLargeUi ? 480 : 380),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              children: [
                numKey('Num', WinKeys.numLock, repeatable: false),
                SizedBox(width: gap),
                numKey('/', WinKeys.numpadDivide),
                SizedBox(width: gap),
                numKey('*', WinKeys.numpadMultiply),
                SizedBox(width: gap),
                numKey('-', WinKeys.numpadSubtract),
              ],
            ),
            SizedBox(height: gap),
            Row(
              children: [
                numKey('7', WinKeys.numpad7),
                SizedBox(width: gap),
                numKey('8', WinKeys.numpad8),
                SizedBox(width: gap),
                numKey('9', WinKeys.numpad9),
                SizedBox(width: gap),
                numKey('+', WinKeys.numpadAdd),
              ],
            ),
            SizedBox(height: gap),
            Row(
              children: [
                numKey('4', WinKeys.numpad4),
                SizedBox(width: gap),
                numKey('5', WinKeys.numpad5),
                SizedBox(width: gap),
                numKey('6', WinKeys.numpad6),
                SizedBox(width: gap),
                numKey('⌫', WinKeys.backspace),
              ],
            ),
            SizedBox(height: gap),
            Row(
              children: [
                numKey('1', WinKeys.numpad1),
                SizedBox(width: gap),
                numKey('2', WinKeys.numpad2),
                SizedBox(width: gap),
                numKey('3', WinKeys.numpad3),
                SizedBox(width: gap),
                numKey('Tab', WinKeys.tab),
              ],
            ),
            SizedBox(height: gap),
            Row(
              children: [
                numKey('0', WinKeys.numpad0, flex: 2),
                SizedBox(width: gap),
                numKey('.', WinKeys.numpadDecimal),
                SizedBox(width: gap),
                numKey('Enter', WinKeys.numpadEnter, accent: true),
              ],
            ),
          ],
        ),
      ),
    );
  }

  // =========================================================================
  // Panel 4: Integrated Mini-Touchpad (Accessed from Top Bar)
  // =========================================================================

  Widget _buildMiniTouchpadPanel(DeviceUiMetrics ui) {
    final totalH = ui.pcKeyHeight * 4.2;
    return _KeyboardMiniTouchpad(
      key: const ValueKey<String>('pcMiniTouchpadPanel'),
      height: totalH,
      controller: widget.controller,
      large: ui.isLargeUi,
    );
  }

  // =========================================================================
  // Custom Button / Unlimited Combo Editor & Manager
  // =========================================================================

  Future<void> _openComboManagerSheet() async {
    final cb = widget.onCustomCombosChanged;
    if (cb == null || !mounted) return;
    await showDialog<void>(
      context: context,
      barrierColor: Colors.black54,
      builder: (ctx) => Dialog(
        backgroundColor: const Color(0xF5121723),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(18),
          side: BorderSide(
            color: OsmiumColors.accentOnGlass.withValues(alpha: 0.35),
          ),
        ),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 420, maxHeight: 460),
          child: Padding(
            padding: const EdgeInsets.all(14),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Icon(
                      Icons.tune_rounded,
                      size: 18,
                      color: OsmiumColors.accentOnGlass,
                    ),
                    const SizedBox(width: 6),
                    const Text(
                      '管理自定义按钮与快捷键',
                      style: TextStyle(
                        fontSize: 14.5,
                        fontWeight: FontWeight.w700,
                        color: Colors.white,
                      ),
                    ),
                    const Spacer(),
                    TextButton(
                      onPressed: () {
                        cb(
                          List<CustomKeyCombo>.unmodifiable(
                            CustomKeyCombo.defaultCombos,
                          ),
                        );
                        Navigator.of(ctx).pop();
                      },
                      child: Text(
                        '恢复默认',
                        style: TextStyle(
                          fontSize: 12,
                          color: OsmiumColors.accentOnGlass,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Flexible(
                  child: ListView.separated(
                    shrinkWrap: true,
                    itemCount: widget.customCombos.length,
                    separatorBuilder: (_, _) => const SizedBox(height: 6),
                    itemBuilder: (_, idx) {
                      final c = widget.customCombos[idx];
                      final icon = c.resolvedIcon;
                      final sub = switch (c.actionType) {
                        CustomButtonActionType.localChineseVoice =>
                          '本机中文语音输入',
                        CustomButtonActionType.pcVoiceTyping =>
                          '电脑语音听写 (Win+H)',
                        CustomButtonActionType.systemAction =>
                          CustomSpecialActions.labelOf(c.specialActionId),
                        CustomButtonActionType.keyCombo =>
                          c.effectiveKeyNames.join(' + '),
                      };
                      return Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 8,
                        ),
                        decoration: BoxDecoration(
                          color: Colors.white.withValues(alpha: 0.06),
                          borderRadius: BorderRadius.circular(11),
                        ),
                        child: Row(
                          children: [
                            if (icon != null) ...[
                              Icon(
                                icon,
                                size: 18,
                                color: OsmiumColors.accentOnGlass,
                              ),
                              const SizedBox(width: 8),
                            ],
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    c.displayLabel,
                                    style: const TextStyle(
                                      fontSize: 13,
                                      fontWeight: FontWeight.w600,
                                      color: Colors.white,
                                    ),
                                  ),
                                  Text(
                                    sub,
                                    style: const TextStyle(
                                      fontSize: 11,
                                      color: Colors.white54,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            IconButton(
                              visualDensity: VisualDensity.compact,
                              icon: const Icon(
                                Icons.edit_rounded,
                                size: 18,
                                color: Colors.white70,
                              ),
                              onPressed: () {
                                Navigator.of(ctx).pop();
                                unawaited(_openComboEditor(existing: c));
                              },
                            ),
                            IconButton(
                              visualDensity: VisualDensity.compact,
                              icon: const Icon(
                                Icons.delete_outline_rounded,
                                size: 18,
                                color: Color(0xFFF87171),
                              ),
                              onPressed: () {
                                final next = List<CustomKeyCombo>.from(
                                  widget.customCombos,
                                )..removeWhere((x) => x.id == c.id);
                                cb(List<CustomKeyCombo>.unmodifiable(next));
                                Navigator.of(ctx).pop();
                              },
                            ),
                          ],
                        ),
                      );
                    },
                  ),
                ),
                const SizedBox(height: 10),
                Row(
                  mainAxisAlignment: MainAxisAlignment.end,
                  children: [
                    TextButton(
                      onPressed: () => Navigator.of(ctx).pop(),
                      child: const Text(
                        '关闭',
                        style: TextStyle(color: Colors.white70),
                      ),
                    ),
                    const SizedBox(width: 6),
                    FilledButton(
                      style: FilledButton.styleFrom(
                        backgroundColor: OsmiumColors.accentOnGlass,
                        foregroundColor: const Color(0xFF002438),
                      ),
                      onPressed: () {
                        Navigator.of(ctx).pop();
                        unawaited(_openComboEditor());
                      },
                      child: const Text('新增自定义按钮'),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _openComboEditor({CustomKeyCombo? existing}) async {
    final cb = widget.onCustomCombosChanged;
    if (cb == null || !mounted) return;
    final res = await showDialog<_ComboEditorResult>(
      context: context,
      barrierColor: Colors.black54,
      builder: (_) => _ComboEditorDialog(
        existing: existing,
        allCombos: widget.customCombos,
      ),
    );
    if (!mounted || res == null) return;
    if (res.restoreDefaults) {
      cb(List<CustomKeyCombo>.unmodifiable(CustomKeyCombo.defaultCombos));
      return;
    }
    final next = List<CustomKeyCombo>.from(widget.customCombos);
    if (res.deleteId != null) {
      next.removeWhere((c) => c.id == res.deleteId);
      cb(List<CustomKeyCombo>.unmodifiable(next));
      return;
    }
    final saved = res.savedCombo;
    if (saved == null) return;
    final idx = next.indexWhere((c) => c.id == saved.id);
    if (idx >= 0) {
      next[idx] = saved;
    } else {
      next.add(saved);
    }
    cb(List<CustomKeyCombo>.unmodifiable(next));
  }
}

// ===========================================================================
// Integrated Mini-Touchpad Widget
// ===========================================================================

class _KeyboardMiniTouchpad extends StatefulWidget {
  const _KeyboardMiniTouchpad({
    super.key,
    required this.height,
    required this.controller,
    required this.large,
  });

  final double height;
  final RemoteSessionController controller;
  final bool large;

  @override
  State<_KeyboardMiniTouchpad> createState() => _KeyboardMiniTouchpadState();
}

class _KeyboardMiniTouchpadState extends State<_KeyboardMiniTouchpad> {
  final Map<int, Offset> _pointers = {};
  int _maxPointers = 0;
  double _totalMove = 0;
  int _downMs = 0;
  double _scrollAcc = 0;

  @override
  Widget build(BuildContext context) {
    final btnH = widget.large ? 38.0 : 34.0;
    final padH = math.max(96.0, widget.height - btnH - 8);

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Listener(
          behavior: HitTestBehavior.opaque,
          onPointerDown: (e) {
            if (_pointers.isEmpty) {
              _maxPointers = 0;
              _totalMove = 0;
              _scrollAcc = 0;
              _downMs = DateTime.now().millisecondsSinceEpoch;
            }
            _pointers[e.pointer] = e.localPosition;
            _maxPointers = math.max(_maxPointers, _pointers.length);
          },
          onPointerMove: (e) {
            final prev = _pointers[e.pointer];
            _pointers[e.pointer] = e.localPosition;
            if (prev == null) return;
            final delta = e.localPosition - prev;
            _totalMove += delta.distance;
            if (_pointers.length == 1) {
              widget.controller.sendRelativeMouse(
                delta.dx * 1.45,
                delta.dy * 1.45,
              );
            } else if (_pointers.length >= 2) {
              _scrollAcc += delta.dy;
              if (_scrollAcc.abs() >= 10) {
                final steps = (_scrollAcc / 10).truncate();
                _scrollAcc -= steps * 10;
                widget.controller.sendMouseWheel(dy: steps * 120);
              }
            }
          },
          onPointerUp: (e) {
            _pointers.remove(e.pointer);
            if (_pointers.isEmpty) {
              final elapsed = DateTime.now().millisecondsSinceEpoch - _downMs;
              if (_totalMove < 10 && elapsed < 260) {
                OsmiumHaptics.selection();
                widget.controller.sendMouseClick(_maxPointers >= 2 ? 3 : 1);
              }
            }
          },
          onPointerCancel: (e) {
            _pointers.remove(e.pointer);
          },
          child: Container(
            height: padH,
            width: double.infinity,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: Colors.white.withValues(alpha: 0.06),
              borderRadius: BorderRadius.circular(12),
              border: Border.all(
                color: OsmiumColors.sessionGlassHairline,
                width: 0.85,
              ),
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  Icons.touch_app_outlined,
                  size: 24,
                  color: Colors.white.withValues(alpha: 0.28),
                ),
                const SizedBox(height: 4),
                Text(
                  '单指移动 · 轻点左键 · 双指轻点右键 / 上下滚轮',
                  style: TextStyle(
                    fontFamily: OsmiumTheme.fontFamily,
                    fontSize: widget.large ? 12.5 : 11,
                    color: Colors.white.withValues(alpha: 0.42),
                  ),
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 6),
        Row(
          children: [
            Expanded(
              flex: 4,
              child: _HoldablePcKey(
                key: const ValueKey<String>('miniPadLeftBtn'),
                label: '左键（可按住拖拽）',
                height: btnH,
                fontSize: widget.large ? 13 : 11.5,
                repeatable: false,
                onKeyDown: () {
                  OsmiumHaptics.selection();
                  widget.controller.sendMouseButton(1, true);
                },
                onKeyUp: () => widget.controller.sendMouseButton(1, false),
              ),
            ),
            const SizedBox(width: 6),
            Expanded(
              flex: 2,
              child: _HoldablePcKey(
                key: const ValueKey<String>('miniPadMiddleBtn'),
                label: '中键',
                height: btnH,
                fontSize: widget.large ? 13 : 11.5,
                repeatable: false,
                onKeyDown: () {
                  OsmiumHaptics.selection();
                  widget.controller.sendMouseButton(2, true);
                },
                onKeyUp: () => widget.controller.sendMouseButton(2, false),
              ),
            ),
            const SizedBox(width: 6),
            Expanded(
              flex: 4,
              child: _HoldablePcKey(
                key: const ValueKey<String>('miniPadRightBtn'),
                label: '右键',
                height: btnH,
                fontSize: widget.large ? 13 : 11.5,
                repeatable: false,
                onKeyDown: () {
                  OsmiumHaptics.selection();
                  widget.controller.sendMouseButton(3, true);
                },
                onKeyUp: () => widget.controller.sendMouseButton(3, false),
              ),
            ),
          ],
        ),
      ],
    );
  }
}

// ===========================================================================
// Unrestricted Custom Button & Combo Editor Dialog (Icons + Unlimited Keys!)
// ===========================================================================

class _ComboEditorResult {
  const _ComboEditorResult({
    this.savedCombo,
    this.deleteId,
    this.restoreDefaults = false,
  });

  final CustomKeyCombo? savedCombo;
  final String? deleteId;
  final bool restoreDefaults;
}

class _ComboEditorDialog extends StatefulWidget {
  const _ComboEditorDialog({
    required this.existing,
    required this.allCombos,
  });

  final CustomKeyCombo? existing;
  final List<CustomKeyCombo> allCombos;

  @override
  State<_ComboEditorDialog> createState() => _ComboEditorDialogState();
}

class _ComboEditorDialogState extends State<_ComboEditorDialog> {
  static const List<String> _modKeys = [
    'Ctrl', 'Win', 'Alt', 'Shift', 'RCtrl', 'RWin', 'RAlt', 'RShift',
  ];
  static const List<String> _funcKeys = [
    'Esc', 'Tab', 'Caps', 'Space', 'Enter', 'Backspace', 'Del', 'Ins', 'PrtSc',
    'F1', 'F2', 'F3', 'F4', 'F5', 'F6', 'F7', 'F8', 'F9', 'F10', 'F11', 'F12',
    'Up', 'Down', 'Left', 'Right', 'Home', 'End', 'PgUp', 'PgDn',
  ];
  static const List<String> _alphaNumKeys = [
    'A', 'B', 'C', 'D', 'E', 'F', 'G', 'H', 'I', 'J', 'K', 'L', 'M',
    'N', 'O', 'P', 'Q', 'R', 'S', 'T', 'U', 'V', 'W', 'X', 'Y', 'Z',
    '1', '2', '3', '4', '5', '6', '7', '8', '9', '0',
    '`', '-', '=', '[', ']', '\\', ';', '\'', ',', '.', '/',
  ];

  late CustomButtonActionType _actionType;
  late List<String> _selectedKeys;
  late String _selectedIconId;
  late String _specialActionId;
  late final TextEditingController _labelCtrl;

  @override
  void initState() {
    super.initState();
    final e = widget.existing;
    _actionType = e?.actionType ?? CustomButtonActionType.keyCombo;
    _selectedKeys = e != null
        ? List<String>.from(e.effectiveKeyNames)
        : <String>['Ctrl', 'Win'];
    _selectedIconId = e?.iconId ?? '';
    _specialActionId = (e?.specialActionId.isNotEmpty == true)
        ? e!.specialActionId
        : CustomSpecialActions.catalog.first.id;
    _labelCtrl = TextEditingController(text: e?.label ?? '');
  }

  @override
  void dispose() {
    _labelCtrl.dispose();
    super.dispose();
  }

  String get _autoLabel {
    return switch (_actionType) {
      CustomButtonActionType.keyCombo =>
        CustomKeyCombo.buildAutoLabelFromKeys(_selectedKeys),
      CustomButtonActionType.localChineseVoice => '语音',
      CustomButtonActionType.pcVoiceTyping => '电脑听写',
      CustomButtonActionType.systemAction =>
        CustomSpecialActions.labelOf(_specialActionId),
    };
  }

  bool get _canSave =>
      _actionType != CustomButtonActionType.keyCombo ||
      _selectedKeys.isNotEmpty;

  void _toggleKeyInSequence(String k) {
    setState(() {
      if (_selectedKeys.contains(k)) {
        _selectedKeys.remove(k);
      } else {
        _selectedKeys.add(k);
      }
    });
  }

  void _save() {
    if (!_canSave) return;
    final customName = _labelCtrl.text.trim();
    final id = widget.existing?.id ??
        'custom_${DateTime.now().microsecondsSinceEpoch}';
    final combo = CustomKeyCombo(
      id: id,
      label: customName.isNotEmpty ? customName : _autoLabel,
      keys: _actionType == CustomButtonActionType.keyCombo
          ? List<String>.unmodifiable(_selectedKeys)
          : const <String>[],
      iconId: _selectedIconId,
      actionType: _actionType,
      specialActionId: _actionType == CustomButtonActionType.systemAction
          ? _specialActionId
          : '',
    );
    if (!combo.isValid) return;
    Navigator.of(context).pop(_ComboEditorResult(savedCombo: combo));
  }

  @override
  Widget build(BuildContext context) {
    final isEdit = widget.existing != null;
    final previewText = _labelCtrl.text.trim().isNotEmpty
        ? _labelCtrl.text.trim()
        : (_autoLabel.isNotEmpty ? _autoLabel : '未选按键');
    final previewIcon = CustomButtonIcons.resolve(_selectedIconId);

    return Dialog(
      backgroundColor: const Color(0xF5121723),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(18),
        side: BorderSide(
          color: OsmiumColors.accentOnGlass.withValues(alpha: 0.35),
          width: 1,
        ),
      ),
      insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 460, maxHeight: 580),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // Title Bar
              Row(
                children: [
                  Icon(
                    Icons.auto_awesome_rounded,
                    size: 18,
                    color: OsmiumColors.accentOnGlass,
                  ),
                  const SizedBox(width: 6),
                  Text(
                    isEdit ? '编辑自定义按钮 / 组合键' : '新增自定义按钮 / 组合键',
                    style: const TextStyle(
                      fontSize: 14.5,
                      fontWeight: FontWeight.w700,
                      color: Colors.white,
                    ),
                  ),
                  const Spacer(),
                  if (isEdit)
                    GestureDetector(
                      onTap: () => Navigator.of(context).pop(
                        _ComboEditorResult(deleteId: widget.existing!.id),
                      ),
                      child: const Padding(
                        padding: EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 2,
                        ),
                        child: Text(
                          '删除',
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                            color: Color(0xFFF87171),
                          ),
                        ),
                      ),
                    )
                  else
                    GestureDetector(
                      onTap: () => Navigator.of(context).pop(
                        const _ComboEditorResult(restoreDefaults: true),
                      ),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 2,
                        ),
                        child: Text(
                          '恢复默认',
                          style: TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.w600,
                            color: OsmiumColors.accentOnGlass,
                          ),
                        ),
                      ),
                    ),
                ],
              ),
              const SizedBox(height: 10),

              // Scrollable body
              Flexible(
                child: SingleChildScrollView(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      // 1. Action Type Selector
                      Wrap(
                        spacing: 6,
                        runSpacing: 6,
                        children: [
                          for (final item in const [
                            (CustomButtonActionType.keyCombo, '自由按键组合'),
                            (CustomButtonActionType.localChineseVoice, '本机中文语音'),
                            (CustomButtonActionType.pcVoiceTyping, '电脑听写(Win+H)'),
                            (CustomButtonActionType.systemAction, '特殊功能'),
                          ])
                            GestureDetector(
                              key: ValueKey<String>(
                                'comboActionType_${item.$1.name}',
                              ),
                              onTap: () => setState(() {
                                _actionType = item.$1;
                                if (item.$1 ==
                                        CustomButtonActionType
                                            .localChineseVoice &&
                                    _selectedIconId.isEmpty) {
                                  _selectedIconId = 'mic';
                                } else if (item.$1 ==
                                        CustomButtonActionType.pcVoiceTyping &&
                                    _selectedIconId.isEmpty) {
                                  _selectedIconId = 'voice';
                                }
                              }),
                              child: Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 10,
                                  vertical: 6,
                                ),
                                decoration: BoxDecoration(
                                  color: _actionType == item.$1
                                      ? OsmiumColors.accentOnGlass
                                      : Colors.white.withValues(alpha: 0.08),
                                  borderRadius: BorderRadius.circular(8),
                                ),
                                child: Text(
                                  item.$2,
                                  style: TextStyle(
                                    fontSize: 12,
                                    fontWeight: FontWeight.w600,
                                    color: _actionType == item.$1
                                        ? const Color(0xFF002438)
                                        : Colors.white,
                                  ),
                                ),
                              ),
                            ),
                        ],
                      ),

                      const SizedBox(height: 10),

                      // 2. Icon Picker (重点：可自由更换按钮图标!)
                      const Text(
                        '按钮图标（可自由更换）',
                        style: TextStyle(fontSize: 11.5, color: Colors.white70),
                      ),
                      const SizedBox(height: 6),
                      SizedBox(
                        height: 36,
                        child: ListView.separated(
                          scrollDirection: Axis.horizontal,
                          itemCount: CustomButtonIcons.catalog.length,
                          separatorBuilder: (_, _) => const SizedBox(width: 6),
                          itemBuilder: (_, idx) {
                            final item = CustomButtonIcons.catalog[idx];
                            final selected = _selectedIconId == item.id;
                            return Tooltip(
                              message: item.label,
                              child: GestureDetector(
                                key: ValueKey<String>(
                                  'comboIcon_${item.id.isEmpty ? "none" : item.id}',
                                ),
                                onTap: () =>
                                    setState(() => _selectedIconId = item.id),
                                child: Container(
                                  width: item.icon == null ? 46 : 36,
                                  height: 36,
                                  alignment: Alignment.center,
                                  decoration: BoxDecoration(
                                    color: selected
                                        ? OsmiumColors.accentOnGlass
                                        : Colors.white.withValues(alpha: 0.08),
                                    borderRadius: BorderRadius.circular(9),
                                    border: Border.all(
                                      color: selected
                                          ? OsmiumColors.accentOnGlass
                                          : Colors.white12,
                                    ),
                                  ),
                                  child: item.icon != null
                                      ? Icon(
                                          item.icon,
                                          size: 18,
                                          color: selected
                                              ? const Color(0xFF002438)
                                              : Colors.white,
                                        )
                                      : Text(
                                          '无',
                                          style: TextStyle(
                                            fontSize: 11.5,
                                            fontWeight: FontWeight.w600,
                                            color: selected
                                                ? const Color(0xFF002438)
                                                : Colors.white70,
                                          ),
                                        ),
                                ),
                              ),
                            );
                          },
                        ),
                      ),

                      const SizedBox(height: 10),

                      // 3. Action-specific configuration
                      if (_actionType == CustomButtonActionType.keyCombo) ...[
                        Row(
                          children: [
                            const Expanded(
                              child: Text(
                                '已选按键（不限修饰键或数量，如 Ctrl+Win 或 5 键同时按下；按住按钮可长按生效）',
                                style: TextStyle(
                                  fontSize: 11,
                                  color: Colors.white60,
                                ),
                              ),
                            ),
                            if (_selectedKeys.isNotEmpty)
                              GestureDetector(
                                key: const ValueKey<String>('comboClearKeysBtn'),
                                onTap: () =>
                                    setState(() => _selectedKeys.clear()),
                                child: const Text(
                                  '清空',
                                  style: TextStyle(
                                    fontSize: 11.5,
                                    color: Color(0xFFF87171),
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                              ),
                          ],
                        ),
                        const SizedBox(height: 6),
                        Container(
                          padding: const EdgeInsets.all(8),
                          decoration: BoxDecoration(
                            color: Colors.white.withValues(alpha: 0.05),
                            borderRadius: BorderRadius.circular(10),
                            border: Border.all(color: Colors.white12),
                          ),
                          child: _selectedKeys.isEmpty
                              ? const Text(
                                  '请从下方任意点选 1 个或多个按键…',
                                  style: TextStyle(
                                    fontSize: 12,
                                    color: Colors.white38,
                                  ),
                                )
                              : Wrap(
                                  spacing: 5,
                                  runSpacing: 5,
                                  children: [
                                    for (var i = 0;
                                        i < _selectedKeys.length;
                                        i++)
                                      GestureDetector(
                                        onTap: () => setState(
                                          () => _selectedKeys.removeAt(i),
                                        ),
                                        child: Container(
                                          padding: const EdgeInsets.symmetric(
                                            horizontal: 8,
                                            vertical: 4,
                                          ),
                                          decoration: BoxDecoration(
                                            color: OsmiumColors.accentOnGlass
                                                .withValues(alpha: 0.24),
                                            borderRadius:
                                                BorderRadius.circular(7),
                                          ),
                                          child: Row(
                                            mainAxisSize: MainAxisSize.min,
                                            children: [
                                              Text(
                                                _selectedKeys[i],
                                                style: TextStyle(
                                                  fontSize: 12,
                                                  fontWeight: FontWeight.w700,
                                                  color:
                                                      OsmiumColors.accentOnGlass,
                                                ),
                                              ),
                                              const SizedBox(width: 4),
                                              Icon(
                                                Icons.close_rounded,
                                                size: 13,
                                                color:
                                                    OsmiumColors.accentOnGlass,
                                              ),
                                            ],
                                          ),
                                        ),
                                      ),
                                  ],
                                ),
                        ),
                        const SizedBox(height: 8),
                        _buildKeyGroup('修饰键（可单独组合如 Ctrl+Win）', _modKeys),
                        const SizedBox(height: 8),
                        _buildKeyGroup('功能与方向键', _funcKeys),
                        const SizedBox(height: 8),
                        _buildKeyGroup('字母、数字与符号', _alphaNumKeys),
                      ] else if (_actionType ==
                          CustomButtonActionType.systemAction) ...[
                        const Text(
                          '选择绑定的电脑特殊功能',
                          style: TextStyle(
                            fontSize: 11.5,
                            color: Colors.white70,
                          ),
                        ),
                        const SizedBox(height: 6),
                        Wrap(
                          spacing: 6,
                          runSpacing: 6,
                          children: [
                            for (final item in CustomSpecialActions.catalog)
                              GestureDetector(
                                onTap: () => setState(() {
                                  _specialActionId = item.id;
                                  if (_selectedIconId.isEmpty) {
                                    _selectedIconId = item.defaultIcon;
                                  }
                                }),
                                child: Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 10,
                                    vertical: 6,
                                  ),
                                  decoration: BoxDecoration(
                                    color: _specialActionId == item.id
                                        ? OsmiumColors.accentOnGlass
                                        : Colors.white.withValues(alpha: 0.08),
                                    borderRadius: BorderRadius.circular(8),
                                  ),
                                  child: Text(
                                    item.label,
                                    style: TextStyle(
                                      fontSize: 12,
                                      fontWeight: FontWeight.w600,
                                      color: _specialActionId == item.id
                                          ? const Color(0xFF002438)
                                          : Colors.white,
                                    ),
                                  ),
                                ),
                              ),
                          ],
                        ),
                      ] else ...[
                        Container(
                          padding: const EdgeInsets.all(10),
                          decoration: BoxDecoration(
                            color: OsmiumColors.accentOnGlass.withValues(
                              alpha: 0.12,
                            ),
                            borderRadius: BorderRadius.circular(10),
                          ),
                          child: Text(
                            _actionType ==
                                    CustomButtonActionType.localChineseVoice
                                ? '点击即可在本机开启原生中文语音识别，说完自动直发纯净中文文本到电脑，彻底避免系统听写乱码。'
                                : '一键向被控电脑发送 Win+H 呼出 Windows 系统语音听写（搭配麦克风透传效果最佳）；如需绑定豆包/Typeless 等按住说话热键，请切回「自由按键组合」。',
                            style: const TextStyle(
                              fontSize: 12,
                              height: 1.4,
                              color: Colors.white70,
                            ),
                          ),
                        ),
                      ],

                      const SizedBox(height: 10),
                      // Custom label
                      Container(
                        height: 36,
                        padding: const EdgeInsets.symmetric(horizontal: 10),
                        decoration: BoxDecoration(
                          color: Colors.white.withValues(alpha: 0.07),
                          borderRadius: BorderRadius.circular(9),
                          border: Border.all(
                            color: Colors.white12,
                            width: 0.75,
                          ),
                        ),
                        child: TextField(
                          controller: _labelCtrl,
                          onChanged: (_) => setState(() {}),
                          style: const TextStyle(
                            fontSize: 12.5,
                            color: Colors.white,
                          ),
                          decoration: InputDecoration(
                            border: InputBorder.none,
                            isDense: true,
                            hintText: '按钮名称（留空默认：$_autoLabel）',
                            hintStyle: const TextStyle(
                              fontSize: 12,
                              color: Colors.white38,
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),

              const SizedBox(height: 10),
              // Footer Preview & Actions
              Row(
                children: [
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 5,
                    ),
                    decoration: BoxDecoration(
                      color: OsmiumColors.accentOnGlass.withValues(alpha: 0.16),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        if (previewIcon != null) ...[
                          Icon(
                            previewIcon,
                            size: 15,
                            color: OsmiumColors.accentOnGlass,
                          ),
                          const SizedBox(width: 5),
                        ],
                        ConstrainedBox(
                          constraints: const BoxConstraints(maxWidth: 160),
                          child: Text(
                            previewText,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w700,
                              color: OsmiumColors.accentOnGlass,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  const Spacer(),
                  TextButton(
                    onPressed: () => Navigator.of(context).pop(),
                    child: const Text(
                      '取消',
                      style: TextStyle(color: Colors.white60, fontSize: 12.5),
                    ),
                  ),
                  const SizedBox(width: 4),
                  FilledButton(
                    key: const ValueKey<String>('comboSaveBtn'),
                    style: FilledButton.styleFrom(
                      backgroundColor: OsmiumColors.accentOnGlass,
                      foregroundColor: const Color(0xFF002438),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 14,
                        vertical: 6,
                      ),
                      minimumSize: Size.zero,
                    ),
                    onPressed: _canSave ? _save : null,
                    child: const Text(
                      '保存',
                      style: TextStyle(
                        fontWeight: FontWeight.w700,
                        fontSize: 12.5,
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildKeyGroup(String title, List<String> keys) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          title,
          style: const TextStyle(fontSize: 11, color: Colors.white54),
        ),
        const SizedBox(height: 5),
        Wrap(
          spacing: 5,
          runSpacing: 5,
          children: [
            for (final k in keys)
              GestureDetector(
                key: ValueKey<String>('comboPickKey_$k'),
                onTap: () => _toggleKeyInSequence(k),
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8.5,
                    vertical: 5,
                  ),
                  decoration: BoxDecoration(
                    color: _selectedKeys.contains(k)
                        ? OsmiumColors.accentOnGlass
                        : Colors.white.withValues(alpha: 0.08),
                    borderRadius: BorderRadius.circular(6),
                    border: Border.all(
                      color: _selectedKeys.contains(k)
                          ? OsmiumColors.accentOnGlass
                          : Colors.white12,
                      width: 0.7,
                    ),
                  ),
                  child: Text(
                    k,
                    style: TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w600,
                      color: _selectedKeys.contains(k)
                          ? const Color(0xFF002438)
                          : Colors.white,
                    ),
                  ),
                ),
              ),
          ],
        ),
      ],
    );
  }
}

// ===========================================================================
// Tactile Hardware Hold-and-Repeat Key & Custom Button Chips
// ===========================================================================

class _CustomButtonChip extends StatefulWidget {
  const _CustomButtonChip({
    super.key,
    required this.combo,
    required this.large,
    this.active = false,
    this.onKeyComboDown,
    this.onKeyComboUp,
    this.onSpecialTap,
  });

  final CustomKeyCombo combo;
  final bool large;
  final bool active;
  final VoidCallback? onKeyComboDown;
  final VoidCallback? onKeyComboUp;
  final VoidCallback? onSpecialTap;

  @override
  State<_CustomButtonChip> createState() => _CustomButtonChipState();
}

class _CustomButtonChipState extends State<_CustomButtonChip> {
  bool _pressed = false;

  void _releaseIfPressed() {
    if (!_pressed) return;
    _pressed = false;
    widget.onKeyComboUp?.call();
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    if (_pressed) {
      _pressed = false;
      widget.onKeyComboUp?.call();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final icon = widget.combo.resolvedIcon;
    final label = widget.combo.displayLabel;
    final lit = widget.active || _pressed;
    final isVoice = widget.combo.actionType ==
            CustomButtonActionType.localChineseVoice ||
        widget.combo.actionType == CustomButtonActionType.pcVoiceTyping;
    final bg = lit
        ? (isVoice ? const Color(0xFFEF4444) : OsmiumColors.accentOnGlass)
        : (isVoice
              ? OsmiumColors.accentOnGlass.withValues(alpha: 0.20)
              : Colors.white.withValues(alpha: 0.11));
    final fg = lit
        ? (isVoice ? Colors.white : const Color(0xFF002438))
        : (isVoice ? OsmiumColors.accentOnGlass : Colors.white);

    final content = AnimatedContainer(
      duration: const Duration(milliseconds: 80),
      margin: const EdgeInsets.only(right: 6),
      padding: EdgeInsets.symmetric(horizontal: widget.large ? 11 : 8),
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(widget.large ? 8 : 6),
        border: Border.all(
          color: lit
              ? (isVoice ? const Color(0xFFFCA5A5) : OsmiumColors.accentOnGlass)
              : OsmiumColors.sessionGlassHairline,
          width: 0.75,
        ),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (icon != null) ...[
            Icon(icon, size: widget.large ? 16 : 14, color: fg),
            if (label.isNotEmpty) const SizedBox(width: 4),
          ],
          if (label.isNotEmpty)
            Text(
              label,
              style: TextStyle(
                fontFamily: OsmiumTheme.fontFamily,
                fontSize: widget.large ? 12.5 : 11.5,
                fontWeight: FontWeight.w600,
                color: fg,
              ),
            ),
        ],
      ),
    );

    if (widget.onKeyComboDown != null) {
      return Listener(
        behavior: HitTestBehavior.opaque,
        onPointerDown: (_) {
          if (_pressed) return;
          setState(() => _pressed = true);
          widget.onKeyComboDown!.call();
        },
        onPointerUp: (_) => _releaseIfPressed(),
        onPointerCancel: (_) => _releaseIfPressed(),
        child: content,
      );
    }

    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: widget.onSpecialTap,
      child: content,
    );
  }
}

class _KeyChip extends StatelessWidget {
  const _KeyChip({
    super.key,
    required this.label,
    required this.onTap,
    this.icon,
    this.active = false,
    this.accent = false,
    this.large = false,
    this.margin = const EdgeInsets.only(right: 6),
  });

  final String label;
  final IconData? icon;
  final VoidCallback onTap;
  final bool active;
  final bool accent;
  final bool large;
  final EdgeInsetsGeometry margin;

  @override
  Widget build(BuildContext context) {
    final bg = active
        ? OsmiumColors.accentOnGlass
        : accent
        ? OsmiumColors.accentOnGlass.withValues(alpha: 0.22)
        : Colors.white.withValues(alpha: 0.12);
    final fg = active
        ? const Color(0xFF002438)
        : (accent ? OsmiumColors.accentOnGlass : Colors.white);

    return GestureDetector(
      onTap: onTap,
      child: Container(
        margin: margin,
        padding: EdgeInsets.symmetric(
          horizontal: label.isEmpty ? (large ? 9 : 7) : (large ? 11 : 8),
        ),
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: bg,
          borderRadius: BorderRadius.circular(large ? 8 : 6),
          border: Border.all(
            color: active
                ? OsmiumColors.accentOnGlass
                : OsmiumColors.sessionGlassHairline,
            width: 0.7,
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (icon != null) Icon(icon, size: large ? 16 : 14, color: fg),
            if (icon != null && label.isNotEmpty) const SizedBox(width: 4),
            if (label.isNotEmpty)
              Text(
                label,
                style: TextStyle(
                  fontFamily: OsmiumTheme.fontFamily,
                  fontSize: large ? 12.5 : 11.5,
                  fontWeight: FontWeight.w600,
                  color: fg,
                ),
              ),
          ],
        ),
      ),
    );
  }
}

/// Hardware-grade virtual PC key supporting immediate pointer-down press,
/// sustained hold, automatic typematic repeat (`360ms` delay -> `60ms` repeat),
/// guaranteed key-up release on lift/cancel/dispose, and dual primary+shifted
/// sub-label rendering.
class _HoldablePcKey extends StatefulWidget {
  const _HoldablePcKey({
    super.key,
    required this.label,
    this.subLabel,
    this.onKeyDown,
    this.onKeyRepeat,
    this.onKeyUp,
    this.active = false,
    this.accent = false,
    this.ledOn = false,
    this.repeatable = true,
    this.height = 36,
    this.fontSize = 13,
  });

  final String label;
  final String? subLabel;
  final VoidCallback? onKeyDown;
  final VoidCallback? onKeyRepeat;
  final VoidCallback? onKeyUp;
  final bool active;
  final bool accent;
  final bool ledOn;
  final bool repeatable;
  final double height;
  final double fontSize;

  @override
  State<_HoldablePcKey> createState() => _HoldablePcKeyState();
}

class _HoldablePcKeyState extends State<_HoldablePcKey> {
  bool _pressed = false;
  Timer? _initialHoldTimer;
  Timer? _repeatTimer;

  void _startPress() {
    if (_pressed) return;
    setState(() => _pressed = true);
    widget.onKeyDown?.call();
    if (widget.repeatable && widget.onKeyRepeat != null) {
      _initialHoldTimer?.cancel();
      _repeatTimer?.cancel();
      _initialHoldTimer = Timer(const Duration(milliseconds: 360), () {
        if (!_pressed || !mounted) return;
        widget.onKeyRepeat?.call();
        _repeatTimer = Timer.periodic(const Duration(milliseconds: 60), (_) {
          if (!_pressed || !mounted) {
            _repeatTimer?.cancel();
            return;
          }
          widget.onKeyRepeat?.call();
        });
      });
    }
  }

  void _endPress() {
    _initialHoldTimer?.cancel();
    _initialHoldTimer = null;
    _repeatTimer?.cancel();
    _repeatTimer = null;
    if (!_pressed) return;
    _pressed = false;
    widget.onKeyUp?.call();
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _initialHoldTimer?.cancel();
    _repeatTimer?.cancel();
    if (_pressed) {
      _pressed = false;
      widget.onKeyUp?.call();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final lit = widget.active || _pressed;
    final bg = _pressed
        ? OsmiumColors.accentOnGlass.withValues(alpha: 0.78)
        : widget.active
        ? OsmiumColors.accentOnGlass
        : widget.accent
        ? OsmiumColors.accentOnGlass.withValues(alpha: 0.22)
        : Colors.white.withValues(alpha: 0.10);
    final fg = lit ? const Color(0xFF002438) : Colors.white;

    return Listener(
      behavior: HitTestBehavior.opaque,
      onPointerDown: (_) => _startPress(),
      onPointerUp: (_) => _endPress(),
      onPointerCancel: (_) => _endPress(),
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 55),
        height: widget.height,
        decoration: BoxDecoration(
          color: bg,
          borderRadius: BorderRadius.circular(widget.height >= 42 ? 8 : 6),
          border: Border.all(
            color: lit
                ? OsmiumColors.accentOnGlass
                : OsmiumColors.sessionGlassHairline,
            width: 0.65,
          ),
        ),
        child: Stack(
          alignment: Alignment.center,
          children: [
            if (widget.subLabel != null && widget.subLabel!.isNotEmpty)
              Positioned(
                top: 2,
                right: 4,
                child: Text(
                  widget.subLabel!,
                  maxLines: 1,
                  style: TextStyle(
                    fontFamily: OsmiumTheme.fontFamily,
                    fontSize: math.max(8.5, widget.fontSize - 5),
                    fontWeight: FontWeight.w500,
                    color: fg.withValues(alpha: 0.45),
                  ),
                ),
              ),
            if (widget.ledOn)
              Positioned(
                top: 4,
                left: 5,
                child: Container(
                  width: 5,
                  height: 5,
                  decoration: const BoxDecoration(
                    color: Color(0xFF4ADE80),
                    shape: BoxShape.circle,
                  ),
                ),
              ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 2),
              child: Text(
                widget.label,
                maxLines: 1,
                overflow: TextOverflow.fade,
                softWrap: false,
                style: TextStyle(
                  fontFamily: OsmiumTheme.fontFamily,
                  fontSize: widget.label.length > 3
                      ? math.max(10.0, widget.fontSize - 2.5)
                      : (widget.label.length > 1
                            ? math.max(10.5, widget.fontSize - 1.5)
                            : widget.fontSize),
                  fontWeight: FontWeight.w600,
                  color: fg,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _ActionPill extends StatelessWidget {
  const _ActionPill({
    required this.icon,
    required this.onTap,
    this.primary = false,
    this.size = 34,
  });

  final IconData icon;
  final VoidCallback onTap;
  final bool primary;
  final double size;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        width: size,
        height: size,
        decoration: BoxDecoration(
          color: primary
              ? OsmiumColors.accentOnGlass
              : Colors.white.withValues(alpha: 0.12),
          borderRadius: BorderRadius.circular(size >= 40 ? 9 : 7),
        ),
        child: Icon(
          icon,
          size: size >= 40 ? 20 : 17,
          color: primary ? const Color(0xFF002438) : Colors.white,
        ),
      ),
    );
  }
}

/// Bridges the platform soft keyboard directly to the remote host without a
/// visible local input box, hardened for iOS / iPadOS Apple Dictation:
/// 1. Strips invisible zero-width and iOS dictation placeholder (`\uFFFC`)
///    artifacts so they are never leaked or diff-corrupted into Windows.
/// 2. Holds unstable provisional text while iOS Dictation's `\uFFFC` waveform
///    placeholder is present, avoiding mid-sentence backspace/duplication bursts.
/// 3. Uses a minimal 2-sentinel anchor on iOS (instead of 16 `\u200B` chars
///    which confuse Apple's neural dictation context) and avoids aggressive
///    650ms idle buffer resets on iOS so UIKit's dictation range is never
///    desynchronized mid-utterance or at dictation completion.
class DirectImeBridge with TextInputClient {
  DirectImeBridge({
    required this.onCommitText,
    required this.onBackspace,
    required this.onEnter,
    this.isAppleIos = false,
  }) : _sentinelCount = isAppleIos ? 2 : 16 {
    _sentinel = _sentinelChar * _sentinelCount;
    _idleValue = TextEditingValue(
      text: _sentinel,
      selection: TextSelection.collapsed(offset: _sentinelCount),
    );
    _lastValue = _idleValue;
    _anchorSentinels = _sentinelCount;
  }

  final ValueChanged<String> onCommitText;
  final ValueChanged<int> onBackspace;
  final VoidCallback onEnter;
  final bool isAppleIos;

  static const int _sentinelCodeUnit = 0x200B;
  static const String _sentinelChar = '\u200B';
  static const String _dictationPlaceholder = '\uFFFC';
  static final RegExp _invisibleArtifacts = RegExp(
    '[\u200B\u200C\u200D\u2060\uFEFF\uFFFC]',
  );

  final int _sentinelCount;
  late final String _sentinel;
  late final TextEditingValue _idleValue;

  static const TextInputConfiguration _config = TextInputConfiguration(
    inputType: TextInputType.multiline,
    inputAction: TextInputAction.newline,
    autocorrect: false,
    enableSuggestions: true,
    enableIMEPersonalizedLearning: false,
  );

  TextInputConnection? _connection;
  late TextEditingValue _lastValue;
  late int _anchorSentinels;
  String _sentPrefix = '';
  int lastEditMs = 0;
  Timer? _idleCompactTimer;

  static String sanitizeArtifacts(String raw) {
    if (raw.isEmpty) return raw;
    return raw.replaceAll(_invisibleArtifacts, '');
  }

  static bool _isHighSurrogate(int codeUnit) =>
      codeUnit >= 0xD800 && codeUnit <= 0xDBFF;

  static int _countUnicodeChars(String s) {
    var count = 0;
    for (var i = 0; i < s.length; i++) {
      count++;
      if (_isHighSurrogate(s.codeUnitAt(i)) && i + 1 < s.length) {
        i++;
      }
    }
    return count;
  }

  void open() {
    if (_connection != null && _connection!.attached) {
      _connection!.show();
      return;
    }
    _connection = TextInput.attach(this, _config);
    _resetBufferNow();
    _connection!.show();
  }

  void flushComposing() {
    final text = _lastValue.text;
    var leading = 0;
    while (leading < text.length &&
        text.codeUnitAt(leading) == _sentinelCodeUnit) {
      leading++;
    }
    final remaining = sanitizeArtifacts(text.substring(leading));
    if (remaining.isEmpty || remaining == _sentPrefix) return;

    var common = 0;
    final minLen = math.min(_sentPrefix.length, remaining.length);
    while (common < minLen &&
        _sentPrefix.codeUnitAt(common) == remaining.codeUnitAt(common)) {
      common++;
    }
    if (common > 0 &&
        common < _sentPrefix.length &&
        _isHighSurrogate(_sentPrefix.codeUnitAt(common - 1))) {
      common--;
    }
    final deleted = _countUnicodeChars(_sentPrefix.substring(common));
    final added = remaining.substring(common);
    if (deleted > 0) onBackspace(deleted);
    if (added.isNotEmpty) onCommitText(added);
    _sentPrefix = remaining;
  }

  void close() {
    _idleCompactTimer?.cancel();
    _idleCompactTimer = null;
    flushComposing();
    final conn = _connection;
    _connection = null;
    _lastValue = _idleValue;
    _anchorSentinels = _sentinelCount;
    _sentPrefix = '';
    if (conn != null && conn.attached) {
      conn.close();
    }
  }

  void _resetBufferNow() {
    _idleCompactTimer?.cancel();
    _idleCompactTimer = null;
    _lastValue = _idleValue;
    _anchorSentinels = _sentinelCount;
    _sentPrefix = '';
    final conn = _connection;
    if (conn != null && conn.attached) {
      conn.setEditingState(_idleValue);
    }
  }

  void _scheduleIdleCompactIfNeeded(int leadingSentinels, int textLen) {
    _idleCompactTimer?.cancel();
    // On iOS/iPadOS, NEVER reset the buffer during short pauses (< 5s) or
    // normal utterance lengths (< 4096 chars), because Apple Dictation relies
    // on continuous UITextInput range stability until dictation finishes!
    final compactLimit = isAppleIos ? 4096 : 96;
    final minSentinels = isAppleIos ? 1 : 3;
    if (textLen <= compactLimit && leadingSentinels > minSentinels) {
      return;
    }
    final delayMs = isAppleIos ? 5000 : 650;
    _idleCompactTimer = Timer(Duration(milliseconds: delayMs), () {
      _idleCompactTimer = null;
      final conn = _connection;
      if (conn == null || !conn.attached) return;
      final c = _lastValue.composing;
      final stillComposing =
          c.isValid &&
          !c.isCollapsed &&
          c.start >= 0 &&
          c.end <= _lastValue.text.length;
      if (stillComposing || _lastValue.text.contains(_dictationPlaceholder)) {
        return;
      }
      _resetBufferNow();
    });
  }

  @override
  TextEditingValue? get currentTextEditingValue => _lastValue;

  @override
  AutofillScope? get currentAutofillScope => null;

  @override
  void updateEditingValue(TextEditingValue value) {
    lastEditMs = DateTime.now().millisecondsSinceEpoch;
    _idleCompactTimer?.cancel();
    _lastValue = value;
    final text = value.text;

    // While iOS Dictation holds an active U+FFFC dictation waveform placeholder,
    // wait for the final dictation commit instead of streaming unstable partial
    // words + backspaces that desynchronize Apple Dictation!
    if (text.contains(_dictationPlaceholder)) {
      return;
    }

    final composing = value.composing;
    final isComposing =
        composing.isValid &&
        !composing.isCollapsed &&
        composing.start >= 0 &&
        composing.end <= text.length;

    final committedEnd = isComposing ? composing.start : text.length;
    var leadingSentinels = 0;
    while (leadingSentinels < committedEnd &&
        text.codeUnitAt(leadingSentinels) == _sentinelCodeUnit) {
      leadingSentinels++;
    }

    final rawBefore = text.substring(leadingSentinels, committedEnd);
    final rawAfter = (isComposing && composing.end < text.length)
        ? text.substring(composing.end)
        : '';
    final rawCommitted = rawAfter.isEmpty ? rawBefore : '$rawBefore$rawAfter';
    final committed = sanitizeArtifacts(rawCommitted);

    var common = 0;
    final minLen = math.min(_sentPrefix.length, committed.length);
    while (common < minLen &&
        _sentPrefix.codeUnitAt(common) == committed.codeUnitAt(common)) {
      common++;
    }
    if (common > 0 &&
        common < _sentPrefix.length &&
        _isHighSurrogate(_sentPrefix.codeUnitAt(common - 1))) {
      common--;
    }

    final deletedSent = _countUnicodeChars(_sentPrefix.substring(common));
    final added = committed.substring(common);

    var deletedSentinels = 0;
    if (committed.isEmpty && !isComposing) {
      if (leadingSentinels < _anchorSentinels) {
        deletedSentinels = _anchorSentinels - leadingSentinels;
      } else if (leadingSentinels == 0 && text.isEmpty && _sentPrefix.isEmpty) {
        deletedSentinels = 1;
      }
    }

    final backspaces = deletedSent + deletedSentinels;
    if (backspaces > 0) {
      onBackspace(backspaces);
    }
    if (added.isNotEmpty) {
      onCommitText(added);
    }

    _anchorSentinels = leadingSentinels;
    _sentPrefix = committed;

    if (!isComposing) {
      if (leadingSentinels <= 0 && committed.isEmpty) {
        _resetBufferNow();
      } else {
        _scheduleIdleCompactIfNeeded(leadingSentinels, text.length);
      }
    }
  }

  @override
  void performAction(TextInputAction action) {
    lastEditMs = DateTime.now().millisecondsSinceEpoch;
    flushComposing();
    onEnter();
    if (!isAppleIos) {
      _resetBufferNow();
    }
  }

  @override
  void updateFloatingCursor(RawFloatingCursorPoint point) {}

  @override
  void showAutocorrectionPromptRect(int start, int end) {}

  @override
  void performPrivateCommand(String action, Map<String, dynamic> data) {}

  @override
  void connectionClosed() {
    _idleCompactTimer?.cancel();
    _idleCompactTimer = null;
    _connection = null;
    _lastValue = _idleValue;
    _anchorSentinels = _sentinelCount;
    _sentPrefix = '';
  }
}
