import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_miuix/miuix.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:osmium_mobile/core/models/account_models.dart';
import 'package:osmium_mobile/core/theme/osmium_theme.dart';
import 'package:osmium_mobile/services/account/account_service.dart';
import 'package:osmium_mobile/services/engine/platform_bridge.dart';
import 'package:osmium_mobile/services/storage/secure_storage_service.dart';
import 'package:osmium_mobile/state/app_controller.dart';
import 'package:osmium_mobile/ui/auth/login_page.dart';

class _Browser extends PlatformBridge {
  final links = StreamController<String>.broadcast();
  final urls = <String>[];
  @override
  Stream<String> get deepLinks => links.stream;
  @override
  Future<bool> openExternalUrl(String url) async {
    urls.add(url);
    return true;
  }
}

class _Storage extends SecureStorageService {
  final saved = <String>[];
  @override
  Future<void> saveAccountSession(AccountSessionData session) async {
    saved.add(session.userId);
  }
}

class _Fixture {
  final browser = _Browser();
  final storage = _Storage();
  final canceled = <String>[];
  final polls = <String>[];
  int starts = 0;
  int ttl = 300;
  Future<Map<String, dynamic>> Function(String) status = (_) async => {
    'state': 'pending',
  };

  Future<void> show(WidgetTester tester) async {
    tester.view.physicalSize = const Size(430, 950);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final dio = Dio();
    dio.interceptors.add(
      InterceptorsWrapper(
        onRequest: (options, handler) async {
          final Map<String, dynamic> data;
          switch (options.uri.path.split('/').last) {
            case 'providers':
              data = {'google': true};
            case 'start':
              final id = 's${++starts}';
              data = {
                'state': id,
                'provider': 'google',
                'poll_secret': 'proof-$id',
                'poll_url': '/api/auth/oauth/status?state=$id',
                'authorize_url': 'https://example.org/launch?state=$id',
                'expires_in': ttl,
              };
            case 'cancel':
              canceled.add(options.data['state']);
              data = {};
            case 'status':
              final id = options.uri.queryParameters['state']!;
              polls.add(id);
              expect(options.headers['X-OAuth-Secret'], 'proof-$id');
              data = await status(id);
            default:
              throw StateError('Unexpected ${options.uri.path}');
          }
          handler.resolve(
            Response(
              requestOptions: options,
              statusCode: 200,
              data: {'ok': true, 'code': 0, 'data': data},
            ),
          );
        },
      ),
    );
    final service = AccountService(storage, dio: dio);
    addTearDown(service.dispose);
    addTearDown(browser.links.close);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          accountServiceProvider.overrideWithValue(service),
          platformBridgeProvider.overrideWithValue(browser),
        ],
        child: MaterialApp(
          builder: (context, child) => MiuixTheme(
            data: MiuixThemeData(
              colors: OsmiumTheme.lightColors(),
              textStyles: OsmiumTheme.textStyles(),
              brightness: Brightness.light,
            ),
            child: Material(type: MaterialType.transparency, child: child!),
          ),
          home: const Scaffold(body: Text('Home')),
          initialRoute: '/login',
          routes: {'/login': (_) => const LoginPage()},
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump();
    await tap(tester, 'Google');
  }

  Future<void> tap(WidgetTester tester, String label) async {
    final button = find.text(label);
    await tester.ensureVisible(button);
    await tester.tap(button);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 450));
  }

  void back(String id, int ok) =>
      browser.links.add('osmium://oauth-done?state=$id&ok=$ok&intent=login');
}

void main() {
  testWidgets(
    'retry launches a new link and late authorization cannot sign in',
    (tester) async {
      final old = Completer<Map<String, dynamic>>();
      final f = _Fixture();
      f.status = (id) =>
          id == 's1' ? old.future : Future.value({'state': 'pending'});
      await f.show(tester);
      await tester.pump(const Duration(seconds: 2));
      expect(f.polls, ['s1']);
      await f.tap(tester, '重新授权');
      expect(f.browser.urls, [
        'https://example.org/launch?state=s1',
        'https://example.org/launch?state=s2',
      ]);
      expect(f.canceled, ['s1']);
      old.complete({
        'state': 'completed',
        'session': {'user_id': 'old', 'ltoken': 'a', 'stoken': 'b'},
      });
      f.back('s1', 0);
      await tester.pump();
      expect(f.storage.saved, isEmpty);
      expect(f.polls, ['s1']);
      f.back('s2', 0);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      expect(f.canceled, ['s1', 's2']);
      expect(find.text('授权链接已失效或已取消，请重新授权。'), findsOneWidget);
    },
  );

  testWidgets('pending login times out and stops polling', (tester) async {
    final f = _Fixture()..ttl = 3;
    await f.show(tester);
    await tester.pump(const Duration(seconds: 4));
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.text('登录授权已超时，请重试'), findsOneWidget);
    expect(f.canceled, ['s1']);
    final count = f.polls.length;
    await tester.pump(const Duration(seconds: 4));
    expect(f.polls, hasLength(count));
  });

  testWidgets('server challenge still asks for a second factor', (
    tester,
  ) async {
    final f = _Fixture();
    f.status = (_) async => {
      'state': 'two_fa_required',
      'two_fa_token': 'challenge',
    };
    await f.show(tester);
    f.back('s1', 1);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    await tester.pump(const Duration(milliseconds: 500));
    expect(f.polls, ['s1']);
    expect(find.text('6位动态验证码'), findsOneWidget);
    expect(f.storage.saved, isEmpty);
  });

  testWidgets('only a confirmed session signs in and returns home', (
    tester,
  ) async {
    final f = _Fixture();
    await f.show(tester);
    f.back('s1', 1);
    await tester.pump();
    expect(f.storage.saved, isEmpty);
    f.status = (_) async => {
      'state': 'completed',
      'session': {'user_id': 'active', 'ltoken': 'a', 'stoken': 'b'},
    };
    await tester.pump(const Duration(seconds: 2));
    await tester.pump(const Duration(milliseconds: 500));
    expect(f.storage.saved, ['active']);
    expect(find.text('Home'), findsOneWidget);
  });
}
