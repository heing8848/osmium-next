import 'dart:io';

import 'package:flutter/services.dart';

import '../constants/osmium_constants.dart';

/// Cross-platform OS identification and physical keyboard mapping helpers
/// shared across Android, iOS/iPadOS, macOS (arm64/x86_64), and HarmonyOS.
class PlatformInfo {
  PlatformInfo._();

  static bool get isOhos => Platform.operatingSystem == 'ohos';
  static bool get isApple => Platform.isIOS || Platform.isMacOS;
  static bool get isDesktop =>
      Platform.isMacOS || Platform.isWindows || Platform.isLinux;

  static bool get supportsNativeVideoBridge =>
      Platform.isAndroid || Platform.isIOS || Platform.isMacOS || isOhos;

  static bool get supportsPermissionHandler =>
      Platform.isAndroid || Platform.isIOS;

  static String get osDisplayName {
    if (Platform.isAndroid) return 'Android';
    if (Platform.isIOS) return 'iOS';
    if (Platform.isMacOS) return 'macOS';
    if (isOhos) return 'HarmonyOS';
    if (Platform.isWindows) return 'Windows';
    if (Platform.isLinux) return 'Linux';
    return Platform.operatingSystem;
  }

  static String get defaultDeviceName {
    if (Platform.isAndroid) return 'Android Phone';
    if (Platform.isIOS) return 'iPhone / iPad';
    if (Platform.isMacOS) return 'Mac';
    if (isOhos) return 'HarmonyOS Device';
    return 'Osmium Client';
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
