import 'dart:math' as math;

import '../constants/osmium_constants.dart';
import '../layout/device_form_factor.dart';
import '../utils/platform_info.dart';
import 'session_scenarios.dart';

enum ControlMode {
  /// Default: direct screen tap-to-click with precision drag/long-press right-click
  directTouch,

  /// Precision virtual cursor / trackpad mode with micro-deceleration & magnifier
  precisionMouse,

  /// Unbounded 360-degree relative camera look for 3D / FPS / TPS games
  gameRelative,
}

enum OsdLevel { off, compact, standard, detailed }

enum ThemePreference { system, light, dark, monetSystem }

enum VideoCodecPref { auto, h264, hevc, av1 }

enum BackgroundSessionPolicy {
  /// Default: keep remote session alive for a 15-second grace period when
  /// switching away, then disconnect cleanly so the host never stays locked.
  grace15s,

  /// Disconnect immediately as soon as the app returns to the home screen.
  immediate,

  /// Keep remote session alive in the background as long as the OS allows
  /// (Android displays an ongoing notification; iOS disconnects cleanly just
  /// before OS background task suspension).
  keepAlive,
}

extension BackgroundSessionPolicyLabels on BackgroundSessionPolicy {
  String get label => switch (this) {
    BackgroundSessionPolicy.grace15s => '退回桌面 15 秒后断开（推荐）',
    BackgroundSessionPolicy.immediate => '退回桌面立即断开',
    BackgroundSessionPolicy.keepAlive => '后台保持连接',
  };

  String get shortLabel => switch (this) {
    BackgroundSessionPolicy.grace15s => '15秒后断开',
    BackgroundSessionPolicy.immediate => '立即断开',
    BackgroundSessionPolicy.keepAlive => '后台保持',
  };

  String get description => switch (this) {
    BackgroundSessionPolicy.grace15s =>
      '切出去回消息或看验证码不会掉线，离开 15 秒后自动彻底断开并释放电脑；划掉应用立即断开',
    BackgroundSessionPolicy.immediate => '回到桌面或切换应用时立即彻底断开，防止误留后台连接；划掉应用立即断开',
    BackgroundSessionPolicy.keepAlive =>
      PlatformInfo.isIOS
          ? '退回后台尽可能保持连接，在 iOS 系统冻结前自动干净断开；划掉应用立即断开'
          : '退回后台继续保持连接并显示常驻状态通知，方便随时切回；划掉应用立即断开',
  };
}

enum PreferredKeyboardType {
  /// Platform soft keyboard / system IME (Chinese, voice, emojis)
  systemIme,

  /// Built-in translucent virtual PC keyboard (Esc/Tab/Ctrl/Alt/Win/F1-F12/Arrows)
  pcVirtual,
}

extension PreferredKeyboardTypeLabels on PreferredKeyboardType {
  String get label => switch (this) {
    PreferredKeyboardType.systemIme => PlatformInfo.systemKeyboardFullLabel,
    PreferredKeyboardType.pcVirtual => '电脑键盘（虚拟 PC 全键盘）',
  };

  String get shortLabel => switch (this) {
    PreferredKeyboardType.systemIme => PlatformInfo.systemKeyboardShortLabel,
    PreferredKeyboardType.pcVirtual => '电脑键盘',
  };

  String get description => switch (this) {
    PreferredKeyboardType.systemIme => '点击输入框或键盘按钮时默认弹出系统输入法，适合中英文与语音输入',
    PreferredKeyboardType.pcVirtual =>
      '点击输入框或键盘按钮时默认弹出虚拟电脑全键盘（Esc/Tab/Ctrl/Alt/Win/Fn/方向键）',
  };
}

/// Ergonomic placement for the iPad / Tablet / Large-Screen session controls.
enum TabletDockPlacement {
  /// Default for handheld tablets: left thumb PC shortcut wing + right thumb core capsule.
  dualThumbSides,

  /// All tablet controls cleanly grouped along the right thumb edge.
  rightSide,

  /// All tablet controls cleanly grouped along the left thumb edge.
  leftSide,

  /// Classic horizontal shortcut strip along the top edge (best for desktop/keyboard stands).
  topBar,
}

extension TabletDockPlacementLabels on TabletDockPlacement {
  String get label => switch (this) {
    TabletDockPlacement.dualThumbSides => '双侧拇指分翼（握持推荐）',
    TabletDockPlacement.rightSide => '仅右侧拇指栏',
    TabletDockPlacement.leftSide => '仅左侧拇指栏',
    TabletDockPlacement.topBar => '经典顶部栏（支架/键鼠）',
  };

  String get shortLabel => switch (this) {
    TabletDockPlacement.dualThumbSides => '双侧分翼',
    TabletDockPlacement.rightSide => '右侧栏',
    TabletDockPlacement.leftSide => '左侧栏',
    TabletDockPlacement.topBar => '顶部栏',
  };

  String get description => switch (this) {
    TabletDockPlacement.dualThumbSides =>
      '双手握持平板时左右拇指自然落点分翼排布：右侧常用主控胶囊、左侧可展开 PC 快捷键翼，画面顶部零遮挡',
    TabletDockPlacement.rightSide => '将主控与 PC 快捷键收纳到右侧边缘拇指区，适合右手单手操作',
    TabletDockPlacement.leftSide => '将主控与 PC 快捷键收纳到左侧边缘拇指区，适合左手习惯操作',
    TabletDockPlacement.topBar => '经典顶部横向快捷条，适合平板配外接键盘放桌面使用时点击',
  };
}

/// Virtual display topology / projection modes matching Windows Client & Host CCD.
///
/// Bit-packing sent via `ControlVirtualDisplayPayload.makePrimary`:
/// - `0` (仅超级屏): makePrimary=1, projection=0 -> `1`
/// - `1` (同步镜像): makePrimary=1, projection=1 -> `3`
/// - `2` (扩展主屏): makePrimary=1, projection=2 -> `5`
/// - `3` (无线副屏): makePrimary=0, projection=2 -> `4`
class VirtualDisplayProjectionModes {
  VirtualDisplayProjectionModes._();

  static const int virtualOnly = 0;
  static const int mirror = 1;
  static const int extendPrimary = 2;
  static const int extendSecondary = 3;

  static const List<String> shortLabels = ['仅超级屏', '同步镜像', '扩展主屏', '无线副屏'];

  static const List<String> fullLabels = [
    '仅超级屏（独立主屏 · 推荐）',
    '同步镜像（与电脑主屏镜像显示）',
    '扩展显示（虚拟屏作为主屏）',
    '无线副屏（扩展第二屏幕）',
  ];

  static String shortLabel(int mode) => shortLabels[mode.clamp(0, 3)];
  static String fullLabel(int mode) => fullLabels[mode.clamp(0, 3)];

  static String description(int mode, {String deviceNoun = '设备'}) =>
      switch (mode.clamp(0, 3)) {
        0 => '仅保留与本机比例一致的超级虚拟主屏，全部窗口自动集中，最省带宽且不跑出画面',
        1 => '与电脑物理主屏保持同步镜像（复制）显示，两边画面实时一致',
        2 => '扩展（延伸）多屏并将超级虚拟屏设为主屏，物理显示器作为副屏协同工作',
        _ => '保留电脑物理主屏，将当前$deviceNoun作为无线扩展第二屏幕，鼠标可直接滑入操作',
      };

  static int packMakePrimaryFlags(int mode) {
    final clamped = mode.clamp(0, 3);
    if (clamped == extendSecondary) {
      return 0 | (2 << 1); // 4: secondary extended display
    }
    return 1 | (clamped << 1); // 1: virtualOnly, 3: mirror, 5: extendPrimary
  }
}

class ConnectionHistoryEntry {
  const ConnectionHistoryEntry({
    required this.deviceId,
    required this.deviceName,
    this.savedAccessCode = '',
    required this.lastConnectedAtMs,
    this.sameAccount = false,
  });

  final String deviceId;
  final String deviceName;
  final String savedAccessCode;
  final int lastConnectedAtMs;
  final bool sameAccount;

  Map<String, dynamic> toJson() => {
    'deviceId': deviceId,
    'deviceName': deviceName,
    'savedAccessCode': savedAccessCode,
    'lastConnectedAtMs': lastConnectedAtMs,
    'sameAccount': sameAccount,
  };

  factory ConnectionHistoryEntry.fromJson(Map<String, dynamic> json) {
    return ConnectionHistoryEntry(
      deviceId: (json['deviceId'] ?? '').toString(),
      deviceName: (json['deviceName'] ?? '').toString(),
      savedAccessCode: (json['savedAccessCode'] ?? '').toString(),
      lastConnectedAtMs: (json['lastConnectedAtMs'] as num?)?.toInt() ?? 0,
      sameAccount: json['sameAccount'] == true,
    );
  }
}

class OsmiumSettings {
  const OsmiumSettings({
    this.controlMode = ControlMode.directTouch,
    this.nativeWindowsTouch = false,
    this.directTouchDragMode = false,
    this.autoGameDirectTouch = true,
    this.autoGameRelativeMouse = true,
    this.cursorSensitivity = 1.15,
    this.precisionMagnifierEnabled = true,
    this.showPrecisionMousePad = true,
    this.mousePadAlignX = -0.92,
    this.mousePadAlignY = 0.72,
    this.pinchZoomEnabled = true,
    this.autoShowIme = true,
    this.preferredKeyboardType = PreferredKeyboardType.systemIme,
    this.allowHostTabletKeyboard = false,
    this.enableHaptics = true,
    this.scrollSensitivity = 1.0,
    this.reverseScrollDirection = false,
    this.desiredWidth = 1920,
    this.desiredHeight = 1080,
    this.desiredFps = 60,
    this.desiredBitrateKbps = 12000,
    this.autoBitrate = true,
    this.codecPref = VideoCodecPref.auto,
    this.enableHdr = false,
    this.enableYuv444 = false,
    this.enableAudio = true,
    this.enableVirtualMic = false,
    this.enableEncryption = true,
    this.relayOnly = false,
    this.osdLevel = OsdLevel.compact,
    this.osdAlignX = 1.0,
    this.osdAlignY = 1.0,
    this.edgeRailFolded = false,
    this.mousePadCollapsed = false,
    this.pointerCaptureEnabled = false,
    this.autoPrivacyScreen = false,
    this.manualScenarioId = '',
    this.themePreference = ThemePreference.system,
    this.sharedClipboardEnabled = true,
    this.fileTransferEnabled = true,
    this.fileTransferThreads = 0,
    this.fileTransferBandwidthProfileMode = 0,
    this.fileTransferBufferSizeKb = 256,
    this.fileTransferWindowScale = 0,
    this.fileTransferMultiThreadMinMb = 0,
    this.keyboardOpacity = 0.78,
    this.signalingServerUrl = OsmiumConstants.defaultSignalingUrl,
    this.preferTailscale = true,
    this.stunServerUrls = const <String>[],
    this.turnServerUrls = const <String>[],
    this.turnUsername = '',
    this.turnPassword = '',
    this.enableConnectionDiagnostics = true,
    this.enableVirtualDisplay = false,
    this.virtualDisplayMatchDeviceScreen = true,
    this.virtualDisplayAutoOrientation = true,
    this.virtualDisplayDpiPercent = 125,
    this.virtualDisplayOrientation = 0,
    this.virtualDisplayProjectionMode = 0,
    this.muteHostSpeakers = true,
    this.bypassLocalProxy = true,
    this.screenOrientationMode = 2,
    this.fileTransferMaxSizeMb = 0,
    this.toolbarLayoutStyle = ToolbarLayoutStyle.floatingBubble,
    this.floatingBubbleOpacity = 0.82,
    this.floatingBubbleAlignX = 0.94,
    this.floatingBubbleAlignY = 0.55,
    this.autoSwitchScenario = true,
    this.scenarioActions = const <String, List<String>>{},
    this.appScenarioMappings = const <String, String>{},
    this.peerPreviewLiveScreen = true,
    this.customKeyCombos,
    this.gameOverlayEnabled = false,
    this.gameOverlayOpacity = 0.62,
    this.gameOverlayPresetId = GameKeyPresets.fps,
    this.gameKeyItems,
    this.enableNotificationMirroring = true,
    this.notificationHistoryLimit = 200,
    this.autoExtractOtp = true,
    this.allowRemoteControl = false,
    this.formFactorOverride = FormFactorOverride.auto,
    this.foldableDefaultDockTab = FoldDockTab.keyboard,
    this.foldableAutoTabletopDock = true,
    this.foldableSquareBottomDock = true,
    this.tabletShortcutBarEnabled = true,
    this.tabletDockPlacement = TabletDockPlacement.dualThumbSides,
    this.tabletLeftWingAlignY = 0.26,
    this.tabletRightWingAlignY = 0.26,
    this.mapCmdToCtrlOnRemote = true,
    this.backgroundSessionPolicy = BackgroundSessionPolicy.grace15s,
    this.languageCode = 'zh-CN',
    this.settingsSchemaVersion = 4,
  });

  final ControlMode controlMode;

  /// When false (default), [ControlMode.directTouch] injects hardware mouse
  /// absolute positioning + left-button clicks + natural 1-finger wheel scroll
  /// (and hold-to-drag / long-press right-click) for full PC desktop & game
  /// compatibility. When true, forwards Windows PT_TOUCH multi-touch contacts.
  final bool nativeWindowsTouch;

  /// When true (and [nativeWindowsTouch] is false), a 1-finger slide in
  /// [ControlMode.directTouch] immediately holds Left Mouse Button to drag
  /// (useful for card/RTS/map-drag games). Default false scrolls with the mouse
  /// wheel on 1-finger swipe and uses long-press + slide for dragging.
  final bool directTouchDragMode;

  /// When true (default), while a PC game is active in the foreground
  /// (`SessionScenario.gaming`), [ControlMode.directTouch] automatically uses
  /// Hardware HID Mouse (bypassing Windows PT_TOUCH which hides the cursor and
  /// breaks Unity/Unreal games) and maps 1-finger swipes directly to crisp
  /// Left-Button Drag (while 2-finger swipes continue scrolling). Desktop apps
  /// automatically stay on 1-finger natural wheel scroll.
  final bool autoGameDirectTouch;
  final bool autoGameRelativeMouse;
  final double cursorSensitivity;
  final bool precisionMagnifierEnabled;
  final bool showPrecisionMousePad;
  final double mousePadAlignX;
  final double mousePadAlignY;
  final bool pinchZoomEnabled;
  final bool autoShowIme;

  /// Which keyboard opens by default when tapping an editable input box in
  /// Touch Mode or tapping the quick keyboard action button.
  final PreferredKeyboardType preferredKeyboardType;

  /// Allow Windows to invoke its own tablet touch keyboard during direct-touch
  /// input. Disabled by default so it cannot overlap the user's IME.
  final bool allowHostTabletKeyboard;
  final bool enableHaptics;
  final double scrollSensitivity;
  final bool reverseScrollDirection;
  final int desiredWidth;
  final int desiredHeight;
  final int desiredFps;
  final int desiredBitrateKbps;
  final bool autoBitrate;
  final VideoCodecPref codecPref;

  /// Bitrate ceiling sent to the host. In auto mode it follows resolution and
  /// frame rate (same table as the desktop client); the host's congestion
  /// control then adapts below it to what the link carries.
  int get streamBitrateKbps => autoBitrate
      ? recommendedBitrateKbps(
          desiredWidth,
          desiredHeight,
          desiredFps,
          yuv444: enableYuv444,
        )
      : desiredBitrateKbps;

  static int recommendedBitrateKbps(
    int width,
    int height,
    int fps, {
    bool yuv444 = false,
  }) {
    final effW = width > 0 ? width : 1920;
    final effH = height > 0 ? height : 1080;
    final fpsFactor = (fps <= 60 ? fps : math.sqrt(fps / 60.0) * 60.0) / 30.0;
    final pixels = effW * effH;
    const table = <(int, double)>[
      (640 * 360, 1.0),
      (854 * 480, 2.0),
      (1280 * 720, 5.0),
      (1920 * 1080, 10.0),
      (2560 * 1440, 20.0),
      (3840 * 2160, 40.0),
      (5120 * 2880, 65.0),
      (7680 * 4320, 120.0),
    ];
    var resFactor = table.last.$2;
    for (var i = 0; i < table.length; i++) {
      if (pixels <= table[i].$1) {
        if (i == 0 || pixels == table[i].$1) {
          resFactor = table[i].$2;
        } else {
          final t =
              (pixels - table[i - 1].$1) / (table[i].$1 - table[i - 1].$1);
          resFactor = table[i - 1].$2 + t * (table[i].$2 - table[i - 1].$2);
        }
        break;
      }
    }
    if (yuv444) resFactor *= 2.0;
    return ((resFactor * fpsFactor).round() * 1000).clamp(1000, 500000);
  }

  final bool enableHdr;
  final bool enableYuv444;
  final bool enableAudio;
  final bool enableVirtualMic;
  final bool enableEncryption;
  final bool relayOnly;
  final OsdLevel osdLevel;
  final double osdAlignX;
  final double osdAlignY;
  final bool edgeRailFolded;
  final bool mousePadCollapsed;
  final bool pointerCaptureEnabled;
  final bool autoPrivacyScreen;
  final String manualScenarioId;
  final ThemePreference themePreference;
  final bool sharedClipboardEnabled;
  final bool fileTransferEnabled;
  final int fileTransferThreads;
  final int fileTransferBandwidthProfileMode;
  final int fileTransferBufferSizeKb;
  final int fileTransferWindowScale;
  final int fileTransferMultiThreadMinMb;
  final double keyboardOpacity;
  final String signalingServerUrl;
  final bool preferTailscale;
  final List<String> stunServerUrls;
  final List<String> turnServerUrls;
  final String turnUsername;

  /// Stored only in FlutterSecureStorage; intentionally omitted from [toJson].
  final String turnPassword;
  final bool enableConnectionDiagnostics;
  final bool enableVirtualDisplay;
  final bool virtualDisplayMatchDeviceScreen;
  final bool virtualDisplayAutoOrientation;
  final int virtualDisplayDpiPercent;
  final int virtualDisplayOrientation;
  final int virtualDisplayProjectionMode;
  final bool muteHostSpeakers;
  final bool bypassLocalProxy;
  final int screenOrientationMode;
  final int fileTransferMaxSizeMb;
  final ToolbarLayoutStyle toolbarLayoutStyle;
  final double floatingBubbleOpacity;
  final double floatingBubbleAlignX;
  final double floatingBubbleAlignY;
  final bool autoSwitchScenario;
  final Map<String, List<String>> scenarioActions;
  final Map<String, String> appScenarioMappings;
  final bool peerPreviewLiveScreen;
  final List<CustomKeyCombo>? customKeyCombos;
  final bool gameOverlayEnabled;
  final double gameOverlayOpacity;
  final String gameOverlayPresetId;
  final List<GameKeyItem>? gameKeyItems;
  final bool enableNotificationMirroring;
  final int notificationHistoryLimit;
  final bool autoExtractOtp;
  final bool allowRemoteControl;
  final FormFactorOverride formFactorOverride;
  final FoldDockTab foldableDefaultDockTab;
  final bool foldableAutoTabletopDock;
  final bool foldableSquareBottomDock;
  final bool tabletShortcutBarEnabled;
  final TabletDockPlacement tabletDockPlacement;
  final double tabletLeftWingAlignY;
  final double tabletRightWingAlignY;
  final bool mapCmdToCtrlOnRemote;
  final BackgroundSessionPolicy backgroundSessionPolicy;

  /// Persisted UI language: `system`, `zh-CN`, or `en-US`.
  final String languageCode;
  final int settingsSchemaVersion;

  List<CustomKeyCombo> get effectiveKeyCombos =>
      customKeyCombos ?? CustomKeyCombo.defaultCombos;

  List<GameKeyItem> get effectiveGameKeys =>
      gameKeyItems ?? GameKeyPresets.forId(gameOverlayPresetId);

  static String normalizeSignalingUrl(String? raw) {
    if (raw == null || raw.trim().isEmpty) {
      return OsmiumConstants.defaultSignalingUrl;
    }
    var trimmed = raw.trim();
    final lower = trimmed.toLowerCase();
    if (lower.startsWith('https://')) {
      trimmed = 'wss://${trimmed.substring(8)}';
    } else if (lower.startsWith('http://')) {
      trimmed = 'ws://${trimmed.substring(7)}';
    } else if (!lower.startsWith('wss://') && !lower.startsWith('ws://')) {
      trimmed = 'wss://$trimmed';
    }
    while (trimmed.endsWith('/')) {
      trimmed = trimmed.substring(0, trimmed.length - 1);
    }
    final parsed = Uri.tryParse(trimmed);
    if (parsed != null && parsed.host.toLowerCase() == 'osmium.fufu.skin') {
      return OsmiumConstants.defaultSignalingUrl;
    }
    return trimmed;
  }

  bool get isCustomSignalingServer =>
      normalizeSignalingUrl(signalingServerUrl).toLowerCase() !=
      normalizeSignalingUrl(OsmiumConstants.defaultSignalingUrl).toLowerCase();

  bool get hasConfiguredTurnServers => turnServerUrls.any(isTurnServerUrl);

  static bool _containsInlineQuerySecret(String query) {
    if (query.isEmpty) return false;
    final lower = query.toLowerCase();
    return lower.contains('password=') ||
        lower.contains('passwd=') ||
        lower.contains('secret=') ||
        lower.contains('token=') ||
        lower.contains('credential=');
  }

  static bool isValidSignalingUrl(String? raw) {
    if (raw == null || raw.trim().isEmpty) return true;
    final normalized = normalizeSignalingUrl(raw);
    final uri = Uri.tryParse(normalized);
    if (uri == null || !uri.hasAuthority || uri.host.trim().isEmpty) {
      return false;
    }
    if (uri.scheme != 'ws' && uri.scheme != 'wss') return false;
    if (uri.userInfo.isNotEmpty || _containsInlineQuerySecret(uri.query)) {
      return false;
    }
    if (uri.hasPort && (uri.port < 1 || uri.port > 65535)) return false;
    return true;
  }

  static (String, int)? tryParseStunEndpoint(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty || trimmed.contains('@')) return null;
    final lower = trimmed.toLowerCase();
    String rest;
    int defaultPort;
    if (lower.startsWith('stuns:')) {
      rest = trimmed.substring(6);
      defaultPort = 5349;
    } else if (lower.startsWith('stun:')) {
      rest = trimmed.substring(5);
      defaultPort = 3478;
    } else {
      return null;
    }
    while (rest.startsWith('/')) {
      rest = rest.substring(1);
    }
    if (rest.isEmpty || rest.contains('/') || rest.contains('?')) return null;
    final parsed = Uri.tryParse('http://$rest');
    if (parsed == null ||
        parsed.host.trim().isEmpty ||
        parsed.userInfo.isNotEmpty) {
      return null;
    }
    final port = parsed.hasPort ? parsed.port : defaultPort;
    if (port < 1 || port > 65535) return null;
    return (parsed.host, port);
  }

  static bool isStunServerUrl(String raw) => tryParseStunEndpoint(raw) != null;

  static bool isTurnServerUrl(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty || trimmed.contains('@')) return false;
    final lower = trimmed.toLowerCase();
    String rest;
    int defaultPort;
    if (lower.startsWith('turns:')) {
      rest = trimmed.substring(6);
      defaultPort = 5349;
    } else if (lower.startsWith('turn:')) {
      rest = trimmed.substring(5);
      defaultPort = 3478;
    } else {
      return false;
    }
    while (rest.startsWith('/')) {
      rest = rest.substring(1);
    }
    if (rest.isEmpty) return false;
    final parsed = Uri.tryParse('http://$rest');
    if (parsed == null ||
        parsed.host.trim().isEmpty ||
        parsed.userInfo.isNotEmpty) {
      return false;
    }
    if (parsed.path.isNotEmpty && parsed.path != '/') return false;
    if (_containsInlineQuerySecret(parsed.query)) return false;
    if (parsed.queryParameters.isNotEmpty) {
      for (final entry in parsed.queryParameters.entries) {
        if (entry.key.toLowerCase() != 'transport') return false;
        final v = entry.value.toLowerCase();
        if (v != 'udp' && v != 'tcp' && v != 'tls') return false;
      }
    }
    final port = parsed.hasPort ? parsed.port : defaultPort;
    return port >= 1 && port <= 65535;
  }

  (String, int) resolvePrimaryStunEndpoint(
    String fallbackHost,
    int fallbackPort,
  ) {
    for (final raw in stunServerUrls) {
      final parsed = tryParseStunEndpoint(raw);
      if (parsed != null) return parsed;
    }
    return (fallbackHost, fallbackPort);
  }

  OsmiumSettings copyWith({
    ControlMode? controlMode,
    bool? nativeWindowsTouch,
    bool? directTouchDragMode,
    bool? autoGameDirectTouch,
    bool? autoGameRelativeMouse,
    double? cursorSensitivity,
    bool? precisionMagnifierEnabled,
    bool? showPrecisionMousePad,
    double? mousePadAlignX,
    double? mousePadAlignY,
    bool? pinchZoomEnabled,
    bool? autoShowIme,
    PreferredKeyboardType? preferredKeyboardType,
    bool? allowHostTabletKeyboard,
    bool? enableHaptics,
    double? scrollSensitivity,
    bool? reverseScrollDirection,
    int? desiredWidth,
    int? desiredHeight,
    int? desiredFps,
    int? desiredBitrateKbps,
    bool? autoBitrate,
    VideoCodecPref? codecPref,
    bool? enableHdr,
    bool? enableYuv444,
    bool? enableAudio,
    bool? enableVirtualMic,
    bool? enableEncryption,
    bool? relayOnly,
    OsdLevel? osdLevel,
    double? osdAlignX,
    double? osdAlignY,
    bool? edgeRailFolded,
    bool? mousePadCollapsed,
    bool? pointerCaptureEnabled,
    bool? autoPrivacyScreen,
    String? manualScenarioId,
    ThemePreference? themePreference,
    bool? sharedClipboardEnabled,
    bool? fileTransferEnabled,
    int? fileTransferThreads,
    int? fileTransferBandwidthProfileMode,
    int? fileTransferBufferSizeKb,
    int? fileTransferWindowScale,
    int? fileTransferMultiThreadMinMb,
    double? keyboardOpacity,
    String? signalingServerUrl,
    bool? preferTailscale,
    List<String>? stunServerUrls,
    List<String>? turnServerUrls,
    String? turnUsername,
    String? turnPassword,
    bool? enableConnectionDiagnostics,
    bool? enableVirtualDisplay,
    bool? virtualDisplayMatchDeviceScreen,
    bool? virtualDisplayAutoOrientation,
    int? virtualDisplayDpiPercent,
    int? virtualDisplayOrientation,
    int? virtualDisplayProjectionMode,
    bool? muteHostSpeakers,
    bool? bypassLocalProxy,
    int? screenOrientationMode,
    int? fileTransferMaxSizeMb,
    ToolbarLayoutStyle? toolbarLayoutStyle,
    double? floatingBubbleOpacity,
    double? floatingBubbleAlignX,
    double? floatingBubbleAlignY,
    bool? autoSwitchScenario,
    Map<String, List<String>>? scenarioActions,
    Map<String, String>? appScenarioMappings,
    bool? peerPreviewLiveScreen,
    List<CustomKeyCombo>? customKeyCombos,
    bool resetCustomKeyCombos = false,
    bool? gameOverlayEnabled,
    double? gameOverlayOpacity,
    String? gameOverlayPresetId,
    List<GameKeyItem>? gameKeyItems,
    bool resetGameKeyItems = false,
    bool? enableNotificationMirroring,
    int? notificationHistoryLimit,
    bool? autoExtractOtp,
    bool? allowRemoteControl,
    FormFactorOverride? formFactorOverride,
    FoldDockTab? foldableDefaultDockTab,
    bool? foldableAutoTabletopDock,
    bool? foldableSquareBottomDock,
    bool? tabletShortcutBarEnabled,
    TabletDockPlacement? tabletDockPlacement,
    double? tabletLeftWingAlignY,
    double? tabletRightWingAlignY,
    bool? mapCmdToCtrlOnRemote,
    BackgroundSessionPolicy? backgroundSessionPolicy,
    String? languageCode,
    int? settingsSchemaVersion,
  }) {
    return OsmiumSettings(
      controlMode: controlMode ?? this.controlMode,
      nativeWindowsTouch: nativeWindowsTouch ?? this.nativeWindowsTouch,
      directTouchDragMode: directTouchDragMode ?? this.directTouchDragMode,
      autoGameDirectTouch: autoGameDirectTouch ?? this.autoGameDirectTouch,
      autoGameRelativeMouse:
          autoGameRelativeMouse ?? this.autoGameRelativeMouse,
      cursorSensitivity: cursorSensitivity ?? this.cursorSensitivity,
      precisionMagnifierEnabled:
          precisionMagnifierEnabled ?? this.precisionMagnifierEnabled,
      showPrecisionMousePad:
          showPrecisionMousePad ?? this.showPrecisionMousePad,
      mousePadAlignX: mousePadAlignX ?? this.mousePadAlignX,
      mousePadAlignY: mousePadAlignY ?? this.mousePadAlignY,
      pinchZoomEnabled: pinchZoomEnabled ?? this.pinchZoomEnabled,
      autoShowIme: autoShowIme ?? this.autoShowIme,
      preferredKeyboardType:
          preferredKeyboardType ?? this.preferredKeyboardType,
      allowHostTabletKeyboard:
          allowHostTabletKeyboard ?? this.allowHostTabletKeyboard,
      enableHaptics: enableHaptics ?? this.enableHaptics,
      scrollSensitivity: scrollSensitivity ?? this.scrollSensitivity,
      reverseScrollDirection:
          reverseScrollDirection ?? this.reverseScrollDirection,
      desiredWidth: desiredWidth ?? this.desiredWidth,
      desiredHeight: desiredHeight ?? this.desiredHeight,
      desiredFps: desiredFps ?? this.desiredFps,
      desiredBitrateKbps: desiredBitrateKbps ?? this.desiredBitrateKbps,
      autoBitrate: autoBitrate ?? this.autoBitrate,
      codecPref: codecPref ?? this.codecPref,
      enableHdr: enableHdr ?? this.enableHdr,
      enableYuv444: enableYuv444 ?? this.enableYuv444,
      enableAudio: enableAudio ?? this.enableAudio,
      enableVirtualMic: enableVirtualMic ?? this.enableVirtualMic,
      enableEncryption: enableEncryption ?? this.enableEncryption,
      relayOnly: relayOnly ?? this.relayOnly,
      osdLevel: osdLevel ?? this.osdLevel,
      osdAlignX: osdAlignX ?? this.osdAlignX,
      osdAlignY: osdAlignY ?? this.osdAlignY,
      edgeRailFolded: edgeRailFolded ?? this.edgeRailFolded,
      mousePadCollapsed: mousePadCollapsed ?? this.mousePadCollapsed,
      pointerCaptureEnabled:
          pointerCaptureEnabled ?? this.pointerCaptureEnabled,
      autoPrivacyScreen: autoPrivacyScreen ?? this.autoPrivacyScreen,
      manualScenarioId: manualScenarioId ?? this.manualScenarioId,
      themePreference: themePreference ?? this.themePreference,
      sharedClipboardEnabled:
          sharedClipboardEnabled ?? this.sharedClipboardEnabled,
      fileTransferEnabled: fileTransferEnabled ?? this.fileTransferEnabled,
      fileTransferThreads: fileTransferThreads ?? this.fileTransferThreads,
      fileTransferBandwidthProfileMode:
          fileTransferBandwidthProfileMode ??
          this.fileTransferBandwidthProfileMode,
      fileTransferBufferSizeKb:
          fileTransferBufferSizeKb ?? this.fileTransferBufferSizeKb,
      fileTransferWindowScale:
          fileTransferWindowScale ?? this.fileTransferWindowScale,
      fileTransferMultiThreadMinMb:
          fileTransferMultiThreadMinMb ?? this.fileTransferMultiThreadMinMb,
      keyboardOpacity: keyboardOpacity ?? this.keyboardOpacity,
      signalingServerUrl: signalingServerUrl ?? this.signalingServerUrl,
      preferTailscale: preferTailscale ?? this.preferTailscale,
      stunServerUrls: stunServerUrls ?? this.stunServerUrls,
      turnServerUrls: turnServerUrls ?? this.turnServerUrls,
      turnUsername: turnUsername ?? this.turnUsername,
      turnPassword: turnPassword ?? this.turnPassword,
      enableConnectionDiagnostics:
          enableConnectionDiagnostics ?? this.enableConnectionDiagnostics,
      enableVirtualDisplay: enableVirtualDisplay ?? this.enableVirtualDisplay,
      virtualDisplayMatchDeviceScreen:
          virtualDisplayMatchDeviceScreen ??
          this.virtualDisplayMatchDeviceScreen,
      virtualDisplayAutoOrientation:
          virtualDisplayAutoOrientation ?? this.virtualDisplayAutoOrientation,
      virtualDisplayDpiPercent:
          virtualDisplayDpiPercent ?? this.virtualDisplayDpiPercent,
      virtualDisplayOrientation:
          virtualDisplayOrientation ?? this.virtualDisplayOrientation,
      virtualDisplayProjectionMode:
          virtualDisplayProjectionMode ?? this.virtualDisplayProjectionMode,
      muteHostSpeakers: muteHostSpeakers ?? this.muteHostSpeakers,
      bypassLocalProxy: bypassLocalProxy ?? this.bypassLocalProxy,
      screenOrientationMode:
          screenOrientationMode ?? this.screenOrientationMode,
      fileTransferMaxSizeMb:
          fileTransferMaxSizeMb ?? this.fileTransferMaxSizeMb,
      toolbarLayoutStyle: toolbarLayoutStyle ?? this.toolbarLayoutStyle,
      floatingBubbleOpacity:
          floatingBubbleOpacity ?? this.floatingBubbleOpacity,
      floatingBubbleAlignX: floatingBubbleAlignX ?? this.floatingBubbleAlignX,
      floatingBubbleAlignY: floatingBubbleAlignY ?? this.floatingBubbleAlignY,
      autoSwitchScenario: autoSwitchScenario ?? this.autoSwitchScenario,
      scenarioActions: scenarioActions ?? this.scenarioActions,
      appScenarioMappings: appScenarioMappings ?? this.appScenarioMappings,
      peerPreviewLiveScreen:
          peerPreviewLiveScreen ?? this.peerPreviewLiveScreen,
      customKeyCombos: resetCustomKeyCombos
          ? null
          : (customKeyCombos ?? this.customKeyCombos),
      gameOverlayEnabled: gameOverlayEnabled ?? this.gameOverlayEnabled,
      gameOverlayOpacity: gameOverlayOpacity ?? this.gameOverlayOpacity,
      gameOverlayPresetId: gameOverlayPresetId ?? this.gameOverlayPresetId,
      gameKeyItems: resetGameKeyItems
          ? null
          : (gameKeyItems ?? this.gameKeyItems),
      enableNotificationMirroring:
          enableNotificationMirroring ?? this.enableNotificationMirroring,
      notificationHistoryLimit:
          notificationHistoryLimit ?? this.notificationHistoryLimit,
      autoExtractOtp: autoExtractOtp ?? this.autoExtractOtp,
      allowRemoteControl: allowRemoteControl ?? this.allowRemoteControl,
      formFactorOverride: formFactorOverride ?? this.formFactorOverride,
      foldableDefaultDockTab:
          foldableDefaultDockTab ?? this.foldableDefaultDockTab,
      foldableAutoTabletopDock:
          foldableAutoTabletopDock ?? this.foldableAutoTabletopDock,
      foldableSquareBottomDock:
          foldableSquareBottomDock ?? this.foldableSquareBottomDock,
      tabletShortcutBarEnabled:
          tabletShortcutBarEnabled ?? this.tabletShortcutBarEnabled,
      tabletDockPlacement: tabletDockPlacement ?? this.tabletDockPlacement,
      tabletLeftWingAlignY: tabletLeftWingAlignY ?? this.tabletLeftWingAlignY,
      tabletRightWingAlignY:
          tabletRightWingAlignY ?? this.tabletRightWingAlignY,
      mapCmdToCtrlOnRemote: mapCmdToCtrlOnRemote ?? this.mapCmdToCtrlOnRemote,
      backgroundSessionPolicy:
          backgroundSessionPolicy ?? this.backgroundSessionPolicy,
      languageCode: languageCode ?? this.languageCode,
      settingsSchemaVersion:
          settingsSchemaVersion ?? this.settingsSchemaVersion,
    );
  }

  Map<String, dynamic> toJson() => {
    'controlMode': controlMode.index,
    'nativeWindowsTouch': nativeWindowsTouch,
    'directTouchDragMode': directTouchDragMode,
    'autoGameDirectTouch': autoGameDirectTouch,
    'autoGameRelativeMouse': autoGameRelativeMouse,
    'cursorSensitivity': cursorSensitivity,
    'precisionMagnifierEnabled': precisionMagnifierEnabled,
    'showPrecisionMousePad': showPrecisionMousePad,
    'mousePadAlignX': mousePadAlignX,
    'mousePadAlignY': mousePadAlignY,
    'pinchZoomEnabled': pinchZoomEnabled,
    'autoShowIme': autoShowIme,
    'preferredKeyboardType': preferredKeyboardType.index,
    'allowHostTabletKeyboard': allowHostTabletKeyboard,
    'enableHaptics': enableHaptics,
    'scrollSensitivity': scrollSensitivity,
    'reverseScrollDirection': reverseScrollDirection,
    'desiredWidth': desiredWidth,
    'desiredHeight': desiredHeight,
    'desiredFps': desiredFps,
    'desiredBitrateKbps': desiredBitrateKbps,
    'autoBitrate': autoBitrate,
    'codecPref': codecPref.index,
    'enableHdr': enableHdr,
    'enableYuv444': enableYuv444,
    'enableAudio': enableAudio,
    'enableVirtualMic': enableVirtualMic,
    'enableEncryption': enableEncryption,
    'relayOnly': relayOnly,
    'osdLevel': osdLevel.index,
    'osdAlignX': osdAlignX,
    'osdAlignY': osdAlignY,
    'edgeRailFolded': edgeRailFolded,
    'mousePadCollapsed': mousePadCollapsed,
    'pointerCaptureEnabled': pointerCaptureEnabled,
    'autoPrivacyScreen': autoPrivacyScreen,
    'manualScenarioId': manualScenarioId,
    'themePreference': themePreference.index,
    'sharedClipboardEnabled': sharedClipboardEnabled,
    'fileTransferEnabled': fileTransferEnabled,
    'fileTransferThreads': fileTransferThreads,
    'fileTransferBandwidthProfileMode': fileTransferBandwidthProfileMode,
    'fileTransferBufferSizeKb': fileTransferBufferSizeKb,
    'fileTransferWindowScale': fileTransferWindowScale,
    'fileTransferMultiThreadMinMb': fileTransferMultiThreadMinMb,
    'keyboardOpacity': keyboardOpacity,
    'signalingServerUrl': signalingServerUrl,
    'preferTailscale': preferTailscale,
    'stunServerUrls': stunServerUrls,
    'turnServerUrls': turnServerUrls,
    'turnUsername': turnUsername,
    'enableConnectionDiagnostics': enableConnectionDiagnostics,
    'enableVirtualDisplay': enableVirtualDisplay,
    'virtualDisplayMatchDeviceScreen': virtualDisplayMatchDeviceScreen,
    'virtualDisplayAutoOrientation': virtualDisplayAutoOrientation,
    'virtualDisplayDpiPercent': virtualDisplayDpiPercent,
    'virtualDisplayOrientation': virtualDisplayOrientation,
    'virtualDisplayProjectionMode': virtualDisplayProjectionMode,
    'muteHostSpeakers': muteHostSpeakers,
    'bypassLocalProxy': bypassLocalProxy,
    'screenOrientationMode': screenOrientationMode,
    'fileTransferMaxSizeMb': fileTransferMaxSizeMb,
    'toolbarLayoutStyle': toolbarLayoutStyle.index,
    'floatingBubbleOpacity': floatingBubbleOpacity,
    'floatingBubbleAlignX': floatingBubbleAlignX,
    'floatingBubbleAlignY': floatingBubbleAlignY,
    'autoSwitchScenario': autoSwitchScenario,
    'scenarioActions': scenarioActions,
    'appScenarioMappings': appScenarioMappings,
    'peerPreviewLiveScreen': peerPreviewLiveScreen,
    if (customKeyCombos != null)
      'customKeyCombos': customKeyCombos!.map((c) => c.toJson()).toList(),
    'gameOverlayEnabled': gameOverlayEnabled,
    'gameOverlayOpacity': gameOverlayOpacity,
    'gameOverlayPresetId': gameOverlayPresetId,
    if (gameKeyItems != null)
      'gameKeyItems': gameKeyItems!.map((k) => k.toJson()).toList(),
    'enableNotificationMirroring': enableNotificationMirroring,
    'notificationHistoryLimit': notificationHistoryLimit,
    'autoExtractOtp': autoExtractOtp,
    'allowRemoteControl': allowRemoteControl,
    'formFactorOverride': formFactorOverride.index,
    'foldableDefaultDockTab': foldableDefaultDockTab.index,
    'foldableAutoTabletopDock': foldableAutoTabletopDock,
    'foldableSquareBottomDock': foldableSquareBottomDock,
    'tabletShortcutBarEnabled': tabletShortcutBarEnabled,
    'tabletDockPlacement': tabletDockPlacement.index,
    'tabletLeftWingAlignY': tabletLeftWingAlignY,
    'tabletRightWingAlignY': tabletRightWingAlignY,
    'mapCmdToCtrlOnRemote': mapCmdToCtrlOnRemote,
    'backgroundSessionPolicy': backgroundSessionPolicy.index,
    'languageCode': languageCode,
    'settingsSchemaVersion': settingsSchemaVersion,
  };

  factory OsmiumSettings.fromJson(Map<String, dynamic> json) {
    T enumAt<T>(List<T> values, dynamic idx, T fallback) {
      final i = (idx as num?)?.toInt();
      if (i == null || i < 0 || i >= values.length) return fallback;
      return values[i];
    }

    List<String> stringList(dynamic raw) {
      if (raw is! List) return const <String>[];
      return List<String>.unmodifiable(
        raw.map((e) => e?.toString().trim() ?? '').where((s) => s.isNotEmpty),
      );
    }

    final rawSigUrl = (json['signalingServerUrl'] ?? '').toString().trim();
    final sigUrl = rawSigUrl.isNotEmpty && isValidSignalingUrl(rawSigUrl)
        ? normalizeSignalingUrl(rawSigUrl)
        : OsmiumConstants.defaultSignalingUrl;
    final schemaVer = (json['settingsSchemaVersion'] as num?)?.toInt() ?? 1;
    // Schema v1 defaulted autoShowIme=false; migrate once to true on v2 so
    // tapping text inputs in Touch Mode immediately pops up the keyboard.
    final resolvedAutoShowIme = schemaVer < 2
        ? true
        : (json['autoShowIme'] != false);
    // Schema v1/v2 users who previously turned on Windows PT_TOUCH
    // (nativeWindowsTouch=true) hit cursor-hiding and broken Unity/Unreal game
    // interactions. Migrate once to Hardware HID Direct Touch (false) on v3
    // while preserving explicit user opt-in in schema v3+.
    final resolvedNativeWindowsTouch = schemaVer < 3
        ? false
        : (json['nativeWindowsTouch'] == true);
    final resolvedAutoGameDirectTouch = schemaVer < 3
        ? true
        : (json['autoGameDirectTouch'] != false);
    // Schema v1-v3 defaulted enableNotificationMirroring=false; migrate once to true on v4
    // so bidirectional PC <-> Phone notifications (Codex, Antigravity, IM, OTP) work out of the box.
    final resolvedEnableNotificationMirroring = schemaVer < 4
        ? true
        : (json['enableNotificationMirroring'] != false);
    // A missing field means an older saved settings blob. Keep its historical
    // Chinese UI instead of changing an existing installation to system mode.
    final rawLanguageCode = (json.containsKey('languageCode')
            ? json['languageCode']
            : 'zh-CN')
        .toString()
        .trim();
    final normalizedLanguageCode = rawLanguageCode.toLowerCase();
    final resolvedLanguageCode = normalizedLanguageCode == 'system'
        ? 'system'
        : (normalizedLanguageCode.startsWith('en')
              ? 'en-US'
              : (normalizedLanguageCode.startsWith('zh') ? 'zh-CN' : 'en-US'));

    return OsmiumSettings(
      controlMode: enumAt(
        ControlMode.values,
        json['controlMode'],
        ControlMode.directTouch,
      ),
      nativeWindowsTouch: resolvedNativeWindowsTouch,
      directTouchDragMode: json['directTouchDragMode'] == true,
      autoGameDirectTouch: resolvedAutoGameDirectTouch,
      autoGameRelativeMouse: json['autoGameRelativeMouse'] != false,
      cursorSensitivity:
          (json['cursorSensitivity'] as num?)?.toDouble() ?? 1.15,
      precisionMagnifierEnabled: json['precisionMagnifierEnabled'] != false,
      showPrecisionMousePad: json['showPrecisionMousePad'] != false,
      mousePadAlignX: ((json['mousePadAlignX'] as num?)?.toDouble() ?? -0.92)
          .clamp(-1.0, 1.0),
      mousePadAlignY: ((json['mousePadAlignY'] as num?)?.toDouble() ?? 0.72)
          .clamp(-1.0, 1.0),
      pinchZoomEnabled: json['pinchZoomEnabled'] != false,
      autoShowIme: resolvedAutoShowIme,
      preferredKeyboardType: enumAt(
        PreferredKeyboardType.values,
        json['preferredKeyboardType'],
        PreferredKeyboardType.systemIme,
      ),
      allowHostTabletKeyboard: json['allowHostTabletKeyboard'] == true,
      enableHaptics: json['enableHaptics'] != false,
      scrollSensitivity:
          ((json['scrollSensitivity'] as num?)?.toDouble() ?? 1.0).clamp(
            0.4,
            2.5,
          ),
      reverseScrollDirection: json['reverseScrollDirection'] == true,
      desiredWidth: (json['desiredWidth'] as num?)?.toInt() ?? 1920,
      desiredHeight: (json['desiredHeight'] as num?)?.toInt() ?? 1080,
      desiredFps: ((json['desiredFps'] as num?)?.toInt() ?? 60).clamp(
        OsmiumConstants.minStreamFps,
        OsmiumConstants.maxStreamFps,
      ),
      desiredBitrateKbps:
          (json['desiredBitrateKbps'] as num?)?.toInt() ?? 12000,
      autoBitrate: json['autoBitrate'] != false,
      codecPref: enumAt(
        VideoCodecPref.values,
        json['codecPref'],
        VideoCodecPref.auto,
      ),
      enableHdr: json['enableHdr'] == true,
      enableYuv444: json['enableYuv444'] == true,
      enableAudio: json['enableAudio'] != false,
      enableVirtualMic: json['enableVirtualMic'] == true,
      enableEncryption: json['enableEncryption'] != false,
      relayOnly: json['relayOnly'] == true,
      osdLevel: enumAt(OsdLevel.values, json['osdLevel'], OsdLevel.compact),
      osdAlignX: ((json['osdAlignX'] as num?)?.toDouble() ?? 1.0).clamp(
        -1.0,
        1.0,
      ),
      osdAlignY: ((json['osdAlignY'] as num?)?.toDouble() ?? 1.0).clamp(
        -1.0,
        1.0,
      ),
      edgeRailFolded: json['edgeRailFolded'] == true,
      mousePadCollapsed: json['mousePadCollapsed'] == true,
      pointerCaptureEnabled: json['pointerCaptureEnabled'] == true,
      autoPrivacyScreen: json['autoPrivacyScreen'] == true,
      manualScenarioId: (json['manualScenarioId'] ?? '').toString().trim(),
      themePreference: enumAt(
        ThemePreference.values,
        json['themePreference'],
        ThemePreference.system,
      ),
      sharedClipboardEnabled: json['sharedClipboardEnabled'] != false,
      fileTransferEnabled: json['fileTransferEnabled'] != false,
      fileTransferThreads: ((json['fileTransferThreads'] as num?)?.toInt() ?? 0)
          .clamp(0, 12),
      fileTransferBandwidthProfileMode:
          ((json['fileTransferBandwidthProfileMode'] as num?)?.toInt() ?? 0)
              .clamp(0, 2),
      fileTransferBufferSizeKb:
          ((json['fileTransferBufferSizeKb'] as num?)?.toInt() ?? 256).clamp(
            64,
            1024,
          ),
      fileTransferWindowScale:
          ((json['fileTransferWindowScale'] as num?)?.toInt() ?? 0).clamp(0, 2),
      fileTransferMultiThreadMinMb:
          ((json['fileTransferMultiThreadMinMb'] as num?)?.toInt() ?? 0).clamp(
            0,
            32,
          ),
      keyboardOpacity: ((json['keyboardOpacity'] as num?)?.toDouble() ?? 0.78)
          .clamp(0.35, 1.0),
      signalingServerUrl: sigUrl,
      preferTailscale: json['preferTailscale'] != false,
      stunServerUrls: stringList(json['stunServerUrls'])
          .where(isStunServerUrl)
          .toList(growable: false),
      turnServerUrls: stringList(json['turnServerUrls'])
          .where(isTurnServerUrl)
          .toList(growable: false),
      turnUsername: (json['turnUsername'] ?? '').toString().trim(),
      enableConnectionDiagnostics: json['enableConnectionDiagnostics'] != false,
      enableVirtualDisplay: json['enableVirtualDisplay'] == true,
      virtualDisplayMatchDeviceScreen:
          json['virtualDisplayMatchDeviceScreen'] != false,
      virtualDisplayAutoOrientation:
          json['virtualDisplayAutoOrientation'] != false,
      virtualDisplayDpiPercent:
          ((json['virtualDisplayDpiPercent'] as num?)?.toInt() ?? 125).clamp(
            100,
            350,
          ),
      virtualDisplayOrientation:
          ((json['virtualDisplayOrientation'] as num?)?.toInt() ?? 0).clamp(
            0,
            3,
          ),
      virtualDisplayProjectionMode:
          ((json['virtualDisplayProjectionMode'] as num?)?.toInt() ?? 0).clamp(
            0,
            3,
          ),
      muteHostSpeakers: json['muteHostSpeakers'] != false,
      bypassLocalProxy: json['bypassLocalProxy'] != false,
      screenOrientationMode:
          ((json['screenOrientationMode'] as num?)?.toInt() ?? 2).clamp(0, 2),
      fileTransferMaxSizeMb:
          ((json['fileTransferMaxSizeMb'] as num?)?.toInt() ?? 0).clamp(
            0,
            65535,
          ),
      toolbarLayoutStyle: enumAt(
        ToolbarLayoutStyle.values,
        json['toolbarLayoutStyle'],
        ToolbarLayoutStyle.floatingBubble,
      ),
      floatingBubbleOpacity:
          ((json['floatingBubbleOpacity'] as num?)?.toDouble() ?? 0.82).clamp(
            0.25,
            1.0,
          ),
      floatingBubbleAlignX:
          ((json['floatingBubbleAlignX'] as num?)?.toDouble() ?? 0.94).clamp(
            -1.0,
            1.0,
          ),
      floatingBubbleAlignY:
          ((json['floatingBubbleAlignY'] as num?)?.toDouble() ?? 0.55).clamp(
            -1.0,
            1.0,
          ),
      autoSwitchScenario: json['autoSwitchScenario'] != false,
      scenarioActions: _parseScenarioActions(json['scenarioActions']),
      appScenarioMappings: _parseAppScenarioMappings(
        json['appScenarioMappings'],
      ),
      peerPreviewLiveScreen: json['peerPreviewLiveScreen'] != false,
      customKeyCombos: _parseCustomKeyCombos(json['customKeyCombos']),
      gameOverlayEnabled: json['gameOverlayEnabled'] == true,
      gameOverlayOpacity:
          ((json['gameOverlayOpacity'] as num?)?.toDouble() ?? 0.62).clamp(
            0.15,
            1.0,
          ),
      gameOverlayPresetId: (json['gameOverlayPresetId'] ?? GameKeyPresets.fps)
          .toString(),
      gameKeyItems: _parseGameKeyItems(json['gameKeyItems']),
      enableNotificationMirroring: resolvedEnableNotificationMirroring,
      notificationHistoryLimit:
          ((json['notificationHistoryLimit'] as num?)?.toInt() ?? 200).clamp(
            20,
            500,
          ),
      autoExtractOtp: json['autoExtractOtp'] != false,
      allowRemoteControl: json['allowRemoteControl'] == true,
      formFactorOverride: enumAt(
        FormFactorOverride.values,
        json['formFactorOverride'],
        FormFactorOverride.auto,
      ),
      foldableDefaultDockTab: enumAt(
        FoldDockTab.values,
        json['foldableDefaultDockTab'],
        FoldDockTab.keyboard,
      ),
      foldableAutoTabletopDock: json['foldableAutoTabletopDock'] != false,
      foldableSquareBottomDock: json['foldableSquareBottomDock'] != false,
      tabletShortcutBarEnabled: json['tabletShortcutBarEnabled'] != false,
      tabletDockPlacement: enumAt(
        TabletDockPlacement.values,
        json['tabletDockPlacement'],
        TabletDockPlacement.dualThumbSides,
      ),
      tabletLeftWingAlignY:
          ((json['tabletLeftWingAlignY'] as num?)?.toDouble() ?? 0.26).clamp(
            -0.85,
            0.85,
          ),
      tabletRightWingAlignY:
          ((json['tabletRightWingAlignY'] as num?)?.toDouble() ?? 0.26).clamp(
            -0.85,
            0.85,
          ),
      mapCmdToCtrlOnRemote: json['mapCmdToCtrlOnRemote'] != false,
      backgroundSessionPolicy: enumAt(
        BackgroundSessionPolicy.values,
        json['backgroundSessionPolicy'],
        BackgroundSessionPolicy.grace15s,
      ),
      languageCode: resolvedLanguageCode,
      settingsSchemaVersion: 4,
    );
  }

  static List<CustomKeyCombo>? _parseCustomKeyCombos(dynamic raw) {
    if (raw is! List) return null;
    final out = <CustomKeyCombo>[];
    for (final item in raw) {
      if (item is Map<String, dynamic>) {
        final combo = CustomKeyCombo.fromJson(item);
        if (combo.isValid) out.add(combo);
      } else if (item is Map) {
        final combo = CustomKeyCombo.fromJson(Map<String, dynamic>.from(item));
        if (combo.isValid) out.add(combo);
      }
    }
    return List<CustomKeyCombo>.unmodifiable(out);
  }

  static List<GameKeyItem>? _parseGameKeyItems(dynamic raw) {
    if (raw is! List) return null;
    final out = <GameKeyItem>[];
    for (final item in raw) {
      if (item is Map<String, dynamic>) {
        out.add(GameKeyItem.fromJson(item));
      } else if (item is Map) {
        out.add(GameKeyItem.fromJson(Map<String, dynamic>.from(item)));
      }
    }
    return out.isEmpty ? null : List<GameKeyItem>.unmodifiable(out);
  }

  static Map<String, List<String>> _parseScenarioActions(dynamic raw) {
    if (raw is! Map) return const <String, List<String>>{};
    final out = <String, List<String>>{};
    for (final entry in raw.entries) {
      final key = entry.key.toString().trim().toLowerCase();
      if (key.isEmpty || entry.value is! List) continue;
      final list = (entry.value as List)
          .map((e) => e?.toString().trim() ?? '')
          .where((s) => s.isNotEmpty)
          .toList(growable: false);
      if (list.isNotEmpty) out[key] = List<String>.unmodifiable(list);
    }
    return Map<String, List<String>>.unmodifiable(out);
  }

  static Map<String, String> _parseAppScenarioMappings(dynamic raw) {
    if (raw is! Map) return const <String, String>{};
    final out = <String, String>{};
    for (final entry in raw.entries) {
      final k = entry.key.toString().trim().toLowerCase();
      final v = entry.value?.toString().trim().toLowerCase() ?? '';
      if (k.isNotEmpty && v.isNotEmpty) out[k] = v;
    }
    return Map<String, String>.unmodifiable(out);
  }
}
