import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../../core/models/osmium_settings.dart';
import '../../../core/models/session_scenarios.dart';
import '../../../core/theme/osmium_motion.dart';
import '../../../core/theme/osmium_theme.dart';
import '../../../services/session/remote_session_controller.dart';

/// UU-Remote-inspired multi-touch floating virtual gaming controls layer
/// (`direction_swipehold` WASD joystick + translucent `single_key` / mouse
/// buttons supporting `pressCanDrag` camera aim and `pressAndLock` toggles).
///
/// Empty areas do not participate in hit-testing so camera drag / screen touch
/// passes directly through to [TouchControlLayer].
class GameOverlayLayer extends StatefulWidget {
  const GameOverlayLayer({
    super.key,
    required this.visible,
    required this.editing,
    required this.controller,
    required this.settings,
    required this.onSettingsChanged,
    required this.onEditingChanged,
  });

  final bool visible;
  final bool editing;
  final RemoteSessionController controller;
  final OsmiumSettings settings;
  final ValueChanged<OsmiumSettings> onSettingsChanged;
  final ValueChanged<bool> onEditingChanged;

  @override
  State<GameOverlayLayer> createState() => _GameOverlayLayerState();
}

class _GameOverlayLayerState extends State<GameOverlayLayer> {
  static const Color _gameAccent = Color(0xFFF43F5E);
  static const Color _lockAmber = Color(0xFFF59E0B);

  /// Active WASD joystick state keyed by item id.
  final Map<String, _JoystickRuntime> _joysticks = {};

  /// Active momentary button pointers keyed by item id -> pointer id -> last pos.
  final Map<String, Map<int, Offset>> _pressedButtons = {};

  /// Currently locked buttons (pressAndLock == true).
  final Set<String> _lockedButtons = {};

  /// Selected item id while in edit mode.
  String? _selectedEditId;

  @override
  void didUpdateWidget(covariant GameOverlayLayer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if ((!widget.visible && oldWidget.visible) ||
        (widget.editing && !oldWidget.editing)) {
      _releaseAllInputs();
    }
    if (!widget.editing && _selectedEditId != null) {
      _selectedEditId = null;
    }
  }

  @override
  void dispose() {
    _releaseAllInputs();
    super.dispose();
  }

  void _releaseAllInputs() {
    final items = widget.settings.effectiveGameKeys;
    final byId = {for (final item in items) item.id: item};

    for (final js in _joysticks.values) {
      for (final dir in js.heldDirs) {
        final spec = resolveNamedWinKey(dir);
        if (spec != null) widget.controller.sendKey(spec, false);
      }
      js.heldDirs.clear();
      js.pointerId = null;
      js.knobOffset = Offset.zero;
    }
    _joysticks.clear();

    for (final id in _pressedButtons.keys.toList()) {
      final item = byId[id];
      if (item != null && !_lockedButtons.contains(id)) {
        _sendItemInput(item, false);
      }
    }
    _pressedButtons.clear();

    for (final id in _lockedButtons.toList()) {
      final item = byId[id];
      if (item != null) {
        _sendItemInput(item, false);
      }
    }
    _lockedButtons.clear();
  }

  void _sendItemInput(GameKeyItem item, bool isDown) {
    if (item.type == GameKeyType.mouseButton) {
      final btn = item.keyId == 'MOUSE_RIGHT' ? 3 : 1;
      widget.controller.sendMouseButton(btn, isDown);
    } else if (item.type == GameKeyType.keyButton) {
      final spec = resolveNamedWinKey(item.keyId);
      if (spec != null) {
        widget.controller.sendKey(spec, isDown);
      }
    }
  }

  // ---------------------------------------------------------------------------
  // WASD 8-way swipe-hold joystick handling
  // ---------------------------------------------------------------------------

  void _onJoystickDown(GameKeyItem item, PointerDownEvent e) {
    final rt = _joysticks.putIfAbsent(item.id, () => _JoystickRuntime());
    if (rt.pointerId != null && rt.pointerId != e.pointer) return;
    rt.pointerId = e.pointer;
    _updateJoystickVector(item, rt, e.localPosition);
  }

  void _onJoystickMove(GameKeyItem item, PointerMoveEvent e) {
    final rt = _joysticks[item.id];
    if (rt == null || rt.pointerId != e.pointer) return;
    _updateJoystickVector(item, rt, e.localPosition);
  }

  void _onJoystickUp(GameKeyItem item, int pointer) {
    final rt = _joysticks[item.id];
    if (rt == null || rt.pointerId != pointer) return;
    for (final dir in rt.heldDirs) {
      final spec = resolveNamedWinKey(dir);
      if (spec != null) widget.controller.sendKey(spec, false);
    }
    setState(() {
      rt.heldDirs.clear();
      rt.pointerId = null;
      rt.knobOffset = Offset.zero;
    });
  }

  void _updateJoystickVector(
    GameKeyItem item,
    _JoystickRuntime rt,
    Offset localPos,
  ) {
    final radius = item.size / 2;
    final delta = localPos - Offset(radius, radius);
    final dist = delta.distance;
    final maxTravel = radius * 0.68;
    final clamped = dist > maxTravel && dist > 0
        ? delta * (maxTravel / dist)
        : delta;

    final deadzone = radius * 0.18;
    final nextDirs = <String>{};
    if (dist > deadzone) {
      final nx = delta.dx / dist;
      final ny = delta.dy / dist;
      // 8-way zones matching UU Remote's direction_swipehold (cos(67.5°) ≈ 0.382)
      if (ny < -0.38) nextDirs.add('W');
      if (ny > 0.38) nextDirs.add('S');
      if (nx < -0.38) nextDirs.add('A');
      if (nx > 0.38) nextDirs.add('D');
    }

    for (final dir in const ['W', 'A', 'S', 'D']) {
      final wasHeld = rt.heldDirs.contains(dir);
      final nowHeld = nextDirs.contains(dir);
      if (wasHeld != nowHeld) {
        final spec = resolveNamedWinKey(dir);
        if (spec != null) {
          widget.controller.sendKey(spec, nowHeld);
        }
      }
    }

    setState(() {
      rt.heldDirs
        ..clear()
        ..addAll(nextDirs);
      rt.knobOffset = clamped;
    });
  }

  // ---------------------------------------------------------------------------
  // Virtual button handling (momentary + pressCanDrag aim + pressAndLock)
  // ---------------------------------------------------------------------------

  void _onButtonDown(GameKeyItem item, PointerDownEvent e) {
    if (widget.settings.enableHaptics) {
      OsmiumHaptics.selection();
    }
    final map = _pressedButtons.putIfAbsent(item.id, () => <int, Offset>{});
    final wasEmpty = map.isEmpty;
    map[e.pointer] = e.position;

    if (item.pressAndLock) {
      if (wasEmpty) {
        final willLock = !_lockedButtons.contains(item.id);
        setState(() {
          if (willLock) {
            _lockedButtons.add(item.id);
          } else {
            _lockedButtons.remove(item.id);
          }
        });
        _sendItemInput(item, willLock);
      }
    } else if (wasEmpty) {
      setState(() {});
      _sendItemInput(item, true);
    }
  }

  void _onButtonMove(GameKeyItem item, PointerMoveEvent e) {
    final map = _pressedButtons[item.id];
    if (map == null || !map.containsKey(e.pointer)) return;
    final prev = map[e.pointer]!;
    map[e.pointer] = e.position;
    if (item.pressCanDrag) {
      final delta = e.position - prev;
      if (delta.dx != 0 || delta.dy != 0) {
        final dist = delta.distance;
        final accel = dist < 4.0
            ? 1.0
            : (1.0 + ((dist - 4.0) * 0.032)).clamp(1.0, 2.0);
        final gain = widget.settings.cursorSensitivity.clamp(0.4, 3.0) * 1.85 * accel;
        widget.controller.sendRelativeMouse(delta.dx * gain, delta.dy * gain);
      }
    }
  }

  void _onButtonUp(GameKeyItem item, int pointer) {
    final map = _pressedButtons[item.id];
    if (map == null) return;
    map.remove(pointer);
    if (map.isEmpty) {
      _pressedButtons.remove(item.id);
      if (!item.pressAndLock) {
        _sendItemInput(item, false);
      }
      setState(() {});
    }
  }

  // ---------------------------------------------------------------------------
  // Layout editing helpers
  // ---------------------------------------------------------------------------

  void _updateItems(List<GameKeyItem> next) {
    widget.onSettingsChanged(
      widget.settings.copyWith(gameKeyItems: List<GameKeyItem>.unmodifiable(next)),
    );
  }

  void _updateItem(String id, GameKeyItem Function(GameKeyItem cur) transform) {
    final cur = List<GameKeyItem>.from(widget.settings.effectiveGameKeys);
    final idx = cur.indexWhere((e) => e.id == id);
    if (idx < 0) return;
    cur[idx] = transform(cur[idx]);
    _updateItems(cur);
  }

  void _deleteItem(String id) {
    final cur = List<GameKeyItem>.from(widget.settings.effectiveGameKeys)
      ..removeWhere((e) => e.id == id);
    if (_selectedEditId == id) _selectedEditId = null;
    _updateItems(cur);
  }

  void _applyPreset(String presetId) {
    _releaseAllInputs();
    setState(() => _selectedEditId = null);
    widget.onSettingsChanged(
      widget.settings.copyWith(
        gameOverlayPresetId: presetId,
        resetGameKeyItems: true,
      ),
    );
  }

  Future<void> _openAddKeyDialog() async {
    final added = await showDialog<GameKeyItem>(
      context: context,
      barrierColor: Colors.black54,
      builder: (_) => const _AddGameKeyDialog(),
    );
    if (!mounted || added == null) return;
    final cur = List<GameKeyItem>.from(widget.settings.effectiveGameKeys)
      ..add(added);
    setState(() => _selectedEditId = added.id);
    _updateItems(cur);
  }

  @override
  Widget build(BuildContext context) {
    if (!widget.visible) return const SizedBox.shrink();

    final items = widget.settings.effectiveGameKeys;
    final opacity = widget.settings.gameOverlayOpacity.clamp(0.15, 1.0);
    final pad = MediaQuery.paddingOf(context);

    return LayoutBuilder(
      builder: (context, constraints) {
        final w = constraints.maxWidth;
        final h = constraints.maxHeight;
        final selectedItem = _selectedEditId == null
            ? null
            : items.where((e) => e.id == _selectedEditId).firstOrNull;

        return Stack(
          fit: StackFit.expand,
          children: [
            // Subtle dim scrim ONLY while editing so layout controls stand out
            if (widget.editing)
              Positioned.fill(
                child: GestureDetector(
                  behavior: HitTestBehavior.translucent,
                  onTap: () => setState(() => _selectedEditId = null),
                  child: Container(color: Colors.black.withValues(alpha: 0.24)),
                ),
              ),

            // Render every virtual game key / joystick at its percentage coords
            for (final item in items)
              _buildPositionedItem(
                item: item,
                areaW: w,
                areaH: h,
                opacity: widget.editing ? math.max(opacity, 0.78) : opacity,
              ),

            // Floating edit mode top toolbar
            if (widget.editing)
              Positioned(
                top: pad.top + 8,
                left: pad.left + 12,
                right: pad.right + 12,
                child: Center(
                  child: _buildEditTopBar(opacity),
                ),
              ),

            // Selected button inspector pill at bottom when editing
            if (widget.editing && selectedItem != null)
              Positioned(
                bottom: pad.bottom + 12,
                left: pad.left + 12,
                right: pad.right + 12,
                child: Center(
                  child: _buildSelectedInspector(selectedItem),
                ),
              ),
          ],
        );
      },
    );
  }

  Widget _buildPositionedItem({
    required GameKeyItem item,
    required double areaW,
    required double areaH,
    required double opacity,
  }) {
    final size = item.size;
    final cx = (item.relX * areaW).clamp(size / 2 + 4, math.max(size / 2 + 4, areaW - size / 2 - 4));
    final cy = (item.relY * areaH).clamp(size / 2 + 4, math.max(size / 2 + 4, areaH - size / 2 - 4));
    final isSelected = widget.editing && _selectedEditId == item.id;

    Widget visual;
    if (item.type == GameKeyType.wasdJoystick) {
      visual = _buildJoystickVisual(item, isSelected: isSelected);
    } else {
      final isPressed = _pressedButtons.containsKey(item.id);
      final isLocked = _lockedButtons.contains(item.id);
      visual = _buildButtonVisual(
        item,
        pressed: isPressed,
        locked: isLocked,
        selected: isSelected,
      );
    }

    Widget interactive;
    if (widget.editing) {
      interactive = GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () => setState(() => _selectedEditId = item.id),
        onPanStart: (_) => setState(() => _selectedEditId = item.id),
        onPanUpdate: (d) {
          final nx = ((cx + d.delta.dx) / areaW).clamp(0.04, 0.96);
          final ny = ((cy + d.delta.dy) / areaH).clamp(0.06, 0.94);
          _updateItem(item.id, (cur) => cur.copyWith(relX: nx, relY: ny));
        },
        child: visual,
      );
    } else if (item.type == GameKeyType.wasdJoystick) {
      interactive = Listener(
        behavior: HitTestBehavior.opaque,
        onPointerDown: (e) => _onJoystickDown(item, e),
        onPointerMove: (e) => _onJoystickMove(item, e),
        onPointerUp: (e) => _onJoystickUp(item, e.pointer),
        onPointerCancel: (e) => _onJoystickUp(item, e.pointer),
        child: visual,
      );
    } else {
      interactive = Listener(
        behavior: HitTestBehavior.opaque,
        onPointerDown: (e) => _onButtonDown(item, e),
        onPointerMove: (e) => _onButtonMove(item, e),
        onPointerUp: (e) => _onButtonUp(item, e.pointer),
        onPointerCancel: (e) => _onButtonUp(item, e.pointer),
        child: visual,
      );
    }

    return Positioned(
      left: cx - size / 2,
      top: cy - size / 2,
      width: size,
      height: size,
      child: Opacity(opacity: opacity, child: interactive),
    );
  }

  Widget _buildJoystickVisual(GameKeyItem item, {required bool isSelected}) {
    final rt = _joysticks[item.id];
    final held = rt?.heldDirs ?? const <String>{};
    final knob = rt?.knobOffset ?? Offset.zero;
    final active = held.isNotEmpty;
    final knobSize = item.size * 0.38;

    Widget dirText(String ch, Alignment align) {
      final lit = held.contains(ch);
      return Align(
        alignment: align,
        child: Padding(
          padding: const EdgeInsets.all(8),
          child: Text(
            ch,
            style: TextStyle(
              fontSize: 11,
              fontWeight: FontWeight.w800,
              color: lit ? _gameAccent : Colors.white.withValues(alpha: 0.65),
            ),
          ),
        ),
      );
    }

    return Container(
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        color: const Color(0x8810141F),
        border: Border.all(
          color: isSelected
              ? _lockAmber
              : active
              ? _gameAccent.withValues(alpha: 0.9)
              : Colors.white.withValues(alpha: 0.35),
          width: isSelected ? 2.2 : 1.5,
        ),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.32),
            blurRadius: 10,
          ),
        ],
      ),
      child: Stack(
        alignment: Alignment.center,
        children: [
          dirText('W', Alignment.topCenter),
          dirText('S', Alignment.bottomCenter),
          dirText('A', Alignment.centerLeft),
          dirText('D', Alignment.centerRight),
          Transform.translate(
            offset: knob,
            child: Container(
              width: knobSize,
              height: knobSize,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: active
                    ? _gameAccent.withValues(alpha: 0.85)
                    : Colors.white.withValues(alpha: 0.24),
                border: Border.all(
                  color: Colors.white.withValues(alpha: active ? 0.9 : 0.45),
                  width: 1.4,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildButtonVisual(
    GameKeyItem item, {
    required bool pressed,
    required bool locked,
    required bool selected,
  }) {
    final isMouse = item.type == GameKeyType.mouseButton;
    final active = pressed || locked;
    final borderColor = selected
        ? _lockAmber
        : locked
        ? _lockAmber
        : pressed
        ? _gameAccent
        : isMouse
        ? _gameAccent.withValues(alpha: 0.65)
        : Colors.white.withValues(alpha: 0.38);

    final fillColor = locked
        ? _lockAmber.withValues(alpha: 0.35)
        : pressed
        ? _gameAccent.withValues(alpha: 0.48)
        : isMouse
        ? const Color(0x9A1E1522)
        : const Color(0x8810141F);

    return Container(
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        color: fillColor,
        border: Border.all(color: borderColor, width: selected ? 2.2 : 1.4),
        boxShadow: [
          BoxShadow(
            color: active
                ? borderColor.withValues(alpha: 0.35)
                : Colors.black.withValues(alpha: 0.32),
            blurRadius: active ? 12 : 6,
          ),
        ],
      ),
      child: Stack(
        alignment: Alignment.center,
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 4),
            child: FittedBox(
              fit: BoxFit.scaleDown,
              child: Text(
                item.label,
                style: TextStyle(
                  fontSize: item.size >= 58 ? 13 : 11.5,
                  fontWeight: FontWeight.w700,
                  color: Colors.white,
                ),
              ),
            ),
          ),
          if (item.pressCanDrag)
            Positioned(
              bottom: 4,
              child: Icon(
                Icons.open_with_rounded,
                size: 10,
                color: Colors.white.withValues(alpha: 0.55),
              ),
            )
          else if (item.pressAndLock)
            Positioned(
              bottom: 4,
              child: Icon(
                locked ? Icons.lock_rounded : Icons.lock_open_rounded,
                size: 10,
                color: locked
                    ? _lockAmber
                    : Colors.white.withValues(alpha: 0.52),
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildEditTopBar(double opacity) {
    final s = widget.settings;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: const Color(0xEB10141F),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(
          color: _gameAccent.withValues(alpha: 0.55),
          width: 1,
        ),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.45),
            blurRadius: 16,
          ),
        ],
      ),
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.sports_esports_rounded, size: 15, color: _gameAccent),
            const SizedBox(width: 6),
            for (final (id, name) in GameKeyPresets.allMeta) ...[
              GestureDetector(
                onTap: () => _applyPreset(id),
                child: Container(
                  margin: const EdgeInsets.only(right: 5),
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                  decoration: BoxDecoration(
                    color: s.gameOverlayPresetId == id && s.gameKeyItems == null
                        ? _gameAccent.withValues(alpha: 0.3)
                        : Colors.white.withValues(alpha: 0.08),
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(
                      color: s.gameOverlayPresetId == id && s.gameKeyItems == null
                          ? _gameAccent
                          : Colors.white12,
                    ),
                  ),
                  child: Text(
                    name,
                    style: const TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                      color: Colors.white,
                    ),
                  ),
                ),
              ),
            ],
            const SizedBox(width: 4),
            GestureDetector(
              onTap: _openAddKeyDialog,
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                decoration: BoxDecoration(
                  color: OsmiumColors.accentOnGlass.withValues(alpha: 0.24),
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: OsmiumColors.accentOnGlass),
                ),
                child: const Text(
                  '+ 加键',
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w700,
                    color: Colors.white,
                  ),
                ),
              ),
            ),
            const SizedBox(width: 8),
            const Text('透明', style: TextStyle(fontSize: 10.5, color: Colors.white70)),
            SizedBox(
              width: 84,
              child: SliderTheme(
                data: SliderTheme.of(context).copyWith(
                  trackHeight: 2.5,
                  thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 6),
                  overlayShape: const RoundSliderOverlayShape(overlayRadius: 11),
                  activeTrackColor: _gameAccent,
                  inactiveTrackColor: Colors.white24,
                  thumbColor: Colors.white,
                ),
                child: Slider(
                  value: opacity,
                  min: 0.15,
                  max: 1.0,
                  onChanged: (v) => widget.onSettingsChanged(
                    s.copyWith(gameOverlayOpacity: v),
                  ),
                ),
              ),
            ),
            const SizedBox(width: 4),
            GestureDetector(
              onTap: () => widget.onEditingChanged(false),
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                decoration: BoxDecoration(
                  color: _gameAccent,
                  borderRadius: BorderRadius.circular(8),
                ),
                child: const Text(
                  '完成',
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w700,
                    color: Colors.white,
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildSelectedInspector(GameKeyItem item) {
    final isJoystick = item.type == GameKeyType.wasdJoystick;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: const Color(0xEB10141F),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: _lockAmber.withValues(alpha: 0.65), width: 1),
      ),
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              '已选: ${item.label}',
              style: const TextStyle(
                fontSize: 11.5,
                fontWeight: FontWeight.w700,
                color: _lockAmber,
              ),
            ),
            const SizedBox(width: 10),
            _InspectorChip(
              label: '缩小',
              onTap: () => _updateItem(
                item.id,
                (c) => c.copyWith(size: (c.size - 8).clamp(36, 180)),
              ),
            ),
            const SizedBox(width: 5),
            _InspectorChip(
              label: '放大',
              onTap: () => _updateItem(
                item.id,
                (c) => c.copyWith(size: (c.size + 8).clamp(36, 180)),
              ),
            ),
            if (!isJoystick) ...[
              const SizedBox(width: 5),
              _InspectorChip(
                label: '拖视',
                active: item.pressCanDrag,
                onTap: () => _updateItem(
                  item.id,
                  (c) => c.copyWith(pressCanDrag: !c.pressCanDrag),
                ),
              ),
              const SizedBox(width: 5),
              _InspectorChip(
                label: '锁定',
                active: item.pressAndLock,
                onTap: () => _updateItem(
                  item.id,
                  (c) => c.copyWith(pressAndLock: !c.pressAndLock),
                ),
              ),
            ],
            const SizedBox(width: 8),
            GestureDetector(
              onTap: () => _deleteItem(item.id),
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                decoration: BoxDecoration(
                  color: const Color(0x38EF4444),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: const Text(
                  '删除',
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w700,
                    color: Color(0xFFF87171),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _JoystickRuntime {
  int? pointerId;
  Offset knobOffset = Offset.zero;
  final Set<String> heldDirs = {};
}

class _InspectorChip extends StatelessWidget {
  const _InspectorChip({
    required this.label,
    required this.onTap,
    this.active = false,
  });

  final String label;
  final VoidCallback onTap;
  final bool active;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        decoration: BoxDecoration(
          color: active
              ? const Color(0x44F43F5E)
              : Colors.white.withValues(alpha: 0.09),
          borderRadius: BorderRadius.circular(8),
          border: Border.all(
            color: active ? const Color(0xFFF43F5E) : Colors.white12,
          ),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontSize: 11,
            fontWeight: FontWeight.w600,
            color: active ? Colors.white : Colors.white70,
          ),
        ),
      ),
    );
  }
}

class _AddGameKeyDialog extends StatefulWidget {
  const _AddGameKeyDialog();

  @override
  State<_AddGameKeyDialog> createState() => _AddGameKeyDialogState();
}

class _AddGameKeyDialogState extends State<_AddGameKeyDialog> {
  static const List<(String keyId, String label, GameKeyType type)> _choices = [
    ('WASD', 'WASD 摇杆', GameKeyType.wasdJoystick),
    ('MOUSE_LEFT', '左键', GameKeyType.mouseButton),
    ('MOUSE_RIGHT', '右键', GameKeyType.mouseButton),
    ('Space', 'Space', GameKeyType.keyButton),
    ('Shift', 'Shift', GameKeyType.keyButton),
    ('Ctrl', 'Ctrl', GameKeyType.keyButton),
    ('Alt', 'Alt', GameKeyType.keyButton),
    ('Tab', 'Tab', GameKeyType.keyButton),
    ('Esc', 'Esc', GameKeyType.keyButton),
    ('Enter', 'Enter', GameKeyType.keyButton),
    ('Q', 'Q', GameKeyType.keyButton),
    ('E', 'E', GameKeyType.keyButton),
    ('R', 'R', GameKeyType.keyButton),
    ('F', 'F', GameKeyType.keyButton),
    ('G', 'G', GameKeyType.keyButton),
    ('T', 'T', GameKeyType.keyButton),
    ('C', 'C', GameKeyType.keyButton),
    ('V', 'V', GameKeyType.keyButton),
    ('X', 'X', GameKeyType.keyButton),
    ('Z', 'Z', GameKeyType.keyButton),
    ('B', 'B', GameKeyType.keyButton),
    ('M', 'M', GameKeyType.keyButton),
    ('I', 'I', GameKeyType.keyButton),
    ('1', '1', GameKeyType.keyButton),
    ('2', '2', GameKeyType.keyButton),
    ('3', '3', GameKeyType.keyButton),
    ('4', '4', GameKeyType.keyButton),
    ('5', '5', GameKeyType.keyButton),
    ('6', '6', GameKeyType.keyButton),
    ('F1', 'F1', GameKeyType.keyButton),
    ('F2', 'F2', GameKeyType.keyButton),
    ('F3', 'F3', GameKeyType.keyButton),
    ('F4', 'F4', GameKeyType.keyButton),
    ('F5', 'F5', GameKeyType.keyButton),
  ];

  int _selectedIdx = 3; // Space
  bool _canDrag = false;
  bool _canLock = false;
  final TextEditingController _nameCtrl = TextEditingController();

  @override
  void dispose() {
    _nameCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final chosen = _choices[_selectedIdx];
    final isJoystick = chosen.$3 == GameKeyType.wasdJoystick;

    return Dialog(
      backgroundColor: const Color(0xF2121723),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(16),
        side: const BorderSide(color: Color(0x66F43F5E), width: 1),
      ),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 380, maxHeight: 430),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const Row(
                children: [
                  Icon(Icons.add_circle_outline_rounded, size: 17, color: Color(0xFFF43F5E)),
                  SizedBox(width: 6),
                  Text(
                    '添加游戏悬浮按键',
                    style: TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w700,
                      color: Colors.white,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              Flexible(
                child: SingleChildScrollView(
                  child: Wrap(
                    spacing: 5,
                    runSpacing: 5,
                    children: [
                      for (var i = 0; i < _choices.length; i++)
                        GestureDetector(
                          onTap: () => setState(() {
                            _selectedIdx = i;
                            if (_choices[i].$3 == GameKeyType.mouseButton) {
                              _canDrag = true;
                            }
                          }),
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 9,
                              vertical: 5,
                            ),
                            decoration: BoxDecoration(
                              color: _selectedIdx == i
                                  ? const Color(0xFFF43F5E)
                                  : Colors.white.withValues(alpha: 0.08),
                              borderRadius: BorderRadius.circular(7),
                            ),
                            child: Text(
                              _choices[i].$2,
                              style: const TextStyle(
                                fontSize: 11.5,
                                fontWeight: FontWeight.w600,
                                color: Colors.white,
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
              if (!isJoystick) ...[
                const SizedBox(height: 10),
                Row(
                  children: [
                    _InspectorChip(
                      label: '按住可拖动视角',
                      active: _canDrag,
                      onTap: () => setState(() => _canDrag = !_canDrag),
                    ),
                    const SizedBox(width: 6),
                    _InspectorChip(
                      label: '点按锁定/解锁',
                      active: _canLock,
                      onTap: () => setState(() => _canLock = !_canLock),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Container(
                  height: 34,
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  decoration: BoxDecoration(
                    color: Colors.white.withValues(alpha: 0.07),
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: Colors.white12, width: 0.75),
                  ),
                  child: TextField(
                    controller: _nameCtrl,
                    style: const TextStyle(fontSize: 12.5, color: Colors.white),
                    decoration: InputDecoration(
                      border: InputBorder.none,
                      isDense: true,
                      hintText: '显示名称（默认：${chosen.$2}）',
                      hintStyle: const TextStyle(fontSize: 12, color: Colors.white38),
                    ),
                  ),
                ),
              ],
              const SizedBox(height: 10),
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  TextButton(
                    onPressed: () => Navigator.of(context).pop(),
                    child: const Text('取消', style: TextStyle(color: Colors.white60)),
                  ),
                  const SizedBox(width: 6),
                  FilledButton(
                    style: FilledButton.styleFrom(
                      backgroundColor: const Color(0xFFF43F5E),
                      foregroundColor: Colors.white,
                      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
                      minimumSize: Size.zero,
                    ),
                    onPressed: () {
                      final label = _nameCtrl.text.trim().isNotEmpty
                          ? _nameCtrl.text.trim()
                          : (isJoystick ? 'WASD' : chosen.$2);
                      Navigator.of(context).pop(
                        GameKeyItem(
                          id: 'gk_${DateTime.now().microsecondsSinceEpoch}',
                          type: chosen.$3,
                          label: label,
                          keyId: chosen.$1,
                          relX: 0.50,
                          relY: 0.50,
                          size: isJoystick ? 132 : 50,
                          pressCanDrag: isJoystick ? false : _canDrag,
                          pressAndLock: isJoystick ? false : _canLock,
                        ),
                      );
                    },
                    child: const Text('添加', style: TextStyle(fontWeight: FontWeight.w700)),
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
