import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';

import '../../core/models/osmium_settings.dart';
import '../../main.dart' show OsmiumHttpOverrides;
import '../engine/osmium_engine.dart';
import '../engine/platform_bridge.dart';
import '../signaling/signaling_client.dart';

class AndroidHostController extends ChangeNotifier {
  AndroidHostController({
    required this.engine,
    required this.platformBridge,
    required this.signaling,
    required this.getSettings,
  }) {
    _incomingSub = signaling.incomingConnectStream.listen(_onIncomingConnect);
    _sessionEndSub = signaling.sessionEndedStream.listen(_onSignalingSessionEnd);
  }

  final OsmiumEngine engine;
  final PlatformBridge platformBridge;
  final SignalingClient signaling;
  final OsmiumSettings Function() getSettings;

  StreamSubscription<IncomingConnectEvent>? _incomingSub;
  StreamSubscription<(String, String)>? _sessionEndSub;

  int _epoch = 0;
  bool _disposed = false;
  bool _isActive = false;
  bool _isStreaming = false;
  bool _viewOnly = false;
  String _activeSessionId = '';
  String _activeClientId = '';
  String _activeClientName = '';
  String _activeRouteLabel = '';
  String _statusText = '未开启或待机中';

  Pointer<Void>? _transport;
  Pointer<Void>? _hostSession;
  NativeKeyPair? _keyPair;
  WebSocket? _relayWs;
  Timer? _relayPumpTimer;
  Timer? _relayAckTimer;
  Timer? _pollTimer;

  bool get isActive => _isActive;
  bool get isStreaming => _isStreaming;
  String get activeClientName => _activeClientName;
  String get activeRouteLabel => _activeRouteLabel;
  String get statusText => _statusText;

  void _setStatus(String text, {bool? active, bool? streaming}) {
    if (_disposed) return;
    _statusText = text;
    if (active != null) _isActive = active;
    if (streaming != null) _isStreaming = streaming;
    notifyListeners();
  }

  void _onIncomingConnect(IncomingConnectEvent ev) {
    if (_disposed) return;
    unawaited(_handleIncoming(ev));
  }

  void _onSignalingSessionEnd((String, String) evt) {
    final (sid, reason) = evt;
    if (!_isActive || sid != _activeSessionId) return;
    if (reason == SignalingClient.peerOfflineReason && _relayWs == null) {
      // Direct P2P can survive temporary signaling drops.
      return;
    }
    unawaited(stopActiveSession(notifyPeer: false, statusMessage: '远端已断开连接'));
  }

  Future<void> _handleIncoming(IncomingConnectEvent ev) async {
    final settings = getSettings();
    if (!settings.allowRemoteControl) {
      signaling.sendConnectReject(
        sessionId: ev.sessionId,
        targetClientDeviceId: ev.clientDeviceId,
        code: 'REMOTE_DISABLED',
        reason: 'Android device disabled remote control',
      );
      return;
    }

    if (!engine.isAvailable || !engine.isHostModeSupported) {
      signaling.sendConnectReject(
        sessionId: ev.sessionId,
        targetClientDeviceId: ev.clientDeviceId,
        code: 'TRANSPORT_ERROR',
        reason: 'Android host engine unavailable',
      );
      return;
    }

    if (!ev.sameAccountVerified ||
        (ev.sameAccountAuthSecret?.trim().isEmpty ?? true)) {
      signaling.sendConnectReject(
        sessionId: ev.sessionId,
        targetClientDeviceId: ev.clientDeviceId,
        code: 'INVALID_ACCESS_CODE',
        reason: 'Android被控模式目前仅支持同账号设备免密直连',
      );
      return;
    }

    final captureReady = await platformBridge.isScreenCaptureReady();
    if (!captureReady) {
      signaling.sendConnectReject(
        sessionId: ev.sessionId,
        targetClientDeviceId: ev.clientDeviceId,
        code: 'REMOTE_DISABLED',
        reason: '请先在被控手机 Osmium「我的」页面点击授权屏幕共享',
      );
      _setStatus('收到 ${ev.clientName} 连接请求，但尚未授权屏幕共享', active: false, streaming: false);
      return;
    }

    // Same-account takeover if another host session is already active.
    if (_isActive) {
      await stopActiveSession(
        notifyPeer: true,
        reason: '已被您的另一台设备接管',
        statusMessage: '正在切换控制端…',
      );
      await Future<void>.delayed(const Duration(milliseconds: 250));
    }

    final myEpoch = ++_epoch;
    bool stale() => _disposed || myEpoch != _epoch;

    _activeSessionId = ev.sessionId;
    _activeClientId = ev.clientDeviceId;
    _activeClientName = ev.clientName.isNotEmpty ? ev.clientName : ev.clientDeviceId;
    _viewOnly = ev.viewOnlyRequested;
    _activeRouteLabel = '';
    _setStatus('正在与 $_activeClientName 建立加密会话…', active: true, streaming: false);

    final sessionToken = _hexToBytes(ev.sessionId);
    if (sessionToken == null || sessionToken.length != 16) {
      signaling.sendConnectReject(
        sessionId: ev.sessionId,
        targetClientDeviceId: ev.clientDeviceId,
        code: 'BAD_TOKEN',
        reason: 'Invalid session token',
      );
      await stopActiveSession(notifyPeer: false, statusMessage: '会话令牌无效');
      return;
    }

    Uint8List clientPubBytes;
    try {
      clientPubBytes = base64Decode(ev.clientPublicKeyBase64);
    } catch (_) {
      signaling.sendConnectReject(
        sessionId: ev.sessionId,
        targetClientDeviceId: ev.clientDeviceId,
        code: 'BAD_KEY',
        reason: 'Invalid client public key',
      );
      await stopActiveSession(notifyPeer: false, statusMessage: '客户端公钥无效');
      return;
    }

    final kp = engine.generateKeyPair();
    if (kp == null) {
      signaling.sendConnectReject(
        sessionId: ev.sessionId,
        targetClientDeviceId: ev.clientDeviceId,
        code: 'CRYPTO_ERROR',
        reason: 'Failed to generate host keypair',
      );
      await stopActiveSession(notifyPeer: false, statusMessage: '密钥生成失败');
      return;
    }
    _keyPair = kp;

    final rng = Random.secure();
    final challengeNonce = Uint8List.fromList(
      List<int>.generate(16, (_) => rng.nextInt(256)),
    );

    final derived = engine.deriveHostSessionMaterial(
      keyHandle: kp.handle,
      clientPubSpkiDer: clientPubBytes,
      sessionToken16: sessionToken,
      challengeNonce: challengeNonce,
      accessCode: ev.sameAccountAuthSecret!.trim(),
    );
    if (derived == null) {
      signaling.sendConnectReject(
        sessionId: ev.sessionId,
        targetClientDeviceId: ev.clientDeviceId,
        code: 'CRYPTO_ERROR',
        reason: 'Failed to derive session key',
      );
      await stopActiveSession(notifyPeer: false, statusMessage: '会话密钥协商失败');
      return;
    }

    final authComp = Completer<IncomingConnectAuthEvent>();
    final versionComp = Completer<VersionCheckResultEvent>();
    final bridgeComp = Completer<BridgeReadyEvent>();
    final relayFallbackComp = Completer<RelayFallbackEvent>();

    final subs = <StreamSubscription<dynamic>>[
      signaling.incomingConnectAuthStream.listen((a) {
        if (a.sessionId == ev.sessionId && !authComp.isCompleted) {
          authComp.complete(a);
        }
      }),
      signaling.versionResultStream.listen((v) {
        if (v.sessionId == ev.sessionId && !versionComp.isCompleted) {
          versionComp.complete(v);
        }
      }),
      signaling.bridgeReadyStream.listen((b) {
        if (b.sessionId == ev.sessionId && !bridgeComp.isCompleted) {
          bridgeComp.complete(b);
        }
      }),
      signaling.relayFallbackStream.listen((rf) {
        if (rf.sessionId == ev.sessionId &&
            rf.channel != 'audio' &&
            !relayFallbackComp.isCompleted) {
          relayFallbackComp.complete(rf);
        }
      }),
    ];

    Timer? candRetryTimer;
    try {
      signaling.sendConnectChallenge(
        sessionId: ev.sessionId,
        targetClientDeviceId: ev.clientDeviceId,
        hostPublicKeyBase64: kp.publicKeyBase64,
        hostChallengeNonceBase64: base64Encode(challengeNonce),
        enableEncryption: ev.enableEncryption,
        webrtcSupported: false,
      );

      final authMsg = await authComp.future.timeout(
        const Duration(seconds: 15),
        onTimeout: () => const IncomingConnectAuthEvent(
          sessionId: '',
          clientDeviceId: '',
          authTagBase64: '',
        ),
      );
      if (stale()) return;
      if (authMsg.sessionId.isEmpty) {
        await stopActiveSession(notifyPeer: false, statusMessage: '等待控制端验证超时');
        return;
      }

      Uint8List receivedTag;
      try {
        receivedTag = base64Decode(authMsg.authTagBase64);
      } catch (_) {
        receivedTag = Uint8List(0);
      }
      if (!_constantTimeEquals(receivedTag, derived.authTag32)) {
        signaling.sendConnectReject(
          sessionId: ev.sessionId,
          targetClientDeviceId: ev.clientDeviceId,
          code: 'INVALID_ACCESS_CODE',
          reason: 'Auth tag verification failed',
        );
        await stopActiveSession(notifyPeer: false, statusMessage: '控制端身份校验失败');
        return;
      }

      signaling.sendConnectAuthVerified(
        sessionId: ev.sessionId,
        targetClientDeviceId: ev.clientDeviceId,
      );

      final verRes = await versionComp.future.timeout(
        const Duration(seconds: 15),
        onTimeout: () => const VersionCheckResultEvent(
          sessionId: '',
          compatible: false,
          code: 'TIMEOUT',
          clientVersion: '',
          hostVersion: '',
          reason: 'Version check timed out',
        ),
      );
      if (stale()) return;
      if (!verRes.compatible) {
        await stopActiveSession(
          notifyPeer: false,
          statusMessage: '协议版本不兼容: ${verRes.reason}',
        );
        return;
      }

      final relayOnly = settings.relayOnly;
      final (stunHost, stunPort) = settings.resolvePrimaryStunEndpoint(
        signaling.advertisedStunHost,
        signaling.advertisedStunPort,
      );
      final preferTs = settings.preferTailscale;

      final txTuple = await Isolate.run<(int, String)?>(() {
        final isoEngine = OsmiumEngine();
        final res = isoEngine.createTransport(
          stunHost: relayOnly ? null : stunHost,
          stunPort: relayOnly ? 0 : stunPort,
          preferTailscale: preferTs,
        );
        if (res == null) return null;
        return (res.handle.address, res.candidatesJson);
      });
      if (stale()) {
        if (txTuple != null) {
          engine.destroyTransport(Pointer<Void>.fromAddress(txTuple.$1));
        }
        return;
      }
      if (txTuple == null) {
        signaling.sendConnectReject(
          sessionId: ev.sessionId,
          targetClientDeviceId: ev.clientDeviceId,
          code: 'TRANSPORT_ERROR',
          reason: 'Failed to create Android host transport',
        );
        await stopActiveSession(notifyPeer: false, statusMessage: '网络传输创建失败');
        return;
      }

      final transport = Pointer<Void>.fromAddress(txTuple.$1);
      _transport = transport;
      final localCandidatesJson = txTuple.$2;
      // Set native transport role to Host (2).
      engine.setTransportRole(transport, 2);

      signaling.sendBridgeCandidates(
        sessionId: ev.sessionId,
        candidatesJson: localCandidatesJson,
        audioCandidatesJson: '[]',
        transportCaps: const ['kcp-v1'],
      );
      candRetryTimer = Timer.periodic(const Duration(seconds: 4), (_) {
        if (!stale() && !bridgeComp.isCompleted) {
          signaling.sendBridgeCandidates(
            sessionId: ev.sessionId,
            candidatesJson: localCandidatesJson,
            audioCandidatesJson: '[]',
            transportCaps: const ['kcp-v1'],
          );
        }
      });

      final bridge = await bridgeComp.future.timeout(
        const Duration(seconds: 18),
        onTimeout: () => const BridgeReadyEvent(
          sessionId: '',
          peerDeviceId: '',
          candidatesJson: '[]',
          stunHost: '',
          stunPort: 0,
          relayToken: '',
          relayPath: '/relay',
        ),
      );
      candRetryTimer.cancel();
      candRetryTimer = null;
      if (stale()) return;
      if (bridge.sessionId.isEmpty) {
        await stopActiveSession(notifyPeer: true, reason: 'Bridge timeout', statusMessage: '网络候选交换超时');
        return;
      }

      engine.configureTransportCrypto(
        transport: transport,
        aesKey32: derived.aesKey32,
        enabled: ev.enableEncryption,
      );
      engine.setTransportKcpEnabled(
        transport: transport,
        enabled: bridge.kcpEnabled,
      );

      var connected = false;
      final skipDirect = relayOnly ||
          bridge.candidatesJson.trim().isEmpty ||
          bridge.candidatesJson.trim() == '[]';

      if (!skipDirect) {
        _setStatus('正在与 $_activeClientName 建立直连…');
        final txAddr = transport.address;
        final peerCands = bridge.candidatesJson;
        final hasTs = localCandidatesJson.contains('"ts4"') ||
            peerCands.contains('"ts4"');
        for (var attempt = 1; attempt <= 2 && !stale(); attempt++) {
          if (relayFallbackComp.isCompleted) break;
          final timeoutMs = hasTs ? (attempt == 1 ? 3500 : 2800) : 2200;
          final p2p = await Isolate.run<P2PConnectResult>(() {
            final isoEngine = OsmiumEngine();
            return isoEngine.connectPeerP2P(
              transport: Pointer<Void>.fromAddress(txAddr),
              sessionToken16: sessionToken,
              peerCandidatesJson: peerCands,
              timeoutMs: timeoutMs,
            );
          });
          if (stale()) return;
          if (p2p.success) {
            connected = true;
            _activeRouteLabel = switch (p2p.route) {
              1 => 'LAN 直连',
              2 => 'IPv6 直连',
              5 => 'Tailscale',
              _ => 'P2P 直连',
            };
            break;
          }
        }
      }

      if (!connected && !stale()) {
        _setStatus('直连未通，正在切换云端中继…');
        var relayToken = bridge.relayToken;
        var relayPath = bridge.relayPath;
        if (!relayFallbackComp.isCompleted) {
          signaling.sendRelayFallback(sessionId: ev.sessionId, channel: 'video');
        }
        if (relayToken.isEmpty) {
          final rf = await relayFallbackComp.future.timeout(
            const Duration(seconds: 5),
            onTimeout: () => const RelayFallbackEvent(
              sessionId: '',
              relayToken: '',
              relayPath: '/relay',
            ),
          );
          if (stale()) return;
          if (rf.relayToken.isNotEmpty) {
            relayToken = rf.relayToken;
            if (rf.relayPath.isNotEmpty) relayPath = rf.relayPath;
          }
        }

        if (relayToken.isEmpty) {
          await stopActiveSession(
            notifyPeer: true,
            reason: 'Relay token missing',
            statusMessage: '云端中继令牌缺失',
          );
          return;
        }

        connected = await _connectHostRelay(
          sessionId: ev.sessionId,
          relayPath: relayPath,
          relayToken: relayToken,
          sessionToken: sessionToken,
          transport: transport,
          stale: stale,
        );
        if (stale()) return;
        if (connected) {
          _activeRouteLabel = '云端中继';
        }
      }

      if (!connected) {
        await stopActiveSession(
          notifyPeer: true,
          reason: 'Network connect failed',
          statusMessage: '直连与云端中继均连接失败',
        );
        return;
      }

      final hostHandle = engine.startHostSession(
        transport: transport,
        expectedAuthTag32: derived.authTag32,
        screenWidth: 720,
        screenHeight: 1280,
        targetFps: 30,
      );
      if (hostHandle == null) {
        await stopActiveSession(
          notifyPeer: true,
          reason: 'Host pipeline failed',
          statusMessage: '启动 Android 被控会话失败',
        );
        return;
      }
      _hostSession = hostHandle;

      final captureOk = await platformBridge.startHostScreenStream(
        fps: 30,
        bitrate: 3500000,
      );
      if (stale()) return;
      if (!captureOk) {
        await stopActiveSession(
          notifyPeer: true,
          reason: 'Screen capture failed',
          statusMessage: '启动屏幕共享服务失败，请重新授权屏幕共享',
        );
        return;
      }

      _setStatus('等待 $_activeClientName 完成通道认证…', active: true, streaming: false);

      _pollTimer?.cancel();
      _pollTimer = Timer.periodic(const Duration(milliseconds: 8), (_) {
        if (stale() || _hostSession == null) return;
        for (var i = 0; i < 32; i++) {
          final hostEv = engine.pollHostEvent(_hostSession);
          if (hostEv == null) break;
          switch (hostEv.type) {
            case 10: // Authenticated
              signaling.sendSessionConfirm(sessionId: _activeSessionId);
              unawaited(platformBridge.requestHostKeyFrame());
              _setStatus(
                '正在被 $_activeClientName 远程控制（$_activeRouteLabel）',
                active: true,
                streaming: true,
              );
              break;
            case 11: // RequestIdr
              unawaited(platformBridge.requestHostKeyFrame());
              break;
            case 12: // InputJson
              if (!_viewOnly && hostEv.payload.isNotEmpty) {
                final jsonStr = utf8.decode(hostEv.payload, allowMalformed: true);
                unawaited(platformBridge.injectRemoteInputJson(jsonStr));
              }
              break;
            case 4: // SessionEnded
              final reason = hostEv.payload.isNotEmpty
                  ? utf8.decode(hostEv.payload, allowMalformed: true)
                  : '会话已结束';
              unawaited(
                stopActiveSession(
                  notifyPeer: false,
                  statusMessage: reason,
                ),
              );
              return;
          }
        }
      });
    } catch (e) {
      if (!stale()) {
        await stopActiveSession(
          notifyPeer: true,
          reason: 'Host error: $e',
          statusMessage: '被控会话异常: $e',
        );
      }
    } finally {
      candRetryTimer?.cancel();
      for (final s in subs) {
        await s.cancel();
      }
    }
  }

  Uri _buildHostRelayUri({
    required String relayPath,
    required String sessionId,
    required String relayToken,
  }) {
    final trimmed = relayPath.trim();
    final query = {
      'sessionId': sessionId,
      'role': 'host',
      'token': relayToken,
      'flow': '1',
    };
    if (trimmed.startsWith('wss://') ||
        trimmed.startsWith('ws://') ||
        trimmed.startsWith('https://') ||
        trimmed.startsWith('http://')) {
      final parsed = Uri.parse(trimmed);
      final wsScheme = (parsed.scheme == 'http' || parsed.scheme == 'ws')
          ? 'ws'
          : 'wss';
      final normalizedPath = parsed.path.isEmpty || parsed.path == '/'
          ? '/relay'
          : parsed.path;
      return parsed.replace(
        scheme: wsScheme,
        path: normalizedPath,
        queryParameters: query,
      );
    }
    final baseUri = Uri.parse(
      SignalingClient.normalizeServerUrl(signaling.serverUrl),
    );
    final normalizedPath = trimmed.isEmpty
        ? '/relay'
        : (trimmed.startsWith('/') ? trimmed : '/$trimmed');
    return baseUri.replace(path: normalizedPath, queryParameters: query);
  }

  Future<bool> _connectHostRelay({
    required String sessionId,
    required String relayPath,
    required String relayToken,
    required Uint8List sessionToken,
    required Pointer<Void> transport,
    required bool Function() stale,
  }) async {
    try {
      final uri = _buildHostRelayUri(
        relayPath: relayPath,
        sessionId: sessionId,
        relayToken: relayToken,
      );
      final httpClient = HttpClient()
        ..connectionTimeout = const Duration(seconds: 6)
        ..findProxy = (u) => OsmiumHttpOverrides.bypassLocalProxy
            ? 'DIRECT'
            : HttpClient.findProxyFromEnvironment(u);
      final ws = await WebSocket.connect(
        uri.toString(),
        customClient: httpClient,
      ).timeout(const Duration(seconds: 7));
      if (stale() || _transport != transport) {
        await ws.close();
        return false;
      }
      _relayWs = ws;

      if (!engine.enableRelay(
        transport: transport,
        sessionToken16: sessionToken,
        label: 'wss-host-relay',
      )) {
        _relayWs = null;
        await ws.close();
        return false;
      }

      final peerReady = Completer<bool>();
      var flowControl = false;
      var receivedBytes = 0;
      var lastAckBytes = 0;
      var lastAckMs = 0;
      final ackClock = Stopwatch()..start();

      void flushAck() {
        _relayAckTimer?.cancel();
        _relayAckTimer = null;
        if (!flowControl ||
            stale() ||
            !identical(_relayWs, ws) ||
            ws.readyState != WebSocket.open) {
          return;
        }
        if (receivedBytes <= lastAckBytes && lastAckBytes > 0) return;
        try {
          ws.add('{"type":"relay_ack","bytes":$receivedBytes}');
          lastAckBytes = receivedBytes;
          lastAckMs = ackClock.elapsedMilliseconds;
        } catch (_) {}
      }

      ws.listen(
        (dynamic data) {
          if (data is String) {
            try {
              final map = jsonDecode(data) as Map<String, dynamic>;
              if (map['type'] == 'relay_peer_ready') {
                flowControl = map['flowControl'] == true;
                if (!peerReady.isCompleted) peerReady.complete(true);
              }
            } catch (_) {}
          } else if (data is List<int>) {
            if (!peerReady.isCompleted && data.length >= 10) {
              peerReady.complete(true);
            }
            if (!stale() && _transport == transport) {
              final bytes = data is Uint8List ? data : Uint8List.fromList(data);
              engine.pushRelayBatch(transport, bytes);
              receivedBytes += bytes.length;
              final now = ackClock.elapsedMilliseconds;
              if (flowControl && ws.readyState == WebSocket.open) {
                if (lastAckBytes == 0 ||
                    now - lastAckMs >= 50 ||
                    receivedBytes - lastAckBytes >= 24 * 1024) {
                  flushAck();
                } else {
                  _relayAckTimer ??= Timer(
                    const Duration(milliseconds: 25),
                    flushAck,
                  );
                }
              }
            }
          }
        },
        onError: (_) {
          if (!peerReady.isCompleted) peerReady.complete(false);
        },
        onDone: () {
          if (!peerReady.isCompleted) peerReady.complete(false);
        },
        cancelOnError: true,
      );

      _relayPumpTimer?.cancel();
      _relayPumpTimer = Timer.periodic(const Duration(milliseconds: 2), (_) {
        if (stale() || !identical(_relayWs, ws) || _transport != transport) {
          return;
        }
        _flushRelayOutgoing(ws, transport);
      });

      final ready = await peerReady.future.timeout(
        const Duration(seconds: 12),
        onTimeout: () => false,
      );
      if (!ready || stale() || !identical(_relayWs, ws)) {
        if (identical(_relayWs, ws)) {
          _relayPumpTimer?.cancel();
          _relayPumpTimer = null;
          _relayWs = null;
        }
        await ws.close();
        return false;
      }
      return true;
    } catch (_) {
      return false;
    }
  }

  void _flushRelayOutgoing(WebSocket ws, Pointer<Void> transport) {
    if (ws.readyState != WebSocket.open) return;
    final batch = BytesBuilder(copy: false);
    var count = 0;
    while (count < 48) {
      final pkt = engine.pollRelayOutgoing(transport);
      if (pkt == null || pkt.isEmpty) break;
      final hdr = ByteData(2)..setUint16(0, pkt.length, Endian.little);
      batch.add(hdr.buffer.asUint8List());
      batch.add(pkt);
      count++;
      if (batch.length >= 32 * 1024) break;
    }
    if (batch.length > 0) {
      try {
        ws.add(batch.takeBytes());
      } catch (_) {}
    }
  }

  Future<void> stopActiveSession({
    bool notifyPeer = true,
    String reason = 'Host stopped session',
    String? statusMessage,
  }) async {
    _epoch++;
    _pollTimer?.cancel();
    _pollTimer = null;
    _relayPumpTimer?.cancel();
    _relayPumpTimer = null;
    _relayAckTimer?.cancel();
    _relayAckTimer = null;

    final sid = _activeSessionId;
    final cid = _activeClientId;
    _activeSessionId = '';
    _activeClientId = '';
    _activeClientName = '';
    _activeRouteLabel = '';

    await platformBridge.stopHostScreenStream();

    if (notifyPeer && sid.isNotEmpty && cid.isNotEmpty) {
      signaling.sendSessionEnd(
        sessionId: sid,
        targetDeviceId: cid,
        reason: reason,
        role: 'host',
      );
    }

    final hs = _hostSession;
    _hostSession = null;
    if (hs != null) {
      engine.stopHostSession(hs);
    }

    final ws = _relayWs;
    _relayWs = null;
    if (ws != null) {
      try {
        await ws.close();
      } catch (_) {}
    }

    final tx = _transport;
    _transport = null;
    if (tx != null) {
      engine.destroyTransport(tx);
    }

    final kp = _keyPair;
    _keyPair = null;
    if (kp != null) {
      engine.destroyKeyPair(kp.handle);
    }

    _setStatus(
      statusMessage ?? (getSettings().allowRemoteControl ? '待机中，等待同账号设备连接' : '未开启'),
      active: false,
      streaming: false,
    );
  }

  static Uint8List? _hexToBytes(String hex) {
    final clean = hex.trim();
    if (clean.length % 2 != 0 || clean.isEmpty) return null;
    final out = Uint8List(clean.length ~/ 2);
    for (var i = 0; i < out.length; i++) {
      final byte = int.tryParse(clean.substring(i * 2, i * 2 + 2), radix: 16);
      if (byte == null) return null;
      out[i] = byte;
    }
    return out;
  }

  static bool _constantTimeEquals(Uint8List a, Uint8List b) {
    if (a.length != b.length || a.isEmpty) return false;
    var diff = 0;
    for (var i = 0; i < a.length; i++) {
      diff |= a[i] ^ b[i];
    }
    return diff == 0;
  }

  @override
  void dispose() {
    _disposed = true;
    _incomingSub?.cancel();
    _sessionEndSub?.cancel();
    unawaited(stopActiveSession(notifyPeer: true, reason: 'App disposed'));
    super.dispose();
  }
}
