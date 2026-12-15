import 'dart:convert';
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../core/models/account_models.dart';
import '../../core/models/device_identity.dart';

class PeerWindowsCredential {
  const PeerWindowsCredential({
    this.password = '',
    this.pin = '',
    this.autoUnlockOnLockScreen = false,
  });

  final String password;
  final String pin;
  final bool autoUnlockOnLockScreen;

  bool get hasPassword => password.isNotEmpty;
  bool get hasPin => pin.isNotEmpty;
  bool get hasAny => hasPassword || hasPin;

  String resolveSecret({required bool preferPin}) => preferPin
      ? (hasPin ? pin : password)
      : (hasPassword ? password : pin);

  static bool shouldPreferPin({
    required String authPromptKind,
    required bool lockScreenPrefersPin,
  }) {
    if (authPromptKind == 'credential_ui') return true;
    return (authPromptKind == 'lock_screen' || authPromptKind == 'uac') &&
        lockScreenPrefersPin;
  }

  ({String secret, bool usedPin}) resolveSecretForPrompt({
    required String authPromptKind,
    required bool lockScreenPrefersPin,
  }) {
    final preferPin = shouldPreferPin(
      authPromptKind: authPromptKind,
      lockScreenPrefersPin: lockScreenPrefersPin,
    );
    if (preferPin) {
      return hasPin
          ? (secret: pin, usedPin: true)
          : (secret: password, usedPin: false);
    }
    return hasPassword
        ? (secret: password, usedPin: false)
        : (secret: pin, usedPin: true);
  }

  Map<String, dynamic> toJson() => {
    'password': password,
    'pin': pin,
    'autoUnlockOnLockScreen': autoUnlockOnLockScreen,
  };

  factory PeerWindowsCredential.fromJson(Map<String, dynamic> json) {
    return PeerWindowsCredential(
      password: (json['password'] ?? '').toString(),
      pin: (json['pin'] ?? '').toString(),
      autoUnlockOnLockScreen: json['autoUnlockOnLockScreen'] == true,
    );
  }
}

class SecureStorageService {
  static const _kAccountSessionKey = 'osmium_account_session_v1';
  static const _kTurnPasswordKey = 'osmium_turn_password_v1';
  static const _kPeerWinCredPrefix = 'osmium_peer_win_cred_v1_';
  static const _kFallbackPrefix = 'osmium_sec_fb_';

  final FlutterSecureStorage _storage = const FlutterSecureStorage(
    aOptions: AndroidOptions(encryptedSharedPreferences: true),
  );

  // Unsigned/sideloaded iOS IPAs and ad-hoc macOS builds lack a paid Apple
  // Developer keychain-access-groups entitlement (-34018), so fall back cleanly
  // to SharedPreferences when Keychain fails.
  Future<String?> _readSafe(String key) async {
    try {
      final v = await _storage.read(key: key);
      if (v != null && v.isNotEmpty) return v;
    } catch (_) {}
    if (Platform.isIOS || Platform.isMacOS || Platform.isLinux || Platform.isWindows) {
      try {
        final prefs = await SharedPreferences.getInstance();
        return prefs.getString('$_kFallbackPrefix$key');
      } catch (_) {}
    }
    return null;
  }

  Future<void> _writeSafe(String key, String value) async {
    try {
      await _storage.write(key: key, value: value);
      return;
    } catch (_) {
      if (Platform.isIOS || Platform.isMacOS || Platform.isLinux || Platform.isWindows) {
        final prefs = await SharedPreferences.getInstance();
        await prefs.setString('$_kFallbackPrefix$key', value);
        return;
      }
      rethrow;
    }
  }

  Future<void> _deleteSafe(String key) async {
    try {
      await _storage.delete(key: key);
    } catch (_) {}
    if (Platform.isIOS || Platform.isMacOS || Platform.isLinux || Platform.isWindows) {
      try {
        final prefs = await SharedPreferences.getInstance();
        await prefs.remove('$_kFallbackPrefix$key');
      } catch (_) {}
    }
  }

  Future<AccountSessionData?> loadAccountSession() async {
    try {
      final raw = await _readSafe(_kAccountSessionKey);
      if (raw == null || raw.isEmpty) return null;
      final map = jsonDecode(raw) as Map<String, dynamic>;
      return AccountSessionData.fromStoredJson(map);
    } catch (_) {
      return null;
    }
  }

  Future<void> saveAccountSession(AccountSessionData session) async {
    await _writeSafe(_kAccountSessionKey, jsonEncode(session.toJson()));
  }

  Future<void> clearAccountSession() async {
    await _deleteSafe(_kAccountSessionKey);
  }

  Future<String> loadTurnPassword() async {
    try {
      return await _readSafe(_kTurnPasswordKey) ?? '';
    } catch (_) {
      return '';
    }
  }

  Future<void> saveTurnPassword(String password) async {
    try {
      if (password.isEmpty) {
        await _deleteSafe(_kTurnPasswordKey);
      } else {
        await _writeSafe(_kTurnPasswordKey, password);
      }
    } catch (_) {}
  }

  Future<PeerWindowsCredential> loadPeerWindowsCredential(
    String deviceId,
  ) async {
    final norm = DeviceIdentity.normalizeDeviceId(deviceId);
    if (norm.isEmpty) return const PeerWindowsCredential();
    try {
      final raw = await _readSafe('$_kPeerWinCredPrefix$norm');
      if (raw == null || raw.isEmpty) return const PeerWindowsCredential();
      final map = jsonDecode(raw);
      if (map is Map<String, dynamic>) {
        return PeerWindowsCredential.fromJson(map);
      }
      if (map is Map) {
        return PeerWindowsCredential.fromJson(Map<String, dynamic>.from(map));
      }
    } catch (_) {}
    return const PeerWindowsCredential();
  }

  Future<void> savePeerWindowsCredential(
    String deviceId,
    PeerWindowsCredential cred,
  ) async {
    final norm = DeviceIdentity.normalizeDeviceId(deviceId);
    if (norm.isEmpty) return;
    try {
      if (!cred.hasAny) {
        await _deleteSafe('$_kPeerWinCredPrefix$norm');
      } else {
        await _writeSafe(
          '$_kPeerWinCredPrefix$norm',
          jsonEncode(cred.toJson()),
        );
      }
    } catch (_) {}
  }

  Future<void> clearPeerWindowsCredential(String deviceId) async {
    final norm = DeviceIdentity.normalizeDeviceId(deviceId);
    if (norm.isEmpty) return;
    try {
      await _deleteSafe('$_kPeerWinCredPrefix$norm');
    } catch (_) {}
  }
}
