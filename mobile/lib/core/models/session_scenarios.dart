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
    'RWIN' => WinKeys.rWin,
    'APPS' || 'MENU' => WinKeys.apps,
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
    'NUMLOCK' || 'NUM' => WinKeys.numLock,
    'NUM0' || 'NUMPAD0' => WinKeys.numpad0,
    'NUM1' || 'NUMPAD1' => WinKeys.numpad1,
    'NUM2' || 'NUMPAD2' => WinKeys.numpad2,
    'NUM3' || 'NUMPAD3' => WinKeys.numpad3,
    'NUM4' || 'NUMPAD4' => WinKeys.numpad4,
    'NUM5' || 'NUMPAD5' => WinKeys.numpad5,
    'NUM6' || 'NUMPAD6' => WinKeys.numpad6,
    'NUM7' || 'NUMPAD7' => WinKeys.numpad7,
    'NUM8' || 'NUMPAD8' => WinKeys.numpad8,
    'NUM9' || 'NUMPAD9' => WinKeys.numpad9,
    'NUM*' || 'NUMPADMULTIPLY' => WinKeys.numpadMultiply,
    'NUM+' || 'NUMPADADD' => WinKeys.numpadAdd,
    'NUM-' || 'NUMPADSUBTRACT' => WinKeys.numpadSubtract,
    'NUM.' || 'NUMPADDECIMAL' => WinKeys.numpadDecimal,
    'NUM/' || 'NUMPADDIVIDE' => WinKeys.numpadDivide,
    'NUMENTER' || 'NUMPADENTER' => WinKeys.numpadEnter,
    'UP' || 'ARROWUP' || '↑' => WinKeys.arrowUp,
    'DOWN' || 'ARROWDOWN' || '↓' => WinKeys.arrowDown,
    'LEFT' || 'ARROWLEFT' || '←' => WinKeys.arrowLeft,
    'RIGHT' || 'ARROWRIGHT' || '→' => WinKeys.arrowRight,
    '~' => WinKeys.byLabel['`'],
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
    'VOLMUTE' || 'MUTE' => WinKeys.volumeMute,
    'VOLUP' => WinKeys.volumeUp,
    'VOLDOWN' => WinKeys.volumeDown,
    'PLAYPAUSE' => WinKeys.mediaPlayPause,
    _ => null,
  };
}

/// What a custom button on the mobile PC keyboard toolbar executes.
enum CustomButtonActionType {
  /// Arbitrary ordered sequence of 1..N PC keys (no modifier/count restriction;
  /// supports modifier-only combos like Ctrl+Win and 5+ simultaneous keys).
  keyCombo,

  /// Built-in local Chinese/English voice recognition streamed straight to PC.
  localChineseVoice,

  /// Trigger Windows native voice typing (`Win+H`) on the remote host.
  pcVoiceTyping,

  /// Built-in special PC system action (`toggleIme`, `switchLayout`,
  /// `screenshot`, `taskManager`, `lockScreen`, `showDesktop`, `paste`).
  systemAction,
}

/// Curated icon gallery for customizable PC keyboard special buttons.
class CustomButtonIcons {
  CustomButtonIcons._();

  static const List<({String id, String label, IconData? icon})> catalog = [
    (id: '', label: '无图标', icon: null),
    (id: 'mic', label: '麦克风', icon: Icons.mic_rounded),
    (id: 'voice', label: '语音输入', icon: Icons.keyboard_voice_rounded),
    (id: 'waveform', label: '声波', icon: Icons.graphic_eq_rounded),
    (id: 'sparkle', label: 'AI 助手', icon: Icons.auto_awesome_rounded),
    (id: 'translate', label: '中英切换', icon: Icons.translate_rounded),
    (id: 'keyboard', label: '快捷键', icon: Icons.keyboard_command_key_rounded),
    (id: 'screenshot', label: '截屏', icon: Icons.screenshot_monitor_rounded),
    (id: 'camera', label: '拍照', icon: Icons.photo_camera_outlined),
    (id: 'copy', label: '复制', icon: Icons.content_copy_rounded),
    (id: 'paste', label: '粘贴', icon: Icons.content_paste_rounded),
    (id: 'cut', label: '剪切', icon: Icons.content_cut_rounded),
    (id: 'undo', label: '撤销', icon: Icons.undo_rounded),
    (id: 'search', label: '搜索', icon: Icons.search_rounded),
    (id: 'terminal', label: '终端', icon: Icons.terminal_rounded),
    (id: 'window', label: '切窗', icon: Icons.grid_view_rounded),
    (id: 'desktop', label: '桌面', icon: Icons.desktop_windows_outlined),
    (id: 'gamepad', label: '游戏', icon: Icons.sports_esports_rounded),
    (id: 'mute', label: '静音', icon: Icons.volume_off_rounded),
    (id: 'volume', label: '音量', icon: Icons.volume_up_rounded),
    (id: 'play', label: '播放', icon: Icons.play_arrow_rounded),
    (id: 'lock', label: '锁屏', icon: Icons.lock_outline_rounded),
    (id: 'bolt', label: '闪电', icon: Icons.bolt_rounded),
    (id: 'star', label: '收藏', icon: Icons.star_rounded),
    (id: 'rocket', label: '启动', icon: Icons.rocket_launch_rounded),
  ];

  static IconData? resolve(String? id) {
    final norm = (id ?? '').trim().toLowerCase();
    if (norm.isEmpty) return null;
    for (final entry in catalog) {
      if (entry.id == norm) return entry.icon;
    }
    return null;
  }
}

/// Built-in special PC actions bindable to any custom keyboard button.
class CustomSpecialActions {
  CustomSpecialActions._();

  static const List<({String id, String label, String defaultIcon})> catalog = [
    (id: 'toggleIme', label: '切换中/英输入法 (Shift)', defaultIcon: 'translate'),
    (id: 'switchLayout', label: '切换输入法列表 (Win+Space)', defaultIcon: 'translate'),
    (id: 'screenshot', label: '区域截屏 (Win+Shift+S)', defaultIcon: 'screenshot'),
    (id: 'showDesktop', label: '显示桌面 (Win+D)', defaultIcon: 'desktop'),
    (id: 'taskManager', label: '任务管理器', defaultIcon: 'terminal'),
    (id: 'lockScreen', label: '锁定电脑', defaultIcon: 'lock'),
    (id: 'paste', label: '粘贴 (Ctrl+V)', defaultIcon: 'paste'),
  ];

  static String labelOf(String id) {
    for (final item in catalog) {
      if (item.id == id) return item.label;
    }
    return id;
  }
}

/// User-saved keyboard shortcut combo or customizable special action button
/// shown on the mobile PC keyboard toolbar.
///
/// Supports:
/// - Arbitrary unlimited key combinations ([keys]): 1 key, modifier-only combos
///   such as `['Ctrl', 'Win']`, or 5+ simultaneous keys.
/// - Customizable icon ([iconId]) from [CustomButtonIcons].
/// - Special bindings ([actionType]): local Chinese voice dictation, Windows
///   voice typing (`Win+H`), or PC system actions.
/// - Hold-to-press support: pressing and holding a keyCombo holds every key
///   down until release (ideal for hold-to-talk voice hotkeys like `Ctrl+Win`).
@immutable
class CustomKeyCombo {
  const CustomKeyCombo({
    required this.id,
    required this.label,
    this.modifiers = const <String>[],
    this.keyId = '',
    this.keys = const <String>[],
    this.iconId = '',
    this.actionType = CustomButtonActionType.keyCombo,
    this.specialActionId = '',
  });

  final String id;
  final String label;

  /// Legacy modifier list (kept for backward compatibility with older configs).
  final List<String> modifiers;

  /// Legacy single key id (kept for backward compatibility with older configs).
  final String keyId;

  /// Unrestricted ordered list of key ids (e.g. `['Ctrl', 'Win']` or
  /// `['Ctrl', 'Shift', 'Alt', 'Win', 'S']`). When non-empty, takes precedence
  /// over legacy [modifiers] + [keyId].
  final List<String> keys;

  /// Optional icon identifier resolved via [CustomButtonIcons.resolve].
  final String iconId;

  /// Action executed by this custom button.
  final CustomButtonActionType actionType;

  /// Identifier when [actionType] is [CustomButtonActionType.systemAction].
  final String specialActionId;

  static const List<String> modifierOrder = ['ctrl', 'shift', 'alt', 'win'];

  static String modifierDisplay(String m) => switch (m.toLowerCase()) {
    'ctrl' => 'Ctrl',
    'shift' => 'Shift',
    'alt' => 'Alt',
    'win' => 'Win',
    'rctrl' => 'RCtrl',
    'rshift' => 'RShift',
    'ralt' => 'RAlt',
    'rwin' => 'RWin',
    _ => m,
  };

  /// Normalized key list combining modern [keys] or legacy [modifiers]+[keyId].
  List<String> get effectiveKeyNames {
    if (keys.isNotEmpty) return keys;
    return <String>[
      for (final m in modifierOrder)
        if (modifiers.contains(m)) modifierDisplay(m),
      if (keyId.trim().isNotEmpty) keyId.trim(),
    ];
  }

  static String buildAutoLabelFromKeys(List<String> keyNames) {
    return keyNames
        .map((k) => modifierDisplay(k.trim()))
        .where((k) => k.isNotEmpty)
        .join('+');
  }

  static String buildAutoLabel(List<String> modifiers, String keyId) {
    final parts = <String>[
      for (final m in modifierOrder)
        if (modifiers.contains(m)) modifierDisplay(m),
      if (keyId.trim().isNotEmpty) keyId.trim(),
    ];
    return parts.join('+');
  }

  String get displayLabel {
    if (label.trim().isNotEmpty) return label.trim();
    return switch (actionType) {
      CustomButtonActionType.localChineseVoice => '语音',
      CustomButtonActionType.pcVoiceTyping => '电脑听写',
      CustomButtonActionType.systemAction =>
        CustomSpecialActions.labelOf(specialActionId),
      CustomButtonActionType.keyCombo =>
        buildAutoLabelFromKeys(effectiveKeyNames),
    };
  }

  IconData? get resolvedIcon => CustomButtonIcons.resolve(iconId);

  bool get isValid =>
      actionType != CustomButtonActionType.keyCombo ||
      resolveKeys().isNotEmpty;

  List<WinKeySpec> resolveKeys() {
    final out = <WinKeySpec>[];
    for (final raw in effectiveKeyNames) {
      final spec = resolveNamedWinKey(raw);
      if (spec != null) out.add(spec);
    }
    return out;
  }

  static const List<CustomKeyCombo> defaultCombos = [
    CustomKeyCombo(
      id: 'voice_cn',
      label: '语音',
      iconId: 'mic',
      actionType: CustomButtonActionType.localChineseVoice,
    ),
    CustomKeyCombo(
      id: 'ctrl_c',
      label: '复制',
      keys: ['Ctrl', 'C'],
      modifiers: ['ctrl'],
      keyId: 'C',
      iconId: 'copy',
    ),
    CustomKeyCombo(
      id: 'ctrl_v',
      label: '粘贴',
      keys: ['Ctrl', 'V'],
      modifiers: ['ctrl'],
      keyId: 'V',
      iconId: 'paste',
    ),
    CustomKeyCombo(
      id: 'ctrl_z',
      label: '撤销',
      keys: ['Ctrl', 'Z'],
      modifiers: ['ctrl'],
      keyId: 'Z',
      iconId: 'undo',
    ),
    CustomKeyCombo(
      id: 'alt_tab',
      label: '切窗',
      keys: ['Alt', 'Tab'],
      modifiers: ['alt'],
      keyId: 'Tab',
      iconId: 'window',
    ),
  ];

  Map<String, dynamic> toJson() => {
    'id': id,
    'label': label,
    'modifiers': modifiers,
    'keyId': keyId,
    'keys': effectiveKeyNames,
    if (iconId.isNotEmpty) 'iconId': iconId,
    'actionType': actionType.index,
    if (specialActionId.isNotEmpty) 'specialActionId': specialActionId,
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

    final rawKeys = j['keys'];
    final parsedKeys = <String>[];
    if (rawKeys is List) {
      for (final k in rawKeys) {
        final norm = (k ?? '').toString().trim();
        if (norm.isNotEmpty && resolveNamedWinKey(norm) != null) {
          parsedKeys.add(modifierDisplay(norm));
        }
      }
    }
    final effectiveKeys = parsedKeys.isNotEmpty
        ? parsedKeys
        : <String>[
            for (final m in modifierOrder)
              if (mods.contains(m)) modifierDisplay(m),
            if (keyId.isNotEmpty) keyId,
          ];

    final rawActionIdx = (j['actionType'] as num?)?.toInt() ?? 0;
    final actionType =
        (rawActionIdx >= 0 && rawActionIdx < CustomButtonActionType.values.length)
        ? CustomButtonActionType.values[rawActionIdx]
        : CustomButtonActionType.keyCombo;
    final specialActionId = (j['specialActionId'] ?? '').toString().trim();
    final iconId = (j['iconId'] ?? '').toString().trim();
    final label = (j['label'] ?? '').toString().trim();
    final id = (j['id'] ?? '').toString().trim();
    final autoLbl = actionType == CustomButtonActionType.keyCombo
        ? buildAutoLabelFromKeys(effectiveKeys)
        : (actionType == CustomButtonActionType.localChineseVoice
              ? '语音'
              : (actionType == CustomButtonActionType.pcVoiceTyping
                    ? '电脑听写'
                    : CustomSpecialActions.labelOf(specialActionId)));
    return CustomKeyCombo(
      id: id.isNotEmpty
          ? id
          : '${effectiveKeys.join("_").toLowerCase()}_${actionType.name}_${label.hashCode}',
      label: label.isNotEmpty ? label : autoLbl,
      modifiers: List<String>.unmodifiable(mods),
      keyId: keyId,
      keys: List<String>.unmodifiable(effectiveKeys),
      iconId: iconId,
      actionType: actionType,
      specialActionId: specialActionId,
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
