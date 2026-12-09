import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_miuix/miuix.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/constants/osmium_constants.dart';
import '../../core/layout/device_form_factor.dart';
import '../../core/models/account_models.dart';
import '../../core/models/device_identity.dart';
import '../../core/models/osmium_settings.dart';
import '../../core/theme/osmium_motion.dart';
import '../../core/theme/osmium_theme.dart';
import '../../state/app_controller.dart';
import '../auth/captcha_webview_page.dart';
import '../auth/login_page.dart';
import '../auth/qr_scanner_page.dart';
import '../shared/home_widgets.dart';
import '../widgets/osmium_dock_scope.dart';
import '../widgets/osmium_motion_widgets.dart';
import '../widgets/social_brand_icons.dart';

class MeTab extends ConsumerStatefulWidget {
  const MeTab({super.key, required this.bottomInset});

  final double bottomInset;

  @override
  ConsumerState<MeTab> createState() => _MeTabState();
}

class _MeTabState extends ConsumerState<MeTab> with WidgetsBindingObserver {
  final TextEditingController _nameCtrl = TextEditingController();
  final TextEditingController _nicknameCtrl = TextEditingController();
  final TextEditingController _emailPasswordCtrl = TextEditingController();
  final TextEditingController _currentEmailCtrl = TextEditingController();
  final TextEditingController _newEmailCtrl = TextEditingController();
  final TextEditingController _emailCodeCtrl = TextEditingController();
  final TextEditingController _setPwdConfirmEmailCtrl = TextEditingController();
  final TextEditingController _setPwdCodeCtrl = TextEditingController();
  final TextEditingController _setPwdNewCtrl = TextEditingController();
  final TextEditingController _setPwdConfirmCtrl = TextEditingController();
  final TextEditingController _keyNameCtrl = TextEditingController();
  final TextEditingController _keyConfirmEmailCtrl = TextEditingController();
  final TextEditingController _keyOtpCtrl = TextEditingController();
  final TextEditingController _recPwdCtrl = TextEditingController();
  final TextEditingController _recCurrentEmailCtrl = TextEditingController();
  final TextEditingController _recNewEmailCtrl = TextEditingController();
  final TextEditingController _recOtpCtrl = TextEditingController();
  final TextEditingController _sigUrlCtrl = TextEditingController();
  final TextEditingController _stunUrlsCtrl = TextEditingController();
  final TextEditingController _turnUrlsCtrl = TextEditingController();
  final TextEditingController _turnUserCtrl = TextEditingController();
  final TextEditingController _turnPwdCtrl = TextEditingController();

  bool _scrolled = false;
  bool _accountMenuExpanded = false;
  bool _avatarBusy = false;
  String? _accountError;
  String? _accountSuccess;
  Timer? _accountSuccessTimer;

  bool _oauthBindBusy = false;
  bool _oauthBindDialogVisible = false;
  bool _oauthBindPolling = false;
  String _oauthBindProvider = '';
  OAuthStartData? _oauthBindSession;
  Timer? _oauthBindPollTimer;
  StreamSubscription<String>? _oauthBindDeepLinkSub;

  bool _oauthUnbindVisible = false;
  bool _oauthUnbindSubmitting = false;
  String _oauthUnbindProvider = '';

  bool _nameVisible = false;
  bool _logoutVisible = false;

  bool _nicknameVisible = false;
  bool _nicknameSubmitting = false;
  String? _nicknameError;

  bool _emailVisible = false;
  bool _emailSubmitting = false;
  bool _emailSendingCode = false;
  bool _obscureEmailPassword = true;
  int _emailCodeCooldown = 0;
  Timer? _emailCooldownTimer;
  String? _emailError;

  bool _setPwdVisible = false;
  bool _setPwdSubmitting = false;
  bool _setPwdSendingCode = false;
  bool _obscureSetPwd = true;
  bool _obscureSetPwdConfirm = true;
  int _setPwdCodeCooldown = 0;
  Timer? _setPwdCooldownTimer;
  String? _setPwdError;

  bool _loginKeysVisible = false;
  bool _loginKeysLoading = false;
  List<LoginKeyItemDto> _loginKeys = const [];
  int _loginKeysMax = 10;
  String? _loginKeysError;
  final Set<String> _deletingKeyIds = <String>{};

  bool _createKeyVisible = false;
  bool _createKeySubmitting = false;
  bool _createKeySendingCode = false;
  int _createKeyCooldown = 0;
  Timer? _createKeyCooldownTimer;
  String? _createKeyError;

  bool _createdKeyVisible = false;
  String _createdKeyValue = '';
  bool _createdKeyCopied = false;

  bool _recEmailVisible = false;
  bool _recEmailRemoveMode = false;
  bool _recEmailSubmitting = false;
  bool _recEmailSendingCode = false;
  bool _obscureRecPwd = true;
  int _recEmailCooldown = 0;
  Timer? _recEmailCooldownTimer;
  String? _recEmailError;

  bool _netConfigVisible = false;
  bool _obscureTurnPwd = true;
  String? _netConfigError;

  bool _copied = false;
  Timer? _copiedTimer;
  ValueNotifier<bool>? _dockHidden;
  bool _postNotifGranted = false;
  bool _notifListenerEnabled = false;
  bool _accessibilityEnabled = false;
  bool _screenCaptureReady = false;
  String? _notifyTestFeedback;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(_refreshNativePermissionStates());
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      unawaited(_refreshNativePermissionStates());
    }
  }

  Future<void> _refreshNativePermissionStates() async {
    final bridge = ref.read(platformBridgeProvider);
    final results = await Future.wait<bool>([
      bridge.isPostNotificationsGranted(),
      bridge.isNotificationListenerEnabled(),
      bridge.isAccessibilityEnabled(),
      bridge.isScreenCaptureReady(),
    ]);
    if (!mounted) return;
    setState(() {
      _postNotifGranted = results[0];
      _notifListenerEnabled = results[1];
      _accessibilityEnabled = results[2];
      _screenCaptureReady = results[3];
    });
  }

  Future<void> _showQuickMessageDialog(AppController app) async {
    final msgCtrl = TextEditingController();
    final sent = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('信息传递助手'),
        content: TextField(
          controller: msgCtrl,
          autofocus: true,
          maxLines: 4,
          minLines: 2,
          decoration: const InputDecoration(
            hintText: '输入文字、链接或验证码，直连发送到同网段电脑...',
            border: OutlineInputBorder(),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(msgCtrl.text.trim()),
            child: const Text('发送'),
          ),
        ],
      ),
    );
    msgCtrl.dispose();
    if (sent == null || sent.isEmpty || !mounted) return;
    setState(() => _notifyTestFeedback = '正在直连发送快捷消息...');
    final res = await app.broadcastLocalNotificationDetailed(
      appName: '信息传递助手',
      title: '来自「${app.identity.deviceName}」的消息',
      body: sent,
      kind: 'message',
      force: true,
    );
    if (!mounted) return;
    setState(() => _notifyTestFeedback = res.summary);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _dockHidden = OsmiumDockScope.maybeOf(context);
  }

  static const _resolutions = <(String, int, int)>[
    ('720p', 1280, 720),
    ('1080p', 1920, 1080),
    ('2K', 2560, 1440),
    ('4K', 3840, 2160),
  ];

  static const _fpsList = OsmiumConstants.fpsPresets;
  static const _bitrates = <int>[6000, 12000, 20000, 35000, 50000];

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _dockHidden?.value = false;
    _stopOAuthBindPolling(cancelRemote: true);
    _accountSuccessTimer?.cancel();
    _copiedTimer?.cancel();
    _emailCooldownTimer?.cancel();
    _setPwdCooldownTimer?.cancel();
    _createKeyCooldownTimer?.cancel();
    _recEmailCooldownTimer?.cancel();
    _nameCtrl.dispose();
    _nicknameCtrl.dispose();
    _emailPasswordCtrl.dispose();
    _currentEmailCtrl.dispose();
    _newEmailCtrl.dispose();
    _emailCodeCtrl.dispose();
    _setPwdConfirmEmailCtrl.dispose();
    _setPwdCodeCtrl.dispose();
    _setPwdNewCtrl.dispose();
    _setPwdConfirmCtrl.dispose();
    _keyNameCtrl.dispose();
    _keyConfirmEmailCtrl.dispose();
    _keyOtpCtrl.dispose();
    _recPwdCtrl.dispose();
    _recCurrentEmailCtrl.dispose();
    _recNewEmailCtrl.dispose();
    _recOtpCtrl.dispose();
    _sigUrlCtrl.dispose();
    _stunUrlsCtrl.dispose();
    _turnUrlsCtrl.dispose();
    _turnUserCtrl.dispose();
    _turnPwdCtrl.dispose();
    super.dispose();
  }

  void _syncDock() {
    _dockHidden?.value =
        _nameVisible ||
        _logoutVisible ||
        _nicknameVisible ||
        _emailVisible ||
        _setPwdVisible ||
        _loginKeysVisible ||
        _createKeyVisible ||
        _createdKeyVisible ||
        _recEmailVisible ||
        _oauthBindDialogVisible ||
        _oauthUnbindVisible ||
        _netConfigVisible;
  }

  Future<void> _openLogin() async {
    await Navigator.of(context)
        .push<bool>(MaterialPageRoute(builder: (_) => const LoginPage()));
  }

  void _update(OsmiumSettings next) {
    OsmiumHaptics.selection();
    ref.read(appControllerProvider).updateSettings(next);
  }

  void _copyDeviceCode(String code) {
    Clipboard.setData(ClipboardData(text: code));
    OsmiumHaptics.selection();
    _copiedTimer?.cancel();
    setState(() => _copied = true);
    _copiedTimer = Timer(const Duration(milliseconds: 1400), () {
      if (mounted) setState(() => _copied = false);
    });
  }

  void _toggleAccountMenu() {
    OsmiumHaptics.selection();
    final nextExpanded = !_accountMenuExpanded;
    setState(() {
      _accountMenuExpanded = nextExpanded;
      if (!_accountMenuExpanded) {
        _accountError = null;
        _accountSuccess = null;
      }
    });
    if (nextExpanded) {
      final app = ref.read(appControllerProvider);
      if (app.isLoggedIn && app.oauthBindings == null) {
        unawaited(app.refreshOAuthBindings());
      }
    }
  }

  String _oauthProviderLabel(String provider) {
    switch (provider) {
      case 'google':
        return 'Google';
      case 'qq':
        return 'QQ';
      case 'wechat':
        return '微信';
      default:
        return provider;
    }
  }

  void _showAccountSuccess(String message) {
    _accountSuccessTimer?.cancel();
    setState(() {
      _accountError = null;
      _accountSuccess = message;
    });
    _accountSuccessTimer = Timer(const Duration(seconds: 4), () {
      if (mounted) {
        setState(() => _accountSuccess = null);
      }
    });
  }

  void _stopOAuthBindPolling({required bool cancelRemote}) {
    _oauthBindPollTimer?.cancel();
    _oauthBindPollTimer = null;
    _oauthBindDeepLinkSub?.cancel();
    _oauthBindDeepLinkSub = null;
    _oauthBindPolling = false;
    final sess = _oauthBindSession;
    _oauthBindSession = null;
    if (cancelRemote && sess != null) {
      unawaited(
        ref
            .read(accountServiceProvider)
            .cancelOAuthLogin(state: sess.state, pollSecret: sess.pollSecret),
      );
    }
  }

  void _cancelOAuthBindFlow() {
    _stopOAuthBindPolling(cancelRemote: true);
    if (mounted) {
      setState(() {
        _oauthBindDialogVisible = false;
        _oauthBindBusy = false;
      });
      _syncDock();
    }
  }

  void _handleOAuthBindingTap(String provider) {
    if (_oauthBindBusy || _oauthUnbindSubmitting) return;
    final app = ref.read(appControllerProvider);
    final acct = app.account;
    final bindings = app.oauthBindings;
    if (!app.isLoggedIn ||
        acct == null ||
        acct.locked ||
        !app.isProfileComplete ||
        bindings == null) {
      return;
    }
    if (bindings.isBound(provider)) {
      _openOAuthUnbindDialog(provider);
    } else if (bindings.isAvailable(provider)) {
      unawaited(_startOAuthBind(provider));
    }
  }

  Future<void> _startOAuthBind(String provider) async {
    if (_oauthBindBusy) return;
    OsmiumHaptics.selection();
    setState(() {
      _oauthBindBusy = true;
      _oauthBindProvider = provider;
      _accountError = null;
      _accountSuccess = null;
    });

    final res = await ref.read(appControllerProvider).startOAuthBind(provider);
    if (!mounted) return;
    if (!res.ok || res.data == null || res.data!.authorizeUrl.isEmpty) {
      setState(() {
        _oauthBindBusy = false;
        _accountError = res.message.isNotEmpty ? res.message : '发起绑定失败，请重试';
      });
      return;
    }

    final session = res.data!;
    _stopOAuthBindPolling(cancelRemote: false);
    _oauthBindSession = session;

    final bridge = ref.read(platformBridgeProvider);
    final opened = await bridge.openExternalUrl(session.authorizeUrl);
    if (!mounted) return;
    if (!opened) {
      _stopOAuthBindPolling(cancelRemote: true);
      setState(() {
        _oauthBindBusy = false;
        _accountError = '未能打开浏览器，请检查系统默认浏览器设置';
      });
      return;
    }

    setState(() {
      _oauthBindDialogVisible = true;
    });
    _syncDock();

    _oauthBindDeepLinkSub = bridge.deepLinks.listen((link) {
      if (link.toLowerCase().startsWith('osmium://oauth-done')) {
        unawaited(_pollOAuthBindOnce());
      }
    });

    final intervalMs = session.pollIntervalMs.clamp(1000, 3000);
    _oauthBindPollTimer = Timer.periodic(
      Duration(milliseconds: intervalMs),
      (_) => unawaited(_pollOAuthBindOnce()),
    );
  }

  Future<void> _pollOAuthBindOnce() async {
    final session = _oauthBindSession;
    if (session == null || _oauthBindPolling || !mounted) return;
    _oauthBindPolling = true;
    try {
      final accountSvc = ref.read(accountServiceProvider);
      final res = await accountSvc.pollOAuthStatus(
        pollUrl: session.pollUrl,
        pollSecret: session.pollSecret,
      );
      if (!mounted || _oauthBindSession?.state != session.state) return;

      if (res.ok && res.data != null) {
        if (res.data!.state == 'completed' && res.data!.bound) {
          _stopOAuthBindPolling(cancelRemote: false);
          final label = _oauthProviderLabel(_oauthBindProvider);
          await ref.read(appControllerProvider).refreshOAuthBindings();
          if (!mounted) return;
          setState(() {
            _oauthBindDialogVisible = false;
            _oauthBindBusy = false;
          });
          _syncDock();
          OsmiumHaptics.confirm();
          _showAccountSuccess('已绑定$label账号，之后可直接使用$label登录');
        }
        return;
      }

      if (res.httpStatusCode > 0) {
        _stopOAuthBindPolling(cancelRemote: false);
        unawaited(ref.read(appControllerProvider).refreshOAuthBindings());
        setState(() {
          _oauthBindDialogVisible = false;
          _oauthBindBusy = false;
          _accountError = res.message.isNotEmpty ? res.message : '账号绑定未完成，请重试';
        });
        _syncDock();
      }
    } finally {
      _oauthBindPolling = false;
    }
  }

  void _openOAuthUnbindDialog(String provider) {
    OsmiumHaptics.selection();
    setState(() {
      _oauthUnbindProvider = provider;
      _oauthUnbindSubmitting = false;
      _oauthUnbindVisible = true;
    });
    _syncDock();
  }

  void _dismissOAuthUnbindDialog() {
    if (!_oauthUnbindVisible || _oauthUnbindSubmitting) return;
    setState(() {
      _oauthUnbindVisible = false;
    });
    _syncDock();
  }

  Future<void> _confirmOAuthUnbind() async {
    if (_oauthUnbindSubmitting) return;
    final provider = _oauthUnbindProvider;
    final label = _oauthProviderLabel(provider);
    setState(() => _oauthUnbindSubmitting = true);
    try {
      final res = await ref
          .read(appControllerProvider)
          .unbindOAuthProvider(provider);
      if (!mounted) return;
      setState(() {
        _oauthUnbindSubmitting = false;
        _oauthUnbindVisible = false;
      });
      _syncDock();
      if (res.ok) {
        OsmiumHaptics.confirm();
        _showAccountSuccess('已解除$label账号绑定');
      } else {
        setState(
          () => _accountError = res.message.isNotEmpty ? res.message : '解除绑定失败',
        );
      }
    } catch (_) {
      if (mounted) {
        setState(() {
          _oauthUnbindSubmitting = false;
          _oauthUnbindVisible = false;
          _accountError = '解除绑定失败';
        });
        _syncDock();
      }
    }
  }

  Future<void> _pickAndUploadAvatar() async {
    if (_avatarBusy) return;
    if (!ref.read(appControllerProvider).isProfileComplete) return;
    OsmiumHaptics.selection();
    setState(() {
      _avatarBusy = true;
      _accountError = null;
    });
    try {
      final result = await FilePicker.platform.pickFiles(
        type: FileType.image,
        withData: true,
      );
      if (!mounted || result == null || result.files.isEmpty) return;

      final picked = result.files.first;
      Uint8List? rawBytes = picked.bytes;
      if ((rawBytes == null || rawBytes.isEmpty) &&
          picked.path != null &&
          picked.path!.isNotEmpty) {
        rawBytes = await File(picked.path!).readAsBytes();
      }
      if (rawBytes == null || rawBytes.isEmpty) {
        if (mounted) setState(() => _accountError = '无法读取所选图片');
        return;
      }

      final dataUri = await ref
          .read(platformBridgeProvider)
          .compressAvatar(rawBytes);
      if (!mounted) return;
      if (dataUri == null || dataUri.isEmpty) {
        setState(() => _accountError = '图片处理失败，请更换其他图片');
        return;
      }

      final res = await ref
          .read(appControllerProvider)
          .updateAccountProfile(avatarData: dataUri);
      if (!mounted) return;
      if (res.ok) {
        OsmiumHaptics.confirm();
        setState(() {
          _accountError = null;
          _accountMenuExpanded = false;
        });
      } else {
        setState(
          () => _accountError = res.message.isNotEmpty ? res.message : '更新头像失败',
        );
      }
    } catch (_) {
      if (mounted) setState(() => _accountError = '头像上传失败');
    } finally {
      if (mounted) setState(() => _avatarBusy = false);
    }
  }

  Future<void> _clearAvatar() async {
    if (_avatarBusy) return;
    if (!ref.read(appControllerProvider).isProfileComplete) return;
    OsmiumHaptics.confirm();
    setState(() {
      _avatarBusy = true;
      _accountError = null;
    });
    try {
      final res = await ref
          .read(appControllerProvider)
          .updateAccountProfile(clearAvatar: true);
      if (!mounted) return;
      if (res.ok) {
        setState(() {
          _accountError = null;
          _accountMenuExpanded = false;
        });
      } else {
        setState(
          () => _accountError = res.message.isNotEmpty ? res.message : '移除头像失败',
        );
      }
    } finally {
      if (mounted) setState(() => _avatarBusy = false);
    }
  }

  void _openNicknameDialog(String currentName) {
    if (!ref.read(appControllerProvider).isProfileComplete) return;
    OsmiumHaptics.selection();
    _nicknameCtrl.text = currentName;
    _nicknameCtrl.selection = TextSelection(
      baseOffset: 0,
      extentOffset: currentName.length,
    );
    setState(() {
      _accountMenuExpanded = false;
      _nicknameError = null;
      _nicknameVisible = true;
    });
    _syncDock();
  }

  void _dismissNicknameDialog() {
    if (!_nicknameVisible) return;
    FocusScope.of(context).unfocus();
    setState(() {
      _nicknameVisible = false;
      _nicknameSubmitting = false;
      _nicknameError = null;
    });
    _syncDock();
  }

  Future<void> _saveNickname() async {
    if (_nicknameSubmitting) return;
    final trimmed = _nicknameCtrl.text.trim();
    if (trimmed.isEmpty) {
      setState(() => _nicknameError = '请输入昵称');
      return;
    }
    setState(() {
      _nicknameSubmitting = true;
      _nicknameError = null;
    });
    try {
      final res = await ref
          .read(appControllerProvider)
          .updateAccountProfile(username: trimmed);
      if (!mounted) return;
      if (res.ok) {
        OsmiumHaptics.confirm();
        _dismissNicknameDialog();
      } else {
        setState(
          () =>
              _nicknameError = res.message.isNotEmpty ? res.message : '修改昵称失败',
        );
      }
    } finally {
      if (mounted) setState(() => _nicknameSubmitting = false);
    }
  }

  void _openChangeEmailDialog() {
    final acct = ref.read(appControllerProvider).account;
    if (acct != null && acct.hasEmail && !acct.hasPassword) return;
    OsmiumHaptics.selection();
    _emailPasswordCtrl.clear();
    _currentEmailCtrl.clear();
    _newEmailCtrl.clear();
    _emailCodeCtrl.clear();
    setState(() {
      _accountMenuExpanded = false;
      _emailError = null;
      _obscureEmailPassword = true;
      _emailVisible = true;
    });
    _syncDock();
  }

  void _dismissChangeEmailDialog() {
    if (!_emailVisible) return;
    FocusScope.of(context).unfocus();
    setState(() {
      _emailVisible = false;
      _emailSubmitting = false;
      _emailSendingCode = false;
      _emailError = null;
    });
    _syncDock();
  }

  void _startEmailCooldown() {
    _emailCooldownTimer?.cancel();
    setState(() => _emailCodeCooldown = 60);
    _emailCooldownTimer = Timer.periodic(const Duration(seconds: 1), (timer) {
      if (!mounted) {
        timer.cancel();
        return;
      }
      if (_emailCodeCooldown <= 1) {
        timer.cancel();
        setState(() => _emailCodeCooldown = 0);
      } else {
        setState(() => _emailCodeCooldown -= 1);
      }
    });
  }

  Future<void> _sendChangeEmailCode() async {
    if (_emailSendingCode || _emailCodeCooldown > 0) return;
    final app = ref.read(appControllerProvider);
    final acct = app.account;
    final isAddEmail = acct != null && !acct.hasEmail && !acct.hasPassword;
    final password = isAddEmail ? null : _emailPasswordCtrl.text;
    final currentEmail = isAddEmail ? null : _currentEmailCtrl.text.trim();
    final newEmail = _newEmailCtrl.text.trim();
    if (!isAddEmail && (password == null || password.isEmpty)) {
      setState(() => _emailError = '请输入当前密码');
      return;
    }
    if (!isAddEmail &&
        (currentEmail == null ||
            currentEmail.isEmpty ||
            !currentEmail.contains('@'))) {
      setState(() => _emailError = '请输入当前完整邮箱');
      return;
    }
    if (newEmail.isEmpty || !newEmail.contains('@')) {
      setState(() => _emailError = isAddEmail ? '请输入有效的邮箱地址' : '请输入有效的新邮箱');
      return;
    }
    setState(() {
      _emailSendingCode = true;
      _emailError = null;
    });
    try {
      final res = await app.startChangeEmailSendCode(
        password: password,
        currentEmail: currentEmail,
        newEmail: newEmail,
      );
      if (!mounted) return;
      if (res.needsCaptcha && res.challenge != null) {
        final verified = await Navigator.of(context).push<Map<String, dynamic>>(
          MaterialPageRoute(
            builder: (_) => CaptchaWebViewPage(
              challenge: res.challenge!,
              accountService: ref.read(accountServiceProvider),
            ),
          ),
        );
        if (!mounted) return;
        if (verified != null) {
          _startEmailCooldown();
        }
        return;
      }
      if (res.ok) {
        _startEmailCooldown();
      } else {
        setState(
          () => _emailError = res.message.isNotEmpty ? res.message : '发送失败',
        );
      }
    } finally {
      if (mounted) setState(() => _emailSendingCode = false);
    }
  }

  Future<void> _confirmChangeEmail() async {
    if (_emailSubmitting) return;
    final app = ref.read(appControllerProvider);
    final acct = app.account;
    final isAddEmail = acct != null && !acct.hasEmail && !acct.hasPassword;
    final password = isAddEmail ? null : _emailPasswordCtrl.text;
    final newEmail = _newEmailCtrl.text.trim();
    final code = _emailCodeCtrl.text.trim();
    if (!isAddEmail && (password == null || password.isEmpty)) {
      setState(() => _emailError = '请输入当前密码');
      return;
    }
    if (newEmail.isEmpty || !newEmail.contains('@')) {
      setState(() => _emailError = isAddEmail ? '请输入有效的邮箱地址' : '请输入有效的新邮箱');
      return;
    }
    if (code.isEmpty) {
      setState(() => _emailError = '请输入验证码');
      return;
    }
    setState(() {
      _emailSubmitting = true;
      _emailError = null;
    });
    try {
      final res = await app.confirmChangeEmail(
        password: password,
        newEmail: newEmail,
        code: code,
      );
      if (!mounted) return;
      if (res.ok) {
        OsmiumHaptics.confirm();
        _dismissChangeEmailDialog();
      } else {
        setState(
          () => _emailError = res.message.isNotEmpty
              ? res.message
              : (isAddEmail ? '绑定邮箱失败' : '更换邮箱失败'),
        );
      }
    } finally {
      if (mounted) setState(() => _emailSubmitting = false);
    }
  }

  void _openSetPasswordDialog() {
    final acct = ref.read(appControllerProvider).account;
    if (acct == null || !acct.hasEmail || acct.hasPassword) return;
    OsmiumHaptics.selection();
    _setPwdConfirmEmailCtrl.clear();
    _setPwdCodeCtrl.clear();
    _setPwdNewCtrl.clear();
    _setPwdConfirmCtrl.clear();
    setState(() {
      _accountMenuExpanded = false;
      _setPwdError = null;
      _obscureSetPwd = true;
      _obscureSetPwdConfirm = true;
      _setPwdVisible = true;
    });
    _syncDock();
  }

  void _dismissSetPasswordDialog() {
    if (!_setPwdVisible) return;
    FocusScope.of(context).unfocus();
    setState(() {
      _setPwdVisible = false;
      _setPwdSubmitting = false;
      _setPwdSendingCode = false;
      _setPwdError = null;
    });
    _syncDock();
  }

  void _startSetPwdCooldown() {
    _setPwdCooldownTimer?.cancel();
    setState(() => _setPwdCodeCooldown = 60);
    _setPwdCooldownTimer = Timer.periodic(const Duration(seconds: 1), (timer) {
      if (!mounted) {
        timer.cancel();
        return;
      }
      if (_setPwdCodeCooldown <= 1) {
        timer.cancel();
        setState(() => _setPwdCodeCooldown = 0);
      } else {
        setState(() => _setPwdCodeCooldown -= 1);
      }
    });
  }

  Future<void> _sendSetPasswordCode() async {
    if (_setPwdSendingCode || _setPwdCodeCooldown > 0) return;
    final confirmEmail = _setPwdConfirmEmailCtrl.text.trim();
    if (confirmEmail.isEmpty || !confirmEmail.contains('@')) {
      setState(() => _setPwdError = '请输入完整邮箱');
      return;
    }
    setState(() {
      _setPwdSendingCode = true;
      _setPwdError = null;
    });
    try {
      final res = await ref
          .read(appControllerProvider)
          .startSetPasswordSendCode(confirmEmail: confirmEmail);
      if (!mounted) return;
      if (res.needsCaptcha && res.challenge != null) {
        final verified = await Navigator.of(context).push<Map<String, dynamic>>(
          MaterialPageRoute(
            builder: (_) => CaptchaWebViewPage(
              challenge: res.challenge!,
              accountService: ref.read(accountServiceProvider),
            ),
          ),
        );
        if (!mounted) return;
        if (verified != null) {
          _startSetPwdCooldown();
        }
        return;
      }
      if (res.ok) {
        _startSetPwdCooldown();
      } else {
        setState(
          () => _setPwdError = res.message.isNotEmpty ? res.message : '发送失败',
        );
      }
    } finally {
      if (mounted) setState(() => _setPwdSendingCode = false);
    }
  }

  Future<void> _confirmSetPassword() async {
    if (_setPwdSubmitting) return;
    final code = _setPwdCodeCtrl.text.trim();
    final newPwd = _setPwdNewCtrl.text;
    final confirmPwd = _setPwdConfirmCtrl.text;
    if (code.length != 6) {
      setState(() => _setPwdError = '请输入6位邮箱验证码');
      return;
    }
    if (newPwd.length < 8 || newPwd.length > 128) {
      setState(() => _setPwdError = '密码长度需在8至128位之间');
      return;
    }
    if (newPwd != confirmPwd) {
      setState(() => _setPwdError = '两次输入的密码不一致');
      return;
    }
    setState(() {
      _setPwdSubmitting = true;
      _setPwdError = null;
    });
    try {
      final res = await ref
          .read(appControllerProvider)
          .confirmSetPassword(code: code, newPassword: newPwd);
      if (!mounted) return;
      if (res.ok) {
        OsmiumHaptics.confirm();
        _dismissSetPasswordDialog();
      } else {
        setState(
          () => _setPwdError = res.message.isNotEmpty ? res.message : '设置密码失败',
        );
      }
    } finally {
      if (mounted) setState(() => _setPwdSubmitting = false);
    }
  }

  String _formatKeyTime(int rawTs) {
    if (rawTs <= 0) return '';
    final ms = rawTs > 100000000000 ? rawTs : rawTs * 1000;
    final dt = DateTime.fromMillisecondsSinceEpoch(ms).toLocal();
    String pad2(int v) => v.toString().padLeft(2, '0');
    return '${dt.year}-${pad2(dt.month)}-${pad2(dt.day)}';
  }

  void _openLoginKeysDialog() {
    final app = ref.read(appControllerProvider);
    final acct = app.account;
    if (!app.isLoggedIn || acct == null || acct.locked) return;
    OsmiumHaptics.selection();
    setState(() {
      _accountMenuExpanded = false;
      _loginKeysError = null;
      _loginKeysVisible = true;
    });
    _syncDock();
    unawaited(_reloadLoginKeys());
  }

  void _dismissLoginKeysDialog() {
    if (!_loginKeysVisible) return;
    setState(() {
      _loginKeysVisible = false;
      _loginKeysError = null;
    });
    _syncDock();
  }

  Future<void> _reloadLoginKeys() async {
    if (!mounted) return;
    setState(() {
      _loginKeysLoading = true;
      _loginKeysError = null;
    });
    try {
      final res = await ref.read(accountServiceProvider).fetchLoginKeys();
      if (!mounted) return;
      if (res.ok && res.data != null) {
        setState(() {
          _loginKeys = res.data!.keys;
          _loginKeysMax = res.data!.maxKeys;
        });
      } else {
        setState(
          () => _loginKeysError = res.message.isNotEmpty
              ? res.message
              : '获取登录密钥失败',
        );
      }
    } finally {
      if (mounted) setState(() => _loginKeysLoading = false);
    }
  }

  Future<void> _deleteLoginKey(String id) async {
    if (_deletingKeyIds.contains(id)) return;
    OsmiumHaptics.confirm();
    setState(() {
      _deletingKeyIds.add(id);
      _loginKeysError = null;
    });
    try {
      final res = await ref.read(accountServiceProvider).deleteLoginKey(id);
      if (!mounted) return;
      if (res.ok) {
        setState(() {
          _loginKeys = _loginKeys.where((k) => k.id != id).toList();
        });
      } else {
        setState(
          () => _loginKeysError = res.message.isNotEmpty
              ? res.message
              : '移除登录密钥失败',
        );
      }
    } finally {
      if (mounted) {
        setState(() => _deletingKeyIds.remove(id));
      }
    }
  }

  void _openCreateLoginKeyDialog() {
    final acct = ref.read(appControllerProvider).account;
    if (acct == null || !acct.hasEmail) {
      setState(() => _loginKeysError = '请先绑定邮箱后再创建登录密钥');
      return;
    }
    OsmiumHaptics.selection();
    _keyNameCtrl.clear();
    _keyConfirmEmailCtrl.clear();
    _keyOtpCtrl.clear();
    setState(() {
      _loginKeysVisible = false;
      _createKeyError = null;
      _createKeySubmitting = false;
      _createKeyVisible = true;
    });
    _syncDock();
  }

  void _dismissCreateLoginKeyDialog() {
    if (!_createKeyVisible || _createKeySubmitting) return;
    FocusScope.of(context).unfocus();
    setState(() {
      _createKeyVisible = false;
      _createKeyError = null;
      _loginKeysVisible = true;
    });
    _syncDock();
  }

  void _startCreateKeyCooldown() {
    _createKeyCooldownTimer?.cancel();
    setState(() => _createKeyCooldown = 60);
    _createKeyCooldownTimer = Timer.periodic(const Duration(seconds: 1), (
      timer,
    ) {
      if (!mounted) {
        timer.cancel();
        return;
      }
      if (_createKeyCooldown <= 1) {
        timer.cancel();
        setState(() => _createKeyCooldown = 0);
      } else {
        setState(() => _createKeyCooldown -= 1);
      }
    });
  }

  Future<void> _sendCreateLoginKeyCode() async {
    if (_createKeySendingCode || _createKeyCooldown > 0) return;
    final confirmEmail = _keyConfirmEmailCtrl.text.trim();
    if (confirmEmail.isEmpty || !confirmEmail.contains('@')) {
      setState(() => _createKeyError = '请输入完整邮箱');
      return;
    }
    setState(() {
      _createKeySendingCode = true;
      _createKeyError = null;
    });
    try {
      final accountSvc = ref.read(accountServiceProvider);
      final res = await accountSvc.startCreateLoginKeySendCode(
        confirmEmail: confirmEmail,
      );
      if (!mounted) return;
      if (res.needsCaptcha && res.challenge != null) {
        final verified = await Navigator.of(context).push<Map<String, dynamic>>(
          MaterialPageRoute(
            builder: (_) => CaptchaWebViewPage(
              challenge: res.challenge!,
              accountService: accountSvc,
            ),
          ),
        );
        if (!mounted) return;
        if (verified != null) {
          _startCreateKeyCooldown();
        }
        return;
      }
      if (res.ok) {
        _startCreateKeyCooldown();
      } else {
        setState(
          () => _createKeyError = res.message.isNotEmpty
              ? res.message
              : '发送验证码失败',
        );
      }
    } finally {
      if (mounted) setState(() => _createKeySendingCode = false);
    }
  }

  Future<void> _confirmCreateLoginKey() async {
    if (_createKeySubmitting) return;
    final code = _keyOtpCtrl.text.trim();
    if (code.length != 6) {
      setState(() => _createKeyError = '请输入6位邮箱验证码');
      return;
    }
    final name = _keyNameCtrl.text.trim();
    OsmiumHaptics.confirm();
    setState(() {
      _createKeySubmitting = true;
      _createKeyError = null;
    });
    try {
      final res = await ref
          .read(accountServiceProvider)
          .createLoginKey(code: code, name: name.isEmpty ? '登录密钥' : name);
      if (!mounted) return;
      if (res.ok && res.data != null && res.data!.loginKey.isNotEmpty) {
        FocusScope.of(context).unfocus();
        setState(() {
          _createKeyVisible = false;
          _createdKeyValue = res.data!.loginKey;
          _createdKeyCopied = false;
          _createdKeyVisible = true;
        });
        _syncDock();
        unawaited(_reloadLoginKeys());
      } else {
        setState(
          () => _createKeyError = res.message.isNotEmpty
              ? res.message
              : '创建登录密钥失败',
        );
      }
    } finally {
      if (mounted) setState(() => _createKeySubmitting = false);
    }
  }

  void _copyCreatedLoginKey() {
    if (_createdKeyValue.isEmpty) return;
    Clipboard.setData(ClipboardData(text: _createdKeyValue));
    OsmiumHaptics.selection();
    setState(() => _createdKeyCopied = true);
  }

  void _dismissCreatedLoginKeyDialog() {
    if (!_createdKeyVisible) return;
    setState(() {
      _createdKeyVisible = false;
      _createdKeyValue = '';
      _createdKeyCopied = false;
      _loginKeysVisible = true;
    });
    _syncDock();
  }

  void _openRecoveryEmailDialog() {
    final app = ref.read(appControllerProvider);
    final acct = app.account;
    if (!app.isLoggedIn || acct == null || acct.locked || !app.isProfileComplete) {
      return;
    }
    OsmiumHaptics.selection();
    _recPwdCtrl.clear();
    _recCurrentEmailCtrl.clear();
    _recNewEmailCtrl.clear();
    _recOtpCtrl.clear();
    setState(() {
      _accountMenuExpanded = false;
      _recEmailRemoveMode = false;
      _recEmailError = null;
      _obscureRecPwd = true;
      _recEmailSubmitting = false;
      _recEmailSendingCode = false;
      _recEmailVisible = true;
    });
    _syncDock();
  }

  void _dismissRecoveryEmailDialog() {
    if (!_recEmailVisible || _recEmailSubmitting || _recEmailSendingCode) return;
    FocusScope.of(context).unfocus();
    setState(() {
      _recEmailVisible = false;
      _recEmailError = null;
    });
    _syncDock();
  }

  void _startRecEmailCooldown() {
    _recEmailCooldownTimer?.cancel();
    setState(() => _recEmailCooldown = 60);
    _recEmailCooldownTimer = Timer.periodic(const Duration(seconds: 1), (timer) {
      if (!mounted) {
        timer.cancel();
        return;
      }
      if (_recEmailCooldown <= 1) {
        timer.cancel();
        setState(() => _recEmailCooldown = 0);
      } else {
        setState(() => _recEmailCooldown -= 1);
      }
    });
  }

  Future<void> _sendRecoveryEmailCode() async {
    if (_recEmailSendingCode || _recEmailCooldown > 0) return;
    final pwd = _recPwdCtrl.text;
    final curEmail = _recCurrentEmailCtrl.text.trim();
    final recEmail = _recNewEmailCtrl.text.trim();
    if (pwd.length < 8) {
      setState(() => _recEmailError = '请输入当前登录密码');
      return;
    }
    if (curEmail.isEmpty || !curEmail.contains('@')) {
      setState(() => _recEmailError = '请输入当前完整邮箱');
      return;
    }
    if (!_recEmailRemoveMode && (recEmail.isEmpty || !recEmail.contains('@'))) {
      setState(() => _recEmailError = '请输入有效的保密邮箱地址');
      return;
    }
    setState(() {
      _recEmailSendingCode = true;
      _recEmailError = null;
    });
    try {
      final app = ref.read(appControllerProvider);
      final res = _recEmailRemoveMode
          ? await app.startRemoveRecoveryEmailSendCode(
              password: pwd,
              confirmEmail: curEmail,
            )
          : await app.startBindRecoveryEmailSendCode(
              password: pwd,
              currentEmail: curEmail,
              recoveryEmail: recEmail,
            );
      if (!mounted) return;
      if (res.needsCaptcha && res.challenge != null) {
        final verified = await Navigator.of(context).push<Map<String, dynamic>>(
          MaterialPageRoute(
            builder: (_) => CaptchaWebViewPage(
              challenge: res.challenge!,
              accountService: ref.read(accountServiceProvider),
            ),
          ),
        );
        if (!mounted) return;
        if (verified != null) {
          _startRecEmailCooldown();
        }
        return;
      }
      if (res.ok) {
        _startRecEmailCooldown();
      } else {
        setState(
          () => _recEmailError = res.message.isNotEmpty ? res.message : '发送失败',
        );
      }
    } finally {
      if (mounted) setState(() => _recEmailSendingCode = false);
    }
  }

  Future<void> _confirmRecoveryEmail() async {
    if (_recEmailSubmitting) return;
    final pwd = _recPwdCtrl.text;
    final recEmail = _recNewEmailCtrl.text.trim();
    final code = _recOtpCtrl.text.trim();
    if (pwd.length < 8) {
      setState(() => _recEmailError = '请输入当前登录密码');
      return;
    }
    if (!_recEmailRemoveMode && (recEmail.isEmpty || !recEmail.contains('@'))) {
      setState(() => _recEmailError = '请输入有效的保密邮箱地址');
      return;
    }
    if (code.length != 6) {
      setState(() => _recEmailError = '请输入6位邮箱验证码');
      return;
    }
    setState(() {
      _recEmailSubmitting = true;
      _recEmailError = null;
    });
    try {
      final app = ref.read(appControllerProvider);
      final res = _recEmailRemoveMode
          ? await app.confirmRemoveRecoveryEmail(password: pwd, code: code)
          : await app.confirmBindRecoveryEmail(
              password: pwd,
              recoveryEmail: recEmail,
              code: code,
            );
      if (!mounted) return;
      if (res.ok) {
        OsmiumHaptics.confirm();
        _dismissRecoveryEmailDialog();
        _showAccountSuccess(_recEmailRemoveMode ? '已移除保密邮箱' : '保密邮箱已更新');
      } else {
        setState(
          () => _recEmailError = res.message.isNotEmpty ? res.message : '操作失败',
        );
      }
    } finally {
      if (mounted) setState(() => _recEmailSubmitting = false);
    }
  }

  void _editSelfName(String currentName) {
    _nameCtrl.text = currentName;
    _nameCtrl.selection = TextSelection(
      baseOffset: 0,
      extentOffset: currentName.length,
    );
    setState(() => _nameVisible = true);
    _syncDock();
  }

  void _dismissSelfName() {
    if (!_nameVisible) return;
    FocusScope.of(context).unfocus();
    setState(() => _nameVisible = false);
    _syncDock();
  }

  Future<void> _saveSelfName() async {
    final trimmed = _nameCtrl.text.trim();
    _dismissSelfName();
    if (trimmed.isNotEmpty) {
      await ref.read(appControllerProvider).renameSelf(trimmed);
    }
  }

  void _confirmLogout() {
    OsmiumHaptics.confirm();
    setState(() => _logoutVisible = true);
    _syncDock();
  }

  void _closeLogout() {
    if (!_logoutVisible) return;
    setState(() => _logoutVisible = false);
    _syncDock();
  }

  Future<void> _logout() async {
    _closeLogout();
    _stopOAuthBindPolling(cancelRemote: true);
    _accountSuccessTimer?.cancel();
    setState(() {
      _accountMenuExpanded = false;
      _accountError = null;
      _accountSuccess = null;
      _loginKeys = const [];
      _loginKeysError = null;
    });
    await ref.read(appControllerProvider).logout();
  }

  int _resolutionIndex(OsmiumSettings s) {
    final idx = _resolutions.indexWhere(
      (r) => r.$2 == s.desiredWidth && r.$3 == s.desiredHeight,
    );
    return idx >= 0 ? idx : 1;
  }

  static const _virtualDpiPresets = <int>[
    100,
    125,
    150,
    175,
    200,
    225,
    250,
    300,
    350,
  ];
  static const _virtualOrientLabels = <String>[
    '横屏 0°',
    '竖屏 90°',
    '横屏翻转 180°',
    '竖屏翻转 270°',
  ];

  void _openNetworkConfigDialog(OsmiumSettings s) {
    OsmiumHaptics.selection();
    _sigUrlCtrl.text = s.isCustomSignalingServer ? s.signalingServerUrl : '';
    _stunUrlsCtrl.text = s.stunServerUrls.join('\n');
    _turnUrlsCtrl.text = s.turnServerUrls.join('\n');
    _turnUserCtrl.text = s.turnUsername;
    _turnPwdCtrl.text = s.turnPassword;
    setState(() {
      _obscureTurnPwd = true;
      _netConfigError = null;
      _netConfigVisible = true;
    });
    _syncDock();
  }

  void _dismissNetworkConfigDialog() {
    if (!_netConfigVisible) return;
    FocusScope.of(context).unfocus();
    setState(() {
      _netConfigVisible = false;
      _netConfigError = null;
    });
    _syncDock();
  }

  void _resetNetworkConfigFields() {
    OsmiumHaptics.selection();
    _sigUrlCtrl.clear();
    _stunUrlsCtrl.clear();
    _turnUrlsCtrl.clear();
    _turnUserCtrl.clear();
    _turnPwdCtrl.clear();
    setState(() => _netConfigError = null);
  }

  void _saveNetworkConfig() {
    final rawSig = _sigUrlCtrl.text.trim();
    if (rawSig.isNotEmpty && !OsmiumSettings.isValidSignalingUrl(rawSig)) {
      setState(() => _netConfigError = '信令地址格式无效（需为 ws:// 或 wss://，且不含凭据）');
      return;
    }
    final stunList = _stunUrlsCtrl.text
        .split(RegExp(r'[\r\n,;]+'))
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toList(growable: false);
    for (final u in stunList) {
      if (!OsmiumSettings.isStunServerUrl(u)) {
        setState(() => _netConfigError = 'STUN 地址格式无效：$u（示例 stun:host:3478）');
        return;
      }
    }
    final turnList = _turnUrlsCtrl.text
        .split(RegExp(r'[\r\n,;]+'))
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toList(growable: false);
    for (final u in turnList) {
      if (!OsmiumSettings.isTurnServerUrl(u)) {
        setState(
          () => _netConfigError =
              'TURN 地址格式无效：$u（示例 turn:host:3478?transport=udp）',
        );
        return;
      }
    }
    final turnUser = _turnUserCtrl.text.trim();
    final turnPwd = _turnPwdCtrl.text;
    if (turnList.isNotEmpty && (turnUser.isEmpty || turnPwd.isEmpty)) {
      setState(() => _netConfigError = '配置了 TURN 服务器时需填写 TURN 用户名与密码');
      return;
    }

    final cur = ref.read(appControllerProvider).settings;
    final nextSig = rawSig.isEmpty
        ? OsmiumConstants.defaultSignalingUrl
        : OsmiumSettings.normalizeSignalingUrl(rawSig);
    OsmiumHaptics.confirm();
    _dismissNetworkConfigDialog();
    ref.read(appControllerProvider).updateSettings(
      cur.copyWith(
        signalingServerUrl: nextSig,
        stunServerUrls: stunList,
        turnServerUrls: turnList,
        turnUsername: turnUser,
        turnPassword: turnPwd,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final app = ref.watch(appControllerProvider);
    final s = app.settings;
    final theme = MiuixTheme.of(context);
    final colors = theme.colors;
    final isDark = theme.brightness == Brightness.dark;
    final topPad = MediaQuery.paddingOf(context).top;
    final headerHeight = topPad + OsmiumTopHeader.barHeight;
    final keyboardInset = MediaQuery.viewInsetsOf(context).bottom;
    final scrollBottom = keyboardInset > 0 ? 20.0 : widget.bottomInset + 24;

    return MiuixScaffold(
      content: (_) {
        return Stack(
          children: [
            Padding(
              padding: EdgeInsets.only(bottom: keyboardInset),
              child: NotificationListener<ScrollNotification>(
                onNotification: (n) {
                  if (n.metrics.axis == Axis.vertical) {
                    final next = n.metrics.pixels > 4;
                    if (next != _scrolled) {
                      setState(() => _scrolled = next);
                    }
                  }
                  return false;
                },
                child: MiuixPullToRefresh(
                  isRefreshing: false,
                  onRefresh: () async {
                    if (app.isLoggedIn) {
                      await app.refreshAccountProfile();
                    }
                  },
                  color: colors.primary,
                  contentPadding: EdgeInsets.only(top: headerHeight + 14),
                  refreshTexts: const ['下拉刷新', '松开刷新', '刷新中…', '已刷新'],
                  child: Center(
                    child: ConstrainedBox(
                      constraints: BoxConstraints(
                        maxWidth: DeviceLayoutResolver.of(
                          context,
                          override: s.formFactorOverride,
                        ).contentMaxWidth,
                      ),
                      child: ListView(
                        keyboardDismissBehavior:
                            ScrollViewKeyboardDismissBehavior.onDrag,
                        physics: const AlwaysScrollableScrollPhysics(
                          parent: BouncingScrollPhysics(),
                        ),
                        padding: EdgeInsets.fromLTRB(
                          16,
                          headerHeight + 8,
                          16,
                          scrollBottom,
                        ),
                        children: [
                          _AccountHeroCard(
                            app: app,
                            expanded: _accountMenuExpanded,
                            avatarBusy: _avatarBusy,
                            oauthBindBusy: _oauthBindBusy,
                            errorText: _accountError,
                            successText: _accountSuccess,
                            onLogin: _openLogin,
                            onToggleExpand: _toggleAccountMenu,
                            onPickAvatar: _pickAndUploadAvatar,
                            onClearAvatar: _clearAvatar,
                            onEditNickname: () => _openNicknameDialog(
                              app.account?.username ?? '',
                            ),
                            onChangeEmail: _openChangeEmailDialog,
                            onManageRecoveryEmail: _openRecoveryEmailDialog,
                            onSetPassword: _openSetPasswordDialog,
                            onManageLoginKeys: _openLoginKeysDialog,
                            onTapOAuthBinding: _handleOAuthBindingTap,
                          ),
                          const OsmiumSectionHeader('本机'),
                          OsmiumSurfaceCard(
                            child: Column(
                              children: [
                                MiuixArrowPreference(
                                  title: '本机设备码',
                                  startAction: const OsmiumPrefIcon(
                                    Icons.tag_rounded,
                                  ),
                                  endActions: [
                                    Flexible(
                                      child: Text(
                                        DeviceIdentity.formatDeviceId(
                                          app.identity.deviceId,
                                        ),
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: OsmiumTheme.monoStyle(
                                          fontSize: 14,
                                          color: colors.onSurfaceVariantSummary,
                                        ),
                                      ),
                                    ),
                                    const SizedBox(width: 8),
                                    OsmiumCopyMorph(
                                      copied: _copied,
                                      color: _copied
                                          ? colors.primary
                                          : colors.onSurfaceVariantSummary,
                                    ),
                                  ],
                                  onClick: () =>
                                      _copyDeviceCode(app.identity.deviceId),
                                ),
                                const OsmiumCardDivider(),
                                MiuixArrowPreference(
                                  title: '本机名称',
                                  startAction: const OsmiumPrefIcon(
                                    Icons.badge_outlined,
                                  ),
                                  endActions: [
                                    Flexible(
                                      child: MiuixText(
                                        app.identity.deviceName,
                                        style: theme.textStyles.body2,
                                        color: colors.onSurfaceVariantSummary,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                      ),
                                    ),
                                  ],
                                  onClick: () =>
                                      _editSelfName(app.identity.deviceName),
                                ),
                              ],
                            ),
                          ),
                          const OsmiumSectionHeader('设备形态与折叠屏适配'),
                          OsmiumSurfaceCard(
                            child: Builder(
                              builder: (context) {
                                final detectedLayout = DeviceLayoutResolver.of(
                                  context,
                                  override: s.formFactorOverride,
                                  autoTabletopDock: s.foldableAutoTabletopDock,
                                  squareBottomDock: s.foldableSquareBottomDock,
                                );
                                return Column(
                                  children: [
                                    MiuixOverlayDropdownPreference(
                                      title: '工作区形态（手机 / 平板 / 折叠屏）',
                                      summary:
                                          '当前生效：${detectedLayout.badgeLabel} · ${s.formFactorOverride.description}',
                                      startAction: const OsmiumPrefIcon(
                                        Icons.devices_fold_rounded,
                                      ),
                                      items: FormFactorOverride.values
                                          .map((e) => e.label)
                                          .toList(growable: false),
                                      selectedIndex: s.formFactorOverride.index,
                                      onSelectedIndexChange: (i) {
                                        _update(
                                          s.copyWith(
                                            formFactorOverride:
                                                FormFactorOverride.values[i
                                                    .clamp(
                                                      0,
                                                      FormFactorOverride
                                                              .values
                                                              .length -
                                                          1,
                                                    )],
                                          ),
                                        );
                                      },
                                    ),
                                    const OsmiumCardDivider(),
                                    MiuixOverlayDropdownPreference(
                                      title: '折叠底座默认面板',
                                      summary:
                                          '双折下半屏 / 三折 2+1 侧翼默认打开的操控面板（支持一键切换）',
                                      startAction: const OsmiumPrefIcon(
                                        Icons.keyboard_alt_outlined,
                                      ),
                                      items: FoldDockTab.values
                                          .map((e) => e.label)
                                          .toList(growable: false),
                                      selectedIndex:
                                          s.foldableDefaultDockTab.index,
                                      onSelectedIndexChange: (i) {
                                        _update(
                                          s.copyWith(
                                            foldableDefaultDockTab:
                                                FoldDockTab.values[i.clamp(
                                                  0,
                                                  FoldDockTab.values.length - 1,
                                                )],
                                          ),
                                        );
                                      },
                                    ),
                                    const OsmiumCardDivider(),
                                    MiuixSwitchPreference(
                                      title: '半折悬停自动弹出底座',
                                      summary:
                                          '检测到双折 90° 悬停或三折局部折叠时，自动将折痕下方/侧翼转为键盘触控底座',
                                      startAction: const OsmiumPrefIcon(
                                        Icons.laptop_mac_rounded,
                                      ),
                                      value: s.foldableAutoTabletopDock,
                                      onChanged: (v) => _update(
                                        s.copyWith(foldableAutoTabletopDock: v),
                                      ),
                                    ),
                                    const OsmiumCardDivider(),
                                    MiuixSwitchPreference(
                                      title: '双折方屏底部智能底座',
                                      summary:
                                          '大折叠全展开（近 1:1/4:3 方屏）时，将 16:9 画面下方留白转为可收起键鼠底座',
                                      startAction: const OsmiumPrefIcon(
                                        Icons.splitscreen_rounded,
                                      ),
                                      value: s.foldableSquareBottomDock,
                                      onChanged: (v) => _update(
                                        s.copyWith(foldableSquareBottomDock: v),
                                      ),
                                    ),
                                    const OsmiumCardDivider(),
                                    MiuixSwitchPreference(
                                      title: '平板 / iPad 顶部 PC 快捷按键栏',
                                      summary:
                                          '大屏远控顶部提供可收起的 Esc/Tab/Ctrl/Alt/Win/F1-F12 与常用开关栏',
                                      startAction: const OsmiumPrefIcon(
                                        Icons.tablet_mac_rounded,
                                      ),
                                      value: s.tabletShortcutBarEnabled,
                                      onChanged: (v) => _update(
                                        s.copyWith(tabletShortcutBarEnabled: v),
                                      ),
                                    ),
                                    const OsmiumCardDivider(),
                                    MiuixSwitchPreference(
                                      title: 'iPad / Mac 外接键盘 Cmd 映射为 Ctrl',
                                      summary:
                                          '连接 Windows 时让妙控键盘 Cmd+C/V/Z/A 直接等同 Ctrl 快捷键',
                                      startAction: const OsmiumPrefIcon(
                                        Icons.keyboard_command_key_rounded,
                                      ),
                                      value: s.mapCmdToCtrlOnRemote,
                                      onChanged: (v) => _update(
                                        s.copyWith(mapCmdToCtrlOnRemote: v),
                                      ),
                                    ),
                                  ],
                                );
                              },
                            ),
                          ),
                          const OsmiumSectionHeader('操控'),
                          OsmiumSurfaceCard(
                            child: Column(
                              children: [
                                MiuixOverlayDropdownPreference(
                                  title: '默认操控方式',
                                  startAction: const OsmiumPrefIcon(
                                    Icons.touch_app_outlined,
                                  ),
                                  items: const ['屏幕点控', '精细鼠标', '游戏视角'],
                                  selectedIndex: s.controlMode.index.clamp(0, 2),
                                  onSelectedIndexChange: (i) {
                                    _update(
                                      s.copyWith(
                                        controlMode: ControlMode
                                            .values[i.clamp(0, 2)],
                                      ),
                                    );
                                  },
                                ),
                                const OsmiumCardDivider(),
                                MiuixSwitchPreference(
                                  title: '单指滑屏直接拖拽',
                                  summary: '默认关闭（单指上下滑滚动页面、长按后拖动）；卡牌/RTS 游戏可开启',
                                  startAction: const OsmiumPrefIcon(
                                    Icons.drag_indicator_rounded,
                                  ),
                                  value: s.directTouchDragMode,
                                  onChanged: (v) => _update(
                                    s.copyWith(directTouchDragMode: v),
                                  ),
                                ),
                                const OsmiumCardDivider(),
                                MiuixSwitchPreference(
                                  title: 'Windows 原生触屏',
                                  summary: '默认关闭（硬件鼠标直触兼容游戏与滚动）；开启后发送系统触摸屏信号',
                                  startAction: const OsmiumPrefIcon(
                                    Icons.pan_tool_alt_outlined,
                                  ),
                                  value: s.nativeWindowsTouch,
                                  onChanged: (v) => _update(
                                    s.copyWith(nativeWindowsTouch: v),
                                  ),
                                ),
                                const OsmiumCardDivider(),
                                MiuixSwitchPreference(
                                  title: '3D 游戏自动切相对视角',
                                  summary: '检测到电脑游戏隐藏/锁定光标时自动启用 360° 转向',
                                  startAction: const OsmiumPrefIcon(
                                    Icons.sports_esports_outlined,
                                  ),
                                  value: s.autoGameRelativeMouse,
                                  onChanged: (v) => _update(
                                    s.copyWith(autoGameRelativeMouse: v),
                                  ),
                                ),
                                const OsmiumCardDivider(),
                                MiuixSwitchPreference(
                                  title: '精细放大镜',
                                  startAction: const OsmiumPrefIcon(
                                    Icons.zoom_in_rounded,
                                  ),
                                  value: s.precisionMagnifierEnabled,
                                  onChanged: (v) => _update(
                                    s.copyWith(precisionMagnifierEnabled: v),
                                  ),
                                ),
                                const OsmiumCardDivider(),
                                MiuixSwitchPreference(
                                  title: '双指缩放',
                                  startAction: const OsmiumPrefIcon(
                                    Icons.pinch_outlined,
                                  ),
                                  value: s.pinchZoomEnabled,
                                  onChanged: (v) =>
                                      _update(s.copyWith(pinchZoomEnabled: v)),
                                ),
                                const OsmiumCardDivider(),
                                MiuixSwitchPreference(
                                  title: '触控自动弹收键盘',
                                  summary: '触控模式下点输入框自动弹起，点外部自动收起',
                                  startAction: const OsmiumPrefIcon(
                                    Icons.keyboard_alt_outlined,
                                  ),
                                  value: s.autoShowIme,
                                  onChanged: (v) =>
                                      _update(s.copyWith(autoShowIme: v)),
                                ),
                                const OsmiumCardDivider(),
                                MiuixOverlayDropdownPreference(
                                  title: '滚轮灵敏度',
                                  startAction: const OsmiumPrefIcon(
                                    Icons.swap_vert_rounded,
                                  ),
                                  items: const [
                                    '0.6x（精细）',
                                    '1.0x（默认）',
                                    '1.5x（较快）',
                                    '2.0x（极速）',
                                  ],
                                  selectedIndex: s.scrollSensitivity <= 0.75
                                      ? 0
                                      : (s.scrollSensitivity <= 1.25
                                            ? 1
                                            : (s.scrollSensitivity <= 1.75
                                                  ? 2
                                                  : 3)),
                                  onSelectedIndexChange: (i) {
                                    const vals = [0.6, 1.0, 1.5, 2.0];
                                    _update(
                                      s.copyWith(scrollSensitivity: vals[i]),
                                    );
                                  },
                                ),
                                const OsmiumCardDivider(),
                                MiuixSwitchPreference(
                                  title: '反转滚轮方向',
                                  startAction: const OsmiumPrefIcon(
                                    Icons.sync_alt_rounded,
                                  ),
                                  value: s.reverseScrollDirection,
                                  onChanged: (v) => _update(
                                    s.copyWith(reverseScrollDirection: v),
                                  ),
                                ),
                                const OsmiumCardDivider(),
                                MiuixOverlayDropdownPreference(
                                  title: '虚拟键盘透明度',
                                  startAction: const OsmiumPrefIcon(
                                    Icons.opacity_rounded,
                                  ),
                                  items: const [
                                    '55%',
                                    '70%',
                                    '78%（默认）',
                                    '90%',
                                    '100%',
                                  ],
                                  selectedIndex: s.keyboardOpacity <= 0.62
                                      ? 0
                                      : (s.keyboardOpacity <= 0.74
                                            ? 1
                                            : (s.keyboardOpacity <= 0.84
                                                  ? 2
                                                  : (s.keyboardOpacity <= 0.95
                                                        ? 3
                                                        : 4))),
                                  onSelectedIndexChange: (i) {
                                    const vals = [0.55, 0.70, 0.78, 0.90, 1.0];
                                    _update(
                                      s.copyWith(keyboardOpacity: vals[i]),
                                    );
                                  },
                                ),
                                const OsmiumCardDivider(),
                                MiuixSwitchPreference(
                                  title: '触觉反馈',
                                  startAction: const OsmiumPrefIcon(
                                    Icons.vibration_rounded,
                                  ),
                                  value: s.enableHaptics,
                                  onChanged: (v) =>
                                      _update(s.copyWith(enableHaptics: v)),
                                ),
                              ],
                            ),
                          ),
                          const OsmiumSectionHeader('画面与性能'),
                          OsmiumSurfaceCard(
                            child: Column(
                              children: [
                                MiuixOverlayDropdownPreference(
                                  title: '分辨率',
                                  startAction: const OsmiumPrefIcon(
                                    Icons.aspect_ratio_rounded,
                                  ),
                                  items: _resolutions.map((r) => r.$1).toList(),
                                  selectedIndex: _resolutionIndex(s),
                                  onSelectedIndexChange: (i) {
                                    final res = _resolutions[i];
                                    _update(
                                      s.copyWith(
                                        desiredWidth: res.$2,
                                        desiredHeight: res.$3,
                                      ),
                                    );
                                  },
                                ),
                                const OsmiumCardDivider(),
                                MiuixOverlayDropdownPreference(
                                  title: '帧率',
                                  startAction: const OsmiumPrefIcon(
                                    Icons.speed_rounded,
                                  ),
                                  items: _fpsList.map((f) => '$f FPS').toList(),
                                  selectedIndex: _fpsList
                                      .indexOf(s.desiredFps)
                                      .clamp(0, _fpsList.length - 1),
                                  onSelectedIndexChange: (i) {
                                    _update(
                                      s.copyWith(desiredFps: _fpsList[i]),
                                    );
                                  },
                                ),
                                const OsmiumCardDivider(),
                                MiuixOverlayDropdownPreference(
                                  title: '码率',
                                  startAction: const OsmiumPrefIcon(
                                    Icons.data_usage_rounded,
                                  ),
                                  items: [
                                    '自动',
                                    ..._bitrates.map((b) => '${b ~/ 1000} Mbps'),
                                  ],
                                  selectedIndex: s.autoBitrate
                                      ? 0
                                      : _bitrates
                                                .indexOf(s.desiredBitrateKbps)
                                                .clamp(0, _bitrates.length - 1) +
                                            1,
                                  onSelectedIndexChange: (i) {
                                    _update(
                                      i == 0
                                          ? s.copyWith(autoBitrate: true)
                                          : s.copyWith(
                                              autoBitrate: false,
                                              desiredBitrateKbps:
                                                  _bitrates[i - 1],
                                            ),
                                    );
                                  },
                                ),
                                const OsmiumCardDivider(),
                                MiuixOverlayDropdownPreference(
                                  title: '编码格式',
                                  startAction: const OsmiumPrefIcon(
                                    Icons.memory_rounded,
                                  ),
                                  items: const ['自动', 'H.264', 'HEVC', 'AV1'],
                                  selectedIndex: s.codecPref.index,
                                  onSelectedIndexChange: (i) {
                                    _update(
                                      s.copyWith(
                                        codecPref: VideoCodecPref.values[i],
                                      ),
                                    );
                                  },
                                ),
                                const OsmiumCardDivider(),
                                MiuixSwitchPreference(
                                  title: 'HDR',
                                  startAction: const OsmiumPrefIcon(
                                    Icons.brightness_high_rounded,
                                  ),
                                  value: s.enableHdr,
                                  onChanged: (v) =>
                                      _update(s.copyWith(enableHdr: v)),
                                ),
                                const OsmiumCardDivider(),
                                MiuixSwitchPreference(
                                  title: 'YUV 4:4:4',
                                  startAction: const OsmiumPrefIcon(
                                    Icons.gradient_rounded,
                                  ),
                                  value: s.enableYuv444,
                                  onChanged: (v) =>
                                      _update(s.copyWith(enableYuv444: v)),
                                ),
                              ],
                            ),
                          ),
                          const OsmiumSectionHeader('音频与传输'),
                          OsmiumSurfaceCard(
                            child: Column(
                              children: [
                                MiuixSwitchPreference(
                                  title: '远程音频',
                                  startAction: const OsmiumPrefIcon(
                                    Icons.volume_up_rounded,
                                  ),
                                  value: s.enableAudio,
                                  onChanged: (v) =>
                                      _update(s.copyWith(enableAudio: v)),
                                ),
                                const OsmiumCardDivider(),
                                MiuixSwitchPreference(
                                  title: '麦克风穿透（自动记忆）',
                                  summary: '重连远控时自动恢复上次麦克风开关状态',
                                  startAction: const OsmiumPrefIcon(
                                    Icons.mic_rounded,
                                  ),
                                  value: s.enableVirtualMic,
                                  onChanged: (v) =>
                                      _update(s.copyWith(enableVirtualMic: v)),
                                ),
                                const OsmiumCardDivider(),
                                MiuixSwitchPreference(
                                  title: '被控端静音（虚拟声卡）',
                                  startAction: const OsmiumPrefIcon(
                                    Icons.headset_mic_outlined,
                                  ),
                                  value: s.muteHostSpeakers,
                                  onChanged: (v) =>
                                      _update(s.copyWith(muteHostSpeakers: v)),
                                ),
                                const OsmiumCardDivider(),
                                MiuixSwitchPreference(
                                  title: '仅使用云端中继',
                                  startAction: const OsmiumPrefIcon(
                                    Icons.cloud_outlined,
                                  ),
                                  value: s.relayOnly,
                                  onChanged: (v) =>
                                      _update(s.copyWith(relayOnly: v)),
                                ),
                                const OsmiumCardDivider(),
                                MiuixSwitchPreference(
                                  title: '剪贴板同步',
                                  startAction: const OsmiumPrefIcon(
                                    Icons.content_paste_rounded,
                                  ),
                                  value: s.sharedClipboardEnabled,
                                  onChanged: (v) => _update(
                                    s.copyWith(sharedClipboardEnabled: v),
                                  ),
                                ),
                                const OsmiumCardDivider(),
                                MiuixSwitchPreference(
                                  title: '启用文件传输',
                                  startAction: const OsmiumPrefIcon(
                                    Icons.folder_copy_outlined,
                                  ),
                                  value: s.fileTransferEnabled,
                                  onChanged: (v) => _update(
                                    s.copyWith(fileTransferEnabled: v),
                                  ),
                                ),
                                const OsmiumCardDivider(),
                                MiuixOverlayDropdownPreference(
                                  title: '下载/传输并发线程数',
                                  startAction: const OsmiumPrefIcon(
                                    Icons.tune_rounded,
                                  ),
                                  items: const [
                                    '自动（独立6 / 远控3）',
                                    '2 线程（低占用）',
                                    '4 线程',
                                    '6 线程',
                                    '8 线程（高速）',
                                    '10 线程',
                                    '12 线程（满速）',
                                  ],
                                  selectedIndex: const [
                                    0,
                                    2,
                                    4,
                                    6,
                                    8,
                                    10,
                                    12,
                                  ].indexOf(s.fileTransferThreads).clamp(0, 6),
                                  onSelectedIndexChange: (i) {
                                    const vals = [0, 2, 4, 6, 8, 10, 12];
                                    _update(
                                      s.copyWith(fileTransferThreads: vals[i]),
                                    );
                                  },
                                ),
                                const OsmiumCardDivider(),
                                MiuixOverlayDropdownPreference(
                                  title: '传输带宽策略',
                                  startAction: const OsmiumPrefIcon(
                                    Icons.speed_rounded,
                                  ),
                                  items: const [
                                    '自动（按场景切换）',
                                    '全速优先',
                                    '远控画面流畅优先',
                                  ],
                                  selectedIndex:
                                      s.fileTransferBandwidthProfileMode
                                          .clamp(0, 2),
                                  onSelectedIndexChange: (i) => _update(
                                    s.copyWith(
                                      fileTransferBandwidthProfileMode: i,
                                    ),
                                  ),
                                ),
                                const OsmiumCardDivider(),
                                MiuixOverlayDropdownPreference(
                                  title: '文件读写缓冲区',
                                  startAction: const OsmiumPrefIcon(
                                    Icons.memory_rounded,
                                  ),
                                  items: const [
                                    '64 KB（省内存）',
                                    '128 KB',
                                    '256 KB（默认）',
                                    '512 KB',
                                    '1024 KB（大文件优化）',
                                  ],
                                  selectedIndex: const [
                                    64,
                                    128,
                                    256,
                                    512,
                                    1024,
                                  ]
                                      .indexOf(s.fileTransferBufferSizeKb)
                                      .clamp(0, 4),
                                  onSelectedIndexChange: (i) {
                                    const vals = [64, 128, 256, 512, 1024];
                                    _update(
                                      s.copyWith(
                                        fileTransferBufferSizeKb: vals[i],
                                      ),
                                    );
                                  },
                                ),
                                const OsmiumCardDivider(),
                                MiuixOverlayDropdownPreference(
                                  title: '传输滑动窗口规模',
                                  startAction: const OsmiumPrefIcon(
                                    Icons.network_check_rounded,
                                  ),
                                  items: const [
                                    '均衡 1.0x（推荐）',
                                    '稳健省内存 0.5x',
                                    '高吞吐 2.0x（高速局域网）',
                                  ],
                                  selectedIndex:
                                      s.fileTransferWindowScale.clamp(0, 2),
                                  onSelectedIndexChange: (i) => _update(
                                    s.copyWith(fileTransferWindowScale: i),
                                  ),
                                ),
                                const OsmiumCardDivider(),
                                MiuixOverlayDropdownPreference(
                                  title: '多线程分片阈值',
                                  startAction: const OsmiumPrefIcon(
                                    Icons.splitscreen_rounded,
                                  ),
                                  items: const [
                                    '自动（2 MB）',
                                    '1 MB',
                                    '4 MB',
                                    '8 MB',
                                    '16 MB',
                                  ],
                                  selectedIndex: const [0, 1, 4, 8, 16]
                                      .indexOf(s.fileTransferMultiThreadMinMb)
                                      .clamp(0, 4),
                                  onSelectedIndexChange: (i) {
                                    const vals = [0, 1, 4, 8, 16];
                                    _update(
                                      s.copyWith(
                                        fileTransferMultiThreadMinMb: vals[i],
                                      ),
                                    );
                                  },
                                ),
                                const OsmiumCardDivider(),
                                MiuixOverlayDropdownPreference(
                                  title: '单次传输大小上限',
                                  startAction: const OsmiumPrefIcon(
                                    Icons.data_saver_off_rounded,
                                  ),
                                  items: const [
                                    '无上限',
                                    '500 MB',
                                    '2 GB',
                                    '10 GB',
                                  ],
                                  selectedIndex: const [0, 500, 2048, 10240]
                                      .indexOf(s.fileTransferMaxSizeMb)
                                      .clamp(0, 3),
                                  onSelectedIndexChange: (i) {
                                    const vals = [0, 500, 2048, 10240];
                                    _update(
                                      s.copyWith(
                                        fileTransferMaxSizeMb: vals[i],
                                      ),
                                    );
                                  },
                                ),
                              ],
                            ),
                          ),
                          const OsmiumSectionHeader('网络与超级虚拟屏'),
                          OsmiumSurfaceCard(
                            child: Column(
                              children: [
                                MiuixArrowPreference(
                                  title: '自建信令与 STUN/TURN 服务',
                                  startAction: const OsmiumPrefIcon(
                                    Icons.dns_outlined,
                                  ),
                                  endActions: [
                                    Flexible(
                                      child: MiuixText(
                                        s.isCustomSignalingServer ||
                                                s.stunServerUrls.isNotEmpty ||
                                                s.turnServerUrls.isNotEmpty
                                            ? '已自定义'
                                            : '官方默认',
                                        style: theme.textStyles.body2,
                                        color: s.isCustomSignalingServer
                                            ? colors.primary
                                            : colors.onSurfaceVariantSummary,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                      ),
                                    ),
                                  ],
                                  onClick: () => _openNetworkConfigDialog(s),
                                ),
                                const OsmiumCardDivider(),
                                MiuixSwitchPreference(
                                  title: '绕过本地系统代理',
                                  startAction: const OsmiumPrefIcon(
                                    Icons.alt_route_rounded,
                                  ),
                                  value: s.bypassLocalProxy,
                                  onChanged: (v) =>
                                      _update(s.copyWith(bypassLocalProxy: v)),
                                ),
                                const OsmiumCardDivider(),
                                MiuixSwitchPreference(
                                  title: 'Tailscale 优先直连',
                                  startAction: const OsmiumPrefIcon(
                                    Icons.hub_outlined,
                                  ),
                                  value: s.preferTailscale,
                                  onChanged: (v) =>
                                      _update(s.copyWith(preferTailscale: v)),
                                ),
                                const OsmiumCardDivider(),
                                MiuixSwitchPreference(
                                  title: '连接阶段诊断',
                                  startAction: const OsmiumPrefIcon(
                                    Icons.troubleshoot_rounded,
                                  ),
                                  value: s.enableConnectionDiagnostics,
                                  onChanged: (v) => _update(
                                    s.copyWith(enableConnectionDiagnostics: v),
                                  ),
                                ),
                                const OsmiumCardDivider(),
                                MiuixSwitchPreference(
                                  title: '连接时自动开启超级虚拟主屏',
                                  startAction: const OsmiumPrefIcon(
                                    Icons.screenshot_monitor_rounded,
                                  ),
                                  value: s.enableVirtualDisplay,
                                  onChanged: (v) => _update(
                                    s.copyWith(enableVirtualDisplay: v),
                                  ),
                                ),
                                const OsmiumCardDivider(),
                                MiuixSwitchPreference(
                                  title: '虚拟主屏匹配本机屏幕比例',
                                  startAction: const OsmiumPrefIcon(
                                    Icons.fit_screen_rounded,
                                  ),
                                  value: s.virtualDisplayMatchDeviceScreen,
                                  onChanged: (v) => _update(
                                    s.copyWith(
                                      virtualDisplayMatchDeviceScreen: v,
                                    ),
                                  ),
                                ),
                                const OsmiumCardDivider(),
                                MiuixSwitchPreference(
                                  title: '虚拟主屏跟随手机方向旋转',
                                  startAction: const OsmiumPrefIcon(
                                    Icons.screen_rotation_alt_rounded,
                                  ),
                                  value: s.virtualDisplayAutoOrientation,
                                  onChanged: (v) => _update(
                                    s.copyWith(
                                      virtualDisplayAutoOrientation: v,
                                    ),
                                  ),
                                ),
                                const OsmiumCardDivider(),
                                MiuixOverlayDropdownPreference(
                                  title: '虚拟主屏默认缩放',
                                  startAction: const OsmiumPrefIcon(
                                    Icons.photo_size_select_large_rounded,
                                  ),
                                  items: _virtualDpiPresets
                                      .map((d) => '$d%')
                                      .toList(),
                                  selectedIndex: _virtualDpiPresets
                                      .indexOf(s.virtualDisplayDpiPercent)
                                      .clamp(0, _virtualDpiPresets.length - 1),
                                  onSelectedIndexChange: (i) {
                                    _update(
                                      s.copyWith(
                                        virtualDisplayDpiPercent:
                                            _virtualDpiPresets[i],
                                      ),
                                    );
                                  },
                                ),
                                const OsmiumCardDivider(),
                                MiuixOverlayDropdownPreference(
                                  title: '虚拟主屏默认方向',
                                  startAction: const OsmiumPrefIcon(
                                    Icons.rotate_90_degrees_cw_rounded,
                                  ),
                                  items: _virtualOrientLabels,
                                  selectedIndex: s.virtualDisplayOrientation
                                      .clamp(0, _virtualOrientLabels.length - 1),
                                  onSelectedIndexChange: (i) {
                                    _update(
                                      s.copyWith(virtualDisplayOrientation: i),
                                    );
                                  },
                                ),
                              ],
                            ),
                          ),
                          const OsmiumSectionHeader('跨设备通知与被控模式'),
                          OsmiumSurfaceCard(
                            child: Column(
                              children: [
                                MiuixSwitchPreference(
                                  title: '跨设备通知同步（直连常驻）',
                                  summary: '同一 Wi-Fi / Tailscale 下双向直传通知与验证码，免登录可用',
                                  startAction: const OsmiumPrefIcon(
                                    Icons.notifications_active_outlined,
                                  ),
                                  value: s.enableNotificationMirroring,
                                  onChanged: (v) async {
                                    _update(
                                      s.copyWith(
                                        enableNotificationMirroring: v,
                                      ),
                                    );
                                    if (v) {
                                      await ref
                                          .read(platformBridgeProvider)
                                          .requestPostNotificationsPermission();
                                      await _refreshNativePermissionStates();
                                    }
                                  },
                                ),
                                const OsmiumCardDivider(),
                                MiuixArrowPreference(
                                  title: '通知弹出权限（接收电脑通知）',
                                  startAction: const OsmiumPrefIcon(
                                    Icons.notifications_none_rounded,
                                  ),
                                  endActions: [
                                    MiuixText(
                                      _postNotifGranted ? '已授权' : '点击授权',
                                      style: theme.textStyles.body2,
                                      color: _postNotifGranted
                                          ? const Color(0xFF10B981)
                                          : colors.primary,
                                    ),
                                  ],
                                  onClick: () async {
                                    OsmiumHaptics.selection();
                                    await ref
                                        .read(platformBridgeProvider)
                                        .requestPostNotificationsPermission();
                                    await _refreshNativePermissionStates();
                                  },
                                ),
                                const OsmiumCardDivider(),
                                MiuixArrowPreference(
                                  title: '通知读取权限（同步手机通知到电脑）',
                                  summary: '若 Android 13+ 灰显，请在应用信息右上角点「允许受限设置」',
                                  startAction: const OsmiumPrefIcon(
                                    Icons.mark_chat_unread_outlined,
                                  ),
                                  endActions: [
                                    MiuixText(
                                      _notifListenerEnabled ? '已授权' : '去开启',
                                      style: theme.textStyles.body2,
                                      color: _notifListenerEnabled
                                          ? const Color(0xFF10B981)
                                          : colors.primary,
                                    ),
                                  ],
                                  onClick: () async {
                                    OsmiumHaptics.selection();
                                    await ref
                                        .read(platformBridgeProvider)
                                        .openNotificationListenerSettings();
                                  },
                                ),
                                const OsmiumCardDivider(),
                                MiuixArrowPreference(
                                  title: '发送测试通知到其他设备',
                                  summary: _notifyTestFeedback,
                                  startAction: const OsmiumPrefIcon(
                                    Icons.send_to_mobile_outlined,
                                  ),
                                  onClick: () async {
                                    OsmiumHaptics.confirm();
                                    setState(() {
                                      _notifyTestFeedback = '正在直连探测并发送...';
                                    });
                                    final res = await app
                                        .broadcastLocalNotificationDetailed(
                                          appName: 'Osmium Next',
                                          title: '跨设备通知测试',
                                          body:
                                              '来自「${app.identity.deviceName}」的直连推送（验证码示例 849201）',
                                          kind: 'test',
                                          force: true,
                                        );
                                    if (!mounted) return;
                                    setState(() {
                                      _notifyTestFeedback = res.summary;
                                    });
                                  },
                                ),
                                const OsmiumCardDivider(),
                                MiuixArrowPreference(
                                  title: '信息传递助手（发消息到电脑）',
                                  summary: '一键推送文字、链接或验证码到同网段电脑弹窗',
                                  startAction: const OsmiumPrefIcon(
                                    Icons.chat_bubble_outline_rounded,
                                  ),
                                  onClick: () => _showQuickMessageDialog(app),
                                ),
                                const OsmiumCardDivider(),
                                MiuixOverlayDropdownPreference(
                                  title: '通知历史保留上限',
                                  startAction: const OsmiumPrefIcon(
                                    Icons.history_rounded,
                                  ),
                                  items: const ['50 条', '100 条', '200 条', '500 条'],
                                  selectedIndex: const [50, 100, 200, 500]
                                      .indexOf(s.notificationHistoryLimit)
                                      .clamp(0, 3),
                                  onSelectedIndexChange: (i) {
                                    const vals = [50, 100, 200, 500];
                                    _update(
                                      s.copyWith(
                                        notificationHistoryLimit: vals[i],
                                      ),
                                    );
                                  },
                                ),
                                const OsmiumCardDivider(),
                                MiuixSwitchPreference(
                                  title: '自动识别并提取验证码',
                                  startAction: const OsmiumPrefIcon(
                                    Icons.key_rounded,
                                  ),
                                  value: s.autoExtractOtp,
                                  onChanged: (v) =>
                                      _update(s.copyWith(autoExtractOtp: v)),
                                ),
                                const OsmiumCardDivider(),
                                MiuixSwitchPreference(
                                  title: '允许本机被远程控制（Android 被控）',
                                  startAction: const OsmiumPrefIcon(
                                    Icons.phonelink_setup_rounded,
                                  ),
                                  value: s.allowRemoteControl,
                                  onChanged: (v) async {
                                    _update(s.copyWith(allowRemoteControl: v));
                                    if (v && !_screenCaptureReady) {
                                      await ref
                                          .read(platformBridgeProvider)
                                          .requestScreenCapturePermission();
                                      await _refreshNativePermissionStates();
                                    }
                                  },
                                ),
                                const OsmiumCardDivider(),
                                MiuixArrowPreference(
                                  title: '屏幕共享授权（MediaProjection）',
                                  startAction: const OsmiumPrefIcon(
                                    Icons.cast_connected_rounded,
                                  ),
                                  endActions: [
                                    MiuixText(
                                      _screenCaptureReady ? '已就绪' : '点击授权',
                                      style: theme.textStyles.body2,
                                      color: _screenCaptureReady
                                          ? const Color(0xFF10B981)
                                          : colors.primary,
                                    ),
                                  ],
                                  onClick: () async {
                                    OsmiumHaptics.selection();
                                    await ref
                                        .read(platformBridgeProvider)
                                        .requestScreenCapturePermission();
                                    await _refreshNativePermissionStates();
                                  },
                                ),
                                const OsmiumCardDivider(),
                                MiuixArrowPreference(
                                  title: '远程触控权限（无障碍服务）',
                                  startAction: const OsmiumPrefIcon(
                                    Icons.touch_app_outlined,
                                  ),
                                  endActions: [
                                    MiuixText(
                                      _accessibilityEnabled ? '已开启' : '去开启',
                                      style: theme.textStyles.body2,
                                      color: _accessibilityEnabled
                                          ? const Color(0xFF10B981)
                                          : colors.primary,
                                    ),
                                  ],
                                  onClick: () async {
                                    OsmiumHaptics.selection();
                                    await ref
                                        .read(platformBridgeProvider)
                                        .openAccessibilitySettings();
                                  },
                                ),
                                if (s.allowRemoteControl ||
                                    app.hostController.isActive) ...[
                                  const OsmiumCardDivider(),
                                  MiuixBasicComponent(
                                    title: '本机被控状态',
                                    startAction: const OsmiumPrefIcon(
                                      Icons.sensors_rounded,
                                    ),
                                    endActions: [
                                      Flexible(
                                        child: MiuixText(
                                          app.hostController.statusText,
                                          style: theme.textStyles.body2,
                                          color: app.hostController.isStreaming
                                              ? const Color(0xFF10B981)
                                              : colors.onSurfaceVariantSummary,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                        ),
                                      ),
                                    ],
                                  ),
                                ],
                                if (app.hostController.isActive) ...[
                                  const OsmiumCardDivider(),
                                  MiuixArrowPreference(
                                    title: '断开当前远程控制',
                                    startAction: const OsmiumPrefIcon(
                                      Icons.link_off_rounded,
                                    ),
                                    titleColor: MiuixBasicComponentColors(
                                      color: OsmiumColors.dangerFg(isDark),
                                      disabledColor:
                                          colors.disabledOnSecondaryVariant,
                                    ),
                                    onClick: () {
                                      OsmiumHaptics.confirm();
                                      unawaited(
                                        app.hostController.stopActiveSession(
                                          notifyPeer: true,
                                          reason: 'Android host user disconnected',
                                        ),
                                      );
                                    },
                                  ),
                                ],
                              ],
                            ),
                          ),
                          const OsmiumSectionHeader('安全与外观'),
                          OsmiumSurfaceCard(
                            child: Column(
                              children: [
                                MiuixSwitchPreference(
                                  title: '端到端加密',
                                  startAction: const OsmiumPrefIcon(
                                    Icons.lock_rounded,
                                  ),
                                  value: s.enableEncryption,
                                  onChanged: (v) =>
                                      _update(s.copyWith(enableEncryption: v)),
                                ),
                                const OsmiumCardDivider(),
                                MiuixOverlayDropdownPreference(
                                  title: '性能浮窗',
                                  startAction: const OsmiumPrefIcon(
                                    Icons.monitor_heart_outlined,
                                  ),
                                  items: const ['关闭', '精简', '标准', '详细'],
                                  selectedIndex: s.osdLevel.index,
                                  onSelectedIndexChange: (i) {
                                    _update(
                                      s.copyWith(osdLevel: OsdLevel.values[i]),
                                    );
                                  },
                                ),
                                const OsmiumCardDivider(),
                                MiuixOverlayDropdownPreference(
                                  title: '外观',
                                  startAction: const OsmiumPrefIcon(
                                    Icons.palette_outlined,
                                  ),
                                  items: const ['跟随系统', '浅色', '深色'],
                                  selectedIndex:
                                      s.themePreference == ThemePreference.light
                                      ? 1
                                      : (s.themePreference ==
                                                ThemePreference.dark
                                            ? 2
                                            : 0),
                                  onSelectedIndexChange: (i) {
                                    final pref = switch (i) {
                                      1 => ThemePreference.light,
                                      2 => ThemePreference.dark,
                                      _ => ThemePreference.system,
                                    };
                                    _update(s.copyWith(themePreference: pref));
                                  },
                                ),
                                const OsmiumCardDivider(),
                                MiuixBasicComponent(
                                  title: '当前版本',
                                  startAction: const OsmiumPrefIcon(
                                    Icons.info_outline_rounded,
                                  ),
                                  endActions: [
                                    MiuixText(
                                      'Osmium ${OsmiumConstants.displayVersion}',
                                      style: theme.textStyles.body2,
                                      color: colors.onSurfaceVariantSummary,
                                    ),
                                  ],
                                ),
                              ],
                            ),
                          ),
                          if (app.isLoggedIn) ...[
                            const SizedBox(height: 18),
                            MiuixTextButton(
                              '退出登录',
                              onPressed: _confirmLogout,
                              minHeight: 44,
                              colors: MiuixButtonColors(
                                color: OsmiumColors.dangerBg(isDark),
                                disabledColor: colors.disabledSecondaryVariant,
                                contentColor: OsmiumColors.dangerFg(isDark),
                                disabledContentColor:
                                    colors.disabledOnSecondaryVariant,
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
            Positioned(
              top: 0,
              left: 0,
              right: 0,
              child: OsmiumTopHeader(
                title: '设置',
                scrolled: _scrolled,
                actions: [
                  if (app.isLoggedIn)
                    MiuixIconButton(
                      onPressed: () {
                        OsmiumHaptics.selection();
                        Navigator.of(context).push<bool>(
                          MaterialPageRoute(
                            builder: (_) => const QrScannerPage(),
                          ),
                        );
                      },
                      minWidth: 40,
                      minHeight: 40,
                      child: Icon(
                        Icons.qr_code_scanner_rounded,
                        size: 21,
                        color: colors.onSurface,
                        semanticLabel: '扫码登录',
                      ),
                    ),
                ],
              ),
            ),
            _buildSelfNameDialog(context),
            _buildNicknameDialog(context),
            _buildChangeEmailDialog(context, app.account),
            _buildRecoveryEmailDialog(context, app.account),
            _buildSetPasswordDialog(context, app.account),
            _buildLoginKeysDialog(context, app.account),
            _buildCreateLoginKeyDialog(context, app.account),
            _buildCreatedLoginKeyDialog(context),
            _buildLogoutDialog(context),
            _buildOAuthBindDialog(context),
            _buildOAuthUnbindDialog(context),
            _buildNetworkConfigDialog(context),
          ],
        );
      },
    );
  }

  Widget _buildNetworkConfigDialog(BuildContext context) {
    final theme = MiuixTheme.of(context);
    final colors = theme.colors;
    final isDark = theme.brightness == Brightness.dark;

    return MiuixOverlayDialog(
      show: _netConfigVisible,
      title: '自建信令与 STUN/TURN 服务',
      onDismissRequest: _dismissNetworkConfigDialog,
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            MiuixText(
              '留空则使用官方服务器；配置大陆自建信令后可免云端账号登录直连被控端。TURN 密码使用系统加密存储。',
              style: theme.textStyles.body2,
              color: colors.onSurfaceVariantSummary,
            ),
            const SizedBox(height: 12),
            MiuixTextField(
              cornerRadius: OsmiumFieldDefaults.cornerRadius,
              insideMargin: OsmiumFieldDefaults.floatingMargin,
              controller: _sigUrlCtrl,
              label: '信令地址（如 wss://your-host:8787）',
              singleLine: true,
              keyboardType: TextInputType.url,
              textInputAction: TextInputAction.next,
            ),
            const SizedBox(height: 10),
            MiuixTextField(
              cornerRadius: OsmiumFieldDefaults.cornerRadius,
              insideMargin: OsmiumFieldDefaults.floatingMargin,
              controller: _stunUrlsCtrl,
              label: 'STUN 列表（每行一个，如 stun:host:3478）',
              maxLines: 2,
              keyboardType: TextInputType.multiline,
            ),
            const SizedBox(height: 10),
            MiuixTextField(
              cornerRadius: OsmiumFieldDefaults.cornerRadius,
              insideMargin: OsmiumFieldDefaults.floatingMargin,
              controller: _turnUrlsCtrl,
              label: 'TURN 列表（如 turn:host:3478?transport=udp）',
              maxLines: 2,
              keyboardType: TextInputType.multiline,
            ),
            const SizedBox(height: 10),
            MiuixTextField(
              cornerRadius: OsmiumFieldDefaults.cornerRadius,
              insideMargin: OsmiumFieldDefaults.floatingMargin,
              controller: _turnUserCtrl,
              label: 'TURN 用户名',
              singleLine: true,
              textInputAction: TextInputAction.next,
            ),
            const SizedBox(height: 10),
            MiuixTextField(
              cornerRadius: OsmiumFieldDefaults.cornerRadius,
              insideMargin: OsmiumFieldDefaults.floatingMargin,
              controller: _turnPwdCtrl,
              label: 'TURN 密码',
              singleLine: true,
              obscureText: _obscureTurnPwd,
              textInputAction: TextInputAction.done,
              onSubmitted: (_) => _saveNetworkConfig(),
              trailingIcon: MiuixIconButton(
                onPressed: () {
                  OsmiumHaptics.selection();
                  setState(() => _obscureTurnPwd = !_obscureTurnPwd);
                },
                minWidth: 34,
                minHeight: 34,
                child: Icon(
                  _obscureTurnPwd
                      ? Icons.visibility_off_outlined
                      : Icons.visibility_outlined,
                  size: 18,
                  color: colors.onSurfaceVariantSummary,
                ),
              ),
            ),
            OsmiumAnimatedReveal(
              visible: _netConfigError != null,
              child: Padding(
                padding: const EdgeInsets.only(top: 10),
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 8,
                  ),
                  decoration: BoxDecoration(
                    color: OsmiumColors.dangerBg(isDark),
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: MiuixText(
                    _netConfigError ?? '',
                    style: theme.textStyles.body2,
                    color: OsmiumColors.dangerFg(isDark),
                  ),
                ),
              ),
            ),
            const SizedBox(height: 16),
            Row(
              children: [
                MiuixTextButton(
                  '恢复默认',
                  onPressed: _resetNetworkConfigFields,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: MiuixTextButton(
                    '取消',
                    onPressed: _dismissNetworkConfigDialog,
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: MiuixTextButton(
                    '保存',
                    onPressed: _saveNetworkConfig,
                    colors: MiuixButtonDefaults.buttonColorsPrimary(context),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildSelfNameDialog(BuildContext context) {
    return MiuixOverlayDialog(
      show: _nameVisible,
      title: '本机名称',
      onDismissRequest: _dismissSelfName,
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            MiuixTextField(
              cornerRadius: OsmiumFieldDefaults.cornerRadius,
              insideMargin: OsmiumFieldDefaults.floatingMargin,
              controller: _nameCtrl,
              label: '名称',
              singleLine: true,
              autofocus: true,
              onSubmitted: (_) => _saveSelfName(),
            ),
            const SizedBox(height: 18),
            Row(
              children: [
                Expanded(
                  child: MiuixTextButton(
                    '取消',
                    onPressed: _dismissSelfName,
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: MiuixTextButton(
                    '保存',
                    onPressed: _saveSelfName,
                    colors: MiuixButtonDefaults.buttonColorsPrimary(context),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildNicknameDialog(BuildContext context) {
    final theme = MiuixTheme.of(context);
    final isDark = theme.brightness == Brightness.dark;

    return MiuixOverlayDialog(
      show: _nicknameVisible,
      title: '修改昵称',
      onDismissRequest: _dismissNicknameDialog,
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            MiuixTextField(
              cornerRadius: OsmiumFieldDefaults.cornerRadius,
              insideMargin: OsmiumFieldDefaults.floatingMargin,
              controller: _nicknameCtrl,
              label: '昵称',
              singleLine: true,
              autofocus: true,
              onSubmitted: (_) => _saveNickname(),
            ),
            OsmiumAnimatedReveal(
              visible: _nicknameError != null,
              child: Padding(
                padding: const EdgeInsets.only(top: 10),
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 8,
                  ),
                  decoration: BoxDecoration(
                    color: OsmiumColors.dangerBg(isDark),
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: MiuixText(
                    _nicknameError ?? '',
                    style: theme.textStyles.body2,
                    color: OsmiumColors.dangerFg(isDark),
                  ),
                ),
              ),
            ),
            const SizedBox(height: 18),
            Row(
              children: [
                Expanded(
                  child: MiuixTextButton(
                    '取消',
                    onPressed: _dismissNicknameDialog,
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: MiuixTextButton(
                    _nicknameSubmitting ? '保存中…' : '保存',
                    enabled: !_nicknameSubmitting,
                    onPressed: _saveNickname,
                    colors: MiuixButtonDefaults.buttonColorsPrimary(context),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildChangeEmailDialog(BuildContext context, AccountSessionData? acct) {
    final theme = MiuixTheme.of(context);
    final colors = theme.colors;
    final isDark = theme.brightness == Brightness.dark;
    final isAddEmail = acct != null && !acct.hasEmail && !acct.hasPassword;

    return MiuixOverlayDialog(
      show: _emailVisible,
      title: isAddEmail ? '绑定邮箱' : '更换绑定邮箱',
      onDismissRequest: _dismissChangeEmailDialog,
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (!isAddEmail) ...[
              MiuixText(
                '当前邮箱：${acct?.email ?? ''}',
                style: theme.textStyles.body2,
                color: colors.onSurfaceVariantSummary,
              ),
              const SizedBox(height: 10),
              MiuixTextField(
                cornerRadius: OsmiumFieldDefaults.cornerRadius,
                insideMargin: OsmiumFieldDefaults.floatingMargin,
                controller: _currentEmailCtrl,
                label: '当前邮箱',
                singleLine: true,
                keyboardType: TextInputType.emailAddress,
                textInputAction: TextInputAction.next,
              ),
              const SizedBox(height: 12),
              MiuixTextField(
                cornerRadius: OsmiumFieldDefaults.cornerRadius,
                insideMargin: OsmiumFieldDefaults.floatingMargin,
                controller: _emailPasswordCtrl,
                label: '当前密码',
                singleLine: true,
                obscureText: _obscureEmailPassword,
                textInputAction: TextInputAction.next,
                trailingIcon: MiuixIconButton(
                  onPressed: () {
                    OsmiumHaptics.selection();
                    setState(
                      () => _obscureEmailPassword = !_obscureEmailPassword,
                    );
                  },
                  minWidth: 34,
                  minHeight: 34,
                  child: Icon(
                    _obscureEmailPassword
                        ? Icons.visibility_off_outlined
                        : Icons.visibility_outlined,
                    size: 18,
                    color: colors.onSurfaceVariantSummary,
                  ),
                ),
              ),
              const SizedBox(height: 12),
            ],
            MiuixTextField(
              cornerRadius: OsmiumFieldDefaults.cornerRadius,
              insideMargin: OsmiumFieldDefaults.floatingMargin,
              controller: _newEmailCtrl,
              label: isAddEmail ? '邮箱地址' : '新邮箱',
              singleLine: true,
              keyboardType: TextInputType.emailAddress,
              textInputAction: TextInputAction.next,
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                Expanded(
                  child: MiuixTextField(
                    cornerRadius: OsmiumFieldDefaults.cornerRadius,
                    insideMargin: OsmiumFieldDefaults.floatingMargin,
                    controller: _emailCodeCtrl,
                    label: '验证码',
                    singleLine: true,
                    keyboardType: TextInputType.number,
                    textInputAction: TextInputAction.done,
                    onSubmitted: (_) => _confirmChangeEmail(),
                  ),
                ),
                const SizedBox(width: 8),
                MiuixTextButton(
                  _emailCodeCooldown > 0
                      ? '${_emailCodeCooldown}s'
                      : (_emailSendingCode ? '…' : '获取'),
                  enabled: !_emailSendingCode && _emailCodeCooldown == 0,
                  onPressed: _sendChangeEmailCode,
                  minHeight: 44,
                ),
              ],
            ),
            OsmiumAnimatedReveal(
              visible: _emailError != null,
              child: Padding(
                padding: const EdgeInsets.only(top: 10),
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 8,
                  ),
                  decoration: BoxDecoration(
                    color: OsmiumColors.dangerBg(isDark),
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: MiuixText(
                    _emailError ?? '',
                    style: theme.textStyles.body2,
                    color: OsmiumColors.dangerFg(isDark),
                  ),
                ),
              ),
            ),
            const SizedBox(height: 18),
            Row(
              children: [
                Expanded(
                  child: MiuixTextButton(
                    '取消',
                    onPressed: _dismissChangeEmailDialog,
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: MiuixTextButton(
                    _emailSubmitting ? '提交中…' : '确认',
                    enabled: !_emailSubmitting,
                    onPressed: _confirmChangeEmail,
                    colors: MiuixButtonDefaults.buttonColorsPrimary(context),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildSetPasswordDialog(BuildContext context, AccountSessionData? acct) {
    final theme = MiuixTheme.of(context);
    final colors = theme.colors;
    final isDark = theme.brightness == Brightness.dark;
    final boundEmail = acct?.email ?? '';

    return MiuixOverlayDialog(
      show: _setPwdVisible,
      title: '设置登录密码',
      onDismissRequest: _dismissSetPasswordDialog,
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (boundEmail.isNotEmpty) ...[
              MiuixText(
                '接收邮箱：$boundEmail',
                style: theme.textStyles.body2,
                color: colors.onSurfaceVariantSummary,
              ),
              const SizedBox(height: 10),
            ],
            MiuixTextField(
              cornerRadius: OsmiumFieldDefaults.cornerRadius,
              insideMargin: OsmiumFieldDefaults.floatingMargin,
              controller: _setPwdConfirmEmailCtrl,
              label: '确认邮箱',
              singleLine: true,
              keyboardType: TextInputType.emailAddress,
              textInputAction: TextInputAction.next,
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                Expanded(
                  child: MiuixTextField(
                    cornerRadius: OsmiumFieldDefaults.cornerRadius,
                    insideMargin: OsmiumFieldDefaults.floatingMargin,
                    controller: _setPwdCodeCtrl,
                    label: '邮箱验证码',
                    singleLine: true,
                    keyboardType: TextInputType.number,
                    textInputAction: TextInputAction.next,
                  ),
                ),
                const SizedBox(width: 8),
                MiuixTextButton(
                  _setPwdCodeCooldown > 0
                      ? '${_setPwdCodeCooldown}s'
                      : (_setPwdSendingCode ? '…' : '获取'),
                  enabled: !_setPwdSendingCode && _setPwdCodeCooldown == 0,
                  onPressed: _sendSetPasswordCode,
                  minHeight: 44,
                ),
              ],
            ),
            const SizedBox(height: 12),
            MiuixTextField(
              cornerRadius: OsmiumFieldDefaults.cornerRadius,
              insideMargin: OsmiumFieldDefaults.floatingMargin,
              controller: _setPwdNewCtrl,
              label: '登录密码（8-128位）',
              singleLine: true,
              obscureText: _obscureSetPwd,
              textInputAction: TextInputAction.next,
              trailingIcon: MiuixIconButton(
                onPressed: () {
                  OsmiumHaptics.selection();
                  setState(() => _obscureSetPwd = !_obscureSetPwd);
                },
                minWidth: 34,
                minHeight: 34,
                child: Icon(
                  _obscureSetPwd
                      ? Icons.visibility_off_outlined
                      : Icons.visibility_outlined,
                  size: 18,
                  color: colors.onSurfaceVariantSummary,
                ),
              ),
            ),
            const SizedBox(height: 12),
            MiuixTextField(
              cornerRadius: OsmiumFieldDefaults.cornerRadius,
              insideMargin: OsmiumFieldDefaults.floatingMargin,
              controller: _setPwdConfirmCtrl,
              label: '确认登录密码',
              singleLine: true,
              obscureText: _obscureSetPwdConfirm,
              textInputAction: TextInputAction.done,
              onSubmitted: (_) => _confirmSetPassword(),
              trailingIcon: MiuixIconButton(
                onPressed: () {
                  OsmiumHaptics.selection();
                  setState(
                    () => _obscureSetPwdConfirm = !_obscureSetPwdConfirm,
                  );
                },
                minWidth: 34,
                minHeight: 34,
                child: Icon(
                  _obscureSetPwdConfirm
                      ? Icons.visibility_off_outlined
                      : Icons.visibility_outlined,
                  size: 18,
                  color: colors.onSurfaceVariantSummary,
                ),
              ),
            ),
            OsmiumAnimatedReveal(
              visible: _setPwdError != null,
              child: Padding(
                padding: const EdgeInsets.only(top: 10),
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 8,
                  ),
                  decoration: BoxDecoration(
                    color: OsmiumColors.dangerBg(isDark),
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: MiuixText(
                    _setPwdError ?? '',
                    style: theme.textStyles.body2,
                    color: OsmiumColors.dangerFg(isDark),
                  ),
                ),
              ),
            ),
            const SizedBox(height: 18),
            Row(
              children: [
                Expanded(
                  child: MiuixTextButton(
                    '取消',
                    onPressed: _dismissSetPasswordDialog,
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: MiuixTextButton(
                    _setPwdSubmitting ? '提交中…' : '确认',
                    enabled: !_setPwdSubmitting,
                    onPressed: _confirmSetPassword,
                    colors: MiuixButtonDefaults.buttonColorsPrimary(context),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildLogoutDialog(BuildContext context) {
    final colors = MiuixTheme.of(context).colors;
    final isDark = MiuixTheme.of(context).brightness == Brightness.dark;
    return MiuixOverlayDialog(
      show: _logoutVisible,
      title: '退出登录',
      onDismissRequest: _closeLogout,
      content: Row(
        children: [
          Expanded(
            child: MiuixTextButton(
              '取消',
              onPressed: _closeLogout,
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: MiuixTextButton(
              '退出',
              onPressed: _logout,
              colors: MiuixButtonColors(
                color: OsmiumColors.dangerBg(isDark),
                disabledColor: colors.disabledSecondaryVariant,
                contentColor: OsmiumColors.dangerFg(isDark),
                disabledContentColor: colors.disabledOnSecondaryVariant,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildOAuthBindDialog(BuildContext context) {
    final theme = MiuixTheme.of(context);
    final colors = theme.colors;
    final label = _oauthProviderLabel(_oauthBindProvider);

    return MiuixOverlayDialog(
      show: _oauthBindDialogVisible,
      title: '绑定$label账号',
      onDismissRequest: _cancelOAuthBindFlow,
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Center(
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 12),
              child: SizedBox(
                width: 28,
                height: 28,
                child: CircularProgressIndicator(
                  strokeWidth: 2.5,
                  color: colors.primary,
                ),
              ),
            ),
          ),
          MiuixText(
            '请在打开的浏览器中完成$label账号授权',
            style: theme.textStyles.body1,
            color: colors.onSurface,
            textAlign: TextAlign.center,
          ),
          const SizedBox(height: 6),
          MiuixText(
            '授权完成后将自动返回应用并完成绑定',
            style: theme.textStyles.body2,
            color: colors.onSurfaceVariantSummary,
            textAlign: TextAlign.center,
          ),
          const SizedBox(height: 18),
          Row(
            children: [
              Expanded(
                child: MiuixTextButton(
                  '取消',
                  onPressed: _cancelOAuthBindFlow,
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: MiuixTextButton(
                  '重新打开',
                  onPressed: () {
                    final url = _oauthBindSession?.authorizeUrl ?? '';
                    if (url.isNotEmpty) {
                      unawaited(
                        ref.read(platformBridgeProvider).openExternalUrl(url),
                      );
                    }
                  },
                  colors: MiuixButtonDefaults.buttonColorsPrimary(context),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildOAuthUnbindDialog(BuildContext context) {
    final theme = MiuixTheme.of(context);
    final colors = theme.colors;
    final isDark = theme.brightness == Brightness.dark;
    final label = _oauthProviderLabel(_oauthUnbindProvider);

    return MiuixOverlayDialog(
      show: _oauthUnbindVisible,
      title: '解除账号绑定',
      onDismissRequest: _dismissOAuthUnbindDialog,
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          MiuixText(
            '确定要解除$label账号的绑定吗？解除后将无法通过$label登录当前账号。',
            style: theme.textStyles.body2,
            color: colors.onSurfaceVariantSummary,
          ),
          const SizedBox(height: 18),
          Row(
            children: [
              Expanded(
                child: MiuixTextButton(
                  '取消',
                  enabled: !_oauthUnbindSubmitting,
                  onPressed: _dismissOAuthUnbindDialog,
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: MiuixTextButton(
                  _oauthUnbindSubmitting ? '处理中…' : '解绑',
                  enabled: !_oauthUnbindSubmitting,
                  onPressed: _confirmOAuthUnbind,
                  colors: MiuixButtonColors(
                    color: OsmiumColors.dangerBg(isDark),
                    disabledColor: colors.disabledSecondaryVariant,
                    contentColor: OsmiumColors.dangerFg(isDark),
                    disabledContentColor: colors.disabledOnSecondaryVariant,
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildLoginKeysDialog(BuildContext context, AccountSessionData? acct) {
    final theme = MiuixTheme.of(context);
    final colors = theme.colors;
    final isDark = theme.brightness == Brightness.dark;
    final canCreate =
        acct != null &&
        acct.hasEmail &&
        !_loginKeysLoading &&
        _loginKeys.length < _loginKeysMax;

    return MiuixOverlayDialog(
      show: _loginKeysVisible,
      title: '登录密钥',
      onDismissRequest: _dismissLoginKeysDialog,
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          MiuixText(
            '使用登录密钥可免密码与两步验证快捷登录Osmium。',
            style: theme.textStyles.body2,
            color: colors.onSurfaceVariantSummary,
          ),
          const SizedBox(height: 12),
          if (_loginKeysLoading && _loginKeys.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 20),
              child: Center(
                child: SizedBox(
                  width: 24,
                  height: 24,
                  child: CircularProgressIndicator(
                    strokeWidth: 2.2,
                    color: colors.primary,
                  ),
                ),
              ),
            )
          else if (_loginKeys.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 16),
              child: MiuixText(
                '暂未创建登录密钥',
                style: theme.textStyles.body2,
                color: colors.onSurfaceVariantSummary,
                textAlign: TextAlign.center,
              ),
            )
          else
            ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 240),
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    for (var i = 0; i < _loginKeys.length; i++) ...[
                      if (i > 0) const SizedBox(height: 8),
                      _buildLoginKeyRow(context, _loginKeys[i]),
                    ],
                  ],
                ),
              ),
            ),
          OsmiumAnimatedReveal(
            visible: _loginKeysError != null,
            child: Padding(
              padding: const EdgeInsets.only(top: 10),
              child: Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 8,
                ),
                decoration: BoxDecoration(
                  color: OsmiumColors.dangerBg(isDark),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: MiuixText(
                  _loginKeysError ?? '',
                  style: theme.textStyles.body2,
                  color: OsmiumColors.dangerFg(isDark),
                ),
              ),
            ),
          ),
          const SizedBox(height: 16),
          Row(
            children: [
              Expanded(
                child: MiuixTextButton(
                  '关闭',
                  onPressed: _dismissLoginKeysDialog,
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: MiuixTextButton(
                  '新建密钥',
                  enabled: canCreate,
                  onPressed: _openCreateLoginKeyDialog,
                  colors: MiuixButtonDefaults.buttonColorsPrimary(context),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildLoginKeyRow(BuildContext context, LoginKeyItemDto item) {
    final theme = MiuixTheme.of(context);
    final colors = theme.colors;
    final isDark = theme.brightness == Brightness.dark;
    final deleting = _deletingKeyIds.contains(item.id);
    final created = _formatKeyTime(item.createdAt);
    final lastUsed = item.lastUsedAt > 0
        ? ' · 最近使用${_formatKeyTime(item.lastUsedAt)}'
        : '';
    final meta = created.isNotEmpty
        ? '${item.keyPrefix} · $created$lastUsed'
        : item.keyPrefix;

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: colors.onSurface.withValues(alpha: isDark ? 0.06 : 0.04),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                MiuixText(
                  item.name,
                  style: theme.textStyles.body1,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                const SizedBox(height: 2),
                MiuixText(
                  meta,
                  style: theme.textStyles.footnote1,
                  color: colors.onSurfaceVariantSummary,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          MiuixTextButton(
            deleting ? '…' : '移除',
            enabled: !deleting,
            onPressed: () => _deleteLoginKey(item.id),
            minHeight: 32,
            colors: MiuixButtonColors(
              color: OsmiumColors.dangerBg(isDark),
              disabledColor: colors.disabledSecondaryVariant,
              contentColor: OsmiumColors.dangerFg(isDark),
              disabledContentColor: colors.disabledOnSecondaryVariant,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildCreateLoginKeyDialog(
    BuildContext context,
    AccountSessionData? acct,
  ) {
    final theme = MiuixTheme.of(context);
    final colors = theme.colors;
    final isDark = theme.brightness == Brightness.dark;
    final boundEmail = acct?.email ?? '';

    return MiuixOverlayDialog(
      show: _createKeyVisible,
      title: '创建登录密钥',
      onDismissRequest: _dismissCreateLoginKeyDialog,
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (boundEmail.isNotEmpty) ...[
              MiuixText(
                '接收邮箱：$boundEmail',
                style: theme.textStyles.body2,
                color: colors.onSurfaceVariantSummary,
              ),
              const SizedBox(height: 10),
            ],
            MiuixTextField(
              cornerRadius: OsmiumFieldDefaults.cornerRadius,
              insideMargin: OsmiumFieldDefaults.floatingMargin,
              controller: _keyConfirmEmailCtrl,
              label: '确认邮箱',
              singleLine: true,
              keyboardType: TextInputType.emailAddress,
              textInputAction: TextInputAction.next,
            ),
            const SizedBox(height: 12),
            MiuixTextField(
              cornerRadius: OsmiumFieldDefaults.cornerRadius,
              insideMargin: OsmiumFieldDefaults.floatingMargin,
              controller: _keyNameCtrl,
              label: '密钥名称（可选）',
              singleLine: true,
              textInputAction: TextInputAction.next,
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                Expanded(
                  child: MiuixTextField(
                    cornerRadius: OsmiumFieldDefaults.cornerRadius,
                    insideMargin: OsmiumFieldDefaults.floatingMargin,
                    controller: _keyOtpCtrl,
                    label: '邮箱验证码',
                    singleLine: true,
                    keyboardType: TextInputType.number,
                    textInputAction: TextInputAction.done,
                    onSubmitted: (_) => _confirmCreateLoginKey(),
                  ),
                ),
                const SizedBox(width: 8),
                MiuixTextButton(
                  _createKeyCooldown > 0
                      ? '${_createKeyCooldown}s'
                      : (_createKeySendingCode ? '…' : '获取'),
                  enabled: !_createKeySendingCode && _createKeyCooldown == 0,
                  onPressed: _sendCreateLoginKeyCode,
                  minHeight: 44,
                ),
              ],
            ),
            OsmiumAnimatedReveal(
              visible: _createKeyError != null,
              child: Padding(
                padding: const EdgeInsets.only(top: 10),
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 8,
                  ),
                  decoration: BoxDecoration(
                    color: OsmiumColors.dangerBg(isDark),
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: MiuixText(
                    _createKeyError ?? '',
                    style: theme.textStyles.body2,
                    color: OsmiumColors.dangerFg(isDark),
                  ),
                ),
              ),
            ),
            const SizedBox(height: 18),
            Row(
              children: [
                Expanded(
                  child: MiuixTextButton(
                    '取消',
                    enabled: !_createKeySubmitting,
                    onPressed: _dismissCreateLoginKeyDialog,
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: MiuixTextButton(
                    _createKeySubmitting ? '创建中…' : '创建',
                    enabled: !_createKeySubmitting,
                    onPressed: _confirmCreateLoginKey,
                    colors: MiuixButtonDefaults.buttonColorsPrimary(context),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildCreatedLoginKeyDialog(BuildContext context) {
    final theme = MiuixTheme.of(context);
    final colors = theme.colors;
    final isDark = theme.brightness == Brightness.dark;

    return MiuixOverlayDialog(
      show: _createdKeyVisible,
      title: '登录密钥已创建',
      onDismissRequest: _dismissCreatedLoginKeyDialog,
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          MiuixText(
            '密钥仅展示这一次，关闭后将无法再次查看，请立即复制并妥善保存。',
            style: theme.textStyles.body2,
            color: colors.onSurfaceVariantSummary,
          ),
          const SizedBox(height: 12),
          Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: colors.onSurface.withValues(alpha: isDark ? 0.08 : 0.05),
              borderRadius: BorderRadius.circular(12),
            ),
            child: SelectableText(
              _createdKeyValue,
              style: OsmiumTheme.monoStyle(
                fontSize: 13,
                color: colors.onSurface,
              ),
            ),
          ),
          const SizedBox(height: 18),
          Row(
            children: [
              Expanded(
                child: MiuixTextButton(
                  _createdKeyCopied ? '已复制' : '复制密钥',
                  onPressed: _copyCreatedLoginKey,
                  colors: MiuixButtonDefaults.buttonColorsPrimary(context),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: MiuixTextButton(
                  '我已保存',
                  onPressed: _dismissCreatedLoginKeyDialog,
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildRecoveryEmailDialog(
    BuildContext context,
    AccountSessionData? acct,
  ) {
    final theme = MiuixTheme.of(context);
    final colors = theme.colors;
    final isDark = theme.brightness == Brightness.dark;
    final hasRec = acct?.hasRecoveryEmail == true;
    final maskedPrimary = acct?.email ?? '';
    final maskedRec = acct?.recoveryEmail ?? '';

    return MiuixOverlayDialog(
      show: _recEmailVisible,
      title: hasRec ? '管理保密邮箱' : '添加保密邮箱',
      onDismissRequest: _dismissRecoveryEmailDialog,
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (hasRec) ...[
              MiuixText(
                '当前保密邮箱：$maskedRec',
                style: theme.textStyles.body2,
                color: colors.onSurfaceVariantSummary,
              ),
              const SizedBox(height: 8),
              Row(
                children: [
                  Expanded(
                    child: MiuixTextButton(
                      '更换',
                      onPressed: () => setState(() {
                        _recEmailRemoveMode = false;
                        _recEmailError = null;
                      }),
                      minHeight: 36,
                      colors: !_recEmailRemoveMode
                          ? MiuixButtonDefaults.buttonColorsPrimary(context)
                          : null,
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: MiuixTextButton(
                      '移除',
                      onPressed: () => setState(() {
                        _recEmailRemoveMode = true;
                        _recEmailError = null;
                      }),
                      minHeight: 36,
                      colors: _recEmailRemoveMode
                          ? MiuixButtonColors(
                              color: OsmiumColors.dangerBg(isDark),
                              disabledColor: colors.disabledSecondaryVariant,
                              contentColor: OsmiumColors.dangerFg(isDark),
                              disabledContentColor:
                                  colors.disabledOnSecondaryVariant,
                            )
                          : null,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 12),
            ],
            MiuixText(
              '当前邮箱：$maskedPrimary',
              style: theme.textStyles.body2,
              color: colors.onSurfaceVariantSummary,
            ),
            const SizedBox(height: 10),
            MiuixTextField(
              cornerRadius: OsmiumFieldDefaults.cornerRadius,
              insideMargin: OsmiumFieldDefaults.floatingMargin,
              controller: _recCurrentEmailCtrl,
              label: '当前邮箱',
              singleLine: true,
              keyboardType: TextInputType.emailAddress,
              textInputAction: TextInputAction.next,
            ),
            const SizedBox(height: 10),
            MiuixTextField(
              cornerRadius: OsmiumFieldDefaults.cornerRadius,
              insideMargin: OsmiumFieldDefaults.floatingMargin,
              controller: _recPwdCtrl,
              label: '当前密码',
              singleLine: true,
              obscureText: _obscureRecPwd,
              textInputAction: TextInputAction.next,
              trailingIcon: MiuixIconButton(
                onPressed: () =>
                    setState(() => _obscureRecPwd = !_obscureRecPwd),
                minWidth: 34,
                minHeight: 34,
                child: Icon(
                  _obscureRecPwd
                      ? Icons.visibility_off_outlined
                      : Icons.visibility_outlined,
                  size: 18,
                  color: colors.onSurfaceVariantSummary,
                ),
              ),
            ),
            if (!_recEmailRemoveMode) ...[
              const SizedBox(height: 10),
              MiuixTextField(
                cornerRadius: OsmiumFieldDefaults.cornerRadius,
                insideMargin: OsmiumFieldDefaults.floatingMargin,
                controller: _recNewEmailCtrl,
                label: '新保密邮箱',
                singleLine: true,
                keyboardType: TextInputType.emailAddress,
                textInputAction: TextInputAction.next,
              ),
            ],
            const SizedBox(height: 10),
            Row(
              children: [
                Expanded(
                  child: MiuixTextField(
                    cornerRadius: OsmiumFieldDefaults.cornerRadius,
                    insideMargin: OsmiumFieldDefaults.floatingMargin,
                    controller: _recOtpCtrl,
                    label: '验证码',
                    singleLine: true,
                    keyboardType: TextInputType.number,
                    textInputAction: TextInputAction.done,
                    onSubmitted: (_) => _confirmRecoveryEmail(),
                  ),
                ),
                const SizedBox(width: 8),
                MiuixTextButton(
                  _recEmailCooldown > 0
                      ? '${_recEmailCooldown}s'
                      : (_recEmailSendingCode ? '…' : '获取'),
                  enabled: !_recEmailSendingCode && _recEmailCooldown == 0,
                  onPressed: _sendRecoveryEmailCode,
                  minHeight: 44,
                ),
              ],
            ),
            OsmiumAnimatedReveal(
              visible: _recEmailError != null,
              child: Padding(
                padding: const EdgeInsets.only(top: 10),
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 8,
                  ),
                  decoration: BoxDecoration(
                    color: OsmiumColors.dangerBg(isDark),
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: MiuixText(
                    _recEmailError ?? '',
                    style: theme.textStyles.body2,
                    color: OsmiumColors.dangerFg(isDark),
                  ),
                ),
              ),
            ),
            const SizedBox(height: 18),
            Row(
              children: [
                Expanded(
                  child: MiuixTextButton(
                    '取消',
                    enabled: !_recEmailSubmitting && !_recEmailSendingCode,
                    onPressed: _dismissRecoveryEmailDialog,
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: MiuixTextButton(
                    _recEmailSubmitting
                        ? '提交中…'
                        : (_recEmailRemoveMode ? '确认移除' : '保存'),
                    enabled: !_recEmailSubmitting && !_recEmailSendingCode,
                    onPressed: _confirmRecoveryEmail,
                    colors: _recEmailRemoveMode
                        ? MiuixButtonColors(
                            color: OsmiumColors.dangerBg(isDark),
                            disabledColor: colors.disabledSecondaryVariant,
                            contentColor: OsmiumColors.dangerFg(isDark),
                            disabledContentColor:
                                colors.disabledOnSecondaryVariant,
                          )
                        : MiuixButtonDefaults.buttonColorsPrimary(context),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _AccountHeroCard extends StatelessWidget {
  const _AccountHeroCard({
    required this.app,
    required this.expanded,
    required this.avatarBusy,
    required this.oauthBindBusy,
    required this.errorText,
    required this.successText,
    required this.onLogin,
    required this.onToggleExpand,
    required this.onPickAvatar,
    required this.onClearAvatar,
    required this.onEditNickname,
    required this.onChangeEmail,
    required this.onManageRecoveryEmail,
    required this.onSetPassword,
    required this.onManageLoginKeys,
    required this.onTapOAuthBinding,
  });

  final AppController app;
  final bool expanded;
  final bool avatarBusy;
  final bool oauthBindBusy;
  final String? errorText;
  final String? successText;
  final VoidCallback onLogin;
  final VoidCallback onToggleExpand;
  final VoidCallback onPickAvatar;
  final VoidCallback onClearAvatar;
  final VoidCallback onEditNickname;
  final VoidCallback onChangeEmail;
  final VoidCallback onManageRecoveryEmail;
  final VoidCallback onSetPassword;
  final VoidCallback onManageLoginKeys;
  final ValueChanged<String> onTapOAuthBinding;

  @override
  Widget build(BuildContext context) {
    final theme = MiuixTheme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final acct = app.account;

    if (!app.isLoggedIn || acct == null) {
      return OsmiumSurfaceCard(
        onPressed: onLogin,
        child: SizedBox(
          height: 112,
          child: Stack(
            fit: StackFit.expand,
            children: [
              OsmiumWaveBackdrop(isDark: isDark),
              Padding(
                padding: const EdgeInsets.fromLTRB(18, 16, 16, 16),
                child: Row(
                  children: [
                    Container(
                      width: 48,
                      height: 48,
                      padding: const EdgeInsets.all(6),
                      decoration: ShapeDecoration(
                        color: Colors.white.withValues(alpha: 0.22),
                        shape: MiuixSquircleBorder(cornerRadius: 15),
                      ),
                      child: ClipRRect(
                        borderRadius: BorderRadius.circular(11),
                        child: Image.asset(
                          'assets/images/osmium_logo.png',
                          fit: BoxFit.cover,
                        ),
                      ),
                    ),
                    const SizedBox(width: 14),
                    Expanded(
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const Text(
                            'Osmium',
                            style: TextStyle(
                              fontFamily: OsmiumTheme.fontFamily,
                              fontSize: 20,
                              fontWeight: FontWeight.w700,
                              height: 1.2,
                              color: Colors.white,
                            ),
                          ),
                          const SizedBox(height: 3),
                          Text(
                            '登录账号',
                            style: TextStyle(
                              fontFamily: OsmiumTheme.fontFamily,
                              fontSize: 13,
                              fontWeight: FontWeight.w500,
                              color: Colors.white.withValues(alpha: 0.88),
                            ),
                          ),
                        ],
                      ),
                    ),
                    Icon(
                      Icons.chevron_right_rounded,
                      color: Colors.white.withValues(alpha: 0.9),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      );
    }

    return _LoggedInAccountCard(
      acct: acct,
      oauthBindings: app.oauthBindings,
      oauthBindingsLoading: app.oauthBindingsLoading,
      oauthBindingsFailed: app.oauthBindingsFailed,
      isDark: isDark,
      expanded: expanded,
      avatarBusy: avatarBusy,
      oauthBindBusy: oauthBindBusy,
      errorText: errorText,
      successText: successText,
      onToggleExpand: onToggleExpand,
      onPickAvatar: onPickAvatar,
      onClearAvatar: onClearAvatar,
      onEditNickname: onEditNickname,
      onChangeEmail: onChangeEmail,
      onManageRecoveryEmail: onManageRecoveryEmail,
      onSetPassword: onSetPassword,
      onManageLoginKeys: onManageLoginKeys,
      onTapOAuthBinding: onTapOAuthBinding,
      onRetryOAuthBindings: () => app.refreshOAuthBindings(),
    );
  }
}

class _LoggedInAccountCard extends StatelessWidget {
  const _LoggedInAccountCard({
    required this.acct,
    required this.oauthBindings,
    required this.oauthBindingsLoading,
    required this.oauthBindingsFailed,
    required this.isDark,
    required this.expanded,
    required this.avatarBusy,
    required this.oauthBindBusy,
    required this.errorText,
    required this.successText,
    required this.onToggleExpand,
    required this.onPickAvatar,
    required this.onClearAvatar,
    required this.onEditNickname,
    required this.onChangeEmail,
    required this.onManageRecoveryEmail,
    required this.onSetPassword,
    required this.onManageLoginKeys,
    required this.onTapOAuthBinding,
    required this.onRetryOAuthBindings,
  });

  final AccountSessionData acct;
  final OAuthBindingsData? oauthBindings;
  final bool oauthBindingsLoading;
  final bool oauthBindingsFailed;
  final bool isDark;
  final bool expanded;
  final bool avatarBusy;
  final bool oauthBindBusy;
  final String? errorText;
  final String? successText;
  final VoidCallback onToggleExpand;
  final VoidCallback onPickAvatar;
  final VoidCallback onClearAvatar;
  final VoidCallback onEditNickname;
  final VoidCallback onChangeEmail;
  final VoidCallback onManageRecoveryEmail;
  final VoidCallback onSetPassword;
  final VoidCallback onManageLoginKeys;
  final ValueChanged<String> onTapOAuthBinding;
  final VoidCallback onRetryOAuthBindings;

  @override
  Widget build(BuildContext context) {
    final theme = MiuixTheme.of(context);
    final colors = theme.colors;
    final avatarBytes = decodeAvatarDataUri(acct.avatarData);
    final displayName = acct.username.isNotEmpty
        ? acct.username
        : (acct.hasEmail && acct.email.isNotEmpty ? acct.email : 'Osmium用户');
    final emailSubtitle = !acct.hasEmail
        ? '未绑定邮箱'
        : (acct.email.isNotEmpty && acct.email != displayName ? acct.email : '');
    final profileComplete = acct.isProfileComplete;
    final canManageEmail = !acct.hasEmail || profileComplete;
    final canSetPassword = acct.hasEmail && !acct.hasPassword;

    return OsmiumSurfaceCard(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          MiuixPressable(
            onPressed: onToggleExpand,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 16, 14, 16),
              child: Row(
                children: [
                  if (avatarBytes != null) ...[
                    ClipOval(
                      child: Image.memory(
                        avatarBytes,
                        width: 48,
                        height: 48,
                        fit: BoxFit.cover,
                        gaplessPlayback: true,
                      ),
                    ),
                    const SizedBox(width: 14),
                  ],
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        MiuixText(
                          displayName,
                          style: theme.textStyles.headline1,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        if (emailSubtitle.isNotEmpty) ...[
                          const SizedBox(height: 2),
                          MiuixText(
                            emailSubtitle,
                            style: theme.textStyles.body2,
                            color: colors.onSurfaceVariantSummary,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ],
                      ],
                    ),
                  ),
                  if (!profileComplete) ...[
                    const SizedBox(width: 8),
                    OsmiumStatusPill(
                      label: '待完善',
                      background: isDark
                          ? const Color(0x33F59E0B)
                          : const Color(0x22D97706),
                      foreground: isDark
                          ? const Color(0xFFFBBF24)
                          : const Color(0xFFB45309),
                    ),
                  ],
                  if (acct.locked) ...[
                    const SizedBox(width: 8),
                    OsmiumStatusPill(
                      label: '已锁定',
                      background: OsmiumColors.dangerBg(isDark),
                      foreground: OsmiumColors.dangerFg(isDark),
                    ),
                  ],
                  if (avatarBusy) ...[
                    const SizedBox(width: 8),
                    SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: colors.primary,
                      ),
                    ),
                  ],
                  const SizedBox(width: 4),
                  AnimatedRotation(
                    turns: expanded ? 0.5 : 0,
                    duration: OsmiumMotion.durationOr(
                      context,
                      OsmiumMotion.small,
                    ),
                    curve: MiuixMotion.standardDecelerate,
                    child: Icon(
                      Icons.keyboard_arrow_down_rounded,
                      size: 22,
                      color: colors.onSurfaceVariantSummary,
                    ),
                  ),
                ],
              ),
            ),
          ),
          if (!profileComplete)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
              child: Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 9,
                ),
                decoration: BoxDecoration(
                  color: isDark
                      ? const Color(0x26F59E0B)
                      : const Color(0x1AD97706),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: MiuixText(
                  !acct.hasEmail
                      ? '为了保障账号安全，请先绑定邮箱并设置登录密码。完成后即可使用远程开关机及修改个人资料。'
                      : '为了保障账号安全，请先设置登录密码。设置完成后即可使用远程开关机及修改个人资料。',
                  style: theme.textStyles.body2,
                  color: isDark
                      ? const Color(0xFFFBBF24)
                      : const Color(0xFFB45309),
                ),
              ),
            ),
          OsmiumAnimatedReveal(
            visible: errorText != null,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
              child: Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 8,
                ),
                decoration: BoxDecoration(
                  color: OsmiumColors.dangerBg(isDark),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: MiuixText(
                  errorText ?? '',
                  style: theme.textStyles.body2,
                  color: OsmiumColors.dangerFg(isDark),
                ),
              ),
            ),
          ),
          OsmiumAnimatedReveal(
            visible: successText != null,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
              child: Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 8,
                ),
                decoration: BoxDecoration(
                  color: isDark
                      ? const Color(0x2610B981)
                      : const Color(0x1A059669),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: MiuixText(
                  successText ?? '',
                  style: theme.textStyles.body2,
                  color: isDark
                      ? const Color(0xFF34D399)
                      : const Color(0xFF047857),
                ),
              ),
            ),
          ),
          AnimatedSize(
            duration: OsmiumMotion.durationOr(context, OsmiumMotion.tabSwitch),
            curve: MiuixMotion.standardDecelerate,
            alignment: Alignment.topCenter,
            child: expanded
                ? Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const OsmiumCardDivider(),
                      _AccountDropdownItem(
                        icon: Icons.photo_camera_outlined,
                        title: '修改头像',
                        trailingTag: !profileComplete
                            ? (acct.hasEmail ? '需先设密码' : '请先完善账号')
                            : null,
                        enabled: !avatarBusy && profileComplete,
                        onTap: onPickAvatar,
                      ),
                      if (avatarBytes != null) ...[
                        const OsmiumCardDivider(),
                        _AccountDropdownItem(
                          icon: Icons.hide_image_outlined,
                          title: '移除头像',
                          trailingTag: !profileComplete
                              ? (acct.hasEmail ? '需先设密码' : '请先完善账号')
                              : null,
                          enabled: !avatarBusy && profileComplete,
                          onTap: onClearAvatar,
                        ),
                      ],
                      const OsmiumCardDivider(),
                      _AccountDropdownItem(
                        icon: Icons.badge_outlined,
                        title: '修改昵称',
                        trailingTag: !profileComplete
                            ? (acct.hasEmail ? '需先设密码' : '请先完善账号')
                            : null,
                        enabled: profileComplete,
                        onTap: onEditNickname,
                      ),
                      const OsmiumCardDivider(),
                      _AccountDropdownItem(
                        icon: Icons.mail_outline_rounded,
                        title: acct.hasEmail ? '更换绑定邮箱' : '绑定邮箱',
                        trailingTag: !acct.hasEmail
                            ? '未绑定'
                            : (!profileComplete ? '需先设密码' : null),
                        enabled: canManageEmail,
                        onTap: onChangeEmail,
                      ),
                      const OsmiumCardDivider(),
                      _AccountDropdownItem(
                        icon: Icons.verified_user_outlined,
                        title: '保密邮箱',
                        trailingTag: !profileComplete
                            ? (acct.hasEmail ? '需先设密码' : '请先完善账号')
                            : (acct.hasRecoveryEmail &&
                                      acct.recoveryEmail.isNotEmpty
                                  ? acct.recoveryEmail
                                  : '未设置'),
                        trailingHighlight:
                            profileComplete && !acct.hasRecoveryEmail,
                        enabled: profileComplete && !acct.locked,
                        onTap: onManageRecoveryEmail,
                      ),
                      if (!acct.hasPassword) ...[
                        const OsmiumCardDivider(),
                        _AccountDropdownItem(
                          icon: Icons.lock_outline_rounded,
                          title: '设置登录密码',
                          trailingTag: acct.hasEmail ? '未设置' : '请先绑定邮箱',
                          enabled: canSetPassword,
                          onTap: onSetPassword,
                        ),
                      ],
                      const OsmiumCardDivider(),
                      _AccountDropdownItem(
                        icon: Icons.vpn_key_outlined,
                        title: '登录密钥',
                        enabled: !acct.locked,
                        onTap: onManageLoginKeys,
                      ),
                      if (oauthBindings == null &&
                          (oauthBindingsLoading || oauthBindingsFailed)) ...[
                        const OsmiumCardDivider(),
                        _AccountDropdownItem(
                          icon: Icons.link_rounded,
                          title: '第三方平台绑定',
                          trailingTag: oauthBindingsFailed ? '点击重试' : '加载中…',
                          trailingHighlight: oauthBindingsFailed,
                          enabled: oauthBindingsFailed,
                          onTap: onRetryOAuthBindings,
                        ),
                      ],
                      if (oauthBindings != null &&
                          oauthBindings!.hasAnyVisible) ...[
                        for (final provider in const [
                          'google',
                          'qq',
                          'wechat',
                        ])
                          if (oauthBindings!.isVisible(provider)) ...[
                            const OsmiumCardDivider(),
                            _buildOAuthBindingRow(
                              provider: provider,
                              isBound: oauthBindings!.isBound(provider),
                              isAvailable: oauthBindings!.isAvailable(provider),
                              profileComplete: profileComplete,
                            ),
                          ],
                      ],
                    ],
                  )
                : const SizedBox.shrink(),
          ),
        ],
      ),
    );
  }

  Widget _buildOAuthBindingRow({
    required String provider,
    required bool isBound,
    required bool isAvailable,
    required bool profileComplete,
  }) {
    final enabled =
        profileComplete &&
        !acct.locked &&
        !oauthBindBusy &&
        (isBound || isAvailable);
    final Widget brandIcon = switch (provider) {
      'google' => const GoogleBrandIcon(size: 19),
      'qq' => const QqBrandIcon(size: 19),
      'wechat' => const WechatBrandIcon(size: 19),
      _ => const Icon(Icons.link_rounded, size: 19),
    };
    final title = switch (provider) {
      'google' => 'Google账号',
      'qq' => 'QQ账号',
      'wechat' => '微信账号',
      _ => provider,
    };
    final String trailingTag = isBound
        ? '已绑定'
        : (!profileComplete
              ? (acct.hasEmail ? '需先设密码' : '请先完善账号')
              : '去绑定');

    return _AccountDropdownItem(
      leading: Opacity(opacity: enabled ? 1.0 : 0.45, child: brandIcon),
      title: title,
      trailingTag: trailingTag,
      trailingHighlight: !isBound && enabled,
      enabled: enabled,
      onTap: () => onTapOAuthBinding(provider),
    );
  }
}

class _AccountDropdownItem extends StatelessWidget {
  const _AccountDropdownItem({
    this.icon,
    this.leading,
    required this.title,
    required this.onTap,
    this.enabled = true,
    this.trailingTag,
    this.trailingHighlight = true,
  });

  final IconData? icon;
  final Widget? leading;
  final String title;
  final VoidCallback onTap;
  final bool enabled;
  final String? trailingTag;
  final bool trailingHighlight;

  @override
  Widget build(BuildContext context) {
    final theme = MiuixTheme.of(context);
    final colors = theme.colors;

    return MiuixPressable(
      onPressed: enabled ? onTap : null,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 13),
        child: Row(
          children: [
            leading ??
                Icon(
                  icon,
                  size: 19,
                  color: enabled
                      ? colors.onSurfaceVariantSummary
                      : colors.disabledOnSecondaryVariant,
                ),
            const SizedBox(width: 12),
            Expanded(
              child: MiuixText(
                title,
                style: theme.textStyles.body1,
                color: enabled
                    ? colors.onSurface
                    : colors.disabledOnSecondaryVariant,
              ),
            ),
            if (trailingTag != null) ...[
              MiuixText(
                trailingTag!,
                style: theme.textStyles.body2,
                color: (enabled && trailingHighlight)
                    ? colors.primary
                    : colors.onSurfaceVariantSummary,
              ),
              const SizedBox(width: 4),
            ],
            Icon(
              Icons.chevron_right_rounded,
              size: 19,
              color: colors.onSurfaceVariantSummary.withValues(alpha: 0.7),
            ),
          ],
        ),
      ),
    );
  }
}
