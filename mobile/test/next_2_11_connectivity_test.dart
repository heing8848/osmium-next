import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:osmium_mobile/core/constants/osmium_constants.dart';
import 'package:osmium_mobile/core/models/account_models.dart';
import 'package:osmium_mobile/services/account/account_service.dart';
import 'package:osmium_mobile/services/signaling/signaling_client.dart';

void main() {
  group('next-2.11 Zero-Server Same-Account DirectPeer Discovery & Auth', () {
    test(
      'Mutual HMAC direct_probe discovers same-account peer bidirectionally and rejects mismatched account',
      () async {
        final hostSig = SignalingClient();
        final clientSig = SignalingClient();
        final strangerSig = SignalingClient();

        addTearDown(() async {
          await hostSig.stopDirectPeerListener();
          await clientSig.stopDirectPeerListener();
          await strangerSig.stopDirectPeerListener();
          hostSig.dispose();
          clientSig.dispose();
          strangerSig.dispose();
        });

        hostSig.updateDeviceIdentity(
          deviceId: '200866630',
          deviceSecret: 'host_secret_0123456789abcdef',
        );
        hostSig.updateDeviceName('ALFRED-MECHREVO');
        hostSig.updateAllowRemote(true);
        hostSig.directSameAccountProvider = () => (
          userId: 'user-alfred-01',
          email: 'alfred@example.com',
        );

        clientSig.updateDeviceIdentity(
          deviceId: '707522302',
          deviceSecret: 'client_secret_0123456789abcdef',
        );
        clientSig.updateDeviceName('Android Phone');
        clientSig.updateAllowRemote(false);
        clientSig.directSameAccountProvider = () => (
          userId: 'user-alfred-01',
          email: 'ALFRED@example.com',
        );

        strangerSig.updateDeviceIdentity(
          deviceId: '999888777',
          deviceSecret: 'stranger_secret_0123456789abcd',
        );
        strangerSig.updateDeviceName('Stranger Phone');
        strangerSig.directSameAccountProvider = () => (
          userId: 'user-alfred-01',
          email: 'wrong-email@example.com',
        );

        await hostSig.startDirectPeerListener(port: 0);
        final hostPort = hostSig.activeDirectPeerPort;
        expect(hostPort, greaterThan(0));

        final hostDiscovered = Completer<DirectDiscoveredPeer>();
        final hostSub = hostSig.directSameAccountPeerDiscoveredStream.listen((
          p,
        ) {
          if (!hostDiscovered.isCompleted) hostDiscovered.complete(p);
        });
        addTearDown(hostSub.cancel);

        // 1. Same-account client probes host -> BOTH sides verify & discover each other!
        final found = await clientSig.discoverDirectSameAccountPeers(
          extraIps: const ['127.0.0.1'],
          portOverride: hostPort,
        );
        expect(found.length, 1);
        expect(found.first.deviceId, '200866630');
        expect(found.first.deviceName, 'ALFRED-MECHREVO');
        expect(found.first.sameAccountVerified, isTrue);
        expect(found.first.allowRemote, isTrue);

        final seenByHost = await hostDiscovered.future.timeout(
          const Duration(seconds: 3),
        );
        expect(seenByHost.deviceId, '707522302');
        expect(seenByHost.deviceName, 'Android Phone');
        expect(seenByHost.sameAccountVerified, isTrue);
        expect(seenByHost.allowRemote, isFalse);

        // 2. Stranger with wrong email MUST NOT pass mutual same-account verification
        final strangerFound = await strangerSig.discoverDirectSameAccountPeers(
          extraIps: const ['127.0.0.1'],
          portOverride: hostPort,
        );
        expect(strangerFound, isEmpty);
      },
    );

    test('AccountDeviceDto toJson/fromJson and copyWith preserve offline cache fields', () {
      const dev = AccountDeviceDto(
        deviceId: '200866630',
        deviceName: 'ALFRED-MECHREVO',
        rawDeviceName: 'ALFRED-MECHREVO',
        osVersion: 'Windows 11',
        lastIp: '100.108.91.97',
        isOnline: true,
        allowRemote: true,
        allowRemotePower: true,
        allowQuickLaunch: true,
        wolMacs: ['AA:BB:CC:DD:EE:FF'],
        wolReady: true,
        lastActiveAt: 1796584000,
      );

      final rt = AccountDeviceDto.fromJson(dev.toJson());
      expect(rt.deviceId, '200866630');
      expect(rt.deviceName, 'ALFRED-MECHREVO');
      expect(rt.osVersion, 'Windows 11');
      expect(rt.lastIp, '100.108.91.97');
      expect(rt.isOnline, isTrue);
      expect(rt.allowRemote, isTrue);
      expect(rt.allowQuickLaunch, isTrue);
      expect(rt.wolMacs, ['AA:BB:CC:DD:EE:FF']);
      expect(rt.lastActiveAt, 1796584000);

      final offline = rt.copyWith(isOnline: false);
      expect(offline.isOnline, isFalse);
      expect(offline.deviceId, '200866630');
    });

    test('AccountService derives official API URL for legacy osmium.fufu.skin', () {
      expect(
        AccountService.deriveApiBaseUrl('wss://osmium.fufu.skin'),
        OsmiumConstants.defaultApiBaseUrl,
      );
      expect(
        AccountService.deriveApiBaseUrl('wss://api.osmiumremote.org'),
        OsmiumConstants.defaultApiBaseUrl,
      );
    });

    test('Direct probe HMAC proofs are deterministic and domain-separated from ack proofs', () {
      final p1 = SignalingClient.computeDirectProbeProof(
        'u1',
        'Test@Example.com',
        '707522302',
        'nonce123',
      );
      final p2 = SignalingClient.computeDirectProbeProof(
        'u1',
        'test@example.com',
        '707522302',
        'nonce123',
      );
      final ack = SignalingClient.computeDirectProbeAckProof(
        'u1',
        'test@example.com',
        '707522302',
        'nonce123',
      );
      expect(p1, isNotEmpty);
      expect(p1, equals(p2));
      expect(p1, isNot(equals(ack)));
    });
  });
}
