import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:osmium_mobile/core/models/osmium_settings.dart';
import 'package:osmium_mobile/services/account/account_service.dart';
import 'package:osmium_mobile/services/engine/osmium_engine.dart';
import 'package:osmium_mobile/services/engine/platform_bridge.dart';
import 'package:osmium_mobile/services/signaling/signaling_client.dart';
import 'package:osmium_mobile/services/storage/secure_storage_service.dart';
import 'package:osmium_mobile/services/storage/settings_repository.dart';
import 'package:osmium_mobile/state/app_controller.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakePlatformBridge extends PlatformBridge {
  bool allowShowNotification = true;
  int showCalls = 0;

  @override
  Future<bool> showMirroredNotification({
    required String title,
    required String body,
    String appName = '',
    String fromDevice = '',
  }) async {
    showCalls++;
    return allowShowNotification;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('next-2.13 Bidirectional Notification Mirroring & DirectPeer', () {
    test('AccountService derives API base URL from custom self-hosted signaling URL', () {
      expect(
        AccountService.deriveApiBaseUrl(''),
        'https://api.osmiumremote.org',
      );
      expect(
        AccountService.deriveApiBaseUrl('wss://api.osmiumremote.org/ws'),
        'https://api.osmiumremote.org',
      );
      expect(
        AccountService.deriveApiBaseUrl('wss://remote.mychina.cn:8443/ws'),
        'https://remote.mychina.cn:8443',
      );
      expect(
        AccountService.deriveApiBaseUrl('ws://192.168.1.50:8787/ws'),
        'http://192.168.1.50:8787',
      );
    });

    test('OsmiumSettings schema v3 -> v4 auto-enables notification mirroring while respecting explicit v4 opt-out', () {
      final migrated = OsmiumSettings.fromJson({
        'settingsSchemaVersion': 3,
        'enableNotificationMirroring': false,
      });
      expect(migrated.settingsSchemaVersion, 4);
      expect(migrated.enableNotificationMirroring, true);

      final explicitOff = OsmiumSettings.fromJson({
        'settingsSchemaVersion': 4,
        'enableNotificationMirroring': false,
      });
      expect(explicitOff.enableNotificationMirroring, false);

      const freshDefault = OsmiumSettings();
      expect(freshDefault.enableNotificationMirroring, true);
      expect(freshDefault.settingsSchemaVersion, 4);
    });

    test('Base64Url encoding and resilient decoding handle path-mangled payloads cleanly', () {
      final rawJson = jsonEncode({
        'app': 'Codex',
        'title': '[Codex] 任务完成',
        'body': '您的验证码 648291 已生成',
        'srcName': 'ALFRED-MECHREVO',
        'kind': 'notification',
        'ts': 1796630228000,
      });

      final b64Url = AppController.encodeBase64Url(rawJson);
      expect(b64Url.contains('/'), false);
      expect(b64Url.contains('\\'), false);
      expect(b64Url.contains('+'), false);
      expect(b64Url.contains('='), false);

      final decodedUrl = AppController.tryDecodeNotificationPayloadJson(b64Url);
      expect(decodedUrl?['app'], 'Codex');
      expect(decodedUrl?['title'], '[Codex] 任务完成');

      // Simulate Windows path normalizer rewriting '/' -> '\' in standard Base64
      final mangled = base64Encode(utf8.encode(rawJson)).replaceAll('/', '\\');
      final decodedMangled = AppController.tryDecodeNotificationPayloadJson(mangled);
      expect(decodedMangled?['app'], 'Codex');
      expect(decodedMangled?['body'], contains('648291'));

      // Compact legacy sentinel stays <= 240 chars and round-trips cleanly
      final sentinel = AppController.buildLegacyValidateSentinelPath(
        appName: 'Codex',
        title: '排查 Gemini 模型完成',
        body: '超长正文内容' * 40,
        srcName: 'ALFRED-MECHREVO',
        kind: 'notification',
        timestampMs: 1796630228000,
      );
      expect(sentinel.length, lessThanOrEqualTo(240));
      expect(sentinel.contains('/'), false);
      expect(sentinel.contains('\\'), false);
      final decodedSentinel = AppController.tryDecodeNotificationPayloadJson(sentinel);
      expect(decodedSentinel?['app'], 'Codex');
    });

    test('PERMISSION_DENIED is never falsely cached as DEDUP_OK on retry', () async {
      SharedPreferences.setMockInitialValues({});
      final fakeBridge = _FakePlatformBridge()..allowShowNotification = false;
      final sig = SignalingClient();
      final ctrl = AppController(
        settingsRepo: SettingsRepository(),
        accountService: AccountService(SecureStorageService()),
        signaling: sig,
        engine: OsmiumEngine(),
        platformBridge: fakeBridge,
      );
      try {
        final payload = <String, dynamic>{
          'app': 'Codex',
          'title': '任务已完成',
          'body': '所有单元测试通过',
          'srcName': 'ALFRED-MECHREVO',
          'kind': 'notification',
        };

        // 1st attempt with notification permission denied -> must fail
        final r1 = await ctrl.processIncomingNotificationForTest(
          senderDeviceId: '200866630',
          fallbackSrcName: 'ALFRED-MECHREVO',
          payload: payload,
        );
        expect(r1.delivered, false);
        expect(r1.reason, 'PERMISSION_DENIED');
        expect(ctrl.notifications.length, 1);

        // 2nd attempt (e.g. signaling fallback) still denied -> MUST NOT return DEDUP_OK!
        final r2 = await ctrl.processIncomingNotificationForTest(
          senderDeviceId: '200866630',
          fallbackSrcName: 'ALFRED-MECHREVO',
          payload: payload,
        );
        expect(r2.delivered, false);
        expect(r2.reason, 'PERMISSION_DENIED');
        expect(ctrl.notifications.length, 1); // Timeline must not duplicate

        // User grants notification permission -> 3rd attempt delivers!
        fakeBridge.allowShowNotification = true;
        final r3 = await ctrl.processIncomingNotificationForTest(
          senderDeviceId: '200866630',
          fallbackSrcName: 'ALFRED-MECHREVO',
          payload: payload,
        );
        expect(r3.delivered, true);
        expect(r3.reason, 'DELIVERED');

        // 4th attempt after real delivery -> now DEDUP_OK
        final r4 = await ctrl.processIncomingNotificationForTest(
          senderDeviceId: '200866630',
          fallbackSrcName: 'ALFRED-MECHREVO',
          payload: payload,
        );
        expect(r4.delivered, true);
        expect(r4.reason, 'DEDUP_OK');
      } finally {
        ctrl.dispose();
        sig.dispose();
      }
    });

    test('Direct TCP listener authenticates HMAC, same-UID local fallback, and enforces targeted scoping', () async {
      final serverA = SignalingClient();
      final serverB = SignalingClient();
      final sender = SignalingClient();
      serverA.updateDeviceIdentity(deviceId: '200866630');
      serverA.updateDeviceName('WinPC-A');
      serverB.updateDeviceIdentity(deviceId: '627373027');
      serverB.updateDeviceName('Surface-B');
      sender.updateDeviceIdentity(deviceId: '707522302');
      sender.updateDeviceName('Phone-Test');

      serverA.directSameAccountProvider = () => (
        userId: 'usr_abc123',
        email: 'Alice@Example.com',
      );
      serverB.directSameAccountProvider = () => (
        userId: 'usr_abc123',
        email: 'Alice@Example.com',
      );
      sender.directSameAccountProvider = () => (
        userId: 'usr_abc123',
        email: 'Alice@Example.com',
      );

      DirectIncomingNotification? capturedA;
      var countB = 0;
      serverA.directNotificationHandler = (incoming) async {
        capturedA = incoming;
        return (delivered: true, reason: 'DELIVERED');
      };
      serverB.directNotificationHandler = (incoming) async {
        countB++;
        return (delivered: true, reason: 'DELIVERED');
      };

      await serverA.startDirectPeerListener(port: 0);
      await serverB.startDirectPeerListener(port: 0);
      final portA = serverA.activeDirectPeerPort;
      final portB = serverB.activeDirectPeerPort;
      expect(portA, greaterThan(0));
      expect(portB, greaterThan(0));

      try {
        // 1) Targeted send to serverA via sendDirectNotification(strictTargetFilter: true)
        sender.recordDirectPeerEndpoint('200866630', '127.0.0.1');
        final resTargeted = await sender.sendDirectNotification(
          requestId: 'ntf_targeted_1',
          payload: {
            'app': '微信',
            'title': '安全验证',
            'body': '您的验证码是 849201，5分钟内有效',
            'srcName': 'Phone-Test',
            'kind': 'notification',
          },
          preferredDeviceIds: const ['200866630'],
          strictTargetFilter: true,
          portOverride: portA,
        );
        expect(resTargeted.deliveredCount, 1);
        expect(resTargeted.deliveredDeviceIds, contains('200866630'));
        expect(capturedA?.sameAccountVerified, true);
        expect(capturedA?.payload['body'], contains('849201'));
        expect(countB, 0);

        // 2) Same-UID local fallback (OAuth peer without email -> empty accountProof) succeeds on LAN/Tailscale
        final sockNoEmail = await Socket.connect('127.0.0.1', portA);
        final linesNoEmail = utf8.decoder.bind(sockNoEmail).transform(const LineSplitter());
        sockNoEmail.write(
          '${jsonEncode({
            'type': 'direct_notify',
            'requestId': 'ntf_oauth_no_email',
            'senderDeviceId': '707522302',
            'senderDeviceName': 'Phone-OAuth',
            'userId': 'usr_abc123',
            'proofNonce': '',
            'accountProof': '',
            'payload': {'app': 'SMS', 'title': '通知', 'body': '无邮箱 OAuth 本地直连测试'},
          })}\n',
        );
        await sockNoEmail.flush();
        final ackNoEmail = jsonDecode(await linesNoEmail.first.timeout(const Duration(seconds: 3))) as Map<String, dynamic>;
        sockNoEmail.destroy();
        expect(ackNoEmail['delivered'], true);
        expect(ackNoEmail['reason'], 'DELIVERED');

        // 3) Wrong account userId -> MUST reject with ACCOUNT_MISMATCH
        final sockBadAcc = await Socket.connect('127.0.0.1', portA);
        final linesBadAcc = utf8.decoder.bind(sockBadAcc).transform(const LineSplitter());
        sockBadAcc.write(
          '${jsonEncode({
            'type': 'direct_notify',
            'requestId': 'ntf_unit_bad_acc',
            'senderDeviceId': '999888777',
            'senderDeviceName': 'Stranger',
            'userId': 'usr_other',
            'proofNonce': 'nonce1',
            'accountProof': 'proof1',
            'payload': {'title': 'spam', 'body': 'spam'},
          })}\n',
        );
        await sockBadAcc.flush();
        final ackBadAcc = jsonDecode(await linesBadAcc.first.timeout(const Duration(seconds: 3))) as Map<String, dynamic>;
        sockBadAcc.destroy();
        expect(ackBadAcc['delivered'], false);
        expect(ackBadAcc['reason'], 'ACCOUNT_MISMATCH');

        // 4) Forged HMAC proof -> MUST reject with INVALID_PROOF
        final sockBadProof = await Socket.connect('127.0.0.1', portA);
        final linesBadProof = utf8.decoder.bind(sockBadProof).transform(const LineSplitter());
        sockBadProof.write(
          '${jsonEncode({
            'type': 'direct_notify',
            'requestId': 'ntf_unit_bad_proof',
            'senderDeviceId': '707522302',
            'senderDeviceName': 'Forged',
            'userId': 'usr_abc123',
            'proofNonce': 'nonce123',
            'accountProof': base64Encode(List<int>.filled(32, 0x5A)),
            'payload': {'title': 'forged', 'body': 'forged'},
          })}\n',
        );
        await sockBadProof.flush();
        final ackBadProof = jsonDecode(await linesBadProof.first.timeout(const Duration(seconds: 3))) as Map<String, dynamic>;
        sockBadProof.destroy();
        expect(ackBadProof['delivered'], false);
        expect(ackBadProof['reason'], 'INVALID_PROOF');
      } finally {
        serverA.dispose();
        serverB.dispose();
        sender.dispose();
      }
    });
  });
}
