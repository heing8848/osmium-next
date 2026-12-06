import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:osmium_mobile/services/account/account_service.dart';
import 'package:osmium_mobile/services/signaling/signaling_client.dart';

void main() {
  group('next-2.9 NectarLink-style direct_notify & Self-Host Auth URL', () {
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

    test('Direct TCP listener authenticates same-account HMAC direct_notify and returns real ACK', () async {
      final serverClient = SignalingClient();
      serverClient.directSameAccountProvider = () => (
        userId: 'usr_abc123',
        email: 'Alice@Example.com',
      );
      DirectIncomingNotification? captured;
      serverClient.directNotificationHandler = (incoming) async {
        captured = incoming;
        return (delivered: true, reason: 'DELIVERED');
      };

      await serverClient.startDirectPeerListener(port: 0);
      final port = serverClient.activeDirectPeerPort;
      if (port <= 0) {
        serverClient.dispose();
        fail('Failed to bind local TCP listener for direct_notify test');
      }

      try {
        // 1) Valid same-account HMAC proof -> MUST deliver and return real ACK
        final reqId = 'ntf_unit_ok_1';
        final nonce = 'aabbccddeeff001122334455';
        final proof = SignalingClient.computeDirectNotifyProof(
          'usr_abc123',
          'alice@example.com',
          reqId,
          '200866630',
          nonce,
        );

        final sockOk = await Socket.connect('127.0.0.1', port);
        final linesOk = utf8.decoder.bind(sockOk).transform(const LineSplitter());
        sockOk.write(
          '${jsonEncode({
            'type': 'direct_notify',
            'requestId': reqId,
            'senderDeviceId': '200866630',
            'senderDeviceName': 'WinPC-Test',
            'userId': 'usr_abc123',
            'proofNonce': nonce,
            'accountProof': proof,
            'payload': {
              'app': '微信',
              'title': '安全验证',
              'body': '您的验证码是 849201，5分钟内有效',
              'srcName': 'WinPC-Test',
              'kind': 'notification',
            },
          })}\n',
        );
        await sockOk.flush();
        final ackLineOk = await linesOk.first.timeout(const Duration(seconds: 3));
        sockOk.destroy();

        final ackOk = jsonDecode(ackLineOk) as Map<String, dynamic>;
        expect(ackOk['type'], 'direct_notify_ack');
        expect(ackOk['requestId'], reqId);
        expect(ackOk['delivered'], true);
        expect(ackOk['reason'], 'DELIVERED');
        expect(captured, isNotNull);
        expect(captured!.sameAccountVerified, true);
        expect(captured!.payload['body'], contains('849201'));

        // 2) Wrong account userId -> MUST reject with ACCOUNT_MISMATCH
        final sockBadAcc = await Socket.connect('127.0.0.1', port);
        final linesBadAcc = utf8.decoder.bind(sockBadAcc).transform(const LineSplitter());
        sockBadAcc.write(
          '${jsonEncode({
            'type': 'direct_notify',
            'requestId': 'ntf_unit_bad_acc',
            'senderDeviceId': '999888777',
            'senderDeviceName': 'Stranger',
            'userId': 'usr_other',
            'proofNonce': nonce,
            'accountProof': proof,
            'payload': {'title': 'spam', 'body': 'spam'},
          })}\n',
        );
        await sockBadAcc.flush();
        final ackLineBadAcc = await linesBadAcc.first.timeout(const Duration(seconds: 3));
        sockBadAcc.destroy();

        final ackBadAcc = jsonDecode(ackLineBadAcc) as Map<String, dynamic>;
        expect(ackBadAcc['delivered'], false);
        expect(ackBadAcc['reason'], 'ACCOUNT_MISMATCH');

        // 3) Same account userId but forged HMAC proof -> MUST reject with INVALID_PROOF
        final sockBadProof = await Socket.connect('127.0.0.1', port);
        final linesBadProof = utf8.decoder.bind(sockBadProof).transform(const LineSplitter());
        sockBadProof.write(
          '${jsonEncode({
            'type': 'direct_notify',
            'requestId': 'ntf_unit_bad_proof',
            'senderDeviceId': '200866630',
            'senderDeviceName': 'Forged',
            'userId': 'usr_abc123',
            'proofNonce': nonce,
            'accountProof': base64Encode(List<int>.filled(32, 0x5A)),
            'payload': {'title': 'forged', 'body': 'forged'},
          })}\n',
        );
        await sockBadProof.flush();
        final ackLineBadProof = await linesBadProof.first.timeout(const Duration(seconds: 3));
        sockBadProof.destroy();

        final ackBadProof = jsonDecode(ackLineBadProof) as Map<String, dynamic>;
        expect(ackBadProof['delivered'], false);
        expect(ackBadProof['reason'], 'INVALID_PROOF');
      } finally {
        serverClient.dispose();
      }
    });
  });
}
