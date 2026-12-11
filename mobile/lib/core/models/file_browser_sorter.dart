import 'dart:io';

import '../../services/session/aux_channel.dart';

/// Windows-Explorer-compatible file browser sort columns.
enum FileSortColumn { name, modified, type, size }

/// Immutable sort state: clicking a new column sorts ascending (A→Z / Old→New /
/// Type A→Z / Small→Large); clicking the active column toggles ascending ↔ descending.
class FileSortState {
  const FileSortState({
    this.column = FileSortColumn.name,
    this.ascending = true,
  });

  final FileSortColumn column;
  final bool ascending;

  FileSortState toggle(FileSortColumn tapped) {
    if (tapped == column) {
      return FileSortState(column: column, ascending: !ascending);
    }
    return FileSortState(column: tapped, ascending: true);
  }

  String indicatorFor(FileSortColumn col) {
    if (col != column) return '';
    return ascending ? ' ▲' : ' ▼';
  }
}

/// Pre-stat'd local file/folder entry so sorting and rendering never perform
/// repeated synchronous disk I/O during list scroll or sort toggles.
class LocalFsItem {
  const LocalFsItem({
    required this.entity,
    required this.name,
    required this.path,
    required this.isDirectory,
    required this.sizeBytes,
    required this.modifiedUtcMs,
    required this.typeLabel,
  });

  final FileSystemEntity entity;
  final String name;
  final String path;
  final bool isDirectory;
  final int sizeBytes;
  final int modifiedUtcMs;
  final String typeLabel;

  factory LocalFsItem.fromEntity(FileSystemEntity entity) {
    final isDir = entity is Directory;
    final cleanPath = entity.path.replaceAll('\\', '/');
    final parts = cleanPath.split('/').where((s) => s.isNotEmpty).toList();
    final name = parts.isNotEmpty ? parts.last : entity.path;
    var size = 0;
    var mtimeMs = 0;
    try {
      final st = entity.statSync();
      mtimeMs = st.modified.toUtc().millisecondsSinceEpoch;
      if (!isDir && st.size >= 0) {
        size = st.size;
      }
    } catch (_) {}
    final typeLabel = isDir ? '文件夹' : FileBrowserSorter.extensionTypeLabel(name);
    return LocalFsItem(
      entity: entity,
      name: name,
      path: entity.path,
      isDirectory: isDir,
      sizeBytes: size,
      modifiedUtcMs: mtimeMs,
      typeLabel: typeLabel,
    );
  }
}

/// Shared pure Windows-Explorer-style natural file sorter used by both
/// `StandaloneFileTransferPage` and `FileTransferSheet`.
class FileBrowserSorter {
  const FileBrowserSorter._();

  static String extensionTypeLabel(String name) {
    final dot = name.lastIndexOf('.');
    if (dot <= 0 || dot >= name.length - 1) return '文件';
    final ext = name.substring(dot + 1).trim().toUpperCase();
    return ext.isEmpty ? '文件' : '$ext 文件';
  }

  /// Natural case-insensitive alphanumeric comparator (`file2.txt` < `file10.txt`).
  static int compareNatural(String a, String b) {
    final la = a.toLowerCase();
    final lb = b.toLowerCase();
    var ia = 0;
    var ib = 0;
    while (ia < la.length && ib < lb.length) {
      final ca = la.codeUnitAt(ia);
      final cb = lb.codeUnitAt(ib);
      final aDigit = ca >= 48 && ca <= 57;
      final bDigit = cb >= 48 && cb <= 57;
      if (aDigit && bDigit) {
        var ja = ia;
        while (ja < la.length &&
            la.codeUnitAt(ja) >= 48 &&
            la.codeUnitAt(ja) <= 57) {
          ja++;
        }
        var jb = ib;
        while (jb < lb.length &&
            lb.codeUnitAt(jb) >= 48 &&
            lb.codeUnitAt(jb) <= 57) {
          jb++;
        }
        final numA = BigInt.parse(la.substring(ia, ja));
        final numB = BigInt.parse(lb.substring(ib, jb));
        final cmp = numA.compareTo(numB);
        if (cmp != 0) return cmp;
        final lenCmp = (ja - ia).compareTo(jb - ib);
        if (lenCmp != 0) return lenCmp;
        ia = ja;
        ib = jb;
      } else {
        if (ca != cb) return ca.compareTo(cb);
        ia++;
        ib++;
      }
    }
    if (ia < la.length) return 1;
    if (ib < lb.length) return -1;
    return a.compareTo(b);
  }

  static int _rank({required bool isDrive, required bool isDirectory}) {
    if (isDrive) return 0;
    if (isDirectory) return 1;
    return 2;
  }

  static int _compareCore({
    required bool aDrive,
    required bool aDir,
    required String aName,
    required int aModifiedMs,
    required String aType,
    required int aSize,
    required bool bDrive,
    required bool bDir,
    required String bName,
    required int bModifiedMs,
    required String bType,
    required int bSize,
    required FileSortState state,
  }) {
    final rankCmp = _rank(
      isDrive: aDrive,
      isDirectory: aDir,
    ).compareTo(_rank(isDrive: bDrive, isDirectory: bDir));
    if (rankCmp != 0) return rankCmp;

    int cmp;
    switch (state.column) {
      case FileSortColumn.name:
        cmp = compareNatural(aName, bName);
        break;
      case FileSortColumn.modified:
        cmp = aModifiedMs.compareTo(bModifiedMs);
        break;
      case FileSortColumn.type:
        cmp = compareNatural(aType, bType);
        break;
      case FileSortColumn.size:
        cmp = aSize.compareTo(bSize);
        break;
    }

    if (cmp == 0) {
      cmp = compareNatural(aName, bName);
    }
    return state.ascending ? cmp : -cmp;
  }

  static List<RemoteFsEntry> sortRemoteEntries(
    List<RemoteFsEntry> entries,
    FileSortState state,
  ) {
    final copy = List<RemoteFsEntry>.from(entries);
    copy.sort(
      (a, b) => _compareCore(
        aDrive: a.isDrive,
        aDir: a.isDirectory,
        aName: a.name,
        aModifiedMs: a.modifiedUtcMs,
        aType: a.typeLabel.isNotEmpty
            ? a.typeLabel
            : (a.isDirectory ? '文件夹' : extensionTypeLabel(a.name)),
        aSize: a.sizeBytes,
        bDrive: b.isDrive,
        bDir: b.isDirectory,
        bName: b.name,
        bModifiedMs: b.modifiedUtcMs,
        bType: b.typeLabel.isNotEmpty
            ? b.typeLabel
            : (b.isDirectory ? '文件夹' : extensionTypeLabel(b.name)),
        bSize: b.sizeBytes,
        state: state,
      ),
    );
    return copy;
  }

  static List<LocalFsItem> sortLocalEntries(
    List<LocalFsItem> entries,
    FileSortState state,
  ) {
    final copy = List<LocalFsItem>.from(entries);
    copy.sort(
      (a, b) => _compareCore(
        aDrive: false,
        aDir: a.isDirectory,
        aName: a.name,
        aModifiedMs: a.modifiedUtcMs,
        aType: a.typeLabel,
        aSize: a.sizeBytes,
        bDrive: false,
        bDir: b.isDirectory,
        bName: b.name,
        bModifiedMs: b.modifiedUtcMs,
        bType: b.typeLabel,
        bSize: b.sizeBytes,
        state: state,
      ),
    );
    return copy;
  }

  static String formatShortDate(int utcMs) {
    if (utcMs <= 0) return '';
    final dt = DateTime.fromMillisecondsSinceEpoch(utcMs, isUtc: true).toLocal();
    final y = dt.year.toString().padLeft(4, '0');
    final m = dt.month.toString().padLeft(2, '0');
    final d = dt.day.toString().padLeft(2, '0');
    final hh = dt.hour.toString().padLeft(2, '0');
    final mm = dt.minute.toString().padLeft(2, '0');
    return '$y/$m/$d $hh:$mm';
  }
}
