import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:osmium_mobile/services/engine/platform_bridge.dart';

void main() {
  group('next-2.26 iOS Share Extension & App Group Hardening', () {
    final repoRoot = Directory.current.parent.path;

    String readRepoFile(String relativePath) {
      final f = File('$repoRoot/$relativePath');
      expect(f.existsSync(), isTrue, reason: 'Missing expected file: $relativePath');
      return f.readAsStringSync();
    }

    test('PlatformBridge iOS Share Extension methods degrade safely off-iOS', () async {
      final bridge = PlatformBridge();
      expect(await bridge.getPendingShareTargetDeviceId(), isNull);
      expect(
        await bridge.syncShareExtensionDevices(const [
          {
            'deviceId': '200866630',
            'deviceName': 'ALFRED-MECHREVO',
            'osVersion': 'Windows 11',
            'isOnline': true,
          },
        ]),
        isFalse,
      );
    });

    test('Both Runner & OsmiumShareExtension entitlements match App Group', () {
      final runnerEnt = readRepoFile('mobile/ios/Runner/Runner.entitlements');
      final extEnt = readRepoFile(
        'mobile/ios/OsmiumShareExtension/OsmiumShareExtension.entitlements',
      );
      expect(runnerEnt, contains('com.apple.security.application-groups'));
      expect(runnerEnt, contains('group.com.osmium.osmiumMobile'));
      expect(extEnt, contains('com.apple.security.application-groups'));
      expect(extEnt, contains('group.com.osmium.osmiumMobile'));
    });

    test('Share Extension Info.plist declares TRUEPREDICATE, osmium scheme & iPhoneOS metadata', () {
      final plist = readRepoFile('mobile/ios/OsmiumShareExtension/Info.plist');
      expect(plist, contains('<string>TRUEPREDICATE</string>'));
      expect(plist, contains('<string>OsmiumShareViewController</string>'));
      expect(plist, contains('<key>LSApplicationQueriesSchemes</key>'));
      expect(plist, contains('<string>osmium</string>'));
      expect(plist, contains('<key>CFBundleSupportedPlatforms</key>'));
      expect(plist, contains('<string>iPhoneOS</string>'));
      expect(plist, contains('<key>LSRequiresIPhoneOS</key>'));
    });

    test('ShareViewController uses Jetsam-safe ImageIO thumbnails, streaming copy, two-phase commit & dynamic App Group', () {
      final swift = readRepoFile(
        'mobile/ios/OsmiumShareExtension/ShareViewController.swift',
      );
      // Dynamic App Group resolution (works across TrollStore, AltStore, SideStore, Sideloadly, Xcode)
      expect(swift, contains('parseEmbeddedProvisioningAppGroups'));
      expect(swift, contains('resolveAppGroupContainerUrl'));
      // Jetsam OOM protection: ImageIO downsampling, zero full-res UIImage(contentsOfFile:)
      expect(swift, contains('CGImageSourceCreateThumbnailAtIndex'));
      expect(swift, isNot(contains('UIImage(contentsOfFile:')));
      // Streaming copy fallback instead of Data(contentsOf:) for large videos
      expect(swift, contains('streamCopyFile'));
      // Bounded concurrency semaphore
      expect(swift, contains('DispatchSemaphore(value: 2)'));
      // Two-phase atomic staging -> ready commit
      expect(swift, contains('".staging"'));
      expect(swift, contains('"ready"'));
      expect(swift, contains('commitAppGroupBatch'));
      // Universal content extraction including Safari URLs and Files fileURL
      expect(swift, contains('UTType.fileURL.identifier'));
      expect(swift, contains('UTType.url.identifier'));
      // iOS 18 multi-path host opener with manual-switch fallback (never silent flash-close)
      expect(swift, contains('openURL:options:completionHandler:'));
      expect(swift, contains('showManualSwitchPrompt'));
    });

    test('AppDelegate resolves App Group dynamically and only consumes committed ready batches', () {
      final appDelegate = readRepoFile('mobile/ios/Runner/AppDelegate.swift');
      expect(appDelegate, contains('parseEmbeddedProvisioningAppGroups'));
      expect(appDelegate, contains('resolveAppGroupContainerUrl'));
      expect(appDelegate, contains('checkAppGroupAndPasteboardInbox'));
      expect(appDelegate, contains('appendingPathComponent("ready"'));
      expect(appDelegate, contains('case "getPendingShareTargetDeviceId":'));
      expect(appDelegate, contains('case "syncShareExtensionDevices":'));
      expect(appDelegate, isNot(contains('Self.appGroupId')));
    });

    test('Apple CI links ImageIO/CoreGraphics, bottom-up signs Frameworks, embeds & verifies entitlements', () {
      final ci = readRepoFile('.github/workflows/build-apple.yml');
      expect(ci, contains('-framework ImageIO'));
      expect(ci, contains('-framework CoreGraphics'));
      expect(ci, contains('OsmiumShareExtension.entitlements'));
      expect(ci, contains('mobile/ios/Runner/Runner.entitlements'));
      expect(ci, contains('codesign --verify --strict'));
      expect(ci, contains('group.com.osmium.osmiumMobile'));
    });

    test('Windows pre-login boot service & host wake-lock hardening invariants', () {
      final helper = readRepoFile('src/Osmium.Core/Services/ServiceAutoStartHelper.cs');
      final program = readRepoFile('src/Osmium.App/Program.cs');
      final hostSession = readRepoFile('src/Osmium.Core/Network/P2PCoordinator.HostSession.cs');
      final directPeer = readRepoFile('src/Osmium.Core/Network/SignalingClient.DirectPeer.cs');
      final settingsHandlers = readRepoFile('src/Osmium.App/Views/SettingsPage.HandlersAndDevices.cs');
      final setupIss = readRepoFile('Osmium.Installer/setup.iss');

      expect(helper, contains('ServiceHostAliveEventName'));
      expect(helper, contains('WaitForServiceHostExit'));
      expect(helper, contains('peer_direct_endpoints.json'));
      expect(program, contains('WaitForServiceHostExit'));
      expect(program, contains('ServiceHostAliveEventName'));
      expect(hostSession, contains('PowerCreateRequest'));
      expect(hostSession, contains('PowerSetRequest'));
      expect(hostSession, contains('AcquireHostSessionWakeLock'));
      expect(hostSession, contains('ReleaseHostSessionWakeLock'));
      expect(directPeer, contains('SyncProfileFileToService'));
      expect(settingsHandlers, contains('RowServiceAutoStart.Visibility = Visibility.Visible;'));
      expect(setupIss, isNot(contains('Name: "autostart";      Description: "开机自启动";             GroupDescription: "其他:"; Flags: unchecked')));
    });
  });
}
