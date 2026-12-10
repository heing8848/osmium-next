
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';

import '../../../core/constants/osmium_constants.dart';
import '../../../core/layout/device_form_factor.dart';
import '../../../core/models/osmium_settings.dart';
import '../../../core/models/session_scenarios.dart';
import '../../../core/theme/osmium_motion.dart';
import '../../../core/theme/osmium_theme.dart';
import '../../../core/utils/platform_info.dart';
import '../../../services/session/remote_session_controller.dart';

enum KeyboardOverlayMode { none, systemIme, pcFull }

/// Compact corner trigger while system IME is open + expandable translucent PC
/// keyboard with explicit single-tap vs combo ("组合键") toggle, user-saved
/// custom combo shortcuts, and race-free direct system IME bridge.
class VirtualKeyboardOverlay extends StatefulWidget {
  const VirtualKeyboardOverlay({
    super.key,
    required this.mode,
    required this.opacity,
    required this.controller,
    required this.onModeChanged,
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
  final ValueChanged<KeyboardOverlayMode> onModeChanged;
  final List<CustomKeyCombo> customCombos;
  final ValueChanged<List<CustomKeyCombo>>? onCustomCombosChanged;

  /// How much of the bar currently shows above the system IME (or the screen
  /// bottom), for floating pieces that keep clear of it.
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
  late final _DirectImeClient _directIme;

  /// Explicit combo toggle:
  /// - false (default): tapping Ctrl/Alt/Shift/Win sends an immediate single tap.
  /// - true ("组合键"): tapping Ctrl/Alt/Shift/Win latches it down until the next
  ///   key press (or manual uncheck/release).
  bool _comboMode = false;
  bool _ctrlSticky = false;
  bool _altSticky = false;
  bool _shiftSticky = false;
  bool _winSticky = false;
  bool _fnRow = false;
  Timer? _modifierReleaseTimer;

  /// Only shown when the user explicitly toggles into staging ("待发") mode.
  bool _draftMode = false;
  bool _sawImeVisible = false;

  /// The mode currently laid out. It lags [VirtualKeyboardOverlay.mode] during
  /// the exit animation so the keyboard can slide away intact.
  late KeyboardOverlayMode _shownMode;
  late final AnimationController _reveal;
  final GlobalKey _barKey = GlobalKey();
  double _barHeight = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    HardwareKeyboard.instance.addHandler(_handleHardwareKey);
    _directIme = _DirectImeClient(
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
    // Avoid duplicating keys already delivered via TextInputClient.updateEditingValue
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

  /// Slide progress: 1 fully up, 0 tucked below the bottom edge.
  double get _shown =>
      Curves.easeOutCubic.transform(_reveal.value.clamp(0.0, 1.0));

  bool get _isCompactImePill =>
      _shownMode == KeyboardOverlayMode.systemIme && !_draftMode;

  void _publishHeight() {
    final notifier = widget.visibleHeight;
    if (notifier == null) return;
    // Reduced motion jumps the controller inside didUpdateWidget; listeners
    // elsewhere in the tree can't be dirtied mid-build, so wait for the frame.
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
      // Never leave Ctrl/Alt/Shift/Win latched down on Windows when leaving PC keyboard
      // (a held Ctrl/Alt/Win causes Windows TranslateMessage to drop VK_PACKET Unicode text!).
      _modifierReleaseTimer?.cancel();
      _modifierReleaseTimer = null;
      _releaseAllModifiers();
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
    _directIme.close();
    _reveal.dispose();
    _releaseAllModifiers();
    _imeCtrl.dispose();
    _imeFocus.dispose();
    super.dispose();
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

  void _onModifierTap(String name) {
    OsmiumHaptics.selection();
    final spec = switch (name) {
      'ctrl' => WinKeys.lCtrl,
      'alt' => WinKeys.lAlt,
      'shift' => WinKeys.lShift,
      'win' => WinKeys.lWin,
      _ => null,
    };
    if (spec == null) return;

    if (!_comboMode) {
      // Single-tap mode (default): press + release immediately (e.g. Win opens Start Menu).
      widget.controller.tapKey(spec);
      return;
    }

    // Combo mode ("组合键" checked): latch/unlatch modifier cleanly.
    _modifierReleaseTimer?.cancel();
    _modifierReleaseTimer = null;
    setState(() {
      switch (name) {
        case 'ctrl':
          _ctrlSticky = !_ctrlSticky;
          widget.controller.sendKey(WinKeys.lCtrl, _ctrlSticky);
          break;
        case 'alt':
          _altSticky = !_altSticky;
          widget.controller.sendKey(WinKeys.lAlt, _altSticky);
          break;
        case 'shift':
          _shiftSticky = !_shiftSticky;
          widget.controller.sendKey(WinKeys.lShift, _shiftSticky);
          break;
        case 'win':
          _winSticky = !_winSticky;
          widget.controller.sendKey(WinKeys.lWin, _winSticky);
          break;
      }
    });
  }

  void _releaseAllModifiers() {
    if (_ctrlSticky) widget.controller.sendKey(WinKeys.lCtrl, false);
    if (_altSticky) widget.controller.sendKey(WinKeys.lAlt, false);
    if (_shiftSticky) widget.controller.sendKey(WinKeys.lShift, false);
    if (_winSticky) widget.controller.sendKey(WinKeys.lWin, false);
    _ctrlSticky = false;
    _altSticky = false;
    _shiftSticky = false;
    _winSticky = false;
  }

  void _tapPcKey(WinKeySpec key) {
    if (key.vk == WinKeys.enter.vk) {
      OsmiumHaptics.confirm();
    } else {
      OsmiumHaptics.selection();
    }
    widget.controller.tapKey(key);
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

  void _submitImeText() {
    final text = _imeCtrl.text;
    if (text.isNotEmpty) {
      OsmiumHaptics.confirm();
      _emitDirectText(text);
      _imeCtrl.clear();
    }
  }

  @override
  Widget build(BuildContext context) {
    WidgetsBinding.instance.addPostFrameCallback(_measureBar);
    if (_shownMode == KeyboardOverlayMode.none) return const SizedBox.shrink();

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

    // Minimalist unobtrusive floating corner pill while system IME is active:
    // leaves the remote screen completely unobstructed; tapping "切到电脑键盘"
    // expands the full PC modifier & function key panel, and the pin chip
    // lets the user set phone vs PC keyboard as their default in 1 tap.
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

    // Expanded PC keyboard panel (or opt-in staging box): rises from bottom edge.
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
            top: isLarge ? 10 : 6,
            left: isLarge ? 14 : 8,
            right: isLarge ? 14 : 8,
          ),
          decoration: BoxDecoration(
            color: Color.fromRGBO(
              13,
              17,
              25,
              (widget.opacity * 0.88).clamp(0.58, 0.90),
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
                maxWidth: isLarge ? 1120 : double.infinity,
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  // PC modifier & quick action strip with explicit "组合键" checkbox
                  SizedBox(
                    height: ui.pcModBarHeight,
                    child: Row(
                      children: [
                        if (!isIme)
                          GestureDetector(
                            behavior: HitTestBehavior.opaque,
                            onTap: _toggleComboMode,
                            child: Container(
                              margin: EdgeInsets.only(right: isLarge ? 8 : 6),
                              padding: EdgeInsets.symmetric(
                                horizontal: isLarge ? 12 : 8,
                                vertical: isLarge ? 6 : 4,
                              ),
                              decoration: BoxDecoration(
                                color: _comboMode
                                    ? OsmiumColors.accentOnGlass.withValues(
                                        alpha: 0.28,
                                      )
                                    : Colors.white.withValues(alpha: 0.08),
                                borderRadius: BorderRadius.circular(
                                  isLarge ? 9 : 7,
                                ),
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
                                    size: isLarge ? 18 : 15,
                                    color: _comboMode
                                        ? OsmiumColors.accentOnGlass
                                        : Colors.white70,
                                  ),
                                  const SizedBox(width: 4),
                                  Text(
                                    '组合键',
                                    style: TextStyle(
                                      fontFamily: OsmiumTheme.fontFamily,
                                      fontSize: isLarge ? 13.5 : 11.5,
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
                        Expanded(
                          child: ListView(
                            scrollDirection: Axis.horizontal,
                            children: [
                              _KeyChip(
                                label: 'Esc',
                                large: isLarge,
                                onTap: () => _tapPcKey(WinKeys.esc),
                              ),
                              _KeyChip(
                                label: 'Tab',
                                large: isLarge,
                                onTap: () => _tapPcKey(WinKeys.tab),
                              ),
                              _KeyChip(
                                label: 'Ctrl',
                                active: _ctrlSticky,
                                large: isLarge,
                                onTap: () => _onModifierTap('ctrl'),
                              ),
                              _KeyChip(
                                label: 'Alt',
                                active: _altSticky,
                                large: isLarge,
                                onTap: () => _onModifierTap('alt'),
                              ),
                              _KeyChip(
                                label: 'Shift',
                                active: _shiftSticky,
                                large: isLarge,
                                onTap: () => _onModifierTap('shift'),
                              ),
                              _KeyChip(
                                label: 'Win',
                                active: _winSticky,
                                large: isLarge,
                                onTap: () => _onModifierTap('win'),
                              ),
                              _KeyChip(
                                label: 'Del',
                                large: isLarge,
                                onTap: () => _tapPcKey(WinKeys.delete),
                              ),
                              for (final combo in widget.customCombos)
                                _KeyChip(
                                  label: combo.displayLabel,
                                  large: isLarge,
                                  onTap: () {
                                    final keys = combo.resolveKeys();
                                    if (keys.isNotEmpty) {
                                      OsmiumHaptics.selection();
                                      widget.controller.sendCombo(keys);
                                    }
                                  },
                                  onLongPress:
                                      widget.onCustomCombosChanged == null
                                      ? null
                                      : () => _openComboEditor(existing: combo),
                                ),
                              if (widget.onCustomCombosChanged != null)
                                _KeyChip(
                                  label: '+ 组合键',
                                  accent: true,
                                  large: isLarge,
                                  margin: EdgeInsets.zero,
                                  onTap: () => _openComboEditor(),
                                ),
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
                            margin: EdgeInsets.only(left: isLarge ? 8 : 6),
                            onTap: () {
                              OsmiumHaptics.selection();
                              widget.onPreferredKeyboardTypeChanged!(
                                currentAsPref,
                              );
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
                          margin: EdgeInsets.only(left: isLarge ? 8 : 6),
                          onTap: () {
                            if (isIme) {
                              _draftMode = false;
                              widget.onModeChanged(KeyboardOverlayMode.pcFull);
                            } else {
                              widget.onModeChanged(
                                KeyboardOverlayMode.systemIme,
                              );
                            }
                          },
                        ),
                        _KeyChip(
                          label: '待发',
                          active: _draftMode,
                          large: isLarge,
                          margin: EdgeInsets.only(left: isLarge ? 8 : 6),
                          onTap: _toggleDraftMode,
                        ),
                        // Pinned outside the scroll so it is always in reach.
                        _KeyChip(
                          label: '收起',
                          large: isLarge,
                          margin: EdgeInsets.only(left: isLarge ? 8 : 6),
                          onTap: () =>
                              widget.onModeChanged(KeyboardOverlayMode.none),
                        ),
                      ],
                    ),
                  ),

                  if (isIme && _draftMode) ...[
                    SizedBox(height: isLarge ? 8 : 6),
                    Row(
                      children: [
                        Expanded(
                          child: Container(
                            height: ui.pcModBarHeight,
                            padding: EdgeInsets.symmetric(
                              horizontal: isLarge ? 14 : 10,
                            ),
                            decoration: BoxDecoration(
                              color: Colors.white.withValues(alpha: 0.08),
                              borderRadius: BorderRadius.circular(
                                isLarge ? 9 : 7,
                              ),
                              border: Border.all(
                                color: OsmiumColors.sessionGlassHairline,
                                width: 0.75,
                              ),
                            ),
                            child: TextField(
                              controller: _imeCtrl,
                              focusNode: _imeFocus,
                              style: TextStyle(
                                fontFamily: OsmiumTheme.fontFamily,
                                fontSize: isLarge ? 15 : 14,
                                color: Colors.white,
                              ),
                              decoration: InputDecoration(
                                border: InputBorder.none,
                                isDense: true,
                                hintText: '待发内容',
                                hintStyle: TextStyle(
                                  color: Colors.white38,
                                  fontSize: isLarge ? 14.5 : 13.5,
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
                    ),
                  ] else if (!isIme) ...[
                    SizedBox(height: isLarge ? 8 : 6),
                    _buildPcKeyboard(ui),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildPcKeyboard(DeviceUiMetrics ui) {
    final keyH = ui.pcKeyHeight;
    final keyFont = ui.pcKeyFontSize;
    final rowGap = ui.isLargeUi ? 6.0 : 4.0;
    final colGap = ui.isLargeUi ? 3.5 : 2.0;
    final row1 = _fnRow
        ? [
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
        : ['1', '2', '3', '4', '5', '6', '7', '8', '9', '0', '-', '='];
    const row2 = ['Q', 'W', 'E', 'R', 'T', 'Y', 'U', 'I', 'O', 'P', '[', ']'];
    const row3 = ['A', 'S', 'D', 'F', 'G', 'H', 'J', 'K', 'L', ';', '\''];
    const row4 = ['Z', 'X', 'C', 'V', 'B', 'N', 'M', ',', '.', '/'];

    WinKeySpec? resolve(String k) => switch (k) {
      'F1' => WinKeys.f1,
      'F2' => WinKeys.f2,
      'F3' => WinKeys.f3,
      'F4' => WinKeys.f4,
      'F5' => WinKeys.f5,
      'F6' => WinKeys.f6,
      'F7' => WinKeys.f7,
      'F8' => WinKeys.f8,
      'F9' => WinKeys.f9,
      'F10' => WinKeys.f10,
      'F11' => WinKeys.f11,
      'F12' => WinKeys.f12,
      _ => WinKeys.byLabel[k],
    };

    Widget keyRow(List<String> keys) {
      return Padding(
        padding: EdgeInsets.only(bottom: rowGap),
        child: Row(
          children: keys.map((label) {
            return Expanded(
              child: Padding(
                padding: EdgeInsets.symmetric(horizontal: colGap),
                child: _PcKey(
                  label: label,
                  height: keyH,
                  fontSize: keyFont,
                  onTap: () {
                    final spec = resolve(label);
                    if (spec != null) _tapPcKey(spec);
                  },
                ),
              ),
            );
          }).toList(),
        ),
      );
    }

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        keyRow(row1),
        keyRow(row2),
        Padding(
          padding: EdgeInsets.only(bottom: rowGap),
          child: Row(
            children: [
              ...row3.map(
                (label) => Expanded(
                  child: Padding(
                    padding: EdgeInsets.symmetric(horizontal: colGap),
                    child: _PcKey(
                      label: label,
                      height: keyH,
                      fontSize: keyFont,
                      onTap: () {
                        final spec = resolve(label);
                        if (spec != null) _tapPcKey(spec);
                      },
                    ),
                  ),
                ),
              ),
              Expanded(
                flex: 2,
                child: Padding(
                  padding: EdgeInsets.symmetric(horizontal: colGap),
                  child: _PcKey(
                    label: 'Enter',
                    height: keyH,
                    fontSize: keyFont,
                    accent: true,
                    onTap: () => _tapPcKey(WinKeys.enter),
                  ),
                ),
              ),
            ],
          ),
        ),
        Padding(
          padding: EdgeInsets.only(bottom: rowGap),
          child: Row(
            children: [
              Expanded(
                flex: 2,
                child: Padding(
                  padding: EdgeInsets.symmetric(horizontal: colGap),
                  child: _PcKey(
                    label: 'Fn',
                    height: keyH,
                    fontSize: keyFont,
                    active: _fnRow,
                    onTap: () => setState(() => _fnRow = !_fnRow),
                  ),
                ),
              ),
              ...row4.map(
                (label) => Expanded(
                  child: Padding(
                    padding: EdgeInsets.symmetric(horizontal: colGap),
                    child: _PcKey(
                      label: label,
                      height: keyH,
                      fontSize: keyFont,
                      onTap: () {
                        final spec = resolve(label);
                        if (spec != null) _tapPcKey(spec);
                      },
                    ),
                  ),
                ),
              ),
              Expanded(
                flex: 2,
                child: Padding(
                  padding: EdgeInsets.symmetric(horizontal: colGap),
                  child: _PcKey(
                    label: '⌫',
                    height: keyH,
                    fontSize: keyFont,
                    onTap: () => _tapPcKey(WinKeys.backspace),
                  ),
                ),
              ),
            ],
          ),
        ),
        Row(
          children: [
            Expanded(
              flex: 5,
              child: Padding(
                padding: EdgeInsets.symmetric(horizontal: colGap),
                child: _PcKey(
                  label: 'Space',
                  height: keyH,
                  fontSize: keyFont,
                  onTap: () => _tapPcKey(WinKeys.space),
                ),
              ),
            ),
            Expanded(
              child: Padding(
                padding: EdgeInsets.symmetric(horizontal: colGap),
                child: _PcKey(
                  label: '←',
                  height: keyH,
                  fontSize: keyFont,
                  onTap: () => _tapPcKey(WinKeys.arrowLeft),
                ),
              ),
            ),
            Expanded(
              child: Padding(
                padding: EdgeInsets.symmetric(horizontal: colGap),
                child: _PcKey(
                  label: '↑',
                  height: keyH,
                  fontSize: keyFont,
                  onTap: () => _tapPcKey(WinKeys.arrowUp),
                ),
              ),
            ),
            Expanded(
              child: Padding(
                padding: EdgeInsets.symmetric(horizontal: colGap),
                child: _PcKey(
                  label: '↓',
                  height: keyH,
                  fontSize: keyFont,
                  onTap: () => _tapPcKey(WinKeys.arrowDown),
                ),
              ),
            ),
            Expanded(
              child: Padding(
                padding: EdgeInsets.symmetric(horizontal: colGap),
                child: _PcKey(
                  label: '→',
                  height: keyH,
                  fontSize: keyFont,
                  onTap: () => _tapPcKey(WinKeys.arrowRight),
                ),
              ),
            ),
          ],
        ),
      ],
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
  static const List<String> _commonKeys = [
    'C', 'V', 'X', 'Z', 'Y', 'A', 'S', 'F', 'W', 'T', 'D', 'R', 'E', 'Q', 'P', 'L',
    'Tab', 'Enter', 'Esc', 'Space', 'Del', 'Backspace', 'PrtSc',
    'F1', 'F2', 'F3', 'F4', 'F5', 'F6', 'F7', 'F8', 'F9', 'F10', 'F11', 'F12',
    'Up', 'Down', 'Left', 'Right', 'Home', 'End', 'PgUp', 'PgDn',
    'B', 'G', 'H', 'I', 'J', 'K', 'M', 'N', 'O', 'U',
    '1', '2', '3', '4', '5', '6', '7', '8', '9', '0',
  ];

  late final Set<String> _mods;
  late String _selectedKey;
  late final TextEditingController _labelCtrl;

  @override
  void initState() {
    super.initState();
    final e = widget.existing;
    _mods = e != null ? Set<String>.from(e.modifiers) : <String>{'ctrl'};
    _selectedKey = e?.keyId.isNotEmpty == true ? e!.keyId : 'C';
    _labelCtrl = TextEditingController(
      text: e != null && e.label != CustomKeyCombo.buildAutoLabel(e.modifiers, e.keyId)
          ? e.label
          : '',
    );
  }

  @override
  void dispose() {
    _labelCtrl.dispose();
    super.dispose();
  }

  List<String> get _orderedMods => [
    for (final m in CustomKeyCombo.modifierOrder)
      if (_mods.contains(m)) m,
  ];

  String get _autoLabel => CustomKeyCombo.buildAutoLabel(_orderedMods, _selectedKey);

  void _save() {
    final mods = _orderedMods;
    if (mods.isEmpty && _selectedKey.isEmpty) return;
    final customName = _labelCtrl.text.trim();
    final id = widget.existing?.id ??
        'combo_${DateTime.now().microsecondsSinceEpoch}';
    final combo = CustomKeyCombo(
      id: id,
      label: customName.isNotEmpty ? customName : _autoLabel,
      modifiers: List<String>.unmodifiable(mods),
      keyId: _selectedKey,
    );
    if (combo.resolveKeys().isEmpty) return;
    Navigator.of(context).pop(_ComboEditorResult(savedCombo: combo));
  }

  @override
  Widget build(BuildContext context) {
    final isEdit = widget.existing != null;
    final preview = _labelCtrl.text.trim().isNotEmpty
        ? _labelCtrl.text.trim()
        : _autoLabel;

    return Dialog(
      backgroundColor: const Color(0xF2121723),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(16),
        side: BorderSide(
          color: OsmiumColors.accentOnGlass.withValues(alpha: 0.35),
          width: 1,
        ),
      ),
      insetPadding: const EdgeInsets.symmetric(horizontal: 20, vertical: 16),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 400, maxHeight: 460),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Icon(
                    Icons.keyboard_command_key_rounded,
                    size: 17,
                    color: OsmiumColors.accentOnGlass,
                  ),
                  const SizedBox(width: 6),
                  Text(
                    isEdit ? '编辑常用组合键' : '添加常用组合键',
                    style: const TextStyle(
                      fontSize: 14,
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
                        padding: EdgeInsets.symmetric(horizontal: 6, vertical: 2),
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
                        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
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
              // Modifiers row
              Row(
                children: [
                  const Text(
                    '修饰键',
                    style: TextStyle(fontSize: 11.5, color: Colors.white70),
                  ),
                  const SizedBox(width: 8),
                  for (final m in CustomKeyCombo.modifierOrder) ...[
                    GestureDetector(
                      onTap: () => setState(() {
                        if (!_mods.remove(m)) _mods.add(m);
                      }),
                      child: Container(
                        margin: const EdgeInsets.only(right: 6),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 5,
                        ),
                        decoration: BoxDecoration(
                          color: _mods.contains(m)
                              ? OsmiumColors.accentOnGlass
                              : Colors.white.withValues(alpha: 0.09),
                          borderRadius: BorderRadius.circular(7),
                        ),
                        child: Text(
                          CustomKeyCombo.modifierDisplay(m),
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w700,
                            color: _mods.contains(m)
                                ? const Color(0xFF002438)
                                : Colors.white,
                          ),
                        ),
                      ),
                    ),
                  ],
                ],
              ),
              const SizedBox(height: 10),
              // Main key picker
              const Text(
                '选择主按键（长按栏内已有组合键可编辑或删除）',
                style: TextStyle(fontSize: 11, color: Colors.white60),
              ),
              const SizedBox(height: 6),
              Flexible(
                child: SingleChildScrollView(
                  child: Wrap(
                    spacing: 5,
                    runSpacing: 5,
                    children: [
                      for (final k in _commonKeys)
                        GestureDetector(
                          onTap: () => setState(() => _selectedKey = k),
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 9,
                              vertical: 5,
                            ),
                            decoration: BoxDecoration(
                              color: _selectedKey == k
                                  ? OsmiumColors.accentOnGlass
                                  : Colors.white.withValues(alpha: 0.08),
                              borderRadius: BorderRadius.circular(6),
                              border: Border.all(
                                color: _selectedKey == k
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
                                color: _selectedKey == k
                                    ? const Color(0xFF002438)
                                    : Colors.white,
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 10),
              // Custom label field
              Row(
                children: [
                  Expanded(
                    child: Container(
                      height: 34,
                      padding: const EdgeInsets.symmetric(horizontal: 10),
                      decoration: BoxDecoration(
                        color: Colors.white.withValues(alpha: 0.07),
                        borderRadius: BorderRadius.circular(8),
                        border: Border.all(color: Colors.white12, width: 0.75),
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
                          hintText: '自定义名称（默认：$_autoLabel）',
                          hintStyle: const TextStyle(
                            fontSize: 12,
                            color: Colors.white38,
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              Row(
                children: [
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 9,
                      vertical: 4,
                    ),
                    decoration: BoxDecoration(
                      color: OsmiumColors.accentOnGlass.withValues(alpha: 0.16),
                      borderRadius: BorderRadius.circular(7),
                    ),
                    child: Text(
                      preview,
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w700,
                        color: OsmiumColors.accentOnGlass,
                      ),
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
                    style: FilledButton.styleFrom(
                      backgroundColor: OsmiumColors.accentOnGlass,
                      foregroundColor: const Color(0xFF002438),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 14,
                        vertical: 6,
                      ),
                      minimumSize: Size.zero,
                    ),
                    onPressed: _save,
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
}

class _KeyChip extends StatelessWidget {
  const _KeyChip({
    super.key,
    required this.label,
    required this.onTap,
    this.onLongPress,
    this.active = false,
    this.accent = false,
    this.large = false,
    this.margin = const EdgeInsets.only(right: 6),
  });

  final String label;
  final VoidCallback onTap;
  final VoidCallback? onLongPress;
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
      onLongPress: onLongPress,
      child: Container(
        margin: margin,
        padding: EdgeInsets.symmetric(horizontal: large ? 13 : 10),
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
        child: Text(
          label,
          style: TextStyle(
            fontFamily: OsmiumTheme.fontFamily,
            fontSize: large ? 13.5 : 12,
            fontWeight: FontWeight.w600,
            color: fg,
          ),
        ),
      ),
    );
  }
}

class _PcKey extends StatelessWidget {
  const _PcKey({
    required this.label,
    required this.onTap,
    this.active = false,
    this.accent = false,
    this.height = 34,
    this.fontSize = 13,
  });

  final String label;
  final VoidCallback onTap;
  final bool active;
  final bool accent;
  final double height;
  final double fontSize;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        height: height,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: active
              ? OsmiumColors.accentOnGlass
              : accent
              ? OsmiumColors.accentOnGlass.withValues(alpha: 0.22)
              : Colors.white.withValues(alpha: 0.10),
          borderRadius: BorderRadius.circular(height >= 42 ? 8 : 6),
          border: Border.all(
            color: OsmiumColors.sessionGlassHairline,
            width: 0.6,
          ),
        ),
        child: Text(
          label,
          maxLines: 1,
          style: TextStyle(
            fontFamily: OsmiumTheme.fontFamily,
            fontSize: label.length > 2 ? (fontSize - 2) : fontSize,
            fontWeight: FontWeight.w500,
            color: active ? const Color(0xFF002438) : Colors.white,
          ),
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
/// visible local input box.
///
/// Key reliability invariants (eliminates dropped symbols, dropped rapid chars,
/// and aborted voice dictation):
/// 1. NEVER calls `conn.setEditingState(_idleValue)` after each non-composing
///    commit (symbols/punctuation/digits/voice dictation). That async IPC raced
///    against Android IMEs (`commitText`/`restartInput`) and dropped symbols!
/// 2. Lets the shadow buffer grow freely while typing and only compacts it on a
///    trailing idle debounce (650ms with no edits and no active composition).
/// 3. Diffs on UTF-16 surrogate-pair boundaries, preserves auto-paired text
///    after `composing.end`, and flushes uncommitted composing text on Enter/close.
class _DirectImeClient with TextInputClient {
  _DirectImeClient({
    required this.onCommitText,
    required this.onBackspace,
    required this.onEnter,
  });

  final ValueChanged<String> onCommitText;
  final ValueChanged<int> onBackspace;
  final VoidCallback onEnter;

  static const int _sentinelCodeUnit = 0x200B;
  static const String _sentinelChar = '\u200B';
  static const int _sentinelCount = 16;
  static final String _sentinel = _sentinelChar * _sentinelCount;
  static final TextEditingValue _idleValue = TextEditingValue(
    text: _sentinel,
    selection: const TextSelection.collapsed(offset: _sentinelCount),
  );

  static const TextInputConfiguration _config = TextInputConfiguration(
    inputType: TextInputType.multiline,
    inputAction: TextInputAction.newline,
    autocorrect: false,
    enableSuggestions: true,
    enableIMEPersonalizedLearning: false,
  );

  TextInputConnection? _connection;
  TextEditingValue _lastValue = _idleValue;
  int _anchorSentinels = _sentinelCount;
  String _sentPrefix = '';
  int lastEditMs = 0;
  Timer? _idleCompactTimer;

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
    final remaining = text.substring(leading).replaceAll(_sentinelChar, '');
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
    if (textLen <= 96 && leadingSentinels > 3) {
      return;
    }
    _idleCompactTimer = Timer(const Duration(milliseconds: 650), () {
      _idleCompactTimer = null;
      final conn = _connection;
      if (conn == null || !conn.attached) return;
      final c = _lastValue.composing;
      final stillComposing =
          c.isValid && !c.isCollapsed && c.start >= 0 && c.end <= _lastValue.text.length;
      if (stillComposing) return;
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
    final committed = rawCommitted.contains(_sentinelChar)
        ? rawCommitted.replaceAll(_sentinelChar, '')
        : rawCommitted;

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
      if (leadingSentinels <= 1 && committed.isEmpty) {
        // Only refill immediately if user backspaced all 16 sentinels down to 0-1
        _resetBufferNow();
      } else {
        // Otherwise NEVER call setEditingState mid-typing; compact only after 650ms idle!
        _scheduleIdleCompactIfNeeded(leadingSentinels, text.length);
      }
    }
  }

  @override
  void performAction(TextInputAction action) {
    lastEditMs = DateTime.now().millisecondsSinceEpoch;
    flushComposing();
    onEnter();
    _resetBufferNow();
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

