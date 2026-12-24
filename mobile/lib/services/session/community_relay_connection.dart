import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../signaling/signaling_client.dart';

typedef OpenRelayRoute = Future<bool> Function(
  RelayFallbackEvent route,
  bool Function() cancelled,
  void Function() connectionLost,
);

/// Follows community relay v2 allocations while keeping the existing native transport and keys.
class CommunityRelayConnection {
  static const int recoveryTimeoutSeconds = 30;

  CommunityRelayConnection(
    this.signaling,
    this.open,
    this.closeSocket, {
    this.onExhausted,
  });
  final SignalingClient signaling;
  final OpenRelayRoute open;
  final void Function() closeSocket;
  final void Function()? onExhausted;
  final _initial = Completer<bool>();
  final _seen = <String>{};
  StreamSubscription<RelayFallbackEvent>? _subscription;
  StreamSubscription<RelayQueueStatus>? _queueSubscription;
  Timer? _deadline;
  Timer? _recoveryTimer;
  Timer? _recoveryDeadline;
  bool _queueDeadlineExtended = false;
  bool _wasConnected = false;
  bool _recovering = false;
  RelayFallbackEvent? _lastRoute;
  int _generation = 0;
  bool _closed = false;

  Future<bool> start(RelayFallbackEvent first) {
    final sid = first.sessionId.toUpperCase();
    _subscription = signaling.relayFallbackStream.listen((route) {
      if (route.sessionId.toUpperCase() == sid && route.channel == first.channel) {
        _switch(route);
      }
    });
    _queueSubscription = signaling.relayQueueStream.listen((queue) {
      if (queue.sessionId != sid ||
          queue.channel != first.channel ||
          _initial.isCompleted ||
          _queueDeadlineExtended) {
        return;
      }
      _queueDeadlineExtended = true;
      _deadline?.cancel();
      _deadline = Timer(
        const Duration(seconds: 135),
        () => close(external: false),
      );
    });
    _deadline = Timer(
      const Duration(seconds: 40),
      () => close(external: false),
    );
    _switch(signaling.latestRelayRoute(first));
    return _initial.future;
  }

  void _stopRecovery() {
    _recovering = false;
    _recoveryTimer?.cancel();
    _recoveryTimer = null;
    _recoveryDeadline?.cancel();
    _recoveryDeadline = null;
  }

  void _startRecovery(RelayFallbackEvent failedRoute) {
    if (_closed || _recovering) return;
    _recovering = true;
    _recoveryDeadline?.cancel();
    _recoveryDeadline = Timer(
      const Duration(seconds: recoveryTimeoutSeconds),
      () => close(external: false),
    );
    void requestReplacement() {
      if (_closed || !_recovering) return;
      if (signaling.state == SignalingConnectionState.connected) {
        signaling.sendRelayRouteStatus(failedRoute, 'failed');
        signaling.sendRelayFallback(
          sessionId: failedRoute.sessionId,
          channel: failedRoute.channel,
        );
      }
    }

    requestReplacement();
    _recoveryTimer?.cancel();
    _recoveryTimer = Timer.periodic(
      const Duration(milliseconds: 2500),
      (_) => requestReplacement(),
    );
  }

  void _switch(RelayFallbackEvent route) {
    if (_closed) return;
    if (route.unavailable) {
      if (_recovering) return;
      if (_wasConnected && _lastRoute != null) {
        _startRecovery(_lastRoute!);
        return;
      }
      close(external: false);
      return;
    }
    if (route.routeId.isEmpty || !_seen.add(route.routeId)) return;
    _lastRoute = route;
    _stopRecovery();
    final generation = ++_generation;
    closeSocket();
    bool cancelled() => _closed || _generation != generation;
    var lost = false;
    void failed() {
      if (cancelled() || lost) return;
      lost = true;
      signaling.sendRelayRouteStatus(route, 'failed');
      if (_wasConnected) {
        _startRecovery(route);
      }
    }

    unawaited(() async {
      final audio = route.channel == 'audio';
      final endpoint = Uri.tryParse(
        audio ? route.audioRelayPath : route.relayPath,
      );
      var ready = false;
      if (endpoint?.scheme == 'wss' && endpoint?.hasAuthority == true) {
        try {
          ready = await open(route, cancelled, failed);
        } catch (_) {}
      }
      if (cancelled()) return;
      if (!ready || lost) {
        failed();
        return;
      }
      _wasConnected = true;
      signaling.sendRelayRouteStatus(route, 'ready');
      _deadline?.cancel();
      if (!_initial.isCompleted) _initial.complete(true);
    }());
  }

  void close({bool external = true}) {
    if (_closed) return;
    _closed = true;
    _deadline?.cancel();
    _stopRecovery();
    unawaited(_subscription?.cancel());
    unawaited(_queueSubscription?.cancel());
    closeSocket();
    if (!_initial.isCompleted) _initial.complete(false);
    if (!external) {
      onExhausted?.call();
    }
  }
}

Future<WebSocket> openRelaySocket(Future<WebSocket> opening) async {
  var expired = false;
  try {
    return await opening
        .then((socket) {
          if (expired) {
            unawaited(socket.close().catchError((_) {}));
          } else {
            socket.pingInterval = const Duration(seconds: 12);
          }
          return socket;
        })
        .timeout(const Duration(seconds: 8));
  } finally {
    expired = true;
  }
}

Map<String, dynamic>? relayAdmissionHeaders(
  RelayFallbackEvent? route,
  String ticket,
) =>
    route == null ? null : {'Authorization': 'Bearer $ticket'};

Future<Stream<dynamic>> authenticateRelayNode(
  SignalingClient signaling,
  WebSocket socket,
  RelayFallbackEvent? route,
) async {
  if (route == null) return socket;
  final messages = StreamIterator<dynamic>(socket);
  try {
    if (!await messages.moveNext().timeout(const Duration(seconds: 5))) {
      throw const FormatException('Missing relay proof');
    }
    final raw = messages.current;
    if (raw is! String || raw.length > 512) {
      throw const FormatException('Invalid relay proof');
    }
    final message = jsonDecode(raw) as Map<String, dynamic>;
    final proof = message['proof'];
    if (message['type'] != 'relay_auth_challenge' ||
        message['routeId'] != route.routeId ||
        proof is! String ||
        !RegExp(r'^[0-9a-f]{64}$').hasMatch(proof) ||
        !await signaling.verifyRelayProof(route, proof)) {
      throw const FormatException('Relay proof rejected');
    }
  } catch (_) {
    unawaited(socket.close().catchError((_) {}));
    await messages.cancel();
    rethrow;
  }

  Stream<dynamic> remaining() async* {
    try {
      while (await messages.moveNext()) {
        yield messages.current;
      }
    } finally {
      await messages.cancel();
    }
  }

  return remaining();
}
