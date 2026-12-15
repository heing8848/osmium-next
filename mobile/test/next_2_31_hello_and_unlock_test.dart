import 'dart:ffi';

import 'package:flutter_test/flutter_test.dart';
import 'package:osmium_mobile/core/constants/osmium_constants.dart';
import 'package:osmium_mobile/core/models/host_status.dart';
import 'package:osmium_mobile/core/models/osmium_settings.dart';
import 'package:osmium_mobile/services/engine/osmium_engine.dart';
import 'package:osmium_mobile/services/engine/platform_bridge.dart';
import 'package:osmium_mobile/services/session/remote_session_controller.dart';
import 'package:osmium_mobile/services/signaling/signaling_client.dart';
import 'package:osmium_mobile/services/storage/secure_storage_service.dart';

class _RecordedKey {
  const _RecordedKey(this.vk, this.scan, this.isDown);
  final int vk;
  final int scan;
  final bool isDown;
}

class _FakeUnlockEngine extends OsmiumEngine {
  final List<_RecordedKey> keys = [];
  final List<String> unicodeTexts = [];

  @override
  void sendKey(
    Pointer<Void>? session, {
    required int vk,
    required int scan,
    required bool isDown,
    bool isExtended = false,
  }) {
    keys.add(_RecordedKey(vk, scan, isDown));
  }

  @override
  void sendUnicodeText(Pointer<Void>? session, String text) {
    unicodeTexts.add(text);
  }
}

void main() {
  group('next-2.31 HostSessionStatusDto & PeerWindowsCredential', () {
    test('parses lockScreenPrefersPin and helloFaceSuppressed with backward-compatible defaults', () {
      final modern = HostSessionStatusDto.fromJson({
        'screenLocked': true,
        'credentialPromptActive': false,
        'authPromptKind': 'lock_screen',
        'lockScreenPrefersPin': true,
        'helloFaceSuppressed': true,
      });
      expect(modern.screenLocked, isTrue);
      expect(modern.lockScreenPrefersPin, isTrue);
      expect(modern.helloFaceSuppressed, isTrue);

      final legacy = HostSessionStatusDto.fromJson({
        'screenLocked': true,
        'authPromptKind': 'lock_screen',
      });
      expect(legacy.lockScreenPrefersPin, isFalse);
      expect(legacy.helloFaceSuppressed, isFalse);
    });

    test('resolves PIN on Windows Hello Lock Screen and Password on Password-only hosts', () {
      const both = PeerWindowsCredential(
        password: 'MyStrongPassword!',
        pin: '123456',
        autoUnlockOnLockScreen: true,
      );

      final lockPin = both.resolveSecretForPrompt(
        authPromptKind: 'lock_screen',
        lockScreenPrefersPin: true,
      );
      expect(lockPin.secret, '123456');
      expect(lockPin.usedPin, isTrue);

      final lockPwd = both.resolveSecretForPrompt(
        authPromptKind: 'lock_screen',
        lockScreenPrefersPin: false,
      );
      expect(lockPwd.secret, 'MyStrongPassword!');
      expect(lockPwd.usedPin, isFalse);

      final credUi = both.resolveSecretForPrompt(
        authPromptKind: 'credential_ui',
        lockScreenPrefersPin: false,
      );
      expect(credUi.secret, '123456');
      expect(credUi.usedPin, isTrue);

      final uacPin = both.resolveSecretForPrompt(
        authPromptKind: 'uac',
        lockScreenPrefersPin: true,
      );
      expect(uacPin.secret, '123456');
      expect(uacPin.usedPin, isTrue);

      const pwdOnly = PeerWindowsCredential(password: 'OnlyPwd');
      final fallbackPwd = pwdOnly.resolveSecretForPrompt(
        authPromptKind: 'lock_screen',
        lockScreenPrefersPin: true,
      );
      expect(fallbackPwd.secret, 'OnlyPwd');
      expect(fallbackPwd.usedPin, isFalse);

      const pinOnly = PeerWindowsCredential(pin: '654321');
      final fallbackPin = pinOnly.resolveSecretForPrompt(
        authPromptKind: 'lock_screen',
        lockScreenPrefersPin: false,
      );
      expect(fallbackPin.secret, '654321');
      expect(fallbackPin.usedPin, isTrue);
    });
  });

  group('next-2.31 sendWindowsCredential lock/boot hygiene', () {
    test('never sends VK_SPACE, uses VK_BACK wake + Ctrl+A/Backspace clear + atomic secret\\r', () async {
      final fakeEngine = _FakeUnlockEngine();
      final ctrl = RemoteSessionController(
        engine: fakeEngine,
        platformBridge: PlatformBridge(),
        signaling: SignalingClient(),
        initialSettings: const OsmiumSettings(),
      );
      // Attach a dummy non-null handle only for input-dispatch verification.
      ctrl.debugSetSessionHandleForTest(Pointer<Void>.fromAddress(0x1234));

      final ok = await ctrl.sendWindowsCredential(
        secret: '881234',
        wakeLockScreen: true,
        pressEnter: true,
        isAuto: false,
      );
      expect(ok, isTrue);

      // Must NEVER press Space (0x20), which corrupts already-open Password/PIN boxes!
      expect(fakeEngine.keys.where((k) => k.vk == WinKeys.space.vk), isEmpty);
      // Must NOT send separate VK_RETURN after text (sent atomically as '\r' inside UnicodeText).
      expect(fakeEngine.keys.where((k) => k.vk == WinKeys.enter.vk), isEmpty);

      // Expected sequence: Backspace wake -> Ctrl+A -> Backspace clear
      final vks = fakeEngine.keys.map((k) => '${k.vk}:${k.isDown ? 'D' : 'U'}').toList();
      expect(vks, [
        '${WinKeys.backspace.vk}:D',
        '${WinKeys.backspace.vk}:U',
        '${WinKeys.lCtrl.vk}:D',
        '${WinKeys.byLabel['A']!.vk}:D',
        '${WinKeys.byLabel['A']!.vk}:U',
        '${WinKeys.lCtrl.vk}:U',
        '${WinKeys.backspace.vk}:D',
        '${WinKeys.backspace.vk}:U',
      ]);
      expect(fakeEngine.unicodeTexts, ['881234\r']);

      ctrl.debugSetSessionHandleForTest(null);
      ctrl.dispose();
    });

    test('skips Backspace wake on CredUI dialog while still clearing and sending atomic secret\\r', () async {
      final fakeEngine = _FakeUnlockEngine();
      final ctrl = RemoteSessionController(
        engine: fakeEngine,
        platformBridge: PlatformBridge(),
        signaling: SignalingClient(),
        initialSettings: const OsmiumSettings(),
      );
      ctrl.debugSetSessionHandleForTest(Pointer<Void>.fromAddress(0x1234));

      final ok = await ctrl.sendWindowsCredential(
        secret: '112233',
        wakeLockScreen: false,
        pressEnter: true,
      );
      expect(ok, isTrue);

      final vks = fakeEngine.keys.map((k) => '${k.vk}:${k.isDown ? 'D' : 'U'}').toList();
      expect(vks, [
        '${WinKeys.lCtrl.vk}:D',
        '${WinKeys.byLabel['A']!.vk}:D',
        '${WinKeys.byLabel['A']!.vk}:U',
        '${WinKeys.lCtrl.vk}:U',
        '${WinKeys.backspace.vk}:D',
        '${WinKeys.backspace.vk}:U',
      ]);
      expect(fakeEngine.unicodeTexts, ['112233\r']);

      ctrl.debugSetSessionHandleForTest(null);
      ctrl.dispose();
    });
  });
}
