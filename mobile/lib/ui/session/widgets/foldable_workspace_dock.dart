import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../../core/constants/osmium_constants.dart';
import '../../../core/layout/device_form_factor.dart';
import '../../../core/models/osmium_settings.dart';
import '../../../core/theme/osmium_motion.dart';
import '../../../services/session/remote_session_controller.dart';
import 'session_signals.dart';

/// Dedicated auxiliary workspace dock rendered on the secondary fold pane:
/// - Bottom half on Dual-Fold Tabletop (half-opened), Dual-Fold Square unfolded,
///   or Portrait Tri-Fold 2+1
/// - Right (or left) 1/3 side wing on Landscape Tri-Fold 2+1
///
/// Houses three switchable productivity modules:
/// 1. Full PC virtual keyboard (Esc/Tab/Ctrl/Alt/Win/Shift/F1-F12/Arrows)
/// 2. Precision large trackpad + physical L/M/R mouse buttons + scroll rail
/// 3. Shortcut macro deck (edit/window/system/dev + user custom key combos)
class FoldableWorkspaceDock extends StatefulWidget {
  const FoldableWorkspaceDock({
    super.key,
    required this.controller,
    required this.signals,
    required this.settings,
    required this.layout,
    required this.activeTab,
    required this.onTabChanged,
    required this.onCollapse,
    required this.onOpenSystemIme,
  });

  final RemoteSessionController controller;
  final SessionSignals signals;
  final OsmiumSettings settings;
  final DeviceLayoutMetrics layout;
  final FoldDockTab activeTab;
  final ValueChanged<FoldDockTab> onTabChanged;
  final VoidCallback onCollapse;
  final VoidCallback onOpenSystemIme;

  @override
  State<FoldableWorkspaceDock> createState() => _FoldableWorkspaceDockState();
}

class _FoldableWorkspaceDockState extends State<FoldableWorkspaceDock> {
  // Sticky modifier state for PC keyboard & quick modifier row.
  bool _ctrl = false;
  bool _alt = false;
  bool _shift = false;
  bool _win = false;
  bool _showFnRow = false;

  // Precision trackpad state.
  Offset _cursorNorm = const Offset(0.5, 0.5);
  final Map<int, Offset> _padPointers = <int, Offset>{};
  int? _primaryPadPointer;
  Offset? _padDownPos;
  DateTime? _padDownTime;
  DateTime? _lastTapTime;
  bool _padMoved = false;
  bool _padTwoFingerMode = false;
  Offset? _lastTwoFingerCenter;
  double _wheelAccumY = 0;
  double _wheelAccumX = 0;

  // Hardware-style L/M/R mouse buttons state.
  bool _leftDown = false;
  bool _middleDown = false;
  bool _rightDown = false;

  // Scroll rail drag accumulator.
  double _scrollRailAccum = 0;
  Timer? _scrollRepeatTimer;

  @override
  void didUpdateWidget(covariant FoldableWorkspaceDock oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.activeTab != widget.activeTab) {
      _releaseAllMouseButtons();
      if (oldWidget.activeTab == FoldDockTab.keyboard) {
        _releaseAllModifiers();
      }
    }
  }

  @override
  void dispose() {
    _scrollRepeatTimer?.cancel();
    _releaseAllModifiers();
    _releaseAllMouseButtons();
    super.dispose();
  }

  void _haptic([bool strong = false]) {
    if (!widget.settings.enableHaptics) return;
    if (strong) {
      HapticFeedback.mediumImpact();
    } else {
      HapticFeedback.selectionClick();
    }
  }

  void _releaseAllModifiers() {
    if (_ctrl) {
      widget.controller.sendKey(WinKeys.lCtrl, false);
      _ctrl = false;
    }
    if (_alt) {
      widget.controller.sendKey(WinKeys.lAlt, false);
      _alt = false;
    }
    if (_shift) {
      widget.controller.sendKey(WinKeys.lShift, false);
      _shift = false;
    }
    if (_win) {
      widget.controller.sendKey(WinKeys.lWin, false);
      _win = false;
    }
  }

  void _releaseAllMouseButtons() {
    if (_leftDown) {
      widget.controller.sendMouseButton(1, false);
      _leftDown = false;
    }
    if (_middleDown) {
      widget.controller.sendMouseButton(2, false);
      _middleDown = false;
    }
    if (_rightDown) {
      widget.controller.sendMouseButton(3, false);
      _rightDown = false;
    }
  }

  void _toggleModifier(String id) {
    _haptic();
    setState(() {
      switch (id) {
        case 'ctrl':
          _ctrl = !_ctrl;
          widget.controller.sendKey(WinKeys.lCtrl, _ctrl);
          break;
        case 'alt':
          _alt = !_alt;
          widget.controller.sendKey(WinKeys.lAlt, _alt);
          break;
        case 'shift':
          _shift = !_shift;
          widget.controller.sendKey(WinKeys.lShift, _shift);
          break;
        case 'win':
          _win = !_win;
          widget.controller.sendKey(WinKeys.lWin, _win);
          break;
      }
    });
  }

  void _tapPcKey(WinKeySpec spec) {
    _haptic();
    widget.controller.tapKey(spec);
    if (_ctrl || _alt || _shift || _win) {
      Future<void>.delayed(const Duration(milliseconds: 60), () {
        if (!mounted) return;
        setState(_releaseAllModifiers);
      });
    }
  }

  void _triggerMacro(List<WinKeySpec> keys) {
    _haptic(true);
    widget.controller.sendCombo(keys);
  }

  // ── Trackpad pointer handling ──────────────────────────────────────────

  void _onPadPointerDown(PointerDownEvent e) {
    _padPointers[e.pointer] = e.localPosition;
    if (_padPointers.length == 1) {
      _primaryPadPointer = e.pointer;
      _padDownPos = e.localPosition;
      _padDownTime = DateTime.now();
      _padMoved = false;
      _padTwoFingerMode = false;
      _lastTwoFingerCenter = null;
    } else if (_padPointers.length >= 2) {
      _padTwoFingerMode = true;
      _padMoved = false;
      _wheelAccumX = 0;
      _wheelAccumY = 0;
      _lastTwoFingerCenter = _centroid(_padPointers.values);
    }
  }

  void _onPadPointerMove(PointerMoveEvent e, Size padSize) {
    final prev = _padPointers[e.pointer];
    _padPointers[e.pointer] = e.localPosition;
    if (prev == null) return;

    if (_padTwoFingerMode && _padPointers.length >= 2) {
      final center = _centroid(_padPointers.values);
      if (_lastTwoFingerCenter != null) {
        final delta = center - _lastTwoFingerCenter!;
        if (delta.distance > 1.5) _padMoved = true;
        final sens = widget.settings.scrollSensitivity.clamp(0.4, 3.0);
        final sign = widget.settings.reverseScrollDirection ? -1 : 1;
        _wheelAccumY += delta.dy * sens;
        _wheelAccumX += delta.dx * sens;
        const stepPx = 14.0;
        var stepsY = 0;
        while (_wheelAccumY.abs() >= stepPx) {
          stepsY += _wheelAccumY > 0 ? 1 : -1;
          _wheelAccumY -= (_wheelAccumY > 0 ? stepPx : -stepPx);
        }
        var stepsX = 0;
        while (_wheelAccumX.abs() >= stepPx) {
          stepsX += _wheelAccumX > 0 ? 1 : -1;
          _wheelAccumX -= (_wheelAccumX > 0 ? stepPx : -stepPx);
        }
        if (stepsY != 0 || stepsX != 0) {
          widget.controller.sendMouseWheel(
            dx: stepsX * 120 * sign,
            dy: stepsY * 120 * sign,
          );
        }
      }
      _lastTwoFingerCenter = center;
      return;
    }

    if (e.pointer != _primaryPadPointer) return;
    final delta = e.localPosition - prev;
    if (_padDownPos != null && (e.localPosition - _padDownPos!).distance > 6) {
      _padMoved = true;
    }
    if (delta.distanceSquared <= 0.0001) return;

    final speed = delta.distance;
    final accel = speed < 2.2
        ? 0.62
        : (speed > 14 ? 1.55 : 0.62 + (speed - 2.2) * 0.078);
    final sens = widget.settings.cursorSensitivity.clamp(0.4, 3.0) * accel;

    if (widget.settings.controlMode == ControlMode.gameRelative) {
      widget.controller.sendRelativeMouse(delta.dx * sens, delta.dy * sens);
      return;
    }

    final spanX = math.max(160.0, padSize.width * 0.88);
    final spanY = math.max(120.0, padSize.height * 0.88);
    final nx = (_cursorNorm.dx + (delta.dx * sens) / spanX).clamp(0.0, 1.0);
    final ny = (_cursorNorm.dy + (delta.dy * sens) / spanY).clamp(0.0, 1.0);
    _cursorNorm = Offset(nx, ny);
    widget.controller.sendAbsoluteMouse(nx, ny);
  }

  void _onPadPointerUp(PointerUpEvent e) {
    _padPointers.remove(e.pointer);
    final now = DateTime.now();

    if (_padTwoFingerMode) {
      if (_padPointers.isEmpty) {
        if (!_padMoved &&
            _padDownTime != null &&
            now.difference(_padDownTime!).inMilliseconds < 280) {
          _haptic(true);
          widget.controller.sendMouseClick(3);
        }
        _padTwoFingerMode = false;
        _lastTwoFingerCenter = null;
      }
      return;
    }

    if (e.pointer == _primaryPadPointer) {
      if (!_padMoved &&
          _padDownTime != null &&
          now.difference(_padDownTime!).inMilliseconds < 260) {
        _haptic();
        if (_lastTapTime != null &&
            now.difference(_lastTapTime!).inMilliseconds < 280) {
          widget.controller.sendMouseClick(1);
          _lastTapTime = null;
        } else {
          widget.controller.sendMouseClick(1);
          _lastTapTime = now;
        }
      }
      _primaryPadPointer = null;
      _padDownPos = null;
    }
  }

  void _onPadPointerCancel(PointerCancelEvent e) {
    _padPointers.remove(e.pointer);
    if (_padPointers.isEmpty) {
      _primaryPadPointer = null;
      _padTwoFingerMode = false;
      _lastTwoFingerCenter = null;
    }
  }

  Offset _centroid(Iterable<Offset> pts) {
    var sx = 0.0;
    var sy = 0.0;
    var n = 0;
    for (final p in pts) {
      sx += p.dx;
      sy += p.dy;
      n++;
    }
    if (n == 0) return Offset.zero;
    return Offset(sx / n, sy / n);
  }

  void _setMouseButton(int button, bool down) {
    if (down) _haptic();
    setState(() {
      if (button == 1) _leftDown = down;
      if (button == 2) _middleDown = down;
      if (button == 3) _rightDown = down;
    });
    if (widget.settings.controlMode != ControlMode.gameRelative && down) {
      widget.controller.sendAbsoluteMouseReliable(
        _cursorNorm.dx,
        _cursorNorm.dy,
      );
    }
    widget.controller.sendMouseButton(button, down);
  }

  void _emitScrollStep(int dir) {
    final sign = widget.settings.reverseScrollDirection ? -1 : 1;
    widget.controller.sendMouseWheel(dy: dir * 120 * sign);
  }

  void _startScrollRepeat(int dir) {
    _haptic();
    _emitScrollStep(dir);
    _scrollRepeatTimer?.cancel();
    _scrollRepeatTimer = Timer.periodic(
      const Duration(milliseconds: 95),
      (_) => _emitScrollStep(dir),
    );
  }

  void _stopScrollRepeat() {
    _scrollRepeatTimer?.cancel();
    _scrollRepeatTimer = null;
  }

  @override
  Widget build(BuildContext context) {
    final pad = MediaQuery.of(context).padding;
    final isSideWing =
        widget.layout.dockPlacement == FoldDockPlacement.right ||
        widget.layout.dockPlacement == FoldDockPlacement.left;
    final bottomPad = isSideWing ? pad.bottom : math.max(pad.bottom, 6.0);
    final rightPad = widget.layout.dockPlacement == FoldDockPlacement.right
        ? pad.right
        : 0.0;
    final leftPad = widget.layout.dockPlacement == FoldDockPlacement.left
        ? pad.left
        : 0.0;

    return Container(
      key: const ValueKey<String>('foldableDockRoot'),
      decoration: BoxDecoration(
        color: const Color(0xFF0E1117),
        border: Border(
          top: isSideWing
              ? BorderSide.none
              : BorderSide(color: Colors.white.withValues(alpha: 0.14)),
          left: widget.layout.dockPlacement == FoldDockPlacement.right
              ? BorderSide(color: Colors.white.withValues(alpha: 0.14))
              : BorderSide.none,
          right: widget.layout.dockPlacement == FoldDockPlacement.left
              ? BorderSide(color: Colors.white.withValues(alpha: 0.14))
              : BorderSide.none,
        ),
      ),
      padding: EdgeInsets.fromLTRB(
        leftPad + 8,
        isSideWing ? math.max(pad.top, 6.0) : 6,
        rightPad + 8,
        bottomPad + 4,
      ),
      child: Column(
        children: [
          _buildHeaderBar(isSideWing),
          const SizedBox(height: 6),
          Expanded(
            child: LayoutBuilder(
              builder: (context, constraints) {
                final reduced = OsmiumMotion.reduced(context);
                return AnimatedSwitcher(
                  duration: reduced
                      ? Duration.zero
                      : const Duration(milliseconds: 220),
                  switchInCurve: Curves.easeOutCubic,
                  switchOutCurve: Curves.easeInCubic,
                  transitionBuilder: (child, animation) {
                    final offset = Tween<Offset>(
                      begin: const Offset(0, 0.08),
                      end: Offset.zero,
                    ).animate(animation);
                    return FadeTransition(
                      opacity: animation,
                      child: SlideTransition(position: offset, child: child),
                    );
                  },
                  child: KeyedSubtree(
                    key: ValueKey<FoldDockTab>(widget.activeTab),
                    child: switch (widget.activeTab) {
                      FoldDockTab.keyboard =>
                        _buildKeyboardPane(constraints, isSideWing),
                      FoldDockTab.trackpad =>
                        _buildTrackpadPane(constraints, isSideWing),
                      FoldDockTab.macros =>
                        _buildMacrosPane(constraints, isSideWing),
                    },
                  ),
                );
              },
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildHeaderBar(bool isSideWing) {
    final isLarge = widget.layout.ui.isLargeUi;
    return SizedBox(
      height: isLarge ? 42 : 34,
      child: Row(
        children: [
          Expanded(
            child: Container(
              padding: const EdgeInsets.all(2),
              decoration: BoxDecoration(
                color: Colors.white.withValues(alpha: 0.07),
                borderRadius: BorderRadius.circular(isLarge ? 12 : 10),
              ),
              child: Row(
                children: [
                  for (final tab in FoldDockTab.values)
                    Expanded(
                      child: GestureDetector(
                        key: ValueKey<String>('foldableDockTab_${tab.name}'),
                        behavior: HitTestBehavior.opaque,
                        onTap: () {
                          _haptic();
                          widget.onTabChanged(tab);
                        },
                        child: AnimatedContainer(
                          duration: const Duration(milliseconds: 160),
                          alignment: Alignment.center,
                          decoration: BoxDecoration(
                            color: widget.activeTab == tab
                                ? const Color(0xFF2B6DF8)
                                : Colors.transparent,
                            borderRadius: BorderRadius.circular(
                              isLarge ? 10 : 8,
                            ),
                          ),
                          child: Row(
                            mainAxisAlignment: MainAxisAlignment.center,
                            children: [
                              Icon(
                                _tabIcon(tab),
                                size: isLarge ? 16 : 13,
                                color: widget.activeTab == tab
                                    ? Colors.white
                                    : Colors.white70,
                              ),
                              if (!isSideWing ||
                                  widget.layout.dockViewportRect.width >=
                                      260) ...[
                                const SizedBox(width: 5),
                                Flexible(
                                  child: Text(
                                    tab.label,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: isLarge ? 13 : 11.5,
                                      fontWeight: widget.activeTab == tab
                                          ? FontWeight.w700
                                          : FontWeight.w500,
                                      color: widget.activeTab == tab
                                          ? Colors.white
                                          : Colors.white70,
                                    ),
                                  ),
                                ),
                              ],
                            ],
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
          const SizedBox(width: 6),
          if (!isSideWing)
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
              decoration: BoxDecoration(
                color: const Color(0xFF2B6DF8).withValues(alpha: 0.16),
                borderRadius: BorderRadius.circular(8),
                border: Border.all(
                  color: const Color(0xFF2B6DF8).withValues(alpha: 0.35),
                ),
              ),
              child: Text(
                widget.layout.dockHeaderLabel,
                style: const TextStyle(
                  fontSize: 10.5,
                  fontWeight: FontWeight.w600,
                  color: Color(0xFF93B8FF),
                ),
              ),
            ),
          if (!isSideWing) const SizedBox(width: 4),
          _headerIconButton(
            key: const ValueKey<String>('foldableDockSystemIme'),
            icon: Icons.translate_rounded,
            tooltip: '中文输入法',
            onTap: () {
              _haptic();
              widget.onOpenSystemIme();
            },
          ),
          const SizedBox(width: 4),
          _headerIconButton(
            key: const ValueKey<String>('foldableDockCollapse'),
            icon: isSideWing
                ? Icons.chevron_right_rounded
                : Icons.keyboard_arrow_down_rounded,
            tooltip: '收起底座（全屏画面）',
            onTap: () {
              _haptic();
              widget.onCollapse();
            },
          ),
        ],
      ),
    );
  }

  IconData _tabIcon(FoldDockTab tab) {
    switch (tab) {
      case FoldDockTab.keyboard:
        return Icons.keyboard_alt_outlined;
      case FoldDockTab.trackpad:
        return Icons.mouse_outlined;
      case FoldDockTab.macros:
        return Icons.bolt_rounded;
    }
  }

  Widget _headerIconButton({
    Key? key,
    required IconData icon,
    required String tooltip,
    required VoidCallback onTap,
  }) {
    final isLarge = widget.layout.ui.isLargeUi;
    final sz = isLarge ? 38.0 : 30.0;
    return Tooltip(
      message: tooltip,
      child: GestureDetector(
        key: key,
        onTap: onTap,
        child: Container(
          width: sz,
          height: sz,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: Colors.white.withValues(alpha: 0.08),
            borderRadius: BorderRadius.circular(isLarge ? 10 : 8),
          ),
          child: Icon(icon, size: isLarge ? 20 : 17, color: Colors.white70),
        ),
      ),
    );
  }

  // ── Mode 1: Full PC Virtual Keyboard ───────────────────────────────────

  Widget _buildKeyboardPane(BoxConstraints c, bool isSideWing) {
    final narrow = isSideWing || c.maxWidth < 340;
    final rowGap = c.maxHeight < 185 ? 3.0 : 4.5;

    if (narrow) {
      return Column(
        children: [
          _buildModifierStrip(compact: true),
          SizedBox(height: rowGap),
          Expanded(
            child: Column(
              children: [
                _buildKeyRow(const [
                  _KeyDef('Esc', WinKeys.esc),
                  _KeyDef('Tab', WinKeys.tab),
                  _KeyDef('Del', WinKeys.delete),
                  _KeyDef('⌫', WinKeys.backspace),
                ]),
                SizedBox(height: rowGap),
                _buildKeyRow(const [
                  _KeyDef('1', null, labelKey: '1'),
                  _KeyDef('2', null, labelKey: '2'),
                  _KeyDef('3', null, labelKey: '3'),
                  _KeyDef('4', null, labelKey: '4'),
                  _KeyDef('5', null, labelKey: '5'),
                ]),
                SizedBox(height: rowGap),
                _buildKeyRow(const [
                  _KeyDef('6', null, labelKey: '6'),
                  _KeyDef('7', null, labelKey: '7'),
                  _KeyDef('8', null, labelKey: '8'),
                  _KeyDef('9', null, labelKey: '9'),
                  _KeyDef('0', null, labelKey: '0'),
                ]),
                SizedBox(height: rowGap),
                _buildKeyRow(const [
                  _KeyDef('Home', WinKeys.home),
                  _KeyDef('↑', WinKeys.arrowUp),
                  _KeyDef('End', WinKeys.end),
                  _KeyDef('PgUp', WinKeys.pageUp),
                ]),
                SizedBox(height: rowGap),
                _buildKeyRow(const [
                  _KeyDef('←', WinKeys.arrowLeft),
                  _KeyDef('↓', WinKeys.arrowDown),
                  _KeyDef('→', WinKeys.arrowRight),
                  _KeyDef('PgDn', WinKeys.pageDown),
                ]),
                SizedBox(height: rowGap),
                _buildKeyRow(const [
                  _KeyDef('Space', WinKeys.space, flex: 2),
                  _KeyDef('Enter ↵', WinKeys.enter, flex: 2, accent: true),
                ]),
              ],
            ),
          ),
        ],
      );
    }

    return Column(
      children: [
        _buildModifierStrip(compact: false),
        SizedBox(height: rowGap),
        if (_showFnRow) ...[
          Expanded(
            child: _buildKeyRow(const [
              _KeyDef('F1', WinKeys.f1),
              _KeyDef('F2', WinKeys.f2),
              _KeyDef('F3', WinKeys.f3),
              _KeyDef('F4', WinKeys.f4),
              _KeyDef('F5', WinKeys.f5),
              _KeyDef('F6', WinKeys.f6),
              _KeyDef('F7', WinKeys.f7),
              _KeyDef('F8', WinKeys.f8),
              _KeyDef('F9', WinKeys.f9),
              _KeyDef('F10', WinKeys.f10),
              _KeyDef('F11', WinKeys.f11),
              _KeyDef('F12', WinKeys.f12),
            ]),
          ),
          SizedBox(height: rowGap),
        ] else ...[
          Expanded(
            child: _buildKeyRow(const [
              _KeyDef('1', null, labelKey: '1'),
              _KeyDef('2', null, labelKey: '2'),
              _KeyDef('3', null, labelKey: '3'),
              _KeyDef('4', null, labelKey: '4'),
              _KeyDef('5', null, labelKey: '5'),
              _KeyDef('6', null, labelKey: '6'),
              _KeyDef('7', null, labelKey: '7'),
              _KeyDef('8', null, labelKey: '8'),
              _KeyDef('9', null, labelKey: '9'),
              _KeyDef('0', null, labelKey: '0'),
              _KeyDef('-', null, labelKey: '-'),
              _KeyDef('⌫', WinKeys.backspace, flex: 14),
            ]),
          ),
          SizedBox(height: rowGap),
        ],
        Expanded(
          child: _buildKeyRow(const [
            _KeyDef('Tab', WinKeys.tab, flex: 12),
            _KeyDef('Q', null, labelKey: 'Q'),
            _KeyDef('W', null, labelKey: 'W'),
            _KeyDef('E', null, labelKey: 'E'),
            _KeyDef('R', null, labelKey: 'R'),
            _KeyDef('T', null, labelKey: 'T'),
            _KeyDef('Y', null, labelKey: 'Y'),
            _KeyDef('U', null, labelKey: 'U'),
            _KeyDef('I', null, labelKey: 'I'),
            _KeyDef('O', null, labelKey: 'O'),
            _KeyDef('P', null, labelKey: 'P'),
            _KeyDef('Del', WinKeys.delete, flex: 12),
          ]),
        ),
        SizedBox(height: rowGap),
        Expanded(
          child: _buildKeyRow(const [
            _KeyDef('A', null, labelKey: 'A'),
            _KeyDef('S', null, labelKey: 'S'),
            _KeyDef('D', null, labelKey: 'D'),
            _KeyDef('F', null, labelKey: 'F'),
            _KeyDef('G', null, labelKey: 'G'),
            _KeyDef('H', null, labelKey: 'H'),
            _KeyDef('J', null, labelKey: 'J'),
            _KeyDef('K', null, labelKey: 'K'),
            _KeyDef('L', null, labelKey: 'L'),
            _KeyDef(';', null, labelKey: ';'),
            _KeyDef('Enter', WinKeys.enter, flex: 18, accent: true),
          ]),
        ),
        SizedBox(height: rowGap),
        Expanded(
          child: _buildKeyRow(const [
            _KeyDef('Z', null, labelKey: 'Z'),
            _KeyDef('X', null, labelKey: 'X'),
            _KeyDef('C', null, labelKey: 'C'),
            _KeyDef('V', null, labelKey: 'V'),
            _KeyDef('B', null, labelKey: 'B'),
            _KeyDef('N', null, labelKey: 'N'),
            _KeyDef('M', null, labelKey: 'M'),
            _KeyDef(',', null, labelKey: ','),
            _KeyDef('.', null, labelKey: '.'),
            _KeyDef('↑', WinKeys.arrowUp),
            _KeyDef('/', null, labelKey: '/'),
          ]),
        ),
        SizedBox(height: rowGap),
        Expanded(
          child: _buildKeyRow(const [
            _KeyDef('Esc', WinKeys.esc, flex: 12),
            _KeyDef('Home', WinKeys.home, flex: 12),
            _KeyDef('Space', WinKeys.space, flex: 38),
            _KeyDef('End', WinKeys.end, flex: 12),
            _KeyDef('←', WinKeys.arrowLeft, flex: 10),
            _KeyDef('↓', WinKeys.arrowDown, flex: 10),
            _KeyDef('→', WinKeys.arrowRight, flex: 10),
          ]),
        ),
      ],
    );
  }

  Widget _buildModifierStrip({required bool compact}) {
    return SizedBox(
      height: compact ? 28 : 30,
      child: ListView(
        scrollDirection: Axis.horizontal,
        children: [
          _modChip('Fn', _showFnRow, () {
            _haptic();
            setState(() => _showFnRow = !_showFnRow);
          }),
          const SizedBox(width: 4),
          _modChip('Ctrl', _ctrl, () => _toggleModifier('ctrl')),
          const SizedBox(width: 4),
          _modChip('Alt', _alt, () => _toggleModifier('alt')),
          const SizedBox(width: 4),
          _modChip('Shift', _shift, () => _toggleModifier('shift')),
          const SizedBox(width: 4),
          _modChip('Win', _win, () => _toggleModifier('win')),
          const SizedBox(width: 6),
          _quickChip('Esc', () => _tapPcKey(WinKeys.esc)),
          const SizedBox(width: 4),
          _quickChip('Tab', () => _tapPcKey(WinKeys.tab)),
          const SizedBox(width: 4),
          _quickChip('PgUp', () => _tapPcKey(WinKeys.pageUp)),
          const SizedBox(width: 4),
          _quickChip('PgDn', () => _tapPcKey(WinKeys.pageDown)),
          if (_ctrl || _alt || _shift || _win) ...[
            const SizedBox(width: 6),
            _quickChip('释放组合', () {
              _haptic();
              setState(_releaseAllModifiers);
            }, highlight: true),
          ],
        ],
      ),
    );
  }

  Widget _modChip(String label, bool active, VoidCallback onTap) {
    return GestureDetector(
      key: ValueKey<String>('foldableMod_$label'),
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10),
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: active
              ? const Color(0xFF2B6DF8)
              : Colors.white.withValues(alpha: 0.10),
          borderRadius: BorderRadius.circular(7),
          border: Border.all(
            color: active
                ? const Color(0xFF6EA0FF)
                : Colors.white.withValues(alpha: 0.08),
          ),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontSize: 11.5,
            fontWeight: FontWeight.w600,
            color: active ? Colors.white : Colors.white.withValues(alpha: 0.85),
          ),
        ),
      ),
    );
  }

  Widget _quickChip(
    String label,
    VoidCallback onTap, {
    bool highlight = false,
  }) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 9),
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: highlight
              ? const Color(0xFFDF5348).withValues(alpha: 0.25)
              : Colors.white.withValues(alpha: 0.07),
          borderRadius: BorderRadius.circular(7),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontSize: 11,
            fontWeight: FontWeight.w500,
            color: highlight ? const Color(0xFFFFA59E) : Colors.white70,
          ),
        ),
      ),
    );
  }

  Widget _buildKeyRow(List<_KeyDef> keys) {
    return Row(
      children: [
        for (var i = 0; i < keys.length; i++) ...[
          if (i > 0) const SizedBox(width: 3.5),
          Expanded(
            flex: keys[i].flex,
            child: _buildKeyCap(keys[i]),
          ),
        ],
      ],
    );
  }

  Widget _buildKeyCap(_KeyDef def) {
    final spec = def.spec ?? WinKeys.byLabel[def.labelKey]!;
    return GestureDetector(
      key: ValueKey<String>('foldableKey_${def.label}'),
      behavior: HitTestBehavior.opaque,
      onTap: () => _tapPcKey(spec),
      child: Container(
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: def.accent
              ? const Color(0xFF2B6DF8).withValues(alpha: 0.85)
              : Colors.white.withValues(alpha: 0.11),
          borderRadius: BorderRadius.circular(7),
          border: Border.all(
            color: Colors.white.withValues(alpha: def.accent ? 0.24 : 0.08),
          ),
        ),
        child: FittedBox(
          fit: BoxFit.scaleDown,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 3),
            child: Text(
              def.label,
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w600,
                color: Colors.white.withValues(alpha: 0.94),
              ),
            ),
          ),
        ),
      ),
    );
  }

  // ── Mode 2: Precision Large Trackpad + Mouse Buttons + Scroll Rail ─────

  Widget _buildTrackpadPane(BoxConstraints c, bool isSideWing) {
    final buttonH = c.maxHeight < 185 ? 36.0 : 42.0;
    final railW = isSideWing ? 34.0 : 42.0;

    return Column(
      children: [
        Expanded(
          child: Row(
            children: [
              Expanded(
                child: LayoutBuilder(
                  builder: (context, padBox) {
                    return Listener(
                      key: const ValueKey<String>('foldableTrackpadSurface'),
                      behavior: HitTestBehavior.opaque,
                      onPointerDown: _onPadPointerDown,
                      onPointerMove: (e) =>
                          _onPadPointerMove(e, padBox.biggest),
                      onPointerUp: _onPadPointerUp,
                      onPointerCancel: _onPadPointerCancel,
                      child: Container(
                        decoration: BoxDecoration(
                          color: const Color(0xFF171C26),
                          borderRadius: BorderRadius.circular(14),
                          border: Border.all(
                            color: Colors.white.withValues(alpha: 0.12),
                          ),
                        ),
                        child: Stack(
                          children: [
                            Positioned.fill(
                              child: CustomPaint(
                                painter: _TrackpadDotGridPainter(),
                              ),
                            ),
                            Center(
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Icon(
                                    Icons.touch_app_outlined,
                                    size: 20,
                                    color: Colors.white.withValues(alpha: 0.22),
                                  ),
                                  const SizedBox(height: 4),
                                  Text(
                                    isSideWing
                                        ? '单指移动 · 双指滚动'
                                        : '高精度触控板 · 单指移动 · 轻点左键 · 双指滚动/右键',
                                    textAlign: TextAlign.center,
                                    style: TextStyle(
                                      fontSize: 11,
                                      color:
                                          Colors.white.withValues(alpha: 0.34),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ],
                        ),
                      ),
                    );
                  },
                ),
              ),
              const SizedBox(width: 6),
              _buildScrollRail(railW),
            ],
          ),
        ),
        const SizedBox(height: 6),
        SizedBox(
          height: buttonH,
          child: Row(
            children: [
              Expanded(
                flex: 4,
                child: _buildHardwareMouseBtn(
                  key: const ValueKey<String>('foldableMouseLeft'),
                  label: '左键',
                  active: _leftDown,
                  onDown: () => _setMouseButton(1, true),
                  onUp: () => _setMouseButton(1, false),
                ),
              ),
              const SizedBox(width: 6),
              Expanded(
                flex: 2,
                child: _buildHardwareMouseBtn(
                  key: const ValueKey<String>('foldableMouseMiddle'),
                  label: '中键',
                  active: _middleDown,
                  onDown: () => _setMouseButton(2, true),
                  onUp: () => _setMouseButton(2, false),
                ),
              ),
              const SizedBox(width: 6),
              Expanded(
                flex: 4,
                child: _buildHardwareMouseBtn(
                  key: const ValueKey<String>('foldableMouseRight'),
                  label: '右键',
                  active: _rightDown,
                  onDown: () => _setMouseButton(3, true),
                  onUp: () => _setMouseButton(3, false),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildScrollRail(double width) {
    return Container(
      key: const ValueKey<String>('foldableScrollRail'),
      width: width,
      decoration: BoxDecoration(
        color: const Color(0xFF171C26),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: Colors.white.withValues(alpha: 0.12)),
      ),
      child: Column(
        children: [
          Listener(
            behavior: HitTestBehavior.opaque,
            onPointerDown: (_) => _startScrollRepeat(1),
            onPointerUp: (_) => _stopScrollRepeat(),
            onPointerCancel: (_) => _stopScrollRepeat(),
            child: const SizedBox(
              height: 30,
              child: Center(
                child: Icon(
                  Icons.keyboard_arrow_up_rounded,
                  size: 18,
                  color: Colors.white70,
                ),
              ),
            ),
          ),
          Expanded(
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onVerticalDragStart: (_) => _scrollRailAccum = 0,
              onVerticalDragUpdate: (d) {
                final sens = widget.settings.scrollSensitivity.clamp(0.4, 3.0);
                _scrollRailAccum += d.delta.dy * sens;
                const step = 12.0;
                while (_scrollRailAccum.abs() >= step) {
                  final dir = _scrollRailAccum > 0 ? -1 : 1;
                  _emitScrollStep(dir);
                  _scrollRailAccum -= (_scrollRailAccum > 0 ? step : -step);
                }
              },
              child: Center(
                child: Container(
                  width: 6,
                  height: 44,
                  decoration: BoxDecoration(
                    color: const Color(0xFF2B6DF8).withValues(alpha: 0.55),
                    borderRadius: BorderRadius.circular(3),
                  ),
                ),
              ),
            ),
          ),
          Listener(
            behavior: HitTestBehavior.opaque,
            onPointerDown: (_) => _startScrollRepeat(-1),
            onPointerUp: (_) => _stopScrollRepeat(),
            onPointerCancel: (_) => _stopScrollRepeat(),
            child: const SizedBox(
              height: 30,
              child: Center(
                child: Icon(
                  Icons.keyboard_arrow_down_rounded,
                  size: 18,
                  color: Colors.white70,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildHardwareMouseBtn({
    required Key key,
    required String label,
    required bool active,
    required VoidCallback onDown,
    required VoidCallback onUp,
  }) {
    return Listener(
      key: key,
      behavior: HitTestBehavior.opaque,
      onPointerDown: (_) => onDown(),
      onPointerUp: (_) => onUp(),
      onPointerCancel: (_) => onUp(),
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 90),
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: active
              ? const Color(0xFF2B6DF8)
              : Colors.white.withValues(alpha: 0.10),
          borderRadius: BorderRadius.circular(10),
          border: Border.all(
            color: active
                ? const Color(0xFF7EAAFF)
                : Colors.white.withValues(alpha: 0.12),
          ),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontSize: 12.5,
            fontWeight: FontWeight.w600,
            color: active ? Colors.white : Colors.white.withValues(alpha: 0.88),
          ),
        ),
      ),
    );
  }

  // ── Mode 3: Shortcut Macro Deck ────────────────────────────────────────

  Widget _buildMacrosPane(BoxConstraints c, bool isSideWing) {
    final customCombos = widget.settings.effectiveKeyCombos;
    final builtIns = <_MacroItem>[
      _MacroItem(
        id: 'copy',
        title: '复制',
        subtitle: 'Ctrl+C',
        icon: Icons.copy_rounded,
        onTap: () => _triggerMacro([WinKeys.lCtrl, WinKeys.byLabel['C']!]),
      ),
      _MacroItem(
        id: 'paste',
        title: '粘贴',
        subtitle: 'Ctrl+V',
        icon: Icons.paste_rounded,
        onTap: () => _triggerMacro([WinKeys.lCtrl, WinKeys.byLabel['V']!]),
      ),
      _MacroItem(
        id: 'undo',
        title: '撤销',
        subtitle: 'Ctrl+Z',
        icon: Icons.undo_rounded,
        onTap: () => _triggerMacro([WinKeys.lCtrl, WinKeys.byLabel['Z']!]),
      ),
      _MacroItem(
        id: 'selectAll',
        title: '全选',
        subtitle: 'Ctrl+A',
        icon: Icons.select_all_rounded,
        onTap: () => _triggerMacro([WinKeys.lCtrl, WinKeys.byLabel['A']!]),
      ),
      _MacroItem(
        id: 'save',
        title: '保存',
        subtitle: 'Ctrl+S',
        icon: Icons.save_outlined,
        onTap: () => _triggerMacro([WinKeys.lCtrl, WinKeys.byLabel['S']!]),
      ),
      _MacroItem(
        id: 'find',
        title: '查找',
        subtitle: 'Ctrl+F',
        icon: Icons.search_rounded,
        onTap: () => _triggerMacro([WinKeys.lCtrl, WinKeys.byLabel['F']!]),
      ),
      _MacroItem(
        id: 'altTab',
        title: '切换窗口',
        subtitle: 'Alt+Tab',
        icon: Icons.tab_rounded,
        onTap: () => _triggerMacro([WinKeys.lAlt, WinKeys.tab]),
      ),
      _MacroItem(
        id: 'desktop',
        title: '显示桌面',
        subtitle: 'Win+D',
        icon: Icons.desktop_windows_outlined,
        onTap: () => _triggerMacro([WinKeys.lWin, WinKeys.byLabel['D']!]),
      ),
      _MacroItem(
        id: 'screenshot',
        title: '系统截图',
        subtitle: 'Win+Shift+S',
        icon: Icons.screenshot_monitor_rounded,
        onTap: () => _triggerMacro([
          WinKeys.lWin,
          WinKeys.lShift,
          WinKeys.byLabel['S']!,
        ]),
      ),
      _MacroItem(
        id: 'taskMgr',
        title: '任务管理器',
        subtitle: 'TaskMgr',
        icon: Icons.monitor_heart_outlined,
        onTap: () {
          _haptic(true);
          widget.controller.sendSystemAction(2);
        },
      ),
      _MacroItem(
        id: 'closeWin',
        title: '关闭窗口',
        subtitle: 'Alt+F4',
        icon: Icons.close_rounded,
        onTap: () => _triggerMacro([WinKeys.lAlt, WinKeys.f4]),
      ),
      _MacroItem(
        id: 'lockPc',
        title: '锁定电脑',
        subtitle: 'Win+L',
        icon: Icons.lock_outline_rounded,
        onTap: () {
          _haptic(true);
          widget.controller.sendSystemAction(3);
        },
      ),
      _MacroItem(
        id: 'refresh',
        title: '刷新',
        subtitle: 'F5',
        icon: Icons.refresh_rounded,
        onTap: () => _tapPcKey(WinKeys.f5),
      ),
      _MacroItem(
        id: 'cad',
        title: '安全选项',
        subtitle: 'Ctrl+Alt+Del',
        icon: Icons.security_rounded,
        onTap: () {
          _haptic(true);
          widget.controller.sendSystemAction(1);
        },
      ),
    ];

    final cols = isSideWing
        ? (c.maxWidth >= 250 ? 2 : 1)
        : (c.maxWidth >= 680 ? 5 : (c.maxWidth >= 460 ? 4 : 3));

    return SingleChildScrollView(
      padding: const EdgeInsets.only(bottom: 4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (customCombos.isNotEmpty) ...[
            Padding(
              padding: const EdgeInsets.only(bottom: 5),
              child: Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  for (final combo in customCombos)
                    GestureDetector(
                      onTap: () {
                        final keys = combo.resolveKeys();
                        if (keys.isNotEmpty) _triggerMacro(keys);
                      },
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 6,
                        ),
                        decoration: BoxDecoration(
                          color: const Color(0xFF2B6DF8).withValues(alpha: 0.2),
                          borderRadius: BorderRadius.circular(9),
                          border: Border.all(
                            color: const Color(
                              0xFF2B6DF8,
                            ).withValues(alpha: 0.4),
                          ),
                        ),
                        child: Text(
                          combo.label,
                          style: const TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.w600,
                            color: Color(0xFFB7D1FF),
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ],
          GridView.builder(
            shrinkWrap: true,
            physics: const NeverScrollableScrollPhysics(),
            itemCount: builtIns.length,
            gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
              crossAxisCount: cols,
              mainAxisSpacing: 6,
              crossAxisSpacing: 6,
              childAspectRatio: isSideWing ? 2.15 : 2.35,
            ),
            itemBuilder: (context, index) {
              final m = builtIns[index];
              return GestureDetector(
                key: ValueKey<String>('foldableMacro_${m.id}'),
                onTap: m.onTap,
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 6,
                  ),
                  decoration: BoxDecoration(
                    color: Colors.white.withValues(alpha: 0.08),
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(
                      color: Colors.white.withValues(alpha: 0.09),
                    ),
                  ),
                  child: Row(
                    children: [
                      Icon(m.icon, size: 15, color: const Color(0xFF8AB4FF)),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Column(
                          mainAxisAlignment: MainAxisAlignment.center,
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              m.title,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                fontSize: 11.5,
                                fontWeight: FontWeight.w600,
                                color: Colors.white,
                              ),
                            ),
                            Text(
                              m.subtitle,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 9.5,
                                color: Colors.white.withValues(alpha: 0.55),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              );
            },
          ),
        ],
      ),
    );
  }
}

class _KeyDef {
  final String label;
  final WinKeySpec? spec;
  final String? labelKey;
  final int flex;
  final bool accent;

  const _KeyDef(
    this.label,
    this.spec, {
    this.labelKey,
    this.flex = 10,
    this.accent = false,
  });
}

class _MacroItem {
  final String id;
  final String title;
  final String subtitle;
  final IconData icon;
  final VoidCallback onTap;

  const _MacroItem({
    required this.id,
    required this.title,
    required this.subtitle,
    required this.icon,
    required this.onTap,
  });
}

class _TrackpadDotGridPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = Colors.white.withValues(alpha: 0.055)
      ..style = PaintingStyle.fill;
    const step = 22.0;
    for (double y = step; y < size.height - 6; y += step) {
      for (double x = step; x < size.width - 6; x += step) {
        canvas.drawCircle(Offset(x, y), 1.0, paint);
      }
    }
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}
