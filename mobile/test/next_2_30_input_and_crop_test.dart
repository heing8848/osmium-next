import 'dart:ffi' hide Size;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_miuix/miuix.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:osmium_mobile/core/models/host_status.dart';
import 'package:osmium_mobile/core/models/osmium_settings.dart';
import 'package:osmium_mobile/core/theme/osmium_theme.dart';
import 'package:osmium_mobile/services/engine/osmium_engine.dart';
import 'package:osmium_mobile/services/engine/platform_bridge.dart';
import 'package:osmium_mobile/services/session/remote_session_controller.dart';
import 'package:osmium_mobile/services/signaling/signaling_client.dart';
import 'package:osmium_mobile/ui/session/widgets/session_signals.dart';
import 'package:osmium_mobile/ui/session/widgets/touch_control_layer.dart';

class _SpyEngine extends OsmiumEngine {
  final List<String> ops = <String>[];
  final List<Offset> absMoves = <Offset>[];

  @override
  SessionStatsSnapshot getStats(Pointer<Void>? session) =>
      const SessionStatsSnapshot();

  @override
  void sendMouseMove(
    Pointer<Void>? session, {
    required bool absolute,
    required double x,
    required double y,
    bool reliable = false,
  }) {
    if (absolute) {
      absMoves.add(Offset(x, y));
    }
    ops.add(
      absolute
          ? 'move(${reliable ? "rel" : "abs"},${x.toStringAsFixed(4)},${y.toStringAsFixed(4)})'
          : 'delta(${x.toStringAsFixed(1)},${y.toStringAsFixed(1)})',
    );
  }

  @override
  void sendMouseButton(
    Pointer<Void>? session, {
    required int button,
    required bool isDown,
  }) {
    ops.add('btn($button,${isDown ? "down" : "up"})');
  }
}

class _CropSpyController extends RemoteSessionController {
  _CropSpyController(
    this.spyEngine, {
    this.testTextureId = 42,
    this.testHandlesCrop = false,
    this.testStats = const SessionStatsSnapshot(),
  }) : super(
         engine: spyEngine,
         platformBridge: PlatformBridge(),
         signaling: SignalingClient(),
         initialSettings: const OsmiumSettings(),
       ) {
    attachTestSessionHandleForTest(
      Pointer<Void>.fromAddress(0x2000),
      startPipelines: false,
    );
  }

  final _SpyEngine spyEngine;
  final int? testTextureId;
  final bool testHandlesCrop;
  final SessionStatsSnapshot testStats;

  @override
  int? get textureId => testTextureId;

  @override
  bool get surfaceHandlesCropAndRotation => testHandlesCrop;

  @override
  SessionStatsSnapshot get stats => testStats;

  @override
  HostSessionStatusDto get hostStatus => const HostSessionStatusDto(
    streamWidth: 2400,
    streamHeight: 1080,
    touchInput: false,
  );
}

Future<({
  _SpyEngine engine,
  _CropSpyController controller,
  SessionSignals signals,
})> _mountCropLayer(
  WidgetTester tester, {
  required Size viewport,
  required SessionStatsSnapshot stats,
  required bool handlesCrop,
  ControlMode controlMode = ControlMode.directTouch,
}) async {
  tester.view.physicalSize = viewport;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(() {
    tester.view.resetPhysicalSize();
    tester.view.resetDevicePixelRatio();
  });

  final engine = _SpyEngine();
  final controller = _CropSpyController(
    engine,
    testTextureId: 7,
    testHandlesCrop: handlesCrop,
    testStats: stats,
  );
  final signals = SessionSignals(controller);
  addTearDown(() {
    signals.dispose();
    controller.dispose();
  });

  await tester.pumpWidget(
    MaterialApp(
      home: MiuixTheme(
        data: MiuixThemeData(
          colors: OsmiumTheme.darkColors(),
          textStyles: OsmiumTheme.textStyles(),
          brightness: Brightness.dark,
        ),
        child: Scaffold(
          body: TouchControlLayer(
            controller: controller,
            signals: signals,
            videoReveal: const AlwaysStoppedAnimation(1.0),
            controlMode: controlMode,
            nativeWindowsTouch: false,
            sensitivity: 1.0,
            magnifierEnabled: false,
            enableHaptics: false,
            onUserInteraction: () {},
          ),
        ),
      ),
    ),
  );
  await tester.pump();
  return (engine: engine, controller: controller, signals: signals);
}

void main() {
  group('next-2.30 Android HardwareBuffer crop alignment & cursor accuracy', () {
    test(
      'computeTextureCropRect eliminates 960x432-in-960x448 MediaCodec alignment shift to 0.00px',
      () {
        // Exact scenario reproduced from user screenshot:
        // Host adaptive downscale 2400x1080 -> 960x432, Qualcomm MediaCodec
        // outputs 960x448 HardwareBuffer with crop [0,0,960,432] on Android
        // ImageReaderSurfaceProducer (handlesCropAndRotation == false).
        const dstSize = Size(1024, 460.8);
        const info = SessionVideoInfo(
          textureId: 7,
          size: Size(960, 432),
          bufferSize: Size(960, 448),
          cropRect: Rect.fromLTWH(0, 0, 960, 432),
          surfaceHandlesCrop: false,
        );

        final expanded = TouchControlLayer.computeTextureCropRect(
          dstSize,
          info,
        );
        expect(expanded, isNotNull);
        expect(expanded!.left, closeTo(0.0, 1e-6));
        expect(expanded.top, closeTo(0.0, 1e-6));
        expect(expanded.width, closeTo(1024.0, 1e-6));
        expect(expanded.height, closeTo(460.8 * (448.0 / 432.0), 1e-4));

        // Host pixel at normalized ny = 0.8000 sits at buffer fraction v = (0.8 * 432) / 448.
        // Rendered inside expanded texture rect, it must land at EXACTLY 0.8000 * dstSize.height!
        const ny = 0.8000;
        final bufV = (ny * 432.0) / 448.0;
        final renderedY = expanded.top + bufV * expanded.height;
        final expectedCursorY = ny * dstSize.height;
        expect(renderedY, closeTo(expectedCursorY, 1e-6));

        // Bottom edge of active desktop (ny = 1.0 -> row 432 of 448) must sit
        // at exact bottom of clipped dstSize (row 432..447 padding is 100% clipped!).
        final desktopBottomY = expanded.top + (432.0 / 448.0) * expanded.height;
        expect(desktopBottomY, closeTo(dstSize.height, 1e-6));
      },
    );

    test(
      'computeTextureCropRect handles 2400x1080-in-2400x1088 and non-zero cropLeft/cropTop',
      () {
        const dstSize = Size(1000, 450);
        const info1088 = SessionVideoInfo(
          textureId: 7,
          size: Size(2400, 1080),
          bufferSize: Size(2400, 1088),
          cropRect: Rect.fromLTWH(0, 0, 2400, 1080),
          surfaceHandlesCrop: false,
        );
        final exp1088 = TouchControlLayer.computeTextureCropRect(
          dstSize,
          info1088,
        );
        expect(exp1088, isNotNull);
        expect(exp1088!.height, closeTo(450.0 * (1088.0 / 1080.0), 1e-4));

        // Non-zero cropLeft / cropTop offset (e.g. 16px left, 8px top)
        const infoOffset = SessionVideoInfo(
          textureId: 7,
          size: Size(1920, 1080),
          bufferSize: Size(1952, 1096),
          cropRect: Rect.fromLTWH(16, 8, 1920, 1080),
          surfaceHandlesCrop: false,
        );
        final expOff = TouchControlLayer.computeTextureCropRect(
          const Size(960, 540),
          infoOffset,
        );
        expect(expOff, isNotNull);
        // Active origin (cropLeft=16, cropTop=8) must land at local (0, 0)
        final originX = expOff!.left + (16.0 / 1952.0) * expOff.width;
        final originY = expOff.top + (8.0 / 1096.0) * expOff.height;
        expect(originX, closeTo(0.0, 1e-6));
        expect(originY, closeTo(0.0, 1e-6));
        // Active center (nx=0.5, ny=0.5) must land at local (480, 270)
        final centerX =
            expOff.left + ((16.0 + 960.0) / 1952.0) * expOff.width;
        final centerY =
            expOff.top + ((8.0 + 540.0) / 1096.0) * expOff.height;
        expect(centerX, closeTo(480.0, 1e-6));
        expect(centerY, closeTo(270.0, 1e-6));
      },
    );

    test(
      'computeTextureCropRect returns null when surfaceHandlesCrop is true or buffer has no padding',
      () {
        const dstSize = Size(1024, 460.8);
        expect(
          TouchControlLayer.computeTextureCropRect(
            dstSize,
            const SessionVideoInfo(
              textureId: 7,
              size: Size(960, 432),
              bufferSize: Size(960, 448),
              cropRect: Rect.fromLTWH(0, 0, 960, 432),
              surfaceHandlesCrop: true,
            ),
          ),
          isNull,
        );
        expect(
          TouchControlLayer.computeTextureCropRect(
            dstSize,
            const SessionVideoInfo(
              textureId: 7,
              size: Size(1920, 1080),
              bufferSize: Size(1920, 1080),
              cropRect: Rect.fromLTWH(0, 0, 1920, 1080),
              surfaceHandlesCrop: false,
            ),
          ),
          isNull,
        );
      },
    );

    testWidgets(
      'TouchControlLayer clips padded Android Texture and aligns direct taps to exact visible frame',
      (tester) async {
        const stats = SessionStatsSnapshot(
          videoWidth: 960,
          videoHeight: 432,
          surfaceBufferWidth: 960,
          surfaceBufferHeight: 448,
          cropLeft: 0,
          cropTop: 0,
          cropWidth: 960,
          cropHeight: 432,
        );
        final ctx = await _mountCropLayer(
          tester,
          viewport: const Size(1000, 450),
          stats: stats,
          handlesCrop: false,
          controlMode: ControlMode.directTouch,
        );

        final croppedBox = find.byKey(
          TouchControlLayer.videoCroppedTextureBoxKey,
        );
        expect(croppedBox, findsOneWidget);
        final pos = tester.widget<Positioned>(croppedBox);
        expect(pos.top, closeTo(0.0, 1e-6));
        expect(pos.height, closeTo(450.0 * (448.0 / 432.0), 1e-3));

        // Tap at (500, 360) -> exact normalized (0.50, 0.80) inside 1000x450 visible rect
        final g = await tester.startGesture(
          const Offset(500, 360),
          kind: PointerDeviceKind.touch,
        );
        await tester.pump(const Duration(milliseconds: 20));
        await g.up();
        await tester.pump(const Duration(milliseconds: 100));

        expect(ctx.engine.absMoves, isNotEmpty);
        expect(ctx.engine.absMoves.first.dx, closeTo(0.50, 1e-3));
        expect(ctx.engine.absMoves.first.dy, closeTo(0.80, 1e-3));
        expect(ctx.engine.ops, contains('btn(1,down)'));
        expect(ctx.engine.ops, contains('btn(1,up)'));
        // Drain RemoteSessionController click-ACK watchdog timer cleanly.
        await tester.pump(const Duration(seconds: 2));
      },
    );

    testWidgets(
      'TouchControlLayer skips extra crop wrapper when platform surface handles crop natively',
      (tester) async {
        const stats = SessionStatsSnapshot(
          videoWidth: 960,
          videoHeight: 432,
          surfaceBufferWidth: 960,
          surfaceBufferHeight: 448,
          cropLeft: 0,
          cropTop: 0,
          cropWidth: 960,
          cropHeight: 432,
        );
        await _mountCropLayer(
          tester,
          viewport: const Size(1000, 450),
          stats: stats,
          handlesCrop: true,
        );

        expect(find.byKey(TouchControlLayer.videoTextureKey), findsOneWidget);
        expect(
          find.byKey(TouchControlLayer.videoCroppedTextureBoxKey),
          findsNothing,
        );
      },
    );

    testWidgets(
      'Stylus drag does not prematurely release on zero-buttons move event',
      (tester) async {
        final ctx = await _mountCropLayer(
          tester,
          viewport: const Size(1000, 450),
          stats: const SessionStatsSnapshot(videoWidth: 1920, videoHeight: 1080),
          handlesCrop: true,
        );

        tester.binding.handlePointerEvent(
          PointerDownEvent(
            pointer: 77,
            kind: PointerDeviceKind.stylus,
            position: const Offset(300, 200),
            buttons: kPrimaryMouseButton,
          ),
        );
        await tester.pump(const Duration(milliseconds: 16));
        tester.binding.handlePointerEvent(
          PointerMoveEvent(
            pointer: 77,
            kind: PointerDeviceKind.stylus,
            position: const Offset(420, 200),
            delta: const Offset(120, 0),
            buttons: 0,
          ),
        );
        await tester.pump(const Duration(milliseconds: 16));
        expect(ctx.engine.ops.where((o) => o == 'btn(1,down)').length, 1);
        expect(ctx.engine.ops.where((o) => o == 'btn(1,up)').length, 0);

        tester.binding.handlePointerEvent(
          PointerUpEvent(
            pointer: 77,
            kind: PointerDeviceKind.stylus,
            position: const Offset(420, 200),
          ),
        );
        await tester.pump(const Duration(milliseconds: 16));
        expect(ctx.engine.ops.where((o) => o == 'btn(1,down)').length, 1);
        expect(ctx.engine.ops.where((o) => o == 'btn(1,up)').length, 1);
        await tester.pump(const Duration(seconds: 2));
      },
    );
  });
}
