import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:osmium_mobile/services/update/android_update_service.dart';

class _StubAdapter implements HttpClientAdapter {
  _StubAdapter(this.handler);

  final ResponseBody Function(RequestOptions options) handler;
  final List<String> requestedUrls = [];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    requestedUrls.add(options.uri.toString());
    return handler(options);
  }

  @override
  void close({bool force = false}) {}
}

void main() {
  test('buildGitHubMirrors puts fresh cache-busted origins ahead of jsDelivr', () {
    final mirrors = AndroidUpdateService.buildGitHubMirrors(
      'heing8848/osmium-next',
      cacheBustSeconds: 1700000000,
    );
    expect(mirrors.length, 3);
    expect(mirrors[0], contains('ghfast.top'));
    expect(mirrors[1], contains('raw.githubusercontent.com'));
    expect(mirrors[2], contains('fastly.jsdelivr.net'));
    expect(mirrors.every((u) => u.contains('?t=1700000000')), isTrue);
  });

  test('stale first mirror does NOT short-circuit before fresh mirror is checked', () async {
    final staleJson = jsonEncode({
      'version': 'next-2.2',
      'buildNumber': 31,
      'android': {
        'versionCode': 31,
        'apk': 'https://github.com/heing8848/osmium-next/releases/download/next-2.2/Osmium-next-2.2-Android.apk',
      },
    });
    final freshJson = jsonEncode({
      'version': 'next-2.5',
      'buildNumber': 34,
      'notes': 'fresh release',
      'android': {
        'versionCode': 34,
        'apk': 'https://github.com/heing8848/osmium-next/releases/download/next-2.5/Osmium-next-2.5-Android.apk',
        'apk_cn': 'https://ghfast.top/https://github.com/heing8848/osmium-next/releases/download/next-2.5/Osmium-next-2.5-Android.apk',
      },
    });

    final adapter = _StubAdapter((req) {
      final url = req.uri.toString();
      if (url.contains('ghfast.top')) {
        return ResponseBody.fromString(
          staleJson,
          200,
          headers: {Headers.contentTypeHeader: ['application/json']},
        );
      }
      return ResponseBody.fromString(
        freshJson,
        200,
        headers: {Headers.contentTypeHeader: ['application/json']},
      );
    });

    final dio = Dio()..httpClientAdapter = adapter;
    final upd = await AndroidUpdateService.check(
      31,
      githubRepoSlug: 'heing8848/osmium-next',
      client: dio,
    );

    expect(adapter.requestedUrls.length, 2,
        reason: 'Must keep querying fresh mirrors after a stale mirror returns <= installedVersionCode');
    expect(upd, isNotNull);
    expect(upd!.version, 'next-2.5');
    expect(upd.versionCode, 34);
    expect(upd.apkUri.toString(), contains('ghfast.top'));
  });
}
