import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_miuix/miuix.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/layout/device_form_factor.dart';
import '../../core/localization/app_localizations.dart';
import '../../core/models/account_models.dart';
import '../../core/theme/osmium_motion.dart';
import '../../core/theme/osmium_theme.dart';
import '../../services/session/remote_session_controller.dart';
import '../../services/signaling/signaling_client.dart';
import '../../services/update/android_update_service.dart';
import '../../state/app_controller.dart';
import '../auth/login_page.dart';
import '../auth/qr_login_confirm_page.dart';
import '../connect/connect_tab.dart';
import '../devices/devices_tab.dart';
import '../files/standalone_file_transfer_page.dart';
import '../me/me_tab.dart';
import '../onboarding/language_picker.dart';
import '../notifications/notifications_tab.dart';
import '../quick_launch/quick_launch_tab.dart';
import '../session/remote_session_page.dart';
import '../widgets/osmium_container_route.dart';
import '../widgets/osmium_dock_scope.dart';
import '../widgets/osmium_tab_switcher.dart';

const double _dockHeight = 52;
const double _dockBottomGap = 12;

class HomeShell extends ConsumerStatefulWidget {
  const HomeShell({super.key});

  @override
  ConsumerState<HomeShell> createState() => _HomeShellState();
}

class _HomeShellState extends ConsumerState<HomeShell>
    with WidgetsBindingObserver {
  int _tabIndex = 0;
  final ValueNotifier<bool> _dockHidden = ValueNotifier(false);
  StreamSubscription<void>? _unreachableSub;
  StreamSubscription<String>? _deepLinkSub;
  StreamSubscription<List<String>>? _sharedFilesSub;
  bool _unreachableVisible = false;
  bool _handlingDeepLink = false;
  bool _handlingSharedFiles = false;
  final List<List<String>> _queuedSharedBatches = <List<String>>[];
  bool _remoteSessionOpen = false;
  bool _checkingForUpdate = false;
  AndroidUpdate? _pendingUpdate;

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _unreachableSub?.cancel();
    _deepLinkSub?.cancel();
    _sharedFilesSub?.cancel();
    _dockHidden.dispose();
    super.dispose();
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    final app = ref.read(appControllerProvider);
    final bridge = ref.read(platformBridgeProvider);
    _unreachableSub = app.serverUnreachable.listen((_) {
      if (mounted) setState(() => _unreachableVisible = true);
    });
    _deepLinkSub = bridge.deepLinks.listen((link) {
      unawaited(_handleExternalDeepLink(link));
    });
    _sharedFilesSub = bridge.sharedFiles.listen((paths) {
      unawaited(_handleSharedFiles(paths));
    });
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted) return;
      await app.initialize();
      if (!mounted) return;
      await _showInitialLanguagePicker();
      if (!mounted) return;
      unawaited(_checkForUpdate());
      final initialLink = await bridge.getInitialDeepLink();
      if (initialLink != null && mounted) {
        await _handleExternalDeepLink(initialLink);
      }
      final initialShared = await bridge.getInitialSharedFiles();
      if (initialShared.isNotEmpty && mounted) {
        await _handleSharedFiles(initialShared);
      }
    });
  }

  Future<void> _showInitialLanguagePicker() async {
    final app = ref.read(appControllerProvider);
    if (!app.needsInitialLanguageSelection || !mounted) return;
    final selected = await showModalBottomSheet<String>(
      context: context,
      isScrollControlled: true,
      isDismissible: false,
      enableDrag: false,
      backgroundColor: Colors.transparent,
      builder: (_) => const InitialLanguagePickerSheet(),
    );
    if (!mounted) return;
    await app.completeInitialLanguageSelection(selected ?? 'system');
  }

  Future<void> _handleSharedFiles(List<String> paths) async {
    if (paths.isEmpty || !mounted) return;
    if (_handlingSharedFiles) {
      _queuedSharedBatches.add(List<String>.from(paths));
      return;
    }
    _handlingSharedFiles = true;
    try {
      final app = ref.read(appControllerProvider);
      if (!app.initialized) {
        await app.initialize();
      }
      if (!mounted) return;

      if (!app.isLoggedIn) {
        final loggedIn = await Navigator.of(context)
            .push<bool>(MaterialPageRoute(builder: (_) => const LoginPage()));
        if (loggedIn != true || !mounted || !app.isLoggedIn) return;
      }

      if (app.accountDevices.isEmpty) {
        await app.refreshAccountDevices(silent: true);
      }
      if (!mounted) return;

      // If the iOS Share Extension already let the user pick a target device,
      // jump straight into StandaloneFileTransferPage without asking twice!
      final bridge = ref.read(platformBridgeProvider);
      final preselectedId = await bridge.getPendingShareTargetDeviceId();
      if (!mounted) return;
      AccountDeviceDto? picked;
      if (preselectedId != null && preselectedId.isNotEmpty) {
        final normTarget = preselectedId.replaceAll(RegExp(r'\D'), '');
        for (final dev in app.accountDevices) {
          final normDev = dev.deviceId.replaceAll(RegExp(r'\D'), '');
          if (dev.deviceId == preselectedId ||
              (normTarget.isNotEmpty && normDev == normTarget)) {
            picked = dev;
            break;
          }
        }
      }

      if (picked == null) {
        final firstName = paths.first
            .replaceAll('\\', '/')
            .split('/')
            .where((s) => s.isNotEmpty)
            .last;
        final summary = paths.length == 1
            ? firstName
            : '$firstName 等 ${paths.length} 个文件';

        picked = await showModalBottomSheet<AccountDeviceDto>(
          context: context,
          isScrollControlled: true,
          backgroundColor: Colors.transparent,
          builder: (sheetCtx) {
            return _AirDropShareTargetSheet(
              summary: summary,
              fileCount: paths.length,
            );
          },
        );
      }

      final targetDevice = picked;
      if (targetDevice == null || !mounted) return;
      await Navigator.of(context).push<void>(
        MaterialPageRoute(
          builder: (_) => StandaloneFileTransferPage(
            device: targetDevice,
            initialSendPaths: paths,
          ),
        ),
      );
    } finally {
      _handlingSharedFiles = false;
      if (mounted && _queuedSharedBatches.isNotEmpty) {
        final next = _queuedSharedBatches.removeAt(0);
        unawaited(_handleSharedFiles(next));
      }
    }
  }

  Future<void> _handleExternalDeepLink(String rawLink) async {
    if (!mounted) return;
    if (rawLink.trim().toLowerCase() == 'osmium://open-tab/notifications') {
      _selectTab(1);
      return;
    }
    if (_handlingDeepLink) return;
    final parsed = QrParsedRequest.tryParseExternalDeepLink(rawLink);
    if (parsed == null) return;

    _handlingDeepLink = true;
    try {
      final app = ref.read(appControllerProvider);
      if (!app.initialized) {
        await app.initialize();
      }
      if (!mounted) return;

      if (!app.isLoggedIn) {
        final loggedIn = await Navigator.of(context)
            .push<bool>(MaterialPageRoute(builder: (_) => const LoginPage()));
        if (loggedIn != true || !mounted || !app.isLoggedIn) return;
      }

      await Navigator.of(context).push<bool>(
        MaterialPageRoute(builder: (_) => QrLoginConfirmPage(request: parsed)),
      );
    } finally {
      _handlingDeepLink = false;
    }
  }

  void _dismissUnreachable() {
    if (!_unreachableVisible) return;
    setState(() => _unreachableVisible = false);
  }

  void _retrySignaling() {
    _dismissUnreachable();
    ref.read(appControllerProvider).retrySignaling();
  }

  Future<void> _openSession(
    SessionConnectRequest request, {
    GlobalKey? sourceKey,
  }) async {
    if (_remoteSessionOpen) return;
    OsmiumHaptics.confirm();
    final route = OsmiumContainerRoute<void>(
      sourceKey: sourceKey,
      pageBuilder: (_) => RemoteSessionPage(request: request),
    );
    _remoteSessionOpen = true;
    try {
      await Navigator.of(context).push<void>(route);
      await route.completed;
    } finally {
      _remoteSessionOpen = false;
      if (mounted) unawaited(_checkForUpdate());
    }
  }

  Future<void> _checkForUpdate() async {
    if (!Platform.isAndroid || _checkingForUpdate) return;
    _checkingForUpdate = true;
    try {
      final bridge = ref.read(platformBridgeProvider);
      final settings = ref.read(settingsRepositoryProvider);
      final installed = await bridge.getAppVersionCode();
      if (!mounted || installed == null) return;
      final update = await AndroidUpdateService.check(
        installed,
        languageCode: AppLocalizations.apiLanguageCode(
          ref.read(appControllerProvider).settings.languageCode,
        ),
      );
      final lastAnnounced = await settings.loadLastAnnouncedUpdate();
      if (mounted) {
        _pendingUpdate = update?.versionCode == lastAnnounced ? null : update;
      }
    } catch (_) {
      // Background update checks are best effort.
    } finally {
      _checkingForUpdate = false;
    }
    if (mounted) await _showPendingUpdate();
  }

  Future<void> _showPendingUpdate() async {
    final update = _pendingUpdate;
    if (!mounted ||
        update == null ||
        _remoteSessionOpen ||
        WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed ||
        ModalRoute.of(context)?.isCurrent != true) {
      return;
    }

    final bridge = ref.read(platformBridgeProvider);
    final settings = ref.read(settingsRepositoryProvider);
    final download = update.apkUri;
    final dialog = showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(
          context
              .tr('Osmium {version} 已发布')
              .replaceAll('{version}', update.version),
        ),
        content: Text(
          update.notes.isEmpty ? context.tr('有新版本可用。') : update.notes,
        ),
        scrollable: true,
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: Text(context.tr('关闭')),
          ),
          if (download != null)
            FilledButton(
              onPressed: () => Navigator.of(context).pop(true),
              child: Text(context.tr('下载 APK')),
            ),
        ],
      ),
    );
    _pendingUpdate = null;
    try {
      await settings.saveLastAnnouncedUpdate(update.versionCode);
    } catch (_) {
      // A preference write failure does not prevent downloading the update.
    }
    if (await dialog == true &&
        download != null &&
        mounted &&
        !_remoteSessionOpen) {
      final opened = await bridge.openExternalUrl(download.toString());
      if (!opened && mounted && !_remoteSessionOpen) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(context.tr('无法打开下载链接'))));
      }
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final app = ref.read(appControllerProvider);
    if (state == AppLifecycleState.resumed) {
      app.setAppLifecycleState(true);
      unawaited(app.onAppResumed());
      unawaited(_showPendingUpdate());
      unawaited(_drainResumedSharedFiles());
    } else if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.inactive ||
        state == AppLifecycleState.hidden ||
        state == AppLifecycleState.detached) {
      app.setAppLifecycleState(false);
    }
  }

  Future<void> _drainResumedSharedFiles() async {
    if (!mounted || _handlingSharedFiles) return;
    final bridge = ref.read(platformBridgeProvider);
    final pending = await bridge.getInitialSharedFiles();
    if (pending.isNotEmpty && mounted) {
      await _handleSharedFiles(pending);
    }
  }

  void _selectTab(int index) {
    if (index == _tabIndex) return;
    OsmiumHaptics.selection();
    setState(() => _tabIndex = index);
    final app = ref.read(appControllerProvider);
    app.setActiveTab(index);
    if (index == 1) {
      app.markAllNotificationsRead();
    }
  }

  void _openConnectTab() {
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (ctx) => Scaffold(
          body: Stack(
            children: [
              ConnectTab(
                onConnect: (req, {sourceKey}) {
                  Navigator.of(ctx).pop();
                  _openSession(req, sourceKey: sourceKey);
                },
                bottomInset: MediaQuery.paddingOf(ctx).bottom + 16,
              ),
              Positioned(
                top: MediaQuery.paddingOf(ctx).top + 6,
                left: 8,
                child: IconButton(
                  onPressed: () => Navigator.of(ctx).pop(),
                  icon: const Icon(Icons.arrow_back_ios_new_rounded, size: 20),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  void _openMeTab() => _selectTab(3);

  @override
  Widget build(BuildContext context) {
    if (ModalRoute.isCurrentOf(context) == true && _pendingUpdate != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        unawaited(_showPendingUpdate());
      });
    }
    final media = MediaQuery.of(context);
    final bottomPad = media.padding.bottom;
    final navBarReserve = bottomPad + _dockBottomGap + _dockHeight + 16;
    final keyboardOpen = media.viewInsets.bottom > 0;
    final colors = MiuixTheme.of(context).colors;

    // The server came back on its own while the alert was up.
    ref.listen(appControllerProvider.select((c) => c.signalingState), (
      _,
      next,
    ) {
      if (next == SignalingConnectionState.connected) _dismissUnreachable();
    });

    final unreadNotifs = ref.watch(
      appControllerProvider.select((c) => c.unreadNotificationCount),
    );
    final formOverride = ref.watch(
      appControllerProvider.select((c) => c.settings.formFactorOverride),
    );
    final layout = DeviceLayoutResolver.of(context, override: formOverride);
    final useSideRail = layout.useSideRailNavigation;
    final tabBottomInset = useSideRail ? bottomPad + 20 : navBarReserve;

    final tabSwitcher = OsmiumTabSwitcher(
      index: _tabIndex,
      children: [
        DevicesTab(
          onConnect: _openSession,
          onOpenConnect: _openConnectTab,
          onOpenMe: _openMeTab,
          bottomInset: tabBottomInset,
        ),
        NotificationsTab(bottomInset: tabBottomInset),
        QuickLaunchTab(onConnect: _openSession, bottomInset: tabBottomInset),
        MeTab(bottomInset: tabBottomInset),
      ],
    );

    // Root scaffold: paints the solid page colour under the tab fade-through
    // (so a switch only fades page content, never dips to the black window)
    // and hosts root popups above the dock.
    return MiuixScaffold(
      content: (_) => OsmiumDockScope(
        hidden: _dockHidden,
        child: Stack(
          children: [
            if (useSideRail)
              Row(
                children: [
                  _buildSideNavigationRail(
                    context: context,
                    layout: layout,
                    unreadNotifs: unreadNotifs,
                    colors: colors,
                  ),
                  Expanded(child: tabSwitcher),
                ],
              )
            else
              tabSwitcher,
            if (!useSideRail)
              Positioned(
                left: 20,
                right: 20,
                bottom: bottomPad + _dockBottomGap,
                child: ValueListenableBuilder<bool>(
                  valueListenable: _dockHidden,
                  child: Center(
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 420),
                      child: ClipRRect(
                        borderRadius: BorderRadius.circular(_dockHeight / 2),
                        child: BackdropFilter(
                          filter: OsmiumGlass.filter(24),
                          child: DecoratedBox(
                            decoration: BoxDecoration(
                              borderRadius: BorderRadius.circular(
                                _dockHeight / 2,
                              ),
                              border: Border.all(
                                color: OsmiumColors.glassBorder(
                                  MiuixTheme.of(context).brightness ==
                                      Brightness.dark,
                                ),
                                width: 0.9,
                              ),
                            ),
                            child: MiuixGlassNavigationBar(
                              selectedIndex: _tabIndex,
                              height: _dockHeight,
                              alpha: 0.54,
                              shape: const MiuixGlassShape(
                                cornerRadius: _dockHeight / 2,
                                smoothing: 0.25,
                              ),
                              selectedColor: colors.primary,
                              indicatorColor: colors.primary.withValues(
                                alpha: 0.14,
                              ),
                              indicatorPressedColor: colors.primary.withValues(
                                alpha: 0.20,
                              ),
                              unselectedColor: colors.onSurface.withValues(
                                alpha: 0.56,
                              ),
                              onSelect: _selectTab,
                              items: [
                                MiuixGlassNavigationItem(
                                  icon: const Icon(Icons.devices_rounded),
                                  label: context.tr('设备连接'),
                                ),
                                MiuixGlassNavigationItem(
                                  icon: Stack(
                                    clipBehavior: Clip.none,
                                    children: [
                                      const Icon(
                                        Icons.notifications_active_rounded,
                                      ),
                                      if (unreadNotifs > 0)
                                        Positioned(
                                          right: -5,
                                          top: -3,
                                          child: Container(
                                            width: 8,
                                            height: 8,
                                            decoration: const BoxDecoration(
                                              shape: BoxShape.circle,
                                              color: Color(0xFFEF4444),
                                            ),
                                          ),
                                        ),
                                    ],
                                  ),
                                  label: context.tr('跨设备通知'),
                                ),
                                MiuixGlassNavigationItem(
                                  icon: const Icon(Icons.rocket_launch_rounded),
                                  label: context.tr('快速启动'),
                                ),
                                MiuixGlassNavigationItem(
                                  icon: const Icon(Icons.settings_rounded),
                                  label: context.tr('设置'),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                  builder: (context, hidden, child) {
                    final away = keyboardOpen || hidden;
                    return IgnorePointer(
                      ignoring: away,
                      child: AnimatedSlide(
                        offset: away ? const Offset(0, 1.45) : Offset.zero,
                        duration: OsmiumMotion.durationOr(
                          context,
                          const Duration(milliseconds: 240),
                        ),
                        curve: MiuixMotion.standardDecelerate,
                        child: AnimatedOpacity(
                          opacity: away ? 0 : 1,
                          duration: OsmiumMotion.durationOr(
                            context,
                            const Duration(milliseconds: 180),
                          ),
                          child: child,
                        ),
                      ),
                    );
                  },
                ),
              ),
            MiuixOverlayDialog(
              show: _unreachableVisible,
              title: '无法连接服务器',
              onDismissRequest: _dismissUnreachable,
              content: Row(
                children: [
                  Expanded(
                    child: MiuixTextButton(
                      '取消',
                      onPressed: _dismissUnreachable,
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: MiuixTextButton(
                      '重试',
                      onPressed: _retrySignaling,
                      colors: MiuixButtonDefaults.buttonColorsPrimary(context),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildSideNavigationRail({
    required BuildContext context,
    required DeviceLayoutMetrics layout,
    required int unreadNotifs,
    required MiuixColors colors,
  }) {
    final isDark = MiuixTheme.of(context).brightness == Brightness.dark;
    final pad = MediaQuery.of(context).padding;
    final ui = layout.ui;
    final expanded = layout.useExpandedSideRail;
    final railW = expanded ? ui.railExpandedWidth : ui.railCollapsedWidth;
    final app = ref.watch(appControllerProvider);
    final onlineCount = app.accountDevices.where((d) => d.isOnline).length;
    final items = <(IconData, String, String, bool)>[
      (Icons.devices_rounded, '设备连接', '设备', false),
      (Icons.notifications_active_rounded, '跨设备通知', '通知', unreadNotifs > 0),
      (Icons.rocket_launch_rounded, '快速启动', '快启', false),
      (Icons.settings_rounded, '设置', '设置', false),
    ];

    return Container(
      key: const ValueKey<String>('homeSideNavigationRail'),
      width: railW + pad.left,
      padding: EdgeInsets.fromLTRB(
        pad.left + (expanded ? 14 : 10),
        pad.top + 20,
        expanded ? 14 : 10,
        pad.bottom + 20,
      ),
      decoration: BoxDecoration(
        color: isDark
            ? const Color(0xFF12151C)
            : colors.surfaceContainer.withValues(alpha: 0.94),
        border: Border(
          right: BorderSide(
            color: OsmiumColors.cardBorder(isDark),
            width: 0.85,
          ),
        ),
      ),
      child: Column(
        crossAxisAlignment: expanded
            ? CrossAxisAlignment.stretch
            : CrossAxisAlignment.center,
        children: [
          Row(
            mainAxisAlignment: expanded
                ? MainAxisAlignment.start
                : MainAxisAlignment.center,
            children: [
              ClipRRect(
                borderRadius: BorderRadius.circular(12),
                child: Image.asset(
                  'assets/images/osmium_logo.png',
                  width: 40,
                  height: 40,
                  fit: BoxFit.cover,
                ),
              ),
              if (expanded) ...[
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        'Osmium Next',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontFamily: OsmiumTheme.fontFamily,
                          fontSize: 16.5,
                          fontWeight: FontWeight.w700,
                          color: colors.onSurface,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        layout.badgeLabel,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontFamily: OsmiumTheme.fontFamily,
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                          color: colors.primary,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ],
          ),
          if (expanded) ...[
            const SizedBox(height: 14),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
              decoration: BoxDecoration(
                color: colors.primary.withValues(alpha: isDark ? 0.12 : 0.08),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(
                  color: colors.primary.withValues(alpha: 0.18),
                  width: 0.75,
                ),
              ),
              child: Row(
                children: [
                  Container(
                    width: 8,
                    height: 8,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: onlineCount > 0
                          ? const Color(0xFF10B981)
                          : colors.onSurfaceVariantSummary,
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      app.isLoggedIn ? '$onlineCount 台设备在线' : '未登录账号',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontFamily: OsmiumTheme.fontFamily,
                        fontSize: 12.5,
                        fontWeight: FontWeight.w600,
                        color: colors.onSurface.withValues(alpha: 0.85),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],
          const SizedBox(height: 18),
          for (var i = 0; i < items.length; i++) ...[
            GestureDetector(
              key: ValueKey<String>('homeRailItem_$i'),
              behavior: HitTestBehavior.opaque,
              onTap: () => _selectTab(i),
              child: AnimatedContainer(
                duration: const Duration(milliseconds: 160),
                constraints: BoxConstraints(minHeight: ui.railItemHeight),
                margin: const EdgeInsets.only(bottom: 8),
                padding: EdgeInsets.symmetric(
                  horizontal: expanded ? 14 : 8,
                  vertical: expanded ? 12 : 10,
                ),
                decoration: BoxDecoration(
                  color: _tabIndex == i
                      ? colors.primary.withValues(alpha: 0.16)
                      : Colors.transparent,
                  borderRadius: BorderRadius.circular(15),
                ),
                child: expanded
                    ? Row(
                        children: [
                          _railIcon(
                            items[i].$1,
                            selected: _tabIndex == i,
                            hasDot: items[i].$4,
                            colors: colors,
                          ),
                          const SizedBox(width: 13),
                          Expanded(
                            child: Text(
                              items[i].$2,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontFamily: OsmiumTheme.fontFamily,
                                fontSize: 15,
                                fontWeight: _tabIndex == i
                                    ? FontWeight.w700
                                    : FontWeight.w500,
                                color: _tabIndex == i
                                    ? colors.primary
                                    : colors.onSurface.withValues(alpha: 0.82),
                              ),
                            ),
                          ),
                          if (i == 1 && unreadNotifs > 0)
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 7,
                                vertical: 2,
                              ),
                              decoration: BoxDecoration(
                                color: const Color(0xFFEF4444),
                                borderRadius: BorderRadius.circular(999),
                              ),
                              child: Text(
                                unreadNotifs > 99 ? '99+' : '$unreadNotifs',
                                style: const TextStyle(
                                  fontSize: 11,
                                  fontWeight: FontWeight.w700,
                                  color: Colors.white,
                                ),
                              ),
                            ),
                        ],
                      )
                    : Column(
                        mainAxisSize: MainAxisSize.min,
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          _railIcon(
                            items[i].$1,
                            selected: _tabIndex == i,
                            hasDot: items[i].$4,
                            colors: colors,
                          ),
                          const SizedBox(height: 5),
                          Text(
                            items[i].$3,
                            maxLines: 1,
                            style: TextStyle(
                              fontFamily: OsmiumTheme.fontFamily,
                              fontSize: 12,
                              fontWeight: _tabIndex == i
                                  ? FontWeight.w700
                                  : FontWeight.w500,
                              color: _tabIndex == i
                                  ? colors.primary
                                  : colors.onSurface.withValues(alpha: 0.72),
                            ),
                          ),
                        ],
                      ),
              ),
            ),
          ],
          const Spacer(),
          GestureDetector(
            key: const ValueKey<String>('homeRailQuickConnect'),
            onTap: _openConnectTab,
            child: Container(
              height: ui.primaryButtonHeight,
              padding: EdgeInsets.symmetric(horizontal: expanded ? 16 : 0),
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: colors.primary,
                borderRadius: BorderRadius.circular(15),
              ),
              child: expanded
                  ? const Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Icon(Icons.bolt_rounded, size: 20, color: Colors.white),
                        SizedBox(width: 7),
                        Text(
                          '设备码连接',
                          style: TextStyle(
                            fontSize: 15,
                            fontWeight: FontWeight.w600,
                            color: Colors.white,
                          ),
                        ),
                      ],
                    )
                  : const Icon(
                      Icons.bolt_rounded,
                      size: 24,
                      color: Colors.white,
                    ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _railIcon(
    IconData icon, {
    required bool selected,
    required bool hasDot,
    required MiuixColors colors,
  }) {
    return Stack(
      clipBehavior: Clip.none,
      children: [
        Icon(
          icon,
          size: 24,
          color: selected
              ? colors.primary
              : colors.onSurface.withValues(alpha: 0.68),
        ),
        if (hasDot)
          Positioned(
            right: -4,
            top: -3,
            child: Container(
              width: 9,
              height: 9,
              decoration: const BoxDecoration(
                shape: BoxShape.circle,
                color: Color(0xFFEF4444),
              ),
            ),
          ),
      ],
    );
  }
}

class _AirDropShareTargetSheet extends ConsumerWidget {
  const _AirDropShareTargetSheet({
    required this.summary,
    required this.fileCount,
  });

  final String summary;
  final int fileCount;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = MiuixTheme.of(context);
    final colors = theme.colors;
    final app = ref.watch(appControllerProvider);
    final onlineComputers = app.accountDevices
        .where((d) => d.isOnline && d.isComputerDevice)
        .toList(growable: false);
    final bottomPad = MediaQuery.paddingOf(context).bottom;
    final layout = DeviceLayoutResolver.of(
      context,
      override: app.settings.formFactorOverride,
    );

    return Center(
      heightFactor: 1.0,
      child: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: layout.ui.sheetMaxWidth),
        child: Container(
          decoration: BoxDecoration(
            color: colors.surface,
            borderRadius: const BorderRadius.vertical(top: Radius.circular(24)),
          ),
          padding: EdgeInsets.fromLTRB(20, 12, 20, bottomPad + 20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Center(
                child: Container(
                  width: 36,
                  height: 4,
                  decoration: BoxDecoration(
                    color: colors.outline.withValues(alpha: 0.45),
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
              ),
              const SizedBox(height: 14),
              Row(
                children: [
                  Container(
                    width: 38,
                    height: 38,
                    decoration: BoxDecoration(
                      color: colors.primary.withValues(alpha: 0.14),
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: Icon(
                      Icons.send_rounded,
                      size: 20,
                      color: colors.primary,
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '发送到我的电脑',
                          style: TextStyle(
                            fontFamily: OsmiumTheme.fontFamily,
                            fontSize: 16,
                            fontWeight: FontWeight.w700,
                            color: colors.onSurface,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          summary,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontFamily: OsmiumTheme.fontFamily,
                            fontSize: 12.5,
                            color: colors.onSurfaceVariantSummary,
                          ),
                        ),
                      ],
                    ),
                  ),
                  IconButton(
                    onPressed: () {
                      OsmiumHaptics.selection();
                      unawaited(app.refreshAccountDevices(silent: false));
                    },
                    icon: Icon(
                      Icons.refresh_rounded,
                      size: 20,
                      color: colors.onSurfaceVariantSummary,
                    ),
                    tooltip: '刷新设备',
                  ),
                ],
              ),
              const SizedBox(height: 14),
              if (onlineComputers.isEmpty)
                Container(
                  padding: const EdgeInsets.symmetric(
                    vertical: 24,
                    horizontal: 16,
                  ),
                  decoration: BoxDecoration(
                    color: colors.surfaceContainer,
                    borderRadius: BorderRadius.circular(16),
                  ),
                  child: Column(
                    children: [
                      Icon(
                        Icons.desktop_access_disabled_rounded,
                        size: 32,
                        color: colors.onSurfaceVariantSummary.withValues(
                          alpha: 0.6,
                        ),
                      ),
                      const SizedBox(height: 8),
                      Text(
                        app.refreshingDevices ? '正在刷新在线电脑…' : '当前没有在线的电脑设备',
                        style: TextStyle(
                          fontFamily: OsmiumTheme.fontFamily,
                          fontSize: 13.5,
                          color: colors.onSurfaceVariantSummary,
                        ),
                      ),
                    ],
                  ),
                )
              else
                ConstrainedBox(
                  constraints: const BoxConstraints(maxHeight: 320),
                  child: ListView.separated(
                    shrinkWrap: true,
                    itemCount: onlineComputers.length,
                    separatorBuilder: (_, _) => const SizedBox(height: 8),
                    itemBuilder: (_, idx) {
                      final dev = onlineComputers[idx];
                      final badge = app.routeBadgeFor(dev.deviceId);
                      return Material(
                        color: colors.surfaceContainer,
                        borderRadius: BorderRadius.circular(14),
                        child: InkWell(
                          borderRadius: BorderRadius.circular(14),
                          onTap: () {
                            OsmiumHaptics.confirm();
                            Navigator.of(context).pop(dev);
                          },
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 14,
                              vertical: 12,
                            ),
                            child: Row(
                              children: [
                                Container(
                                  width: 36,
                                  height: 36,
                                  decoration: BoxDecoration(
                                    color: colors.primary.withValues(
                                      alpha: 0.12,
                                    ),
                                    borderRadius: BorderRadius.circular(10),
                                  ),
                                  child: Icon(
                                    Icons.desktop_windows_rounded,
                                    size: 20,
                                    color: colors.primary,
                                  ),
                                ),
                                const SizedBox(width: 12),
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        dev.displayName,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          fontFamily: OsmiumTheme.fontFamily,
                                          fontSize: 14.5,
                                          fontWeight: FontWeight.w600,
                                          color: colors.onSurface,
                                        ),
                                      ),
                                      const SizedBox(height: 2),
                                      Text(
                                        badge != null
                                            ? '在线 · ${badge.label} · 保存至默认接收目录'
                                            : '在线 · 发送 $fileCount 个文件至默认接收目录',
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
                                Icon(
                                  Icons.arrow_forward_ios_rounded,
                                  size: 15,
                                  color: colors.onSurfaceVariantSummary,
                                ),
                              ],
                            ),
                          ),
                        ),
                      );
                    },
                  ),
                ),
              const SizedBox(height: 12),
              MiuixTextButton(
                '取消',
                onPressed: () => Navigator.of(context).pop(),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
