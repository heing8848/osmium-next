import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:path_provider/path_provider.dart';

import '../../core/utils/platform_info.dart';
import '../storage/storage_manager_service.dart';
import 'aux_bulk_tcp.dart';

enum AuxTransferType {
  clipboardText(1),
  clipboardImage(2),
  fileBatch(3),
  desktopWallpaper(4),
  fileSegment(5),
  fileControl(6);

  const AuxTransferType(this.wireValue);
  final int wireValue;

  static AuxTransferType? fromWire(int v) => switch (v) {
    1 => AuxTransferType.clipboardText,
    2 => AuxTransferType.clipboardImage,
    3 => AuxTransferType.fileBatch,
    4 => AuxTransferType.desktopWallpaper,
    5 => AuxTransferType.fileSegment,
    6 => AuxTransferType.fileControl,
    _ => null,
  };
}

class RemoteFsEntry {
  const RemoteFsEntry({
    required this.name,
    required this.fullPath,
    required this.isDirectory,
    required this.isDrive,
    required this.specialKind,
    required this.sizeBytes,
    required this.modifiedUtcMs,
    required this.typeLabel,
  });

  final String name;
  final String fullPath;
  final bool isDirectory;
  final bool isDrive;
  final String specialKind;
  final int sizeBytes;
  final int modifiedUtcMs;
  final String typeLabel;

  factory RemoteFsEntry.fromJson(Map<String, dynamic> j) => RemoteFsEntry(
    name: (j['name'] ?? '').toString(),
    fullPath: (j['path'] ?? '').toString(),
    isDirectory: j['isDir'] == true,
    isDrive: j['isDrive'] == true,
    specialKind: (j['special'] ?? '').toString(),
    sizeBytes: (j['size'] as num?)?.toInt() ?? 0,
    modifiedUtcMs: (j['mtime'] as num?)?.toInt() ?? 0,
    typeLabel: (j['type'] ?? '').toString(),
  );
}

class RemoteFsListResult {
  const RemoteFsListResult({
    required this.ok,
    required this.hostName,
    required this.currentPath,
    required this.parentPath,
    required this.entries,
    this.error,
  });

  final bool ok;
  final String hostName;
  final String currentPath;
  final String parentPath;
  final List<RemoteFsEntry> entries;
  final String? error;

  factory RemoteFsListResult.fromJson(Map<String, dynamic> j) {
    final raw = (j['entries'] as List<dynamic>?) ?? const [];
    return RemoteFsListResult(
      ok: j['ok'] == true,
      hostName: (j['host'] ?? '').toString(),
      currentPath: (j['path'] ?? '').toString(),
      parentPath: (j['parent'] ?? '').toString(),
      entries: raw
          .whereType<Map<String, dynamic>>()
          .map(RemoteFsEntry.fromJson)
          .toList(growable: false),
      error: j['error']?.toString(),
    );
  }
}

class RemoteFsOpResult {
  const RemoteFsOpResult({
    required this.ok,
    this.path,
    this.groupId,
    this.error,
  });

  final bool ok;
  final String? path;
  final String? groupId;
  final String? error;

  factory RemoteFsOpResult.fromJson(Map<String, dynamic> j) => RemoteFsOpResult(
    ok: j['ok'] == true,
    path: j['path']?.toString(),
    groupId: j['groupId']?.toString(),
    error: j['error']?.toString(),
  );
}

enum DirectTransferStatus {
  queued,
  transferring,
  paused,
  completed,
  cancelled,
  failed,
  rejected,
}

class DirectTransferSnapshot {
  const DirectTransferSnapshot({
    required this.groupId,
    required this.isOutgoing,
    required this.displayName,
    required this.isFolder,
    required this.totalFiles,
    required this.completedFiles,
    required this.transferredBytes,
    required this.totalBytes,
    required this.speedBytesPerSec,
    required this.activeThreads,
    required this.status,
    this.savedPath,
    this.errorMessage,
  });

  final String groupId;
  final bool isOutgoing;
  final String displayName;
  final bool isFolder;
  final int totalFiles;
  final int completedFiles;
  final int transferredBytes;
  final int totalBytes;
  final double speedBytesPerSec;
  final int activeThreads;
  final DirectTransferStatus status;
  final String? savedPath;
  final String? errorMessage;

  double get progress {
    if (status == DirectTransferStatus.completed) return 1.0;
    if (totalBytes <= 0) return 0.0;
    return (transferredBytes / totalBytes).clamp(0.0, 1.0);
  }
}

class AuxTransferProgressEvent {
  const AuxTransferProgressEvent({
    required this.isOutgoing,
    required this.type,
    required this.summaryName,
    required this.transferredBytes,
    required this.totalBytes,
    required this.completed,
    this.failed = false,
    this.message = '',
  });

  final bool isOutgoing;
  final AuxTransferType type;
  final String summaryName;
  final int transferredBytes;
  final int totalBytes;
  final bool completed;
  final bool failed;
  final String message;

  double get progress =>
      totalBytes <= 0 ? 0.0 : (transferredBytes / totalBytes).clamp(0.0, 1.0);
}

class _DirectSegmentJob {
  const _DirectSegmentJob({
    required this.sourcePath,
    required this.relPath,
    required this.isDirectory,
    required this.fileSize,
    required this.offset,
    required this.length,
    required this.segIndex,
    required this.segCount,
  });

  final String sourcePath;
  final String relPath;
  final bool isDirectory;
  final int fileSize;
  final int offset;
  final int length;
  final int segIndex;
  final int segCount;
}

class _DirectSegmentMeta {
  const _DirectSegmentMeta({
    required this.groupId,
    required this.groupDisplayName,
    required this.groupIsFolder,
    required this.groupTotalFiles,
    required this.groupTotalBytes,
    required this.relPath,
    required this.isDirectory,
    required this.fileSize,
    required this.offset,
    required this.length,
    required this.segIndex,
    required this.segCount,
    this.targetDir,
  });

  final String groupId;
  final String groupDisplayName;
  final bool groupIsFolder;
  final int groupTotalFiles;
  final int groupTotalBytes;
  final String relPath;
  final bool isDirectory;
  final int fileSize;
  final int offset;
  final int length;
  final int segIndex;
  final int segCount;
  final String? targetDir;

  Map<String, dynamic> toJson() => {
    'g': groupId,
    'gname': groupDisplayName,
    'gdir': groupIsFolder,
    'gfiles': groupTotalFiles,
    'gtotal': groupTotalBytes,
    'rel': relPath,
    'dir': isDirectory,
    'fsize': fileSize,
    'off': offset,
    'len': length,
    'si': segIndex,
    'sc': segCount,
    if (targetDir != null && targetDir!.isNotEmpty) 'tdir': targetDir,
  };

  static _DirectSegmentMeta? fromJson(Map<String, dynamic> j) {
    final g = (j['g'] ?? '').toString();
    final rel = (j['rel'] ?? '').toString();
    if (g.isEmpty || rel.isEmpty) return null;
    return _DirectSegmentMeta(
      groupId: g,
      groupDisplayName: (j['gname'] ?? rel).toString(),
      groupIsFolder: j['gdir'] == true,
      groupTotalFiles: (j['gfiles'] as num?)?.toInt() ?? 1,
      groupTotalBytes: (j['gtotal'] as num?)?.toInt() ?? 0,
      relPath: rel,
      isDirectory: j['dir'] == true,
      fileSize: (j['fsize'] as num?)?.toInt() ?? 0,
      offset: (j['off'] as num?)?.toInt() ?? 0,
      length: (j['len'] as num?)?.toInt() ?? 0,
      segIndex: (j['si'] as num?)?.toInt() ?? 0,
      segCount: math.max(1, (j['sc'] as num?)?.toInt() ?? 1),
      targetDir: j['tdir']?.toString(),
    );
  }
}

class _OutgoingDirectGroup {
  _OutgoingDirectGroup({
    required this.groupId,
    required this.displayName,
    required this.isFolder,
    required this.totalFiles,
    required this.totalBytes,
    required this.jobs,
    required this.maxThreads,
    this.targetDirectory,
  }) : _lastReportMs = DateTime.now().millisecondsSinceEpoch,
       _speedWindowStartMs = DateTime.now().millisecondsSinceEpoch;

  final String groupId;
  final String displayName;
  final bool isFolder;
  final int totalFiles;
  final int totalBytes;
  final Queue<_DirectSegmentJob> jobs;
  final int maxThreads;
  final String? targetDirectory;

  final Map<String, int> _fileSegDone = {};
  int transferredBytes = 0;
  int completedFiles = 0;
  int activeThreads = 0;
  int _lastReportMs;
  int _speedWindowStartMs;
  int _speedWindowBytes = 0;
  double smoothedSpeed = 0;
  DirectTransferStatus status = DirectTransferStatus.transferring;
  String? errorMessage;

  bool isPaused = false;
  bool isCancelled = false;
  bool hasError = false;

  void pause() {
    if (status == DirectTransferStatus.completed ||
        status == DirectTransferStatus.cancelled ||
        status == DirectTransferStatus.failed) {
      return;
    }
    isPaused = true;
    status = DirectTransferStatus.paused;
    smoothedSpeed = 0;
  }

  void resume() {
    if (status != DirectTransferStatus.paused) return;
    isPaused = false;
    status = DirectTransferStatus.transferring;
    _speedWindowStartMs = DateTime.now().millisecondsSinceEpoch;
    _speedWindowBytes = 0;
  }

  void setPaused(bool paused) {
    if (status == DirectTransferStatus.completed ||
        status == DirectTransferStatus.cancelled ||
        status == DirectTransferStatus.failed) {
      return;
    }
    status = paused
        ? DirectTransferStatus.paused
        : DirectTransferStatus.transferring;
    if (paused) smoothedSpeed = 0;
  }

  void cancel() {
    if (status == DirectTransferStatus.completed) return;
    isCancelled = true;
    isPaused = false;
    status = DirectTransferStatus.cancelled;
    smoothedSpeed = 0;
  }

  void markFailed(String msg) {
    hasError = true;
    status = DirectTransferStatus.failed;
    errorMessage = msg;
    smoothedSpeed = 0;
  }

  void markRejected(String msg) {
    hasError = true;
    status = DirectTransferStatus.rejected;
    errorMessage = msg;
    smoothedSpeed = 0;
  }

  void markCompleted() {
    status = DirectTransferStatus.completed;
    transferredBytes = totalBytes;
    completedFiles = totalFiles;
    smoothedSpeed = 0;
    activeThreads = 0;
  }

  bool markSegmentCompleted(String relPath, int segCount) {
    final next = (_fileSegDone[relPath] ?? 0) + 1;
    _fileSegDone[relPath] = next;
    if (next >= math.max(1, segCount)) {
      completedFiles = math.min(totalFiles, completedFiles + 1);
      return true;
    }
    return false;
  }

  bool addTransferredBytes(int delta) {
    if (delta <= 0) return false;
    transferredBytes = math.min(totalBytes, transferredBytes + delta);
    _speedWindowBytes += delta;
    final now = DateTime.now().millisecondsSinceEpoch;
    final dt = now - _speedWindowStartMs;
    if (dt >= 400) {
      final inst = _speedWindowBytes * 1000.0 / dt;
      smoothedSpeed = smoothedSpeed <= 0
          ? inst
          : (smoothedSpeed * 0.65 + inst * 0.35);
      _speedWindowStartMs = now;
      _speedWindowBytes = 0;
    }
    if (now - _lastReportMs >= 200) {
      _lastReportMs = now;
      return true;
    }
    return false;
  }

  DirectTransferSnapshot toSnapshot() => DirectTransferSnapshot(
    groupId: groupId,
    isOutgoing: true,
    displayName: displayName,
    isFolder: isFolder,
    totalFiles: totalFiles,
    completedFiles: completedFiles,
    transferredBytes: transferredBytes,
    totalBytes: totalBytes,
    speedBytesPerSec: smoothedSpeed,
    activeThreads: math.max(0, activeThreads),
    status: status,
    errorMessage: errorMessage,
  );
}

class _IncomingDirectFileState {
  _IncomingDirectFileState({
    required this.finalPath,
    required this.fileSize,
    required this.segCount,
    int writeBufCap = 262144,
  }) : partPath = '$finalPath.osmium.part',
       _writeBufCap = writeBufCap.clamp(65536, 1048576) {
    final parent = File(finalPath).parent;
    if (!parent.existsSync()) {
      parent.createSync(recursive: true);
    }
    handle = File(partPath).openSync(mode: FileMode.write);
    if (fileSize > 0) {
      try {
        handle!.truncateSync(fileSize);
      } catch (_) {}
    }
  }

  final String finalPath;
  final String partPath;
  final int fileSize;
  final int segCount;
  RandomAccessFile? handle;
  int completedSegments = 0;
  bool finalized = false;

  final int _writeBufCap;
  Uint8List? _writeBuf;
  int _writeBufLen = 0;
  int _writeBufStartOffset = -1;

  void _flushWriteBuffer() {
    final h = handle;
    final buf = _writeBuf;
    if (h == null || buf == null || _writeBufLen <= 0 || _writeBufStartOffset < 0) {
      return;
    }
    h.setPositionSync(_writeBufStartOffset);
    h.writeFromSync(buf, 0, _writeBufLen);
    _writeBufStartOffset += _writeBufLen;
    _writeBufLen = 0;
  }

  void writeAt(int offset, Uint8List data) {
    final h = handle;
    if (h == null) throw const FileSystemException('Target handle closed');
    if (data.isEmpty) return;

    // Flush if non-contiguous (e.g. interleaved second lane) or buffer would overflow
    if (_writeBufLen > 0 &&
        (offset != _writeBufStartOffset + _writeBufLen ||
            _writeBufLen + data.length > _writeBufCap)) {
      _flushWriteBuffer();
    }

    if (data.length >= _writeBufCap) {
      h.setPositionSync(offset);
      h.writeFromSync(data);
      _writeBufStartOffset = offset + data.length;
      return;
    }

    _writeBuf ??= Uint8List(_writeBufCap);
    if (_writeBufLen == 0) {
      _writeBufStartOffset = offset;
    }
    _writeBuf!.setRange(_writeBufLen, _writeBufLen + data.length, data);
    _writeBufLen += data.length;
  }

  bool markSegmentComplete() {
    if (finalized) return false;
    _flushWriteBuffer();
    completedSegments++;
    if (completedSegments >= segCount) {
      finalized = true;
      _writeBuf = null;
      try {
        handle?.flushSync();
      } catch (_) {}
      try {
        handle?.closeSync();
      } catch (_) {}
      handle = null;
      final dst = File(finalPath);
      if (dst.existsSync()) {
        try {
          dst.deleteSync();
        } catch (_) {}
      }
      File(partPath).renameSync(finalPath);
      return true;
    }
    return false;
  }

  void dispose({required bool deleteIncompletePart}) {
    _writeBuf = null;
    _writeBufLen = 0;
    try {
      handle?.closeSync();
    } catch (_) {}
    handle = null;
    if (deleteIncompletePart && !finalized) {
      try {
        final f = File(partPath);
        if (f.existsSync()) f.deleteSync();
      } catch (_) {}
    }
  }
}

class _IncomingDirectGroup {
  _IncomingDirectGroup({
    required this.groupId,
    required this.displayName,
    required this.isFolder,
    required this.totalFiles,
    required this.totalBytes,
    required this.baseDownloadDir,
    this.writeBufCap = 262144,
  }) : _lastReportMs = DateTime.now().millisecondsSinceEpoch,
       _speedWindowStartMs = DateTime.now().millisecondsSinceEpoch;

  final String groupId;
  final String displayName;
  final bool isFolder;
  final int totalFiles;
  final int totalBytes;
  final String baseDownloadDir;
  final int writeBufCap;

  final Map<String, _IncomingDirectFileState> files = {};
  final List<String> completedPaths = [];
  int transferredBytes = 0;
  int completedFiles = 0;
  int activeSegments = 0;
  int _lastReportMs;
  int _speedWindowStartMs;
  int _speedWindowBytes = 0;
  double smoothedSpeed = 0;
  DirectTransferStatus status = DirectTransferStatus.transferring;
  String? savedPath;
  String? errorMessage;

  _IncomingDirectFileState getOrOpenFile(
    String relPath,
    int fileSize,
    int segCount,
  ) {
    final norm = _sanitizeRelativePath(relPath);
    return files.putIfAbsent(norm, () {
      final finalPath = _resolveFinalPath(baseDownloadDir, norm);
      savedPath ??= isFolder ? baseDownloadDir : finalPath;
      return _IncomingDirectFileState(
        finalPath: finalPath,
        fileSize: fileSize,
        segCount: math.max(1, segCount),
        writeBufCap: writeBufCap,
      );
    });
  }

  void ensureDirectory(String relPath) {
    final norm = _sanitizeRelativePath(relPath);
    final dirPath = _resolveFinalPath(baseDownloadDir, norm);
    final d = Directory(dirPath);
    if (!d.existsSync()) {
      d.createSync(recursive: true);
    }
    savedPath ??= dirPath;
  }

  bool addReceivedBytes(int delta) {
    if (delta <= 0) return false;
    transferredBytes = totalBytes > 0
        ? math.min(totalBytes, transferredBytes + delta)
        : transferredBytes + delta;
    _speedWindowBytes += delta;
    final now = DateTime.now().millisecondsSinceEpoch;
    final dt = now - _speedWindowStartMs;
    if (dt >= 400) {
      final inst = _speedWindowBytes * 1000.0 / dt;
      smoothedSpeed = smoothedSpeed <= 0
          ? inst
          : (smoothedSpeed * 0.65 + inst * 0.35);
      _speedWindowStartMs = now;
      _speedWindowBytes = 0;
    }
    if (now - _lastReportMs >= 200) {
      _lastReportMs = now;
      return true;
    }
    return false;
  }

  bool onFileCompleted(String finalPath) {
    completedPaths.add(finalPath);
    completedFiles = math.min(math.max(1, totalFiles), completedFiles + 1);
    savedPath ??= isFolder ? baseDownloadDir : finalPath;
    if (completedFiles >= math.max(1, totalFiles) &&
        (totalBytes <= 0 || transferredBytes >= totalBytes)) {
      status = DirectTransferStatus.completed;
      transferredBytes = totalBytes;
      smoothedSpeed = 0;
      activeSegments = 0;
      return true;
    }
    return false;
  }

  void setPaused(bool paused) {
    if (status == DirectTransferStatus.completed ||
        status == DirectTransferStatus.cancelled ||
        status == DirectTransferStatus.failed) {
      return;
    }
    status = paused
        ? DirectTransferStatus.paused
        : DirectTransferStatus.transferring;
    if (paused) smoothedSpeed = 0;
  }

  void cancel() {
    if (status == DirectTransferStatus.completed) return;
    status = DirectTransferStatus.cancelled;
    smoothedSpeed = 0;
    activeSegments = 0;
    for (final f in files.values) {
      f.dispose(deleteIncompletePart: true);
    }
    files.clear();
  }

  void dispose() {
    for (final f in files.values) {
      f.dispose(deleteIncompletePart: status != DirectTransferStatus.completed);
    }
    files.clear();
  }

  DirectTransferSnapshot toSnapshot() => DirectTransferSnapshot(
    groupId: groupId,
    isOutgoing: false,
    displayName: displayName,
    isFolder: isFolder,
    totalFiles: math.max(1, totalFiles),
    completedFiles: completedFiles,
    transferredBytes: transferredBytes,
    totalBytes: totalBytes,
    speedBytesPerSec: smoothedSpeed,
    activeThreads: math.max(0, activeSegments),
    status: status,
    savedPath: savedPath ?? baseDownloadDir,
    errorMessage: errorMessage,
  );

  static String _sanitizeRelativePath(String relPath) {
    final parts = relPath
        .replaceAll('\\', '/')
        .split('/')
        .map((s) => s.trim())
        .where((s) => s.isNotEmpty && s != '.' && s != '..')
        .toList();
    return parts.isEmpty ? 'file.bin' : parts.join('/');
  }

  static String _resolveFinalPath(String baseDir, String sanitizedRel) {
    return '$baseDir/$sanitizedRel';
  }
}

class _OutgoingTransfer {
  _OutgoingTransfer({
    required this.id,
    required this.type,
    this.payload,
    this.streamHeader,
    this.streamFile,
    this.streamFileOffset = 0,
    this.streamFileLength = 0,
    required this.totalBytes,
    required this.itemCount,
    required this.summaryName,
    required this.totalChunks,
    required this.chunkSize,
    this.directGroup,
    this.completer,
    this.onDataBytesAcked,
  }) : createdMs = DateTime.now().millisecondsSinceEpoch,
       lastActivityMs = DateTime.now().millisecondsSinceEpoch,
       lastKeepAliveMs = DateTime.now().millisecondsSinceEpoch;

  final int id;
  final AuxTransferType type;
  final Uint8List? payload;
  final Uint8List? streamHeader;
  RandomAccessFile? streamFile;
  final int streamFileOffset;
  final int streamFileLength;
  final int totalBytes;
  final int itemCount;
  final String summaryName;
  final int totalChunks;
  final int chunkSize;
  final _OutgoingDirectGroup? directGroup;
  final Completer<bool>? completer;
  final void Function(int deltaBytes)? onDataBytesAcked;

  bool startAccepted = false;
  int baseSeq = 0;
  int nextSendSeq = 0;
  int lastReportedDataBytes = 0;
  int createdMs;
  int lastStartSendMs = 0;
  int lastActivityMs;
  int lastKeepAliveMs;
  final Map<int, int> inFlightLastSentMs = {};
  final Set<int> acked = {};

  bool get isPaused => directGroup?.isPaused == true;
  bool get isCancelled => directGroup?.isCancelled == true;

  Uint8List readChunk(int seq, int chunkSize) {
    final start = seq * chunkSize;
    final end = math.min(totalBytes, start + chunkSize);
    final len = math.max(0, end - start);
    if (len == 0) return Uint8List(0);

    final mem = payload;
    if (mem != null) {
      return Uint8List.sublistView(mem, start, end);
    }

    final hdr = streamHeader!;
    final out = Uint8List(len);
    var dstOff = 0;
    var cur = start;

    if (cur < hdr.length) {
      final take = math.min(len, hdr.length - cur);
      out.setRange(0, take, hdr, cur);
      dstOff += take;
      cur += take;
    }

    final rem = len - dstOff;
    if (rem > 0 && streamFile != null) {
      final filePos = streamFileOffset + (cur - hdr.length);
      streamFile!.setPositionSync(filePos);
      final read = streamFile!.readIntoSync(out, dstOff, dstOff + rem);
      if (read < rem) {
        return Uint8List.sublistView(out, 0, dstOff + read);
      }
    }
    return out;
  }

  void closeStream() {
    try {
      streamFile?.closeSync();
    } catch (_) {}
    streamFile = null;
  }
}

class _IncomingTransfer {
  _IncomingTransfer({
    required this.id,
    required this.type,
    required this.totalBytes,
    required this.totalChunks,
    required this.itemCount,
    required this.summaryName,
  }) : lastActivityMs = DateTime.now().millisecondsSinceEpoch;

  final int id;
  final AuxTransferType type;
  final int totalBytes;
  final int totalChunks;
  final int itemCount;
  final String summaryName;

  int baseSeq = 0;
  int receivedBytes = 0;
  int lastActivityMs;
  int lastAckSentMs = 0;
  bool ackDirty = false;
  int chunksSinceAck = 0;
  final Map<int, Uint8List> outOfOrder = {};
  final BytesBuilder assembled = BytesBuilder(copy: false);

  // Streaming state for AuxTransferType.fileSegment
  final BytesBuilder segHeaderBuf = BytesBuilder(copy: false);
  int segHeaderTotalLen = -1;
  _DirectSegmentMeta? segMeta;
  _IncomingDirectGroup? directGroup;
  _IncomingDirectFileState? directFile;
  int segDataWritten = 0;
  bool segFailed = false;
}

class AuxTransferChannel {
  AuxTransferChannel({
    required bool Function(Uint8List data) sendRaw,
    bool reliableUnderlyingTransport = false,
  }) : _reliableUnderlyingTransport = reliableUnderlyingTransport,
       _startRetransmitMs = reliableUnderlyingTransport ? 1500 : 250,
       _chunkRetransmitMs = reliableUnderlyingTransport ? 5000 : 120,
       _maxBurst = reliableUnderlyingTransport ? 24 : 24 {
    _sendRaw = sendRaw;
    _bulkTcp = AuxBulkTcpAccelerator(
      sendFileControl: _sendFileControlJson,
      onIncomingLane: _serveIncomingBulkTcpLane,
      isStandaloneFullSpeed: () => _standaloneFullSpeed,
    );
    _pumpTimer = Timer.periodic(
      const Duration(milliseconds: 2),
      (_) => _pump(),
    );
    unawaited(_resolveDownloadDirectory());
  }

  late final AuxBulkTcpAccelerator _bulkTcp;
  bool get isBulkTcpActive => _bulkTcp.isActive;

  static const int _kindFeatureConfig = 1;
  static const int _kindFeatureConfigAck = 2;
  static const int _kindTransferStart = 10;
  static const int _kindTransferStartAck = 11;
  static const int _kindTransferChunk = 12;
  static const int _kindTransferAck = 13;
  static const int _kindTransferCancel = 14;
  static const int _kindTransferKeepAlive = 15;
  static const int _kindBandwidthProfile = 19;
  static const int _kindHostContext = 20;

  static const int _chunkSize = 1160;
  static const int _nonFragUdpChunkSize = 1120;
  static const int _reliableBulkChunkSize = 15360;
  static const int _maxReceiveWindowSize = 1024;
  static const int _multiThreadMinBytes = 2 * 1024 * 1024;
  static const int _defaultThreads = 6;
  static const int _maxThreads = 12;

  static final List<int> _crc32Table = _buildCrc32Table();

  late final bool Function(Uint8List data) _sendRaw;
  final bool _reliableUnderlyingTransport;
  final int _startRetransmitMs;
  final int _chunkRetransmitMs;
  final int _maxBurst;
  int _peerMaxChunkSize = _chunkSize;
  bool _standaloneFullSpeed = false;
  int _writeBufferBytes = 262144;
  int _windowScaleMode = 0; // 0=Balanced (1x), 1=Conservative (0.5x), 2=High (2x)
  int _multiThreadMinBytesOverride = 0; // 0=Auto (2MB)

  void configureTransferTuning({
    int bufferSizeKb = 256,
    int windowScaleMode = 0,
    int multiThreadMinMb = 0,
  }) {
    _writeBufferBytes = (bufferSizeKb.clamp(64, 1024)) * 1024;
    _windowScaleMode = windowScaleMode.clamp(0, 2);
    _multiThreadMinBytesOverride = multiThreadMinMb <= 0
        ? 0
        : (multiThreadMinMb.clamp(1, 32) * 1024 * 1024);
  }

  int get _effectiveMultiThreadMinBytes =>
      _multiThreadMinBytesOverride > 0
          ? _multiThreadMinBytesOverride
          : _multiThreadMinBytes;

  double get _windowMultiplier => switch (_windowScaleMode) {
    1 => 0.5,
    2 => 2.0,
    _ => 1.0,
  };

  Uint8List? _pendingFeatureConfigPacket;
  int _pendingFeatureConfigSeq = 0;
  int _lastFeatureConfigSendMs = 0;
  int _featureConfigRetriesLeft = 0;
  int _outgoingPumpCursor = 0;

  int get _localAdvertisedChunkSize =>
      _reliableUnderlyingTransport ? _reliableBulkChunkSize : _nonFragUdpChunkSize;

  int get _negotiatedChunkSize => math
      .min(_localAdvertisedChunkSize, _peerMaxChunkSize)
      .clamp(512, _reliableBulkChunkSize);

  static bool _isPriorityControlType(AuxTransferType type) =>
      type == AuxTransferType.fileControl ||
      type == AuxTransferType.clipboardText;

  int _effectiveWindowSize(int chunkSize, int activeLanes) {
    final lanes = math.max(1, activeLanes);
    final base = chunkSize >= 8192
        ? (_standaloneFullSpeed
              ? (192 ~/ lanes).clamp(16, 128)
              : (64 ~/ lanes).clamp(12, 48))
        : (_standaloneFullSpeed
              ? (768 ~/ lanes).clamp(64, 384)
              : (192 ~/ lanes).clamp(32, 128));
    return (base * _windowMultiplier).round().clamp(8, _maxReceiveWindowSize);
  }

  int _effectiveMaxBurst(int chunkSize, int activeLanes) {
    final lanes = math.max(1, activeLanes);
    final base = chunkSize >= 8192
        ? (_standaloneFullSpeed
              ? (24 ~/ lanes).clamp(4, 16)
              : (12 ~/ lanes).clamp(3, 8))
        : (_standaloneFullSpeed
              ? ((_reliableUnderlyingTransport ? 64 : 80) ~/ lanes).clamp(8, 32)
              : (_maxBurst ~/ lanes).clamp(8, _maxBurst));
    return (base * _windowMultiplier).round().clamp(3, 96);
  }

  bool get hasActiveTransfers => _outgoing.isNotEmpty || _incoming.isNotEmpty;
  Timer? _pumpTimer;
  int _nextId = 1;
  int _configSeq = 0;
  int _lastHostContextSeq = 0;
  bool _disposed = false;
  String _downloadDirPath = '';

  final Map<int, _OutgoingTransfer> _outgoing = {};
  final Map<int, _IncomingTransfer> _incoming = {};
  final Map<int, (int totalChunks, int completedAtMs)>
  _recentlyCompletedIncoming = {};
  final Map<String, _OutgoingDirectGroup> _directOutgoingGroups = {};
  final Map<String, _IncomingDirectGroup> _directIncomingGroups = {};
  final Map<String, Completer<Map<String, dynamic>>> _pendingFileControlRpcs =
      {};
  int _rpcSeq = 0;

  final _clipboardTextCtrl = StreamController<String>.broadcast();
  final _clipboardImageCtrl = StreamController<Uint8List>.broadcast();
  final _filesReceivedCtrl = StreamController<List<String>>.broadcast();
  final _desktopWallpaperCtrl = StreamController<Uint8List>.broadcast();
  final _progressCtrl = StreamController<AuxTransferProgressEvent>.broadcast();
  final _directTransfersCtrl =
      StreamController<List<DirectTransferSnapshot>>.broadcast();
  final _hostContextCtrl = StreamController<Map<String, dynamic>>.broadcast();

  Stream<String> get clipboardTextStream => _clipboardTextCtrl.stream;
  Stream<Uint8List> get clipboardImageStream => _clipboardImageCtrl.stream;
  Stream<List<String>> get filesReceivedStream => _filesReceivedCtrl.stream;
  Stream<Uint8List> get desktopWallpaperStream => _desktopWallpaperCtrl.stream;
  Stream<AuxTransferProgressEvent> get progressStream => _progressCtrl.stream;
  Stream<List<DirectTransferSnapshot>> get directTransfersStream =>
      _directTransfersCtrl.stream;
  Stream<Map<String, dynamic>> get hostContextStream => _hostContextCtrl.stream;

  String get downloadDirectoryPath =>
      _downloadDirPath.isNotEmpty ? _downloadDirPath : PlatformInfo.defaultDownloadDir;

  Future<String> _resolveDownloadDirectory() async {
    if (_downloadDirPath.isNotEmpty) return _downloadDirPath;
    // Prefer pre-resolved native visible directory (on iOS/iPadOS this is
    // <AppContainer>/Documents/OsmiumReceived, visible in Apple "Files" app —
    // eliminates the race condition that previously latched tmp/OsmiumDownloads!).
    final nativeDl = PlatformInfo.defaultDownloadDir;
    if (nativeDl.isNotEmpty) {
      try {
        final dir = Directory(nativeDl);
        if (!dir.existsSync()) dir.createSync(recursive: true);
        _downloadDirPath = dir.path;
        return _downloadDirPath;
      } catch (_) {}
    }
    if (Platform.isAndroid) {
      try {
        final pub = Directory('/storage/emulated/0/Download/Osmium');
        if (!pub.existsSync()) pub.createSync(recursive: true);
        final probe = File('${pub.path}/.osmium_probe');
        probe.writeAsBytesSync(const [1]);
        probe.deleteSync();
        _downloadDirPath = pub.path;
        return _downloadDirPath;
      } catch (_) {}
      try {
        final ext = await getExternalStorageDirectory();
        if (ext != null) {
          final dir = Directory('${ext.path}/Osmium');
          if (!dir.existsSync()) dir.createSync(recursive: true);
          _downloadDirPath = dir.path;
          return _downloadDirPath;
        }
      } catch (_) {}
    }
    if (Platform.isMacOS) {
      try {
        final dl = await getDownloadsDirectory();
        if (dl != null) {
          final dir = Directory('${dl.path}/Osmium');
          if (!dir.existsSync()) dir.createSync(recursive: true);
          _downloadDirPath = dir.path;
          return _downloadDirPath;
        }
      } catch (_) {}
    }
    try {
      final appDoc = await getApplicationDocumentsDirectory();
      final fallback = Directory('${appDoc.path}/OsmiumReceived');
      if (!fallback.existsSync()) fallback.createSync(recursive: true);
      _downloadDirPath = fallback.path;
      return _downloadDirPath;
    } catch (_) {
      return _syncDownloadDir();
    }
  }

  String _syncDownloadDir() {
    if (_downloadDirPath.isNotEmpty) return _downloadDirPath;
    final nativeDl = PlatformInfo.defaultDownloadDir;
    if (nativeDl.isNotEmpty) {
      try {
        final dir = Directory(nativeDl);
        if (!dir.existsSync()) dir.createSync(recursive: true);
        _downloadDirPath = dir.path;
        return _downloadDirPath;
      } catch (_) {}
    }
    if (Platform.isAndroid) {
      try {
        final pub = Directory('/storage/emulated/0/Download/Osmium');
        if (!pub.existsSync()) pub.createSync(recursive: true);
        _downloadDirPath = pub.path;
        return _downloadDirPath;
      } catch (_) {}
    }
    if (Platform.isIOS) {
      // Even if getDeviceProfile() hasn't run yet, derive <AppContainer>/Documents/OsmiumReceived
      // from Directory.systemTemp (<AppContainer>/tmp) so files NEVER hide in invisible tmp/!
      try {
        final containerRoot = Directory.systemTemp.parent;
        final docs = Directory('${containerRoot.path}/Documents/OsmiumReceived');
        if (!docs.existsSync()) docs.createSync(recursive: true);
        _downloadDirPath = docs.path;
        return _downloadDirPath;
      } catch (_) {}
    }
    final tmp = Directory('${Directory.systemTemp.path}/OsmiumDownloads');
    if (!tmp.existsSync()) tmp.createSync(recursive: true);
    _downloadDirPath = tmp.path;
    return _downloadDirPath;
  }

  List<DirectTransferSnapshot> getDirectTransfersSnapshot() {
    final list = <DirectTransferSnapshot>[
      for (final g in _directOutgoingGroups.values) g.toSnapshot(),
      for (final g in _directIncomingGroups.values) g.toSnapshot(),
    ];
    return List<DirectTransferSnapshot>.unmodifiable(list);
  }

  void _emitDirectTransfers() {
    if (_disposed || _directTransfersCtrl.isClosed) return;
    _directTransfersCtrl.add(getDirectTransfersSnapshot());
  }

  void sendFeatureConfig({
    required bool sharedClipboard,
    required bool fileTransfer,
    int maxFileMb = 0,
    int maxClipMb = 32,
  }) {
    if (_disposed) return;
    _configSeq++;
    final bd = ByteData(15);
    bd.setUint8(0, _kindFeatureConfig);
    bd.setUint32(1, _configSeq, Endian.little);
    bd.setUint8(5, sharedClipboard ? 1 : 0);
    bd.setUint8(6, fileTransfer ? 1 : 0);
    // FileTransferDirection enum on Windows Host:
    // 0 = Bidirectional, 1 = ControllerToHostOnly, 2 = HostToControllerOnly
    bd.setUint8(7, 0);
    // 0 = unlimited file size
    bd.setUint16(
      8,
      maxFileMb <= 0 ? 0 : maxFileMb.clamp(1, 65535),
      Endian.little,
    );
    bd.setUint16(10, maxClipMb.clamp(1, 64), Endian.little);
    bd.setUint16(12, _localAdvertisedChunkSize, Endian.little);
    bd.setUint8(14, _standaloneFullSpeed ? 1 : 0);
    final pkt = Uint8List.fromList(bd.buffer.asUint8List());
    _pendingFeatureConfigPacket = pkt;
    _pendingFeatureConfigSeq = _configSeq;
    _lastFeatureConfigSendMs = DateTime.now().millisecondsSinceEpoch;
    _featureConfigRetriesLeft = 6;
    _sendRaw(pkt);
  }

  void sendClipboardText(String text) {
    if (_disposed || text.isEmpty) return;
    final bytes = Uint8List.fromList(utf8.encode(text));
    _startOutgoingMemory(
      AuxTransferType.clipboardText,
      bytes,
      1,
      'clipboard.txt',
    );
  }

  void sendClipboardImage(Uint8List pngBytes, {int maxBytes = 32 * 1024 * 1024}) {
    if (_disposed || pngBytes.isEmpty || pngBytes.length > maxBytes) return;
    _startOutgoingMemory(
      AuxTransferType.clipboardImage,
      pngBytes,
      1,
      'clipboard.png',
    );
  }

  static bool _isEncodedImageBytes(Uint8List bytes) {
    if (bytes.length >= 8 &&
        bytes[0] == 0x89 &&
        bytes[1] == 0x50 &&
        bytes[2] == 0x4E &&
        bytes[3] == 0x47 &&
        bytes[4] == 0x0D &&
        bytes[5] == 0x0A &&
        bytes[6] == 0x1A &&
        bytes[7] == 0x0A) {
      return true;
    }
    if (bytes.length >= 3 &&
        bytes[0] == 0xFF &&
        bytes[1] == 0xD8 &&
        bytes[2] == 0xFF) {
      return true;
    }
    if (bytes.length >= 2 && bytes[0] == 0x42 && bytes[1] == 0x4D) {
      return true;
    }
    if (bytes.length >= 12 &&
        bytes[0] == 0x52 &&
        bytes[1] == 0x49 &&
        bytes[2] == 0x46 &&
        bytes[3] == 0x46 &&
        bytes[8] == 0x57 &&
        bytes[9] == 0x45 &&
        bytes[10] == 0x42 &&
        bytes[11] == 0x50) {
      return true;
    }
    return false;
  }

  static Uint8List? _wrapDibAsBmp(Uint8List dib) {
    if (dib.length < 40) return null;
    final bd = ByteData.sublistView(dib);
    final headerSize = bd.getUint32(0, Endian.little);
    if (headerSize < 40 || headerSize > dib.length) return null;
    final bpp = bd.getUint16(14, Endian.little);
    final compression = bd.getUint32(16, Endian.little);
    var clrUsed = bd.getUint32(32, Endian.little);
    if (clrUsed == 0 && bpp <= 8) clrUsed = 1 << bpp;
    var extraMasks = 0;
    if (headerSize == 40 && compression == 3) extraMasks = 12;
    final pixelOffset = 14 + headerSize + extraMasks + clrUsed * 4;
    final totalSize = 14 + dib.length;
    final bmp = Uint8List(totalSize);
    final outBd = ByteData.sublistView(bmp);
    bmp[0] = 0x42; // 'B'
    bmp[1] = 0x4D; // 'M'
    outBd.setUint32(2, totalSize, Endian.little);
    outBd.setUint32(10, pixelOffset, Endian.little);
    bmp.setRange(14, totalSize, dib);
    return bmp;
  }

  Future<void> sendFile(File file) async {
    if (_disposed || !await file.exists()) return;
    await startDirectTransfer([file.path]);
  }

  void sendBandwidthProfile({required bool standaloneFullSpeed}) {
    if (_disposed) return;
    _standaloneFullSpeed = standaloneFullSpeed;
    _sendRaw(
      Uint8List.fromList([_kindBandwidthProfile, standaloneFullSpeed ? 1 : 0]),
    );
  }

  bool _sendFileControlJson(Map<String, dynamic> body) {
    if (_disposed) return false;
    final payload = Uint8List.fromList(utf8.encode(jsonEncode(body)));
    _startOutgoingMemory(AuxTransferType.fileControl, payload, 1, 'fs_ctrl');
    return true;
  }

  Future<Map<String, dynamic>?> _sendFileControlRpc(
    Map<String, dynamic> body, {
    Duration timeout = const Duration(seconds: 12),
  }) async {
    if (_disposed) return null;
    final reqId =
        'm_${++_rpcSeq}_${DateTime.now().millisecondsSinceEpoch}';
    final comp = Completer<Map<String, dynamic>>();
    _pendingFileControlRpcs[reqId] = comp;
    final req = Map<String, dynamic>.from(body)..['id'] = reqId;
    if (!_sendFileControlJson(req)) {
      _pendingFileControlRpcs.remove(reqId);
      return null;
    }
    try {
      return await comp.future.timeout(timeout);
    } catch (_) {
      return null;
    } finally {
      _pendingFileControlRpcs.remove(reqId);
    }
  }

  void _handleFileControlJson(String rawJson) {
    if (_disposed || rawJson.isEmpty) return;
    Map<String, dynamic> env;
    try {
      final decoded = jsonDecode(rawJson);
      if (decoded is! Map<String, dynamic>) return;
      env = decoded;
    } catch (_) {
      return;
    }
    final op = (env['op'] ?? '').toString();
    if (_bulkTcp.handleFileControlMessage(env)) return;
    if (op == 'list_res' ||
        op == 'mkdir_res' ||
        op == 'pull_res' ||
        op == 'default_dir_res') {
      final reqId = (env['id'] ?? '').toString();
      final comp = _pendingFileControlRpcs.remove(reqId);
      if (comp != null && !comp.isCompleted) {
        comp.complete(env);
      }
      return;
    }
    if (op == 'transfer_op') {
      final gid = (env['groupId'] ?? '').toString();
      final action = (env['action'] ?? '').toString();
      if (gid.isEmpty) return;
      switch (action) {
        case 'pause':
          pauseDirectTransfer(gid);
          break;
        case 'resume':
          resumeDirectTransfer(gid);
          break;
        case 'cancel':
          cancelDirectTransfer(gid);
          break;
      }
    }
  }

  Future<RemoteFsListResult> listRemoteDirectory(String path) async {
    final resp = await _sendFileControlRpc({'op': 'list', 'path': path});
    if (resp == null || resp['list'] is! Map<String, dynamic>) {
      return RemoteFsListResult(
        ok: false,
        hostName: '',
        currentPath: path,
        parentPath: '',
        entries: const [],
        error: '读取远程目录超时，请稍后重试',
      );
    }
    return RemoteFsListResult.fromJson(resp['list'] as Map<String, dynamic>);
  }

  Future<RemoteFsOpResult> createRemoteDirectory(
    String parentPath,
    String name,
  ) async {
    final resp = await _sendFileControlRpc({
      'op': 'mkdir',
      'path': parentPath,
      'name': name,
    });
    if (resp == null || resp['res'] is! Map<String, dynamic>) {
      return const RemoteFsOpResult(ok: false, error: '新建远程文件夹超时');
    }
    return RemoteFsOpResult.fromJson(resp['res'] as Map<String, dynamic>);
  }

  Future<String?> getRemoteDefaultDirectory() async {
    final resp = await _sendFileControlRpc(
      {'op': 'default_dir'},
      timeout: const Duration(seconds: 6),
    );
    if (resp == null || resp['res'] is! Map<String, dynamic>) return null;
    final res = RemoteFsOpResult.fromJson(resp['res'] as Map<String, dynamic>);
    return res.ok ? res.path : null;
  }

  Future<RemoteFsOpResult> requestRemotePull(
    List<String> remotePaths, {
    String? destDir,
    int threads = _defaultThreads,
  }) async {
    if (remotePaths.isEmpty) {
      return const RemoteFsOpResult(ok: false, error: '未选择文件或文件夹');
    }
    final resp = await _sendFileControlRpc({
      'op': 'pull',
      'paths': remotePaths,
      if (destDir != null && destDir.isNotEmpty) 'destDir': destDir,
      'threads': threads.clamp(1, _maxThreads),
    }, timeout: const Duration(seconds: 20));
    if (resp == null || resp['res'] is! Map<String, dynamic>) {
      return const RemoteFsOpResult(ok: false, error: '请求远程下载超时');
    }
    return RemoteFsOpResult.fromJson(resp['res'] as Map<String, dynamic>);
  }

  void _sendRemoteTransferOp(String groupId, String action) {
    if (_disposed || groupId.isEmpty) return;
    _sendFileControlJson({
      'op': 'transfer_op',
      'groupId': groupId,
      'action': action,
    });
  }

  /// Starts an unlimited-size, multi-threaded (MDM-style) file or folder transfer.
  Future<String?> startDirectTransfer(
    List<String> sourcePaths, {
    int threadCount = _defaultThreads,
    String? targetDirectory,
  }) async {
    if (_disposed || sourcePaths.isEmpty) return null;
    final workers = threadCount.clamp(1, _maxThreads);
    final rand = math.Random.secure();
    final groupId = List<int>.generate(
      6,
      (_) => rand.nextInt(256),
    ).map((b) => b.toRadixString(16).padLeft(2, '0')).join();

    final jobs = Queue<_DirectSegmentJob>();
    final usedRootNames = <String>{};
    var totalBytes = 0;
    var totalFiles = 0;
    var topLevelCount = 0;
    var hasFolder = false;
    var firstName = '';

    String makeUniqueName(String name) {
      var candidate = name;
      var suffix = 2;
      while (!usedRootNames.add(candidate.toLowerCase())) {
        final dot = name.lastIndexOf('.');
        if (dot > 0 && dot < name.length - 1) {
          candidate = '${name.substring(0, dot)} ($suffix)${name.substring(dot)}';
        } else {
          candidate = '$name ($suffix)';
        }
        suffix++;
      }
      return candidate;
    }

    void enqueueFile(String fullPath, String relPath, int fileSize) {
      totalFiles++;
      totalBytes += fileSize;
      final splitMin = _effectiveMultiThreadMinBytes;
      if (fileSize >= splitMin * 2 && workers > 1) {
        final segCount = (fileSize ~/ splitMin).clamp(1, workers);
        final baseSeg = fileSize ~/ segCount;
        var off = 0;
        for (var si = 0; si < segCount; si++) {
          final len = (si == segCount - 1) ? (fileSize - off) : baseSeg;
          jobs.add(
            _DirectSegmentJob(
              sourcePath: fullPath,
              relPath: relPath,
              isDirectory: false,
              fileSize: fileSize,
              offset: off,
              length: len,
              segIndex: si,
              segCount: segCount,
            ),
          );
          off += len;
        }
      } else {
        jobs.add(
          _DirectSegmentJob(
            sourcePath: fullPath,
            relPath: relPath,
            isDirectory: false,
            fileSize: fileSize,
            offset: 0,
            length: fileSize,
            segIndex: 0,
            segCount: 1,
          ),
        );
      }
    }

    for (final rawPath in sourcePaths) {
      final path = rawPath.trim();
      if (path.isEmpty) continue;
      final type = FileSystemEntity.typeSync(path, followLinks: false);
      if (type == FileSystemEntityType.notFound) continue;

      final clean = path.replaceAll('\\', '/').replaceAll(RegExp(r'/+$'), '');
      final leaf = clean.split('/').last;
      if (leaf.isEmpty) continue;

      final rootName = makeUniqueName(leaf);
      topLevelCount++;
      if (firstName.isEmpty) firstName = rootName;

      if (type == FileSystemEntityType.file) {
        final len = File(path).lengthSync();
        enqueueFile(path, rootName, len);
      } else if (type == FileSystemEntityType.directory) {
        hasFolder = true;
        final stack = <(Directory, String)>[(Directory(path), rootName)];
        while (stack.isNotEmpty) {
          final (dir, relPrefix) = stack.removeLast();
          List<FileSystemEntity> children;
          try {
            children = dir.listSync(followLinks: false);
          } catch (_) {
            continue;
          }
          if (children.isEmpty) {
            jobs.add(
              _DirectSegmentJob(
                sourcePath: '',
                relPath: relPrefix,
                isDirectory: true,
                fileSize: 0,
                offset: 0,
                length: 0,
                segIndex: 0,
                segCount: 1,
              ),
            );
            continue;
          }
          for (final ent in children) {
            final childClean = ent.path
                .replaceAll('\\', '/')
                .replaceAll(RegExp(r'/+$'), '');
            final childLeaf = childClean.split('/').last;
            if (childLeaf.isEmpty) continue;
            final childRel = '$relPrefix/$childLeaf';
            if (ent is Directory) {
              stack.add((ent, childRel));
            } else if (ent is File) {
              try {
                final len = ent.lengthSync();
                enqueueFile(ent.path, childRel, len);
              } catch (_) {}
            }
          }
        }
      }
    }

    if (jobs.isEmpty) return null;

    final displayName = topLevelCount <= 1
        ? firstName
        : '$firstName (+${topLevelCount - 1})';
    final group = _OutgoingDirectGroup(
      groupId: groupId,
      displayName: displayName,
      isFolder: hasFolder,
      totalFiles: math.max(1, totalFiles),
      totalBytes: totalBytes,
      jobs: jobs,
      maxThreads: workers,
      targetDirectory: (targetDirectory != null && targetDirectory.trim().isNotEmpty)
          ? targetDirectory.trim()
          : null,
    );
    _directOutgoingGroups[groupId] = group;
    _emitDirectTransfers();
    unawaited(_runOutgoingDirectGroup(group));
    return groupId;
  }

  Future<void> _runOutgoingDirectGroup(_OutgoingDirectGroup group) async {
    final lanes = math.min(group.maxThreads, math.max(1, group.jobs.length));
    final transientStagingPaths = group.jobs
        .map((j) => j.sourcePath)
        .where(StorageManagerService.isTransientUploadStagingPath)
        .toSet();

    Future<void> workerLoop(int workerIdx) async {
      while (!_disposed && !group.isCancelled && !group.hasError) {
        while (group.isPaused && !group.isCancelled && !_disposed) {
          await Future<void>.delayed(const Duration(milliseconds: 120));
        }
        if (_disposed || group.isCancelled || group.hasError) return;
        if (group.jobs.isEmpty) return;
        final job = group.jobs.removeFirst();

        group.activeThreads++;
        _emitDirectTransfers();
        try {
          final ok = await _sendDirectSegmentJob(group, job, workerIdx);
          if (!ok) return;
          group.markSegmentCompleted(job.relPath, job.segCount);
          _emitDirectTransfers();
        } finally {
          group.activeThreads = math.max(0, group.activeThreads - 1);
          _emitDirectTransfers();
        }
      }
    }

    try {
      await Future.wait(List.generate(lanes, (i) => workerLoop(i)));
    } finally {
      if (transientStagingPaths.isNotEmpty) {
        unawaited(
          StorageManagerService.cleanupTransientUploadPaths(
            transientStagingPaths,
          ),
        );
      }
    }

    if (_disposed) return;
    if (!group.isCancelled && !group.hasError) {
      group.markCompleted();
      _progressCtrl.add(
        AuxTransferProgressEvent(
          isOutgoing: true,
          type: AuxTransferType.fileSegment,
          summaryName: group.displayName,
          transferredBytes: group.totalBytes,
          totalBytes: group.totalBytes,
          completed: true,
        ),
      );
    }
    _emitDirectTransfers();
  }

  Future<bool> _trySendDirectSegmentViaBulkTcp(
    _OutgoingDirectGroup group,
    _DirectSegmentJob job,
    Uint8List metaBytes,
    int workerIdx,
  ) async {
    final conn = await _bulkTcp.acquireSenderLane(workerIdx);
    if (conn == null) return false;

    var laneHealthy = false;
    RandomAccessFile? raf;
    try {
      final startBody = Uint8List(4 + metaBytes.length);
      ByteData.sublistView(startBody).setUint32(0, metaBytes.length, Endian.little);
      startBody.setAll(4, metaBytes);
      await conn.writeFrame(AuxBulkTcpCrypto.frameSegStart, startBody);

      var crcState = 0xFFFFFFFF;
      if (!job.isDirectory && job.length > 0) {
        raf = File(job.sourcePath).openSync(mode: FileMode.read);
        raf.setPositionSync(job.offset);
        final buf = Uint8List(AuxBulkTcpCrypto.bulkFramePayloadSize);
        var remaining = job.length;
        var lastPingMs = DateTime.now().millisecondsSinceEpoch;

        while (remaining > 0) {
          while (group.isPaused && !group.isCancelled && !_disposed) {
            final nowMs = DateTime.now().millisecondsSinceEpoch;
            if (nowMs - lastPingMs >= 5000) {
              lastPingMs = nowMs;
              await conn.writeFrame(AuxBulkTcpCrypto.framePing, Uint8List(0));
              await conn.flush();
            }
            await Future<void>.delayed(const Duration(milliseconds: 80));
          }
          if (_disposed || group.isCancelled || group.hasError) {
            await conn.writeFrame(AuxBulkTcpCrypto.frameSegCancel, Uint8List(0));
            await conn.flush();
            laneHealthy = true;
            return true;
          }

          final want = math.min(buf.length, remaining);
          final n = raf.readIntoSync(buf, 0, want);
          if (n <= 0) throw const FileSystemException('Unexpected EOF');
          final slice = n == buf.length ? buf : Uint8List.sublistView(buf, 0, n);
          crcState = AuxBulkTcpCrypto.updateCrc32(crcState, slice);
          await conn.writeFrame(AuxBulkTcpCrypto.frameSegData, slice);

          remaining -= n;
          if (group.addTransferredBytes(n)) {
            _emitDirectTransfers();
            _progressCtrl.add(
              AuxTransferProgressEvent(
                isOutgoing: true,
                type: AuxTransferType.fileSegment,
                summaryName: group.displayName,
                transferredBytes: group.transferredBytes,
                totalBytes: group.totalBytes,
                completed: false,
              ),
            );
          }
        }
      }

      final endBody = Uint8List(4);
      ByteData.sublistView(endBody).setUint32(
        0,
        AuxBulkTcpCrypto.finalizeCrc32(crcState),
        Endian.little,
      );
      await conn.writeFrame(AuxBulkTcpCrypto.frameSegEnd, endBody);
      await conn.flush();

      while (true) {
        final resp = await conn.readFrame(timeout: const Duration(seconds: 30));
        if (resp == null) return false;
        if (resp.kind == AuxBulkTcpCrypto.framePing) continue;
        if (resp.kind == AuxBulkTcpCrypto.frameSegAck && resp.body.isNotEmpty) {
          laneHealthy = true;
          return resp.body[0] == 1;
        }
        return false;
      }
    } catch (_) {
      return false;
    } finally {
      try {
        raf?.closeSync();
      } catch (_) {}
      if (laneHealthy) {
        _bulkTcp.returnSenderLane(conn);
      } else {
        conn.dispose();
      }
    }
  }

  Future<void> _serveIncomingBulkTcpLane(AuxBulkTcpSecureConn conn) async {
    _IncomingDirectGroup? activeGroup;
    _IncomingDirectFileState? activeFile;
    _DirectSegmentMeta? activeMeta;
    var writePos = 0;
    var segWritten = 0;
    var crcState = 0xFFFFFFFF;

    void releaseActive() {
      if (activeGroup != null) {
        activeGroup!.activeSegments = math.max(0, activeGroup!.activeSegments - 1);
      }
      activeGroup = null;
      activeFile = null;
      activeMeta = null;
      writePos = 0;
      segWritten = 0;
      crcState = 0xFFFFFFFF;
    }

    try {
      while (!_disposed && conn.isAlive) {
        final frame = await conn.readFrame();
        if (frame == null) break;

        if (frame.kind == AuxBulkTcpCrypto.framePing) {
          await conn.writeFrame(AuxBulkTcpCrypto.framePing, Uint8List(0));
          await conn.flush();
          continue;
        }

        if (frame.kind == AuxBulkTcpCrypto.frameSegStart) {
          releaseActive();
          if (frame.body.length < 4) break;
          final metaLen = ByteData.sublistView(frame.body).getUint32(0, Endian.little);
          if (metaLen <= 0 || 4 + metaLen > frame.body.length) break;
          final rawJson = utf8.decode(
            Uint8List.sublistView(frame.body, 4, 4 + metaLen),
            allowMalformed: true,
          );
          final decoded = jsonDecode(rawJson);
          if (decoded is! Map<String, dynamic>) break;
          final meta = _DirectSegmentMeta.fromJson(decoded);
          if (meta == null) break;

          final baseDir = _syncDownloadDir();
          final grp = _directIncomingGroups.putIfAbsent(
            meta.groupId,
            () => _IncomingDirectGroup(
              groupId: meta.groupId,
              displayName: meta.groupDisplayName,
              isFolder: meta.groupIsFolder,
              totalFiles: meta.groupTotalFiles,
              totalBytes: meta.groupTotalBytes,
              baseDownloadDir: baseDir,
              writeBufCap: _writeBufferBytes,
            ),
          );
          activeMeta = meta;
          activeGroup = grp;
          grp.activeSegments++;
          writePos = meta.offset;
          segWritten = 0;
          crcState = 0xFFFFFFFF;

          if (meta.isDirectory) {
            grp.ensureDirectory(meta.relPath);
          } else {
            activeFile = grp.getOrOpenFile(
              meta.relPath,
              meta.fileSize,
              meta.segCount,
            );
          }
          _emitDirectTransfers();
          continue;
        }

        if (frame.kind == AuxBulkTcpCrypto.frameSegData) {
          if (activeMeta == null || activeGroup == null) break;
          if (!activeMeta!.isDirectory && activeFile != null && frame.body.isNotEmpty) {
            activeFile!.writeAt(writePos, frame.body);
            writePos += frame.body.length;
            segWritten += frame.body.length;
            crcState = AuxBulkTcpCrypto.updateCrc32(crcState, frame.body);
            if (activeGroup!.addReceivedBytes(frame.body.length)) {
              _emitDirectTransfers();
              _progressCtrl.add(
                AuxTransferProgressEvent(
                  isOutgoing: false,
                  type: AuxTransferType.fileSegment,
                  summaryName: activeGroup!.displayName,
                  transferredBytes: activeGroup!.transferredBytes,
                  totalBytes: activeGroup!.totalBytes,
                  completed: false,
                ),
              );
            }
          }
          continue;
        }

        if (frame.kind == AuxBulkTcpCrypto.frameSegCancel) {
          activeGroup?.cancel();
          _emitDirectTransfers();
          releaseActive();
          continue;
        }

        if (frame.kind == AuxBulkTcpCrypto.frameSegEnd) {
          if (activeMeta == null || activeGroup == null || frame.body.length < 4) {
            break;
          }
          final expectedCrc = ByteData.sublistView(frame.body).getUint32(0, Endian.little);
          final actualCrc = AuxBulkTcpCrypto.finalizeCrc32(crcState);
          final crcOk = expectedCrc == actualCrc &&
              (activeMeta!.isDirectory || segWritten == activeMeta!.length);

          final ack = Uint8List(9);
          ack[0] = crcOk ? 1 : 0;
          final ackBd = ByteData.sublistView(ack);
          ackBd.setUint32(1, segWritten & 0xFFFFFFFF, Endian.little);
          ackBd.setUint32(5, (segWritten ~/ 0x100000000) & 0xFFFFFFFF, Endian.little);
          await conn.writeFrame(AuxBulkTcpCrypto.frameSegAck, ack);
          await conn.flush();

          if (crcOk) {
            final grp = activeGroup!;
            final file = activeFile;
            final isDir = activeMeta!.isDirectory;
            releaseActive();
            if (file != null && file.markSegmentComplete()) {
              if (grp.onFileCompleted(file.finalPath)) {
                _filesReceivedCtrl.add(List<String>.from(grp.completedPaths));
                _progressCtrl.add(
                  AuxTransferProgressEvent(
                    isOutgoing: false,
                    type: AuxTransferType.fileSegment,
                    summaryName: grp.displayName,
                    transferredBytes: grp.totalBytes,
                    totalBytes: grp.totalBytes,
                    completed: true,
                  ),
                );
              }
            } else if (file == null &&
                isDir &&
                grp.totalBytes == 0 &&
                grp.files.isEmpty &&
                grp.activeSegments == 0) {
              final dirPath = grp.savedPath ?? grp.baseDownloadDir;
              if (grp.onFileCompleted(dirPath)) {
                _filesReceivedCtrl.add(List<String>.from(grp.completedPaths));
                _progressCtrl.add(
                  AuxTransferProgressEvent(
                    isOutgoing: false,
                    type: AuxTransferType.fileSegment,
                    summaryName: grp.displayName,
                    transferredBytes: 0,
                    totalBytes: 0,
                    completed: true,
                  ),
                );
              }
            }
            _emitDirectTransfers();
          } else {
            releaseActive();
          }
        }
      }
    } catch (_) {
    } finally {
      releaseActive();
      conn.dispose();
    }
  }

  Future<bool> _sendDirectSegmentJob(
    _OutgoingDirectGroup group,
    _DirectSegmentJob job,
    int workerIdx,
  ) async {
    final meta = _DirectSegmentMeta(
      groupId: group.groupId,
      groupDisplayName: group.displayName,
      groupIsFolder: group.isFolder,
      groupTotalFiles: group.totalFiles,
      groupTotalBytes: group.totalBytes,
      relPath: job.relPath,
      isDirectory: job.isDirectory,
      fileSize: job.fileSize,
      offset: job.offset,
      length: job.length,
      segIndex: job.segIndex,
      segCount: job.segCount,
      targetDir: group.targetDirectory,
    );
    final metaBytes = Uint8List.fromList(utf8.encode(jsonEncode(meta.toJson())));

    // FastP2P Direct Bulk TCP fast-path (64KB ChaCha20+HMAC frames over direct
    // kernel TCP, isolated from video UDP, transparent instant fallback to KCP!)
    if (await _trySendDirectSegmentViaBulkTcp(group, job, metaBytes, workerIdx)) {
      return !group.isCancelled && !group.hasError;
    }

    final hdr = Uint8List(4 + metaBytes.length);
    ByteData.sublistView(hdr).setUint32(0, metaBytes.length, Endian.little);
    hdr.setAll(4, metaBytes);

    RandomAccessFile? raf;
    if (!job.isDirectory && job.length > 0) {
      try {
        raf = File(job.sourcePath).openSync(mode: FileMode.read);
      } catch (e) {
        group.markFailed('无法读取文件: $e');
        _emitDirectTransfers();
        return false;
      }
    }

    final totalWireBytes = hdr.length + (job.isDirectory ? 0 : job.length);
    final chunkSize = _negotiatedChunkSize;
    final totalChunks = math.max(
      1,
      (totalWireBytes + chunkSize - 1) ~/ chunkSize,
    );
    final id = _nextId;
    _nextId += 2;

    final comp = Completer<bool>();
    final tr = _OutgoingTransfer(
      id: id,
      type: AuxTransferType.fileSegment,
      streamHeader: hdr,
      streamFile: raf,
      streamFileOffset: job.offset,
      streamFileLength: job.isDirectory ? 0 : job.length,
      totalBytes: totalWireBytes,
      itemCount: 1,
      summaryName: group.groupId,
      totalChunks: totalChunks,
      chunkSize: chunkSize,
      directGroup: group,
      completer: comp,
      onDataBytesAcked: (delta) {
        if (group.addTransferredBytes(delta)) {
          _emitDirectTransfers();
          _progressCtrl.add(
            AuxTransferProgressEvent(
              isOutgoing: true,
              type: AuxTransferType.fileSegment,
              summaryName: group.displayName,
              transferredBytes: group.transferredBytes,
              totalBytes: group.totalBytes,
              completed: false,
            ),
          );
        }
      },
    );

    _outgoing[id] = tr;
    _sendTransferStart(tr);
    tr.lastStartSendMs = DateTime.now().millisecondsSinceEpoch;

    return comp.future;
  }

  void pauseDirectTransfer(String groupId) {
    final g = _directOutgoingGroups[groupId];
    if (g != null) {
      g.pause();
      _emitDirectTransfers();
      return;
    }
    final inG = _directIncomingGroups[groupId];
    if (inG != null) {
      inG.setPaused(true);
      _emitDirectTransfers();
      _sendRemoteTransferOp(groupId, 'pause');
    }
  }

  void resumeDirectTransfer(String groupId) {
    final g = _directOutgoingGroups[groupId];
    if (g != null) {
      g.resume();
      _emitDirectTransfers();
      return;
    }
    final inG = _directIncomingGroups[groupId];
    if (inG != null) {
      inG.setPaused(false);
      _emitDirectTransfers();
      _sendRemoteTransferOp(groupId, 'resume');
    }
  }

  void pauseAllDirectTransfers() {
    for (final gid in _directOutgoingGroups.keys.toList()) {
      pauseDirectTransfer(gid);
    }
    for (final gid in _directIncomingGroups.keys.toList()) {
      pauseDirectTransfer(gid);
    }
  }

  void resumeAllDirectTransfers() {
    for (final gid in _directOutgoingGroups.keys.toList()) {
      resumeDirectTransfer(gid);
    }
    for (final gid in _directIncomingGroups.keys.toList()) {
      resumeDirectTransfer(gid);
    }
  }

  void clearFinishedDirectTransfers() {
    bool isDone(DirectTransferStatus s) =>
        s == DirectTransferStatus.completed ||
        s == DirectTransferStatus.cancelled ||
        s == DirectTransferStatus.failed ||
        s == DirectTransferStatus.rejected;
    _directOutgoingGroups.removeWhere((_, g) => isDone(g.status));
    _directIncomingGroups.removeWhere((_, g) {
      if (!isDone(g.status)) return false;
      g.dispose();
      return true;
    });
    _emitDirectTransfers();
  }

  void cancelDirectTransfer(String groupId) {
    final outG = _directOutgoingGroups[groupId];
    if (outG != null) {
      outG.cancel();
      // Notify receiver so it closes and deletes its pre-allocated .osmium.part file.
      _sendRemoteTransferOp(groupId, 'cancel');
      final toCancel = _outgoing.values
          .where((t) => t.directGroup?.groupId == groupId)
          .toList();
      for (final tr in toCancel) {
        _sendTransferCancel(tr.id, 5); // 5 = AuxTransferRejectReason.Cancelled
        tr.closeStream();
        _outgoing.remove(tr.id);
        if (tr.completer != null && !tr.completer!.isCompleted) {
          tr.completer!.complete(false);
        }
      }
      _emitDirectTransfers();
      return;
    }

    final inG = _directIncomingGroups[groupId];
    if (inG != null) {
      inG.cancel();
      _sendRemoteTransferOp(groupId, 'cancel');
      final toCancel = _incoming.values
          .where((t) => t.directGroup?.groupId == groupId)
          .toList();
      for (final inc in toCancel) {
        _sendTransferCancel(inc.id, 5); // 5 = AuxTransferRejectReason.Cancelled
        _incoming.remove(inc.id);
      }
      _emitDirectTransfers();
    }
  }

  void _startOutgoingMemory(
    AuxTransferType type,
    Uint8List payload,
    int itemCount,
    String summary,
  ) {
    final id = _nextId;
    _nextId += 2; // Odd IDs for client/controller
    final chunkSize = _negotiatedChunkSize;
    final totalChunks = payload.isEmpty
        ? 0
        : ((payload.length + chunkSize - 1) ~/ chunkSize);
    final tr = _OutgoingTransfer(
      id: id,
      type: type,
      payload: payload,
      totalBytes: payload.length,
      itemCount: itemCount,
      summaryName: summary,
      totalChunks: totalChunks,
      chunkSize: chunkSize,
    );
    _outgoing[id] = tr;
    _sendTransferStart(tr);
    tr.lastStartSendMs = DateTime.now().millisecondsSinceEpoch;
  }

  void handleIncomingPacket(Uint8List data) {
    if (_disposed || data.isEmpty) return;
    final kind = data[0];
    switch (kind) {
      case _kindFeatureConfig:
        if (data.length >= 12) {
          final bd = ByteData.sublistView(data);
          final seq = bd.getUint32(1, Endian.little);
          if (data.length >= 14) {
            final peerMax = bd.getUint16(12, Endian.little);
            if (peerMax >= 512 && peerMax <= 32768) {
              _peerMaxChunkSize = peerMax;
            }
          }
          if (data.length >= 15) {
            _standaloneFullSpeed = data[14] == 1;
          }
          final ack = ByteData(8)
            ..setUint8(0, _kindFeatureConfigAck)
            ..setUint32(1, seq, Endian.little)
            ..setUint8(5, 1)
            ..setUint16(6, _localAdvertisedChunkSize, Endian.little);
          _sendRaw(ack.buffer.asUint8List());
        }
        break;
      case _kindFeatureConfigAck:
        if (data.length >= 8) {
          final bd = ByteData.sublistView(data);
          final ackSeq = bd.getUint32(1, Endian.little);
          if (ackSeq == _pendingFeatureConfigSeq) {
            _pendingFeatureConfigPacket = null;
            _featureConfigRetriesLeft = 0;
          }
          final peerMax = bd.getUint16(6, Endian.little);
          if (peerMax >= 512 && peerMax <= 32768) {
            _peerMaxChunkSize = peerMax;
          }
        }
        break;
      case _kindTransferStart:
        _handleTransferStart(data);
        break;
      case _kindTransferStartAck:
        _handleTransferStartAck(data);
        break;
      case _kindTransferChunk:
        _handleTransferChunk(data);
        break;
      case _kindTransferAck:
        _handleTransferAck(data);
        break;
      case _kindTransferCancel:
        if (data.length >= 6) {
          final id = ByteData.sublistView(data).getUint32(1, Endian.little);
          final out = _outgoing.remove(id);
          if (out != null) {
            out.closeStream();
            out.directGroup?.cancel();
            if (out.completer != null && !out.completer!.isCompleted) {
              out.completer!.complete(false);
            }
            _emitDirectTransfers();
          }
          final inc = _incoming.remove(id);
          if (inc != null) {
            if (inc.directGroup != null) {
              inc.directGroup!.cancel();
              _emitDirectTransfers();
            } else if (inc.type == AuxTransferType.fileBatch &&
                !_progressCtrl.isClosed) {
              _progressCtrl.add(
                AuxTransferProgressEvent(
                  type: inc.type,
                  isOutgoing: false,
                  summaryName: inc.summaryName,
                  transferredBytes: inc.receivedBytes,
                  totalBytes: inc.totalBytes,
                  completed: true,
                  failed: true,
                  message: '传输已取消',
                ),
              );
            }
          }
        }
        break;
      case _kindTransferKeepAlive:
        if (data.length >= 5) {
          final id = ByteData.sublistView(data).getUint32(1, Endian.little);
          final now = DateTime.now().millisecondsSinceEpoch;
          _incoming[id]?.lastActivityMs = now;
          _outgoing[id]?.lastActivityMs = now;
        }
        break;
      case _kindBandwidthProfile:
        if (data.length >= 2) {
          _standaloneFullSpeed = data[1] == 1;
        }
        break;
      case _kindHostContext:
        if (data.length > 5) {
          final seq = ByteData.sublistView(data).getUint32(1, Endian.little);
          if (seq != _lastHostContextSeq) {
            _lastHostContextSeq = seq;
            try {
              final raw = utf8.decode(data.sublist(5), allowMalformed: true);
              final decoded = jsonDecode(raw);
              if (decoded is Map<String, dynamic> && !_hostContextCtrl.isClosed) {
                _hostContextCtrl.add(decoded);
              }
            } catch (_) {}
          }
        }
        break;
    }
  }

  void _handleTransferStart(Uint8List data) {
    if (data.length < 24) return;
    final bd = ByteData.sublistView(data);
    final id = bd.getUint32(1, Endian.little);
    final type = AuxTransferType.fromWire(data[5]);
    final totalBytes = bd.getInt64(6, Endian.little);
    final totalChunks = bd.getUint32(14, Endian.little);
    final itemCount = bd.getInt32(18, Endian.little);
    final summaryLen = bd.getUint16(22, Endian.little);
    if (type == null || 24 + summaryLen > data.length) {
      _sendStartAck(id, false, 4);
      return;
    }
    if (type == AuxTransferType.desktopWallpaper &&
        (totalBytes <= 0 || totalBytes > 4 * 1024 * 1024)) {
      _sendStartAck(id, false, 2);
      return;
    }
    // Guard Mobile RAM against huge clipboard FileBatch pushes (FileBatch buffers
    // in memory; large files must use disk-streaming FileSegment direct transfer).
    if (type == AuxTransferType.fileBatch &&
        (totalBytes < 0 || totalBytes > 64 * 1024 * 1024)) {
      _sendStartAck(id, false, 2);
      return;
    }
    final summary = summaryLen > 0
        ? utf8.decode(data.sublist(24, 24 + summaryLen), allowMalformed: true)
        : '';
    final completed = _recentlyCompletedIncoming[id];
    if (completed != null) {
      _sendStartAck(id, true, 0);
      _sendTransferAck(id, completed.$1, 0, 0, complete: true);
      return;
    }
    if (totalChunks == 0) {
      _sendStartAck(id, true, 0);
      _recentlyCompletedIncoming[id] = (
        0,
        DateTime.now().millisecondsSinceEpoch,
      );
      _sendTransferAck(id, 0, 0, 0, complete: true);
      return;
    }
    _incoming.putIfAbsent(
      id,
      () => _IncomingTransfer(
        id: id,
        type: type,
        totalBytes: totalBytes,
        totalChunks: totalChunks,
        itemCount: itemCount,
        summaryName: summary,
      ),
    );
    _sendStartAck(id, true, 0);
  }

  void _handleTransferStartAck(Uint8List data) {
    if (data.length < 7) return;
    final bd = ByteData.sublistView(data);
    final id = bd.getUint32(1, Endian.little);
    final accepted = data[5] != 0;
    final reason = data[6];
    final tr = _outgoing[id];
    if (tr == null) return;
    tr.lastActivityMs = DateTime.now().millisecondsSinceEpoch;
    if (!accepted) {
      _outgoing.remove(id);
      tr.closeStream();
      final msg = switch (reason) {
        1 => '对端已关闭文件传输',
        2 => '超出对端文件大小限制',
        3 => '对端方向策略禁止接收',
        _ => '主机拒绝接收',
      };
      if (tr.directGroup != null) {
        tr.directGroup!.markRejected(msg);
        _emitDirectTransfers();
      }
      if (tr.completer != null && !tr.completer!.isCompleted) {
        tr.completer!.complete(false);
      }
      if (tr.type == AuxTransferType.fileBatch ||
          tr.type == AuxTransferType.fileSegment) {
        _progressCtrl.add(
          AuxTransferProgressEvent(
            isOutgoing: true,
            type: tr.type,
            summaryName: tr.directGroup?.displayName ?? tr.summaryName,
            transferredBytes: 0,
            totalBytes: tr.directGroup?.totalBytes ?? tr.totalBytes,
            completed: false,
            failed: true,
            message: msg,
          ),
        );
      }
      return;
    }
    tr.startAccepted = true;
  }

  void _handleTransferChunk(Uint8List data) {
    if (data.length < 13) return;
    final bd = ByteData.sublistView(data);
    final id = bd.getUint32(1, Endian.little);
    final chunkIndex = bd.getUint32(5, Endian.little);
    final expectedCrc = bd.getUint32(9, Endian.little);
    final payload = Uint8List.sublistView(data, 13);
    if (_crc32(payload) != expectedCrc) return;

    final inc = _incoming[id];
    if (inc == null) {
      final done = _recentlyCompletedIncoming[id];
      if (done != null) {
        _sendTransferAck(id, done.$1, 0, 0, complete: true);
      }
      return;
    }
    final now = DateTime.now().millisecondsSinceEpoch;
    inc.lastActivityMs = now;

    if (chunkIndex >= inc.baseSeq &&
        chunkIndex < inc.baseSeq + _maxReceiveWindowSize) {
      inc.outOfOrder.putIfAbsent(chunkIndex, () => Uint8List.fromList(payload));
      while (inc.outOfOrder.containsKey(inc.baseSeq)) {
        final next = inc.outOfOrder.remove(inc.baseSeq)!;
        if (inc.type == AuxTransferType.fileSegment) {
          _consumeDirectSegmentBytes(inc, next);
        } else {
          inc.assembled.add(next);
        }
        inc.baseSeq++;
        inc.receivedBytes += next.length;
      }
    }

    if (inc.segFailed) {
      _incoming.remove(id);
      _sendTransferCancel(id, 4);
      return;
    }

    inc.ackDirty = true;
    inc.chunksSinceAck++;

    final ackInterval = _standaloneFullSpeed ? 12 : 8;
    final ackMaxDelay = _standaloneFullSpeed ? 10 : 20;
    if (inc.baseSeq >= inc.totalChunks) {
      _recentlyCompletedIncoming[id] = (inc.totalChunks, now);
      _sendTransferAck(id, inc.totalChunks, 0, 0, complete: true);
      _sendTransferAck(id, inc.totalChunks, 0, 0, complete: true);
      _sendTransferAck(id, inc.totalChunks, 0, 0, complete: true);
      _incoming.remove(id);
      if (inc.type == AuxTransferType.fileSegment) {
        _finalizeDirectSegment(inc);
      } else {
        unawaited(_finalizeIncoming(inc));
      }
    } else if (inc.chunksSinceAck >= ackInterval ||
        inc.outOfOrder.isNotEmpty ||
        now - inc.lastAckSentMs >= ackMaxDelay) {
      final (low, high) = _buildSackMask(inc);
      if (_sendTransferAck(id, inc.baseSeq, low, high, complete: false)) {
        inc.ackDirty = false;
        inc.chunksSinceAck = 0;
        inc.lastAckSentMs = now;
      }
    }
  }

  void _consumeDirectSegmentBytes(_IncomingTransfer inc, Uint8List chunk) {
    if (inc.segFailed || chunk.isEmpty) return;
    var offset = 0;

    if (inc.segMeta == null) {
      inc.segHeaderBuf.add(chunk);
      final buf = inc.segHeaderBuf.toBytes();
      if (buf.length < 4) return;
      if (inc.segHeaderTotalLen < 0) {
        final metaLen = ByteData.sublistView(buf).getUint32(0, Endian.little);
        if (metaLen <= 0 || metaLen > 128 * 1024) {
          inc.segFailed = true;
          return;
        }
        inc.segHeaderTotalLen = 4 + metaLen;
      }
      if (buf.length < inc.segHeaderTotalLen) return;

      try {
        final jsonStr = utf8.decode(
          Uint8List.sublistView(buf, 4, inc.segHeaderTotalLen),
        );
        final parsed = _DirectSegmentMeta.fromJson(
          jsonDecode(jsonStr) as Map<String, dynamic>,
        );
        if (parsed == null) {
          inc.segFailed = true;
          return;
        }
        inc.segMeta = parsed;
        String resolvedBaseDir = _syncDownloadDir();
        final reqTarget = parsed.targetDir?.trim() ?? '';
        if (reqTarget.isNotEmpty) {
          try {
            final d = Directory(reqTarget);
            if (!d.existsSync()) d.createSync(recursive: true);
            resolvedBaseDir = d.path;
          } catch (_) {
            // Fall back to default download directory if targetDir is not writable.
          }
        }
        final group = _directIncomingGroups.putIfAbsent(
          parsed.groupId,
          () => _IncomingDirectGroup(
            groupId: parsed.groupId,
            displayName: parsed.groupDisplayName,
            isFolder: parsed.groupIsFolder,
            totalFiles: parsed.groupTotalFiles,
            totalBytes: parsed.groupTotalBytes,
            baseDownloadDir: resolvedBaseDir,
            writeBufCap: _writeBufferBytes,
          ),
        );
        inc.directGroup = group;
        group.activeSegments++;
        if (parsed.isDirectory) {
          group.ensureDirectory(parsed.relPath);
        } else {
          inc.directFile = group.getOrOpenFile(
            parsed.relPath,
            parsed.fileSize,
            parsed.segCount,
          );
        }
        _emitDirectTransfers();
      } catch (_) {
        inc.segFailed = true;
        return;
      }

      if (buf.length > inc.segHeaderTotalLen) {
        final extra = Uint8List.sublistView(buf, inc.segHeaderTotalLen);
        _writeDirectSegmentPayload(inc, extra);
      }
      inc.segHeaderBuf.clear();
      return;
    }

    if (offset < chunk.length) {
      _writeDirectSegmentPayload(inc, chunk);
    }
  }

  void _writeDirectSegmentPayload(_IncomingTransfer inc, Uint8List data) {
    final meta = inc.segMeta;
    final file = inc.directFile;
    final group = inc.directGroup;
    if (meta == null || meta.isDirectory || file == null || group == null) {
      return;
    }
    final remaining = meta.length - inc.segDataWritten;
    if (remaining <= 0) return;
    final toWrite = math.min(remaining, data.length);
    final slice = toWrite == data.length
        ? data
        : Uint8List.sublistView(data, 0, toWrite);
    try {
      file.writeAt(meta.offset + inc.segDataWritten, slice);
      inc.segDataWritten += toWrite;
      if (group.addReceivedBytes(toWrite)) {
        _emitDirectTransfers();
        _progressCtrl.add(
          AuxTransferProgressEvent(
            isOutgoing: false,
            type: AuxTransferType.fileSegment,
            summaryName: group.displayName,
            transferredBytes: group.transferredBytes,
            totalBytes: group.totalBytes,
            completed: false,
          ),
        );
      }
    } catch (_) {
      inc.segFailed = true;
    }
  }

  void _finalizeDirectSegment(_IncomingTransfer inc) {
    final group = inc.directGroup;
    final file = inc.directFile;
    if (group == null) return;
    group.activeSegments = math.max(0, group.activeSegments - 1);
    if (file != null && file.markSegmentComplete()) {
      final groupDone = group.onFileCompleted(file.finalPath);
      if (groupDone) {
        _filesReceivedCtrl.add(List<String>.from(group.completedPaths));
        _progressCtrl.add(
          AuxTransferProgressEvent(
            isOutgoing: false,
            type: AuxTransferType.fileSegment,
            summaryName: group.displayName,
            transferredBytes: group.totalBytes,
            totalBytes: group.totalBytes,
            completed: true,
          ),
        );
      }
    } else if (file == null &&
        inc.segMeta?.isDirectory == true &&
        group.totalBytes == 0 &&
        group.files.isEmpty &&
        group.activeSegments == 0) {
      final dirPath = group.savedPath ?? group.baseDownloadDir;
      if (group.onFileCompleted(dirPath)) {
        _filesReceivedCtrl.add(List<String>.from(group.completedPaths));
        _progressCtrl.add(
          AuxTransferProgressEvent(
            isOutgoing: false,
            type: AuxTransferType.fileSegment,
            summaryName: group.displayName,
            transferredBytes: 0,
            totalBytes: 0,
            completed: true,
          ),
        );
      }
    }
    _emitDirectTransfers();
  }

  void _handleTransferAck(Uint8List data) {
    if (data.length < 18) return;
    final bd = ByteData.sublistView(data);
    final id = bd.getUint32(1, Endian.little);
    final baseSeq = bd.getUint32(5, Endian.little);
    final sackLow = bd.getUint32(9, Endian.little);
    final sackHigh = bd.getUint32(13, Endian.little);
    final complete = (data[17] & 0x01) != 0;

    final tr = _outgoing[id];
    if (tr == null) return;
    tr.lastActivityMs = DateTime.now().millisecondsSinceEpoch;
    tr.startAccepted = true;

    if (baseSeq > tr.baseSeq) {
      for (var seq = tr.baseSeq; seq < baseSeq; seq++) {
        tr.inFlightLastSentMs.remove(seq);
        tr.acked.remove(seq);
      }
      tr.baseSeq = baseSeq;
    }

    // SACK bit k corresponds to baseSeq + 1 + k (matches Desktop AuxTransferChannel)
    var sackCount = 0;
    for (var bit = 0; bit < 32; bit++) {
      if ((sackLow & (1 << bit)) != 0) {
        tr.acked.add(baseSeq + 1 + bit);
        sackCount++;
      }
      if ((sackHigh & (1 << bit)) != 0) {
        tr.acked.add(baseSeq + 33 + bit);
        sackCount++;
      }
    }
    final sackRetxDelayMs = _reliableUnderlyingTransport ? 1500 : 20;
    if (sackCount >= 3 && !tr.acked.contains(tr.baseSeq)) {
      final lastSent = tr.inFlightLastSentMs[tr.baseSeq] ?? 0;
      if (tr.lastActivityMs - lastSent >= sackRetxDelayMs) {
        tr.inFlightLastSentMs[tr.baseSeq] = 0;
      }
    }

    if (tr.type == AuxTransferType.fileSegment && tr.onDataBytesAcked != null) {
      final hdrLen = tr.streamHeader?.length ?? 0;
      final wireAcked = complete
          ? tr.totalBytes
          : math.min(tr.totalBytes, tr.baseSeq * tr.chunkSize);
      final dataAcked = math.max(0, wireAcked - hdrLen);
      final delta = dataAcked - tr.lastReportedDataBytes;
      if (delta > 0) {
        tr.lastReportedDataBytes = dataAcked;
        tr.onDataBytesAcked!(delta);
      }
    }

    if (complete || tr.baseSeq >= tr.totalChunks) {
      _outgoing.remove(id);
      tr.closeStream();
      if (tr.completer != null && !tr.completer!.isCompleted) {
        tr.completer!.complete(true);
      }
      if (tr.type == AuxTransferType.fileBatch) {
        _progressCtrl.add(
          AuxTransferProgressEvent(
            isOutgoing: true,
            type: tr.type,
            summaryName: tr.summaryName,
            transferredBytes: tr.totalBytes,
            totalBytes: tr.totalBytes,
            completed: true,
          ),
        );
      }
    } else if (tr.type == AuxTransferType.fileBatch) {
      _progressCtrl.add(
        AuxTransferProgressEvent(
          isOutgoing: true,
          type: tr.type,
          summaryName: tr.summaryName,
          transferredBytes: (tr.baseSeq * tr.chunkSize).clamp(0, tr.totalBytes),
          totalBytes: tr.totalBytes,
          completed: false,
        ),
      );
    }
  }

  Future<void> _finalizeIncoming(_IncomingTransfer inc) async {
    final bytes = inc.assembled.takeBytes();
    if (inc.type == AuxTransferType.clipboardText) {
      final text = utf8.decode(bytes, allowMalformed: true);
      if (text.isNotEmpty) {
        _clipboardTextCtrl.add(text);
      }
    } else if (inc.type == AuxTransferType.clipboardImage) {
      if (bytes.isNotEmpty) {
        if (_isEncodedImageBytes(bytes)) {
          _clipboardImageCtrl.add(bytes);
        } else {
          // Legacy Windows hosts send raw Deflate-compressed DIB; inflate & wrap as BMP.
          try {
            final inflated = Uint8List.fromList(ZLibDecoder(raw: true).convert(bytes));
            final bmp = _wrapDibAsBmp(inflated);
            if (bmp != null) _clipboardImageCtrl.add(bmp);
          } catch (_) {}
        }
      }
    } else if (inc.type == AuxTransferType.fileControl) {
      final rawJson = utf8.decode(bytes, allowMalformed: true);
      _handleFileControlJson(rawJson);
    } else if (inc.type == AuxTransferType.desktopWallpaper) {
      if (bytes.isNotEmpty && bytes.length == inc.totalBytes) {
        _desktopWallpaperCtrl.add(bytes);
      }
    } else if (inc.type == AuxTransferType.fileBatch && bytes.length >= 4) {
      try {
        final manifestLen = ByteData.sublistView(
          bytes,
        ).getUint32(0, Endian.little);
        if (4 + manifestLen <= bytes.length) {
          final manifest =
              jsonDecode(utf8.decode(bytes.sublist(4, 4 + manifestLen)))
                  as Map<String, dynamic>;
          // Support both Desktop canonical (`items` with `rel`/`size`/`dir`)
          // and legacy (`entries` with `relativePath`/`size`/`isDirectory`)
          final rawList =
              (manifest['items'] as List<dynamic>?) ??
              (manifest['entries'] as List<dynamic>?) ??
              const [];
          final outDirPath = await _resolveDownloadDirectory();
          var offset = 4 + manifestLen;
          final savedPaths = <String>[];
          for (final item in rawList.whereType<Map<String, dynamic>>()) {
            final rawRel = (item['rel'] ?? item['relativePath'] ?? 'file.bin')
                .toString();
            final safeRel = _IncomingDirectGroup._sanitizeRelativePath(rawRel);
            final size = (item['size'] as num?)?.toInt() ?? 0;
            final isDir = item['dir'] == true || item['isDirectory'] == true;
            if (isDir) {
              final d = Directory('$outDirPath/$safeRel');
              if (!await d.exists()) await d.create(recursive: true);
              continue;
            }
            if (size < 0 || offset + size > bytes.length) continue;
            final outFile = File('$outDirPath/$safeRel');
            if (!await outFile.parent.exists()) {
              await outFile.parent.create(recursive: true);
            }
            await outFile.writeAsBytes(bytes.sublist(offset, offset + size));
            savedPaths.add(outFile.path);
            offset += size;
          }
          if (savedPaths.isNotEmpty) {
            _filesReceivedCtrl.add(savedPaths);
            _progressCtrl.add(
              AuxTransferProgressEvent(
                isOutgoing: false,
                type: AuxTransferType.fileBatch,
                summaryName: inc.summaryName,
                transferredBytes: inc.totalBytes,
                totalBytes: inc.totalBytes,
                completed: true,
              ),
            );
          }
        }
      } catch (_) {}
    }
  }

  void _pump() {
    if (_disposed) return;
    final now = DateTime.now().millisecondsSinceEpoch;

    // Retry initial feature config handshake until acknowledged so clipboard/file toggles
    // and negotiated chunk size never get lost during transport warmup.
    final pendingCfg = _pendingFeatureConfigPacket;
    if (pendingCfg != null &&
        _featureConfigRetriesLeft > 0 &&
        now - _lastFeatureConfigSendMs >= 1500) {
      _lastFeatureConfigSendMs = now;
      _featureConfigRetriesLeft--;
      _sendRaw(pendingCfg);
    }

    if (_recentlyCompletedIncoming.isNotEmpty) {
      _recentlyCompletedIncoming.removeWhere((_, entry) => now - entry.$2 > 30000);
    }

    // Flush incoming ACKs FIRST so control feedback is never starved by outgoing bulk data.
    final expiredIn = <int>[];
    for (final inc in _incoming.values) {
      if (now - inc.lastActivityMs >= 60000) {
        expiredIn.add(inc.id);
        continue;
      }
      if (inc.ackDirty && now - inc.lastAckSentMs >= 20) {
        final (low, high) = _buildSackMask(inc);
        if (_sendTransferAck(inc.id, inc.baseSeq, low, high, complete: false)) {
          inc.ackDirty = false;
          inc.chunksSinceAck = 0;
          inc.lastAckSentMs = now;
        }
      }
    }
    for (final id in expiredIn) {
      _incoming.remove(id);
    }

    final expiredOut = <int>[];
    final outgoingList = _outgoing.values.toList(growable: false);
    final activeLanes = outgoingList.length;
    var activeBulkLanes = 0;
    for (final tr in outgoingList) {
      if (!_isPriorityControlType(tr.type)) activeBulkLanes++;
    }
    if (activeLanes > 0) {
      final startIdx = _outgoingPumpCursor % activeLanes;
      _outgoingPumpCursor = (startIdx + 1) % activeLanes;
      var bulkBackpressured = false;
      for (var pass = 0; pass < 2; pass++) {
        final controlPass = pass == 0;
        for (var i = 0; i < activeLanes; i++) {
          final tr = outgoingList[(startIdx + i) % activeLanes];
          if (_isPriorityControlType(tr.type) != controlPass) continue;
          if (tr.isCancelled) {
            expiredOut.add(tr.id);
            continue;
          }

          if (!tr.startAccepted) {
            if (now - tr.createdMs >= 15000) {
              expiredOut.add(tr.id);
            } else if (now - tr.lastStartSendMs >= _startRetransmitMs) {
              tr.lastStartSendMs = now;
              _sendTransferStart(tr);
            }
            continue;
          }

          if (tr.isPaused) {
            if (now - tr.lastKeepAliveMs >= 5000) {
              tr.lastKeepAliveMs = now;
              tr.lastActivityMs = now;
              _sendTransferKeepAlive(tr.id);
            }
            continue;
          }

          if (now - tr.lastActivityMs >= 60000) {
            expiredOut.add(tr.id);
            continue;
          }

          if (!controlPass && bulkBackpressured) continue;

          var burst = 0;
          var backpressured = false;
          final lanesForBudget = controlPass ? 1 : math.max(1, activeBulkLanes);
          final winSize = _effectiveWindowSize(tr.chunkSize, lanesForBudget);
          final maxBurst = _effectiveMaxBurst(tr.chunkSize, lanesForBudget);
          final winEnd = (tr.baseSeq + winSize).clamp(0, tr.totalChunks);

          for (
            var seq = tr.baseSeq;
            seq < tr.nextSendSeq && burst < maxBurst;
            seq++
          ) {
            if (tr.acked.contains(seq)) continue;
            final last = tr.inFlightLastSentMs[seq] ?? 0;
            if (now - last >= _chunkRetransmitMs) {
              if (!_sendTransferChunk(tr, seq)) {
                backpressured = true;
                break;
              }
              tr.inFlightLastSentMs[seq] = now;
              burst++;
            }
          }

          while (!backpressured && tr.nextSendSeq < winEnd && burst < maxBurst) {
            final seq = tr.nextSendSeq;
            if (!_sendTransferChunk(tr, seq)) {
              backpressured = true;
              break;
            }
            tr.nextSendSeq = seq + 1;
            tr.inFlightLastSentMs[seq] = now;
            burst++;
          }
          if (backpressured) {
            if (!controlPass) bulkBackpressured = true;
            break;
          }
        }
      }
    }

    for (final id in expiredOut) {
      final tr = _outgoing.remove(id);
      if (tr != null) {
        tr.closeStream();
        if (tr.directGroup != null && !tr.directGroup!.isCancelled) {
          tr.directGroup!.markFailed('传输超时');
          _emitDirectTransfers();
        }
        if (tr.completer != null && !tr.completer!.isCompleted) {
          tr.completer!.complete(false);
        }
      }
    }
  }

  void _sendTransferStart(_OutgoingTransfer tr) {
    final nameBytes = utf8.encode(tr.summaryName);
    final buf = Uint8List(24 + nameBytes.length);
    final bd = ByteData.sublistView(buf);
    bd.setUint8(0, _kindTransferStart);
    bd.setUint32(1, tr.id, Endian.little);
    bd.setUint8(5, tr.type.wireValue);
    bd.setInt64(6, tr.totalBytes, Endian.little);
    bd.setUint32(14, tr.totalChunks, Endian.little);
    bd.setInt32(18, tr.itemCount, Endian.little);
    bd.setUint16(22, nameBytes.length, Endian.little);
    buf.setAll(24, nameBytes);
    _sendRaw(buf);
  }

  void _sendStartAck(int id, bool accepted, int reason) {
    final bd = ByteData(7)
      ..setUint8(0, _kindTransferStartAck)
      ..setUint32(1, id, Endian.little)
      ..setUint8(5, accepted ? 1 : 0)
      ..setUint8(6, reason);
    _sendRaw(bd.buffer.asUint8List());
  }

  void _sendTransferCancel(int id, int reason) {
    final bd = ByteData(6)
      ..setUint8(0, _kindTransferCancel)
      ..setUint32(1, id, Endian.little)
      ..setUint8(5, reason);
    _sendRaw(bd.buffer.asUint8List());
  }

  void _sendTransferKeepAlive(int id) {
    final bd = ByteData(5)
      ..setUint8(0, _kindTransferKeepAlive)
      ..setUint32(1, id, Endian.little);
    _sendRaw(bd.buffer.asUint8List());
  }

  bool _sendTransferChunk(_OutgoingTransfer tr, int seq) {
    final slice = tr.readChunk(seq, tr.chunkSize);
    final crc = _crc32(slice);
    final buf = Uint8List(13 + slice.length);
    final bd = ByteData.sublistView(buf);
    bd.setUint8(0, _kindTransferChunk);
    bd.setUint32(1, tr.id, Endian.little);
    bd.setUint32(5, seq, Endian.little);
    bd.setUint32(9, crc, Endian.little);
    buf.setAll(13, slice);
    return _sendRaw(buf);
  }

  (int, int) _buildSackMask(_IncomingTransfer inc) {
    var low = 0;
    var high = 0;
    for (final seq in inc.outOfOrder.keys) {
      final diff = seq - inc.baseSeq - 1;
      if (diff >= 0 && diff < 32) {
        low |= (1 << diff);
      } else if (diff >= 32 && diff < 64) {
        high |= (1 << (diff - 32));
      }
    }
    return (low, high);
  }

  bool _sendTransferAck(
    int id,
    int baseSeq,
    int sackLow,
    int sackHigh, {
    required bool complete,
  }) {
    final bd = ByteData(18)
      ..setUint8(0, _kindTransferAck)
      ..setUint32(1, id, Endian.little)
      ..setUint32(5, baseSeq, Endian.little)
      ..setUint32(9, sackLow & 0xFFFFFFFF, Endian.little)
      ..setUint32(13, sackHigh & 0xFFFFFFFF, Endian.little)
      ..setUint8(17, complete ? 1 : 0);
    return _sendRaw(bd.buffer.asUint8List());
  }

  static List<int> _buildCrc32Table() {
    final table = List<int>.filled(256, 0);
    for (var i = 0; i < 256; i++) {
      var c = i;
      for (var j = 0; j < 8; j++) {
        c = (c & 1) != 0 ? (0xEDB88320 ^ (c >>> 1)) : (c >>> 1);
      }
      table[i] = c & 0xFFFFFFFF;
    }
    return table;
  }

  static int _crc32(Uint8List data) {
    var crc = 0xFFFFFFFF;
    for (var i = 0; i < data.length; i++) {
      crc = _crc32Table[(crc ^ data[i]) & 0xFF] ^ (crc >>> 8);
    }
    return (crc ^ 0xFFFFFFFF) & 0xFFFFFFFF;
  }

  void dispose() {
    _disposed = true;
    _bulkTcp.dispose();
    _pumpTimer?.cancel();
    for (final tr in _outgoing.values) {
      tr.closeStream();
      if (tr.completer != null && !tr.completer!.isCompleted) {
        tr.completer!.complete(false);
      }
    }
    _outgoing.clear();
    _incoming.clear();
    for (final g in _directIncomingGroups.values) {
      g.dispose();
    }
    for (final comp in _pendingFileControlRpcs.values) {
      if (!comp.isCompleted) {
        comp.completeError(StateError('AuxTransferChannel disposed'));
      }
    }
    _pendingFileControlRpcs.clear();
    _directIncomingGroups.clear();
    _directOutgoingGroups.clear();
    _clipboardTextCtrl.close();
    _clipboardImageCtrl.close();
    _filesReceivedCtrl.close();
    _desktopWallpaperCtrl.close();
    _progressCtrl.close();
    _directTransfersCtrl.close();
    _hostContextCtrl.close();
  }
}
