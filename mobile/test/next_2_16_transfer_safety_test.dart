import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:osmium_mobile/services/session/aux_channel.dart';

Uint8List _buildTransferStartPacket({
  required int id,
  required int wireType,
  required int totalBytes,
  required int totalChunks,
  required int itemCount,
  required String summary,
}) {
  final nameBytes = utf8.encode(summary);
  final out = Uint8List(24 + nameBytes.length);
  final bd = ByteData.sublistView(out);
  out[0] = 10; // _kindTransferStart
  bd.setUint32(1, id, Endian.little);
  out[5] = wireType;
  bd.setInt64(6, totalBytes, Endian.little);
  bd.setUint32(14, totalChunks, Endian.little);
  bd.setInt32(18, itemCount, Endian.little);
  bd.setUint16(22, nameBytes.length, Endian.little);
  out.setRange(24, 24 + nameBytes.length, nameBytes);
  return out;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    const channel = MethodChannel('plugins.flutter.io/path_provider');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          return Directory.systemTemp.path;
        });
  });

  group('next-2.16 Transfer Safety, Cancel Protocol & OOM Guard', () {
    test('Rejects oversized incoming clipboard FileBatch (>64 MB) instead of OOM buffering', () {
      final sent = <Uint8List>[];
      final ch = AuxTransferChannel(
        sendRaw: (bytes) {
          sent.add(Uint8List.fromList(bytes));
          return true;
        },
      );
      addTearDown(ch.dispose);

      // Simulate Host pushing a 33 GB clipboard FileBatch (wireType = 3)
      final hugeStart = _buildTransferStartPacket(
        id: 42,
        wireType: 3,
        totalBytes: 33 * 1024 * 1024 * 1024,
        totalChunks: 2200000,
        itemCount: 1,
        summary: 'Qwen4-35B-A3B-abliterated-Mix-33G.gguf',
      );
      ch.handleIncomingPacket(hugeStart);

      // Expect KindTransferStartAck (11) with accepted=0 and reason=2 (TooLarge)
      expect(sent, isNotEmpty);
      final ack = sent.last;
      expect(ack[0], 11);
      final ackId = ByteData.sublistView(ack).getUint32(1, Endian.little);
      expect(ackId, 42);
      expect(ack[5], 0); // rejected
      expect(ack[6], 2); // TooLarge
    });

    test('Incoming KindTransferCancel for active FileBatch emits cancelled progress event', () async {
      final sent = <Uint8List>[];
      final ch = AuxTransferChannel(
        sendRaw: (bytes) {
          sent.add(Uint8List.fromList(bytes));
          return true;
        },
      );
      addTearDown(ch.dispose);

      final events = <AuxTransferProgressEvent>[];
      final sub = ch.progressStream.listen(events.add);
      addTearDown(sub.cancel);

      final smallStart = _buildTransferStartPacket(
        id: 77,
        wireType: 3,
        totalBytes: 1024 * 1024,
        totalChunks: 64,
        itemCount: 1,
        summary: 'small.zip',
      );
      ch.handleIncomingPacket(smallStart);

      final cancelPkt = Uint8List(6);
      cancelPkt[0] = 14; // _kindTransferCancel
      ByteData.sublistView(cancelPkt).setUint32(1, 77, Endian.little);
      cancelPkt[5] = 5; // Cancelled
      ch.handleIncomingPacket(cancelPkt);

      await Future<void>.delayed(Duration.zero);
      expect(events, isNotEmpty);
      expect(events.last.completed, isTrue);
      expect(events.last.failed, isTrue);
      expect(events.last.summaryName, 'small.zip');
    });
  });
}
