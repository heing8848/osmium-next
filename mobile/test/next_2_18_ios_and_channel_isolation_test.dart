import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_miuix/miuix.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:osmium_mobile/core/layout/device_form_factor.dart';
import 'package:osmium_mobile/core/models/host_status.dart';
import 'package:osmium_mobile/core/models/osmium_settings.dart';
import 'package:osmium_mobile/core/theme/osmium_theme.dart';
import 'package:osmium_mobile/core/utils/platform_info.dart';
import 'package:osmium_mobile/services/engine/osmium_engine.dart';
import 'package:osmium_mobile/services/engine/platform_bridge.dart';
import 'package:osmium_mobile/services/session/aux_channel.dart';
import 'package:osmium_mobile/services/session/remote_session_controller.dart';
import 'package:osmium_mobile/services/signaling/signaling_client.dart';
import 'package:osmium_mobile/ui/me/me_tab.dart';
import 'package:osmium_mobile/ui/session/widgets/file_transfer_sheet.dart';
import 'package:osmium_mobile/ui/session/widgets/session_signals.dart';
import 'package:osmium_mobile/ui/session/widgets/tablet_session_dock.dart';
import 'package:osmium_mobile/ui/session/widgets/virtual_keyboard_overlay.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _TestSessionController extends RemoteSessionController {
  _TestSessionController({this.testDownloadDir = ''})
    : super(
        engine: OsmiumEngine(),
        platformBridge: PlatformBridge(),
        signaling: SignalingClient(),
        initialSettings: const OsmiumSettings(),
      );

  final String testDownloadDir;

  @override
  SessionPhase get phase => SessionPhase.streaming;

  @override
  bool get hasReceivedFirstFrame => true;

  @override
  String get downloadDirectoryPath => testDownloadDir;

  @override
  HostSessionStatusDto get hostStatus => const HostSessionStatusDto(
    streamWidth: 1920,
    streamHeight: 1080,
  );
}

Widget _wrapApp(
  Widget child, {
  required Size size,
  TargetPlatform platform = TargetPlatform.iOS,
}) {
  return ProviderScope(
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
          child: Material(type: MaterialType.transparency, child: child),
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

  group('PlatformInfo native profile & device-accurate copy', () {
    test('iPad profile identifies iPadOS, iPad noun, iPad keyboard & Apple Files path', () {
      PlatformInfo.applyNativeProfile({
        'os': 'iPadOS',
        'idiom': 'tablet',
        'platform': 'ipados',
        'model': 'iPad',
        'deviceName': 'Alfred 的 iPad',
        'documentsDir': '/var/mobile/Containers/Data/Application/UUID-123/Documents',
        'defaultDownloadDir':
            '/var/mobile/Containers/Data/Application/UUID-123/Documents/OsmiumReceived',
      });

      expect(PlatformInfo.isIOS, isTrue);
      expect(PlatformInfo.isIPad, isTrue);
      expect(PlatformInfo.isIPhone, isFalse);
      expect(PlatformInfo.isAndroid, isFalse);
      expect(PlatformInfo.osDisplayName, 'iPadOS');
      expect(PlatformInfo.wirePlatform, 'ipados');
      expect(PlatformInfo.defaultDeviceName, 'Alfred 的 iPad');
      expect(PlatformInfo.deviceShortNoun, 'iPad');
      expect(PlatformInfo.systemKeyboardShortLabel, 'iPad 键盘');
      expect(PreferredKeyboardType.systemIme.shortLabel, 'iPad 键盘');
      expect(
        PlatformInfo.formatDisplayPath(
          '/var/mobile/Containers/Data/Application/UUID-123/Documents/OsmiumReceived/report.pdf',
        ),
        '「文件」App → 我的 iPad → Osmium Next → OsmiumReceived/report.pdf',
      );
      expect(PlatformInfo.isMediaFilePath('/tmp/photo.HEIC'), isTrue);
      expect(PlatformInfo.isMediaFilePath('/tmp/movie.mov'), isTrue);
      expect(PlatformInfo.isMediaFilePath('/tmp/archive.zip'), isFalse);
    });

    test('iPhone profile identifies iOS, iPhone noun, iPhone keyboard & Files path', () {
      PlatformInfo.applyNativeProfile({
        'os': 'iOS',
        'idiom': 'phone',
        'platform': 'ios',
        'model': 'iPhone',
        'deviceName': 'Alfred 的 iPhone',
        'documentsDir': '/var/mobile/Containers/Data/Application/UUID-999/Documents',
        'defaultDownloadDir':
            '/var/mobile/Containers/Data/Application/UUID-999/Documents/OsmiumReceived',
      });

      expect(PlatformInfo.isIOS, isTrue);
      expect(PlatformInfo.isIPhone, isTrue);
      expect(PlatformInfo.isIPad, isFalse);
      expect(PlatformInfo.osDisplayName, 'iOS');
      expect(PlatformInfo.deviceShortNoun, 'iPhone');
      expect(PlatformInfo.systemKeyboardShortLabel, 'iPhone 键盘');
      expect(
        PlatformInfo.friendlyReceiveDirLabel(''),
        '「文件」App → 我的 iPhone → Osmium Next → OsmiumReceived',
      );
    });

    test('macOS is classified as Mac desktop, NEVER mislabeled as iPad', () {
      PlatformInfo.applyNativeProfile({
        'os': 'macOS',
        'idiom': 'desktop',
        'platform': 'macos',
        'model': 'Mac',
        'deviceName': 'MacBook Pro',
        'homeDir': '/Users/alfred',
        'defaultDownloadDir': '/Users/alfred/Downloads/Osmium',
      });

      final layout = DeviceLayoutResolver.resolve(
        size: const Size(1440, 900),
        displayFeatures: const [],
        isApplePlatform: false,
        isMacDesktop: true,
      );
      expect(layout.isMacDesktop, isTrue);
      expect(layout.isAppleTablet, isFalse);
      expect(layout.deviceNoun, 'Mac');
      expect(layout.badgeLabel, 'Mac 桌面模式');
      expect(
        PlatformInfo.formatDisplayPath('/Users/alfred/Downloads/Osmium/a.dmg'),
        '~/Downloads/Osmium/a.dmg',
      );
    });

    test('AuxTransferChannel uses pre-resolved native dir instead of invisible tmp/', () {
      final tmp = Directory.systemTemp.createTempSync('osmium_ios_dl_test_');
      addTearDown(() {
        if (tmp.existsSync()) tmp.deleteSync(recursive: true);
      });
      final expectedDir = '${tmp.path}${Platform.pathSeparator}OsmiumReceived';
      PlatformInfo.applyNativeProfile({
        'os': 'iPadOS',
        'idiom': 'tablet',
        'platform': 'ipados',
        'defaultDownloadDir': expectedDir,
      });

      final ch = AuxTransferChannel(sendRaw: (_) => true);
      addTearDown(ch.dispose);
      expect(ch.downloadDirectoryPath, expectedDir);
      expect(ch.downloadDirectoryPath.contains('OsmiumDownloads'), isFalse);
    });
  });

  group('iPadOS / macOS / Android Tablet UI adaptation & zero Android leaks', () {
    testWidgets('MeTab on iPadOS hides Android-only controls and uses iPad copy', (
      tester,
    ) async {
      PlatformInfo.applyNativeProfile({
        'os': 'iPadOS',
        'idiom': 'tablet',
        'platform': 'ipados',
        'model': 'iPad',
        'deviceName': 'iPad Pro',
      });

      const viewport = Size(1194, 834);
      tester.view.physicalSize = viewport;
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      await tester.pumpWidget(
        _wrapApp(
          const MeTab(bottomInset: 0),
          size: viewport,
          platform: TargetPlatform.iOS,
        ),
      );
      await tester.pump(const Duration(milliseconds: 120));

      // Default category (操控与键盘) uses iPad copy, NOT "手机"
      expect(find.text('默认弹出键盘（iPad 键盘 / 电脑键盘）'), findsOneWidget);
      expect(find.text('默认弹出键盘（手机 / 电脑）'), findsNothing);
      expect(find.text('iPad 与外接键盘'), findsOneWidget);
      expect(find.text('通知与外观'), findsOneWidget);
      expect(find.text('通知、被控与外观'), findsNothing);

      // Tap "通知与外观" category -> verify zero Android-only controls leak onto iPadOS
      await tester.tap(find.text('通知与外观'));
      await tester.pump(const Duration(milliseconds: 120));
      expect(find.textContaining('Android 被控'), findsNothing);
      expect(find.textContaining('MediaProjection'), findsNothing);
      expect(find.textContaining('无障碍服务'), findsNothing);
      expect(find.textContaining('Android 13+'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('TabletSessionDock shows accurate iPad / Mac / Android Tablet labels (never 手机)', (
      tester,
    ) async {
      const viewport = Size(1194, 834);
      tester.view.physicalSize = viewport;
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      final ctrl = _TestSessionController();
      final signals = SessionSignals(ctrl);
      addTearDown(signals.dispose);

      // 1. iPadOS
      PlatformInfo.applyNativeProfile({
        'os': 'iPadOS',
        'idiom': 'tablet',
        'platform': 'ipados',
      });
      final ipadLayout = DeviceLayoutResolver.resolve(
        size: viewport,
        displayFeatures: const [],
        isApplePlatform: true,
      );
      await tester.pumpWidget(
        _wrapApp(
          Stack(
            children: [
              TabletSessionDock(
                layout: ipadLayout,
                controller: ctrl,
                signals: signals,
                settings: const OsmiumSettings(),
                keyboardMode: KeyboardOverlayMode.none,
                splitDockExpanded: false,
                onToggleControlMode: () {},
                onToggleKeyboard: () {},
                onSwitchPreferredKeyboard: () {},
                onToggleSplitDock: () {},
                onOpenFiles: () {},
                onToggleMic: () {},
                onTogglePrivacyScreen: () {},
                onOpenControlPanel: () {},
              ),
            ],
          ),
          size: viewport,
          platform: TargetPlatform.iOS,
        ),
      );
      await tester.pump();
      // iPad defaults to ergonomic dual-thumb side wings; unfold left-thumb card to inspect badge & kb label
      await tester.tap(
        find.byKey(const ValueKey<String>('tabletLeftShortcutToggleBtn')),
      );
      await tester.pump(const Duration(milliseconds: 120));
      expect(find.text('默认:iPad'), findsOneWidget);
      expect(find.text('iPad · --'), findsOneWidget);
      expect(find.text('默认:手机'), findsNothing);

      // 2. macOS
      PlatformInfo.applyNativeProfile({
        'os': 'macOS',
        'idiom': 'desktop',
        'platform': 'macos',
      });
      final macLayout = DeviceLayoutResolver.resolve(
        size: viewport,
        displayFeatures: const [],
        isApplePlatform: false,
        isMacDesktop: true,
      );
      await tester.pumpWidget(
        _wrapApp(
          Stack(
            children: [
              TabletSessionDock(
                layout: macLayout,
                controller: ctrl,
                signals: signals,
                settings: const OsmiumSettings(),
                keyboardMode: KeyboardOverlayMode.none,
                splitDockExpanded: false,
                onToggleControlMode: () {},
                onToggleKeyboard: () {},
                onSwitchPreferredKeyboard: () {},
                onToggleSplitDock: () {},
                onOpenFiles: () {},
                onToggleMic: () {},
                onTogglePrivacyScreen: () {},
                onOpenControlPanel: () {},
              ),
            ],
          ),
          size: viewport,
          platform: TargetPlatform.macOS,
        ),
      );
      await tester.pump();
      expect(find.text('默认:Mac'), findsOneWidget);
      expect(find.text('Mac · --'), findsOneWidget);
      expect(find.text('iPad · --'), findsNothing);
    });

    testWidgets('FileTransferSheet on iPadOS displays Files app path + Preview/Share/SaveToPhotos actions', (
      tester,
    ) async {
      PlatformInfo.applyNativeProfile({
        'os': 'iPadOS',
        'idiom': 'tablet',
        'platform': 'ipados',
        'documentsDir': '/var/mobile/Containers/Data/Application/UUID-1/Documents',
        'defaultDownloadDir':
            '/var/mobile/Containers/Data/Application/UUID-1/Documents/OsmiumReceived',
      });

      const viewport = Size(1194, 834);
      tester.view.physicalSize = viewport;
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      final ctrl = _TestSessionController(
        testDownloadDir:
            '/var/mobile/Containers/Data/Application/UUID-1/Documents/OsmiumReceived',
      );
      final signals = SessionSignals(ctrl);
      signals.directTransfers.value = const [
        DirectTransferSnapshot(
          groupId: 'g1',
          displayName: 'vacation.png',
          isOutgoing: false,
          isFolder: false,
          totalFiles: 1,
          completedFiles: 1,
          totalBytes: 102400,
          transferredBytes: 102400,
          speedBytesPerSec: 0,
          activeThreads: 0,
          status: DirectTransferStatus.completed,
          savedPath:
              '/var/mobile/Containers/Data/Application/UUID-1/Documents/OsmiumReceived/vacation.png',
        ),
      ];
      addTearDown(signals.dispose);

      await tester.pumpWidget(
        _wrapApp(
          Stack(
            children: [
              FileTransferSheet(
                controller: ctrl,
                signals: signals,
                visible: true,
                railInset: 0,
                onClose: () {},
              ),
            ],
          ),
          size: viewport,
          platform: TargetPlatform.iOS,
        ),
      );
      await tester.pump(const Duration(milliseconds: 250));

      expect(
        find.textContaining('「文件」App → 我的 iPad → Osmium Next → OsmiumReceived'),
        findsAtLeastNWidgets(1),
      );
      expect(find.text('在「文件」中查看'), findsOneWidget);
      expect(find.text('预览'), findsOneWidget);
      expect(find.text('分享'), findsOneWidget);
      expect(find.text('存相册'), findsOneWidget);
      // Never leaks raw UUID container path or "手机"
      expect(find.textContaining('/var/mobile/Containers/'), findsNothing);
      expect(find.textContaining('手机'), findsNothing);
      expect(tester.takeException(), isNull);
    });
  });

  group('File-transfer-only signaling & channel isolation', () {
    test('SignalingClient localAuxOnlyTransportCaps omits audio-sep-v2', () {
      expect(SignalingClient.localTransportCaps, contains('audio-sep-v2'));
      expect(
        SignalingClient.localAuxOnlyTransportCaps,
        isNot(contains('audio-sep-v2')),
      );
      expect(SignalingClient.localAuxOnlyTransportCaps, contains('kcp-v1'));
    });
  });
}
