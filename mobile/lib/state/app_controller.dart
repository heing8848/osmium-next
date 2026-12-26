import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../core/constants/osmium_constants.dart';
import '../core/models/account_models.dart';
import '../core/models/device_identity.dart';
import '../core/models/mirrored_notification.dart';
import '../core/models/osmium_settings.dart';
import '../core/utils/platform_info.dart';
import '../main.dart' show OsmiumHttpOverrides;
import '../services/account/account_service.dart';
import '../services/engine/osmium_engine.dart';
import '../services/engine/platform_bridge.dart';
import '../services/network/wake_on_lan_service.dart';
import '../services/session/android_host_controller.dart';
import '../services/signaling/signaling_client.dart';
import '../services/storage/device_wallpaper_store.dart';
import '../services/storage/secure_storage_service.dart';
import '../services/storage/settings_repository.dart';
import '../services/storage/storage_manager_service.dart';

final secureStorageProvider = Provider<SecureStorageService>(
  (ref) => SecureStorageService(),
);
final settingsRepositoryProvider = Provider<SettingsRepository>(
  (ref) => SettingsRepository(ref.read(secureStorageProvider)),
);
final deviceWallpaperStoreProvider = Provider<DeviceWallpaperStore>(
  (ref) => DeviceWallpaperStore(),
);
final osmiumEngineProvider = Provider<OsmiumEngine>((ref) => OsmiumEngine());
final platformBridgeProvider = Provider<PlatformBridge>(
  (ref) => PlatformBridge(),
);

/// The sign-in saved on disk, read before the first frame in `main`.
final savedAccountSessionProvider = Provider<AccountSessionData?>(
  (ref) => null,
);

final accountServiceProvider = Provider<AccountService>((ref) {
  final svc = AccountService(
    ref.read(secureStorageProvider),
    savedSession: ref.read(savedAccountSessionProvider),
  );
  ref.onDispose(svc.dispose);
  return svc;
});

final signalingClientProvider = Provider<SignalingClient>((ref) {
  final client = SignalingClient();
  ref.onDispose(client.dispose);
  return client;
});

class PeerRouteBadge {
  const PeerRouteBadge({
    required this.routeCode,
    required this.label,
    required this.verified,
  });

  /// 1=LAN, 2=IPv6, 3=P2P, 4=Relay, 5=Tailscale
  final int routeCode;
  final String label;
  final bool verified;
}

class AppController extends ChangeNotifier {
  AppController({
    required this.settingsRepo,
    required this.accountService,
    required this.signaling,
    required this.engine,
    required this.platformBridge,
    DeviceWallpaperStore? wallpaperStore,
  }) : wallpaperStore = wallpaperStore ?? DeviceWallpaperStore(),
       _account = accountService.session,
       // A saved sign-in shows device placeholders until the list arrives.
       _refreshingDevices = accountService.isLoggedIn {
    hostController = AndroidHostController(
      engine: engine,
      platformBridge: platformBridge,
      signaling: signaling,
      getSettings: () => _settings,
    );
    hostController.addListener(_onHostControllerChanged);
  }

  final SettingsRepository settingsRepo;
  final AccountService accountService;
  final SignalingClient signaling;
  final OsmiumEngine engine;
  final PlatformBridge platformBridge;
  final DeviceWallpaperStore wallpaperStore;
  late final AndroidHostController hostController;

  void _onHostControllerChanged() {
    notifyListeners();
  }

  bool _initialized = false;
  bool get initialized => _initialized;

  bool _needsInitialLanguageSelection = false;
  bool get needsInitialLanguageSelection => _needsInitialLanguageSelection;

  DeviceIdentity _identity = const DeviceIdentity(
    deviceId: '000000000',
    deviceName: 'Osmium Mobile',
  );
  DeviceIdentity get identity => _identity;

  OsmiumSettings _settings = const OsmiumSettings();
  OsmiumSettings get settings => _settings;

  List<ConnectionHistoryEntry> _history = const [];
  List<ConnectionHistoryEntry> get history => _history;

  AccountSessionData? _account;
  AccountSessionData? get account => _account;
  bool get isLoggedIn => accountService.isLoggedIn;
  bool get isProfileComplete => _account?.isProfileComplete ?? false;

  OAuthBindingsData? _oauthBindings;
  OAuthBindingsData? get oauthBindings => _oauthBindings;
  bool _oauthBindingsLoading = false;
  bool get oauthBindingsLoading => _oauthBindingsLoading;
  bool _oauthBindingsFailed = false;
  bool get oauthBindingsFailed => _oauthBindingsFailed;

  List<AccountDeviceDto> _accountDevices = const [];
  List<AccountDeviceDto> get accountDevices => _accountDevices;

  List<QuickLaunchAppDto> _quickLaunchApps = const [];
  List<QuickLaunchAppDto> get quickLaunchApps => _quickLaunchApps;

  bool _refreshingQuickLaunch = false;
  bool get refreshingQuickLaunch => _refreshingQuickLaunch;

  static const String _notifHistoryPrefsKey = 'osmium_notification_history_v1';
  static const String _cachedDevicesPrefsKey = 'osmium_cached_account_devices_v1';
  final Map<String, int> _directOnlineSeenMs = <String, int>{};
  bool _directDiscoveryInFlight = false;
  List<MirroredNotificationItem> _notifications = const [];
  List<MirroredNotificationItem> get notifications => _notifications;
  int get unreadNotificationCount =>
      _notifications.where((n) => !n.isOutgoing && !n.isRead).length;

  Map<String, String> _deviceWallpapers = const {};
  String? wallpaperPathFor(String deviceId) =>
      _deviceWallpapers[DeviceIdentity.normalizeDeviceId(deviceId)];

  final Map<String, PeerRouteBadge> _peerRouteBadges = {};
  PeerRouteBadge? routeBadgeFor(String deviceId) =>
      _peerRouteBadges[DeviceIdentity.normalizeDeviceId(deviceId)];

  static PeerRouteBadge _routeBadgeFromCode(int code, {required bool verified}) {
    final label = switch (code) {
      1 => 'LAN 直连',
      2 => 'IPv6 直连',
      4 => '云端中继',
      5 => 'Tailscale',
      _ => 'P2P 直连',
    };
    return PeerRouteBadge(routeCode: code, label: label, verified: verified);
  }

  void recordVerifiedRoute(String deviceId, String routeLabel) {
    final norm = DeviceIdentity.normalizeDeviceId(deviceId);
    if (norm.isEmpty) return;
    final lower = routeLabel.trim().toLowerCase();
    final code = switch (lower) {
      'lan' => 1,
      'ipv6' => 2,
      'relay' => 4,
      'tailscale' => 5,
      'p2p' => 3,
      _ => 0,
    };
    if (code <= 0) return;
    final next = _routeBadgeFromCode(code, verified: true);
    final prev = _peerRouteBadges[norm];
    if (prev?.routeCode == next.routeCode && prev?.verified == true) return;
    _peerRouteBadges[norm] = next;
    notifyListeners();
  }

  Future<void> _updatePeerRouteHintFromJson(
    String normTarget,
    String hintJson,
  ) async {
    final trimmed = hintJson.trim();
    if (normTarget.isEmpty || !trimmed.startsWith('{')) return;
    final existing = _peerRouteBadges[normTarget];
    if (existing != null && existing.verified) return;
    try {
      final decoded = jsonDecode(trimmed);
      if (decoded is! Map<String, dynamic>) return;
      final remoteTs4 = (decoded['ts4'] ?? '').toString().trim();
      final remoteIpv6 = decoded['ipv6'] == true;
      final remoteLan4 = <String>[
        if (decoded['lan4'] is List)
          for (final item in (decoded['lan4'] as List))
            if (item != null && item.toString().trim().isNotEmpty)
              item.toString().trim(),
      ];
      if (remoteTs4.isNotEmpty) {
        signaling.recordDirectPeerEndpoint(normTarget, remoteTs4);
      }
      for (final lanIp in remoteLan4) {
        signaling.recordDirectPeerEndpoint(normTarget, lanIp);
      }

      String localTs4 = '';
      final localLan4 = <String>[];
      var localIpv6 = false;
      try {
        final ifaces = await NetworkInterface.list(
          includeLoopback: false,
          includeLinkLocal: false,
        );
        for (final ni in ifaces) {
          for (final addr in ni.addresses) {
            if (addr.type == InternetAddressType.IPv4) {
              final raw = addr.rawAddress;
              if (raw.length == 4) {
                if (raw[0] == 100 && raw[1] >= 64 && raw[1] <= 127) {
                  if (localTs4.isEmpty) localTs4 = addr.address;
                } else if (raw[0] == 10 ||
                    (raw[0] == 172 && raw[1] >= 16 && raw[1] <= 31) ||
                    (raw[0] == 192 && raw[1] == 168)) {
                  localLan4.add(addr.address);
                }
              }
            } else if (addr.type == InternetAddressType.IPv6) {
              final raw = addr.rawAddress;
              if (raw.length == 16 &&
                  ((raw[0] & 0xE0) == 0x20 ||
                      (raw[0] == 0xFD &&
                          raw[1] == 0x7A &&
                          raw[2] == 0x11 &&
                          raw[3] == 0x5C))) {
                localIpv6 = true;
              }
            }
          }
        }
      } catch (_) {}

      var sameLan24 = false;
      for (final l in localLan4) {
        final lDot = l.lastIndexOf('.');
        if (lDot <= 0) continue;
        final lp = l.substring(0, lDot);
        for (final r in remoteLan4) {
          final rDot = r.lastIndexOf('.');
          if (rDot > 0 && lp == r.substring(0, rDot)) {
            sameLan24 = true;
            break;
          }
        }
        if (sameLan24) break;
      }

      final inferredCode = sameLan24
          ? 1
          : (localTs4.isNotEmpty && remoteTs4.isNotEmpty
                ? 5
                : (localIpv6 && remoteIpv6 ? 2 : 3));
      final next = _routeBadgeFromCode(inferredCode, verified: false);
      if (existing?.routeCode != next.routeCode) {
        _peerRouteBadges[normTarget] = next;
        notifyListeners();
      }
    } catch (_) {}
  }

  bool _refreshingDevices;
  bool get refreshingDevices => _refreshingDevices;
  bool _initialPresenceSynced = false;
  bool get isPresenceSyncing => isLoggedIn && !_initialPresenceSynced;
  Timer? _presenceSyncGuardTimer;
  bool _devicesFetchInFlight = false;
  bool _pendingDevicesRefresh = false;
  bool _appInForeground = true;
  int _activeTabIndex = 0;
  bool _rotatingWsAuth = false;
  DateTime _lastWsAuthRotateAt = DateTime.fromMillisecondsSinceEpoch(0);
  Timer? _ltokenRefreshTimer;
  Timer? _foregroundPresenceTimer;

  SignalingConnectionState _signalingState =
      SignalingConnectionState.disconnected;
  SignalingConnectionState get signalingState => _signalingState;

  StreamSubscription<SignalingConnectionState>? _sigStateSub;
  StreamSubscription<bool>? _sigAccountAuthSub;
  StreamSubscription<List<AccountDeviceDto>>? _sigDevicesSub;
  StreamSubscription<void>? _sigUnreachableSub;
  StreamSubscription<void>? _sigQuickLaunchSyncSub;
  StreamSubscription<(String, String?)>? _sigDeviceIdSub;
  StreamSubscription<IncomingQuickLaunchValidateReqEvent>? _sigValidateReqSub;
  StreamSubscription<IncomingNotifyPushEvent>? _sigNotifyPushSub;
  StreamSubscription<DirectDiscoveredPeer>? _sigDirectPeerSub;
  StreamSubscription<Map<String, dynamic>>? _postedNotifSub;
  StreamSubscription<String>? _networkEventsSub;
  StreamSubscription<AccountSessionData?>? _acctSub;
  final Map<String, int> _recentNotifHashes = <String, int>{};
  final List<_PendingMobileNotifyRetry> _pendingNotifyRetries =
      <_PendingMobileNotifyRetry>[];
  bool _flushingNotifyRetries = false;
  bool _syncingMissedNotifications = false;
  int _lastNotificationSyncMs = 0;
  int get pendingNotificationRetryCount => _pendingNotifyRetries.length;

  // Startup-only alert: once signaling has registered, later drops just show
  // as an offline state, like the Windows client.
  bool _signalingEverConnected = false;
  bool _unreachableAlertArmed = true;
  final _serverUnreachableCtrl = StreamController<void>.broadcast();

  /// Fires when the server can't be reached on launch (three failed tries in
  /// a row, before any successful connect). Re-armed by [retrySignaling].
  Stream<void> get serverUnreachable => _serverUnreachableCtrl.stream;

  void retrySignaling() {
    _unreachableAlertArmed = true;
    signaling.retryNow();
  }

  Future<void> initialize() async {
    if (_initialized) return;

    final nativeProfile = await platformBridge.getDeviceProfile();
    if (nativeProfile != null && nativeProfile.isNotEmpty) {
      PlatformInfo.applyNativeProfile(nativeProfile);
    }
    unawaited(
      StorageManagerService(platformBridge: platformBridge)
          .autoSweepStaleOnStartup(),
    );

    _identity = await settingsRepo.loadOrCreateIdentity();
    final currentDevName = _identity.deviceName.trim();
    if ((currentDevName == 'iPhone / iPad' && PlatformInfo.isIOS) ||
        (currentDevName == 'Android Phone' && PlatformInfo.isAndroidTablet) ||
        currentDevName.isEmpty) {
      final betterName = PlatformInfo.defaultDeviceName;
      if (betterName.isNotEmpty && betterName != currentDevName) {
        _identity = _identity.copyWith(deviceName: betterName);
        await settingsRepo.saveDeviceName(betterName);
      }
    }
    _needsInitialLanguageSelection =
        await settingsRepo.needsInitialLanguageSelection();
    _settings = await settingsRepo.loadSettings();
    if (!PlatformInfo.isAndroid && _settings.allowRemoteControl) {
      _settings = _settings.copyWith(allowRemoteControl: false);
    }
    OsmiumHttpOverrides.bypassLocalProxy = _settings.bypassLocalProxy;
    accountService.configureFromSignalingUrl(_settings.signalingServerUrl);
    _history = await settingsRepo.loadHistory();
    await _loadNotificationHistory();
    _deviceWallpapers = Map.unmodifiable(await wallpaperStore.loadAll());
    _account = await accountService.initialize();
    if (accountService.isLoggedIn) {
      await _loadCachedAccountDevices();
      if (_accountDevices.isEmpty) {
        _seedDevicesFromSameAccountHistory();
      }
    }
    signaling.directSameAccountProvider = () {
      final acc = accountService.session;
      if (acc == null || acc.userId.isEmpty || acc.email.isEmpty) return null;
      return (userId: acc.userId, email: acc.email);
    };
    signaling.directNotificationHandler = _handleDirectNotification;
    signaling.directNotifySyncHandler = _buildRecentSyncPayloadJson;
    await signaling.loadDirectPeerCache();
    for (final dev in _accountDevices) {
      if (dev.lastIp.trim().isNotEmpty) {
        signaling.recordDirectPeerEndpoint(dev.deviceId, dev.lastIp);
      }
    }
    if (_settings.enableNotificationMirroring) {
      unawaited(platformBridge.setNotificationSyncKeepAlive(true));
    }

    _sigStateSub = signaling.stateStream.listen((state) {
      _signalingState = state;
      if (state == SignalingConnectionState.connected) {
        _signalingEverConnected = true;
        if (accountService.isLoggedIn) {
          unawaited(refreshAccountDevices(silent: true));
        }
      }
      notifyListeners();
    });

    _sigAccountAuthSub = signaling.accountAuthStatusStream.listen((authed) {
      if (!authed && accountService.isLoggedIn && !_rotatingWsAuth) {
        final elapsed = DateTime.now().difference(_lastWsAuthRotateAt).inSeconds;
        if (elapsed >= 15) {
          unawaited(_ensureFreshLtokenForSignaling());
        }
      } else if (authed && accountService.isLoggedIn) {
        unawaited(refreshAccountDevices(silent: true));
      }
    });

    _sigUnreachableSub = signaling.unreachableStream.listen((_) {
      if (_signalingEverConnected || !_unreachableAlertArmed) return;
      _unreachableAlertArmed = false;
      _serverUnreachableCtrl.add(null);
    });

    _sigDevicesSub = signaling.accountDevicesStream.listen((devices) {
      for (final d in devices) {
        if (d.lastIp.trim().isNotEmpty) {
          signaling.recordDirectPeerEndpoint(d.deviceId, d.lastIp);
        }
      }
      _applyCloudAccountDevices(devices);
      if (devices.any((d) => d.isOnline)) {
        unawaited(flushPendingNotificationRetries());
      }
    });

    _sigDirectPeerSub = signaling.directSameAccountPeerDiscoveredStream.listen((
      peer,
    ) {
      _mergeDirectDiscoveredPeers([peer]);
      unawaited(flushPendingNotificationRetries());
    });

    _sigQuickLaunchSyncSub = signaling.quickLaunchSyncStream.listen((_) {
      if (accountService.isLoggedIn) {
        unawaited(refreshQuickLaunchApps());
      }
    });

    _sigDeviceIdSub = signaling.deviceIdReassignedStream.listen((evt) {
      final (newId, newSecret) = evt;
      unawaited(_adoptAssignedDeviceIdentity(newId, newSecret));
    });

    _sigValidateReqSub = signaling.incomingValidateReqStream.listen((req) {
      unawaited(_handleIncomingValidateRequest(req));
    });

    _sigNotifyPushSub = signaling.notifyPushStream.listen((ev) {
      unawaited(_handleIncomingNotifyPush(ev));
    });

    _postedNotifSub = platformBridge.postedNotifications.listen((payload) {
      if (!_settings.enableNotificationMirroring) return;
      final appName = (payload['appName'] ?? '').toString().trim();
      final title = (payload['title'] ?? '').toString().trim();
      final body = (payload['body'] ?? '').toString().trim();
      final iconData = (payload['iconData'] ?? '').toString().trim();
      if (title.isEmpty && body.isEmpty) return;
      unawaited(
        broadcastLocalNotification(
          appName: appName.isNotEmpty ? appName : PlatformInfo.osDisplayName,
          title: title,
          body: body,
          appIconDataUri: iconData,
        ),
      );
    });

    _networkEventsSub = platformBridge.networkEvents.listen((_) {
      unawaited(_onNetworkChanged());
    });

    _acctSub = accountService.sessionStream.listen((session) {
      final prevUserId = _account?.userId;
      final prevLtoken = _account?.ltoken;
      _account = session;
      if (session != null && session.assignedDeviceId != null) {
        final normAssigned = DeviceIdentity.normalizeDeviceId(
          session.assignedDeviceId!,
        );
        if (normAssigned.length >= 6 &&
            normAssigned.length <= 12 &&
            normAssigned != _identity.deviceId) {
          unawaited(_adoptAssignedDeviceIdentity(normAssigned, null));
        }
      }
      final nextToken = accountService.currentLtoken;
      if (session == null ||
          nextToken != prevLtoken ||
          !signaling.isAccountAuthenticated) {
        signaling.updateAuthToken(nextToken);
      }
      if (session != null) {
        if (prevUserId != session.userId) {
          _initialPresenceSynced = false;
          refreshAccountDevices();
          unawaited(refreshQuickLaunchApps());
          unawaited(refreshOAuthBindings());
        } else if (_oauthBindings == null) {
          unawaited(refreshOAuthBindings());
        }
      } else {
        _initialPresenceSynced = false;
        _presenceSyncGuardTimer?.cancel();
        _presenceSyncGuardTimer = null;
        _accountDevices = const [];
        _directOnlineSeenMs.clear();
        unawaited(_clearCachedAccountDevices());
        _quickLaunchApps = const [];
        _oauthBindings = null;
        _oauthBindingsLoading = false;
        _oauthBindingsFailed = false;
      }
      notifyListeners();
    });

    signaling.start(
      serverUrl: _settings.signalingServerUrl,
      deviceId: _identity.deviceId,
      deviceName: _identity.deviceName,
      deviceSecret: _identity.deviceSecret,
      ltoken: accountService.currentLtoken,
      allowRemote: _settings.allowRemoteControl,
    );
    // Start DirectPeer TCP/UDP 47991 listener AFTER signaling.start() so deviceId/deviceName are populated
    unawaited(signaling.startDirectPeerListener());

    _ltokenRefreshTimer?.cancel();
    _ltokenRefreshTimer = Timer.periodic(const Duration(minutes: 6), (_) {
      if (!accountService.isLoggedIn) return;
      final sess = accountService.session;
      if (sess == null || sess.isLtokenExpiringSoon || !signaling.isAccountAuthenticated) {
        unawaited(_ensureFreshLtokenForSignaling());
      }
    });

    _foregroundPresenceTimer?.cancel();
    _foregroundPresenceTimer = Timer.periodic(const Duration(seconds: 25), (_) {
      if (!_appInForeground && !_settings.enableNotificationMirroring) return;
      signaling.ensureAlive();
      if (signaling.activeDirectPeerPort == 0) {
        unawaited(signaling.startDirectPeerListener());
      }
      if (_pendingNotifyRetries.isNotEmpty) {
        unawaited(flushPendingNotificationRetries());
      }
      if (!accountService.isLoggedIn) return;
      if (!signaling.isAccountAuthenticated &&
          signaling.state == SignalingConnectionState.connected &&
          DateTime.now().difference(_lastWsAuthRotateAt).inSeconds >= 25) {
        unawaited(_ensureFreshLtokenForSignaling());
      }
      if (signaling.state != SignalingConnectionState.connected ||
          !signaling.isAccountAuthenticated ||
          _settings.enableNotificationMirroring) {
        unawaited(discoverDirectSameAccountPeers());
      }
      if (_appInForeground && _activeTabIndex == 0) {
        unawaited(refreshAccountDevices(silent: true));
      }
    });

    _initialized = true;
    notifyListeners();

    if (accountService.isLoggedIn) {
      _armPresenceSyncGuard();
      // Start live cloud fetch & LAN/Tailscale probe IMMEDIATELY in parallel with
      // token rotation so stationary PCs flip to online in <1s instead of flashing
      // stale "离线" for 4-6 seconds after reopen.
      unawaited(refreshAccountDevices(silent: true));
      unawaited(discoverDirectSameAccountPeers());
      unawaited(_restoreAccount());
    } else if (_refreshingDevices) {
      _refreshingDevices = false;
      notifyListeners();
    }
  }

  void _armPresenceSyncGuard() {
    _presenceSyncGuardTimer?.cancel();
    if (_initialPresenceSynced) return;
    _presenceSyncGuardTimer = Timer(const Duration(seconds: 6), () {
      if (!_initialPresenceSynced) {
        _initialPresenceSynced = true;
        notifyListeners();
      }
    });
  }

  void _markPresenceSynced() {
    _presenceSyncGuardTimer?.cancel();
    _presenceSyncGuardTimer = null;
    if (!_initialPresenceSynced) {
      _initialPresenceSynced = true;
    }
  }

  Future<void> _ensureFreshLtokenForSignaling() async {
    if (_rotatingWsAuth || !accountService.isLoggedIn) return;
    _rotatingWsAuth = true;
    _lastWsAuthRotateAt = DateTime.now();
    try {
      final res = await accountService.rotateLtoken();
      if (res.ok && accountService.currentLtoken.isNotEmpty) {
        final assigned = res.data?.assignedDeviceId;
        if (assigned != null && assigned.isNotEmpty) {
          final normAssigned = DeviceIdentity.normalizeDeviceId(assigned);
          if (normAssigned.length >= 6 &&
              normAssigned.length <= 12 &&
              normAssigned != _identity.deviceId) {
            await _adoptAssignedDeviceIdentity(normAssigned, null);
          }
        }
        signaling.updateAuthToken(accountService.currentLtoken);
        unawaited(refreshAccountDevices(silent: true));
      }
    } finally {
      _rotatingWsAuth = false;
    }
  }

  Future<String?> refreshLtokenForRemoteConnect() async {
    if (!accountService.isLoggedIn) return null;
    _lastWsAuthRotateAt = DateTime.now();
    final res = await accountService.rotateLtoken();
    if (!res.ok || accountService.currentLtoken.isEmpty) {
      return null;
    }
    final assigned = res.data?.assignedDeviceId;
    if (assigned != null && assigned.isNotEmpty) {
      final normAssigned = DeviceIdentity.normalizeDeviceId(assigned);
      if (normAssigned.length >= 6 &&
          normAssigned.length <= 12 &&
          normAssigned != _identity.deviceId) {
        await _adoptAssignedDeviceIdentity(normAssigned, null);
      }
    }
    final token = accountService.currentLtoken;
    signaling.updateAuthToken(token);
    if (signaling.state == SignalingConnectionState.connected &&
        !signaling.isAccountAuthenticated) {
      try {
        await signaling.accountAuthStatusStream
            .firstWhere((ok) => ok)
            .timeout(const Duration(seconds: 3));
      } catch (_) {}
    }
    return token;
  }

  void setAppLifecycleState(bool inForeground) {
    _appInForeground = inForeground;
    // Moving to background disconnects heavy remote desktop control (handled by
    // RemoteSessionPage), while cross-device notification sync must stay alive!
    if (!inForeground && _initialized && _settings.enableNotificationMirroring) {
      unawaited(platformBridge.setNotificationSyncKeepAlive(true));
      if (signaling.activeDirectPeerPort == 0) {
        unawaited(signaling.startDirectPeerListener());
      }
    }
  }

  void setActiveTab(int index) {
    _activeTabIndex = index;
    if (index == 0 && accountService.isLoggedIn) {
      signaling.ensureAlive();
      unawaited(refreshAccountDevices(silent: true));
    }
  }

  Future<void> _onNetworkChanged() async {
    if (!_initialized) return;
    await signaling.startDirectPeerListener(forceRebind: true);
    signaling.ensureAlive(forceProbe: true);
    if (accountService.isLoggedIn) {
      unawaited(refreshAccountDevices(silent: true));
      unawaited(discoverDirectSameAccountPeers());
    }
    unawaited(flushPendingNotificationRetries());
    unawaited(syncMissedNotificationsFromPeers());
  }

  Future<void> onAppResumed() async {
    _appInForeground = true;
    if (!_initialized) return;
    if (signaling.activeDirectPeerPort == 0) {
      unawaited(signaling.startDirectPeerListener());
    }
    signaling.ensureAlive(forceProbe: true);
    unawaited(flushPendingNotificationRetries());
    if (!accountService.isLoggedIn) {
      unawaited(syncMissedNotificationsFromPeers());
      return;
    }
    unawaited(() async {
      await discoverDirectSameAccountPeers();
      await syncMissedNotificationsFromPeers();
    }());
    final sess = accountService.session;
    if (sess == null || sess.isLtokenExpiringSoon || !signaling.isAccountAuthenticated) {
      await _ensureFreshLtokenForSignaling();
    } else {
      await refreshAccountDevices(silent: true);
    }
  }

  /// Signed in from the saved session: rotate the ltoken, then refresh the
  /// profile and device list, keeping the placeholders up the whole time.
  Future<void> _restoreAccount() async {
    _refreshingDevices = true;
    notifyListeners();
    try {
      await accountService.rotateLtoken();
    } finally {
      _refreshingDevices = false;
    }
    if (accountService.isLoggedIn) {
      await Future.wait([
        refreshAccountProfile(),
        refreshAccountDevices(),
        refreshQuickLaunchApps(),
        refreshOAuthBindings(),
      ]);
    } else {
      notifyListeners();
    }
  }

  Future<AccountApiResult<AccountSessionData>> refreshAccountProfile() async {
    if (!accountService.isLoggedIn) {
      return const AccountApiResult(
        ok: false,
        httpStatusCode: 401,
        message: '未登录',
      );
    }
    final res = await accountService.fetchAccountStatus();
    if (res.ok && res.data != null) {
      _account = res.data;
      notifyListeners();
    }
    unawaited(refreshOAuthBindings());
    return res;
  }

  Future<AccountApiResult<OAuthBindingsData>> refreshOAuthBindings() async {
    if (!accountService.isLoggedIn) {
      _oauthBindings = null;
      _oauthBindingsLoading = false;
      _oauthBindingsFailed = false;
      return const AccountApiResult(
        ok: false,
        httpStatusCode: 401,
        message: '未登录',
      );
    }
    _oauthBindingsLoading = true;
    _oauthBindingsFailed = false;
    notifyListeners();
    try {
      final res = await accountService.fetchOAuthBindings();
      if (res.ok && res.data != null) {
        _oauthBindings = res.data;
        _oauthBindingsFailed = false;
      } else if (_oauthBindings == null) {
        _oauthBindingsFailed = true;
      }
      return res;
    } finally {
      _oauthBindingsLoading = false;
      notifyListeners();
    }
  }

  Future<AccountApiResult<OAuthStartData>> startOAuthBind(String provider) {
    return accountService.startOAuthBind(provider: provider);
  }

  Future<AccountApiResult<Map<String, dynamic>>> unbindOAuthProvider(
    String provider,
  ) async {
    final res = await accountService.unbindOAuthProvider(provider: provider);
    if (res.ok) {
      await refreshOAuthBindings();
    }
    return res;
  }

  Future<AccountApiResult<AccountSessionData>> updateAccountProfile({
    String? username,
    String? avatarData,
    bool clearAvatar = false,
  }) async {
    final res = await accountService.updateProfile(
      username: username,
      avatarData: avatarData,
      clearAvatar: clearAvatar,
    );
    if (res.ok && res.data != null) {
      _account = res.data;
      notifyListeners();
    }
    return res;
  }

  Future<AccountApiResult<Map<String, dynamic>>> startChangeEmailSendCode({
    String? password,
    String? currentEmail,
    required String newEmail,
  }) {
    return accountService.startChangeEmailSendCode(
      password: password,
      currentEmail: currentEmail,
      newEmail: newEmail,
    );
  }

  Future<AccountApiResult<AccountSessionData>> confirmChangeEmail({
    String? password,
    required String newEmail,
    required String code,
  }) async {
    final res = await accountService.confirmChangeEmail(
      password: password,
      newEmail: newEmail,
      code: code,
    );
    if (res.ok && res.data != null) {
      _account = res.data;
      notifyListeners();
    }
    return res;
  }

  Future<AccountApiResult<Map<String, dynamic>>> startBindRecoveryEmailSendCode({
    required String password,
    required String currentEmail,
    required String recoveryEmail,
  }) {
    return accountService.startBindRecoveryEmailSendCode(
      password: password,
      currentEmail: currentEmail,
      recoveryEmail: recoveryEmail,
    );
  }

  Future<AccountApiResult<AccountSessionData>> confirmBindRecoveryEmail({
    required String password,
    required String recoveryEmail,
    required String code,
  }) async {
    final res = await accountService.confirmBindRecoveryEmail(
      password: password,
      recoveryEmail: recoveryEmail,
      code: code,
    );
    if (res.ok && res.data != null) {
      _account = res.data;
      notifyListeners();
    }
    return res;
  }

  Future<AccountApiResult<Map<String, dynamic>>> startRemoveRecoveryEmailSendCode({
    required String password,
    required String confirmEmail,
  }) {
    return accountService.startRemoveRecoveryEmailSendCode(
      password: password,
      confirmEmail: confirmEmail,
    );
  }

  Future<AccountApiResult<AccountSessionData>> confirmRemoveRecoveryEmail({
    required String password,
    required String code,
  }) async {
    final res = await accountService.confirmRemoveRecoveryEmail(
      password: password,
      code: code,
    );
    if (res.ok && res.data != null) {
      _account = res.data;
      notifyListeners();
    }
    return res;
  }

  Future<AccountApiResult<Map<String, dynamic>>> startSetPasswordSendCode({
    required String confirmEmail,
  }) {
    return accountService.startSetPasswordSendCode(confirmEmail: confirmEmail);
  }

  Future<AccountApiResult<AccountSessionData>> confirmSetPassword({
    required String code,
    required String newPassword,
  }) async {
    final res = await accountService.confirmSetPassword(
      code: code,
      newPassword: newPassword,
    );
    if (res.ok && res.data != null) {
      _account = res.data;
      notifyListeners();
      unawaited(refreshAccountDevices());
    }
    return res;
  }

  Future<void> completeInitialLanguageSelection(String preference) async {
    final normalized = switch (preference.trim().toLowerCase()) {
      'en' || 'en-us' || 'english' => 'en-US',
      'zh' || 'zh-cn' || 'chinese' => 'zh-CN',
      _ => 'system',
    };
    await updateSettings(_settings.copyWith(languageCode: normalized));
    _needsInitialLanguageSelection = false;
    await settingsRepo.markInitialLanguageSelectionComplete();
    notifyListeners();
  }

  Future<void> updateSettings(OsmiumSettings next) async {
    final prevSig = SignalingClient.normalizeServerUrl(
      _settings.signalingServerUrl,
    );
    final prevBypass = _settings.bypassLocalProxy;
    final prevAllowRemote = _settings.allowRemoteControl;
    final prevNotifyMirror = _settings.enableNotificationMirroring;
    final nextSig = SignalingClient.normalizeServerUrl(next.signalingServerUrl);
    _settings = next;
    OsmiumHttpOverrides.bypassLocalProxy = next.bypassLocalProxy;
    if (nextSig != prevSig) {
      _signalingEverConnected = false;
      _unreachableAlertArmed = true;
      accountService.configureFromSignalingUrl(nextSig);
      signaling.updateServerUrl(nextSig);
    } else if (next.bypassLocalProxy != prevBypass) {
      signaling.forceReconnect();
    }
    if (next.enableNotificationMirroring != prevNotifyMirror) {
      unawaited(
        platformBridge.setNotificationSyncKeepAlive(
          next.enableNotificationMirroring,
        ),
      );
    }
    if (next.allowRemoteControl != prevAllowRemote) {
      final effectiveAllow = PlatformInfo.isAndroid && next.allowRemoteControl;
      signaling.updateAllowRemote(effectiveAllow);
      if (!effectiveAllow && hostController.isActive) {
        unawaited(hostController.stopActiveSession(notifyPeer: true));
      }
    }
    notifyListeners();
    await settingsRepo.saveSettings(next);
  }

  Future<void> renameSelf(String nextName) async {
    final trimmed = nextName.trim();
    if (trimmed.isEmpty) return;
    _identity = _identity.copyWith(deviceName: trimmed);
    await settingsRepo.saveDeviceName(trimmed);
    signaling.updateDeviceName(trimmed);
    notifyListeners();
    if (accountService.isLoggedIn && _identity.deviceId.isNotEmpty) {
      unawaited(accountService.renameDevice(_identity.deviceId, trimmed));
    }
  }

  Future<void> _loadCachedAccountDevices() async {
    final uid = accountService.session?.userId.trim() ?? '';
    if (uid.isEmpty) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_cachedDevicesPrefsKey);
      if (raw == null || raw.trim().isEmpty) return;
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return;
      if ((decoded['userId'] ?? '').toString().trim() != uid) return;
      final list = decoded['devices'];
      if (list is! List) return;
      final myId = DeviceIdentity.normalizeDeviceId(_identity.deviceId);
      final parsed = list
          .whereType<Map>()
          .map((m) => AccountDeviceDto.fromJson(Map<String, dynamic>.from(m)))
          .where((d) {
            final norm = DeviceIdentity.normalizeDeviceId(d.deviceId);
            return norm.length >= 6 && norm != myId;
          })
          // Cached devices start offline until live cloud sync or DirectPeer probe verifies online.
          .map((d) => d.copyWith(isOnline: false))
          .toList();
      if (parsed.isNotEmpty) {
        _accountDevices = parsed;
        unawaited(_syncShareExtensionDevices());
      }
    } catch (_) {}
  }

  Future<void> _saveCachedAccountDevices() async {
    final uid = accountService.session?.userId.trim() ?? '';
    if (uid.isEmpty || _accountDevices.isEmpty) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        _cachedDevicesPrefsKey,
        jsonEncode({
          'userId': uid,
          'devices': _accountDevices.map((d) => d.toJson()).toList(),
        }),
      );
    } catch (_) {}
  }

  Future<void> _clearCachedAccountDevices() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(_cachedDevicesPrefsKey);
    } catch (_) {}
  }

  void _seedDevicesFromSameAccountHistory() {
    if (!accountService.isLoggedIn || _history.isEmpty) return;
    final myId = DeviceIdentity.normalizeDeviceId(_identity.deviceId);
    final seeded = <AccountDeviceDto>[];
    final seen = <String>{};
    for (final h in _history) {
      if (!h.sameAccount) continue;
      final norm = DeviceIdentity.normalizeDeviceId(h.deviceId);
      if (norm.length < 6 || norm == myId || !seen.add(norm)) continue;
      seeded.add(
        AccountDeviceDto(
          deviceId: norm,
          deviceName: h.deviceName.trim().isNotEmpty ? h.deviceName.trim() : norm,
          osVersion: 'Windows',
          isOnline: false,
          allowRemote: true,
          lastActiveAt: h.lastConnectedAtMs ~/ 1000,
        ),
      );
    }
    if (seeded.isNotEmpty) {
      _accountDevices = seeded;
      unawaited(_syncShareExtensionDevices());
    }
  }

  Future<void> _syncShareExtensionDevices() async {
    final snapshot = _accountDevices
        .map(
          (d) => <String, dynamic>{
            'deviceId': d.deviceId,
            'deviceName': d.deviceName,
            'osVersion': d.osVersion,
            'isOnline': d.isOnline,
          },
        )
        .toList(growable: false);
    await platformBridge.syncShareExtensionDevices(snapshot);
  }

  void _applyCloudAccountDevices(List<AccountDeviceDto> devices) {
    final myId = DeviceIdentity.normalizeDeviceId(_identity.deviceId);
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final mapped = devices
        .where((d) => DeviceIdentity.normalizeDeviceId(d.deviceId) != myId)
        .map((d) {
          final norm = DeviceIdentity.normalizeDeviceId(d.deviceId);
          final directSeen = _directOnlineSeenMs[norm];
          if (!d.isOnline && directSeen != null && nowMs - directSeen < 45000) {
            return d.copyWith(isOnline: true);
          }
          return d;
        })
        .toList();
    mapped.sort((a, b) {
      if (a.isOnline != b.isOnline) return a.isOnline ? -1 : 1;
      return b.lastActiveAt.compareTo(a.lastActiveAt);
    });
    _accountDevices = mapped;
    _markPresenceSynced();
    unawaited(_saveCachedAccountDevices());
    unawaited(_syncShareExtensionDevices());
    notifyListeners();
  }

  void _mergeDirectDiscoveredPeers(List<DirectDiscoveredPeer> peers) {
    if (!accountService.isLoggedIn || peers.isEmpty) return;
    final myId = DeviceIdentity.normalizeDeviceId(_identity.deviceId);
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final nowUnix = nowMs ~/ 1000;
    final list = List<AccountDeviceDto>.from(_accountDevices);
    var changed = false;

    for (final peer in peers) {
      if (!peer.sameAccountVerified) continue;
      final normId = DeviceIdentity.normalizeDeviceId(peer.deviceId);
      if (normId.length < 6 || normId == myId) continue;
      _directOnlineSeenMs[normId] = nowMs;

      final idx = list.indexWhere(
        (d) => DeviceIdentity.normalizeDeviceId(d.deviceId) == normId,
      );
      if (idx >= 0) {
        final cur = list[idx];
        final next = cur.copyWith(
          isOnline: true,
          deviceName: cur.deviceName.trim().isEmpty && peer.deviceName.isNotEmpty
              ? peer.deviceName
              : cur.deviceName,
          osVersion: peer.osVersion.isNotEmpty ? peer.osVersion : cur.osVersion,
          lastIp: peer.ip.isNotEmpty ? peer.ip : cur.lastIp,
          allowRemote: peer.allowRemote,
          lastActiveAt: max(cur.lastActiveAt, nowUnix),
        );
        if (next.isOnline != cur.isOnline ||
            next.deviceName != cur.deviceName ||
            next.osVersion != cur.osVersion ||
            next.lastIp != cur.lastIp ||
            next.allowRemote != cur.allowRemote) {
          list[idx] = next;
          changed = true;
        }
      } else {
        list.add(
          AccountDeviceDto(
            deviceId: normId,
            deviceName: peer.deviceName.isNotEmpty ? peer.deviceName : normId,
            rawDeviceName: peer.deviceName,
            osVersion: peer.osVersion.isNotEmpty ? peer.osVersion : 'Windows',
            lastIp: peer.ip,
            isOnline: true,
            allowRemote: peer.allowRemote,
            lastActiveAt: nowUnix,
          ),
        );
        changed = true;
      }
    }

    if (!changed) return;
    list.sort((a, b) {
      if (a.isOnline != b.isOnline) return a.isOnline ? -1 : 1;
      return b.lastActiveAt.compareTo(a.lastActiveAt);
    });
    _accountDevices = list;
    unawaited(_saveCachedAccountDevices());
    unawaited(_syncShareExtensionDevices());
    notifyListeners();
  }

  Future<void> discoverDirectSameAccountPeers() async {
    if (!accountService.isLoggedIn || _directDiscoveryInFlight) return;
    _directDiscoveryInFlight = true;
    try {
      final found = await signaling.discoverDirectSameAccountPeers();
      if (found.isNotEmpty) {
        _mergeDirectDiscoveredPeers(found);
      }
    } catch (_) {
    } finally {
      _directDiscoveryInFlight = false;
    }
  }

  Future<void> refreshAccountDevices({bool silent = false}) async {
    if (!accountService.isLoggedIn) return;
    if (_devicesFetchInFlight) {
      _pendingDevicesRefresh = true;
      return;
    }
    _devicesFetchInFlight = true;
    final showLoader = !silent || _accountDevices.isEmpty;
    if (showLoader && !_refreshingDevices) {
      _refreshingDevices = true;
      notifyListeners();
    }
    try {
      final res = await accountService.fetchDevices();
      if (res.ok && res.data != null) {
        _applyCloudAccountDevices(res.data!);
      }
      if (!res.ok ||
          signaling.state != SignalingConnectionState.connected ||
          !signaling.isAccountAuthenticated) {
        await discoverDirectSameAccountPeers();
      }
      if (res.ok) {
        _markPresenceSynced();
      }
    } finally {
      _devicesFetchInFlight = false;
      _refreshingDevices = false;
      notifyListeners();
      if (_pendingDevicesRefresh) {
        _pendingDevicesRefresh = false;
        unawaited(refreshAccountDevices(silent: true));
      }
    }
  }

  Future<void> refreshQuickLaunchApps() async {
    if (!accountService.isLoggedIn || _refreshingQuickLaunch) return;
    _refreshingQuickLaunch = true;
    notifyListeners();
    try {
      final res = await accountService.fetchQuickLaunchApps();
      if (res.ok && res.data != null) {
        _quickLaunchApps = res.data!;
      }
    } finally {
      _refreshingQuickLaunch = false;
      notifyListeners();
    }
  }

  AccountDeviceDto? findAccountDevice(String deviceId) {
    final norm = DeviceIdentity.normalizeDeviceId(deviceId);
    for (final d in _accountDevices) {
      if (DeviceIdentity.normalizeDeviceId(d.deviceId) == norm) return d;
    }
    return null;
  }

  String _formatQuickLaunchError(int code, String reason) {
    switch (reason.toUpperCase()) {
      case 'DIRECTORY_NOT_FOUND':
      case 'PATH_NOT_FOUND':
        return '目标计算机上不存在该目录，请检查路径是否正确';
      case 'BINARY_NOT_FOUND':
      case 'NO_EXECUTABLE_IN_DIR':
      case 'NOT_VALID_EXE':
      case 'INVALID_EXECUTABLE':
        return '目标目录中未找到有效的可执行二进制文件';
      case 'PROCESS_EXITED_EARLY':
        return '程序启动后已提前退出，未检测到前台窗口';
      case 'FOREGROUND_TIMEOUT':
      case 'LAUNCH_TIMEOUT':
        return '等待程序窗口抵达前台超时，请检查目标计算机状态';
      case 'HOST_BUSY':
        return '目标计算机当前正在进行其他远程会话，请稍后再试';
      case 'ACCESS_DENIED':
        return '无权访问目标计算机上的该目录';
    }
    switch (code) {
      case OsmiumErrorCode.deviceOffline:
        return '目标计算机当前离线，无法校验并启动程序';
      case OsmiumErrorCode.forbidden:
        return '目标设备不属于当前登录账户，无法操作';
      case OsmiumErrorCode.quickLaunchDisabled:
        return '目标计算机未开启快速启动功能';
      case OsmiumErrorCode.remoteDisabled:
        return '目标计算机未允许远程控制';
      case OsmiumErrorCode.quickLaunchNotFound:
        return '目标目录中未找到有效的可执行二进制文件';
      case OsmiumErrorCode.selfConnect:
        return '无法对当前设备发起远程控制';
      case OsmiumErrorCode.accountLocked:
        return '账号已锁定，请先解锁';
      case OsmiumErrorCode.accountAuthRequired:
        return '请先登录同一账户后再使用快速启动';
      case OsmiumErrorCode.rateLimited:
        return '操作过于频繁，请稍后再试';
    }
    return '启动失败，请检查网络与目标计算机状态后重试';
  }

  Future<({bool ok, String message, String deviceName, bool cancelled})>
  launchQuickApp(
    QuickLaunchAppDto app, {
    required void Function(String stage) onStage,
    required ValueNotifier<bool> cancelled,
  }) async {
    if (!accountService.isLoggedIn) {
      return (
        ok: false,
        message: '请先登录同一账户后再使用快速启动',
        deviceName: app.deviceName,
        cancelled: false,
      );
    }
    if (_signalingState != SignalingConnectionState.connected) {
      return (
        ok: false,
        message: '尚未连接到信令服务器，请稍候重试',
        deviceName: app.deviceName,
        cancelled: false,
      );
    }

    final targetId = DeviceIdentity.normalizeDeviceId(app.deviceId);
    final peer = findAccountDevice(targetId);
    final displayName = peer?.displayName ?? app.deviceName;
    if (peer == null) {
      return (
        ok: false,
        message: '目标设备不属于当前登录账户，无法操作',
        deviceName: displayName,
        cancelled: false,
      );
    }
    if (!peer.isOnline) {
      return (
        ok: false,
        message: '目标计算机当前离线，无法校验并启动程序',
        deviceName: displayName,
        cancelled: false,
      );
    }
    if (!peer.allowQuickLaunch) {
      return (
        ok: false,
        message: '目标计算机未开启快速启动功能',
        deviceName: displayName,
        cancelled: false,
      );
    }
    if (!peer.allowRemote) {
      return (
        ok: false,
        message: '目标计算机未允许远程控制',
        deviceName: displayName,
        cancelled: false,
      );
    }
    if (peer.isBeingControlled) {
      return (
        ok: false,
        message: '目标计算机当前正在进行其他远程会话，请稍后再试',
        deviceName: displayName,
        cancelled: false,
      );
    }

    onStage('正在校验目标设备在线状态、权限与程序目录…');

    final rnd = Random.secure();
    final reqId =
        'ql_${DateTime.now().millisecondsSinceEpoch}_${rnd.nextInt(1 << 30).toRadixString(16)}';

    final completer = Completer<QuickLaunchStartResponseEvent?>();
    late final StreamSubscription<QuickLaunchStartResponseEvent> sub;
    sub = signaling.quickLaunchStartResponseStream.listen((evt) {
      if (evt.requestId != reqId) return;
      if (evt.status.toLowerCase() == 'launching') {
        onStage('校验通过，正在启动程序并等待窗口抵达前台…');
        return;
      }
      if (!completer.isCompleted) {
        completer.complete(evt);
      }
    });

    void onCancelChanged() {
      if (cancelled.value) {
        signaling.sendQuickLaunchCancel(
          requestId: reqId,
          targetDeviceId: targetId,
        );
        if (!completer.isCompleted) {
          completer.complete(null);
        }
      }
    }

    cancelled.addListener(onCancelChanged);
    final timer = Timer(const Duration(seconds: 42), () {
      if (!completer.isCompleted) {
        signaling.sendQuickLaunchCancel(
          requestId: reqId,
          targetDeviceId: targetId,
        );
        completer.complete(
          const QuickLaunchStartResponseEvent(
            requestId: '',
            hostDeviceId: '',
            status: 'failed',
            ok: false,
            code: 0,
            reason: 'LAUNCH_TIMEOUT',
          ),
        );
      }
    });

    try {
      final sent = signaling.sendQuickLaunchStart(
        requestId: reqId,
        targetDeviceId: targetId,
        appId: app.id,
        exePath: app.exePath,
        appName: app.name,
      );
      if (!sent) {
        return (
          ok: false,
          message: '信令连接不可用，请稍后重试',
          deviceName: displayName,
          cancelled: false,
        );
      }

      final evt = await completer.future;
      if (cancelled.value || evt == null) {
        return (
          ok: false,
          message: '',
          deviceName: displayName,
          cancelled: true,
        );
      }
      if (evt.ok && evt.status.toLowerCase() == 'ready') {
        onStage('程序窗口已抵达前台，正在启动远程控制…');
        return (
          ok: true,
          message: '',
          deviceName: displayName,
          cancelled: false,
        );
      }
      return (
        ok: false,
        message: _formatQuickLaunchError(evt.code, evt.reason),
        deviceName: displayName,
        cancelled: false,
      );
    } finally {
      timer.cancel();
      cancelled.removeListener(onCancelChanged);
      await sub.cancel();
    }
  }

  static const String previewScreenSentinel = '__OSMIUM_PREVIEW_SCREEN__';
  static const String previewWallpaperSentinel = '__OSMIUM_PREVIEW_WALLPAPER__';
  static const String agentRpcPrefix = '__OSMIUM_AGENT__:';
  static const String notifyMirrorPrefix = '__OSMIUM_NOTIFY__:';

  Future<Map<String, dynamic>> queryRemoteAgent(
    String targetDeviceId,
    Map<String, dynamic> requestPayload,
  ) async {
    final normTarget = DeviceIdentity.normalizeDeviceId(targetDeviceId);
    if (normTarget.isEmpty) {
      return const {'ok': false, 'error': '目标设备 ID 无效'};
    }

    // 1. Primary path: DirectPeer TCP 47991 (LAN / Tailscale) — bypasses upstream
    //    cloud signaling path filtering and works even with zero cloud dependency!
    final peer = findAccountDevice(normTarget);
    final extraIps = <String>[
      if (peer != null && peer.lastIp.trim().isNotEmpty) peer.lastIp.trim(),
    ];
    final directRes = await signaling.sendDirectAgentRpc(
      targetDeviceId: normTarget,
      payload: requestPayload,
      extraTargetIps: extraIps,
    );
    if (directRes.ok && directRes.response != null) {
      return directRes.response!;
    }

    // 2. Fallback path: Cloud signaling quick_launch_validate_req (Base64Url-safe)
    if (signaling.state != SignalingConnectionState.connected) {
      return {
        'ok': false,
        'error': directRes.reason == 'NO_DIRECT_TARGET'
            ? '信令未连接且局域网/Tailscale 不可达，无法连接远程 AI Agent'
            : '直连失败（${directRes.reason}）且云端信令未连接',
      };
    }

    final reqId =
        'agt_${DateTime.now().microsecondsSinceEpoch}_${Random.secure().nextInt(0xFFFFFF)}';
    final completer = Completer<QuickLaunchValidateResponseEvent?>();
    late final StreamSubscription<QuickLaunchValidateResponseEvent> sub;
    sub = signaling.quickLaunchValidateResponseStream.listen((evt) {
      if (evt.requestId == reqId && !completer.isCompleted) {
        completer.complete(evt);
      }
    });

    try {
      final encodedReq = encodeBase64Url(jsonEncode(requestPayload));
      final sent = signaling.sendQuickLaunchValidateRequest(
        requestId: reqId,
        targetDeviceId: normTarget,
        path: '$agentRpcPrefix$encodedReq',
      );
      if (!sent) {
        return const {'ok': false, 'error': '发送 AI Agent 请求失败'};
      }

      final res = await completer.future.timeout(
        const Duration(seconds: 15),
        onTimeout: () => null,
      );
      if (res == null) {
        return const {
          'ok': false,
          'error': '远程主机响应超时（请确认目标电脑已升级到 Osmium next-2.25 且处于同一局域网/Tailscale）',
        };
      }

      final rawIcon = res.iconData.trim();
      if (rawIcon.isEmpty) {
        return {
          'ok': false,
          'error': res.reason.isNotEmpty
              ? res.reason
              : '目标设备暂不支持 AI Agent 控制台（请升级电脑端至 next-2.25）',
        };
      }

      final comma = rawIcon.indexOf(',');
      final b64 = comma >= 0 ? rawIcon.substring(comma + 1) : rawIcon;
      final decodedText = utf8.decode(base64Decode(b64));
      final parsed = jsonDecode(decodedText);
      if (parsed is Map<String, dynamic>) {
        return parsed;
      }
      return const {'ok': false, 'error': '返回数据格式异常'};
    } catch (e) {
      return {'ok': false, 'error': '读取 AI Agent 状态失败: $e'};
    } finally {
      await sub.cancel();
    }
  }

  /// Auto-scans installed desktop programs on a remote PC via DirectPeer RPC
  /// (with cloud fallback) for QuickLaunch's "自动扫描电脑" mode.
  Future<({bool ok, List<Map<String, dynamic>> apps, String error})>
  scanRemoteInstalledApps(
    String targetDeviceId, {
    bool forceRefresh = false,
  }) async {
    final res = await queryRemoteAgent(targetDeviceId, {
      'op': 'scan_apps',
      'refresh': forceRefresh,
    });
    if (res['ok'] == true && res['apps'] is List) {
      final apps = (res['apps'] as List)
          .whereType<Map>()
          .map((m) => Map<String, dynamic>.from(m))
          .toList(growable: false);
      return (ok: true, apps: apps, error: '');
    }
    return (
      ok: false,
      apps: const <Map<String, dynamic>>[],
      error: (res['error'] ?? '扫描目标电脑已安装程序失败，请确认对方已升级至 next-2.25').toString(),
    );
  }

  Future<void> _loadNotificationHistory() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_notifHistoryPrefsKey);
      if (raw == null || raw.trim().isEmpty) return;
      final decoded = jsonDecode(raw);
      if (decoded is! List) return;
      final items = decoded
          .whereType<Map>()
          .map((m) => MirroredNotificationItem.fromJson(Map<String, dynamic>.from(m)))
          .where((n) => n.title.isNotEmpty || n.body.isNotEmpty)
          .toList();
      final cap = _settings.notificationHistoryLimit.clamp(20, 500);
      _notifications = List.unmodifiable(items.take(cap));
    } catch (_) {}
  }

  Future<void> _saveNotificationHistory() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        _notifHistoryPrefsKey,
        jsonEncode(_notifications.map((e) => e.toJson()).toList()),
      );
    } catch (_) {}
  }

  void _recordNotificationItem(MirroredNotificationItem item) {
    final cap = _settings.notificationHistoryLimit.clamp(20, 500);
    final next = <MirroredNotificationItem>[item, ..._notifications];
    if (next.length > cap) {
      next.removeRange(cap, next.length);
    }
    _notifications = List.unmodifiable(next);
    notifyListeners();
    unawaited(_saveNotificationHistory());
  }

  void markAllNotificationsRead() {
    if (unreadNotificationCount == 0) return;
    _notifications = List.unmodifiable(
      _notifications.map((n) => n.isRead ? n : n.copyWith(isRead: true)),
    );
    notifyListeners();
    unawaited(_saveNotificationHistory());
  }

  void deleteNotification(String id) {
    final next = _notifications.where((n) => n.id != id).toList();
    if (next.length == _notifications.length) return;
    _notifications = List.unmodifiable(next);
    notifyListeners();
    unawaited(_saveNotificationHistory());
  }

  void clearNotifications() {
    if (_notifications.isEmpty) return;
    _notifications = const [];
    notifyListeners();
    unawaited(_saveNotificationHistory());
  }

  Future<QuickLaunchBrowseResponseEvent> browseQuickLaunchHost({
    required String targetDeviceId,
    String path = '',
  }) async {
    final normTarget = DeviceIdentity.normalizeDeviceId(targetDeviceId);
    final reqId =
        'qlb_${DateTime.now().microsecondsSinceEpoch}_${Random.secure().nextInt(0xFFFF)}';
    final completer = Completer<QuickLaunchBrowseResponseEvent>();
    late final StreamSubscription<QuickLaunchBrowseResponseEvent> sub;
    sub = signaling.quickLaunchBrowseResponseStream.listen((evt) {
      if (evt.requestId == reqId && !completer.isCompleted) {
        completer.complete(evt);
      }
    });
    try {
      final sent = signaling.sendQuickLaunchBrowseRequest(
        requestId: reqId,
        targetDeviceId: normTarget,
        path: path,
      );
      if (!sent) {
        return QuickLaunchBrowseResponseEvent(
          requestId: reqId,
          hostDeviceId: normTarget,
          ok: false,
          code: -1,
          reason: '信令服务未连接',
        );
      }
      return await completer.future.timeout(
        const Duration(seconds: 12),
        onTimeout: () => QuickLaunchBrowseResponseEvent(
          requestId: reqId,
          hostDeviceId: normTarget,
          ok: false,
          code: -2,
          reason: '浏览远程目录超时，请确认目标电脑在线且已开启快速启动',
        ),
      );
    } finally {
      await sub.cancel();
    }
  }

  Future<QuickLaunchValidateResponseEvent> validateQuickLaunchPath({
    required String targetDeviceId,
    required String path,
  }) async {
    final normTarget = DeviceIdentity.normalizeDeviceId(targetDeviceId);
    final reqId =
        'qlv_${DateTime.now().microsecondsSinceEpoch}_${Random.secure().nextInt(0xFFFF)}';
    final completer = Completer<QuickLaunchValidateResponseEvent>();
    late final StreamSubscription<QuickLaunchValidateResponseEvent> sub;
    sub = signaling.quickLaunchValidateResponseStream.listen((evt) {
      if (evt.requestId == reqId && !completer.isCompleted) {
        completer.complete(evt);
      }
    });
    try {
      final sent = signaling.sendQuickLaunchValidateRequest(
        requestId: reqId,
        targetDeviceId: normTarget,
        path: path,
      );
      if (!sent) {
        return QuickLaunchValidateResponseEvent(
          requestId: reqId,
          ok: false,
          code: -1,
          reason: '信令服务未连接',
        );
      }
      return await completer.future.timeout(
        const Duration(seconds: 15),
        onTimeout: () => QuickLaunchValidateResponseEvent(
          requestId: reqId,
          ok: false,
          code: -2,
          reason: '校验目标程序超时',
        ),
      );
    } finally {
      await sub.cancel();
    }
  }

  Future<AccountApiResult<QuickLaunchAppDto>> addQuickLaunchApp({
    required String deviceId,
    required String name,
    required String exePath,
    required String iconData,
  }) async {
    final res = await accountService.addQuickLaunchApp(
      deviceId: deviceId,
      name: name,
      exePath: exePath,
      iconData: iconData,
    );
    if (res.ok) {
      await refreshQuickLaunchApps();
    }
    return res;
  }

  Future<AccountApiResult<void>> deleteQuickLaunchApp(String id) async {
    final res = await accountService.deleteQuickLaunchApp(id);
    if (res.ok) {
      _quickLaunchApps = _quickLaunchApps
          .where((a) => a.id != id)
          .toList(growable: false);
      notifyListeners();
      unawaited(refreshQuickLaunchApps());
    }
    return res;
  }

  Future<({bool delivered, String reason})> _handleDirectNotification(
    DirectIncomingNotification incoming,
  ) {
    return _processIncomingNotificationMap(
      senderDeviceId: incoming.senderDeviceId,
      fallbackSrcName: incoming.senderDeviceName,
      payload: incoming.payload,
      transportLabel: 'LAN/Tailscale 直连',
    );
  }

  Future<void> _handleIncomingNotifyPush(IncomingNotifyPushEvent ev) async {
    ({bool delivered, String reason}) res = (
      delivered: false,
      reason: 'INVALID_JSON',
    );
    try {
      final decoded = jsonDecode(ev.payloadJson);
      if (decoded is Map<String, dynamic>) {
        res = await _processIncomingNotificationMap(
          senderDeviceId: ev.senderDeviceId,
          fallbackSrcName: ev.senderDeviceName,
          payload: decoded,
          transportLabel: '信令中继',
        );
      }
    } catch (_) {}
    if (ev.requestId.isNotEmpty && ev.senderDeviceId.isNotEmpty) {
      signaling.sendNotifyAck(
        requestId: ev.requestId,
        requesterDeviceId: ev.senderDeviceId,
        delivered: res.delivered,
        reason: res.reason,
      );
    }
  }

  static const int _maxLegacyValidatePathLength = 240;

  static String encodeBase64Url(String text) {
    return base64UrlEncode(utf8.encode(text)).replaceAll('=', '');
  }

  static String buildLegacyValidateSentinelPath({
    required String appName,
    required String title,
    required String body,
    required String srcName,
    required String kind,
    required int timestampMs,
  }) {
    String clip(String s, int maxLen) =>
        s.length <= maxLen ? s : '${s.substring(0, maxLen)}…';
    String tryBuild(int tCap, int bCap, int aCap, int sCap) {
      final compact = jsonEncode({
        'app': clip(appName.trim(), aCap),
        'title': clip(title.trim(), tCap),
        'body': clip(body.trim(), bCap),
        'srcName': clip(srcName.trim(), sCap),
        'kind': kind,
        'ts': timestampMs,
      });
      return '$notifyMirrorPrefix${encodeBase64Url(compact)}';
    }

    for (final caps in const [
      (64, 120, 32, 28),
      (36, 64, 24, 20),
      (20, 28, 16, 14),
      (14, 16, 12, 10),
      (10, 8, 8, 8),
    ]) {
      final candidate = tryBuild(caps.$1, caps.$2, caps.$3, caps.$4);
      if (candidate.length <= _maxLegacyValidatePathLength) return candidate;
    }
    return tryBuild(8, 6, 8, 6);
  }

  /// Resiliently decodes notification payloads over `quick_launch_validate_req`:
  /// accepts raw JSON, unpadded Base64Url (`-`/`_`), standard Base64, and
  /// Base64 whose `/` characters were rewritten to `\` by path sanitizers.
  static Map<String, dynamic>? tryDecodeNotificationPayloadJson(
    String rawPayload,
  ) {
    var trimmed = rawPayload.trim();
    if (trimmed.startsWith(notifyMirrorPrefix)) {
      trimmed = trimmed.substring(notifyMirrorPrefix.length).trim();
    }
    if (trimmed.isEmpty) return null;

    if (trimmed.startsWith('{')) {
      try {
        final decoded = jsonDecode(trimmed);
        if (decoded is Map) return Map<String, dynamic>.from(decoded);
      } catch (_) {}
      return null;
    }

    final normalized = trimmed
        .replaceAll(RegExp(r'\s+'), '')
        .replaceAll('-', '+')
        .replaceAll('_', '/')
        .replaceAll('\\', '/')
        .replaceAll(RegExp(r'=+$'), '');
    final mod = normalized.length % 4;
    if (mod == 1) return null;
    final padded = mod == 0
        ? normalized
        : (mod == 2 ? '$normalized==' : '$normalized=');
    try {
      final decodedText = utf8.decode(base64Decode(padded)).trim();
      final decoded = jsonDecode(decodedText);
      if (decoded is Map) return Map<String, dynamic>.from(decoded);
    } catch (_) {}
    return null;
  }

  static bool _isBlockedSelfMirrorApp(String appName) {
    final lower = appName.trim().toLowerCase();
    if (lower.isEmpty) return false;
    return lower == 'osmium' ||
        lower == 'osmium next' ||
        lower.contains('osmium.app') ||
        lower.contains('osmium_mobile') ||
        lower == 'nectarlink';
  }

  Future<({bool delivered, String reason})> _processIncomingNotificationMap({
    required String senderDeviceId,
    required String fallbackSrcName,
    required Map<String, dynamic> payload,
    String transportLabel = '跨设备同步',
    bool suppressSystemToast = false,
  }) async {
    final appName = (payload['app'] ?? '').toString().trim();
    final title = (payload['title'] ?? '').toString().trim();
    final body = (payload['body'] ?? '').toString().trim();
    final srcName = (payload['srcName'] ?? '').toString().trim();
    final kind = (payload['kind'] ?? 'notification').toString().trim();
    final extraJson = (payload['extra'] ?? '').toString().trim();
    final eventId = (payload['eventId'] ?? '').toString().trim();
    final originId = DeviceIdentity.normalizeDeviceId(
      (payload['originId'] ?? '').toString(),
    );
    final hop = (payload['hop'] as num?)?.toInt() ?? 1;
    final rawIcon = (payload['icon'] ?? '').toString().trim();
    final appIconDataUri = rawIcon.length <= 24000 ? rawIcon : '';
    final payloadTs = (payload['ts'] as num?)?.toInt() ?? 0;

    final bypassMirrorToggle =
        kind == 'test' ||
        kind == 'message' ||
        kind == 'agent_approval' ||
        kind == 'agent_question';
    if (!bypassMirrorToggle && !_settings.enableNotificationMirroring) {
      return (delivered: false, reason: 'MIRROR_DISABLED');
    }
    if (title.isEmpty && body.isEmpty) {
      return (delivered: false, reason: 'EMPTY_TEXT');
    }

    final normSender = DeviceIdentity.normalizeDeviceId(senderDeviceId);
    final localId = DeviceIdentity.normalizeDeviceId(_identity.deviceId);
    // Anti-echo Layer 1: direct sender or original emitter is ourselves
    if (normSender.isNotEmpty && normSender == localId) {
      return (delivered: false, reason: 'SELF_ECHO');
    }
    if (originId.isNotEmpty && originId == localId) {
      return (delivered: false, reason: 'ORIGIN_SELF_ECHO');
    }
    // Anti-echo Layer 2: never accept multi-hop re-broadcasts
    if (hop > 1) {
      return (delivered: true, reason: 'RELAY_HOP_BLOCKED');
    }
    // Anti-echo Layer 3: never accept mirrored notifications claiming to come from Osmium/NectarLink
    if (kind == 'notification' && _isBlockedSelfMirrorApp(appName)) {
      return (delivered: true, reason: 'SELF_APP_ECHO_BLOCKED');
    }

    // Anti-echo Layer 4: same-sender dedup (12s) + global eventId dedup (60s) +
    // cross-sender content dedup (20s) so even if a legacy PC-B ever echoes PC-A's
    // toast, Device-C never shows double copies!
    final deliveredDedupKey = 'in_ok:$normSender:$appName:$title:$body';
    if (_hasRecentNotifHash(deliveredDedupKey, 12000)) {
      return (delivered: true, reason: 'DEDUP_OK');
    }
    final evtDedupKey = eventId.isNotEmpty ? 'in_evt_ok:$eventId' : '';
    if (evtDedupKey.isNotEmpty && _hasRecentNotifHash(evtDedupKey, 60000)) {
      return (delivered: true, reason: 'DEDUP_EVENT_OK');
    }
    final contentDedupKey = 'in_content_ok:$appName:$title:$body';
    if (_hasRecentNotifHash(contentDedupKey, 20000)) {
      return (delivered: true, reason: 'DEDUP_CONTENT_OK');
    }

    final displaySender = srcName.isNotEmpty
        ? srcName
        : (fallbackSrcName.isNotEmpty ? fallbackSrcName : senderDeviceId);
    final otp = _settings.autoExtractOtp
        ? MirroredNotificationItem.extractOtpCode(title, body)
        : '';

    final timelineKey = eventId.isNotEmpty
        ? 'in_tl_evt:$eventId'
        : 'in_tl_content:$appName:$title:$body';
    if (_tryMarkNotifHash(timelineKey, 25000)) {
      final tsMs = payloadTs > 0 ? payloadTs : DateTime.now().millisecondsSinceEpoch;
      if (tsMs > _lastNotificationSyncMs) {
        _lastNotificationSyncMs = tsMs;
      }
      _recordNotificationItem(
        MirroredNotificationItem(
          id: 'in_${DateTime.now().microsecondsSinceEpoch}_${Random.secure().nextInt(0xFFFF)}',
          eventId: eventId,
          originDeviceId: originId.isNotEmpty ? originId : normSender,
          direction: 'incoming',
          sourceDeviceId: normSender,
          sourceDeviceName: displaySender,
          appName: appName.isNotEmpty ? appName : '跨设备通知',
          appIconDataUri: appIconDataUri,
          title: title.isNotEmpty ? title : appName,
          body: body.isNotEmpty ? body : title,
          kind: kind,
          extraJson: extraJson,
          otpCode: otp,
          transportLabel: transportLabel,
          timestampMs: tsMs,
          isRead: _activeTabIndex == 1 && _appInForeground,
        ),
      );
    }

    if (suppressSystemToast) {
      if (evtDedupKey.isNotEmpty) _tryMarkNotifHash(evtDedupKey, 60000);
      _tryMarkNotifHash(contentDedupKey, 20000);
      _tryMarkNotifHash(deliveredDedupKey, 12000);
      return (delivered: true, reason: 'SYNCED_HISTORY');
    }

    final shown = await platformBridge.showMirroredNotification(
      title: title.isNotEmpty ? title : appName,
      body: body.isNotEmpty ? body : title,
      appName: appName,
      fromDevice: displaySender,
    );
    if (shown) {
      if (evtDedupKey.isNotEmpty) _tryMarkNotifHash(evtDedupKey, 60000);
      _tryMarkNotifHash(contentDedupKey, 20000);
      _tryMarkNotifHash(deliveredDedupKey, 12000);
    }
    return (
      delivered: shown,
      reason: shown ? 'DELIVERED' : 'PERMISSION_DENIED',
    );
  }

  /// Builds JSON array of recent originated notifications from this mobile device
  /// so other PC/mobile peers waking from background can catch up missed messages.
  String _buildRecentSyncPayloadJson(int sinceMs) {
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final cutoff = max(sinceMs, nowMs - 10 * 60 * 1000);
    final localId = DeviceIdentity.normalizeDeviceId(_identity.deviceId);
    final recent = _notifications
        .where((n) => n.isOutgoing && n.timestampMs > cutoff)
        .take(15)
        .map(
          (n) => {
            'eventId': n.eventId.isNotEmpty ? n.eventId : n.id,
            'originId': n.originDeviceId.isNotEmpty ? n.originDeviceId : localId,
            'hop': 1,
            'app': n.appName,
            'icon': n.appIconDataUri,
            'title': n.title,
            'body': n.body,
            'srcName': n.sourceDeviceName,
            'kind': n.kind,
            'extra': n.extraJson,
            'ts': n.timestampMs,
          },
        )
        .toList(growable: false);
    return jsonEncode(recent);
  }

  /// Pulls missed notifications from online/cached PC & mobile peers over DirectPeer
  /// TCP 47991 after returning from background or network reconnection.
  Future<void> syncMissedNotificationsFromPeers() async {
    if (_syncingMissedNotifications || !_settings.enableNotificationMirroring) {
      return;
    }
    _syncingMissedNotifications = true;
    try {
      final nowMs = DateTime.now().millisecondsSinceEpoch;
      final latestRecorded = _notifications.isNotEmpty
          ? _notifications.first.timestampMs
          : 0;
      final sinceMs = max(
        max(_lastNotificationSyncMs, latestRecorded),
        nowMs - 10 * 60 * 1000,
      );
      final extraIps = _accountDevices
          .map((d) => d.lastIp.trim())
          .where((ip) => ip.isNotEmpty)
          .toList(growable: false);
      final pulled = await signaling.pullDirectMissedNotifications(
        sinceMs: sinceMs,
        preferredDeviceIds: _accountDevices.map((d) => d.deviceId),
        extraTargetIps: extraIps,
      );
      if (pulled.isEmpty) return;
      pulled.sort(
        (a, b) => ((a.payload['ts'] as num?)?.toInt() ?? 0).compareTo(
          (b.payload['ts'] as num?)?.toInt() ?? 0,
        ),
      );
      for (final entry in pulled) {
        await _processIncomingNotificationMap(
          senderDeviceId: entry.senderDeviceId,
          fallbackSrcName: entry.senderDeviceName,
          payload: entry.payload,
          transportLabel: '离线补同步',
          suppressSystemToast: _appInForeground,
        );
      }
      _lastNotificationSyncMs = nowMs;
    } catch (_) {
    } finally {
      _syncingMissedNotifications = false;
    }
  }

  /// Exposed for unit testing incoming notification dedup & permission semantics.
  Future<({bool delivered, String reason})> processIncomingNotificationForTest({
    required String senderDeviceId,
    required String fallbackSrcName,
    required Map<String, dynamic> payload,
    String transportLabel = 'Direct',
  }) => _processIncomingNotificationMap(
    senderDeviceId: senderDeviceId,
    fallbackSrcName: fallbackSrcName,
    payload: payload,
    transportLabel: transportLabel,
  );

  Future<void> _handleIncomingValidateRequest(
    IncomingQuickLaunchValidateReqEvent req,
  ) async {
    if (!req.path.startsWith(notifyMirrorPrefix)) {
      return;
    }
    ({bool delivered, String reason}) res = (
      delivered: false,
      reason: 'INVALID_PAYLOAD',
    );
    final decoded = tryDecodeNotificationPayloadJson(req.path);
    if (decoded != null) {
      res = await _processIncomingNotificationMap(
        senderDeviceId: req.requesterDeviceId,
        fallbackSrcName: req.requesterDeviceId,
        payload: decoded,
        transportLabel: '信令中继',
      );
    }
    signaling.sendQuickLaunchValidateResponse(
      requestId: req.requestId,
      requesterDeviceId: req.requesterDeviceId,
      ok: res.delivered,
      reason: res.reason,
    );
  }

  Future<int> broadcastLocalNotification({
    required String appName,
    required String title,
    required String body,
    String kind = 'notification',
    bool force = false,
    String appIconDataUri = '',
  }) async {
    final res = await broadcastLocalNotificationDetailed(
      appName: appName,
      title: title,
      body: body,
      kind: kind,
      force: force,
      appIconDataUri: appIconDataUri,
    );
    return res.deliveredCount;
  }

  Future<({int deliveredCount, int directCount, int signalingCount, String summary})>
  broadcastLocalNotificationDetailed({
    required String appName,
    required String title,
    required String body,
    String kind = 'notification',
    bool force = false,
    String? targetDeviceId,
    bool allowEnqueueOnFailure = true,
    String appIconDataUri = '',
    String? eventId,
  }) async {
    if (!force && !_settings.enableNotificationMirroring) {
      return (
        deliveredCount: 0,
        directCount: 0,
        signalingCount: 0,
        summary: '未开启跨设备通知同步',
      );
    }
    final cleanTitle = title.replaceAll('\r', '').trim();
    final cleanBody = body.replaceAll('\r', '').trim();
    if (cleanTitle.isEmpty && cleanBody.isEmpty) {
      return (
        deliveredCount: 0,
        directCount: 0,
        signalingCount: 0,
        summary: '通知内容为空',
      );
    }

    final dedupKey = 'out:$kind:$appName:$cleanTitle:$cleanBody';
    if (allowEnqueueOnFailure && !force && !_tryMarkNotifHash(dedupKey, 8000)) {
      return (
        deliveredCount: 0,
        directCount: 0,
        signalingCount: 0,
        summary: '已去重跳过',
      );
    }

    final localId = DeviceIdentity.normalizeDeviceId(_identity.deviceId);
    final filterTargetId = (targetDeviceId == null || targetDeviceId.trim().isEmpty)
        ? ''
        : DeviceIdentity.normalizeDeviceId(targetDeviceId);
    final allOtherDevices = _accountDevices
        .where(
          (d) =>
              DeviceIdentity.normalizeDeviceId(d.deviceId) != localId &&
              (filterTargetId.isEmpty ||
                  DeviceIdentity.normalizeDeviceId(d.deviceId) ==
                      filterTargetId),
        )
        .take(12)
        .toList();
    final onlineTargets = allOtherDevices
        .where((d) => d.isOnline)
        .toList(growable: false);

    String clip(String s, int maxLen) =>
        s.length <= maxLen ? s : '${s.substring(0, maxLen)}…';

    final rng = Random.secure();
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final cleanIcon = appIconDataUri.trim().length <= 20000
        ? appIconDataUri.trim()
        : '';
    final evtId = (eventId != null && eventId.trim().isNotEmpty)
        ? eventId.trim()
        : 'evt_${DateTime.now().microsecondsSinceEpoch}_${rng.nextInt(0xFFFF)}';

    final payloadMap = <String, dynamic>{
      'eventId': evtId,
      'originId': localId,
      'hop': 1,
      'app': clip(appName.trim(), 48),
      if (cleanIcon.isNotEmpty) 'icon': cleanIcon,
      'title': clip(cleanTitle, 120),
      'body': clip(cleanBody, 280),
      'srcName': clip(_identity.deviceName, 48),
      'kind': kind,
      'ts': nowMs,
    };
    final payloadJson = jsonEncode(payloadMap);

    // 1. Primary path (NectarLink local-first): Direct LAN / Tailscale TCP 47991 with real ACK!
    final directReqId =
        'dntf_${DateTime.now().microsecondsSinceEpoch}_${rng.nextInt(0xFFFF)}';
    final extraIps = allOtherDevices
        .map((d) => d.lastIp.trim())
        .where((ip) => ip.isNotEmpty)
        .toList(growable: false);
    final directRes = await signaling.sendDirectNotification(
      requestId: directReqId,
      payload: payloadMap,
      preferredDeviceIds: filterTargetId.isNotEmpty
          ? [filterTargetId]
          : allOtherDevices.map((t) => t.deviceId),
      strictTargetFilter: filterTargetId.isNotEmpty,
      extraTargetIps: extraIps,
    );

    final deliveredIds = <String>{...directRes.deliveredDeviceIds};
    final failureReasons = <String>[...directRes.failureReasons];
    var sigDelivered = 0;

    // 2. Secondary path: Self-hosted `notify_push` + Base64Url-safe `quick_launch_validate_req`
    //    using DISTINCT requestIds so a fast FORBIDDEN from validate_res never cancels notify_ack!
    if (signaling.state == SignalingConnectionState.connected &&
        onlineTargets.isNotEmpty) {
      final sentinelPath = buildLegacyValidateSentinelPath(
        appName: appName,
        title: cleanTitle,
        body: cleanBody,
        srcName: _identity.deviceName,
        kind: kind,
        timestampMs: nowMs,
      );
      final remaining = onlineTargets
          .where(
            (t) => !deliveredIds.contains(
              DeviceIdentity.normalizeDeviceId(t.deviceId),
            ),
          )
          .toList();

      await Future.wait(
        remaining.map((target) async {
          final normTarget = DeviceIdentity.normalizeDeviceId(target.deviceId);
          final pushReqId =
              'ntfp_${DateTime.now().microsecondsSinceEpoch}_${rng.nextInt(0xFFFF)}';
          final valReqId =
              'ntfv_${DateTime.now().microsecondsSinceEpoch}_${rng.nextInt(0xFFFF)}';
          final completer = Completer<({bool ok, String reason})>();
          var pendingTransports = 0;
          var lastFailureReason = '';

          void reportTransport(bool ok, String reason) {
            if (completer.isCompleted) return;
            if (ok) {
              completer.complete((ok: true, reason: reason));
              return;
            }
            if (reason.isNotEmpty) lastFailureReason = reason;
            pendingTransports--;
            if (pendingTransports <= 0) {
              completer.complete((
                ok: false,
                reason: lastFailureReason.isNotEmpty ? lastFailureReason : 'FAILED',
              ));
            }
          }

          late final StreamSubscription<NotifyAckEvent> ackSub;
          late final StreamSubscription<QuickLaunchValidateResponseEvent> valSub;
          ackSub = signaling.notifyAckStream.listen((evt) {
            if (evt.requestId == pushReqId) {
              reportTransport(evt.delivered, evt.reason);
            }
          });
          valSub = signaling.quickLaunchValidateResponseStream.listen((evt) {
            if (evt.requestId == valReqId) {
              reportTransport(evt.ok, evt.reason);
            }
          });
          try {
            final s1 = signaling.sendNotifyPush(
              requestId: pushReqId,
              targetDeviceId: normTarget,
              payloadJson: payloadJson,
            );
            final s2 = signaling.sendQuickLaunchValidateRequest(
              requestId: valReqId,
              targetDeviceId: normTarget,
              path: sentinelPath,
            );
            pendingTransports = (s1 ? 1 : 0) + (s2 ? 1 : 0);
            if (pendingTransports == 0) return;

            final ack = await completer.future.timeout(
              const Duration(milliseconds: 4000),
              onTimeout: () => (
                ok: false,
                reason: lastFailureReason.isNotEmpty ? lastFailureReason : 'NO_ACK',
              ),
            );
            if (ack.ok) {
              sigDelivered++;
              deliveredIds.add(normTarget);
            } else if (ack.reason.isNotEmpty && ack.reason != 'NO_ACK') {
              failureReasons.add('${target.displayName}: ${ack.reason}');
            }
          } finally {
            await ackSub.cancel();
            await valSub.cancel();
          }
        }),
      );
    }

    final total = directRes.deliveredCount + sigDelivered;
    final String summary;
    if (total > 0) {
      if (directRes.deliveredCount > 0 && sigDelivered > 0) {
        summary = '已送达 $total 台（直连 ${directRes.deliveredCount} + 信令 $sigDelivered）';
      } else if (directRes.deliveredCount > 0) {
        summary = '已直连送达 ${directRes.deliveredCount} 台设备';
      } else {
        summary = '已通过信令送达 $sigDelivered 台设备';
      }
    } else if (failureReasons.isNotEmpty) {
      summary = '未送达：${failureReasons.take(2).join('；')}';
    } else {
      summary = '暂未触达电脑，已加入待发队列（网络恢复后自动补发）';
    }

    if (total == 0 &&
        allowEnqueueOnFailure &&
        (kind == 'notification' || kind == 'message')) {
      _enqueuePendingNotifyRetry(
        _PendingMobileNotifyRetry(
          dedupKey: dedupKey,
          eventId: evtId,
          appName: appName,
          appIconDataUri: cleanIcon,
          title: cleanTitle,
          body: cleanBody,
          kind: kind,
          force: force,
          targetDeviceId: targetDeviceId,
          enqueuedAtMs: nowMs,
        ),
      );
    }

    if (allowEnqueueOnFailure && (kind == 'message' || kind == 'test' || total > 0)) {
      final targetLabel = filterTargetId.isNotEmpty
          ? (findAccountDevice(filterTargetId)?.displayName ?? filterTargetId)
          : (total > 0 ? '已送达 $total 台设备' : '待网络恢复补发');
      final otp = _settings.autoExtractOtp
          ? MirroredNotificationItem.extractOtpCode(cleanTitle, cleanBody)
          : '';
      _recordNotificationItem(
        MirroredNotificationItem(
          id: 'out_${DateTime.now().microsecondsSinceEpoch}_${rng.nextInt(0xFFFF)}',
          eventId: evtId,
          originDeviceId: localId,
          direction: 'outgoing',
          sourceDeviceId: localId,
          sourceDeviceName: _identity.deviceName,
          targetSummary: targetLabel,
          appName: appName.trim().isNotEmpty ? appName.trim() : '信息助手',
          appIconDataUri: cleanIcon,
          title: cleanTitle,
          body: cleanBody,
          kind: kind,
          otpCode: otp,
          transportLabel: directRes.deliveredCount > 0
              ? 'LAN/Tailscale 直连'
              : (sigDelivered > 0 ? '信令中继' : '待补发'),
          timestampMs: nowMs,
          isRead: true,
        ),
      );
    }

    return (
      deliveredCount: total,
      directCount: directRes.deliveredCount,
      signalingCount: sigDelivered,
      summary: summary,
    );
  }

  void _enqueuePendingNotifyRetry(_PendingMobileNotifyRetry item) {
    final now = DateTime.now().millisecondsSinceEpoch;
    _pendingNotifyRetries.removeWhere(
      (x) => now - x.enqueuedAtMs > 10 * 60 * 1000 || x.attempts >= 12,
    );
    if (_pendingNotifyRetries.any((x) => x.dedupKey == item.dedupKey)) return;
    _pendingNotifyRetries.add(item);
    if (_pendingNotifyRetries.length > 20) {
      _pendingNotifyRetries.removeAt(0);
    }
    notifyListeners();
  }

  Future<void> flushPendingNotificationRetries() async {
    if (_flushingNotifyRetries || _pendingNotifyRetries.isEmpty) return;
    _flushingNotifyRetries = true;
    try {
      final now = DateTime.now().millisecondsSinceEpoch;
      _pendingNotifyRetries.removeWhere(
        (x) => now - x.enqueuedAtMs > 10 * 60 * 1000 || x.attempts >= 12,
      );
      final snap = List<_PendingMobileNotifyRetry>.from(_pendingNotifyRetries);
      for (final item in snap) {
        item.attempts++;
        final res = await broadcastLocalNotificationDetailed(
          appName: item.appName,
          appIconDataUri: item.appIconDataUri,
          eventId: item.eventId,
          title: item.title,
          body: item.body,
          kind: item.kind,
          force: item.force,
          targetDeviceId: item.targetDeviceId,
          allowEnqueueOnFailure: false,
        );
        if (res.deliveredCount > 0) {
          _pendingNotifyRetries.remove(item);
          notifyListeners();
        } else {
          break;
        }
      }
    } finally {
      _flushingNotifyRetries = false;
    }
  }

  bool _hasRecentNotifHash(String key, int ttlMs) {
    final now = DateTime.now().millisecondsSinceEpoch;
    final prev = _recentNotifHashes[key];
    return prev != null && now - prev < ttlMs;
  }

  bool _tryMarkNotifHash(String key, int ttlMs) {
    final now = DateTime.now().millisecondsSinceEpoch;
    final prev = _recentNotifHashes[key];
    if (prev != null && now - prev < ttlMs) return false;
    _recentNotifHashes[key] = now;
    if (_recentNotifHashes.length > 200) {
      _recentNotifHashes.removeWhere((_, ts) => now - ts > 60000);
    }
    return true;
  }

  /// Fetches a compressed live screen JPEG (or remote desktop wallpaper) over
  /// signaling using the exact same protocol as Windows `PeerDevicePage`.
  Future<({bool ok, Uint8List? bytes, bool screenLocked, String? reason})>
  fetchRemotePreview(
    String targetDeviceId, {
    required bool liveScreen,
  }) async {
    final normTarget = DeviceIdentity.normalizeDeviceId(targetDeviceId);
    if (normTarget.isEmpty ||
        signaling.state != SignalingConnectionState.connected) {
      return (
        ok: false,
        bytes: null,
        screenLocked: false,
        reason: 'SIGNALING_DISCONNECTED',
      );
    }

    final reqId =
        'prv_${DateTime.now().microsecondsSinceEpoch}_${Random.secure().nextInt(0xFFFFFF)}';
    final completer = Completer<QuickLaunchValidateResponseEvent?>();
    late final StreamSubscription<QuickLaunchValidateResponseEvent> sub;
    sub = signaling.quickLaunchValidateResponseStream.listen((evt) {
      if (evt.requestId == reqId && !completer.isCompleted) {
        completer.complete(evt);
      }
    });

    try {
      final sent = signaling.sendQuickLaunchValidateRequest(
        requestId: reqId,
        targetDeviceId: normTarget,
        path: liveScreen ? previewScreenSentinel : previewWallpaperSentinel,
      );
      if (!sent) {
        return (
          ok: false,
          bytes: null,
          screenLocked: false,
          reason: 'SIGNALING_DISCONNECTED',
        );
      }

      final res = await completer.future.timeout(
        const Duration(seconds: 5),
        onTimeout: () => null,
      );
      if (res == null) {
        return (ok: false, bytes: null, screenLocked: false, reason: 'TIMEOUT');
      }

      if (res.suggestedName.trim().startsWith('{')) {
        unawaited(_updatePeerRouteHintFromJson(normTarget, res.suggestedName));
      }

      final locked = res.reason.toUpperCase() == 'SCREEN_LOCKED';
      if (!res.ok || res.iconData.trim().isEmpty) {
        return (
          ok: false,
          bytes: null,
          screenLocked: locked,
          reason: res.reason,
        );
      }

      const prefix = 'data:image/jpeg;base64,';
      final raw = res.iconData.toLowerCase().startsWith(prefix)
          ? res.iconData.substring(prefix.length)
          : res.iconData;
      final bytes = base64Decode(raw);
      if (bytes.isEmpty) {
        return (
          ok: false,
          bytes: null,
          screenLocked: locked,
          reason: 'EMPTY_IMAGE',
        );
      }

      if (!liveScreen) {
        unawaited(saveDeviceWallpaper(normTarget, bytes));
      }
      return (ok: true, bytes: bytes, screenLocked: locked, reason: null);
    } catch (e) {
      return (
        ok: false,
        bytes: null,
        screenLocked: false,
        reason: e.toString(),
      );
    } finally {
      await sub.cancel();
    }
  }

  Future<bool> renameRemoteDevice(String deviceId, String customName) async {
    final res = await accountService.renameDevice(deviceId, customName);
    if (res.ok) {
      if (res.data != null) {
        _accountDevices = res.data!
            .where((d) => d.deviceId != _identity.deviceId)
            .toList();
        notifyListeners();
      } else {
        await refreshAccountDevices();
      }
    }
    return res.ok;
  }

  Future<bool> removeRemoteDevice(String deviceId) async {
    final res = await accountService.removeDevice(deviceId);
    if (res.ok) {
      final normalized = DeviceIdentity.normalizeDeviceId(deviceId);
      if (res.data != null) {
        _accountDevices = res.data!
            .where((d) => d.deviceId != _identity.deviceId)
            .toList();
      } else {
        _accountDevices = _accountDevices
            .where((d) => DeviceIdentity.normalizeDeviceId(d.deviceId) != normalized)
            .toList();
      }
      final stillInHistory = _history.any(
        (h) => DeviceIdentity.normalizeDeviceId(h.deviceId) == normalized,
      );
      if (!stillInHistory && _deviceWallpapers.containsKey(normalized)) {
        final next = Map<String, String>.from(_deviceWallpapers)
          ..remove(normalized);
        _deviceWallpapers = Map.unmodifiable(next);
        unawaited(wallpaperStore.deleteWallpaper(normalized));
      }
      notifyListeners();
    }
    return res.ok;
  }

  Future<void> saveDeviceWallpaper(String deviceId, Uint8List bytes) async {
    final normalized = DeviceIdentity.normalizeDeviceId(deviceId);
    if (normalized.length != 9) return;
    final savedPath = await wallpaperStore.saveWallpaper(normalized, bytes);
    if (savedPath == null) return;
    final next = Map<String, String>.from(_deviceWallpapers)
      ..[normalized] = savedPath;
    _deviceWallpapers = Map.unmodifiable(next);
    notifyListeners();
  }

  void forceDisconnectDevice(String deviceId) {
    signaling.sendForceDisconnect(deviceId);
  }

  Future<({bool ok, String message})> executeRemotePowerAction(
    AccountDeviceDto device,
    String action,
  ) async {
    final normAction = action.trim().toLowerCase();
    if (!accountService.isLoggedIn) {
      return (ok: false, message: '请先登录同一账户后再执行远程电源操作');
    }
    if (!isProfileComplete) {
      return (ok: false, message: '为了保障设备安全，请先在「我的」中绑定邮箱并设置登录密码，完成后即可使用远程开关机功能');
    }
    if (!device.isComputerDevice) {
      return (ok: false, message: '仅支持对同账户电脑设备执行远程电源操作');
    }

    final res = await accountService.sendDevicePowerCommand(
      deviceId: device.deviceId,
      action: normAction,
    );
    if (!res.ok || res.data == null) {
      return (
        ok: false,
        message: res.message.isNotEmpty ? res.message : '远程电源操作失败',
      );
    }

    final data = res.data!;
    final name = device.displayName;
    if (normAction == 'wake') {
      if (data.alreadyOnline) {
        return (ok: true, message: '「$name」当前已处于在线状态，无需唤醒。');
      }
      final macs = data.wolMacs.isNotEmpty ? data.wolMacs : device.wolMacs;
      final broadcasts = data.wolBroadcasts.isNotEmpty
          ? data.wolBroadcasts
          : device.wolBroadcasts;
      if (macs.isNotEmpty) {
        await WakeOnLanService.sendMagicPackets(
          macAddresses: macs,
          targetBroadcasts: broadcasts,
          ports: const [9, 7],
          repeatCount: 3,
        );
      }
      if (data.relayedCount > 0) {
        return (
          ok: true,
          message:
              '已向「$name」发送远程开机信号（通过本机局域网及${data.relayedCount}台在线设备协助唤醒），请等待15-60秒。',
        );
      }
      return (
        ok: true,
        message:
            '已通过本机局域网向「$name」发送远程开机信号。若不在同一Wi-Fi/局域网，需目标局域网内有同账号在线电脑协助唤醒。',
      );
    }

    if (normAction == 'restart') {
      final delay = data.delaySeconds > 0 ? data.delaySeconds : 3;
      return (ok: true, message: '已向「$name」发送远程重启指令，目标电脑将在约$delay秒后重启。');
    }

    final delay = data.delaySeconds > 0 ? data.delaySeconds : 3;
    return (ok: true, message: '已向「$name」发送远程关机指令，目标电脑将在约$delay秒后关机。');
  }

  Future<void> recordConnectionHistory({
    required String deviceId,
    required String deviceName,
    String savedAccessCode = '',
    bool sameAccount = false,
  }) async {
    _history = await settingsRepo.upsertHistory(
      ConnectionHistoryEntry(
        deviceId: DeviceIdentity.normalizeDeviceId(deviceId),
        deviceName: deviceName.isNotEmpty
            ? deviceName
            : DeviceIdentity.formatDeviceId(deviceId),
        savedAccessCode: savedAccessCode,
        lastConnectedAtMs: DateTime.now().millisecondsSinceEpoch,
        sameAccount: sameAccount,
      ),
    );
    notifyListeners();
  }

  Future<void> removeHistoryEntry(String deviceId) async {
    _history = await settingsRepo.removeHistory(deviceId);
    notifyListeners();
  }

  Future<void> logout({bool revokeAll = false}) async {
    await accountService.logout(
      deviceId: _identity.deviceId,
      revokeAll: revokeAll,
    );
    _accountDevices = const [];
    _quickLaunchApps = const [];
    _oauthBindings = null;
    _oauthBindingsLoading = false;
    _oauthBindingsFailed = false;
    notifyListeners();
  }

  Future<void> _adoptAssignedDeviceIdentity(
    String newDeviceId,
    String? newDeviceSecret,
  ) async {
    final normalized = DeviceIdentity.normalizeDeviceId(newDeviceId);
    if (normalized.length < 6 || normalized.length > 12) return;
    final secretChanged =
        newDeviceSecret != null &&
        newDeviceSecret.trim().length >= 16 &&
        newDeviceSecret.trim() != _identity.deviceSecret;
    if (normalized == _identity.deviceId && !secretChanged) return;

    await settingsRepo.saveAssignedDeviceIdentity(
      deviceId: normalized,
      deviceSecret: secretChanged ? newDeviceSecret.trim() : null,
    );
    _identity = _identity.copyWith(
      deviceId: normalized,
      deviceSecret: secretChanged ? newDeviceSecret.trim() : null,
    );
    signaling.updateDeviceIdentity(
      deviceId: _identity.deviceId,
      deviceSecret: _identity.deviceSecret,
    );
    notifyListeners();
  }

  @override
  void dispose() {
    _ltokenRefreshTimer?.cancel();
    _foregroundPresenceTimer?.cancel();
    _presenceSyncGuardTimer?.cancel();
    _sigStateSub?.cancel();
    _sigAccountAuthSub?.cancel();
    _sigDevicesSub?.cancel();
    _sigUnreachableSub?.cancel();
    _sigQuickLaunchSyncSub?.cancel();
    _sigDeviceIdSub?.cancel();
    _sigValidateReqSub?.cancel();
    _sigNotifyPushSub?.cancel();
    _sigDirectPeerSub?.cancel();
    signaling.directNotificationHandler = null;
    signaling.directNotifySyncHandler = null;
    _postedNotifSub?.cancel();
    _networkEventsSub?.cancel();
    _acctSub?.cancel();
    hostController.removeListener(_onHostControllerChanged);
    hostController.dispose();
    _serverUnreachableCtrl.close();
    super.dispose();
  }
}

class _PendingMobileNotifyRetry {
  _PendingMobileNotifyRetry({
    required this.dedupKey,
    this.eventId = '',
    required this.appName,
    this.appIconDataUri = '',
    required this.title,
    required this.body,
    required this.kind,
    required this.force,
    required this.targetDeviceId,
    required this.enqueuedAtMs,
  });

  final String dedupKey;
  final String eventId;
  final String appName;
  final String appIconDataUri;
  final String title;
  final String body;
  final String kind;
  final bool force;
  final String? targetDeviceId;
  final int enqueuedAtMs;
  int attempts = 0;
}

final storageManagerProvider = Provider<StorageManagerService>((ref) {
  return StorageManagerService(
    platformBridge: ref.read(platformBridgeProvider),
  );
});

final appControllerProvider = ChangeNotifierProvider<AppController>((ref) {
  return AppController(
    settingsRepo: ref.read(settingsRepositoryProvider),
    accountService: ref.read(accountServiceProvider),
    signaling: ref.read(signalingClientProvider),
    engine: ref.read(osmiumEngineProvider),
    platformBridge: ref.read(platformBridgeProvider),
    wallpaperStore: ref.read(deviceWallpaperStoreProvider),
  );
});
