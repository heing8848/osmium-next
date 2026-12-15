import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:osmium_mobile/services/session/aux_bulk_tcp.dart';
import 'package:osmium_mobile/services/session/aux_channel.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('next-2.32 FastP2P Direct Bulk TCP & Crypto Parity', () {
    test('RFC 8439 Section 2.3.2 ChaCha20 block keystream matches C# bit-for-bit', () {
      final key = Uint8List.fromList(List<int>.generate(32, (i) => i));
      final nonce = Uint8List.fromList([
        0x00, 0x00, 0x00, 0x09,
        0x00, 0x00, 0x00, 0x4A,
        0x00, 0x00, 0x00, 0x00,
      ]);
      final zeros = Uint8List(64);
      final ks = AuxBulkTcpCrypto.chacha20Xor(key, nonce, 1, zeros);

      // Exact RFC 8439 Section 2.3.2 block keystream first 8 bytes (pinned in C# NetworkSelfTest too!)
      expect(ks.sublist(0, 8), equals([0x10, 0xF1, 0xE7, 0xE4, 0xD1, 0x3B, 0x59, 0x15]));

      final roundtrip = AuxBulkTcpCrypto.chacha20Xor(key, nonce, 1, ks);
      expect(roundtrip, equals(zeros));
    });

    test('Mutual OSM-BTCP1 Hello verifies valid peers and rejects role/MAC tampering', () {
      final key = Uint8List.fromList(List<int>.generate(32, (i) => i));
      final hello = AuxBulkTcpCrypto.buildHello(
        key,
        AuxBulkTcpCrypto.roleOfferer,
        '0123456789abcdef',
      );
      expect(hello.length, equals(AuxBulkTcpCrypto.helloPacketSize));
      expect(
        AuxBulkTcpCrypto.verifyHello(
          hello,
          key,
          AuxBulkTcpCrypto.roleOfferer,
          '0123456789abcdef',
        ),
        isTrue,
      );
      expect(
        AuxBulkTcpCrypto.verifyHello(
          hello,
          key,
          AuxBulkTcpCrypto.roleAccepter,
          '0123456789abcdef',
        ),
        isFalse,
      );

      final tampered = Uint8List.fromList(hello);
      tampered[40] ^= 0x01;
      expect(
        AuxBulkTcpCrypto.verifyHello(
          tampered,
          key,
          AuxBulkTcpCrypto.roleOfferer,
          '0123456789abcdef',
        ),
        isFalse,
      );
    });

    test('End-to-end loopback AuxTransferChannel uses FastP2P Bulk TCP and matches SHA-256', () async {
      final tempDir = await Directory.systemTemp.createTemp('osmium_btcp_test_');
      try {
        final srcFile = File('${tempDir.path}/payload_320k.bin');
        final payload = Uint8List(320 * 1024);
        for (var i = 0; i < payload.length; i++) {
          payload[i] = (i * 37 + 13) & 0xFF;
        }
        await srcFile.writeAsBytes(payload, flush: true);
        final expectedSha = sha256.convert(payload).toString();

        late AuxTransferChannel sender;
        late AuxTransferChannel receiver;

        sender = AuxTransferChannel(
          sendRaw: (pkt) {
            scheduleMicrotask(() => receiver.handleIncomingPacket(Uint8List.fromList(pkt)));
            return true;
          },
          reliableUnderlyingTransport: true,
        );
        receiver = AuxTransferChannel(
          sendRaw: (pkt) {
            scheduleMicrotask(() => sender.handleIncomingPacket(Uint8List.fromList(pkt)));
            return true;
          },
          reliableUnderlyingTransport: true,
        );
        sender.sendBandwidthProfile(standaloneFullSpeed: true);

        final recvDone = Completer<List<String>>();
        final sub = receiver.filesReceivedStream.listen((paths) {
          if (!recvDone.isCompleted && paths.isNotEmpty) {
            recvDone.complete(paths);
          }
        });

        final gid = await sender.startDirectTransfer([srcFile.path], threadCount: 2);
        expect(gid, isNotNull);

        final receivedPaths = await recvDone.future.timeout(const Duration(seconds: 10));
        expect(sender.isBulkTcpActive, isTrue, reason: 'Loopback file transfer should upgrade to FastP2P Bulk TCP');
        expect(receivedPaths, isNotEmpty);

        final gotBytes = await File(receivedPaths.first).readAsBytes();
        expect(gotBytes.length, equals(payload.length));
        expect(sha256.convert(gotBytes).toString(), equals(expectedSha));

        await sub.cancel();
        sender.dispose();
        receiver.dispose();
        for (final p in receivedPaths) {
          try {
            final f = File(p);
            if (f.existsSync()) f.deleteSync();
          } catch (_) {}
        }
      } finally {
        try {
          if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
        } catch (_) {}
      }
    });

    test('Legacy peer ignoring bulk_tcp_offer transparently falls back to KCP AuxTransferChannel', () async {
      final tempDir = await Directory.systemTemp.createTemp('osmium_btcp_fb_');
      try {
        final srcFile = File('${tempDir.path}/fallback_96k.bin');
        final payload = Uint8List(96 * 1024);
        for (var i = 0; i < payload.length; i++) {
          payload[i] = (i * 17 + 7) & 0xFF;
        }
        await srcFile.writeAsBytes(payload, flush: true);
        final expectedSha = sha256.convert(payload).toString();

        late AuxTransferChannel sender;
        late AuxTransferChannel receiver;

        // Drop FileControl (type=6) packets carrying bulk_tcp_offer to simulate a legacy peer
        // or strict NAT4 firewall blocking Bulk TCP negotiation.
        sender = AuxTransferChannel(
          sendRaw: (pkt) {
            if (pkt.length >= 6 && pkt[0] == 10 && pkt[5] == 6) {
              // Simulate legacy peer ignoring FileControl bulk_tcp_offer
              return true;
            }
            scheduleMicrotask(() => receiver.handleIncomingPacket(Uint8List.fromList(pkt)));
            return true;
          },
          reliableUnderlyingTransport: true,
        );
        receiver = AuxTransferChannel(
          sendRaw: (pkt) {
            scheduleMicrotask(() => sender.handleIncomingPacket(Uint8List.fromList(pkt)));
            return true;
          },
          reliableUnderlyingTransport: true,
        );
        sender.sendBandwidthProfile(standaloneFullSpeed: true);

        final recvDone = Completer<List<String>>();
        final sub = receiver.filesReceivedStream.listen((paths) {
          if (!recvDone.isCompleted && paths.isNotEmpty) {
            recvDone.complete(paths);
          }
        });

        final gid = await sender.startDirectTransfer([srcFile.path], threadCount: 2);
        expect(gid, isNotNull);

        final receivedPaths = await recvDone.future.timeout(const Duration(seconds: 10));
        expect(sender.isBulkTcpActive, isFalse);
        expect(receivedPaths, isNotEmpty);

        final gotBytes = await File(receivedPaths.first).readAsBytes();
        expect(gotBytes.length, equals(payload.length));
        expect(sha256.convert(gotBytes).toString(), equals(expectedSha));

        await sub.cancel();
        sender.dispose();
        receiver.dispose();
        for (final p in receivedPaths) {
          try {
            final f = File(p);
            if (f.existsSync()) f.deleteSync();
          } catch (_) {}
        }
      } finally {
        try {
          if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
        } catch (_) {}
      }
    });
  });
}
