import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_miuix/miuix.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:osmium_mobile/core/models/account_models.dart';
import 'package:osmium_mobile/core/models/file_browser_sorter.dart';
import 'package:osmium_mobile/core/models/mirrored_notification.dart';
import 'package:osmium_mobile/core/models/osmium_settings.dart';
import 'package:osmium_mobile/core/theme/osmium_theme.dart';
import 'package:osmium_mobile/services/account/account_service.dart';
import 'package:osmium_mobile/services/engine/osmium_engine.dart';
import 'package:osmium_mobile/services/engine/platform_bridge.dart';
import 'package:osmium_mobile/services/session/aux_channel.dart';
import 'package:osmium_mobile/services/session/remote_session_controller.dart';
import 'package:osmium_mobile/services/signaling/signaling_client.dart';
import 'package:osmium_mobile/services/storage/secure_storage_service.dart';
import 'package:osmium_mobile/services/storage/settings_repository.dart';
import 'package:osmium_mobile/state/app_controller.dart';
import 'package:osmium_mobile/ui/files/standalone_file_transfer_page.dart';
import 'package:osmium_mobile/ui/session/widgets/file_transfer_sheet.dart';
import 'package:osmium_mobile/ui/session/widgets/session_signals.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _TestPlatformBridge extends PlatformBridge {
  int showCalls = 0;
  int pickPhotosCalls = 0;
  List<String> photoPickResult = const [];

  @override
  Future<bool> showMirroredNotification({
    required String title,
    required String body,
    String appName = '',
    String fromDevice = '',
  }) async {
    showCalls++;
    return true;
  }

  @override
  Future<List<String>> pickPhotosMedia() async {
    pickPhotosCalls++;
    return photoPickResult;
  }
}

class _FakeFileSessionController extends RemoteSessionController {
  _FakeFileSessionController({
    required super.engine,
    required super.platformBridge,
    required super.signaling,
    required super.initialSettings,
    required this.mockEntries,
  });

  final List<RemoteFsEntry> mockEntries;
  final List<List<String>> sentBatches = [];

  void triggerChanged() => notifyListeners();

  @override
  SessionPhase get phase => SessionPhase.streaming;

  @override
  Future<RemoteFsListResult?> listRemoteDirectory(String path) async {
    return RemoteFsListResult(
      ok: true,
      hostName: 'ALFRED-PC',
      currentPath: path.isEmpty ? 'C:\\Users\\Demo' : path,
      parentPath: '',
      entries: mockEntries,
    );
  }

  @override
  Future<String?> sendDirectPaths(
    List<String> paths, {
    String? targetDirectory,
    int? threadCount,
  }) async {
    sentBatches.add(List<String>.from(paths));
    return 'grp_test_1';
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('next-2.25 FileBrowserSorter (Windows Explorer style)', () {
    final entries = <RemoteFsEntry>[
      const RemoteFsEntry(
        name: 'zebra.txt',
        fullPath: 'C:\\zebra.txt',
        isDirectory: false,
        isDrive: false,
        specialKind: '',
        sizeBytes: 300,
        modifiedUtcMs: 1000,
        typeLabel: 'TXT 文件',
      ),
      const RemoteFsEntry(
        name: 'file10.txt',
        fullPath: 'C:\\file10.txt',
        isDirectory: false,
        isDrive: false,
        specialKind: '',
        sizeBytes: 100,
        modifiedUtcMs: 3000,
        typeLabel: 'TXT 文件',
      ),
      const RemoteFsEntry(
        name: 'file2.png',
        fullPath: 'C:\\file2.png',
        isDirectory: false,
        isDrive: false,
        specialKind: '',
        sizeBytes: 500,
        modifiedUtcMs: 2000,
        typeLabel: 'PNG 文件',
      ),
      const RemoteFsEntry(
        name: 'Docs',
        fullPath: 'C:\\Docs',
        isDirectory: true,
        isDrive: false,
        specialKind: '',
        sizeBytes: 0,
        modifiedUtcMs: 500,
        typeLabel: '文件夹',
      ),
      const RemoteFsEntry(
        name: 'Alpha',
        fullPath: 'C:\\Alpha',
        isDirectory: true,
        isDrive: false,
        specialKind: '',
        sizeBytes: 0,
        modifiedUtcMs: 900,
        typeLabel: '文件夹',
      ),
      const RemoteFsEntry(
        name: 'C:\\',
        fullPath: 'C:\\',
        isDirectory: true,
        isDrive: true,
        specialKind: 'drive',
        sizeBytes: 0,
        modifiedUtcMs: 0,
        typeLabel: '本地磁盘',
      ),
    ];

    test('drives -> folders -> files with natural Name ASC/DESC toggle', () {
      const sAsc = FileSortState(column: FileSortColumn.name, ascending: true);
      final asc = FileBrowserSorter.sortRemoteEntries(entries, sAsc);
      expect(asc.map((e) => e.name).toList(), [
        'C:\\',
        'Alpha',
        'Docs',
        'file2.png',
        'file10.txt',
        'zebra.txt',
      ]);

      final sDesc = sAsc.toggle(FileSortColumn.name);
      expect(sDesc.ascending, false);
      expect(sDesc.indicatorFor(FileSortColumn.name), ' ▼');
      final desc = FileBrowserSorter.sortRemoteEntries(entries, sDesc);
      expect(desc.map((e) => e.name).toList(), [
        'C:\\',
        'Docs',
        'Alpha',
        'zebra.txt',
        'file10.txt',
        'file2.png',
      ]);
    });

    test('Modified, Type, and Size columns sort ASC on 1st click and DESC on 2nd click', () {
      var st = const FileSortState();

      st = st.toggle(FileSortColumn.modified);
      expect(st.column, FileSortColumn.modified);
      expect(st.ascending, true);
      expect(
        FileBrowserSorter.sortRemoteEntries(entries, st)
            .where((e) => !e.isDirectory)
            .map((e) => e.name)
            .toList(),
        ['zebra.txt', 'file2.png', 'file10.txt'],
      );

      st = st.toggle(FileSortColumn.modified);
      expect(st.ascending, false);
      expect(
        FileBrowserSorter.sortRemoteEntries(entries, st)
            .where((e) => !e.isDirectory)
            .map((e) => e.name)
            .toList(),
        ['file10.txt', 'file2.png', 'zebra.txt'],
      );

      st = st.toggle(FileSortColumn.size);
      expect(st.ascending, true);
      expect(
        FileBrowserSorter.sortRemoteEntries(entries, st)
            .where((e) => !e.isDirectory)
            .map((e) => e.name)
            .toList(),
        ['file10.txt', 'zebra.txt', 'file2.png'],
      );

      st = st.toggle(FileSortColumn.size);
      expect(st.ascending, false);
      expect(
        FileBrowserSorter.sortRemoteEntries(entries, st)
            .where((e) => !e.isDirectory)
            .map((e) => e.name)
            .toList(),
        ['file2.png', 'zebra.txt', 'file10.txt'],
      );

      st = st.toggle(FileSortColumn.type);
      expect(st.ascending, true);
      expect(
        FileBrowserSorter.sortRemoteEntries(entries, st)
            .where((e) => !e.isDirectory)
            .map((e) => e.name)
            .toList(),
        ['file2.png', 'file10.txt', 'zebra.txt'],
      );
    });
  });

  group('next-2.25 Notification Anti-Echo, Logos & Cross-Mobile Sync', () {
    test('MirroredNotificationItem preserves eventId, originDeviceId, and appIconDataUri', () {
      const item = MirroredNotificationItem(
        id: 'in_1',
        eventId: 'evt_abc',
        originDeviceId: '100000001',
        direction: 'incoming',
        sourceDeviceId: '100000001',
        sourceDeviceName: 'PC-A',
        appName: 'Hermes',
        appIconDataUri: 'data:image/png;base64,iVBORw0KGgo=',
        title: 'Task Done',
        body: 'Completed cleanly',
        timestampMs: 1797000000000,
      );
      final roundTrip = MirroredNotificationItem.fromJson(item.toJson());
      expect(roundTrip.eventId, 'evt_abc');
      expect(roundTrip.originDeviceId, '100000001');
      expect(roundTrip.appIconDataUri, 'data:image/png;base64,iVBORw0KGgo=');
      expect(roundTrip.appName, 'Hermes');
    });

    test('Cross-sender echo suppression blocks PC-A -> PC-B -> Device-C double delivery', () async {
      SharedPreferences.setMockInitialValues({});
      final bridge = _TestPlatformBridge();
      final sig = SignalingClient();
      final ctrl = AppController(
        settingsRepo: SettingsRepository(),
        accountService: AccountService(SecureStorageService()),
        signaling: sig,
        engine: OsmiumEngine(),
        platformBridge: bridge,
      );
      try {
        final payloadA = <String, dynamic>{
          'eventId': 'evt_unique_42',
          'originId': '100000001',
          'hop': 1,
          'app': 'Hermes',
          'icon': 'data:image/png;base64,iVBORw0KGgo=',
          'title': 'Agent Finished',
          'body': 'All benchmarks completed',
          'srcName': 'PC-A',
          'kind': 'notification',
        };

        // 1st delivery from PC-A -> succeeds
        final r1 = await ctrl.processIncomingNotificationForTest(
          senderDeviceId: '100000001',
          fallbackSrcName: 'PC-A',
          payload: payloadA,
        );
        expect(r1.delivered, true);
        expect(r1.reason, 'DELIVERED');
        expect(bridge.showCalls, 1);
        expect(ctrl.notifications.length, 1);
        expect(ctrl.notifications.first.appIconDataUri, contains('base64'));

        // 2nd delivery echoed from PC-B with same eventId -> DEDUP_EVENT_OK, NO duplicate!
        final r2 = await ctrl.processIncomingNotificationForTest(
          senderDeviceId: '200000002',
          fallbackSrcName: 'PC-B',
          payload: payloadA,
        );
        expect(r2.delivered, true);
        expect(r2.reason, 'DEDUP_EVENT_OK');
        expect(bridge.showCalls, 1);
        expect(ctrl.notifications.length, 1);

        // 3rd delivery echoed from legacy PC-B without eventId -> DEDUP_CONTENT_OK, NO duplicate!
        final r3 = await ctrl.processIncomingNotificationForTest(
          senderDeviceId: '200000002',
          fallbackSrcName: 'PC-B',
          payload: {
            'app': 'Hermes',
            'title': 'Agent Finished',
            'body': 'All benchmarks completed',
            'srcName': 'PC-B',
            'kind': 'notification',
          },
        );
        expect(r3.delivered, true);
        expect(r3.reason, 'DEDUP_CONTENT_OK');
        expect(bridge.showCalls, 1);
        expect(ctrl.notifications.length, 1);

        // hop > 1 MUST be blocked
        final rHop = await ctrl.processIncomingNotificationForTest(
          senderDeviceId: '200000002',
          fallbackSrcName: 'PC-B',
          payload: {
            'eventId': 'evt_hop2',
            'originId': '100000001',
            'hop': 2,
            'app': 'Codex',
            'title': 'Hop 2',
            'body': 'Should drop',
            'kind': 'notification',
          },
        );
        expect(rHop.reason, 'RELAY_HOP_BLOCKED');

        // Self-mirror app name MUST be blocked
        final rSelfApp = await ctrl.processIncomingNotificationForTest(
          senderDeviceId: '200000002',
          fallbackSrcName: 'PC-B',
          payload: {
            'eventId': 'evt_osmium_self',
            'app': 'Osmium Next',
            'title': 'Mirrored echo',
            'body': 'Should drop',
            'kind': 'notification',
          },
        );
        expect(rSelfApp.reason, 'SELF_APP_ECHO_BLOCKED');
        expect(bridge.showCalls, 1);
      } finally {
        ctrl.dispose();
        sig.dispose();
      }
    });

    test('DirectPeer peer-IP gossip and direct_notify_sync catch-up work between mobile peers', () async {
      final peerA = SignalingClient();
      final peerB = SignalingClient();
      peerA.updateDeviceIdentity(deviceId: '200866630');
      peerA.updateDeviceName('Phone-A');
      peerB.updateDeviceIdentity(deviceId: '707522302');
      peerB.updateDeviceName('iPad-B');

      peerA.directSameAccountProvider = () => (
        userId: 'usr_gossip',
        email: 'gossip@example.com',
      );
      peerB.directSameAccountProvider = () => (
        userId: 'usr_gossip',
        email: 'gossip@example.com',
      );
      // Peer A knows about a 3rd peer C on Tailscale CGNAT
      peerA.recordDirectPeerEndpoint('627373027', '100.88.12.34');
      peerA.directNotifySyncHandler = (sinceMs) => jsonEncode([
        {
          'eventId': 'evt_catchup_1',
          'originId': '200866630',
          'hop': 1,
          'app': '微信',
          'title': '离线消息',
          'body': 'iPad 醒来后补同步成功',
          'srcName': 'Phone-A',
          'kind': 'notification',
          'ts': sinceMs + 1000,
        },
      ]);

      await peerA.startDirectPeerListener(port: 0);
      final portA = peerA.activeDirectPeerPort;
      expect(portA, greaterThan(0));

      try {
        // 1. Discover Peer A -> Peer B learns Peer C's Tailscale IP via knownPeers gossip!
        final found = await peerB.discoverDirectSameAccountPeers(
          extraIps: const ['127.0.0.1'],
          portOverride: portA,
        );
        expect(found.length, 1);
        expect(found.first.deviceId, '200866630');
        expect(peerB.hasCachedDirectPeerIps('627373027'), true);

        // 2. Pull missed notifications from Peer A over direct_notify_sync
        final pulled = await peerB.pullDirectMissedNotifications(
          sinceMs: 1797000000000,
          extraTargetIps: const ['127.0.0.1'],
          portOverride: portA,
        );
        expect(pulled.length, 1);
        expect(pulled.first.senderDeviceId, '200866630');
        expect(pulled.first.payload['eventId'], 'evt_catchup_1');
        expect(pulled.first.payload['app'], '微信');
      } finally {
        await peerA.stopDirectPeerListener();
        peerA.dispose();
        peerB.dispose();
      }
    });
  });

  group('next-2.25 File Transfer Photo Picker & Sort Header Widget Tests', () {
    testWidgets('StandaloneFileTransferPage renders 相册 button and interactive Name/Date/Type/Size sort headers', (tester) async {
      SharedPreferences.setMockInitialValues({});
      final tmpPhoto = File(
        '${Directory.systemTemp.path}${Platform.pathSeparator}osmium_test_photo.jpg',
      );
      tmpPhoto.writeAsBytesSync([1, 2, 3, 4]);
      addTearDown(() {
        if (tmpPhoto.existsSync()) tmpPhoto.deleteSync();
      });

      final bridge = _TestPlatformBridge()..photoPickResult = [tmpPhoto.path];
      final sig = SignalingClient();
      final engine = OsmiumEngine();
      final fakeCtrl = _FakeFileSessionController(
        engine: engine,
        platformBridge: bridge,
        signaling: sig,
        initialSettings: const OsmiumSettings(),
        mockEntries: const [
          RemoteFsEntry(
            name: 'zebra.txt',
            fullPath: 'C:\\zebra.txt',
            isDirectory: false,
            isDrive: false,
            specialKind: '',
            sizeBytes: 300,
            modifiedUtcMs: 1000,
            typeLabel: 'TXT 文件',
          ),
          RemoteFsEntry(
            name: 'alpha.png',
            fullPath: 'C:\\alpha.png',
            isDirectory: false,
            isDrive: false,
            specialKind: '',
            sizeBytes: 100,
            modifiedUtcMs: 2000,
            typeLabel: 'PNG 文件',
          ),
        ],
      );

      final appCtrl = AppController(
        settingsRepo: SettingsRepository(),
        accountService: AccountService(SecureStorageService()),
        signaling: sig,
        engine: engine,
        platformBridge: bridge,
      );

      tester.view.physicalSize = const Size(420, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            platformBridgeProvider.overrideWithValue(bridge),
            appControllerProvider.overrideWith((_) => appCtrl),
          ],
          child: MaterialApp(
            home: MiuixTheme(
              data: MiuixThemeData(
                colors: OsmiumTheme.darkColors(),
                textStyles: OsmiumTheme.textStyles(),
                brightness: Brightness.dark,
              ),
              child: StandaloneFileTransferPage(
                device: const AccountDeviceDto(
                  deviceId: '200866630',
                  deviceName: 'ALFRED-PC',
                  osVersion: 'Windows',
                  isOnline: true,
                  allowRemote: true,
                  lastActiveAt: 0,
                ),
                sessionControllerForTest: fakeCtrl,
              ),
            ),
          ),
        ),
      );
      fakeCtrl.triggerChanged();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      // Verify 相册 upload button is visible and triggers pickPhotosMedia + upload!
      final photoBtn = find.byKey(const ValueKey<String>('standalone_upload_photos_btn'));
      expect(photoBtn, findsOneWidget);
      await tester.tap(photoBtn);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(bridge.pickPhotosCalls, 1);
      expect(fakeCtrl.sentBatches.length, 1);
      expect(fakeCtrl.sentBatches.first, [tmpPhoto.path]);

      // Switch back to Remote PC tab & verify sort column headers toggle ▲ ↔ ▼
      await tester.tap(find.text('远程电脑'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.text('名称 ▲'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey<String>('remote_sort_name')));
      await tester.pump();
      expect(find.text('名称 ▼'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey<String>('remote_sort_size')));
      await tester.pump();
      expect(find.text('大小 ▲'), findsOneWidget);

      fakeCtrl.dispose();
      sig.dispose();
    });

    testWidgets('FileTransferSheet renders 相册 button and clickable sort bar', (tester) async {
      SharedPreferences.setMockInitialValues({});
      final bridge = _TestPlatformBridge();
      final sig = SignalingClient();
      final engine = OsmiumEngine();
      final fakeCtrl = _FakeFileSessionController(
        engine: engine,
        platformBridge: bridge,
        signaling: sig,
        initialSettings: const OsmiumSettings(),
        mockEntries: const [
          RemoteFsEntry(
            name: 'b.txt',
            fullPath: 'C:\\b.txt',
            isDirectory: false,
            isDrive: false,
            specialKind: '',
            sizeBytes: 200,
            modifiedUtcMs: 2000,
            typeLabel: 'TXT 文件',
          ),
          RemoteFsEntry(
            name: 'a.txt',
            fullPath: 'C:\\a.txt',
            isDirectory: false,
            isDrive: false,
            specialKind: '',
            sizeBytes: 100,
            modifiedUtcMs: 1000,
            typeLabel: 'TXT 文件',
          ),
        ],
      );
      final signals = SessionSignals(fakeCtrl);

      await tester.pumpWidget(
        ProviderScope(
          overrides: [platformBridgeProvider.overrideWithValue(bridge)],
          child: MaterialApp(
            home: Scaffold(
              body: FileTransferSheet(
                controller: fakeCtrl,
                signals: signals,
                visible: true,
                railInset: 0,
                onClose: () {},
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(
        find.byKey(const ValueKey<String>('sheet_upload_photos_btn')),
        findsOneWidget,
      );

      await tester.tap(find.text('电脑文件'));
      await tester.pumpAndSettle();
      expect(find.text('名称 ▲'), findsOneWidget);
      await tester.tap(
        find.byKey(const ValueKey<String>('sheet_remote_sort_name')),
      );
      await tester.pumpAndSettle();
      expect(find.text('名称 ▼'), findsOneWidget);

      signals.dispose();
      fakeCtrl.dispose();
      sig.dispose();
    });
  });
}
