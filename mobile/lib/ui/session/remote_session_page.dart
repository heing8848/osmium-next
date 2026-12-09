import 'dart:async';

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
  const RemoteSessionPage({super.key, required this.request});

  final SessionConnectRequest request;

  @override
  ConsumerState<RemoteSessionPage> createState() => _RemoteSessionPageState();
}

class _RemoteSessionPageState extends ConsumerState<RemoteSessionPage> {
  late final RemoteSessionController _session;
  late final SessionSignals _signals;
  bool _panelOpen = false;
  bool _filePanelOpen = false;
  KeyboardOverlayMode _keyboardMode = KeyboardOverlayMode.none;
  final Map<PhysicalKeyboardKey, WinKeySpec> _heldHardwareKeys = {};

  @override
  void initState() {
    super.initState();
    HardwareKeyboard.instance.addHandler(_handlePhysicalKeyboard);
    final app = ref.read(appControllerProvider);
    _session = RemoteSessionController(
      engine: ref.read(osmiumEngineProvider),
      platformBridge: ref.read(platformBridgeProvider),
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
    _signals = SessionSignals(_session);

    scheduleMicrotask(_startConnect);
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
    HardwareKeyboard.instance.removeHandler(_handlePhysicalKeyboard);
    _releaseHeldHardwareKeys();
    _signals.dispose();
    _session.dispose();
    super.dispose();
  }

  Future<void> _exitSession() async {
    await _session.disconnect();
    if (mounted) Navigator.of(context).pop();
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
