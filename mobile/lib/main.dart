import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'app.dart';
import 'services/storage/crash_log.dart';
import 'services/storage/secure_storage_service.dart';
import 'state/app_controller.dart';

/// Ensures signaling, relay, and API sockets bypass local system HTTP proxies
/// (Clash / Mihomo / v2ray / Shadowrocket) when [bypassLocalProxy] is enabled.
class OsmiumHttpOverrides extends HttpOverrides {
  static bool bypassLocalProxy = true;

  @override
  HttpClient createHttpClient(SecurityContext? context) {
    final client = super.createHttpClient(context);
    client.findProxy = (uri) =>
        bypassLocalProxy ? 'DIRECT' : HttpClient.findProxyFromEnvironment(uri);
    return client;
  }
}

Future<void> main() async {
  HttpOverrides.global = OsmiumHttpOverrides();
  WidgetsFlutterBinding.ensureInitialized();
  await CrashLog.initialize();
  await SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
  // Read the saved sign-in before the first frame, so a returning user opens
  // signed in while the token and device list refresh behind it.
  final session = await SecureStorageService().loadAccountSession().timeout(
    const Duration(seconds: 2),
    onTimeout: () => null,
  );
  runApp(
    ProviderScope(
      overrides: [savedAccountSessionProvider.overrideWithValue(session)],
      child: const OsmiumApp(),
    ),
  );
}
