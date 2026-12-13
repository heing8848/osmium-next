import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_miuix/miuix.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/layout/device_form_factor.dart';
import '../../core/models/file_browser_sorter.dart';
import '../../core/theme/osmium_motion.dart';
import '../../core/theme/osmium_theme.dart';
import '../../services/storage/storage_manager_service.dart';
import '../../state/app_controller.dart';
import '../shared/home_widgets.dart';

enum _StorageFilter { all, received, cacheAndTemp }

/// Storage & Deletion Manager page:
/// - Live footprint breakdown (Received files vs Staging / Incomplete `.osmium.part` / Temp Cache)
/// - Prominent **「一键清理缓存」** & **「清空并删除」** buttons
/// - Size-sorted **「删除列表」** with category filters, select-all, per-row delete,
///   and batch delete of selected items.
class StorageManagerPage extends ConsumerStatefulWidget {
  const StorageManagerPage({
    super.key,
    @visibleForTesting this.serviceOverride,
  });

  final StorageManagerService? serviceOverride;

  @override
  ConsumerState<StorageManagerPage> createState() => _StorageManagerPageState();
}

class _StorageManagerPageState extends ConsumerState<StorageManagerPage> {
  StorageAuditSnapshot _snapshot = StorageAuditSnapshot.empty;
  bool _loading = true;
  bool _busy = false;
  _StorageFilter _filter = _StorageFilter.all;
  bool _sortBySizeDesc = true;
  final Set<String> _selectedPaths = <String>{};
  String? _bannerMessage;
  Timer? _bannerTimer;

  StorageManagerService get _service =>
      widget.serviceOverride ?? ref.read(storageManagerProvider);

  @override
  void initState() {
    super.initState();
    unawaited(_refresh());
  }

  @override
  void dispose() {
    _bannerTimer?.cancel();
    super.dispose();
  }

  void _showBanner(String text) {
    _bannerTimer?.cancel();
    if (!mounted) return;
    setState(() => _bannerMessage = text);
    _bannerTimer = Timer(const Duration(seconds: 4), () {
      if (mounted) setState(() => _bannerMessage = null);
    });
  }

  Future<void> _refresh() async {
    if (!mounted) return;
    setState(() => _loading = true);
    try {
      final snap = await _service.scan();
      if (!mounted) return;
      final existingPaths = snap.entries.map((e) => e.path).toSet();
      setState(() {
        _snapshot = snap;
        _selectedPaths.removeWhere((p) => !existingPaths.contains(p));
        _loading = false;
      });
    } catch (_) {
      if (mounted) setState(() => _loading = false);
    }
  }

  List<StorageEntry> get _filteredEntries {
    final base = _snapshot.entries.where((e) {
      return switch (_filter) {
        _StorageFilter.all => true,
        _StorageFilter.received => e.category == StorageEntryCategory.received,
        _StorageFilter.cacheAndTemp => e.isCacheOrTemp,
      };
    }).toList();
    if (_sortBySizeDesc) {
      base.sort((a, b) {
        final cmp = b.sizeBytes.compareTo(a.sizeBytes);
        return cmp != 0 ? cmp : b.modifiedUtcMs.compareTo(a.modifiedUtcMs);
      });
    } else {
      base.sort((a, b) {
        final cmp = b.modifiedUtcMs.compareTo(a.modifiedUtcMs);
        return cmp != 0 ? cmp : b.sizeBytes.compareTo(a.sizeBytes);
      });
    }
    return base;
  }

  Future<void> _onClearCacheOnly() async {
    if (_busy) return;
    if (_snapshot.cacheAndTempCount == 0 && _snapshot.cacheAndTempBytes == 0) {
      _showBanner('当前没有需要清理的暂存或残片缓存');
      return;
    }
    OsmiumHaptics.confirm();
    setState(() => _busy = true);
    try {
      final res = await _service.clearCacheAndTemp();
      await _refresh();
      _showBanner(
        res.deletedCount > 0 || res.freedBytes > 0
            ? '已清理 ${res.deletedCount} 项缓存/暂存，释放 ${StorageManagerService.formatBytes(res.freedBytes)}'
            : '缓存已清理完成',
      );
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _onClearAllAndDelete() async {
    if (_busy) return;
    if (_snapshot.totalCount == 0 && _snapshot.totalBytes == 0) {
      _showBanner('当前目录已为空，无需清空');
      return;
    }
    OsmiumHaptics.confirm();
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('确认清空并删除全部？'),
        content: Text(
          '将永久删除 Osmium Next 本地保存的全部 ${_snapshot.totalCount} 项内容'
          '（共 ${StorageManagerService.formatBytes(_snapshot.totalBytes)}），'
          '包括所有已接收文件、历史分享/相册暂存、未完成残片和临时缓存。\n\n'
          '此操作不可撤销（不会影响你系统相册或电脑中的原文件）。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: const Color(0xFFD93025),
              foregroundColor: Colors.white,
            ),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('确认清空并删除'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;

    setState(() => _busy = true);
    try {
      final res = await _service.clearAllAndDelete();
      _selectedPaths.clear();
      await _refresh();
      _showBanner(
        '已清空并删除 ${res.deletedCount} 项，释放 ${StorageManagerService.formatBytes(res.freedBytes)}',
      );
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _onDeleteSingle(StorageEntry entry) async {
    if (_busy) return;
    OsmiumHaptics.selection();
    if (entry.category == StorageEntryCategory.received) {
      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('删除该文件？'),
          content: Text(
            '确定要永久删除「${entry.name}」'
            '（${StorageManagerService.formatBytes(entry.sizeBytes)}）吗？',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: const Text('取消'),
            ),
            FilledButton(
              style: FilledButton.styleFrom(
                backgroundColor: const Color(0xFFD93025),
                foregroundColor: Colors.white,
              ),
              onPressed: () => Navigator.of(ctx).pop(true),
              child: const Text('删除'),
            ),
          ],
        ),
      );
      if (ok != true || !mounted) return;
    }

    setState(() => _busy = true);
    try {
      final res = await _service.deleteEntries([entry]);
      _selectedPaths.remove(entry.path);
      await _refresh();
      _showBanner(
        '已删除「${entry.name}」，释放 ${StorageManagerService.formatBytes(res.freedBytes)}',
      );
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _onDeleteSelected() async {
    if (_busy || _selectedPaths.isEmpty) return;
    final targets = _snapshot.entries
        .where((e) => _selectedPaths.contains(e.path))
        .toList(growable: false);
    if (targets.isEmpty) return;

    final totalSelBytes = targets.fold<int>(0, (sum, e) => sum + e.sizeBytes);
    OsmiumHaptics.confirm();
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('删除已选的 ${targets.length} 项？'),
        content: Text(
          '将永久删除选中的 ${targets.length} 项内容'
          '（共 ${StorageManagerService.formatBytes(totalSelBytes)}），此操作不可撤销。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: const Color(0xFFD93025),
              foregroundColor: Colors.white,
            ),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('确认删除'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;

    setState(() => _busy = true);
    try {
      final res = await _service.deleteEntries(targets);
      _selectedPaths.clear();
      await _refresh();
      _showBanner(
        '已删除 ${res.deletedCount} 项，释放 ${StorageManagerService.formatBytes(res.freedBytes)}',
      );
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _toggleSelectAll(List<StorageEntry> visible) {
    OsmiumHaptics.selection();
    final visiblePaths = visible.map((e) => e.path).toSet();
    final allSelected =
        visiblePaths.isNotEmpty && visiblePaths.every(_selectedPaths.contains);
    setState(() {
      if (allSelected) {
        _selectedPaths.removeAll(visiblePaths);
      } else {
        _selectedPaths.addAll(visiblePaths);
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final theme = MiuixTheme.of(context);
    final colors = theme.colors;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final layout = DeviceLayoutResolver.of(context);
    final visible = _filteredEntries;
    final allVisibleSelected =
        visible.isNotEmpty && visible.every((e) => _selectedPaths.contains(e.path));

    final selectedEntries = _snapshot.entries
        .where((e) => _selectedPaths.contains(e.path))
        .toList(growable: false);
    final selectedBytes = selectedEntries.fold<int>(
      0,
      (sum, e) => sum + e.sizeBytes,
    );

    final totalBytes = _snapshot.totalBytes;
    final receivedRatio = totalBytes > 0
        ? (_snapshot.receivedBytes / totalBytes).clamp(0.0, 1.0)
        : 0.0;
    final cacheRatio = totalBytes > 0
        ? (_snapshot.cacheAndTempBytes / totalBytes).clamp(0.0, 1.0)
        : 0.0;

    return Scaffold(
      backgroundColor: colors.surface,
      appBar: AppBar(
        backgroundColor: colors.surface,
        elevation: 0,
        scrolledUnderElevation: 0.5,
        title: Text(
          '存储空间管理',
          style: TextStyle(
            fontFamily: OsmiumTheme.fontFamily,
            fontSize: 18,
            fontWeight: FontWeight.w700,
            color: colors.onSurface,
          ),
        ),
        actions: [
          IconButton(
            tooltip: '重新扫描',
            onPressed: _loading || _busy ? null : _refresh,
            icon: Icon(Icons.refresh_rounded, color: colors.onSurface),
          ),
        ],
      ),
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: BoxConstraints(maxWidth: layout.contentMaxWidth),
            child: Column(
              children: [
                if (_bannerMessage != null)
                  Container(
                    margin: const EdgeInsets.fromLTRB(16, 4, 16, 6),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 14,
                      vertical: 10,
                    ),
                    decoration: BoxDecoration(
                      color: OsmiumColors.onlineBg(isDark),
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: Row(
                      children: [
                        Icon(
                          Icons.check_circle_rounded,
                          size: 18,
                          color: OsmiumColors.onlineFg(isDark),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            _bannerMessage!,
                            style: TextStyle(
                              fontFamily: OsmiumTheme.fontFamily,
                              fontSize: 13,
                              fontWeight: FontWeight.w500,
                              color: OsmiumColors.onlineFg(isDark),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                // Summary Card + Action Buttons
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 6, 16, 10),
                  child: OsmiumSurfaceCard(
                    child: Padding(
                      padding: const EdgeInsets.all(16),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Row(
                            crossAxisAlignment: CrossAxisAlignment.end,
                            children: [
                              Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    'Osmium 本地总占用',
                                    style: TextStyle(
                                      fontFamily: OsmiumTheme.fontFamily,
                                      fontSize: 12.5,
                                      color: colors.onSurfaceVariantSummary,
                                    ),
                                  ),
                                  const SizedBox(height: 2),
                                  Text(
                                    _loading
                                        ? '正在扫描…'
                                        : StorageManagerService.formatBytes(
                                            totalBytes,
                                          ),
                                    key: const ValueKey<String>(
                                      'storage_total_bytes_text',
                                    ),
                                    style: TextStyle(
                                      fontFamily: OsmiumTheme.fontFamily,
                                      fontSize: 28,
                                      fontWeight: FontWeight.w800,
                                      color: colors.onSurface,
                                    ),
                                  ),
                                ],
                              ),
                              const Spacer(),
                              Text(
                                '共 ${_snapshot.totalCount} 项',
                                style: TextStyle(
                                  fontFamily: OsmiumTheme.fontFamily,
                                  fontSize: 13,
                                  fontWeight: FontWeight.w600,
                                  color: colors.onSurfaceVariantSummary,
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 12),
                          // Proportional Segmented Bar
                          ClipRRect(
                            borderRadius: BorderRadius.circular(6),
                            child: SizedBox(
                              height: 10,
                              child: LayoutBuilder(
                                builder: (_, c) {
                                  final w = c.maxWidth;
                                  final recW = w * receivedRatio;
                                  final cacheW = w * cacheRatio;
                                  return Stack(
                                    children: [
                                      Container(
                                        color: colors.onSurface.withValues(
                                          alpha: 0.08,
                                        ),
                                      ),
                                      Row(
                                        children: [
                                          if (recW > 0)
                                            Container(
                                              width: recW,
                                              color: colors.primary,
                                            ),
                                          if (cacheW > 0)
                                            Container(
                                              width: cacheW,
                                              color: const Color(0xFFF59E0B),
                                            ),
                                        ],
                                      ),
                                    ],
                                  );
                                },
                              ),
                            ),
                          ),
                          const SizedBox(height: 10),
                          Wrap(
                            spacing: 16,
                            runSpacing: 6,
                            children: [
                              _LegendChip(
                                color: colors.primary,
                                label:
                                    '已接收文件：${StorageManagerService.formatBytes(_snapshot.receivedBytes)} (${_snapshot.receivedCount})',
                                textColor: colors.onSurfaceVariantSummary,
                              ),
                              _LegendChip(
                                color: const Color(0xFFF59E0B),
                                label:
                                    '暂存/残片/缓存：${StorageManagerService.formatBytes(_snapshot.cacheAndTempBytes)} (${_snapshot.cacheAndTempCount})',
                                textColor: colors.onSurfaceVariantSummary,
                              ),
                            ],
                          ),
                          const SizedBox(height: 14),
                          Row(
                            children: [
                              Expanded(
                                child: MiuixTextButton(
                                  '一键清理缓存',
                                  key: const ValueKey<String>(
                                    'storage_clear_cache_btn',
                                  ),
                                  onPressed: _busy || _loading
                                      ? null
                                      : _onClearCacheOnly,
                                  minHeight: 44,
                                  colors: MiuixButtonDefaults.buttonColorsPrimary(
                                    context,
                                  ),
                                ),
                              ),
                              const SizedBox(width: 10),
                              Expanded(
                                child: MiuixTextButton(
                                  '清空并删除',
                                  key: const ValueKey<String>(
                                    'storage_clear_all_delete_btn',
                                  ),
                                  onPressed: _busy || _loading
                                      ? null
                                      : _onClearAllAndDelete,
                                  minHeight: 44,
                                  colors: MiuixButtonColors(
                                    color: OsmiumColors.dangerBg(isDark),
                                    disabledColor:
                                        colors.disabledSecondaryVariant,
                                    contentColor: OsmiumColors.dangerFg(isDark),
                                    disabledContentColor:
                                        colors.disabledOnSecondaryVariant,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
                // Deletion List Header + Filters + Select All
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 2, 16, 8),
                  child: Row(
                    children: [
                      Expanded(
                        child: SingleChildScrollView(
                          scrollDirection: Axis.horizontal,
                          child: Row(
                            children: [
                              _FilterPill(
                                label: '全部 (${_snapshot.totalCount})',
                                selected: _filter == _StorageFilter.all,
                                colors: colors,
                                onTap: () => setState(
                                  () => _filter = _StorageFilter.all,
                                ),
                              ),
                              const SizedBox(width: 6),
                              _FilterPill(
                                label: '已接收 (${_snapshot.receivedCount})',
                                selected: _filter == _StorageFilter.received,
                                colors: colors,
                                onTap: () => setState(
                                  () => _filter = _StorageFilter.received,
                                ),
                              ),
                              const SizedBox(width: 6),
                              _FilterPill(
                                label:
                                    '暂存与残片 (${_snapshot.cacheAndTempCount})',
                                selected:
                                    _filter == _StorageFilter.cacheAndTemp,
                                colors: colors,
                                onTap: () => setState(
                                  () => _filter = _StorageFilter.cacheAndTemp,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      InkWell(
                        borderRadius: BorderRadius.circular(8),
                        onTap: () => setState(
                          () => _sortBySizeDesc = !_sortBySizeDesc,
                        ),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 6,
                            vertical: 4,
                          ),
                          child: Text(
                            _sortBySizeDesc ? '按大小 ↓' : '按时间 ↓',
                            style: TextStyle(
                              fontFamily: OsmiumTheme.fontFamily,
                              fontSize: 12,
                              fontWeight: FontWeight.w600,
                              color: colors.primary,
                            ),
                          ),
                        ),
                      ),
                      if (visible.isNotEmpty) ...[
                        const SizedBox(width: 4),
                        InkWell(
                          key: const ValueKey<String>(
                            'storage_select_all_btn',
                          ),
                          borderRadius: BorderRadius.circular(8),
                          onTap: () => _toggleSelectAll(visible),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 6,
                              vertical: 4,
                            ),
                            child: Text(
                              allVisibleSelected ? '取消全选' : '全选',
                              style: TextStyle(
                                fontFamily: OsmiumTheme.fontFamily,
                                fontSize: 12,
                                fontWeight: FontWeight.w600,
                                color: colors.primary,
                              ),
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
                // Deletion List
                Expanded(
                  child: _loading
                      ? const Center(
                          child: CircularProgressIndicator(strokeWidth: 2.4),
                        )
                      : visible.isEmpty
                      ? Center(
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                Icons.cleaning_services_outlined,
                                size: 42,
                                color: colors.onSurfaceVariantSummary
                                    .withValues(alpha: 0.45),
                              ),
                              const SizedBox(height: 10),
                              Text(
                                '此分类下暂无文件占用',
                                style: TextStyle(
                                  fontFamily: OsmiumTheme.fontFamily,
                                  fontSize: 14,
                                  color: colors.onSurfaceVariantSummary,
                                ),
                              ),
                            ],
                          ),
                        )
                      : ListView.separated(
                          key: const ValueKey<String>('storage_deletion_list'),
                          padding: const EdgeInsets.fromLTRB(16, 2, 16, 18),
                          itemCount: visible.length,
                          separatorBuilder: (_, _) =>
                              const SizedBox(height: 8),
                          itemBuilder: (_, idx) {
                            final item = visible[idx];
                            final selected = _selectedPaths.contains(item.path);
                            return _StorageRowTile(
                              item: item,
                              selected: selected,
                              busy: _busy,
                              colors: colors,
                              isDark: isDark,
                              onToggleSelect: () {
                                OsmiumHaptics.selection();
                                setState(() {
                                  if (selected) {
                                    _selectedPaths.remove(item.path);
                                  } else {
                                    _selectedPaths.add(item.path);
                                  }
                                });
                              },
                              onDeleteTap: () => _onDeleteSingle(item),
                            );
                          },
                        ),
                ),
                // Sticky Bottom Batch Delete Bar
                if (selectedEntries.isNotEmpty)
                  Container(
                    padding: const EdgeInsets.fromLTRB(16, 10, 16, 12),
                    decoration: BoxDecoration(
                      color: colors.surfaceContainer,
                      border: Border(
                        top: BorderSide(
                          color: colors.outline.withValues(alpha: 0.45),
                          width: 0.6,
                        ),
                      ),
                    ),
                    child: Row(
                      children: [
                        Expanded(
                          child: Text(
                            '已选 ${selectedEntries.length} 项 · ${StorageManagerService.formatBytes(selectedBytes)}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontFamily: OsmiumTheme.fontFamily,
                              fontSize: 13.5,
                              fontWeight: FontWeight.w600,
                              color: colors.onSurface,
                            ),
                          ),
                        ),
                        MiuixTextButton(
                          '取消',
                          onPressed: _busy
                              ? null
                              : () => setState(() => _selectedPaths.clear()),
                        ),
                        const SizedBox(width: 8),
                        MiuixTextButton(
                          '删除已选',
                          key: const ValueKey<String>(
                            'storage_delete_selected_btn',
                          ),
                          onPressed: _busy ? null : _onDeleteSelected,
                          colors: MiuixButtonColors(
                            color: OsmiumColors.dangerBg(isDark),
                            disabledColor: colors.disabledSecondaryVariant,
                            contentColor: OsmiumColors.dangerFg(isDark),
                            disabledContentColor:
                                colors.disabledOnSecondaryVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _LegendChip extends StatelessWidget {
  const _LegendChip({
    required this.color,
    required this.label,
    required this.textColor,
  });

  final Color color;
  final String label;
  final Color textColor;

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          width: 9,
          height: 9,
          decoration: BoxDecoration(color: color, shape: BoxShape.circle),
        ),
        const SizedBox(width: 6),
        Text(
          label,
          style: TextStyle(
            fontFamily: OsmiumTheme.fontFamily,
            fontSize: 12,
            color: textColor,
          ),
        ),
      ],
    );
  }
}

class _FilterPill extends StatelessWidget {
  const _FilterPill({
    required this.label,
    required this.selected,
    required this.colors,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final MiuixColors colors;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 6),
        decoration: BoxDecoration(
          color: selected
              ? colors.primary.withValues(alpha: 0.16)
              : colors.surfaceContainer,
          borderRadius: BorderRadius.circular(18),
          border: Border.all(
            color: selected
                ? colors.primary
                : colors.outline.withValues(alpha: 0.35),
            width: selected ? 1.2 : 0.7,
          ),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontFamily: OsmiumTheme.fontFamily,
            fontSize: 12.5,
            fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
            color: selected ? colors.primary : colors.onSurface,
          ),
        ),
      ),
    );
  }
}

class _StorageRowTile extends StatelessWidget {
  const _StorageRowTile({
    required this.item,
    required this.selected,
    required this.busy,
    required this.colors,
    required this.isDark,
    required this.onToggleSelect,
    required this.onDeleteTap,
  });

  final StorageEntry item;
  final bool selected;
  final bool busy;
  final MiuixColors colors;
  final bool isDark;
  final VoidCallback onToggleSelect;
  final VoidCallback onDeleteTap;

  @override
  Widget build(BuildContext context) {
    final (badgeColor, iconData) = switch (item.category) {
      StorageEntryCategory.received => (
        colors.primary,
        item.isDirectory
            ? Icons.folder_rounded
            : Icons.insert_drive_file_rounded,
      ),
      StorageEntryCategory.staging => (
        const Color(0xFFF59E0B),
        Icons.ios_share_rounded,
      ),
      StorageEntryCategory.incompletePart => (
        const Color(0xFFEF4444),
        Icons.broken_image_outlined,
      ),
      StorageEntryCategory.tempCache => (
        const Color(0xFF8B5CF6),
        Icons.cached_rounded,
      ),
    };

    final dateText = FileBrowserSorter.formatShortDate(item.modifiedUtcMs);
    final sizeText = StorageManagerService.formatBytes(item.sizeBytes);
    final subLine = item.isDirectory && item.childCount > 0
        ? '${item.locationLabel} · ${item.childCount} 个文件 · $dateText'
        : '${item.locationLabel} · $dateText';

    return Material(
      color: selected
          ? colors.primary.withValues(alpha: isDark ? 0.18 : 0.10)
          : colors.surfaceContainer,
      borderRadius: BorderRadius.circular(14),
      child: InkWell(
        borderRadius: BorderRadius.circular(14),
        onTap: onToggleSelect,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(10, 10, 8, 10),
          child: Row(
            children: [
              Icon(
                selected
                    ? Icons.check_box_rounded
                    : Icons.check_box_outline_blank_rounded,
                size: 22,
                color: selected
                    ? colors.primary
                    : colors.onSurfaceVariantSummary.withValues(alpha: 0.6),
              ),
              const SizedBox(width: 10),
              Container(
                width: 38,
                height: 38,
                decoration: BoxDecoration(
                  color: badgeColor.withValues(alpha: 0.14),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Icon(iconData, size: 20, color: badgeColor),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      item.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontFamily: OsmiumTheme.fontFamily,
                        fontSize: 14,
                        fontWeight: FontWeight.w600,
                        color: colors.onSurface,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      subLine,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontFamily: OsmiumTheme.fontFamily,
                        fontSize: 11.5,
                        color: colors.onSurfaceVariantSummary,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              Column(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  Text(
                    sizeText,
                    style: OsmiumTheme.monoStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w700,
                      color: item.sizeBytes >= 100 * 1024 * 1024
                          ? OsmiumColors.dangerFg(isDark)
                          : colors.onSurface,
                    ),
                  ),
                ],
              ),
              const SizedBox(width: 4),
              IconButton(
                tooltip: '删除',
                onPressed: busy ? null : onDeleteTap,
                icon: Icon(
                  Icons.delete_outline_rounded,
                  size: 20,
                  color: OsmiumColors.dangerFg(isDark),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
