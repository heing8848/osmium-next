import 'package:flutter/material.dart';

import '../constants/osmium_constants.dart';

/// How remote session shortcut controls are presented on mobile.
enum ToolbarLayoutStyle {
  /// Draggable floating orb that expands into a scenario-aware button panel.
  floatingBubble,

  /// Draggable compact translucent pill showing the active scenario's top actions.
  floatingPill,

  /// Classic docked edge rail (bottom in portrait, right in landscape).
  edgeRail,
}

/// Context-aware shortcut scenarios that automatically adapt to the remote
/// Windows foreground application and text caret state.
enum SessionScenario {
  general('general', '通用', '通用桌面', Icons.apps_rounded, Color(0xFF38BDF8)),
  gaming(
    'gaming',
    '游戏',
    '游戏操控',
    Icons.sports_esports_rounded,
    Color(0xFFF43F5E),
  ),
  typing('typing', '输入', '文字输入', Icons.edit_note_rounded, Color(0xFF4ADE80)),
  coding('coding', '编程', '编程开发', Icons.code_rounded, Color(0xFFA78BFA)),
  browser('browser', '浏览', '网页浏览', Icons.public_rounded, Color(0xFF60A5FA)),
  media(
    'media',
    '影音',
    '影音娱乐',
    Icons.play_circle_outline_rounded,
    Color(0xFFFB923C),
  );

  const SessionScenario(
    this.id,
    this.shortLabel,
    this.fullLabel,
    this.icon,
    this.accent,
  );

  final String id;
  final String shortLabel;
  final String fullLabel;
  final IconData icon;
  final Color accent;

  static SessionScenario fromId(String? raw) {
    final norm = (raw ?? '').trim().toLowerCase();
    for (final s in values) {
      if (s.id == norm) return s;
    }
    return SessionScenario.general;
  }
}

/// Snapshot of the currently active application on the remote Windows host,
/// streamed over AuxTransferChannel (kind 20).
@immutable
class HostAppContext {
  const HostAppContext({
    this.exe = '',
    this.title = '',
    this.category = 'general',
    this.caretActive = false,
  });

  static const empty = HostAppContext();

  final String exe;
  final String title;
  final String category;
  final bool caretActive;

  String get normalizedExe => exe.trim().toLowerCase();

  String get displayName {
    if (exe.isEmpty) return '';
    final lower = exe.toLowerCase();
    return lower.endsWith('.exe') ? exe.substring(0, exe.length - 4) : exe;
  }

  SessionScenario get suggestedScenario => SessionScenario.fromId(category);

  factory HostAppContext.fromJson(Map<String, dynamic> j) => HostAppContext(
    exe: (j['exe'] ?? '').toString().trim(),
    title: (j['title'] ?? '').toString().trim(),
    category: (j['cat'] ?? 'general').toString().trim().toLowerCase(),
    caretActive: j['caret'] == true,
  );

  @override
  bool operator ==(Object other) =>
      other is HostAppContext &&
      other.exe == exe &&
      other.title == title &&
      other.category == category &&
      other.caretActive == caretActive;

  @override
  int get hashCode => Object.hash(exe, title, category, caretActive);
}

/// Resolves a canonical key name (used by both CustomKeyCombo and GameKeyItem)
/// to its Windows virtual key + hardware scan code.
WinKeySpec? resolveNamedWinKey(String rawKey) {
  final k = rawKey.trim();
  if (k.isEmpty) return null;
  final upper = k.toUpperCase();
  final byChar = WinKeys.byLabel[upper];
  if (byChar != null) return byChar;
  return switch (upper) {
    'ESC' || 'ESCAPE' => WinKeys.esc,
    'TAB' => WinKeys.tab,
    'CAPSLOCK' || 'CAPS' => WinKeys.capsLock,
    'SHIFT' || 'LSHIFT' => WinKeys.lShift,
    'RSHIFT' => WinKeys.rShift,
    'CTRL' || 'CONTROL' || 'LCTRL' => WinKeys.lCtrl,
    'RCTRL' => WinKeys.rCtrl,
    'ALT' || 'LALT' => WinKeys.lAlt,
    'RALT' => WinKeys.rAlt,
    'WIN' || 'LWIN' || 'META' => WinKeys.lWin,
    'SPACE' || 'SPACEBAR' => WinKeys.space,
    'ENTER' || 'RETURN' => WinKeys.enter,
    'BACKSPACE' || 'BKSP' => WinKeys.backspace,
    'DEL' || 'DELETE' => WinKeys.delete,
    'INS' || 'INSERT' => WinKeys.insert,
    'HOME' => WinKeys.home,
    'END' => WinKeys.end,
    'PGUP' || 'PAGEUP' => WinKeys.pageUp,
    'PGDN' || 'PAGEDOWN' => WinKeys.pageDown,
    'PRTSC' || 'PRINTSCREEN' => WinKeys.printScreen,
    'UP' || 'ARROWUP' => WinKeys.arrowUp,
    'DOWN' || 'ARROWDOWN' => WinKeys.arrowDown,
    'LEFT' || 'ARROWLEFT' => WinKeys.arrowLeft,
    'RIGHT' || 'ARROWRIGHT' => WinKeys.arrowRight,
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
    _ => null,
  };
}

/// User-saved keyboard shortcut combo shown on the mobile PC keyboard bar.
@immutable
class CustomKeyCombo {
  const CustomKeyCombo({
    required this.id,
    required this.label,
    required this.modifiers,
    required this.keyId,
  });

  final String id;
  final String label;

  /// Subset of ['ctrl', 'shift', 'alt', 'win'].
  final List<String> modifiers;

  /// Canonical key id resolved via [resolveNamedWinKey].
  final String keyId;

  static const List<String> modifierOrder = ['ctrl', 'shift', 'alt', 'win'];

  static String modifierDisplay(String m) => switch (m.toLowerCase()) {
    'ctrl' => 'Ctrl',
    'shift' => 'Shift',
    'alt' => 'Alt',
    'win' => 'Win',
    _ => m,
  };

  static String buildAutoLabel(List<String> modifiers, String keyId) {
    final parts = <String>[
      for (final m in modifierOrder)
        if (modifiers.contains(m)) modifierDisplay(m),
      if (keyId.trim().isNotEmpty) keyId.trim(),
    ];
    return parts.join('+');
  }

  String get displayLabel =>
      label.trim().isNotEmpty ? label.trim() : buildAutoLabel(modifiers, keyId);

  List<WinKeySpec> resolveKeys() {
    final out = <WinKeySpec>[];
    for (final m in modifierOrder) {
      if (!modifiers.contains(m)) continue;
      final spec = resolveNamedWinKey(m);
      if (spec != null) out.add(spec);
    }
    final mainKey = resolveNamedWinKey(keyId);
    if (mainKey != null) out.add(mainKey);
    return out;
  }

  static const List<CustomKeyCombo> defaultCombos = [
    CustomKeyCombo(
      id: 'ctrl_c',
      label: 'Ctrl+C',
      modifiers: ['ctrl'],
      keyId: 'C',
    ),
    CustomKeyCombo(
      id: 'ctrl_v',
      label: 'Ctrl+V',
      modifiers: ['ctrl'],
      keyId: 'V',
    ),
    CustomKeyCombo(
      id: 'ctrl_z',
      label: 'Ctrl+Z',
      modifiers: ['ctrl'],
      keyId: 'Z',
    ),
    CustomKeyCombo(
      id: 'alt_tab',
      label: 'Alt+Tab',
      modifiers: ['alt'],
      keyId: 'Tab',
    ),
  ];

  Map<String, dynamic> toJson() => {
    'id': id,
    'label': label,
    'modifiers': modifiers,
    'keyId': keyId,
  };

  factory CustomKeyCombo.fromJson(Map<String, dynamic> j) {
    final rawMods = j['modifiers'];
    final mods = <String>[];
    if (rawMods is List) {
      for (final m in rawMods) {
        final norm = (m ?? '').toString().trim().toLowerCase();
        if (modifierOrder.contains(norm) && !mods.contains(norm)) {
          mods.add(norm);
        }
      }
    }
    final keyId = (j['keyId'] ?? '').toString().trim();
    final label = (j['label'] ?? '').toString().trim();
    final id = (j['id'] ?? '').toString().trim();
    return CustomKeyCombo(
      id: id.isNotEmpty
          ? id
          : '${mods.join("_")}_${keyId.toLowerCase()}_${label.hashCode}',
      label: label.isNotEmpty ? label : buildAutoLabel(mods, keyId),
      modifiers: List<String>.unmodifiable(mods),
      keyId: keyId,
    );
  }
}

/// Kind of floating gaming control on [GameOverlayLayer], modeled after UU
/// Remote's `default_vk_plan.json` (`direction_swipehold` + `single_key`).
enum GameKeyType { wasdJoystick, keyButton, mouseButton }

@immutable
class GameKeyItem {
  const GameKeyItem({
    required this.id,
    required this.type,
    required this.label,
    required this.keyId,
    required this.relX,
    required this.relY,
    required this.size,
    this.pressCanDrag = false,
    this.pressAndLock = false,
  });

  final String id;
  final GameKeyType type;
  final String label;

  /// `'WASD'` for joystick, `'MOUSE_LEFT'` / `'MOUSE_RIGHT'` for mouse buttons,
  /// or any key name accepted by [resolveNamedWinKey].
  final String keyId;

  /// Center position as fraction of screen width/height (`0.04..0.96`).
  final double relX;
  final double relY;

  /// Diameter in logical pixels.
  final double size;

  /// Mirrors UU Remote's `press_can_be_dragged`: holding and dragging this
  /// button simultaneously sends relative mouse deltas to rotate game camera.
  final bool pressCanDrag;

  /// Mirrors UU Remote's `press_and_lock`: tapping toggles held/locked state.
  final bool pressAndLock;

  GameKeyItem copyWith({
    String? id,
    GameKeyType? type,
    String? label,
    String? keyId,
    double? relX,
    double? relY,
    double? size,
    bool? pressCanDrag,
    bool? pressAndLock,
  }) => GameKeyItem(
    id: id ?? this.id,
    type: type ?? this.type,
    label: label ?? this.label,
    keyId: keyId ?? this.keyId,
    relX: relX ?? this.relX,
    relY: relY ?? this.relY,
    size: size ?? this.size,
    pressCanDrag: pressCanDrag ?? this.pressCanDrag,
    pressAndLock: pressAndLock ?? this.pressAndLock,
  );

  Map<String, dynamic> toJson() => {
    'id': id,
    'type': type.name,
    'label': label,
    'keyId': keyId,
    'relX': relX,
    'relY': relY,
    'size': size,
    'pressCanDrag': pressCanDrag,
    'pressAndLock': pressAndLock,
  };

  factory GameKeyItem.fromJson(Map<String, dynamic> j) {
    final typeName = (j['type'] ?? 'keyButton').toString();
    final type = GameKeyType.values.firstWhere(
      (e) => e.name == typeName,
      orElse: () => GameKeyType.keyButton,
    );
    return GameKeyItem(
      id: (j['id'] ?? 'k_${j.hashCode}').toString(),
      type: type,
      label: (j['label'] ?? '').toString(),
      keyId: (j['keyId'] ?? '').toString(),
      relX: ((j['relX'] as num?)?.toDouble() ?? 0.5).clamp(0.04, 0.96),
      relY: ((j['relY'] as num?)?.toDouble() ?? 0.5).clamp(0.06, 0.94),
      size: ((j['size'] as num?)?.toDouble() ??
              (type == GameKeyType.wasdJoystick ? 128 : 52))
          .clamp(36, 180),
      pressCanDrag: j['pressCanDrag'] == true,
      pressAndLock: j['pressAndLock'] == true,
    );
  }
}

/// Built-in UU-style floating virtual gaming control presets.
class GameKeyPresets {
  GameKeyPresets._();

  static const String fps = 'fps';
  static const String action = 'action';
  static const String minimal = 'minimal';

  static const List<(String id, String name)> allMeta = [
    (fps, 'FPS 射击'),
    (action, '动作 / RPG'),
    (minimal, '精简键鼠'),
  ];

  static const List<GameKeyItem> fpsItems = [
    GameKeyItem(
      id: 'wasd',
      type: GameKeyType.wasdJoystick,
      label: 'WASD',
      keyId: 'WASD',
      relX: 0.16,
      relY: 0.72,
      size: 132,
    ),
    GameKeyItem(
      id: 'fire',
      type: GameKeyType.mouseButton,
      label: '开火',
      keyId: 'MOUSE_LEFT',
      relX: 0.86,
      relY: 0.65,
      size: 64,
      pressCanDrag: true,
    ),
    GameKeyItem(
      id: 'aim',
      type: GameKeyType.mouseButton,
      label: '开镜',
      keyId: 'MOUSE_RIGHT',
      relX: 0.88,
      relY: 0.42,
      size: 54,
      pressCanDrag: true,
    ),
    GameKeyItem(
      id: 'jump',
      type: GameKeyType.keyButton,
      label: '跳',
      keyId: 'Space',
      relX: 0.75,
      relY: 0.79,
      size: 52,
    ),
    GameKeyItem(
      id: 'crouch',
      type: GameKeyType.keyButton,
      label: '蹲',
      keyId: 'Ctrl',
      relX: 0.65,
      relY: 0.82,
      size: 46,
      pressAndLock: true,
    ),
    GameKeyItem(
      id: 'reload',
      type: GameKeyType.keyButton,
      label: 'R',
      keyId: 'R',
      relX: 0.77,
      relY: 0.54,
      size: 46,
    ),
    GameKeyItem(
      id: 'use',
      type: GameKeyType.keyButton,
      label: 'E',
      keyId: 'E',
      relX: 0.69,
      relY: 0.63,
      size: 44,
    ),
    GameKeyItem(
      id: 'sprint',
      type: GameKeyType.keyButton,
      label: '冲刺',
      keyId: 'Shift',
      relX: 0.14,
      relY: 0.42,
      size: 48,
      pressAndLock: true,
    ),
    GameKeyItem(
      id: 'esc',
      type: GameKeyType.keyButton,
      label: 'Esc',
      keyId: 'Esc',
      relX: 0.93,
      relY: 0.15,
      size: 40,
    ),
  ];

  static const List<GameKeyItem> actionItems = [
    GameKeyItem(
      id: 'wasd',
      type: GameKeyType.wasdJoystick,
      label: 'WASD',
      keyId: 'WASD',
      relX: 0.16,
      relY: 0.72,
      size: 132,
    ),
    GameKeyItem(
      id: 'atk',
      type: GameKeyType.mouseButton,
      label: '左键',
      keyId: 'MOUSE_LEFT',
      relX: 0.87,
      relY: 0.72,
      size: 62,
      pressCanDrag: true,
    ),
    GameKeyItem(
      id: 'heavy',
      type: GameKeyType.mouseButton,
      label: '右键',
      keyId: 'MOUSE_RIGHT',
      relX: 0.76,
      relY: 0.80,
      size: 52,
      pressCanDrag: true,
    ),
    GameKeyItem(
      id: 'skill_e',
      type: GameKeyType.keyButton,
      label: 'E',
      keyId: 'E',
      relX: 0.77,
      relY: 0.60,
      size: 48,
    ),
    GameKeyItem(
      id: 'skill_q',
      type: GameKeyType.keyButton,
      label: 'Q',
      keyId: 'Q',
      relX: 0.88,
      relY: 0.48,
      size: 50,
    ),
    GameKeyItem(
      id: 'dodge',
      type: GameKeyType.keyButton,
      label: '闪避',
      keyId: 'Shift',
      relX: 0.66,
      relY: 0.76,
      size: 48,
    ),
    GameKeyItem(
      id: 'jump',
      type: GameKeyType.keyButton,
      label: '跳',
      keyId: 'Space',
      relX: 0.68,
      relY: 0.56,
      size: 46,
    ),
    GameKeyItem(
      id: 'use_f',
      type: GameKeyType.keyButton,
      label: 'F',
      keyId: 'F',
      relX: 0.58,
      relY: 0.64,
      size: 44,
    ),
    GameKeyItem(
      id: 'esc',
      type: GameKeyType.keyButton,
      label: 'Esc',
      keyId: 'Esc',
      relX: 0.93,
      relY: 0.15,
      size: 40,
    ),
  ];

  static const List<GameKeyItem> minimalItems = [
    GameKeyItem(
      id: 'wasd',
      type: GameKeyType.wasdJoystick,
      label: 'WASD',
      keyId: 'WASD',
      relX: 0.16,
      relY: 0.72,
      size: 132,
    ),
    GameKeyItem(
      id: 'left',
      type: GameKeyType.mouseButton,
      label: '左键',
      keyId: 'MOUSE_LEFT',
      relX: 0.86,
      relY: 0.68,
      size: 62,
      pressCanDrag: true,
    ),
    GameKeyItem(
      id: 'right',
      type: GameKeyType.mouseButton,
      label: '右键',
      keyId: 'MOUSE_RIGHT',
      relX: 0.87,
      relY: 0.44,
      size: 52,
      pressCanDrag: true,
    ),
    GameKeyItem(
      id: 'space',
      type: GameKeyType.keyButton,
      label: 'Space',
      keyId: 'Space',
      relX: 0.74,
      relY: 0.80,
      size: 52,
    ),
    GameKeyItem(
      id: 'esc',
      type: GameKeyType.keyButton,
      label: 'Esc',
      keyId: 'Esc',
      relX: 0.93,
      relY: 0.15,
      size: 40,
    ),
  ];

  static List<GameKeyItem> forId(String id) => switch (id) {
    action => actionItems,
    minimal => minimalItems,
    _ => fpsItems,
  };
}

@immutable
class ScenarioActionDef {
  const ScenarioActionDef({
    required this.id,
    required this.label,
    required this.icon,
    required this.group,
  });

  final String id;
  final String label;
  final IconData icon;
  final String group;
}

/// Complete catalog of customizable buttons users can place in any scenario.
class SessionActionCatalog {
  SessionActionCatalog._();

  static const List<ScenarioActionDef> all = [
    // Mouse & Core Controls
    ScenarioActionDef(id: 'rightClick', label: '右键', icon: Icons.mouse_rounded, group: '操控'),
    ScenarioActionDef(id: 'leftClick', label: '左键', icon: Icons.touch_app_rounded, group: '操控'),
    ScenarioActionDef(id: 'doubleClick', label: '双击', icon: Icons.ads_click_rounded, group: '操控'),
    ScenarioActionDef(id: 'toggleDrag', label: '拖曳', icon: Icons.pan_tool_alt_rounded, group: '操控'),
    ScenarioActionDef(id: 'touchDrag', label: '单指拖拽', icon: Icons.swipe_rounded, group: '操控'),
    ScenarioActionDef(id: 'mouseMode', label: '鼠标模式', icon: Icons.near_me_rounded, group: '操控'),
    ScenarioActionDef(id: 'keyboard', label: '键盘', icon: Icons.keyboard_alt_outlined, group: '操控'),
    ScenarioActionDef(id: 'files', label: '文件', icon: Icons.folder_copy_outlined, group: '操控'),
    ScenarioActionDef(id: 'panel', label: '控制中心', icon: Icons.tune_rounded, group: '操控'),

    // Gaming Virtual Controls
    ScenarioActionDef(id: 'gameKeys', label: '虚拟按键', icon: Icons.sports_esports_rounded, group: '游戏'),
    ScenarioActionDef(id: 'editGameKeys', label: '编辑键位', icon: Icons.dashboard_customize_rounded, group: '游戏'),

    // Navigation & System
    ScenarioActionDef(id: 'esc', label: 'Esc', icon: Icons.close_fullscreen_rounded, group: '系统'),
    ScenarioActionDef(id: 'enter', label: '回车', icon: Icons.keyboard_return_rounded, group: '系统'),
    ScenarioActionDef(id: 'tab', label: 'Tab', icon: Icons.keyboard_tab_rounded, group: '系统'),
    ScenarioActionDef(id: 'backspace', label: '退格', icon: Icons.backspace_outlined, group: '系统'),
    ScenarioActionDef(id: 'desktop', label: '桌面', icon: Icons.desktop_windows_outlined, group: '系统'),
    ScenarioActionDef(id: 'taskView', label: '多任务', icon: Icons.grid_view_rounded, group: '系统'),
    ScenarioActionDef(id: 'altTab', label: '切窗', icon: Icons.swap_horiz_rounded, group: '系统'),
    ScenarioActionDef(id: 'closeWin', label: '关窗', icon: Icons.close_rounded, group: '系统'),

    // Editing
    ScenarioActionDef(id: 'copy', label: '复制', icon: Icons.content_copy_rounded, group: '编辑'),
    ScenarioActionDef(id: 'paste', label: '粘贴', icon: Icons.content_paste_rounded, group: '编辑'),
    ScenarioActionDef(id: 'cut', label: '剪切', icon: Icons.content_cut_rounded, group: '编辑'),
    ScenarioActionDef(id: 'undo', label: '撤销', icon: Icons.undo_rounded, group: '编辑'),
    ScenarioActionDef(id: 'redo', label: '重做', icon: Icons.redo_rounded, group: '编辑'),
    ScenarioActionDef(id: 'selectAll', label: '全选', icon: Icons.select_all_rounded, group: '编辑'),
    ScenarioActionDef(id: 'save', label: '保存', icon: Icons.save_outlined, group: '编辑'),
    ScenarioActionDef(id: 'find', label: '查找', icon: Icons.search_rounded, group: '编辑'),

    // Coding
    ScenarioActionDef(id: 'comment', label: '注释', icon: Icons.code_off_rounded, group: '编程'),
    ScenarioActionDef(id: 'cmdPalette', label: '命令面板', icon: Icons.terminal_rounded, group: '编程'),
    ScenarioActionDef(id: 'terminal', label: '终端', icon: Icons.integration_instructions_outlined, group: '编程'),

    // Browser
    ScenarioActionDef(id: 'back', label: '后退', icon: Icons.arrow_back_rounded, group: '浏览'),
    ScenarioActionDef(id: 'forward', label: '前进', icon: Icons.arrow_forward_rounded, group: '浏览'),
    ScenarioActionDef(id: 'reload', label: '刷新', icon: Icons.refresh_rounded, group: '浏览'),
    ScenarioActionDef(id: 'newTab', label: '新标签', icon: Icons.add_box_outlined, group: '浏览'),
    ScenarioActionDef(id: 'closeTab', label: '关标签', icon: Icons.tab_unselected_rounded, group: '浏览'),
    ScenarioActionDef(id: 'nextTab', label: '下标签', icon: Icons.navigate_next_rounded, group: '浏览'),

    // Media
    ScenarioActionDef(id: 'playPause', label: '播放/暂停', icon: Icons.play_arrow_rounded, group: '影音'),
    ScenarioActionDef(id: 'space', label: '空格', icon: Icons.space_bar_rounded, group: '影音'),
    ScenarioActionDef(id: 'volDown', label: '音量-', icon: Icons.volume_down_rounded, group: '影音'),
    ScenarioActionDef(id: 'volUp', label: '音量+', icon: Icons.volume_up_rounded, group: '影音'),
    ScenarioActionDef(id: 'volMute', label: '静音', icon: Icons.volume_off_rounded, group: '影音'),
    ScenarioActionDef(id: 'prevTrack', label: '上一曲', icon: Icons.skip_previous_rounded, group: '影音'),
    ScenarioActionDef(id: 'nextTrack', label: '下一曲', icon: Icons.skip_next_rounded, group: '影音'),
  ];

  static final Map<String, ScenarioActionDef> byId = {
    for (final a in all) a.id: a,
  };

  /// Slim, high-frequency 6-action defaults per scenario (3x2 grid) so the
  /// floating window stays compact and focused instead of cluttered.
  static const Map<SessionScenario, List<String>> defaults = {
    SessionScenario.general: [
      'rightClick',
      'mouseMode',
      'keyboard',
      'files',
      'altTab',
      'panel',
    ],
    SessionScenario.gaming: [
      'touchDrag',
      'gameKeys',
      'mouseMode',
      'keyboard',
      'esc',
      'panel',
    ],
    SessionScenario.typing: [
      'keyboard',
      'copy',
      'paste',
      'undo',
      'selectAll',
      'panel',
    ],
    SessionScenario.coding: [
      'keyboard',
      'esc',
      'tab',
      'save',
      'undo',
      'panel',
    ],
    SessionScenario.browser: [
      'back',
      'reload',
      'newTab',
      'closeTab',
      'keyboard',
      'panel',
    ],
    SessionScenario.media: [
      'playPause',
      'volDown',
      'volUp',
      'volMute',
      'rightClick',
      'panel',
    ],
  };

  static List<String> actionsFor(
    SessionScenario scenario,
    Map<String, List<String>> customMap,
  ) {
    final custom = customMap[scenario.id];
    if (custom != null && custom.isNotEmpty) {
      final valid = custom.where(byId.containsKey).toList();
      if (valid.isNotEmpty) return valid;
    }
    return defaults[scenario] ?? defaults[SessionScenario.general]!;
  }

  /// Resolves which scenario should be active automatically from remote app context,
  /// host text caret focus, and user's custom per-exe scenario bindings.
  static SessionScenario resolveAutoScenario({
    required HostAppContext appContext,
    required bool textFocusActive,
    required Map<String, String> appBindings,
  }) {
    final exe = appContext.normalizedExe;
    if (exe.isNotEmpty) {
      final bound = appBindings[exe];
      if (bound != null && bound.isNotEmpty) {
        return SessionScenario.fromId(bound);
      }
    }
    if (appContext.exe.isNotEmpty) {
      final cat = appContext.suggestedScenario;
      if (cat == SessionScenario.gaming ||
          cat == SessionScenario.coding ||
          cat == SessionScenario.media) {
        return cat;
      }
      if (textFocusActive || appContext.caretActive) {
        return SessionScenario.typing;
      }
      return cat;
    }
    if (textFocusActive) {
      return SessionScenario.typing;
    }
    return SessionScenario.general;
  }
}
