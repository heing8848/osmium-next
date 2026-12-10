import 'dart:math' as math;
import 'dart:ui' show ImageFilter;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../../core/constants/osmium_constants.dart';
import '../../../core/layout/device_form_factor.dart';
import '../../../core/models/host_status.dart';
import '../../../core/models/osmium_settings.dart';
import '../../../services/session/remote_session_controller.dart';
import 'session_signals.dart';
import 'virtual_keyboard_overlay.dart';

/// Ergonomic session control system for iPad, Android tablets, Tri-Fold
/// full-expanded sessions, and macOS desktop.
///
/// Design philosophy (next-2.22 handheld ergonomics):
/// - Handheld tablets (iPad / Android Tablet / Tri-Fold) default to
///   [TabletDockPlacement.dualThumbSides]: a sleek, low-profile frosted-glass
///   primary thumb capsule resting along the lower-right grip edge (5 spacious
///   tactile icons, zero text clutter) paired with a whisper-thin left-edge
///   thumb tab (`⌘`) that unfolds an airy, categorized PC shortcut & projection
///   card right beside your left thumb. Both wings slide freely up/down along
///   the side bezels and tuck into edge tabs on 1 tap — leaving the top bezel
///   and 96%+ of the remote canvas completely unobstructed.
/// - Single-side placements ([TabletDockPlacement.rightSide],
///   [TabletDockPlacement.leftSide]) keep all controls cleanly on one thumb edge.
/// - [TabletDockPlacement.topBar] (default for mouse-driven macOS desktop,
///   optional on tablets with Magic Keyboard stands) provides a refined glass
///   top shortcut bar.
class TabletSessionDock extends StatefulWidget {
  const TabletSessionDock({
    super.key,
    required this.controller,
    required this.signals,
    required this.settings,
    required this.layout,
    required this.keyboardMode,
    required this.splitDockExpanded,
    this.activeTransferCount = 0,
    required this.onToggleControlMode,
    required this.onToggleKeyboard,
    this.onSwitchPreferredKeyboard,
    required this.onToggleSplitDock,
    required this.onOpenFiles,
    required this.onToggleMic,
    required this.onTogglePrivacyScreen,
    required this.onOpenControlPanel,
    this.onSelectProjectionMode,
    this.onSettingsChanged,
    this.onOccupiedHeightChanged,
  });

  final RemoteSessionController controller;
  final SessionSignals signals;
  final OsmiumSettings settings;
  final DeviceLayoutMetrics layout;
  final KeyboardOverlayMode keyboardMode;
  final bool splitDockExpanded;
  final int activeTransferCount;
  final VoidCallback onToggleControlMode;
  final VoidCallback onToggleKeyboard;
  final VoidCallback? onSwitchPreferredKeyboard;
  final VoidCallback onToggleSplitDock;
  final VoidCallback onOpenFiles;
  final VoidCallback onToggleMic;
  final VoidCallback onTogglePrivacyScreen;
  final VoidCallback onOpenControlPanel;
  final ValueChanged<int>? onSelectProjectionMode;
  final ValueChanged<OsmiumSettings>? onSettingsChanged;
  final ValueChanged<double>? onOccupiedHeightChanged;

  /// Resolves the active placement for the current device (macOS desktops
  /// default to the top bar unless the user explicitly chose a side edge).
  static TabletDockPlacement resolveEffectivePlacement(
    DeviceLayoutMetrics layout,
    OsmiumSettings settings,
  ) {
    if (layout.isMacDesktop &&
        settings.tabletDockPlacement == TabletDockPlacement.dualThumbSides) {
      return TabletDockPlacement.topBar;
    }
    return settings.tabletDockPlacement;
  }

  @override
  State<TabletSessionDock> createState() => _TabletSessionDockState();
}

class _TabletSessionDockState extends State<TabletSessionDock> {
  bool _topCollapsed = false;
  bool _rightTucked = false;
  bool _leftTucked = false;
  bool _shortcutCardOpen = false;
  bool _showFnKeys = false;

  bool _ctrl = false;
  bool _alt = false;
  bool _shift = false;
  bool _win = false;

  late double _leftAlignY;
  late double _rightAlignY;
  double _lastReportedHeight = -1;

  TabletDockPlacement get _placement =>
      TabletSessionDock.resolveEffectivePlacement(
        widget.layout,
        widget.settings,
      );

  double _computeOccupiedHeight() {
    if (_placement != TabletDockPlacement.topBar) return 0.0;
    final ui = widget.layout.ui;
    if (_topCollapsed) return 44;
    return 8 +
        ui.tabletDockHeight +
        (_showFnKeys ? (8 + ui.tabletDockFnHeight) : 0);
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
    _leftAlignY = widget.settings.tabletLeftWingAlignY.clamp(-0.82, 0.82);
    _rightAlignY = widget.settings.tabletRightWingAlignY.clamp(-0.82, 0.82);
    _notifyOccupiedHeight();
  }

  @override
  void didUpdateWidget(covariant TabletSessionDock oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.settings.tabletLeftWingAlignY !=
        widget.settings.tabletLeftWingAlignY) {
      _leftAlignY = widget.settings.tabletLeftWingAlignY.clamp(-0.82, 0.82);
    }
    if (oldWidget.settings.tabletRightWingAlignY !=
        widget.settings.tabletRightWingAlignY) {
      _rightAlignY = widget.settings.tabletRightWingAlignY.clamp(-0.82, 0.82);
    }
    if (oldWidget.settings.tabletDockPlacement !=
        widget.settings.tabletDockPlacement) {
      _shortcutCardOpen = false;
    }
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

  void _dragVertical(bool isLeft, DragUpdateDetails details, double usableH) {
    if (usableH <= 80) return;
    final deltaAlign = (details.delta.dy * 2.0) / usableH;
    setState(() {
      if (isLeft) {
        _leftAlignY = (_leftAlignY + deltaAlign).clamp(-0.78, 0.80);
      } else {
        _rightAlignY = (_rightAlignY + deltaAlign).clamp(-0.78, 0.80);
      }
    });
  }

  void _commitVerticalDrag(bool isLeft) {
    final cb = widget.onSettingsChanged;
    if (cb == null) return;
    cb(
      isLeft
          ? widget.settings.copyWith(tabletLeftWingAlignY: _leftAlignY)
          : widget.settings.copyWith(tabletRightWingAlignY: _rightAlignY),
    );
  }

  double _computeThumbTop({
    required double alignY,
    required double itemHeight,
    required Size screenSize,
    required EdgeInsets pad,
  }) {
    final minTop = pad.top + 16.0;
    final maxTop = math.max(minTop, screenSize.height - pad.bottom - itemHeight - 16.0);
    final t = ((alignY + 1.0) * 0.5).clamp(0.0, 1.0);
    return minTop + (maxTop - minTop) * t;
  }

  @override
  Widget build(BuildContext context) {
    if (_placement == TabletDockPlacement.topBar) {
      return _buildTopBarLayout(context);
    }
    return _buildSideThumbLayout(context);
  }

  // =========================================================================
  // Ergonomic Handheld Thumb-Zone Side Layout (Default for iPad & Tablets)
  // =========================================================================

  Widget _buildSideThumbLayout(BuildContext context) {
    final media = MediaQuery.of(context);
    final size = media.size;
    final pad = media.padding;
    final ui = widget.layout.ui;
    final placement = _placement;
    final usableH = math.max(120.0, size.height - pad.top - pad.bottom - 120.0);

    final primaryOnRight = placement != TabletDockPlacement.leftSide;
    final dualWings = placement == TabletDockPlacement.dualThumbSides;
    final primaryAlignY = primaryOnRight ? _rightAlignY : _leftAlignY;
    final primaryTucked = primaryOnRight ? _rightTucked : _leftTucked;

    final capsuleBtnSize = ui.isSpaciousTablet ? 44.0 : 40.0;
    final capsuleWidth = capsuleBtnSize + 12.0;
    final primaryItemCount = dualWings ? 5 : 6;
    final primaryEstH = primaryTucked
        ? 76.0
        : (20.0 + primaryItemCount * (capsuleBtnSize + 6.0) + 12.0);
    final primaryTop = _computeThumbTop(
      alignY: primaryAlignY,
      itemHeight: primaryEstH,
      screenSize: size,
      pad: pad,
    );

    final leftHandleEstH = _leftTucked ? 68.0 : 122.0;
    final leftTop = _computeThumbTop(
      alignY: _leftAlignY,
      itemHeight: leftHandleEstH,
      screenSize: size,
      pad: pad,
    );

    final cardWidth = ui.isSpaciousTablet ? 304.0 : 276.0;
    final cardEstH = _showFnKeys ? 380.0 : 292.0;
    final cardAnchorY = dualWings ? _leftAlignY : primaryAlignY;
    final cardTop = _computeThumbTop(
      alignY: cardAnchorY,
      itemHeight: cardEstH,
      screenSize: size,
      pad: pad,
    );
    final cardOnLeft = dualWings || !primaryOnRight;

    return Stack(
      fit: StackFit.expand,
      children: [
        // Dismiss backdrop ONLY when the PC shortcut card is open.
        if (_shortcutCardOpen)
          Positioned.fill(
            child: GestureDetector(
              key: const ValueKey<String>('tabletShortcutBackdrop'),
              behavior: HitTestBehavior.translucent,
              onTap: () {
                _haptic();
                setState(() => _shortcutCardOpen = false);
              },
              child: const SizedBox.expand(),
            ),
          ),

        // 1. Primary Thumb Capsule (Right edge by default; Left in leftSide mode)
        Positioned(
          top: primaryTop,
          right: primaryOnRight ? (primaryTucked ? 0 : pad.right + 12) : null,
          left: !primaryOnRight ? (primaryTucked ? 0 : pad.left + 12) : null,
          child: primaryTucked
              ? _buildEdgeTuckHandle(
                  key: const ValueKey<String>('tabletDockExpandPill'),
                  isRightEdge: primaryOnRight,
                  icon: primaryOnRight
                      ? Icons.chevron_left_rounded
                      : Icons.chevron_right_rounded,
                  accent: true,
                  onTap: () {
                    _haptic();
                    setState(() {
                      if (primaryOnRight) {
                        _rightTucked = false;
                      } else {
                        _leftTucked = false;
                      }
                    });
                  },
                  onDragUpdate: (d) =>
                      _dragVertical(!primaryOnRight, d, usableH),
                  onDragEnd: (_) => _commitVerticalDrag(!primaryOnRight),
                )
              : _buildPrimaryThumbCapsule(
                  ui: ui,
                  width: capsuleWidth,
                  btnSize: capsuleBtnSize,
                  isRightEdge: primaryOnRight,
                  includeShortcutToggle: !dualWings,
                  onDragUpdate: (d) =>
                      _dragVertical(!primaryOnRight, d, usableH),
                  onDragEnd: (_) => _commitVerticalDrag(!primaryOnRight),
                ),
        ),

        // 2. Left Thumb PC Shortcut Wing (Dual-Thumb ergonomic mode)
        if (dualWings)
          Positioned(
            top: leftTop,
            left: _leftTucked ? 0 : pad.left + 12,
            child: _leftTucked
                ? _buildEdgeTuckHandle(
                    key: const ValueKey<String>('tabletLeftWingExpandTab'),
                    isRightEdge: false,
                    icon: Icons.keyboard_command_key_rounded,
                    accent: false,
                    onTap: () {
                      _haptic();
                      setState(() => _leftTucked = false);
                    },
                    onDragUpdate: (d) => _dragVertical(true, d, usableH),
                    onDragEnd: (_) => _commitVerticalDrag(true),
                  )
                : _buildLeftShortcutThumbTab(
                    ui: ui,
                    onDragUpdate: (d) => _dragVertical(true, d, usableH),
                    onDragEnd: (_) => _commitVerticalDrag(true),
                  ),
          ),

        // 3. Airy Categorized PC Shortcut & Quick-Switch Card beside active thumb
        if (_shortcutCardOpen)
          Positioned(
            top: cardTop,
            left: cardOnLeft
                ? (pad.left + (dualWings ? (_leftTucked ? 24 : 66) : (primaryTucked ? 24 : capsuleWidth + 22)))
                : null,
            right: !cardOnLeft
                ? (pad.right + (primaryTucked ? 24 : capsuleWidth + 22))
                : null,
            child: _buildErgonomicShortcutCard(
              ui: ui,
              width: math.min(cardWidth, size.width - pad.left - pad.right - 92),
            ),
          ),
      ],
    );
  }

  Widget _buildEdgeTuckHandle({
    required Key key,
    required bool isRightEdge,
    required IconData icon,
    required bool accent,
    required VoidCallback onTap,
    required GestureDragUpdateCallback onDragUpdate,
    required GestureDragEndCallback onDragEnd,
  }) {
    final radius = isRightEdge
        ? const BorderRadius.horizontal(left: Radius.circular(14))
        : const BorderRadius.horizontal(right: Radius.circular(14));
    return GestureDetector(
      key: key,
      onTap: onTap,
      onVerticalDragUpdate: onDragUpdate,
      onVerticalDragEnd: onDragEnd,
      onHorizontalDragEnd: (details) {
        final vx = details.primaryVelocity ?? 0;
        if ((isRightEdge && vx < -120) || (!isRightEdge && vx > 120)) {
          onTap();
        }
      },
      child: ClipRRect(
        borderRadius: radius,
        child: BackdropFilter(
          filter: ImageFilter.blur(sigmaX: 16, sigmaY: 16),
          child: Container(
            width: 24,
            height: 74,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: const Color(0xA6101520),
              borderRadius: radius,
              border: Border.all(
                color: accent
                    ? const Color(0xFF5B93FF).withValues(alpha: 0.38)
                    : Colors.white.withValues(alpha: 0.16),
                width: 0.85,
              ),
              boxShadow: const [
                BoxShadow(
                  color: Color(0x38000000),
                  blurRadius: 12,
                  offset: Offset(0, 3),
                ),
              ],
            ),
            child: Icon(
              icon,
              size: 16,
              color: accent
                  ? const Color(0xFF9AC0FF)
                  : Colors.white.withValues(alpha: 0.78),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildPrimaryThumbCapsule({
    required DeviceUiMetrics ui,
    required double width,
    required double btnSize,
    required bool isRightEdge,
    required bool includeShortcutToggle,
    required GestureDragUpdateCallback onDragUpdate,
    required GestureDragEndCallback onDragEnd,
  }) {
    final isPcDefault =
        widget.settings.preferredKeyboardType == PreferredKeyboardType.pcVirtual;
    final modeIcon = widget.settings.controlMode == ControlMode.directTouch
        ? Icons.touch_app_rounded
        : (widget.settings.controlMode == ControlMode.precisionMouse
              ? Icons.mouse_rounded
              : Icons.sports_esports_rounded);

    return GestureDetector(
      onVerticalDragUpdate: onDragUpdate,
      onVerticalDragEnd: onDragEnd,
      onHorizontalDragEnd: (details) {
        final vx = details.primaryVelocity ?? 0;
        if ((isRightEdge && vx > 180) || (!isRightEdge && vx < -180)) {
          _haptic();
          setState(() {
            _shortcutCardOpen = false;
            if (isRightEdge) {
              _rightTucked = true;
            } else {
              _leftTucked = true;
            }
          });
        }
      },
      child: _GlassSurface(
        key: const ValueKey<String>('tabletSessionDockBar'),
        borderRadius: BorderRadius.circular(width * 0.5),
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 8),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            // Subtle tactile drag handle
            Container(
              width: 18,
              height: 3.5,
              margin: const EdgeInsets.only(bottom: 8),
              decoration: BoxDecoration(
                color: Colors.white.withValues(alpha: 0.24),
                borderRadius: BorderRadius.circular(2),
              ),
            ),
            // 1. Control Mode (Touch / Mouse / 3D)
            _thumbIconButton(
              key: const ValueKey<String>('tabletDockModeBtn'),
              size: btnSize,
              icon: modeIcon,
              tooltip: '切换操控模式',
              active: widget.settings.controlMode != ControlMode.directTouch,
              onTap: widget.onToggleControlMode,
            ),
            const SizedBox(height: 6),
            // 2. Keyboard (Tap opens preferred keyboard; Long-press toggles iPad/PC keyboard)
            _thumbIconButton(
              key: const ValueKey<String>('tabletDockKeyboardBtn'),
              size: btnSize,
              icon: Icons.keyboard_rounded,
              tooltip: isPcDefault
                  ? '电脑键盘（长按切${widget.layout.systemKeyboardShortLabel}）'
                  : '${widget.layout.systemKeyboardShortLabel}（长按切电脑键盘）',
              active: widget.keyboardMode != KeyboardOverlayMode.none,
              onTap: widget.onToggleKeyboard,
              onLongPress: widget.onSwitchPreferredKeyboard,
            ),
            if (includeShortcutToggle) ...[
              const SizedBox(height: 6),
              _thumbIconButton(
                key: const ValueKey<String>('tabletLeftShortcutToggleBtn'),
                size: btnSize,
                icon: Icons.keyboard_command_key_rounded,
                tooltip: 'PC 快捷键与投影',
                active: _shortcutCardOpen || _ctrl || _alt || _shift || _win,
                onTap: () {
                  _haptic();
                  setState(() => _shortcutCardOpen = !_shortcutCardOpen);
                },
              ),
            ],
            const SizedBox(height: 6),
            // 3. File Transfer (with live badge when active)
            _thumbIconButton(
              key: const ValueKey<String>('tabletDockFilesBtn'),
              size: btnSize,
              icon: Icons.folder_copy_outlined,
              tooltip: '文件传输',
              active: widget.activeTransferCount > 0,
              badgeCount: widget.activeTransferCount,
              onTap: widget.onOpenFiles,
            ),
            const SizedBox(height: 6),
            // 4. Control Panel (Display Projection, Quality, Audio, Disconnect)
            _thumbIconButton(
              key: const ValueKey<String>('tabletDockPanelBtn'),
              size: btnSize,
              icon: Icons.tune_rounded,
              tooltip: '控制中心',
              onTap: () {
                setState(() => _shortcutCardOpen = false);
                widget.onOpenControlPanel();
              },
            ),
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 6),
              child: Container(
                width: 22,
                height: 1,
                color: Colors.white.withValues(alpha: 0.12),
              ),
            ),
            // 5. Tuck cleanly into the side edge
            _thumbIconButton(
              key: const ValueKey<String>('tabletDockCollapseBtn'),
              size: btnSize - 4,
              icon: isRightEdge
                  ? Icons.chevron_right_rounded
                  : Icons.chevron_left_rounded,
              tooltip: '贴边隐藏',
              subtle: true,
              onTap: () {
                _haptic();
                setState(() {
                  _shortcutCardOpen = false;
                  if (isRightEdge) {
                    _rightTucked = true;
                  } else {
                    _leftTucked = true;
                  }
                });
              },
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildLeftShortcutThumbTab({
    required DeviceUiMetrics ui,
    required GestureDragUpdateCallback onDragUpdate,
    required GestureDragEndCallback onDragEnd,
  }) {
    final modActive = _ctrl || _alt || _shift || _win;
    return GestureDetector(
      onVerticalDragUpdate: onDragUpdate,
      onVerticalDragEnd: onDragEnd,
      onHorizontalDragEnd: (details) {
        final vx = details.primaryVelocity ?? 0;
        if (vx < -180) {
          _haptic();
          setState(() {
            _shortcutCardOpen = false;
            _leftTucked = true;
          });
        } else if (vx > 160 && !_shortcutCardOpen) {
          _haptic();
          setState(() => _shortcutCardOpen = true);
        }
      },
      child: _GlassSurface(
        key: const ValueKey<String>('tabletLeftShortcutWing'),
        borderRadius: BorderRadius.circular(23),
        padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 8),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 14,
              height: 3,
              margin: const EdgeInsets.only(bottom: 7),
              decoration: BoxDecoration(
                color: Colors.white.withValues(alpha: 0.22),
                borderRadius: BorderRadius.circular(2),
              ),
            ),
            _thumbIconButton(
              key: const ValueKey<String>('tabletLeftShortcutToggleBtn'),
              size: ui.isSpaciousTablet ? 38 : 36,
              icon: Icons.keyboard_command_key_rounded,
              tooltip: '展开 PC 快捷键与投影切换',
              active: _shortcutCardOpen || modActive,
              onTap: () {
                _haptic();
                setState(() => _shortcutCardOpen = !_shortcutCardOpen);
              },
            ),
            const SizedBox(height: 6),
            ValueListenableBuilder<SessionStatsSnapshot>(
              valueListenable: widget.signals.stats,
              builder: (context, snap, _) {
                final rtt = snap.rttMs;
                final dotColor = rtt <= 0
                    ? Colors.white.withValues(alpha: 0.35)
                    : (rtt <= 35
                          ? const Color(0xFF4ADE80)
                          : (rtt <= 85
                                ? const Color(0xFFFBBF24)
                                : const Color(0xFFF87171)));
                return Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Container(
                      width: 6,
                      height: 6,
                      decoration: BoxDecoration(
                        color: dotColor,
                        shape: BoxShape.circle,
                      ),
                    ),
                    const SizedBox(height: 3),
                    Text(
                      rtt > 0 ? '$rtt' : '--',
                      style: TextStyle(
                        fontSize: 9.5,
                        fontWeight: FontWeight.w600,
                        fontFeatures: const [FontFeature.tabularFigures()],
                        color: Colors.white.withValues(alpha: 0.65),
                      ),
                    ),
                  ],
                );
              },
            ),
            const SizedBox(height: 4),
            GestureDetector(
              key: const ValueKey<String>('tabletLeftWingTuckBtn'),
              onTap: () {
                _haptic();
                setState(() {
                  _shortcutCardOpen = false;
                  _leftTucked = true;
                });
              },
              child: Padding(
                padding: const EdgeInsets.all(4),
                child: Icon(
                  Icons.chevron_left_rounded,
                  size: 16,
                  color: Colors.white.withValues(alpha: 0.45),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildErgonomicShortcutCard({
    required DeviceUiMetrics ui,
    required double width,
  }) {
    final isPcDefault =
        widget.settings.preferredKeyboardType == PreferredKeyboardType.pcVirtual;
    final keyH = ui.tabletDockKeyHeight;

    return _GlassSurface(
      key: const ValueKey<String>('tabletErgonomicShortcutCard'),
      borderRadius: BorderRadius.circular(22),
      padding: const EdgeInsets.all(14),
      opacity: 0.88,
      child: SizedBox(
        width: width,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // Header: Device Badge + Keyboard Preference + Close
            Row(
              children: [
                Flexible(child: _buildBadge(ui)),
                const SizedBox(width: 8),
                if (widget.onSwitchPreferredKeyboard != null)
                  GestureDetector(
                    key: const ValueKey<String>('tabletDockKbPrefBtn'),
                    onTap: () {
                      _haptic();
                      widget.onSwitchPreferredKeyboard!();
                    },
                    child: Container(
                      height: 30,
                      padding: const EdgeInsets.symmetric(horizontal: 9),
                      alignment: Alignment.center,
                      decoration: BoxDecoration(
                        color: isPcDefault
                            ? const Color(0xFF2B6DF8).withValues(alpha: 0.28)
                            : Colors.white.withValues(alpha: 0.08),
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(
                          color: isPcDefault
                              ? const Color(0xFF6BA2FF).withValues(alpha: 0.50)
                              : Colors.white.withValues(alpha: 0.12),
                        ),
                      ),
                      child: Text(
                        isPcDefault
                            ? '默认:电脑'
                            : '默认:${widget.layout.deviceNoun}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 11.5,
                          fontWeight: FontWeight.w600,
                          color: isPcDefault
                              ? const Color(0xFFDCEAFF)
                              : Colors.white.withValues(alpha: 0.86),
                        ),
                      ),
                    ),
                  ),
                const SizedBox(width: 6),
                GestureDetector(
                  key: const ValueKey<String>('tabletShortcutCardCloseBtn'),
                  onTap: () {
                    _haptic();
                    setState(() => _shortcutCardOpen = false);
                  },
                  child: Container(
                    width: 30,
                    height: 30,
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                      color: Colors.white.withValues(alpha: 0.07),
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Icon(
                      Icons.close_rounded,
                      size: 16,
                      color: Colors.white.withValues(alpha: 0.72),
                    ),
                  ),
                ),
              ],
            ),

            const SizedBox(height: 12),

            // Section 1: Core PC Keys & Sticky Modifiers (clean grid, zero crowding)
            Row(
              children: [
                Expanded(
                  child: _gridKeyBtn('Esc', () => _tapKey(WinKeys.esc), keyH),
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: _gridKeyBtn('Tab', () => _tapKey(WinKeys.tab), keyH),
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: _gridKeyBtn(
                    'Alt+Tab',
                    () {
                      _haptic();
                      widget.controller.sendCombo([WinKeys.lAlt, WinKeys.tab]);
                    },
                    keyH,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 6),
            Row(
              children: [
                Expanded(
                  child: _gridKeyBtn(
                    'Ctrl',
                    () => _toggleMod('ctrl'),
                    keyH,
                    active: _ctrl,
                  ),
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: _gridKeyBtn(
                    'Alt',
                    () => _toggleMod('alt'),
                    keyH,
                    active: _alt,
                  ),
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: _gridKeyBtn(
                    'Win',
                    () => _toggleMod('win'),
                    keyH,
                    active: _win,
                  ),
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: _gridKeyBtn(
                    'Shift',
                    () => _toggleMod('shift'),
                    keyH,
                    active: _shift,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 6),
            // Direction Keys + Fn toggle
            Row(
              children: [
                Expanded(
                  child: _gridKeyBtn('←', () => _tapKey(WinKeys.arrowLeft), keyH),
                ),
                const SizedBox(width: 5),
                Expanded(
                  child: _gridKeyBtn('↑', () => _tapKey(WinKeys.arrowUp), keyH),
                ),
                const SizedBox(width: 5),
                Expanded(
                  child: _gridKeyBtn('↓', () => _tapKey(WinKeys.arrowDown), keyH),
                ),
                const SizedBox(width: 5),
                Expanded(
                  child: _gridKeyBtn('→', () => _tapKey(WinKeys.arrowRight), keyH),
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: _gridKeyBtn(
                    'Fn',
                    () {
                      _haptic();
                      setState(() => _showFnKeys = !_showFnKeys);
                    },
                    keyH,
                    active: _showFnKeys,
                  ),
                ),
              ],
            ),

            if (_showFnKeys) ...[
              const SizedBox(height: 8),
              Wrap(
                spacing: 5,
                runSpacing: 5,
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
                  ])
                    SizedBox(
                      width: (width - 20) / 5,
                      child: _gridKeyBtn(entry.$1, () => _tapKey(entry.$2), 34),
                    ),
                ],
              ),
            ],

            // Section 2: Quick Screen Projection Mode (仅超级屏 / 镜像 / 扩展 / 副屏)
            if (!widget.controller.viewOnly &&
                widget.onSelectProjectionMode != null) ...[
              const SizedBox(height: 12),
              ValueListenableBuilder<HostSessionStatusDto>(
                valueListenable: widget.signals.hostStatus,
                builder: (context, host, _) {
                  final activeMode = host.virtualDisplayActive
                      ? host.virtualDisplayProjectionMode.clamp(0, 3)
                      : widget.settings.virtualDisplayProjectionMode.clamp(0, 3);
                  const compactLabels = ['仅超级屏', '镜像', '扩展', '无线副屏'];
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        host.virtualDisplayActive
                            ? '屏幕投影模式（已开启）'
                            : '屏幕投影模式（点击即启）',
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w600,
                          color: Colors.white.withValues(alpha: 0.56),
                        ),
                      ),
                      const SizedBox(height: 6),
                      Row(
                        children: [
                          for (var i = 0; i < compactLabels.length; i++) ...[
                            if (i > 0) const SizedBox(width: 5),
                            Expanded(
                              child: GestureDetector(
                                key: ValueKey<String>('tabletDockProjBtn_$i'),
                                onTap: () {
                                  _haptic();
                                  widget.onSelectProjectionMode!(i);
                                },
                                child: Container(
                                  height: 32,
                                  alignment: Alignment.center,
                                  decoration: BoxDecoration(
                                    color: (host.virtualDisplayActive &&
                                            activeMode == i)
                                        ? const Color(0xFF2B6DF8)
                                        : Colors.white.withValues(alpha: 0.08),
                                    borderRadius: BorderRadius.circular(9),
                                    border: Border.all(
                                      color: (!host.virtualDisplayActive &&
                                              activeMode == i)
                                          ? const Color(0xFF6BA2FF)
                                              .withValues(alpha: 0.55)
                                          : Colors.transparent,
                                    ),
                                  ),
                                  child: Text(
                                    compactLabels[i],
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 11.5,
                                      fontWeight: activeMode == i
                                          ? FontWeight.w700
                                          : FontWeight.w500,
                                      color: (host.virtualDisplayActive &&
                                              activeMode == i)
                                          ? Colors.white
                                          : Colors.white.withValues(alpha: 0.84),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ],
                        ],
                      ),
                    ],
                  );
                },
              ),
            ],

            // Section 3: Secondary Feature Toggles (clean airy chips)
            const SizedBox(height: 12),
            Row(
              children: [
                Expanded(
                  child: _quickChip(
                    key: const ValueKey<String>('tabletDockSplitBtn'),
                    icon: Icons.view_sidebar_rounded,
                    label: '分屏底座',
                    active: widget.splitDockExpanded,
                    onTap: () {
                      setState(() => _shortcutCardOpen = false);
                      widget.onToggleSplitDock();
                    },
                  ),
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: _quickChip(
                    icon: widget.settings.enableVirtualMic
                        ? Icons.mic_rounded
                        : Icons.mic_off_rounded,
                    label: '麦克风',
                    active: widget.settings.enableVirtualMic,
                    onTap: widget.onToggleMic,
                  ),
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: _quickChip(
                    icon: Icons.visibility_off_outlined,
                    label: '隐私屏',
                    active: widget.settings.autoPrivacyScreen,
                    onTap: widget.onTogglePrivacyScreen,
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  // =========================================================================
  // Refined Classic Top Bar (Default for macOS Desktop; Optional on Tablets)
  // =========================================================================

  Widget _buildTopBarLayout(BuildContext context) {
    final pad = MediaQuery.of(context).padding;
    final ui = widget.layout.ui;
    final topY = pad.top + 8;
    final isPcDefault =
        widget.settings.preferredKeyboardType == PreferredKeyboardType.pcVirtual;

    if (_topCollapsed) {
      return Positioned(
        top: topY,
        left: 0,
        right: 0,
        child: Center(
          child: GestureDetector(
            key: const ValueKey<String>('tabletDockExpandPill'),
            onTap: () {
              _haptic();
              setState(() => _topCollapsed = false);
              _notifyOccupiedHeight();
            },
            child: _GlassSurface(
              borderRadius: BorderRadius.circular(22),
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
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
          constraints: const BoxConstraints(maxWidth: 1180),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              _GlassSurface(
                key: const ValueKey<String>('tabletSessionDockBar'),
                borderRadius: BorderRadius.circular(18),
                padding: const EdgeInsets.symmetric(horizontal: 10),
                child: SizedBox(
                  height: ui.tabletDockHeight,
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
                              padding: const EdgeInsets.symmetric(
                                horizontal: 10,
                              ),
                              alignment: Alignment.center,
                              decoration: BoxDecoration(
                                color: isPcDefault
                                    ? const Color(0xFF2B6DF8)
                                        .withValues(alpha: 0.28)
                                    : Colors.white.withValues(alpha: 0.10),
                                borderRadius: BorderRadius.circular(10),
                                border: Border.all(
                                  color: isPcDefault
                                      ? const Color(0xFF6BA2FF)
                                          .withValues(alpha: 0.55)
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
                        icon: widget.settings.controlMode ==
                                ControlMode.directTouch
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
                          setState(() => _topCollapsed = true);
                          _notifyOccupiedHeight();
                        },
                      ),
                    ],
                  ),
                ),
              ),
              if (_showFnKeys) ...[
                const SizedBox(height: 8),
                _GlassSurface(
                  borderRadius: BorderRadius.circular(14),
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  child: SizedBox(
                    height: ui.tabletDockFnHeight,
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
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  // =========================================================================
  // Shared Tactile Building Blocks
  // =========================================================================

  Widget _thumbIconButton({
    Key? key,
    required double size,
    required IconData icon,
    required String tooltip,
    required VoidCallback onTap,
    VoidCallback? onLongPress,
    bool active = false,
    bool subtle = false,
    int badgeCount = 0,
  }) {
    return Tooltip(
      message: tooltip,
      child: GestureDetector(
        key: key,
        onTap: () {
          _haptic();
          onTap();
        },
        onLongPress: onLongPress != null
            ? () {
                _haptic();
                onLongPress();
              }
            : null,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 160),
          width: size,
          height: size,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: active
                ? const Color(0xFF2B6DF8).withValues(alpha: 0.34)
                : (subtle
                      ? Colors.transparent
                      : Colors.white.withValues(alpha: 0.06)),
            borderRadius: BorderRadius.circular(size * 0.42),
            border: active
                ? Border.all(
                    color: const Color(0xFF7CB0FF).withValues(alpha: 0.55),
                    width: 0.9,
                  )
                : null,
          ),
          child: Stack(
            clipBehavior: Clip.none,
            alignment: Alignment.center,
            children: [
              Icon(
                icon,
                size: subtle ? 19 : 21,
                color: active
                    ? const Color(0xFFD6E6FF)
                    : Colors.white.withValues(alpha: subtle ? 0.54 : 0.88),
              ),
              if (badgeCount > 0)
                Positioned(
                  right: -2,
                  top: -2,
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 4.5,
                      vertical: 1,
                    ),
                    decoration: BoxDecoration(
                      color: const Color(0xFF2B6DF8),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Text(
                      badgeCount > 9 ? '9+' : '$badgeCount',
                      style: const TextStyle(
                        fontSize: 9.5,
                        fontWeight: FontWeight.w700,
                        color: Colors.white,
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _gridKeyBtn(
    String label,
    VoidCallback onTap,
    double height, {
    bool active = false,
  }) {
    return GestureDetector(
      key: ValueKey<String>('tabletShortcut_$label'),
      onTap: onTap,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 140),
        height: height,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: active
              ? const Color(0xFF2B6DF8)
              : Colors.white.withValues(alpha: 0.09),
          borderRadius: BorderRadius.circular(11),
          border: Border.all(
            color: active
                ? const Color(0xFF7FB3FF).withValues(alpha: 0.65)
                : Colors.white.withValues(alpha: 0.08),
            width: 0.8,
          ),
        ),
        child: Text(
          label,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            fontSize: 13,
            fontWeight: FontWeight.w600,
            color: active ? Colors.white : Colors.white.withValues(alpha: 0.92),
          ),
        ),
      ),
    );
  }

  Widget _quickChip({
    Key? key,
    required IconData icon,
    required String label,
    required bool active,
    required VoidCallback onTap,
  }) {
    return GestureDetector(
      key: key,
      onTap: () {
        _haptic();
        onTap();
      },
      child: Container(
        height: 36,
        padding: const EdgeInsets.symmetric(horizontal: 6),
        decoration: BoxDecoration(
          color: active
              ? const Color(0xFF2B6DF8).withValues(alpha: 0.30)
              : Colors.white.withValues(alpha: 0.07),
          borderRadius: BorderRadius.circular(11),
          border: Border.all(
            color: active
                ? const Color(0xFF7CB0FF).withValues(alpha: 0.50)
                : Colors.white.withValues(alpha: 0.08),
            width: 0.8,
          ),
        ),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(
              icon,
              size: 15,
              color: active
                  ? const Color(0xFFBFD8FF)
                  : Colors.white.withValues(alpha: 0.78),
            ),
            const SizedBox(width: 4),
            Flexible(
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w600,
                  color: active
                      ? const Color(0xFFE5F0FF)
                      : Colors.white.withValues(alpha: 0.82),
                ),
              ),
            ),
          ],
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
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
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
                size: ui.isSpaciousTablet ? 15 : 14,
                color: const Color(0xFF91B8FF),
              ),
              const SizedBox(width: 5),
              Flexible(
                child: Text(
                  '$label · $rttText',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: ui.isSpaciousTablet ? 12.5 : 11.5,
                    fontWeight: FontWeight.w600,
                    color: const Color(0xFFC5DBFF),
                  ),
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
              color: active
                  ? Colors.white
                  : Colors.white.withValues(alpha: 0.92),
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
            color: active
                ? const Color(0xFF9AC0FF)
                : Colors.white.withValues(alpha: 0.85),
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

class _GlassSurface extends StatelessWidget {
  const _GlassSurface({
    super.key,
    required this.borderRadius,
    required this.child,
    this.padding = EdgeInsets.zero,
    this.opacity = 0.78,
  });

  final BorderRadius borderRadius;
  final Widget child;
  final EdgeInsetsGeometry padding;
  final double opacity;

  @override
  Widget build(BuildContext context) {
    return ClipRRect(
      borderRadius: borderRadius,
      child: BackdropFilter(
        filter: ImageFilter.blur(sigmaX: 20, sigmaY: 20),
        child: Container(
          padding: padding,
          decoration: BoxDecoration(
            color: const Color(0xFF0E131D).withValues(alpha: opacity),
            borderRadius: borderRadius,
            border: Border.all(
              color: Colors.white.withValues(alpha: 0.14),
              width: 0.85,
            ),
            boxShadow: const [
              BoxShadow(
                color: Color(0x4D000000),
                blurRadius: 22,
                offset: Offset(0, 6),
              ),
            ],
          ),
          child: child,
        ),
      ),
    );
  }
}
