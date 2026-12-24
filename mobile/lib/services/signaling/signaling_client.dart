import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart' as crypto;
import 'package:shared_preferences/shared_preferences.dart';

import '../../core/constants/osmium_constants.dart';
import '../../core/models/account_models.dart';
import '../../core/models/device_identity.dart';
import '../../core/utils/platform_info.dart';
import '../../main.dart' show OsmiumHttpOverrides;

enum SignalingConnectionState { disconnected, connecting, connected }

class ConnectChallengeEvent {
  const ConnectChallengeEvent({
    required this.sessionId,
    required this.hostDeviceId,
    required this.hostName,
    required this.hostPublicKeyBase64,
    required this.hostChallengeNonceBase64,
    required this.enableEncryption,
    this.encryptionRequired = false,
    this.relayOnly = false,
    this.sameAccountAuthSecret,
    required this.stunHost,
    required this.stunPort,
  });

  final String sessionId;
  final String hostDeviceId;
  final String hostName;
  final String hostPublicKeyBase64;
  final String hostChallengeNonceBase64;
  final bool enableEncryption;
  final bool encryptionRequired;
  final bool relayOnly;
  final String? sameAccountAuthSecret;
  final String stunHost;
  final int stunPort;
}

class VersionCheckResultEvent {
  const VersionCheckResultEvent({
    required this.sessionId,
    required this.compatible,
    required this.code,
    required this.clientVersion,
    required this.hostVersion,
    required this.reason,
  });

  final String sessionId;
  final bool compatible;
  final String code;
  final String clientVersion;
  final String hostVersion;
  final String reason;
}

class BridgeReadyEvent {
  const BridgeReadyEvent({
    required this.sessionId,
    required this.peerDeviceId,
    required this.candidatesJson,
    this.audioCandidatesJson = '[]',
    required this.stunHost,
    required this.stunPort,
    required this.relayToken,
    required this.relayPath,
    this.audioRelayToken = '',
    this.audioRelayPath = '/relay-audio',
    this.kcpEnabled = false,
    this.samePublicNetwork = false,
    this.punchDelayMs = 0,
  });

  final String sessionId;
  final String peerDeviceId;
  final String candidatesJson;
  final String audioCandidatesJson;
  final String stunHost;
  final int stunPort;
  final String relayToken;
  final String relayPath;
  final String audioRelayToken;
  final String audioRelayPath;
  final bool kcpEnabled;
  final bool samePublicNetwork;
  final int punchDelayMs;
}

typedef RelayQueueStatus = ({
  String sessionId,
  String channel,
  int position,
  int total,
});

class RelayNodeInfo {
  const RelayNodeInfo({
    this.label = '',
    this.location = '',
    this.isp = '',
  });

  final String label;
  final String location;
  final String isp;

  static RelayNodeInfo? fromJson(dynamic raw) {
    if (raw is! Map) return null;
    String read(String key) =>
        (raw[key] is String ? raw[key] as String : '').trim();
    final parts = <String>[];
    for (final key in const ['region', 'city']) {
      final v = read(key);
      if (v.isNotEmpty &&
          !parts.any((p) => p.toLowerCase() == v.toLowerCase())) {
        parts.add(v);
      }
    }
    final location = parts.isNotEmpty ? parts.join(' · ') : read('country');
    return RelayNodeInfo(
      label: read('label'),
      location: location,
      isp: read('isp'),
    );
  }
}

class RelayFallbackEvent {
  const RelayFallbackEvent({
    this.routeId = '',
    this.unavailable = false,
    required this.sessionId,
    this.channel = 'video',
    required this.relayToken,
    required this.relayPath,
    this.audioRelayToken = '',
    this.audioRelayPath = '/relay-audio',
    this.node,
  });

  final String routeId;
  final bool unavailable;
  final String sessionId;
  final String channel;
  final String relayToken;
  final String relayPath;
  final String audioRelayToken;
  final String audioRelayPath;
  final RelayNodeInfo? node;
}

class ConnectRejectEvent {
  const ConnectRejectEvent({
    required this.sessionId,
    required this.code,
    required this.reason,
    this.cooldownMs = 0,
    this.challenge,
  });

  final String sessionId;
  final String code;
  final String reason;
  final int cooldownMs;
  final AccountChallengeInfo? challenge;
}

class QuickLaunchStartResponseEvent {
  const QuickLaunchStartResponseEvent({
    required this.requestId,
    required this.hostDeviceId,
    required this.status,
    required this.ok,
    required this.code,
    required this.reason,
    this.pid = 0,
  });

  final String requestId;
  final String hostDeviceId;
  final String status;
  final bool ok;
  final int code;
  final String reason;
  final int pid;
}

class QuickLaunchBrowseEntry {
  const QuickLaunchBrowseEntry({
    required this.name,
    required this.path,
    this.isDrive = false,
  });

  final String name;
  final String path;
  final bool isDrive;

  factory QuickLaunchBrowseEntry.fromJson(Map<String, dynamic> json) {
    return QuickLaunchBrowseEntry(
      name: (json['name'] ?? '').toString(),
      path: (json['path'] ?? '').toString(),
      isDrive: json['isDrive'] == true,
    );
  }
}

class QuickLaunchBrowseResponseEvent {
  const QuickLaunchBrowseResponseEvent({
    required this.requestId,
    required this.hostDeviceId,
    required this.ok,
    required this.code,
    required this.reason,
    this.currentPath = '',
    this.parentPath = '',
    this.directories = const [],
    this.executables = const [],
  });

  final String requestId;
  final String hostDeviceId;
  final bool ok;
  final int code;
  final String reason;
  final String currentPath;
  final String parentPath;
  final List<QuickLaunchBrowseEntry> directories;
  final List<QuickLaunchBrowseEntry> executables;
}

class QuickLaunchValidateResponseEvent {
  const QuickLaunchValidateResponseEvent({
    required this.requestId,
    required this.ok,
    required this.code,
    required this.reason,
    this.iconData = '',
    this.suggestedName = '',
    this.resolvedExePath = '',
    this.directoryPath = '',
    this.needsExeSelection = false,
    this.candidates = const [],
  });

  final String requestId;
  final bool ok;
  final int code;
  final String reason;
  final String iconData;
  final String suggestedName;
  final String resolvedExePath;
  final String directoryPath;
  final bool needsExeSelection;
  final List<QuickLaunchBrowseEntry> candidates;
}

class IncomingQuickLaunchValidateReqEvent {
  const IncomingQuickLaunchValidateReqEvent({
    required this.requestId,
    required this.requesterDeviceId,
    required this.requesterUserId,
    required this.path,
  });

  final String requestId;
  final String requesterDeviceId;
  final String requesterUserId;
  final String path;
}

class IncomingConnectEvent {
  const IncomingConnectEvent({
    required this.sessionId,
    required this.clientDeviceId,
    required this.clientName,
    this.controllerUserId,
    required this.clientPublicKeyBase64,
    required this.enableEncryption,
    this.encryptionRequired = false,
    this.relayOnly = false,
    required this.sameAccountVerified,
    this.sameAccountAuthSecret,
    required this.viewOnlyRequested,
    required this.webrtcRequested,
    required this.candidatesJson,
  });

  final String sessionId;
  final String clientDeviceId;
  final String clientName;
  final String? controllerUserId;
  final String clientPublicKeyBase64;
  final bool enableEncryption;
  final bool encryptionRequired;
  final bool relayOnly;
  final bool sameAccountVerified;
  final String? sameAccountAuthSecret;
  final bool viewOnlyRequested;
  final bool webrtcRequested;
  final String candidatesJson;
}

class IncomingConnectAuthEvent {
  const IncomingConnectAuthEvent({
    required this.sessionId,
    required this.clientDeviceId,
    required this.authTagBase64,
  });

  final String sessionId;
  final String clientDeviceId;
  final String authTagBase64;
}

class DirectIncomingNotification {
  const DirectIncomingNotification({
    required this.requestId,
    required this.senderDeviceId,
    required this.senderDeviceName,
    required this.remoteIp,
    required this.sameAccountVerified,
    required this.payload,
  });

  final String requestId;
  final String senderDeviceId;
  final String senderDeviceName;
  final String remoteIp;
  final bool sameAccountVerified;
  final Map<String, dynamic> payload;
}

class DirectNotifyBroadcastResult {
  const DirectNotifyBroadcastResult({
    required this.deliveredCount,
    required this.attemptedCount,
    required this.deliveredDeviceIds,
    required this.deliveredDeviceNames,
    required this.failureReasons,
  });

  final int deliveredCount;
  final int attemptedCount;
  final List<String> deliveredDeviceIds;
  final List<String> deliveredDeviceNames;
  final List<String> failureReasons;
}

class DirectDiscoveredPeer {
  const DirectDiscoveredPeer({
    required this.deviceId,
    required this.deviceName,
    required this.osVersion,
    required this.allowRemote,
    required this.ip,
    required this.tcpPort,
    required this.sameAccountVerified,
  });

  final String deviceId;
  final String deviceName;
  final String osVersion;
  final bool allowRemote;
  final String ip;
  final int tcpPort;
  final bool sameAccountVerified;
}

class IncomingNotifyPushEvent {
  const IncomingNotifyPushEvent({
    required this.requestId,
    required this.senderDeviceId,
    required this.senderDeviceName,
    required this.payloadJson,
  });

  final String requestId;
  final String senderDeviceId;
  final String senderDeviceName;
  final String payloadJson;
}

class NotifyAckEvent {
  const NotifyAckEvent({
    required this.requestId,
    required this.delivered,
    required this.responderDeviceId,
    required this.reason,
  });

  final String requestId;
  final bool delivered;
  final String responderDeviceId;
  final String reason;
}

class SignalingClient {
  /// session_end reason when the server tore the session down only because the
  /// peer's signaling socket dropped; a direct media path may still be alive.
  static const peerOfflineReason = 'PEER_SIGNALING_OFFLINE';

  /// Consecutive failures before the server counts as unreachable; Windows
  /// `SignalingClient.OfflineFailureThreshold`.
  static const int offlineFailureThreshold = 3;

  WebSocket? _ws;
  Timer? _heartbeatTimer;
  Timer? _reconnectTimer;
  Timer? _registerTimer;
  Timer? _probeTimer;
  bool _running = false;
  bool _connecting = false;
  bool _registered = false;
  bool _accountAuthenticated = false;
  bool _awaitingPong = false;
  int _socketEpoch = 0;
  int _reconnectAttempt = 0;
  int _failures = 0;
  DateTime _lastServerActivityAt = DateTime.fromMillisecondsSinceEpoch(0);
  DateTime _lastPingSentAt = DateTime.fromMillisecondsSinceEpoch(0);

  String _serverUrl = OsmiumConstants.defaultSignalingUrl;
  String _deviceId = '';
  String _deviceSecret = '';
  String _pendingFallbackDeviceSecret = '';
  final String _instanceId = DeviceIdentity.generateDeviceSecret().substring(0, 24);
  String _deviceName = 'Osmium Mobile';
  bool _allowRemote = false;
  String _ltoken = '';
  String _registeredLtoken = '';
  String _lastRegisterDeviceId = '';

  bool encryptionRequired = false;
  bool _guestControllerPolicy = false;
  bool get guestControllerEnabled =>
      state == SignalingConnectionState.connected && _guestControllerPolicy;

  String advertisedStunHost = 'stun.cloudflare.com';
  int advertisedStunPort = 3478;
  SignalingConnectionState _state = SignalingConnectionState.disconnected;

  final _relayChannels = <String, int>{};
  final _relayBitrates = <String, (String, int)>{};
  final _relayQueues = <String, (RelayQueueStatus, DateTime)>{};
  final _relayRoutes = <String, (RelayFallbackEvent, DateTime)>{};
  final _relayProofChecks = <(String, String, String), Completer<bool>>{};
  final _relayQueueCtrl = StreamController<RelayQueueStatus>.broadcast();
  final _relayBitrateCtrl = StreamController<String>.broadcast();
  Stream<RelayQueueStatus> get relayQueueStream => _relayQueueCtrl.stream;
  Stream<String> get relayBitrateStream => _relayBitrateCtrl.stream;

  SignalingConnectionState get state => _state;
  String get serverUrl => _serverUrl;

  static const int defaultDirectPeerPort = 47991;
  static const String _directCachePrefsKey = 'osmium_peer_direct_ips_v1';

  String _lastConnectError = '';
  String get lastConnectError => _lastConnectError;
  bool get isUpstreamGatewayError =>
      _lastConnectError.contains('429') ||
      _lastConnectError.contains('502') ||
      _lastConnectError.contains('503') ||
      _lastConnectError.contains('504');

  ({String userId, String email})? Function()? directSameAccountProvider;
  Future<({bool delivered, String reason})> Function(
    DirectIncomingNotification incoming,
  )? directNotificationHandler;
  String Function(int sinceMs)? directNotifySyncHandler;

  List<Map<String, dynamic>> _buildKnownDirectPeerGossipList(
    String excludeDeviceId,
  ) {
    final myId = DeviceIdentity.normalizeDeviceId(_deviceId);
    final exId = DeviceIdentity.normalizeDeviceId(excludeDeviceId);
    final out = <Map<String, dynamic>>[];
    for (final entry in _directPeerIpCache.entries) {
      final devId = DeviceIdentity.normalizeDeviceId(entry.key);
      if (devId.length < 6 || devId == myId || devId == exId) continue;
      final ips = entry.value
          .where(_isDirectCacheableIp)
          .take(4)
          .toList(growable: false);
      if (ips.isNotEmpty) {
        out.add({'deviceId': devId, 'ips': ips});
      }
      if (out.length >= 16) break;
    }
    return out;
  }

  final Map<String, List<String>> _directPeerIpCache = {};
  final Map<String, _DirectPeerConn> _directSessions = {};
  final _directSessionClosedCtrl = StreamController<String>.broadcast();
  Stream<String> get directSessionClosedStream =>
      _directSessionClosedCtrl.stream;
  final _directDiscoveredPeerCtrl =
      StreamController<DirectDiscoveredPeer>.broadcast();
  Stream<DirectDiscoveredPeer> get directSameAccountPeerDiscoveredStream =>
      _directDiscoveredPeerCtrl.stream;
  ServerSocket? _directTcpServer;
  RawDatagramSocket? _directUdpServer;
  int _activeDirectPeerPort = 0;

  int get activeDirectPeerPort => _activeDirectPeerPort;

  bool hasCachedDirectPeerIps(String targetDeviceId) {
    final norm = DeviceIdentity.normalizeDeviceId(targetDeviceId);
    if (norm.isEmpty) return false;
    final list = _directPeerIpCache[norm];
    return list != null && list.isNotEmpty;
  }

  List<String> getAllCachedDirectPeerIps() {
    final ips = <String>[];
    final seen = <String>{};
    for (final list in _directPeerIpCache.values) {
      for (final ip in list) {
        if (ip.isNotEmpty && seen.add(ip.toLowerCase())) {
          ips.add(ip);
        }
      }
    }
    return ips;
  }

  bool _directRebindScheduled = false;

  void _scheduleDirectListenerRebind() {
    if (_directRebindScheduled || !_running) return;
    _directRebindScheduled = true;
    Future<void>.delayed(const Duration(seconds: 2), () {
      _directRebindScheduled = false;
      if (_running) {
        unawaited(startDirectPeerListener(forceRebind: true));
      }
    });
  }

  /// Starts local TCP 47991 + UDP 47991 direct peer listener on Android
  /// (NectarLink local-first pattern) so Windows PCs can discover this phone on
  /// Wi-Fi/Tailscale and deliver notifications directly with zero cloud dependency.
  /// Pass [port] = 0 in unit tests to bind an ephemeral TCP port cleanly.
  Future<void> startDirectPeerListener({
    int? port,
    bool forceRebind = false,
  }) async {
    if (forceRebind) {
      await stopDirectPeerListener();
    }
    final bindPort = port ?? defaultDirectPeerPort;
    if (_directTcpServer == null) {
      ServerSocket? server;
      try {
        server = await ServerSocket.bind(
          InternetAddress.anyIPv6,
          bindPort,
          shared: bindPort != 0,
        );
      } catch (_) {
        try {
          server = await ServerSocket.bind(
            InternetAddress.anyIPv4,
            bindPort,
            shared: bindPort != 0,
          );
        } catch (_) {}
      }
      if (server != null) {
        _directTcpServer = server;
        _activeDirectPeerPort = server.port;
        final boundServer = server;
        server.listen(
          (sock) => unawaited(_handleIncomingDirectTcp(sock)),
          onError: (_) {
            if (identical(_directTcpServer, boundServer)) {
              _directTcpServer = null;
              _activeDirectPeerPort = 0;
              if (port == null) _scheduleDirectListenerRebind();
            }
          },
          onDone: () {
            if (identical(_directTcpServer, boundServer)) {
              _directTcpServer = null;
              _activeDirectPeerPort = 0;
              if (port == null) _scheduleDirectListenerRebind();
            }
          },
          cancelOnError: false,
        );
      }
    }

    if (_directUdpServer == null && bindPort > 0) {
      try {
        final udp = await RawDatagramSocket.bind(
          InternetAddress.anyIPv4,
          bindPort,
          reuseAddress: true,
        );
        udp.broadcastEnabled = true;
        _directUdpServer = udp;
        final boundUdp = udp;
        udp.listen(
          (ev) {
            if (ev != RawSocketEvent.read) return;
            final dg = udp.receive();
            if (dg == null) return;
            try {
              final m = jsonDecode(utf8.decode(dg.data));
              if (m is! Map<String, dynamic> || m['type'] != 'osmium_probe') {
                return;
              }
              final target = DeviceIdentity.normalizeDeviceId(
                (m['targetDeviceId'] ?? '').toString(),
              );
              final myId = DeviceIdentity.normalizeDeviceId(_deviceId);
              if (myId.isEmpty) return;
              if (target.isNotEmpty && target != myId) return;
              final ack = utf8.encode(
                jsonEncode({
                  'type': 'osmium_probe_ack',
                  'deviceId': myId,
                  'deviceName': _deviceName,
                  'osVersion': PlatformInfo.osDisplayName,
                  'allowRemote': _allowRemote,
                  'platform': PlatformInfo.wirePlatform,
                  'tcpPort': _activeDirectPeerPort > 0
                      ? _activeDirectPeerPort
                      : defaultDirectPeerPort,
                }),
              );
              udp.send(ack, dg.address, dg.port);
            } catch (_) {}
          },
          onError: (_) {
            if (identical(_directUdpServer, boundUdp)) {
              _directUdpServer = null;
              if (port == null) _scheduleDirectListenerRebind();
            }
          },
          onDone: () {
            if (identical(_directUdpServer, boundUdp)) {
              _directUdpServer = null;
              if (port == null) _scheduleDirectListenerRebind();
            }
          },
          cancelOnError: false,
        );
      } catch (_) {}
    }
  }

  Future<void> stopDirectPeerListener() async {
    try {
      await _directTcpServer?.close();
    } catch (_) {}
    _directTcpServer = null;
    _activeDirectPeerPort = 0;
    try {
      _directUdpServer?.close();
    } catch (_) {}
    _directUdpServer = null;
  }

  Future<void> _handleIncomingDirectTcp(Socket sock) async {
    unawaited(sock.done.catchError((_) {}));
    try {
      sock.setOption(SocketOption.tcpNoDelay, true);
      final remoteIp = _normalizeRemoteIp(sock.remoteAddress.address);
      final lineStream = utf8.decoder
          .bind(sock)
          .transform(const LineSplitter());
      await for (final line
          in lineStream.timeout(const Duration(seconds: 12))) {
        if (line.trim().isEmpty || line.length > 65536) continue;
        final decoded = jsonDecode(line);
        if (decoded is! Map<String, dynamic>) break;
        final type = (decoded['type'] ?? '').toString();
        if (type == 'direct_probe') {
          final target = DeviceIdentity.normalizeDeviceId(
            (decoded['targetDeviceId'] ?? '').toString(),
          );
          final myId = DeviceIdentity.normalizeDeviceId(_deviceId);
          final match = target.isEmpty || target == myId;

          var sameAccountVerified = false;
          var replyProof = '';
          final probeSenderId = DeviceIdentity.normalizeDeviceId(
            (decoded['senderDeviceId'] ?? '').toString(),
          );
          final probeSenderName = (decoded['senderDeviceName'] ?? '')
              .toString()
              .trim();
          final probeSenderOs = (decoded['senderOsVersion'] ?? '')
              .toString()
              .trim();
          final probeSenderAllowRemote = decoded['senderAllowRemote'] != false;
          final probeUserId = (decoded['probeUserId'] ?? '').toString().trim();
          final probeNonce = (decoded['probeNonce'] ?? '').toString().trim();
          final probeProof = (decoded['probeProof'] ?? '').toString().trim();

          final acc = directSameAccountProvider?.call();
          if (acc != null &&
              acc.userId.trim().isNotEmpty &&
              acc.email.trim().isNotEmpty &&
              probeUserId.isNotEmpty &&
              probeNonce.isNotEmpty &&
              probeProof.isNotEmpty &&
              probeSenderId.isNotEmpty &&
              acc.userId.trim().toLowerCase() == probeUserId.toLowerCase() &&
              _isDirectCacheableIp(remoteIp)) {
            final expected = computeDirectProbeProof(
              acc.userId,
              acc.email,
              probeSenderId,
              probeNonce,
            );
            try {
              if (_constantTimeEquals(
                base64Decode(probeProof),
                base64Decode(expected),
              )) {
                sameAccountVerified = true;
                replyProof = computeDirectProbeAckProof(
                  acc.userId,
                  acc.email,
                  myId,
                  probeNonce,
                );
                if (probeSenderId != myId) {
                  recordDirectPeerEndpoint(probeSenderId, remoteIp);
                  if (!_directDiscoveredPeerCtrl.isClosed) {
                    _directDiscoveredPeerCtrl.add(
                      DirectDiscoveredPeer(
                        deviceId: probeSenderId,
                        deviceName: probeSenderName.isNotEmpty
                            ? probeSenderName
                            : probeSenderId,
                        osVersion: probeSenderOs.isNotEmpty
                            ? probeSenderOs
                            : 'Windows',
                        allowRemote: probeSenderAllowRemote,
                        ip: remoteIp,
                        tcpPort: defaultDirectPeerPort,
                        sameAccountVerified: true,
                      ),
                    );
                  }
                }
              }
            } catch (_) {}
          }

          final knownPeers = sameAccountVerified
              ? _buildKnownDirectPeerGossipList(probeSenderId)
              : const <Map<String, dynamic>>[];
          sock.write(
            '${jsonEncode({
              'type': 'direct_probe_ack',
              'match': match,
              'deviceId': myId,
              'deviceName': _deviceName,
              'osVersion': PlatformInfo.osDisplayName,
              'allowRemote': _allowRemote,
              'platform': PlatformInfo.wirePlatform,
              'version': OsmiumConstants.protocolVersion,
              'tcpPort': _activeDirectPeerPort > 0 ? _activeDirectPeerPort : defaultDirectPeerPort,
              'sameAccountVerified': sameAccountVerified,
              'replyProof': replyProof,
              'knownPeers': knownPeers,
            })}\n',
          );
          await sock.flush();
          break;
        } else if (type == 'direct_notify_sync') {
          final reqId = (decoded['requestId'] ?? '').toString();
          final senderId = DeviceIdentity.normalizeDeviceId(
            (decoded['senderDeviceId'] ?? '').toString(),
          );
          final claimedUid = (decoded['userId'] ?? '').toString();
          final proofNonce = (decoded['proofNonce'] ?? '').toString();
          final accProof = (decoded['accountProof'] ?? '').toString();
          final sinceMs = (decoded['sinceMs'] as num?)?.toInt() ?? 0;

          final auth = _verifyDirectNotifySender(
            requestId: reqId,
            senderDeviceId: senderId,
            claimedUserId: claimedUid,
            proofNonce: proofNonce,
            proofB64: accProof,
            remoteIp: remoteIp,
          );
          var itemsJson = '[]';
          if (auth.authorized) {
            if (senderId.isNotEmpty) {
              recordDirectPeerEndpoint(senderId, remoteIp);
            }
            final syncHandler = directNotifySyncHandler;
            if (syncHandler != null) {
              try {
                itemsJson = syncHandler(sinceMs);
              } catch (_) {}
            }
          }
          sock.write(
            '${jsonEncode({
              'type': 'direct_notify_sync_res',
              'requestId': reqId,
              'ok': auth.authorized,
              'deviceId': DeviceIdentity.normalizeDeviceId(_deviceId),
              'deviceName': _deviceName,
              'reason': auth.reason,
              'itemsJson': itemsJson,
            })}\n',
          );
          await sock.flush();
          break;
        } else if (type == 'direct_notify') {
          final reqId = (decoded['requestId'] ?? '').toString();
          final senderId = DeviceIdentity.normalizeDeviceId(
            (decoded['senderDeviceId'] ?? '').toString(),
          );
          final senderName = (decoded['senderDeviceName'] ?? '').toString();
          final claimedUid = (decoded['userId'] ?? '').toString();
          final proofNonce = (decoded['proofNonce'] ?? '').toString();
          final accProof = (decoded['accountProof'] ?? '').toString();

          Map<String, dynamic>? payloadMap;
          final rawPayload = decoded['payload'];
          if (rawPayload is Map) {
            payloadMap = Map<String, dynamic>.from(rawPayload);
          } else if (decoded['payloadJson'] is String) {
            try {
              final p = jsonDecode(decoded['payloadJson'] as String);
              if (p is Map) payloadMap = Map<String, dynamic>.from(p);
            } catch (_) {}
          }

          final auth = _verifyDirectNotifySender(
            requestId: reqId,
            senderDeviceId: senderId,
            claimedUserId: claimedUid,
            proofNonce: proofNonce,
            proofB64: accProof,
            remoteIp: remoteIp,
          );

          var delivered = false;
          var reason = auth.reason;
          if (auth.authorized && payloadMap != null) {
            if (senderId.isNotEmpty) {
              recordDirectPeerEndpoint(senderId, remoteIp);
            }
            final handler = directNotificationHandler;
            if (handler != null) {
              final res = await handler(
                DirectIncomingNotification(
                  requestId: reqId,
                  senderDeviceId: senderId,
                  senderDeviceName: senderName,
                  remoteIp: remoteIp,
                  sameAccountVerified: auth.sameAccountVerified,
                  payload: payloadMap,
                ),
              );
              delivered = res.delivered;
              reason = res.reason;
            } else {
              reason = 'NO_HANDLER';
            }
          }

          sock.write(
            '${jsonEncode({
              'type': 'direct_notify_ack',
              'requestId': reqId,
              'ok': delivered,
              'delivered': delivered,
              'deviceId': DeviceIdentity.normalizeDeviceId(_deviceId),
              'deviceName': _deviceName,
              'reason': reason,
            })}\n',
          );
          await sock.flush();
          break;
        } else {
          break;
        }
      }
    } catch (_) {
    } finally {
      try {
        sock.destroy();
      } catch (_) {}
    }
  }

  static String _normalizeRemoteIp(String raw) {
    final trimmed = raw.trim();
    if (trimmed.toLowerCase().startsWith('::ffff:')) {
      return trimmed.substring(7);
    }
    return trimmed;
  }

  static String computeDirectNotifyProof(
    String userId,
    String email,
    String requestId,
    String senderDeviceId,
    String proofNonce,
  ) {
    final key = _deriveDirectAccountKey(userId, email);
    final msg = 'notify|$requestId|$senderDeviceId|$proofNonce';
    final mac = crypto.Hmac(crypto.sha256, key).convert(utf8.encode(msg));
    return base64Encode(mac.bytes);
  }

  static bool _constantTimeEquals(List<int> a, List<int> b) {
    if (a.length != b.length) return false;
    var diff = 0;
    for (var i = 0; i < a.length; i++) {
      diff |= (a[i] ^ b[i]);
    }
    return diff == 0;
  }

  ({bool authorized, bool sameAccountVerified, String reason})
  _verifyDirectNotifySender({
    required String requestId,
    required String senderDeviceId,
    required String claimedUserId,
    required String proofNonce,
    required String proofB64,
    required String remoteIp,
  }) {
    if (!_isDirectCacheableIp(remoteIp)) {
      return (
        authorized: false,
        sameAccountVerified: false,
        reason: 'NON_LOCAL_REJECTED',
      );
    }
    final acc = directSameAccountProvider?.call();
    final localLoggedIn =
        acc != null && acc.userId.trim().isNotEmpty && acc.email.trim().isNotEmpty;
    if (localLoggedIn && claimedUserId.trim().isNotEmpty) {
      if (acc.userId.trim().toLowerCase() !=
          claimedUserId.trim().toLowerCase()) {
        return (
          authorized: false,
          sameAccountVerified: false,
          reason: 'ACCOUNT_MISMATCH',
        );
      }
      if (proofNonce.isNotEmpty && proofB64.isNotEmpty) {
        final expected = computeDirectNotifyProof(
          acc.userId,
          acc.email,
          requestId,
          senderDeviceId,
          proofNonce,
        );
        try {
          if (_constantTimeEquals(
            base64Decode(proofB64),
            base64Decode(expected),
          )) {
            return (
              authorized: true,
              sameAccountVerified: true,
              reason: 'OK',
            );
          }
        } catch (_) {}
        return (
          authorized: false,
          sameAccountVerified: false,
          reason: 'INVALID_PROOF',
        );
      }
      // Matching UserId on private LAN/Tailscale without HMAC proof (e.g. OAuth session missing email)
      return (
        authorized: true,
        sameAccountVerified: false,
        reason: 'OK_SAME_UID_LOCAL',
      );
    }
    // Login-free LAN / Tailscale direct trust
    if (!localLoggedIn || claimedUserId.trim().isEmpty) {
      return (
        authorized: true,
        sameAccountVerified: false,
        reason: 'OK_LOCAL',
      );
    }
    return (
      authorized: false,
      sameAccountVerified: false,
      reason: 'UNAUTHORIZED',
    );
  }

  Future<Set<String>> _collectLocalInterfaceIps() async {
    final set = <String>{'127.0.0.1', '::1'};
    try {
      final ifaces = await NetworkInterface.list(
        includeLoopback: true,
        includeLinkLocal: true,
      );
      for (final iface in ifaces) {
        for (final addr in iface.addresses) {
          set.add(_normalizeRemoteIp(addr.address).toLowerCase());
        }
      }
    } catch (_) {}
    return set;
  }

  Future<DirectNotifyBroadcastResult> sendDirectNotification({
    required String requestId,
    required Map<String, dynamic> payload,
    Iterable<String>? preferredDeviceIds,
    bool strictTargetFilter = false,
    Iterable<String>? extraTargetIps,
    int? portOverride,
  }) async {
    final targetPort = portOverride ?? defaultDirectPeerPort;
    final targets = <(String, int)>[];
    final seen = <String>{};
    final localIps = await _collectLocalInterfaceIps();
    final allowedTargetIds = <String>{};

    void addTarget(String ip, int port, {bool allowLoopback = false}) {
      final normIp = _normalizeRemoteIp(ip);
      if (normIp.isEmpty || port <= 0 || port > 65535) return;
      if (!allowLoopback && localIps.contains(normIp.toLowerCase())) return;
      if (seen.add('${normIp.toLowerCase()}:$port')) {
        targets.add((normIp, port));
      }
    }

    if (preferredDeviceIds != null) {
      for (final id in preferredDeviceIds) {
        final norm = DeviceIdentity.normalizeDeviceId(id);
        if (norm.isNotEmpty) allowedTargetIds.add(norm);
        for (final ip in _directPeerIpCache[norm] ?? const <String>[]) {
          addTarget(ip, targetPort, allowLoopback: portOverride != null);
        }
      }
    }
    if (extraTargetIps != null) {
      for (final ip in extraTargetIps) {
        if (_isDirectCacheableIp(_extractIp(ip))) {
          addTarget(_extractIp(ip), targetPort, allowLoopback: portOverride != null);
        }
      }
    }

    final useStrictTarget = strictTargetFilter && allowedTargetIds.isNotEmpty;
    if (!useStrictTarget) {
      for (final ip in getAllCachedDirectPeerIps()) {
        addTarget(ip, targetPort, allowLoopback: portOverride != null);
      }
      if (portOverride == null) {
        final lanHits = await _probeLanUdpPeers('', targetPort);
        for (final hit in lanHits) {
          addTarget(hit.$1, hit.$2);
        }
      }
    } else if (allowedTargetIds.length == 1 && portOverride == null) {
      final lanHits = await _probeLanUdpPeers(
        allowedTargetIds.first,
        targetPort,
      );
      for (final hit in lanHits) {
        addTarget(hit.$1, hit.$2);
      }
    }

    if (targets.isEmpty) {
      return const DirectNotifyBroadcastResult(
        deliveredCount: 0,
        attemptedCount: 0,
        deliveredDeviceIds: [],
        deliveredDeviceNames: [],
        failureReasons: [],
      );
    }

    final myId = DeviceIdentity.normalizeDeviceId(_deviceId);
    final acc = directSameAccountProvider?.call();
    final userId = acc?.userId.trim() ?? '';
    final email = acc?.email.trim() ?? '';
    final rng = Random.secure();
    final proofNonce = List<int>.generate(
      12,
      (_) => rng.nextInt(256),
    ).map((b) => b.toRadixString(16).padLeft(2, '0')).join();
    final accountProof = (userId.isNotEmpty && email.isNotEmpty)
        ? computeDirectNotifyProof(userId, email, requestId, myId, proofNonce)
        : '';

    final wireLine =
        '${jsonEncode({
          'type': 'direct_notify',
          'requestId': requestId,
          'senderDeviceId': myId,
          'senderDeviceName': _deviceName,
          'userId': userId,
          'proofNonce': proofNonce,
          'accountProof': accountProof,
          'payload': payload,
        })}\n';

    final deliveredMap = <String, String>{};
    final failureReasons = <String>{};
    var attempted = 0;

    await Future.wait(
      targets.take(16).map((t) async {
        Socket? sock;
        attempted++;
        try {
          sock = await Socket.connect(
            t.$1,
            t.$2,
            timeout: const Duration(milliseconds: 2200),
          );
          unawaited(sock.done.catchError((_) {}));
          sock.setOption(SocketOption.tcpNoDelay, true);
          final lines = utf8.decoder
              .bind(sock)
              .transform(const LineSplitter())
              .asBroadcastStream();
          final ackFuture = lines.first.timeout(
            const Duration(milliseconds: 2200),
          );
          sock.write(wireLine);
          await sock.flush();

          final ackLine = await ackFuture;
          final ack = jsonDecode(ackLine);
          if (ack is! Map<String, dynamic> ||
              ack['type'] != 'direct_notify_ack') {
            return;
          }
          final peerId = DeviceIdentity.normalizeDeviceId(
            (ack['deviceId'] ?? '').toString(),
          );
          if (peerId == myId) return;
          if (useStrictTarget &&
              peerId.isNotEmpty &&
              !allowedTargetIds.contains(peerId)) {
            return;
          }
          final peerName = (ack['deviceName'] ?? peerId).toString();
          final ok = ack['delivered'] == true || ack['ok'] == true;
          final reason = (ack['reason'] ?? '').toString();
          if (peerId.isNotEmpty) {
            recordDirectPeerEndpoint(peerId, t.$1);
          }
          if (ok) {
            final key = peerId.isNotEmpty ? peerId : t.$1;
            deliveredMap[key] = peerName.isNotEmpty ? peerName : key;
          } else if (reason.isNotEmpty) {
            failureReasons.add('${peerName.isNotEmpty ? peerName : t.$1}: $reason');
          }
        } catch (_) {
        } finally {
          try {
            sock?.destroy();
          } catch (_) {}
        }
      }),
    );

    return DirectNotifyBroadcastResult(
      deliveredCount: deliveredMap.length,
      attemptedCount: attempted,
      deliveredDeviceIds: deliveredMap.keys.toList(),
      deliveredDeviceNames: deliveredMap.values.toList(),
      failureReasons: failureReasons.toList(),
    );
  }

  /// Calls `direct_agent_rpc` on a target host directly over LAN/Tailscale TCP 47991
  /// (used for AI Agent Console & QuickLaunch installed-app scan, bypassing upstream cloud
  /// sentinel filtering).
  Future<({bool ok, Map<String, dynamic>? response, String reason})>
  sendDirectAgentRpc({
    required String targetDeviceId,
    required Map<String, dynamic> payload,
    Iterable<String>? extraTargetIps,
    int? portOverride,
    Duration timeout = const Duration(seconds: 10),
  }) async {
    final normTarget = DeviceIdentity.normalizeDeviceId(targetDeviceId);
    if (normTarget.isEmpty) {
      return (ok: false, response: null, reason: 'INVALID_TARGET');
    }

    final targetPort = portOverride ?? defaultDirectPeerPort;
    final targets = <(String, int)>[];
    final seen = <String>{};
    final localIps = await _collectLocalInterfaceIps();

    void addTarget(String ip, int port, {bool allowLoopback = false}) {
      final normIp = _normalizeRemoteIp(ip);
      if (normIp.isEmpty || port <= 0 || port > 65535) return;
      if (!allowLoopback && localIps.contains(normIp.toLowerCase())) return;
      if (seen.add('${normIp.toLowerCase()}:$port')) {
        targets.add((normIp, port));
      }
    }

    for (final ip in _directPeerIpCache[normTarget] ?? const <String>[]) {
      addTarget(ip, targetPort, allowLoopback: portOverride != null);
    }
    if (extraTargetIps != null) {
      for (final ip in extraTargetIps) {
        final clean = _extractIp(ip);
        if (_isDirectCacheableIp(clean)) {
          addTarget(clean, targetPort, allowLoopback: portOverride != null);
        }
      }
    }
    if (portOverride == null) {
      final lanHits = await _probeLanUdpPeers(normTarget, targetPort);
      for (final hit in lanHits) {
        addTarget(hit.$1, hit.$2);
      }
    }
    if (targets.isEmpty) {
      return (ok: false, response: null, reason: 'NO_DIRECT_TARGET');
    }

    final myId = DeviceIdentity.normalizeDeviceId(_deviceId);
    final acc = directSameAccountProvider?.call();
    final userId = acc?.userId.trim() ?? '';
    final email = acc?.email.trim() ?? '';
    final rng = Random.secure();
    final reqId =
        'drpc_${DateTime.now().microsecondsSinceEpoch}_${rng.nextInt(0xFFFF)}';
    final proofNonce = List<int>.generate(
      12,
      (_) => rng.nextInt(256),
    ).map((b) => b.toRadixString(16).padLeft(2, '0')).join();
    final accountProof = (userId.isNotEmpty && email.isNotEmpty)
        ? computeDirectNotifyProof(userId, email, reqId, myId, proofNonce)
        : '';

    final wireLine =
        '${jsonEncode({
          'type': 'direct_agent_rpc',
          'requestId': reqId,
          'senderDeviceId': myId,
          'userId': userId,
          'proofNonce': proofNonce,
          'accountProof': accountProof,
          'payload': payload,
        })}\n';

    final probeList = targets.take(8).toList(growable: false);
    final winner =
        Completer<({bool ok, Map<String, dynamic>? response, String reason})>();
    var remaining = probeList.length;
    var lastReason = 'DIRECT_UNREACHABLE';

    for (final t in probeList) {
      unawaited(() async {
        Socket? sock;
        try {
          sock = await Socket.connect(
            t.$1,
            t.$2,
            timeout: const Duration(milliseconds: 2400),
          );
          unawaited(sock.done.catchError((_) {}));
          if (winner.isCompleted) return;
          sock.setOption(SocketOption.tcpNoDelay, true);
          final lines = utf8.decoder
              .bind(sock)
              .transform(const LineSplitter())
              .asBroadcastStream();
          final respFuture = lines.first.timeout(timeout);
          sock.write(wireLine);
          await sock.flush();

          final respLine = await respFuture;
          if (winner.isCompleted) return;
          final res = jsonDecode(respLine);
          if (res is! Map<String, dynamic> ||
              res['type'] != 'direct_agent_rpc_res') {
            return;
          }
          final peerId = DeviceIdentity.normalizeDeviceId(
            (res['deviceId'] ?? '').toString(),
          );
          if (peerId.isNotEmpty && peerId != normTarget) {
            return;
          }
          recordDirectPeerEndpoint(normTarget, t.$1);
          final rawPayload = (res['payloadJson'] ?? '').toString().trim();
          final ok = res['ok'] == true && rawPayload.isNotEmpty;
          if (ok) {
            final parsed = jsonDecode(rawPayload);
            if (parsed is Map && !winner.isCompleted) {
              winner.complete((
                ok: true,
                response: Map<String, dynamic>.from(parsed),
                reason: 'OK',
              ));
              return;
            }
          }
          final rsn = (res['reason'] ?? '').toString().trim();
          if (rsn.isNotEmpty) lastReason = rsn;
        } catch (_) {
        } finally {
          try {
            sock?.destroy();
          } catch (_) {}
          remaining--;
          if (remaining <= 0 && !winner.isCompleted) {
            winner.complete((ok: false, response: null, reason: lastReason));
          }
        }
      }());
    }

    return winner.future.timeout(
      timeout + const Duration(seconds: 2),
      onTimeout: () => (ok: false, response: null, reason: 'TIMEOUT'),
    );
  }

  /// Pulls recent missed notifications (since [sinceMs]) from online/cached direct peers
  /// over TCP 47991 so iOS/Android waking from background never miss messages from PCs or phones.
  Future<
    List<
      ({
        String senderDeviceId,
        String senderDeviceName,
        Map<String, dynamic> payload,
      })
    >
  >
  pullDirectMissedNotifications({
    required int sinceMs,
    Iterable<String>? preferredDeviceIds,
    Iterable<String>? extraTargetIps,
    int? portOverride,
  }) async {
    final targetPort = portOverride ?? defaultDirectPeerPort;
    final targets = <(String, int)>[];
    final seen = <String>{};
    final localIps = await _collectLocalInterfaceIps();

    void addTarget(String ip, int port, {bool allowLoopback = false}) {
      final normIp = _normalizeRemoteIp(ip);
      if (normIp.isEmpty || port <= 0 || port > 65535) return;
      if (!allowLoopback && localIps.contains(normIp.toLowerCase())) return;
      if (seen.add('${normIp.toLowerCase()}:$port')) {
        targets.add((normIp, port));
      }
    }

    if (preferredDeviceIds != null) {
      for (final id in preferredDeviceIds) {
        final norm = DeviceIdentity.normalizeDeviceId(id);
        for (final ip in _directPeerIpCache[norm] ?? const <String>[]) {
          addTarget(ip, targetPort, allowLoopback: portOverride != null);
        }
      }
    }
    if (extraTargetIps != null) {
      for (final ip in extraTargetIps) {
        final clean = _extractIp(ip);
        if (_isDirectCacheableIp(clean)) {
          addTarget(clean, targetPort, allowLoopback: portOverride != null);
        }
      }
    }
    for (final ip in getAllCachedDirectPeerIps()) {
      addTarget(ip, targetPort, allowLoopback: portOverride != null);
    }
    if (targets.isEmpty) return const [];

    final myId = DeviceIdentity.normalizeDeviceId(_deviceId);
    final acc = directSameAccountProvider?.call();
    final userId = acc?.userId.trim() ?? '';
    final email = acc?.email.trim() ?? '';
    final rng = Random.secure();
    final reqId =
        'dsyn_${DateTime.now().microsecondsSinceEpoch}_${rng.nextInt(0xFFFF)}';
    final proofNonce = List<int>.generate(
      12,
      (_) => rng.nextInt(256),
    ).map((b) => b.toRadixString(16).padLeft(2, '0')).join();
    final accountProof = (userId.isNotEmpty && email.isNotEmpty)
        ? computeDirectNotifyProof(userId, email, reqId, myId, proofNonce)
        : '';

    final wireLine =
        '${jsonEncode({
          'type': 'direct_notify_sync',
          'requestId': reqId,
          'senderDeviceId': myId,
          'userId': userId,
          'proofNonce': proofNonce,
          'accountProof': accountProof,
          'sinceMs': sinceMs,
        })}\n';

    final out =
        <
          ({
            String senderDeviceId,
            String senderDeviceName,
            Map<String, dynamic> payload,
          })
        >[];

    await Future.wait(
      targets.take(10).map((t) async {
        Socket? sock;
        try {
          sock = await Socket.connect(
            t.$1,
            t.$2,
            timeout: const Duration(milliseconds: 1800),
          );
          unawaited(sock.done.catchError((_) {}));
          sock.setOption(SocketOption.tcpNoDelay, true);
          final lines = utf8.decoder
              .bind(sock)
              .transform(const LineSplitter())
              .asBroadcastStream();
          final respFuture = lines.first.timeout(
            const Duration(milliseconds: 2200),
          );
          sock.write(wireLine);
          await sock.flush();

          final respLine = await respFuture;
          final res = jsonDecode(respLine);
          if (res is! Map<String, dynamic> ||
              res['type'] != 'direct_notify_sync_res' ||
              res['ok'] != true) {
            return;
          }
          final peerId = DeviceIdentity.normalizeDeviceId(
            (res['deviceId'] ?? '').toString(),
          );
          if (peerId.isEmpty || peerId == myId) return;
          final peerName = (res['deviceName'] ?? peerId).toString();
          recordDirectPeerEndpoint(peerId, t.$1);
          final rawItems = (res['itemsJson'] ?? '').toString().trim();
          if (rawItems.isEmpty || rawItems == '[]') return;
          final parsed = jsonDecode(rawItems);
          if (parsed is! List) return;
          for (final item in parsed) {
            if (item is Map) {
              out.add((
                senderDeviceId: peerId,
                senderDeviceName: peerName,
                payload: Map<String, dynamic>.from(item),
              ));
            }
          }
        } catch (_) {
        } finally {
          try {
            sock?.destroy();
          } catch (_) {}
        }
      }),
    );

    return out;
  }

  bool isDirectSession(String? sessionId) =>
      sessionId != null &&
      sessionId.isNotEmpty &&
      _directSessions.containsKey(sessionId);

  Future<void> loadDirectPeerCache() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_directCachePrefsKey);
      if (raw == null || raw.isEmpty) return;
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return;
      for (final entry in decoded.entries) {
        final key = DeviceIdentity.normalizeDeviceId(entry.key.toString());
        if (key.length < 6 || entry.value is! List) continue;
        final ips = <String>[];
        for (final item in entry.value as List) {
          final ip = item.toString().trim();
          if (_isDirectCacheableIp(ip) && !ips.contains(ip)) {
            ips.add(ip);
          }
        }
        if (ips.isNotEmpty) {
          _directPeerIpCache[key] = ips.take(6).toList();
        }
      }
    } catch (_) {}
  }

  void recordDirectPeerEndpoint(String deviceId, String endpointOrIp) {
    final normId = DeviceIdentity.normalizeDeviceId(deviceId);
    if (normId.length < 6) return;
    final ip = _extractIp(endpointOrIp);
    if (ip.isEmpty || !_isDirectCacheableIp(ip)) return;
    final list = _directPeerIpCache.putIfAbsent(normId, () => <String>[]);
    list.removeWhere((e) => e.toLowerCase() == ip.toLowerCase());
    list.insert(0, ip);
    if (list.length > 6) list.removeRange(6, list.length);
    unawaited(_saveDirectPeerCache());
  }

  Future<void> _saveDirectPeerCache() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_directCachePrefsKey, jsonEncode(_directPeerIpCache));
    } catch (_) {}
  }

  static String _extractIp(String raw) {
    final s = raw.trim();
    if (s.isEmpty) return '';
    if (s.startsWith('[')) {
      final end = s.indexOf(']');
      if (end > 1) return s.substring(1, end);
    }
    final colon = s.lastIndexOf(':');
    if (colon > 0 && s.indexOf(':') == colon) {
      return s.substring(0, colon).trim();
    }
    return s;
  }

  static bool _isDirectCacheableIp(String ip) {
    final addr = InternetAddress.tryParse(ip);
    if (addr == null) return false;
    if (addr.isLoopback) return true;
    final b = addr.rawAddress;
    if (addr.type == InternetAddressType.IPv4 && b.length == 4) {
      if (b[0] == 10) return true;
      if (b[0] == 172 && b[1] >= 16 && b[1] <= 31) return true;
      if (b[0] == 192 && b[1] == 168) return true;
      if (b[0] == 100 && (b[1] & 0xC0) == 64) return true; // Tailscale CGNAT
      return false;
    }
    if (addr.type == InternetAddressType.IPv6 && b.length == 16) {
      if (b[0] == 0xFE && (b[1] & 0xC0) == 0x80) return true;
      if ((b[0] & 0xFE) == 0xFC) return true;
    }
    return false;
  }

  static String computeDirectProbeProof(
    String userId,
    String email,
    String senderDeviceId,
    String probeNonce,
  ) {
    final key = _deriveDirectAccountKey(userId, email);
    final msg = 'probe|$senderDeviceId|$probeNonce';
    final mac = crypto.Hmac(crypto.sha256, key).convert(utf8.encode(msg));
    return base64Encode(mac.bytes);
  }

  static String computeDirectProbeAckProof(
    String userId,
    String email,
    String responderDeviceId,
    String probeNonce,
  ) {
    final key = _deriveDirectAccountKey(userId, email);
    final msg = 'probe_ack|$responderDeviceId|$probeNonce';
    final mac = crypto.Hmac(crypto.sha256, key).convert(utf8.encode(msg));
    return base64Encode(mac.bytes);
  }

  /// Discovers online same-account peers on LAN/Tailscale via TCP 47991 with
  /// mutual cryptographic HMAC-SHA256 verification (zero cloud dependency).
  Future<List<DirectDiscoveredPeer>> discoverDirectSameAccountPeers({
    Iterable<String>? extraIps,
    int? portOverride,
  }) async {
    final acc = directSameAccountProvider?.call();
    if (acc == null ||
        acc.userId.trim().isEmpty ||
        acc.email.trim().isEmpty) {
      return const [];
    }
    final myId = DeviceIdentity.normalizeDeviceId(_deviceId);
    if (myId.isEmpty) return const [];

    final defaultPort = portOverride ?? defaultDirectPeerPort;
    final targets = <(String, int)>[];
    final seen = <String>{};
    final localIps = await _collectLocalInterfaceIps();

    void addTarget(String ip, int port, {bool allowLoopback = false}) {
      final normIp = _normalizeRemoteIp(ip);
      if (normIp.isEmpty || port <= 0 || port > 65535) return;
      if (!allowLoopback && localIps.contains(normIp.toLowerCase())) return;
      if (seen.add('${normIp.toLowerCase()}:$port')) {
        targets.add((normIp, port));
      }
    }

    if (extraIps != null) {
      for (final ip in extraIps) {
        addTarget(ip, defaultPort, allowLoopback: portOverride != null);
      }
    }
    for (final ip in getAllCachedDirectPeerIps()) {
      addTarget(ip, defaultPort);
    }
    if (portOverride == null) {
      final lanHits = await _probeLanUdpPeers('', defaultPort);
      for (final hit in lanHits) {
        addTarget(hit.$1, hit.$2);
      }
    }

    if (targets.isEmpty) return const [];

    final rng = Random.secure();
    final probeNonce = List<int>.generate(
      12,
      (_) => rng.nextInt(256),
    ).map((b) => b.toRadixString(16).padLeft(2, '0')).join();
    final probeProof = computeDirectProbeProof(
      acc.userId,
      acc.email,
      myId,
      probeNonce,
    );
    final wireLine =
        '${jsonEncode({
          'type': 'direct_probe',
          'targetDeviceId': '',
          'senderDeviceId': myId,
          'senderDeviceName': _deviceName,
          'senderOsVersion': PlatformInfo.osDisplayName,
          'senderAllowRemote': _allowRemote,
          'probeUserId': acc.userId.trim(),
          'probeNonce': probeNonce,
          'probeProof': probeProof,
        })}\n';

    final found = <String, DirectDiscoveredPeer>{};
    final gossipTargets = <(String, int)>[];

    Future<void> probeBatch(List<(String, int)> batch) async {
      await Future.wait(
        batch.take(20).map((t) async {
          Socket? sock;
          try {
            sock = await Socket.connect(
              t.$1,
              t.$2,
              timeout: const Duration(milliseconds: 1800),
            );
            sock.setOption(SocketOption.tcpNoDelay, true);
            final lines = utf8.decoder
                .bind(sock)
                .transform(const LineSplitter())
                .asBroadcastStream();
            final ackFuture = lines.first.timeout(
              const Duration(milliseconds: 1800),
            );
            sock.write(wireLine);
            await sock.flush();

            final ackLine = await ackFuture;
            final ack = jsonDecode(ackLine);
            if (ack is! Map<String, dynamic> ||
                ack['type'] != 'direct_probe_ack') {
              return;
            }
            final peerId = DeviceIdentity.normalizeDeviceId(
              (ack['deviceId'] ?? '').toString(),
            );
            if (peerId.isEmpty || peerId == myId) return;
            if (ack['sameAccountVerified'] != true) return;
            final replyProof = (ack['replyProof'] ?? '').toString().trim();
            if (replyProof.isEmpty) return;

            final expectedReply = computeDirectProbeAckProof(
              acc.userId,
              acc.email,
              peerId,
              probeNonce,
            );
            if (!_constantTimeEquals(
              base64Decode(replyProof),
              base64Decode(expectedReply),
            )) {
              return;
            }

            final peerName = (ack['deviceName'] ?? peerId).toString().trim();
            var osVer = (ack['osVersion'] ?? '').toString().trim();
            if (osVer.isEmpty) {
              final plat = (ack['platform'] ?? '').toString().trim().toLowerCase();
              osVer = switch (plat) {
                'ipados' => 'iPadOS',
                'ios' => 'iOS',
                'macos' => 'macOS',
                'harmonyos' || 'ohos' => 'HarmonyOS',
                'android' => 'Android',
                _ => 'Windows',
              };
            }
            final allowRemote = ack['allowRemote'] != false;
            final tcpPort = (ack['tcpPort'] as num?)?.toInt() ?? t.$2;

            recordDirectPeerEndpoint(peerId, t.$1);
            found[peerId] = DirectDiscoveredPeer(
              deviceId: peerId,
              deviceName: peerName.isNotEmpty ? peerName : peerId,
              osVersion: osVer,
              allowRemote: allowRemote,
              ip: t.$1,
              tcpPort: tcpPort,
              sameAccountVerified: true,
            );

            // Parse peer-IP gossip from verified same-account peers so Mobile-A learns
            // Mobile-B's Tailscale/LAN IP via PC-A without needing cloud or UDP broadcast!
            final rawKnown = ack['knownPeers'];
            if (rawKnown is List) {
              for (final entry in rawKnown) {
                if (entry is! Map) continue;
                final gpId = DeviceIdentity.normalizeDeviceId(
                  (entry['deviceId'] ?? '').toString(),
                );
                if (gpId.length < 6 || gpId == myId) continue;
                final rawIps = entry['ips'];
                if (rawIps is! List) continue;
                for (final rawIp in rawIps) {
                  final gpIp = _normalizeRemoteIp(rawIp.toString());
                  if (gpIp.isEmpty ||
                      !_isDirectCacheableIp(gpIp) ||
                      localIps.contains(gpIp.toLowerCase())) {
                    continue;
                  }
                  recordDirectPeerEndpoint(gpId, gpIp);
                  if (seen.add('${gpIp.toLowerCase()}:$defaultPort')) {
                    gossipTargets.add((gpIp, defaultPort));
                  }
                }
              }
            }
          } catch (_) {
          } finally {
            try {
              sock?.destroy();
            } catch (_) {}
          }
        }),
      );
    }

    await probeBatch(targets);
    if (gossipTargets.isNotEmpty) {
      await probeBatch(gossipTargets);
    }

    return found.values.toList(growable: false);
  }

  static List<int> _deriveDirectAccountKey(String userId, String email) {
    final mat =
        'OsmiumDirectSameAccount.v1|${userId.trim()}|${email.trim().toLowerCase()}';
    return crypto.sha256.convert(utf8.encode(mat)).bytes;
  }

  static String _computeDirectSameAccountProof(
    String userId,
    String email,
    String sessionId,
    String hostDeviceId,
    String clientDeviceId,
    String proofNonce,
  ) {
    final key = _deriveDirectAccountKey(userId, email);
    final msg = '$sessionId|$hostDeviceId|$clientDeviceId|$proofNonce';
    final mac = crypto.Hmac(crypto.sha256, key).convert(utf8.encode(msg));
    return base64Encode(mac.bytes);
  }

  static String _computeDirectSameAccountSecret(
    String userId,
    String email,
    String sessionId,
    String hostDeviceId,
    String clientDeviceId,
    String proofNonce,
  ) {
    final key = _deriveDirectAccountKey(userId, email);
    final msg = 'secret|$sessionId|$hostDeviceId|$clientDeviceId|$proofNonce';
    final mac = crypto.Hmac(crypto.sha256, key).convert(utf8.encode(msg));
    return base64Encode(mac.bytes);
  }

  void closeDirectSession(String? sessionId) {
    if (sessionId == null || sessionId.isEmpty) return;
    final conn = _directSessions.remove(sessionId);
    if (conn != null) {
      conn.close();
      if (!_directSessionClosedCtrl.isClosed) {
        _directSessionClosedCtrl.add(sessionId);
      }
    }
  }

  Future<({bool success, String peerIp, String matchedDeviceId})>
  tryOpenDirectPeerSession({
    required String sessionId,
    required String targetDeviceId,
  }) async {
    final trimmed = targetDeviceId.trim();
    final hasIpSep = trimmed.contains('.') || trimmed.contains(':');
    final explicitAddr = hasIpSep
        ? InternetAddress.tryParse(_extractIp(trimmed))
        : null;
    final isExplicitIp = explicitAddr != null;
    final normTarget = isExplicitIp
        ? ''
        : DeviceIdentity.normalizeDeviceId(trimmed);

    final targets = <(String, int)>[];
    final seen = <String>{};
    void addTarget(String ip, int port) {
      if (ip.isEmpty || port <= 0 || port > 65535) return;
      if (seen.add('$ip:$port')) targets.add((ip, port));
    }

    if (isExplicitIp) {
      int port = defaultDirectPeerPort;
      final lastColon = trimmed.lastIndexOf(':');
      if (lastColon > 0 && !trimmed.endsWith(']')) {
        final maybePort = int.tryParse(trimmed.substring(lastColon + 1).trim());
        if (maybePort != null && maybePort > 0 && maybePort <= 65535) {
          port = maybePort;
        }
      }
      addTarget(_extractIp(trimmed), port);
    } else {
      for (final ip in _directPeerIpCache[normTarget] ?? const <String>[]) {
        addTarget(ip, defaultDirectPeerPort);
      }
      final lanHits = await _probeLanUdpPeers(normTarget, defaultDirectPeerPort);
      for (final hit in lanHits) {
        addTarget(hit.$1, hit.$2);
      }
    }

    if (targets.isEmpty) {
      return (success: false, peerIp: '', matchedDeviceId: '');
    }

    // Probe all candidate endpoints in parallel so stale cached LAN IPs never stall
    // a reachable Tailscale peer (and allow 3.5s for cold Tailscale DERP wake-up).
    final probeList = targets.take(16).toList(growable: false);
    final winnerCompleter =
        Completer<({Socket sock, Stream<String> lines, String ip, String devId, String devName})?>();
    int pending = probeList.length;
    bool winnerChosen = false;

    for (final t in probeList) {
      unawaited(() async {
        Socket? sock;
        try {
          sock = await Socket.connect(
            t.$1,
            t.$2,
            timeout: const Duration(milliseconds: 3500),
          );
          unawaited(sock.done.catchError((_) {}));
          if (winnerChosen) {
            sock.destroy();
            return;
          }
          sock.setOption(SocketOption.tcpNoDelay, true);
          final lineStream = utf8.decoder
              .bind(sock)
              .transform(const LineSplitter())
              .asBroadcastStream();

          final ackFuture = lineStream.first.timeout(
            const Duration(milliseconds: 2200),
          );
          sock.write(
            '${jsonEncode({'type': 'direct_probe', 'targetDeviceId': normTarget})}\n',
          );
          await sock.flush();

          final ackLine = await ackFuture;
          if (winnerChosen) {
            sock.destroy();
            return;
          }
          final ack = jsonDecode(ackLine);
          if (ack is! Map<String, dynamic> ||
              ack['type'] != 'direct_probe_ack' ||
              ack['match'] != true) {
            sock.destroy();
            return;
          }
          final devId = DeviceIdentity.normalizeDeviceId(
            (ack['deviceId'] ?? '').toString(),
          );
          final devName = (ack['deviceName'] ?? devId).toString();
          if (devId.isEmpty || (!isExplicitIp && devId != normTarget)) {
            sock.destroy();
            return;
          }

          if (!winnerChosen) {
            winnerChosen = true;
            if (!winnerCompleter.isCompleted) {
              winnerCompleter.complete((
                sock: sock,
                lines: lineStream,
                ip: t.$1,
                devId: devId,
                devName: devName,
              ));
            }
            sock = null; // ownership transferred
          } else {
            sock.destroy();
          }
        } catch (_) {
          try {
            sock?.destroy();
          } catch (_) {}
        } finally {
          pending--;
          if (pending <= 0 && !winnerCompleter.isCompleted) {
            winnerCompleter.complete(null);
          }
        }
      }());
    }

    final win = await winnerCompleter.future.timeout(
      const Duration(milliseconds: 4500),
      onTimeout: () => null,
    );
    if (win == null) {
      winnerChosen = true;
      return (success: false, peerIp: '', matchedDeviceId: '');
    }

    final conn = _DirectPeerConn(
      sessionId: sessionId,
      socket: win.sock,
      peerIp: win.ip,
      peerDeviceId: win.devId,
      peerDeviceName: win.devName,
    );
    _directSessions[sessionId] = conn;
    recordDirectPeerEndpoint(win.devId, win.ip);
    conn.subscription = win.lines.listen(
      (line) => _onDirectPeerLine(conn, line),
      onError: (_) => closeDirectSession(sessionId),
      onDone: () => closeDirectSession(sessionId),
      cancelOnError: true,
    );
    return (success: true, peerIp: win.ip, matchedDeviceId: win.devId);
  }

  Future<List<(String, int)>> _probeLanUdpPeers(
    String normTarget,
    int udpPort,
  ) async {
    final hits = <(String, int)>[];
    RawDatagramSocket? udp;
    try {
      udp = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
      udp.broadcastEnabled = true;
      final payload = utf8.encode(
        jsonEncode({'type': 'osmium_probe', 'targetDeviceId': normTarget}),
      );
      final bcastIps = <String>{'255.255.255.255'};
      try {
        final ifaces = await NetworkInterface.list(
          type: InternetAddressType.IPv4,
          includeLoopback: false,
          includeLinkLocal: false,
        );
        for (final iface in ifaces) {
          for (final addr in iface.addresses) {
            final b = addr.rawAddress;
            if (b.length == 4 &&
                (b[0] == 192 || b[0] == 10 || (b[0] == 172 && b[1] >= 16 && b[1] <= 31))) {
              bcastIps.add('${b[0]}.${b[1]}.${b[2]}.255');
            }
          }
        }
      } catch (_) {}
      for (final ip in bcastIps) {
        try {
          udp.send(payload, InternetAddress(ip), udpPort);
        } catch (_) {}
      }
      final done = Completer<void>();
      final timer = Timer(const Duration(milliseconds: 650), () {
        if (!done.isCompleted) done.complete();
      });
      final sub = udp.listen((ev) {
        if (ev != RawSocketEvent.read) return;
        final dg = udp?.receive();
        if (dg == null) return;
        try {
          final m = jsonDecode(utf8.decode(dg.data));
          if (m is Map<String, dynamic> && m['type'] == 'osmium_probe_ack') {
            final devId = DeviceIdentity.normalizeDeviceId(
              (m['deviceId'] ?? '').toString(),
            );
            if (normTarget.isEmpty || devId == normTarget) {
              final tcpPort = (m['tcpPort'] as num?)?.toInt() ?? udpPort;
              hits.add((dg.address.address, tcpPort));
              if (normTarget.isNotEmpty && !done.isCompleted) done.complete();
            }
          }
        } catch (_) {}
      });
      await done.future;
      timer.cancel();
      await sub.cancel();
    } catch (_) {
    } finally {
      try {
        udp?.close();
      } catch (_) {}
    }
    return hits;
  }

  void _onDirectPeerLine(_DirectPeerConn conn, String line) {
    if (line.trim().isEmpty) return;
    try {
      final root = jsonDecode(line);
      if (root is! Map<String, dynamic>) return;
      final type = (root['type'] ?? '').toString();
      if (type == 'connect_challenge') {
        final hostId = DeviceIdentity.normalizeDeviceId(
          (root['hostDeviceId'] ?? conn.peerDeviceId).toString(),
        );
        String? derivedSecret;
        if (root['sameAccountVerified'] == true &&
            conn.sameAccountRequested &&
            conn.proofNonce.isNotEmpty) {
          final acc = directSameAccountProvider?.call();
          if (acc != null && acc.userId.isNotEmpty && acc.email.isNotEmpty) {
            derivedSecret = _computeDirectSameAccountSecret(
              acc.userId,
              acc.email,
              conn.sessionId,
              hostId,
              DeviceIdentity.normalizeDeviceId(_deviceId),
              conn.proofNonce,
            );
          }
        }
        _challengeCtrl.add(
          ConnectChallengeEvent(
            sessionId: conn.sessionId,
            hostDeviceId: hostId,
            hostName: (root['hostName'] ?? conn.peerDeviceName).toString(),
            hostPublicKeyBase64: (root['hostPublicKey'] ?? '').toString(),
            hostChallengeNonceBase64: (root['hostChallengeNonce'] ?? '')
                .toString(),
            enableEncryption: root['enableEncryption'] != false,
            encryptionRequired: root['encryptionRequired'] == true,
            relayOnly: false,
            sameAccountAuthSecret: derivedSecret,
            stunHost: advertisedStunHost,
            stunPort: advertisedStunPort,
          ),
        );
      } else if (type == 'bridge_ready') {
        final cands = root['candidates'];
        final audioCands = root['audioCandidates'];
        _bridgeReadyCtrl.add(
          BridgeReadyEvent(
            sessionId: conn.sessionId,
            peerDeviceId: conn.peerDeviceId,
            candidatesJson: _ensurePeerIpInCandidates(
              cands != null ? jsonEncode(cands) : '[]',
              conn.peerIp,
            ),
            audioCandidatesJson: _ensurePeerIpInCandidates(
              audioCands != null ? jsonEncode(audioCands) : '[]',
              conn.peerIp,
            ),
            stunHost: advertisedStunHost,
            stunPort: advertisedStunPort,
            relayToken: '',
            relayPath: '/relay',
            audioRelayToken: '',
            audioRelayPath: '/relay-audio',
            kcpEnabled: true,
            samePublicNetwork: true,
            punchDelayMs: 0,
          ),
        );
      } else if (type == 'session_confirm' || type == 'session_established') {
        _sessionEstablishedCtrl.add(conn.sessionId);
      } else if (type == 'connect_reject') {
        _rejectCtrl.add(
          ConnectRejectEvent(
            sessionId: conn.sessionId,
            code: (root['code'] ?? 'REJECTED').toString(),
            reason: (root['reason'] ?? '').toString(),
          ),
        );
        closeDirectSession(conn.sessionId);
      } else if (type == 'session_end') {
        _sessionEndedCtrl.add((
          conn.sessionId,
          (root['reason'] ?? 'Host ended session').toString(),
        ));
        closeDirectSession(conn.sessionId);
      }
    } catch (_) {}
  }

  static String _ensurePeerIpInCandidates(String rawJson, String peerIp) {
    if (peerIp.isEmpty) return rawJson.isEmpty ? '[]' : rawJson;
    try {
      final decoded = jsonDecode(rawJson.isEmpty ? '[]' : rawJson);
      if (decoded is! List) return '[]';
      var hasPeer = false;
      var fallbackPort = 0;
      final out = <Map<String, dynamic>>[];
      for (final item in decoded) {
        if (item is! Map) continue;
        final m = Map<String, dynamic>.from(item);
        final ip = (m['ip'] ?? '').toString();
        final port = (m['port'] as num?)?.toInt() ?? 0;
        final type = (m['type'] ?? '').toString();
        if (ip.toLowerCase() == peerIp.toLowerCase()) hasPeer = true;
        if (fallbackPort == 0 && port > 0 && type != 'pub6') fallbackPort = port;
        out.add(m);
      }
      if (!hasPeer && fallbackPort > 0) {
        final addr = InternetAddress.tryParse(peerIp);
        final isTs =
            addr != null &&
            addr.type == InternetAddressType.IPv4 &&
            addr.rawAddress.length == 4 &&
            addr.rawAddress[0] == 100 &&
            (addr.rawAddress[1] & 0xC0) == 64;
        out.insert(0, {
          'ip': peerIp,
          'port': fallbackPort,
          'type': isTs ? 'ts4' : 'lan4',
          'tier': isTs ? 0 : 1,
        });
      }
      return jsonEncode(out);
    } catch (_) {
      return rawJson.isEmpty ? '[]' : rawJson;
    }
  }

  final _stateCtrl = StreamController<SignalingConnectionState>.broadcast();
  final _devicesCtrl = StreamController<List<AccountDeviceDto>>.broadcast();
  final _challengeCtrl = StreamController<ConnectChallengeEvent>.broadcast();
  final _authVerifiedCtrl = StreamController<String>.broadcast();
  final _versionResultCtrl =
      StreamController<VersionCheckResultEvent>.broadcast();
  final _bridgeReadyCtrl = StreamController<BridgeReadyEvent>.broadcast();
  final _relayFallbackCtrl = StreamController<RelayFallbackEvent>.broadcast();
  final _rejectCtrl = StreamController<ConnectRejectEvent>.broadcast();
  final _sessionEndedCtrl = StreamController<(String, String)>.broadcast();
  final _sessionEstablishedCtrl = StreamController<String>.broadcast();
  final _cooldownCtrl = StreamController<int>.broadcast();
  final _unreachableCtrl = StreamController<void>.broadcast();
  final _quickLaunchSyncCtrl = StreamController<void>.broadcast();
  final _quickLaunchStartResCtrl =
      StreamController<QuickLaunchStartResponseEvent>.broadcast();
  final _quickLaunchBrowseResCtrl =
      StreamController<QuickLaunchBrowseResponseEvent>.broadcast();
  final _quickLaunchValidateResCtrl =
      StreamController<QuickLaunchValidateResponseEvent>.broadcast();
  final _incomingValidateReqCtrl =
      StreamController<IncomingQuickLaunchValidateReqEvent>.broadcast();
  final _incomingConnectCtrl =
      StreamController<IncomingConnectEvent>.broadcast();
  final _incomingConnectAuthCtrl =
      StreamController<IncomingConnectAuthEvent>.broadcast();
  final _deviceIdReassignedCtrl = StreamController<(String, String?)>.broadcast();
  final _accountAuthCtrl = StreamController<bool>.broadcast();
  final _activityCtrl = StreamController<DateTime>.broadcast();
  final _notifyPushCtrl = StreamController<IncomingNotifyPushEvent>.broadcast();
  final _notifyAckCtrl = StreamController<NotifyAckEvent>.broadcast();

  Stream<SignalingConnectionState> get stateStream => _stateCtrl.stream;
  Stream<List<AccountDeviceDto>> get accountDevicesStream =>
      _devicesCtrl.stream;
  Stream<bool> get accountAuthStatusStream => _accountAuthCtrl.stream;
  bool get isAccountAuthenticated => _registered && _accountAuthenticated;
  Stream<ConnectChallengeEvent> get challengeStream => _challengeCtrl.stream;
  Stream<String> get authVerifiedStream => _authVerifiedCtrl.stream;
  Stream<VersionCheckResultEvent> get versionResultStream =>
      _versionResultCtrl.stream;
  Stream<BridgeReadyEvent> get bridgeReadyStream => _bridgeReadyCtrl.stream;
  Stream<RelayFallbackEvent> get relayFallbackStream =>
      _relayFallbackCtrl.stream;
  Stream<ConnectRejectEvent> get rejectStream => _rejectCtrl.stream;
  Stream<(String, String)> get sessionEndedStream => _sessionEndedCtrl.stream;
  Stream<String> get sessionEstablishedStream => _sessionEstablishedCtrl.stream;
  Stream<int> get cooldownStream => _cooldownCtrl.stream;
  Stream<void> get quickLaunchSyncStream => _quickLaunchSyncCtrl.stream;
  Stream<QuickLaunchStartResponseEvent> get quickLaunchStartResponseStream =>
      _quickLaunchStartResCtrl.stream;
  Stream<QuickLaunchBrowseResponseEvent> get quickLaunchBrowseResponseStream =>
      _quickLaunchBrowseResCtrl.stream;
  Stream<QuickLaunchValidateResponseEvent>
      get quickLaunchValidateResponseStream =>
          _quickLaunchValidateResCtrl.stream;
  Stream<IncomingQuickLaunchValidateReqEvent> get incomingValidateReqStream =>
      _incomingValidateReqCtrl.stream;
  Stream<IncomingConnectEvent> get incomingConnectStream =>
      _incomingConnectCtrl.stream;
  Stream<IncomingConnectAuthEvent> get incomingConnectAuthStream =>
      _incomingConnectAuthCtrl.stream;
  Stream<IncomingNotifyPushEvent> get notifyPushStream =>
      _notifyPushCtrl.stream;
  Stream<NotifyAckEvent> get notifyAckStream => _notifyAckCtrl.stream;
  Stream<(String, String?)> get deviceIdReassignedStream =>
      _deviceIdReassignedCtrl.stream;

  /// Fires once per failure streak, when [offlineFailureThreshold]
  /// consecutive attempts have failed without a `registered` reply.
  Stream<void> get unreachableStream => _unreachableCtrl.stream;

  /// Mirrors Windows `SignalingClient.NormalizeServerUrl`: accepts http(s) or
  /// bare hosts and yields a ws(s) origin without a trailing slash.
  static String normalizeServerUrl(String? raw) {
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

  void start({
    String serverUrl = OsmiumConstants.defaultSignalingUrl,
    required String deviceId,
    required String deviceName,
    String deviceSecret = '',
    String? ltoken,
    bool allowRemote = false,
  }) {
    _serverUrl = normalizeServerUrl(serverUrl);
    _deviceId = DeviceIdentity.normalizeDeviceId(deviceId);
    _deviceSecret = deviceSecret.trim();
    _deviceName = deviceName;
    _allowRemote = allowRemote;
    _ltoken = ltoken ?? '';
    _running = true;
    _reconnectAttempt = 0;
    _failures = 0;
    _connect();
  }

  void updateServerUrl(String serverUrl) {
    final normalized = normalizeServerUrl(serverUrl);
    if (normalized == _serverUrl) return;
    _serverUrl = normalized;
    _reconnectAttempt = 0;
    _failures = 0;
    if (!_running) return;
    _socketEpoch += 1;
    _connecting = false;
    _detachAndCloseSocket(_ws);
    _scheduleReconnect(immediate: true);
  }

  void forceReconnect() {
    if (!_running) return;
    _reconnectAttempt = 0;
    _failures = 0;
    _socketEpoch += 1;
    _connecting = false;
    _detachAndCloseSocket(_ws);
    _scheduleReconnect(immediate: true);
  }

  void updateDeviceIdentity({
    required String deviceId,
    String? deviceSecret,
  }) {
    final normalized = DeviceIdentity.normalizeDeviceId(deviceId);
    if (normalized.length < 6 || normalized.length > 12) return;
    final idChanged = normalized != _deviceId;
    _deviceId = normalized;
    if (deviceSecret != null && deviceSecret.trim().length >= 16) {
      _deviceSecret = deviceSecret.trim();
    }
    if (idChanged && _registered) {
      _accountAuthenticated = false;
      _pendingFallbackDeviceSecret = DeviceIdentity.generateDeviceSecret();
      _registeredLtoken = _ltoken;
      sendJson({
        'type': 'register',
        'deviceId': _deviceId,
        'deviceSecret': _deviceSecret,
        'fallbackDeviceSecret': _pendingFallbackDeviceSecret,
        'instanceId': _instanceId,
        'supportsDeviceIdReassign': true,
        'deviceName': _deviceName,
        'allowRemote': _allowRemote,
        'clientVersion': OsmiumConstants.protocolVersion,
        'osVersion': PlatformInfo.osDisplayName,
        'ltoken': _ltoken,
      });
    }
  }

  void retryNow() {
    if (!_running || _connecting) return;
    _reconnectAttempt = 0;
    _failures = 0;
    if (_state != SignalingConnectionState.disconnected) return;
    _connect();
  }

  void ensureAlive({bool forceProbe = false}) {
    if (!_running || _connecting) return;
    final ws = _ws;
    if (ws == null ||
        ws.readyState != WebSocket.open ||
        _state == SignalingConnectionState.disconnected) {
      // If upstream cloud server is actively returning 429/502/503 and a backoff
      // timer is already scheduled, don't reset backoff or spam stateStream events.
      if (isUpstreamGatewayError && _reconnectTimer != null) {
        return;
      }
      _reconnectTimer?.cancel();
      _reconnectTimer = null;
      _reconnectAttempt = 0;
      _connect();
      return;
    }
    if (!forceProbe) return;
    _probeTimer?.cancel();
    final probeEpoch = _socketEpoch;
    final sentAt = DateTime.now();
    final ok = sendJson({'type': 'ping'});
    if (!ok) {
      _forceReconnectSocket(ws);
      return;
    }
    if (!_awaitingPong) {
      _awaitingPong = true;
      _lastPingSentAt = sentAt;
    }
    _probeTimer = Timer(const Duration(milliseconds: 7000), () {
      if (!_running || !identical(_ws, ws) || probeEpoch != _socketEpoch) return;
      if (_lastServerActivityAt.isBefore(sentAt)) {
        _forceReconnectSocket(ws);
      }
    });
  }

  Future<bool> ensureConnectedAndResponsive({
    Duration timeout = const Duration(seconds: 7),
  }) async {
    if (!_running) return false;
    final deadline = DateTime.now().add(timeout);
    final ws = _ws;
    if (_state == SignalingConnectionState.connected &&
        _registered &&
        ws != null &&
        ws.readyState == WebSocket.open) {
      if (DateTime.now().difference(_lastServerActivityAt).inSeconds < 8) {
        return true;
      }
      final probeEpoch = _socketEpoch;
      final sentAt = DateTime.now();
      if (sendJson({'type': 'ping'})) {
        if (!_awaitingPong) {
          _awaitingPong = true;
          _lastPingSentAt = sentAt;
        }
        try {
          await _activityCtrl.stream
              .firstWhere((t) => !t.isBefore(sentAt))
              .timeout(const Duration(milliseconds: 2500));
          if (identical(_ws, ws) &&
              probeEpoch == _socketEpoch &&
              _registered &&
              _state == SignalingConnectionState.connected) {
            return true;
          }
        } catch (_) {}
      }
      if (identical(_ws, ws) && probeEpoch == _socketEpoch) {
        _forceReconnectSocket(ws);
      }
    } else {
      ensureAlive();
    }
    if (_state == SignalingConnectionState.connected && _registered) {
      return true;
    }
    final remaining = deadline.difference(DateTime.now());
    if (remaining <= Duration.zero) {
      return _state == SignalingConnectionState.connected && _registered;
    }
    try {
      await stateStream
          .firstWhere((s) => s == SignalingConnectionState.connected)
          .timeout(remaining);
    } catch (_) {}
    return _state == SignalingConnectionState.connected && _registered;
  }

  void _detachAndCloseSocket(WebSocket? ws) {
    if (ws == null) return;
    if (identical(_ws, ws)) {
      _ws = null;
    }
    try {
      unawaited(ws.close().catchError((_) {}));
    } catch (_) {}
  }

  void _handleSocketLost(WebSocket ws) {
    if (!identical(_ws, ws)) return;
    _detachAndCloseSocket(ws);
    _scheduleReconnect();
  }

  void _forceReconnectSocket(WebSocket ws) {
    if (!identical(_ws, ws)) return;
    _socketEpoch += 1;
    _connecting = false;
    _detachAndCloseSocket(ws);
    _scheduleReconnect(immediate: true);
  }

  void stop() {
    _running = false;
    _connecting = false;
    _socketEpoch += 1;
    _registered = false;
    _accountAuthenticated = false;
    _awaitingPong = false;
    _heartbeatTimer?.cancel();
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    _registerTimer?.cancel();
    _probeTimer?.cancel();
    _detachAndCloseSocket(_ws);
    _setState(SignalingConnectionState.disconnected);
  }

  void updateAuthToken(String? ltoken) {
    final next = ltoken ?? '';
    if (next == _ltoken &&
        _registered &&
        (next.isEmpty
            ? !_accountAuthenticated
            : (_accountAuthenticated && next == _registeredLtoken))) {
      return;
    }
    _ltoken = next;
    if (_registered) {
      if (next.isEmpty) {
        _accountAuthenticated = false;
      }
      _registeredLtoken = next;
      sendJson({'type': 'auth_update', 'ltoken': next});
    }
  }

  void updateDeviceName(String deviceName) {
    _deviceName = deviceName;
    if (_registered) {
      sendJson({
        'type': 'update_status',
        'allowRemote': _allowRemote,
        'deviceName': _deviceName,
      });
    }
  }

  void updateAllowRemote(bool allowRemote) {
    if (_allowRemote == allowRemote && !_registered) return;
    _allowRemote = allowRemote;
    if (_registered) {
      sendJson({
        'type': 'update_status',
        'allowRemote': _allowRemote,
        'deviceName': _deviceName,
      });
    }
  }

  void _setState(SignalingConnectionState next) {
    if (_state != next) {
      _state = next;
      _stateCtrl.add(next);
    }
  }

  Future<void> _connect() async {
    if (!_running || _connecting) return;
    _connecting = true;
    final epoch = ++_socketEpoch;
    _heartbeatTimer?.cancel();
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    _registerTimer?.cancel();
    _probeTimer?.cancel();
    _detachAndCloseSocket(_ws);
    _registered = false;
    _accountAuthenticated = false;
    _awaitingPong = false;
    _setState(SignalingConnectionState.connecting);

    HttpClient? httpClient;
    try {
      httpClient = HttpClient()
        ..connectionTimeout = const Duration(seconds: 8)
        ..findProxy = (uri) => OsmiumHttpOverrides.bypassLocalProxy
            ? 'DIRECT'
            : HttpClient.findProxyFromEnvironment(uri);
      final ws = await WebSocket.connect(
        _serverUrl,
        customClient: httpClient,
      ).timeout(const Duration(seconds: 8));
      if (!_running || epoch != _socketEpoch) {
        try {
          await ws.close().catchError((_) {});
        } catch (_) {}
        try {
          httpClient.close(force: true);
        } catch (_) {}
        return;
      }
      ws.pingInterval = const Duration(seconds: 12);
      _ws = ws;
      _connecting = false;
      _reconnectAttempt = 0;
      _lastServerActivityAt = DateTime.now();
      _awaitingPong = false;

      _registeredLtoken = _ltoken;
      _lastRegisterDeviceId = _deviceId;
      _pendingFallbackDeviceSecret = DeviceIdentity.generateDeviceSecret();
      sendJson({
        'type': 'register',
        'deviceId': _deviceId,
        'deviceSecret': _deviceSecret,
        'fallbackDeviceSecret': _pendingFallbackDeviceSecret,
        'instanceId': _instanceId,
        'supportsDeviceIdReassign': true,
        'deviceName': _deviceName,
        'allowRemote': _allowRemote,
        'clientVersion': OsmiumConstants.protocolVersion,
        'osVersion': PlatformInfo.osDisplayName,
        'ltoken': _ltoken,
      });

      _registerTimer = Timer(const Duration(seconds: 7), () {
        if (!_registered && identical(_ws, ws) && epoch == _socketEpoch) {
          _forceReconnectSocket(ws);
        }
      });

      _heartbeatTimer = Timer.periodic(const Duration(seconds: 10), (_) {
        if (!identical(_ws, ws) || epoch != _socketEpoch) return;
        if (ws.readyState != WebSocket.open) {
          _forceReconnectSocket(ws);
          return;
        }
        final now = DateTime.now();
        if (_awaitingPong && now.difference(_lastPingSentAt).inSeconds >= 12) {
          _forceReconnectSocket(ws);
          return;
        }
        if (sendJson({'type': 'ping'})) {
          if (!_awaitingPong) {
            _awaitingPong = true;
            _lastPingSentAt = now;
          }
        } else {
          _forceReconnectSocket(ws);
        }
      });

      ws.listen(
        (raw) {
          if (!identical(_ws, ws) || epoch != _socketEpoch) return;
          _onMessage(raw);
        },
        onError: (_) {
          if (!identical(_ws, ws) || epoch != _socketEpoch) return;
          _handleSocketLost(ws);
        },
        onDone: () {
          if (!identical(_ws, ws) || epoch != _socketEpoch) return;
          _handleSocketLost(ws);
        },
        cancelOnError: true,
      );
    } catch (e) {
      try {
        httpClient?.close(force: true);
      } catch (_) {}
      if (epoch == _socketEpoch) {
        _lastConnectError = e.toString();
        _connecting = false;
        _scheduleReconnect();
      }
    } finally {
      if (epoch == _socketEpoch) {
        _connecting = false;
      }
    }
  }

  void _scheduleReconnect({bool immediate = false}) {
    _heartbeatTimer?.cancel();
    _registerTimer?.cancel();
    _probeTimer?.cancel();
    _registered = false;
    _accountAuthenticated = false;
    _awaitingPong = false;
    _detachAndCloseSocket(_ws);
    if (!_running) {
      _setState(SignalingConnectionState.disconnected);
      return;
    }
    _setState(SignalingConnectionState.disconnected);
    if (immediate) {
      _reconnectAttempt = 0;
      _reconnectTimer?.cancel();
      _reconnectTimer = Timer(const Duration(milliseconds: 250), () {
        _reconnectTimer = null;
        _connect();
      });
      return;
    }
    _failures++;
    if (_failures == offlineFailureThreshold) _unreachableCtrl.add(null);
    _reconnectAttempt++;
    final delayMs = (1500 * _reconnectAttempt).clamp(1500, 12000);
    _reconnectTimer?.cancel();
    _reconnectTimer = Timer(Duration(milliseconds: delayMs), () {
      _reconnectTimer = null;
      _connect();
    });
  }

  bool sendJson(Map<String, dynamic> payload) {
    final ws = _ws;
    if (ws == null || ws.readyState != WebSocket.open) return false;
    try {
      ws.add(jsonEncode(payload));
      return true;
    } catch (_) {
      return false;
    }
  }

  void _onMessage(dynamic raw) {
    final now = DateTime.now();
    _lastServerActivityAt = now;
    _awaitingPong = false;
    _probeTimer?.cancel();
    if (!_activityCtrl.isClosed) {
      _activityCtrl.add(now);
    }
    if (raw is! String) return;
    Map<String, dynamic> root;
    try {
      root = jsonDecode(raw) as Map<String, dynamic>;
    } catch (_) {
      return;
    }

    final type = (root['type'] ?? '').toString();
    switch (type) {
      case 'pong':
        break;

      case 'service_policy':
        _guestControllerPolicy = root['guestControllerEnabled'] == true;
        if (_state == SignalingConnectionState.connected) {
          _stateCtrl.add(_state);
        }
        break;

      case 'registered':
        _lastConnectError = '';
        _guestControllerPolicy = root['guestControllerEnabled'] == true;
        encryptionRequired = root['encryptionRequired'] == true;
        final assignedId = DeviceIdentity.normalizeDeviceId(
          (root['deviceId'] ?? '').toString(),
        );
        final reassigned = root['deviceIdReassigned'] == true;
        final useFallbackSecret = root['useFallbackSecret'] == true;
        final idChangedInFlight =
            _lastRegisterDeviceId.isNotEmpty &&
            _deviceId != _lastRegisterDeviceId;
        if (assignedId.length >= 6 &&
            assignedId.length <= 12 &&
            (reassigned || (!idChangedInFlight && assignedId != _deviceId))) {
          String? rotatedSecret;
          _deviceId = assignedId;
          _lastRegisterDeviceId = assignedId;
          if (useFallbackSecret && _pendingFallbackDeviceSecret.length >= 16) {
            _deviceSecret = _pendingFallbackDeviceSecret;
            rotatedSecret = _deviceSecret;
          }
          _deviceIdReassignedCtrl.add((_deviceId, rotatedSecret));
        }
        _registered = true;
        _accountAuthenticated = root['accountAuthenticated'] == true;
        _failures = 0;
        _registerTimer?.cancel();
        if (root['stunHost'] is String &&
            (root['stunHost'] as String).isNotEmpty) {
          advertisedStunHost = root['stunHost'] as String;
        }
        if (root['stunPort'] is num) {
          advertisedStunPort = (root['stunPort'] as num).toInt();
        }
        _cooldownCtrl.add((root['cooldownRemainingMs'] as num?)?.toInt() ?? 0);
        if (idChangedInFlight) {
          _registeredLtoken = _ltoken;
          _lastRegisterDeviceId = _deviceId;
          sendJson({
            'type': 'register',
            'deviceId': _deviceId,
            'deviceSecret': _deviceSecret,
            'instanceId': _instanceId,
            'deviceName': _deviceName,
            'allowRemote': _allowRemote,
            'clientVersion': OsmiumConstants.protocolVersion,
            'osVersion': PlatformInfo.osDisplayName,
            'ltoken': _ltoken,
          });
          _setState(SignalingConnectionState.connected);
          break;
        }
        final tokenChangedInFlight = _ltoken != _registeredLtoken;
        if (tokenChangedInFlight) {
          _registeredLtoken = _ltoken;
          sendJson({'type': 'auth_update', 'ltoken': _ltoken});
        }
        _setState(SignalingConnectionState.connected);
        if (!tokenChangedInFlight) {
          _accountAuthCtrl.add(_accountAuthenticated);
        }
        break;

      case 'auth_updated':
        _accountAuthenticated = root['accountAuthenticated'] == true;
        _accountAuthCtrl.add(_accountAuthenticated);
        break;

      case 'account_devices_sync':
        if (_ltoken.isNotEmpty && !_accountAuthenticated) {
          _accountAuthenticated = true;
        }
        final rawDevices = root['devices'];
        if (rawDevices is List) {
          final list = rawDevices
              .whereType<Map<String, dynamic>>()
              .map(AccountDeviceDto.fromJson)
              .toList();
          _devicesCtrl.add(list);
        }
        break;

      case 'connect_challenge':
        _challengeCtrl.add(
          ConnectChallengeEvent(
            sessionId: (root['sessionId'] ?? '').toString(),
            hostDeviceId: (root['hostDeviceId'] ?? '').toString(),
            hostName: (root['hostName'] ?? 'Osmium Host').toString(),
            hostPublicKeyBase64: (root['hostPublicKey'] ?? '').toString(),
            hostChallengeNonceBase64: (root['hostChallengeNonce'] ?? '')
                .toString(),
            enableEncryption: root['enableEncryption'] != false,
            encryptionRequired: root['encryptionRequired'] == true,
            relayOnly: root['relayOnly'] == true,
            sameAccountAuthSecret: root['sameAccountAuthSecret'] as String?,
            stunHost: (root['stunHost'] as String?)?.isNotEmpty == true
                ? root['stunHost'] as String
                : advertisedStunHost,
            stunPort: (root['stunPort'] as num?)?.toInt() ?? advertisedStunPort,
          ),
        );
        break;

      case 'connect_auth_verified':
        _authVerifiedCtrl.add((root['sessionId'] ?? '').toString());
        break;

      case 'version_check_result':
        _versionResultCtrl.add(
          VersionCheckResultEvent(
            sessionId: (root['sessionId'] ?? '').toString(),
            compatible: root['compatible'] == true,
            code: (root['code'] ?? '').toString(),
            clientVersion: (root['clientVersion'] ?? '').toString(),
            hostVersion: (root['hostVersion'] ?? '').toString(),
            reason: (root['reason'] ?? '').toString(),
          ),
        );
        break;

      case 'bridge_ready':
        final cands = root['candidates'];
        final audioCands = root['audioCandidates'];
        _bridgeReadyCtrl.add(
          BridgeReadyEvent(
            sessionId: (root['sessionId'] ?? '').toString(),
            peerDeviceId: (root['peerDeviceId'] ?? '').toString(),
            candidatesJson: cands != null ? jsonEncode(cands) : '[]',
            audioCandidatesJson: audioCands != null
                ? jsonEncode(audioCands)
                : '[]',
            stunHost: (root['stunHost'] as String?)?.isNotEmpty == true
                ? root['stunHost'] as String
                : advertisedStunHost,
            stunPort: (root['stunPort'] as num?)?.toInt() ?? advertisedStunPort,
            relayToken: (root['relayToken'] ?? '').toString(),
            relayPath: (root['relayPath'] as String?)?.isNotEmpty == true
                ? root['relayPath'] as String
                : '/relay',
            audioRelayToken: (root['audioRelayToken'] ?? '').toString(),
            audioRelayPath:
                (root['audioRelayPath'] as String?)?.isNotEmpty == true
                ? root['audioRelayPath'] as String
                : '/relay-audio',
            kcpEnabled: root['kcpEnabled'] == true,
            samePublicNetwork: root['samePublicNetwork'] == true,
            punchDelayMs: ((root['punchDelayMs'] as num?)?.toInt() ?? 0).clamp(
              0,
              300,
            ),
          ),
        );
        break;

      case 'relay_auth_result':
        final check = _relayProofChecks[(
          (root['sessionId'] ?? '').toString().toUpperCase(),
          (root['channel'] ?? '').toString(),
          (root['routeId'] ?? '').toString(),
        )];
        if (check != null && !check.isCompleted) {
          check.complete(root['ok'] == true);
        }
        break;

      case 'relay_quota':
        _setRelayBitrate(
          (root['sessionId'] ?? '').toString(),
          (root['routeId'] ?? '').toString(),
          root['bitrateKbps'],
        );
        break;

      case 'relay_queue':
        final sid = (root['sessionId'] ?? '').toString().toUpperCase();
        final channel = root['channel'];
        final position = root['position'];
        final total = root['total'];
        if (sid.length == 32 &&
            (channel == 'video' || channel == 'audio') &&
            position is int &&
            total is int &&
            position >= 1 &&
            total >= position &&
            total <= 1000 &&
            _holdRelayChannel(sid, channel as String)) {
          final now = DateTime.now();
          final status = (
            sessionId: sid,
            channel: channel,
            position: position,
            total: total,
          );
          _relayQueues.removeWhere(
            (_, entry) => now.difference(entry.$2).inSeconds >= 135,
          );
          if (_relayQueues.length < 256) {
            _relayQueues['$sid:$channel'] = (status, now);
          }
          _relayQueueCtrl.add(status);
        }
        break;

      case 'relay_fallback':
        final allocation = RelayFallbackEvent(
          routeId: (root['routeId'] ?? '').toString(),
          unavailable: root['unavailable'] == true,
          sessionId: (root['sessionId'] ?? '').toString(),
          channel: (root['channel'] as String?)?.isNotEmpty == true
              ? root['channel'] as String
              : 'video',
          relayToken: (root['relayToken'] ?? '').toString(),
          relayPath: (root['relayPath'] as String?)?.isNotEmpty == true
              ? root['relayPath'] as String
              : '/relay',
          audioRelayToken: (root['audioRelayToken'] ?? '').toString(),
          audioRelayPath:
              (root['audioRelayPath'] as String?)?.isNotEmpty == true
              ? root['audioRelayPath'] as String
              : '/relay-audio',
          node: RelayNodeInfo.fromJson(root['relayNode'] ?? root['node']),
        );
        if (allocation.routeId.isNotEmpty || allocation.unavailable) {
          _relayQueues.remove(_routeKey(allocation));
          if (allocation.unavailable) {
            _releaseRelayChannel(allocation.sessionId, allocation.channel);
          } else if (!_holdRelayChannel(
            allocation.sessionId,
            allocation.channel,
          )) {
            _relayFallbackCtrl.add(
              RelayFallbackEvent(
                sessionId: allocation.sessionId,
                channel: allocation.channel,
                unavailable: true,
                relayToken: '',
                relayPath: '',
              ),
            );
            break;
          } else if (allocation.channel == 'video') {
            _setRelayBitrate(
              allocation.sessionId,
              allocation.routeId,
              root['bitrateKbps'],
              initial: true,
            );
          }
          final now = DateTime.now();
          _relayRoutes.removeWhere(
            (_, entry) => now.difference(entry.$2).inSeconds >= 60,
          );
          if (_relayRoutes.length < 256) {
            _relayRoutes[_routeKey(allocation)] = (allocation, now);
          }
        }
        _relayFallbackCtrl.add(allocation);
        break;

      case 'connect_reject':
        AccountChallengeInfo? challenge;
        if (root['challenge'] is Map<String, dynamic>) {
          challenge = AccountChallengeInfo.fromJson(
            root['challenge'] as Map<String, dynamic>,
          );
        }
        _rejectCtrl.add(
          ConnectRejectEvent(
            sessionId: (root['sessionId'] ?? '').toString(),
            code: (root['code'] ?? '').toString(),
            reason: (root['reason'] ?? '').toString(),
            cooldownMs:
                (root['remainingMs'] as num?)?.toInt() ??
                (root['cooldownMs'] as num?)?.toInt() ??
                0,
            challenge: challenge,
          ),
        );
        break;

      case 'connect_cooldown':
        final ms =
            (root['remainingMs'] as num?)?.toInt() ??
            (root['cooldownMs'] as num?)?.toInt() ??
            0;
        _cooldownCtrl.add(ms);
        break;

      case 'error':
        // Windows maps session-scoped `error` messages onto the connect
        // rejection path, which unblocks the in-flight handshake immediately.
        final sid = (root['sessionId'] ?? '').toString();
        if (sid.isNotEmpty) {
          _rejectCtrl.add(
            ConnectRejectEvent(
              sessionId: sid,
              code: (root['code'] ?? 'INTERNAL_ERROR').toString(),
              reason: (root['message'] ?? root['reason'] ?? '').toString(),
            ),
          );
        }
        break;

      case 'session_end':
        final endedSid = (root['sessionId'] ?? '').toString().toUpperCase();
        final isPeerOffline = root['peerOffline'] == true;
        // Keep relay allocation metadata on transient signaling-only peerOffline blips
        // so live Cloud Relay sessions and route failovers remain intact.
        if (!isPeerOffline) {
          _relayQueues.remove('$endedSid:video');
          _relayQueues.remove('$endedSid:audio');
          _releaseRelayChannel(endedSid);
        }
        _sessionEndedCtrl.add((
          (root['sessionId'] ?? '').toString(),
          isPeerOffline
              ? peerOfflineReason
              : (root['reason'] ?? '会话已结束').toString(),
        ));
        break;

      case 'session_established':
        _sessionEstablishedCtrl.add((root['sessionId'] ?? '').toString());
        break;

      case 'quick_launch_apps_sync':
        _quickLaunchSyncCtrl.add(null);
        break;

      case 'notify_push':
        final payloadJson = root['payloadJson'] is String
            ? root['payloadJson'] as String
            : (root['payload'] is Map ? jsonEncode(root['payload']) : '');
        if (payloadJson.isNotEmpty) {
          _notifyPushCtrl.add(
            IncomingNotifyPushEvent(
              requestId: (root['requestId'] ?? '').toString(),
              senderDeviceId:
                  (root['senderDeviceId'] ?? root['requesterDeviceId'] ?? '')
                      .toString(),
              senderDeviceName: (root['senderDeviceName'] ?? '').toString(),
              payloadJson: payloadJson,
            ),
          );
        }
        break;

      case 'notify_ack':
        _notifyAckCtrl.add(
          NotifyAckEvent(
            requestId: (root['requestId'] ?? '').toString(),
            delivered: root['delivered'] == true || root['ok'] == true,
            responderDeviceId: (root['responderDeviceId'] ?? '').toString(),
            reason: (root['reason'] ?? '').toString(),
          ),
        );
        break;

      case 'quick_launch_start_res':
        _quickLaunchStartResCtrl.add(
          QuickLaunchStartResponseEvent(
            requestId: (root['requestId'] ?? '').toString(),
            hostDeviceId: (root['hostDeviceId'] ?? '').toString(),
            status: (root['status'] ?? '').toString(),
            ok: root['ok'] == true,
            code: (root['code'] as num?)?.toInt() ?? 0,
            reason: (root['reason'] ?? '').toString(),
            pid: (root['pid'] as num?)?.toInt() ?? 0,
          ),
        );
        break;

      case 'quick_launch_validate_req':
        _incomingValidateReqCtrl.add(
          IncomingQuickLaunchValidateReqEvent(
            requestId: (root['requestId'] ?? '').toString(),
            requesterDeviceId: (root['requesterDeviceId'] ?? '').toString(),
            requesterUserId: (root['requesterUserId'] ?? '').toString(),
            path: (root['path'] ?? '').toString(),
          ),
        );
        break;

      case 'incoming_connect':
        final cands = root['candidates'];
        _incomingConnectCtrl.add(
          IncomingConnectEvent(
            sessionId: (root['sessionId'] ?? '').toString(),
            clientDeviceId: (root['clientDeviceId'] ?? '').toString(),
            clientName: (root['clientName'] ?? 'Remote Peer').toString(),
            controllerUserId: root['controllerUserId'] as String?,
            clientPublicKeyBase64: (root['clientPublicKey'] ?? '').toString(),
            enableEncryption: root['enableEncryption'] != false,
            encryptionRequired: root['encryptionRequired'] == true,
            relayOnly: root['relayOnly'] == true,
            sameAccountVerified: root['sameAccountVerified'] == true,
            sameAccountAuthSecret: root['sameAccountAuthSecret'] as String?,
            viewOnlyRequested: root['viewOnlyRequested'] == true,
            webrtcRequested: root['webrtcRequested'] == true,
            candidatesJson: cands != null ? jsonEncode(cands) : '[]',
          ),
        );
        break;

      case 'connect_auth':
        _incomingConnectAuthCtrl.add(
          IncomingConnectAuthEvent(
            sessionId: (root['sessionId'] ?? '').toString(),
            clientDeviceId: (root['clientDeviceId'] ?? '').toString(),
            authTagBase64: (root['authTag'] ?? '').toString(),
          ),
        );
        break;

      case 'quick_launch_browse_res':
        List<QuickLaunchBrowseEntry> parseEntries(dynamic raw) {
          if (raw is! List) return const [];
          return raw
              .whereType<Map<String, dynamic>>()
              .map(QuickLaunchBrowseEntry.fromJson)
              .toList(growable: false);
        }
        _quickLaunchBrowseResCtrl.add(
          QuickLaunchBrowseResponseEvent(
            requestId: (root['requestId'] ?? '').toString(),
            hostDeviceId: (root['hostDeviceId'] ?? '').toString(),
            ok: root['ok'] == true,
            code: (root['code'] as num?)?.toInt() ?? 0,
            reason: (root['reason'] ?? '').toString(),
            currentPath: (root['currentPath'] ?? '').toString(),
            parentPath: (root['parentPath'] ?? '').toString(),
            directories: parseEntries(root['directories']),
            executables: parseEntries(root['executables']),
          ),
        );
        break;

      case 'quick_launch_validate_res':
        final rawCandidates = root['candidates'];
        final candidates = rawCandidates is List
            ? rawCandidates
                  .whereType<Map<String, dynamic>>()
                  .map(QuickLaunchBrowseEntry.fromJson)
                  .toList(growable: false)
            : const <QuickLaunchBrowseEntry>[];
        _quickLaunchValidateResCtrl.add(
          QuickLaunchValidateResponseEvent(
            requestId: (root['requestId'] ?? '').toString(),
            ok: root['ok'] == true,
            code: (root['code'] as num?)?.toInt() ?? 0,
            reason: (root['reason'] ?? '').toString(),
            iconData: (root['iconData'] ?? '').toString(),
            suggestedName: (root['suggestedName'] ?? '').toString(),
            resolvedExePath: (root['resolvedExePath'] ?? '').toString(),
            directoryPath: (root['directoryPath'] ?? '').toString(),
            needsExeSelection: root['needsExeSelection'] == true,
            candidates: candidates,
          ),
        );
        break;
    }
  }

  static const List<String> localTransportCaps = [
    'kcp-v1',
    'audio-sep-v2',
    'community-relay-v2',
    'community-relay-queue',
    'community-relay-recovery',
  ];

  static const List<String> localAuxOnlyTransportCaps = [
    'kcp-v1',
    'community-relay-v2',
    'community-relay-queue',
    'community-relay-recovery',
  ];

  bool sendConnectRequest({
    required String sessionId,
    required String targetDeviceId,
    required String clientPublicKeyBase64,
    required bool enableEncryption,
    required String ltoken,
    required bool sameAccountConnect,
    required bool viewOnly,
    bool relayOnly = false,
    bool fileTransferOnly = false,
  }) {
    final direct = _directSessions[sessionId];
    if (direct != null) {
      final rng = Random.secure();
      final nonce = List<int>.generate(16, (_) => rng.nextInt(256))
          .map((b) => b.toRadixString(16).padLeft(2, '0'))
          .join()
          .toUpperCase();
      var userId = '';
      var accountProof = '';
      final myId = DeviceIdentity.normalizeDeviceId(_deviceId);
      final hostId = direct.peerDeviceId.isNotEmpty
          ? direct.peerDeviceId
          : DeviceIdentity.normalizeDeviceId(targetDeviceId);
      if (sameAccountConnect) {
        final acc = directSameAccountProvider?.call();
        if (acc != null && acc.userId.isNotEmpty && acc.email.isNotEmpty) {
          userId = acc.userId;
          accountProof = _computeDirectSameAccountProof(
            acc.userId,
            acc.email,
            sessionId,
            hostId,
            myId,
            nonce,
          );
        }
      }
      direct.sameAccountRequested = sameAccountConnect;
      direct.proofNonce = nonce;
      return direct.sendJson({
        'type': 'direct_connect_request',
        'sessionId': sessionId,
        'clientDeviceId': myId,
        'clientName': _deviceName,
        'clientPublicKey': clientPublicKeyBase64,
        'enableEncryption': enableEncryption,
        'sameAccountConnect': sameAccountConnect,
        'viewOnly': viewOnly,
        'fileTransferOnly': fileTransferOnly,
        'sessionType': fileTransferOnly ? 'file_transfer' : 'desktop',
        'userId': userId,
        'proofNonce': nonce,
        'accountProof': accountProof,
        'candidates': const <dynamic>[],
      });
    }
    return sendJson({
      'type': 'connect_request',
      'sessionId': sessionId,
      'targetDeviceId': DeviceIdentity.normalizeDeviceId(targetDeviceId),
      'clientName': _deviceName,
      'clientPublicKey': clientPublicKeyBase64,
      'enableEncryption': enableEncryption,
      'ltoken': ltoken.isNotEmpty ? ltoken : _ltoken,
      'sameAccountConnect': sameAccountConnect,
      'viewOnly': viewOnly,
      'relayOnly': relayOnly,
      'fileTransferOnly': fileTransferOnly,
      'sessionType': fileTransferOnly ? 'file_transfer' : 'desktop',
      'candidates': const <dynamic>[],
    });
  }

  bool sendConnectAuth({
    required String sessionId,
    required String targetDeviceId,
    required String authTagBase64,
    String? candidatesJson,
    String? audioCandidatesJson,
    bool includeAudioCap = true,
  }) {
    final payload = <String, dynamic>{
      'type': 'connect_auth',
      'sessionId': sessionId,
      'targetDeviceId': DeviceIdentity.normalizeDeviceId(targetDeviceId),
      'authTag': authTagBase64,
    };
    if (candidatesJson != null) {
      dynamic parsed = const <dynamic>[];
      try {
        parsed = jsonDecode(candidatesJson);
      } catch (_) {}
      dynamic parsedAudio = const <dynamic>[];
      if (includeAudioCap) {
        try {
          parsedAudio = jsonDecode(audioCandidatesJson ?? '[]');
        } catch (_) {}
      }
      payload['candidates'] = parsed;
      payload['audioCandidates'] = parsedAudio;
      payload['transportCaps'] =
          includeAudioCap ? localTransportCaps : localAuxOnlyTransportCaps;
    }
    final direct = _directSessions[sessionId];
    if (direct != null) {
      return direct.sendJson(payload);
    }
    return sendJson(payload);
  }

  bool sendVersionReport({required String sessionId}) {
    if (_directSessions.containsKey(sessionId)) return true;
    return sendJson({
      'type': 'session_version_report',
      'sessionId': sessionId,
      'version': OsmiumConstants.protocolVersion,
    });
  }

  void sendBridgeCandidates({
    required String sessionId,
    required String candidatesJson,
    String audioCandidatesJson = '[]',
    List<String> transportCaps = localTransportCaps,
  }) {
    dynamic parsed = const <dynamic>[];
    try {
      parsed = jsonDecode(candidatesJson);
    } catch (_) {}
    dynamic parsedAudio = const <dynamic>[];
    try {
      parsedAudio = jsonDecode(audioCandidatesJson);
    } catch (_) {}
    final payload = {
      'type': 'bridge_candidates',
      'sessionId': sessionId,
      'candidates': parsed,
      'audioCandidates': parsedAudio,
      'transportCaps': transportCaps,
    };
    final direct = _directSessions[sessionId];
    if (direct != null) {
      direct.sendJson(payload);
      return;
    }
    sendJson(payload);
  }

  int relayBitrateLimitKbps(String sessionId) =>
      _relayBitrates[sessionId.toUpperCase()]?.$2 ?? 16000;

  void _setRelayBitrate(
    String sessionId,
    String route,
    Object? kbps, {
    bool initial = false,
  }) {
    if (sessionId.length != 32 ||
        route.isEmpty ||
        kbps is! int ||
        kbps < 1 ||
        kbps > 100000) {
      return;
    }
    final key = sessionId.toUpperCase();
    final previous = _relayBitrates[key];
    if ((!initial && previous?.$1 != route) || previous == (route, kbps)) {
      return;
    }
    _relayBitrates[key] = (route, kbps);
    _relayBitrateCtrl.add(key);
  }

  bool _holdRelayChannel(String sessionId, String channel) {
    if (sessionId.length != 32) return false;
    final key = sessionId.toUpperCase();
    final previous = _relayChannels[key];
    if (previous == null && _relayChannels.length >= 10) return false;
    _relayChannels[key] = (previous ?? 0) | (channel == 'audio' ? 2 : 1);
    return true;
  }

  void _releaseRelayChannel(String sessionId, [String? channel]) {
    final key = sessionId.toUpperCase();
    final previous = _relayChannels[key] ?? 0;
    final remaining = channel == 'audio'
        ? previous & ~2
        : channel == 'video'
        ? previous & ~1
        : 0;
    if (remaining == 0) {
      _relayChannels.remove(key);
    } else {
      _relayChannels[key] = remaining;
    }
    if (channel != 'audio') _relayBitrates.remove(key);
  }

  Future<RelayFallbackEvent> waitForRelayAllocation(
    Future<RelayFallbackEvent> offer, {
    required String sessionId,
    required String channel,
    required bool Function() cancelled,
    void Function(RelayQueueStatus)? showQueue,
  }) {
    final sid = sessionId.toUpperCase();
    final result = Completer<RelayFallbackEvent>();
    var queued = false;

    void finishWaiting() {
      if (!result.isCompleted) {
        result.completeError(
          TimeoutException('Relay allocation did not complete'),
        );
      }
    }

    var deadline = Timer(const Duration(seconds: 12), finishWaiting);
    void observe(RelayQueueStatus status) {
      if (status.sessionId != sid ||
          status.channel != channel ||
          result.isCompleted) {
        return;
      }
      if (!queued) {
        queued = true;
        deadline.cancel();
        deadline = Timer(const Duration(seconds: 135), finishWaiting);
      }
      showQueue?.call(status);
    }

    final queue = relayQueueStream.listen(observe);
    final ended = sessionEndedStream.listen((event) {
      if (event.$1.toUpperCase() == sid) finishWaiting();
    });
    final poll = Timer.periodic(const Duration(milliseconds: 250), (_) {
      if (cancelled()) finishWaiting();
    });
    final latest = _relayQueues['$sid:$channel'];
    if (latest != null &&
        DateTime.now().difference(latest.$2).inSeconds < 135) {
      observe(latest.$1);
    }
    unawaited(
      offer.then<void>(
        (route) {
          if (!result.isCompleted) result.complete(route);
        },
        onError: (Object error, StackTrace stack) {
          if (!result.isCompleted) result.completeError(error, stack);
        },
      ),
    );
    return result.future.whenComplete(() {
      deadline.cancel();
      poll.cancel();
      unawaited(queue.cancel());
      unawaited(ended.cancel());
    });
  }

  String _routeKey(RelayFallbackEvent route) =>
      '${route.sessionId.toUpperCase()}:${route.channel}';

  RelayFallbackEvent latestRelayRoute(RelayFallbackEvent route) {
    final current = _relayRoutes[_routeKey(route)];
    if (current != null &&
        DateTime.now().difference(current.$2).inSeconds < 60) {
      return current.$1;
    }
    return route;
  }

  Future<bool> verifyRelayProof(RelayFallbackEvent route, String proof) async {
    if (Uri.tryParse(_serverUrl)?.scheme != 'wss') return false;
    final key = (route.sessionId.toUpperCase(), route.channel, route.routeId);
    if (_relayProofChecks.containsKey(key)) return false;
    final check = _relayProofChecks[key] = Completer<bool>();
    try {
      if (!sendJson({
        'type': 'relay_auth_verify',
        'sessionId': route.sessionId,
        'channel': route.channel,
        'routeId': route.routeId,
        'proof': proof,
      })) {
        return false;
      }
      return await check.future.timeout(
        const Duration(seconds: 15),
        onTimeout: () => false,
      );
    } finally {
      _relayProofChecks.remove(key);
    }
  }

  void sendRelayRouteStatus(RelayFallbackEvent route, String status) {
    sendJson({
      'type': 'relay_route_status',
      'sessionId': route.sessionId,
      'channel': route.channel,
      'routeId': route.routeId,
      'status': status,
    });
  }

  void sendRelayFallback({
    required String sessionId,
    String channel = 'video',
  }) {
    if (!_holdRelayChannel(sessionId, channel)) {
      _relayFallbackCtrl.add(
        RelayFallbackEvent(
          sessionId: sessionId,
          channel: channel,
          relayToken: '',
          relayPath: '',
          unavailable: true,
        ),
      );
      return;
    }
    sendJson({
      'type': 'relay_fallback',
      'sessionId': sessionId,
      'channel': channel,
    });
  }

  void sendSessionConfirm({required String sessionId}) {
    if (sessionId.isEmpty) return;
    final direct = _directSessions[sessionId];
    if (direct != null) {
      direct.sendJson({'type': 'session_confirm', 'sessionId': sessionId});
      return;
    }
    sendJson({'type': 'session_confirm', 'sessionId': sessionId});
  }

  void sendSessionEnd({
    required String sessionId,
    required String targetDeviceId,
    required String reason,
    String role = 'client',
    bool failed = false,
  }) {
    _releaseRelayChannel(sessionId);
    final direct = _directSessions.remove(sessionId);
    if (direct != null) {
      unawaited(
        direct.sendJsonAndClose({
          'type': 'session_end',
          'sessionId': sessionId,
          'reason': reason,
        }),
      );
      return;
    }
    sendJson({
      'type': 'session_end',
      'sessionId': sessionId,
      'targetDeviceId': DeviceIdentity.normalizeDeviceId(targetDeviceId),
      'reason': reason,
      'role': role,
      'failed': failed,
    });
  }

  bool sendConnectChallenge({
    required String sessionId,
    required String targetClientDeviceId,
    required String hostPublicKeyBase64,
    required String hostChallengeNonceBase64,
    bool enableEncryption = true,
    bool webrtcSupported = false,
    bool relayOnly = false,
  }) {
    return sendJson({
      'type': 'connect_challenge',
      'sessionId': sessionId,
      'targetClientDeviceId': DeviceIdentity.normalizeDeviceId(
        targetClientDeviceId,
      ),
      'hostPublicKey': hostPublicKeyBase64,
      'hostChallengeNonce': hostChallengeNonceBase64,
      'enableEncryption': enableEncryption,
      'webrtcSupported': webrtcSupported,
      'relayOnly': relayOnly,
    });
  }

  bool sendConnectAuthVerified({
    required String sessionId,
    required String targetClientDeviceId,
    String? candidatesJson,
    String? audioCandidatesJson,
    List<String> transportCaps = localTransportCaps,
  }) {
    final payload = <String, dynamic>{
      'type': 'connect_auth_verified',
      'sessionId': sessionId,
      'targetClientDeviceId': DeviceIdentity.normalizeDeviceId(
        targetClientDeviceId,
      ),
      'hostVersion': OsmiumConstants.protocolVersion,
    };
    if (candidatesJson != null) {
      dynamic parsed = const <dynamic>[];
      try {
        parsed = jsonDecode(candidatesJson);
      } catch (_) {}
      dynamic parsedAudio = const <dynamic>[];
      try {
        parsedAudio = jsonDecode(audioCandidatesJson ?? '[]');
      } catch (_) {}
      payload['candidates'] = parsed;
      payload['audioCandidates'] = parsedAudio;
      payload['transportCaps'] = transportCaps;
    }
    return sendJson(payload);
  }

  bool sendConnectReject({
    required String sessionId,
    required String targetClientDeviceId,
    required String code,
    required String reason,
  }) {
    return sendJson({
      'type': 'connect_reject',
      'sessionId': sessionId,
      'targetClientDeviceId': DeviceIdentity.normalizeDeviceId(
        targetClientDeviceId,
      ),
      'code': code,
      'reason': reason,
    });
  }

  bool sendQuickLaunchValidateResponse({
    required String requestId,
    required String requesterDeviceId,
    required bool ok,
    int code = 0,
    String reason = '',
    String suggestedName = '',
    String iconData = '',
  }) {
    if (!_registered) return false;
    return sendJson({
      'type': 'quick_launch_validate_res',
      'requestId': requestId,
      'requesterDeviceId': DeviceIdentity.normalizeDeviceId(requesterDeviceId),
      'ok': ok,
      'code': code,
      'reason': reason,
      'needsExeSelection': false,
      'directoryPath': '',
      'resolvedExePath': '',
      'suggestedName': suggestedName,
      'iconData': iconData,
      'candidates': const <dynamic>[],
    });
  }

  void sendForceDisconnect(String targetHostDeviceId) {
    sendJson({
      'type': 'account_force_disconnect',
      'targetHostDeviceId': DeviceIdentity.normalizeDeviceId(
        targetHostDeviceId,
      ),
    });
  }

  void sendBlacklistUser(String targetHostDeviceId) {
    sendJson({
      'type': 'account_blacklist_user',
      'targetHostDeviceId': DeviceIdentity.normalizeDeviceId(
        targetHostDeviceId,
      ),
    });
  }

  bool sendQuickLaunchStart({
    required String requestId,
    required String targetDeviceId,
    required String appId,
    required String exePath,
    required String appName,
  }) {
    return sendJson({
      'type': 'quick_launch_start_req',
      'requestId': requestId,
      'targetDeviceId': DeviceIdentity.normalizeDeviceId(targetDeviceId),
      'appId': appId,
      'exePath': exePath,
      'appName': appName,
    });
  }

  bool sendQuickLaunchBrowseRequest({
    required String requestId,
    required String targetDeviceId,
    required String path,
  }) {
    if (!_registered) return false;
    return sendJson({
      'type': 'quick_launch_browse_req',
      'requestId': requestId,
      'targetDeviceId': DeviceIdentity.normalizeDeviceId(targetDeviceId),
      'path': path,
    });
  }

  bool sendQuickLaunchValidateRequest({
    required String requestId,
    required String targetDeviceId,
    required String path,
  }) {
    if (!_registered) return false;
    return sendJson({
      'type': 'quick_launch_validate_req',
      'requestId': requestId,
      'targetDeviceId': DeviceIdentity.normalizeDeviceId(targetDeviceId),
      'path': path,
    });
  }

  bool sendQuickLaunchCancel({
    required String requestId,
    required String targetDeviceId,
  }) {
    return sendJson({
      'type': 'quick_launch_cancel',
      'requestId': requestId,
      'targetDeviceId': DeviceIdentity.normalizeDeviceId(targetDeviceId),
    });
  }

  bool sendNotifyPush({
    required String requestId,
    required String targetDeviceId,
    required String payloadJson,
  }) {
    if (!_registered) return false;
    return sendJson({
      'type': 'notify_push',
      'requestId': requestId,
      'targetDeviceId': DeviceIdentity.normalizeDeviceId(targetDeviceId),
      'senderDeviceId': DeviceIdentity.normalizeDeviceId(_deviceId),
      'senderDeviceName': _deviceName,
      'payloadJson': payloadJson,
    });
  }

  bool sendNotifyAck({
    required String requestId,
    required String requesterDeviceId,
    required bool delivered,
    required String reason,
  }) {
    if (!_registered) return false;
    return sendJson({
      'type': 'notify_ack',
      'requestId': requestId,
      'requesterDeviceId': DeviceIdentity.normalizeDeviceId(requesterDeviceId),
      'ok': delivered,
      'delivered': delivered,
      'reason': reason,
    });
  }

  void dispose() {
    unawaited(stopDirectPeerListener());
    for (final c in _directSessions.values.toList()) {
      c.close();
    }
    _directSessions.clear();
    stop();
    _stateCtrl.close();
    _devicesCtrl.close();
    _challengeCtrl.close();
    _authVerifiedCtrl.close();
    _versionResultCtrl.close();
    _bridgeReadyCtrl.close();
    _relayFallbackCtrl.close();
    _relayQueueCtrl.close();
    _relayBitrateCtrl.close();
    _rejectCtrl.close();
    _sessionEndedCtrl.close();
    _sessionEstablishedCtrl.close();
    _cooldownCtrl.close();
    _unreachableCtrl.close();
    _quickLaunchSyncCtrl.close();
    _quickLaunchStartResCtrl.close();
    _quickLaunchBrowseResCtrl.close();
    _quickLaunchValidateResCtrl.close();
    _incomingValidateReqCtrl.close();
    _incomingConnectCtrl.close();
    _incomingConnectAuthCtrl.close();
    _deviceIdReassignedCtrl.close();
    _accountAuthCtrl.close();
    _activityCtrl.close();
    _notifyPushCtrl.close();
    _notifyAckCtrl.close();
    _directSessionClosedCtrl.close();
    _directDiscoveredPeerCtrl.close();
  }
}

class _DirectPeerConn {
  _DirectPeerConn({
    required this.sessionId,
    required this.socket,
    required this.peerIp,
    required this.peerDeviceId,
    required this.peerDeviceName,
  });

  final String sessionId;
  final Socket socket;
  final String peerIp;
  final String peerDeviceId;
  final String peerDeviceName;
  bool sameAccountRequested = false;
  String proofNonce = '';
  StreamSubscription<String>? subscription;
  Future<void>? _pendingFlush;
  bool _closed = false;

  bool sendJson(Map<String, dynamic> payload) {
    if (_closed) return false;
    try {
      socket.write('${jsonEncode(payload)}\n');
      _scheduleFlush();
      return true;
    } catch (_) {
      return false;
    }
  }

  void _scheduleFlush() {
    if (_pendingFlush != null) return;
    _pendingFlush = socket
        .flush()
        .timeout(const Duration(milliseconds: 250))
        .catchError((_) {})
        .whenComplete(() => _pendingFlush = null);
  }

  Future<void> sendJsonAndClose(Map<String, dynamic> payload) async {
    if (_closed) return;
    _closed = true;
    try {
      socket.write('${jsonEncode(payload)}\n');
    } catch (_) {}
    try {
      final inflight = _pendingFlush;
      if (inflight != null) {
        await inflight;
      }
      await socket.flush().timeout(const Duration(milliseconds: 250));
    } catch (_) {}
    try {
      await subscription?.cancel();
    } catch (_) {}
    try {
      await socket.close().timeout(const Duration(milliseconds: 250));
    } catch (_) {}
    try {
      socket.destroy();
    } catch (_) {}
  }

  void close() {
    if (_closed) return;
    _closed = true;
    try {
      subscription?.cancel();
    } catch (_) {}
    try {
      socket.destroy();
    } catch (_) {}
  }
}
