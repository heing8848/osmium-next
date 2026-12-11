import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_miuix/miuix.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/layout/device_form_factor.dart';
import '../../core/models/account_models.dart';
import '../../core/models/device_identity.dart';
import '../../core/theme/osmium_motion.dart';
import '../../core/theme/osmium_theme.dart';
import '../../services/session/remote_session_controller.dart';
import '../../services/signaling/signaling_client.dart';
import '../../state/app_controller.dart';
import '../auth/login_page.dart';
import '../shared/home_widgets.dart';
import '../shared/session_launcher.dart';
import '../widgets/osmium_dock_scope.dart';

class QuickLaunchTab extends ConsumerStatefulWidget {
  const QuickLaunchTab({
    super.key,
    required this.onConnect,
    required this.bottomInset,
  });

  final SessionLauncher onConnect;
  final double bottomInset;

  @override
  ConsumerState<QuickLaunchTab> createState() => _QuickLaunchTabState();
}

class _QuickLaunchTabState extends ConsumerState<QuickLaunchTab> {
  final Map<String, GlobalKey> _tileKeys = {};
  final TextEditingController _searchCtrl = TextEditingController();
  bool _scrolled = false;
  String _selectedDeviceId = ''; // empty = All devices (unified view)
  String _searchQuery = '';

  bool _launchDialogVisible = false;
  String _launchTitle = '';
  String _launchStage = '';
  bool _launchError = false;
  ValueNotifier<bool>? _cancelToken;
  ValueNotifier<bool>? _dockHidden;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _dockHidden = OsmiumDockScope.maybeOf(context);
  }

  @override
  void dispose() {
    _searchCtrl.dispose();
    _cancelToken?.value = true;
    _cancelToken?.dispose();
    _dockHidden?.value = false;
    super.dispose();
  }

  Future<void> _openAddQuickAppSheet(AppController app) async {
    final eligibleHosts = app.accountDevices
        .where((d) => d.isOnline && d.allowQuickLaunch)
        .toList(growable: false);
    if (eligibleHosts.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('暂无已在线且开启「快速启动」的电脑设备，请先在电脑端启用快速启动'),
        ),
      );
      return;
    }
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (ctx) => _AddRemoteQuickAppSheet(
        app: app,
        hosts: eligibleHosts,
        initialDeviceId: _selectedDeviceId.isNotEmpty
            ? _selectedDeviceId
            : eligibleHosts.first.deviceId,
      ),
    );
  }

  Future<void> _confirmDeleteApp(AppController app, QuickLaunchAppDto item) async {
    OsmiumHaptics.selection();
    final confirm = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('删除「${item.name}」？'),
        content: Text('将从多设备快速启动面板移除 ${item.deviceName} 上的此快捷方式（不会影响电脑上的原程序）。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (confirm != true || !mounted) return;
    final res = await app.deleteQuickLaunchApp(item.id);
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(res.ok ? '已移除「${item.name}」' : res.message)),
    );
  }

  GlobalKey _tileKey(String id) => _tileKeys.putIfAbsent(id, GlobalKey.new);

  void _syncDock() {
    _dockHidden?.value = _launchDialogVisible;
  }

  Future<void> _openLogin() async {
    await Navigator.of(context).push<bool>(
      MaterialPageRoute(builder: (_) => const LoginPage()),
    );
  }

  void _dismissLaunchDialog() {
    if (!_launchDialogVisible) return;
    if (!_launchError) {
      _cancelToken?.value = true;
    }
    setState(() => _launchDialogVisible = false);
    _syncDock();
  }

  Future<void> _handleAppTap(QuickLaunchAppDto app) async {
    if (_launchDialogVisible) return;
    OsmiumHaptics.selection();

    _cancelToken?.dispose();
    final cancel = ValueNotifier<bool>(false);
    _cancelToken = cancel;

    setState(() {
      _launchTitle = '正在启动${app.name}';
      _launchStage = '正在校验目标设备在线状态、权限与程序目录…';
      _launchError = false;
      _launchDialogVisible = true;
    });
    _syncDock();

    final result = await ref
        .read(appControllerProvider)
        .launchQuickApp(
          app,
          onStage: (stage) {
            if (mounted && _launchDialogVisible && !_launchError) {
              setState(() => _launchStage = stage);
            }
          },
          cancelled: cancel,
        );

    if (!mounted) return;
    if (result.cancelled) {
      setState(() => _launchDialogVisible = false);
      _syncDock();
      return;
    }

    if (!result.ok) {
      setState(() {
        _launchTitle = '无法启动';
        _launchStage = result.message;
        _launchError = true;
      });
      return;
    }

    setState(() => _launchDialogVisible = false);
    _syncDock();
    OsmiumHaptics.confirm();

    widget.onConnect(
      SessionConnectRequest(
        targetDeviceId: app.deviceId,
        targetDeviceName: result.deviceName,
        sameAccount: true,
        viewOnly: false,
      ),
      sourceKey: _tileKey(app.id),
    );
  }

  @override
  Widget build(BuildContext context) {
    final app = ref.watch(appControllerProvider);
    final theme = MiuixTheme.of(context);
    final colors = theme.colors;
    final isDark = theme.brightness == Brightness.dark;
    final layout = DeviceLayoutResolver.of(
      context,
      override: app.settings.formFactorOverride,
    );
    final ui = layout.ui;
    final isLarge = ui.isLargeUi;
    final topPad = MediaQuery.paddingOf(context).top;
    final headerHeight = topPad + ui.topBarHeight;
    final allApps = app.quickLaunchApps;
    // Build unique device filter pills across all configured devices (Device A, Device B, ...)
    final deviceMap = <String, ({String id, String name, bool online, int count})>{};
    for (final item in allApps) {
      final norm = DeviceIdentity.normalizeDeviceId(item.deviceId);
      final liveDev = app.findAccountDevice(item.deviceId);
      final existing = deviceMap[norm];
      deviceMap[norm] = (
        id: norm,
        name: liveDev?.displayName ?? item.deviceName,
        online: liveDev?.isOnline ?? item.deviceOnline,
        count: (existing?.count ?? 0) + 1,
      );
    }
    final deviceFilters = deviceMap.values.toList(growable: false);
    if (_selectedDeviceId.isNotEmpty &&
        !deviceFilters.any((d) => d.id == _selectedDeviceId)) {
      _selectedDeviceId = '';
    }
    final q = _searchQuery.trim().toLowerCase();
    final apps = allApps.where((item) {
      if (_selectedDeviceId.isNotEmpty &&
          DeviceIdentity.normalizeDeviceId(item.deviceId) !=
              _selectedDeviceId) {
        return false;
      }
      if (q.isNotEmpty) {
        final devName =
            (app.findAccountDevice(item.deviceId)?.displayName ??
                    item.deviceName)
                .toLowerCase();
        if (!item.name.toLowerCase().contains(q) && !devName.contains(q)) {
          return false;
        }
      }
      return true;
    }).toList(growable: false);

    return MiuixScaffold(
      content: (_) {
        return Stack(
          children: [
            NotificationListener<ScrollNotification>(
              onNotification: (n) {
                if (n.metrics.axis == Axis.vertical) {
                  final next = n.metrics.pixels > 4;
                  if (next != _scrolled) {
                    setState(() => _scrolled = next);
                  }
                }
                return false;
              },
              child: MiuixPullToRefresh(
                isRefreshing: app.refreshingQuickLaunch,
                onRefresh: () async {
                  if (app.isLoggedIn) {
                    await Future.wait([
                      app.refreshAccountDevices(),
                      app.refreshQuickLaunchApps(),
                    ]);
                  }
                },
                color: colors.primary,
                contentPadding: EdgeInsets.only(top: headerHeight + 14),
                refreshTexts: const ['下拉刷新', '松开刷新', '刷新中…', '已刷新'],
                child: Center(
                  child: ConstrainedBox(
                    constraints: BoxConstraints(maxWidth: layout.contentMaxWidth),
                    child: (layout.useTwoPaneDetail &&
                            app.isLoggedIn &&
                            allApps.isNotEmpty)
                        ? Row(
                            key: const ValueKey<String>(
                              'quickLaunchTabletTwoPane',
                            ),
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              Container(
                                width: ui.isSpaciousTablet ? 268 : 236,
                                padding: EdgeInsets.fromLTRB(
                                  ui.pageHorizontalPadding,
                                  headerHeight + 14,
                                  12,
                                  widget.bottomInset + 24,
                                ),
                                child: Column(
                                  crossAxisAlignment:
                                      CrossAxisAlignment.stretch,
                                  children: [
                                    TextField(
                                      controller: _searchCtrl,
                                      onChanged: (v) =>
                                          setState(() => _searchQuery = v),
                                      style: TextStyle(
                                        fontFamily: OsmiumTheme.fontFamily,
                                        fontSize: 14.5,
                                        color: colors.onSurface,
                                      ),
                                      decoration: InputDecoration(
                                        prefixIcon: Icon(
                                          Icons.search_rounded,
                                          size: 20,
                                          color: colors.onSurface.withValues(
                                            alpha: 0.5,
                                          ),
                                        ),
                                        suffixIcon: _searchQuery.isNotEmpty
                                            ? IconButton(
                                                onPressed: () {
                                                  _searchCtrl.clear();
                                                  setState(
                                                    () => _searchQuery = '',
                                                  );
                                                },
                                                icon: const Icon(
                                                  Icons.close_rounded,
                                                  size: 18,
                                                ),
                                              )
                                            : null,
                                        hintText: '搜索快捷程序…',
                                        isDense: true,
                                        filled: true,
                                        fillColor: isDark
                                            ? Colors.white.withValues(
                                                alpha: 0.06,
                                              )
                                            : colors.surfaceContainer,
                                        border: OutlineInputBorder(
                                          borderRadius: BorderRadius.circular(
                                            13,
                                          ),
                                          borderSide: BorderSide.none,
                                        ),
                                      ),
                                    ),
                                    const SizedBox(height: 14),
                                    Text(
                                      '按设备筛选',
                                      style: TextStyle(
                                        fontFamily: OsmiumTheme.fontFamily,
                                        fontSize: 13,
                                        fontWeight: FontWeight.w600,
                                        color: colors.onSurfaceVariantSummary,
                                      ),
                                    ),
                                    const SizedBox(height: 8),
                                    Expanded(
                                      child: ListView(
                                        physics: const BouncingScrollPhysics(),
                                        children: [
                                          _TabletDeviceFilterTile(
                                            label: '全部设备',
                                            count: allApps.length,
                                            online: null,
                                            selected: _selectedDeviceId.isEmpty,
                                            onTap: () => setState(
                                              () => _selectedDeviceId = '',
                                            ),
                                          ),
                                          for (final df in deviceFilters)
                                            _TabletDeviceFilterTile(
                                              label: df.name,
                                              count: df.count,
                                              online: df.online,
                                              selected:
                                                  _selectedDeviceId == df.id,
                                              onTap: () => setState(
                                                () => _selectedDeviceId = df.id,
                                              ),
                                            ),
                                        ],
                                      ),
                                    ),
                                    const SizedBox(height: 12),
                                    SizedBox(
                                      height: ui.primaryButtonHeight,
                                      child: MiuixTextButton(
                                        '+ 添加快捷程序',
                                        onPressed: () => unawaited(
                                          _openAddQuickAppSheet(app),
                                        ),
                                        colors: MiuixButtonDefaults
                                            .buttonColorsPrimary(context),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                              Expanded(
                                child: CustomScrollView(
                                  physics: const AlwaysScrollableScrollPhysics(
                                    parent: BouncingScrollPhysics(),
                                  ),
                                  slivers: [
                                    SliverPadding(
                                      padding: EdgeInsets.fromLTRB(
                                        12,
                                        headerHeight + 14,
                                        ui.pageHorizontalPadding,
                                        widget.bottomInset + 24,
                                      ),
                                      sliver: apps.isEmpty
                                          ? SliverToBoxAdapter(
                                              child: _EmptyPromptCard(
                                                icon: Icons
                                                    .filter_list_off_rounded,
                                                title: '当前筛选下无匹配程序',
                                                subtitle:
                                                    '可切换「全部设备」或清空关键词查看所有已配置的快捷启动项。',
                                                actionLabel: '显示全部',
                                                onAction: () {
                                                  _searchCtrl.clear();
                                                  setState(() {
                                                    _selectedDeviceId = '';
                                                    _searchQuery = '';
                                                  });
                                                },
                                              ),
                                            )
                                          : SliverLayoutBuilder(
                                              builder: (context, constraints) {
                                                final w =
                                                    constraints.crossAxisExtent;
                                                final cols = (w / 128)
                                                    .floor()
                                                    .clamp(3, 7);
                                                return SliverGrid(
                                                  gridDelegate:
                                                      SliverGridDelegateWithFixedCrossAxisCount(
                                                        crossAxisCount: cols,
                                                        mainAxisSpacing: 22,
                                                        crossAxisSpacing: 16,
                                                        childAspectRatio: 0.84,
                                                      ),
                                                  delegate:
                                                      SliverChildBuilderDelegate(
                                                        (context, index) {
                                                          final item =
                                                              apps[index];
                                                          final liveDev = app
                                                              .findAccountDevice(
                                                                item.deviceId,
                                                              );
                                                          final isCached =
                                                              liveDev != null ||
                                                              (app.refreshingDevices &&
                                                                  item.deviceCached);
                                                          final online =
                                                              liveDev
                                                                  ?.isOnline ??
                                                              (isCached &&
                                                                  item.deviceOnline);
                                                          final enabled =
                                                              liveDev
                                                                  ?.allowQuickLaunch ??
                                                              (isCached &&
                                                                  item.allowQuickLaunch);
                                                          final allowRemote =
                                                              liveDev
                                                                  ?.allowRemote ??
                                                              (isCached &&
                                                                  item.allowRemote);
                                                          final busy =
                                                              liveDev
                                                                  ?.isBeingControlled ??
                                                              false;
                                                          final deviceName =
                                                              liveDev
                                                                  ?.displayName ??
                                                              item.deviceName;
                                                          return _LauncherIconTile(
                                                            key: _tileKey(
                                                              item.id,
                                                            ),
                                                            app: item,
                                                            ui: ui,
                                                            deviceName:
                                                                deviceName,
                                                            isCached: isCached,
                                                            isOnline: online,
                                                            isEnabled: enabled,
                                                            allowRemote:
                                                                allowRemote,
                                                            isBusy: busy,
                                                            isDark: isDark,
                                                            onTap: () =>
                                                                _handleAppTap(
                                                                  item,
                                                                ),
                                                            onLongPress: () =>
                                                                _confirmDeleteApp(
                                                                  app,
                                                                  item,
                                                                ),
                                                          );
                                                        },
                                                        childCount: apps.length,
                                                      ),
                                                );
                                              },
                                            ),
                                    ),
                                  ],
                                ),
                              ),
                            ],
                          )
                        : CustomScrollView(
                            physics: const AlwaysScrollableScrollPhysics(
                              parent: BouncingScrollPhysics(),
                            ),
                            slivers: [
                              if (app.isLoggedIn && allApps.isNotEmpty)
                                SliverPadding(
                                  padding: EdgeInsets.fromLTRB(
                                    ui.pageHorizontalPadding,
                                    headerHeight + 8,
                                    ui.pageHorizontalPadding,
                                    10,
                                  ),
                                  sliver: SliverToBoxAdapter(
                                    child: Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: [
                                        SingleChildScrollView(
                                          scrollDirection: Axis.horizontal,
                                          child: Row(
                                            children: [
                                              _DeviceFilterChip(
                                                label:
                                                    '全部设备 (${allApps.length})',
                                                online: null,
                                                selected:
                                                    _selectedDeviceId.isEmpty,
                                                large: isLarge,
                                                onTap: () => setState(
                                                  () => _selectedDeviceId = '',
                                                ),
                                              ),
                                              const SizedBox(width: 8),
                                              for (final df
                                                  in deviceFilters) ...[
                                                _DeviceFilterChip(
                                                  label:
                                                      '${df.name} (${df.count})',
                                                  online: df.online,
                                                  selected:
                                                      _selectedDeviceId ==
                                                      df.id,
                                                  large: isLarge,
                                                  onTap: () => setState(
                                                    () => _selectedDeviceId =
                                                        df.id,
                                                  ),
                                                ),
                                                const SizedBox(width: 8),
                                              ],
                                            ],
                                          ),
                                        ),
                                        if (allApps.length > 6) ...[
                                          const SizedBox(height: 10),
                                          TextField(
                                            controller: _searchCtrl,
                                            onChanged: (v) => setState(
                                              () => _searchQuery = v,
                                            ),
                                            style: TextStyle(
                                              fontFamily:
                                                  OsmiumTheme.fontFamily,
                                              fontSize: isLarge ? 14.5 : 13.5,
                                              color: colors.onSurface,
                                            ),
                                            decoration: InputDecoration(
                                              prefixIcon: Icon(
                                                Icons.search_rounded,
                                                size: isLarge ? 20 : 18,
                                                color: colors.onSurface
                                                    .withValues(alpha: 0.5),
                                              ),
                                              suffixIcon:
                                                  _searchQuery.isNotEmpty
                                                  ? IconButton(
                                                      onPressed: () {
                                                        _searchCtrl.clear();
                                                        setState(
                                                          () =>
                                                              _searchQuery = '',
                                                        );
                                                      },
                                                      icon: const Icon(
                                                        Icons.close_rounded,
                                                        size: 16,
                                                      ),
                                                    )
                                                  : null,
                                              hintText: '搜索任意设备上的快捷程序…',
                                              isDense: true,
                                              filled: true,
                                              fillColor: isDark
                                                  ? Colors.white.withValues(
                                                      alpha: 0.06,
                                                    )
                                                  : colors.surfaceContainer,
                                              border: OutlineInputBorder(
                                                borderRadius:
                                                    BorderRadius.circular(12),
                                                borderSide: BorderSide.none,
                                              ),
                                            ),
                                          ),
                                        ],
                                      ],
                                    ),
                                  ),
                                ),
                              SliverPadding(
                                padding: EdgeInsets.fromLTRB(
                                  ui.pageHorizontalPadding,
                                  (app.isLoggedIn && allApps.isNotEmpty)
                                      ? 4
                                      : headerHeight + 10,
                                  ui.pageHorizontalPadding,
                                  widget.bottomInset + 24,
                                ),
                                sliver: !app.isLoggedIn
                                    ? SliverToBoxAdapter(
                                        child: _EmptyPromptCard(
                                          icon: Icons.apps_rounded,
                                          title: '登录账号以聚合多设备快速启动',
                                          subtitle:
                                              '登录同一账户后，可把多台电脑上的常用游戏与应用集合在同一面板，一键直达目标设备。',
                                          actionLabel: '前往登录',
                                          onAction: _openLogin,
                                        ),
                                      )
                                    : allApps.isEmpty &&
                                          app.refreshingQuickLaunch
                                    ? SliverToBoxAdapter(
                                        child: Padding(
                                          padding: const EdgeInsets.only(
                                            top: 72,
                                          ),
                                          child: Center(
                                            child: SizedBox(
                                              width: 28,
                                              height: 28,
                                              child: CircularProgressIndicator(
                                                strokeWidth: 2.5,
                                                color: colors.primary,
                                              ),
                                            ),
                                          ),
                                        ),
                                      )
                                    : allApps.isEmpty
                                    ? SliverToBoxAdapter(
                                        child: _EmptyPromptCard(
                                          icon: Icons.rocket_launch_rounded,
                                          title: '暂无快速启动程序',
                                          subtitle:
                                              '点击右上角「+」即可直接选择任意在线电脑并浏览添加程序，所有设备的应用都会汇总于此。',
                                          actionLabel: '添加程序',
                                          onAction: () => unawaited(
                                            _openAddQuickAppSheet(app),
                                          ),
                                        ),
                                      )
                                    : apps.isEmpty
                                    ? SliverToBoxAdapter(
                                        child: _EmptyPromptCard(
                                          icon: Icons.filter_list_off_rounded,
                                          title: '当前筛选下无匹配程序',
                                          subtitle:
                                              '可切换「全部设备」或清空关键词查看所有已配置的快捷启动项。',
                                          actionLabel: '显示全部',
                                          onAction: () {
                                            _searchCtrl.clear();
                                            setState(() {
                                              _selectedDeviceId = '';
                                              _searchQuery = '';
                                            });
                                          },
                                        ),
                                      )
                                    : SliverLayoutBuilder(
                                        builder: (context, constraints) {
                                          final w = constraints.crossAxisExtent;
                                          final cols = isLarge
                                              ? (w / 120).floor().clamp(4, 8)
                                              : layout.quickLaunchColumns(w);
                                          return SliverGrid(
                                            gridDelegate:
                                                SliverGridDelegateWithFixedCrossAxisCount(
                                                  crossAxisCount: cols,
                                                  mainAxisSpacing: isLarge
                                                      ? 22
                                                      : 18,
                                                  crossAxisSpacing: isLarge
                                                      ? 14
                                                      : 10,
                                                  childAspectRatio: isLarge
                                                      ? 0.82
                                                      : 0.72,
                                                ),
                                            delegate:
                                                SliverChildBuilderDelegate((
                                                  context,
                                                  index,
                                                ) {
                                                  final item = apps[index];
                                                  final liveDev = app
                                                      .findAccountDevice(
                                                        item.deviceId,
                                                      );
                                                  final isCached =
                                                      liveDev != null ||
                                                      (app.refreshingDevices &&
                                                          item.deviceCached);
                                                  final online =
                                                      liveDev?.isOnline ??
                                                      (isCached &&
                                                          item.deviceOnline);
                                                  final enabled =
                                                      liveDev
                                                          ?.allowQuickLaunch ??
                                                      (isCached &&
                                                          item.allowQuickLaunch);
                                                  final allowRemote =
                                                      liveDev?.allowRemote ??
                                                      (isCached &&
                                                          item.allowRemote);
                                                  final busy =
                                                      liveDev
                                                          ?.isBeingControlled ??
                                                      false;
                                                  final deviceName =
                                                      liveDev?.displayName ??
                                                      item.deviceName;
                                                  return _LauncherIconTile(
                                                    key: _tileKey(item.id),
                                                    app: item,
                                                    ui: ui,
                                                    deviceName: deviceName,
                                                    isCached: isCached,
                                                    isOnline: online,
                                                    isEnabled: enabled,
                                                    allowRemote: allowRemote,
                                                    isBusy: busy,
                                                    isDark: isDark,
                                                    onTap: () =>
                                                        _handleAppTap(item),
                                                    onLongPress: () =>
                                                        _confirmDeleteApp(
                                                          app,
                                                          item,
                                                        ),
                                                  );
                                                }, childCount: apps.length),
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
            Positioned(
              top: 0,
              left: 0,
              right: 0,
              child: OsmiumTopHeader(
                title: '快速启动',
                scrolled: _scrolled,
                layout: layout,
                actions: [
                  if (app.isLoggedIn) ...[
                    IconButton(
                      onPressed: () => unawaited(_openAddQuickAppSheet(app)),
                      icon: Icon(
                        Icons.add_rounded,
                        color: colors.onSurface,
                        size: ui.topBarIconSize + 4,
                      ),
                    ),
                    IconButton(
                      onPressed: app.refreshingQuickLaunch
                          ? null
                          : () {
                              OsmiumHaptics.selection();
                              unawaited(app.refreshAccountDevices());
                              unawaited(app.refreshQuickLaunchApps());
                            },
                      icon: Icon(
                        Icons.refresh_rounded,
                        color: colors.onSurface,
                        size: ui.topBarIconSize + 2,
                      ),
                    ),
                  ],
                ],
              ),
            ),
            MiuixOverlayDialog(
              show: _launchDialogVisible,
              title: _launchTitle,
              onDismissRequest: _dismissLaunchDialog,
              content: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.center,
                    children: [
                      if (!_launchError) ...[
                        SizedBox(
                          width: 20,
                          height: 20,
                          child: CircularProgressIndicator(
                            strokeWidth: 2.3,
                            color: colors.primary,
                          ),
                        ),
                        const SizedBox(width: 12),
                      ],
                      Expanded(
                        child: Text(
                          _launchStage,
                          style: TextStyle(
                            fontFamily: OsmiumTheme.fontFamily,
                            fontSize: 14,
                            height: 1.45,
                            color: colors.onSurface.withValues(alpha: 0.84),
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 18),
                  MiuixTextButton(
                    _launchError ? '知道了' : '取消',
                    onPressed: _dismissLaunchDialog,
                    colors: _launchError
                        ? MiuixButtonDefaults.buttonColorsPrimary(context)
                        : null,
                  ),
                ],
              ),
            ),
          ],
        );
      },
    );
  }
}

class _TabletDeviceFilterTile extends StatelessWidget {
  const _TabletDeviceFilterTile({
    required this.label,
    required this.count,
    required this.online,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final int count;
  final bool? online;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colors = MiuixTheme.of(context).colors;
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () {
        OsmiumHaptics.selection();
        onTap();
      },
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 140),
        margin: const EdgeInsets.only(bottom: 6),
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
        decoration: BoxDecoration(
          color: selected
              ? colors.primary.withValues(alpha: 0.16)
              : colors.surfaceContainer.withValues(alpha: 0.6),
          borderRadius: BorderRadius.circular(13),
          border: Border.all(
            color: selected
                ? colors.primary.withValues(alpha: 0.5)
                : Colors.transparent,
          ),
        ),
        child: Row(
          children: [
            if (online != null) ...[
              Container(
                width: 8,
                height: 8,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: online!
                      ? const Color(0xFF22C55E)
                      : const Color(0xFF8E8E93),
                ),
              ),
              const SizedBox(width: 9),
            ] else ...[
              Icon(
                Icons.apps_rounded,
                size: 18,
                color: selected ? colors.primary : colors.onSurfaceVariantSummary,
              ),
              const SizedBox(width: 9),
            ],
            Expanded(
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontFamily: OsmiumTheme.fontFamily,
                  fontSize: 14.5,
                  fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                  color: selected ? colors.primary : colors.onSurface,
                ),
              ),
            ),
            Text(
              '$count',
              style: TextStyle(
                fontFamily: OsmiumTheme.fontFamily,
                fontSize: 13,
                fontWeight: FontWeight.w600,
                color: selected
                    ? colors.primary
                    : colors.onSurfaceVariantSummary,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _LauncherIconTile extends StatelessWidget {
  const _LauncherIconTile({
    super.key,
    required this.app,
    required this.ui,
    required this.deviceName,
    required this.isCached,
    required this.isOnline,
    required this.isEnabled,
    required this.allowRemote,
    required this.isBusy,
    required this.isDark,
    required this.onTap,
    this.onLongPress,
  });

  final QuickLaunchAppDto app;
  final DeviceUiMetrics ui;
  final String deviceName;
  final bool isCached;
  final bool isOnline;
  final bool isEnabled;
  final bool allowRemote;
  final bool isBusy;
  final bool isDark;
  final VoidCallback onTap;
  final VoidCallback? onLongPress;

  @override
  Widget build(BuildContext context) {
    final colors = MiuixTheme.of(context).colors;
    final iconBytes = decodeAvatarDataUri(app.iconData);
    final isCacheLost = !isOnline && !isCached;
    final ready = isOnline && isEnabled && allowRemote && !isBusy;
    final tileSize = ui.quickLaunchTileSize;
    final imgSize = ui.quickLaunchIconSize;
    final isLarge = ui.isLargeUi;

    final Color dotColor;
    if (!isOnline || !isEnabled) {
      dotColor = const Color(0xFF8E8E93);
    } else if (isBusy) {
      dotColor = const Color(0xFFF59E0B);
    } else {
      dotColor = const Color(0xFF22C55E);
    }

    Widget iconVisual = iconBytes != null
        ? ClipRRect(
            borderRadius: BorderRadius.circular(isLarge ? 14 : 10),
            child: Image.memory(
              iconBytes,
              width: imgSize,
              height: imgSize,
              fit: BoxFit.contain,
              gaplessPlayback: true,
              errorBuilder: (context, error, stackTrace) => Icon(
                Icons.apps_rounded,
                size: isLarge ? 36 : 28,
                color: isCacheLost
                    ? colors.onSurface.withValues(alpha: 0.72)
                    : colors.primary,
              ),
            ),
          )
        : Icon(
            Icons.apps_rounded,
            size: isLarge ? 36 : 28,
            color: isCacheLost
                ? colors.onSurface.withValues(alpha: 0.72)
                : colors.primary,
          );

    if (isCacheLost) {
      iconVisual = ColorFiltered(
        colorFilter: OsmiumColors.grayscaleFilter,
        child: iconVisual,
      );
    }

    return GestureDetector(
      onLongPress: onLongPress,
      child: MiuixPressable(
        onPressed: onTap,
        borderRadius: BorderRadius.circular(isLarge ? 22 : 18),
        feedbackType: MiuixPressFeedbackType.sink,
        sinkAmount: 0.93,
      child: Opacity(
        opacity: isCacheLost ? 1.0 : (ready ? 1.0 : 0.66),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            SizedBox(
              width: tileSize,
              height: tileSize,
              child: Stack(
                clipBehavior: Clip.none,
                children: [
                  Container(
                    width: tileSize,
                    height: tileSize,
                    decoration: BoxDecoration(
                      color: isDark
                          ? const Color(0xFF2B2B2E)
                          : const Color(0xFFFFFFFF),
                      borderRadius: BorderRadius.circular(isLarge ? 20 : 16),
                      border: Border.all(
                        color: OsmiumColors.cardBorder(isDark),
                        width: 0.9,
                      ),
                      boxShadow: [
                        BoxShadow(
                          color: OsmiumColors.cardShadow(isDark),
                          blurRadius: 10,
                          offset: const Offset(0, 3),
                        ),
                      ],
                    ),
                    alignment: Alignment.center,
                    child: iconVisual,
                  ),
                  Positioned(
                    right: -2,
                    bottom: -2,
                    child: Container(
                      width: isLarge ? 16 : 13,
                      height: isLarge ? 16 : 13,
                      decoration: BoxDecoration(
                        color: dotColor,
                        shape: BoxShape.circle,
                        border: Border.all(
                          color: colors.background,
                          width: 2.2,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
            SizedBox(height: isLarge ? 9 : 7),
            Text(
              app.name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              textAlign: TextAlign.center,
              style: TextStyle(
                fontFamily: OsmiumTheme.fontFamily,
                fontSize: isLarge ? 14 : 12,
                fontWeight: FontWeight.w500,
                height: 1.25,
                color: colors.onSurface,
              ),
            ),
            const SizedBox(height: 2),
            Text(
              deviceName,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              textAlign: TextAlign.center,
              style: TextStyle(
                fontFamily: OsmiumTheme.fontFamily,
                fontSize: isLarge ? 11.5 : 10,
                height: 1.2,
                color: colors.onSurface.withValues(alpha: 0.54),
              ),
            ),
          ],
        ),
      ),
    ),
    );
  }
}

class _DeviceFilterChip extends StatelessWidget {
  const _DeviceFilterChip({
    required this.label,
    required this.online,
    required this.selected,
    required this.onTap,
    this.large = false,
  });

  final String label;
  final bool? online;
  final bool selected;
  final VoidCallback onTap;
  final bool large;

  @override
  Widget build(BuildContext context) {
    final colors = MiuixTheme.of(context).colors;
    return GestureDetector(
      onTap: () {
        OsmiumHaptics.selection();
        onTap();
      },
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 140),
        padding: EdgeInsets.symmetric(
          horizontal: large ? 16 : 12,
          vertical: large ? 10 : 7,
        ),
        decoration: BoxDecoration(
          color: selected
              ? colors.primary.withValues(alpha: 0.18)
              : colors.onSurface.withValues(alpha: 0.06),
          borderRadius: BorderRadius.circular(14),
          border: Border.all(
            color: selected
                ? colors.primary.withValues(alpha: 0.55)
                : Colors.transparent,
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (online != null) ...[
              Container(
                width: large ? 8.5 : 7,
                height: large ? 8.5 : 7,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: online!
                      ? const Color(0xFF22C55E)
                      : const Color(0xFF8E8E93),
                ),
              ),
              const SizedBox(width: 6),
            ],
            Text(
              label,
              style: TextStyle(
                fontFamily: OsmiumTheme.fontFamily,
                fontSize: 12.5,
                fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                color: selected
                    ? colors.primary
                    : colors.onSurface.withValues(alpha: 0.78),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _AddRemoteQuickAppSheet extends StatefulWidget {
  const _AddRemoteQuickAppSheet({
    required this.app,
    required this.hosts,
    required this.initialDeviceId,
  });

  final AppController app;
  final List<AccountDeviceDto> hosts;
  final String initialDeviceId;

  @override
  State<_AddRemoteQuickAppSheet> createState() =>
      _AddRemoteQuickAppSheetState();
}

class _AddRemoteQuickAppSheetState extends State<_AddRemoteQuickAppSheet> {
  late String _hostDeviceId;
  bool _customPathMode = false;

  // Auto-scan mode state
  bool _scanning = false;
  List<Map<String, dynamic>> _scannedApps = const [];
  final TextEditingController _scanSearchCtrl = TextEditingController();
  String _scanQuery = '';

  // Custom path browser mode state
  String _currentPath = '';
  String _parentPath = '';
  List<QuickLaunchBrowseEntry> _dirs = const [];
  List<QuickLaunchBrowseEntry> _exes = const [];
  bool _loading = false;
  bool _saving = false;
  String _error = '';

  final TextEditingController _pathCtrl = TextEditingController();
  final TextEditingController _nameCtrl = TextEditingController();
  String _validatedPath = '';
  String _iconData = '';

  @override
  void initState() {
    super.initState();
    final matched = widget.hosts.any(
      (h) =>
          DeviceIdentity.normalizeDeviceId(h.deviceId) ==
          DeviceIdentity.normalizeDeviceId(widget.initialDeviceId),
    );
    _hostDeviceId = matched
        ? DeviceIdentity.normalizeDeviceId(widget.initialDeviceId)
        : DeviceIdentity.normalizeDeviceId(widget.hosts.first.deviceId);
    unawaited(_scanApps());
  }

  @override
  void dispose() {
    _scanSearchCtrl.dispose();
    _pathCtrl.dispose();
    _nameCtrl.dispose();
    super.dispose();
  }

  Future<void> _scanApps({bool forceRefresh = false}) async {
    setState(() {
      _scanning = true;
      _error = '';
    });
    final res = await widget.app.scanRemoteInstalledApps(
      _hostDeviceId,
      forceRefresh: forceRefresh,
    );
    if (!mounted) return;
    setState(() {
      _scanning = false;
      if (res.ok) {
        _scannedApps = res.apps;
      } else {
        _scannedApps = const [];
        _error = res.error;
      }
    });
  }

  void _selectScannedApp(Map<String, dynamic> app) {
    final name = (app['name'] ?? '').toString().trim();
    final exePath = (app['exePath'] ?? '').toString().trim();
    final icon = (app['iconData'] ?? '').toString().trim();
    if (exePath.isEmpty) return;
    OsmiumHaptics.selection();
    setState(() {
      _validatedPath = exePath;
      _pathCtrl.text = exePath;
      _nameCtrl.text = name.isNotEmpty ? name : exePath;
      _iconData = icon;
      _error = '';
    });
  }

  Uint8List? _tryDecodeIcon(String uri) {
    final trimmed = uri.trim();
    if (trimmed.isEmpty) return null;
    try {
      final comma = trimmed.indexOf(',');
      final b64 = comma >= 0 ? trimmed.substring(comma + 1) : trimmed;
      final bytes = base64Decode(b64);
      return bytes.isNotEmpty ? bytes : null;
    } catch (_) {
      return null;
    }
  }

  Future<void> _browse(String path) async {
    setState(() {
      _loading = true;
      _error = '';
    });
    final res = await widget.app.browseQuickLaunchHost(
      targetDeviceId: _hostDeviceId,
      path: path,
    );
    if (!mounted) return;
    setState(() {
      _loading = false;
      if (res.ok) {
        _currentPath = res.currentPath;
        _parentPath = res.parentPath;
        _dirs = res.directories;
        _exes = res.executables;
      } else {
        _error = res.reason.isNotEmpty ? res.reason : '浏览远程目录失败';
      }
    });
  }

  Future<void> _validatePath(String path) async {
    final clean = path.trim();
    if (clean.isEmpty) return;
    setState(() {
      _loading = true;
      _error = '';
    });
    final res = await widget.app.validateQuickLaunchPath(
      targetDeviceId: _hostDeviceId,
      path: clean,
    );
    if (!mounted) return;
    setState(() {
      _loading = false;
      if (res.ok) {
        _validatedPath = res.resolvedExePath.isNotEmpty
            ? res.resolvedExePath
            : clean;
        _pathCtrl.text = _validatedPath;
        if (res.suggestedName.isNotEmpty) {
          _nameCtrl.text = res.suggestedName;
        }
        _iconData = res.iconData;
      } else {
        _error = res.reason.isNotEmpty ? res.reason : '目标路径无效';
      }
    });
  }

  Future<void> _save() async {
    final exePath = (_validatedPath.isNotEmpty ? _validatedPath : _pathCtrl.text)
        .trim();
    final name = _nameCtrl.text.trim();
    if (exePath.isEmpty || name.isEmpty) {
      setState(() => _error = '请选择程序并填写显示名称');
      return;
    }
    setState(() {
      _saving = true;
      _error = '';
    });
    final res = await widget.app.addQuickLaunchApp(
      deviceId: _hostDeviceId,
      name: name,
      exePath: exePath,
      iconData: _iconData,
    );
    if (!mounted) return;
    if (res.ok) {
      Navigator.of(context).pop();
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('已添加「$name」至快速启动')));
    } else {
      setState(() {
        _saving = false;
        _error = res.message;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = MiuixTheme.of(context);
    final colors = theme.colors;
    final bottomInset = MediaQuery.viewInsetsOf(context).bottom;
    return Container(
      margin: const EdgeInsets.only(top: 72),
      padding: EdgeInsets.fromLTRB(16, 14, 16, bottomInset + 16),
      decoration: BoxDecoration(
        color: colors.surface,
        borderRadius: const BorderRadius.vertical(top: Radius.circular(24)),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Text(
                '添加跨设备快速启动程序',
                style: TextStyle(
                  fontFamily: OsmiumTheme.fontFamily,
                  fontSize: 16,
                  fontWeight: FontWeight.w700,
                  color: colors.onSurface,
                ),
              ),
              const Spacer(),
              IconButton(
                onPressed: () => Navigator.of(context).pop(),
                icon: const Icon(Icons.close_rounded, size: 20),
              ),
            ],
          ),
          // Target host selector (Device A / Device B / ...)
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              children: [
                for (final h in widget.hosts) ...[
                  _DeviceFilterChip(
                    label: h.displayName,
                    online: h.isOnline,
                    selected:
                        _hostDeviceId ==
                        DeviceIdentity.normalizeDeviceId(h.deviceId),
                    onTap: () {
                      final id = DeviceIdentity.normalizeDeviceId(h.deviceId);
                      if (id == _hostDeviceId) return;
                      setState(() {
                        _hostDeviceId = id;
                        _validatedPath = '';
                        _iconData = '';
                        _pathCtrl.clear();
                        _nameCtrl.clear();
                        _scannedApps = const [];
                        _dirs = const [];
                        _exes = const [];
                        _currentPath = '';
                      });
                      if (_customPathMode) {
                        unawaited(_browse(''));
                      } else {
                        unawaited(_scanApps());
                      }
                    },
                  ),
                  const SizedBox(width: 8),
                ],
              ],
            ),
          ),
          const SizedBox(height: 10),
          // Mode switch: Auto-Scan Installed Apps vs Custom Path Browser
          Container(
            padding: const EdgeInsets.all(3),
            decoration: BoxDecoration(
              color: colors.onSurface.withValues(alpha: 0.06),
              borderRadius: BorderRadius.circular(12),
            ),
            child: Row(
              children: [
                Expanded(
                  child: GestureDetector(
                    onTap: () {
                      if (!_customPathMode) return;
                      OsmiumHaptics.selection();
                      setState(() {
                        _customPathMode = false;
                        _error = '';
                      });
                      if (_scannedApps.isEmpty) {
                        unawaited(_scanApps());
                      }
                    },
                    child: AnimatedContainer(
                      duration: const Duration(milliseconds: 160),
                      padding: const EdgeInsets.symmetric(vertical: 8),
                      decoration: BoxDecoration(
                        color: !_customPathMode
                            ? colors.primary
                            : Colors.transparent,
                        borderRadius: BorderRadius.circular(9),
                      ),
                      child: Row(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Icon(
                            Icons.radar_rounded,
                            size: 15,
                            color: !_customPathMode
                                ? Colors.white
                                : colors.onSurface.withValues(alpha: 0.72),
                          ),
                          const SizedBox(width: 5),
                          Text(
                            '自动扫描程序',
                            style: TextStyle(
                              fontFamily: OsmiumTheme.fontFamily,
                              fontSize: 12.5,
                              fontWeight: FontWeight.w600,
                              color: !_customPathMode
                                  ? Colors.white
                                  : colors.onSurface.withValues(alpha: 0.72),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
                Expanded(
                  child: GestureDetector(
                    onTap: () {
                      if (_customPathMode) return;
                      OsmiumHaptics.selection();
                      setState(() {
                        _customPathMode = true;
                        _error = '';
                      });
                      if (_dirs.isEmpty && _exes.isEmpty) {
                        unawaited(_browse(''));
                      }
                    },
                    child: AnimatedContainer(
                      duration: const Duration(milliseconds: 160),
                      padding: const EdgeInsets.symmetric(vertical: 8),
                      decoration: BoxDecoration(
                        color: _customPathMode
                            ? colors.primary
                            : Colors.transparent,
                        borderRadius: BorderRadius.circular(9),
                      ),
                      child: Row(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Icon(
                            Icons.folder_open_rounded,
                            size: 15,
                            color: _customPathMode
                                ? Colors.white
                                : colors.onSurface.withValues(alpha: 0.72),
                          ),
                          const SizedBox(width: 5),
                          Text(
                            '自定义路径',
                            style: TextStyle(
                              fontFamily: OsmiumTheme.fontFamily,
                              fontSize: 12.5,
                              fontWeight: FontWeight.w600,
                              color: _customPathMode
                                  ? Colors.white
                                  : colors.onSurface.withValues(alpha: 0.72),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 10),
          if (!_customPathMode) ...[
            Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _scanSearchCtrl,
                    onChanged: (v) => setState(() => _scanQuery = v.trim()),
                    decoration: const InputDecoration(
                      hintText: '搜索电脑已安装程序…',
                      prefixIcon: Icon(Icons.search_rounded, size: 18),
                      isDense: true,
                    ),
                  ),
                ),
                const SizedBox(width: 6),
                IconButton(
                  tooltip: '重新扫描',
                  onPressed: _scanning
                      ? null
                      : () => unawaited(_scanApps(forceRefresh: true)),
                  icon: const Icon(Icons.refresh_rounded, size: 20),
                ),
              ],
            ),
            const SizedBox(height: 6),
            SizedBox(
              height: 210,
              child: _scanning
                  ? const Center(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          CircularProgressIndicator(strokeWidth: 2),
                          SizedBox(height: 8),
                          Text('正在扫描目标电脑已安装程序…', style: TextStyle(fontSize: 12)),
                        ],
                      ),
                    )
                  : () {
                      final q = _scanQuery.toLowerCase();
                      final filtered = q.isEmpty
                          ? _scannedApps
                          : _scannedApps
                              .where((a) {
                                final n = (a['name'] ?? '').toString().toLowerCase();
                                final p = (a['exePath'] ?? '').toString().toLowerCase();
                                return n.contains(q) || p.contains(q);
                              })
                              .toList(growable: false);
                      if (filtered.isEmpty) {
                        return Center(
                          child: Text(
                            _scannedApps.isEmpty
                                ? '未能扫描到程序，可切换「自定义路径」手动选择'
                                : '未找到匹配的程序',
                            style: TextStyle(
                              fontSize: 12.5,
                              color: colors.onSurface.withValues(alpha: 0.6),
                            ),
                          ),
                        );
                      }
                      return ListView.builder(
                        itemCount: filtered.length,
                        itemBuilder: (_, idx) {
                          final app = filtered[idx];
                          final name = (app['name'] ?? '').toString();
                          final exePath = (app['exePath'] ?? '').toString();
                          final iconBytes = _tryDecodeIcon(
                            (app['iconData'] ?? '').toString(),
                          );
                          final isSelected = _validatedPath.isNotEmpty &&
                              _validatedPath.toLowerCase() ==
                                  exePath.toLowerCase();
                          return ListTile(
                            dense: true,
                            selected: isSelected,
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(10),
                            ),
                            leading: iconBytes != null
                                ? ClipRRect(
                                    borderRadius: BorderRadius.circular(7),
                                    child: Image.memory(
                                      iconBytes,
                                      width: 28,
                                      height: 28,
                                      fit: BoxFit.cover,
                                    ),
                                  )
                                : Icon(
                                    Icons.apps_rounded,
                                    size: 22,
                                    color: colors.primary,
                                  ),
                            title: Text(
                              name,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                fontWeight: FontWeight.w600,
                                fontSize: 13.5,
                              ),
                            ),
                            subtitle: Text(
                              exePath,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(fontSize: 11),
                            ),
                            trailing: isSelected
                                ? const Icon(
                                    Icons.check_circle_rounded,
                                    color: Color(0xFF22C55E),
                                    size: 20,
                                  )
                                : null,
                            onTap: () => _selectScannedApp(app),
                          );
                        },
                      );
                    }(),
            ),
          ] else ...[
            // Remote browser breadcrumb + list
            Row(
              children: [
                if (_currentPath.isNotEmpty)
                  IconButton(
                    onPressed: _loading
                        ? null
                        : () => unawaited(_browse(_parentPath)),
                    icon: const Icon(Icons.arrow_upward_rounded, size: 18),
                    tooltip: '上级目录',
                  ),
                Expanded(
                  child: Text(
                    _currentPath.isEmpty ? '选择磁盘或文件夹' : _currentPath,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontFamily: OsmiumTheme.fontFamily,
                      fontSize: 12,
                      color: colors.onSurface.withValues(alpha: 0.65),
                    ),
                  ),
                ),
              ],
            ),
            SizedBox(
              height: 190,
              child: _loading
                  ? const Center(
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : ListView(
                      children: [
                        for (final d in _dirs)
                          ListTile(
                            dense: true,
                            leading: Icon(
                              d.isDrive
                                  ? Icons.storage_rounded
                                  : Icons.folder_rounded,
                              size: 18,
                              color: colors.primary,
                            ),
                            title: Text(d.name, maxLines: 1),
                            onTap: () => unawaited(_browse(d.path)),
                          ),
                        for (final exe in _exes)
                          ListTile(
                            dense: true,
                            leading: const Icon(
                              Icons.apps_rounded,
                              size: 18,
                              color: Color(0xFF22C55E),
                            ),
                            title: Text(exe.name, maxLines: 1),
                            subtitle: Text(
                              exe.path,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(fontSize: 11),
                            ),
                            onTap: () => unawaited(_validatePath(exe.path)),
                          ),
                      ],
                    ),
            ),
            const SizedBox(height: 8),
            TextField(
              controller: _pathCtrl,
              decoration: InputDecoration(
                labelText: '程序路径 (.exe)',
                isDense: true,
                suffixIcon: TextButton(
                  onPressed: _loading
                      ? null
                      : () => unawaited(_validatePath(_pathCtrl.text)),
                  child: const Text('校验'),
                ),
              ),
            ),
          ],
          const SizedBox(height: 8),
          TextField(
            controller: _nameCtrl,
            decoration: const InputDecoration(
              labelText: '显示名称',
              isDense: true,
            ),
          ),
          if (_error.isNotEmpty) ...[
            const SizedBox(height: 6),
            Text(
              _error,
              style: const TextStyle(color: Color(0xFFEF4444), fontSize: 12),
            ),
          ],
          const SizedBox(height: 12),
          FilledButton(
            onPressed: _saving ? null : () => unawaited(_save()),
            child: Text(_saving ? '保存中…' : '保存到多设备快速启动'),
          ),
        ],
      ),
    );
  }
}

class _EmptyPromptCard extends StatelessWidget {
  const _EmptyPromptCard({
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.actionLabel,
    required this.onAction,
  });

  final IconData icon;
  final String title;
  final String subtitle;
  final String actionLabel;
  final VoidCallback onAction;

  @override
  Widget build(BuildContext context) {
    final colors = MiuixTheme.of(context).colors;
    return OsmiumSurfaceCard(
      padding: const EdgeInsets.symmetric(horizontal: 22, vertical: 28),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 52,
            height: 52,
            decoration: BoxDecoration(
              color: colors.primary.withValues(alpha: 0.12),
              borderRadius: BorderRadius.circular(16),
            ),
            child: Icon(icon, size: 26, color: colors.primary),
          ),
          const SizedBox(height: 14),
          Text(
            title,
            textAlign: TextAlign.center,
            style: TextStyle(
              fontFamily: OsmiumTheme.fontFamily,
              fontSize: 16,
              fontWeight: FontWeight.w600,
              color: colors.onSurface,
            ),
          ),
          const SizedBox(height: 6),
          Text(
            subtitle,
            textAlign: TextAlign.center,
            style: TextStyle(
              fontFamily: OsmiumTheme.fontFamily,
              fontSize: 13,
              height: 1.45,
              color: colors.onSurface.withValues(alpha: 0.64),
            ),
          ),
          const SizedBox(height: 18),
          MiuixTextButton(
            actionLabel,
            onPressed: onAction,
            colors: MiuixButtonDefaults.buttonColorsPrimary(context),
          ),
        ],
      ),
    );
  }
}
