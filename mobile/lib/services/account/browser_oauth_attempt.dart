import 'dart:async';

import '../../core/models/account_models.dart';
import '../engine/platform_bridge.dart';
import 'account_service.dart';

/// One browser launch per server-issued URL. Retrying creates another attempt.
class BrowserOAuthAttempt {
  BrowserOAuthAttempt(this._account, this._bridge, {required this.intent});

  final AccountService _account;
  final PlatformBridge _bridge;
  final String intent;
  final _result = Completer<AccountApiResult<OAuthStatusData>?>();
  OAuthStartData? _session;
  StreamSubscription<String>? _links;
  Timer? _timer;
  Timer? _deadline;
  bool _polling = false;
  bool _browserFailed = false;

  Future<AccountApiResult<OAuthStatusData>?> run(
    Future<AccountApiResult<OAuthStartData>> request, {
    required void Function() onOpened,
  }) async {
    final start = await request;
    final session = start.data;
    if (_result.isCompleted) {
      if (session != null) _revoke(session);
      return null;
    }
    if (!start.ok ||
        session == null ||
        session.authorizeUrl.isEmpty ||
        session.state.isEmpty ||
        session.pollSecret.isEmpty ||
        session.pollUrl.isEmpty) {
      return AccountApiResult(
        ok: false,
        httpStatusCode: start.httpStatusCode,
        message: start.message.isNotEmpty
            ? start.message
            : intent == 'bind'
            ? '发起绑定失败，请重试'
            : '发起登录失败，请重试',
      );
    }
    _session = session;
    _deadline = Timer(
      Duration(seconds: session.expiresIn),
      () => _fail(intent == 'bind' ? '账号绑定未完成，请重试' : '登录授权已超时，请重试'),
    );
    _links = _bridge.deepLinks.listen((link) {
      final uri = Uri.tryParse(link);
      if (uri == null ||
          uri.scheme != 'osmium' ||
          uri.host != 'oauth-done' ||
          uri.queryParameters['state'] != session.state ||
          (uri.queryParameters['intent'] ?? intent) != intent) {
        return;
      }
      // The return link is a hint, never proof of a successful sign-in.
      if (uri.queryParameters['ok'] == '0') _browserFailed = true;
      unawaited(_poll());
    });
    final opened = await _bridge.openExternalUrl(session.authorizeUrl);
    if (!_result.isCompleted) {
      if (!opened) {
        _fail('未能打开浏览器，请检查系统默认浏览器设置');
      } else {
        onOpened();
        _timer = Timer.periodic(
          Duration(milliseconds: session.pollIntervalMs.clamp(1000, 3000)),
          (_) => unawaited(_poll()),
        );
      }
    }
    return _result.future;
  }

  Future<void> _poll() async {
    final session = _session;
    if (session == null || _result.isCompleted || _polling) return;
    _polling = true;
    try {
      final response = await _account.pollOAuthStatus(
        pollUrl: session.pollUrl,
        pollSecret: session.pollSecret,
      );
      if (_result.isCompleted) return;
      final pending =
          response.isPending ||
          response.httpStatusCode == 0 ||
          (response.ok && response.data?.state == 'pending');
      if (pending) {
        // Reusing a spent launch URL can leave the server session pending.
        if (_browserFailed) _fail('授权链接已失效或已取消，请重新授权。');
        return;
      }
      _finish(response);
    } finally {
      _polling = false;
    }
  }

  void _revoke(OAuthStartData session) {
    unawaited(
      _account.cancelOAuthLogin(
        state: session.state,
        pollSecret: session.pollSecret,
      ),
    );
  }

  void _fail(String message) => _finish(
    AccountApiResult(ok: false, httpStatusCode: 0, message: message),
    revoke: true,
  );

  void cancel() => _finish(null, revoke: true);

  void _finish(
    AccountApiResult<OAuthStatusData>? value, {
    bool revoke = false,
  }) {
    if (_result.isCompleted) return;
    _timer?.cancel();
    _deadline?.cancel();
    _links?.cancel();
    final session = _session;
    _session = null;
    if (revoke && session != null) _revoke(session);
    _result.complete(value);
  }
}
