import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_miuix/miuix.dart';

import '../../../core/constants/osmium_constants.dart';
import '../../../core/layout/device_form_factor.dart';
import '../../../core/models/host_status.dart';
import '../../../core/models/osmium_settings.dart';
import '../../../core/models/session_scenarios.dart';
import '../../../core/theme/osmium_motion.dart';
import '../../../core/theme/osmium_theme.dart';
import '../../../core/utils/platform_info.dart';
import '../../../services/session/remote_session_controller.dart';
import '../../../services/storage/secure_storage_service.dart';
import 'connect_transition_overlay.dart';
import 'control_panel_sheet.dart';
import 'file_transfer_sheet.dart';
import 'floating_session_bubble.dart';
import 'foldable_workspace_dock.dart';
import 'game_overlay_layer.dart';
import 'osd_capsule.dart';
import 'session_rail.dart';
import 'session_signals.dart';
import 'tablet_session_dock.dart';
import 'touch_control_layer.dart';
import 'virtual_keyboard_overlay.dart';

/// The remote session surface.
///
/// Everything here listens to the one [SessionSignals] value it paints, so a
/// 300 ms stats tick repaints the OSD numbers and the panel's latency pill —
/// never the page, the video texture or the touch layer.
class SessionView extends StatefulWidget {
  static const Key authPromptPillKey = ValueKey('auth-prompt-autofill-pill');

  const SessionView({
    super.key,
    required this.controller,
    required this.signals,
    required this.settings,
    this.secureStorage,
    this.targetDeviceId = '',
    this.targetDeviceName = '',
    required this.panelOpen,
    this.filePanelOpen = false,
    required this.keyboardMode,
    required this.onOpenPanel,
    required this.onClosePanel,
    this.onOpenFileTransfer,
    this.onCloseFileTransfer,
    required this.onToggleControlMode,
    required this.onKeyboardModeChanged,
    required this.onSettingsChanged,
    required this.onDisconnect,
    required this.onRetry,
  });

  final RemoteSessionController controller;
  final SessionSignals signals;
  final OsmiumSettings settings;
  final SecureStorageService? secureStorage;
  final String targetDeviceId;
  final String targetDeviceName;
  final bool panelOpen;
  final bool filePanelOpen;
  final KeyboardOverlayMode keyboardMode;
  final VoidCallback onOpenPanel;
  final VoidCallback onClosePanel;
  final VoidCallback? onOpenFileTransfer;
  final VoidCallback? onCloseFileTransfer;
  final VoidCallback onToggleControlMode;
  final ValueChanged<KeyboardOverlayMode> onKeyboardModeChanged;
  final ValueChanged<OsmiumSettings> onSettingsChanged;
  final VoidCallback onDisconnect;
  final VoidCallback onRetry;

  @override
  State<SessionView> createState() => _SessionViewState();
}

class _SessionViewState extends State<SessionView>
    with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  late final AnimationController _videoReveal;
  final ValueNotifier<double> _keyboardBar = ValueNotifier(0);
  bool _railFolded = false;
  bool _editingGameOverlay = false;
  int _activeTransferCount = 0;

  // 3-form-factor & foldable workspace state (dual-fold tabletop / square /
  // tri-fold 2+1 side wing / manual split dock toggle + 350ms fold debounce).
  bool _foldDockCollapsed = false;
  bool _manualSplitDock = false;
  double _tabletDockOccupiedHeight = 0;
  late FoldDockTab _activeFoldDockTab;
  Timer? _metricsDebounceTimer;

  // Per-device encrypted Windows password / Hello PIN for Lock Screen,
  // Windows Security (CredentialUIBroker.exe), and UAC one-tap autofill.
  PeerWindowsCredential _savedPeerCred = const PeerWindowsCredential();
  String _dismissedAuthPromptKind = '';
  bool _wasHostLockedForAutoUnlock = false;
  bool _autoUnlockAttempted = false;
  bool _sendingCredential = false;

  // Touch Mode smartphone-style auto-keyboard state:
  // Only applies in ControlMode.directTouch (never hijacks precisionMouse), and
  // ONLY raises the keyboard when the user actively taps inside an input box.
  bool _imeRaisedByFocus = false;
  int _lastBlockedOverlaySeq = 0;
  int _lastDirectTouchTapMs = 0;
  Offset? _lastDirectTouchTapNorm;
  HostTextFocus _focusAtTap = HostTextFocus.none;
  Timer? _lowerTimer;
  Timer? _tapFallbackTimer;

  @override
  void initState() {
    super.initState();
    _railFolded = widget.settings.edgeRailFolded;
    _activeFoldDockTab = widget.settings.foldableDefaultDockTab;
    WidgetsBinding.instance.addObserver(this);
    _videoReveal = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 180),
      value: widget.signals.firstFrame.value ? 1 : 0,
    );
    widget.signals.phase.addListener(_onPhaseChanged);
    widget.signals.firstFrame.addListener(_onFirstFrame);
    widget.signals.textFocus.addListener(_onTextFocus);
    widget.signals.hostStatus.addListener(_onAuthPromptSignalChanged);
    widget.signals.appContext.addListener(_onAuthPromptSignalChanged);
    widget.signals.directTransfers.addListener(_onDirectTransfersChanged);
    _activeTransferCount = widget.controller.activeDirectTransferCount;
    _onFirstFrame();
    unawaited(_loadSavedPeerCredential());
  }

  Future<void> _loadSavedPeerCredential() async {
    final storage = widget.secureStorage;
    if (storage == null || widget.targetDeviceId.isEmpty) return;
    final cred = await storage.loadPeerWindowsCredential(widget.targetDeviceId);
    if (!mounted) return;
    setState(() => _savedPeerCred = cred);
    _onAuthPromptSignalChanged();
  }

  String _effectiveAuthPromptKind() {
    final host = widget.signals.hostStatus.value;
    if (host.screenLocked || host.authPromptKind == 'lock_screen') {
      return 'lock_screen';
    }
    if (host.authPromptKind == 'credential_ui') return 'credential_ui';
    if (host.authPromptKind == 'uac') return 'uac';
    if (host.credentialPromptActive) return 'credential_ui';
    // Backwards-compatible fallback for older hosts via foreground exe stream:
    final exe = widget.signals.appContext.value.exe.trim().toLowerCase();
    if (exe == 'credentialuibroker.exe' ||
        exe == 'windows.ui.creddialoghost.exe' ||
        exe == 'authhost.exe') {
      return 'credential_ui';
    }
    if (exe == 'consent.exe') return 'uac';
    if (exe == 'logonui.exe' || exe == 'lockapp.exe') return 'lock_screen';
    return 'none';
  }

  void _onAuthPromptSignalChanged() {
    if (!mounted) return;
    final hostStatus = widget.signals.hostStatus.value;
    if (hostStatus.blockedOverlaySeq > _lastBlockedOverlaySeq &&
        hostStatus.blockedOverlayProcess.isNotEmpty) {
      _lastBlockedOverlaySeq = hostStatus.blockedOverlaySeq;
      widget.controller.showHintToast(
        '被控端透明/防截屏浮窗「${hostStatus.blockedOverlayProcess}」遮挡了该区域点击',
      );
    }
    final kind = _effectiveAuthPromptKind();
    if (kind == 'none') {
      if (_dismissedAuthPromptKind.isNotEmpty) {
        _dismissedAuthPromptKind = '';
      }
      _wasHostLockedForAutoUnlock = false;
      _autoUnlockAttempted = false;
    } else {
      if (_dismissedAuthPromptKind.isNotEmpty &&
          _dismissedAuthPromptKind != kind) {
        _dismissedAuthPromptKind = '';
      }
      if (kind == 'lock_screen') {
        final justLocked = !_wasHostLockedForAutoUnlock;
        _wasHostLockedForAutoUnlock = true;
        if (justLocked &&
            !_autoUnlockAttempted &&
            _savedPeerCred.hasAny &&
            _savedPeerCred.autoUnlockOnLockScreen) {
          _autoUnlockAttempted = true;
          unawaited(_triggerCredentialFill(kind, isAuto: true));
        }
      }
    }
    setState(() {});
  }

  Future<void> _triggerCredentialFill(
    String kind, {
    bool isAuto = false,
  }) async {
    if (_sendingCredential) return;
    final lockScreenPrefersPin =
        widget.signals.hostStatus.value.lockScreenPrefersPin;
    var resolved = _savedPeerCred.resolveSecretForPrompt(
      authPromptKind: kind,
      lockScreenPrefersPin: lockScreenPrefersPin,
    );
    if (resolved.secret.isEmpty) {
      if (isAuto) return;
      final saved = await _showPeerCredentialDialog();
      if (!saved || !mounted) return;
      resolved = _savedPeerCred.resolveSecretForPrompt(
        authPromptKind: kind,
        lockScreenPrefersPin:
            widget.signals.hostStatus.value.lockScreenPrefersPin,
      );
      if (resolved.secret.isEmpty) return;
    }
    if (!mounted) return;
    setState(() => _sendingCredential = true);
    try {
      final isLockScreen = (kind == 'lock_screen');
      final credLabel = resolved.usedPin ? 'PIN' : '密码';
      widget.controller.showHintToast(
        isAuto
            ? '检测到远程锁屏，正在自动输入本地保存的 $credLabel...'
            : (isLockScreen
                  ? '正在一键输入锁屏 $credLabel...'
                  : '正在一键填入 $credLabel...'),
      );
      await widget.controller.sendWindowsCredential(
        secret: resolved.secret,
        wakeLockScreen: isLockScreen,
        pressEnter: true,
        isAuto: isAuto,
      );
    } finally {
      if (mounted) setState(() => _sendingCredential = false);
    }
  }

  Future<bool> _showPeerCredentialDialog() async {
    if (!mounted) return false;
    final pwdCtrl = TextEditingController(text: _savedPeerCred.password);
    final pinCtrl = TextEditingController(text: _savedPeerCred.pin);
    var autoUnlock = _savedPeerCred.hasAny
        ? _savedPeerCred.autoUnlockOnLockScreen
        : false;
    var obscurePwd = true;
    var obscurePin = true;

    final result = await showDialog<String>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDlgState) => AlertDialog(
          backgroundColor: const Color(0xFF151923),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(16),
            side: BorderSide(color: OsmiumColors.sessionGlassBorder),
          ),
          title: Text(
            widget.targetDeviceName.isNotEmpty
                ? '自动密码 / PIN · ${widget.targetDeviceName}'
                : '自动输入密码 / PIN',
            style: const TextStyle(
              color: Colors.white,
              fontSize: 16,
              fontWeight: FontWeight.w700,
            ),
          ),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                TextField(
                  controller: pwdCtrl,
                  obscureText: obscurePwd,
                  style: const TextStyle(color: Colors.white, fontSize: 14),
                  decoration: InputDecoration(
                    labelText: '锁屏密码 / 主密码',
                    labelStyle: TextStyle(
                      color: Colors.white.withValues(alpha: 0.72),
                      fontSize: 12.5,
                    ),
                    hintText: '可选，用于锁屏或 UAC',
                    hintStyle: TextStyle(
                      color: Colors.white.withValues(alpha: 0.35),
                      fontSize: 12.5,
                    ),
                    suffixIcon: IconButton(
                      icon: Icon(
                        obscurePwd
                            ? Icons.visibility_off_outlined
                            : Icons.visibility_outlined,
                        color: Colors.white70,
                        size: 18,
                      ),
                      onPressed: () =>
                          setDlgState(() => obscurePwd = !obscurePwd),
                    ),
                  ),
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: pinCtrl,
                  obscureText: obscurePin,
                  keyboardType: TextInputType.visiblePassword,
                  style: const TextStyle(color: Colors.white, fontSize: 14),
                  decoration: InputDecoration(
                    labelText: 'Windows Hello PIN（Windows 安全性验证）',
                    labelStyle: TextStyle(
                      color: Colors.white.withValues(alpha: 0.72),
                      fontSize: 12.5,
                    ),
                    hintText: '输入系统 PIN 码',
                    hintStyle: TextStyle(
                      color: Colors.white.withValues(alpha: 0.35),
                      fontSize: 12.5,
                    ),
                    suffixIcon: IconButton(
                      icon: Icon(
                        obscurePin
                            ? Icons.visibility_off_outlined
                            : Icons.visibility_outlined,
                        color: Colors.white70,
                        size: 18,
                      ),
                      onPressed: () =>
                          setDlgState(() => obscurePin = !obscurePin),
                    ),
                  ),
                ),
                const SizedBox(height: 12),
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        '检测到锁屏时自动解锁',
                        style: TextStyle(
                          color: Colors.white.withValues(alpha: 0.9),
                          fontSize: 13,
                        ),
                      ),
                    ),
                    Switch(
                      value: autoUnlock,
                      onChanged: (v) => setDlgState(() => autoUnlock = v),
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                Text(
                  '安全说明：仅加密保存在当前${PlatformInfo.deviceShortNoun}本地安全存储，绝不上传服务器；Windows 安全性 / UAC 弹窗始终需你手动点击按钮才会填入。',
                  style: TextStyle(
                    color: Colors.white.withValues(alpha: 0.56),
                    fontSize: 11.5,
                  ),
                ),
              ],
            ),
          ),
          actions: [
            if (_savedPeerCred.hasAny)
              TextButton(
                onPressed: () => Navigator.of(ctx).pop('clear'),
                child: const Text(
                  '清除',
                  style: TextStyle(color: Color(0xFFF87171)),
                ),
              ),
            TextButton(
              onPressed: () => Navigator.of(ctx).pop('cancel'),
              child: const Text('取消', style: TextStyle(color: Colors.white70)),
            ),
            FilledButton(
              onPressed: () => Navigator.of(ctx).pop('save'),
              child: const Text('保存'),
            ),
          ],
        ),
      ),
    );

    final nextPwd = pwdCtrl.text;
    final nextPin = pinCtrl.text;
    pwdCtrl.dispose();
    pinCtrl.dispose();

    if (result == 'clear') {
      if (widget.secureStorage != null && widget.targetDeviceId.isNotEmpty) {
        await widget.secureStorage!.clearPeerWindowsCredential(
          widget.targetDeviceId,
        );
      }
      if (mounted) {
        setState(() => _savedPeerCred = const PeerWindowsCredential());
        widget.controller.showHintToast('已清除本地保存的密码/PIN');
      }
      return false;
    }

    if (result == 'save') {
      final updated = PeerWindowsCredential(
        password: nextPwd,
        pin: nextPin,
        autoUnlockOnLockScreen: autoUnlock,
      );
      if (widget.secureStorage != null && widget.targetDeviceId.isNotEmpty) {
        await widget.secureStorage!.savePeerWindowsCredential(
          widget.targetDeviceId,
          updated,
        );
      }
      if (mounted) {
        setState(() => _savedPeerCred = updated);
        widget.controller.showHintToast(
          updated.hasAny ? '已加密保存到本机' : '未填写内容，已清除保存',
        );
      }
      return updated.hasAny;
    }

    return false;
  }

  void _onDirectTransfersChanged() {
    final next = widget.controller.activeDirectTransferCount;
    if (mounted && next != _activeTransferCount) {
      setState(() => _activeTransferCount = next);
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    super.didChangeAppLifecycleState(state);
    if (state == AppLifecycleState.resumed &&
        widget.settings.sharedClipboardEnabled) {
      unawaited(widget.controller.syncLocalClipboardIfChanged());
    }
  }

  @override
  void didChangeMetrics() {
    super.didChangeMetrics();
    final views = WidgetsBinding.instance.platformDispatcher.views;
    if (views.isEmpty) return;
    final sz = views.first.physicalSize;
    if (sz.width <= 0 || sz.height <= 0) return;
    final isPortrait = sz.height > sz.width;
    // Debounce orientation/fold transitions (350ms) so dual-fold and tri-fold
    // 1->2->3 screen transitions or iPad Stage Manager window drags never spam
    // virtual display reconfigurations or flicker the video surface.
    _metricsDebounceTimer?.cancel();
    _metricsDebounceTimer = Timer(const Duration(milliseconds: 350), () {
      if (!mounted) return;
      widget.controller.onDeviceOrientationChanged(isPortrait);
    });
  }

  @override
  void didUpdateWidget(covariant SessionView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.settings.autoShowIme && !widget.settings.autoShowIme) {
      _lowerTimer?.cancel();
      final wasAutoRaised = _imeRaisedByFocus;
      _imeRaisedByFocus = false;
      if (wasAutoRaised &&
          widget.keyboardMode == KeyboardOverlayMode.systemIme) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted &&
              !widget.settings.autoShowIme &&
              widget.keyboardMode == KeyboardOverlayMode.systemIme) {
            widget.onKeyboardModeChanged(KeyboardOverlayMode.none);
          }
        });
      }
    }
    if ((widget.panelOpen && !oldWidget.panelOpen ||
            widget.filePanelOpen && !oldWidget.filePanelOpen) &&
        _railFolded) {
      _railFolded = false;
      if (widget.settings.edgeRailFolded) {
        widget.onSettingsChanged(
          widget.settings.copyWith(edgeRailFolded: false),
        );
      }
    }
    if (widget.settings.edgeRailFolded != oldWidget.settings.edgeRailFolded) {
      _railFolded = widget.settings.edgeRailFolded;
    }
    if (widget.settings.foldableDefaultDockTab !=
        oldWidget.settings.foldableDefaultDockTab) {
      _activeFoldDockTab = widget.settings.foldableDefaultDockTab;
    }
    if (widget.settings.formFactorOverride !=
        oldWidget.settings.formFactorOverride) {
      _foldDockCollapsed = false;
    }
  }

  @override
  void dispose() {
    _metricsDebounceTimer?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    widget.signals.phase.removeListener(_onPhaseChanged);
    widget.signals.firstFrame.removeListener(_onFirstFrame);
    widget.signals.textFocus.removeListener(_onTextFocus);
    widget.signals.hostStatus.removeListener(_onAuthPromptSignalChanged);
    widget.signals.appContext.removeListener(_onAuthPromptSignalChanged);
    widget.signals.directTransfers.removeListener(_onDirectTransfersChanged);
    _lowerTimer?.cancel();
    _tapFallbackTimer?.cancel();
    _videoReveal.dispose();
    _keyboardBar.dispose();
    super.dispose();
  }

  void _onPhaseChanged() {
    if (mounted) setState(() {});
  }

  void _setRailFolded(bool folded) {
    if (folded && widget.panelOpen) widget.onClosePanel();
    if (folded && widget.filePanelOpen) widget.onCloseFileTransfer?.call();
    if (_railFolded == folded) return;
    setState(() {
      _railFolded = folded;
    });
    if (widget.settings.edgeRailFolded != folded) {
      widget.onSettingsChanged(widget.settings.copyWith(edgeRailFolded: folded));
    }
  }

  void _onFirstFrame() {
    if (!mounted || !widget.signals.firstFrame.value) return;
    if (_videoReveal.value >= 1) return;
    if (OsmiumMotion.reduced(context)) {
      _videoReveal.value = 1;
    } else {
      _videoReveal.forward();
    }
  }

  bool get _touchAutoImeEnabled =>
      widget.settings.autoShowIme &&
      widget.settings.controlMode == ControlMode.directTouch &&
      !widget.signals.hostStatus.value.smartFullscreenEngaged;

  KeyboardOverlayMode get _preferredKeyboardOverlayMode =>
      widget.settings.preferredKeyboardType == PreferredKeyboardType.pcVirtual
          ? KeyboardOverlayMode.pcFull
          : KeyboardOverlayMode.systemIme;

  void _togglePreferredKeyboard() {
    _setKeyboardMode(
      widget.keyboardMode == KeyboardOverlayMode.none
          ? _preferredKeyboardOverlayMode
          : KeyboardOverlayMode.none,
    );
  }

  void _setPreferredKeyboardType(
    PreferredKeyboardType next, {
    bool syncActiveKeyboard = true,
  }) {
    if (widget.settings.preferredKeyboardType != next) {
      widget.onSettingsChanged(
        widget.settings.copyWith(preferredKeyboardType: next),
      );
    }
    widget.controller.showHintToast(
      next == PreferredKeyboardType.pcVirtual
          ? '默认键盘已切至：电脑键盘（虚拟 PC 全键盘）'
          : '默认键盘已切至：${PlatformInfo.systemKeyboardFullLabel}',
    );
    if (syncActiveKeyboard && widget.keyboardMode != KeyboardOverlayMode.none) {
      _setKeyboardMode(
        next == PreferredKeyboardType.pcVirtual
            ? KeyboardOverlayMode.pcFull
            : KeyboardOverlayMode.systemIme,
      );
    }
  }

  /// Returns true when a normalized tap [tapNorm] actually hits the input area
  /// described by [focus]. Protects against apps (e.g. Antigravity, Codex,
  /// WeChat, browser chats) that keep a blinking caret at the bottom of the
  /// screen even when the user taps/operates elsewhere on screen.
  static bool _tapMatchesInputArea(Offset tapNorm, HostTextFocus focus) {
    final rect = focus.caret;
    if (rect == null) return false;
    const padY = 0.095;
    if (tapNorm.dy < rect.top - padY || tapNorm.dy > rect.bottom + padY) {
      return false;
    }
    if (rect.width >= 0.06) {
      const padX = 0.06;
      if (tapNorm.dx < rect.left - padX || tapNorm.dx > rect.right + padX) {
        return false;
      }
    }
    return true;
  }

  void _onDirectTouchTap(Offset norm) {
    if (!mounted || !_touchAutoImeEnabled) return;
    if (widget.panelOpen ||
        widget.signals.phase.value != SessionPhase.streaming) {
      return;
    }
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    _lastDirectTouchTapMs = nowMs;
    _lastDirectTouchTapNorm = norm;
    _focusAtTap = widget.signals.textFocus.value;
    _tapFallbackTimer?.cancel();

    final wasKeyboardOpen = widget.keyboardMode != KeyboardOverlayMode.none;
    _tapFallbackTimer = Timer(const Duration(milliseconds: 260), () {
      if (!mounted || !_touchAutoImeEnabled) return;
      if (widget.panelOpen ||
          widget.signals.phase.value != SessionPhase.streaming) {
        return;
      }
      final focus = widget.signals.textFocus.value;
      final hitFocusedInput =
          focus.active && _tapMatchesInputArea(norm, focus);
      final freshlyFocused =
          focus.active &&
          !_focusAtTap.active &&
          (focus.caret == null || _tapMatchesInputArea(norm, focus));

      if (wasKeyboardOpen &&
          widget.keyboardMode != KeyboardOverlayMode.none) {
        final tappedOutsideExistingRect =
            focus.caret != null && !_tapMatchesInputArea(norm, focus);
        if (!focus.active || tappedOutsideExistingRect) {
          _lowerTimer?.cancel();
          _imeRaisedByFocus = false;
          widget.onKeyboardModeChanged(KeyboardOverlayMode.none);
        }
      } else if (!wasKeyboardOpen &&
          widget.keyboardMode == KeyboardOverlayMode.none &&
          (hitFocusedInput || freshlyFocused)) {
        _imeRaisedByFocus = true;
        widget.onKeyboardModeChanged(_preferredKeyboardOverlayMode);
      }
    });
  }

  /// Smartphone-style auto-keyboard in Touch Mode:
  /// - ONLY raises the user's preferred keyboard (Phone IME or Virtual PC Keyboard)
  ///   when actively tapping inside an editable input box.
  /// - Tapping outside an editable field immediately lowers the keyboard and
  ///   restores the full-screen viewport.
  /// - In Mouse Mode (`precisionMouse`), keyboard open/close stays fully manual.
  void _onTextFocus() {
    if (!mounted || !_touchAutoImeEnabled) return;
    final focus = widget.signals.textFocus.value;
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final recentTap = (nowMs - _lastDirectTouchTapMs) <= 650;
    final tapNorm = _lastDirectTouchTapNorm;

    if (focus.active) {
      _lowerTimer?.cancel();
      // Never auto-raise keyboard without an explicit recent user tap.
      if (!recentTap || tapNorm == null) return;

      final hasCaretRect = focus.caret != null;
      final caretMatchesTap =
          hasCaretRect && _tapMatchesInputArea(tapNorm, focus);

      // Even if a remote app kept focus on a bottom blinking input box (e.g.
      // older host without click hit-test), tapping far away from that input
      // MUST dismiss an open keyboard and MUST NOT re-open a closed keyboard.
      if (hasCaretRect && !caretMatchesTap) {
        if (widget.keyboardMode != KeyboardOverlayMode.none) {
          _tapFallbackTimer?.cancel();
          _imeRaisedByFocus = false;
          widget.onKeyboardModeChanged(KeyboardOverlayMode.none);
        }
        return;
      }

      final allowRaise =
          caretMatchesTap ||
          !_focusAtTap.active ||
          focus.serial != _focusAtTap.serial;
      if (!allowRaise) return;

      if (widget.keyboardMode != KeyboardOverlayMode.none ||
          widget.panelOpen ||
          widget.signals.phase.value != SessionPhase.streaming) {
        if (widget.keyboardMode != KeyboardOverlayMode.none) {
          _tapFallbackTimer?.cancel();
        }
        return;
      }
      _tapFallbackTimer?.cancel();
      _imeRaisedByFocus = true;
      widget.onKeyboardModeChanged(_preferredKeyboardOverlayMode);
    } else if (recentTap &&
        widget.keyboardMode != KeyboardOverlayMode.none) {
      _tapFallbackTimer?.cancel();
      _lowerTimer?.cancel();
      _imeRaisedByFocus = false;
      widget.onKeyboardModeChanged(KeyboardOverlayMode.none);
    } else if (_imeRaisedByFocus) {
      _lowerTimer?.cancel();
      _lowerTimer = Timer(const Duration(milliseconds: 240), () {
        if (!mounted || !_imeRaisedByFocus) return;
        _imeRaisedByFocus = false;
        if (widget.keyboardMode != KeyboardOverlayMode.none) {
          widget.onKeyboardModeChanged(KeyboardOverlayMode.none);
        }
      });
    }
  }

  void _setKeyboardMode(KeyboardOverlayMode mode) {
    _lowerTimer?.cancel();
    _tapFallbackTimer?.cancel();
    _imeRaisedByFocus = false;
    if (mode != KeyboardOverlayMode.none && widget.panelOpen) {
      widget.onClosePanel();
    }
    widget.onKeyboardModeChanged(mode);
  }

  void _cycleOsdLevel() {
    final next = switch (widget.settings.osdLevel) {
      OsdLevel.compact => OsdLevel.standard,
      OsdLevel.standard => OsdLevel.detailed,
      OsdLevel.detailed || OsdLevel.off => OsdLevel.compact,
    };
    OsmiumHaptics.selection();
    widget.onSettingsChanged(widget.settings.copyWith(osdLevel: next));
  }

  @override
  Widget build(BuildContext context) {
    final settings = widget.settings;
    final size = MediaQuery.sizeOf(context);
    final pad = MediaQuery.paddingOf(context);
    final isLandscape = size.width > size.height;
    final phase = widget.signals.phase.value;
    final layout = DeviceLayoutResolver.of(
      context,
      override: settings.formFactorOverride,
      autoTabletopDock: settings.foldableAutoTabletopDock,
      squareBottomDock: settings.foldableSquareBottomDock,
      dockCollapsedByUser: _foldDockCollapsed,
      manualDockExpanded: _manualSplitDock,
    );
    final splitDockVisible =
        layout.isSplitDockActive &&
        phase == SessionPhase.streaming &&
        widget.keyboardMode == KeyboardOverlayMode.none;
    final useEdgeRail =
        settings.toolbarLayoutStyle == ToolbarLayoutStyle.edgeRail &&
        !splitDockVisible;
    final controlsVisible =
        phase == SessionPhase.streaming &&
        widget.keyboardMode == KeyboardOverlayMode.none;
    final railVisible = useEdgeRail && controlsVisible;
    final railExpanded = railVisible && !_railFolded;
    final railW = layout.ui.sessionRailWidth;
    final railH = layout.ui.sessionRailPortraitHeight;
    final railRightInset = railExpanded && isLandscape ? railW : 0.0;
    final railBottomInset = railExpanded && !isLandscape ? railH : 0.0;
    final railExtent = railExpanded
        ? (isLandscape ? railW + pad.right : railH + pad.bottom)
        : 0.0;
    final primaryRect = splitDockVisible
        ? layout.primaryViewportRect
        : Rect.fromLTRB(
            0,
            0,
            math.max(1.0, size.width - (isLandscape ? railExtent : 0)),
            math.max(1.0, size.height - (isLandscape ? 0 : railExtent)),
          );
    final tabletDockVisible =
        layout.supportsTabletSessionDock &&
        settings.tabletShortcutBarEnabled &&
        controlsVisible &&
        !splitDockVisible &&
        !_editingGameOverlay;
    final effectiveTabletPlacement =
        TabletSessionDock.resolveEffectivePlacement(layout, settings);
    final tabletSideThumbActive =
        tabletDockVisible &&
        effectiveTabletPlacement != TabletDockPlacement.topBar;
    final topDockClearance =
        tabletDockVisible &&
            effectiveTabletPlacement == TabletDockPlacement.topBar
        ? (_tabletDockOccupiedHeight > 0
            ? _tabletDockOccupiedHeight + 8
            : layout.ui.tabletDockHeight + 16)
        : 0.0;

    // The session glass is always dark; Miuix switches, sliders and glass
    // rows must draw for it whatever the app theme is.
    return MiuixTheme(
      data: MiuixTheme.of(
        context,
      ).copyWith(colors: OsmiumTheme.darkColors(), brightness: Brightness.dark),
      child: Stack(
        fit: StackFit.expand,
        children: [
          // The video and its gesture surface occupy the primary pane (strictly
          // clear of fold creases and any active foldable auxiliary dock).
          Positioned.fromRect(
            rect: primaryRect,
            child: MediaQuery.removePadding(
              context: context,
              removeRight: railRightInset > 0 ||
                  (splitDockVisible &&
                      layout.dockPlacement == FoldDockPlacement.right),
              removeLeft: splitDockVisible &&
                  layout.dockPlacement == FoldDockPlacement.left,
              removeBottom: railBottomInset > 0 ||
                  (splitDockVisible &&
                      layout.dockPlacement == FoldDockPlacement.bottom),
              child: ClipRect(
                child: TouchControlLayer(
                  controller: widget.controller,
                  signals: widget.signals,
                  videoReveal: _videoReveal,
                  controlMode: settings.controlMode,
                  nativeWindowsTouch: settings.nativeWindowsTouch,
                  directTouchDragMode: settings.directTouchDragMode,
                  autoGameDirectTouch: settings.autoGameDirectTouch,
                  autoSwitchScenario: settings.autoSwitchScenario,
                  manualScenarioId: settings.manualScenarioId,
                  appScenarioMappings: settings.appScenarioMappings,
                  gameOverlayEnabled: settings.gameOverlayEnabled,
                  autoGameRelative: settings.autoGameRelativeMouse,
                  onExitGameRelative: () => widget.onSettingsChanged(
                    settings.copyWith(controlMode: ControlMode.precisionMouse),
                  ),
                  sensitivity: settings.cursorSensitivity,
                  scrollSensitivity: settings.scrollSensitivity,
                  reverseScrollDirection: settings.reverseScrollDirection,
                  magnifierEnabled: settings.precisionMagnifierEnabled,
                  pinchZoomEnabled: settings.pinchZoomEnabled,
                  enableHaptics: settings.enableHaptics,
                  onUserInteraction: () {},
                  onDirectTouchTap: _onDirectTouchTap,
                  keyboardBar: _keyboardBar,
                  keyboardOpen: widget.keyboardMode != KeyboardOverlayMode.none,
                  showBottomDock: useEdgeRail,
                  showPrecisionMousePad:
                      settings.showPrecisionMousePad && !splitDockVisible,
                  mousePadCollapsed: settings.mousePadCollapsed,
                  onMousePadCollapsedChanged: (collapsed) =>
                      widget.onSettingsChanged(
                        settings.copyWith(mousePadCollapsed: collapsed),
                      ),
                  mousePadAlignment: Alignment(
                    settings.mousePadAlignX,
                    settings.mousePadAlignY,
                  ),
                  onMousePadAlignmentChanged: (align) =>
                      widget.onSettingsChanged(
                        settings.copyWith(
                          mousePadAlignX: align.x,
                          mousePadAlignY: align.y,
                        ),
                      ),
                  topOverlayInset: topDockClearance,
                  layout: layout,
                ),
              ),
            ),
          ),

          // Fold hinge / crease visual divider (guarantees zero overlap)
          if (splitDockVisible && layout.activeHingeRect != null)
            Positioned.fromRect(
              rect: layout.activeHingeRect!,
              child: Container(
                key: const ValueKey<String>('foldableHingeDivider'),
                color: const Color(0xFF05070B),
                alignment: Alignment.center,
                child: Container(
                  width: layout.dockPlacement == FoldDockPlacement.bottom
                      ? 44
                      : 2,
                  height: layout.dockPlacement == FoldDockPlacement.bottom
                      ? 2
                      : 44,
                  decoration: BoxDecoration(
                    color: Colors.white.withValues(alpha: 0.22),
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
              ),
            ),

          // Dedicated Dual-Fold / Tri-Fold Auxiliary Workspace Dock
          if (splitDockVisible)
            Positioned.fromRect(
              rect: layout.dockViewportRect,
              child: FoldableWorkspaceDock(
                controller: widget.controller,
                signals: widget.signals,
                settings: settings,
                layout: layout,
                activeTab: _activeFoldDockTab,
                onTabChanged: (tab) {
                  setState(() => _activeFoldDockTab = tab);
                  widget.onSettingsChanged(
                    settings.copyWith(foldableDefaultDockTab: tab),
                  );
                },
                onCollapse: () {
                  setState(() {
                    _foldDockCollapsed = true;
                    _manualSplitDock = false;
                  });
                },
                onOpenSystemIme: () =>
                    _setKeyboardMode(KeyboardOverlayMode.systemIme),
              ),
            ),

          // Restore pill when user manually collapsed a foldable dock
          if (controlsVisible &&
              !splitDockVisible &&
              _foldDockCollapsed &&
              (layout.isFoldable ||
                  settings.formFactorOverride ==
                      FormFactorOverride.foldableDualTabletop ||
                  settings.formFactorOverride ==
                      FormFactorOverride.foldableTriSplit))
            Positioned(
              bottom: pad.bottom + 14,
              left: 0,
              right: 0,
              child: Center(
                child: GestureDetector(
                  key: const ValueKey<String>('foldableDockRestorePill'),
                  onTap: () => setState(() => _foldDockCollapsed = false),
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 14,
                      vertical: 7,
                    ),
                    decoration: BoxDecoration(
                      color: const Color(0xD9121620),
                      borderRadius: BorderRadius.circular(18),
                      border: Border.all(
                        color: const Color(0xFF2B6DF8).withValues(alpha: 0.45),
                      ),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const Icon(
                          Icons.keyboard_arrow_up_rounded,
                          size: 16,
                          color: Color(0xFF93B8FF),
                        ),
                        const SizedBox(width: 4),
                        Text(
                          '展开${layout.dockHeaderLabel}',
                          style: const TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                            color: Colors.white,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),

          // Ergonomic iPad / Tablet Side Thumb Wings (or Top Bar on macOS / desktop stand)
          if (tabletDockVisible)
            TabletSessionDock(
              controller: widget.controller,
              signals: widget.signals,
              settings: settings,
              layout: layout,
              keyboardMode: widget.keyboardMode,
              splitDockExpanded: splitDockVisible,
              activeTransferCount: _activeTransferCount,
              onToggleControlMode: widget.onToggleControlMode,
              onToggleKeyboard: _togglePreferredKeyboard,
              onSwitchPreferredKeyboard: () => _setPreferredKeyboardType(
                settings.preferredKeyboardType == PreferredKeyboardType.pcVirtual
                    ? PreferredKeyboardType.systemIme
                    : PreferredKeyboardType.pcVirtual,
              ),
              onToggleSplitDock: () {
                setState(() {
                  _foldDockCollapsed = false;
                  _manualSplitDock = !_manualSplitDock;
                });
              },
              onOpenFiles: () => widget.onOpenFileTransfer?.call(),
              onToggleMic: () => widget.onSettingsChanged(
                settings.copyWith(enableVirtualMic: !settings.enableVirtualMic),
              ),
              onTogglePrivacyScreen: () {
                final next = !settings.autoPrivacyScreen;
                widget.onSettingsChanged(
                  settings.copyWith(autoPrivacyScreen: next),
                );
                widget.controller.sendSystemAction(next ? 6 : 7);
              },
              onOpenControlPanel: widget.onOpenPanel,
              onSelectProjectionMode: (mode) {
                final next = settings.copyWith(
                  enableVirtualDisplay: true,
                  virtualDisplayProjectionMode: mode,
                );
                widget.onSettingsChanged(next);
                widget.controller.applySettings(next);
                widget.controller.configureVirtualDisplay(
                  enabled: true,
                  projectionMode: mode,
                );
              },
              onSettingsChanged: widget.onSettingsChanged,
              onOccupiedHeightChanged: (h) {
                if (mounted && (h - _tabletDockOccupiedHeight).abs() > 0.5) {
                  setState(() => _tabletDockOccupiedHeight = h);
                }
              },
            ),

          // UU-style floating virtual gaming controls (WASD joystick + action buttons)
          Positioned.fromRect(
            rect: primaryRect,
            child: GameOverlayLayer(
              visible:
                  controlsVisible &&
                  settings.gameOverlayEnabled &&
                  !widget.panelOpen &&
                  !widget.filePanelOpen,
              editing: _editingGameOverlay,
              controller: widget.controller,
              settings: settings,
              onSettingsChanged: widget.onSettingsChanged,
              onEditingChanged: (v) {
                if (mounted) setState(() => _editingGameOverlay = v);
              },
            ),
          ),

          // Draggable OSD telemetry capsule, avoiding the docked rail.
          // Unmounted completely when OSD is off or not streaming so zero
          // hidden GestureDetector layer can ever absorb touches.
          if (phase == SessionPhase.streaming &&
              settings.osdLevel != OsdLevel.off)
            _DraggableOsd(
              keyboardBar: _keyboardBar,
              initialAlignment: Alignment(settings.osdAlignX, settings.osdAlignY),
              onAlignmentChanged: (align) => widget.onSettingsChanged(
                settings.copyWith(osdAlignX: align.x, osdAlignY: align.y),
              ),
              rightInset: railRightInset,
              // Clear the docked bottom rail (portrait) and precision mouse dock.
              bottomInset:
                  railBottomInset +
                  (useEdgeRail &&
                          settings.controlMode == ControlMode.precisionMouse
                      ? 52
                      : 0),
              onTap: _cycleOsdLevel,
              child: RepaintBoundary(
                child: _OsdHost(
                  signals: widget.signals,
                  level: settings.osdLevel,
                ),
              ),
            ),

          // Frosted control panel docked flush beside/above the primary rail
          RepaintBoundary(
            child: ControlPanelSheet(
              controller: widget.controller,
              signals: widget.signals,
              settings: settings,
              railInset: railExtent,
              visible: widget.panelOpen,
              onSettingsChanged: widget.onSettingsChanged,
              onOpenKeyboard: _setKeyboardMode,
              onOpenFileTransfer: widget.onOpenFileTransfer,
              onSendSavedPassword: () {
                final kind = _effectiveAuthPromptKind();
                unawaited(
                  _triggerCredentialFill(
                    kind == 'none' ? 'credential_ui' : kind,
                  ),
                );
              },
              onOpenPasswordSettings: () =>
                  unawaited(_showPeerCredentialDialog()),
              onClose: widget.onClosePanel,
              onDisconnect: widget.onDisconnect,
            ),
          ),

          // Multi-threaded file & folder transfer sheet
          RepaintBoundary(
            child: FileTransferSheet(
              controller: widget.controller,
              signals: widget.signals,
              railInset: railExtent,
              visible: widget.filePanelOpen,
              onClose: () => widget.onCloseFileTransfer?.call(),
            ),
          ),

          // Draggable scenario-aware floating bubble / pill (phones, foldables, or classic top-bar tablets)
          if (!useEdgeRail && !tabletSideThumbActive)
            FloatingSessionBubble(
              visible: controlsVisible && !_editingGameOverlay,
              controller: widget.controller,
              signals: widget.signals,
              settings: settings,
              keyboardBar: _keyboardBar,
              panelOpen: widget.panelOpen,
              filePanelOpen: widget.filePanelOpen,
              activeTransferCount: _activeTransferCount,
              onOpenPanel: widget.onOpenPanel,
              onClosePanel: widget.onClosePanel,
              onOpenFileTransfer: widget.onOpenFileTransfer,
              onCloseFileTransfer: widget.onCloseFileTransfer,
              onToggleControlMode: widget.onToggleControlMode,
              onOpenKeyboard: _setKeyboardMode,
              onSettingsChanged: widget.onSettingsChanged,
              onEditGameOverlay: () {
                if (mounted) setState(() => _editingGameOverlay = true);
              },
            ),

          // Classic docked primary action rail (only when edgeRail layout selected)
          if (useEdgeRail)
            SessionRail(
            visible: railVisible,
            folded: _railFolded,
            onFoldChanged: _setRailFolded,
            layout: layout,
            actions: [
              SessionRailAction(
                icon: Icons.tune_rounded,
                label: '操作',
                active: widget.panelOpen,
                onTap: widget.panelOpen
                    ? widget.onClosePanel
                    : widget.onOpenPanel,
              ),
              SessionRailAction(
                icon: Icons.folder_copy_outlined,
                label: _activeTransferCount > 0
                    ? '文件($_activeTransferCount)'
                    : '文件',
                active: widget.filePanelOpen || _activeTransferCount > 0,
                onTap: () {
                  if (widget.filePanelOpen) {
                    widget.onCloseFileTransfer?.call();
                  } else {
                    widget.onOpenFileTransfer?.call();
                  }
                },
              ),
              SessionRailAction(
                icon: Icons.keyboard_alt_outlined,
                label: '键盘',
                active: widget.keyboardMode != KeyboardOverlayMode.none,
                onTap: _togglePreferredKeyboard,
              ),
              SessionRailAction(
                icon: settings.controlMode == ControlMode.gameRelative
                    ? Icons.sports_esports_rounded
                    : Icons.near_me_rounded,
                label: switch (settings.controlMode) {
                  ControlMode.gameRelative => '视角',
                  ControlMode.precisionMouse => '鼠标',
                  ControlMode.directTouch => '触控',
                },
                active: settings.controlMode != ControlMode.directTouch,
                onTap: widget.onToggleControlMode,
              ),
              SessionRailAction(
                icon: Icons.desktop_windows_outlined,
                label: '桌面',
                onTap: () => widget.controller.sendCombo([
                  WinKeys.lWin,
                  WinKeys.byLabel['D']!,
                ]),
              ),
              SessionRailAction(
                icon: Icons.grid_view_rounded,
                label: '多任务',
                onTap: () => widget.controller.sendCombo([
                  WinKeys.lWin,
                  WinKeys.tab,
                ]),
              ),
            ],
          ),

          // Keyboard overlay (adaptive PC keyboard + hold/repeat + arrows/numpad/touchpad + voice + system IME)
          VirtualKeyboardOverlay(
            mode: widget.keyboardMode,
            opacity: settings.keyboardOpacity,
            controller: widget.controller,
            signals: widget.signals,
            onModeChanged: _setKeyboardMode,
            customCombos: settings.effectiveKeyCombos,
            onCustomCombosChanged: (next) => widget.onSettingsChanged(
              settings.copyWith(customKeyCombos: next),
            ),
            visibleHeight: _keyboardBar,
            layout: layout,
            preferredKeyboardType: settings.preferredKeyboardType,
            onPreferredKeyboardTypeChanged: (next) =>
                _setPreferredKeyboardType(next, syncActiveKeyboard: false),
          ),

          // Staged connection transition & error recovery overlay
          RepaintBoundary(
            child: ConnectTransitionOverlay(
              signals: widget.signals,
              onCancel: widget.onDisconnect,
              onRetry: widget.onRetry,
            ),
          ),

          // Floating one-tap Windows Lock Screen / Windows Security PIN / UAC autofill button
          if (phase == SessionPhase.streaming &&
              _effectiveAuthPromptKind() != 'none' &&
              _dismissedAuthPromptKind != _effectiveAuthPromptKind())
            Positioned(
              top: pad.top + 10 + topDockClearance,
              left: 16,
              right: 16,
              child: Center(
                child: _AuthPromptAutofillPill(
                  key: SessionView.authPromptPillKey,
                  kind: _effectiveAuthPromptKind(),
                  hasSavedSecret: _savedPeerCred.hasAny,
                  willUsePin: _savedPeerCred
                      .resolveSecretForPrompt(
                        authPromptKind: _effectiveAuthPromptKind(),
                        lockScreenPrefersPin:
                            widget.signals.hostStatus.value.lockScreenPrefersPin,
                      )
                      .usedPin,
                  busy: _sendingCredential,
                  onFillTap: () =>
                      unawaited(_triggerCredentialFill(_effectiveAuthPromptKind())),
                  onSettingsTap: () => unawaited(_showPeerCredentialDialog()),
                  onDismissTap: () => setState(
                    () => _dismissedAuthPromptKind = _effectiveAuthPromptKind(),
                  ),
                ),
              ),
            ),

          // Floating status toast pill (strictly non-interactive so toasts never eat touches)
          Positioned(
            top: pad.top + (topDockClearance > 0 ? topDockClearance + 10 : 54),
            left: 0,
            right: 0,
            child: IgnorePointer(
              ignoring: true,
              child: RepaintBoundary(child: _ToastHost(signals: widget.signals)),
            ),
          ),
        ],
      ),
    );
  }
}

/// Lets the OSD be dragged anywhere inside the safe area. The spot is kept as
/// an [Alignment], so it stays put across rotations and a capsule that grows
/// stays pinned to the edge it sits on. While a keyboard is up the capsule
/// rides above it, then settles back.
class _DraggableOsd extends StatefulWidget {
  const _DraggableOsd({
    required this.keyboardBar,
    required this.initialAlignment,
    required this.onAlignmentChanged,
    required this.rightInset,
    required this.bottomInset,
    required this.onTap,
    required this.child,
  });

  /// Visible height of the keyboard bar above the system IME.
  final ValueListenable<double> keyboardBar;
  final Alignment initialAlignment;
  final ValueChanged<Alignment> onAlignmentChanged;
  final double rightInset;
  final double bottomInset;
  final VoidCallback onTap;
  final Widget child;

  @override
  State<_DraggableOsd> createState() => _DraggableOsdState();
}

class _DraggableOsdState extends State<_DraggableOsd> {
  late Alignment _alignment;
  final GlobalKey _capsuleKey = GlobalKey();

  @override
  void initState() {
    super.initState();
    _alignment = widget.initialAlignment;
  }

  @override
  void didUpdateWidget(covariant _DraggableOsd oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.initialAlignment != oldWidget.initialAlignment) {
      _alignment = widget.initialAlignment;
    }
  }

  void _drag(DragUpdateDetails d, BoxConstraints area, double covered) {
    final box = _capsuleKey.currentContext?.findRenderObject() as RenderBox?;
    final size = box?.size ?? Size.zero;
    final freeW = area.maxWidth - size.width;
    final freeH = area.maxHeight - size.height;
    // Never park it under the keyboard, or dragging back up hits a dead zone.
    final maxY = freeH > 0 ? (1 - 2 * covered / freeH).clamp(-1.0, 1.0) : 1.0;
    setState(() {
      _alignment = Alignment(
        freeW > 0
            ? (_alignment.x + d.delta.dx * 2 / freeW).clamp(-1.0, 1.0)
            : _alignment.x,
        freeH > 0
            ? (_alignment.y + d.delta.dy * 2 / freeH).clamp(-1.0, maxY)
            : _alignment.y,
      );
    });
  }

  @override
  Widget build(BuildContext context) {
    final pad = MediaQuery.paddingOf(context);
    final ime = MediaQuery.viewInsetsOf(context).bottom;
    final right = pad.right + 14 + widget.rightInset;
    final bottom = pad.bottom + 14 + widget.bottomInset;
    return Positioned.fill(
      child: AnimatedPadding(
        duration: OsmiumMotion.durationOr(context, OsmiumMotion.small),
        curve: Curves.easeOutCubic,
        padding: EdgeInsets.fromLTRB(pad.left + 14, pad.top + 10, right, bottom),
        child: ValueListenableBuilder<double>(
          valueListenable: widget.keyboardBar,
          builder: (context, bar, capsule) {
            final keyboard = ime + bar;
            // How far the keyboard (plus a 10dp gap) reaches into the area.
            final covered = keyboard > 0
                ? math.max(0.0, keyboard + 10 - bottom)
                : 0.0;
            return LayoutBuilder(
              builder: (context, area) => CustomSingleChildLayout(
                delegate: _OsdLayout(_alignment, covered),
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: widget.onTap,
                  onPanUpdate: (d) => _drag(d, area, covered),
                  onPanEnd: (_) => widget.onAlignmentChanged(_alignment),
                  child: capsule,
                ),
              ),
            );
          },
          child: KeyedSubtree(key: _capsuleKey, child: widget.child),
        ),
      ),
    );
  }
}

/// Places the capsule at its [alignment], lifted clear of the bottom
/// [covered] strip.
class _OsdLayout extends SingleChildLayoutDelegate {
  const _OsdLayout(this.alignment, this.covered);

  final Alignment alignment;
  final double covered;

  @override
  BoxConstraints getConstraintsForChild(BoxConstraints constraints) =>
      constraints.loosen();

  @override
  Offset getPositionForChild(Size size, Size childSize) {
    final freeW = math.max(0.0, size.width - childSize.width);
    final freeH = math.max(0.0, size.height - childSize.height);
    final top = math.min((alignment.y + 1) / 2 * freeH, freeH - covered);
    return Offset((alignment.x + 1) / 2 * freeW, math.max(0.0, top));
  }

  @override
  bool shouldRelayout(_OsdLayout oldDelegate) =>
      oldDelegate.alignment != alignment || oldDelegate.covered != covered;
}

class _OsdHost extends StatelessWidget {
  const _OsdHost({required this.signals, required this.level});

  final SessionSignals signals;
  final OsdLevel level;

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<SessionPhase>(
      valueListenable: signals.phase,
      builder: (context, phase, _) {
        final show = phase == SessionPhase.streaming;
        return AnimatedSwitcher(
          duration: OsmiumMotion.durationOr(context, OsmiumMotion.small),
          switchInCurve: Curves.easeOutCubic,
          switchOutCurve: Curves.easeInCubic,
          transitionBuilder: (child, animation) => FadeTransition(
            opacity: animation,
            child: ScaleTransition(
              scale: Tween<double>(begin: 0.9, end: 1).animate(animation),
              child: child,
            ),
          ),
          child: show
              ? ValueListenableBuilder<SessionStatsSnapshot>(
                  key: const ValueKey('osd'),
                  valueListenable: signals.stats,
                  builder: (context, stats, _) =>
                      OsdCapsule(level: level, stats: stats),
                )
              : const SizedBox.shrink(key: ValueKey('osd-empty')),
        );
      },
    );
  }
}

class _ToastHost extends StatelessWidget {
  const _ToastHost({required this.signals});

  final SessionSignals signals;

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<String?>(
      valueListenable: signals.toast,
      builder: (context, message, _) {
        return AnimatedSwitcher(
          duration: OsmiumMotion.durationOr(context, OsmiumMotion.small),
          switchInCurve: Curves.easeOutCubic,
          switchOutCurve: Curves.easeInCubic,
          transitionBuilder: (child, animation) => FadeTransition(
            opacity: animation,
            child: SlideTransition(
              position: Tween<Offset>(
                begin: const Offset(0, -0.4),
                end: Offset.zero,
              ).animate(animation),
              child: child,
            ),
          ),
          child: message == null
              ? const SizedBox.shrink(key: ValueKey('toast-empty'))
              : Center(
                  key: ValueKey(message),
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(8),
                    child: BackdropFilter(
                      filter: OsmiumGlass.filter(16),
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 6,
                        ),
                        decoration: BoxDecoration(
                          color: const Color(0x800E121B),
                          borderRadius: BorderRadius.circular(8),
                          border: Border.all(
                            color: OsmiumColors.sessionGlassBorder,
                            width: 0.75,
                          ),
                        ),
                        child: Text(
                          message,
                          style: const TextStyle(
                            fontFamily: OsmiumTheme.fontFamily,
                            fontSize: 12.5,
                            fontWeight: FontWeight.w500,
                            color: Colors.white,
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
        );
      },
    );
  }
}

class _AuthPromptAutofillPill extends StatelessWidget {
  const _AuthPromptAutofillPill({
    super.key,
    required this.kind,
    required this.hasSavedSecret,
    required this.willUsePin,
    required this.busy,
    required this.onFillTap,
    required this.onSettingsTap,
    required this.onDismissTap,
  });

  final String kind;
  final bool hasSavedSecret;
  final bool willUsePin;
  final bool busy;
  final VoidCallback onFillTap;
  final VoidCallback onSettingsTap;
  final VoidCallback onDismissTap;

  @override
  Widget build(BuildContext context) {
    final isLock = kind == 'lock_screen';
    final isUac = kind == 'uac';
    final badgeTitle = isLock
        ? (hasSavedSecret
              ? (willUsePin ? '一键解锁 (PIN)' : '一键解锁 (密码)')
              : '检测到锁屏 · 设置一键解锁')
        : isUac
        ? (hasSavedSecret
              ? (willUsePin ? 'UAC 验证 · 一键填 PIN' : 'UAC 验证 · 一键填密码')
              : '检测到 UAC · 设置自动密码')
        : (hasSavedSecret
              ? (willUsePin ? 'Windows 安全验证 · 一键填 PIN' : 'Windows 安全验证 · 一键填密码')
              : '检测到系统 PIN/密码 · 点击设置并填入');

    return DecoratedBox(
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(22),
        boxShadow: const [
          BoxShadow(
            color: Color(0x66000000),
            blurRadius: 18,
            offset: Offset(0, 6),
          ),
        ],
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(22),
        child: BackdropFilter(
          filter: OsmiumGlass.filter(18),
          child: Container(
            height: 40,
            padding: const EdgeInsets.only(left: 12, right: 6),
            decoration: BoxDecoration(
              color: const Color(0xE6182235),
              borderRadius: BorderRadius.circular(22),
              border: Border.all(
                color: const Color(0xFF3B82F6).withValues(alpha: 0.72),
                width: 1.0,
              ),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: busy ? null : onFillTap,
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        isLock
                            ? Icons.lock_open_rounded
                            : Icons.verified_user_rounded,
                        size: 16,
                        color: const Color(0xFF60A5FA),
                      ),
                      const SizedBox(width: 7),
                      Text(
                        busy ? '正在填入...' : badgeTitle,
                        style: const TextStyle(
                          fontFamily: OsmiumTheme.fontFamily,
                          fontSize: 12.5,
                          fontWeight: FontWeight.w700,
                          color: Colors.white,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 6),
                GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: onSettingsTap,
                  child: const Padding(
                    padding: EdgeInsets.all(6),
                    child: Icon(
                      Icons.settings_outlined,
                      size: 15,
                      color: Color(0xCCFFFFFF),
                    ),
                  ),
                ),
                GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: onDismissTap,
                  child: const Padding(
                    padding: EdgeInsets.all(6),
                    child: Icon(
                      Icons.close_rounded,
                      size: 15,
                      color: Color(0x99FFFFFF),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
