import 'dart:convert';
import 'dart:ffi';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import '../../core/models/host_status.dart';
import '../../core/models/osmium_settings.dart';
import 'native_bindings.dart';

class NativeKeyPair {
  NativeKeyPair({required this.handle, required this.publicKeySpkiDer});

  final Pointer<Void> handle;
  final Uint8List publicKeySpkiDer;

  String get publicKeyBase64 => base64Encode(publicKeySpkiDer);
}

class DerivedSessionMaterial {
  const DerivedSessionMaterial({
    required this.aesKey32,
    required this.authTag32,
  });

  final Uint8List aesKey32;
  final Uint8List authTag32;

  String get authTagBase64 => base64Encode(authTag32);
}

class TransportCreationResult {
  const TransportCreationResult({
    required this.handle,
    required this.candidatesJson,
  });

  final Pointer<Void> handle;
  final String candidatesJson;
}

class P2PConnectResult {
  const P2PConnectResult({
    required this.success,
    required this.route,
    required this.endpoint,
  });

  final bool success;
  final int route;
  final String endpoint;
}

class NativeEngineEvent {
  const NativeEngineEvent({
    required this.type,
    required this.flags,
    required this.payload,
  });

  final int type;
  final int flags;
  final Uint8List payload;
}

class OsmiumEngine {
  OsmiumEngine() : _bindings = NativeBindings.tryLoad();

  final NativeBindings? _bindings;

  // Reusable native scratch buffers eliminate tens of thousands of calloc/free
  // calls per second during high-speed file transfers & relay batching.
  Pointer<OsmiumMobileEventStruct>? _pollEventStruct;
  Pointer<Uint8>? _pollEventBuf;
  int _pollEventBufCap = 0;
  Pointer<Uint8>? _auxSendBuf;
  int _auxSendBufCap = 0;
  Pointer<Uint8>? _relayBatchBuf;
  int _relayBatchBufCap = 0;
  Pointer<Uint8>? _relayOutBuf;
  int _relayOutBufCap = 0;
  Pointer<Int32>? _relayOutDrop;

  Pointer<Uint8> _ensurePollEventBuf(int needed) {
    if (_pollEventBuf != null && _pollEventBufCap >= needed) {
      return _pollEventBuf!;
    }
    if (_pollEventBuf != null) calloc.free(_pollEventBuf!);
    final cap = math.max(needed, 36864);
    _pollEventBuf = calloc<Uint8>(cap);
    _pollEventBufCap = cap;
    return _pollEventBuf!;
  }

  Pointer<Uint8> _ensureAuxSendBuf(int needed) {
    if (_auxSendBuf != null && _auxSendBufCap >= needed) {
      return _auxSendBuf!;
    }
    if (_auxSendBuf != null) calloc.free(_auxSendBuf!);
    final cap = math.max(needed, 36864);
    _auxSendBuf = calloc<Uint8>(cap);
    _auxSendBufCap = cap;
    return _auxSendBuf!;
  }

  Pointer<Uint8> _ensureRelayBatchBuf(int needed) {
    if (_relayBatchBuf != null && _relayBatchBufCap >= needed) {
      return _relayBatchBuf!;
    }
    if (_relayBatchBuf != null) calloc.free(_relayBatchBuf!);
    final cap = math.max(needed, 65536);
    _relayBatchBuf = calloc<Uint8>(cap);
    _relayBatchBufCap = cap;
    return _relayBatchBuf!;
  }

  Pointer<Uint8> _ensureRelayOutBuf(int needed) {
    if (_relayOutBuf != null && _relayOutBufCap >= needed) {
      return _relayOutBuf!;
    }
    if (_relayOutBuf != null) calloc.free(_relayOutBuf!);
    final cap = math.max(needed, 36864);
    _relayOutBuf = calloc<Uint8>(cap);
    _relayOutBufCap = cap;
    return _relayOutBuf!;
  }

  bool get isAvailable => _bindings != null;

  NativeKeyPair? generateKeyPair() {
    final b = _bindings;
    if (b == null) return null;

    final pubBuf = calloc<Uint8>(256);
    final pubLen = calloc<Int32>()..value = 256;
    final outHandle = calloc<Pointer<Void>>();
    try {
      final ok = b.generateKeyPair(pubBuf, pubLen, outHandle);
      if (ok == 0 || outHandle.value == nullptr) return null;
      final len = pubLen.value;
      final bytes = Uint8List.fromList(pubBuf.asTypedList(len));
      return NativeKeyPair(handle: outHandle.value, publicKeySpkiDer: bytes);
    } finally {
      calloc.free(pubBuf);
      calloc.free(pubLen);
      calloc.free(outHandle);
    }
  }

  DerivedSessionMaterial? deriveSessionMaterial({
    required Pointer<Void> keyHandle,
    required Uint8List peerPubSpkiDer,
    required Uint8List sessionToken16,
    required Uint8List challengeNonce,
    required String accessCode,
  }) {
    final b = _bindings;
    if (b == null || keyHandle == nullptr) return null;

    final peerPtr = calloc<Uint8>(peerPubSpkiDer.length);
    final tokenPtr = calloc<Uint8>(16);
    final noncePtr = calloc<Uint8>(challengeNonce.length);
    final codePtr = accessCode.toNativeUtf8();
    final aesOut = calloc<Uint8>(32);
    final tagOut = calloc<Uint8>(32);

    try {
      peerPtr.asTypedList(peerPubSpkiDer.length).setAll(0, peerPubSpkiDer);
      tokenPtr.asTypedList(16).setAll(0, sessionToken16.take(16));
      noncePtr.asTypedList(challengeNonce.length).setAll(0, challengeNonce);

      final ok = b.deriveSessionMaterial(
        keyHandle,
        peerPtr,
        peerPubSpkiDer.length,
        tokenPtr,
        noncePtr,
        challengeNonce.length,
        codePtr,
        aesOut,
        tagOut,
      );
      if (ok == 0) return null;
      return DerivedSessionMaterial(
        aesKey32: Uint8List.fromList(aesOut.asTypedList(32)),
        authTag32: Uint8List.fromList(tagOut.asTypedList(32)),
      );
    } finally {
      calloc.free(peerPtr);
      calloc.free(tokenPtr);
      calloc.free(noncePtr);
      calloc.free(codePtr);
      calloc.free(aesOut);
      calloc.free(tagOut);
    }
  }

  void destroyKeyPair(Pointer<Void>? handle) {
    if (handle == null || handle == nullptr) return;
    _bindings?.destroyKeyPair(handle);
  }

  Uint8List? deriveAudioKey(Uint8List aesKey32) {
    final b = _bindings;
    if (b == null || aesKey32.length < 32) return null;
    final inPtr = calloc<Uint8>(32);
    final outPtr = calloc<Uint8>(32);
    try {
      inPtr.asTypedList(32).setAll(0, aesKey32.take(32));
      if (b.deriveAudioKey(inPtr, outPtr) == 0) return null;
      return Uint8List.fromList(outPtr.asTypedList(32));
    } finally {
      calloc.free(inPtr);
      calloc.free(outPtr);
    }
  }

  TransportCreationResult? createTransport({
    required String? stunHost,
    required int stunPort,
    bool preferTailscale = true,
  }) {
    final b = _bindings;
    if (b == null) return null;

    final hostPtr = stunHost?.toNativeUtf8() ?? nullptr;
    final outTransport = calloc<Pointer<Void>>();
    final jsonBuf = calloc<Uint8>(16384);
    try {
      final ex = b.createTransportEx;
      final ok = ex != null
          ? ex(
              hostPtr,
              stunPort,
              preferTailscale ? 1 : 0,
              outTransport,
              jsonBuf.cast<Utf8>(),
              16384,
            )
          : b.createTransport(
              hostPtr,
              stunPort,
              outTransport,
              jsonBuf.cast<Utf8>(),
              16384,
            );
      if (ok == 0 || outTransport.value == nullptr) return null;
      final jsonStr = jsonBuf.cast<Utf8>().toDartString();
      return TransportCreationResult(
        handle: outTransport.value,
        candidatesJson: jsonStr,
      );
    } finally {
      if (hostPtr != nullptr) calloc.free(hostPtr);
      calloc.free(outTransport);
      calloc.free(jsonBuf);
    }
  }

  String? refreshCandidates(Pointer<Void> transport) {
    final b = _bindings;
    final refresh = b?.refreshCandidates;
    if (b == null || refresh == null || transport == nullptr) return null;
    final jsonBuf = calloc<Uint8>(16384);
    try {
      if (refresh(transport, jsonBuf.cast<Utf8>(), 16384) == 0) return null;
      return jsonBuf.cast<Utf8>().toDartString();
    } finally {
      calloc.free(jsonBuf);
    }
  }

  P2PConnectResult connectPeerP2P({
    required Pointer<Void> transport,
    required Uint8List sessionToken16,
    required String peerCandidatesJson,
    int timeoutMs = 4500,
  }) {
    final b = _bindings;
    if (b == null || transport == nullptr) {
      return const P2PConnectResult(success: false, route: 0, endpoint: '');
    }

    final tokenPtr = calloc<Uint8>(16);
    final candPtr = peerCandidatesJson.toNativeUtf8();
    final outRoute = calloc<Int32>();
    final outEp = calloc<Uint8>(256);
    try {
      tokenPtr.asTypedList(16).setAll(0, sessionToken16.take(16));
      final ok = b.connectPeerP2P(
        transport,
        tokenPtr,
        candPtr,
        timeoutMs,
        outRoute,
        outEp.cast<Utf8>(),
        256,
      );
      return P2PConnectResult(
        success: ok != 0,
        route: outRoute.value,
        endpoint: outEp.cast<Utf8>().toDartString(),
      );
    } finally {
      calloc.free(tokenPtr);
      calloc.free(candPtr);
      calloc.free(outRoute);
      calloc.free(outEp);
    }
  }

  bool enableRelay({
    required Pointer<Void> transport,
    required Uint8List sessionToken16,
    String label = 'wss-relay',
  }) {
    final b = _bindings;
    if (b == null || transport == nullptr) return false;
    final tokenPtr = calloc<Uint8>(16);
    final labelPtr = label.toNativeUtf8();
    try {
      tokenPtr.asTypedList(16).setAll(0, sessionToken16.take(16));
      return b.enableRelay(transport, tokenPtr, labelPtr) != 0;
    } finally {
      calloc.free(tokenPtr);
      calloc.free(labelPtr);
    }
  }

  bool pushRelayBatch(Pointer<Void> transport, Uint8List bytes) {
    final b = _bindings;
    if (b == null || transport == nullptr || bytes.isEmpty) return false;
    final ptr = _ensureRelayBatchBuf(bytes.length);
    ptr.asTypedList(bytes.length).setAll(0, bytes);
    return b.pushRelayBatch(transport, ptr, bytes.length) != 0;
  }

  Uint8List? pollRelayOutgoing(Pointer<Void> transport) {
    final b = _bindings;
    if (b == null || transport == nullptr) return null;
    // Native returns -len (without popping) when the head packet is larger
    // than the supplied buffer. Grow once and retry so large clipboard/aux
    // packets cannot permanently stall the relay send queue.
    _relayOutDrop ??= calloc<Int32>();
    var buf = _ensureRelayOutBuf(36864);
    for (var attempt = 0; attempt < 2; attempt++) {
      final n = b.pollRelayOutgoing(
        transport,
        buf,
        _relayOutBufCap,
        _relayOutDrop!,
      );
      if (n > 0) {
        return Uint8List.fromList(buf.asTypedList(n));
      }
      if (n == 0) return null;
      final required = -n;
      if (required <= _relayOutBufCap) return null;
      buf = _ensureRelayOutBuf(required);
    }
    return null;
  }

  void configureTransportCrypto({
    required Pointer<Void> transport,
    required Uint8List aesKey32,
    required bool enabled,
  }) {
    final b = _bindings;
    if (b == null || transport == nullptr) return;
    final keyPtr = calloc<Uint8>(32);
    try {
      keyPtr.asTypedList(32).setAll(0, aesKey32.take(32));
      b.setTransportKey(transport, keyPtr);
      b.setTransportEncryption(transport, enabled ? 1 : 0);
    } finally {
      calloc.free(keyPtr);
    }
  }

  void setTransportKcpEnabled({
    required Pointer<Void> transport,
    required bool enabled,
  }) {
    final b = _bindings;
    if (b == null || transport == nullptr) return;
    b.setTransportKcpEnabled(transport, enabled ? 1 : 0);
  }

  /// Returns the native status (1 = accepted, 0 = timed out, -1 = rejected by
  /// host) plus the host-supplied error text. Matches Windows
  /// `Osmium_AuthenticateClient`, which retries over the relay on timeout but
  /// not on an explicit rejection.
  (int, String) authenticateClient({
    required Pointer<Void> transport,
    required Uint8List authTag32,
    required OsmiumSettings settings,
    int timeoutMs = 6000,
  }) {
    final b = _bindings;
    if (b == null || transport == nullptr) return (0, '引擎未就绪');
    final tagPtr = calloc<Uint8>(32);
    final cfgPtr = _allocConfig(settings);
    final errBuf = calloc<Uint8>(512);
    try {
      tagPtr.asTypedList(32).setAll(0, authTag32.take(32));
      final status = b.authenticateClient(
        transport,
        tagPtr,
        cfgPtr,
        timeoutMs,
        errBuf.cast<Utf8>(),
        512,
      );
      return (status, errBuf.cast<Utf8>().toDartString());
    } finally {
      calloc.free(tagPtr);
      calloc.free(cfgPtr);
      calloc.free(errBuf);
    }
  }

  void closeTransport(Pointer<Void>? transport) {
    if (transport == null || transport == nullptr) return;
    _bindings?.closeTransport?.call(transport);
  }

  void destroyTransport(Pointer<Void>? transport) {
    if (transport == null || transport == nullptr) return;
    _bindings?.destroyTransport(transport);
  }

  Pointer<Void>? startSession({
    required Pointer<Void> transport,
    required int surfaceHandleId,
    required OsmiumSettings settings,
  }) {
    final b = _bindings;
    if (b == null || transport == nullptr) return null;
    final cfgPtr = _allocConfig(settings);
    final outSession = calloc<Pointer<Void>>();
    try {
      final ok = b.startSession(transport, surfaceHandleId, cfgPtr, outSession);
      if (ok == 0 || outSession.value == nullptr) return null;
      return outSession.value;
    } finally {
      calloc.free(cfgPtr);
      calloc.free(outSession);
    }
  }

  void stopSession(Pointer<Void>? session) {
    if (session == null || session == nullptr) return;
    _bindings?.stopSession(session);
  }

  void setBackgroundPaused(Pointer<Void>? session, bool paused) {
    if (session == null || session == nullptr) return;
    _bindings?.setBackgroundPaused?.call(session, paused ? 1 : 0);
  }

  void notifyNetworkChanged(Pointer<Void>? session) {
    if (session == null || session == nullptr) return;
    _bindings?.notifyNetworkChanged?.call(session);
  }

  void releaseHeldInput(Pointer<Void>? session, {bool includeKeys = true}) {
    if (session == null || session == nullptr) return;
    _bindings?.releaseHeldInput?.call(session, includeKeys ? 1 : 0);
  }

  void emergencyDisconnectAll() {
    _bindings?.emergencyDisconnectAll?.call();
  }

  bool attachAudioTransport({
    required Pointer<Void>? session,
    required Pointer<Void>? audioTransport,
  }) {
    final b = _bindings;
    if (b == null ||
        session == null ||
        session == nullptr ||
        audioTransport == null ||
        audioTransport == nullptr) {
      return false;
    }
    return b.attachAudioTransport(session, audioTransport) != 0;
  }

  void updateSurface(Pointer<Void>? session, int surfaceHandleId) {
    if (session == null || session == nullptr) return;
    _bindings?.updateSurface(session, surfaceHandleId);
  }

  SessionStatsSnapshot getStats(Pointer<Void>? session) {
    final b = _bindings;
    if (b == null || session == null || session == nullptr) {
      return const SessionStatsSnapshot();
    }
    final s = calloc<OsmiumMobileStatsStruct>();
    try {
      if (b.getStats(session, s) == 0) return const SessionStatsSnapshot();
      final r = s.ref;
      return SessionStatsSnapshot(
        fps: r.fps,
        rttMs: r.rttMs,
        bitrateKbps: r.bitrateKbps,
        packetLossPercent: r.packetLossPercentX100 / 100.0,
        decodeTimeMs: r.decodeTimeUs / 1000.0,
        videoWidth: r.videoWidth,
        videoHeight: r.videoHeight,
        codecId: r.codecId,
        colorFlags: r.colorFlags,
        transportRoute: r.transportRoute,
        receivedFrames: r.receivedFrames,
        droppedFrames: r.droppedFrames,
        firstFrameRendered: r.firstFrameRendered != 0,
        sessionActive: r.sessionActive != 0,
        pendingInputCount: r.pendingInputCount,
        lastInputAckAgeMs: r.lastInputAckAgeMs,
        inputActionsSubmitted: r.inputActionsSubmitted,
        inputActionsAcked: r.inputActionsAcked,
        surfaceBufferWidth: r.surfaceBufferWidth,
        surfaceBufferHeight: r.surfaceBufferHeight,
        cropLeft: r.cropLeft,
        cropTop: r.cropTop,
        cropWidth: r.cropWidth,
        cropHeight: r.cropHeight,
      );
    } finally {
      calloc.free(s);
    }
  }

  NativeEngineEvent? pollEvent(Pointer<Void>? session) {
    final b = _bindings;
    if (b == null || session == null || session == nullptr) return null;

    final ev = _pollEventStruct ??= calloc<OsmiumMobileEventStruct>();
    var buf = _ensurePollEventBuf(36864);
    var res = b.pollEvent(session, ev, buf, _pollEventBufCap);
    if (res == -1 &&
        ev.ref.payloadLen > _pollEventBufCap &&
        ev.ref.payloadLen <= 2 * 1024 * 1024) {
      buf = _ensurePollEventBuf(ev.ref.payloadLen);
      res = b.pollEvent(session, ev, buf, _pollEventBufCap);
    }
    if (res <= 0) return null;
    final len = ev.ref.payloadLen.clamp(0, _pollEventBufCap);
    return NativeEngineEvent(
      type: ev.ref.type,
      flags: ev.ref.flags,
      payload: len > 0
          ? Uint8List.fromList(buf.asTypedList(len))
          : Uint8List(0),
    );
  }

  void sendMouseMove(
    Pointer<Void>? session, {
    required bool absolute,
    required double x,
    required double y,
    bool reliable = false,
  }) {
    if (session == null || session == nullptr) return;
    final mode = absolute ? (reliable ? 2 : 1) : 0;
    _bindings?.sendMouseMove(session, mode, x, y);
  }

  void sendMouseButton(
    Pointer<Void>? session, {
    required int button,
    required bool isDown,
  }) {
    if (session == null || session == nullptr) return;
    _bindings?.sendMouseButton(session, button, isDown ? 1 : 0);
  }

  void sendMouseWheel(
    Pointer<Void>? session, {
    required int dx,
    required int dy,
  }) {
    if (session == null || session == nullptr) return;
    _bindings?.sendMouseWheel(session, dx, dy);
  }

  /// Sends one touch frame: every contact on the screen, plus those lifted
  /// since the last frame.
  void sendTouch(
    Pointer<Void>? session, {
    required int seq,
    required List<TouchContact> contacts,
  }) {
    final b = _bindings;
    if (b == null || session == null || session == nullptr) return;
    final count = math.min(contacts.length, TouchContact.maxContacts);
    final buf = _touchBuf ??= calloc<Uint8>(
      TouchContact.maxContacts * TouchContact.byteSize,
    );
    final data = ByteData.sublistView(
      buf.asTypedList(TouchContact.maxContacts * TouchContact.byteSize),
    );
    for (var i = 0; i < count; i++) {
      final c = contacts[i];
      final o = i * TouchContact.byteSize;
      data
        ..setUint8(o, c.id)
        ..setUint8(o + 1, c.phase.index + 1)
        ..setUint16(o + 2, 0, Endian.little)
        ..setFloat32(o + 4, c.x.clamp(0.0, 1.0), Endian.little)
        ..setFloat32(o + 8, c.y.clamp(0.0, 1.0), Endian.little);
    }
    b.sendTouch(session, seq & 0xFFFF, buf, count);
  }

  Pointer<Uint8>? _touchBuf;

  void sendKey(
    Pointer<Void>? session, {
    required int vk,
    required int scan,
    required bool isDown,
    bool isExtended = false,
  }) {
    if (session == null || session == nullptr) return;
    _bindings?.sendKey(session, vk, scan, isDown ? 1 : 0, isExtended ? 1 : 0);
  }

  void sendUnicodeText(Pointer<Void>? session, String text) {
    if (session == null || session == nullptr || text.isEmpty) return;
    final bytes = utf8.encode(text);
    final ptr = calloc<Uint8>(bytes.length + 1);
    try {
      ptr.asTypedList(bytes.length).setAll(0, bytes);
      ptr[bytes.length] = 0;
      _bindings?.sendUnicodeText(session, ptr.cast<Utf8>(), bytes.length);
    } finally {
      calloc.free(ptr);
    }
  }

  void sendGamepad(
    Pointer<Void>? session, {
    required int controllerIndex,
    required bool connected,
    required int buttonsMask,
    required int leftTrigger,
    required int rightTrigger,
    required int leftThumbX,
    required int leftThumbY,
    required int rightThumbX,
    required int rightThumbY,
  }) {
    if (session == null || session == nullptr) return;
    final gp = calloc<OsmiumMobileGamepadStateStruct>();
    try {
      gp.ref
        ..controllerIndex = controllerIndex
        ..connected = connected ? 1 : 0
        ..buttonsMask = buttonsMask
        ..leftTrigger = leftTrigger
        ..rightTrigger = rightTrigger
        ..leftThumbX = leftThumbX
        ..leftThumbY = leftThumbY
        ..rightThumbX = rightThumbX
        ..rightThumbY = rightThumbY;
      _bindings?.sendGamepad(session, gp);
    } finally {
      calloc.free(gp);
    }
  }

  void switchDisplay(Pointer<Void>? session, int displayIndex) {
    if (session == null || session == nullptr) return;
    _bindings?.switchDisplay(session, displayIndex);
  }

  void configureVirtualDisplay(
    Pointer<Void>? session, {
    required bool enabled,
    required int width,
    required int height,
    required int fps,
    required int dpiPercent,
    required int orientation,
    int projectionMode = 0,
    bool? makePrimary,
  }) {
    if (session == null || session == nullptr) return;
    final int packedFlags;
    if (!enabled) {
      packedFlags = 0;
    } else if (makePrimary == false) {
      packedFlags = VirtualDisplayProjectionModes.packMakePrimaryFlags(
        VirtualDisplayProjectionModes.extendSecondary,
      );
    } else {
      packedFlags = VirtualDisplayProjectionModes.packMakePrimaryFlags(
        projectionMode,
      );
    }
    _bindings?.configureVirtualDisplay?.call(
      session,
      enabled ? 1 : 0,
      packedFlags,
      width,
      height,
      fps,
      dpiPercent,
      orientation,
    );
  }

  void updateVideoParams(
    Pointer<Void>? session, {
    required int width,
    required int height,
    required int fps,
    required int bitrateKbps,
    required bool hdr,
    required bool yuv444,
  }) {
    if (session == null || session == nullptr) return;
    _bindings?.updateVideoParams(
      session,
      width,
      height,
      fps,
      bitrateKbps,
      hdr ? 1 : 0,
      yuv444 ? 1 : 0,
    );
  }

  void setMouseMode(
    Pointer<Void>? session, {
    required int mouseMode,
    required bool hideHostCursor,
  }) {
    if (session == null || session == nullptr) return;
    _bindings?.setMouseMode(session, mouseMode, hideHostCursor ? 1 : 0);
  }

  void setAudioMute(Pointer<Void>? session, bool muted) {
    if (session == null || session == nullptr) return;
    _bindings?.setAudioMute(session, muted ? 1 : 0);
  }

  void setVirtualAudio(
    Pointer<Void>? session, {
    required bool virtualSpeaker,
    required bool virtualMic,
  }) {
    if (session == null || session == nullptr) return;
    _bindings?.setVirtualAudio(
      session,
      virtualSpeaker ? 1 : 0,
      virtualMic ? 1 : 0,
    );
  }

  bool setMicCaptureEnabled(Pointer<Void>? session, bool enabled) {
    if (session == null || session == nullptr) return false;
    final fn = _bindings?.setMicCaptureEnabled;
    if (fn == null) return false;
    return fn(session, enabled ? 1 : 0) != 0;
  }

  void setTextFocusTracking(Pointer<Void>? session, bool enabled) {
    if (session == null || session == nullptr) return;
    _bindings?.setTextFocusTracking(session, enabled ? 1 : 0);
  }

  void sendSystemAction(Pointer<Void>? session, int action) {
    if (session == null || session == nullptr) return;
    _bindings?.sendSystemAction(session, action);
  }

  void requestIdr(Pointer<Void>? session) {
    if (session == null || session == nullptr) return;
    _bindings?.requestIdr(session);
  }

  bool sendAuxData(Pointer<Void>? session, Uint8List data) {
    if (session == null || session == nullptr || data.isEmpty) return false;
    final ptr = _ensureAuxSendBuf(data.length);
    ptr.asTypedList(data.length).setAll(0, data);
    return (_bindings?.sendAuxData(session, ptr, data.length) ?? 0) != 0;
  }

  // ---------------------------------------------------------------------------
  // Android Host Mode (PC -> Phone / Phone -> Phone)
  // ---------------------------------------------------------------------------

  bool get isHostModeSupported =>
      _bindings?.startHostSession != null &&
      _bindings?.deriveHostSessionMaterial != null &&
      _bindings?.setTransportRole != null;

  DerivedSessionMaterial? deriveHostSessionMaterial({
    required Pointer<Void> keyHandle,
    required Uint8List clientPubSpkiDer,
    required Uint8List sessionToken16,
    required Uint8List challengeNonce,
    required String accessCode,
  }) {
    final fn = _bindings?.deriveHostSessionMaterial;
    if (fn == null || keyHandle == nullptr) return null;

    final peerPtr = calloc<Uint8>(clientPubSpkiDer.length);
    final tokenPtr = calloc<Uint8>(16);
    final noncePtr = calloc<Uint8>(challengeNonce.length);
    final codePtr = accessCode.toNativeUtf8();
    final aesOut = calloc<Uint8>(32);
    final tagOut = calloc<Uint8>(32);

    try {
      peerPtr.asTypedList(clientPubSpkiDer.length).setAll(0, clientPubSpkiDer);
      tokenPtr.asTypedList(16).setAll(0, sessionToken16.take(16));
      noncePtr.asTypedList(challengeNonce.length).setAll(0, challengeNonce);

      final ok = fn(
        keyHandle,
        peerPtr,
        clientPubSpkiDer.length,
        tokenPtr,
        noncePtr,
        challengeNonce.length,
        codePtr,
        aesOut,
        tagOut,
      );
      if (ok == 0) return null;
      return DerivedSessionMaterial(
        aesKey32: Uint8List.fromList(aesOut.asTypedList(32)),
        authTag32: Uint8List.fromList(tagOut.asTypedList(32)),
      );
    } finally {
      calloc.free(peerPtr);
      calloc.free(tokenPtr);
      calloc.free(noncePtr);
      calloc.free(codePtr);
      calloc.free(aesOut);
      calloc.free(tagOut);
    }
  }

  bool setTransportRole(Pointer<Void> transport, int role) {
    final fn = _bindings?.setTransportRole;
    if (fn == null || transport == nullptr) return false;
    return fn(transport, role) != 0;
  }

  Pointer<Void>? startHostSession({
    required Pointer<Void> transport,
    required Uint8List expectedAuthTag32,
    required int screenWidth,
    required int screenHeight,
    int targetFps = 30,
  }) {
    final fn = _bindings?.startHostSession;
    if (fn == null || transport == nullptr || expectedAuthTag32.length < 32) {
      return null;
    }
    final tagPtr = calloc<Uint8>(32);
    try {
      tagPtr.asTypedList(32).setAll(0, expectedAuthTag32.take(32));
      final handle = fn(
        transport,
        tagPtr,
        screenWidth,
        screenHeight,
        targetFps,
      );
      return handle == nullptr ? null : handle;
    } finally {
      calloc.free(tagPtr);
    }
  }

  void stopHostSession(Pointer<Void>? hostSession) {
    if (hostSession == null || hostSession == nullptr) return;
    _bindings?.stopHostSession?.call(hostSession);
  }

  NativeEngineEvent? pollHostEvent(Pointer<Void>? hostSession) {
    final fn = _bindings?.pollHostEvent;
    if (fn == null || hostSession == null || hostSession == nullptr) {
      return null;
    }
    final ev = _pollEventStruct ??= calloc<OsmiumMobileEventStruct>();
    var buf = _ensurePollEventBuf(36864);
    var res = fn(hostSession, ev, buf, _pollEventBufCap);
    if (res == -1 &&
        ev.ref.payloadLen > _pollEventBufCap &&
        ev.ref.payloadLen <= 2 * 1024 * 1024) {
      buf = _ensurePollEventBuf(ev.ref.payloadLen);
      res = fn(hostSession, ev, buf, _pollEventBufCap);
    }
    if (res <= 0) return null;
    final len = ev.ref.payloadLen.clamp(0, _pollEventBufCap);
    return NativeEngineEvent(
      type: ev.ref.type,
      flags: ev.ref.flags,
      payload: len > 0
          ? Uint8List.fromList(buf.asTypedList(len))
          : Uint8List(0),
    );
  }

  bool hostSendH264({
    required Pointer<Void> hostSession,
    required Uint8List data,
    required int width,
    required int height,
    required int flags,
    required int captureTimeUs,
  }) {
    final fn = _bindings?.hostSendH264;
    if (fn == null || hostSession == nullptr || data.isEmpty) return false;
    final ptr = _ensureAuxSendBuf(data.length);
    ptr.asTypedList(data.length).setAll(0, data);
    return fn(hostSession, ptr, data.length, width, height, flags, captureTimeUs) != 0;
  }

  Pointer<OsmiumMobileClientConfigStruct> _allocConfig(OsmiumSettings s) {
    final ptr = calloc<OsmiumMobileClientConfigStruct>();
    ptr.ref
      ..desiredWidth = s.desiredWidth
      ..desiredHeight = s.desiredHeight
      ..desiredFps = s.desiredFps
      ..desiredBitrateKbps = s.streamBitrateKbps
      ..codecPreference = s.codecPref.index
      ..enableHdr = s.enableHdr ? 1 : 0
      ..enableYuv444 = s.enableYuv444 ? 1 : 0
      ..enableAudio = s.enableAudio ? 1 : 0
      ..mouseMode =
          0; // 0 = Absolute (used by both DirectTouch & virtual cursor mapping)
    return ptr;
  }
}
