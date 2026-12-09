import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../../core/constants/osmium_constants.dart';
import '../../../core/layout/device_form_factor.dart';
import '../../../core/models/host_status.dart';
import '../../../core/models/osmium_settings.dart';
import '../../../services/session/remote_session_controller.dart';
import 'session_signals.dart';
import 'virtual_keyboard_overlay.dart';

/// Dedicated top productivity Dock for iPad, Android tablets, and Tri-Fold
/// full-expanded (~10.2") sessions. Provides 1-tap access to control mode,
/// sticky PC shortcuts (Esc/Tab/Ctrl/Alt/Win/Shift/Arrows/F1-F12), virtual
/// keyboard, split-dock toggle, files, mic, privacy screen, and settings.
class TabletSessionDock extends StatefulWidget {
  const TabletSessionDock({
    super.key,
    required this.controller,
    required this.signals,
    required this.settings,
    required this.layout,
    required this.keyboardMode,
    required this.splitDockExpanded,
    required this.onToggleControlMode,
    required this.onToggleKeyboard,
    required this.onToggleSplitDock,
    required this.onOpenFiles,
    required this.onToggleMic,
    required this.onTogglePrivacyScreen,
    required this.onOpenControlPanel,
  });

  final RemoteSessionController controller;
  final SessionSignals signals;
  final OsmiumSettings settings;
  final DeviceLayoutMetrics layout;
  final KeyboardOverlayMode keyboardMode;
  final bool splitDockExpanded;
  final VoidCallback onToggleControlMode;
  final VoidCallback onToggleKeyboard;
  final VoidCallback onToggleSplitDock;
  final VoidCallback onOpenFiles;
  final VoidCallback onToggleMic;
  final VoidCallback onTogglePrivacyScreen;
  final VoidCallback onOpenControlPanel;

  @override
  State<TabletSessionDock> createState() => _TabletSessionDockState();
}

class _TabletSessionDockState extends State<TabletSessionDock> {
  bool _collapsed = false;
  bool _showFnKeys = false;
  bool _ctrl = false;
  bool _alt = false;
  bool _shift = false;
  bool _win = false;

  @override
  void dispose() {
    _releaseModifiers();
    super.dispose();
  }

  void _haptic() {
    if (widget.settings.enableHaptics) HapticFeedback.selectionClick();
  }

  void _releaseModifiers() {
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

  void _toggleMod(String key) {
    _haptic();
    setState(() {
      switch (key) {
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

  void _tapKey(WinKeySpec spec) {
    _haptic();
    widget.controller.tapKey(spec);
    if (_ctrl || _alt || _shift || _win) {
      Future<void>.delayed(const Duration(milliseconds: 60), () {
        if (!mounted) return;
        setState(_releaseModifiers);
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final pad = MediaQuery.of(context).padding;
    final topY = pad.top + 8;

    if (_collapsed) {
      return Positioned(
        top: topY,
        left: 0,
        right: 0,
        child: Center(
          child: GestureDetector(
            key: const ValueKey<String>('tabletDockExpandPill'),
            onTap: () {
              _haptic();
              setState(() => _collapsed = false);
            },
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
              decoration: BoxDecoration(
                color: const Color(0xCC121620),
                borderRadius: BorderRadius.circular(18),
                border: Border.all(color: Colors.white.withValues(alpha: 0.16)),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Icon(
                    Icons.tablet_mac_rounded,
                    size: 13,
                    color: Color(0xFF8AB4FF),
                  ),
                  const SizedBox(width: 5),
                  Text(
                    widget.layout.isAppleTablet ? 'iPad 快捷栏' : '大屏快捷栏',
                    style: const TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                      color: Colors.white,
                    ),
                  ),
                  const SizedBox(width: 4),
                  const Icon(
                    Icons.keyboard_arrow_down_rounded,
                    size: 15,
                    color: Colors.white70,
                  ),
                ],
              ),
            ),
          ),
        ),
      );
    }

    return Positioned(
      top: topY,
      left: pad.left + 12,
      right: pad.right + 12,
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 1080),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                key: const ValueKey<String>('tabletSessionDockBar'),
                height: 40,
                padding: const EdgeInsets.symmetric(horizontal: 8),
                decoration: BoxDecoration(
                  color: const Color(0xD9121620),
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(
                    color: Colors.white.withValues(alpha: 0.14),
                  ),
                  boxShadow: const [
                    BoxShadow(
                      color: Color(0x55000000),
                      blurRadius: 14,
                      offset: Offset(0, 4),
                    ),
                  ],
                ),
                child: Row(
                  children: [
                    _buildBadge(),
                    const SizedBox(width: 8),
                    Expanded(
                      child: SingleChildScrollView(
                        scrollDirection: Axis.horizontal,
                        child: Row(
                          children: [
                            _shortcutBtn('Esc', () => _tapKey(WinKeys.esc)),
                            _shortcutBtn('Tab', () => _tapKey(WinKeys.tab)),
                            _shortcutBtn(
                              'Ctrl',
                              () => _toggleMod('ctrl'),
                              active: _ctrl,
                            ),
                            _shortcutBtn(
                              'Alt',
                              () => _toggleMod('alt'),
                              active: _alt,
                            ),
                            _shortcutBtn(
                              'Win',
                              () => _toggleMod('win'),
                              active: _win,
                            ),
                            _shortcutBtn(
                              'Shift',
                              () => _toggleMod('shift'),
                              active: _shift,
                            ),
                            _shortcutBtn(
                              'Fn',
                              () {
                                _haptic();
                                setState(() => _showFnKeys = !_showFnKeys);
                              },
                              active: _showFnKeys,
                            ),
                            _shortcutBtn('←', () => _tapKey(WinKeys.arrowLeft)),
                            _shortcutBtn('↑', () => _tapKey(WinKeys.arrowUp)),
                            _shortcutBtn('↓', () => _tapKey(WinKeys.arrowDown)),
                            _shortcutBtn(
                              '→',
                              () => _tapKey(WinKeys.arrowRight),
                            ),
                            _shortcutBtn(
                              'Alt+Tab',
                              () {
                                _haptic();
                                widget.controller.sendCombo([
                                  WinKeys.lAlt,
                                  WinKeys.tab,
                                ]);
                              },
                            ),
                          ],
                        ),
                      ),
                    ),
                    const SizedBox(width: 6),
                    _divider(),
                    const SizedBox(width: 4),
                    _actionIcon(
                      key: const ValueKey<String>('tabletDockModeBtn'),
                      icon: widget.settings.controlMode == ControlMode.directTouch
                          ? Icons.touch_app_rounded
                          : (widget.settings.controlMode ==
                                  ControlMode.precisionMouse
                              ? Icons.mouse_rounded
                              : Icons.sports_esports_rounded),
                      tooltip: '切换操控模式',
                      onTap: widget.onToggleControlMode,
                    ),
                    _actionIcon(
                      key: const ValueKey<String>('tabletDockKeyboardBtn'),
                      icon: Icons.keyboard_rounded,
                      tooltip: '虚拟键盘',
                      active: widget.keyboardMode != KeyboardOverlayMode.none,
                      onTap: widget.onToggleKeyboard,
                    ),
                    _actionIcon(
                      key: const ValueKey<String>('tabletDockSplitBtn'),
                      icon: Icons.view_sidebar_rounded,
                      tooltip: '分屏键鼠底座',
                      active: widget.splitDockExpanded,
                      onTap: widget.onToggleSplitDock,
                    ),
                    _actionIcon(
                      icon: Icons.folder_copy_outlined,
                      tooltip: '文件传输',
                      onTap: widget.onOpenFiles,
                    ),
                    _actionIcon(
                      icon: widget.settings.enableVirtualMic
                          ? Icons.mic_rounded
                          : Icons.mic_off_rounded,
                      tooltip: '麦克风透传',
                      active: widget.settings.enableVirtualMic,
                      onTap: widget.onToggleMic,
                    ),
                    _actionIcon(
                      icon: Icons.visibility_off_outlined,
                      tooltip: '隐私屏',
                      active: widget.settings.autoPrivacyScreen,
                      onTap: widget.onTogglePrivacyScreen,
                    ),
                    _actionIcon(
                      icon: Icons.tune_rounded,
                      tooltip: '更多控制',
                      onTap: widget.onOpenControlPanel,
                    ),
                    _actionIcon(
                      key: const ValueKey<String>('tabletDockCollapseBtn'),
                      icon: Icons.keyboard_arrow_up_rounded,
                      tooltip: '收起快捷栏',
                      onTap: () {
                        _haptic();
                        setState(() => _collapsed = true);
                      },
                    ),
                  ],
                ),
              ),
              if (_showFnKeys) ...[
                const SizedBox(height: 6),
                Container(
                  height: 34,
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  decoration: BoxDecoration(
                    color: const Color(0xD9121620),
                    borderRadius: BorderRadius.circular(11),
                    border: Border.all(
                      color: Colors.white.withValues(alpha: 0.14),
                    ),
                  ),
                  child: SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: Row(
                      children: [
                        for (final entry in const [
                          ('F1', WinKeys.f1),
                          ('F2', WinKeys.f2),
                          ('F3', WinKeys.f3),
                          ('F4', WinKeys.f4),
                          ('F5', WinKeys.f5),
                          ('F6', WinKeys.f6),
                          ('F7', WinKeys.f7),
                          ('F8', WinKeys.f8),
                          ('F9', WinKeys.f9),
                          ('F10', WinKeys.f10),
                          ('F11', WinKeys.f11),
                          ('F12', WinKeys.f12),
                          ('Del', WinKeys.delete),
                          ('Home', WinKeys.home),
                          ('End', WinKeys.end),
                          ('PgUp', WinKeys.pageUp),
                          ('PgDn', WinKeys.pageDown),
                        ])
                          _shortcutBtn(entry.$1, () => _tapKey(entry.$2)),
                      ],
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildBadge() {
    return ValueListenableBuilder<SessionStatsSnapshot>(
      valueListenable: widget.signals.stats,
      builder: (context, snap, _) {
        final label = widget.layout.isAppleTablet
            ? 'iPad'
            : (widget.layout.isTriFold ? '三折全展' : '平板');
        final rttText = snap.rttMs > 0 ? '${snap.rttMs}ms' : '--';
        return Container(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
          decoration: BoxDecoration(
            color: const Color(0xFF2B6DF8).withValues(alpha: 0.2),
            borderRadius: BorderRadius.circular(8),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(
                Icons.tablet_mac_rounded,
                size: 13,
                color: Color(0xFF91B8FF),
              ),
              const SizedBox(width: 4),
              Text(
                '$label · $rttText',
                style: const TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w600,
                  color: Color(0xFFC5DBFF),
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _shortcutBtn(
    String label,
    VoidCallback onTap, {
    bool active = false,
  }) {
    return Padding(
      padding: const EdgeInsets.only(right: 4),
      child: GestureDetector(
        key: ValueKey<String>('tabletShortcut_$label'),
        onTap: onTap,
        child: Container(
          height: 26,
          padding: const EdgeInsets.symmetric(horizontal: 8),
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: active
                ? const Color(0xFF2B6DF8)
                : Colors.white.withValues(alpha: 0.09),
            borderRadius: BorderRadius.circular(7),
          ),
          child: Text(
            label,
            style: TextStyle(
              fontSize: 11,
              fontWeight: FontWeight.w600,
              color: active ? Colors.white : Colors.white.withValues(alpha: 0.9),
            ),
          ),
        ),
      ),
    );
  }

  Widget _actionIcon({
    Key? key,
    required IconData icon,
    required String tooltip,
    required VoidCallback onTap,
    bool active = false,
  }) {
    return Tooltip(
      message: tooltip,
      child: GestureDetector(
        key: key,
        onTap: () {
          _haptic();
          onTap();
        },
        child: Container(
          width: 30,
          height: 28,
          margin: const EdgeInsets.only(left: 2),
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: active
                ? const Color(0xFF2B6DF8).withValues(alpha: 0.35)
                : Colors.transparent,
            borderRadius: BorderRadius.circular(8),
          ),
          child: Icon(
            icon,
            size: 16,
            color: active ? const Color(0xFF9AC0FF) : Colors.white70,
          ),
        ),
      ),
    );
  }

  Widget _divider() {
    return Container(
      width: 1,
      height: 18,
      color: Colors.white.withValues(alpha: 0.14),
    );
  }
}
