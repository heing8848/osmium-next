import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

/// Bit-for-bit compatible Dart implementation of Osmium FastP2P Direct Bulk TCP
/// File Transfer (OSM-BTCP1): RFC 8439 ChaCha20 + RFC 2104 HMAC-SHA256
/// Encrypt-then-MAC with independent directional 256-bit keys and strict
/// monotonic 64-bit sequence counters.
class AuxBulkTcpCrypto {
  static const int bulkFramePayloadSize = 65536;
  static const int maxFramePayloadSize = 131072;
  static const int helloPacketSize = 58;

  static const int roleOfferer = 1;
  static const int roleAccepter = 2;

  static const int frameSegStart = 1;
  static const int frameSegData = 2;
  static const int frameSegEnd = 3;
  static const int frameSegAck = 4;
  static const int frameSegCancel = 5;
  static const int framePing = 6;

  static final Uint8List _magic = Uint8List.fromList(ascii.encode('OSM-BTCP1'));
  static final Uint8List _dirTagO2A = Uint8List.fromList([0x4F, 0x32, 0x41, 0]);
  static final Uint8List _dirTagA2O = Uint8List.fromList([0x41, 0x32, 0x4F, 0]);
  static final List<int> _crc32Table = _buildCrc32Table();

  static Uint8List deriveSubkey(Uint8List masterKey32, String asciiLabel) {
    if (masterKey32.length != 32) {
      throw ArgumentError('Master key must be 32 bytes');
    }
    final mac = Hmac(sha256, masterKey32).convert(ascii.encode(asciiLabel));
    return Uint8List.fromList(mac.bytes);
  }

  static Uint8List _normalizeSid(String sid) {
    final out = Uint8List(16);
    final raw = ascii.encode(sid);
    final n = math.min(16, raw.length);
    out.setRange(0, n, raw);
    return out;
  }

  static bool constantTimeEquals(Uint8List a, Uint8List b) {
    if (a.length != b.length) return false;
    var diff = 0;
    for (var i = 0; i < a.length; i++) {
      diff |= (a[i] ^ b[i]);
    }
    return diff == 0;
  }

  static Uint8List buildHello(
    Uint8List masterKey32,
    int role,
    String sessionId16,
  ) {
    final hsKey = deriveSubkey(masterKey32, 'OSM-BTCP1-HANDSHAKE');
    final hello = Uint8List(helloPacketSize);
    hello.setRange(0, 9, _magic);
    hello[9] = role & 0xFF;
    hello.setRange(10, 26, _normalizeSid(sessionId16));
    final mac = Hmac(sha256, hsKey).convert(Uint8List.sublistView(hello, 0, 26));
    hello.setRange(26, 58, mac.bytes);
    return hello;
  }

  static bool verifyHello(
    Uint8List hello,
    Uint8List masterKey32,
    int expectedRemoteRole,
    String expectedSessionId16,
  ) {
    if (hello.length != helloPacketSize || masterKey32.length != 32) {
      return false;
    }
    for (var i = 0; i < 9; i++) {
      if (hello[i] != _magic[i]) return false;
    }
    if (hello[9] != (expectedRemoteRole & 0xFF)) return false;
    final expSid = _normalizeSid(expectedSessionId16);
    for (var i = 0; i < 16; i++) {
      if (hello[10 + i] != expSid[i]) return false;
    }
    final hsKey = deriveSubkey(masterKey32, 'OSM-BTCP1-HANDSHAKE');
    final expectedMac = Uint8List.fromList(
      Hmac(sha256, hsKey).convert(Uint8List.sublistView(hello, 0, 26)).bytes,
    );
    return constantTimeEquals(
      expectedMac,
      Uint8List.sublistView(hello, 26, 58),
    );
  }

  static int _rotl32(int v, int shift) =>
      ((v << shift) & 0xFFFFFFFF) | ((v & 0xFFFFFFFF) >>> (32 - shift));

  static void _quarterRound(Uint32List x, int a, int b, int c, int d) {
    x[a] = (x[a] + x[b]) & 0xFFFFFFFF;
    x[d] = _rotl32(x[d] ^ x[a], 16);
    x[c] = (x[c] + x[d]) & 0xFFFFFFFF;
    x[b] = _rotl32(x[b] ^ x[c], 12);
    x[a] = (x[a] + x[b]) & 0xFFFFFFFF;
    x[d] = _rotl32(x[d] ^ x[a], 8);
    x[c] = (x[c] + x[d]) & 0xFFFFFFFF;
    x[b] = _rotl32(x[b] ^ x[c], 7);
  }

  /// RFC 8439 Section 2.4 ChaCha20 XOR stream cipher.
  static Uint8List chacha20Xor(
    Uint8List key32,
    Uint8List nonce12,
    int initialCounter,
    Uint8List input,
  ) {
    if (key32.length != 32) throw ArgumentError('Key must be 32 bytes');
    if (nonce12.length != 12) throw ArgumentError('Nonce must be 12 bytes');

    final keyBd = ByteData.sublistView(key32);
    final nonceBd = ByteData.sublistView(nonce12);

    final initial = Uint32List(16);
    initial[0] = 0x61707865;
    initial[1] = 0x3320646e;
    initial[2] = 0x79622d32;
    initial[3] = 0x6b206574;
    for (var i = 0; i < 8; i++) {
      initial[4 + i] = keyBd.getUint32(i * 4, Endian.little);
    }
    initial[12] = initialCounter & 0xFFFFFFFF;
    initial[13] = nonceBd.getUint32(0, Endian.little);
    initial[14] = nonceBd.getUint32(4, Endian.little);
    initial[15] = nonceBd.getUint32(8, Endian.little);

    final work = Uint32List(16);
    final keystream = Uint8List(64);
    final ksBd = ByteData.sublistView(keystream);
    final out = Uint8List(input.length);
    var offset = 0;
    var counter = initialCounter & 0xFFFFFFFF;

    while (offset < input.length) {
      initial[12] = counter;
      for (var i = 0; i < 16; i++) {
        work[i] = initial[i];
      }
      for (var r = 0; r < 10; r++) {
        _quarterRound(work, 0, 4, 8, 12);
        _quarterRound(work, 1, 5, 9, 13);
        _quarterRound(work, 2, 6, 10, 14);
        _quarterRound(work, 3, 7, 11, 15);
        _quarterRound(work, 0, 5, 10, 15);
        _quarterRound(work, 1, 6, 11, 12);
        _quarterRound(work, 2, 7, 8, 13);
        _quarterRound(work, 3, 4, 9, 14);
      }
      for (var i = 0; i < 16; i++) {
        ksBd.setUint32(i * 4, (work[i] + initial[i]) & 0xFFFFFFFF, Endian.little);
      }
      final take = math.min(64, input.length - offset);
      for (var i = 0; i < take; i++) {
        out[offset + i] = input[offset + i] ^ keystream[i];
      }
      offset += take;
      counter = (counter + 1) & 0xFFFFFFFF;
    }
    return out;
  }

  static int updateCrc32(int crcState, Uint8List data, [int length = -1]) {
    final len = length < 0 ? data.length : length;
    var c = crcState & 0xFFFFFFFF;
    for (var i = 0; i < len; i++) {
      c = _crc32Table[(c ^ data[i]) & 0xFF] ^ (c >>> 8);
    }
    return c & 0xFFFFFFFF;
  }

  static int finalizeCrc32(int crcState) => (crcState ^ 0xFFFFFFFF) & 0xFFFFFFFF;

  static List<int> _buildCrc32Table() {
    final table = List<int>.filled(256, 0);
    for (var i = 0; i < 256; i++) {
      var c = i;
      for (var j = 0; j < 8; j++) {
        c = (c & 1) != 0 ? (0xEDB88320 ^ (c >>> 1)) : (c >>> 1);
      }
      table[i] = c & 0xFFFFFFFF;
    }
    return table;
  }
}

class _SocketByteReader {
  _SocketByteReader(Socket socket) {
    _sub = socket.listen(
      (chunk) {
        if (chunk.isEmpty) return;
        _chunks.addLast(chunk);
        _available += chunk.length;
        _signal();
      },
      onError: (Object err) {
        _error = err;
        _closed = true;
        _signal();
      },
      onDone: () {
        _closed = true;
        _signal();
      },
      cancelOnError: true,
    );
  }

  late final StreamSubscription<Uint8List> _sub;
  final Queue<Uint8List> _chunks = Queue<Uint8List>();
  int _frontOffset = 0;
  int _available = 0;
  bool _closed = false;
  Object? _error;
  Completer<void>? _waiter;

  void _signal() {
    final w = _waiter;
    if (w != null && !w.isCompleted) {
      _waiter = null;
      w.complete();
    }
  }

  Future<Uint8List?> readExactOrEof(int count, {Duration? timeout}) async {
    if (count == 0) return Uint8List(0);
    final deadline = timeout != null
        ? DateTime.now().millisecondsSinceEpoch + timeout.inMilliseconds
        : 0;
    while (_available < count) {
      if (_error != null) throw _error!;
      if (_closed) {
        if (_available == 0) return null;
        throw const SocketException('Unexpected EOF mid-frame');
      }
      _waiter ??= Completer<void>();
      if (deadline > 0) {
        final rem = deadline - DateTime.now().millisecondsSinceEpoch;
        if (rem <= 0) throw TimeoutException('Bulk TCP read timed out');
        await _waiter!.future.timeout(Duration(milliseconds: rem));
      } else {
        await _waiter!.future;
      }
    }

    final out = Uint8List(count);
    var dst = 0;
    while (dst < count) {
      final head = _chunks.first;
      final availInHead = head.length - _frontOffset;
      final take = math.min(count - dst, availInHead);
      out.setRange(dst, dst + take, head, _frontOffset);
      dst += take;
      _frontOffset += take;
      _available -= take;
      if (_frontOffset >= head.length) {
        _chunks.removeFirst();
        _frontOffset = 0;
      }
    }
    return out;
  }

  void dispose() {
    _closed = true;
    _signal();
    unawaited(_sub.cancel());
  }
}

class AuxBulkTcpFrame {
  const AuxBulkTcpFrame(this.kind, this.body);
  final int kind;
  final Uint8List body;
}

class AuxBulkTcpSecureConn {
  AuxBulkTcpSecureConn._(
    this._reader, {
    required this.socket,
    required Uint8List masterKey32,
    required bool isOfferer,
    required this.remoteHost,
    required this.remotePort,
  }) {
    final o2aEnc = AuxBulkTcpCrypto.deriveSubkey(masterKey32, 'OSM-BTCP1-O2A-ENC');
    final o2aMac = AuxBulkTcpCrypto.deriveSubkey(masterKey32, 'OSM-BTCP1-O2A-MAC');
    final a2oEnc = AuxBulkTcpCrypto.deriveSubkey(masterKey32, 'OSM-BTCP1-A2O-ENC');
    final a2oMac = AuxBulkTcpCrypto.deriveSubkey(masterKey32, 'OSM-BTCP1-A2O-MAC');
    if (isOfferer) {
      _txEncKey = o2aEnc;
      _txMacKey = o2aMac;
      _txDirTag = AuxBulkTcpCrypto._dirTagO2A;
      _rxEncKey = a2oEnc;
      _rxMacKey = a2oMac;
      _rxDirTag = AuxBulkTcpCrypto._dirTagA2O;
    } else {
      _txEncKey = a2oEnc;
      _txMacKey = a2oMac;
      _txDirTag = AuxBulkTcpCrypto._dirTagA2O;
      _rxEncKey = o2aEnc;
      _rxMacKey = o2aMac;
      _rxDirTag = AuxBulkTcpCrypto._dirTagO2A;
    }
  }

  final Socket socket;
  final _SocketByteReader _reader;
  final String remoteHost;
  final int remotePort;

  late final Uint8List _txEncKey;
  late final Uint8List _txMacKey;
  late final Uint8List _txDirTag;
  late final Uint8List _rxEncKey;
  late final Uint8List _rxMacKey;
  late final Uint8List _rxDirTag;

  int _txSeq = 0;
  int _rxExpectedSeq = 1;
  bool _disposed = false;

  bool get isAlive => !_disposed;

  static void _writeUint64Le(ByteData bd, int offset, int val) {
    final lo = val & 0xFFFFFFFF;
    final hi = (val ~/ 0x100000000) & 0xFFFFFFFF;
    bd.setUint32(offset, lo, Endian.little);
    bd.setUint32(offset + 4, hi, Endian.little);
  }

  static int _readUint64Le(ByteData bd, int offset) {
    final lo = bd.getUint32(offset, Endian.little);
    final hi = bd.getUint32(offset + 4, Endian.little);
    return lo + hi * 0x100000000;
  }

  Future<void> writeFrame(int frameKind, Uint8List body) async {
    if (_disposed) throw StateError('Bulk TCP connection closed');
    final plainLen = 1 + body.length;
    if (plainLen > AuxBulkTcpCrypto.maxFramePayloadSize) {
      throw ArgumentError('Bulk TCP frame exceeds max size');
    }
    final seq = ++_txSeq;
    final wire = Uint8List(12 + plainLen + 32);
    final wireBd = ByteData.sublistView(wire);
    wireBd.setInt32(0, plainLen, Endian.little);
    _writeUint64Le(wireBd, 4, seq);

    final plain = Uint8List(plainLen);
    plain[0] = frameKind & 0xFF;
    if (body.isNotEmpty) {
      plain.setRange(1, plainLen, body);
    }

    final nonce = Uint8List(12);
    nonce.setRange(0, 4, _txDirTag);
    _writeUint64Le(ByteData.sublistView(nonce), 4, seq);

    final cipher = AuxBulkTcpCrypto.chacha20Xor(_txEncKey, nonce, 1, plain);
    wire.setRange(12, 12 + plainLen, cipher);
    final tag = Hmac(
      sha256,
      _txMacKey,
    ).convert(Uint8List.sublistView(wire, 0, 12 + plainLen));
    wire.setRange(12 + plainLen, 12 + plainLen + 32, tag.bytes);

    socket.add(wire);
  }

  Future<void> flush() async {
    if (!_disposed) {
      await socket.flush();
    }
  }

  Future<AuxBulkTcpFrame?> readFrame({Duration? timeout}) async {
    if (_disposed) return null;
    final header = await _reader.readExactOrEof(12, timeout: timeout);
    if (header == null) return null;

    final hBd = ByteData.sublistView(header);
    final plainLen = hBd.getInt32(0, Endian.little);
    final seq = _readUint64Le(hBd, 4);
    if (plainLen <= 0 || plainLen > AuxBulkTcpCrypto.maxFramePayloadSize) {
      throw FormatException('Invalid bulk TCP frame length: $plainLen');
    }
    if (seq != _rxExpectedSeq) {
      throw StateError(
        'Bulk TCP sequence mismatch: got $seq, expected $_rxExpectedSeq',
      );
    }

    final cipherAndTag = await _reader.readExactOrEof(
      plainLen + 32,
      timeout: timeout,
    );
    if (cipherAndTag == null) {
      throw const SocketException('Truncated bulk TCP frame');
    }

    final authInput = Uint8List(12 + plainLen);
    authInput.setRange(0, 12, header);
    authInput.setRange(12, 12 + plainLen, cipherAndTag, 0);
    final expectedTag = Uint8List.fromList(
      Hmac(sha256, _rxMacKey).convert(authInput).bytes,
    );
    final receivedTag = Uint8List.sublistView(
      cipherAndTag,
      plainLen,
      plainLen + 32,
    );
    if (!AuxBulkTcpCrypto.constantTimeEquals(expectedTag, receivedTag)) {
      throw StateError('Bulk TCP HMAC verification failed');
    }

    _rxExpectedSeq++;

    final nonce = Uint8List(12);
    nonce.setRange(0, 4, _rxDirTag);
    _writeUint64Le(ByteData.sublistView(nonce), 4, seq);

    final plain = AuxBulkTcpCrypto.chacha20Xor(
      _rxEncKey,
      nonce,
      1,
      Uint8List.sublistView(cipherAndTag, 0, plainLen),
    );
    final kind = plain[0];
    final body = plainLen > 1 ? Uint8List.sublistView(plain, 1) : Uint8List(0);
    return AuxBulkTcpFrame(kind, body);
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _reader.dispose();
    try {
      socket.destroy();
    } catch (_) {}
  }
}

class BulkTcpCandidate {
  const BulkTcpCandidate({
    required this.ip,
    required this.port,
    required this.kind,
  });

  final String ip;
  final int port;
  final String kind;

  Map<String, dynamic> toJson() => {'ip': ip, 'port': port, 'kind': kind};

  static BulkTcpCandidate? fromJson(Map<String, dynamic> j) {
    final ip = (j['ip'] ?? '').toString().trim();
    final port = (j['port'] as num?)?.toInt() ?? 0;
    final kind = (j['kind'] ?? 'lan4').toString();
    if (ip.isEmpty || port <= 0 || port > 65535) return null;
    return BulkTcpCandidate(ip: ip, port: port, kind: kind);
  }
}

typedef BulkTcpIncomingHandler = Future<void> Function(
  AuxBulkTcpSecureConn conn,
);

/// Manages E2EE Direct P2P Bulk TCP listeners, candidate racing, and reusable
/// sender lanes for AuxTransferChannel on Android, iOS, macOS, and HarmonyOS.
class AuxBulkTcpAccelerator {
  AuxBulkTcpAccelerator({
    required this.sendFileControl,
    required this.onIncomingLane,
    required this.isStandaloneFullSpeed,
  });

  static const int maxStandaloneLanes = 4;
  static const int maxYieldLanes = 1;

  final bool Function(Map<String, dynamic>) sendFileControl;
  final BulkTcpIncomingHandler onIncomingLane;
  final bool Function() isStandaloneFullSpeed;

  final List<ServerSocket> _listeners = [];
  final Queue<AuxBulkTcpSecureConn> _idleLanes = Queue();
  final List<AuxBulkTcpSecureConn> _allLanes = [];

  bool _disposed = false;
  bool _negotiated = false;
  bool _failed = false;
  int _failedAtMs = 0;
  String? _sid;
  Uint8List? _masterKey;
  String? _winningHost;
  int _winningPort = 0;

  Completer<List<BulkTcpCandidate>?>? _pendingAccept;
  Completer<AuxBulkTcpSecureConn?>? _firstAcceptedSenderLane;
  Completer<void>? _ensureGate;

  bool get isActive =>
      _negotiated && !_failed && !_disposed && (_winningHost != null || _idleLanes.isNotEmpty);

  int get desiredLaneCount =>
      isStandaloneFullSpeed() ? maxStandaloneLanes : maxYieldLanes;

  static int _staggerMs(String kind) => switch (kind) {
    'lan4' => 0,
    'loopback' => 20,
    'ts4' || 'ts6' => 35,
    'pub6' => 70,
    _ => 110,
  };

  static bool _isProxyTunName(String name) {
    final low = name.toLowerCase();
    if (low.startsWith('tailscale') ||
        low.startsWith('zt') ||
        low.startsWith('wg') ||
        low.startsWith('easytier')) {
      return false;
    }
    return low.contains('clash') ||
        low.contains('mihomo') ||
        low.contains('sing') ||
        low.contains('v2ray') ||
        low.contains('shadowrocket');
  }

  Future<(List<ServerSocket>, List<BulkTcpCandidate>)> _bindListeners() async {
    final listeners = <ServerSocket>[];
    final cands = <BulkTcpCandidate>[];
    var port4 = 0;
    var port6 = 0;

    try {
      final s4 = await ServerSocket.bind(
        InternetAddress.anyIPv4,
        0,
        shared: true,
      );
      port4 = s4.port;
      listeners.add(s4);
    } catch (_) {}

    try {
      final s6 = await ServerSocket.bind(
        InternetAddress.anyIPv6,
        0,
        v6Only: true,
        shared: true,
      );
      port6 = s6.port;
      listeners.add(s6);
    } catch (_) {}

    final seen = <String>{};
    void addCand(String ip, int port, String kind) {
      if (ip.isEmpty || port <= 0 || port > 65535) return;
      if (seen.add('$ip:$port')) {
        cands.add(BulkTcpCandidate(ip: ip, port: port, kind: kind));
      }
    }

    try {
      final ifs = await NetworkInterface.list(
        includeLoopback: false,
        includeLinkLocal: false,
      );
      for (final nic in ifs) {
        if (_isProxyTunName(nic.name)) continue;
        final lowName = nic.name.toLowerCase();
        final isTunLike = lowName.startsWith('tailscale') ||
            lowName.startsWith('tun') ||
            lowName.startsWith('utun');
        for (final addr in nic.addresses) {
          if (addr.type == InternetAddressType.IPv4 && port4 > 0) {
            final b = addr.rawAddress;
            if (b.length != 4) continue;
            if (b[0] == 127 || b[0] == 0 || (b[0] == 169 && b[1] == 254)) {
              continue;
            }
            if (b[0] == 198 && (b[1] == 18 || b[1] == 19)) continue;
            final isTs4 = b[0] == 100 && b[1] >= 64 && b[1] <= 127;
            if (isTs4 && !isTunLike) continue;
            if (isTunLike && !isTs4) continue;
            if (isTs4) {
              addCand(addr.address, port4, 'ts4');
            } else if (b[0] == 10 ||
                (b[0] == 172 && b[1] >= 16 && b[1] <= 31) ||
                (b[0] == 192 && b[1] == 168)) {
              addCand(addr.address, port4, 'lan4');
            } else {
              addCand(addr.address, port4, 'pub4');
            }
          } else if (addr.type == InternetAddressType.IPv6 && port6 > 0) {
            final b = addr.rawAddress;
            if (b.length != 16) continue;
            final isTs6 = b[0] == 0xFD &&
                b[1] == 0x7A &&
                b[2] == 0x11 &&
                b[3] == 0x5C &&
                b[4] == 0xA1 &&
                b[5] == 0xE0;
            final isGlobal = (b[0] & 0xE0) == 0x20 &&
                !(b[0] == 0x20 && b[1] == 0x01 && b[2] == 0x00 && b[3] == 0x00) &&
                !(b[0] == 0x20 && b[1] == 0x02) &&
                !(b[0] == 0x20 && b[1] == 0x01 && b[2] == 0x0D && b[3] == 0xB8);
            if (isTs6) {
              addCand(addr.address, port6, 'ts6');
            } else if (isGlobal) {
              addCand(addr.address, port6, 'pub6');
            }
          }
        }
      }
    } catch (_) {}

    if (port4 > 0) {
      addCand('127.0.0.1', port4, 'loopback');
    }
    return (listeners, cands);
  }

  void _listenIncoming(
    List<ServerSocket> listeners,
    String sid,
    Uint8List masterKey, {
    required bool isOfferer,
    required bool serveIncomingSegments,
  }) {
    final myRole = isOfferer
        ? AuxBulkTcpCrypto.roleOfferer
        : AuxBulkTcpCrypto.roleAccepter;
    final peerRole = isOfferer
        ? AuxBulkTcpCrypto.roleAccepter
        : AuxBulkTcpCrypto.roleOfferer;

    for (final srv in listeners) {
      srv.listen(
        (sock) {
          unawaited(() async {
            if (_disposed) {
              sock.destroy();
              return;
            }
            try {
              sock.setOption(SocketOption.tcpNoDelay, false);
            } catch (_) {}
            final reader = _SocketByteReader(sock);
            try {
              final peerHello = await reader.readExactOrEof(
                AuxBulkTcpCrypto.helloPacketSize,
                timeout: const Duration(milliseconds: 1200),
              );
              if (peerHello == null ||
                  !AuxBulkTcpCrypto.verifyHello(
                    peerHello,
                    masterKey,
                    peerRole,
                    sid,
                  )) {
                reader.dispose();
                sock.destroy();
                return;
              }
              sock.add(AuxBulkTcpCrypto.buildHello(masterKey, myRole, sid));
              await sock.flush();

              final conn = AuxBulkTcpSecureConn._(
                reader,
                socket: sock,
                masterKey32: masterKey,
                isOfferer: isOfferer,
                remoteHost: sock.remoteAddress.address,
                remotePort: sock.remotePort,
              );
              _allLanes.add(conn);

              if (serveIncomingSegments) {
                await onIncomingLane(conn);
              } else {
                _winningHost ??= conn.remoteHost;
                if (_winningPort == 0) _winningPort = conn.remotePort;
                _negotiated = true;
                if (_firstAcceptedSenderLane != null &&
                    !_firstAcceptedSenderLane!.isCompleted) {
                  _firstAcceptedSenderLane!.complete(conn);
                } else {
                  _idleLanes.addLast(conn);
                }
              }
            } catch (_) {
              reader.dispose();
              try {
                sock.destroy();
              } catch (_) {}
            }
          }());
        },
        onError: (_) {},
        cancelOnError: false,
      );
    }
  }

  Future<AuxBulkTcpSecureConn?> _dialAndHandshake(
    String host,
    int port,
    String sid,
    Uint8List masterKey, {
    required bool isOfferer,
    int timeoutMs = 800,
  }) async {
    Socket? sock;
    _SocketByteReader? reader;
    try {
      sock = await Socket.connect(
        host,
        port,
        timeout: Duration(milliseconds: timeoutMs),
      );
      if (_disposed) {
        sock.destroy();
        return null;
      }
      try {
        sock.setOption(SocketOption.tcpNoDelay, false);
      } catch (_) {}
      reader = _SocketByteReader(sock);
      final myRole = isOfferer
          ? AuxBulkTcpCrypto.roleOfferer
          : AuxBulkTcpCrypto.roleAccepter;
      final peerRole = isOfferer
          ? AuxBulkTcpCrypto.roleAccepter
          : AuxBulkTcpCrypto.roleOfferer;

      sock.add(AuxBulkTcpCrypto.buildHello(masterKey, myRole, sid));
      await sock.flush();

      final peerHello = await reader.readExactOrEof(
        AuxBulkTcpCrypto.helloPacketSize,
        timeout: Duration(milliseconds: timeoutMs),
      );
      if (peerHello == null ||
          !AuxBulkTcpCrypto.verifyHello(peerHello, masterKey, peerRole, sid)) {
        reader.dispose();
        sock.destroy();
        return null;
      }

      final conn = AuxBulkTcpSecureConn._(
        reader,
        socket: sock,
        masterKey32: masterKey,
        isOfferer: isOfferer,
        remoteHost: host,
        remotePort: port,
      );
      _allLanes.add(conn);
      return conn;
    } catch (_) {
      reader?.dispose();
      try {
        sock?.destroy();
      } catch (_) {}
      return null;
    }
  }

  Future<AuxBulkTcpSecureConn?> _raceCandidates(
    List<BulkTcpCandidate> cands,
    String sid,
    Uint8List masterKey, {
    required bool isOfferer,
    int timeoutMs = 900,
  }) async {
    if (cands.isEmpty) return null;
    final ordered = List<BulkTcpCandidate>.from(cands)
      ..sort((a, b) => _staggerMs(a.kind).compareTo(_staggerMs(b.kind)));
    final limited = ordered.take(10).toList(growable: false);

    final winner = Completer<AuxBulkTcpSecureConn?>();
    var pending = limited.length;

    for (final c in limited) {
      unawaited(() async {
        try {
          final delay = _staggerMs(c.kind);
          if (delay > 0) {
            await Future<void>.delayed(Duration(milliseconds: delay));
          }
          if (winner.isCompleted || _disposed) return;
          final conn = await _dialAndHandshake(
            c.ip,
            c.port,
            sid,
            masterKey,
            isOfferer: isOfferer,
            timeoutMs: math.max(350, timeoutMs - delay),
          );
          if (conn != null) {
            if (!winner.isCompleted) {
              winner.complete(conn);
            } else if (_idleLanes.length < maxStandaloneLanes) {
              _idleLanes.addLast(conn);
            } else {
              conn.dispose();
            }
          }
        } finally {
          pending--;
          if (pending == 0 && !winner.isCompleted) {
            winner.complete(null);
          }
        }
      }());
    }

    try {
      return await winner.future.timeout(
        Duration(milliseconds: timeoutMs),
        onTimeout: () => null,
      );
    } catch (_) {
      return null;
    }
  }

  bool handleFileControlMessage(Map<String, dynamic> env) {
    final op = (env['op'] ?? '').toString();
    final bulk = env['bulk'];
    if (op == 'bulk_tcp_offer' && bulk is Map<String, dynamic>) {
      unawaited(_handleIncomingOffer(env['id']?.toString(), bulk));
      return true;
    }
    if (op == 'bulk_tcp_accept' && bulk is Map<String, dynamic>) {
      final rawCands = (bulk['cands'] as List<dynamic>?) ?? const [];
      final parsed = rawCands
          .whereType<Map<String, dynamic>>()
          .map(BulkTcpCandidate.fromJson)
          .whereType<BulkTcpCandidate>()
          .toList(growable: false);
      final pending = _pendingAccept;
      if (pending != null && !pending.isCompleted) {
        pending.complete(parsed);
      }
      return true;
    }
    return false;
  }

  Future<void> _handleIncomingOffer(
    String? reqId,
    Map<String, dynamic> bulk,
  ) async {
    if (_disposed) return;
    final sid = (bulk['sid'] ?? '').toString();
    final keyB64 = (bulk['key'] ?? '').toString();
    if (sid.isEmpty || keyB64.isEmpty) return;

    Uint8List key;
    try {
      key = Uint8List.fromList(base64Decode(keyB64));
      if (key.length != 32) return;
    } catch (_) {
      return;
    }

    final (listeners, localCands) = await _bindListeners();
    if (_disposed || listeners.isEmpty) {
      for (final l in listeners) {
        unawaited(l.close());
      }
      return;
    }
    _listeners.addAll(listeners);
    _listenIncoming(
      listeners,
      sid,
      key,
      isOfferer: false,
      serveIncomingSegments: true,
    );

    sendFileControl({
      'op': 'bulk_tcp_accept',
      if (reqId != null && reqId.isNotEmpty) 'id': reqId,
      'bulk': {
        'ver': 1,
        'sid': sid,
        'cands': [for (final c in localCands) c.toJson()],
      },
    });

    final rawCands = (bulk['cands'] as List<dynamic>?) ?? const [];
    final peerCands = rawCands
        .whereType<Map<String, dynamic>>()
        .map(BulkTcpCandidate.fromJson)
        .whereType<BulkTcpCandidate>()
        .toList(growable: false);

    if (peerCands.isNotEmpty) {
      unawaited(() async {
        await Future<void>.delayed(const Duration(milliseconds: 150));
        if (_disposed) return;
        final rev = await _raceCandidates(
          peerCands,
          sid,
          key,
          isOfferer: false,
          timeoutMs: 700,
        );
        if (rev != null) {
          await onIncomingLane(rev);
        }
      }());
    }
  }

  Future<AuxBulkTcpSecureConn?> acquireSenderLane(int workerIndex) async {
    if (_disposed || workerIndex >= desiredLaneCount) return null;

    while (_idleLanes.isNotEmpty) {
      final cached = _idleLanes.removeFirst();
      if (cached.isAlive) return cached;
      cached.dispose();
    }

    final nowMs = DateTime.now().millisecondsSinceEpoch;
    if (_failed && nowMs - _failedAtMs < 15000) return null;

    if (_negotiated &&
        _winningHost != null &&
        _winningPort > 0 &&
        _sid != null &&
        _masterKey != null) {
      return _dialAndHandshake(
        _winningHost!,
        _winningPort,
        _sid!,
        _masterKey!,
        isOfferer: true,
        timeoutMs: 650,
      );
    }

    if (_ensureGate != null) {
      await _ensureGate!.future;
      while (_idleLanes.isNotEmpty) {
        final cached = _idleLanes.removeFirst();
        if (cached.isAlive) return cached;
        cached.dispose();
      }
      if (_negotiated &&
          _winningHost != null &&
          _winningPort > 0 &&
          _sid != null &&
          _masterKey != null) {
        return _dialAndHandshake(
          _winningHost!,
          _winningPort,
          _sid!,
          _masterKey!,
          isOfferer: true,
          timeoutMs: 650,
        );
      }
      return null;
    }

    final gate = Completer<void>();
    _ensureGate = gate;
    try {
      final rand = math.Random.secure();
      final sid = List<int>.generate(
        8,
        (_) => rand.nextInt(256),
      ).map((b) => b.toRadixString(16).padLeft(2, '0')).join();
      final key = Uint8List.fromList(
        List<int>.generate(32, (_) => rand.nextInt(256)),
      );
      _sid = sid;
      _masterKey = key;

      final acceptComp = Completer<List<BulkTcpCandidate>?>();
      final firstLaneComp = Completer<AuxBulkTcpSecureConn?>();
      _pendingAccept = acceptComp;
      _firstAcceptedSenderLane = firstLaneComp;

      final (listeners, localCands) = await _bindListeners();
      _listeners.addAll(listeners);
      if (listeners.isNotEmpty) {
        _listenIncoming(
          listeners,
          sid,
          key,
          isOfferer: true,
          serveIncomingSegments: false,
        );
      }

      sendFileControl({
        'op': 'bulk_tcp_offer',
        'id': 'btcp_${DateTime.now().millisecondsSinceEpoch}',
        'bulk': {
          'ver': 1,
          'sid': sid,
          'key': base64Encode(key),
          'cands': [for (final c in localCands) c.toJson()],
        },
      });

      final peerCands = await acceptComp.future.timeout(
        const Duration(milliseconds: 450),
        onTimeout: () => null,
      );
      if (peerCands == null || peerCands.isEmpty) {
        _failed = true;
        _failedAtMs = DateTime.now().millisecondsSinceEpoch;
        return null;
      }

      final dialFuture = _raceCandidates(
        peerCands,
        sid,
        key,
        isOfferer: true,
        timeoutMs: 900,
      );
      final winConn = await Future.any<AuxBulkTcpSecureConn?>([
        dialFuture,
        firstLaneComp.future,
      ]);

      if (winConn == null) {
        _failed = true;
        _failedAtMs = DateTime.now().millisecondsSinceEpoch;
        return null;
      }

      _winningHost = winConn.remoteHost;
      _winningPort = winConn.remotePort;
      _negotiated = true;
      _failed = false;
      return winConn;
    } catch (_) {
      _failed = true;
      _failedAtMs = DateTime.now().millisecondsSinceEpoch;
      return null;
    } finally {
      _ensureGate = null;
      if (!gate.isCompleted) gate.complete();
    }
  }

  void returnSenderLane(AuxBulkTcpSecureConn conn) {
    if (!_disposed && conn.isAlive && _idleLanes.length < maxStandaloneLanes) {
      _idleLanes.addLast(conn);
    } else {
      conn.dispose();
    }
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    if (_pendingAccept != null && !_pendingAccept!.isCompleted) {
      _pendingAccept!.complete(null);
    }
    if (_firstAcceptedSenderLane != null &&
        !_firstAcceptedSenderLane!.isCompleted) {
      _firstAcceptedSenderLane!.complete(null);
    }
    for (final l in _listeners) {
      unawaited(l.close());
    }
    _listeners.clear();
    while (_idleLanes.isNotEmpty) {
      _idleLanes.removeFirst().dispose();
    }
    for (final conn in _allLanes) {
      conn.dispose();
    }
    _allLanes.clear();
  }
}
