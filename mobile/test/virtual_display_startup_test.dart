import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:osmium_mobile/core/models/host_status.dart';
import 'package:osmium_mobile/core/models/osmium_settings.dart';
import 'package:osmium_mobile/services/engine/osmium_engine.dart';
import 'package:osmium_mobile/services/engine/platform_bridge.dart';
import 'package:osmium_mobile/services/session/remote_session_controller.dart';
import 'package:osmium_mobile/services/signaling/signaling_client.dart';

class _FakeEngine extends OsmiumEngine {
  final List<NativeEngineEvent> queuedEvents = <NativeEngineEvent>[];
  final List<Map<String, Object?>> vddCalls = <Map<String, Object?>>[];
  final List<int> updateSurfaceCalls = <int>[];
  int requestIdrCalls = 0;

  @override
  NativeEngineEvent? pollEvent(Pointer<Void>? session) {
    if (queuedEvents.isEmpty) return null;
    return queuedEvents.removeAt(0);
  }

  @override
  SessionStatsSnapshot getStats(Pointer<Void>? session) =>
      const SessionStatsSnapshot();

  @override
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
    vddCalls.add({
      'enabled': enabled,
      'width': width,
      'height': height,
      'fps': fps,
      'dpiPercent': dpiPercent,
      'orientation': orientation,
      'projectionMode': projectionMode,
      'makePrimary': makePrimary ?? (projectionMode != 3),
    });
  }

  @override
  void updateSurface(Pointer<Void>? session, int surfaceHandleId) {
    updateSurfaceCalls.add(surfaceHandleId);
  }

  @override
  void requestIdr(Pointer<Void>? session) {
    requestIdrCalls += 1;
  }

  @override
  bool sendAuxData(Pointer<Void>? session, Uint8List data) => true;

  @override
  void stopSession(Pointer<Void>? session) {}
}

class _FakePlatformBridge extends PlatformBridge {
  final StreamController<NativeInputEvent> inputController =
      StreamController<NativeInputEvent>.broadcast();
  final List<(int, int)> resizeCalls = <(int, int)>[];

  @override
  Stream<NativeInputEvent> get events => inputController.stream;

  @override
  Future<void> resizeSurface({required int width, required int height}) async {
    resizeCalls.add((width, height));
  }

  Future<void> close() => inputController.close();
}

NativeEngineEvent _hostStatusEvent(Map<String, dynamic> statusMap) {
  return NativeEngineEvent(
    type: 2,
    flags: 0,
    payload: Uint8List.fromList(utf8.encode(jsonEncode(statusMap))),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    const pathProviderChannel = MethodChannel('plugins.flutter.io/path_provider');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(pathProviderChannel, (call) async {
          return Directory.systemTemp.path;
        });
  });

  test(
    'Triggers virtual display immediately on HostStatusJson without waiting for FirstFrameRendered',
    () async {
      final engine = _FakeEngine();
      final bridge = _FakePlatformBridge();
      final ctrl = RemoteSessionController(
        engine: engine,
        platformBridge: bridge,
        signaling: SignalingClient(),
        initialSettings: const OsmiumSettings(
          enableVirtualDisplay: true,
          virtualDisplayMatchDeviceScreen: false,
          desiredWidth: 2400,
          desiredHeight: 1080,
          virtualDisplayDpiPercent: 150,
          screenOrientationMode: 2,
        ),
      );
      ctrl.attachTestSessionHandleForTest(Pointer<Void>.fromAddress(0x1001));

      // Push HostStatusJson ONLY (no FirstFrameRendered event 1!).
      engine.queuedEvents.add(
        _hostStatusEvent({
          'hasVirtualDisplayDriver': true,
          'virtualDisplayActive': false,
          'nativeWidth': 1920,
          'nativeHeight': 1080,
          'streamWidth': 1920,
          'streamHeight': 1080,
        }),
      );

      await Future<void>.delayed(const Duration(milliseconds: 30));

      expect(ctrl.hasReceivedFirstFrame, isFalse);
      expect(engine.vddCalls.length, 1);
      expect(engine.vddCalls.first['enabled'], isTrue);
      expect(engine.vddCalls.first['width'], 2400);
      expect(engine.vddCalls.first['height'], 1080);
      expect(engine.vddCalls.first['dpiPercent'], 150);

      // Subsequent HostStatusJson acknowledging activation must NOT re-trigger
      // and must cleanly complete the pending virtual display timeout timer.
      engine.queuedEvents.add(
        _hostStatusEvent({
          'hasVirtualDisplayDriver': true,
          'virtualDisplayActive': true,
          'nativeWidth': 2400,
          'nativeHeight': 1080,
          'streamWidth': 2400,
          'streamHeight': 1080,
          'virtualDisplayDpiPercent': 150,
          'virtualDisplayOrientation': 0,
          'lastAction': 'VIRTUAL_DISPLAY_ACTIVE',
          'lastActionSeq': 1,
        }),
      );
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(engine.vddCalls.length, 1);

      ctrl.dispose();
      await bridge.close();
    },
  );

  test(
    'Case B host-auto VDD skips redundant reconfigure when dimensions/DPI/orientation already match',
    () async {
      final engine = _FakeEngine();
      final bridge = _FakePlatformBridge();
      final ctrl = RemoteSessionController(
        engine: engine,
        platformBridge: bridge,
        signaling: SignalingClient(),
        initialSettings: const OsmiumSettings(
          enableVirtualDisplay: false,
          virtualDisplayMatchDeviceScreen: true,
          desiredWidth: 1920,
          desiredHeight: 1080,
          virtualDisplayDpiPercent: 125,
          screenOrientationMode: 2,
        ),
      );
      ctrl.attachTestSessionHandleForTest(Pointer<Void>.fromAddress(0x1002));

      final expected = ctrl.computeDeviceMatchedResolution(
        portraitOverride: false,
      );

      // Host already opened VDD at the exact device-matched size & orientation -> zero 2nd reconfigure!
      engine.queuedEvents.add(
        _hostStatusEvent({
          'hasVirtualDisplayDriver': true,
          'virtualDisplayActive': true,
          'nativeWidth': expected.$1,
          'nativeHeight': expected.$2,
          'streamWidth': expected.$1,
          'streamHeight': expected.$2,
          'virtualDisplayDpiPercent': 125,
          'virtualDisplayOrientation': 0,
        }),
      );
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(engine.vddCalls, isEmpty);

      ctrl.dispose();
      await bridge.close();
    },
  );

  test(
    'Case B host-auto VDD triggers exactly one match request when Host resolution differs',
    () async {
      final engine = _FakeEngine();
      final bridge = _FakePlatformBridge();
      final ctrl = RemoteSessionController(
        engine: engine,
        platformBridge: bridge,
        signaling: SignalingClient(),
        initialSettings: const OsmiumSettings(
          enableVirtualDisplay: false,
          virtualDisplayMatchDeviceScreen: true,
          virtualDisplayDpiPercent: 125,
          screenOrientationMode: 2,
        ),
      );
      ctrl.attachTestSessionHandleForTest(Pointer<Void>.fromAddress(0x1003));

      // Host started at 1280x720 while test viewport is different -> sends 1 match request.
      engine.queuedEvents.add(
        _hostStatusEvent({
          'hasVirtualDisplayDriver': true,
          'virtualDisplayActive': true,
          'nativeWidth': 1280,
          'nativeHeight': 720,
          'streamWidth': 1280,
          'streamHeight': 720,
          'virtualDisplayDpiPercent': 100,
          'virtualDisplayOrientation': 0,
        }),
      );
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(engine.vddCalls.length, 1);
      expect(engine.vddCalls.first['enabled'], isTrue);

      ctrl.dispose();
      await bridge.close();
    },
  );

  test(
    'NativeSurfaceChangedEvent calls updateSurface once without duplicate requestIdr teardown',
    () async {
      final engine = _FakeEngine();
      final bridge = _FakePlatformBridge();
      final ctrl = RemoteSessionController(
        engine: engine,
        platformBridge: bridge,
        signaling: SignalingClient(),
        initialSettings: const OsmiumSettings(),
      );
      ctrl.attachTestSessionHandleForTest(Pointer<Void>.fromAddress(0x1004));

      bridge.inputController.add(const NativeSurfaceChangedEvent(99));
      await Future<void>.delayed(const Duration(milliseconds: 20));

      expect(engine.updateSurfaceCalls, [99]);
      expect(engine.requestIdrCalls, 0);

      ctrl.dispose();
      await bridge.close();
    },
  );
}
