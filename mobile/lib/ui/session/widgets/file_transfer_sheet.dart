import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';

import '../../../core/layout/device_form_factor.dart';
import '../../../core/models/device_identity.dart';
import '../../../core/models/file_browser_sorter.dart';
import '../../../core/theme/osmium_motion.dart';
import '../../../core/theme/osmium_theme.dart';
import '../../../core/utils/platform_info.dart';
import '../../../services/session/aux_channel.dart';
import '../../../services/session/remote_session_controller.dart';
import '../../../state/app_controller.dart';
import 'session_signals.dart';

/// Frosted multi-threaded (MDM-style) file & folder transfer manager sheet.
class FileTransferSheet extends ConsumerStatefulWidget {
  const FileTransferSheet({
    super.key,
    required this.controller,
    required this.signals,
    required this.visible,
    required this.railInset,
    required this.onClose,
  });

  final RemoteSessionController controller;
  final SessionSignals signals;
  final bool visible;
  final double railInset;
  final VoidCallback onClose;

  @override
  ConsumerState<FileTransferSheet> createState() => _FileTransferSheetState();
}

class _FileTransferSheetState extends ConsumerState<FileTransferSheet>
    with SingleTickerProviderStateMixin {
  late final AnimationController _slide;
  int _sheetTab = 0; // 0 = Transfers, 1 = Remote PC Browser
  String _remotePath = '';
  String _remoteParent = '';
  List<RemoteFsEntry> _remoteEntries = const [];
  FileSortState _remoteSort = const FileSortState();
  final Set<String> _selectedRemote = <String>{};
  String? _focusedRemotePath;
  bool _remoteLoading = false;
  String? _remoteError;
  bool _initialRemoteLoaded = false;
  final Map<String, String> _pendingAutoOpenGroups = <String, String>{};
  final Set<String> _openedAutoGroups = <String>{};

  @override
  void initState() {
    super.initState();
    _slide = AnimationController(
      vsync: this,
      duration: OsmiumMotion.pagePush,
      reverseDuration: OsmiumMotion.pagePop,
      value: widget.visible ? 1 : 0,
    );
    widget.signals.directTransfers.addListener(_onDirectTransfersChanged);
  }

  @override
  void didUpdateWidget(covariant FileTransferSheet oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.signals != widget.signals) {
      oldWidget.signals.directTransfers.removeListener(
        _onDirectTransfersChanged,
      );
      widget.signals.directTransfers.addListener(_onDirectTransfersChanged);
    }
    if (widget.visible == oldWidget.visible) return;
    if (OsmiumMotion.reduced(context)) {
      _slide.value = widget.visible ? 1 : 0;
    } else if (widget.visible) {
      _slide.forward();
    } else {
      _slide.reverse();
    }
  }

  @override
  void dispose() {
    widget.signals.directTransfers.removeListener(_onDirectTransfersChanged);
    _slide.dispose();
    super.dispose();
  }

  void _onDirectTransfersChanged() {
    if (_pendingAutoOpenGroups.isEmpty) return;
    for (final snap in widget.signals.directTransfers.value) {
      if (!_pendingAutoOpenGroups.containsKey(snap.groupId)) continue;
      if (snap.status == DirectTransferStatus.completed) {
        final fallback = _pendingAutoOpenGroups.remove(snap.groupId);
        if (_openedAutoGroups.add(snap.groupId)) {
          final path = (snap.savedPath != null &&
                  snap.savedPath!.isNotEmpty &&
                  File(snap.savedPath!).existsSync())
              ? snap.savedPath!
              : (fallback ?? '');
          if (path.isNotEmpty && File(path).existsSync()) {
            unawaited(_openReceivedItem(path));
          }
        }
      } else if (snap.status == DirectTransferStatus.failed ||
          snap.status == DirectTransferStatus.cancelled ||
          snap.status == DirectTransferStatus.rejected) {
        _pendingAutoOpenGroups.remove(snap.groupId);
      }
    }
  }

  Future<void> _initRemoteDirIfNeeded() async {
    if (_initialRemoteLoaded) {
      if (_remoteEntries.isEmpty && !_remoteLoading) {
        await _loadRemoteDir(_remotePath);
      }
      return;
    }
    _initialRemoteLoaded = true;
    final devId = widget.controller.targetDeviceId ?? '';
    final saved = devId.isNotEmpty
        ? (await ref
              .read(settingsRepositoryProvider)
              .loadLastRemoteTransferPath(devId))
              .trim()
        : '';
    if (!mounted) return;
    await _loadRemoteDir(
      saved,
      fallbackToRootOnFailure: saved.isNotEmpty,
      persistPath: false,
    );
  }

  Future<void> _openRemoteFile(RemoteFsEntry entry) async {
    try {
      final tmp = await getTemporaryDirectory();
      final devKey = DeviceIdentity.normalizeDeviceId(
        widget.controller.targetDeviceId ?? '',
      );
      final hash =
          entry.fullPath.toLowerCase().hashCode.toUnsigned(32).toRadixString(16);
      final cacheDir = Directory(
        '${tmp.path}/file_preview/${devKey.isEmpty ? "remote" : devKey}/$hash',
      );
      if (!cacheDir.existsSync()) {
        cacheDir.createSync(recursive: true);
      }
      final expectedFile = File('${cacheDir.path}/${entry.name}');
      if (expectedFile.existsSync() &&
          entry.sizeBytes >= 0 &&
          expectedFile.lengthSync() == entry.sizeBytes) {
        await _openReceivedItem(expectedFile.path);
        return;
      }
      final res = await widget.controller.requestRemotePull(
        [entry.fullPath],
        destDir: cacheDir.path,
      );
      final gid = res?.groupId;
      if (res != null && res.ok && gid != null && gid.isNotEmpty) {
        _pendingAutoOpenGroups[gid] = expectedFile.path;
        _onDirectTransfersChanged();
      }
    } catch (_) {}
  }

  Future<void> _loadRemoteDir(
    String path, {
    bool fallbackToRootOnFailure = false,
    bool persistPath = true,
  }) async {
    setState(() {
      _remoteLoading = true;
      _remoteError = null;
      _selectedRemote.clear();
      _focusedRemotePath = null;
    });
    final res = await widget.controller.listRemoteDirectory(path);
    if (!mounted) return;
    if (res == null || !res.ok) {
      if (fallbackToRootOnFailure && path.isNotEmpty) {
        final devId = widget.controller.targetDeviceId ?? '';
        if (devId.isNotEmpty) {
          unawaited(
            ref
                .read(settingsRepositoryProvider)
                .saveLastRemoteTransferPath(devId, ''),
          );
        }
        await _loadRemoteDir(
          '',
          fallbackToRootOnFailure: false,
          persistPath: false,
        );
        return;
      }
      setState(() {
        _remoteLoading = false;
        _remoteError = res?.error ?? '读取远程目录失败';
      });
      return;
    }
    setState(() {
      _remoteLoading = false;
      _remotePath = res.currentPath;
      _remoteParent = res.parentPath;
      _remoteEntries = FileBrowserSorter.sortRemoteEntries(
        res.entries,
        _remoteSort,
      );
    });
    if (persistPath) {
      final devId = widget.controller.targetDeviceId ?? '';
      if (devId.isNotEmpty) {
        unawaited(
          ref
              .read(settingsRepositoryProvider)
              .saveLastRemoteTransferPath(devId, res.currentPath),
        );
      }
    }
  }

  Future<void> _downloadSelectedRemote() async {
    if (_selectedRemote.isEmpty) return;
    OsmiumHaptics.confirm();
    final paths = _selectedRemote.toList(growable: false);
    setState(() => _selectedRemote.clear());
    final res = await widget.controller.requestRemotePull(paths);
    if (!mounted) return;
    if (res != null && res.ok) {
      setState(() => _sheetTab = 0);
    }
  }

  void _toggleRemoteSort(FileSortColumn col) {
    OsmiumHaptics.selection();
    setState(() {
      _remoteSort = _remoteSort.toggle(col);
      _remoteEntries = FileBrowserSorter.sortRemoteEntries(
        _remoteEntries,
        _remoteSort,
      );
    });
  }

  Future<void> _pickPhotos() async {
    OsmiumHaptics.selection();
    final paths = await widget.controller.platformBridge.pickPhotosMedia();
    if (paths.isEmpty) return;
    await widget.controller.sendDirectPaths(
      paths,
      targetDirectory: _remotePath.isNotEmpty ? _remotePath : null,
    );
    if (mounted) setState(() => _sheetTab = 0);
  }

  Future<void> _pickFiles() async {
    OsmiumHaptics.selection();
    final result = await FilePicker.platform.pickFiles(allowMultiple: true);
    if (result == null || result.files.isEmpty) return;
    final paths = result.files
        .map((f) => f.path ?? '')
        .where((p) => p.isNotEmpty)
        .toList();
    if (paths.isEmpty) return;
    await widget.controller.sendDirectPaths(
      paths,
      targetDirectory: _remotePath.isNotEmpty ? _remotePath : null,
    );
    if (mounted) setState(() => _sheetTab = 0);
  }

  Future<void> _pickFolder() async {
    OsmiumHaptics.selection();
    final dirPath = await FilePicker.platform.getDirectoryPath();
    if (dirPath == null || dirPath.isEmpty) return;
    await widget.controller.sendDirectPaths(
      [dirPath],
      targetDirectory: _remotePath.isNotEmpty ? _remotePath : null,
    );
    if (mounted) setState(() => _sheetTab = 0);
  }

  static String _formatBytes(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) {
      return '${(bytes / 1024).toStringAsFixed(1)} KB';
    }
    if (bytes < 1024 * 1024 * 1024) {
      return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
    }
    return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
  }

  static String _formatSpeed(double bps) {
    if (bps <= 0) return '--';
    if (bps < 1024 * 1024) return '${(bps / 1024).toStringAsFixed(0)} KB/s';
    return '${(bps / (1024 * 1024)).toStringAsFixed(1)} MB/s';
  }

  static String _statusLabel(DirectTransferStatus s) => switch (s) {
    DirectTransferStatus.queued => '排队中',
    DirectTransferStatus.transferring => '传输中',
    DirectTransferStatus.paused => '已暂停',
    DirectTransferStatus.completed => '已完成',
    DirectTransferStatus.cancelled => '已取消',
    DirectTransferStatus.failed => '失败',
    DirectTransferStatus.rejected => '被拒绝',
  };

  @override
  Widget build(BuildContext context) {
    final size = MediaQuery.sizeOf(context);
    final pad = MediaQuery.paddingOf(context);
    final ui = DeviceLayoutResolver.of(context).ui;
    final isLandscape = size.width > size.height;
    final panelWidth = math.min(
      ui.fileDrawerWidth,
      math.max(260.0, size.width - widget.railInset - 36),
    );
    final portraitMaxHeight = math.min(
      size.height * 0.72,
      math.max(240.0, size.height - widget.railInset - pad.top - 16),
    );
    final extent = isLandscape ? panelWidth : portraitMaxHeight;

    return AnimatedBuilder(
      animation: _slide,
      builder: (context, child) {
        final t = _slide.value.clamp(0.0, 1.0);
        if (t == 0) return const SizedBox.shrink();
        final curve = _slide.status == AnimationStatus.reverse
            ? OsmiumMotion.exitCurve
            : OsmiumMotion.pushCurve;
        final eased = curve.transform(t).clamp(0.0, 1.0);
        final offset = (1 - eased) * extent;
        final dx = isLandscape ? offset : 0.0;
        final dy = isLandscape ? 0.0 : offset;

        return IgnorePointer(
          ignoring: t < 0.02,
          child: Stack(
            fit: StackFit.expand,
            children: [
              GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: widget.onClose,
                child: ColoredBox(
                  color: Colors.black.withValues(alpha: 0.36 * eased),
                ),
              ),
              Positioned(
                top: 0,
                left: 0,
                right: isLandscape ? widget.railInset : 0,
                bottom: isLandscape ? 0 : widget.railInset,
                child: ClipRect(
                  child: Align(
                    alignment: isLandscape
                        ? Alignment.centerRight
                        : Alignment.bottomCenter,
                    child: Transform.translate(
                      offset: Offset(dx, dy),
                      child: GestureDetector(onTap: () {}, child: child),
                    ),
                  ),
                ),
              ),
            ],
          ),
        );
      },
      child: SizedBox(
        width: isLandscape ? panelWidth : double.infinity,
        height: isLandscape ? double.infinity : null,
        child: ConstrainedBox(
          constraints: isLandscape
              ? const BoxConstraints.expand()
              : BoxConstraints(maxHeight: portraitMaxHeight),
          child: ClipRect(
            child: BackdropFilter(
              filter: OsmiumGlass.filter(28),
              child: Container(
                decoration: BoxDecoration(
                  color: OsmiumColors.sessionGlassPanelFill,
                  border: isLandscape
                      ? const Border(
                          left: BorderSide(
                            color: OsmiumColors.sessionGlassBorder,
                            width: 0.75,
                          ),
                        )
                      : const Border(
                          top: BorderSide(
                            color: OsmiumColors.sessionGlassBorder,
                            width: 0.75,
                          ),
                        ),
                ),
                padding: EdgeInsets.fromLTRB(
                  14,
                  isLandscape ? pad.top + 14 : 10,
                  14,
                  (isLandscape ? pad.bottom : 0) + 12,
                ),
                child: Column(
                  mainAxisSize: isLandscape
                      ? MainAxisSize.max
                      : MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (!isLandscape) ...[
                      Center(
                        child: Container(
                          width: 32,
                          height: 4,
                          decoration: BoxDecoration(
                            color: Colors.white.withValues(alpha: 0.24),
                            borderRadius: BorderRadius.circular(2),
                          ),
                        ),
                      ),
                      const SizedBox(height: 10),
                    ],
                    Row(
                      children: [
                        const Icon(
                          Icons.folder_copy_outlined,
                          size: 18,
                          color: OsmiumColors.accentOnGlass,
                        ),
                        const SizedBox(width: 8),
                        const Expanded(
                          child: Text(
                            '多线程文件传输',
                            style: TextStyle(
                              fontFamily: OsmiumTheme.fontFamily,
                              fontSize: 15.5,
                              fontWeight: FontWeight.w600,
                              color: Colors.white,
                            ),
                          ),
                        ),
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 7,
                            vertical: 2,
                          ),
                          decoration: BoxDecoration(
                            color: OsmiumColors.accentOnGlass.withValues(
                              alpha: 0.14,
                            ),
                            borderRadius: BorderRadius.circular(6),
                          ),
                          child: Text(
                            '无上限 · ${widget.controller.effectiveTransferThreads}线程',
                            style: OsmiumTheme.monoStyle(
                              fontSize: 10.5,
                              fontWeight: FontWeight.w600,
                              color: OsmiumColors.accentOnGlass,
                            ),
                          ),
                        ),
                        const SizedBox(width: 6),
                        GestureDetector(
                          onTap: widget.onClose,
                          child: Icon(
                            Icons.close_rounded,
                            size: 20,
                            color: Colors.white.withValues(alpha: 0.72),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 10),
                    Container(
                      padding: const EdgeInsets.all(3),
                      decoration: BoxDecoration(
                        color: Colors.white.withValues(alpha: 0.07),
                        borderRadius: BorderRadius.circular(10),
                      ),
                      child: Row(
                        children: [
                          Expanded(
                            child: GestureDetector(
                              behavior: HitTestBehavior.opaque,
                              onTap: () {
                                OsmiumHaptics.selection();
                                setState(() => _sheetTab = 0);
                              },
                              child: Container(
                                padding: const EdgeInsets.symmetric(
                                  vertical: 6,
                                ),
                                decoration: BoxDecoration(
                                  color: _sheetTab == 0
                                      ? OsmiumColors.accentOnGlass.withValues(
                                          alpha: 0.24,
                                        )
                                      : Colors.transparent,
                                  borderRadius: BorderRadius.circular(8),
                                ),
                                alignment: Alignment.center,
                                child: Text(
                                  '传输任务',
                                  style: TextStyle(
                                    fontFamily: OsmiumTheme.fontFamily,
                                    fontSize: 12.5,
                                    fontWeight: FontWeight.w600,
                                    color: _sheetTab == 0
                                        ? OsmiumColors.accentOnGlass
                                        : Colors.white70,
                                  ),
                                ),
                              ),
                            ),
                          ),
                          Expanded(
                            child: GestureDetector(
                              behavior: HitTestBehavior.opaque,
                              onTap: () {
                                OsmiumHaptics.selection();
                                setState(() => _sheetTab = 1);
                                unawaited(_initRemoteDirIfNeeded());
                              },
                              child: Container(
                                padding: const EdgeInsets.symmetric(
                                  vertical: 6,
                                ),
                                decoration: BoxDecoration(
                                  color: _sheetTab == 1
                                      ? OsmiumColors.accentOnGlass.withValues(
                                          alpha: 0.24,
                                        )
                                      : Colors.transparent,
                                  borderRadius: BorderRadius.circular(8),
                                ),
                                alignment: Alignment.center,
                                child: Text(
                                  '电脑文件',
                                  style: TextStyle(
                                    fontFamily: OsmiumTheme.fontFamily,
                                    fontSize: 12.5,
                                    fontWeight: FontWeight.w600,
                                    color: _sheetTab == 1
                                        ? OsmiumColors.accentOnGlass
                                        : Colors.white70,
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 10),
                    Row(
                      children: [
                        Expanded(
                          child: _ActionButton(
                            key: const ValueKey<String>(
                              'sheet_upload_photos_btn',
                            ),
                            icon: Icons.photo_library_rounded,
                            label: '相册',
                            primary: true,
                            onTap: _pickPhotos,
                          ),
                        ),
                        const SizedBox(width: 6),
                        Expanded(
                          child: _ActionButton(
                            icon: Icons.upload_file_rounded,
                            label: '文件',
                            primary: true,
                            onTap: _pickFiles,
                          ),
                        ),
                        const SizedBox(width: 6),
                        Expanded(
                          child: _ActionButton(
                            icon: Icons.create_new_folder_outlined,
                            label: '文件夹',
                            onTap: _pickFolder,
                          ),
                        ),
                      ],
                    ),
                    if (_sheetTab == 0) ...[
                      const SizedBox(height: 8),
                      Row(
                        children: [
                          Expanded(
                            child: Text(
                              '接收位置：${PlatformInfo.friendlyReceiveDirLabel(widget.controller.downloadDirectoryPath)}',
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontFamily: OsmiumTheme.fontFamily,
                                fontSize: 11,
                                color: Colors.white.withValues(alpha: 0.65),
                              ),
                            ),
                          ),
                          if (PlatformInfo.isApple) ...[
                            const SizedBox(width: 6),
                            GestureDetector(
                              behavior: HitTestBehavior.opaque,
                              onTap: () => _revealInFiles(
                                widget.controller.downloadDirectoryPath.isNotEmpty
                                    ? widget.controller.downloadDirectoryPath
                                    : PlatformInfo.defaultDownloadDir,
                              ),
                              child: Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 8,
                                  vertical: 4,
                                ),
                                decoration: BoxDecoration(
                                  color: Colors.white.withValues(alpha: 0.12),
                                  borderRadius: BorderRadius.circular(7),
                                ),
                                child: Text(
                                  PlatformInfo.isIOS ? '在「文件」中查看' : '打开访达',
                                  style: const TextStyle(
                                    fontFamily: OsmiumTheme.fontFamily,
                                    fontSize: 10.5,
                                    fontWeight: FontWeight.w600,
                                    color: Colors.white,
                                  ),
                                ),
                              ),
                            ),
                          ],
                        ],
                      ),
                    ],
                    const SizedBox(height: 10),
                    Container(
                      height: 0.75,
                      color: OsmiumColors.sessionGlassHairline,
                    ),
                    const SizedBox(height: 10),
                    if (_sheetTab == 1)
                      Flexible(child: _buildRemoteBrowserGlass(isLandscape))
                    else
                      Flexible(
                        child: ValueListenableBuilder<List<DirectTransferSnapshot>>(
                          valueListenable: widget.signals.directTransfers,
                          builder: (context, items, _) {
                            if (items.isEmpty) {
                              return Padding(
                                padding: const EdgeInsets.symmetric(vertical: 28),
                                child: Column(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Icon(
                                      Icons.swap_vert_circle_outlined,
                                      size: 34,
                                      color: Colors.white.withValues(alpha: 0.28),
                                    ),
                                    const SizedBox(height: 8),
                                    Text(
                                      '暂无传输任务',
                                      style: TextStyle(
                                        fontFamily: OsmiumTheme.fontFamily,
                                        fontSize: 13.5,
                                        fontWeight: FontWeight.w500,
                                        color: Colors.white.withValues(
                                          alpha: 0.68,
                                        ),
                                      ),
                                    ),
                                    const SizedBox(height: 4),
                                    Text(
                                      '支持任意大小文件与整个文件夹，可切至「电脑文件」直接下载远端文件',
                                      textAlign: TextAlign.center,
                                      style: TextStyle(
                                        fontFamily: OsmiumTheme.fontFamily,
                                        fontSize: 11.5,
                                        color: Colors.white.withValues(
                                          alpha: 0.45,
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              );
                            }
                            final reversed = items.reversed.toList();
                            return ListView.separated(
                              shrinkWrap: !isLandscape,
                              itemCount: reversed.length,
                              separatorBuilder: (_, _) =>
                                  const SizedBox(height: 8),
                              itemBuilder: (_, idx) =>
                                  _buildTransferCard(reversed[idx]),
                            );
                          },
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildRemoteBrowserGlass(bool isLandscape) {
    return Column(
      mainAxisSize: isLandscape ? MainAxisSize.max : MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            _MiniIconBtn(
              icon: Icons.home_rounded,
              onTap: () => _loadRemoteDir(''),
            ),
            if (_remotePath.isNotEmpty) ...[
              const SizedBox(width: 6),
              _MiniIconBtn(
                icon: Icons.arrow_upward_rounded,
                onTap: () => _loadRemoteDir(_remoteParent),
              ),
            ],
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                _remotePath.isEmpty ? '此电脑' : _remotePath,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: OsmiumTheme.monoStyle(
                  fontSize: 11,
                  color: Colors.white.withValues(alpha: 0.72),
                ),
              ),
            ),
            _MiniIconBtn(
              icon: Icons.refresh_rounded,
              onTap: () => _loadRemoteDir(_remotePath),
            ),
          ],
        ),
        const SizedBox(height: 6),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 3),
          decoration: BoxDecoration(
            color: Colors.white.withValues(alpha: 0.06),
            borderRadius: BorderRadius.circular(8),
          ),
          child: Row(
            children: [
              for (final (col, label) in const [
                (FileSortColumn.name, '名称'),
                (FileSortColumn.modified, '日期'),
                (FileSortColumn.type, '类型'),
                (FileSortColumn.size, '大小'),
              ])
                Expanded(
                  flex: col == FileSortColumn.name ? 3 : 2,
                  child: GestureDetector(
                    key: ValueKey<String>('sheet_remote_sort_${col.name}'),
                    behavior: HitTestBehavior.opaque,
                    onTap: () => _toggleRemoteSort(col),
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 5,
                        vertical: 4,
                      ),
                      decoration: BoxDecoration(
                        color: _remoteSort.column == col
                            ? OsmiumColors.accentOnGlass.withValues(alpha: 0.22)
                            : Colors.transparent,
                        borderRadius: BorderRadius.circular(6),
                      ),
                      alignment: col == FileSortColumn.size
                          ? Alignment.centerRight
                          : Alignment.centerLeft,
                      child: Text(
                        '$label${_remoteSort.indicatorFor(col)}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontFamily: OsmiumTheme.fontFamily,
                          fontSize: 10.5,
                          fontWeight: _remoteSort.column == col
                              ? FontWeight.w700
                              : FontWeight.w500,
                          color: _remoteSort.column == col
                              ? OsmiumColors.accentOnGlass
                              : Colors.white60,
                        ),
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
        const SizedBox(height: 6),
        if (_remoteLoading)
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 28),
            child: Center(
              child: SizedBox(
                width: 22,
                height: 22,
                child: CircularProgressIndicator(
                  strokeWidth: 2,
                  color: OsmiumColors.accentOnGlass,
                ),
              ),
            ),
          )
        else if (_remoteError != null)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 20),
            child: Text(
              _remoteError!,
              textAlign: TextAlign.center,
              style: const TextStyle(
                fontFamily: OsmiumTheme.fontFamily,
                fontSize: 12,
                color: OsmiumColors.dangerFgDark,
              ),
            ),
          )
        else
          Flexible(
            child: ListView.separated(
              shrinkWrap: !isLandscape,
              itemCount: _remoteEntries.length,
              separatorBuilder: (_, _) => const SizedBox(height: 6),
              itemBuilder: (_, idx) {
                final e = _remoteEntries[idx];
                final selected = _selectedRemote.contains(e.fullPath);
                final focused = _focusedRemotePath == e.fullPath;
                final canSelect = !e.isDrive;
                return Container(
                  decoration: BoxDecoration(
                    color: selected
                        ? OsmiumColors.accentOnGlass.withValues(alpha: 0.22)
                        : focused
                        ? Colors.white.withValues(alpha: 0.13)
                        : Colors.white.withValues(alpha: 0.06),
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(
                      color: selected
                          ? OsmiumColors.accentOnGlass.withValues(alpha: 0.5)
                          : OsmiumColors.sessionGlassHairline,
                      width: 0.75,
                    ),
                  ),
                  child: Row(
                    children: [
                      if (canSelect)
                        GestureDetector(
                          behavior: HitTestBehavior.opaque,
                          onTap: () {
                            OsmiumHaptics.selection();
                            setState(() {
                              if (selected) {
                                _selectedRemote.remove(e.fullPath);
                              } else {
                                _selectedRemote.add(e.fullPath);
                              }
                            });
                          },
                          child: Padding(
                            padding: const EdgeInsets.fromLTRB(10, 9, 8, 9),
                            child: Icon(
                              selected
                                  ? Icons.check_box_rounded
                                  : Icons.check_box_outline_blank_rounded,
                              size: 18,
                              color: selected
                                  ? OsmiumColors.accentOnGlass
                                  : Colors.white54,
                            ),
                          ),
                        )
                      else
                        const SizedBox(width: 10),
                      Expanded(
                        child: GestureDetector(
                          behavior: HitTestBehavior.opaque,
                          onTap: () {
                            OsmiumHaptics.selection();
                            setState(() => _focusedRemotePath = e.fullPath);
                          },
                          onDoubleTap: () {
                            OsmiumHaptics.confirm();
                            if (e.isDirectory || e.isDrive) {
                              unawaited(_loadRemoteDir(e.fullPath));
                            } else {
                              unawaited(_openRemoteFile(e));
                            }
                          },
                          child: Padding(
                            padding: const EdgeInsets.fromLTRB(0, 8, 10, 8),
                            child: Row(
                              children: [
                                Icon(
                                  e.isDrive
                                      ? Icons.storage_rounded
                                      : (e.isDirectory
                                            ? Icons.folder_rounded
                                            : Icons.insert_drive_file_outlined),
                                  size: 17,
                                  color: e.isDirectory
                                      ? const Color(0xFFFACC15)
                                      : OsmiumColors.accentOnGlass,
                                ),
                                const SizedBox(width: 8),
                                Expanded(
                                  child: Text(
                                    e.name,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(
                                      fontFamily: OsmiumTheme.fontFamily,
                                      fontSize: 12.5,
                                      color: Colors.white,
                                    ),
                                  ),
                                ),
                                if (!e.isDirectory && !e.isDrive)
                                  Text(
                                    _formatBytes(e.sizeBytes),
                                    style: OsmiumTheme.monoStyle(
                                      fontSize: 10.5,
                                      color: Colors.white54,
                                    ),
                                  )
                                else
                                  const Icon(
                                    Icons.chevron_right_rounded,
                                    size: 16,
                                    color: Colors.white54,
                                  ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                );
              },
            ),
          ),
        if (_selectedRemote.isNotEmpty) ...[
          const SizedBox(height: 8),
          _ActionButton(
            icon: Icons.download_rounded,
            label:
                '下载已选 ${_selectedRemote.length} 项到${DeviceLayoutResolver.of(context).deviceNoun}',
            primary: true,
            onTap: _downloadSelectedRemote,
          ),
        ],
      ],
    );
  }

  Future<void> _openReceivedItem(String path) async {
    OsmiumHaptics.selection();
    final ok = await widget.controller.platformBridge.openLocalFile(path);
    if (!ok && mounted) {
      final noun = DeviceLayoutResolver.of(context).deviceNoun;
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        SnackBar(
          content: Text(
            PlatformInfo.isIOS
                ? '无法直接预览该文件，可点「分享」用其他 App 打开或存到「文件」'
                : '无法打开该文件，请确认$noun已安装对应的查看应用',
          ),
          duration: const Duration(seconds: 2),
        ),
      );
    }
  }

  Future<void> _shareReceivedItem(String path) async {
    OsmiumHaptics.selection();
    final ok = await widget.controller.platformBridge.shareLocalFile(path);
    if (!ok && mounted) {
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        const SnackBar(
          content: Text('无法调起系统分享面板'),
          duration: Duration(seconds: 2),
        ),
      );
    }
  }

  Future<void> _revealInFiles(String path) async {
    OsmiumHaptics.selection();
    final ok = await widget.controller.platformBridge.revealInFiles(path);
    if (!ok && mounted) {
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        SnackBar(
          content: Text(
            PlatformInfo.isIOS
                ? '请在系统「文件」App → ${PlatformInfo.isIPad ? "我的 iPad" : "我的 iPhone"} → Osmium Next 中查看'
                : '无法打开系统文件管理器',
          ),
          duration: const Duration(seconds: 3),
        ),
      );
    }
  }

  Future<void> _saveReceivedToPhotos(String path) async {
    OsmiumHaptics.selection();
    final ok = await widget.controller.platformBridge.saveToPhotos(path);
    if (mounted) {
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        SnackBar(
          content: Text(ok ? '已保存到系统相册' : '保存相册失败，请检查相册写入权限'),
          duration: const Duration(seconds: 2),
        ),
      );
    }
  }

  Widget _buildTransferCard(DirectTransferSnapshot item) {
    final isRunning =
        item.status == DirectTransferStatus.transferring ||
        item.status == DirectTransferStatus.queued;
    final isPaused = item.status == DirectTransferStatus.paused;
    final isError =
        item.status == DirectTransferStatus.failed ||
        item.status == DirectTransferStatus.rejected;
    final canOpenLocal =
        !item.isOutgoing &&
        item.status == DirectTransferStatus.completed &&
        item.savedPath != null &&
        item.savedPath!.isNotEmpty;
    final pct = (item.progress * 100).clamp(0, 100).round();

    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: canOpenLocal ? () => _openReceivedItem(item.savedPath!) : null,
      child: Container(
        padding: const EdgeInsets.all(10),
        decoration: BoxDecoration(
          color: Colors.white.withValues(alpha: 0.06),
          borderRadius: BorderRadius.circular(12),
          border: Border.all(
            color: canOpenLocal
                ? OsmiumColors.accentOnGlass.withValues(alpha: 0.35)
                : OsmiumColors.sessionGlassHairline,
            width: 0.75,
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Icon(
                  item.isFolder
                      ? Icons.folder_rounded
                      : Icons.insert_drive_file_rounded,
                  size: 16,
                  color: OsmiumColors.accentOnGlass,
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    '${item.isOutgoing ? "↑" : "↓"} ${item.displayName}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontFamily: OsmiumTheme.fontFamily,
                      fontSize: 13,
                      fontWeight: FontWeight.w500,
                      color: Colors.white,
                    ),
                  ),
                ),
                const SizedBox(width: 6),
                Text(
                  isRunning ? '$pct%' : _statusLabel(item.status),
                  style: OsmiumTheme.monoStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w600,
                    color: isError
                        ? OsmiumColors.dangerFgDark
                        : OsmiumColors.accentOnGlass,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 6),
            ClipRRect(
              borderRadius: BorderRadius.circular(2.5),
              child: LinearProgressIndicator(
                value: item.progress,
                minHeight: 4,
                backgroundColor: Colors.white12,
                valueColor: AlwaysStoppedAnimation(
                  isError
                      ? OsmiumColors.dangerFgDark
                      : OsmiumColors.accentOnGlass,
                ),
              ),
            ),
            const SizedBox(height: 6),
            Row(
              children: [
                Expanded(
                  child: Text(
                    '${_formatBytes(item.transferredBytes)} / ${_formatBytes(item.totalBytes)}'
                    '${item.totalFiles > 1 ? " · ${item.completedFiles}/${item.totalFiles} 项" : ""}'
                    '${isRunning ? " · ${_formatSpeed(item.speedBytesPerSec)}" : ""}'
                    '${isRunning && item.activeThreads > 0 ? " · ${item.activeThreads}线程" : ""}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: OsmiumTheme.monoStyle(
                      fontSize: 10.5,
                      color: Colors.white.withValues(alpha: 0.65),
                    ),
                  ),
                ),
                if (canOpenLocal) ...[
                  const SizedBox(width: 6),
                  GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: () => _openReceivedItem(item.savedPath!),
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 9,
                        vertical: 4,
                      ),
                      decoration: BoxDecoration(
                        color: OsmiumColors.accentOnGlass.withValues(
                          alpha: 0.22,
                        ),
                        borderRadius: BorderRadius.circular(7),
                        border: Border.all(
                          color: OsmiumColors.accentOnGlass.withValues(
                            alpha: 0.45,
                          ),
                          width: 0.75,
                        ),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            PlatformInfo.isIOS
                                ? Icons.visibility_rounded
                                : Icons.open_in_new_rounded,
                            size: 12,
                            color: Colors.white,
                          ),
                          const SizedBox(width: 4),
                          Text(
                            PlatformInfo.isIOS ? '预览' : '打开',
                            style: const TextStyle(
                              fontFamily: OsmiumTheme.fontFamily,
                              fontSize: 11,
                              fontWeight: FontWeight.w600,
                              color: Colors.white,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                  const SizedBox(width: 5),
                  GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: () => _shareReceivedItem(item.savedPath!),
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 4,
                      ),
                      decoration: BoxDecoration(
                        color: Colors.white.withValues(alpha: 0.12),
                        borderRadius: BorderRadius.circular(7),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            PlatformInfo.isApple
                                ? Icons.ios_share_rounded
                                : Icons.share_rounded,
                            size: 12,
                            color: Colors.white,
                          ),
                          const SizedBox(width: 3),
                          Text(
                            PlatformInfo.isMacOS ? '访达' : '分享',
                            style: const TextStyle(
                              fontFamily: OsmiumTheme.fontFamily,
                              fontSize: 11,
                              fontWeight: FontWeight.w600,
                              color: Colors.white,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                  if (PlatformInfo.isIOS &&
                      !item.isFolder &&
                      PlatformInfo.isMediaFilePath(item.savedPath!)) ...[
                    const SizedBox(width: 5),
                    GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTap: () => _saveReceivedToPhotos(item.savedPath!),
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 4,
                        ),
                        decoration: BoxDecoration(
                          color: Colors.white.withValues(alpha: 0.12),
                          borderRadius: BorderRadius.circular(7),
                        ),
                        child: const Text(
                          '存相册',
                          style: TextStyle(
                            fontFamily: OsmiumTheme.fontFamily,
                            fontSize: 11,
                            fontWeight: FontWeight.w600,
                            color: Colors.white,
                          ),
                        ),
                      ),
                    ),
                  ],
                ],
                if (isRunning || isPaused) ...[
                  const SizedBox(width: 6),
                  _MiniIconBtn(
                    icon: isPaused
                        ? Icons.play_arrow_rounded
                        : Icons.pause_rounded,
                    onTap: () {
                      OsmiumHaptics.selection();
                      if (isPaused) {
                        widget.controller.resumeDirectTransfer(item.groupId);
                      } else {
                        widget.controller.pauseDirectTransfer(item.groupId);
                      }
                    },
                  ),
                  const SizedBox(width: 4),
                  _MiniIconBtn(
                    icon: Icons.close_rounded,
                    danger: true,
                    onTap: () {
                      OsmiumHaptics.selection();
                      widget.controller.cancelDirectTransfer(item.groupId);
                    },
                  ),
                ],
              ],
            ),
            if (canOpenLocal) ...[
              const SizedBox(height: 4),
              Text(
                '已保存至 ${PlatformInfo.formatDisplayPath(item.savedPath!)}',
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontFamily: OsmiumTheme.fontFamily,
                  fontSize: 10.5,
                  color: Colors.white.withValues(alpha: 0.58),
                ),
              ),
            ],
            if (item.errorMessage != null && item.errorMessage!.isNotEmpty) ...[
              const SizedBox(height: 4),
              Text(
                item.errorMessage!,
                style: const TextStyle(
                  fontFamily: OsmiumTheme.fontFamily,
                  fontSize: 11,
                  color: OsmiumColors.dangerFgDark,
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _ActionButton extends StatelessWidget {
  const _ActionButton({
    super.key,
    required this.icon,
    required this.label,
    required this.onTap,
    this.primary = false,
  });

  final IconData icon;
  final String label;
  final VoidCallback onTap;
  final bool primary;

  @override
  Widget build(BuildContext context) {
    final ui = DeviceLayoutResolver.of(context).ui;
    final large = ui.isLargeUi;
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: Container(
        height: ui.drawerControlHeight,
        decoration: BoxDecoration(
          color: primary
              ? OsmiumColors.accentOnGlass.withValues(alpha: 0.22)
              : Colors.white.withValues(alpha: 0.08),
          borderRadius: BorderRadius.circular(large ? 12 : 10),
          border: Border.all(
            color: primary
                ? OsmiumColors.accentOnGlass.withValues(alpha: 0.5)
                : OsmiumColors.sessionGlassHairline,
            width: 0.75,
          ),
        ),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(
              icon,
              size: large ? 19 : 16,
              color: primary
                  ? OsmiumColors.accentOnGlass
                  : Colors.white.withValues(alpha: 0.85),
            ),
            const SizedBox(width: 6),
            Text(
              label,
              style: TextStyle(
                fontFamily: OsmiumTheme.fontFamily,
                fontSize: large ? 14 : 12.5,
                fontWeight: FontWeight.w600,
                color: primary ? OsmiumColors.accentOnGlass : Colors.white,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _MiniIconBtn extends StatelessWidget {
  const _MiniIconBtn({
    required this.icon,
    required this.onTap,
    this.danger = false,
  });

  final IconData icon;
  final VoidCallback onTap;
  final bool danger;

  @override
  Widget build(BuildContext context) {
    final ui = DeviceLayoutResolver.of(context).ui;
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: Container(
        width: ui.miniActionBtnSize,
        height: ui.miniActionBtnSize,
        decoration: BoxDecoration(
          color: danger
              ? OsmiumColors.dangerBgDark.withValues(alpha: 0.5)
              : Colors.white.withValues(alpha: 0.1),
          borderRadius: BorderRadius.circular(ui.isLargeUi ? 9 : 7),
        ),
        child: Icon(
          icon,
          size: ui.isLargeUi ? 19 : 15,
          color: danger ? OsmiumColors.dangerFgDark : Colors.white,
        ),
      ),
    );
  }
}
