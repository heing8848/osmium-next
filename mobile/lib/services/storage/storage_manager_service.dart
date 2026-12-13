import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:path_provider/path_provider.dart';

import '../../core/utils/platform_info.dart';
import '../engine/platform_bridge.dart';

enum StorageEntryCategory {
  received,
  staging,
  incompletePart,
  tempCache,
}

class StorageEntry {
  const StorageEntry({
    required this.path,
    required this.name,
    required this.sizeBytes,
    required this.modifiedUtcMs,
    required this.isDirectory,
    required this.category,
    required this.locationLabel,
    this.childCount = 0,
  });

  final String path;
  final String name;
  final int sizeBytes;
  final int modifiedUtcMs;
  final bool isDirectory;
  final StorageEntryCategory category;
  final String locationLabel;
  final int childCount;

  bool get isCacheOrTemp => category != StorageEntryCategory.received;
}

class StorageCleanupResult {
  const StorageCleanupResult({
    required this.freedBytes,
    required this.deletedCount,
    this.failedCount = 0,
  });

  final int freedBytes;
  final int deletedCount;
  final int failedCount;
}

class StorageAuditSnapshot {
  const StorageAuditSnapshot({
    required this.entries,
    required this.receivedBytes,
    required this.stagingBytes,
    required this.incompletePartBytes,
    required this.tempCacheBytes,
    required this.receivedCount,
    required this.cacheAndTempCount,
    required this.scannedAtUtcMs,
  });

  static const empty = StorageAuditSnapshot(
    entries: [],
    receivedBytes: 0,
    stagingBytes: 0,
    incompletePartBytes: 0,
    tempCacheBytes: 0,
    receivedCount: 0,
    cacheAndTempCount: 0,
    scannedAtUtcMs: 0,
  );

  final List<StorageEntry> entries;
  final int receivedBytes;
  final int stagingBytes;
  final int incompletePartBytes;
  final int tempCacheBytes;
  final int receivedCount;
  final int cacheAndTempCount;
  final int scannedAtUtcMs;

  int get cacheAndTempBytes =>
      stagingBytes + incompletePartBytes + tempCacheBytes;
  int get totalBytes => receivedBytes + cacheAndTempBytes;
  int get totalCount => entries.length;
}

class StorageRoots {
  const StorageRoots({
    this.receivedDir = '',
    this.legacyStagingDir = '',
    this.inboxDir = '',
    this.tempStagingDir = '',
    this.tempDir = '',
    this.appGroupIncomingDir = '',
    this.appSupportDir = '',
  });

  final String receivedDir;
  final String legacyStagingDir;
  final String inboxDir;
  final String tempStagingDir;
  final String tempDir;
  final String appGroupIncomingDir;
  final String appSupportDir;
}

/// Inspects and cleans Osmium Next's local storage footprint across iOS/iPadOS,
/// Android, and macOS:
/// - Received files (`OsmiumReceived` / download dir)
/// - Transient share & photo-picker staging copies (`OsmiumSharedIncoming`,
///   `tmp/OsmiumShareStaging`, `Documents/Inbox`, App Group `SharedIncoming`)
/// - Orphaned pre-allocated `.osmium.part` incomplete download fragments
/// - `file_picker` temporary copies, `device_wallpapers` cache, crash logs
class StorageManagerService {
  StorageManagerService({
    PlatformBridge? platformBridge,
    this.rootsResolverForTest,
    this.clearFilePickerTempForTest,
  }) : _bridge = platformBridge;

  final PlatformBridge? _bridge;
  final Future<StorageRoots> Function()? rootsResolverForTest;
  final Future<void> Function()? clearFilePickerTempForTest;

  /// Returns true if [filePath] resides inside an Osmium-owned transient upload
  /// staging directory that is safe to auto-delete once upload finishes/cancels.
  static bool isTransientUploadStagingPath(String filePath) {
    final norm = filePath.replaceAll('\\', '/');
    return norm.contains('/OsmiumShareStaging/') ||
        norm.contains('/OsmiumSharedIncoming/') ||
        norm.contains('/OsmiumShare_') ||
        norm.contains('/file_picker/') ||
        norm.contains('/Documents/Inbox/');
  }

  /// Safely deletes transient upload copies after an upload completes/cancels
  /// without ever touching user files outside staging directories.
  static Future<void> cleanupTransientUploadPaths(
    Iterable<String> sourcePaths,
  ) async {
    final parentDirsToPrune = <String>{};
    for (final raw in sourcePaths) {
      final p = raw.trim();
      if (p.isEmpty || !isTransientUploadStagingPath(p)) continue;
      try {
        final type = FileSystemEntity.typeSync(p, followLinks: false);
        if (type == FileSystemEntityType.file) {
          final f = File(p);
          final parentPath = f.parent.path;
          await f.delete();
          parentDirsToPrune.add(parentPath);
        } else if (type == FileSystemEntityType.directory) {
          await Directory(p).delete(recursive: true);
        }
      } catch (_) {}
    }

    for (final dirPath in parentDirsToPrune) {
      if (!isTransientUploadStagingPath('$dirPath/')) continue;
      try {
        final dir = Directory(dirPath);
        final base = dir.path.replaceAll('\\', '/').split('/').last;
        if (base == 'OsmiumShareStaging' ||
            base == 'OsmiumSharedIncoming' ||
            base == 'Inbox' ||
            base == 'file_picker') {
          continue;
        }
        if (dir.existsSync() && dir.listSync().isEmpty) {
          dir.deleteSync();
        }
      } catch (_) {}
    }
  }

  Future<StorageRoots> resolveRoots() async {
    if (rootsResolverForTest != null) {
      return rootsResolverForTest!();
    }

    String receivedDir = '';
    String legacyStagingDir = '';
    String inboxDir = '';
    String tempStagingDir = '';
    String tempDir = '';
    String appGroupIncomingDir = '';
    String appSupportDir = '';

    final nativeLocs = await _bridge?.getNativeStorageLocations();
    if (nativeLocs != null && nativeLocs.isNotEmpty) {
      receivedDir = nativeLocs['receivedDir'] ?? '';
      legacyStagingDir = nativeLocs['legacyStagingDir'] ?? '';
      inboxDir = nativeLocs['inboxDir'] ?? '';
      tempStagingDir = nativeLocs['tempStagingDir'] ?? '';
      tempDir = nativeLocs['tempDir'] ?? '';
      appGroupIncomingDir = nativeLocs['appGroupIncomingDir'] ?? '';
    }

    try {
      final support = await getApplicationSupportDirectory();
      appSupportDir = support.path;
    } catch (_) {}

    if (tempDir.isEmpty) {
      try {
        tempDir = (await getTemporaryDirectory()).path;
      } catch (_) {
        tempDir = Directory.systemTemp.path;
      }
    }
    if (tempStagingDir.isEmpty && tempDir.isNotEmpty) {
      tempStagingDir = '$tempDir/OsmiumShareStaging';
    }

    if (receivedDir.isEmpty) {
      if (PlatformInfo.defaultDownloadDir.isNotEmpty) {
        receivedDir = PlatformInfo.defaultDownloadDir;
      } else if (PlatformInfo.isAndroid) {
        final pub = Directory('/storage/emulated/0/Download/Osmium');
        if (pub.existsSync()) {
          receivedDir = pub.path;
        } else {
          try {
            final ext = await getExternalStorageDirectory();
            if (ext != null) receivedDir = '${ext.path}/Osmium';
          } catch (_) {}
        }
      } else {
        try {
          final docs = await getApplicationDocumentsDirectory();
          receivedDir = '${docs.path}/OsmiumReceived';
        } catch (_) {}
      }
    }

    if (legacyStagingDir.isEmpty) {
      try {
        final docs = await getApplicationDocumentsDirectory();
        legacyStagingDir = '${docs.path}/OsmiumSharedIncoming';
        if (inboxDir.isEmpty) inboxDir = '${docs.path}/Inbox';
      } catch (_) {}
    }

    return StorageRoots(
      receivedDir: receivedDir,
      legacyStagingDir: legacyStagingDir,
      inboxDir: inboxDir,
      tempStagingDir: tempStagingDir,
      tempDir: tempDir,
      appGroupIncomingDir: appGroupIncomingDir,
      appSupportDir: appSupportDir,
    );
  }

  /// Scans all Osmium-managed storage roots and returns a size-descending
  /// deletion list + exact category totals.
  Future<StorageAuditSnapshot> scan() async {
    final roots = await resolveRoots();
    final entries = <StorageEntry>[];
    final seenPaths = <String>{};

    int receivedBytes = 0;
    int stagingBytes = 0;
    int incompletePartBytes = 0;
    int tempCacheBytes = 0;
    int receivedCount = 0;
    int cacheAndTempCount = 0;

    void addEntry(StorageEntry entry) {
      final normKey = entry.path.replaceAll('\\', '/');
      if (!seenPaths.add(normKey)) return;
      entries.add(entry);
      switch (entry.category) {
        case StorageEntryCategory.received:
          receivedBytes += entry.sizeBytes;
          receivedCount++;
        case StorageEntryCategory.staging:
          stagingBytes += entry.sizeBytes;
          cacheAndTempCount++;
        case StorageEntryCategory.incompletePart:
          incompletePartBytes += entry.sizeBytes;
          cacheAndTempCount++;
        case StorageEntryCategory.tempCache:
          tempCacheBytes += entry.sizeBytes;
          cacheAndTempCount++;
      }
    }

    // 1. Received files & orphaned `.osmium.part` fragments in receivedDir
    if (roots.receivedDir.isNotEmpty) {
      final dir = Directory(roots.receivedDir);
      if (dir.existsSync()) {
        for (final ent in _safeListDir(dir)) {
          final name = _baseName(ent.path);
          if (name.isEmpty || name == '.osmium_probe') continue;
          final stat = _safeStat(ent);
          final isDir = stat.type == FileSystemEntityType.directory;
          if (!isDir && name.endsWith('.osmium.part')) {
            addEntry(
              StorageEntry(
                path: ent.path,
                name: name,
                sizeBytes: stat.size,
                modifiedUtcMs: stat.modified.toUtc().millisecondsSinceEpoch,
                isDirectory: false,
                category: StorageEntryCategory.incompletePart,
                locationLabel: '未完成下载残片',
              ),
            );
            continue;
          }
          // Check nested `.osmium.part` files inside received folders too
          if (isDir) {
            final nestedParts = _findIncompleteParts(Directory(ent.path));
            for (final part in nestedParts) {
              addEntry(part);
            }
          }
          final measured = isDir
              ? _measureDir(Directory(ent.path), excludePartFiles: true)
              : (
                  bytes: stat.size,
                  count: 0,
                  newestModMs: stat.modified.toUtc().millisecondsSinceEpoch,
                );
          addEntry(
            StorageEntry(
              path: ent.path,
              name: name,
              sizeBytes: measured.bytes,
              modifiedUtcMs: stat.modified.toUtc().millisecondsSinceEpoch,
              isDirectory: isDir,
              category: StorageEntryCategory.received,
              locationLabel: '已接收文件',
              childCount: measured.count,
            ),
          );
        }
      }
    }

    // 2. Staging directories (legacy Documents/OsmiumSharedIncoming, tmp/OsmiumShareStaging, Inbox, AppGroup)
    final stagingDirs = <(String, String)>[
      (roots.legacyStagingDir, '历史分享/相册暂存'),
      (roots.tempStagingDir, '发送暂存'),
      (roots.inboxDir, '系统导入暂存'),
      (roots.appGroupIncomingDir, '共享扩展暂存'),
    ];
    for (final (path, label) in stagingDirs) {
      if (path.isEmpty) continue;
      final dir = Directory(path);
      if (!dir.existsSync()) continue;
      for (final ent in _safeListDir(dir)) {
        final name = _baseName(ent.path);
        if (name.isEmpty || name == 'pending_batch.json') continue;
        final stat = _safeStat(ent);
        final isDir = stat.type == FileSystemEntityType.directory;
        final measured = isDir
            ? _measureDir(Directory(ent.path))
            : (bytes: stat.size, count: 0, newestModMs: stat.modified.toUtc().millisecondsSinceEpoch);
        if (measured.bytes <= 0 && !isDir) continue;
        addEntry(
          StorageEntry(
            path: ent.path,
            name: name,
            sizeBytes: measured.bytes,
            modifiedUtcMs: measured.newestModMs > 0
                ? measured.newestModMs
                : stat.modified.toUtc().millisecondsSinceEpoch,
            isDirectory: isDir,
            category: StorageEntryCategory.staging,
            locationLabel: label,
            childCount: measured.count,
          ),
        );
      }
    }

    // 3. Temporary files (`file_picker`, `OsmiumShare_*`, `OsmiumDownloads`)
    if (roots.tempDir.isNotEmpty) {
      final dir = Directory(roots.tempDir);
      if (dir.existsSync()) {
        final stagingNorm = roots.tempStagingDir.replaceAll('\\', '/');
        for (final ent in _safeListDir(dir)) {
          final norm = ent.path.replaceAll('\\', '/');
          if (norm == stagingNorm) continue;
          final name = _baseName(ent.path);
          if (name.isEmpty) continue;
          // On desktop/Android shared systemTemp, only include Osmium & file_picker dirs.
          // On iOS sandboxed app tmp/, all entries belong to Osmium Next.
          final isRelevant =
              PlatformInfo.isIOS ||
              name.startsWith('Osmium') ||
              name.toLowerCase().contains('file_picker');
          if (!isRelevant) continue;
          final stat = _safeStat(ent);
          final isDir = stat.type == FileSystemEntityType.directory;
          final measured = isDir
              ? _measureDir(Directory(ent.path))
              : (
                  bytes: stat.size,
                  count: 0,
                  newestModMs: stat.modified.toUtc().millisecondsSinceEpoch,
                );
          if (measured.bytes <= 0) continue;
          addEntry(
            StorageEntry(
              path: ent.path,
              name: name,
              sizeBytes: measured.bytes,
              modifiedUtcMs: stat.modified.toUtc().millisecondsSinceEpoch,
              isDirectory: isDir,
              category: StorageEntryCategory.tempCache,
              locationLabel: '临时选择缓存',
              childCount: measured.count,
            ),
          );
        }
      }
    }

    // 4. App support caches (wallpapers + crash log)
    if (roots.appSupportDir.isNotEmpty) {
      final wpDir = Directory('${roots.appSupportDir}/device_wallpapers');
      if (wpDir.existsSync()) {
        final measured = _measureDir(wpDir);
        if (measured.bytes > 0) {
          final stat = _safeStat(wpDir);
          addEntry(
            StorageEntry(
              path: wpDir.path,
              name: '设备壁纸预览缓存',
              sizeBytes: measured.bytes,
              modifiedUtcMs: stat.modified.toUtc().millisecondsSinceEpoch,
              isDirectory: true,
              category: StorageEntryCategory.tempCache,
              locationLabel: '应用缓存',
              childCount: measured.count,
            ),
          );
        }
      }
      final crashLog = File('${roots.appSupportDir}/flutter-crash.log');
      if (crashLog.existsSync()) {
        final stat = _safeStat(crashLog);
        if (stat.size > 0) {
          addEntry(
            StorageEntry(
              path: crashLog.path,
              name: '崩溃诊断日志 (flutter-crash.log)',
              sizeBytes: stat.size,
              modifiedUtcMs: stat.modified.toUtc().millisecondsSinceEpoch,
              isDirectory: false,
              category: StorageEntryCategory.tempCache,
              locationLabel: '应用缓存',
            ),
          );
        }
      }
    }

    entries.sort((a, b) {
      final sizeCmp = b.sizeBytes.compareTo(a.sizeBytes);
      if (sizeCmp != 0) return sizeCmp;
      return b.modifiedUtcMs.compareTo(a.modifiedUtcMs);
    });

    return StorageAuditSnapshot(
      entries: entries,
      receivedBytes: receivedBytes,
      stagingBytes: stagingBytes,
      incompletePartBytes: incompletePartBytes,
      tempCacheBytes: tempCacheBytes,
      receivedCount: receivedCount,
      cacheAndTempCount: cacheAndTempCount,
      scannedAtUtcMs: DateTime.now().toUtc().millisecondsSinceEpoch,
    );
  }

  /// Deletes the user-selected [items] (files or folders recursively).
  Future<StorageCleanupResult> deleteEntries(
    Iterable<StorageEntry> items,
  ) async {
    int freed = 0;
    int deleted = 0;
    int failed = 0;

    for (final item in items) {
      try {
        final type = FileSystemEntity.typeSync(item.path, followLinks: false);
        if (type == FileSystemEntityType.notFound) continue;
        final actualSize = type == FileSystemEntityType.directory
            ? _measureDir(Directory(item.path)).bytes
            : _safeStat(File(item.path)).size;
        if (type == FileSystemEntityType.directory) {
          await Directory(item.path).delete(recursive: true);
        } else {
          await File(item.path).delete();
        }
        freed += actualSize > 0 ? actualSize : item.sizeBytes;
        deleted++;
      } catch (_) {
        failed++;
      }
    }

    return StorageCleanupResult(
      freedBytes: freed,
      deletedCount: deleted,
      failedCount: failed,
    );
  }

  /// Deletes all staging copies, incomplete `.osmium.part` fragments, and temp
  /// caches while preserving completed user received files.
  Future<StorageCleanupResult> clearCacheAndTemp() async {
    final before = await scan();
    final targets = before.entries
        .where((e) => e.isCacheOrTemp)
        .toList(growable: false);
    final dartRes = await deleteEntries(targets);
    await _clearFilePickerTempSafe();
    final nativeRes = await _bridge?.cleanupNativeStorage(
      mode: 'cache',
      minAgeSeconds: 0,
    );
    return StorageCleanupResult(
      freedBytes: dartRes.freedBytes + (nativeRes?.freedBytes ?? 0),
      deletedCount: dartRes.deletedCount + (nativeRes?.deletedCount ?? 0),
      failedCount: dartRes.failedCount,
    );
  }

  /// 「清空并删除」— deletes ALL received files AND ALL staging/temp/fragments.
  Future<StorageCleanupResult> clearAllAndDelete() async {
    final before = await scan();
    final dartRes = await deleteEntries(before.entries);
    await _clearFilePickerTempSafe();
    final nativeRes = await _bridge?.cleanupNativeStorage(
      mode: 'all',
      minAgeSeconds: 0,
    );
    return StorageCleanupResult(
      freedBytes: dartRes.freedBytes + (nativeRes?.freedBytes ?? 0),
      deletedCount: dartRes.deletedCount + (nativeRes?.deletedCount ?? 0),
      failedCount: dartRes.failedCount,
    );
  }

  /// Silent background startup sweep: removes stale staging/temp leftovers
  /// (>30 min old) and orphaned `.osmium.part` fragments (>1 hour old),
  /// NEVER deleting completed user files in `OsmiumReceived`.
  Future<StorageCleanupResult> autoSweepStaleOnStartup({
    Duration stagingMaxAge = const Duration(minutes: 30),
    Duration partMaxAge = const Duration(hours: 1),
  }) async {
    final nowMs = DateTime.now().toUtc().millisecondsSinceEpoch;
    final snap = await scan();
    final staleTargets = <StorageEntry>[];
    for (final e in snap.entries) {
      if (e.category == StorageEntryCategory.received) continue;
      if (e.category == StorageEntryCategory.tempCache &&
          e.locationLabel == '应用缓存') {
        continue;
      }
      final ageMs = nowMs - e.modifiedUtcMs;
      final thresholdMs = e.category == StorageEntryCategory.incompletePart
          ? partMaxAge.inMilliseconds
          : stagingMaxAge.inMilliseconds;
      if (ageMs >= thresholdMs) {
        staleTargets.add(e);
      }
    }
    final dartRes = await deleteEntries(staleTargets);
    final nativeRes = await _bridge?.cleanupNativeStorage(
      mode: 'cache',
      minAgeSeconds: stagingMaxAge.inSeconds,
    );
    return StorageCleanupResult(
      freedBytes: dartRes.freedBytes + (nativeRes?.freedBytes ?? 0),
      deletedCount: dartRes.deletedCount + (nativeRes?.deletedCount ?? 0),
      failedCount: dartRes.failedCount,
    );
  }

  Future<void> _clearFilePickerTempSafe() async {
    if (clearFilePickerTempForTest != null) {
      await clearFilePickerTempForTest!();
      return;
    }
    try {
      await FilePicker.platform.clearTemporaryFiles();
    } catch (_) {}
  }

  static List<FileSystemEntity> _safeListDir(Directory dir) {
    try {
      return dir.listSync(followLinks: false);
    } catch (_) {
      return const [];
    }
  }

  static FileStat _safeStat(FileSystemEntity ent) {
    try {
      return ent.statSync();
    } catch (_) {
      return FileStat.statSync(ent.path);
    }
  }

  static String _baseName(String path) {
    final parts = path.replaceAll('\\', '/').split('/');
    for (var i = parts.length - 1; i >= 0; i--) {
      if (parts[i].isNotEmpty) return parts[i];
    }
    return '';
  }

  static ({int bytes, int count, int newestModMs}) _measureDir(
    Directory dir, {
    bool excludePartFiles = false,
  }) {
    var total = 0;
    var count = 0;
    var newestModMs = 0;
    try {
      for (final ent in dir.listSync(recursive: true, followLinks: false)) {
        if (ent is File) {
          if (excludePartFiles && ent.path.endsWith('.osmium.part')) continue;
          try {
            final st = ent.statSync();
            total += st.size;
            count++;
            final ms = st.modified.toUtc().millisecondsSinceEpoch;
            if (ms > newestModMs) newestModMs = ms;
          } catch (_) {}
        }
      }
    } catch (_) {}
    return (bytes: total, count: count, newestModMs: newestModMs);
  }

  static List<StorageEntry> _findIncompleteParts(Directory dir) {
    final found = <StorageEntry>[];
    try {
      for (final ent in dir.listSync(recursive: true, followLinks: false)) {
        if (ent is File && ent.path.endsWith('.osmium.part')) {
          try {
            final stat = ent.statSync();
            found.add(
              StorageEntry(
                path: ent.path,
                name: _baseName(ent.path),
                sizeBytes: stat.size,
                modifiedUtcMs: stat.modified.toUtc().millisecondsSinceEpoch,
                isDirectory: false,
                category: StorageEntryCategory.incompletePart,
                locationLabel: '未完成下载残片',
              ),
            );
          } catch (_) {}
        }
      }
    } catch (_) {}
    return found;
  }

  static String formatBytes(int bytes) {
    if (bytes <= 0) return '0 B';
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) {
      return '${(bytes / 1024).toStringAsFixed(1)} KB';
    }
    if (bytes < 1024 * 1024 * 1024) {
      return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
    }
    return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
  }
}
