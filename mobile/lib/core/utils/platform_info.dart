import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../constants/osmium_constants.dart';

/// Cross-platform OS identification, native hardware profile, friendly path
/// formatting, and physical keyboard mapping helpers shared across Android,
/// iOS/iPadOS, macOS (arm64/x86_64), and HarmonyOS.
class PlatformInfo {
  PlatformInfo._();

  static String? _nativeOs;
  static String? _nativeIdiom; // 'phone' | 'tablet' | 'desktop'
  static String? _nativePlatform; // 'ios' | 'ipados' | 'macos' | 'android' | 'harmonyos'
  static String? _nativeModel;
  static String? _nativeDeviceName;
  static String? _nativeDocumentsDir;
  static String? _nativeDefaultDownloadDir;
  static String? _nativeHomeDir;

  /// Applies hardware & path metadata retrieved from the native platform bridge
  /// (`getDeviceProfile`) on startup.
  static void applyNativeProfile(Map<String, dynamic> profile) {
    String? str(String k) {
      final v = profile[k]?.toString().trim();
      return (v == null || v.isEmpty) ? null : v;
    }

    _nativeOs = str('os') ?? _nativeOs;
    _nativeIdiom = str('idiom')?.toLowerCase() ?? _nativeIdiom;
    _nativePlatform = str('platform')?.toLowerCase() ?? _nativePlatform;
    _nativeModel = str('model') ?? _nativeModel;
    _nativeDeviceName = str('deviceName') ?? _nativeDeviceName;
    _nativeDocumentsDir = str('documentsDir') ?? _nativeDocumentsDir;
    _nativeDefaultDownloadDir =
        str('defaultDownloadDir') ?? _nativeDefaultDownloadDir;
    _nativeHomeDir = str('homeDir') ?? _nativeHomeDir;
  }

  @visibleForTesting
  static void resetNativeProfileForTest() {
    _nativeOs = null;
    _nativeIdiom = null;
    _nativePlatform = null;
    _nativeModel = null;
    _nativeDeviceName = null;
    _nativeDocumentsDir = null;
    _nativeDefaultDownloadDir = null;
    _nativeHomeDir = null;
  }

  static bool get isOhos =>
      _nativePlatform == 'harmonyos' || Platform.operatingSystem == 'ohos';
  static bool get isIOS =>
      _nativePlatform == 'ios' ||
      _nativePlatform == 'ipados' ||
      (_nativePlatform == null && Platform.isIOS);
  static bool get isMacOS =>
      _nativePlatform == 'macos' ||
      (_nativePlatform == null && Platform.isMacOS);
  static bool get isAndroid =>
      _nativePlatform == 'android' ||
      (_nativePlatform == null && Platform.isAndroid);
  static bool get isApple => isIOS || isMacOS;
  static bool get isDesktop =>
      isMacOS ||
      (_nativePlatform == null && (Platform.isWindows || Platform.isLinux));

  static bool get isIPad =>
      isIOS &&
      (_nativeIdiom == 'tablet' ||
          _nativePlatform == 'ipados' ||
          _nativeOs == 'iPadOS');
  static bool get isIPhone => isIOS && !isIPad;
  static bool get isAndroidTablet => isAndroid && _nativeIdiom == 'tablet';
  static bool get isTabletHardware => isIPad || isAndroidTablet;

  static bool get supportsNativeVideoBridge =>
      Platform.isAndroid || Platform.isIOS || Platform.isMacOS || isOhos;

  static bool get supportsPermissionHandler =>
      Platform.isAndroid || Platform.isIOS;

  static String get osDisplayName {
    if (_nativeOs != null && _nativeOs!.isNotEmpty) return _nativeOs!;
    if (Platform.isAndroid) return 'Android';
    if (Platform.isIOS) return isIPad ? 'iPadOS' : 'iOS';
    if (Platform.isMacOS) return 'macOS';
    if (isOhos) return 'HarmonyOS';
    if (Platform.isWindows) return 'Windows';
    if (Platform.isLinux) return 'Linux';
    return Platform.operatingSystem;
  }

  /// Lowercase platform identifier used in LAN/Tailscale direct peer discovery.
  static String get wirePlatform {
    if (_nativePlatform != null && _nativePlatform!.isNotEmpty) {
      return _nativePlatform!;
    }
    if (isIPad) return 'ipados';
    if (isIOS) return 'ios';
    if (isMacOS) return 'macos';
    if (isAndroid) return 'android';
    if (isOhos) return 'harmonyos';
    return Platform.operatingSystem.toLowerCase();
  }

  static String get defaultDeviceName {
    if (_nativeDeviceName != null && _nativeDeviceName!.isNotEmpty) {
      return _nativeDeviceName!;
    }
    if (isIPad) return 'iPad';
    if (isIPhone) return 'iPhone';
    if (isMacOS) return 'Mac';
    if (isAndroidTablet) {
      return (_nativeModel != null && _nativeModel!.isNotEmpty)
          ? _nativeModel!
          : 'Android Tablet';
    }
    if (isAndroid) {
      return (_nativeModel != null && _nativeModel!.isNotEmpty)
          ? _nativeModel!
          : 'Android Phone';
    }
    if (isOhos) return 'HarmonyOS Device';
    return 'Osmium Client';
  }

  /// Short localized noun for THIS device (used everywhere instead of hardcoded "手机").
  static String get deviceShortNoun {
    if (isIPad) return 'iPad';
    if (isIPhone) return 'iPhone';
    if (isMacOS) return 'Mac';
    if (isAndroidTablet) return '平板';
    if (isAndroid) return '手机';
    if (isOhos) return _nativeIdiom == 'tablet' ? '平板' : '手机';
    return '本机';
  }

  /// Short label for the OS soft keyboard on this device (e.g. "iPad 键盘", "iPhone 键盘", "平板键盘", "手机键盘").
  static String get systemKeyboardShortLabel {
    if (isIPad) return 'iPad 键盘';
    if (isIPhone) return 'iPhone 键盘';
    if (isMacOS) return '系统输入法';
    if (isAndroidTablet) return '平板键盘';
    if (isAndroid) return '手机键盘';
    return '系统键盘';
  }

  static String get systemKeyboardFullLabel =>
      isMacOS ? 'Mac 系统输入法' : '$systemKeyboardShortLabel（系统输入法）';

  static String get defaultDownloadDir => _nativeDefaultDownloadDir ?? '';
  static String get documentsDir => _nativeDocumentsDir ?? '';
  static String get homeDir => _nativeHomeDir ?? '';

  /// Converts an internal OS file path (like an iOS sandbox UUID container path)
  /// into a clear, user-friendly location string.
  static String formatDisplayPath(String rawPath) {
    final trimmed = rawPath.trim();
    if (trimmed.isEmpty) {
      return friendlyReceiveDirLabel('');
    }
    if (isIOS) {
      final applePlace = isIPad ? '我的 iPad' : '我的 iPhone';
      final normalized = trimmed.replaceAll('\\', '/');
      final docsIdx = normalized.indexOf('/Documents/');
      if (docsIdx >= 0) {
        final rel = normalized.substring(docsIdx + '/Documents/'.length);
        return rel.isEmpty
            ? '「文件」App → $applePlace → Osmium Next'
            : '「文件」App → $applePlace → Osmium Next → $rel';
      }
      if (normalized.endsWith('/Documents')) {
        return '「文件」App → $applePlace → Osmium Next';
      }
      return '「文件」App → $applePlace → Osmium Next → ${trimmed.split('/').last}';
    }
    if (isMacOS) {
      final home = homeDir;
      if (home.isNotEmpty && trimmed.startsWith(home)) {
        return '~${trimmed.substring(home.length)}';
      }
      return trimmed;
    }
    if (isAndroid && trimmed.startsWith('/storage/emulated/0')) {
      final rel = trimmed.substring('/storage/emulated/0'.length);
      return rel.isEmpty ? '内部存储' : '内部存储$rel';
    }
    return trimmed;
  }

  static String friendlyReceiveDirLabel(String rawPath) {
    if (rawPath.trim().isNotEmpty) {
      return formatDisplayPath(rawPath);
    }
    if (isIOS) {
      final applePlace = isIPad ? '我的 iPad' : '我的 iPhone';
      return '「文件」App → $applePlace → Osmium Next → OsmiumReceived';
    }
    if (isMacOS) {
      return '~/Downloads/Osmium';
    }
    if (isAndroid) {
      return '内部存储/Download/Osmium';
    }
    return '应用下载目录';
  }

  static bool isMediaFilePath(String path) {
    final lower = path.trim().toLowerCase();
    final dot = lower.lastIndexOf('.');
    if (dot < 0 || dot >= lower.length - 1) return false;
    final ext = lower.substring(dot + 1);
    const mediaExts = {
      'jpg', 'jpeg', 'png', 'gif', 'webp', 'heic', 'heif', 'bmp', 'tif', 'tiff',
      'mp4', 'mov', 'm4v', 'avi', 'mkv', 'webm', '3gp',
    };
    return mediaExts.contains(ext);
  }

  /// Maps Flutter [PhysicalKeyboardKey] (preferred for layout-independent games
  /// and shortcuts) or [LogicalKeyboardKey] to a Windows Virtual-Key + AT Set-1
  /// hardware scan code understood by the Osmium Windows Host HID injector.
  ///
  /// When [mapCmdToCtrl] is true on Apple platforms (iPadOS Magic Keyboard /
  /// macOS), physical Command keys map to Windows Ctrl so Cmd+C/V/Z/A work
  /// natively against Windows hosts.
  static WinKeySpec? mapHardwareKey(
    KeyEvent event, {
    bool mapCmdToCtrl = false,
  }) {
    if (mapCmdToCtrl) {
      if (event.physicalKey == PhysicalKeyboardKey.metaLeft ||
          event.logicalKey == LogicalKeyboardKey.metaLeft) {
        return WinKeys.lCtrl;
      }
      if (event.physicalKey == PhysicalKeyboardKey.metaRight ||
          event.logicalKey == LogicalKeyboardKey.metaRight) {
        return WinKeys.rCtrl;
      }
    }
    final phys = _byPhysicalKey[event.physicalKey];
    if (phys != null) return phys;
    return _byLogicalKey[event.logicalKey];
  }

  static final Map<PhysicalKeyboardKey, WinKeySpec> _byPhysicalKey = {
    // Letters
    PhysicalKeyboardKey.keyA: WinKeys.byLabel['A']!,
    PhysicalKeyboardKey.keyB: WinKeys.byLabel['B']!,
    PhysicalKeyboardKey.keyC: WinKeys.byLabel['C']!,
    PhysicalKeyboardKey.keyD: WinKeys.byLabel['D']!,
    PhysicalKeyboardKey.keyE: WinKeys.byLabel['E']!,
    PhysicalKeyboardKey.keyF: WinKeys.byLabel['F']!,
    PhysicalKeyboardKey.keyG: WinKeys.byLabel['G']!,
    PhysicalKeyboardKey.keyH: WinKeys.byLabel['H']!,
    PhysicalKeyboardKey.keyI: WinKeys.byLabel['I']!,
    PhysicalKeyboardKey.keyJ: WinKeys.byLabel['J']!,
    PhysicalKeyboardKey.keyK: WinKeys.byLabel['K']!,
    PhysicalKeyboardKey.keyL: WinKeys.byLabel['L']!,
    PhysicalKeyboardKey.keyM: WinKeys.byLabel['M']!,
    PhysicalKeyboardKey.keyN: WinKeys.byLabel['N']!,
    PhysicalKeyboardKey.keyO: WinKeys.byLabel['O']!,
    PhysicalKeyboardKey.keyP: WinKeys.byLabel['P']!,
    PhysicalKeyboardKey.keyQ: WinKeys.byLabel['Q']!,
    PhysicalKeyboardKey.keyR: WinKeys.byLabel['R']!,
    PhysicalKeyboardKey.keyS: WinKeys.byLabel['S']!,
    PhysicalKeyboardKey.keyT: WinKeys.byLabel['T']!,
    PhysicalKeyboardKey.keyU: WinKeys.byLabel['U']!,
    PhysicalKeyboardKey.keyV: WinKeys.byLabel['V']!,
    PhysicalKeyboardKey.keyW: WinKeys.byLabel['W']!,
    PhysicalKeyboardKey.keyX: WinKeys.byLabel['X']!,
    PhysicalKeyboardKey.keyY: WinKeys.byLabel['Y']!,
    PhysicalKeyboardKey.keyZ: WinKeys.byLabel['Z']!,
    // Digits
    PhysicalKeyboardKey.digit0: WinKeys.byLabel['0']!,
    PhysicalKeyboardKey.digit1: WinKeys.byLabel['1']!,
    PhysicalKeyboardKey.digit2: WinKeys.byLabel['2']!,
    PhysicalKeyboardKey.digit3: WinKeys.byLabel['3']!,
    PhysicalKeyboardKey.digit4: WinKeys.byLabel['4']!,
    PhysicalKeyboardKey.digit5: WinKeys.byLabel['5']!,
    PhysicalKeyboardKey.digit6: WinKeys.byLabel['6']!,
    PhysicalKeyboardKey.digit7: WinKeys.byLabel['7']!,
    PhysicalKeyboardKey.digit8: WinKeys.byLabel['8']!,
    PhysicalKeyboardKey.digit9: WinKeys.byLabel['9']!,
    // Punctuation
    PhysicalKeyboardKey.minus: WinKeys.byLabel['-']!,
    PhysicalKeyboardKey.equal: WinKeys.byLabel['=']!,
    PhysicalKeyboardKey.backquote: WinKeys.byLabel['`']!,
    PhysicalKeyboardKey.bracketLeft: WinKeys.byLabel['[']!,
    PhysicalKeyboardKey.bracketRight: WinKeys.byLabel[']']!,
    PhysicalKeyboardKey.backslash: WinKeys.byLabel['\\']!,
    PhysicalKeyboardKey.semicolon: WinKeys.byLabel[';']!,
    PhysicalKeyboardKey.quote: WinKeys.byLabel['\'']!,
    PhysicalKeyboardKey.comma: WinKeys.byLabel[',']!,
    PhysicalKeyboardKey.period: WinKeys.byLabel['.']!,
    PhysicalKeyboardKey.slash: WinKeys.byLabel['/']!,
    // Modifiers
    PhysicalKeyboardKey.shiftLeft: WinKeys.lShift,
    PhysicalKeyboardKey.shiftRight: WinKeys.rShift,
    PhysicalKeyboardKey.controlLeft: WinKeys.lCtrl,
    PhysicalKeyboardKey.controlRight: WinKeys.rCtrl,
    PhysicalKeyboardKey.altLeft: WinKeys.lAlt,
    PhysicalKeyboardKey.altRight: WinKeys.rAlt,
    PhysicalKeyboardKey.metaLeft: WinKeys.lWin,
    PhysicalKeyboardKey.metaRight: const WinKeySpec(
      vk: 0x5C,
      scan: 0x5C,
      isExtended: true,
    ),
    // Control & navigation
    PhysicalKeyboardKey.escape: WinKeys.esc,
    PhysicalKeyboardKey.tab: WinKeys.tab,
    PhysicalKeyboardKey.capsLock: WinKeys.capsLock,
    PhysicalKeyboardKey.space: WinKeys.space,
    PhysicalKeyboardKey.enter: WinKeys.enter,
    PhysicalKeyboardKey.numpadEnter: const WinKeySpec(
      vk: 0x0D,
      scan: 0x1C,
      isExtended: true,
    ),
    PhysicalKeyboardKey.backspace: WinKeys.backspace,
    PhysicalKeyboardKey.delete: WinKeys.delete,
    PhysicalKeyboardKey.insert: WinKeys.insert,
    PhysicalKeyboardKey.home: WinKeys.home,
    PhysicalKeyboardKey.end: WinKeys.end,
    PhysicalKeyboardKey.pageUp: WinKeys.pageUp,
    PhysicalKeyboardKey.pageDown: WinKeys.pageDown,
    PhysicalKeyboardKey.printScreen: WinKeys.printScreen,
    PhysicalKeyboardKey.arrowUp: WinKeys.arrowUp,
    PhysicalKeyboardKey.arrowDown: WinKeys.arrowDown,
    PhysicalKeyboardKey.arrowLeft: WinKeys.arrowLeft,
    PhysicalKeyboardKey.arrowRight: WinKeys.arrowRight,
    // Function keys
    PhysicalKeyboardKey.f1: WinKeys.f1,
    PhysicalKeyboardKey.f2: WinKeys.f2,
    PhysicalKeyboardKey.f3: WinKeys.f3,
    PhysicalKeyboardKey.f4: WinKeys.f4,
    PhysicalKeyboardKey.f5: WinKeys.f5,
    PhysicalKeyboardKey.f6: WinKeys.f6,
    PhysicalKeyboardKey.f7: WinKeys.f7,
    PhysicalKeyboardKey.f8: WinKeys.f8,
    PhysicalKeyboardKey.f9: WinKeys.f9,
    PhysicalKeyboardKey.f10: WinKeys.f10,
    PhysicalKeyboardKey.f11: WinKeys.f11,
    PhysicalKeyboardKey.f12: WinKeys.f12,
    // Numpad
    PhysicalKeyboardKey.numpad0: const WinKeySpec(vk: 0x60, scan: 0x52),
    PhysicalKeyboardKey.numpad1: const WinKeySpec(vk: 0x61, scan: 0x4F),
    PhysicalKeyboardKey.numpad2: const WinKeySpec(vk: 0x62, scan: 0x50),
    PhysicalKeyboardKey.numpad3: const WinKeySpec(vk: 0x63, scan: 0x51),
    PhysicalKeyboardKey.numpad4: const WinKeySpec(vk: 0x64, scan: 0x4B),
    PhysicalKeyboardKey.numpad5: const WinKeySpec(vk: 0x65, scan: 0x4C),
    PhysicalKeyboardKey.numpad6: const WinKeySpec(vk: 0x66, scan: 0x4D),
    PhysicalKeyboardKey.numpad7: const WinKeySpec(vk: 0x67, scan: 0x47),
    PhysicalKeyboardKey.numpad8: const WinKeySpec(vk: 0x68, scan: 0x48),
    PhysicalKeyboardKey.numpad9: const WinKeySpec(vk: 0x69, scan: 0x49),
    PhysicalKeyboardKey.numpadMultiply: const WinKeySpec(vk: 0x6A, scan: 0x37),
    PhysicalKeyboardKey.numpadAdd: const WinKeySpec(vk: 0x6B, scan: 0x4E),
    PhysicalKeyboardKey.numpadSubtract: const WinKeySpec(vk: 0x6D, scan: 0x4A),
    PhysicalKeyboardKey.numpadDecimal: const WinKeySpec(vk: 0x6E, scan: 0x53),
    PhysicalKeyboardKey.numpadDivide: const WinKeySpec(
      vk: 0x6F,
      scan: 0x35,
      isExtended: true,
    ),
    // Media
    PhysicalKeyboardKey.audioVolumeMute: WinKeys.volumeMute,
    PhysicalKeyboardKey.audioVolumeDown: WinKeys.volumeDown,
    PhysicalKeyboardKey.audioVolumeUp: WinKeys.volumeUp,
    PhysicalKeyboardKey.mediaTrackNext: WinKeys.mediaNext,
    PhysicalKeyboardKey.mediaTrackPrevious: WinKeys.mediaPrev,
    PhysicalKeyboardKey.mediaPlayPause: WinKeys.mediaPlayPause,
  };

  static final Map<LogicalKeyboardKey, WinKeySpec> _byLogicalKey = {
    LogicalKeyboardKey.escape: WinKeys.esc,
    LogicalKeyboardKey.tab: WinKeys.tab,
    LogicalKeyboardKey.enter: WinKeys.enter,
    LogicalKeyboardKey.backspace: WinKeys.backspace,
    LogicalKeyboardKey.delete: WinKeys.delete,
    LogicalKeyboardKey.space: WinKeys.space,
    LogicalKeyboardKey.arrowUp: WinKeys.arrowUp,
    LogicalKeyboardKey.arrowDown: WinKeys.arrowDown,
    LogicalKeyboardKey.arrowLeft: WinKeys.arrowLeft,
    LogicalKeyboardKey.arrowRight: WinKeys.arrowRight,
    LogicalKeyboardKey.home: WinKeys.home,
    LogicalKeyboardKey.end: WinKeys.end,
    LogicalKeyboardKey.pageUp: WinKeys.pageUp,
    LogicalKeyboardKey.pageDown: WinKeys.pageDown,
  };
}
