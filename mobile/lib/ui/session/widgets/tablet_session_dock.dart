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
    this.onSwitchPreferredKeyboard,
    required this.onToggleSplitDock,
    required this.onOpenFiles,
    required this.onToggleMic,
    required this.onTogglePrivacyScreen,
    required this.onOpenControlPanel,
    this.onOccupiedHeightChanged,
  });

  final RemoteSessionController controller;
  final SessionSignals signals;
  final OsmiumSettings settings;
  final DeviceLayoutMetrics layout;
  final KeyboardOverlayMode keyboardMode;
  final bool splitDockExpanded;
  final VoidCallback onToggleControlMode;
  final VoidCallback onToggleKeyboard;
  final VoidCallback? onSwitchPreferredKeyboard;
  final VoidCallback onToggleSplitDock;
  final VoidCallback onOpenFiles;
  final VoidCallback onToggleMic;
  final VoidCallback onTogglePrivacyScreen;
  final VoidCallback onOpenControlPanel;
  final ValueChanged<double>? onOccupiedHeightChanged;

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
  double _lastReportedHeight = -1;

  double _computeOccupiedHeight() {
    final ui = widget.layout.ui;
    if (_collapsed) return 44;
    return 8 + ui.tabletDockHeight + (_showFnKeys ? (8 + ui.tabletDockFnHeight) : 0);
  }

  void _notifyOccupiedHeight() {
    final cb = widget.onOccupiedHeightChanged;
    if (cb == null) return;
    final h = _computeOccupiedHeight();
    if (h == _lastReportedHeight) return;
    _lastReportedHeight = h;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) cb(h);
    });
  }

  @override
  void initState() {
    super.initState();
    _notifyOccupiedHeight();
  }

  @override
  void didUpdateWidget(covariant TabletSessionDock oldWidget) {
    super.didUpdateWidget(oldWidget);
    _notifyOccupiedHeight();
  }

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
    final ui = widget.layout.ui;
    final topY = pad.top + 8;
    final isPcDefault =
        widget.settings.preferredKeyboardType == PreferredKeyboardType.pcVirtual;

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
              _notifyOccupiedHeight();
            },
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
              decoration: BoxDecoration(
                color: const Color(0xD9121620),
                borderRadius: BorderRadius.circular(22),
                border: Border.all(color: Colors.white.withValues(alpha: 0.18)),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    widget.layout.isMacDesktop
                        ? Icons.laptop_mac_rounded
                        : Icons.tablet_mac_rounded,
                    size: 17,
                    color: const Color(0xFF8AB4FF),
                  ),
                  const SizedBox(width: 6),
                  Text(
                    widget.layout.isMacDesktop
                        ? 'Mac 快捷栏'
                        : (widget.layout.isAppleTablet
                              ? 'iPad 快捷栏'
                              : '平板快捷栏'),
                    style: const TextStyle(
                      fontSize: 13.5,
                      fontWeight: FontWeight.w600,
                      color: Colors.white,
                    ),
                  ),
                  const SizedBox(width: 4),
                  const Icon(
                    Icons.keyboard_arrow_down_rounded,
                    size: 19,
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
      left: pad.left + 14,
      right: pad.right + 14,
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 1220),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                key: const ValueKey<String>('tabletSessionDockBar'),
                height: ui.tabletDockHeight,
                padding: const EdgeInsets.symmetric(horizontal: 10),
                decoration: BoxDecoration(
                  color: const Color(0xE0121620),
                  borderRadius: BorderRadius.circular(16),
                  border: Border.all(
                    color: Colors.white.withValues(alpha: 0.16),
                  ),
                  boxShadow: const [
                    BoxShadow(
                      color: Color(0x55000000),
                      blurRadius: 16,
                      offset: Offset(0, 4),
                    ),
                  ],
                ),
                child: Row(
                  children: [
                    _buildBadge(ui),
                    const SizedBox(width: 10),
                    Expanded(
                      child: SingleChildScrollView(
                        scrollDirection: Axis.horizontal,
                        child: Row(
                          children: [
                            _shortcutBtn('Esc', () => _tapKey(WinKeys.esc), ui),
                            _shortcutBtn('Tab', () => _tapKey(WinKeys.tab), ui),
                            _shortcutBtn(
                              'Ctrl',
                              () => _toggleMod('ctrl'),
                              ui,
                              active: _ctrl,
                            ),
                            _shortcutBtn(
                              'Alt',
                              () => _toggleMod('alt'),
                              ui,
                              active: _alt,
                            ),
                            _shortcutBtn(
                              'Win',
                              () => _toggleMod('win'),
                              ui,
                              active: _win,
                            ),
                            _shortcutBtn(
                              'Shift',
                              () => _toggleMod('shift'),
                              ui,
                              active: _shift,
                            ),
                            _shortcutBtn(
                              'Fn',
                              () {
                                _haptic();
                                setState(() => _showFnKeys = !_showFnKeys);
                                _notifyOccupiedHeight();
                              },
                              ui,
                              active: _showFnKeys,
                            ),
                            _shortcutBtn(
                              '←',
                              () => _tapKey(WinKeys.arrowLeft),
                              ui,
                            ),
                            _shortcutBtn(
                              '↑',
                              () => _tapKey(WinKeys.arrowUp),
                              ui,
                            ),
                            _shortcutBtn(
                              '↓',
                              () => _tapKey(WinKeys.arrowDown),
                              ui,
                            ),
                            _shortcutBtn(
                              '→',
                              () => _tapKey(WinKeys.arrowRight),
                              ui,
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
                              ui,
                            ),
                          ],
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    _divider(ui),
                    const SizedBox(width: 6),
                    if (widget.onSwitchPreferredKeyboard != null)
                      Padding(
                        padding: const EdgeInsets.only(right: 4),
                        child: GestureDetector(
                          key: const ValueKey<String>('tabletDockKbPrefBtn'),
                          onTap: () {
                            _haptic();
                            widget.onSwitchPreferredKeyboard!();
                          },
                          child: Container(
                            height: ui.tabletDockKeyHeight,
                            padding: const EdgeInsets.symmetric(horizontal: 10),
                            alignment: Alignment.center,
                            decoration: BoxDecoration(
                              color: isPcDefault
                                  ? const Color(0xFF2B6DF8).withValues(alpha: 0.28)
                                  : Colors.white.withValues(alpha: 0.10),
                              borderRadius: BorderRadius.circular(9),
                              border: Border.all(
                                color: isPcDefault
                                    ? const Color(0xFF6BA2FF).withValues(alpha: 0.55)
                                    : Colors.white.withValues(alpha: 0.14),
                              ),
                            ),
                            child: Text(
                              isPcDefault
                                  ? '默认:电脑'
                                  : '默认:${widget.layout.deviceNoun}',
                              style: TextStyle(
                                fontSize: ui.isSpaciousTablet ? 12.5 : 11.5,
                                fontWeight: FontWeight.w600,
                                color: isPcDefault
                                    ? const Color(0xFFDCEAFF)
                                    : Colors.white.withValues(alpha: 0.88),
                              ),
                            ),
                          ),
                        ),
                      ),
                    _actionIcon(
                      ui: ui,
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
                      ui: ui,
                      key: const ValueKey<String>('tabletDockKeyboardBtn'),
                      icon: Icons.keyboard_rounded,
                      tooltip: isPcDefault
                          ? '打开电脑键盘'
                          : '打开${widget.layout.systemKeyboardShortLabel}',
                      active: widget.keyboardMode != KeyboardOverlayMode.none,
                      onTap: widget.onToggleKeyboard,
                    ),
                    _actionIcon(
                      ui: ui,
                      key: const ValueKey<String>('tabletDockSplitBtn'),
                      icon: Icons.view_sidebar_rounded,
                      tooltip: '分屏键鼠底座',
                      active: widget.splitDockExpanded,
                      onTap: widget.onToggleSplitDock,
                    ),
                    _actionIcon(
                      ui: ui,
                      icon: Icons.folder_copy_outlined,
                      tooltip: '文件传输',
                      onTap: widget.onOpenFiles,
                    ),
                    _actionIcon(
                      ui: ui,
                      icon: widget.settings.enableVirtualMic
                          ? Icons.mic_rounded
                          : Icons.mic_off_rounded,
                      tooltip: '麦克风透传',
                      active: widget.settings.enableVirtualMic,
                      onTap: widget.onToggleMic,
                    ),
                    _actionIcon(
                      ui: ui,
                      icon: Icons.visibility_off_outlined,
                      tooltip: '隐私屏',
                      active: widget.settings.autoPrivacyScreen,
                      onTap: widget.onTogglePrivacyScreen,
                    ),
                    _actionIcon(
                      ui: ui,
                      icon: Icons.tune_rounded,
                      tooltip: '更多控制',
                      onTap: widget.onOpenControlPanel,
                    ),
                    _actionIcon(
                      ui: ui,
                      key: const ValueKey<String>('tabletDockCollapseBtn'),
                      icon: Icons.keyboard_arrow_up_rounded,
                      tooltip: '收起快捷栏',
                      onTap: () {
                        _haptic();
                        setState(() => _collapsed = true);
                        _notifyOccupiedHeight();
                      },
                    ),
                  ],
                ),
              ),
              if (_showFnKeys) ...[
                const SizedBox(height: 8),
                Container(
                  height: ui.tabletDockFnHeight,
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  decoration: BoxDecoration(
                    color: const Color(0xE0121620),
                    borderRadius: BorderRadius.circular(13),
                    border: Border.all(
                      color: Colors.white.withValues(alpha: 0.16),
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
                          _shortcutBtn(entry.$1, () => _tapKey(entry.$2), ui),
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

  Widget _buildBadge(DeviceUiMetrics ui) {
    return ValueListenableBuilder<SessionStatsSnapshot>(
      valueListenable: widget.signals.stats,
      builder: (context, snap, _) {
        final label = widget.layout.isMacDesktop
            ? 'Mac'
            : (widget.layout.isAppleTablet
                  ? 'iPad'
                  : (widget.layout.isTriFold ? '三折全展' : '平板'));
        final rttText = snap.rttMs > 0 ? '${snap.rttMs}ms' : '--';
        return Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
          decoration: BoxDecoration(
            color: const Color(0xFF2B6DF8).withValues(alpha: 0.22),
            borderRadius: BorderRadius.circular(10),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                widget.layout.isMacDesktop
                    ? Icons.laptop_mac_rounded
                    : Icons.tablet_mac_rounded,
                size: ui.isSpaciousTablet ? 16 : 15,
                color: const Color(0xFF91B8FF),
              ),
              const SizedBox(width: 5),
              Text(
                '$label · $rttText',
                style: TextStyle(
                  fontSize: ui.isSpaciousTablet ? 13 : 12,
                  fontWeight: FontWeight.w600,
                  color: const Color(0xFFC5DBFF),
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
    VoidCallback onTap,
    DeviceUiMetrics ui, {
    bool active = false,
  }) {
    return Padding(
      padding: const EdgeInsets.only(right: 6),
      child: GestureDetector(
        key: ValueKey<String>('tabletShortcut_$label'),
        onTap: onTap,
        child: Container(
          height: ui.tabletDockKeyHeight,
          padding: EdgeInsets.symmetric(
            horizontal: ui.isSpaciousTablet ? 12 : 10,
          ),
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: active
                ? const Color(0xFF2B6DF8)
                : Colors.white.withValues(alpha: 0.10),
            borderRadius: BorderRadius.circular(9),
          ),
          child: Text(
            label,
            style: TextStyle(
              fontSize: ui.isSpaciousTablet ? 13.5 : 12.5,
              fontWeight: FontWeight.w600,
              color: active ? Colors.white : Colors.white.withValues(alpha: 0.92),
            ),
          ),
        ),
      ),
    );
  }

  Widget _actionIcon({
    Key? key,
    required DeviceUiMetrics ui,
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
          width: ui.tabletDockIconBtnWidth,
          height: ui.tabletDockIconBtnHeight,
          margin: const EdgeInsets.only(left: 3),
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: active
                ? const Color(0xFF2B6DF8).withValues(alpha: 0.35)
                : Colors.white.withValues(alpha: 0.05),
            borderRadius: BorderRadius.circular(10),
          ),
          child: Icon(
            icon,
            size: ui.isSpaciousTablet ? 21 : 19,
            color: active ? const Color(0xFF9AC0FF) : Colors.white.withValues(alpha: 0.85),
          ),
        ),
      ),
    );
  }

  Widget _divider(DeviceUiMetrics ui) {
    return Container(
      width: 1,
      height: ui.isSpaciousTablet ? 24 : 20,
      color: Colors.white.withValues(alpha: 0.16),
    );
  }
}
