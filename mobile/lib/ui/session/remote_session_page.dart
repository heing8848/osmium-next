import 'dart:async';
import 'dart:ui' show AppExitResponse;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/constants/osmium_constants.dart';
import '../../core/models/account_models.dart';
import '../../core/models/osmium_settings.dart';
import '../../core/utils/platform_info.dart';
import '../../services/session/remote_session_controller.dart';
import '../../state/app_controller.dart';
import '../auth/captcha_webview_page.dart';
import 'widgets/session_signals.dart';
import 'widgets/session_view.dart';
import 'widgets/virtual_keyboard_overlay.dart';

class RemoteSessionPage extends ConsumerStatefulWidget {
  const RemoteSessionPage({
    super.key,
    required this.request,
    this.backgroundGraceDuration = const Duration(seconds: 15),
    @visibleForTesting this.sessionControllerForTest,
  });

  final SessionConnectRequest request;
  final Duration backgroundGraceDuration;
  @visibleForTesting
  final RemoteSessionController? sessionControllerForTest;

  @override
  ConsumerState<RemoteSessionPage> createState() => _RemoteSessionPageState();
}

class _RemoteSessionPageState extends ConsumerState<RemoteSessionPage>
    with WidgetsBindingObserver {
  late final RemoteSessionController _session;
  late final SessionSignals _signals;
  bool _panelOpen = false;
  bool _filePanelOpen = false;
  bool _exiting = false;
  bool _inBackground = false;
  Timer? _backgroundGraceTimer;
  StreamSubscription<String>? _lifecycleSub;
  AppLifecycleListener? _appLifecycleListener;
  KeyboardOverlayMode _keyboardMode = KeyboardOverlayMode.none;
  final Map<PhysicalKeyboardKey, WinKeySpec> _heldHardwareKeys = {};

  bool get _hasLiveSession {
    final p = _session.phase;
    return p != SessionPhase.idle &&
        p != SessionPhase.ended &&
        p != SessionPhase.failed;
  }

  String get _targetLabel => _session.hostName.isNotEmpty
      ? _session.hostName
      : widget.request.targetDeviceName;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _appLifecycleListener = AppLifecycleListener(
      onExitRequested: _onExitRequested,
    );
    HardwareKeyboard.instance.addHandler(_handlePhysicalKeyboard);
    final app = ref.read(appControllerProvider);
    final bridge = ref.read(platformBridgeProvider);
    _lifecycleSub = bridge.lifecycleEvents.listen(_onNativeLifecycleEvent);

    final testCtrl = widget.sessionControllerForTest;
    if (testCtrl != null) {
      _session = testCtrl;
    } else {
      _session = RemoteSessionController(
        engine: ref.read(osmiumEngineProvider),
        platformBridge: bridge,
        signaling: ref.read(signalingClientProvider),
        initialSettings: app.settings,
        solveCaptcha: _solveCaptcha,
        refreshAuthToken: app.refreshLtokenForRemoteConnect,
        onDesktopWallpaperReceived: (deviceId, bytes) {
          app.saveDeviceWallpaper(deviceId, bytes);
        },
        onVerifiedRoute: (deviceId, routeLabel) {
          app.recordVerifiedRoute(deviceId, routeLabel);
        },
      );
    }
    _signals = SessionSignals(_session);

    if (testCtrl == null) {
      scheduleMicrotask(_startConnect);
    }
  }

  Future<AppExitResponse> _onExitRequested() async {
    _cancelBackgroundTimers();
    _releaseHeldHardwareKeys();
    await _session.disconnect(reason: '应用退出');
    return AppExitResponse.exit;
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    switch (state) {
      case AppLifecycleState.inactive:
        _releaseHeldHardwareKeys();
        break;
      case AppLifecycleState.hidden:
        // `hidden` is traversed both on backgrounding AND foregrounding in
        // Flutter 3.13+; wait for `paused` to avoid false background triggers.
        break;
      case AppLifecycleState.paused:
        _handleEnterBackground();
        break;
      case AppLifecycleState.resumed:
        _handleResumeForeground();
        break;
      case AppLifecycleState.detached:
        unawaited(_handleForceExit(reason: '应用退出'));
        break;
    }
  }

  void _onNativeLifecycleEvent(String event) {
    if (!mounted || _exiting) return;
    switch (event) {
      case 'task_removed':
      case 'app_terminating':
        unawaited(_handleForceExit(reason: '应用退出'));
        break;
      case 'background_expiring':
        unawaited(
          _handleForceExit(
            reason: '系统后台挂起前断开',
            notifyTitle: '已自动断开远程连接',
            notifyBody: '系统即将挂起后台任务，已自动彻底断开与 $_targetLabel 的连接',
          ),
        );
        break;
      case 'app_backgrounded':
        _handleEnterBackground();
        break;
      case 'app_foregrounded':
        _handleResumeForeground();
        break;
    }
  }

  void _cancelBackgroundTimers() {
    _backgroundGraceTimer?.cancel();
    _backgroundGraceTimer = null;
  }

  void _handleEnterBackground() {
    if (_exiting || _inBackground) return;
    _inBackground = true;
    _releaseHeldHardwareKeys();
    _session.setBackgroundPaused(true);

    if (!_hasLiveSession) return;

    final policy = ref
        .read(appControllerProvider)
        .settings
        .backgroundSessionPolicy;
    final bridge = ref.read(platformBridgeProvider);
    final hostLabel = _targetLabel;

    switch (policy) {
      case BackgroundSessionPolicy.immediate:
        unawaited(
          _exitSession(
            reason: '退回桌面自动断开',
            notifyTitle: '已断开远程连接',
            notifyBody: '退回桌面时已自动彻底断开与 $hostLabel 的连接',
          ),
        );
        break;
      case BackgroundSessionPolicy.grace15s:
        if (PlatformInfo.isAndroid) {
          final secs = widget.backgroundGraceDuration.inSeconds.clamp(1, 300);
          unawaited(
            bridge.showSessionStatusNotification(
              title: 'Osmium 正在后台保持连接',
              body: '$secs 秒后将自动断开与 $hostLabel 的连接 · 点击返回',
              ongoing: true,
            ),
          );
        }
        _backgroundGraceTimer?.cancel();
        _backgroundGraceTimer = Timer(widget.backgroundGraceDuration, () {
          if (!_inBackground || _exiting || !mounted) return;
          if (!_hasLiveSession) {
            unawaited(bridge.cancelSessionStatusNotification());
            return;
          }
          unawaited(
            _exitSession(
              reason: '退回桌面超时自动断开',
              notifyTitle: '已自动断开远程连接',
              notifyBody: '退回桌面超过 15 秒，已彻底断开与 $hostLabel 的连接',
            ),
          );
        });
        break;
      case BackgroundSessionPolicy.keepAlive:
        if (PlatformInfo.isAndroid) {
          unawaited(
            bridge.showSessionStatusNotification(
              title: '正在后台连接 $hostLabel',
              body: '点击返回远程桌面；划掉应用将立即断开',
              ongoing: true,
            ),
          );
        }
        break;
    }
  }

  void _handleResumeForeground() {
    if (!_inBackground) return;
    _inBackground = false;
    _cancelBackgroundTimers();
    unawaited(
      ref.read(platformBridgeProvider).cancelSessionStatusNotification(),
    );
    if (!_exiting) {
      _session.setBackgroundPaused(false);
    }
  }

  Future<void> _handleForceExit({
    required String reason,
    String? notifyTitle,
    String? notifyBody,
  }) async {
    await _exitSession(
      reason: reason,
      notifyTitle: notifyTitle,
      notifyBody: notifyBody,
      immediateRouteRemove: true,
    );
  }

  Future<void> _startConnect() async {
    final app = ref.read(appControllerProvider);
    app.recordConnectionHistory(
      deviceId: widget.request.targetDeviceId,
      deviceName: widget.request.targetDeviceName,
      savedAccessCode: widget.request.sameAccount
          ? ''
          : widget.request.accessCode,
      sameAccount: widget.request.sameAccount,
    );
    String ltoken = app.accountService.currentLtoken;
    final sess = app.accountService.session;
    final skipCloudAuth =
        app.settings.isCustomSignalingServer &&
        !widget.request.sameAccount &&
        !app.accountService.isLoggedIn;
    if (!skipCloudAuth) {
      if (app.accountService.isLoggedIn &&
          (ltoken.isEmpty ||
              sess == null ||
              sess.isLtokenExpiringSoon ||
              !app.signaling.isAccountAuthenticated)) {
        ltoken =
            (await app.refreshLtokenForRemoteConnect()) ??
            app.accountService.currentLtoken;
      } else {
        await app.accountService.ensureAuthenticated();
        ltoken = app.accountService.currentLtoken;
      }
    }
    if (!mounted) return;
    await _session.connect(
      widget.request,
      ltoken: ltoken,
    );
  }

  Future<bool> _solveCaptcha(AccountChallengeInfo challenge) async {
    if (!mounted) return false;
    final result = await Navigator.of(context).push<Map<String, dynamic>>(
      MaterialPageRoute(
        builder: (_) => CaptchaWebViewPage(
          challenge: challenge,
          accountService: ref.read(accountServiceProvider),
        ),
      ),
    );
    return result != null;
  }

  bool _handlePhysicalKeyboard(KeyEvent event) {
    if (!mounted) return false;
    if (_panelOpen ||
        _filePanelOpen ||
        _keyboardMode != KeyboardOverlayMode.none) {
      return false;
    }
    if (_session.phase != SessionPhase.streaming) return false;
    // Do not hijack typing inside any Flutter dialog or inline text field.
    final focusedWidget = FocusManager.instance.primaryFocus?.context?.widget;
    if (focusedWidget is EditableText) return false;

    final settings = ref.read(appControllerProvider).settings;
    final spec = PlatformInfo.mapHardwareKey(
      event,
      mapCmdToCtrl: settings.mapCmdToCtrlOnRemote && PlatformInfo.isApple,
    );
    if (spec == null) return false;

    if (event is KeyDownEvent || event is KeyRepeatEvent) {
      _heldHardwareKeys[event.physicalKey] = spec;
      _session.sendKey(spec, true);
      return true;
    }
    if (event is KeyUpEvent) {
      final held = _heldHardwareKeys.remove(event.physicalKey) ?? spec;
      _session.sendKey(held, false);
      return true;
    }
    return false;
  }

  void _releaseHeldHardwareKeys() {
    if (_heldHardwareKeys.isEmpty) return;
    final entries = _heldHardwareKeys.values.toList(growable: false);
    _heldHardwareKeys.clear();
    for (final spec in entries) {
      _session.sendKey(spec, false);
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _appLifecycleListener?.dispose();
    _appLifecycleListener = null;
    _cancelBackgroundTimers();
    unawaited(_lifecycleSub?.cancel());
    _lifecycleSub = null;
    HardwareKeyboard.instance.removeHandler(_handlePhysicalKeyboard);
    _releaseHeldHardwareKeys();
    _signals.dispose();
    if (widget.sessionControllerForTest == null) {
      _session.dispose();
    }
    super.dispose();
  }

  Future<void> _exitSession({
    String reason = '用户主动断开',
    String? notifyTitle,
    String? notifyBody,
    bool immediateRouteRemove = false,
  }) async {
    if (_exiting) return;
    _exiting = true;
    _cancelBackgroundTimers();
    _releaseHeldHardwareKeys();
    final bridge = ref.read(platformBridgeProvider);
    if (notifyTitle != null && notifyBody != null) {
      unawaited(
        bridge.showSessionStatusNotification(
          title: notifyTitle,
          body: notifyBody,
          ongoing: false,
        ),
      );
    } else {
      unawaited(bridge.cancelSessionStatusNotification());
    }
    await _session.disconnect(reason: reason);
    if (mounted) {
      final nav = Navigator.of(context);
      final myRoute = ModalRoute.of(context);
      if (myRoute != null &&
          myRoute.isActive &&
          (_inBackground || immediateRouteRemove || !myRoute.isCurrent) &&
          nav.canPop()) {
        // While backgrounded, VSync frames are paused by the OS so nav.pop()
        // would stall its transition animation until next foreground launch.
        // removeRoute() removes and disposes the session page immediately.
        nav.removeRoute(myRoute);
      } else if (nav.canPop()) {
        nav.pop();
      }
    }
  }

  void _updateSettings(OsmiumSettings next) {
    ref.read(appControllerProvider).updateSettings(next);
    _session.applySettings(next);
  }

  void _toggleControlMode() {
    final cur = ref.read(appControllerProvider).settings;
    final nextMode = switch (cur.controlMode) {
      ControlMode.directTouch => ControlMode.precisionMouse,
      ControlMode.precisionMouse => ControlMode.gameRelative,
      ControlMode.gameRelative => ControlMode.directTouch,
    };
    _updateSettings(cur.copyWith(controlMode: nextMode));
    _session.showHintToast(switch (nextMode) {
      ControlMode.directTouch => '已切至：屏幕直触模式',
      ControlMode.precisionMouse => '已切至：精准鼠标指针',
      ControlMode.gameRelative => '已切至：360° 游戏相对视角',
    });
  }

  void _openPanel() {
    _releaseHeldHardwareKeys();
    setState(() {
      _keyboardMode = KeyboardOverlayMode.none;
      _filePanelOpen = false;
      _panelOpen = true;
    });
  }

  void _closePanel() {
    if (_panelOpen) setState(() => _panelOpen = false);
  }

  void _openFileTransfer() {
    _releaseHeldHardwareKeys();
    setState(() {
      _keyboardMode = KeyboardOverlayMode.none;
      _panelOpen = false;
      _filePanelOpen = true;
    });
  }

  void _closeFileTransfer() {
    if (_filePanelOpen) setState(() => _filePanelOpen = false);
  }

  void _setKeyboardMode(KeyboardOverlayMode mode) {
    if (mode != KeyboardOverlayMode.none) {
      _releaseHeldHardwareKeys();
    }
    setState(() {
      if (mode != KeyboardOverlayMode.none) {
        _panelOpen = false;
        _filePanelOpen = false;
      }
      _keyboardMode = mode;
    });
    _session.setLocalImeMicPaused(mode == KeyboardOverlayMode.systemIme);
  }

  @override
  Widget build(BuildContext context) {
    final settings = ref.watch(
      appControllerProvider.select((app) => app.settings),
    );

    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) async {
        if (didPop) return;
        if (_filePanelOpen) {
          _closeFileTransfer();
          return;
        }
        if (_panelOpen) {
          _closePanel();
          return;
        }
        if (_keyboardMode != KeyboardOverlayMode.none) {
          _setKeyboardMode(KeyboardOverlayMode.none);
          return;
        }
        await _exitSession();
      },
      child: Scaffold(
        backgroundColor: Colors.black,
        resizeToAvoidBottomInset: false,
        body: SessionView(
          controller: _session,
          signals: _signals,
          settings: settings,
          secureStorage: ref.read(secureStorageProvider),
          targetDeviceId: widget.request.targetDeviceId,
          targetDeviceName: widget.request.targetDeviceName,
          panelOpen: _panelOpen,
          filePanelOpen: _filePanelOpen,
          keyboardMode: _keyboardMode,
          onOpenPanel: _openPanel,
          onClosePanel: _closePanel,
          onOpenFileTransfer: _openFileTransfer,
          onCloseFileTransfer: _closeFileTransfer,
          onToggleControlMode: _toggleControlMode,
          onKeyboardModeChanged: _setKeyboardMode,
          onSettingsChanged: _updateSettings,
          onDisconnect: _exitSession,
          onRetry: _startConnect,
        ),
      ),
    );
  }
}
