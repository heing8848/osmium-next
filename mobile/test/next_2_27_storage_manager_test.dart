import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_miuix/miuix.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:osmium_mobile/services/storage/storage_manager_service.dart';
import 'package:osmium_mobile/ui/storage/storage_manager_page.dart';

void main() {
  group('next-2.27 StorageManagerService & Leak Elimination', () {
    late Directory sandbox;
    late Directory receivedDir;
    late Directory legacyStagingDir;
    late Directory tempStagingDir;
    late Directory tempDir;
    late Directory appGroupDir;
    late Directory appSupportDir;
    var pickerClearedCount = 0;

    StorageManagerService createService() {
      return StorageManagerService(
        rootsResolverForTest: () async => StorageRoots(
          receivedDir: receivedDir.path,
          legacyStagingDir: legacyStagingDir.path,
          tempStagingDir: tempStagingDir.path,
          tempDir: tempDir.path,
          appGroupIncomingDir: appGroupDir.path,
          appSupportDir: appSupportDir.path,
        ),
        clearFilePickerTempForTest: () async {
          pickerClearedCount++;
        },
      );
    }

    File writeBytes(Directory dir, String relPath, int byteCount) {
      final f = File('${dir.path}/$relPath');
      f.parent.createSync(recursive: true);
      f.writeAsBytesSync(List<int>.filled(byteCount, 0x41));
      return f;
    }

    setUp(() {
      pickerClearedCount = 0;
      sandbox = Directory.systemTemp.createTempSync('osmium_storage_test_');
      receivedDir = Directory('${sandbox.path}/Documents/OsmiumReceived')
        ..createSync(recursive: true);
      legacyStagingDir =
          Directory('${sandbox.path}/Documents/OsmiumSharedIncoming')
            ..createSync(recursive: true);
      tempDir = Directory('${sandbox.path}/tmp')..createSync(recursive: true);
      tempStagingDir = Directory('${tempDir.path}/OsmiumShareStaging')
        ..createSync(recursive: true);
      appGroupDir = Directory('${sandbox.path}/AppGroup/SharedIncoming')
        ..createSync(recursive: true);
      appSupportDir = Directory('${sandbox.path}/AppSupport')
        ..createSync(recursive: true);
    });

    tearDown(() {
      try {
        if (sandbox.existsSync()) sandbox.deleteSync(recursive: true);
      } catch (_) {}
    });

    test('scan() categorizes received, staging, incomplete .osmium.part & temp sorted largest-first', () async {
      writeBytes(receivedDir, 'movie.mp4', 4000);
      writeBytes(receivedDir, 'aborted.iso.osmium.part', 9000);
      writeBytes(legacyStagingDir, 'batch1/photo.heic', 6000);
      writeBytes(tempDir, 'file_picker/big.ipa', 3000);

      final snap = await createService().scan();
      expect(snap.receivedBytes, 4000);
      expect(snap.incompletePartBytes, 9000);
      expect(snap.stagingBytes, 6000);
      expect(snap.tempCacheBytes, 3000);
      expect(snap.totalBytes, 22000);
      expect(snap.entries.first.name, 'aborted.iso.osmium.part');
      expect(snap.entries.first.category, StorageEntryCategory.incompletePart);
      expect(snap.entries[1].sizeBytes, 6000);
      expect(snap.entries[2].name, 'movie.mp4');
    });

    test('clearCacheAndTemp() removes staging/part/temp while preserving received files', () async {
      final keep = writeBytes(receivedDir, 'keep_me.pdf', 5000);
      final part = writeBytes(receivedDir, 'broken.zip.osmium.part', 8000);
      final staged = writeBytes(legacyStagingDir, 'photos_1/a.mov', 7000);
      final pickerTmp = writeBytes(tempDir, 'file_picker/temp.bin', 2000);

      final svc = createService();
      final res = await svc.clearCacheAndTemp();
      expect(res.deletedCount, greaterThanOrEqualTo(3));
      expect(res.freedBytes, greaterThanOrEqualTo(17000));
      expect(pickerClearedCount, 1);

      expect(keep.existsSync(), isTrue);
      expect(part.existsSync(), isFalse);
      expect(staged.existsSync(), isFalse);
      expect(pickerTmp.existsSync(), isFalse);

      final after = await svc.scan();
      expect(after.receivedBytes, 5000);
      expect(after.cacheAndTempBytes, 0);
    });

    test('clearAllAndDelete() empties EVERYTHING including received files', () async {
      writeBytes(receivedDir, 'a.mp4', 5000);
      writeBytes(receivedDir, 'sub/b.bin', 3000);
      writeBytes(legacyStagingDir, 'batch/c.jpg', 4000);

      final svc = createService();
      final res = await svc.clearAllAndDelete();
      expect(res.freedBytes, greaterThanOrEqualTo(12000));
      expect(pickerClearedCount, 1);

      final after = await svc.scan();
      expect(after.totalBytes, 0);
      expect(after.totalCount, 0);
    });

    test('cleanupTransientUploadPaths() deletes staging files & prunes batch dir, NEVER deletes received files', () async {
      final received = writeBytes(receivedDir, 'important.docx', 1024);
      final staged = writeBytes(tempStagingDir, 'photos_999/pic.jpg', 2048);

      await StorageManagerService.cleanupTransientUploadPaths([
        received.path,
        staged.path,
      ]);

      expect(received.existsSync(), isTrue);
      expect(staged.existsSync(), isFalse);
      expect(staged.parent.existsSync(), isFalse);
      expect(tempStagingDir.existsSync(), isTrue);
    });

    test('autoSweepStaleOnStartup() deletes old staging/part only, keeps fresh staging & all received', () async {
      final received = writeBytes(receivedDir, 'old_received.zip', 4000);
      final oldPart = writeBytes(receivedDir, 'old.bin.osmium.part', 5000);
      final oldStaged = writeBytes(legacyStagingDir, 'old_batch/x.mov', 3000);
      final freshStaged = writeBytes(tempStagingDir, 'fresh_batch/y.mov', 2000);

      final twoHoursAgo = DateTime.now().subtract(const Duration(hours: 2));
      received.setLastModifiedSync(twoHoursAgo);
      oldPart.setLastModifiedSync(twoHoursAgo);
      oldStaged.setLastModifiedSync(twoHoursAgo);

      await createService().autoSweepStaleOnStartup();

      expect(received.existsSync(), isTrue);
      expect(oldPart.existsSync(), isFalse);
      expect(oldStaged.existsSync(), isFalse);
      expect(freshStaged.existsSync(), isTrue);
    });

    testWidgets('StorageManagerPage renders deletion list, Clear Cache & Clear-and-Delete flows', (tester) async {
      final recFile = writeBytes(receivedDir, 'video_received.mp4', 8192);
      final partFile = writeBytes(receivedDir, 'stuck.gguf.osmium.part', 16384);
      final stagedFile = writeBytes(legacyStagingDir, 'photos_7/huge.mov', 12288);

      final svc = createService();
      await tester.pumpWidget(
        ProviderScope(
          child: MiuixTheme(
            data: MiuixThemeData.light(),
            child: MaterialApp(
              home: StorageManagerPage(serviceOverride: svc),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Deletion list shows all 3 items
      expect(find.text('stuck.gguf.osmium.part'), findsOneWidget);
      expect(find.text('photos_7'), findsOneWidget);
      expect(find.text('video_received.mp4'), findsOneWidget);

      // Tap 「一键清理缓存」 -> deletes .osmium.part & staging, keeps received
      await tester.tap(
        find.byKey(const ValueKey<String>('storage_clear_cache_btn')),
      );
      for (var i = 0; i < 10; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 30)),
        );
        await tester.pump();
      }
      await tester.pumpAndSettle();

      expect(partFile.existsSync(), isFalse);
      expect(stagedFile.existsSync(), isFalse);
      expect(recFile.existsSync(), isTrue);
      expect(find.text('video_received.mp4'), findsOneWidget);
      expect(find.text('photos_7'), findsNothing);

      // Tap 「清空并删除」 -> confirmation dialog -> empties received too!
      await tester.tap(
        find.byKey(const ValueKey<String>('storage_clear_all_delete_btn')),
      );
      await tester.pumpAndSettle();
      expect(find.text('确认清空并删除全部？'), findsOneWidget);

      await tester.tap(find.text('确认清空并删除'));
      for (var i = 0; i < 10; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 30)),
        );
        await tester.pump();
      }
      await tester.pumpAndSettle();

      expect(recFile.existsSync(), isFalse);
      expect(find.text('0 B'), findsWidgets);
      expect(find.text('此分类下暂无文件占用'), findsOneWidget);

      // Drain banner dismiss timer cleanly before test teardown
      await tester.pump(const Duration(seconds: 5));
    });

    test('iOS AppDelegate & aux_channel leak-prevention invariants hold', () {
      final repoRoot = Directory.current.parent.path;
      final appDelegate = File('$repoRoot/mobile/ios/Runner/AppDelegate.swift')
          .readAsStringSync();
      final aux = File('$repoRoot/mobile/lib/services/session/aux_channel.dart')
          .readAsStringSync();

      expect(appDelegate, contains('OsmiumShareStaging'));
      expect(appDelegate, contains('case "getStorageLocations":'));
      expect(appDelegate, contains('case "cleanupNativeStorage":'));
      expect(appDelegate, contains('.osmium.part'));
      expect(aux, contains('cleanupTransientUploadPaths'));
    });
  });
}
