import 'dart:async';
import 'dart:collection';
import 'dart:ffi' hide Size;
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_miuix/miuix.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:osmium_mobile/core/models/account_models.dart';
import 'package:osmium_mobile/core/models/host_status.dart';
import 'package:osmium_mobile/core/models/osmium_settings.dart';
import 'package:osmium_mobile/core/theme/osmium_theme.dart';
import 'package:osmium_mobile/core/utils/platform_info.dart';
import 'package:osmium_mobile/services/engine/osmium_engine.dart';
import 'package:osmium_mobile/services/engine/platform_bridge.dart';
import 'package:osmium_mobile/services/session/aux_channel.dart';
import 'package:osmium_mobile/services/session/community_relay_connection.dart';
import 'package:osmium_mobile/services/session/remote_session_controller.dart';
import 'package:osmium_mobile/services/signaling/signaling_client.dart';
import 'package:osmium_mobile/state/app_controller.dart';
import 'package:osmium_mobile/ui/files/standalone_file_transfer_page.dart';
import 'package:osmium_mobile/ui/me/me_tab.dart';
import 'package:osmium_mobile/ui/session/remote_session_page.dart';
import 'package:osmium_mobile/ui/session/widgets/control_panel_sheet.dart';
import 'package:osmium_mobile/ui/session/widgets/session_signals.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _RecordingEngine extends OsmiumEngine {
  final List<String> callLog = <String>[];
  final Queue<Uint8List> relayOutgoingQueue = Queue<Uint8List>();
  int stopSessionCount = 0;
  int closeTransportCount = 0;
  bool? lastBackgroundPaused;
  int releaseHeldInputCount = 0;

  @override
  bool get isAvailable => true;

  @override
  void stopSession(Pointer<Void>? session) {
    stopSessionCount++;
    callLog.add('stopSession');
    // Mirror OsmiumMobile_StopSession queuing the final Disconnect packet into
    // m_RelayHighSendQueue before Dart closes the relay WebSocket.
    relayOutgoingQueue.add(Uint8List.fromList(const [0xDE, 0xAD, 0xBE, 0xEF]));
  }

  @override
  Uint8List? pollRelayOutgoing(Pointer<Void> transport) {
    if (relayOutgoingQueue.isEmpty) return null;
    callLog.add('pollRelayOutgoing');
    return relayOutgoingQueue.removeFirst();
  }

  @override
  void closeTransport(Pointer<Void>? transport) {
    closeTransportCount++;
    callLog.add('closeTransport');
  }

  @override
  void destroyTransport(Pointer<Void>? transport) {
    callLog.add('destroyTransport');
  }

  @override
  void setBackgroundPaused(Pointer<Void>? session, bool paused) {
    lastBackgroundPaused = paused;
    callLog.add('setBackgroundPaused:$paused');
  }

  @override
  void releaseHeldInput(Pointer<Void>? session, {bool includeKeys = true}) {
    releaseHeldInputCount++;
    callLog.add('releaseHeldInput');
  }
}

class _RecordingSignaling extends SignalingClient {
  final List<({String sessionId, String target, String reason, bool failed})>
  sessionEnds = [];
  final List<String> closedDirectSessions = <String>[];
  final List<String> callLog;

  _RecordingSignaling([List<String>? sharedLog])
    : callLog = sharedLog ?? <String>[];

  @override
  void sendSessionEnd({
    required String sessionId,
    required String targetDeviceId,
    required String reason,
    String role = 'client',
    bool failed = false,
  }) {
    callLog.add('sendSessionEnd:$reason:failed=$failed');
    sessionEnds.add((
      sessionId: sessionId,
      target: targetDeviceId,
      reason: reason,
      failed: failed,
    ));
  }

  @override
  void closeDirectSession(String? sessionId) {
    if (sessionId != null && sessionId.isNotEmpty) {
      closedDirectSessions.add(sessionId);
    }
  }
}

class _FakePlatformBridge extends PlatformBridge {
  final StreamController<String> lifecycleCtrl =
      StreamController<String>.broadcast();
  final List<({String title, String body, bool ongoing})> shownNotifications =
      [];
  int cancelNotificationCount = 0;

  @override
  Stream<String> get lifecycleEvents => lifecycleCtrl.stream;

  @override
  Future<bool> showSessionStatusNotification({
    required String title,
    required String body,
    bool ongoing = false,
  }) async {
    shownNotifications.add((title: title, body: body, ongoing: ongoing));
    return true;
  }

  @override
  Future<void> cancelSessionStatusNotification() async {
    cancelNotificationCount++;
  }

  @override
  Future<void> setOrientationLock(int mode) async {}

  @override
  Future<void> setImmersiveMode(bool enabled) async {}

  @override
  Future<void> destroySurface() async {}

  @override
  Future<bool> setPointerCapture(bool enabled) async => false;

  void disposeBridge() {
    unawaited(lifecycleCtrl.close());
  }
}

class _FakeLifecycleSessionController extends RemoteSessionController {
  _FakeLifecycleSessionController({
    required super.engine,
    required super.platformBridge,
    required super.signaling,
    required super.initialSettings,
  });

  SessionPhase fakePhase = SessionPhase.streaming;
  int disconnectCalls = 0;
  final List<String> disconnectReasons = <String>[];
  final List<bool> backgroundPausedHistory = <bool>[];
  List<DirectTransferSnapshot> fakeDirectTransfers = const [];

  @override
  SessionPhase get phase => fakePhase;

  @override
  bool get hasReceivedFirstFrame => fakePhase == SessionPhase.streaming;

  @override
  HostSessionStatusDto get hostStatus => const HostSessionStatusDto(
    streamWidth: 1920,
    streamHeight: 1080,
  );

  @override
  List<DirectTransferSnapshot> get directTransfers => fakeDirectTransfers;

  @override
  int get activeDirectTransferCount => fakeDirectTransfers
      .where(
        (t) =>
            t.status == DirectTransferStatus.transferring ||
            t.status == DirectTransferStatus.queued ||
            t.status == DirectTransferStatus.paused,
      )
      .length;

  @override
  void setBackgroundPaused(bool paused) {
    backgroundPausedHistory.add(paused);
    super.setBackgroundPaused(paused);
  }

  @override
  Future<void> disconnect({
    bool notifySignaling = true,
    bool resetState = true,
    String reason = '用户主动断开',
  }) async {
    disconnectCalls++;
    disconnectReasons.add(reason);
    fakePhase = SessionPhase.ended;
    notifyListeners();
  }
}

Widget _wrapWithProviders(
  Widget child, {
  required _FakePlatformBridge bridge,
  required _RecordingSignaling signaling,
  required _RecordingEngine engine,
  Size size = const Size(844, 390),
  TargetPlatform platform = TargetPlatform.android,
}) {
  return ProviderScope(
    overrides: [
      platformBridgeProvider.overrideWithValue(bridge),
      signalingClientProvider.overrideWithValue(signaling),
      osmiumEngineProvider.overrideWithValue(engine),
    ],
    child: MediaQuery(
      data: MediaQueryData(size: size),
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: ThemeData(platform: platform, brightness: Brightness.dark),
        home: MiuixTheme(
          data: MiuixThemeData(
            colors: OsmiumTheme.darkColors(),
            textStyles: OsmiumTheme.textStyles(),
            brightness: Brightness.dark,
          ),
          child: child,
        ),
      ),
    ),
  );
}

void _pauseApp(WidgetTester tester) {
  tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
  tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
  tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
}

void _resumeApp(WidgetTester tester) {
  tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
  tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
  tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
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

  group('BackgroundSessionPolicy model & persistence', () {
    test('defaults to grace15s and round-trips all policies cleanly', () {
      const defaults = OsmiumSettings();
      expect(defaults.backgroundSessionPolicy, BackgroundSessionPolicy.grace15s);

      for (final policy in BackgroundSessionPolicy.values) {
        final json = defaults.copyWith(backgroundSessionPolicy: policy).toJson();
        final restored = OsmiumSettings.fromJson(json);
        expect(restored.backgroundSessionPolicy, policy);
      }

      // Missing or out-of-range index gracefully falls back to grace15s.
      expect(
        OsmiumSettings.fromJson(const {'backgroundSessionPolicy': 99})
            .backgroundSessionPolicy,
        BackgroundSessionPolicy.grace15s,
      );
      expect(
        OsmiumSettings.fromJson(const {}).backgroundSessionPolicy,
        BackgroundSessionPolicy.grace15s,
      );
    });
  });

  group('RemoteSessionController clean disconnect ordering & relay flush', () {
    test(
      'disconnect sends signaling session_end first, flushes native Disconnect over open relay WS before closing, and guards concurrent calls',
      () async {
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        final receivedBinary = <Uint8List>[];
        final serverClosed = Completer<void>();
        server.listen((req) async {
          final ws = await WebSocketTransformer.upgrade(req);
          ws.listen(
            (data) {
              if (data is List<int>) {
                receivedBinary.add(Uint8List.fromList(data));
              }
            },
            onDone: () {
              if (!serverClosed.isCompleted) serverClosed.complete();
            },
          );
        });
        addTearDown(() => server.close(force: true));

        final clientWs = await WebSocket.connect(
          'ws://127.0.0.1:${server.port}/relay',
        );
        final engine = _RecordingEngine();
        final signaling = _RecordingSignaling(engine.callLog);
        final bridge = _FakePlatformBridge();
        addTearDown(bridge.disposeBridge);

        final ctrl = RemoteSessionController(
          engine: engine,
          platformBridge: bridge,
          signaling: signaling,
          initialSettings: const OsmiumSettings(),
        );

        ctrl.attachTestRelayAndSessionForTest(
          sessionHandle: Pointer<Void>.fromAddress(0x1000),
          transportHandle: Pointer<Void>.fromAddress(0x2000),
          relayWs: clientWs,
          sessionId: 'ABCDEF0123456789ABCDEF0123456789',
          request: const SessionConnectRequest(
            targetDeviceId: '123456789',
            targetDeviceName: 'TestPC',
            sameAccount: true,
          ),
        );

        // Fire two concurrent disconnect() calls (simulating Back + dispose race).
        await Future.wait([
          ctrl.disconnect(reason: '应用退出'),
          ctrl.disconnect(reason: '二次调用'),
        ]);
        await serverClosed.future.timeout(const Duration(seconds: 2));

        // 1. Signaling session_end fired strictly ONCE and BEFORE stopSession.
        expect(signaling.sessionEnds.length, 1);
        expect(signaling.sessionEnds.first.reason, '应用退出');
        expect(engine.stopSessionCount, 1);

        final endIdx = engine.callLog.indexWhere(
          (e) => e.startsWith('sendSessionEnd'),
        );
        final stopIdx = engine.callLog.indexOf('stopSession');
        final pollIdx = engine.callLog.indexOf('pollRelayOutgoing');
        final destroyIdx = engine.callLog.indexOf('destroyTransport');
        expect(endIdx, lessThan(stopIdx));
        expect(stopIdx, lessThan(pollIdx));
        expect(pollIdx, lessThan(destroyIdx));

        // 2. Relay WebSocket ACTUALLY received the framed 2-byte-length + 4-byte
        //    Disconnect payload [04, 00, DE, AD, BE, EF] BEFORE closing!
        expect(receivedBinary, isNotEmpty);
        final combined = receivedBinary.expand((b) => b).toList();
        expect(combined, equals(const [4, 0, 0xDE, 0xAD, 0xBE, 0xEF]));
      },
    );

    test(
      'local timeout in _handleRemoteEnded notifies host via signaling and skips auto-reconnect while backgrounded',
      () async {
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        server.listen((req) async {
          final ws = await WebSocketTransformer.upgrade(req);
          ws.listen((_) {});
        });
        addTearDown(() => server.close(force: true));

        final ws1 = await WebSocket.connect('ws://127.0.0.1:${server.port}/r1');
        final engine = _RecordingEngine();
        final signaling = _RecordingSignaling(engine.callLog);
        final bridge = _FakePlatformBridge();
        addTearDown(bridge.disposeBridge);

        final ctrl = RemoteSessionController(
          engine: engine,
          platformBridge: bridge,
          signaling: signaling,
          initialSettings: const OsmiumSettings(),
        );
        ctrl.attachTestRelayAndSessionForTest(
          sessionHandle: Pointer<Void>.fromAddress(0x1100),
          transportHandle: Pointer<Void>.fromAddress(0x2100),
          relayWs: ws1,
          sessionId: '11112222333344445555666677778888',
          request: const SessionConnectRequest(
            targetDeviceId: '987654321',
            targetDeviceName: 'OfficePC',
            sameAccount: true,
          ),
        );

        // Backgrounded + local timeout -> MUST send session_end(failed: true)
        // and MUST NOT enter auto-reconnect!
        ctrl.setBackgroundPaused(true);
        ctrl.triggerRemoteEndedForTest('Connection timed out');
        await Future<void>.delayed(const Duration(milliseconds: 50));

        expect(signaling.sessionEnds.length, 1);
        expect(signaling.sessionEnds.first.failed, isTrue);
        expect(ctrl.phase, SessionPhase.ended);

        // Explicit peer disconnect -> MUST NOT echo session_end back.
        final ws2 = await WebSocket.connect('ws://127.0.0.1:${server.port}/r2');
        final sig2 = _RecordingSignaling();
        final ctrl2 = RemoteSessionController(
          engine: _RecordingEngine(),
          platformBridge: bridge,
          signaling: sig2,
          initialSettings: const OsmiumSettings(),
        );
        ctrl2.attachTestRelayAndSessionForTest(
          sessionHandle: Pointer<Void>.fromAddress(0x1200),
          transportHandle: Pointer<Void>.fromAddress(0x2200),
          relayWs: ws2,
          sessionId: '9999AAAABBBBCCCCDDDDEEEEFFFF0000',
          request: const SessionConnectRequest(
            targetDeviceId: '987654321',
            targetDeviceName: 'OfficePC',
            sameAccount: true,
          ),
        );
        ctrl2.triggerRemoteEndedForTest('Host disconnected');
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(sig2.sessionEnds, isEmpty);
      },
    );

    test(
      'CommunityRelayConnection fires onExhausted only on internal exhaustion, never external close',
      () async {
        final sig = SignalingClient();
        addTearDown(sig.dispose);

        var exhaustedCount = 0;
        final conn1 = CommunityRelayConnection(
          sig,
          (_, _, _) async => false,
          () {},
          onExhausted: () => exhaustedCount++,
        );
        conn1.close(); // External close
        expect(exhaustedCount, 0);

        final conn2 = CommunityRelayConnection(
          sig,
          (_, _, _) async => false,
          () {},
          onExhausted: () => exhaustedCount++,
        );
        final ok = await conn2.start(
          const RelayFallbackEvent(
            sessionId: 'AABBCCDDEEFF00112233445566778899',
            relayToken: '',
            relayPath: '',
            unavailable: true,
          ),
        );
        expect(ok, isFalse);
        expect(exhaustedCount, 1);
      },
    );
  });

  group('RemoteSessionPage lifecycle & background disconnect policies', () {
    testWidgets(
      'immediate policy disconnects & pops immediately on AppLifecycleState.paused',
      (tester) async {
        PlatformInfo.applyNativeProfile({
          'os': 'Android',
          'idiom': 'phone',
          'platform': 'android',
        });
        final engine = _RecordingEngine();
        final signaling = _RecordingSignaling();
        final bridge = _FakePlatformBridge();
        addTearDown(bridge.disposeBridge);

        final fakeCtrl = _FakeLifecycleSessionController(
          engine: engine,
          platformBridge: bridge,
          signaling: signaling,
          initialSettings: const OsmiumSettings(
            backgroundSessionPolicy: BackgroundSessionPolicy.immediate,
          ),
        );

        late ProviderContainer container;
        await tester.pumpWidget(
          _wrapWithProviders(
            Consumer(
              builder: (context, ref, _) {
                container = ProviderScope.containerOf(context);
                return Scaffold(
                  body: Center(
                    child: ElevatedButton(
                      onPressed: () {
                        Navigator.of(context).push(
                          MaterialPageRoute<void>(
                            builder: (_) => RemoteSessionPage(
                              request: const SessionConnectRequest(
                                targetDeviceId: '100200300',
                                targetDeviceName: 'Workstation',
                                sameAccount: true,
                              ),
                              sessionControllerForTest: fakeCtrl,
                            ),
                          ),
                        );
                      },
                      child: const Text('OPEN_SESSION'),
                    ),
                  ),
                );
              },
            ),
            bridge: bridge,
            signaling: signaling,
            engine: engine,
          ),
        );
        container
            .read(appControllerProvider)
            .updateSettings(
              const OsmiumSettings(
                backgroundSessionPolicy: BackgroundSessionPolicy.immediate,
              ),
            );
        await tester.tap(find.text('OPEN_SESSION'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        expect(find.byType(RemoteSessionPage), findsOneWidget);

        _pauseApp(tester);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));

        expect(fakeCtrl.disconnectCalls, 1);
        expect(fakeCtrl.disconnectReasons.first, '退回桌面自动断开');
        expect(find.byType(RemoteSessionPage), findsNothing);
        expect(
          bridge.shownNotifications.any(
            (n) => n.title == '已断开远程连接' && !n.ongoing,
          ),
          isTrue,
        );
        _resumeApp(tester);
      },
    );

    testWidgets(
      'grace15s policy survives quick switch+resume and disconnects cleanly after grace expires',
      (tester) async {
        PlatformInfo.applyNativeProfile({
          'os': 'Android',
          'idiom': 'phone',
          'platform': 'android',
        });
        final engine = _RecordingEngine();
        final signaling = _RecordingSignaling();
        final bridge = _FakePlatformBridge();
        addTearDown(bridge.disposeBridge);

        final fakeCtrl = _FakeLifecycleSessionController(
          engine: engine,
          platformBridge: bridge,
          signaling: signaling,
          initialSettings: const OsmiumSettings(
            backgroundSessionPolicy: BackgroundSessionPolicy.grace15s,
          ),
        );

        await tester.pumpWidget(
          _wrapWithProviders(
            Builder(
              builder: (context) => Scaffold(
                body: Center(
                  child: ElevatedButton(
                    onPressed: () {
                      Navigator.of(context).push(
                        MaterialPageRoute<void>(
                          builder: (_) => RemoteSessionPage(
                            request: const SessionConnectRequest(
                              targetDeviceId: '100200300',
                              targetDeviceName: 'GamingPC',
                              sameAccount: true,
                            ),
                            backgroundGraceDuration: const Duration(
                              milliseconds: 120,
                            ),
                            sessionControllerForTest: fakeCtrl,
                          ),
                        ),
                      );
                    },
                    child: const Text('OPEN_GRACE'),
                  ),
                ),
              ),
            ),
            bridge: bridge,
            signaling: signaling,
            engine: engine,
          ),
        );
        await tester.tap(find.text('OPEN_GRACE'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));

        // 1) Quick switch out (50ms) and back -> must NOT disconnect!
        _pauseApp(tester);
        await tester.pump(const Duration(milliseconds: 50));
        expect(fakeCtrl.disconnectCalls, 0);
        expect(fakeCtrl.backgroundPausedHistory.last, isTrue);

        _resumeApp(tester);
        await tester.pump(const Duration(milliseconds: 150));
        expect(fakeCtrl.disconnectCalls, 0);
        expect(fakeCtrl.backgroundPausedHistory.last, isFalse);
        expect(bridge.cancelNotificationCount, greaterThanOrEqualTo(1));
        expect(find.byType(RemoteSessionPage), findsOneWidget);

        // 2) Switch out longer than grace -> MUST disconnect & removeRoute cleanly!
        _pauseApp(tester);
        await tester.pump(const Duration(milliseconds: 180));
        await tester.pump(const Duration(milliseconds: 50));

        expect(fakeCtrl.disconnectCalls, 1);
        expect(fakeCtrl.disconnectReasons.first, '退回桌面超时自动断开');
        expect(find.byType(RemoteSessionPage), findsNothing);
        _resumeApp(tester);
      },
    );

    testWidgets(
      'keepAlive survives pause, but native task_removed and background_expiring force immediate clean disconnect',
      (tester) async {
        PlatformInfo.applyNativeProfile({
          'os': 'Android',
          'idiom': 'phone',
          'platform': 'android',
        });
        final engine = _RecordingEngine();
        final signaling = _RecordingSignaling();
        final bridge = _FakePlatformBridge();
        addTearDown(bridge.disposeBridge);

        final fakeCtrl = _FakeLifecycleSessionController(
          engine: engine,
          platformBridge: bridge,
          signaling: signaling,
          initialSettings: const OsmiumSettings(
            backgroundSessionPolicy: BackgroundSessionPolicy.keepAlive,
          ),
        );

        late ProviderContainer container;
        await tester.pumpWidget(
          _wrapWithProviders(
            Consumer(
              builder: (context, ref, _) {
                container = ProviderScope.containerOf(context);
                return Scaffold(
                  body: Center(
                    child: ElevatedButton(
                      onPressed: () {
                        Navigator.of(context).push(
                          MaterialPageRoute<void>(
                            builder: (_) => RemoteSessionPage(
                              request: const SessionConnectRequest(
                                targetDeviceId: '100200300',
                                targetDeviceName: 'StudioPC',
                                sameAccount: true,
                              ),
                              sessionControllerForTest: fakeCtrl,
                            ),
                          ),
                        );
                      },
                      child: const Text('OPEN_KEEPALIVE'),
                    ),
                  ),
                );
              },
            ),
            bridge: bridge,
            signaling: signaling,
            engine: engine,
          ),
        );
        container
            .read(appControllerProvider)
            .updateSettings(
              const OsmiumSettings(
                backgroundSessionPolicy: BackgroundSessionPolicy.keepAlive,
              ),
            );
        await tester.tap(find.text('OPEN_KEEPALIVE'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));

        _pauseApp(tester);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));
        expect(fakeCtrl.disconnectCalls, 0);
        expect(
          bridge.shownNotifications.any(
            (n) => n.ongoing && n.title.contains('StudioPC'),
          ),
          isTrue,
        );

        // Native swipe-away from Recents emits task_removed -> MUST disconnect immediately!
        bridge.lifecycleCtrl.add('task_removed');
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));

        expect(fakeCtrl.disconnectCalls, 1);
        expect(fakeCtrl.disconnectReasons.first, '应用退出');
        // On next foreground launch, the removed route is immediately gone (0ms, no zombie page).
        _resumeApp(tester);
        await tester.pump();
        expect(find.byType(RemoteSessionPage), findsNothing);
      },
    );

    testWidgets(
      'iOS background_expiring forces clean disconnect & notification even under keepAlive',
      (tester) async {
        PlatformInfo.applyNativeProfile({
          'os': 'iOS',
          'idiom': 'phone',
          'platform': 'ios',
        });
        final engine = _RecordingEngine();
        final signaling = _RecordingSignaling();
        final bridge = _FakePlatformBridge();
        addTearDown(bridge.disposeBridge);

        final fakeCtrl = _FakeLifecycleSessionController(
          engine: engine,
          platformBridge: bridge,
          signaling: signaling,
          initialSettings: const OsmiumSettings(
            backgroundSessionPolicy: BackgroundSessionPolicy.keepAlive,
          ),
        );

        late ProviderContainer container;
        await tester.pumpWidget(
          _wrapWithProviders(
            Consumer(
              builder: (context, ref, _) {
                container = ProviderScope.containerOf(context);
                return Scaffold(
                  body: Center(
                    child: ElevatedButton(
                      onPressed: () {
                        Navigator.of(context).push(
                          MaterialPageRoute<void>(
                            builder: (_) => RemoteSessionPage(
                              request: const SessionConnectRequest(
                                targetDeviceId: '100200300',
                                targetDeviceName: 'MacMini',
                                sameAccount: true,
                              ),
                              sessionControllerForTest: fakeCtrl,
                            ),
                          ),
                        );
                      },
                      child: const Text('OPEN_IOS_KEEPALIVE'),
                    ),
                  ),
                );
              },
            ),
            bridge: bridge,
            signaling: signaling,
            engine: engine,
            platform: TargetPlatform.iOS,
          ),
        );
        container
            .read(appControllerProvider)
            .updateSettings(
              const OsmiumSettings(
                backgroundSessionPolicy: BackgroundSessionPolicy.keepAlive,
              ),
            );
        await tester.tap(find.text('OPEN_IOS_KEEPALIVE'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));

        _pauseApp(tester);
        await tester.pump();
        // iOS does not spam an immediate notification banner on background entry.
        expect(bridge.shownNotifications, isEmpty);
        expect(fakeCtrl.disconnectCalls, 0);

        // OS background task expiration fires -> clean disconnect + user notice!
        bridge.lifecycleCtrl.add('background_expiring');
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));

        expect(fakeCtrl.disconnectCalls, 1);
        expect(fakeCtrl.disconnectReasons.first, '系统后台挂起前断开');
        expect(
          bridge.shownNotifications.any(
            (n) => n.title == '已自动断开远程连接' && n.body.contains('MacMini'),
          ),
          isTrue,
        );
        _resumeApp(tester);
        await tester.pump();
        expect(find.byType(RemoteSessionPage), findsNothing);
      },
    );
  });

  group('StandaloneFileTransferPage background transfer & idle disconnect policy', () {
    testWidgets(
      'keeps transferring in background while active, then disconnects cleanly once idle',
      (tester) async {
        PlatformInfo.applyNativeProfile({
          'os': 'Android',
          'idiom': 'phone',
          'platform': 'android',
        });
        final engine = _RecordingEngine();
        final signaling = _RecordingSignaling();
        final bridge = _FakePlatformBridge();
        addTearDown(bridge.disposeBridge);

        final fakeCtrl = _FakeLifecycleSessionController(
          engine: engine,
          platformBridge: bridge,
          signaling: signaling,
          initialSettings: const OsmiumSettings(
            backgroundSessionPolicy: BackgroundSessionPolicy.immediate,
          ),
        );
        fakeCtrl.fakeDirectTransfers = const [
          DirectTransferSnapshot(
            groupId: 'tx1',
            displayName: 'dataset.zip',
            isOutgoing: true,
            isFolder: false,
            totalFiles: 1,
            completedFiles: 0,
            totalBytes: 1000000,
            transferredBytes: 250000,
            speedBytesPerSec: 120000,
            activeThreads: 4,
            status: DirectTransferStatus.transferring,
          ),
        ];

        late ProviderContainer container;
        await tester.pumpWidget(
          _wrapWithProviders(
            Consumer(
              builder: (context, ref, _) {
                container = ProviderScope.containerOf(context);
                return Scaffold(
                  body: Center(
                    child: ElevatedButton(
                      onPressed: () {
                        Navigator.of(context).push(
                          MaterialPageRoute<void>(
                            builder: (_) => StandaloneFileTransferPage(
                              device: const AccountDeviceDto(
                                deviceId: '555666777',
                                deviceName: 'NAS-PC',
                                isOnline: true,
                                allowRemote: true,
                              ),
                              backgroundGraceDuration: const Duration(
                                milliseconds: 80,
                              ),
                              backgroundTransferPollInterval: const Duration(
                                milliseconds: 40,
                              ),
                              sessionControllerForTest: fakeCtrl,
                            ),
                          ),
                        );
                      },
                      child: const Text('OPEN_FILES'),
                    ),
                  ),
                );
              },
            ),
            bridge: bridge,
            signaling: signaling,
            engine: engine,
            size: const Size(412, 915),
          ),
        );
        container
            .read(appControllerProvider)
            .updateSettings(
              const OsmiumSettings(
                backgroundSessionPolicy: BackgroundSessionPolicy.immediate,
              ),
            );
        await tester.tap(find.text('OPEN_FILES'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        expect(find.byType(StandaloneFileTransferPage), findsOneWidget);

        // App goes to background while active transfer is running -> MUST stay alive!
        _pauseApp(tester);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));
        expect(fakeCtrl.disconnectCalls, 0);
        expect(find.byType(StandaloneFileTransferPage), findsOneWidget);

        // Transfer completes while still in background -> immediate policy disconnects & removes route!
        fakeCtrl.fakeDirectTransfers = const [
          DirectTransferSnapshot(
            groupId: 'tx1',
            displayName: 'dataset.zip',
            isOutgoing: true,
            isFolder: false,
            totalFiles: 1,
            completedFiles: 1,
            totalBytes: 1000000,
            transferredBytes: 1000000,
            speedBytesPerSec: 0,
            activeThreads: 0,
            status: DirectTransferStatus.completed,
          ),
        ];
        await tester.pump(const Duration(milliseconds: 100));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));

        expect(fakeCtrl.disconnectCalls, 1);
        expect(fakeCtrl.disconnectReasons.first, '退回桌面自动断开');
        _resumeApp(tester);
        await tester.pump();
        expect(find.byType(StandaloneFileTransferPage), findsNothing);
      },
    );
  });

  group('Settings & ControlPanel background policy UI', () {
    testWidgets(
      'ControlPanelSheet exposes background disconnect policy selector and persists changes',
      (tester) async {
        const viewport = Size(1194, 834);
        tester.view.physicalSize = viewport;
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        final engine = _RecordingEngine();
        final signaling = _RecordingSignaling();
        final bridge = _FakePlatformBridge();
        addTearDown(bridge.disposeBridge);

        final fakeCtrl = _FakeLifecycleSessionController(
          engine: engine,
          platformBridge: bridge,
          signaling: signaling,
          initialSettings: const OsmiumSettings(),
        );
        final signals = SessionSignals(fakeCtrl);
        addTearDown(signals.dispose);

        OsmiumSettings latest = const OsmiumSettings();
        await tester.pumpWidget(
          _wrapWithProviders(
            StatefulBuilder(
              builder: (context, setState) => Stack(
                children: [
                  ControlPanelSheet(
                    controller: fakeCtrl,
                    signals: signals,
                    settings: latest,
                    visible: true,
                    onSettingsChanged: (next) => setState(() => latest = next),
                    onOpenKeyboard: (_) {},
                    onClose: () {},
                    onDisconnect: () {},
                  ),
                ],
              ),
            ),
            bridge: bridge,
            signaling: signaling,
            engine: engine,
            size: viewport,
          ),
        );
        await tester.pump(const Duration(milliseconds: 250));

        final policyFinder = find.byKey(
          const ValueKey<String>('controlPanelBackgroundPolicy'),
        );
        await tester.ensureVisible(policyFinder);
        expect(policyFinder, findsOneWidget);
        expect(find.text('退回桌面断连策略'), findsOneWidget);
        expect(find.text('15秒后断开'), findsOneWidget);
        expect(find.text('立即断开'), findsOneWidget);
        expect(find.text('后台保持'), findsOneWidget);

        await tester.tap(find.text('立即断开'));
        await tester.pump(const Duration(milliseconds: 100));
        expect(
          latest.backgroundSessionPolicy,
          BackgroundSessionPolicy.immediate,
        );
      },
    );

    testWidgets(
      'MeTab displays 退回桌面断连策略 preference',
      (tester) async {
        PlatformInfo.applyNativeProfile({
          'os': 'Android',
          'idiom': 'tablet',
          'platform': 'android',
        });
        const viewport = Size(1194, 834);
        tester.view.physicalSize = viewport;
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        final engine = _RecordingEngine();
        final signaling = _RecordingSignaling();
        final bridge = _FakePlatformBridge();
        addTearDown(bridge.disposeBridge);

        await tester.pumpWidget(
          _wrapWithProviders(
            const MeTab(bottomInset: 0),
            bridge: bridge,
            signaling: signaling,
            engine: engine,
            size: viewport,
          ),
        );
        await tester.pump(const Duration(milliseconds: 150));

        // On tablet MeTab uses category rail -> tap "网络与虚拟屏"
        final netTab = find.textContaining('网络');
        if (netTab.evaluate().isNotEmpty) {
          await tester.tap(netTab.first);
          await tester.pump(const Duration(milliseconds: 150));
        }

        expect(
          find.byKey(const ValueKey<String>('settingsBackgroundPolicyPref')),
          findsOneWidget,
        );
        expect(find.text('退回桌面断连策略'), findsOneWidget);
      },
    );
  });
}
