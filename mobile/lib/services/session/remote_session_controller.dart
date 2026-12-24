import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

import '../../core/constants/osmium_constants.dart';
import '../../core/models/account_models.dart';
import '../../core/models/device_identity.dart';
import '../../core/models/host_status.dart';
import '../../core/models/osmium_settings.dart';
import '../../core/models/session_scenarios.dart';
import '../../core/utils/platform_info.dart';
import '../../main.dart' show OsmiumHttpOverrides;
import '../engine/osmium_engine.dart';
import '../engine/platform_bridge.dart';
import '../signaling/signaling_client.dart';
import 'aux_channel.dart';
import 'community_relay_connection.dart';

enum SessionPhase {
  idle,
  requesting,
  authenticating,
  negotiatingTransport,
  connectingRelay,
  startingStream,
  streaming,
  ended,
  failed,
}

class SessionConnectRequest {
  const SessionConnectRequest({
    required this.targetDeviceId,
    required this.targetDeviceName,
    this.accessCode = '',
    this.sameAccount = false,
    this.viewOnly = false,
    this.fileTransferOnly = false,
    this.controlledByOtherAccount = false,
  });

  final String targetDeviceId;
  final String targetDeviceName;
  final String accessCode;
  final bool sameAccount;
  final bool viewOnly;
  final bool fileTransferOnly;
  final bool controlledByOtherAccount;
}

/// Runs one FFI call that owns a native transport. Production defers it to a
/// worker isolate; tests run it inline against a fake engine.
typedef TransportOpRunner = Future<T> Function<T>(
  int transportAddr,
  FutureOr<T> Function() op,
);

/// Runs a transport-independent FFI call (STUN gather / socket bind).
typedef EngineOpRunner = Future<T> Function<T>(FutureOr<T> Function() op);

Future<T> _defaultTransportOpRunner<T>(
  int transportAddr,
  FutureOr<T> Function() op,
) => Isolate.run(op);

Future<T> _defaultEngineOpRunner<T>(FutureOr<T> Function() op) =>
    Isolate.run(op);

// Isolate.run copies the closure's entire captured context. A closure created
// inside `_connect` drags along its completers and subscriptions, which are
// unsendable, so worker-isolate ops are built here and capture only arguments.
(int, String)? Function() _createTransportOp(
  OsmiumEngine Function() engineFactory,
  String? stunHost,
  int stunPort,
  bool preferTailscale,
) => () {
  final created = engineFactory().createTransport(
    stunHost: stunHost,
    stunPort: stunPort,
    preferTailscale: preferTailscale,
  );
  if (created == null) return null;
  return (created.handle.address, created.candidatesJson);
};

(bool, int, String) Function() _connectPeerOp(
  OsmiumEngine Function() engineFactory,
  int transportAddr,
  Uint8List sessionToken,
  String peerCandidatesJson,
  int timeoutMs,
) => () {
  final res = engineFactory().connectPeerP2P(
    transport: Pointer<Void>.fromAddress(transportAddr),
    sessionToken16: sessionToken,
    peerCandidatesJson: peerCandidatesJson,
    timeoutMs: timeoutMs,
  );
  return (res.success, res.route, res.endpoint);
};

(int, String) Function() _authenticateOp(
  OsmiumEngine Function() engineFactory,
  int transportAddr,
  Uint8List authTag,
  OsmiumSettings settings,
  int timeoutMs,
) =>
    () => engineFactory().authenticateClient(
      transport: Pointer<Void>.fromAddress(transportAddr),
      authTag32: authTag,
      settings: settings,
      timeoutMs: timeoutMs,
    );

/// Shows the security captcha for a connect challenge; resolves true once the
/// server marked it solved.
typedef ConnectCaptchaSolver = Future<bool> Function(
  AccountChallengeInfo challenge,
);

const String _accountRequiredText = '仅已登录且状态正常的账户可发起远程控制，被控无需登录';
const String _captchaRequiredText = '当日远控次数已达安全验证阈值，请先完成人机验证';

/// Mirrors Windows `P2PCoordinator.FormatReject` (zh-CN strings).
String formatConnectReject(ConnectRejectEvent rej) {
  switch (int.tryParse(rej.code.trim())) {
    case OsmiumErrorCode.accountAuthRequired:
      return _accountRequiredText;
    case OsmiumErrorCode.accountLocked:
      return '该账户当前处于安全锁定状态，请先解锁';
    case OsmiumErrorCode.blacklistedByHost:
      return '被控端账户已将您拉黑，无法发起远程控制';
    case OsmiumErrorCode.captchaRequired:
      return _captchaRequiredText;
    case OsmiumErrorCode.connectCooldown:
      final waitSeconds = max(1, (max(1000, rej.cooldownMs) / 1000).ceil());
      return '操作过于频繁，请等待$waitSeconds秒后再试';
    case OsmiumErrorCode.deviceOffline:
      return '目标设备当前不在线';
    case OsmiumErrorCode.remoteDisabled:
      return '目标设备已关闭允许远程控制';
    case OsmiumErrorCode.selfConnect:
      return '不能连接本机自身';
    case OsmiumErrorCode.rateLimited:
      return '请求过于频繁，请稍后再试';
  }

  // Host-originated string codes; the host sends English reasons.
  switch (rej.code.trim().toUpperCase()) {
    case 'REMOTE_DISABLED':
      return '目标设备已关闭允许远程控制';
    case 'CIRCULAR_SESSION':
      return '双方正在互相控制，无法建立循环远程连接';
    case 'ENCRYPTION_MISMATCH':
      return '加密传输设置不一致，需被控端与主控端同时开启或关闭';
    case 'INVALID_ACCESS_CODE':
      return '远控代码不正确，对方拒绝接入';
    case 'HOST_BUSY':
      return '目标设备正在被其他设备远程控制';
    case 'USER_DECLINED':
      return '对方已拒绝本次连接';
  }

  if (rej.reason.trim().isNotEmpty) return rej.reason.trim();
  return rej.code.trim().isEmpty ? '目标主机拒绝连接' : '连接被拒绝 - ${rej.code.trim()}';
}

typedef _PendingVirtualDisplayRequest = ({
  int id,
  bool enabled,
  bool virtualDisplayActive,
  int lastActionSeq,
  Timer timer,
});

class RemoteSessionController extends ChangeNotifier {
  RemoteSessionController({
    required this.engine,
    required this.platformBridge,
    required this.signaling,
    required OsmiumSettings initialSettings,
    this.solveCaptcha,
    this.refreshAuthToken,
    this.onDesktopWallpaperReceived,
    this.onVerifiedRoute,
    OsmiumEngine Function()? isolateEngineFactory,
    TransportOpRunner? transportOpRunner,
    EngineOpRunner? engineOpRunner,
  }) : _settings = initialSettings,
       _isolateEngineFactory = isolateEngineFactory ?? OsmiumEngine.new,
       _transportOpRunner = transportOpRunner ?? _defaultTransportOpRunner,
       _engineOpRunner = engineOpRunner ?? _defaultEngineOpRunner;

  final OsmiumEngine engine;
  final PlatformBridge platformBridge;
  final SignalingClient signaling;

  final ConnectCaptchaSolver? solveCaptcha;
  final Future<String?> Function()? refreshAuthToken;
  final void Function(String deviceId, Uint8List wallpaperBytes)?
  onDesktopWallpaperReceived;
  final void Function(String deviceId, String routeLabel)? onVerifiedRoute;
  final OsmiumEngine Function() _isolateEngineFactory;
  final TransportOpRunner _transportOpRunner;
  final EngineOpRunner _engineOpRunner;

  OsmiumSettings _settings;
  OsmiumSettings get settings => _settings;

  SessionPhase _phase = SessionPhase.idle;
  SessionPhase get phase => _phase;

  String _statusText = '';
  String get statusText => _statusText;

  String? _errorMessage;
  String? get errorMessage => _errorMessage;

  AccountChallengeInfo? _pendingCaptcha;
  AccountChallengeInfo? get pendingCaptcha => _pendingCaptcha;

  SessionConnectRequest? _request;
  SessionConnectRequest? get request => _request;

  String _sessionId = '';
  String _hostName = '';
  String get hostName =>
      _hostName.isNotEmpty ? _hostName : (_request?.targetDeviceName ?? '');

  int? _textureId;
  int? get textureId => _textureId;

  int _surfaceHandleId = 0;
  bool _surfaceHandlesCropAndRotation = true;
  bool get surfaceHandlesCropAndRotation => _surfaceHandlesCropAndRotation;

  SessionStatsSnapshot _stats = const SessionStatsSnapshot();
  SessionStatsSnapshot get stats => _stats;

  HostSessionStatusDto _hostStatus = const HostSessionStatusDto();
  HostSessionStatusDto get hostStatus => _hostStatus;

  MobileConnectionDiagnostics _diagnostics =
      const MobileConnectionDiagnostics();
  MobileConnectionDiagnostics get diagnostics => _diagnostics;
  bool _virtualDisplayAutoApplied = false;
  bool _virtualDisplayMatchedHost = false;
  final Map<int, _PendingVirtualDisplayRequest> _pendingVirtualDisplayRequests =
      {};
  int _nextVirtualDisplayRequestId = 0;
  bool _lastReportedDevicePortrait = false;
  int _lastVirtualAudioToggleMs = 0;

  HostTextFocus _textFocus = HostTextFocus.none;
  HostTextFocus get textFocus => _textFocus;
  bool _textFocusAnswered = false;
  Timer? _textFocusTimer;

  bool _audioMuted = false;
  bool get audioMuted => _audioMuted;

  bool _virtualSpeaker = false;
  bool get virtualSpeaker => _virtualSpeaker;

  bool _micEnabled = false;
  bool get micEnabled => _micEnabled;

  bool _pointerCaptureActive = false;
  bool get pointerCaptureActive => _pointerCaptureActive;

  bool _viewOnly = false;
  bool get viewOnly => _viewOnly;

  /// The host granted this session view-only, so input can't be turned back on.
  bool get viewOnlyLocked => _request?.viewOnly ?? false;
  String? get targetDeviceId => _request?.targetDeviceId;

  int _orientationMode = 2; // 0=system, 1=portrait, 2=landscape
  int get orientationMode => _orientationMode;

  AuxTransferProgressEvent? _lastTransferProgress;
  AuxTransferProgressEvent? get lastTransferProgress => _lastTransferProgress;

  List<DirectTransferSnapshot> _directTransfers = const [];
  List<DirectTransferSnapshot> get directTransfers => _directTransfers;
  int get activeDirectTransferCount => _directTransfers
      .where(
        (t) =>
            t.status == DirectTransferStatus.transferring ||
            t.status == DirectTransferStatus.queued ||
            t.status == DirectTransferStatus.paused,
      )
      .length;
  String get downloadDirectoryPath => _auxChannel?.downloadDirectoryPath ?? '';

  String? _toastMessage;
  String? get toastMessage => _toastMessage;

  HostAppContext _appContext = HostAppContext.empty;
  HostAppContext get appContext => _appContext;

  Pointer<Void>? _transportHandle;
  Pointer<Void>? _audioTransportHandle;
  Pointer<Void>? _sessionHandle;
  NativeKeyPair? _keyPair;

  WebSocket? _relayWs;
  Timer? _relayPumpTimer;
  Timer? _relayAckFlushTimer;
  Timer? _relaySilenceTimer;
  WebSocket? _audioRelayWs;
  Timer? _audioRelayPumpTimer;
  CommunityRelayConnection? _videoCommunityRelay;
  CommunityRelayConnection? _audioCommunityRelay;
  final Set<int> _relayBound = <int>{};
  String _videoRelayLocation = '';
  bool _audioTransportConnected = false;
  bool _audioTransportAttached = false;
  Timer? _eventPollTimer;
  Timer? _statsTimer;

  AuxTransferChannel? _auxChannel;
  StreamSubscription<NativeInputEvent>? _nativeInputSub;
  StreamSubscription<String>? _networkEventsSub;
  StreamSubscription<(String, String)>? _sessionEndSub;
  StreamSubscription<String>? _sessionEstablishedSub;
  StreamSubscription<String>? _auxClipSub;
  StreamSubscription<Uint8List>? _auxClipImgSub;
  StreamSubscription<List<String>>? _auxFilesSub;
  StreamSubscription<Uint8List>? _auxWallpaperSub;
  StreamSubscription<AuxTransferProgressEvent>? _auxProgressSub;
  StreamSubscription<List<DirectTransferSnapshot>>? _auxDirectSub;
  StreamSubscription<Map<String, dynamic>>? _auxHostContextSub;
  StreamSubscription<String>? _clipboardEventsSub;
  String? _lastSyncedTextSig;
  String? _lastSyncedImageSig;
  bool _clipSyncInFlight = false;

  bool _disposed = false;
  bool _cancelling = false;
  bool _backgrounded = false;
  bool get isBackgrounded => _backgrounded;
  bool _hasReceivedFirstFrame = false;
  bool get hasReceivedFirstFrame => _hasReceivedFirstFrame;
  Future<void>? _cleanupInFlight;

  // `bridge_ready` reached means the host already holds a session handle for
  // us, so a failure must be reported with session_end(failed:true) or the host
  // keeps the slot reserved and rejects the retry with HOST_BUSY.
  bool _bridgeReached = false;
  bool _connectRequestSent = false;
  bool _peerRejected = false;
  bool _signalingEndSent = false;
  bool _sessionConfirmed = false;
  bool _sessionEstablished = false;
  bool _reliableAuxTransport = false;
  int _relayAttempts = 0;
  String _lastLtoken = '';
  int _autoReconnectAttempts = 0;
  Timer? _autoReconnectTimer;
  bool _handlingRemoteEnd = false;
  static const int _maxAutoReconnectAttempts = 5;

  // Every connect() run gets a generation. Stale runs may finish their awaits
  // but must never mutate session state or tear down a newer session.
  int _connectEpoch = 0;

  // Native transport addresses referenced by in-flight Isolate.run FFI calls.
  // Cleanup defers destroyTransport for these addresses so a cancel cannot free
  // a transport while connectPeerP2P/authenticateClient is still using it.
  final Set<int> _nativeOpsInFlight = <int>{};
  final Map<int, Pointer<Void>> _deferredTransportDestroy =
      <int, Pointer<Void>>{};

  bool _isStale(int epoch) =>
      _disposed || epoch != _connectEpoch || _cancelling;

  Future<T> _runTransportOp<T>(
    int transportAddr,
    FutureOr<T> Function() op,
  ) async {
    _nativeOpsInFlight.add(transportAddr);
    try {
      return await _transportOpRunner<T>(transportAddr, op);
    } finally {
      _nativeOpsInFlight.remove(transportAddr);
      final deferred = _deferredTransportDestroy.remove(transportAddr);
      if (deferred != null) {
        engine.destroyTransport(deferred);
      }
    }
  }

  void clearToast() {
    if (_toastMessage != null) {
      _toastMessage = null;
      notifyListeners();
    }
  }

  void _emitToast(String msg) {
    _toastMessage = msg;
    notifyListeners();
  }

  void _setPhase(SessionPhase next, String label) {
    if (_disposed) return;
    _phase = next;
    _statusText = label;
    notifyListeners();
  }

  Future<void> connect(SessionConnectRequest req, {required String ltoken}) =>
      _connect(req, ltoken: ltoken, captchaRetried: false, authRetried: false);

  bool _isRetryableReject(ConnectRejectEvent rej) {
    final numericCode = int.tryParse(rej.code.trim());
    if (numericCode != null) {
      switch (numericCode) {
        case OsmiumErrorCode.connectCooldown:
        case OsmiumErrorCode.rateLimited:
        case OsmiumErrorCode.deviceOffline:
          return true;
        case OsmiumErrorCode.remoteDisabled:
        case OsmiumErrorCode.selfConnect:
        case OsmiumErrorCode.accountLocked:
        case OsmiumErrorCode.blacklistedByHost:
        case OsmiumErrorCode.accountAuthRequired:
        case OsmiumErrorCode.captchaRequired:
          return false;
      }
    }
    final upper = rej.code.trim().toUpperCase();
    if (upper == 'HOST_BUSY' ||
        upper == 'SESSION_BUSY' ||
        upper == 'BUSY' ||
        upper == 'TARGET_OFFLINE') {
      return true;
    }
    return false;
  }

  int _retryDelayForReject(ConnectRejectEvent rej) {
    final numericCode = int.tryParse(rej.code.trim());
    if (numericCode == OsmiumErrorCode.connectCooldown) {
      return (rej.cooldownMs > 0 ? rej.cooldownMs + 300 : 3000).clamp(
        1500,
        10000,
      );
    }
    if (numericCode == OsmiumErrorCode.rateLimited) return 4000;
    if (numericCode == OsmiumErrorCode.deviceOffline) return 3500;
    return 2500;
  }

  Future<void> _cleanupFailedRound() async {
    _relayPumpTimer?.cancel();
    _relayPumpTimer = null;
    _relayAckFlushTimer?.cancel();
    _relayAckFlushTimer = null;
    _audioRelayPumpTimer?.cancel();
    _audioRelayPumpTimer = null;
    _audioTransportConnected = false;
    _audioTransportAttached = false;

    if ((_bridgeReached || (_connectRequestSent && !_peerRejected)) &&
        !_signalingEndSent &&
        _sessionId.isNotEmpty &&
        _request != null) {
      _signalingEndSent = true;
      signaling.sendSessionEnd(
        sessionId: _sessionId,
        targetDeviceId: _request!.targetDeviceId,
        reason: 'Client round retry',
        failed: true,
      );
    } else if (_sessionId.isNotEmpty) {
      signaling.closeDirectSession(_sessionId);
    }

    _videoCommunityRelay?.close();
    _videoCommunityRelay = null;
    _audioCommunityRelay?.close();
    _audioCommunityRelay = null;
    _relaySilenceTimer?.cancel();
    _relaySilenceTimer = null;
    _relayBound.clear();
    _videoRelayLocation = '';

    try {
      await _relayWs?.close().timeout(const Duration(milliseconds: 400));
    } catch (_) {}
    _relayWs = null;

    try {
      await _audioRelayWs?.close().timeout(const Duration(milliseconds: 400));
    } catch (_) {}
    _audioRelayWs = null;

    final audioTransport = _audioTransportHandle;
    _audioTransportHandle = null;
    if (audioTransport != null) {
      if (_nativeOpsInFlight.contains(audioTransport.address)) {
        _deferredTransportDestroy[audioTransport.address] = audioTransport;
      } else {
        engine.destroyTransport(audioTransport);
      }
    }

    final transport = _transportHandle;
    _transportHandle = null;
    if (transport != null) {
      if (_nativeOpsInFlight.contains(transport.address)) {
        _deferredTransportDestroy[transport.address] = transport;
      } else {
        engine.destroyTransport(transport);
      }
    }

    if (_keyPair != null) {
      engine.destroyKeyPair(_keyPair!.handle);
      _keyPair = null;
    }

    if (_textureId != null) {
      _textureId = null;
      _surfaceHandleId = 0;
      _surfaceHandlesCropAndRotation = true;
      await platformBridge.destroySurface();
    }

    _bridgeReached = false;
    _connectRequestSent = false;
    _peerRejected = false;
    _signalingEndSent = false;
    _relayAttempts = 0;
  }

  Future<void> _connect(
    SessionConnectRequest req, {
    required String ltoken,
    required bool captchaRetried,
    bool authRetried = false,
    bool preserveAutoReconnectCount = false,
  }) async {
    _autoReconnectTimer?.cancel();
    _autoReconnectTimer = null;
    if (!preserveAutoReconnectCount) {
      _autoReconnectAttempts = 0;
    }
    _lastLtoken = ltoken;
    if (_phase != SessionPhase.idle ||
        _transportHandle != null ||
        _audioTransportHandle != null ||
        _sessionHandle != null ||
        _relayWs != null ||
        _audioRelayWs != null ||
        _textureId != null) {
      await disconnect(notifySignaling: false, resetState: false);
    }

    final epoch = ++_connectEpoch;
    _cancelling = false;
    _handlingRemoteEnd = false;
    _request = req;
    _hostName = req.targetDeviceName;
    _viewOnly = req.viewOnly;
    _errorMessage = null;
    _pendingCaptcha = null;
    _hasReceivedFirstFrame = false;
    _bridgeReached = false;
    _connectRequestSent = false;
    _peerRejected = false;
    _signalingEndSent = false;
    _sessionConfirmed = false;
    _sessionEstablished = false;
    _reliableAuxTransport = false;
    _relayAttempts = 0;
    _audioTransportConnected = false;
    _audioTransportAttached = false;
    _virtualDisplayAutoApplied = false;
    _virtualDisplayMatchedHost = false;
    _privacyAutoApplied = false;
    _audioMuted = !_settings.enableAudio;
    _virtualSpeaker = _settings.muteHostSpeakers;
    _micEnabled = _settings.enableVirtualMic && !req.fileTransferOnly;
    _localImeMicPaused = false;
    _lastHostMouseModeSent = null;
    _orientationMode = _settings.screenOrientationMode;
    _directTransfers = const [];
    _hostStatus = const HostSessionStatusDto();
    _diagnostics = const MobileConnectionDiagnostics(
      stage: MobileConnectionStage.signaling,
    );

    bool aborted() => _isStale(epoch);

    if (!engine.isAvailable) {
      _fail('原生引擎库加载失败，请重启应用或重新安装当前平台版本');
      return;
    }

    unawaited(WakelockPlus.enable().catchError((_) {}));
    if (!req.fileTransferOnly) {
      unawaited(platformBridge.setImmersiveMode(true));
    }

    var curLtoken = ltoken;
    var curCaptchaRetried = captchaRetried;
    var curAuthRetried = authRetried;
    // Standalone File Transfer prefers DirectPeerSignaling (LAN/Tailscale TCP 47991) FIRST so
    // `fileTransferOnly: true` is preserved verbatim and never collides with an active cloud
    // remote desktop session on the same host (falls back immediately to Cloud Signaling over WAN).
    var preferDirectFallback = req.fileTransferOnly;

    for (var round = 1; !aborted(); round++) {
      Uint8List? directToken;
      final skipCloudWait =
          preferDirectFallback ||
          (signaling.state != SignalingConnectionState.connected &&
              (signaling.isUpstreamGatewayError ||
                  signaling.hasCachedDirectPeerIps(req.targetDeviceId)));
      final ready = skipCloudWait
          ? false
          : await signaling.ensureConnectedAndResponsive(
              timeout: const Duration(seconds: 3),
            );
      if (aborted()) return;
      if (!ready ||
          preferDirectFallback ||
          signaling.state != SignalingConnectionState.connected) {
        _setPhase(
          SessionPhase.requesting,
          req.fileTransferOnly &&
                  round == 1 &&
                  signaling.state == SignalingConnectionState.connected
              ? '正在优先建立独立文件传输直连通道…'
              : (preferDirectFallback
                    ? '云端提示目标离线或超时，正在探测局域网/Tailscale无中心直连…'
                    : (signaling.isUpstreamGatewayError
                          ? '官方信令服务器暂时异常（429/502），正在探测局域网/Tailscale无中心直连…'
                          : '信令暂未就绪，正在探测局域网/Tailscale无中心直连…')),
        );
        final rng = Random.secure();
        final probeToken = Uint8List.fromList(
          List<int>.generate(16, (_) => rng.nextInt(256)),
        );
        final probeSid = probeToken
            .map((b) => b.toRadixString(16).padLeft(2, '0'))
            .join()
            .toUpperCase();
        final directRes =
            req.fileTransferOnly &&
                round == 1 &&
                signaling.state == SignalingConnectionState.connected
            ? await signaling
                  .tryOpenDirectPeerSession(
                    sessionId: probeSid,
                    targetDeviceId: req.targetDeviceId,
                  )
                  .timeout(
                    const Duration(milliseconds: 1800),
                    onTimeout: () {
                      signaling.closeDirectSession(probeSid);
                      return (success: false, peerIp: '', matchedDeviceId: '');
                    },
                  )
            : await signaling.tryOpenDirectPeerSession(
                sessionId: probeSid,
                targetDeviceId: req.targetDeviceId,
              );
        if (aborted()) {
          signaling.closeDirectSession(probeSid);
          return;
        }
        if (directRes.success) {
          directToken = probeToken;
          preferDirectFallback = false;
          _setPhase(
            SessionPhase.requesting,
            '已通过无中心直连联络主机（${directRes.peerIp}），正在握手…',
          );
        } else if (preferDirectFallback &&
            signaling.state == SignalingConnectionState.connected) {
          preferDirectFallback = false;
        } else {
          preferDirectFallback = false;
          _setPhase(
            SessionPhase.requesting,
            signaling.isUpstreamGatewayError
                ? '官方信令服务器暂时异常（429/502），未发现直连服务，正在重试（第$round轮）…'
                : '信令暂未就绪，正在重试连接（第$round轮）…',
          );
          for (var w = 0; w < 10 && !aborted(); w++) {
            await Future<void>.delayed(const Duration(milliseconds: 250));
          }
          continue;
        }
      }

      final allowUnauthenticated =
          directToken != null ||
          ((_settings.isCustomSignalingServer ||
                  signaling.guestControllerEnabled) &&
              !req.sameAccount);
      if (!allowUnauthenticated && curLtoken.trim().isEmpty) {
        if (!curAuthRetried && refreshAuthToken != null) {
          _setPhase(SessionPhase.requesting, '正在刷新登录状态');
          final fresh = await refreshAuthToken!();
          if (aborted()) return;
          if (fresh == null || fresh.trim().isEmpty) {
            _fail(_accountRequiredText);
            return;
          }
          curLtoken = fresh;
          curAuthRetried = true;
        } else {
          _fail(_accountRequiredText);
          return;
        }
      }

      final outcome = await _connectSingleRound(
        req,
        ltoken: curLtoken,
        captchaRetried: curCaptchaRetried,
        authRetried: curAuthRetried,
        epoch: epoch,
        round: round,
        preSessionToken: directToken,
      );
      if (aborted()) return;
      if (outcome.succeeded) return;

      if (outcome.needAuthRefresh && !curAuthRetried && refreshAuthToken != null) {
        await _cleanupFailedRound();
        if (aborted()) return;
        _setPhase(SessionPhase.requesting, '正在刷新登录状态');
        final fresh = await refreshAuthToken!();
        if (aborted()) return;
        if (fresh == null || fresh.trim().isEmpty) {
          _fail(_accountRequiredText);
          return;
        }
        curLtoken = fresh;
        curAuthRetried = true;
        continue;
      }

      if (outcome.captchaChallenge != null &&
          !curCaptchaRetried &&
          solveCaptcha != null) {
        await _cleanupFailedRound();
        if (aborted()) return;
        _setPhase(SessionPhase.requesting, _captchaRequiredText);
        final solved = await solveCaptcha!(outcome.captchaChallenge!);
        if (aborted()) return;
        if (!solved) {
          _fail('已取消安全人机验证');
          return;
        }
        curCaptchaRetried = true;
        continue;
      }

      if (!outcome.retryable) {
        _fail(outcome.message);
        return;
      }

      await _cleanupFailedRound();
      if (aborted()) return;
      final lowerMsg = outcome.message.toLowerCase();
      if (directToken == null &&
          (lowerMsg.contains('离线') ||
              lowerMsg.contains('offline') ||
              lowerMsg.contains('断开') ||
              lowerMsg.contains('disconnected') ||
              lowerMsg.contains('超时') ||
              lowerMsg.contains('timeout'))) {
        preferDirectFallback = true;
      }
      final delayMs = preferDirectFallback
          ? 350
          : outcome.retryDelayMs.clamp(500, 10000);
      final secs = (delayMs / 1000).ceil().clamp(1, 10);
      _setPhase(
        SessionPhase.requesting,
        '第$round轮未连通（${outcome.message}），$secs秒后刷新直连/Tailscale/中继并开始第${round + 1}轮重连…',
      );
      final slices = (delayMs / 250).ceil();
      for (var s = 0; s < slices && !aborted(); s++) {
        await Future<void>.delayed(const Duration(milliseconds: 250));
      }
    }
  }

  Future<_ConnectRoundOutcome> _connectSingleRound(
    SessionConnectRequest req, {
    required String ltoken,
    required bool captchaRetried,
    required bool authRetried,
    required int epoch,
    required int round,
    Uint8List? preSessionToken,
  }) async {
    bool aborted() => _isStale(epoch);
    _bridgeReached = false;
    _connectRequestSent = false;
    _peerRejected = false;
    _signalingEndSent = false;
    _relayAttempts = 0;
    _audioTransportConnected = false;
    _audioTransportAttached = false;
    _diagnostics = const MobileConnectionDiagnostics(
      stage: MobileConnectionStage.signaling,
    );

    // Generate 16-byte session token & uppercase hex sessionId (matches Osmium C# Convert.ToHexString)
    final rng = Random.secure();
    final sessionToken = (preSessionToken != null && preSessionToken.length == 16)
        ? preSessionToken
        : Uint8List.fromList(
            List<int>.generate(16, (_) => rng.nextInt(256)),
          );
    final audioSessionToken = Uint8List.fromList(sessionToken);
    audioSessionToken[15] ^= 0xA5;
    final sid = sessionToken
        .map((b) => b.toRadixString(16).padLeft(2, '0'))
        .join()
        .toUpperCase();
    _sessionId = sid;
    final isDirectSignaling = signaling.isDirectSession(sid);
    final relayOnly = !isDirectSignaling && _settings.relayOnly;

    _setPhase(
      SessionPhase.requesting,
      round > 1 ? '正在联络目标主机（第$round轮）' : '正在联络目标主机',
    );

    // Step 1: Generate ephemeral ECDH P-256 keypair
    _keyPair = engine.generateKeyPair();
    if (_keyPair == null) {
      return const _ConnectRoundOutcome.terminal('密钥生成失败');
    }

    // Set up signaling listeners scoped to this run's sessionId.
    final challengeComp = Completer<ConnectChallengeEvent>();
    final bridgeComp = Completer<BridgeReadyEvent>();
    final relayFallbackComp = Completer<RelayFallbackEvent>();
    final rejectComp = Completer<ConnectRejectEvent>();
    final wsLostComp = Completer<void>();

    final subs = <StreamSubscription<dynamic>>[
      if (!isDirectSignaling)
        signaling.stateStream.listen((s) {
          if (s != SignalingConnectionState.connected &&
              !wsLostComp.isCompleted) {
            wsLostComp.complete();
          }
        })
      else
        signaling.directSessionClosedStream.listen((closedSid) {
          if (closedSid == sid && !wsLostComp.isCompleted) {
            wsLostComp.complete();
          }
        }),
      signaling.challengeStream.listen((e) {
        if (e.sessionId == sid && !challengeComp.isCompleted) {
          challengeComp.complete(e);
        }
      }),
      signaling.bridgeReadyStream.listen((e) {
        if (e.sessionId == sid && !bridgeComp.isCompleted) {
          bridgeComp.complete(e);
        }
      }),
      signaling.relayFallbackStream.listen((e) {
        if (e.sessionId == sid &&
            e.channel != 'audio' &&
            !relayFallbackComp.isCompleted) {
          relayFallbackComp.complete(e);
        }
      }),
      signaling.rejectStream.listen((e) {
        if (e.sessionId == sid && !rejectComp.isCompleted) {
          rejectComp.complete(e);
        }
      }),
    ];

    _ConnectRoundOutcome? waitFailure;

    Future<T?> awaitOrReject<T>(
      Future<T> target,
      Duration timeout, {
      bool allowCaptchaRetry = false,
      bool allowAuthRetry = false,
    }) async {
      final result = await Future.any<Object?>([
        target,
        rejectComp.future,
        wsLostComp.future.then((_) => const _SignalingLostSentinel()),
        Future<Object?>.delayed(timeout, () => const _TimeoutSentinel()),
      ]);
      if (aborted()) return null;
      if (result is _SignalingLostSentinel) {
        waitFailure = const _ConnectRoundOutcome.retry('信令连接已断开');
        return null;
      }
      if (result is ConnectRejectEvent) {
        _peerRejected = true;
        final numericCode = int.tryParse(result.code.trim());
        if (allowAuthRetry &&
            !authRetried &&
            refreshAuthToken != null &&
            numericCode == OsmiumErrorCode.accountAuthRequired) {
          waitFailure = const _ConnectRoundOutcome.authRefresh();
          return null;
        }
        final challenge = result.challenge;
        if (allowCaptchaRetry &&
            !captchaRetried &&
            challenge != null &&
            solveCaptcha != null &&
            numericCode == OsmiumErrorCode.captchaRequired) {
          waitFailure = _ConnectRoundOutcome.captcha(challenge);
          return null;
        }
        _pendingCaptcha = challenge;
        final codeUpper = result.code.trim().toUpperCase();
        if (!req.fileTransferOnly &&
            req.sameAccount &&
            !req.controlledByOtherAccount &&
            (codeUpper == 'HOST_BUSY' ||
                codeUpper == 'SESSION_BUSY' ||
                codeUpper == 'BUSY')) {
          signaling.sendForceDisconnect(req.targetDeviceId);
          waitFailure = const _ConnectRoundOutcome.retry(
            '正在从其他设备接管控制权',
            retryDelayMs: 950,
          );
          return null;
        }
        final msg = formatConnectReject(result);
        waitFailure = _isRetryableReject(result)
            ? _ConnectRoundOutcome.retry(
                msg,
                retryDelayMs: _retryDelayForReject(result),
              )
            : _ConnectRoundOutcome.terminal(msg);
        return null;
      }
      if (result is _TimeoutSentinel) {
        waitFailure = const _ConnectRoundOutcome.retry('目标主机响应超时');
        return null;
      }
      return result as T;
    }

    Timer? bridgeRetry;
    Future<(int, String)?>? preTransportFuture;
    Future<(int, String)?>? preAudioTransportFuture;
    Future<NativeSurfaceInfo?>? preSurfaceFuture;
    try {
      final engineFactory = _isolateEngineFactory;
      final preferTailscale = _settings.preferTailscale;
      final resolvedPreStun = _settings.resolvePrimaryStunEndpoint(
        signaling.advertisedStunHost,
        signaling.advertisedStunPort,
      );
      final preStunHost = relayOnly ? null : resolvedPreStun.$1;
      final preStunPort = relayOnly ? 0 : resolvedPreStun.$2;

      preTransportFuture = _engineOpRunner<(int, String)?>(
        _createTransportOp(
          engineFactory,
          preStunHost,
          preStunPort,
          preferTailscale,
        ),
      );
      if (!req.fileTransferOnly) {
        preAudioTransportFuture = _engineOpRunner<(int, String)?>(
          _createTransportOp(
            engineFactory,
            preStunHost,
            preStunPort,
            preferTailscale,
          ),
        );
      }

      final clientEncrypt =
          signaling.encryptionRequired || _settings.enableEncryption;
      var effectiveRelayOnly = relayOnly;

      final reqSent = signaling.sendConnectRequest(
        sessionId: sid,
        targetDeviceId: req.targetDeviceId,
        clientPublicKeyBase64: _keyPair!.publicKeyBase64,
        enableEncryption: clientEncrypt,
        ltoken: ltoken,
        sameAccountConnect: req.sameAccount,
        viewOnly: req.viewOnly,
        relayOnly: effectiveRelayOnly,
        fileTransferOnly: req.fileTransferOnly,
      );
      if (!reqSent) {
        return const _ConnectRoundOutcome.retry('信令连接已断开');
      }
      _connectRequestSent = true;

      final challenge = await awaitOrReject(
        challengeComp.future,
        const Duration(seconds: 20),
        allowCaptchaRetry: true,
        allowAuthRetry: true,
      );
      if (aborted()) return const _ConnectRoundOutcome.terminal('已取消');
      if (waitFailure != null) return waitFailure!;
      if (challenge == null) return const _ConnectRoundOutcome.retry('主机响应超时');
      if (challenge.hostName.isNotEmpty) {
        _hostName = challenge.hostName;
      }

      if (challenge.enableEncryption != clientEncrypt ||
          (challenge.encryptionRequired && !challenge.enableEncryption)) {
        return const _ConnectRoundOutcome.terminal(
          '加密设置不一致：主机和控制器必须同时启用或关闭加密传输',
        );
      }

      // Step 4: Derive ECDH + HKDF-SHA256 AES key & HMAC auth tag
      _setPhase(SessionPhase.authenticating, '正在验证安全密钥');
      final peerPubBytes = base64Decode(challenge.hostPublicKeyBase64);
      final nonceBytes = base64Decode(challenge.hostChallengeNonceBase64);
      final effectiveCode =
          (req.sameAccount &&
              (challenge.sameAccountAuthSecret?.isNotEmpty ?? false))
          ? challenge.sameAccountAuthSecret!
          : DeviceIdentity.normalizeAccessCode(req.accessCode);
      if (effectiveCode.trim().isEmpty) {
        return const _ConnectRoundOutcome.terminal('访问码无效');
      }

      final material = engine.deriveSessionMaterial(
        keyHandle: _keyPair!.handle,
        peerPubSpkiDer: peerPubBytes,
        sessionToken16: sessionToken,
        challengeNonce: nonceBytes,
        accessCode: effectiveCode,
      );
      engine.destroyKeyPair(_keyPair!.handle);
      _keyPair = null;

      if (material == null) {
        return const _ConnectRoundOutcome.terminal('密钥协商失败');
      }

      effectiveRelayOnly = effectiveRelayOnly || challenge.relayOnly;

      // Step 5: Claim speculatively pre-gathered UDP transport & STUN candidates BEFORE connect_auth (1.3.0.0)
      _diagnostics = _diagnostics.copyWith(
        stage: MobileConnectionStage.iceGathering,
      );
      _setPhase(
        SessionPhase.negotiatingTransport,
        effectiveRelayOnly ? '正在验证安全密钥' : '正在探测网络直连',
      );
      final challengeStun = _settings.resolvePrimaryStunEndpoint(
        challenge.stunHost.isNotEmpty
            ? challenge.stunHost
            : signaling.advertisedStunHost,
        challenge.stunPort > 0
            ? challenge.stunPort
            : signaling.advertisedStunPort,
      );
      final stunHost = challengeStun.$1;
      final stunPort = challengeStun.$2;

      var transportRes = await preTransportFuture;
      preTransportFuture = null;

      // Rare fallback: challenge advertised a different STUN endpoint and pre-gather had no srflx.
      if (!effectiveRelayOnly &&
          !aborted() &&
          transportRes != null &&
          !transportRes.$2.contains('"srflx"') &&
          (stunHost.toLowerCase() != preStunHost?.toLowerCase() ||
              stunPort != preStunPort)) {
        engine.destroyTransport(Pointer<Void>.fromAddress(transportRes.$1));
        transportRes = await _engineOpRunner<(int, String)?>(
          _createTransportOp(
            engineFactory,
            stunHost,
            stunPort,
            preferTailscale,
          ),
        );
      }

      if (transportRes == null) {
        return const _ConnectRoundOutcome.retry('网络传输初始化失败');
      }
      final transportPtr = Pointer<Void>.fromAddress(transportRes.$1);
      if (aborted()) {
        engine.destroyTransport(transportPtr);
        return const _ConnectRoundOutcome.terminal('已取消');
      }
      _transportHandle = transportPtr;
      final transportAddr = transportPtr.address;
      var localCandidatesJson = transportRes.$2;
      _diagnostics = _diagnostics.copyWith(
        localCandidatesCount: _countJsonCandidates(localCandidatesJson),
        hasTailscaleCandidate: _hasTailscaleCandidateJson(localCandidatesJson),
      );

      var localAudioCandidatesJson = '[]';
      final audioTransportRes = preAudioTransportFuture != null
          ? await preAudioTransportFuture
          : null;
      preAudioTransportFuture = null;
      if (!req.fileTransferOnly && audioTransportRes != null) {
        final audioPtr = Pointer<Void>.fromAddress(audioTransportRes.$1);
        if (aborted()) {
          engine.destroyTransport(audioPtr);
          return const _ConnectRoundOutcome.terminal('已取消');
        }
        _audioTransportHandle = audioPtr;
        if (audioTransportRes.$2.isNotEmpty) {
          localAudioCandidatesJson = audioTransportRes.$2;
        }
      }

      // Step 6: Send 1.3.0.0 connect_auth with candidates embedded and await bridge_ready
      final authSent = signaling.sendConnectAuth(
        sessionId: sid,
        targetDeviceId: req.targetDeviceId,
        authTagBase64: material.authTagBase64,
        candidatesJson: effectiveRelayOnly ? '[]' : localCandidatesJson,
        audioCandidatesJson: (effectiveRelayOnly || req.fileTransferOnly)
            ? '[]'
            : localAudioCandidatesJson,
        includeAudioCap: !req.fileTransferOnly,
      );
      if (!authSent) {
        return const _ConnectRoundOutcome.retry('信令连接已断开');
      }

      bridgeRetry = Timer.periodic(const Duration(milliseconds: 3500), (_) {
        if (!aborted() && !bridgeComp.isCompleted) {
          signaling.sendBridgeCandidates(
            sessionId: sid,
            candidatesJson: effectiveRelayOnly ? '[]' : localCandidatesJson,
            audioCandidatesJson: (effectiveRelayOnly || req.fileTransferOnly)
                ? '[]'
                : localAudioCandidatesJson,
            transportCaps: req.fileTransferOnly
                ? SignalingClient.localAuxOnlyTransportCaps
                : SignalingClient.localTransportCaps,
          );
        }
      });
      final bridge = await awaitOrReject(
        bridgeComp.future,
        const Duration(seconds: 18),
      );
      bridgeRetry.cancel();
      bridgeRetry = null;
      if (aborted()) return const _ConnectRoundOutcome.terminal('已取消');
      if (waitFailure != null) return waitFailure!;
      if (bridge == null) return const _ConnectRoundOutcome.retry('等待主机候选超时');
      _bridgeReached = true;

      // Launch independent audio channel punching / /relay-audio fallback IN PARALLEL
      // with video punching so audio adds zero latency and never affects video.
      // Skip independent audio setup for file-transfer-only sessions so Host's audio
      // relay does not sit silent and churn recovery routes every few seconds.
      final audioPtr = req.fileTransferOnly ? null : _audioTransportHandle;
      if (audioPtr != null) {
        final audioAesKey = engine.deriveAudioKey(material.aesKey32);
        if (audioAesKey != null) {
          engine.configureTransportCrypto(
            transport: audioPtr,
            aesKey32: audioAesKey,
            enabled: challenge.enableEncryption,
          );
          engine.setTransportKcpEnabled(transport: audioPtr, enabled: false);
          unawaited(
            _setupAudioTransportAsync(
              epoch: epoch,
              sessionId: sid,
              audioTransport: audioPtr,
              audioSessionToken: audioSessionToken,
              bridge: bridge,
              relayOnly: effectiveRelayOnly,
              engineFactory: engineFactory,
            ),
          );
        }
      }

      final peerCandidates = bridge.candidatesJson.trim();
      _diagnostics = _diagnostics.copyWith(
        stage: MobileConnectionStage.iceConnectivity,
        remoteCandidatesCount: _countJsonCandidates(peerCandidates),
        hasTailscaleCandidate:
            _diagnostics.hasTailscaleCandidate ||
            _hasTailscaleCandidateJson(peerCandidates),
      );
      final skipDirectVideo =
          effectiveRelayOnly || peerCandidates.isEmpty || peerCandidates == '[]';
      var p2p = (false, 0, '');
      for (var attempt = 1; !skipDirectVideo && attempt <= 2; attempt++) {
        if (aborted()) return const _ConnectRoundOutcome.terminal('已取消');
        if (relayFallbackComp.isCompleted) {
          break;
        }
        if (attempt == 2) {
          final refreshed = engine.refreshCandidates(transportPtr);
          if (refreshed != null) {
            localCandidatesJson = refreshed;
            _diagnostics = _diagnostics.copyWith(
              localCandidatesCount: _countJsonCandidates(refreshed),
              hasTailscaleCandidate: _hasTailscaleCandidateJson(refreshed),
            );
          }
        }
        final candidateCount = _countJsonCandidates(localCandidatesJson);
        _setPhase(
          SessionPhase.negotiatingTransport,
          round > 1
              ? '第$round轮：正在建立直连（$attempt/2，候选$candidateCount个）'
              : '正在建立网络直连（$attempt/2，候选$candidateCount个）',
        );
        signaling.sendBridgeCandidates(
          sessionId: sid,
          candidatesJson: localCandidatesJson,
          audioCandidatesJson: req.fileTransferOnly
              ? '[]'
              : localAudioCandidatesJson,
          transportCaps: req.fileTransferOnly
              ? SignalingClient.localAuxOnlyTransportCaps
              : SignalingClient.localTransportCaps,
        );
        final hasTailscaleCand =
            _hasTailscaleCandidateJson(localCandidatesJson) ||
            _hasTailscaleCandidateJson(peerCandidates);
        final punchTimeoutMs = hasTailscaleCand
            ? (attempt == 1 ? 3200 : 2600)
            : 1400;
        p2p = await _runTransportOp(
          transportAddr,
          _connectPeerOp(
            engineFactory,
            transportAddr,
            sessionToken,
            peerCandidates,
            punchTimeoutMs,
          ),
        );
        if (aborted()) return const _ConnectRoundOutcome.terminal('已取消');
        if (p2p.$1 || relayFallbackComp.isCompleted) {
          break;
        }
        if (attempt < 2) {
          await Future<void>.delayed(const Duration(milliseconds: 150));
        }
      }

      if (aborted()) return const _ConnectRoundOutcome.terminal('已取消');

      Future<bool> switchToRelay() async {
        _setPhase(
          SessionPhase.connectingRelay,
          skipDirectVideo ? '正在连接云端中继' : '正在切换云端高速中继',
        );
        RelayFallbackEvent? allocation;
        var relayToken = bridge.relayToken;
        if (!skipDirectVideo || relayToken.trim().isEmpty) {
          signaling.sendRelayFallback(sessionId: sid);
        }
        var relayPath = bridge.relayPath;
        if (relayToken.trim().isEmpty) {
          try {
            final rf = await signaling.waitForRelayAllocation(
              relayFallbackComp.future,
              sessionId: sid,
              channel: 'video',
              cancelled: aborted,
              showQueue: (queue) {
                if (!aborted()) {
                  _setPhase(
                    SessionPhase.connectingRelay,
                    '中继满载，排队第 ${queue.position} 位，共 ${queue.total} 人',
                  );
                }
              },
            );
            allocation = rf;
            if (rf.relayToken.trim().isNotEmpty) relayToken = rf.relayToken;
            if (rf.relayPath.trim().isNotEmpty) relayPath = rf.relayPath;
          } catch (_) {}
        }
        if (aborted() || relayToken.trim().isEmpty) return false;

        _setPhase(SessionPhase.connectingRelay, '正在连接云端中继');
        final route = allocation;
        final bool relayOk;
        if (route != null && route.routeId.isNotEmpty) {
          _videoCommunityRelay?.close();
          final connection = _videoCommunityRelay = CommunityRelayConnection(
            signaling,
            (offer, cancelled, lost) => _connectCloudRelay(
              sessionId: sid,
              relayPath: offer.relayPath,
              relayToken: offer.relayToken,
              sessionToken: sessionToken,
              aborted: () => aborted() || cancelled(),
              connectionLost: lost,
              allocation: offer,
            ),
            () {
              _relayPumpTimer?.cancel();
              _relaySilenceTimer?.cancel();
              _videoRelayLocation = '';
              final ws = _relayWs;
              if (ws != null) {
                unawaited(ws.close().catchError((_) {}));
              }
            },
            onExhausted: () {
              final tx = _transportHandle;
              if (tx != null && !_nativeOpsInFlight.contains(tx.address)) {
                engine.closeTransport(tx);
              }
            },
          );
          relayOk = await connection.start(route);
        } else {
          relayOk = await _connectCloudRelay(
            sessionId: sid,
            relayPath: relayPath,
            relayToken: relayToken,
            sessionToken: sessionToken,
            aborted: aborted,
          );
        }
        if (aborted() || !relayOk) return false;
        _relayAttempts++;
        return true;
      }

      var usedRelay = false;
      if (!p2p.$1) {
        if (isDirectSignaling || !await switchToRelay()) {
          return _ConnectRoundOutcome.retry(
            isDirectSignaling
                ? '无中心直连 UDP 握手失败'
                : (skipDirectVideo ? '云端中继连接失败' : '直连与云端中继均失败'),
          );
        }
        usedRelay = true;
        _diagnostics = _diagnostics.copyWith(
          stage: MobileConnectionStage.cloudRelay,
          selectedRoute: _videoRelayLocation.isNotEmpty
              ? 'Relay ($_videoRelayLocation)'
              : 'Relay',
          selectedEndpoint: _videoRelayLocation.isNotEmpty
              ? _videoRelayLocation
              : signaling.serverUrl,
        );
        onVerifiedRoute?.call(req.targetDeviceId, 'Relay');
      } else {
        signaling.recordDirectPeerEndpoint(req.targetDeviceId, p2p.$3);
        final routeLabel = _routeName(p2p.$2);
        _diagnostics = _diagnostics.copyWith(
          stage: MobileConnectionStage.candidateSelected,
          selectedRoute: routeLabel,
          selectedEndpoint: p2p.$3,
        );
        if (routeLabel.isNotEmpty) {
          onVerifiedRoute?.call(req.targetDeviceId, routeLabel);
        }
      }

      _setPhase(
        SessionPhase.startingStream,
        req.fileTransferOnly ? '正在建立多线程文件通道' : '正在启动硬件低延迟解码',
      );
      // Pre-create Android SurfaceProducer in parallel with tunnel authentication
      // so zero MethodChannel latency sits between auth completion and first video frame.
      if (!req.fileTransferOnly) {
        final preDims = (!_viewOnly && _settings.enableVirtualDisplay)
            ? _resolveDesiredVirtualDisplayParams()
            : null;
        preSurfaceFuture = platformBridge.createSurface(
          width: preDims?.width ?? _settings.desiredWidth,
          height: preDims?.height ?? _settings.desiredHeight,
        );
      }

      engine.configureTransportCrypto(
        transport: _transportHandle!,
        aesKey32: material.aesKey32,
        enabled: challenge.enableEncryption,
      );
      engine.setTransportKcpEnabled(
        transport: _transportHandle!,
        enabled: bridge.kcpEnabled && !usedRelay,
      );

      OsmiumSettings authSettingsFor(bool relay) {
        if (req.fileTransferOnly) {
          return _settings.copyWith(
            enableAudio: false,
            desiredWidth: 320,
            desiredHeight: 180,
            desiredFps: 2,
            autoBitrate: false,
            desiredBitrateKbps: 64,
          );
        }
        final limit = signaling.relayBitrateLimitKbps(sid);
        return relay && _settings.streamBitrateKbps > limit
            ? _settings.copyWith(autoBitrate: false, desiredBitrateKbps: limit)
            : _settings;
      }

      Future<(int, String)> authenticate({required bool relay}) {
        final isTailscaleRoute = !relay && p2p.$2 == 5;
        final timeoutMs = relay
            ? 10000
            : (isTailscaleRoute
                ? (relayFallbackComp.isCompleted ? 5000 : 8500)
                : (relayFallbackComp.isCompleted ? 3000 : 6500));
        return _runTransportOp(
          transportAddr,
          _authenticateOp(
            engineFactory,
            transportAddr,
            material.authTag32,
            authSettingsFor(relay),
            timeoutMs,
          ),
        );
      }

      var authOutcome = await authenticate(relay: usedRelay);
      if (aborted()) return const _ConnectRoundOutcome.terminal('已取消');

      if (authOutcome.$1 == 0 && !usedRelay && _relayAttempts == 0) {
        if (await switchToRelay()) {
          usedRelay = true;
          _diagnostics = _diagnostics.copyWith(
            stage: MobileConnectionStage.cloudRelay,
            selectedRoute: 'Relay',
            selectedEndpoint: signaling.serverUrl,
          );
          onVerifiedRoute?.call(req.targetDeviceId, 'Relay');
          if (!aborted()) authOutcome = await authenticate(relay: true);
        }
      }
      if (aborted()) return const _ConnectRoundOutcome.terminal('已取消');
      _reliableAuxTransport = usedRelay || bridge.kcpEnabled;

      if (authOutcome.$1 < 0) {
        return _ConnectRoundOutcome.terminal(
          authOutcome.$2.isNotEmpty ? authOutcome.$2 : '访问码校验失败',
        );
      }
      if (authOutcome.$1 == 0) {
        return _ConnectRoundOutcome.retry(
          authOutcome.$2.isNotEmpty ? authOutcome.$2 : '流媒体通道鉴权超时',
        );
      }
      _diagnostics = _diagnostics.copyWith(
        stage: MobileConnectionStage.authenticated,
      );

      // Step 12: Claim pre-created Android SurfaceProducer (for video sessions) & start native session
      if (req.fileTransferOnly) {
        _textureId = null;
        _surfaceHandleId = 0;
        _surfaceHandlesCropAndRotation = true;
      } else {
        final surface = await preSurfaceFuture;
        preSurfaceFuture = null;
        if (surface == null || surface.textureId < 0 || aborted()) {
          if (surface != null) {
            unawaited(platformBridge.destroySurface());
          }
          return const _ConnectRoundOutcome.retry('视频渲染画布初始化失败');
        }
        _textureId = surface.textureId;
        _surfaceHandleId = surface.surfaceHandleId;
        _surfaceHandlesCropAndRotation = surface.handlesCropAndRotation;
      }

      _sessionHandle = engine.startSession(
        transport: _transportHandle!,
        surfaceHandleId: _surfaceHandleId,
        settings: req.fileTransferOnly ? authSettingsFor(usedRelay) : _settings,
      );
      if (_sessionHandle == null) {
        return const _ConnectRoundOutcome.retry('会话启动失败');
      }
      if (aborted()) return const _ConnectRoundOutcome.terminal('已取消');

      if (!req.fileTransferOnly) {
        if (_audioTransportConnected &&
            !_audioTransportAttached &&
            _audioTransportHandle != null) {
          _audioTransportAttached = true;
          engine.attachAudioTransport(
            session: _sessionHandle,
            audioTransport: _audioTransportHandle,
          );
        }

        // Dispatch Super Virtual Display IMMEDIATELY right after startSession (before
        // setVirtualAudio and without waiting for a throwaway physical-screen first frame),
        // cutting 500-1500ms of latency and superseding any Host-side default 1920x1080 init.
        _maybeAutoEnableVirtualDisplay();

        if (_audioMuted) {
          engine.setAudioMute(_sessionHandle, true);
        }
        if (_virtualSpeaker || _micEnabled) {
          var micReady = false;
          if (_micEnabled) {
            final granted = PlatformInfo.supportsPermissionHandler
                ? await Permission.microphone.isGranted
                : true;
            if (aborted() || _sessionHandle == null) {
              return const _ConnectRoundOutcome.terminal('已取消');
            }
            if (granted) {
              micReady =
                  _localImeMicPaused ||
                  engine.setMicCaptureEnabled(_sessionHandle, true);
            }
            if (!micReady) {
              _micEnabled = false;
            }
          }
          _lastVirtualAudioToggleMs = DateTime.now().millisecondsSinceEpoch;
          engine.setVirtualAudio(
            _sessionHandle,
            virtualSpeaker: _virtualSpeaker,
            virtualMic: _micEnabled,
          );
        }
        if (_settings.pointerCaptureEnabled && !req.fileTransferOnly) {
          unawaited(
            platformBridge.setPointerCapture(true).then((ok) {
              if (!_disposed && _phase == SessionPhase.streaming) {
                _pointerCaptureActive = ok;
                _lastHostMouseModeSent = null;
                _syncHostMouseMode();
                notifyListeners();
              }
            }),
          );
        }
      }

      // Step 13: Wire Aux / events / stats / native inputs.
      _setupRuntimePipelines();

      final fullSpeed = switch (_settings.fileTransferBandwidthProfileMode) {
        1 => true,
        2 => false,
        _ => req.fileTransferOnly,
      };
      if (req.fileTransferOnly) {
        _auxChannel?.sendBandwidthProfile(standaloneFullSpeed: fullSpeed);
        _confirmSessionAfterFirstFrame();
        _diagnostics = _diagnostics.copyWith(
          stage: MobileConnectionStage.connected,
        );
      } else {
        _auxChannel?.sendBandwidthProfile(standaloneFullSpeed: fullSpeed);
        unawaited(platformBridge.setOrientationLock(_orientationMode));
      }
      _setPhase(SessionPhase.streaming, '已连接');
      return const _ConnectRoundOutcome.success();
    } catch (e) {
      if (aborted()) return const _ConnectRoundOutcome.terminal('已取消');
      return _ConnectRoundOutcome.retry('连接异常: $e');
    } finally {
      bridgeRetry?.cancel();
      if (preTransportFuture != null) {
        final orphanTransport = preTransportFuture;
        unawaited(
          orphanTransport
              .then((res) {
                if (res != null) {
                  engine.destroyTransport(Pointer<Void>.fromAddress(res.$1));
                }
              })
              .catchError((_) {}),
        );
      }
      if (preAudioTransportFuture != null) {
        final orphanAudioTransport = preAudioTransportFuture;
        unawaited(
          orphanAudioTransport
              .then((res) {
                if (res != null) {
                  engine.destroyTransport(Pointer<Void>.fromAddress(res.$1));
                }
              })
              .catchError((_) {}),
        );
      }
      if (preSurfaceFuture != null) {
        final orphanSurface = preSurfaceFuture;
        unawaited(
          orphanSurface
              .then((surf) {
                if (surf != null && _textureId == null) {
                  unawaited(platformBridge.destroySurface());
                }
              })
              .catchError((_) {}),
        );
      }
      for (final s in subs) {
        await s.cancel();
      }
    }
  }

  Uri _buildRelayUri({
    required String relayPath,
    required String sessionId,
    required String relayToken,
    String? routeId,
  }) {
    final trimmed = relayPath.trim();
    final query = {
      'sessionId': sessionId,
      'role': 'client',
      if (routeId == null) 'token': relayToken else 'routeId': routeId,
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

  Future<WebSocket> _openRelayWebSocket(
    Uri relayUri, {
    Map<String, dynamic>? headers,
  }) async {
    final envProxy = HttpClient.findProxyFromEnvironment(relayUri);
    final hasProxy =
        envProxy.trim().isNotEmpty && envProxy.trim().toUpperCase() != 'DIRECT';
    final primaryBypass = OsmiumHttpOverrides.bypassLocalProxy;
    final modes = <bool>[primaryBypass];
    if (hasProxy) {
      modes.add(!primaryBypass);
    }

    Object? lastError;
    for (final bypass in modes) {
      final httpClient = HttpClient()
        ..connectionTimeout = const Duration(seconds: 7)
        ..findProxy = (uri) =>
            bypass ? 'DIRECT' : HttpClient.findProxyFromEnvironment(uri);
      try {
        return await openRelaySocket(
          WebSocket.connect(
            relayUri.toString(),
            headers: headers,
            customClient: httpClient,
          ),
        );
      } catch (e) {
        lastError = e;
        try {
          httpClient.close(force: true);
        } catch (_) {}
      }
    }
    throw lastError ?? StateError('Relay WebSocket connect failed');
  }

  Future<bool> _connectCloudRelay({
    required String sessionId,
    required String relayPath,
    required String relayToken,
    required Uint8List sessionToken,
    required bool Function() aborted,
    void Function()? connectionLost,
    RelayFallbackEvent? allocation,
  }) async {
    WebSocket? opened;
    try {
      final relayUri = _buildRelayUri(
        relayPath: relayPath,
        sessionId: sessionId,
        relayToken: relayToken,
        routeId: allocation?.routeId,
      );

      final ws = await _openRelayWebSocket(
        relayUri,
        headers: relayAdmissionHeaders(allocation, relayToken),
      );
      if (aborted() || _transportHandle == null) {
        await ws.close();
        return false;
      }
      opened = ws;
      final transport = _transportHandle!;
      final transportAddr = transport.address;
      _relayWs = ws;

      final inbound = await authenticateRelayNode(signaling, ws, allocation);
      if (aborted() || !identical(_relayWs, ws)) {
        await ws.close();
        return false;
      }

      bool bindNative() {
        if (!_relayBound.contains(transportAddr) &&
            !engine.enableRelay(
              transport: transport,
              sessionToken16: sessionToken,
              label: 'wss-relay',
            )) {
          return false;
        }
        _relayBound.add(transportAddr);
        return true;
      }

      if (allocation == null && !bindNative()) {
        if (identical(_relayWs, ws)) _relayWs = null;
        await ws.close();
        return false;
      }

      final peerReady = Completer<bool>();
      var mediaAllowed = allocation == null;
      var flowControl = false;
      var receivedBytes = 0;
      var lastAckBytes = 0;
      var lastAckMs = 0;
      final ackClock = Stopwatch()..start();
      var lastRxMs = ackClock.elapsedMilliseconds;

      void ended() {
        if (!peerReady.isCompleted) {
          peerReady.complete(false);
        } else {
          if (allocation == null &&
              !aborted() &&
              _transportHandle?.address == transportAddr &&
              !_nativeOpsInFlight.contains(transportAddr)) {
            engine.closeTransport(transport);
          }
          connectionLost?.call();
        }
      }

      void flushRelayAck() {
        _relayAckFlushTimer?.cancel();
        _relayAckFlushTimer = null;
        if (!flowControl ||
            aborted() ||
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

      inbound.listen(
        (dynamic data) {
          if (aborted() || !identical(_relayWs, ws)) return;
          lastRxMs = ackClock.elapsedMilliseconds;
          if (data is String) {
            try {
              final map = jsonDecode(data) as Map<String, dynamic>;
              if (map['type'] == 'relay_peer_ready' &&
                  (allocation == null || map['routeId'] == allocation.routeId)) {
                mediaAllowed = true;
                flowControl = map['flowControl'] == true;
                if (!peerReady.isCompleted) peerReady.complete(bindNative());
              }
            } catch (_) {}
          } else if (mediaAllowed && data is List<int>) {
            if (!peerReady.isCompleted && data.length >= 10) {
              peerReady.complete(bindNative());
            }
            if (_relayBound.contains(transportAddr) &&
                !aborted() &&
                _transportHandle?.address == transportAddr) {
              final bytes = data is Uint8List ? data : Uint8List.fromList(data);
              engine.pushRelayBatch(transport, bytes);
              receivedBytes += bytes.length;
              final now = ackClock.elapsedMilliseconds;
              if (flowControl && ws.readyState == WebSocket.open) {
                if (lastAckBytes == 0 ||
                    now - lastAckMs >= 50 ||
                    receivedBytes - lastAckBytes >= 24 * 1024) {
                  flushRelayAck();
                } else {
                  _relayAckFlushTimer ??= Timer(
                    const Duration(milliseconds: 25),
                    flushRelayAck,
                  );
                }
              }
            }
          }
        },
        onError: (_) => ended(),
        onDone: ended,
        cancelOnError: true,
      );

      // Start relay outgoing pump immediately so authenticateClient packets flow
      _relayPumpTimer?.cancel();
      _relayPumpTimer = Timer.periodic(const Duration(milliseconds: 2), (_) {
        if (!mediaAllowed || aborted() || !identical(_relayWs, ws)) return;
        _flushRelayOutgoing(ws, transport, onSendError: ended);
      });

      final ready = await peerReady.future.timeout(
        const Duration(seconds: 12),
        onTimeout: () => false,
      );
      if (!ready || aborted() || !identical(_relayWs, ws)) {
        if (identical(_relayWs, ws)) {
          _relayPumpTimer?.cancel();
          _relayPumpTimer = null;
          _relaySilenceTimer?.cancel();
          _relaySilenceTimer = null;
          _relayWs = null;
        }
        await ws.close();
        return false;
      }
      _videoRelayLocation = allocation?.node?.location ?? '';
      if (allocation != null) {
        _relaySilenceTimer?.cancel();
        _relaySilenceTimer = Timer.periodic(
          const Duration(milliseconds: 500),
          (timer) {
            if (aborted() || !identical(_relayWs, ws)) {
              timer.cancel();
              return;
            }
            if (mediaAllowed &&
                ackClock.elapsedMilliseconds - lastRxMs >= 10000) {
              timer.cancel();
              unawaited(ws.close().catchError((_) {}));
              ended();
            }
          },
        );
      }
      return true;
    } catch (_) {
      if (opened != null && identical(_relayWs, opened)) {
        _relayPumpTimer?.cancel();
        _relaySilenceTimer?.cancel();
        _relayWs = null;
        unawaited(opened.close().catchError((_) {}));
      }
      return false;
    }
  }

  void _flushRelayOutgoing(
    WebSocket ws,
    Pointer<Void> transport, {
    void Function()? onSendError,
  }) {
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
      } catch (_) {
        onSendError?.call();
      }
    }
  }

  Future<void> _setupAudioTransportAsync({
    required int epoch,
    required String sessionId,
    required Pointer<Void> audioTransport,
    required Uint8List audioSessionToken,
    required BridgeReadyEvent bridge,
    required bool relayOnly,
    required OsmiumEngine Function() engineFactory,
  }) async {
    bool aborted() => _isStale(epoch);
    final audioAddr = audioTransport.address;
    final audioFallbackComp = Completer<RelayFallbackEvent>();
    final fbSub = signaling.relayFallbackStream.listen((e) {
      if (e.sessionId == sessionId &&
          e.channel == 'audio' &&
          !audioFallbackComp.isCompleted) {
        audioFallbackComp.complete(e);
      }
    });

    try {
      var audioConnected = false;
      final audioCandidates = bridge.audioCandidatesJson.trim();
      final skipDirectAudio =
          relayOnly || audioCandidates.isEmpty || audioCandidates == '[]';
      if (!skipDirectAudio) {
        final hasAudioTs = _hasTailscaleCandidateJson(audioCandidates);
        for (var attempt = 1; attempt <= 2; attempt++) {
          if (aborted() || audioFallbackComp.isCompleted) {
            break;
          }
          final audioPunchTimeoutMs = hasAudioTs
              ? (attempt == 1 ? 3200 : 2600)
              : 1400;
          final res = await _runTransportOp(
            audioAddr,
            _connectPeerOp(
              engineFactory,
              audioAddr,
              audioSessionToken,
              audioCandidates,
              audioPunchTimeoutMs,
            ),
          );
          if (aborted()) return;
          if (res.$1) {
            audioConnected = true;
            break;
          }
          if (audioFallbackComp.isCompleted) {
            break;
          }
          if (attempt < 2) {
            await Future<void>.delayed(const Duration(milliseconds: 200));
          }
        }
      }

      if (!audioConnected && !aborted()) {
        RelayFallbackEvent? allocation;
        var arToken = bridge.audioRelayToken;
        if (!skipDirectAudio || arToken.trim().isEmpty) {
          signaling.sendRelayFallback(sessionId: sessionId, channel: 'audio');
        }
        var arPath = bridge.audioRelayPath.isNotEmpty
            ? bridge.audioRelayPath
            : '/relay-audio';
        if (arToken.trim().isEmpty) {
          try {
            final rf = await signaling.waitForRelayAllocation(
              audioFallbackComp.future,
              sessionId: sessionId,
              channel: 'audio',
              cancelled: aborted,
            );
            allocation = rf;
            if (rf.audioRelayToken.trim().isNotEmpty) {
              arToken = rf.audioRelayToken;
            }
            if (rf.audioRelayPath.trim().isNotEmpty) {
              arPath = rf.audioRelayPath;
            }
          } catch (_) {}
        }

        if (!aborted() && arToken.trim().isNotEmpty) {
          final route = allocation;
          if (route != null && route.routeId.isNotEmpty) {
            _audioCommunityRelay?.close();
            final connection = _audioCommunityRelay = CommunityRelayConnection(
              signaling,
              (offer, cancelled, lost) => _connectAudioCloudRelay(
                sessionId: sessionId,
                relayPath: offer.audioRelayPath,
                relayToken: offer.audioRelayToken,
                audioSessionToken: audioSessionToken,
                audioTransport: audioTransport,
                aborted: () => aborted() || cancelled(),
                connectionLost: lost,
                allocation: offer,
              ),
              () {
                _audioRelayPumpTimer?.cancel();
                final ws = _audioRelayWs;
                if (ws != null) {
                  unawaited(ws.close().catchError((_) {}));
                }
              },
              onExhausted: () {
                if (_audioTransportHandle?.address == audioAddr &&
                    !_nativeOpsInFlight.contains(audioAddr)) {
                  engine.closeTransport(audioTransport);
                }
              },
            );
            audioConnected = await connection.start(route);
          } else {
            audioConnected = await _connectAudioCloudRelay(
              sessionId: sessionId,
              relayPath: arPath,
              relayToken: arToken,
              audioSessionToken: audioSessionToken,
              audioTransport: audioTransport,
              aborted: aborted,
            );
          }
        }
      }

      if (audioConnected &&
          !aborted() &&
          _audioTransportHandle?.address == audioAddr) {
        _audioTransportConnected = true;
        final sess = _sessionHandle;
        if (sess != null && !_audioTransportAttached) {
          _audioTransportAttached = true;
          engine.attachAudioTransport(
            session: sess,
            audioTransport: audioTransport,
          );
        }
      }
    } catch (_) {
      // Independent audio failure NEVER terminates video session!
    } finally {
      await fbSub.cancel();
    }
  }

  Future<bool> _connectAudioCloudRelay({
    required String sessionId,
    required String relayPath,
    required String relayToken,
    required Uint8List audioSessionToken,
    required Pointer<Void> audioTransport,
    required bool Function() aborted,
    void Function()? connectionLost,
    RelayFallbackEvent? allocation,
  }) async {
    WebSocket? opened;
    try {
      final relayUri = _buildRelayUri(
        relayPath: relayPath.isNotEmpty ? relayPath : '/relay-audio',
        sessionId: sessionId,
        relayToken: relayToken,
        routeId: allocation?.routeId,
      );

      final ws = await _openRelayWebSocket(
        relayUri,
        headers: relayAdmissionHeaders(allocation, relayToken),
      );
      final audioAddr = audioTransport.address;
      if (aborted() || _audioTransportHandle?.address != audioAddr) {
        await ws.close();
        return false;
      }
      opened = ws;
      _audioRelayWs = ws;

      final inbound = await authenticateRelayNode(signaling, ws, allocation);
      if (aborted() || !identical(_audioRelayWs, ws)) {
        await ws.close();
        return false;
      }

      bool bindNative() {
        if (!_relayBound.contains(audioAddr) &&
            !engine.enableRelay(
              transport: audioTransport,
              sessionToken16: audioSessionToken,
              label: 'wss-audio-relay',
            )) {
          return false;
        }
        _relayBound.add(audioAddr);
        return true;
      }

      if (allocation == null && !bindNative()) {
        if (identical(_audioRelayWs, ws)) _audioRelayWs = null;
        await ws.close();
        return false;
      }

      final peerReady = Completer<bool>();
      var mediaAllowed = allocation == null;
      void ended() {
        if (!peerReady.isCompleted) {
          peerReady.complete(false);
        } else {
          if (allocation == null &&
              !aborted() &&
              _audioTransportHandle?.address == audioAddr &&
              !_nativeOpsInFlight.contains(audioAddr)) {
            engine.closeTransport(audioTransport);
          }
          connectionLost?.call();
        }
      }

      inbound.listen(
        (dynamic data) {
          if (aborted() || !identical(_audioRelayWs, ws)) return;
          if (data is String) {
            try {
              final map = jsonDecode(data) as Map<String, dynamic>;
              if (map['type'] == 'relay_peer_ready' &&
                  (allocation == null || map['routeId'] == allocation.routeId)) {
                mediaAllowed = true;
                if (!peerReady.isCompleted) peerReady.complete(bindNative());
              }
            } catch (_) {}
          } else if (mediaAllowed && data is List<int>) {
            if (!peerReady.isCompleted && data.length >= 10) {
              peerReady.complete(bindNative());
            }
            if (_relayBound.contains(audioAddr) &&
                !aborted() &&
                _audioTransportHandle?.address == audioAddr) {
              final bytes = data is Uint8List ? data : Uint8List.fromList(data);
              engine.pushRelayBatch(audioTransport, bytes);
            }
          }
        },
        onError: (_) => ended(),
        onDone: ended,
        cancelOnError: true,
      );

      _audioRelayPumpTimer?.cancel();
      _audioRelayPumpTimer = Timer.periodic(const Duration(milliseconds: 5), (
        _,
      ) {
        if (!mediaAllowed || aborted() || !identical(_audioRelayWs, ws)) return;
        _flushRelayOutgoing(ws, audioTransport, onSendError: ended);
      });

      final ready = await peerReady.future.timeout(
        const Duration(seconds: 12),
        onTimeout: () => false,
      );
      if (!ready || aborted() || !identical(_audioRelayWs, ws)) {
        if (identical(_audioRelayWs, ws)) {
          _audioRelayPumpTimer?.cancel();
          _audioRelayPumpTimer = null;
          _audioRelayWs = null;
        }
        await ws.close();
        return false;
      }
      return true;
    } catch (_) {
      if (opened != null && identical(_audioRelayWs, opened)) {
        _audioRelayPumpTimer?.cancel();
        _audioRelayWs = null;
        unawaited(opened.close().catchError((_) {}));
      }
      return false;
    }
  }

  void _setupRuntimePipelines() {
    _auxChannel?.dispose();
    _auxChannel = AuxTransferChannel(
      sendRaw: (bytes) => engine.sendAuxData(_sessionHandle, bytes),
      reliableUnderlyingTransport: _reliableAuxTransport,
    );
    _auxChannel!.configureTransferTuning(
      bufferSizeKb: _settings.fileTransferBufferSizeKb,
      windowScaleMode: _settings.fileTransferWindowScale,
      multiThreadMinMb: _settings.fileTransferMultiThreadMinMb,
    );
    final isFileOnly = _request?.fileTransferOnly == true;
    _auxChannel!.sendFeatureConfig(
      sharedClipboard: isFileOnly ? false : _settings.sharedClipboardEnabled,
      fileTransfer: isFileOnly ? true : _settings.fileTransferEnabled,
      maxFileMb: isFileOnly ? 0 : _settings.fileTransferMaxSizeMb,
    );

    if (!isFileOnly) {
      _auxClipSub = _auxChannel!.clipboardTextStream.listen((text) async {
        if (_settings.sharedClipboardEnabled && text.isNotEmpty) {
          _lastSyncedTextSig = text;
          await platformBridge.markSelfClipboardWrite();
          await Clipboard.setData(ClipboardData(text: text));
          if (!_disposed) {
            _emitToast('已同步远端剪贴板');
          }
        }
      });

      _auxClipImgSub = _auxChannel!.clipboardImageStream.listen((imgBytes) async {
        if (_settings.sharedClipboardEnabled && imgBytes.isNotEmpty) {
          _lastSyncedImageSig = _computeBytesSignature(imgBytes);
          final ok = await platformBridge.writeClipboardImage(imgBytes);
          if (ok && !_disposed) {
            _emitToast('已同步远端图片到${PlatformInfo.deviceShortNoun}剪贴板');
          }
        }
      });
    }

    _clipboardEventsSub?.cancel();
    if (!isFileOnly) {
      _clipboardEventsSub = platformBridge.clipboardEvents.listen((_) {
        if (_settings.sharedClipboardEnabled) {
          unawaited(syncLocalClipboardIfChanged());
        }
      });
      if (_settings.sharedClipboardEnabled) {
        Future.delayed(const Duration(milliseconds: 450), () {
          if (!_disposed &&
              _phase == SessionPhase.streaming &&
              _settings.sharedClipboardEnabled) {
            unawaited(syncLocalClipboardIfChanged());
          }
        });
      }
    }

    _auxFilesSub = _auxChannel!.filesReceivedStream.listen((paths) {
      _emitToast('已接收${paths.length}个文件');
    });

    _auxWallpaperSub = _auxChannel!.desktopWallpaperStream.listen((bytes) {
      final targetId = _request?.targetDeviceId;
      if (targetId != null && targetId.isNotEmpty && bytes.isNotEmpty) {
        onDesktopWallpaperReceived?.call(targetId, bytes);
      }
    });

    _auxProgressSub = _auxChannel!.progressStream.listen((p) {
      _lastTransferProgress = p;
      notifyListeners();
    });

    _auxDirectSub = _auxChannel!.directTransfersStream.listen((list) {
      _directTransfers = list;
      notifyListeners();
    });

    _auxHostContextSub = _auxChannel!.hostContextStream.listen((map) {
      if (_request?.fileTransferOnly == true) return;
      final next = HostAppContext.fromJson(map);
      if (next != _appContext) {
        _appContext = next;
        notifyListeners();
      }
    });

    _nativeInputSub?.cancel();
    if (!isFileOnly) {
      _nativeInputSub = platformBridge.events.listen(_handleNativeInput);
    }

    _networkEventsSub?.cancel();
    _networkEventsSub = platformBridge.networkEvents.listen((_) {
      _onNetworkChangedDuringSession();
    });

    _sessionEndSub?.cancel();
    _sessionEndSub = signaling.sessionEndedStream.listen((evt) {
      if (evt.$1 == _sessionId && _phase == SessionPhase.streaming) {
        // Only the host's signaling socket dropped: BOTH direct UDP and Cloud Relay
        // media sockets keep streaming independently, and explicit Disconnect packets
        // or native keepalive watchdogs end the session if the host is truly gone.
        if (evt.$2 == SignalingClient.peerOfflineReason) {
          return;
        }
        _handleRemoteEnded(evt.$2);
      }
    });

    _sessionEstablishedSub?.cancel();
    _sessionEstablishedSub = signaling.sessionEstablishedStream.listen((sid) {
      if (sid == _sessionId) {
        _sessionEstablished = true;
        notifyListeners();
      }
    });

    // Poll native events frequently (4ms, up to 512 events/tick) so high-throughput
    // file transfers never hit FFI polling ceilings or overflow native eventQueue.
    _eventPollTimer?.cancel();
    _eventPollTimer = Timer.periodic(const Duration(milliseconds: 4), (_) {
      final sess = _sessionHandle;
      if (sess == null) return;
      final maxBatch = (_request?.fileTransferOnly == true ||
              _auxChannel?.hasActiveTransfers == true)
          ? 512
          : 128;
      for (var i = 0; i < maxBatch; i++) {
        final ev = engine.pollEvent(sess);
        if (ev == null) break;
        switch (ev.type) {
          case 1: // FirstFrameRendered
            if (!_hasReceivedFirstFrame) {
              _hasReceivedFirstFrame = true;
              _autoReconnectAttempts = 0;
              _diagnostics = _diagnostics.copyWith(
                stage: MobileConnectionStage.connected,
              );
              _confirmSessionAfterFirstFrame();
              if (_request?.fileTransferOnly != true) {
                _requestTextFocus();
                _syncHostTabletKeyboard();
                _syncHostMouseMode();
                _maybeAutoEnableVirtualDisplay();
              }
              notifyListeners();
            }
            break;
          case 2: // HostStatusJson
            if (_request?.fileTransferOnly == true) {
              break;
            }
            try {
              final map =
                  jsonDecode(utf8.decode(ev.payload)) as Map<String, dynamic>;
              final next = HostSessionStatusDto.fromJson(map);
              final prevAction = _hostStatus.lastAction;
              final prevActionSeq = _hostStatus.lastActionSeq;
              final prevSmartLocked = _hostStatus.smartFullscreenEngaged;
              _completeVirtualDisplayRequest(next);
              final sizeChanged =
                  next.streamWidth != _hostStatus.streamWidth ||
                  next.streamHeight != _hostStatus.streamHeight;
              _hostStatus = next;
              if (!prevSmartLocked &&
                  next.smartFullscreenEngaged &&
                  _settings.autoGameRelativeMouse &&
                  _settings.controlMode != ControlMode.gameRelative &&
                  !_viewOnly) {
                _emitToast('检测到 3D 游戏锁视角，已自动切至 360° 相对视角');
              }
              final nowMs = DateTime.now().millisecondsSinceEpoch;
              if (nowMs - _lastVirtualAudioToggleMs >= 10000) {
                _virtualSpeaker = next.virtualSpeakerActive;
              }
              if (!next.virtualDisplayActive && next.hasVirtualDisplayDriver) {
                _maybeAutoEnableVirtualDisplay();
              } else if (next.virtualDisplayActive &&
                  !_virtualDisplayMatchedHost &&
                  !_viewOnly &&
                  _settings.virtualDisplayMatchDeviceScreen) {
                _virtualDisplayMatchedHost = true;
                final desired = _resolveDesiredVirtualDisplayParams();
                final needsMatch =
                    (next.nativeWidth - desired.width).abs() > 4 ||
                    (next.nativeHeight - desired.height).abs() > 4 ||
                    next.virtualDisplayDpiPercent != desired.dpi ||
                    next.virtualDisplayOrientation != desired.orientation ||
                    next.virtualDisplayProjectionMode !=
                        _settings.virtualDisplayProjectionMode;
                if (needsMatch) {
                  configureVirtualDisplay(
                    enabled: true,
                    projectionMode: _settings.virtualDisplayProjectionMode,
                    silentToast: true,
                  );
                }
              }
              final actionChanged =
                  next.lastAction != prevAction ||
                  next.lastActionSeq != prevActionSeq;
              if (actionChanged &&
                  next.lastAction == 'AUDIO_DRIVER_UNAVAILABLE' &&
                  _micEnabled &&
                  !next.virtualMicActive) {
                _micEnabled = false;
                engine.setMicCaptureEnabled(_sessionHandle, false);
              }
              if (next.lastAction.isNotEmpty &&
                  (next.lastAction != prevAction ||
                      next.lastActionSeq != prevActionSeq)) {
                switch (next.lastAction) {
                  case 'VIRTUAL_DISPLAY_DRIVER_MISSING':
                    _emitToast('被控端未安装虚拟显示器驱动，可在底部系统栏点击“安装驱动”');
                    break;
                  case 'VIRTUAL_DISPLAY_DENIED':
                    _emitToast('被控端已禁用远程输入控制，无法配置虚拟主屏');
                    break;
                  case 'VIRTUAL_DISPLAY_FAILED':
                  case 'VIRTUAL_DISPLAY_ATTACH_FAILED':
                  case 'VIRTUAL_DISPLAY_TOPOLOGY_FAILED':
                  case 'VIRTUAL_DISPLAY_PRIMARY_FAILED':
                    _emitToast('被控端虚拟主屏切换失败');
                    break;
                  case 'VIRTUAL_DISPLAY_ACTIVE':
                  case 'VIRTUAL_DISPLAY_ENABLED':
                    _emitToast(
                      '已开启超级虚拟屏 · ${VirtualDisplayProjectionModes.shortLabel(next.virtualDisplayProjectionMode)}',
                    );
                    break;
                  case 'EXTENDED_SECOND_DISPLAY_ACTIVE':
                    _emitToast('已开启无线副屏（扩展第二屏幕）· 电脑鼠标可直接滑入本机');
                    break;
                  case 'VIRTUAL_DISPLAY_RESTORED':
                  case 'VIRTUAL_DISPLAY_DISABLED':
                    _emitToast('已关闭虚拟主屏并恢复原多屏布局');
                    break;
                  case 'AUDIO_DRIVER_UNAVAILABLE':
                    _emitToast('被控端未安装虚拟声卡/麦克风驱动，可在系统栏点击“安装驱动”');
                    break;
                  case 'DRIVER_INSTALLED':
                    _emitToast('被控端虚拟驱动已安装就绪');
                    break;
                  case 'DRIVER_INSTALL_FAILED':
                    _emitToast('被控端虚拟驱动安装失败（请在电脑端确认UAC授权）');
                    break;
                  case 'DRIVER_MGMT_DISABLED':
                    _emitToast('被控端已在设置中禁用远程安装驱动');
                    break;
                  case 'DRIVER_MGMT_DENIED':
                    _emitToast('被控端拒绝了驱动操作请求');
                    break;
                }
              }
              if (!_privacyAutoApplied &&
                  !_viewOnly &&
                  _settings.autoPrivacyScreen &&
                  next.allowPrivacyScreen &&
                  !next.privacyScreenActive) {
                _privacyAutoApplied = true;
                setPrivacyScreenEnabled(true, silentToast: true);
              }
              if (sizeChanged &&
                  next.streamWidth > 0 &&
                  next.streamHeight > 0) {
                platformBridge.resizeSurface(
                  width: next.streamWidth,
                  height: next.streamHeight,
                );
              }
              notifyListeners();
            } catch (_) {}
            break;
          case 3: // AuxData
            _auxChannel?.handleIncomingPacket(ev.payload);
            break;
          case 6: // HostTextFocus
            final next = HostTextFocus.fromBytes(ev.payload);
            if (next == null) break;
            _textFocusAnswered = true;
            if (next != _textFocus) {
              _textFocus = next;
              notifyListeners();
            }
            break;
          case 4: // SessionEnded
            final reason = utf8.decode(ev.payload, allowMalformed: true);
            _handleRemoteEnded(reason.isNotEmpty ? reason : '连接已断开');
            break;
          case 5: // RelayOutgoingPacket
            final ws = _relayWs;
            if (ws != null &&
                ws.readyState == WebSocket.open &&
                ev.payload.isNotEmpty) {
              final framed = Uint8List(2 + ev.payload.length);
              ByteData.sublistView(framed)
                  .setUint16(0, ev.payload.length, Endian.little);
              framed.setAll(2, ev.payload);
              try {
                ws.add(framed);
              } catch (_) {}
            }
            break;
          case 7: // RequestSurfaceRebind (native watchdog detected stale/missing surface)
            unawaited(_rebindSurfaceForRecovery());
            break;
        }
      }
    });

    // Poll stats every 300ms
    _statsTimer?.cancel();
    _statsTimer = Timer.periodic(const Duration(milliseconds: 300), (_) {
      if (_sessionHandle == null || _disposed) return;
      final next = engine.getStats(_sessionHandle);
      if (next.firstFrameRendered && !_hasReceivedFirstFrame) {
        _hasReceivedFirstFrame = true;
        _autoReconnectAttempts = 0;
        _diagnostics = _diagnostics.copyWith(
          stage: MobileConnectionStage.connected,
        );
        _confirmSessionAfterFirstFrame();
        _requestTextFocus();
        _lastHostTabletKeyboardAllowed = null;
        _lastHostMouseModeSent = null;
        _syncHostTabletKeyboard();
        _syncHostMouseMode();
        _maybeAutoEnableVirtualDisplay();
      }
      if (next.transportRoute > 0 &&
          _routeName(next.transportRoute) != _diagnostics.selectedRoute) {
        final routeLabel = _routeName(next.transportRoute);
        _diagnostics = _diagnostics.copyWith(selectedRoute: routeLabel);
        final tid = _request?.targetDeviceId;
        if (tid != null && tid.isNotEmpty && routeLabel.isNotEmpty) {
          onVerifiedRoute?.call(tid, routeLabel);
        }
      }
      _stats = next;
      notifyListeners();
    });
  }

  void _handleNativeInput(NativeInputEvent event) {
    if (_sessionHandle == null) return;
    switch (event) {
      case NativeSurfaceChangedEvent(:final surfaceHandleId):
        _surfaceHandleId = surfaceHandleId;
        // OsmiumMobile_UpdateSurface already rebinds the ANativeWindow, clears queues/gate,
        // resets the reassembler, and sends a single VideoIdrRequest. Do NOT call
        // engine.requestIdr() again here — doing so tears down AMediaCodec a second time
        // and trips the host's IDR cooldown (adding 350-1000ms+ stall on resolution changes).
        engine.updateSurface(_sessionHandle, surfaceHandleId);
        break;
      case NativePointerDeltaEvent(:final dx, :final dy):
        if (!_viewOnly) {
          engine.sendMouseMove(_sessionHandle, absolute: false, x: dx, y: dy);
        }
        break;
      case NativePointerButtonEvent(:final button, :final isDown):
        if (!_viewOnly) {
          engine.sendMouseButton(
            _sessionHandle,
            button: button,
            isDown: isDown,
          );
        }
        break;
      case NativePointerWheelEvent(:final dx, :final dy):
        if (!_viewOnly) {
          engine.sendMouseWheel(_sessionHandle, dx: dx, dy: dy);
        }
        break;
      case NativeGamepadEvent():
        if (!_viewOnly) {
          engine.sendGamepad(
            _sessionHandle,
            controllerIndex: event.controllerIndex,
            connected: event.connected,
            buttonsMask: event.buttonsMask,
            leftTrigger: event.leftTrigger,
            rightTrigger: event.rightTrigger,
            leftThumbX: event.leftThumbX,
            leftThumbY: event.leftThumbY,
            rightThumbX: event.rightThumbX,
            rightThumbY: event.rightThumbY,
          );
        }
        break;
    }
  }

  /// Sent only after the first decoded frame, mirroring Windows
  /// `_clientStartedDelegate -> ConfirmClientSessionAsync`.
  /// Asks the host to report text focus, repeating until it answers: the
  /// request can be lost, and hosts that predate it never answer at all.
  void _requestTextFocus() {
    _textFocusTimer?.cancel();
    var tries = 1;
    engine.setTextFocusTracking(_sessionHandle, true);
    _textFocusTimer = Timer.periodic(const Duration(seconds: 2), (timer) {
      if (_disposed || _textFocusAnswered || tries >= 5) {
        timer.cancel();
        return;
      }
      tries++;
      engine.setTextFocusTracking(_sessionHandle, true);
    });
  }

  void _confirmSessionAfterFirstFrame() {
    if (_disposed || _sessionConfirmed) return;
    final sid = _sessionId;
    if (sid.isEmpty) return;
    _sessionConfirmed = true;
    signaling.sendSessionConfirm(sessionId: sid);

    // Retry every 2s up to 5 times while streaming until mutual confirmation arrives
    // (handles Tailscale VPN / signaling WS reconnects cleanly, matching Windows client).
    for (var attempt = 1; attempt <= 5; attempt++) {
      Future.delayed(Duration(seconds: attempt * 2), () {
        if (_disposed || _sessionEstablished || _sessionId != sid) return;
        if (_phase != SessionPhase.streaming) return;
        signaling.sendSessionConfirm(sessionId: sid);
      });
    }
  }

  void _onNetworkChangedDuringSession() {
    if (_disposed || _cancelling || _backgrounded) return;
    if (_phase != SessionPhase.streaming) return;
    final sess = _sessionHandle;
    if (sess != null) {
      engine.notifyNetworkChanged(sess);
    }
    final relayWs = _relayWs;
    if (relayWs != null && relayWs.readyState != WebSocket.open) {
      _handleRemoteEnded('Network changed - reconnecting');
    }
  }

  @visibleForTesting
  void triggerNetworkChangedForTest() => _onNetworkChangedDuringSession();

  @visibleForTesting
  static bool isTransientMidSessionDisconnectReason(String reason) {
    final lower = reason.trim().toLowerCase();
    if (lower.isEmpty) return false;
    // Never auto-reconnect after an explicit user disconnect, host stop, takeover, or auth failure.
    if (lower.contains('host stopped') ||
        lower.contains('host user exited') ||
        lower.contains('host disconnected') ||
        lower.contains('peer ended') ||
        lower.contains('用户主动') ||
        lower.contains('主机已断开') ||
        lower.contains('接管') ||
        lower.contains('访问码') ||
        lower.contains('invalid') ||
        lower.contains('rejected')) {
      return false;
    }
    return lower.contains('timed out') ||
        lower.contains('timeout') ||
        lower.contains('transport closed') ||
        lower.contains('network changed') ||
        lower.contains('reconnecting') ||
        lower.contains('连接已断开') ||
        lower.contains('连接超时') ||
        lower.contains('link lost');
  }

  void _handleRemoteEnded(String reason) {
    if (_disposed || _cancelling || _handlingRemoteEnd) return;
    if (_phase == SessionPhase.ended || _phase == SessionPhase.idle) return;
    _handlingRemoteEnd = true;
    final lower = reason.trim().toLowerCase();
    final peerExplicitlyEnded =
        lower.contains('host disconnected') ||
        lower.contains('host stopped') ||
        lower.contains('host user exited') ||
        lower.contains('peer ended') ||
        lower.contains('主机已断开') ||
        lower.contains('接管');
    if (peerExplicitlyEnded) {
      // The peer already ended the session; never answer with another end.
      _signalingEndSent = true;
    }
    final req = _request;
    final canAutoReconnect = !_disposed &&
        !_cancelling &&
        !_backgrounded &&
        _hasReceivedFirstFrame &&
        req != null &&
        _autoReconnectAttempts < _maxAutoReconnectAttempts &&
        isTransientMidSessionDisconnectReason(reason);
    // For local timeout / transport loss (not explicit peer disconnect), notify
    // signaling with failed:true so the host releases immediately instead of
    // waiting for its own keepalive timeout.
    unawaited(
      _cleanupNative(
        notifySignaling: !peerExplicitlyEnded,
        disconnectReason: reason.isNotEmpty ? reason : '连接已断开',
        failed: !peerExplicitlyEnded,
      ),
    );
    if (canAutoReconnect) {
      final attempt = ++_autoReconnectAttempts;
      final epoch = _connectEpoch;
      final isNetSwitch = lower.contains('network changed');
      _phase = SessionPhase.connectingRelay;
      _statusText = isNetSwitch
          ? '检测到网络切换，正在自动恢复连接 ($attempt/$_maxAutoReconnectAttempts)...'
          : '网络波动，正在自动重连 ($attempt/$_maxAutoReconnectAttempts)...';
      _errorMessage = null;
      notifyListeners();
      _autoReconnectTimer?.cancel();
      final delayMs = (700 * attempt).clamp(700, 3500);
      _autoReconnectTimer = Timer(
        Duration(milliseconds: delayMs),
        () async {
          if (_disposed || _cancelling || epoch != _connectEpoch) return;
          var nextLtoken = _lastLtoken;
          if (refreshAuthToken != null) {
            try {
              final refreshed = await refreshAuthToken!();
              if (refreshed != null && refreshed.isNotEmpty) {
                nextLtoken = refreshed;
              }
            } catch (_) {}
          }
          if (_disposed || _cancelling || epoch != _connectEpoch) return;
          unawaited(
            _connect(
              req,
              ltoken: nextLtoken,
              captchaRetried: false,
              authRetried: false,
              preserveAutoReconnectCount: true,
            ),
          );
        },
      );
      return;
    }
    _phase = SessionPhase.ended;
    _statusText = reason;
    _errorMessage = reason;
    notifyListeners();
  }

  static int _countJsonCandidates(String json) {
    if (json.trim().isEmpty) return 0;
    try {
      final decoded = jsonDecode(json);
      return decoded is List ? decoded.length : 0;
    } catch (_) {
      return 0;
    }
  }

  static bool _hasTailscaleCandidateJson(String json) {
    final lower = json.toLowerCase();
    return lower.contains('"ts4"') || lower.contains('"100.');
  }

  static String _routeName(int route) => switch (route) {
    1 => 'LAN',
    2 => 'IPv6',
    3 => 'P2P',
    4 => 'Relay',
    5 => 'Tailscale',
    _ => '',
  };

  @visibleForTesting
  void attachTestSessionHandleForTest(
    Pointer<Void> handle, {
    bool startPipelines = true,
  }) {
    _sessionHandle = handle;
    if (startPipelines) {
      _setupRuntimePipelines();
    }
  }

  @visibleForTesting
  void attachTestRelayAndSessionForTest({
    required Pointer<Void> sessionHandle,
    required Pointer<Void> transportHandle,
    required WebSocket relayWs,
    required String sessionId,
    required SessionConnectRequest request,
  }) {
    _sessionHandle = sessionHandle;
    _transportHandle = transportHandle;
    _relayWs = relayWs;
    _sessionId = sessionId;
    _request = request;
    _phase = SessionPhase.streaming;
    _hasReceivedFirstFrame = true;
    _signalingEndSent = false;
  }

  @visibleForTesting
  void triggerRemoteEndedForTest(String reason) => _handleRemoteEnded(reason);

  void _maybeAutoEnableVirtualDisplay() {
    if (_request?.fileTransferOnly == true ||
        _virtualDisplayAutoApplied ||
        _viewOnly ||
        !_settings.enableVirtualDisplay) {
      return;
    }
    _virtualDisplayAutoApplied = true;
    configureVirtualDisplay(enabled: true, silentToast: true);
  }

  void _fail(String message) {
    final failedAt = _diagnostics.stage == MobileConnectionStage.idle
        ? MobileConnectionStage.signaling
        : _diagnostics.stage;
    _diagnostics = _diagnostics.copyWith(
      stage: MobileConnectionStage.failed,
      failureStage: failedAt,
      failureReason: message,
    );
    // Once the client sent connect_request (without rejection) or reached
    // bridge_ready, notify signaling with `failed:true` so the host aborts
    // handshake / releases its slot immediately rather than rejecting retries
    // with HOST_BUSY.
    if ((_bridgeReached || (_connectRequestSent && !_peerRejected)) &&
        !_signalingEndSent &&
        _sessionId.isNotEmpty &&
        _request != null) {
      _signalingEndSent = true;
      signaling.sendSessionEnd(
        sessionId: _sessionId,
        targetDeviceId: _request!.targetDeviceId,
        reason: message,
        failed: true,
      );
    } else if (_sessionId.isNotEmpty) {
      signaling.closeDirectSession(_sessionId);
    }
    unawaited(_cleanupNative(notifySignaling: false));
    _phase = SessionPhase.failed;
    _statusText = message;
    _errorMessage = message;
    notifyListeners();
  }

  // ---------------------------------------------------------------------------
  // Input & Control Actions (called from UI)
  // ---------------------------------------------------------------------------

  void _flushPendingClickUps() {
    if (_pendingClickUpTimers.isEmpty) return;
    final session = _sessionHandle;
    final pendingButtons = _pendingClickUpTimers.keys.toList(growable: false);
    for (final btn in pendingButtons) {
      _pendingClickUpTimers.remove(btn)?.cancel();
      if (!_disposed && session != null) {
        engine.sendMouseButton(session, button: btn, isDown: false);
      }
    }
  }

  void sendAbsoluteMouse(double normX, double normY) {
    if (_viewOnly || _sessionHandle == null) return;
    // Always complete any pending synthetic click-up BEFORE moving the cursor so
    // tapping then moving (or rapid tap A -> tap B) can never turn into a drag!
    _flushPendingClickUps();
    engine.sendMouseMove(
      _sessionHandle,
      absolute: true,
      x: normX.clamp(0.0, 1.0),
      y: normY.clamp(0.0, 1.0),
    );
  }

  /// Sends an absolute cursor move over the reliable KCP control channel
  /// (`isAbsolute == 2`) so touchdown hover and drag-drop endpoints never drop
  /// under Tailscale/Wi-Fi/5G UDP jitter.
  void sendAbsoluteMouseReliable(double normX, double normY) {
    if (_viewOnly) return;
    if (_sessionHandle == null) {
      // Allow widget-test subclasses overriding only sendAbsoluteMouse to observe it.
      sendAbsoluteMouse(normX, normY);
      return;
    }
    _flushPendingClickUps();
    engine.sendMouseMove(
      _sessionHandle,
      absolute: true,
      reliable: true,
      x: normX.clamp(0.0, 1.0),
      y: normY.clamp(0.0, 1.0),
    );
  }

  void sendRelativeMouse(double dx, double dy) {
    if (_viewOnly || _sessionHandle == null) return;
    _flushPendingClickUps();
    engine.sendMouseMove(_sessionHandle, absolute: false, x: dx, y: dy);
  }

  final Map<int, Timer> _pendingClickUpTimers = <int, Timer>{};

  void _cancelPendingClickTimers() {
    for (final t in _pendingClickUpTimers.values) {
      t.cancel();
    }
    _pendingClickUpTimers.clear();
  }

  void sendMouseButton(int button, bool isDown) {
    final session = _sessionHandle;
    if (_viewOnly || session == null) return;
    final pendingUp = _pendingClickUpTimers.remove(button);
    if (pendingUp != null) {
      pendingUp.cancel();
      if (isDown) {
        // Flush the previous click's release cleanly before starting a new press/drag
        // so the stale timer can never fire an early LeftUp mid-drag.
        engine.sendMouseButton(session, button: button, isDown: false);
      }
    }
    engine.sendMouseButton(session, button: button, isDown: isDown);
  }

  bool _mouseClickAwaitingAck = false;
  int _mouseClickSubmittedBaseline = 0;
  int _mouseClickAckedBaseline = 0;
  int _mouseClickGeneration = 0;

  void sendMouseClick(
    int button, {
    Duration holdDuration = const Duration(milliseconds: 24),
  }) {
    final session = _sessionHandle;
    if (_viewOnly || session == null) return;
    final pendingUp = _pendingClickUpTimers.remove(button);
    if (pendingUp != null) {
      pendingUp.cancel();
      engine.sendMouseButton(session, button: button, isDown: false);
    }
    final before = engine.getStats(session);
    _mouseClickAwaitingAck = true;
    _mouseClickSubmittedBaseline = before.inputActionsSubmitted;
    _mouseClickAckedBaseline = before.inputActionsAcked;
    final generation = ++_mouseClickGeneration;
    engine.sendMouseButton(session, button: button, isDown: true);
    _pendingClickUpTimers[button] = Timer(holdDuration, () {
      _pendingClickUpTimers.remove(button);
      if (_disposed || _sessionHandle != session) return;
      engine.sendMouseButton(session, button: button, isDown: false);
    });
    Future.delayed(const Duration(milliseconds: 1200), () {
      if (_disposed ||
          !_mouseClickAwaitingAck ||
          generation != _mouseClickGeneration ||
          _sessionHandle != session) {
        return;
      }
      final stats = engine.getStats(session);
      final submitted =
          stats.inputActionsSubmitted - _mouseClickSubmittedBaseline;
      final acked = stats.inputActionsAcked - _mouseClickAckedBaseline;
      if (submitted >= 2 && acked < submitted) {
        _emitToast('点击未确认，请重试');
      }
      _mouseClickAwaitingAck = false;
    });
  }

  void sendMouseWheel({int dx = 0, int dy = 0}) {
    if (_viewOnly || _sessionHandle == null) return;
    engine.sendMouseWheel(_sessionHandle, dx: dx, dy: dy);
  }

  int _touchSeq = 0;

  /// Native Windows touch; only for hosts reporting
  /// [HostSessionStatusDto.touchInput].
  void sendTouch(List<TouchContact> contacts) {
    if (_viewOnly || _sessionHandle == null) return;
    _touchSeq = (_touchSeq + 1) & 0xFFFF;
    engine.sendTouch(_sessionHandle, seq: _touchSeq, contacts: contacts);
  }

  void sendKey(WinKeySpec key, bool isDown) {
    if (_viewOnly || _sessionHandle == null) return;
    engine.sendKey(
      _sessionHandle,
      vk: key.vk,
      scan: key.scan,
      isDown: isDown,
      isExtended: key.isExtended,
    );
  }

  void tapKey(WinKeySpec key) {
    sendKey(key, true);
    Future.delayed(const Duration(milliseconds: 25), () => sendKey(key, false));
  }

  /// Serialized multi-tap (e.g. Backspace x N) so down/up pairs never collide
  /// inside native heldKeys tracking.
  void tapKeyRepeat(WinKeySpec key, int count) {
    final n = count.clamp(1, 32);
    for (var i = 0; i < n; i++) {
      final downDelay = i * 28;
      if (downDelay == 0) {
        sendKey(key, true);
        Future.delayed(
          const Duration(milliseconds: 16),
          () => sendKey(key, false),
        );
      } else {
        Future.delayed(Duration(milliseconds: downDelay), () {
          sendKey(key, true);
          Future.delayed(
            const Duration(milliseconds: 16),
            () => sendKey(key, false),
          );
        });
      }
    }
  }

  void sendCombo(List<WinKeySpec> keys) {
    if (_viewOnly || _sessionHandle == null || keys.isEmpty) return;
    for (final k in keys) {
      sendKey(k, true);
    }
    Future.delayed(const Duration(milliseconds: 35), () {
      for (final k in keys.reversed) {
        sendKey(k, false);
      }
    });
  }

  void sendUnicodeText(String text) {
    if (_viewOnly || _sessionHandle == null || text.isEmpty) return;
    engine.sendUnicodeText(_sessionHandle, text);
  }

  bool _sendingWindowsCredential = false;

  /// Sends a locally-stored Windows password or Windows Hello PIN reliably on
  /// Boot Login, Lock Screen, Windows Security (CredentialUIBroker), and UAC.
  /// Uses Backspace (never Space!) to dismiss the Lock Screen spotlight curtain
  /// without typing a stray space or clicking a focused button, clears any stale
  /// box contents with Ctrl+A -> Backspace, and appends '\r' atomically inside
  /// one UnicodeText packet so Enter never overtakes paced host typing.
  Future<bool> sendWindowsCredential({
    required String secret,
    required bool wakeLockScreen,
    bool pressEnter = true,
    bool isAuto = false,
  }) async {
    if (_viewOnly ||
        _sessionHandle == null ||
        secret.isEmpty ||
        _sendingWindowsCredential) {
      return false;
    }
    _sendingWindowsCredential = true;
    try {
      if (isAuto) {
        await Future<void>.delayed(const Duration(milliseconds: 900));
        if (_disposed || _sessionHandle == null) return false;
        if (wakeLockScreen && !_hostStatus.screenLocked) {
          return false;
        }
      }
      if (wakeLockScreen) {
        sendKey(WinKeys.backspace, true);
        await Future<void>.delayed(const Duration(milliseconds: 30));
        sendKey(WinKeys.backspace, false);
        await Future<void>.delayed(const Duration(milliseconds: 850));
        if (_disposed || _sessionHandle == null) return false;
        if (isAuto && !_hostStatus.screenLocked) {
          return false;
        }
      }
      final keyA = WinKeys.byLabel['A']!;
      sendKey(WinKeys.lCtrl, true);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      sendKey(keyA, true);
      await Future<void>.delayed(const Duration(milliseconds: 25));
      sendKey(keyA, false);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      sendKey(WinKeys.lCtrl, false);
      await Future<void>.delayed(const Duration(milliseconds: 35));
      sendKey(WinKeys.backspace, true);
      await Future<void>.delayed(const Duration(milliseconds: 25));
      sendKey(WinKeys.backspace, false);
      await Future<void>.delayed(const Duration(milliseconds: 60));
      if (_disposed || _sessionHandle == null) return false;
      if (isAuto && wakeLockScreen && !_hostStatus.screenLocked) {
        return false;
      }
      sendUnicodeText(pressEnter ? '$secret\r' : secret);
      return true;
    } finally {
      _sendingWindowsCredential = false;
    }
  }

  bool? _lastHostTabletKeyboardAllowed;
  int? _lastHostMouseModeSent;

  void showHintToast(String message) => _emitToast(message);

  void _syncHostMouseMode() {
    if (_viewOnly || _sessionHandle == null) return;
    final desired = (_pointerCaptureActive ||
            _settings.controlMode == ControlMode.gameRelative)
        ? 1
        : (_settings.autoGameRelativeMouse ? 2 : 0);
    if (_lastHostMouseModeSent == desired) return;
    _lastHostMouseModeSent = desired;
    engine.setMouseMode(
      _sessionHandle,
      mouseMode: desired,
      hideHostCursor: false,
    );
  }

  void _syncHostTabletKeyboard() {
    if (_viewOnly || _sessionHandle == null) return;
    final allowed =
        _settings.controlMode == ControlMode.directTouch &&
        _settings.nativeWindowsTouch &&
        _settings.allowHostTabletKeyboard;
    if (_lastHostTabletKeyboardAllowed == allowed) return;
    _lastHostTabletKeyboardAllowed = allowed;
    engine.sendSystemAction(
      _sessionHandle,
      allowed
          ? 10 // EnableTabletKeyboard
          : 11, // DisableTabletKeyboard
    );
  }

  void applySettings(OsmiumSettings next, {bool updateVideo = false}) {
    final prev = _settings;
    _settings = next;
    final isFileOnly = _request?.fileTransferOnly == true;
    if (!isFileOnly) {
      _syncHostTabletKeyboard();
      _syncHostMouseMode();
    }
    if (_auxChannel != null &&
        !isFileOnly &&
        (prev.sharedClipboardEnabled != next.sharedClipboardEnabled ||
            prev.fileTransferEnabled != next.fileTransferEnabled ||
            prev.fileTransferMaxSizeMb != next.fileTransferMaxSizeMb)) {
      _auxChannel!.sendFeatureConfig(
        sharedClipboard: next.sharedClipboardEnabled,
        fileTransfer: next.fileTransferEnabled,
        maxFileMb: next.fileTransferMaxSizeMb,
      );
      if (!prev.sharedClipboardEnabled && next.sharedClipboardEnabled) {
        unawaited(syncLocalClipboardIfChanged());
      }
    }
    if (_auxChannel != null &&
        (prev.fileTransferBufferSizeKb != next.fileTransferBufferSizeKb ||
            prev.fileTransferWindowScale != next.fileTransferWindowScale ||
            prev.fileTransferMultiThreadMinMb !=
                next.fileTransferMultiThreadMinMb)) {
      _auxChannel!.configureTransferTuning(
        bufferSizeKb: next.fileTransferBufferSizeKb,
        windowScaleMode: next.fileTransferWindowScale,
        multiThreadMinMb: next.fileTransferMultiThreadMinMb,
      );
    }
    if (_auxChannel != null &&
        prev.fileTransferBandwidthProfileMode !=
            next.fileTransferBandwidthProfileMode) {
      final fullSpeed = switch (next.fileTransferBandwidthProfileMode) {
        1 => true,
        2 => false,
        _ => isFileOnly,
      };
      _auxChannel!.sendBandwidthProfile(standaloneFullSpeed: fullSpeed);
    }
    if (!isFileOnly && updateVideo && _sessionHandle != null) {
      engine.updateVideoParams(
        _sessionHandle,
        width: next.desiredWidth,
        height: next.desiredHeight,
        fps: next.desiredFps,
        bitrateKbps: _relayWs != null
            ? next.streamBitrateKbps.clamp(1000, 16000)
            : next.streamBitrateKbps,
        hdr: next.enableHdr,
        yuv444: next.enableYuv444,
      );
    }
    notifyListeners();
  }

  void switchDisplay(int displayIndex) {
    if (_sessionHandle == null) return;
    engine.switchDisplay(_sessionHandle, displayIndex);
    _emitToast('正在切换显示器${displayIndex + 1}');
  }

  (int, int) computeDeviceMatchedResolution({bool? portraitOverride}) {
    final views = PlatformDispatcher.instance.views;
    var rawW = _settings.desiredWidth;
    var rawH = _settings.desiredHeight;
    if (views.isNotEmpty) {
      final phys = views.first.physicalSize;
      if (phys.width >= 320 && phys.height >= 320) {
        rawW = phys.width.round();
        rawH = phys.height.round();
      }
    }
    if (rawW <= 0 || rawH <= 0) {
      rawW = 1920;
      rawH = 1080;
    }
    var longEdge = max(rawW, rawH);
    var shortEdge = min(rawW, rawH);
    if (longEdge > 3840) {
      final scale = 3840.0 / longEdge;
      longEdge = 3840;
      shortEdge = (shortEdge * scale).round();
    }
    longEdge = (longEdge & ~1).clamp(640, 3840);
    shortEdge = (shortEdge & ~1).clamp(480, 2160);
    final isPortrait = portraitOverride ?? (rawH > rawW);
    return isPortrait ? (shortEdge, longEdge) : (longEdge, shortEdge);
  }

  /// Generates same-aspect-ratio downscaled resolution options matching this
  /// mobile/tablet display's exact aspect ratio (e.g. 20:9, 3:2, 16:10) so users
  /// can reduce resolution for smoother streaming without black bars.
  List<(int, int, String)> computeAspectMatchedResolutions() {
    final base = computeDeviceMatchedResolution(portraitOverride: false);
    final lw = base.$1;
    final lh = base.$2;
    int gcd(int a, int b) {
      while (b != 0) {
        final t = a % b;
        a = b;
        b = t;
      }
      return a < 1 ? 1 : a;
    }

    final g = gcd(lw, lh);
    final arW = lw ~/ g;
    final arH = lh ~/ g;
    final out = <(int, int, String)>[];
    final seen = <String>{};
    void addOpt(int w, int h, String label) {
      final key = '${w}x$h';
      if (seen.add(key)) out.add((w, h, label));
    }

    addOpt(lw, lh, '原比例 100%');
    for (final sc in const [0.80, 0.67, 0.50]) {
      int sw;
      int sh;
      if (arW <= 32 && arH <= 32) {
        final unitStep = (arW.isEven && arH.isEven) ? 1 : 2;
        var k = ((lw * sc) / arW).round();
        k = (k ~/ unitStep) * unitStep;
        if (k < unitStep) continue;
        sw = k * arW;
        sh = k * arH;
      } else {
        sw = (lw * sc).round() & ~1;
        sh = (lh * sc).round() & ~1;
      }
      if (sw < 800 || sh < 480 || sw >= lw) continue;
      final pct = (sw * 100 / lw).round();
      addOpt(sw, sh, '$sw×$sh ($pct%)');
    }
    addOpt(1920, 1080, '1080P');
    addOpt(1280, 720, '720P');
    return out;
  }

  void onDeviceOrientationChanged(bool isPortrait) {
    if (_request?.fileTransferOnly == true ||
        _phase != SessionPhase.streaming ||
        _viewOnly ||
        _sessionHandle == null) {
      return;
    }
    if (_lastReportedDevicePortrait == isPortrait) return;
    _lastReportedDevicePortrait = isPortrait;
    if (_hostStatus.virtualDisplayActive &&
        _settings.virtualDisplayAutoOrientation) {
      configureVirtualDisplay(
        enabled: true,
        orientation: isPortrait ? 1 : 0,
        silentToast: true,
      );
    }
  }

  void _completeVirtualDisplayRequest(HostSessionStatusDto next) {
    if (_pendingVirtualDisplayRequests.isEmpty) return;
    final request = _pendingVirtualDisplayRequests.values.first;
    if (next.lastActionSeq <= request.lastActionSeq) return;
    final action = next.lastAction;
    const failureActions = {
      'VIRTUAL_DISPLAY_DENIED',
      'VIRTUAL_DISPLAY_DRIVER_MISSING',
      'VIRTUAL_DISPLAY_FAILED',
      'VIRTUAL_DISPLAY_ATTACH_FAILED',
      'VIRTUAL_DISPLAY_TOPOLOGY_FAILED',
      'VIRTUAL_DISPLAY_PRIMARY_FAILED',
    };
    final failed = failureActions.contains(action);
    final stateChangedToRequestedValue =
        next.virtualDisplayActive != request.virtualDisplayActive &&
        next.virtualDisplayActive == request.enabled;
    final succeeded =
        stateChangedToRequestedValue ||
        (request.enabled
            ? next.virtualDisplayActive &&
                  (action == 'VIRTUAL_DISPLAY_ACTIVE' ||
                      action == 'VIRTUAL_DISPLAY_ENABLED' ||
                      action == 'EXTENDED_SECOND_DISPLAY_ACTIVE')
            : !next.virtualDisplayActive &&
                  (action == 'VIRTUAL_DISPLAY_RESTORED' ||
                      action == 'VIRTUAL_DISPLAY_DISABLED'));
    if (!failed && !succeeded) return;
    _pendingVirtualDisplayRequests.remove(request.id);
    request.timer.cancel();
  }

  void _cancelPendingVirtualDisplayRequests() {
    for (final request in _pendingVirtualDisplayRequests.values) {
      request.timer.cancel();
    }
    _pendingVirtualDisplayRequests.clear();
  }

  ({int width, int height, int dpi, int orientation})
      _resolveDesiredVirtualDisplayParams({
        int? width,
        int? height,
        int? dpiPercent,
        int? orientation,
      }) {
    final effOrient =
        (orientation ??
                (_orientationMode == 1
                    ? 1
                    : (_orientationMode == 2
                          ? 0
                          : (_settings.virtualDisplayAutoOrientation
                                ? (_lastReportedDevicePortrait ? 1 : 0)
                                : (_hostStatus.virtualDisplayActive
                                      ? _hostStatus.virtualDisplayOrientation
                                      : _settings.virtualDisplayOrientation)))))
            .clamp(0, 3);
    final isPortrait = effOrient == 1 || effOrient == 3;
    int effW;
    int effH;
    if (width != null && height != null && width > 0 && height > 0) {
      effW = width;
      effH = height;
    } else if (_settings.virtualDisplayMatchDeviceScreen) {
      final matched = computeDeviceMatchedResolution(
        portraitOverride: isPortrait,
      );
      effW = matched.$1;
      effH = matched.$2;
    } else {
      effW = _settings.desiredWidth;
      effH = _settings.desiredHeight;
    }
    if (effW <= 0 || effH <= 0) {
      effW = 1920;
      effH = 1080;
    }
    if (isPortrait && effW > effH) {
      final tmp = effW;
      effW = effH;
      effH = tmp;
    } else if (!isPortrait && effH > effW) {
      final tmp = effW;
      effW = effH;
      effH = tmp;
    }
    final effDpi =
        (dpiPercent ??
                (_hostStatus.virtualDisplayActive &&
                        _hostStatus.virtualDisplayDpiPercent >= 100
                    ? _hostStatus.virtualDisplayDpiPercent
                    : _settings.virtualDisplayDpiPercent))
            .clamp(100, 350);
    return (width: effW, height: effH, dpi: effDpi, orientation: effOrient);
  }

  void configureVirtualDisplay({
    required bool enabled,
    int? width,
    int? height,
    int? dpiPercent,
    int? orientation,
    int? projectionMode,
    bool silentToast = false,
  }) {
    if (_request?.fileTransferOnly == true ||
        _viewOnly ||
        _sessionHandle == null) {
      return;
    }
    final desired = _resolveDesiredVirtualDisplayParams(
      width: width,
      height: height,
      dpiPercent: dpiPercent,
      orientation: orientation,
    );
    final effW = desired.width;
    final effH = desired.height;
    final effDpi = desired.dpi;
    final effOrient = desired.orientation;
    final effProj =
        (projectionMode ?? _settings.virtualDisplayProjectionMode).clamp(0, 3);
    if (enabled) {
      _virtualDisplayMatchedHost = true;
    }
    engine.configureVirtualDisplay(
      _sessionHandle,
      enabled: enabled,
      width: effW,
      height: effH,
      fps: _settings.desiredFps,
      dpiPercent: effDpi,
      orientation: effOrient,
      projectionMode: effProj,
    );
    // Cancel older pending virtual display request timers when superseding with a newer request.
    for (final pending in _pendingVirtualDisplayRequests.values) {
      pending.timer.cancel();
    }
    _pendingVirtualDisplayRequests.clear();

    final requestId = ++_nextVirtualDisplayRequestId;
    final timer = Timer(const Duration(seconds: 12), () {
      if (_pendingVirtualDisplayRequests.remove(requestId) == null) return;
      if (_disposed || _sessionHandle == null) return;
      _emitToast(
        enabled ? '超级虚拟屏配置超时（12 秒内未收到被控端结果），请重试' : '关闭虚拟屏超时（12 秒内未收到被控端结果），请重试',
      );
    });
    _pendingVirtualDisplayRequests[requestId] = (
      id: requestId,
      enabled: enabled,
      virtualDisplayActive: _hostStatus.virtualDisplayActive,
      lastActionSeq: _hostStatus.lastActionSeq,
      timer: timer,
    );
    if (!silentToast) {
      final modeName = VirtualDisplayProjectionModes.shortLabel(effProj);
      _emitToast(
        enabled
            ? '正在切换$modeName ($effW×$effH @ $effDpi%)…'
            : '正在关闭虚拟屏并恢复电脑原始多屏布局…',
      );
    }
  }

  void toggleMute() {
    _audioMuted = !_audioMuted;
    engine.setAudioMute(_sessionHandle, _audioMuted);
    _emitToast(_audioMuted ? '已静音远端声音' : '已开启远端声音');
    notifyListeners();
  }

  void toggleVirtualSpeaker() {
    _virtualSpeaker = !_virtualSpeaker;
    _lastVirtualAudioToggleMs = DateTime.now().millisecondsSinceEpoch;
    engine.setVirtualAudio(
      _sessionHandle,
      virtualSpeaker: _virtualSpeaker,
      virtualMic: _micEnabled,
    );
    notifyListeners();
  }

  bool _localImeMicPaused = false;

  void setLocalImeMicPaused(bool paused) {
    if (_localImeMicPaused == paused) return;
    _localImeMicPaused = paused;
    if (_micEnabled && _sessionHandle != null) {
      // Temporarily yield Android's AAudio microphone stream while the local
      // system IME / voice keyboard is open so local dictation receives audio.
      engine.setMicCaptureEnabled(_sessionHandle, !paused);
    }
  }

  Future<void> toggleMicPassthrough() async {
    if (!_micEnabled && PlatformInfo.supportsPermissionHandler) {
      final status = await Permission.microphone.request();
      if (!status.isGranted) {
        _emitToast('请授予麦克风权限');
        return;
      }
    }
    final nextEnabled = !_micEnabled;
    _lastVirtualAudioToggleMs = DateTime.now().millisecondsSinceEpoch;
    if (nextEnabled) {
      final captureShouldRun = !_localImeMicPaused;
      final started = !captureShouldRun ||
          engine.setMicCaptureEnabled(_sessionHandle, true);
      if (!started) {
        _micEnabled = false;
        engine.setVirtualAudio(
          _sessionHandle,
          virtualSpeaker: _virtualSpeaker,
          virtualMic: false,
        );
        _emitToast('本机麦克风启动失败，请检查录音权限或占用麦克风的应用');
        notifyListeners();
        return;
      }
      _micEnabled = true;
      engine.setVirtualAudio(
        _sessionHandle,
        virtualSpeaker: _virtualSpeaker,
        virtualMic: true,
      );
      _emitToast('麦克风已开启（${PlatformInfo.deviceShortNoun} → 电脑）');
    } else {
      _micEnabled = false;
      engine.setMicCaptureEnabled(_sessionHandle, false);
      engine.setVirtualAudio(
        _sessionHandle,
        virtualSpeaker: _virtualSpeaker,
        virtualMic: false,
      );
      _emitToast('麦克风已关闭');
    }
    notifyListeners();
  }

  Future<void> togglePointerCapture() async {
    final next = !_pointerCaptureActive;
    final ok = await platformBridge.setPointerCapture(next);
    _pointerCaptureActive = ok;
    _lastHostMouseModeSent = null;
    _syncHostMouseMode();
    notifyListeners();
  }

  /// Stops (or resumes) sending input while keeping the picture live.
  void toggleViewOnly() {
    if (viewOnlyLocked) return;
    _viewOnly = !_viewOnly;
    notifyListeners();
  }

  Future<void> cycleOrientation() async {
    if (_phase != SessionPhase.streaming || _cancelling) return;
    _orientationMode = (_orientationMode + 1) % 3;
    await platformBridge.setOrientationLock(_orientationMode);
    if (_hostStatus.virtualDisplayActive &&
        !_viewOnly &&
        (_orientationMode == 1 || _orientationMode == 2)) {
      configureVirtualDisplay(
        enabled: true,
        orientation: _orientationMode == 1 ? 1 : 0,
        silentToast: true,
      );
    }
    if (!_disposed) notifyListeners();
  }

  void sendSystemAction(int action) {
    engine.sendSystemAction(_sessionHandle, action);
  }

  Future<void> _rebindSurfaceForRecovery() async {
    if (_disposed || _sessionHandle == null) return;
    final handleId = await platformBridge.rebindSurface();
    if (_disposed || _sessionHandle == null || handleId == 0) return;
    if (handleId == _surfaceHandleId) return;
    _surfaceHandleId = handleId;
    engine.updateSurface(_sessionHandle, handleId);
  }

  void requestIdr() {
    if (_sessionHandle == null) return;
    if (_surfaceHandleId == 0) {
      unawaited(_rebindSurfaceForRecovery());
    }
    engine.requestIdr(_sessionHandle);
  }

  static String _computeBytesSignature(Uint8List bytes) {
    var h = 0x811C9DC5;
    final step = bytes.length > 4096 ? (bytes.length ~/ 2048) : 1;
    for (var i = 0; i < bytes.length; i += step) {
      h = ((h ^ bytes[i]) * 0x01000193) & 0xFFFFFFFF;
    }
    return '${bytes.length}:$h';
  }

  Future<void> syncLocalClipboardIfChanged() async {
    if (_disposed ||
        _clipSyncInFlight ||
        !_settings.sharedClipboardEnabled ||
        _auxChannel == null ||
        _request?.fileTransferOnly == true) {
      return;
    }
    _clipSyncInFlight = true;
    try {
      final imgBytes = await platformBridge.readClipboardImage();
      if (_disposed || _auxChannel == null) return;
      if (imgBytes != null && imgBytes.isNotEmpty) {
        final sig = _computeBytesSignature(imgBytes);
        if (sig != _lastSyncedImageSig) {
          _lastSyncedImageSig = sig;
          _auxChannel!.sendClipboardImage(imgBytes);
        }
        return;
      }
      final data = await Clipboard.getData(Clipboard.kTextPlain);
      if (_disposed || _auxChannel == null) return;
      final text = data?.text ?? '';
      if (text.isNotEmpty && text != _lastSyncedTextSig) {
        _lastSyncedTextSig = text;
        _auxChannel!.sendClipboardText(text);
      }
    } catch (_) {
    } finally {
      _clipSyncInFlight = false;
    }
  }

  Future<void> pushLocalClipboard() async {
    final imgBytes = await platformBridge.readClipboardImage();
    if (imgBytes != null && imgBytes.isNotEmpty) {
      _lastSyncedImageSig = _computeBytesSignature(imgBytes);
      _auxChannel?.sendClipboardImage(imgBytes);
      _emitToast('已发送剪贴板图片到远端电脑');
      return;
    }
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final text = data?.text ?? '';
    if (text.isEmpty) {
      _emitToast('剪贴板为空（无文本或图片）');
      return;
    }
    _lastSyncedTextSig = text;
    _auxChannel?.sendClipboardText(text);
    _emitToast('已发送到远端剪贴板');
  }

  Future<void> pushPickedClipboardImage(String filePath) async {
    if (_auxChannel == null || filePath.trim().isEmpty) return;
    try {
      final file = File(filePath);
      if (!await file.exists()) return;
      final bytes = await file.readAsBytes();
      if (bytes.isEmpty) {
        _emitToast('图片文件为空');
        return;
      }
      if (bytes.length > 32 * 1024 * 1024) {
        _emitToast('图片超过 32MB 剪贴板上限，请改用文件传输');
        return;
      }
      _auxChannel!.sendClipboardImage(bytes);
      _emitToast('已发送图片到远端剪贴板，可直接 Ctrl+V 粘贴');
    } catch (_) {
      _emitToast('读取图片失败');
    }
  }

  Future<void> sendFile(File file) async {
    if (_auxChannel == null) return;
    await _auxChannel!.sendFile(file);
  }

  bool _privacyAutoApplied = false;

  void setPrivacyScreenEnabled(bool enabled, {bool silentToast = false}) {
    if (_viewOnly || _sessionHandle == null) return;
    // SystemActionId: 6 = EnablePrivacyScreen, 7 = DisablePrivacyScreen
    engine.sendSystemAction(_sessionHandle, enabled ? 6 : 7);
    if (!silentToast) {
      _emitToast(enabled ? '已开启被控端隐私幕布' : '已关闭被控端隐私幕布');
    }
  }

  int get effectiveTransferThreads {
    final configured = _settings.fileTransferThreads;
    if (configured > 0) return configured.clamp(1, 12);
    return _request?.fileTransferOnly == true ? 6 : 3;
  }

  Future<String?> sendDirectPaths(
    List<String> paths, {
    int? threadCount,
    String? targetDirectory,
  }) async {
    if (_auxChannel == null || paths.isEmpty) return null;
    final effectiveThreads =
        (threadCount ?? effectiveTransferThreads).clamp(1, 12);
    final gid = await _auxChannel!.startDirectTransfer(
      paths,
      threadCount: effectiveThreads,
      targetDirectory: targetDirectory,
    );
    if (gid != null) {
      _emitToast('已开始 $effectiveThreads 线程高速传输');
    }
    return gid;
  }

  Future<RemoteFsListResult?> listRemoteDirectory(String path) async {
    return _auxChannel?.listRemoteDirectory(path);
  }

  Future<RemoteFsOpResult?> createRemoteDirectory(
    String parentPath,
    String name,
  ) async {
    return _auxChannel?.createRemoteDirectory(parentPath, name);
  }

  Future<String?> getRemoteDefaultDirectory() async {
    return _auxChannel?.getRemoteDefaultDirectory();
  }

  Future<RemoteFsOpResult?> requestRemotePull(
    List<String> remotePaths, {
    String? destDir,
    int? threads,
  }) async {
    if (_auxChannel == null || remotePaths.isEmpty) return null;
    final effectiveThreads =
        (threads ?? effectiveTransferThreads).clamp(1, 12);
    return _auxChannel!.requestRemotePull(
      remotePaths,
      destDir: destDir,
      threads: effectiveThreads,
    );
  }

  void pauseDirectTransfer(String groupId) {
    _auxChannel?.pauseDirectTransfer(groupId);
  }

  void resumeDirectTransfer(String groupId) {
    _auxChannel?.resumeDirectTransfer(groupId);
  }

  void cancelDirectTransfer(String groupId) {
    _auxChannel?.cancelDirectTransfer(groupId);
  }

  void pauseAllDirectTransfers() {
    _auxChannel?.pauseAllDirectTransfers();
  }

  void resumeAllDirectTransfers() {
    _auxChannel?.resumeAllDirectTransfers();
  }

  void clearFinishedDirectTransfers() {
    _auxChannel?.clearFinishedDirectTransfers();
  }

  void setBackgroundPaused(bool paused) {
    if (_backgrounded == paused) return;
    _backgrounded = paused;
    if (paused) {
      _autoReconnectTimer?.cancel();
      _autoReconnectTimer = null;
      releaseHeldInput(includeKeys: true);
    }
    engine.setBackgroundPaused(_sessionHandle, paused);
  }

  void releaseHeldInput({bool includeKeys = true}) {
    _cancelPendingClickTimers();
    engine.releaseHeldInput(_sessionHandle, includeKeys: includeKeys);
  }

  Future<void> disconnect({
    bool notifySignaling = true,
    bool resetState = true,
    String reason = '用户主动断开',
  }) async {
    _cancelling = true;
    _autoReconnectTimer?.cancel();
    _autoReconnectTimer = null;
    if (resetState) {
      _autoReconnectAttempts = 0;
    }
    await _cleanupNative(
      notifySignaling: notifySignaling,
      disconnectReason: reason,
    );
    if (resetState && !_disposed) {
      _phase = SessionPhase.idle;
      _statusText = '';
      _errorMessage = null;
      notifyListeners();
    }
  }

  Future<void> _cleanupNative({
    required bool notifySignaling,
    String disconnectReason = '用户主动断开',
    bool failed = false,
  }) async {
    // Dispatch signaling session_end synchronously FIRST (before any awaits)
    // so the remote host begins tearing down immediately even if the mobile OS
    // suspends or terminates the app a few milliseconds later.
    if (notifySignaling &&
        !_signalingEndSent &&
        _sessionId.isNotEmpty &&
        _request != null) {
      _signalingEndSent = true;
      signaling.sendSessionEnd(
        sessionId: _sessionId,
        targetDeviceId: _request!.targetDeviceId,
        reason: disconnectReason,
        failed: failed,
      );
    } else if (_sessionId.isNotEmpty) {
      signaling.closeDirectSession(_sessionId);
    }

    final inflight = _cleanupInFlight;
    if (inflight != null) {
      await inflight;
      return;
    }

    final task = _doCleanupNative();
    _cleanupInFlight = task;
    try {
      await task;
    } finally {
      if (identical(_cleanupInFlight, task)) {
        _cleanupInFlight = null;
      }
    }
  }

  Future<void> _doCleanupNative() async {
    _cancelPendingClickTimers();
    final restoreOrientation = platformBridge.setOrientationLock(0);
    _eventPollTimer?.cancel();
    _eventPollTimer = null;
    _textFocusTimer?.cancel();
    _textFocusTimer = null;
    _textFocusAnswered = false;
    _textFocus = HostTextFocus.none;
    _cancelPendingVirtualDisplayRequests();
    _statsTimer?.cancel();
    _statsTimer = null;
    _mouseClickAwaitingAck = false;
    _mouseClickGeneration++;
    _relayPumpTimer?.cancel();
    _relayPumpTimer = null;
    _relayAckFlushTimer?.cancel();
    _relayAckFlushTimer = null;
    _audioRelayPumpTimer?.cancel();
    _audioRelayPumpTimer = null;
    _relaySilenceTimer?.cancel();
    _relaySilenceTimer = null;
    _audioTransportConnected = false;
    _audioTransportAttached = false;

    // Stop the native session BEFORE closing relay WebSockets so the final
    // Disconnect packet enqueued into m_RelayHighSendQueue by
    // OsmiumMobile_StopSession is flushed onto the open WebSocket wire.
    final sess = _sessionHandle;
    _sessionHandle = null;
    if (sess != null) {
      engine.stopSession(sess);
    }

    final relayWs = _relayWs;
    final videoTx = _transportHandle;
    if (relayWs != null && videoTx != null) {
      _flushRelayOutgoing(relayWs, videoTx);
    }
    final audioRelayWs = _audioRelayWs;
    final audioTx = _audioTransportHandle;
    if (audioRelayWs != null && audioTx != null) {
      _flushRelayOutgoing(audioRelayWs, audioTx);
    }

    _videoCommunityRelay?.close();
    _videoCommunityRelay = null;
    _audioCommunityRelay?.close();
    _audioCommunityRelay = null;
    _relayBound.clear();
    _videoRelayLocation = '';

    _relayWs = null;
    if (relayWs != null) {
      try {
        await relayWs.close().timeout(const Duration(milliseconds: 400));
      } catch (_) {}
    }

    _audioRelayWs = null;
    if (audioRelayWs != null) {
      try {
        await audioRelayWs.close().timeout(const Duration(milliseconds: 400));
      } catch (_) {}
    }

    await _nativeInputSub?.cancel();
    _nativeInputSub = null;
    await _networkEventsSub?.cancel();
    _networkEventsSub = null;
    await _sessionEndSub?.cancel();
    _sessionEndSub = null;
    await _sessionEstablishedSub?.cancel();
    _sessionEstablishedSub = null;
    await _auxClipSub?.cancel();
    _auxClipSub = null;
    await _auxClipImgSub?.cancel();
    _auxClipImgSub = null;
    await _auxFilesSub?.cancel();
    _auxFilesSub = null;
    await _auxWallpaperSub?.cancel();
    _auxWallpaperSub = null;
    await _auxProgressSub?.cancel();
    _auxProgressSub = null;
    await _auxDirectSub?.cancel();
    _auxDirectSub = null;
    await _auxHostContextSub?.cancel();
    _auxHostContextSub = null;
    await _clipboardEventsSub?.cancel();
    _clipboardEventsSub = null;
    _lastSyncedTextSig = null;
    _lastSyncedImageSig = null;
    _clipSyncInFlight = false;
    _appContext = HostAppContext.empty;

    _auxChannel?.dispose();
    _auxChannel = null;

    if (_pointerCaptureActive) {
      _pointerCaptureActive = false;
      await platformBridge.setPointerCapture(false);
    }

    final audioTransport = _audioTransportHandle;
    _audioTransportHandle = null;
    if (audioTransport != null) {
      if (_nativeOpsInFlight.contains(audioTransport.address)) {
        _deferredTransportDestroy[audioTransport.address] = audioTransport;
      } else {
        engine.destroyTransport(audioTransport);
      }
    }

    final transport = _transportHandle;
    _transportHandle = null;
    if (transport != null) {
      // An Isolate.run FFI call may still hold this transport. Defer the
      // destroy until it returns; _runTransportOp performs it from its finally.
      if (_nativeOpsInFlight.contains(transport.address)) {
        _deferredTransportDestroy[transport.address] = transport;
      } else {
        engine.destroyTransport(transport);
      }
    }

    if (_keyPair != null) {
      engine.destroyKeyPair(_keyPair!.handle);
      _keyPair = null;
    }

    if (_textureId != null) {
      _textureId = null;
      _surfaceHandleId = 0;
      _surfaceHandlesCropAndRotation = true;
      await platformBridge.destroySurface();
    }

    await restoreOrientation;
    await platformBridge.setImmersiveMode(false);
    try {
      await WakelockPlus.disable();
    } catch (_) {}
  }

  @visibleForTesting
  void debugSetSessionHandleForTest(Pointer<Void>? handle) {
    _sessionHandle = handle;
  }

  @override
  void dispose() {
    _disposed = true;
    unawaited(disconnect(notifySignaling: true, resetState: false));
    super.dispose();
  }
}

class _TimeoutSentinel {
  const _TimeoutSentinel();
}

class _SignalingLostSentinel {
  const _SignalingLostSentinel();
}

class _ConnectRoundOutcome {
  const _ConnectRoundOutcome._({
    this.succeeded = false,
    this.retryable = false,
    this.message = '',
    this.retryDelayMs = 2500,
    this.needAuthRefresh = false,
    this.captchaChallenge,
  });

  const _ConnectRoundOutcome.success() : this._(succeeded: true);
  const _ConnectRoundOutcome.terminal(String message)
    : this._(retryable: false, message: message);
  const _ConnectRoundOutcome.retry(String message, {int retryDelayMs = 2500})
    : this._(retryable: true, message: message, retryDelayMs: retryDelayMs);
  const _ConnectRoundOutcome.authRefresh() : this._(needAuthRefresh: true);
  const _ConnectRoundOutcome.captcha(AccountChallengeInfo challenge)
    : this._(captchaChallenge: challenge);

  final bool succeeded;
  final bool retryable;
  final String message;
  final int retryDelayMs;
  final bool needAuthRefresh;
  final AccountChallengeInfo? captchaChallenge;
}
