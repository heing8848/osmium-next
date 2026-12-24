import 'dart:async';
import 'dart:ffi' hide Size;
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_miuix/miuix.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:osmium_mobile/core/models/account_models.dart';
import 'package:osmium_mobile/core/models/osmium_settings.dart';
import 'package:osmium_mobile/core/theme/osmium_theme.dart';
import 'package:osmium_mobile/core/utils/platform_info.dart';
import 'package:osmium_mobile/services/account/account_service.dart';
import 'package:osmium_mobile/services/engine/osmium_engine.dart';
import 'package:osmium_mobile/services/engine/platform_bridge.dart';
import 'package:osmium_mobile/services/session/remote_session_controller.dart';
import 'package:osmium_mobile/services/signaling/signaling_client.dart';
import 'package:osmium_mobile/services/storage/crash_log.dart';
import 'package:osmium_mobile/services/storage/secure_storage_service.dart';
import 'package:osmium_mobile/services/storage/settings_repository.dart';
import 'package:osmium_mobile/state/app_controller.dart';
import 'package:osmium_mobile/ui/devices/devices_tab.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _RoamingRecordingEngine extends OsmiumEngine {
  int notifyNetworkChangedCalls = 0;
  int stopSessionCalls = 0;
  int destroyTransportCalls = 0;

  @override
  bool get isAvailable => true;

  @override
  void notifyNetworkChanged(Pointer<Void>? session) {
    if (session != null && session != nullptr) {
      notifyNetworkChangedCalls++;
    }
  }

  @override
  void stopSession(Pointer<Void>? session) {
    stopSessionCalls++;
  }

  @override
  void destroyTransport(Pointer<Void>? transport) {
    destroyTransportCalls++;
  }
}

class _RoamingPlatformBridge extends PlatformBridge {
  final StreamController<String> networkCtrl =
      StreamController<String>.broadcast();
  final StreamController<String> lifecycleCtrl =
      StreamController<String>.broadcast();

  @override
  Stream<String> get networkEvents => networkCtrl.stream;

  @override
  Stream<String> get lifecycleEvents => lifecycleCtrl.stream;

  @override
  Future<void> setOrientationLock(int mode) async {}

  @override
  Future<void> setImmersiveMode(bool enabled) async {}

  @override
  Future<void> destroySurface() async {}

  @override
  Future<bool> setPointerCapture(bool enabled) async => false;

  void disposeBridge() {
    unawaited(networkCtrl.close());
    unawaited(lifecycleCtrl.close());
  }
}

class _StubSignaling extends SignalingClient {
  final List<String> sentEnds = [];

  @override
  void sendSessionEnd({
    required String sessionId,
    required String targetDeviceId,
    required String reason,
    String role = 'client',
    bool failed = false,
  }) {
    sentEnds.add('$sessionId:$reason:$failed');
  }
}

class _FakeAppController extends AppController {
  _FakeAppController({
    required List<AccountDeviceDto> initialDevices,
    bool initialPresenceSyncing = false,
  }) : _fakeDevices = List<AccountDeviceDto>.from(initialDevices),
       _fakePresenceSyncing = initialPresenceSyncing,
       super(
         settingsRepo: SettingsRepository(SecureStorageService()),
         accountService: AccountService(SecureStorageService()),
         signaling: _StubSignaling(),
         engine: _RoamingRecordingEngine(),
         platformBridge: _RoamingPlatformBridge(),
       );

  List<AccountDeviceDto> _fakeDevices;
  bool _fakePresenceSyncing;
  final List<String> removedDeviceIds = [];

  @override
  bool get isLoggedIn => true;

  @override
  bool get initialized => true;

  @override
  bool get refreshingDevices => false;

  @override
  bool get isPresenceSyncing => _fakePresenceSyncing;

  @override
  SignalingConnectionState get signalingState =>
      SignalingConnectionState.connected;

  @override
  List<AccountDeviceDto> get accountDevices => _fakeDevices;

  void setPresenceSynced(List<AccountDeviceDto> nextDevices) {
    _fakePresenceSyncing = false;
    _fakeDevices = nextDevices;
    notifyListeners();
  }

  @override
  Future<bool> removeRemoteDevice(String deviceId) async {
    removedDeviceIds.add(deviceId);
    _fakeDevices = _fakeDevices
        .where((d) => d.deviceId != deviceId)
        .toList(growable: false);
    notifyListeners();
    return true;
  }

  @override
  Future<({bool ok, Uint8List? bytes, bool screenLocked, String? reason})>
  fetchRemotePreview(
    String deviceId, {
    required bool liveScreen,
  }) async {
    return (ok: false, bytes: null, screenLocked: false, reason: null);
  }
}

Widget _wrapDevicesTab(_FakeAppController app) {
  return ProviderScope(
    overrides: [appControllerProvider.overrideWith((_) => app)],
    child: MediaQuery(
      data: const MediaQueryData(size: Size(412, 915)),
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: ThemeData(brightness: Brightness.dark),
        home: MiuixTheme(
          data: MiuixThemeData(
            colors: OsmiumTheme.darkColors(),
            textStyles: OsmiumTheme.textStyles(),
            brightness: Brightness.dark,
          ),
          child: MiuixScaffold(
            content: (_) => DevicesTab(
              onConnect: (_, {sourceKey}) {},
              onOpenConnect: () {},
              bottomInset: 0,
            ),
          ),
        ),
      ),
    ),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    PlatformInfo.resetNativeProfileForTest();
  });

  tearDown(() {
    PlatformInfo.resetNativeProfileForTest();
  });

  group('Network roaming stability & crash prevention', () {
    test(
      'network switch event notifies native transport without disconnecting active session',
      () async {
        final engine = _RoamingRecordingEngine();
        final bridge = _RoamingPlatformBridge();
        final signaling = _StubSignaling();
        addTearDown(bridge.disposeBridge);

        final ctrl = RemoteSessionController(
          engine: engine,
          platformBridge: bridge,
          signaling: signaling,
          initialSettings: const OsmiumSettings(),
        );
        addTearDown(ctrl.dispose);

        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        server.listen((req) async {
          final ws = await WebSocketTransformer.upgrade(req);
          ws.listen((_) {});
        });
        addTearDown(() => server.close(force: true));

        final clientWs = await WebSocket.connect(
          'ws://127.0.0.1:${server.port}/relay',
        );
        addTearDown(() => clientWs.close());

        ctrl.attachTestRelayAndSessionForTest(
          sessionHandle: Pointer<Void>.fromAddress(0x3000),
          transportHandle: Pointer<Void>.fromAddress(0x4000),
          relayWs: clientWs,
          sessionId: '0123456789ABCDEF0123456789ABCDEF',
          request: const SessionConnectRequest(
            targetDeviceId: '200866630',
            targetDeviceName: 'ALFRED-MECHREVO',
            sameAccount: true,
          ),
        );

        ctrl.triggerNetworkChangedForTest();
        expect(engine.notifyNetworkChangedCalls, 1);
        expect(ctrl.phase, SessionPhase.streaming);
        expect(engine.stopSessionCalls, 0);
      },
    );

    test(
      'duplicate simultaneous remote-ended callbacks during network drop only clean up and schedule reconnect once',
      () async {
        final engine = _RoamingRecordingEngine();
        final bridge = _RoamingPlatformBridge();
        final signaling = _StubSignaling();
        addTearDown(bridge.disposeBridge);

        final ctrl = RemoteSessionController(
          engine: engine,
          platformBridge: bridge,
          signaling: signaling,
          initialSettings: const OsmiumSettings(),
        );
        addTearDown(ctrl.dispose);

        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        server.listen((req) async {
          final ws = await WebSocketTransformer.upgrade(req);
          ws.listen((_) {});
        });
        addTearDown(() => server.close(force: true));

        final clientWs = await WebSocket.connect(
          'ws://127.0.0.1:${server.port}/relay',
        );
        addTearDown(() => clientWs.close());

        ctrl.attachTestRelayAndSessionForTest(
          sessionHandle: Pointer<Void>.fromAddress(0x5000),
          transportHandle: Pointer<Void>.fromAddress(0x6000),
          relayWs: clientWs,
          sessionId: 'FEDCBA9876543210FEDCBA9876543210',
          request: const SessionConnectRequest(
            targetDeviceId: '200866630',
            targetDeviceName: 'ALFRED-MECHREVO',
            sameAccount: true,
          ),
        );

        // Simulate both native recv timeout AND signaling session_end firing together.
        ctrl.triggerRemoteEndedForTest('Network changed - reconnecting');
        ctrl.triggerRemoteEndedForTest('Transport closed');
        await Future<void>.delayed(const Duration(milliseconds: 50));

        expect(engine.stopSessionCalls, 1);
        expect(ctrl.phase, SessionPhase.connectingRelay);
        expect(ctrl.statusText, contains('检测到网络切换'));
        expect(ctrl.statusText, contains('(1/5)'));
      },
    );

    test('classifies transient network exceptions safely in CrashLog', () {
      expect(
        CrashLog.isTransientNetworkError(
          const SocketException('Software caused connection abort'),
        ),
        isTrue,
      );
      expect(
        CrashLog.isTransientNetworkError(const WebSocketException('closed')),
        isTrue,
      );
      expect(
        CrashLog.isTransientNetworkError(TimeoutException('timed out')),
        isTrue,
      );
      expect(CrashLog.isTransientNetworkError(StateError('bug')), isFalse);
      expect(
        RemoteSessionController.isTransientMidSessionDisconnectReason(
          'Network changed - reconnecting',
        ),
        isTrue,
      );
      expect(
        RemoteSessionController.isTransientMidSessionDisconnectReason(
          'Host disconnected',
        ),
        isFalse,
      );
    });
  });

  group('Startup device presence & safe device removal confirmation', () {
    const samplePc = AccountDeviceDto(
      deviceId: '200866630',
      deviceName: 'ALFRED-MECHREVO',
      osVersion: 'Windows 11',
      isOnline: false,
      allowRemote: true,
    );

    testWidgets(
      'cached stationary PC shows checking state instead of premature offline while initial presence sync runs',
      (tester) async {
        final app = _FakeAppController(
          initialDevices: const [samplePc],
          initialPresenceSyncing: true,
        );

        await tester.pumpWidget(_wrapDevicesTab(app));
        await tester.pump(const Duration(milliseconds: 50));

        expect(find.textContaining('正在检测在线状态'), findsOneWidget);
        expect(find.textContaining('· 离线'), findsNothing);

        // Live sync arrives -> flips cleanly to online without any flash.
        app.setPresenceSynced([samplePc.copyWith(isOnline: true)]);
        await tester.pump(const Duration(milliseconds: 50));

        expect(find.textContaining('正在检测在线状态'), findsNothing);
        expect(find.text('进入桌面'), findsOneWidget);
      },
    );

    testWidgets(
      'three-dots remove device requires confirmation dialog with anti-lag arming guard',
      (tester) async {
        tester.view.physicalSize = const Size(412, 915);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final onlinePc = samplePc.copyWith(isOnline: true);
        final app = _FakeAppController(
          initialDevices: [onlinePc],
          initialPresenceSyncing: false,
        );

        await tester.pumpWidget(_wrapDevicesTab(app));
        await tester.pump(const Duration(milliseconds: 50));

        Future<void> pumpFrames(int count, [int stepMs = 50]) async {
          for (var i = 0; i < count; i++) {
            await tester.pump(Duration(milliseconds: stepMs));
          }
        }

        // 1. Open three-dots menu
        final moreBtn = find.byIcon(Icons.more_horiz_rounded);
        expect(moreBtn, findsOneWidget);
        await tester.tap(moreBtn);
        await pumpFrames(12); // 600ms -> bottom sheet spring settled

        // 2. Tap "移除设备" -> MUST NOT remove immediately; must open confirmation dialog
        final removeTile = find.byKey(DevicesTab.removeDeviceMenuKey);
        expect(removeTile, findsOneWidget);
        await tester.ensureVisible(removeTile);
        await tester.pump();
        await tester.tap(removeTile);
        await pumpFrames(10); // 500ms -> dialog settled on screen, STILL <800ms arming cooldown

        expect(app.removedDeviceIds, isEmpty);
        expect(find.text('确认移除设备'), findsOneWidget);
        expect(find.textContaining('ALFRED-MECHREVO'), findsWidgets);
        expect(find.textContaining('200 866 630'), findsWidgets);

        // 3. Immediate buffered tap during lag (<800ms) MUST be ignored by arming guard
        final submitBtn = find.byKey(DevicesTab.removeConfirmSubmitKey);
        expect(submitBtn, findsOneWidget);
        expect(find.text('请稍候…'), findsOneWidget);
        await tester.tap(submitBtn);
        await pumpFrames(2);
        expect(app.removedDeviceIds, isEmpty);

        // 4. Tapping Cancel dismisses without removing
        final cancelBtn = find.byKey(DevicesTab.removeConfirmCancelKey);
        await tester.tap(cancelBtn);
        await pumpFrames(14); // 700ms -> dialog dismissed cleanly
        expect(app.removedDeviceIds, isEmpty);
        expect(find.text('确认移除设备'), findsNothing);
        expect(find.text('ALFRED-MECHREVO'), findsWidgets);

        // 5. Reopen -> tap Remove -> wait for 800ms arming cooldown -> confirm removes device
        await tester.tap(find.byIcon(Icons.more_horiz_rounded));
        await pumpFrames(12);
        await tester.ensureVisible(find.byKey(DevicesTab.removeDeviceMenuKey));
        await tester.pump();
        await tester.tap(find.byKey(DevicesTab.removeDeviceMenuKey));
        await pumpFrames(20); // 1000ms -> dialog settled AND >800ms arming cooldown elapsed

        expect(find.text('确认移除'), findsOneWidget);
        await tester.tap(find.byKey(DevicesTab.removeConfirmSubmitKey));
        await pumpFrames(12);

        expect(app.removedDeviceIds, ['200866630']);
      },
    );
  });
}
