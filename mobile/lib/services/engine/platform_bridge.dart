import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/services.dart';

import '../../core/utils/platform_info.dart';

class NativeSurfaceInfo {
  const NativeSurfaceInfo({
    required this.textureId,
    required this.surfaceHandleId,
    this.handlesCropAndRotation = true,
  });

  final int textureId;
  final int surfaceHandleId;
  final bool handlesCropAndRotation;
}

sealed class NativeInputEvent {
  const NativeInputEvent();
}

class NativeSurfaceChangedEvent extends NativeInputEvent {
  const NativeSurfaceChangedEvent(this.surfaceHandleId);
  final int surfaceHandleId;
}

class NativePointerDeltaEvent extends NativeInputEvent {
  const NativePointerDeltaEvent(this.dx, this.dy);
  final double dx;
  final double dy;
}

class NativePointerButtonEvent extends NativeInputEvent {
  const NativePointerButtonEvent(this.button, this.isDown);
  final int button;
  final bool isDown;
}

class NativePointerWheelEvent extends NativeInputEvent {
  const NativePointerWheelEvent(this.dx, this.dy);
  final int dx;
  final int dy;
}

class NativeGamepadEvent extends NativeInputEvent {
  const NativeGamepadEvent({
    required this.controllerIndex,
    required this.connected,
    required this.buttonsMask,
    required this.leftTrigger,
    required this.rightTrigger,
    required this.leftThumbX,
    required this.leftThumbY,
    required this.rightThumbX,
    required this.rightThumbY,
  });

  final int controllerIndex;
  final bool connected;
  final int buttonsMask;
  final int leftTrigger;
  final int rightTrigger;
  final int leftThumbX;
  final int leftThumbY;
  final int rightThumbX;
  final int rightThumbY;
}

class PlatformBridge {
  static const _methodChannel = MethodChannel('com.osmium.mobile/native');
  static const _bgNotifyChannel = MethodChannel(
    'com.osmium.mobile/background_notifications',
  );
  static const _eventChannel = EventChannel('com.osmium.mobile/input_events');
  static const _deepLinkChannel = EventChannel('com.osmium.mobile/deep_links');
  static const _sharedFilesChannel = EventChannel(
    'com.osmium.mobile/shared_files',
  );
  static const _clipboardChannel = EventChannel('com.osmium.mobile/clipboard');
  static const _notificationsChannel = EventChannel(
    'com.osmium.mobile/notifications',
  );
  static const _networkEventsChannel = EventChannel(
    'com.osmium.mobile/network_events',
  );
  static const _lifecycleEventsChannel = EventChannel(
    'com.osmium.mobile/lifecycle_events',
  );
  static const _voiceEventsChannel = EventChannel(
    'com.osmium.mobile/voice_events',
  );

  Stream<NativeInputEvent>? _events;
  Stream<String>? _deepLinks;
  Stream<List<String>>? _sharedFiles;
  Stream<String>? _clipboardEvents;
  Stream<Map<String, dynamic>>? _postedNotifications;
  Stream<String>? _networkEvents;
  Stream<String>? _lifecycleEvents;
  Stream<Map<String, dynamic>>? _voiceEvents;

  Stream<String> get deepLinks {
    if (!PlatformInfo.supportsNativeVideoBridge) {
      return const Stream.empty();
    }
    _deepLinks ??= _deepLinkChannel
        .receiveBroadcastStream()
        .where((e) => e is String && e.isNotEmpty)
        .cast<String>();
    return _deepLinks!;
  }

  Stream<List<String>> get sharedFiles {
    if (!PlatformInfo.supportsNativeVideoBridge) {
      return const Stream.empty();
    }
    _sharedFiles ??= _sharedFilesChannel
        .receiveBroadcastStream()
        .map((e) {
          if (e is List) {
            return e
                .map((item) => item?.toString() ?? '')
                .where((p) => p.isNotEmpty)
                .toList(growable: false);
          }
          return const <String>[];
        })
        .where((list) => list.isNotEmpty);
    return _sharedFiles!;
  }

  Future<List<String>> getInitialSharedFiles() async {
    if (!PlatformInfo.supportsNativeVideoBridge) return const [];
    try {
      final res = await _methodChannel.invokeListMethod<String>(
        'getInitialSharedFiles',
      );
      if (res == null || res.isEmpty) return const [];
      return res.where((p) => p.isNotEmpty).toList(growable: false);
    } catch (_) {
      return const [];
    }
  }

  Future<String?> getPendingShareTargetDeviceId() async {
    if (!PlatformInfo.isIOS) return null;
    try {
      final res = await _methodChannel.invokeMethod<String>(
        'getPendingShareTargetDeviceId',
      );
      final trimmed = res?.trim() ?? '';
      return trimmed.isEmpty ? null : trimmed;
    } catch (_) {
      return null;
    }
  }

  Future<bool> syncShareExtensionDevices(
    List<Map<String, dynamic>> devices,
  ) async {
    if (!PlatformInfo.isIOS) return false;
    try {
      return await _methodChannel.invokeMethod<bool>(
            'syncShareExtensionDevices',
            {'devices': devices},
          ) ??
          false;
    } catch (_) {
      return false;
    }
  }

  Future<Map<String, String>?> getNativeStorageLocations() async {
    if (!PlatformInfo.isIOS) return null;
    try {
      final raw = await _methodChannel.invokeMapMethod<dynamic, dynamic>(
        'getStorageLocations',
      );
      if (raw == null) return null;
      return raw.map((k, v) => MapEntry(k.toString(), v?.toString() ?? ''));
    } catch (_) {
      return null;
    }
  }

  Future<({int freedBytes, int deletedCount})> cleanupNativeStorage({
    required String mode,
    int minAgeSeconds = 0,
  }) async {
    if (!PlatformInfo.isIOS) return (freedBytes: 0, deletedCount: 0);
    try {
      final raw = await _methodChannel.invokeMapMethod<dynamic, dynamic>(
        'cleanupNativeStorage',
        {'mode': mode, 'minAgeSeconds': minAgeSeconds},
      );
      if (raw == null) return (freedBytes: 0, deletedCount: 0);
      final freed = (raw['freedBytes'] as num?)?.toInt() ?? 0;
      final count = (raw['deletedCount'] as num?)?.toInt() ?? 0;
      return (freedBytes: freed, deletedCount: count);
    } catch (_) {
      return (freedBytes: 0, deletedCount: 0);
    }
  }

  Stream<String> get clipboardEvents {
    if (!PlatformInfo.supportsNativeVideoBridge) {
      return const Stream.empty();
    }
    _clipboardEvents ??= _clipboardChannel
        .receiveBroadcastStream()
        .where((e) => e is String && e.isNotEmpty)
        .cast<String>();
    return _clipboardEvents!;
  }

  Future<void> markSelfClipboardWrite() async {
    if (!PlatformInfo.supportsNativeVideoBridge) return;
    try {
      await _methodChannel.invokeMethod<bool>('markSelfClipboardWrite');
    } catch (_) {}
  }

  Future<String?> getInitialDeepLink() async {
    if (!PlatformInfo.supportsNativeVideoBridge) return null;
    try {
      final res = await _methodChannel.invokeMethod<String>(
        'getInitialDeepLink',
      );
      if (res == null || res.isEmpty) return null;
      return res;
    } catch (_) {
      return null;
    }
  }

  Future<bool> openExternalUrl(String url) async {
    if (!PlatformInfo.supportsNativeVideoBridge || url.trim().isEmpty) {
      return false;
    }
    try {
      return await _methodChannel.invokeMethod<bool>('openExternalUrl', {
            'url': url.trim(),
          }) ??
          false;
    } catch (_) {
      return false;
    }
  }

  Future<Map<String, dynamic>?> getDeviceProfile() async {
    if (!PlatformInfo.supportsNativeVideoBridge) return null;
    try {
      final raw = await _methodChannel.invokeMapMethod<dynamic, dynamic>(
        'getDeviceProfile',
      );
      if (raw == null) return null;
      return raw.map((k, v) => MapEntry(k.toString(), v));
    } catch (_) {
      return null;
    }
  }

  Future<bool> openLocalFile(String path) async {
    if (!PlatformInfo.supportsNativeVideoBridge || path.trim().isEmpty) {
      return false;
    }
    try {
      return await _methodChannel.invokeMethod<bool>('openLocalFile', {
            'path': path.trim(),
          }) ??
          false;
    } catch (_) {
      return false;
    }
  }

  Future<bool> shareLocalFile(String path) async {
    if (!PlatformInfo.supportsNativeVideoBridge || path.trim().isEmpty) {
      return false;
    }
    try {
      return await _methodChannel.invokeMethod<bool>('shareLocalFile', {
            'path': path.trim(),
          }) ??
          false;
    } catch (_) {
      return false;
    }
  }

  Future<bool> revealInFiles(String path) async {
    if (!PlatformInfo.supportsNativeVideoBridge) {
      return false;
    }
    try {
      return await _methodChannel.invokeMethod<bool>('revealInFiles', {
            'path': path.trim(),
          }) ??
          false;
    } catch (_) {
      return false;
    }
  }

  Future<bool> saveToPhotos(String path) async {
    if (!PlatformInfo.isIOS || path.trim().isEmpty) {
      return false;
    }
    try {
      return await _methodChannel.invokeMethod<bool>('saveToPhotos', {
            'path': path.trim(),
          }) ??
          false;
    } catch (_) {
      return false;
    }
  }

  /// Opens the native Photo Library picker:
  /// - iOS / iPadOS: native `PHPickerViewController` (multi-select photos & videos)
  /// - Android / macOS: `FilePicker(type: FileType.media, allowMultiple: true)`
  Future<List<String>> pickPhotosMedia() async {
    if (PlatformInfo.isIOS) {
      try {
        final res = await _methodChannel.invokeListMethod<String>(
          'pickPhotosMedia',
        );
        if (res == null || res.isEmpty) return const [];
        return res.where((p) => p.isNotEmpty).toList(growable: false);
      } catch (_) {
        return const [];
      }
    }
    try {
      final res = await FilePicker.platform.pickFiles(
        type: FileType.media,
        allowMultiple: true,
      );
      if (res == null || res.files.isEmpty) return const [];
      return res.files
          .map((f) => f.path ?? '')
          .where((p) => p.isNotEmpty)
          .toList(growable: false);
    } catch (_) {
      return const [];
    }
  }

  Future<int?> getAppVersionCode() async {
    if (!PlatformInfo.supportsNativeVideoBridge) return null;
    try {
      return await _methodChannel.invokeMethod<int>('getAppVersionCode');
    } catch (_) {
      return null;
    }
  }

  Future<Uint8List?> readClipboardImage() async {
    if (!PlatformInfo.supportsNativeVideoBridge) return null;
    try {
      return await _methodChannel.invokeMethod<Uint8List>('readClipboardImage');
    } catch (_) {
      return null;
    }
  }

  Future<bool> writeClipboardImage(Uint8List imageBytes) async {
    if (!PlatformInfo.supportsNativeVideoBridge || imageBytes.isEmpty) {
      return false;
    }
    try {
      return await _methodChannel.invokeMethod<bool>(
            'writeClipboardImage',
            {'bytes': imageBytes},
          ) ??
          false;
    } catch (_) {
      return false;
    }
  }

  Stream<NativeInputEvent> get events {
    if (!PlatformInfo.supportsNativeVideoBridge) {
      return const Stream.empty();
    }
    _events ??= _eventChannel
        .receiveBroadcastStream()
        .map(_parseEvent)
        .where((e) => e != null)
        .cast<NativeInputEvent>();
    return _events!;
  }

  NativeInputEvent? _parseEvent(dynamic raw) {
    if (raw is! Map) return null;
    final kind = raw['kind']?.toString() ?? '';
    switch (kind) {
      case 'surface_changed':
        return NativeSurfaceChangedEvent(
          (raw['surfaceHandleId'] as num?)?.toInt() ?? 0,
        );
      case 'pointer_delta':
        return NativePointerDeltaEvent(
          (raw['dx'] as num?)?.toDouble() ?? 0.0,
          (raw['dy'] as num?)?.toDouble() ?? 0.0,
        );
      case 'pointer_button':
        return NativePointerButtonEvent(
          (raw['button'] as num?)?.toInt() ?? 1,
          raw['isDown'] == true,
        );
      case 'pointer_wheel':
        return NativePointerWheelEvent(
          (raw['dx'] as num?)?.toInt() ?? 0,
          (raw['dy'] as num?)?.toInt() ?? 0,
        );
      case 'gamepad':
        return NativeGamepadEvent(
          controllerIndex: (raw['controllerIndex'] as num?)?.toInt() ?? 0,
          connected: ((raw['connected'] as num?)?.toInt() ?? 0) != 0,
          buttonsMask: (raw['buttonsMask'] as num?)?.toInt() ?? 0,
          leftTrigger: (raw['leftTrigger'] as num?)?.toInt() ?? 0,
          rightTrigger: (raw['rightTrigger'] as num?)?.toInt() ?? 0,
          leftThumbX: (raw['leftThumbX'] as num?)?.toInt() ?? 0,
          leftThumbY: (raw['leftThumbY'] as num?)?.toInt() ?? 0,
          rightThumbX: (raw['rightThumbX'] as num?)?.toInt() ?? 0,
          rightThumbY: (raw['rightThumbY'] as num?)?.toInt() ?? 0,
        );
      default:
        return null;
    }
  }

  Future<NativeSurfaceInfo?> createSurface({
    int width = 1920,
    int height = 1080,
  }) async {
    if (!PlatformInfo.supportsNativeVideoBridge) return null;
    try {
      final res = await _methodChannel.invokeMapMethod<String, dynamic>(
        'createSurface',
        {'width': width, 'height': height},
      );
      if (res == null) return null;
      return NativeSurfaceInfo(
        textureId: (res['textureId'] as num?)?.toInt() ?? -1,
        surfaceHandleId: (res['surfaceHandleId'] as num?)?.toInt() ?? 0,
        handlesCropAndRotation: res['handlesCropAndRotation'] is bool
            ? res['handlesCropAndRotation'] as bool
            : !PlatformInfo.isAndroid,
      );
    } catch (_) {
      return null;
    }
  }

  Future<void> resizeSurface({required int width, required int height}) async {
    if (!PlatformInfo.supportsNativeVideoBridge) return;
    try {
      await _methodChannel.invokeMethod('resizeSurface', {
        'width': width,
        'height': height,
      });
    } catch (_) {}
  }

  Future<int> rebindSurface() async {
    if (!PlatformInfo.supportsNativeVideoBridge) return 0;
    try {
      return await _methodChannel.invokeMethod<int>('rebindSurface') ?? 0;
    } catch (_) {
      return 0;
    }
  }

  Future<void> destroySurface() async {
    if (!PlatformInfo.supportsNativeVideoBridge) return;
    try {
      await _methodChannel.invokeMethod('destroySurface');
    } catch (_) {}
  }

  Future<bool> setPointerCapture(bool enabled) async {
    if (!PlatformInfo.supportsNativeVideoBridge) return false;
    try {
      return await _methodChannel.invokeMethod<bool>('setPointerCapture', {
            'enabled': enabled,
          }) ??
          false;
    } catch (_) {
      return false;
    }
  }

  Future<void> setImmersiveMode(bool enabled) async {
    if (!PlatformInfo.supportsNativeVideoBridge) return;
    try {
      await _methodChannel.invokeMethod('setImmersiveMode', {
        'enabled': enabled,
      });
    } catch (_) {}
  }

  /// 0 = follow the system rotation setting, 1 = portrait, 2 = landscape.
  Future<void> setOrientationLock(int mode) async {
    if (!PlatformInfo.supportsNativeVideoBridge) return;
    try {
      await _methodChannel.invokeMethod('setOrientationLock', {'mode': mode});
    } catch (_) {}
  }

  /// Center-crops and compresses raw image bytes into a 128x128 JPEG data URI
  /// within the server's avatar size limit (<= 48 KiB target, <= 64 KiB max).
  Future<String?> compressAvatar(Uint8List bytes) async {
    if (!PlatformInfo.supportsNativeVideoBridge || bytes.isEmpty) return null;
    try {
      final res = await _methodChannel.invokeMethod<String>('compressAvatar', {
        'bytes': bytes,
      });
      if (res == null || res.isEmpty) return null;
      return res;
    } catch (_) {
      return null;
    }
  }

  Stream<Map<String, dynamic>> get postedNotifications {
    if (!Platform.isAndroid) {
      return const Stream.empty();
    }
    _postedNotifications ??= _notificationsChannel
        .receiveBroadcastStream()
        .where((e) => e is Map)
        .map((e) => Map<String, dynamic>.from(e as Map));
    return _postedNotifications!;
  }

  Stream<String> get networkEvents {
    if (!Platform.isAndroid && !Platform.isIOS) {
      return const Stream.empty();
    }
    _networkEvents ??= _networkEventsChannel
        .receiveBroadcastStream()
        .where((e) => e is String && e.isNotEmpty)
        .cast<String>();
    return _networkEvents!;
  }

  /// Native OS lifecycle signals (`task_removed`, `app_terminating`,
  /// `background_expiring`, `app_backgrounded`, `app_foregrounded`) emitted
  /// from Android Activity/Service, iOS/iPadOS AppDelegate, and macOS Window.
  Stream<String> get lifecycleEvents {
    if (!PlatformInfo.supportsNativeVideoBridge) {
      return const Stream.empty();
    }
    _lifecycleEvents ??= _lifecycleEventsChannel
        .receiveBroadcastStream()
        .where((e) => e is String && e.isNotEmpty)
        .cast<String>();
    return _lifecycleEvents!;
  }

  Future<bool> showSessionStatusNotification({
    required String title,
    required String body,
    bool ongoing = false,
  }) async {
    if (!PlatformInfo.supportsNativeVideoBridge) return false;
    final args = {'title': title, 'body': body, 'ongoing': ongoing};
    if (Platform.isAndroid) {
      try {
        return await _bgNotifyChannel.invokeMethod<bool>(
              'showSessionStatusNotification',
              args,
            ) ??
            false;
      } catch (_) {}
    }
    try {
      return await _methodChannel.invokeMethod<bool>(
            'showSessionStatusNotification',
            args,
          ) ??
          false;
    } catch (_) {
      return false;
    }
  }

  Future<void> cancelSessionStatusNotification() async {
    if (!PlatformInfo.supportsNativeVideoBridge) return;
    if (Platform.isAndroid) {
      try {
        await _bgNotifyChannel.invokeMethod<bool>(
          'cancelSessionStatusNotification',
        );
        return;
      } catch (_) {}
    }
    try {
      await _methodChannel.invokeMethod<bool>(
        'cancelSessionStatusNotification',
      );
    } catch (_) {}
  }

  Future<bool> showMirroredNotification({
    required String title,
    required String body,
    String appName = '',
    String fromDevice = '',
  }) async {
    if (!PlatformInfo.supportsNativeVideoBridge) return false;
    final args = {
      'title': title,
      'body': body,
      'appName': appName,
      'fromDevice': fromDevice,
    };
    if (Platform.isAndroid) {
      try {
        return await _bgNotifyChannel.invokeMethod<bool>(
              'showMirroredNotification',
              args,
            ) ??
            false;
      } catch (_) {}
    }
    try {
      return await _methodChannel.invokeMethod<bool>(
            'showMirroredNotification',
            args,
          ) ??
          false;
    } catch (_) {
      return false;
    }
  }

  Future<bool> requestPostNotificationsPermission() async {
    if (!PlatformInfo.supportsNativeVideoBridge) return false;
    try {
      return await _methodChannel.invokeMethod<bool>(
            'requestPostNotificationsPermission',
          ) ??
          false;
    } catch (_) {
      return false;
    }
  }

  Future<bool> isPostNotificationsGranted() async {
    if (!PlatformInfo.supportsNativeVideoBridge) return false;
    if (Platform.isAndroid) {
      try {
        return await _bgNotifyChannel.invokeMethod<bool>(
              'isPostNotificationsGranted',
            ) ??
            false;
      } catch (_) {}
    }
    try {
      return await _methodChannel.invokeMethod<bool>(
            'isPostNotificationsGranted',
          ) ??
          false;
    } catch (_) {
      return false;
    }
  }

  Future<bool> openAppNotificationSettings() async {
    if (!Platform.isAndroid) return false;
    try {
      return await _bgNotifyChannel.invokeMethod<bool>(
            'openAppNotificationSettings',
          ) ??
          false;
    } catch (_) {
      return false;
    }
  }

  Future<bool> setNotificationSyncKeepAlive(bool enabled) async {
    if (!Platform.isAndroid) return false;
    try {
      return await _bgNotifyChannel.invokeMethod<bool>(
            'setNotificationSyncKeepAlive',
            {'enabled': enabled},
          ) ??
          false;
    } catch (_) {}
    try {
      return await _methodChannel.invokeMethod<bool>(
            'setNotificationSyncKeepAlive',
            {'enabled': enabled},
          ) ??
          false;
    } catch (_) {
      return false;
    }
  }

  Future<bool> isNotificationListenerEnabled() async {
    if (!Platform.isAndroid) return false;
    try {
      return await _bgNotifyChannel.invokeMethod<bool>(
            'isNotificationListenerEnabled',
          ) ??
          false;
    } catch (_) {}
    try {
      return await _methodChannel.invokeMethod<bool>(
            'isNotificationListenerEnabled',
          ) ??
          false;
    } catch (_) {
      return false;
    }
  }

  Future<bool> isNotificationListenerConnected() async {
    if (!Platform.isAndroid) return false;
    try {
      return await _bgNotifyChannel.invokeMethod<bool>(
            'isNotificationListenerConnected',
          ) ??
          false;
    } catch (_) {
      return false;
    }
  }

  Future<bool> openNotificationListenerSettings() async {
    if (!Platform.isAndroid) return false;
    try {
      return await _bgNotifyChannel.invokeMethod<bool>(
            'openNotificationListenerSettings',
          ) ??
          false;
    } catch (_) {}
    try {
      return await _methodChannel.invokeMethod<bool>(
            'openNotificationListenerSettings',
          ) ??
          false;
    } catch (_) {
      return false;
    }
  }

  Future<bool> isIgnoringBatteryOptimizations() async {
    if (!Platform.isAndroid) return true;
    try {
      return await _bgNotifyChannel.invokeMethod<bool>(
            'isIgnoringBatteryOptimizations',
          ) ??
          false;
    } catch (_) {
      return false;
    }
  }

  Future<bool> requestIgnoreBatteryOptimizations() async {
    if (!Platform.isAndroid) return true;
    try {
      return await _bgNotifyChannel.invokeMethod<bool>(
            'requestIgnoreBatteryOptimizations',
          ) ??
          false;
    } catch (_) {
      return false;
    }
  }

  Future<bool> isAccessibilityEnabled() async {
    if (!Platform.isAndroid) return false;
    try {
      return await _methodChannel.invokeMethod<bool>(
            'isAccessibilityEnabled',
          ) ??
          false;
    } catch (_) {
      return false;
    }
  }

  Future<bool> openAccessibilitySettings() async {
    if (!Platform.isAndroid) return false;
    try {
      return await _methodChannel.invokeMethod<bool>(
            'openAccessibilitySettings',
          ) ??
          false;
    } catch (_) {
      return false;
    }
  }

  Future<bool> isScreenCaptureReady() async {
    if (!Platform.isAndroid) return false;
    try {
      return await _methodChannel.invokeMethod<bool>('isScreenCaptureReady') ??
          false;
    } catch (_) {
      return false;
    }
  }

  Future<bool> isHostStreaming() async {
    if (!Platform.isAndroid) return false;
    try {
      return await _methodChannel.invokeMethod<bool>('isHostStreaming') ??
          false;
    } catch (_) {
      return false;
    }
  }

  Future<bool> requestScreenCapturePermission() async {
    if (!Platform.isAndroid) return false;
    try {
      return await _methodChannel.invokeMethod<bool>(
            'requestScreenCapturePermission',
          ) ??
          false;
    } catch (_) {
      return false;
    }
  }

  Future<bool> startHostScreenStream({
    int fps = 30,
    int bitrate = 3500000,
  }) async {
    if (!Platform.isAndroid) return false;
    try {
      return await _methodChannel.invokeMethod<bool>('startHostScreenStream', {
            'fps': fps,
            'bitrate': bitrate,
          }) ??
          false;
    } catch (_) {
      return false;
    }
  }

  Future<void> stopHostScreenStream() async {
    if (!Platform.isAndroid) return;
    try {
      await _methodChannel.invokeMethod<bool>('stopHostScreenStream');
    } catch (_) {}
  }

  Future<void> requestHostKeyFrame() async {
    if (!Platform.isAndroid) return;
    try {
      await _methodChannel.invokeMethod<bool>('requestHostKeyFrame');
    } catch (_) {}
  }

  Stream<Map<String, dynamic>> get voiceEvents {
    if (!Platform.isAndroid && !Platform.isIOS) {
      return const Stream.empty();
    }
    _voiceEvents ??= _voiceEventsChannel
        .receiveBroadcastStream()
        .where((e) => e is Map)
        .map((e) => Map<String, dynamic>.from(e as Map));
    return _voiceEvents!;
  }

  Future<bool> startVoiceInput({String locale = 'zh-CN'}) async {
    if (!Platform.isAndroid && !Platform.isIOS) return false;
    try {
      return await _methodChannel.invokeMethod<bool>('startVoiceInput', {
            'locale': locale,
          }) ??
          false;
    } catch (_) {
      return false;
    }
  }

  Future<void> stopVoiceInput({bool cancel = false}) async {
    if (!Platform.isAndroid && !Platform.isIOS) return;
    try {
      await _methodChannel.invokeMethod<bool>('stopVoiceInput', {
        'cancel': cancel,
      });
    } catch (_) {}
  }

  Future<bool> injectRemoteInputJson(String json) async {
    if (!Platform.isAndroid || json.isEmpty) return false;
    try {
      return await _methodChannel.invokeMethod<bool>('injectRemoteInputJson', {
            'json': json,
          }) ??
          false;
    } catch (_) {
      return false;
    }
  }
}
