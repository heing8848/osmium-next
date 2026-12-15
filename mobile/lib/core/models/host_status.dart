import 'dart:typed_data';
import 'dart:ui' show Rect;

class HostDisplayDto {
  const HostDisplayDto({
    required this.index,
    required this.width,
    required this.height,
    required this.refreshRate,
    required this.isPrimary,
    required this.name,
    required this.deviceName,
  });

  final int index;
  final int width;
  final int height;
  final int refreshRate;
  final bool isPrimary;
  final String name;
  final String deviceName;

  factory HostDisplayDto.fromJson(Map<String, dynamic> json) {
    return HostDisplayDto(
      index: (json['index'] as num?)?.toInt() ?? 0,
      width: (json['width'] as num?)?.toInt() ?? 1920,
      height: (json['height'] as num?)?.toInt() ?? 1080,
      refreshRate: (json['refreshRate'] as num?)?.toInt() ?? 60,
      isPrimary: json['isPrimary'] == true,
      name: (json['name'] ?? '').toString(),
      deviceName: (json['deviceName'] ?? '').toString(),
    );
  }
}

class HostSessionStatusDto {
  const HostSessionStatusDto({
    this.activeDisplayIndex = 0,
    this.nativeWidth = 1920,
    this.nativeHeight = 1080,
    this.streamWidth = 1920,
    this.streamHeight = 1080,
    this.fps = 60,
    this.hostHdrEnabled = false,
    this.hdr = false,
    this.yuv444 = false,
    this.mouseMode = 0,
    this.virtualMouseEngaged = false,
    this.virtualMouseHardware = false,
    this.virtualKeyboardHardware = false,
    this.smartFullscreenEngaged = false,
    this.virtualSpeakerActive = false,
    this.virtualMicActive = false,
    this.allowPrivacyScreen = false,
    this.privacyScreenActive = false,
    this.screenLocked = false,
    this.credentialPromptActive = false,
    this.authPromptKind = 'none',
    this.lockScreenPrefersPin = false,
    this.helloFaceSuppressed = false,
    this.touchInput = false,
    this.hasUsbIpDriver = false,
    this.hasVirtualDisplayDriver = false,
    this.allowRemoteDriverMgmt = false,
    this.virtualDisplayActive = false,
    this.virtualDisplayPrimary = false,
    this.virtualDisplayProjectionMode = 0,
    this.virtualDisplayDpiPercent = 100,
    this.virtualDisplayOrientation = 0,
    this.virtualDisplayDevice = '',
    this.lastAction = '',
    this.lastActionSeq = 0,
    this.blockedOverlayProcess = '',
    this.blockedOverlaySeq = 0,
    this.hasImeState = false,
    this.imeChineseMode = false,
    this.imeNativePunctuation = false,
    this.imeCapsLock = false,
    this.imeLangTag = 'en-US',
    this.displays = const [],
  });

  final int activeDisplayIndex;
  final int nativeWidth;
  final int nativeHeight;
  final int streamWidth;
  final int streamHeight;
  final int fps;
  final bool hostHdrEnabled;
  final bool hdr;
  final bool yuv444;
  final int mouseMode;
  final bool virtualMouseEngaged;
  final bool virtualMouseHardware;
  final bool virtualKeyboardHardware;
  final bool smartFullscreenEngaged;
  final bool virtualSpeakerActive;
  final bool virtualMicActive;
  final bool allowPrivacyScreen;
  final bool privacyScreenActive;
  final bool screenLocked;
  final bool credentialPromptActive;
  final String authPromptKind;
  final bool lockScreenPrefersPin;
  final bool helloFaceSuppressed;

  bool get hasAuthPrompt =>
      screenLocked || credentialPromptActive || authPromptKind != 'none';

  /// The host injects Windows touch input (protocol `InputTouch`); older
  /// hosts only take mouse events.
  final bool touchInput;
  final bool hasUsbIpDriver;
  final bool hasVirtualDisplayDriver;
  final bool allowRemoteDriverMgmt;
  final bool virtualDisplayActive;
  final bool virtualDisplayPrimary;
  final int virtualDisplayProjectionMode;
  final int virtualDisplayDpiPercent;
  final int virtualDisplayOrientation;
  final String virtualDisplayDevice;
  final String lastAction;
  final int lastActionSeq;
  final String blockedOverlayProcess;
  final int blockedOverlaySeq;
  final bool hasImeState;
  final bool imeChineseMode;
  final bool imeNativePunctuation;
  final bool imeCapsLock;
  final String imeLangTag;
  final List<HostDisplayDto> displays;

  factory HostSessionStatusDto.fromJson(Map<String, dynamic> json) {
    final rawDisplays = json['displays'];
    final displays = <HostDisplayDto>[];
    if (rawDisplays is List) {
      for (final item in rawDisplays) {
        if (item is Map<String, dynamic>) {
          displays.add(HostDisplayDto.fromJson(item));
        }
      }
    }
    return HostSessionStatusDto(
      activeDisplayIndex: (json['activeDisplayIndex'] as num?)?.toInt() ?? 0,
      nativeWidth: (json['nativeWidth'] as num?)?.toInt() ?? 1920,
      nativeHeight: (json['nativeHeight'] as num?)?.toInt() ?? 1080,
      streamWidth: (json['streamWidth'] as num?)?.toInt() ?? 1920,
      streamHeight: (json['streamHeight'] as num?)?.toInt() ?? 1080,
      fps: (json['fps'] as num?)?.toInt() ?? 60,
      hostHdrEnabled: json['hostHdrEnabled'] == true,
      hdr: json['hdr'] == true,
      yuv444: json['yuv444'] == true,
      mouseMode: (json['mouseMode'] as num?)?.toInt() ?? 0,
      virtualMouseEngaged: json['virtualMouseEngaged'] == true,
      virtualMouseHardware: json['virtualMouseHardware'] == true,
      virtualKeyboardHardware: json['virtualKeyboardHardware'] == true,
      smartFullscreenEngaged: json['smartFullscreenEngaged'] == true,
      virtualSpeakerActive: json['virtualSpeakerActive'] == true,
      virtualMicActive: json['virtualMicActive'] == true,
      allowPrivacyScreen: json['allowPrivacyScreen'] == true,
      privacyScreenActive: json['privacyScreenActive'] == true,
      screenLocked: json['screenLocked'] == true,
      credentialPromptActive: json['credentialPromptActive'] == true,
      authPromptKind: (json['authPromptKind'] ?? 'none').toString(),
      lockScreenPrefersPin: json['lockScreenPrefersPin'] == true,
      helloFaceSuppressed: json['helloFaceSuppressed'] == true,
      touchInput: json['touchInput'] == true,
      hasUsbIpDriver: json['hasUsbIpDriver'] == true,
      hasVirtualDisplayDriver: json['hasVirtualDisplayDriver'] == true,
      allowRemoteDriverMgmt: json['allowRemoteDriverMgmt'] == true,
      virtualDisplayActive: json['virtualDisplayActive'] == true,
      virtualDisplayPrimary: json['virtualDisplayPrimary'] == true,
      virtualDisplayProjectionMode: json['virtualDisplayProjectionMode'] != null
          ? ((json['virtualDisplayProjectionMode'] as num?)?.toInt() ?? 0)
              .clamp(0, 3)
          : (json['virtualDisplayActive'] == true &&
                  json.containsKey('virtualDisplayPrimary') &&
                  json['virtualDisplayPrimary'] == false
              ? 3
              : 0),
      virtualDisplayDpiPercent:
          (json['virtualDisplayDpiPercent'] as num?)?.toInt() ?? 100,
      virtualDisplayOrientation:
          (json['virtualDisplayOrientation'] as num?)?.toInt() ?? 0,
      virtualDisplayDevice: (json['virtualDisplayDevice'] ?? '').toString(),
      lastAction: (json['lastAction'] ?? '').toString(),
      lastActionSeq: (json['lastActionSeq'] as num?)?.toInt() ?? 0,
      blockedOverlayProcess: (json['blockedOverlayProcess'] ?? '').toString(),
      blockedOverlaySeq: (json['blockedOverlaySeq'] as num?)?.toInt() ?? 0,
      hasImeState: json.containsKey('imeChineseMode') ||
          json.containsKey('imeLangTag'),
      imeChineseMode: json['imeChineseMode'] == true,
      imeNativePunctuation: json['imeNativePunctuation'] == true,
      imeCapsLock: json['imeCapsLock'] == true,
      imeLangTag: (json['imeLangTag'] ?? 'en-US').toString(),
      displays: displays,
    );
  }
}

/// Which control has keyboard focus on the host; protocol
/// `HostTextFocusPayload`, native event 6.
class HostTextFocus {
  const HostTextFocus({this.active = false, this.serial = 0, this.caret});

  static const none = HostTextFocus();

  /// An editable control has keyboard focus.
  final bool active;

  /// Moves whenever focus lands on another control.
  final int serial;

  /// The caret (or the field), normalized to the streamed display.
  final Rect? caret;

  static HostTextFocus? fromBytes(Uint8List bytes) {
    if (bytes.length < 20) return null;
    final data = ByteData.sublistView(bytes);
    return HostTextFocus(
      active: data.getUint8(0) != 0,
      serial: data.getUint16(2, Endian.little),
      caret: data.getUint8(1) != 0
          ? Rect.fromLTWH(
              data.getFloat32(4, Endian.little),
              data.getFloat32(8, Endian.little),
              data.getFloat32(12, Endian.little),
              data.getFloat32(16, Endian.little),
            )
          : null,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is HostTextFocus &&
      other.active == active &&
      other.serial == serial &&
      other.caret == caret;

  @override
  int get hashCode => Object.hash(active, serial, caret);
}

/// Protocol `TouchPhase` order, offset by one on the wire.
enum TouchPhase { down, move, up, cancel }

/// One finger in an `InputTouch` frame; [x] and [y] are normalized to the
/// streamed display.
class TouchContact {
  const TouchContact({
    required this.id,
    required this.phase,
    required this.x,
    required this.y,
  });

  static const maxContacts = 10;
  static const byteSize = 12;

  /// 0..9, stable while the finger stays down.
  final int id;
  final TouchPhase phase;
  final double x;
  final double y;
}

class SessionStatsSnapshot {
  const SessionStatsSnapshot({
    this.fps = 0,
    this.rttMs = 0,
    this.bitrateKbps = 0,
    this.packetLossPercent = 0.0,
    this.decodeTimeMs = 0.0,
    this.videoWidth = 0,
    this.videoHeight = 0,
    this.codecId = 0,
    this.colorFlags = 0,
    this.transportRoute = 0,
    this.receivedFrames = 0,
    this.droppedFrames = 0,
    this.firstFrameRendered = false,
    this.sessionActive = false,
    this.pendingInputCount = 0,
    this.lastInputAckAgeMs = 0,
    this.inputActionsSubmitted = 0,
    this.inputActionsAcked = 0,
    this.surfaceBufferWidth = 0,
    this.surfaceBufferHeight = 0,
    this.cropLeft = 0,
    this.cropTop = 0,
    this.cropWidth = 0,
    this.cropHeight = 0,
  });

  final int fps;
  final int rttMs;
  final int bitrateKbps;
  final double packetLossPercent;
  final double decodeTimeMs;
  final int videoWidth;
  final int videoHeight;
  final int codecId;
  final int colorFlags;
  final int transportRoute;
  final int receivedFrames;
  final int droppedFrames;
  final bool firstFrameRendered;
  final bool sessionActive;
  final int pendingInputCount;
  final int lastInputAckAgeMs;
  final int inputActionsSubmitted;
  final int inputActionsAcked;
  final int surfaceBufferWidth;
  final int surfaceBufferHeight;
  final int cropLeft;
  final int cropTop;
  final int cropWidth;
  final int cropHeight;

  String get routeLabel => switch (transportRoute) {
    1 => 'LAN',
    2 => 'IPv6',
    3 => 'P2P',
    4 => 'Relay',
    5 => 'Tailscale',
    _ => '--',
  };

  String get codecLabel => switch (codecId) {
    1 => 'H.264',
    2 => 'HEVC',
    3 => 'AV1',
    _ => '--',
  };

  bool get isHdr => (colorFlags & 0x01) != 0;
  bool get isYuv444 => (colorFlags & 0x02) != 0;
}

enum MobileConnectionStage {
  idle,
  signaling,
  iceGathering,
  iceConnectivity,
  candidateSelected,
  turnRelay,
  cloudRelay,
  authenticated,
  connected,
  failed,
}

class MobileConnectionDiagnostics {
  const MobileConnectionDiagnostics({
    this.stage = MobileConnectionStage.idle,
    this.selectedRoute = '',
    this.selectedEndpoint = '',
    this.localCandidatesCount = 0,
    this.remoteCandidatesCount = 0,
    this.hasTailscaleCandidate = false,
    this.failureStage,
    this.failureReason = '',
  });

  final MobileConnectionStage stage;
  final String selectedRoute;
  final String selectedEndpoint;
  final int localCandidatesCount;
  final int remoteCandidatesCount;
  final bool hasTailscaleCandidate;
  final MobileConnectionStage? failureStage;
  final String failureReason;

  static final RegExp _querySecretPattern = RegExp(
    r'([?&](?:token|ltoken|password|passwd|secret|credential)=)[^&\s]+',
    caseSensitive: false,
  );
  static final RegExp _userInfoPattern = RegExp(
    r'((?:ws|wss|http|https|turn|turns|stun|stuns)://)[^/\s@]+@',
    caseSensitive: false,
  );

  static String sanitize(String raw) {
    if (raw.isEmpty) return '';
    return raw
        .replaceAllMapped(_querySecretPattern, (m) => '${m.group(1)}[REDACTED]')
        .replaceAllMapped(_userInfoPattern, (m) => '${m.group(1)}[REDACTED]@');
  }

  static String stageLabel(MobileConnectionStage s) => switch (s) {
    MobileConnectionStage.idle => '空闲',
    MobileConnectionStage.signaling => '信令握手',
    MobileConnectionStage.iceGathering => '候选收集',
    MobileConnectionStage.iceConnectivity => '直连探测',
    MobileConnectionStage.candidateSelected => '直连就绪',
    MobileConnectionStage.turnRelay => 'TURN中继',
    MobileConnectionStage.cloudRelay => 'WSS中继',
    MobileConnectionStage.authenticated => '隧道鉴权',
    MobileConnectionStage.connected => '流媒体已通',
    MobileConnectionStage.failed => '连接失败',
  };

  MobileConnectionDiagnostics copyWith({
    MobileConnectionStage? stage,
    String? selectedRoute,
    String? selectedEndpoint,
    int? localCandidatesCount,
    int? remoteCandidatesCount,
    bool? hasTailscaleCandidate,
    MobileConnectionStage? failureStage,
    String? failureReason,
  }) {
    return MobileConnectionDiagnostics(
      stage: stage ?? this.stage,
      selectedRoute: selectedRoute ?? this.selectedRoute,
      selectedEndpoint: selectedEndpoint != null
          ? sanitize(selectedEndpoint)
          : this.selectedEndpoint,
      localCandidatesCount: localCandidatesCount ?? this.localCandidatesCount,
      remoteCandidatesCount:
          remoteCandidatesCount ?? this.remoteCandidatesCount,
      hasTailscaleCandidate:
          hasTailscaleCandidate ?? this.hasTailscaleCandidate,
      failureStage: failureStage ?? this.failureStage,
      failureReason: failureReason != null
          ? sanitize(failureReason)
          : this.failureReason,
    );
  }

  String get summaryLine {
    final routePart = selectedRoute.isNotEmpty ? ' · $selectedRoute' : '';
    final tsPart = hasTailscaleCandidate ? ' · TS候选' : '';
    final candPart = (localCandidatesCount > 0 || remoteCandidatesCount > 0)
        ? ' · 候选$localCandidatesCount/$remoteCandidatesCount'
        : '';
    if (stage == MobileConnectionStage.failed && failureStage != null) {
      return '失败(${stageLabel(failureStage!)}): $failureReason';
    }
    return '${stageLabel(stage)}$routePart$tsPart$candPart';
  }
}
