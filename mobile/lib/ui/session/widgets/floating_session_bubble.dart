import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../../../core/constants/osmium_constants.dart';
import '../../../core/layout/device_form_factor.dart';
import '../../../core/models/host_status.dart';
import '../../../core/models/osmium_settings.dart';
import '../../../core/models/session_scenarios.dart';
import '../../../core/theme/osmium_motion.dart';
import '../../../core/theme/osmium_theme.dart';
import '../../../services/session/remote_session_controller.dart';
import 'session_signals.dart';
import 'virtual_keyboard_overlay.dart';

/// Draggable, translucent, scenario-aware floating control bubble / pill for
/// mobile remote sessions. Automatically adapts its button layout to the remote
/// Windows foreground application and text caret state, and lets the user
/// customize opacity, layout style, per-scenario buttons, and per-app bindings.
class FloatingSessionBubble extends StatefulWidget {
  const FloatingSessionBubble({
    super.key,
    required this.visible,
    required this.controller,
    required this.signals,
    required this.settings,
    required this.keyboardBar,
    required this.panelOpen,
    required this.filePanelOpen,
    required this.activeTransferCount,
    required this.onOpenPanel,
    required this.onClosePanel,
    required this.onOpenFileTransfer,
    required this.onCloseFileTransfer,
    required this.onToggleControlMode,
    required this.onOpenKeyboard,
    required this.onSettingsChanged,
    this.onEditGameOverlay,
  });

  final bool visible;
  final RemoteSessionController controller;
  final SessionSignals signals;
  final OsmiumSettings settings;
  final ValueListenable<double> keyboardBar;
  final bool panelOpen;
  final bool filePanelOpen;
  final int activeTransferCount;
  final VoidCallback onOpenPanel;
  final VoidCallback onClosePanel;
  final VoidCallback? onOpenFileTransfer;
  final VoidCallback? onCloseFileTransfer;
  final VoidCallback onToggleControlMode;
  final ValueChanged<KeyboardOverlayMode> onOpenKeyboard;
  final ValueChanged<OsmiumSettings> onSettingsChanged;
  final VoidCallback? onEditGameOverlay;

  @override
  State<FloatingSessionBubble> createState() => _FloatingSessionBubbleState();
}

class _FloatingSessionBubbleState extends State<FloatingSessionBubble> {
  late Alignment _alignment;
  final GlobalKey _anchorKey = GlobalKey();
  bool _expanded = false;
  bool _customizing = false;
  bool _dragLocked = false;

  /// Null means "Auto" (follow Windows foreground app / caret); non-null locks
  /// the panel to a manually chosen scenario until user taps "自动".
  SessionScenario? _manualScenario;

  @override
  void initState() {
    super.initState();
    _alignment = Alignment(
      widget.settings.floatingBubbleAlignX.clamp(-1.0, 1.0),
      widget.settings.floatingBubbleAlignY.clamp(-1.0, 1.0),
    );
    _manualScenario = _parseScenario(widget.settings.manualScenarioId);
  }

  SessionScenario? _parseScenario(String id) {
    if (id.isEmpty) return null;
    for (final sc in SessionScenario.values) {
      if (sc.name == id) return sc;
    }
    return null;
  }

  @override
  void didUpdateWidget(covariant FloatingSessionBubble oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!widget.visible) {
      if (_expanded) {
        _expanded = false;
        _customizing = false;
      }
      if (_dragLocked) {
        widget.controller.sendMouseButton(1, false);
        _dragLocked = false;
      }
    }
    if ((widget.panelOpen && !oldWidget.panelOpen) ||
        (widget.filePanelOpen && !oldWidget.filePanelOpen)) {
      if (_expanded) {
        _expanded = false;
        _customizing = false;
      }
    }
  }

  @override
  void dispose() {
    if (_dragLocked) {
      widget.controller.sendMouseButton(1, false);
      _dragLocked = false;
    }
    super.dispose();
  }

  SessionScenario _resolveActiveScenario(
    HostAppContext appCtx,
    bool textFocusActive,
  ) {
    if (_manualScenario != null) return _manualScenario!;
    if (!widget.settings.autoSwitchScenario) return SessionScenario.general;
    return SessionActionCatalog.resolveAutoScenario(
      appContext: appCtx,
      textFocusActive: textFocusActive,
      appBindings: widget.settings.appScenarioMappings,
    );
  }

  void _drag(DragUpdateDetails d, BoxConstraints area, double covered) {
    final box = _anchorKey.currentContext?.findRenderObject() as RenderBox?;
    final size = box?.size ?? const Size(52, 52);
    final freeW = area.maxWidth - size.width;
    final freeH = area.maxHeight - size.height;
    final maxY = freeH > 0 ? (1 - 2 * covered / freeH).clamp(-1.0, 1.0) : 1.0;
    setState(() {
      _alignment = Alignment(
        freeW > 0
            ? (_alignment.x + d.delta.dx * 2 / freeW).clamp(-1.0, 1.0)
            : _alignment.x,
        freeH > 0
            ? (_alignment.y + d.delta.dy * 2 / freeH).clamp(-1.0, maxY)
            : _alignment.y,
      );
    });
  }

  void _finishDrag() {
    widget.onSettingsChanged(
      widget.settings.copyWith(
        floatingBubbleAlignX: _alignment.x,
        floatingBubbleAlignY: _alignment.y,
      ),
    );
  }

  void _executeAction(String actionId) {
    final ctrl = widget.controller;
    OsmiumHaptics.selection();
    switch (actionId) {
      case 'rightClick':
        ctrl.sendMouseClick(3);
      case 'leftClick':
        ctrl.sendMouseClick(1);
      case 'doubleClick':
        ctrl.sendMouseClick(1);
        Future.delayed(
          const Duration(milliseconds: 110),
          () => ctrl.sendMouseClick(1),
        );
      case 'toggleDrag':
        setState(() => _dragLocked = !_dragLocked);
        ctrl.sendMouseButton(1, _dragLocked);
      case 'touchDrag':
        final activeSc = _resolveActiveScenario(
          widget.signals.appContext.value,
          widget.signals.textFocus.value.active,
        );
        final inGaming = activeSc == SessionScenario.gaming;
        final dragNow =
            widget.settings.directTouchDragMode ||
            (widget.settings.autoGameDirectTouch && inGaming);
        if (dragNow) {
          widget.onSettingsChanged(
            widget.settings.copyWith(
              directTouchDragMode: false,
              autoGameDirectTouch: inGaming
                  ? false
                  : widget.settings.autoGameDirectTouch,
              nativeWindowsTouch: false,
            ),
          );
          ctrl.showHintToast('已切至：单指滑动滚轮（双指仍可缩放/滚轮）');
        } else {
          widget.onSettingsChanged(
            widget.settings.copyWith(
              directTouchDragMode: inGaming
                  ? widget.settings.directTouchDragMode
                  : true,
              autoGameDirectTouch: inGaming
                  ? true
                  : widget.settings.autoGameDirectTouch,
              nativeWindowsTouch: false,
            ),
          );
          ctrl.showHintToast('已切至：单指直接拖拽（卡牌/棋盘/拖放）');
        }
      case 'mouseMode':
        widget.onToggleControlMode();
      case 'keyboard':
        setState(() {
          _expanded = false;
          _customizing = false;
        });
        widget.onOpenKeyboard(
          widget.settings.preferredKeyboardType ==
                  PreferredKeyboardType.pcVirtual
              ? KeyboardOverlayMode.pcFull
              : KeyboardOverlayMode.systemIme,
        );
      case 'files':
        setState(() {
          _expanded = false;
          _customizing = false;
        });
        if (widget.filePanelOpen) {
          widget.onCloseFileTransfer?.call();
        } else {
          widget.onOpenFileTransfer?.call();
        }
      case 'panel':
        setState(() {
          _expanded = false;
          _customizing = false;
        });
        if (widget.panelOpen) {
          widget.onClosePanel();
        } else {
          widget.onOpenPanel();
        }
      case 'gameKeys':
        final nextEnabled = !widget.settings.gameOverlayEnabled;
        widget.onSettingsChanged(
          widget.settings.copyWith(gameOverlayEnabled: nextEnabled),
        );
        if (nextEnabled) {
          setState(() {
            _expanded = false;
            _customizing = false;
          });
        }
      case 'editGameKeys':
        if (!widget.settings.gameOverlayEnabled) {
          widget.onSettingsChanged(
            widget.settings.copyWith(gameOverlayEnabled: true),
          );
        }
        setState(() {
          _expanded = false;
          _customizing = false;
        });
        widget.onEditGameOverlay?.call();
      case 'esc':
        ctrl.tapKey(WinKeys.esc);
      case 'enter':
        ctrl.tapKey(WinKeys.enter);
      case 'tab':
        ctrl.tapKey(WinKeys.tab);
      case 'backspace':
        ctrl.tapKey(WinKeys.backspace);
      case 'desktop':
        ctrl.sendCombo([WinKeys.lWin, WinKeys.byLabel['D']!]);
      case 'taskView':
        ctrl.sendCombo([WinKeys.lWin, WinKeys.tab]);
      case 'altTab':
        ctrl.sendCombo([WinKeys.lAlt, WinKeys.tab]);
      case 'closeWin':
        ctrl.sendCombo([WinKeys.lAlt, WinKeys.f4]);
      case 'copy':
        ctrl.sendCombo([WinKeys.lCtrl, WinKeys.byLabel['C']!]);
      case 'paste':
        ctrl.sendCombo([WinKeys.lCtrl, WinKeys.byLabel['V']!]);
      case 'cut':
        ctrl.sendCombo([WinKeys.lCtrl, WinKeys.byLabel['X']!]);
      case 'undo':
        ctrl.sendCombo([WinKeys.lCtrl, WinKeys.byLabel['Z']!]);
      case 'redo':
        ctrl.sendCombo([WinKeys.lCtrl, WinKeys.byLabel['Y']!]);
      case 'selectAll':
        ctrl.sendCombo([WinKeys.lCtrl, WinKeys.byLabel['A']!]);
      case 'save':
        ctrl.sendCombo([WinKeys.lCtrl, WinKeys.byLabel['S']!]);
      case 'find':
        ctrl.sendCombo([WinKeys.lCtrl, WinKeys.byLabel['F']!]);
      case 'comment':
        ctrl.sendCombo([WinKeys.lCtrl, WinKeys.byLabel['/']!]);
      case 'cmdPalette':
        ctrl.sendCombo([WinKeys.lCtrl, WinKeys.lShift, WinKeys.byLabel['P']!]);
      case 'terminal':
        ctrl.sendCombo([WinKeys.lCtrl, WinKeys.byLabel['`']!]);
      case 'back':
        ctrl.tapKey(WinKeys.browserBack);
      case 'forward':
        ctrl.tapKey(WinKeys.browserForward);
      case 'reload':
        ctrl.tapKey(WinKeys.f5);
      case 'newTab':
        ctrl.sendCombo([WinKeys.lCtrl, WinKeys.byLabel['T']!]);
      case 'closeTab':
        ctrl.sendCombo([WinKeys.lCtrl, WinKeys.byLabel['W']!]);
      case 'nextTab':
        ctrl.sendCombo([WinKeys.lCtrl, WinKeys.tab]);
      case 'playPause':
        ctrl.tapKey(WinKeys.mediaPlayPause);
      case 'space':
        ctrl.tapKey(WinKeys.space);
      case 'volDown':
        ctrl.tapKey(WinKeys.volumeDown);
      case 'volUp':
        ctrl.tapKey(WinKeys.volumeUp);
      case 'volMute':
        ctrl.tapKey(WinKeys.volumeMute);
      case 'prevTrack':
        ctrl.tapKey(WinKeys.mediaPrev);
      case 'nextTrack':
        ctrl.tapKey(WinKeys.mediaNext);
    }
  }

  bool _isEffectiveDirectDragActive() {
    final activeSc = _resolveActiveScenario(
      widget.signals.appContext.value,
      widget.signals.textFocus.value.active,
    );
    return widget.settings.directTouchDragMode ||
        (widget.settings.autoGameDirectTouch &&
            activeSc == SessionScenario.gaming);
  }

  String _labelForAction(ScenarioActionDef def) {
    if (def.id == 'mouseMode') {
      return switch (widget.settings.controlMode) {
        ControlMode.directTouch => '屏幕触控',
        ControlMode.precisionMouse => '鼠标指针',
        ControlMode.gameRelative => '360°视角',
      };
    }
    if (def.id == 'touchDrag') {
      return _isEffectiveDirectDragActive() ? '单指拖拽' : '单指滚轮';
    }
    return def.label;
  }

  IconData _iconForAction(ScenarioActionDef def) {
    if (def.id == 'mouseMode') {
      return switch (widget.settings.controlMode) {
        ControlMode.directTouch => Icons.touch_app_rounded,
        ControlMode.precisionMouse => Icons.near_me_rounded,
        ControlMode.gameRelative => Icons.sports_esports_rounded,
      };
    }
    if (def.id == 'touchDrag') {
      return _isEffectiveDirectDragActive()
          ? Icons.swipe_rounded
          : Icons.swap_vert_rounded;
    }
    return def.icon;
  }

  bool _isActionHighlighted(String id) => switch (id) {
    'toggleDrag' => _dragLocked,
    'touchDrag' => _isEffectiveDirectDragActive(),
    'mouseMode' => widget.settings.controlMode != ControlMode.directTouch,
    'files' => widget.filePanelOpen || widget.activeTransferCount > 0,
    'panel' => widget.panelOpen,
    'gameKeys' => widget.settings.gameOverlayEnabled,
    _ => false,
  };

  void _toggleActionInScenario(SessionScenario scenario, String actionId) {
    final cur = List<String>.from(
      SessionActionCatalog.actionsFor(scenario, widget.settings.scenarioActions),
    );
    if (cur.contains(actionId)) {
      if (cur.length <= 2) return;
      cur.remove(actionId);
    } else {
      cur.add(actionId);
    }
    final nextMap = Map<String, List<String>>.from(
      widget.settings.scenarioActions,
    );
    nextMap[scenario.id] = List<String>.unmodifiable(cur);
    widget.onSettingsChanged(
      widget.settings.copyWith(scenarioActions: Map.unmodifiable(nextMap)),
    );
  }

  void _resetScenarioActions(SessionScenario scenario) {
    final nextMap = Map<String, List<String>>.from(
      widget.settings.scenarioActions,
    )..remove(scenario.id);
    widget.onSettingsChanged(
      widget.settings.copyWith(scenarioActions: Map.unmodifiable(nextMap)),
    );
  }

  void _toggleBindAppToScenario(String exe, SessionScenario scenario) {
    final norm = exe.trim().toLowerCase();
    if (norm.isEmpty) return;
    final next = Map<String, String>.from(widget.settings.appScenarioMappings);
    if (next[norm] == scenario.id) {
      next.remove(norm);
    } else {
      next[norm] = scenario.id;
    }
    widget.onSettingsChanged(
      widget.settings.copyWith(appScenarioMappings: Map.unmodifiable(next)),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (!widget.visible) return const SizedBox.shrink();

    final pad = MediaQuery.paddingOf(context);
    final ime = MediaQuery.viewInsetsOf(context).bottom;
    final opacity = widget.settings.floatingBubbleOpacity.clamp(0.38, 1.0);
    final isPillMode =
        widget.settings.toolbarLayoutStyle == ToolbarLayoutStyle.floatingPill;

    return ValueListenableBuilder<HostAppContext>(
      valueListenable: widget.signals.appContext,
      builder: (context, appCtx, _) {
        return ValueListenableBuilder<HostTextFocus>(
          valueListenable: widget.signals.textFocus,
          builder: (context, textFocus, _) {
            final activeScenario = _resolveActiveScenario(
              appCtx,
              textFocus.active,
            );
            final actionIds = SessionActionCatalog.actionsFor(
              activeScenario,
              widget.settings.scenarioActions,
            );

            return Stack(
              fit: StackFit.expand,
              children: [
                // Tap outside to dismiss expanded scenario panel
                if (_expanded)
                  Positioned.fill(
                    child: GestureDetector(
                      behavior: HitTestBehavior.translucent,
                      onTap: () => setState(() {
                        _expanded = false;
                        _customizing = false;
                      }),
                      child: const SizedBox.expand(),
                    ),
                  ),

                // Expanded floating scenario panel
                if (_expanded)
                  Positioned.fill(
                    child: SafeArea(
                      minimum: const EdgeInsets.all(12),
                      child: Align(
                        alignment: Alignment(
                          _alignment.x.clamp(-0.85, 0.85),
                          _alignment.y.clamp(-0.75, 0.85),
                        ),
                        child: Opacity(
                          opacity: math.max(opacity, 0.72),
                          child: _buildScenarioPanel(
                            context,
                            activeScenario: activeScenario,
                            actionIds: actionIds,
                            appCtx: appCtx,
                          ),
                        ),
                      ),
                    ),
                  ),

                // Draggable floating orb or compact floating pill
                if (!_expanded)
                  Positioned.fill(
                    child: Padding(
                      padding: EdgeInsets.fromLTRB(
                        pad.left + 10,
                        pad.top + 10,
                        pad.right + 10,
                        pad.bottom + 10,
                      ),
                      child: ValueListenableBuilder<double>(
                        valueListenable: widget.keyboardBar,
                        builder: (context, bar, _) {
                          final keyboard = ime + bar;
                          final covered = keyboard > 0
                              ? math.max(0.0, keyboard + 10 - (pad.bottom + 10))
                              : 0.0;
                          return LayoutBuilder(
                            builder: (context, area) => CustomSingleChildLayout(
                              delegate: _BubbleLayoutDelegate(
                                _alignment,
                                covered,
                              ),
                              child: GestureDetector(
                                behavior: HitTestBehavior.opaque,
                                onPanUpdate: (d) => _drag(d, area, covered),
                                onPanEnd: (_) => _finishDrag(),
                                child: Opacity(
                                  opacity: opacity,
                                  child: KeyedSubtree(
                                    key: _anchorKey,
                                    child: isPillMode
                                        ? _buildFloatingPill(
                                            activeScenario,
                                            actionIds,
                                          )
                                        : _buildFloatingOrb(activeScenario),
                                  ),
                                ),
                              ),
                            ),
                          );
                        },
                      ),
                    ),
                  ),
              ],
            );
          },
        );
      },
    );
  }

  Widget _buildFloatingOrb(SessionScenario scenario) {
    final badgeCount = widget.activeTransferCount;
    return GestureDetector(
      onTap: () {
        OsmiumHaptics.selection();
        setState(() => _expanded = true);
      },
      onLongPress: () {
        OsmiumHaptics.selection();
        setState(() {
          _expanded = true;
          _customizing = true;
        });
      },
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          ClipOval(
            child: BackdropFilter(
              filter: OsmiumGlass.filter(16),
              child: Builder(
                builder: (context) {
                  final ui = DeviceLayoutResolver.of(
                    context,
                    override: widget.settings.formFactorOverride,
                  ).ui;
                  return Container(
                    width: ui.floatingOrbSize,
                    height: ui.floatingOrbSize,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: OsmiumColors.sessionGlassFill.withValues(
                        alpha: 0.88,
                      ),
                      border: Border.all(
                        color: _dragLocked
                            ? const Color(0xFFF59E0B)
                            : scenario.accent.withValues(alpha: 0.85),
                        width: ui.isLargeUi ? 1.8 : 1.6,
                      ),
                      boxShadow: [
                        BoxShadow(
                          color: Colors.black.withValues(alpha: 0.42),
                          blurRadius: 12,
                          offset: const Offset(0, 4),
                        ),
                      ],
                    ),
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Icon(
                          scenario.icon,
                          size: ui.floatingOrbIconSize,
                          color: scenario.accent,
                        ),
                        Text(
                          scenario.shortLabel,
                          style: TextStyle(
                            fontSize: ui.isLargeUi ? 10.5 : 8.5,
                            fontWeight: FontWeight.w600,
                            color: Colors.white,
                            height: 1.15,
                          ),
                        ),
                      ],
                    ),
                  );
                },
              ),
            ),
          ),
          if (badgeCount > 0)
            Positioned(
              right: -2,
              top: -2,
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                decoration: BoxDecoration(
                  color: const Color(0xFF2563EB),
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: Colors.black, width: 1),
                ),
                child: Text(
                  '$badgeCount',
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
    );
  }

  Widget _buildFloatingPill(SessionScenario scenario, List<String> actionIds) {
    final topActions = actionIds.take(4).toList(growable: false);
    final ui = DeviceLayoutResolver.of(
      context,
      override: widget.settings.formFactorOverride,
    ).ui;
    final large = ui.isLargeUi;
    return ClipRRect(
      borderRadius: BorderRadius.circular(large ? 28 : 24),
      child: BackdropFilter(
        filter: OsmiumGlass.filter(16),
        child: Container(
          padding: EdgeInsets.symmetric(
            horizontal: large ? 10 : 6,
            vertical: large ? 8 : 5,
          ),
          decoration: BoxDecoration(
            color: OsmiumColors.sessionGlassFill.withValues(alpha: 0.88),
            borderRadius: BorderRadius.circular(large ? 28 : 24),
            border: Border.all(
              color: scenario.accent.withValues(alpha: 0.55),
              width: 1.1,
            ),
            boxShadow: [
              BoxShadow(
                color: Colors.black.withValues(alpha: 0.36),
                blurRadius: 12,
                offset: const Offset(0, 4),
              ),
            ],
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              // Drag grip + scenario expand trigger
              GestureDetector(
                onTap: () {
                  OsmiumHaptics.selection();
                  setState(() => _expanded = true);
                },
                child: Container(
                  padding: EdgeInsets.symmetric(
                    horizontal: large ? 12 : 8,
                    vertical: large ? 8 : 5,
                  ),
                  decoration: BoxDecoration(
                    color: scenario.accent.withValues(alpha: 0.18),
                    borderRadius: BorderRadius.circular(large ? 18 : 16),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        scenario.icon,
                        size: large ? 18 : 14,
                        color: scenario.accent,
                      ),
                      const SizedBox(width: 5),
                      Text(
                        scenario.shortLabel,
                        style: TextStyle(
                          fontSize: large ? 12.5 : 10.5,
                          fontWeight: FontWeight.w700,
                          color: scenario.accent,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              SizedBox(width: large ? 6 : 4),
              for (final id in topActions)
                if (SessionActionCatalog.byId[id] case final def?)
                  Padding(
                    padding: EdgeInsets.symmetric(horizontal: large ? 3 : 2),
                    child: InkWell(
                      borderRadius: BorderRadius.circular(14),
                      onTap: () => _executeAction(def.id),
                      child: Container(
                        padding: EdgeInsets.symmetric(
                          horizontal: large ? 11 : 7,
                          vertical: large ? 7 : 5,
                        ),
                        decoration: BoxDecoration(
                          color: _isActionHighlighted(def.id)
                              ? scenario.accent.withValues(alpha: 0.28)
                              : Colors.white.withValues(alpha: 0.08),
                          borderRadius: BorderRadius.circular(14),
                        ),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              _iconForAction(def),
                              size: ui.floatingPillIconSize,
                              color: Colors.white,
                            ),
                            SizedBox(height: large ? 2 : 1),
                            Text(
                              _labelForAction(def),
                              style: TextStyle(
                                fontSize: large ? 11 : 9,
                                color: Colors.white70,
                                height: 1.05,
                              ),
                            ),
                          ],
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

  Widget _buildScenarioPanel(
    BuildContext context, {
    required SessionScenario activeScenario,
    required List<String> actionIds,
    required HostAppContext appCtx,
  }) {
    final screen = MediaQuery.sizeOf(context);
    final ui = DeviceLayoutResolver.of(
      context,
      override: widget.settings.formFactorOverride,
    ).ui;
    final large = ui.isLargeUi;
    final panelWidth = math.min(
      screen.width - 36,
      _customizing
          ? (large ? ui.floatingPanelWidth + 36 : 310.0)
          : ui.floatingPanelWidth,
    );
    final maxPanelHeight = math.min(
      screen.height * 0.78,
      _customizing ? (large ? 520.0 : 430.0) : (large ? 400.0 : 300.0),
    );
    final exe = appCtx.normalizedExe;
    final boundScenarioId = exe.isNotEmpty
        ? widget.settings.appScenarioMappings[exe]
        : null;
    final isBoundHere = boundScenarioId == activeScenario.id;

    return AnimatedContainer(
      duration: OsmiumMotion.durationOr(context, OsmiumMotion.quick),
      curve: Curves.easeOutCubic,
      width: panelWidth,
      constraints: BoxConstraints(maxHeight: maxPanelHeight),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(16),
        child: BackdropFilter(
          filter: OsmiumGlass.filter(18),
          child: Container(
            padding: const EdgeInsets.fromLTRB(10, 8, 10, 10),
            decoration: BoxDecoration(
              color: const Color(0xE810141F),
              borderRadius: BorderRadius.circular(16),
              border: Border.all(
                color: activeScenario.accent.withValues(alpha: 0.45),
                width: 1,
              ),
              boxShadow: [
                BoxShadow(
                  color: Colors.black.withValues(alpha: 0.50),
                  blurRadius: 20,
                  offset: const Offset(0, 8),
                ),
              ],
            ),
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  // Compact single-row header: scenario + 1-tap audio/mic + tune + close
                  ListenableBuilder(
                    listenable: widget.controller,
                    builder: (context, _) {
                      final soundOn = !widget.controller.audioMuted;
                      final micOn = widget.controller.micEnabled;
                      return Row(
                        children: [
                          Icon(
                            activeScenario.icon,
                            size: 15,
                            color: activeScenario.accent,
                          ),
                          const SizedBox(width: 5),
                          Expanded(
                            child: Text(
                              activeScenario.shortLabel,
                              style: const TextStyle(
                                fontSize: 12.5,
                                fontWeight: FontWeight.w700,
                                color: Colors.white,
                              ),
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                          _SmallHeaderIconBtn(
                            icon: soundOn
                                ? Icons.volume_up_rounded
                                : Icons.volume_off_rounded,
                            active: soundOn,
                            accent: const Color(0xFF38BDF8),
                            tooltip: soundOn ? '静音远端声音' : '开启远端声音',
                            onTap: () {
                              OsmiumHaptics.selection();
                              widget.controller.toggleMute();
                              widget.onSettingsChanged(
                                widget.settings.copyWith(
                                  enableAudio: !widget.controller.audioMuted,
                                ),
                              );
                            },
                          ),
                          const SizedBox(width: 5),
                          _SmallHeaderIconBtn(
                            icon: micOn
                                ? Icons.mic_rounded
                                : Icons.mic_off_rounded,
                            active: micOn,
                            accent: const Color(0xFF4ADE80),
                            tooltip: micOn ? '关闭麦克风穿透' : '开启麦克风穿透',
                            onTap: () async {
                              OsmiumHaptics.selection();
                              await widget.controller.toggleMicPassthrough();
                              if (mounted) {
                                widget.onSettingsChanged(
                                  widget.settings.copyWith(
                                    enableVirtualMic:
                                        widget.controller.micEnabled,
                                  ),
                                );
                              }
                            },
                          ),
                          const SizedBox(width: 5),
                          _SmallHeaderIconBtn(
                            icon: _customizing
                                ? Icons.check_rounded
                                : Icons.tune_rounded,
                            active: _customizing,
                            accent: activeScenario.accent,
                            tooltip: _customizing ? '完成' : '自定义',
                            onTap: () =>
                                setState(() => _customizing = !_customizing),
                          ),
                          const SizedBox(width: 5),
                          _SmallHeaderIconBtn(
                            icon: Icons.close_rounded,
                            active: false,
                            accent: activeScenario.accent,
                            tooltip: '收起',
                            onTap: () => setState(() {
                              _expanded = false;
                              _customizing = false;
                            }),
                          ),
                        ],
                      );
                    },
                  ),
                  const SizedBox(height: 7),

                  // Compact Scenario Switcher Strip
                  SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: Row(
                      children: [
                        _ScenarioChip(
                          label: '自动',
                          icon: Icons.auto_awesome_rounded,
                          selected:
                              _manualScenario == null &&
                              widget.settings.autoSwitchScenario,
                          accent: const Color(0xFF38BDF8),
                          onTap: () {
                            OsmiumHaptics.selection();
                            setState(() => _manualScenario = null);
                            widget.onSettingsChanged(
                              widget.settings.copyWith(
                                autoSwitchScenario: true,
                                manualScenarioId: '',
                              ),
                            );
                          },
                        ),
                        const SizedBox(width: 5),
                        for (final sc in SessionScenario.values) ...[
                          _ScenarioChip(
                            label: sc.shortLabel,
                            icon: sc.icon,
                            selected:
                                (_manualScenario == sc) ||
                                (_manualScenario == null &&
                                    activeScenario == sc),
                            accent: sc.accent,
                            onTap: () {
                              OsmiumHaptics.selection();
                              setState(() => _manualScenario = sc);
                              widget.onSettingsChanged(
                                widget.settings.copyWith(
                                  manualScenarioId: sc.name,
                                ),
                              );
                            },
                          ),
                          const SizedBox(width: 5),
                        ],
                      ],
                    ),
                  ),
                  const SizedBox(height: 8),

                  // Responsive Action Grid (3-col phone / 4-col tablet) OR Customization Drawer
                  if (!_customizing) ...[
                    GridView.builder(
                      shrinkWrap: true,
                      physics: const NeverScrollableScrollPhysics(),
                      itemCount: actionIds.length,
                      gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                        crossAxisCount: large ? 4 : 3,
                        mainAxisSpacing: large ? 8 : 6,
                        crossAxisSpacing: large ? 8 : 6,
                        childAspectRatio: large ? 1.38 : 1.52,
                      ),
                      itemBuilder: (context, idx) {
                        final def = SessionActionCatalog.byId[actionIds[idx]];
                        if (def == null) return const SizedBox.shrink();
                        final active = _isActionHighlighted(def.id);
                        return Material(
                          color: Colors.transparent,
                          child: InkWell(
                            borderRadius: BorderRadius.circular(large ? 12 : 10),
                            onTap: () => _executeAction(def.id),
                            child: Container(
                              decoration: BoxDecoration(
                                color: active
                                    ? activeScenario.accent.withValues(
                                        alpha: 0.26,
                                      )
                                    : Colors.white.withValues(alpha: 0.08),
                                borderRadius: BorderRadius.circular(
                                  large ? 12 : 10,
                                ),
                                border: Border.all(
                                  color: active
                                      ? activeScenario.accent.withValues(
                                          alpha: 0.72,
                                        )
                                      : Colors.white.withValues(alpha: 0.11),
                                  width: 0.85,
                                ),
                              ),
                              child: Column(
                                mainAxisAlignment: MainAxisAlignment.center,
                                children: [
                                  Icon(
                                    _iconForAction(def),
                                    size: large ? 22 : 17,
                                    color: active
                                        ? activeScenario.accent
                                        : Colors.white,
                                  ),
                                  SizedBox(height: large ? 4 : 2),
                                  Text(
                                    _labelForAction(def),
                                    style: TextStyle(
                                      fontSize: large ? 12.5 : 10.5,
                                      fontWeight: active
                                          ? FontWeight.w700
                                          : FontWeight.w500,
                                      color: active
                                          ? Colors.white
                                          : Colors.white.withValues(alpha: 0.88),
                                    ),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                ],
                              ),
                            ),
                          ),
                        );
                      },
                    ),
                  ] else ...[
                    // Inline customization: Opacity, Layout, App Binding, Scenario Buttons
                    _buildCustomizationBody(
                      activeScenario: activeScenario,
                      actionIds: actionIds,
                      appCtx: appCtx,
                      isBoundHere: isBoundHere,
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildCustomizationBody({
    required SessionScenario activeScenario,
    required List<String> actionIds,
    required HostAppContext appCtx,
    required bool isBoundHere,
  }) {
    final s = widget.settings;
    final opacityPct = (s.floatingBubbleOpacity * 100).round();
    final styleLabels = const [
      (ToolbarLayoutStyle.floatingBubble, '悬浮球'),
      (ToolbarLayoutStyle.floatingPill, '悬浮胶囊'),
      (ToolbarLayoutStyle.edgeRail, '经典栏'),
    ];

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        // Opacity slider
        Row(
          children: [
            const Text(
              '透明度',
              style: TextStyle(fontSize: 11.5, color: Colors.white70),
            ),
            const Spacer(),
            Text(
              '$opacityPct%',
              style: OsmiumTheme.monoStyle(
                fontSize: 11.5,
                fontWeight: FontWeight.w600,
                color: Colors.white,
              ),
            ),
          ],
        ),
        SliderTheme(
          data: SliderTheme.of(context).copyWith(
            trackHeight: 3,
            thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 7),
            overlayShape: const RoundSliderOverlayShape(overlayRadius: 14),
            activeTrackColor: activeScenario.accent,
            thumbColor: Colors.white,
            inactiveTrackColor: Colors.white24,
          ),
          child: Slider(
            value: s.floatingBubbleOpacity.clamp(0.25, 1.0),
            min: 0.25,
            max: 1.0,
            onChanged: (v) => widget.onSettingsChanged(
              s.copyWith(floatingBubbleOpacity: v),
            ),
          ),
        ),

        // Layout switcher
        const Text(
          '布局样式',
          style: TextStyle(fontSize: 11.5, color: Colors.white70),
        ),
        const SizedBox(height: 6),
        Row(
          children: [
            for (final (style, label) in styleLabels) ...[
              Expanded(
                child: GestureDetector(
                  onTap: () {
                    OsmiumHaptics.selection();
                    widget.onSettingsChanged(
                      s.copyWith(toolbarLayoutStyle: style),
                    );
                    if (style == ToolbarLayoutStyle.edgeRail) {
                      setState(() {
                        _expanded = false;
                        _customizing = false;
                      });
                    }
                  },
                  child: Container(
                    padding: const EdgeInsets.symmetric(vertical: 6),
                    decoration: BoxDecoration(
                      color: s.toolbarLayoutStyle == style
                          ? activeScenario.accent.withValues(alpha: 0.28)
                          : Colors.white.withValues(alpha: 0.08),
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(
                        color: s.toolbarLayoutStyle == style
                            ? activeScenario.accent
                            : Colors.white12,
                      ),
                    ),
                    alignment: Alignment.center,
                    child: Text(
                      label,
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: s.toolbarLayoutStyle == style
                            ? FontWeight.w700
                            : FontWeight.w500,
                        color: Colors.white,
                      ),
                    ),
                  ),
                ),
              ),
              if (style != ToolbarLayoutStyle.edgeRail)
                const SizedBox(width: 6),
            ],
          ],
        ),
        const SizedBox(height: 10),

        // Auto switch & Per-App Binding
        Row(
          children: [
            Expanded(
              child: GestureDetector(
                onTap: () => widget.onSettingsChanged(
                  s.copyWith(autoSwitchScenario: !s.autoSwitchScenario),
                ),
                child: Row(
                  children: [
                    Icon(
                      s.autoSwitchScenario
                          ? Icons.check_box_rounded
                          : Icons.check_box_outline_blank_rounded,
                      size: 16,
                      color: activeScenario.accent,
                    ),
                    const SizedBox(width: 5),
                    const Text(
                      '随远端前台程序自动切换场景',
                      style: TextStyle(fontSize: 11, color: Colors.white),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
        if (appCtx.exe.isNotEmpty) ...[
          const SizedBox(height: 7),
          GestureDetector(
            onTap: () => _toggleBindAppToScenario(appCtx.exe, activeScenario),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              decoration: BoxDecoration(
                color: isBoundHere
                    ? activeScenario.accent.withValues(alpha: 0.25)
                    : Colors.white.withValues(alpha: 0.08),
                borderRadius: BorderRadius.circular(9),
                border: Border.all(
                  color: isBoundHere ? activeScenario.accent : Colors.white12,
                ),
              ),
              child: Row(
                children: [
                  Icon(
                    isBoundHere ? Icons.link_rounded : Icons.add_link_rounded,
                    size: 14,
                    color: activeScenario.accent,
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      isBoundHere
                          ? '已将 ${appCtx.displayName} 绑定到「${activeScenario.shortLabel}」（点击取消）'
                          : '将当前程序 ${appCtx.displayName} 绑定到「${activeScenario.shortLabel}」',
                      style: const TextStyle(fontSize: 10.5, color: Colors.white),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
        const SizedBox(height: 10),

        // Customize active scenario buttons
        Row(
          children: [
            Text(
              '「${activeScenario.fullLabel}」按钮配置 (${actionIds.length})',
              style: const TextStyle(
                fontSize: 11.5,
                fontWeight: FontWeight.w600,
                color: Colors.white,
              ),
            ),
            const Spacer(),
            GestureDetector(
              onTap: () => _resetScenarioActions(activeScenario),
              child: Text(
                '恢复默认',
                style: TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w600,
                  color: activeScenario.accent,
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 6),
        Wrap(
          spacing: 5,
          runSpacing: 5,
          children: [
            for (final def in SessionActionCatalog.all)
              GestureDetector(
                onTap: () => _toggleActionInScenario(activeScenario, def.id),
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 4,
                  ),
                  decoration: BoxDecoration(
                    color: actionIds.contains(def.id)
                        ? activeScenario.accent.withValues(alpha: 0.28)
                        : Colors.white.withValues(alpha: 0.06),
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(
                      color: actionIds.contains(def.id)
                          ? activeScenario.accent
                          : Colors.white12,
                      width: 0.85,
                    ),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        def.icon,
                        size: 12,
                        color: actionIds.contains(def.id)
                            ? activeScenario.accent
                            : Colors.white60,
                      ),
                      const SizedBox(width: 4),
                      Text(
                        def.label,
                        style: TextStyle(
                          fontSize: 10.5,
                          color: actionIds.contains(def.id)
                              ? Colors.white
                              : Colors.white60,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
          ],
        ),
      ],
    );
  }
}

class _SmallHeaderIconBtn extends StatelessWidget {
  const _SmallHeaderIconBtn({
    required this.icon,
    required this.active,
    required this.accent,
    required this.tooltip,
    required this.onTap,
  });

  final IconData icon;
  final bool active;
  final Color accent;
  final String tooltip;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final ui = DeviceLayoutResolver.of(context).ui;
    return Tooltip(
      message: tooltip,
      child: GestureDetector(
        onTap: onTap,
        child: Container(
          width: ui.floatingHeaderBtnSize,
          height: ui.floatingHeaderBtnSize,
          decoration: BoxDecoration(
            color: active
                ? accent.withValues(alpha: 0.30)
                : Colors.white.withValues(alpha: 0.10),
            borderRadius: BorderRadius.circular(ui.isLargeUi ? 10 : 8),
          ),
          child: Icon(
            icon,
            size: ui.isLargeUi ? 20 : 16,
            color: active ? accent : Colors.white,
          ),
        ),
      ),
    );
  }
}

class _ScenarioChip extends StatelessWidget {
  const _ScenarioChip({
    required this.label,
    required this.icon,
    required this.selected,
    required this.accent,
    required this.onTap,
  });

  final String label;
  final IconData icon;
  final bool selected;
  final Color accent;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final large = DeviceLayoutResolver.of(context).ui.isLargeUi;
    return GestureDetector(
      onTap: onTap,
      child: Container(
        padding: EdgeInsets.symmetric(
          horizontal: large ? 13 : 9,
          vertical: large ? 7 : 5,
        ),
        decoration: BoxDecoration(
          color: selected
              ? accent.withValues(alpha: 0.28)
              : Colors.white.withValues(alpha: 0.08),
          borderRadius: BorderRadius.circular(14),
          border: Border.all(
            color: selected ? accent : Colors.white12,
            width: 0.9,
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              icon,
              size: large ? 16 : 13,
              color: selected ? accent : Colors.white70,
            ),
            const SizedBox(width: 5),
            Text(
              label,
              style: TextStyle(
                fontSize: large ? 13 : 11,
                fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                color: selected ? Colors.white : Colors.white70,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _BubbleLayoutDelegate extends SingleChildLayoutDelegate {
  const _BubbleLayoutDelegate(this.alignment, this.covered);

  final Alignment alignment;
  final double covered;

  @override
  BoxConstraints getConstraintsForChild(BoxConstraints constraints) =>
      constraints.loosen();

  @override
  Offset getPositionForChild(Size size, Size childSize) {
    final freeW = math.max(0.0, size.width - childSize.width);
    final freeH = math.max(0.0, size.height - childSize.height);
    final top = math.min((alignment.y + 1) / 2 * freeH, freeH - covered);
    return Offset((alignment.x + 1) / 2 * freeW, math.max(0.0, top));
  }

  @override
  bool shouldRelayout(_BubbleLayoutDelegate oldDelegate) =>
      oldDelegate.alignment != alignment || oldDelegate.covered != covered;
}
