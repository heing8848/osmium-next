import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import '../../core/models/device_identity.dart';
import '../../core/models/osmium_settings.dart';
import '../../core/utils/platform_info.dart';
import 'secure_storage_service.dart';

class SettingsRepository {
  SettingsRepository([SecureStorageService? secureStorage])
    : _secureStorage = secureStorage ?? SecureStorageService();

  static const _kDeviceId = 'osmium_device_id';
  static const _kDeviceSecret = 'osmium_device_secret';
  static const _kDeviceName = 'osmium_device_name';
  static const _kSettings = 'osmium_settings_v1';
  static const _kInitialLanguageSelection = 'osmium_initial_language_selection_v1';
  static const _kHistory = 'osmium_conn_history_v1';
  static const _kLastAnnouncedUpdate = 'osmium_last_announced_update';
  static const _kLastLocalTransferPath = 'osmium_ft_last_local_path_v1';
  static const _kLastRemoteTransferPaths = 'osmium_ft_last_remote_paths_v1';

  final SecureStorageService _secureStorage;
  SharedPreferences? _prefs;

  Future<SharedPreferences> _ensurePrefs() async {
    return _prefs ??= await SharedPreferences.getInstance();
  }

  Future<int?> loadLastAnnouncedUpdate() async {
    final prefs = await _ensurePrefs();
    return prefs.getInt(_kLastAnnouncedUpdate);
  }

  Future<void> saveLastAnnouncedUpdate(int versionCode) async {
    final prefs = await _ensurePrefs();
    await prefs.setInt(_kLastAnnouncedUpdate, versionCode);
  }

  Future<DeviceIdentity> loadOrCreateIdentity() async {
    final prefs = await _ensurePrefs();
    var id = prefs.getString(_kDeviceId) ?? '';
    if (DeviceIdentity.normalizeDeviceId(id).length != 9) {
      id = DeviceIdentity.generateDeviceId();
      await prefs.setString(_kDeviceId, id);
    }
    var secret = (prefs.getString(_kDeviceSecret) ?? '').trim();
    if (secret.length < 16) {
      secret = DeviceIdentity.generateDeviceSecret();
      await prefs.setString(_kDeviceSecret, secret);
    }
    var name = prefs.getString(_kDeviceName) ?? '';
    if (name.trim().isEmpty) {
      name = PlatformInfo.defaultDeviceName;
      await prefs.setString(_kDeviceName, name);
    }
    return DeviceIdentity(deviceId: id, deviceName: name, deviceSecret: secret);
  }

  Future<void> saveAssignedDeviceIdentity({
    required String deviceId,
    String? deviceSecret,
  }) async {
    final normalized = DeviceIdentity.normalizeDeviceId(deviceId);
    if (normalized.length < 6 || normalized.length > 12) return;
    final prefs = await _ensurePrefs();
    await prefs.setString(_kDeviceId, normalized);
    if (deviceSecret != null && deviceSecret.trim().length >= 16) {
      await prefs.setString(_kDeviceSecret, deviceSecret.trim());
    }
  }

  Future<void> saveDeviceName(String name) async {
    final prefs = await _ensurePrefs();
    await prefs.setString(_kDeviceName, name.trim());
  }

  Future<bool> needsInitialLanguageSelection() async {
    final prefs = await _ensurePrefs();
    // Existing installs already have a settings blob. Only a fresh install
    // gets the first-launch language picker.
    return !prefs.containsKey(_kSettings) &&
        prefs.getBool(_kInitialLanguageSelection) != true;
  }

  Future<void> markInitialLanguageSelectionComplete() async {
    final prefs = await _ensurePrefs();
    await prefs.setBool(_kInitialLanguageSelection, true);
  }

  Future<OsmiumSettings> loadSettings() async {
    final prefs = await _ensurePrefs();
    final raw = prefs.getString(_kSettings);
    final turnPwd = await _secureStorage.loadTurnPassword();
    if (raw == null || raw.isEmpty) {
      // Fresh installs start in system mode. The model default stays Chinese
      // for in-memory callers and legacy behavior outside persisted storage.
      const fresh = OsmiumSettings(languageCode: 'system');
      return turnPwd.isEmpty ? fresh : fresh.copyWith(turnPassword: turnPwd);
    }
    try {
      final map = jsonDecode(raw) as Map<String, dynamic>;
      final base = OsmiumSettings.fromJson(map);
      return turnPwd.isEmpty ? base : base.copyWith(turnPassword: turnPwd);
    } catch (_) {
      return turnPwd.isEmpty
          ? const OsmiumSettings()
          : OsmiumSettings(turnPassword: turnPwd);
    }
  }

  Future<void> saveSettings(OsmiumSettings settings) async {
    final prefs = await _ensurePrefs();
    await prefs.setString(_kSettings, jsonEncode(settings.toJson()));
    await _secureStorage.saveTurnPassword(settings.turnPassword);
  }

  Future<List<ConnectionHistoryEntry>> loadHistory() async {
    final prefs = await _ensurePrefs();
    final raw = prefs.getString(_kHistory);
    if (raw == null || raw.isEmpty) return const [];
    try {
      final list = jsonDecode(raw) as List<dynamic>;
      return list
          .whereType<Map<String, dynamic>>()
          .map(ConnectionHistoryEntry.fromJson)
          .toList();
    } catch (_) {
      return const [];
    }
  }

  Future<List<ConnectionHistoryEntry>> upsertHistory(
    ConnectionHistoryEntry entry,
  ) async {
    final current = List<ConnectionHistoryEntry>.from(await loadHistory());
    current.removeWhere((e) => e.deviceId == entry.deviceId);
    current.insert(0, entry);
    if (current.length > 20) {
      current.removeRange(20, current.length);
    }
    final prefs = await _ensurePrefs();
    await prefs.setString(
      _kHistory,
      jsonEncode(current.map((e) => e.toJson()).toList()),
    );
    return current;
  }

  Future<List<ConnectionHistoryEntry>> removeHistory(String deviceId) async {
    final current = List<ConnectionHistoryEntry>.from(await loadHistory());
    current.removeWhere((e) => e.deviceId == deviceId);
    final prefs = await _ensurePrefs();
    await prefs.setString(
      _kHistory,
      jsonEncode(current.map((e) => e.toJson()).toList()),
    );
    return current;
  }

  Future<String> loadLastLocalTransferPath() async {
    final prefs = await _ensurePrefs();
    return prefs.getString(_kLastLocalTransferPath) ?? '';
  }

  Future<void> saveLastLocalTransferPath(String path) async {
    final prefs = await _ensurePrefs();
    await prefs.setString(_kLastLocalTransferPath, path);
  }

  Future<String> loadLastRemoteTransferPath(String deviceId) async {
    final key = DeviceIdentity.normalizeDeviceId(deviceId);
    final mapKey = key.isEmpty ? deviceId.trim() : key;
    if (mapKey.isEmpty) return '';
    final prefs = await _ensurePrefs();
    final raw = prefs.getString(_kLastRemoteTransferPaths);
    if (raw == null || raw.isEmpty) return '';
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map<String, dynamic>) {
        return decoded[mapKey]?.toString() ?? '';
      }
    } catch (_) {}
    return '';
  }

  Future<void> saveLastRemoteTransferPath(String deviceId, String path) async {
    final key = DeviceIdentity.normalizeDeviceId(deviceId);
    final mapKey = key.isEmpty ? deviceId.trim() : key;
    if (mapKey.isEmpty) return;
    final prefs = await _ensurePrefs();
    final map = <String, String>{};
    final raw = prefs.getString(_kLastRemoteTransferPaths);
    if (raw != null && raw.isNotEmpty) {
      try {
        final decoded = jsonDecode(raw);
        if (decoded is Map<String, dynamic>) {
          for (final e in decoded.entries) {
            map[e.key] = e.value?.toString() ?? '';
          }
        }
      } catch (_) {}
    }
    map[mapKey] = path;
    await prefs.setString(_kLastRemoteTransferPaths, jsonEncode(map));
  }
}
