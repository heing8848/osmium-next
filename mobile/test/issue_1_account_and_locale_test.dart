import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:osmium_mobile/core/constants/osmium_constants.dart';
import 'package:osmium_mobile/core/localization/app_localizations.dart';
import 'package:osmium_mobile/core/models/osmium_settings.dart';
import 'package:osmium_mobile/services/account/account_service.dart';
import 'package:osmium_mobile/services/storage/secure_storage_service.dart';

void main() {
  test(
    'persists the selected mobile language and supports system fallback',
    () {
      expect(const OsmiumSettings().languageCode, 'zh-CN');

      const english = OsmiumSettings(languageCode: 'en-US');
      final restored = OsmiumSettings.fromJson(english.toJson());
      expect(restored.languageCode, 'en-US');
      expect(
        OsmiumSettings.fromJson({'languageCode': 'en'}).languageCode,
        'en-US',
      );
      expect(
        OsmiumSettings.fromJson({'languageCode': 'system'}).languageCode,
        'system',
      );
      expect(OsmiumSettings.fromJson({}).languageCode, 'zh-CN');
      expect(
        OsmiumSettings.fromJson({'languageCode': 'fr-FR'}).languageCode,
        'en-US',
      );
    },
  );

  test('system language keeps Chinese and falls back to English', () {
    expect(
      AppLocalizations.resolveSystemLocale(const Locale('zh', 'TW')),
      const Locale('zh', 'CN'),
    );
    expect(
      AppLocalizations.resolveSystemLocale(const Locale('fr', 'FR')),
      const Locale('en', 'US'),
    );
    expect(
      AppLocalizations.apiLanguageCode('system', systemLocale: const Locale('fr')),
      'en-US',
    );
    expect(
      AppLocalizations.apiLanguageCode('system', systemLocale: const Locale('zh')),
      'zh-CN',
    );
  });

  test(
    'account API keeps protocol compatibility and reports the release version',
    () {
      final dio = Dio();
      final service = AccountService(SecureStorageService(), dio: dio);

      expect(
        dio.options.headers[OsmiumConstants.clientVersionHeader],
        OsmiumConstants.protocolVersion,
      );
      expect(
        dio.options.headers[OsmiumConstants.appVersionHeader],
        OsmiumConstants.displayVersion,
      );

      service.dispose();
    },
  );
}
