import 'dart:convert';

import 'package:dio/dio.dart';

import '../../core/constants/osmium_constants.dart';

class AndroidUpdate {
  const AndroidUpdate(this.version, this.versionCode, this.notes, this.apkUri);

  final String version;
  final int versionCode;
  final String notes;
  final Uri? apkUri;
}

class AndroidUpdateService {
  static final _client = Dio(
    BaseOptions(
      baseUrl: OsmiumConstants.defaultApiBaseUrl,
      connectTimeout: const Duration(seconds: 6),
      receiveTimeout: const Duration(seconds: 6),
      followRedirects: true,
    ),
  );

  static List<String> buildGitHubMirrors(
    String repoSlug, {
    String branch = 'main',
    int? cacheBustSeconds,
  }) {
    final clean = repoSlug.trim().replaceAll(RegExp(r'^/+|/+$'), '');
    if (clean.isEmpty || !clean.contains('/') || clean.contains(' ')) {
      return const [];
    }
    final cb =
        cacheBustSeconds ?? (DateTime.now().millisecondsSinceEpoch ~/ 1000);
    // Query fresh/cache-busted origins BEFORE jsDelivr CDN so newly published
    // releases are detected immediately instead of masked by stale CDN caches.
    return [
      'https://ghfast.top/https://raw.githubusercontent.com/$clean/$branch/updates/latest.json?t=$cb',
      'https://raw.githubusercontent.com/$clean/$branch/updates/latest.json?t=$cb',
      'https://fastly.jsdelivr.net/gh/$clean@$branch/updates/latest.json?t=$cb',
    ];
  }

  static Uri? _parseSafeHttpsUri(dynamic raw) {
    if (raw is! String || raw.trim().isEmpty) return null;
    final uri = Uri.tryParse(raw.trim());
    if (uri == null ||
        uri.scheme != 'https' ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty) {
      return null;
    }
    return uri;
  }

  static Uri? _preferChinaMirrorUri(Map<String, dynamic>? downloads) {
    if (downloads == null) return null;
    final explicitCn = _parseSafeHttpsUri(downloads['apk_cn']);
    if (explicitCn != null) return explicitCn;
    final direct = _parseSafeHttpsUri(downloads['apk']);
    if (direct == null) return null;
    if (direct.host.toLowerCase() == 'github.com' ||
        direct.host.toLowerCase() == 'raw.githubusercontent.com') {
      return Uri.tryParse('https://ghfast.top/${direct.toString()}') ?? direct;
    }
    return direct;
  }

  static AndroidUpdate? parseManifestCandidate(
    Map<String, dynamic> rawData,
    int installedVersionCode,
  ) {
    final version = (rawData['version'] ?? '').toString().trim();
    final androidBlock = rawData['android'] is Map<String, dynamic>
        ? rawData['android'] as Map<String, dynamic>
        : rawData;
    final vc =
        (androidBlock['versionCode'] as num?)?.toInt() ??
        (rawData['buildNumber'] as num?)?.toInt() ??
        0;
    if (version.isEmpty || vc <= installedVersionCode || vc > 2147483647) {
      return null;
    }
    final downloads = androidBlock['downloads'] is Map<String, dynamic>
        ? androidBlock['downloads'] as Map<String, dynamic>
        : androidBlock;
    final notes = (rawData['notes'] ?? '').toString().trim();
    return AndroidUpdate(version, vc, notes, _preferChinaMirrorUri(downloads));
  }

  static Future<AndroidUpdate?> check(
    int installedVersionCode, {
    String? githubRepoSlug,
    String languageCode = 'zh-CN',
    Dio? client,
  }) async {
    final http = client ?? _client;
    final repo = (githubRepoSlug != null && githubRepoSlug.trim().isNotEmpty)
        ? githubRepoSlug.trim()
        : OsmiumConstants.defaultGitHubUpdateRepo;

    // 1) Check fresh GitHub static manifest mirrors; never early-return null on
    // a single stale CDN mirror before checking the remaining origins.
    var anyReachable = false;
    for (final mirrorUrl in buildGitHubMirrors(repo)) {
      try {
        final resp = await http.get<dynamic>(
          mirrorUrl,
          options: Options(
            headers: const {
              'Cache-Control': 'no-cache, no-store',
              'Pragma': 'no-cache',
            },
          ),
        );
        final rawData = resp.data is String
            ? jsonDecode(resp.data as String)
            : resp.data;
        if (rawData is! Map<String, dynamic>) continue;

        anyReachable = true;
        final candidate = parseManifestCandidate(rawData, installedVersionCode);
        if (candidate != null) {
          return candidate;
        }
      } catch (_) {
        // Fall through to next mirror
      }
    }

    if (anyReachable) {
      return null;
    }

    // 2) Fallback to legacy signaling server /api/update
    final response = await http.get<Map<String, dynamic>>(
      '/api/update',
      queryParameters: {
        'platform': 'android',
        'lang': languageCode.toLowerCase().startsWith('en') ? 'en-US' : 'zh-CN',
      },
    );
    final manifest = response.data;
    final release = manifest?['data'];
    if (manifest?['ok'] != true || release is! Map<String, dynamic>) {
      return null;
    }

    final version = release['version'];
    final versionCode = release['versionCode'];
    if (version is! String ||
        version.trim().isEmpty ||
        versionCode is! int ||
        versionCode <= installedVersionCode ||
        versionCode > 2147483647) {
      return null;
    }

    final downloads = release['downloads'] is Map<String, dynamic>
        ? release['downloads'] as Map<String, dynamic>
        : null;
    final notes = release['notes'];
    return AndroidUpdate(
      version.trim(),
      versionCode,
      notes is String ? notes.trim() : '',
      _preferChinaMirrorUri(downloads),
    );
  }
}
