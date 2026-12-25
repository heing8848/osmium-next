import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_miuix/miuix.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/layout/device_form_factor.dart';
import '../../core/localization/app_localizations.dart';
import '../../core/models/account_models.dart';
import '../../core/models/device_identity.dart';
import '../../core/theme/osmium_motion.dart';
import '../../core/theme/osmium_theme.dart';
import '../../services/session/remote_session_controller.dart';
import '../../services/signaling/signaling_client.dart';
import '../../state/app_controller.dart';
import '../agents/agent_monitor_page.dart';
import '../auth/login_page.dart';
import '../auth/qr_scanner_page.dart';
import '../files/standalone_file_transfer_page.dart';
import '../shared/home_widgets.dart';
import '../shared/session_launcher.dart';
import '../widgets/osmium_dock_scope.dart';
import '../widgets/osmium_motion_widgets.dart';

enum _DeviceSortMode {
  onlineFirst('在线优先'),
  nameAsc('A-Z'),
  nameDesc('Z-A');

  const _DeviceSortMode(this.label);
  final String label;
}

class DevicesTab extends ConsumerStatefulWidget {
  static const Key removeDeviceMenuKey = ValueKey('device-sheet-remove-device');
  static const Key removeConfirmCancelKey = ValueKey(
    'device-remove-confirm-cancel',
  );
  static const Key removeConfirmSubmitKey = ValueKey(
    'device-remove-confirm-submit',
  );

  const DevicesTab({
    super.key,
    required this.onConnect,
    required this.onOpenConnect,
    this.onOpenMe,
    required this.bottomInset,
  });

  final SessionLauncher onConnect;
  final VoidCallback onOpenConnect;
  final VoidCallback? onOpenMe;
  final double bottomInset;

  @override
  ConsumerState<DevicesTab> createState() => _DevicesTabState();
}

class _DevicesTabState extends ConsumerState<DevicesTab>
    with WidgetsBindingObserver {
  final Map<String, GlobalKey> _cardKeys = {};
  final TextEditingController _searchCtrl = TextEditingController();
  final FocusNode _searchFocus = FocusNode();

  // Live compressed screen preview frames keyed by normalized deviceId.
  final Map<String, Uint8List> _livePreviewFrames = <String, Uint8List>{};
  final Map<String, bool> _livePreviewLocked = <String, bool>{};
  final Set<String> _wallpaperFetchedIds = <String>{};
  Timer? _livePreviewTimer;
  bool _previewPollingBusy = false;
  bool _appResumed = true;
  bool _subPageActive = false;

  bool _scrolled = false;
  bool? _gridModeOverride;
  String? _selectedDeviceId;
  bool _onlineOnly = false;
  bool _sectionExpanded = true;
  bool _searchVisible = false;
  _DeviceSortMode _sortMode = _DeviceSortMode.onlineFirst;

  // Declarative Miuix overlays: visibility is driven by state so the enter and
  // exit springs (and drag-to-dismiss) run through the library.
  AccountDeviceDto? _sheetDevice;
  bool _sheetVisible = false;

  AccountDeviceDto? _renameDevice;
  bool _renameVisible = false;
  late final TextEditingController _renameCtrl = TextEditingController();

  AccountDeviceDto? _powerConfirmDevice;
  String? _powerConfirmAction;
  bool _powerConfirmVisible = false;

  AccountDeviceDto? _removeConfirmDevice;
  bool _removeConfirmVisible = false;
  bool _removeConfirmArmed = false;
  Timer? _removeConfirmArmTimer;

  String _powerResultTitle = '';
  String _powerResultMessage = '';
  bool _powerResultVisible = false;
  bool _powerBusy = false;

  String? _removingDeviceId;
  ValueNotifier<bool>? _dockHidden;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _livePreviewTimer = Timer.periodic(
      const Duration(milliseconds: 2500),
      (_) => unawaited(_pollLivePreviews()),
    );
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_pollLivePreviews());
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _appResumed = state == AppLifecycleState.resumed;
    if (_appResumed && mounted) {
      unawaited(_pollLivePreviews());
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _dockHidden = OsmiumDockScope.maybeOf(context);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _livePreviewTimer?.cancel();
    _livePreviewTimer = null;
    _removeConfirmArmTimer?.cancel();
    _removeConfirmArmTimer = null;
    _dockHidden?.value = false;
    _searchCtrl.dispose();
    _searchFocus.dispose();
    _renameCtrl.dispose();
    super.dispose();
  }

  Future<void> _pollLivePreviews() async {
    if (!mounted || !_appResumed || _subPageActive || _previewPollingBusy) {
      return;
    }
    final route = ModalRoute.of(context);
    if (route != null && !route.isCurrent) return;

    final app = ref.read(appControllerProvider);
    if (!app.isLoggedIn || app.accountDevices.isEmpty) return;

    final liveMode = app.settings.peerPreviewLiveScreen;
    final onlineComputers = app.accountDevices
        .where((d) => d.isOnline && d.isComputerDevice)
        .take(4)
        .toList(growable: false);
    if (onlineComputers.isEmpty) return;

    _previewPollingBusy = true;
    try {
      for (final dev in onlineComputers) {
        if (!mounted || !_appResumed || _subPageActive) break;
        final normId = DeviceIdentity.normalizeDeviceId(dev.deviceId);
        if (liveMode) {
          final res = await app.fetchRemotePreview(normId, liveScreen: true);
          if (!mounted) break;
          if (res.ok && res.bytes != null && res.bytes!.isNotEmpty) {
            setState(() {
              _livePreviewFrames[normId] = res.bytes!;
              _livePreviewLocked[normId] = res.screenLocked;
            });
          } else if (res.screenLocked) {
            if (_livePreviewLocked[normId] != true) {
              setState(() => _livePreviewLocked[normId] = true);
            }
          }
        } else {
          final hasWp = (app.wallpaperPathFor(normId) ?? '').isNotEmpty;
          if (!hasWp && !_wallpaperFetchedIds.contains(normId)) {
            _wallpaperFetchedIds.add(normId);
            await app.fetchRemotePreview(normId, liveScreen: false);
          }
        }
      }
    } finally {
      _previewPollingBusy = false;
    }
  }

  void _syncDock() {
    _dockHidden?.value =
        _sheetVisible ||
        _renameVisible ||
        _powerConfirmVisible ||
        _removeConfirmVisible ||
        _powerResultVisible;
  }

  GlobalKey _cardKey(String deviceId) =>
      _cardKeys.putIfAbsent(deviceId, GlobalKey.new);

  Future<void> _openLogin() async {
    await Navigator.of(context)
        .push<bool>(MaterialPageRoute(builder: (_) => const LoginPage()));
  }

  void _toggleSearch() {
    OsmiumHaptics.selection();
    setState(() {
      _searchVisible = !_searchVisible;
      if (!_searchVisible) {
        _searchCtrl.clear();
        _searchFocus.unfocus();
      }
    });
    if (_searchVisible) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _searchFocus.requestFocus();
      });
    }
  }

  bool _isSelfControlling(AppController app, AccountDeviceDto device) {
    if (!device.isBeingControlled) return false;
    final uid = app.account?.userId ?? '';
    return uid.isNotEmpty &&
        device.controllerUserId.isNotEmpty &&
        device.controllerUserId.toLowerCase() == uid.toLowerCase();
  }

  void _connectDevice(AccountDeviceDto device, {bool viewOnly = false}) {
    final app = ref.read(appControllerProvider);
    final allowDirect =
        app.signalingState != SignalingConnectionState.connected;
    if (!device.isOnline && !allowDirect) return;
    final currentUid = app.account?.userId ?? '';
    final controlledByOther =
        device.isBeingControlled &&
        device.controllerUserId.isNotEmpty &&
        currentUid.isNotEmpty &&
        device.controllerUserId.toLowerCase() != currentUid.toLowerCase();
    widget.onConnect(
      SessionConnectRequest(
        targetDeviceId: device.deviceId,
        targetDeviceName: device.displayName,
        sameAccount: true,
        viewOnly: viewOnly,
        controlledByOtherAccount: controlledByOther,
      ),
      sourceKey: _cardKey(device.deviceId),
    );
  }

  Future<void> _openStandaloneFileTransfer(AccountDeviceDto device) async {
    final app = ref.read(appControllerProvider);
    final allowDirect =
        app.signalingState != SignalingConnectionState.connected;
    if (!device.isOnline && !allowDirect) return;
    OsmiumHaptics.selection();
    _subPageActive = true;
    try {
      await Navigator.of(context).push<void>(
        MaterialPageRoute(
          builder: (_) => StandaloneFileTransferPage(device: device),
        ),
      );
    } finally {
      _subPageActive = false;
      if (mounted) unawaited(_pollLivePreviews());
    }
  }

  Future<void> _openAgentMonitor(AccountDeviceDto device) async {
    if (!device.isOnline) return;
    OsmiumHaptics.selection();
    _subPageActive = true;
    try {
      await Navigator.of(context).push<void>(
        MaterialPageRoute(
          builder: (_) => AgentMonitorPage(
            deviceId: device.deviceId,
            deviceName: device.displayName,
          ),
        ),
      );
    } finally {
      _subPageActive = false;
      if (mounted) unawaited(_pollLivePreviews());
    }
  }

  void _showDeviceActions(AccountDeviceDto device) {
    OsmiumHaptics.lock();
    setState(() {
      _sheetDevice = device;
      _sheetVisible = true;
    });
    _syncDock();
  }

  void _dismissSheet() {
    if (!_sheetVisible) return;
    setState(() => _sheetVisible = false);
    _syncDock();
  }

  void _openRename(AccountDeviceDto device) {
    _renameCtrl.text = device.displayName;
    _renameCtrl.selection = TextSelection(
      baseOffset: 0,
      extentOffset: device.displayName.length,
    );
    setState(() {
      _renameDevice = device;
      _renameVisible = true;
    });
    _syncDock();
  }

  void _dismissRename() {
    if (!_renameVisible) return;
    FocusScope.of(context).unfocus();
    setState(() => _renameVisible = false);
    _syncDock();
  }

  Future<void> _confirmRename() async {
    final device = _renameDevice;
    final trimmed = _renameCtrl.text.trim();
    _dismissRename();
    if (device != null && trimmed.isNotEmpty) {
      await ref
          .read(appControllerProvider)
          .renameRemoteDevice(device.deviceId, trimmed);
    }
  }

  void _openRemoveConfirm(AccountDeviceDto device) {
    _dismissSheet();
    OsmiumHaptics.selection();
    _removeConfirmArmTimer?.cancel();
    setState(() {
      _removeConfirmDevice = device;
      _removeConfirmVisible = true;
      _removeConfirmArmed = false;
    });
    _syncDock();
    // Brief arming cooldown prevents buffered taps after UI stutter/lag from
    // accidentally confirming device removal on the very same burst.
    _removeConfirmArmTimer = Timer(const Duration(milliseconds: 800), () {
      if (!mounted || !_removeConfirmVisible) return;
      setState(() => _removeConfirmArmed = true);
    });
  }

  void _dismissRemoveConfirm() {
    _removeConfirmArmTimer?.cancel();
    _removeConfirmArmTimer = null;
    if (!_removeConfirmVisible) return;
    setState(() {
      _removeConfirmVisible = false;
      _removeConfirmArmed = false;
    });
    _syncDock();
  }

  Future<void> _executeRemoveDevice(AccountDeviceDto device) async {
    _dismissRemoveConfirm();
    OsmiumHaptics.confirm();
    setState(() => _removingDeviceId = device.deviceId);
    await Future<void>.delayed(const Duration(milliseconds: 240));
    if (!mounted) return;
    setState(() => _removingDeviceId = null);
    await ref.read(appControllerProvider).removeRemoteDevice(device.deviceId);
  }

  void _openPowerConfirm(AccountDeviceDto device, String action) {
    setState(() {
      _powerConfirmDevice = device;
      _powerConfirmAction = action;
      _powerConfirmVisible = true;
    });
    _syncDock();
  }

  void _dismissPowerConfirm() {
    if (!_powerConfirmVisible) return;
    setState(() => _powerConfirmVisible = false);
    _syncDock();
  }

  void _showPowerResult(String title, String message) {
    if (!mounted) return;
    setState(() {
      _powerResultTitle = title;
      _powerResultMessage = message;
      _powerResultVisible = true;
    });
    _syncDock();
  }

  void _dismissPowerResult() {
    if (!_powerResultVisible) return;
    setState(() => _powerResultVisible = false);
    _syncDock();
  }

  Future<void> _executePowerAction(
    AccountDeviceDto device,
    String action,
  ) async {
    if (_powerBusy) return;
    setState(() => _powerBusy = true);
    try {
      final result = await ref
          .read(appControllerProvider)
          .executeRemotePowerAction(device, action);
      final title = action == 'wake'
          ? '远程开机'
          : (action == 'restart' ? '远程重启' : '远程关机');
      _showPowerResult(result.ok ? title : '$title失败', result.message);
    } finally {
      if (mounted) {
        setState(() => _powerBusy = false);
      }
    }
  }

  void _handlePowerMenuTap(AccountDeviceDto device, String action) {
    _dismissSheet();
    final app = ref.read(appControllerProvider);
    if (!app.isProfileComplete) {
      _showPowerResult(
        '请完善账号安全信息',
        '为了保障设备安全，请先在「我的」中绑定邮箱并设置登录密码，完成后即可使用远程开关机功能。',
      );
      return;
    }
    if (!device.allowRemotePower) {
      _showPowerResult(
        '远程电源未开启',
        '目标电脑「${device.displayName}」尚未开启远程开关机功能。请先在该电脑的设置->远程开关机中开启，并确认主板BIOS已开启Wake-on-LAN。',
      );
      return;
    }
    if (action == 'wake' && device.wolMacs.isEmpty) {
      _showPowerResult(
        '无法远程开机',
        '尚未获取到「${device.displayName}」的网卡MAC地址，请先在目标电脑在线时开启远程开关机功能。',
      );
      return;
    }
    if (action == 'wake') {
      OsmiumHaptics.confirm();
      _executePowerAction(device, 'wake');
      return;
    }
    OsmiumHaptics.selection();
    _openPowerConfirm(device, action);
  }

  List<AccountDeviceDto> _filteredAndSorted(
    List<AccountDeviceDto> source,
    String localDeviceId,
  ) {
    final query = _searchCtrl.text.trim().toLowerCase();
    final digitsQuery = DeviceIdentity.normalizeDeviceId(query);
    final normLocalId = DeviceIdentity.normalizeDeviceId(localDeviceId);

    final list = source.where((d) {
      if (_onlineOnly && !d.isOnline) return false;
      if (query.isEmpty) return true;
      if (d.displayName.toLowerCase().contains(query)) return true;
      if (digitsQuery.isNotEmpty && d.deviceId.contains(digitsQuery)) {
        return true;
      }
      return false;
    }).toList();

    list.sort((a, b) {
      final aLocal =
          normLocalId.isNotEmpty &&
          DeviceIdentity.normalizeDeviceId(a.deviceId) == normLocalId;
      final bLocal =
          normLocalId.isNotEmpty &&
          DeviceIdentity.normalizeDeviceId(b.deviceId) == normLocalId;
      // Always place the local device last so connectable remote hosts come first.
      if (aLocal != bLocal) return aLocal ? 1 : -1;
      switch (_sortMode) {
        case _DeviceSortMode.onlineFirst:
          if (a.isOnline != b.isOnline) return a.isOnline ? -1 : 1;
          return b.lastActiveAt.compareTo(a.lastActiveAt);
        case _DeviceSortMode.nameAsc:
          return a.displayName.toLowerCase().compareTo(
            b.displayName.toLowerCase(),
          );
        case _DeviceSortMode.nameDesc:
          return b.displayName.toLowerCase().compareTo(
            a.displayName.toLowerCase(),
          );
      }
    });
    return list;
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
    final topPad = MediaQuery.paddingOf(context).top;
    final keyboardInset = MediaQuery.viewInsetsOf(context).bottom;
    final scrollBottom = keyboardInset > 0 ? 20.0 : widget.bottomInset + 24;
    final headerHeight = topPad + ui.topBarHeight + (_searchVisible ? 54 : 0);

    final avatarBytes = app.isLoggedIn
        ? decodeAvatarDataUri(app.account?.avatarData)
        : null;
    final hasAnyDevices = app.accountDevices.isNotEmpty;
    final visibleDevices = _filteredAndSorted(
      app.accountDevices,
      app.identity.deviceId,
    );

    return MiuixScaffold(
      content: (_) {
        return Stack(
          children: [
            Padding(
              padding: EdgeInsets.only(bottom: keyboardInset),
              child: NotificationListener<ScrollNotification>(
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
                  isRefreshing: app.refreshingDevices,
                  onRefresh: () async {
                    if (app.isLoggedIn) {
                      await Future.wait([
                        app.refreshAccountProfile(),
                        app.refreshAccountDevices(),
                      ]);
                    }
                  },
                  color: colors.primary,
                  contentPadding: EdgeInsets.only(top: headerHeight + 14),
                  refreshTexts: const ['下拉刷新', '松开刷新', '刷新中…', '已刷新'],
                  child: Center(
                    child: LayoutBuilder(
                      builder: (context, box) {
                        final maxW = layout.contentMaxWidth;
                        final effectiveW = box.maxWidth < maxW
                            ? box.maxWidth
                            : maxW;
                        final showInspector =
                            layout.useTwoPaneDetail &&
                            app.isLoggedIn &&
                            visibleDevices.isNotEmpty &&
                            effectiveW >= 780;
                        final inspectorW = ui.isSpaciousTablet ? 356.0 : 316.0;
                        final listAvailW = showInspector
                            ? effectiveW - inspectorW - 20
                            : effectiveW;
                        final autoGridCols = layout.deviceGridColumns(
                          listAvailW - ui.pageHorizontalPadding * 2,
                        );
                        final defaultMultiCol =
                            !layout.isPhone && autoGridCols >= 2;
                        final useMultiCol =
                            _gridModeOverride ?? defaultMultiCol;
                        final gridCols = useMultiCol
                            ? (autoGridCols >= 2 ? autoGridCols : 2)
                            : 1;
                        final inspectedDevice = showInspector
                            ? _resolveInspectedDevice(visibleDevices)
                            : null;

                        final mainScroll = ListView(
                          keyboardDismissBehavior:
                              ScrollViewKeyboardDismissBehavior.onDrag,
                          physics: const AlwaysScrollableScrollPhysics(
                            parent: BouncingScrollPhysics(),
                          ),
                          padding: EdgeInsets.fromLTRB(
                            ui.pageHorizontalPadding,
                            headerHeight + (ui.isLargeUi ? 12 : 6),
                            showInspector ? 12 : ui.pageHorizontalPadding,
                            scrollBottom,
                          ),
                          children: [
                            if (!app.isLoggedIn)
                              _UnloggedHeroCard(onLogin: _openLogin)
                            else if (!hasAnyDevices &&
                                app.refreshingDevices) ...[
                              for (var i = 0; i < 2; i++)
                                Padding(
                                  padding: const EdgeInsets.only(bottom: 14),
                                  child: _DevicePlaceholder(index: i),
                                ),
                            ] else if (!hasAnyDevices)
                              _EmptyDevicesCard(
                                onOpenConnect: widget.onOpenConnect,
                              )
                            else ...[
                              _DeviceToolbar(
                                ui: ui,
                                gridMode: useMultiCol,
                                sortMode: _sortMode,
                                onlineOnly: _onlineOnly,
                                livePreviewMode:
                                    app.settings.peerPreviewLiveScreen,
                                onGridModeChanged: (v) {
                                  setState(() => _gridModeOverride = v);
                                },
                                onSortModeChanged: (v) {
                                  setState(() => _sortMode = v);
                                },
                                onOnlineOnlyChanged: (v) {
                                  setState(() => _onlineOnly = v);
                                },
                                onLivePreviewModeChanged: (v) {
                                  OsmiumHaptics.selection();
                                  unawaited(
                                    app.updateSettings(
                                      app.settings.copyWith(
                                        peerPreviewLiveScreen: v,
                                      ),
                                    ),
                                  );
                                  unawaited(_pollLivePreviews());
                                },
                              ),
                              SizedBox(height: ui.isLargeUi ? 10 : 6),
                              _CollapsibleSectionHeader(
                                title:
                                    '${context.tr('电脑连接')} (${visibleDevices.length})',
                                ui: ui,
                                expanded: _sectionExpanded,
                                onTap: () {
                                  OsmiumHaptics.selection();
                                  setState(
                                    () => _sectionExpanded = !_sectionExpanded,
                                  );
                                },
                              ),
                              AnimatedSize(
                                duration: OsmiumMotion.durationOr(
                                  context,
                                  OsmiumMotion.tabSwitch,
                                ),
                                curve: MiuixMotion.standardDecelerate,
                                alignment: Alignment.topCenter,
                                child: !_sectionExpanded
                                    ? const SizedBox.shrink()
                                    : visibleDevices.isEmpty
                                    ? _NoMatchCard(
                                        onReset: () {
                                          OsmiumHaptics.selection();
                                          setState(() {
                                            _onlineOnly = false;
                                            _searchCtrl.clear();
                                          });
                                        },
                                      )
                                    : useMultiCol
                                    ? _buildGridDevices(
                                        app,
                                        visibleDevices,
                                        ui: ui,
                                        columns: gridCols,
                                        selectedDeviceId:
                                            inspectedDevice?.deviceId,
                                        onSelectDevice: showInspector
                                            ? (d) => setState(
                                                () => _selectedDeviceId =
                                                    d.deviceId,
                                              )
                                            : null,
                                      )
                                    : _buildListDevices(
                                        app,
                                        visibleDevices,
                                        ui: ui,
                                        selectedDeviceId:
                                            inspectedDevice?.deviceId,
                                        onSelectDevice: showInspector
                                            ? (d) => setState(
                                                () => _selectedDeviceId =
                                                    d.deviceId,
                                              )
                                            : null,
                                      ),
                              ),
                            ],
                          ],
                        );

                        if (!showInspector || inspectedDevice == null) {
                          return ConstrainedBox(
                            constraints: BoxConstraints(maxWidth: maxW),
                            child: mainScroll,
                          );
                        }

                        return ConstrainedBox(
                          constraints: BoxConstraints(maxWidth: maxW),
                          child: Row(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              Expanded(child: mainScroll),
                              Container(
                                key: const ValueKey<String>(
                                  'devicesTabletInspector',
                                ),
                                width: inspectorW,
                                padding: EdgeInsets.fromLTRB(
                                  8,
                                  headerHeight + 12,
                                  ui.pageHorizontalPadding,
                                  scrollBottom,
                                ),
                                child: SingleChildScrollView(
                                  physics: const BouncingScrollPhysics(),
                                  child: _buildTabletDeviceInspector(
                                    context: context,
                                    app: app,
                                    device: inspectedDevice,
                                    allDevices: visibleDevices,
                                    ui: ui,
                                    colors: colors,
                                    isDark: isDark,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        );
                      },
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
                title: context.tr('设备'),
                scrolled: _scrolled,
                layout: layout,
                leading: _ProfileAvatarButton(
                  avatarBytes: avatarBytes,
                  isDark: isDark,
                  size: ui.isLargeUi ? 42 : 34,
                  onTap: () {
                    OsmiumHaptics.selection();
                    if (app.isLoggedIn) {
                      widget.onOpenMe?.call();
                    } else {
                      _openLogin();
                    }
                  },
                ),
                actions: [
                  if (app.isLoggedIn)
                    MiuixIconButton(
                      onPressed: () {
                        OsmiumHaptics.selection();
                        Navigator.of(context).push<bool>(
                          MaterialPageRoute(
                            builder: (_) => const QrScannerPage(),
                          ),
                        );
                      },
                      minWidth: ui.topBarButtonSize,
                      minHeight: ui.topBarButtonSize,
                      child: Icon(
                        Icons.qr_code_scanner_rounded,
                        size: ui.topBarIconSize + 1,
                        color: colors.onSurface,
                        semanticLabel: context.tr('扫码登录'),
                      ),
                    ),
                  MiuixIconButton(
                    onPressed: () {
                      OsmiumHaptics.selection();
                      widget.onOpenConnect();
                    },
                    minWidth: ui.topBarButtonSize,
                    minHeight: ui.topBarButtonSize,
                    child: Icon(
                      Icons.add_rounded,
                      size: ui.topBarIconSize + 5,
                      color: colors.onSurface,
                      semanticLabel: context.tr('通过设备码连接'),
                    ),
                  ),
                  if (app.isLoggedIn)
                    MiuixIconButton(
                      onPressed: _toggleSearch,
                      minWidth: ui.topBarButtonSize,
                      minHeight: ui.topBarButtonSize,
                      child: Icon(
                        _searchVisible
                            ? Icons.close_rounded
                            : Icons.search_rounded,
                        size: ui.topBarIconSize + 2,
                        color: _searchVisible
                            ? colors.primary
                            : colors.onSurface,
                        semanticLabel: '搜索设备',
                      ),
                    ),
                ],
                bottom: _searchVisible
                    ? Padding(
                        padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
                        child: MiuixTextField(
                          cornerRadius: OsmiumFieldDefaults.cornerRadius,
                          controller: _searchCtrl,
                          focusNode: _searchFocus,
                          label: '搜索设备',
                          useLabelAsPlaceholder: true,
                          singleLine: true,
                          insideMargin: OsmiumFieldDefaults.compactMargin,
                          onChanged: (_) => setState(() {}),
                          trailingIcon: _searchCtrl.text.isNotEmpty
                              ? MiuixIconButton(
                                  onPressed: () {
                                    _searchCtrl.clear();
                                    setState(() {});
                                  },
                                  minWidth: 32,
                                  minHeight: 32,
                                  child: Icon(
                                    Icons.close_rounded,
                                    size: 16,
                                    color: colors.onSurfaceVariantSummary,
                                  ),
                                )
                              : null,
                        ),
                      )
                    : null,
              ),
            ),
            _buildDeviceSheet(context, app, colors, isDark),
            _buildRenameDialog(context),
            _buildPowerConfirmDialog(context, colors, isDark),
            _buildRemoveConfirmDialog(context, colors, isDark),
            _buildPowerResultDialog(context),
          ],
        );
      },
    );
  }

  AccountDeviceDto? _resolveInspectedDevice(List<AccountDeviceDto> devices) {
    if (devices.isEmpty) return null;
    if (_selectedDeviceId != null) {
      for (final d in devices) {
        if (d.deviceId == _selectedDeviceId) return d;
      }
    }
    for (final d in devices) {
      if (d.isOnline && d.isComputerDevice) return d;
    }
    return devices.first;
  }

  Widget _buildTabletDeviceInspector({
    required BuildContext context,
    required AppController app,
    required AccountDeviceDto device,
    required List<AccountDeviceDto> allDevices,
    required DeviceUiMetrics ui,
    required MiuixColors colors,
    required bool isDark,
  }) {
    final norm = DeviceIdentity.normalizeDeviceId(device.deviceId);
    final liveBytes = app.settings.peerPreviewLiveScreen
        ? _livePreviewFrames[norm]
        : null;
    final wallpaper = app.wallpaperPathFor(device.deviceId);
    final route = app.routeBadgeFor(device.deviceId);
    final online = device.isOnline;
    final presenceSyncing = !online && app.isPresenceSyncing;
    final selfControlling = _isSelfControlling(app, device);
    final allowDirect =
        app.signalingState != SignalingConnectionState.connected;
    final canConnect =
        online || presenceSyncing || (allowDirect && device.allowRemote);
    final showWake =
        device.isComputerDevice &&
        device.allowRemotePower &&
        !online &&
        device.wolMacs.isNotEmpty;
    final showPower =
        device.isComputerDevice && device.allowRemotePower && online;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        OsmiumSurfaceCard(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Icon(
                    Icons.space_dashboard_rounded,
                    size: 18,
                    color: colors.primary,
                  ),
                  const SizedBox(width: 8),
                  Text(
                    context.tr('设备控制台'),
                    style: TextStyle(
                      fontFamily: OsmiumTheme.fontFamily,
                      fontSize: 15.5,
                      fontWeight: FontWeight.w700,
                      color: colors.onSurface,
                    ),
                  ),
                  const Spacer(),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 9,
                      vertical: 4,
                    ),
                    decoration: BoxDecoration(
                      color: online
                          ? const Color(0xFF10B981).withValues(alpha: 0.14)
                          : colors.surfaceContainerHigh,
                      borderRadius: BorderRadius.circular(999),
                    ),
                    child: Text(
                      online
                          ? context.tr('在线')
                          : (presenceSyncing
                                ? context.tr('检测中…')
                                : context.tr('离线')),
                      style: TextStyle(
                        fontFamily: OsmiumTheme.fontFamily,
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: online
                            ? const Color(0xFF10B981)
                            : colors.onSurfaceVariantSummary,
                      ),
                    ),
                  ),
                ],
              ),
              if (allDevices.length > 1) ...[
                const SizedBox(height: 12),
                SizedBox(
                  height: 36,
                  child: ListView.separated(
                    scrollDirection: Axis.horizontal,
                    itemCount: allDevices.length,
                    separatorBuilder: (_, _) => const SizedBox(width: 6),
                    itemBuilder: (_, idx) {
                      final d = allDevices[idx];
                      final selected = d.deviceId == device.deviceId;
                      return GestureDetector(
                        onTap: () =>
                            setState(() => _selectedDeviceId = d.deviceId),
                        child: Container(
                          padding: const EdgeInsets.symmetric(horizontal: 12),
                          alignment: Alignment.center,
                          decoration: BoxDecoration(
                            color: selected
                                ? colors.primary.withValues(alpha: 0.16)
                                : colors.surfaceContainer,
                            borderRadius: BorderRadius.circular(10),
                            border: Border.all(
                              color: selected
                                  ? colors.primary
                                  : colors.outline.withValues(alpha: 0.25),
                            ),
                          ),
                          child: Text(
                            d.displayName,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontFamily: OsmiumTheme.fontFamily,
                              fontSize: 12.5,
                              fontWeight: selected
                                  ? FontWeight.w700
                                  : FontWeight.w500,
                              color: selected
                                  ? colors.primary
                                  : colors.onSurfaceVariantSummary,
                            ),
                          ),
                        ),
                      );
                    },
                  ),
                ),
              ],
              const SizedBox(height: 14),
              ClipRRect(
                borderRadius: BorderRadius.circular(14),
                child: SizedBox(
                  height: 148,
                  child: liveBytes != null && liveBytes.isNotEmpty
                      ? Image.memory(
                          liveBytes,
                          fit: BoxFit.cover,
                          gaplessPlayback: true,
                        )
                      : (wallpaper != null && wallpaper.isNotEmpty
                            ? Image(
                                image: FileImage(File(wallpaper)),
                                fit: BoxFit.cover,
                                gaplessPlayback: true,
                              )
                            : OsmiumWaveBackdrop(
                                isDark: isDark,
                                online: online,
                                controlled: device.isBeingControlled,
                              )),
                ),
              ),
              const SizedBox(height: 14),
              Text(
                device.displayName,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontFamily: OsmiumTheme.fontFamily,
                  fontSize: 18,
                  fontWeight: FontWeight.w700,
                  color: colors.onSurface,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                '${DeviceIdentity.formatDeviceId(device.deviceId)}'
                '${device.osVersion.isNotEmpty ? ' · ${device.osVersion}' : ''}'
                '${route != null ? ' · ${route.label}' : ''}',
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: OsmiumTheme.monoStyle(
                  fontSize: 12.5,
                  color: colors.onSurfaceVariantSummary,
                ),
              ),
              const SizedBox(height: 16),
              SizedBox(
                height: ui.primaryButtonHeight,
                child: MiuixTextButton(
                  selfControlling
                      ? '接管远程桌面'
                      : (device.isComputerDevice ? '进入远程桌面' : '控制该设备'),
                  onPressed: canConnect ? () => _connectDevice(device) : null,
                  colors: MiuixButtonDefaults.buttonColorsPrimary(context),
                ),
              ),
              const SizedBox(height: 10),
              Row(
                children: [
                  if (device.isComputerDevice)
                    Expanded(
                      child: _InspectorActionTile(
                        icon: Icons.folder_copy_outlined,
                        label: '文件传输',
                        enabled: online,
                        onTap: () => _openStandaloneFileTransfer(device),
                      ),
                    ),
                  if (device.isComputerDevice) const SizedBox(width: 8),
                  if (device.isComputerDevice)
                    Expanded(
                      child: _InspectorActionTile(
                        icon: Icons.smart_toy_outlined,
                        label: 'AI Agent',
                        enabled: online,
                        onTap: () => _openAgentMonitor(device),
                      ),
                    ),
                  if (!device.isComputerDevice)
                    Expanded(
                      child: _InspectorActionTile(
                        icon: Icons.visibility_outlined,
                        label: '仅观看',
                        enabled: online,
                        onTap: () => _connectDevice(device, viewOnly: true),
                      ),
                    ),
                ],
              ),
              const SizedBox(height: 8),
              Row(
                children: [
                  Expanded(
                    child: _InspectorActionTile(
                      icon: Icons.visibility_outlined,
                      label: '仅观看模式',
                      enabled: canConnect,
                      onTap: () => _connectDevice(device, viewOnly: true),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: _InspectorActionTile(
                      icon: Icons.tune_rounded,
                      label: '更多操作',
                      enabled: true,
                      onTap: () => _showDeviceActions(device),
                    ),
                  ),
                ],
              ),
              if (showWake || showPower) ...[
                const SizedBox(height: 12),
                Row(
                  children: [
                    if (showWake)
                      Expanded(
                        child: _InspectorActionTile(
                          icon: Icons.power_settings_new_rounded,
                          label: '远程开机',
                          enabled: !_powerBusy,
                          onTap: () => _handlePowerMenuTap(device, 'wake'),
                        ),
                      ),
                    if (showPower) ...[
                      Expanded(
                        child: _InspectorActionTile(
                          icon: Icons.restart_alt_rounded,
                          label: '远程重启',
                          enabled: !_powerBusy,
                          onTap: () => _handlePowerMenuTap(device, 'restart'),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: _InspectorActionTile(
                          icon: Icons.power_settings_new_rounded,
                          label: '远程关机',
                          danger: true,
                          enabled: !_powerBusy,
                          onTap: () => _handlePowerMenuTap(device, 'shutdown'),
                        ),
                      ),
                    ],
                  ],
                ),
              ],
            ],
          ),
        ),
        const SizedBox(height: 12),
        OsmiumSurfaceCard(
          padding: const EdgeInsets.all(14),
          onPressed: widget.onOpenConnect,
          child: Row(
            children: [
              Container(
                width: 42,
                height: 42,
                decoration: BoxDecoration(
                  color: colors.primary.withValues(alpha: 0.14),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Icon(
                  Icons.bolt_rounded,
                  size: 22,
                  color: colors.primary,
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '设备码快速连接',
                      style: TextStyle(
                        fontFamily: OsmiumTheme.fontFamily,
                        fontSize: 14.5,
                        fontWeight: FontWeight.w600,
                        color: colors.onSurface,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      '输入 9 位设备码或查看最近连接',
                      style: TextStyle(
                        fontFamily: OsmiumTheme.fontFamily,
                        fontSize: 12,
                        color: colors.onSurfaceVariantSummary,
                      ),
                    ),
                  ],
                ),
              ),
              Icon(
                Icons.chevron_right_rounded,
                size: 20,
                color: colors.onSurfaceVariantSummary,
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildListDevices(
    AppController app,
    List<AccountDeviceDto> devices, {
    required DeviceUiMetrics ui,
    String? selectedDeviceId,
    ValueChanged<AccountDeviceDto>? onSelectDevice,
  }) {
    final liveMode = app.settings.peerPreviewLiveScreen;
    return Column(
      children: [
        for (final device in devices) ...[
          OsmiumCollapse(
            key: ValueKey('row_${device.deviceId}'),
            collapsed: _removingDeviceId == device.deviceId,
            child: Padding(
              padding: const EdgeInsets.only(bottom: 14),
              child: _DeviceWallpaperCard(
                key: _cardKey(device.deviceId),
                device: device,
                ui: ui,
                selected: selectedDeviceId == device.deviceId,
                wallpaperPath: app.wallpaperPathFor(device.deviceId),
                liveFrameBytes: liveMode
                    ? _livePreviewFrames[DeviceIdentity.normalizeDeviceId(
                        device.deviceId,
                      )]
                    : null,
                liveScreenLocked:
                    liveMode &&
                    (_livePreviewLocked[DeviceIdentity.normalizeDeviceId(
                          device.deviceId,
                        )] ??
                        false),
                previewLiveMode: liveMode,
                routeBadge: app.routeBadgeFor(device.deviceId),
                selfAccountControlling: _isSelfControlling(app, device),
                presenceSyncing: app.isPresenceSyncing,
                allowDirectWhenOffline:
                    app.signalingState != SignalingConnectionState.connected,
                compact: false,
                powerBusy: _powerBusy,
                onConnect: () {
                  onSelectDevice?.call(device);
                  _connectDevice(device);
                },
                onFileTransfer: () {
                  onSelectDevice?.call(device);
                  _openStandaloneFileTransfer(device);
                },
                onAgentMonitor: () {
                  onSelectDevice?.call(device);
                  _openAgentMonitor(device);
                },
                onViewOnly: () {
                  onSelectDevice?.call(device);
                  _connectDevice(device, viewOnly: true);
                },
                onMore: () {
                  onSelectDevice?.call(device);
                  _showDeviceActions(device);
                },
                onPowerAction: (action) => _handlePowerMenuTap(device, action),
              ),
            ),
          ),
        ],
      ],
    );
  }

  Widget _buildGridDevices(
    AppController app,
    List<AccountDeviceDto> devices, {
    required DeviceUiMetrics ui,
    int columns = 2,
    String? selectedDeviceId,
    ValueChanged<AccountDeviceDto>? onSelectDevice,
  }) {
    final liveMode = app.settings.peerPreviewLiveScreen;
    final colCount = columns < 2 ? 2 : columns;
    // CRITICAL: Never shrink tablet cards into phone-compact mode!
    final useCompactCard = !ui.isLargeUi;
    final gap = ui.isLargeUi ? 16.0 : 12.0;
    final rows = <Widget>[];
    for (var i = 0; i < devices.length; i += colCount) {
      final rowChildren = <Widget>[];
      for (var c = 0; c < colCount; c++) {
        if (c > 0) rowChildren.add(SizedBox(width: gap));
        final idx = i + c;
        if (idx < devices.length) {
          final dev = devices[idx];
          final norm = DeviceIdentity.normalizeDeviceId(dev.deviceId);
          rowChildren.add(
            Expanded(
              child: _DeviceWallpaperCard(
                key: _cardKey(dev.deviceId),
                device: dev,
                ui: ui,
                selected: selectedDeviceId == dev.deviceId,
                wallpaperPath: app.wallpaperPathFor(dev.deviceId),
                liveFrameBytes: liveMode ? _livePreviewFrames[norm] : null,
                liveScreenLocked:
                    liveMode && (_livePreviewLocked[norm] ?? false),
                previewLiveMode: liveMode,
                routeBadge: app.routeBadgeFor(dev.deviceId),
                selfAccountControlling: _isSelfControlling(app, dev),
                presenceSyncing: app.isPresenceSyncing,
                allowDirectWhenOffline:
                    app.signalingState != SignalingConnectionState.connected,
                compact: useCompactCard,
                powerBusy: _powerBusy,
                onConnect: () {
                  onSelectDevice?.call(dev);
                  _connectDevice(dev);
                },
                onFileTransfer: () {
                  onSelectDevice?.call(dev);
                  _openStandaloneFileTransfer(dev);
                },
                onAgentMonitor: () {
                  onSelectDevice?.call(dev);
                  _openAgentMonitor(dev);
                },
                onViewOnly: () {
                  onSelectDevice?.call(dev);
                  _connectDevice(dev, viewOnly: true);
                },
                onMore: () {
                  onSelectDevice?.call(dev);
                  _showDeviceActions(dev);
                },
                onPowerAction: (action) => _handlePowerMenuTap(dev, action),
              ),
            ),
          );
        } else {
          rowChildren.add(const Expanded(child: SizedBox.shrink()));
        }
      }
      rows.add(
        Padding(
          padding: EdgeInsets.only(bottom: gap),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: rowChildren,
          ),
        ),
      );
    }
    return Column(children: rows);
  }

  Widget _buildDeviceSheet(
    BuildContext context,
    AppController app,
    MiuixColors colors,
    bool isDark,
  ) {
    final seed = _sheetDevice;
    if (seed == null) return const SizedBox.shrink();
    final device = app.accountDevices.firstWhere(
      (d) => d.deviceId == seed.deviceId,
      orElse: () => seed,
    );
    final theme = MiuixTheme.of(context);
    final profileIncomplete = !app.isProfileComplete;
    final powerDisabled = profileIncomplete || !device.allowRemotePower;
    final powerDisabledLabel = profileIncomplete ? '需完善账号' : '未开启';
    final powerDisabledTag = profileIncomplete
        ? '需完善账号'
        : (!device.allowRemotePower
              ? '未开启'
              : (!device.isOnline && device.wolMacs.isEmpty ? '无MAC' : null));

    return MiuixOverlayBottomSheet(
      show: _sheetVisible,
      title: device.displayName,
      onDismissRequest: _dismissSheet,
      onDismissFinished: _syncDock,
      insideMargin: const Size(0, 10),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (device.isOnline) ...[
              MiuixArrowPreference(
                title: _isSelfControlling(app, device)
                    ? context.tr('接管远程控制')
                    : context.tr('远程控制'),
                startAction: const OsmiumPrefIcon(
                  Icons.desktop_windows_rounded,
                ),
                onClick: () {
                  OsmiumHaptics.selection();
                  _dismissSheet();
                  _connectDevice(device);
                },
              ),
              if (device.isComputerDevice) ...[
                MiuixArrowPreference(
                  title: context.tr('文件传输'),
                  startAction: const OsmiumPrefIcon(Icons.folder_copy_outlined),
                  onClick: () {
                    OsmiumHaptics.selection();
                    _dismissSheet();
                    _openStandaloneFileTransfer(device);
                  },
                ),
                MiuixArrowPreference(
                  title: context.tr('AI Agent 控制台'),
                  startAction: const OsmiumPrefIcon(Icons.smart_toy_outlined),
                  onClick: () {
                    OsmiumHaptics.selection();
                    _dismissSheet();
                    _openAgentMonitor(device);
                  },
                ),
              ],
              MiuixArrowPreference(
                title: context.tr('仅观看'),
                startAction: const OsmiumPrefIcon(Icons.visibility_outlined),
                onClick: () {
                  OsmiumHaptics.selection();
                  _dismissSheet();
                  _connectDevice(device, viewOnly: true);
                },
              ),
            ],
            if (device.isComputerDevice && !device.isOnline)
              MiuixArrowPreference(
                title: context.tr('远程开机（网卡唤醒）'),
                startAction: const OsmiumPrefIcon(
                  Icons.power_settings_new_rounded,
                ),
                titleColor: powerDisabledTag != null
                    ? MiuixBasicComponentColors(
                        color: colors.disabledOnSecondaryVariant,
                        disabledColor: colors.disabledOnSecondaryVariant,
                      )
                    : null,
                endActions: powerDisabledTag != null
                    ? [
                        MiuixText(
                          powerDisabledTag,
                          style: theme.textStyles.body2,
                          color: colors.onSurfaceVariantSummary,
                        ),
                      ]
                    : const [],
                onClick: () => _handlePowerMenuTap(device, 'wake'),
              ),
            if (device.isComputerDevice && device.isOnline) ...[
              MiuixArrowPreference(
                title: context.tr('远程重启'),
                startAction: const OsmiumPrefIcon(Icons.restart_alt_rounded),
                titleColor: powerDisabled
                    ? MiuixBasicComponentColors(
                        color: colors.disabledOnSecondaryVariant,
                        disabledColor: colors.disabledOnSecondaryVariant,
                      )
                    : null,
                endActions: powerDisabled
                    ? [
                        MiuixText(
                          powerDisabledLabel,
                          style: theme.textStyles.body2,
                          color: colors.onSurfaceVariantSummary,
                        ),
                      ]
                    : const [],
                onClick: () => _handlePowerMenuTap(device, 'restart'),
              ),
              MiuixArrowPreference(
                title: context.tr('远程关机'),
                startAction: const OsmiumPrefIcon(
                  Icons.power_settings_new_rounded,
                ),
                titleColor: MiuixBasicComponentColors(
                  color: !powerDisabled
                      ? OsmiumColors.dangerFg(isDark)
                      : colors.disabledOnSecondaryVariant,
                  disabledColor: colors.disabledOnSecondaryVariant,
                ),
                endActions: powerDisabled
                    ? [
                        MiuixText(
                          powerDisabledLabel,
                          style: theme.textStyles.body2,
                          color: colors.onSurfaceVariantSummary,
                        ),
                      ]
                    : const [],
                onClick: () => _handlePowerMenuTap(device, 'shutdown'),
              ),
            ],
            MiuixArrowPreference(
              title: context.tr('重命名'),
              startAction: const OsmiumPrefIcon(Icons.edit_outlined),
              onClick: () {
                OsmiumHaptics.selection();
                _dismissSheet();
                _openRename(device);
              },
            ),
            MiuixArrowPreference(
              title: context.tr('复制设备码'),
              startAction: const OsmiumPrefIcon(Icons.copy_rounded),
              onClick: () {
                OsmiumHaptics.selection();
                Clipboard.setData(ClipboardData(text: device.deviceId));
                _dismissSheet();
              },
            ),
            if (device.isBeingControlled)
              MiuixArrowPreference(
                title: context.tr('强制断开远控'),
                startAction: const OsmiumPrefIcon(Icons.link_off_rounded),
                onClick: () {
                  OsmiumHaptics.confirm();
                  app.forceDisconnectDevice(device.deviceId);
                  _dismissSheet();
                },
              ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 10, 16, 4),
              child: Divider(
                height: 1,
                thickness: 0.7,
                color: colors.outline.withValues(alpha: 0.25),
              ),
            ),
            MiuixArrowPreference(
              key: DevicesTab.removeDeviceMenuKey,
              title: context.tr('移除设备'),
              summary: context.tr('从当前账号解绑此设备（需二次确认）'),
              startAction: const OsmiumPrefIcon(Icons.delete_outline_rounded),
              titleColor: MiuixBasicComponentColors(
                color: OsmiumColors.dangerFg(isDark),
                disabledColor: colors.disabledOnSecondaryVariant,
              ),
              onClick: () => _openRemoveConfirm(device),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildRenameDialog(BuildContext context) {
    final device = _renameDevice;
    if (device == null) return const SizedBox.shrink();

    return MiuixOverlayDialog(
      show: _renameVisible,
      title: context.tr('重命名设备'),
      onDismissRequest: _dismissRename,
      onDismissFinished: () {
        if (mounted) setState(() => _renameDevice = null);
        _syncDock();
      },
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            MiuixTextField(
              cornerRadius: OsmiumFieldDefaults.cornerRadius,
              insideMargin: OsmiumFieldDefaults.floatingMargin,
              controller: _renameCtrl,
              label: '设备名称',
              singleLine: true,
              autofocus: true,
              onSubmitted: (_) => _confirmRename(),
            ),
            const SizedBox(height: 18),
            Row(
              children: [
                Expanded(
                  child: MiuixTextButton('取消', onPressed: _dismissRename),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: MiuixTextButton(
                    '确定',
                    onPressed: _confirmRename,
                    colors: MiuixButtonDefaults.buttonColorsPrimary(context),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildPowerConfirmDialog(
    BuildContext context,
    MiuixColors colors,
    bool isDark,
  ) {
    final device = _powerConfirmDevice;
    final action = _powerConfirmAction;
    if (device == null || action == null) return const SizedBox.shrink();
    final isRestart = action == 'restart';
    final title = isRestart ? '确认远程重启' : '确认远程关机';
    final body = isRestart
        ? '确定要远程重启「${device.displayName}」吗？目标电脑将在约3秒后强制重启，未保存的工作可能会丢失。'
        : '确定要远程关闭「${device.displayName}」吗？目标电脑将在约3秒后强制关机，未保存的工作可能会丢失。';
    final theme = MiuixTheme.of(context);

    return MiuixOverlayDialog(
      show: _powerConfirmVisible,
      title: title,
      onDismissRequest: _dismissPowerConfirm,
      onDismissFinished: () {
        if (mounted) {
          setState(() {
            _powerConfirmDevice = null;
            _powerConfirmAction = null;
          });
        }
        _syncDock();
      },
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          MiuixText(
            body,
            style: theme.textStyles.body2,
            color: colors.onSurfaceVariantSummary,
          ),
          const SizedBox(height: 18),
          Row(
            children: [
              Expanded(
                child: MiuixTextButton('取消', onPressed: _dismissPowerConfirm),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: MiuixTextButton(
                  isRestart ? '立即重启' : '立即关机',
                  onPressed: () {
                    final target = device;
                    final act = action;
                    _dismissPowerConfirm();
                    OsmiumHaptics.confirm();
                    _executePowerAction(target, act);
                  },
                  colors: MiuixButtonDefaults.buttonColorsPrimary(context),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildRemoveConfirmDialog(
    BuildContext context,
    MiuixColors colors,
    bool isDark,
  ) {
    final device = _removeConfirmDevice;
    if (device == null) return const SizedBox.shrink();
    final theme = MiuixTheme.of(context);
    final formattedId = DeviceIdentity.formatDeviceId(device.deviceId);
    final dangerFg = OsmiumColors.dangerFg(isDark);
    final dangerBg = OsmiumColors.dangerBg(isDark);

    return MiuixOverlayDialog(
      show: _removeConfirmVisible,
      title: context.tr('确认移除设备'),
      onDismissRequest: _dismissRemoveConfirm,
      onDismissFinished: () {
        if (mounted) {
          setState(() => _removeConfirmDevice = null);
        }
        _syncDock();
      },
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          MiuixText(
            '确定要将「${device.displayName}」（$formattedId）从当前账号移除吗？\n'
            '移除后该设备会从设备列表中解绑，需要重新登录或通过设备码重新连接。',
            style: theme.textStyles.body2,
            color: colors.onSurfaceVariantSummary,
          ),
          const SizedBox(height: 18),
          Row(
            children: [
              Expanded(
                child: MiuixTextButton(
                  '取消',
                  key: DevicesTab.removeConfirmCancelKey,
                  onPressed: _dismissRemoveConfirm,
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: MiuixTextButton(
                  _removeConfirmArmed ? '确认移除' : '请稍候…',
                  key: DevicesTab.removeConfirmSubmitKey,
                  onPressed: _removeConfirmArmed
                      ? () => _executeRemoveDevice(device)
                      : null,
                  colors: MiuixButtonColors(
                    color: dangerBg,
                    disabledColor: colors.surfaceContainerHigh,
                    contentColor: dangerFg,
                    disabledContentColor: colors.disabledOnSecondaryVariant,
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildPowerResultDialog(BuildContext context) {
    final theme = MiuixTheme.of(context);
    final colors = theme.colors;
    return MiuixOverlayDialog(
      show: _powerResultVisible,
      title: _powerResultTitle.isNotEmpty ? _powerResultTitle : '远程电源',
      onDismissRequest: _dismissPowerResult,
      onDismissFinished: _syncDock,
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          MiuixText(
            _powerResultMessage,
            style: theme.textStyles.body2,
            color: colors.onSurfaceVariantSummary,
          ),
          const SizedBox(height: 18),
          MiuixTextButton(
            '知道了',
            onPressed: _dismissPowerResult,
            colors: MiuixButtonDefaults.buttonColorsPrimary(context),
          ),
        ],
      ),
    );
  }
}

class _ProfileAvatarButton extends StatelessWidget {
  const _ProfileAvatarButton({
    required this.avatarBytes,
    required this.isDark,
    required this.onTap,
    this.size = 34,
  });

  final Uint8List? avatarBytes;
  final bool isDark;
  final VoidCallback onTap;
  final double size;

  @override
  Widget build(BuildContext context) {
    final bytes = avatarBytes;
    return MiuixPressable(
      onPressed: onTap,
      borderRadius: BorderRadius.circular(999),
      feedbackType: MiuixPressFeedbackType.sink,
      sinkAmount: 0.94,
      child: Container(
        width: size,
        height: size,
        clipBehavior: Clip.antiAlias,
        decoration: BoxDecoration(
          color: OsmiumColors.profileCircle(isDark),
          shape: BoxShape.circle,
        ),
        child: bytes != null
            ? Image.memory(
                bytes,
                width: size,
                height: size,
                fit: BoxFit.cover,
                gaplessPlayback: true,
                errorBuilder: (_, _, _) =>
                    Icon(Icons.person, size: size * 0.58, color: Colors.white),
              )
            : Icon(Icons.person, size: size * 0.58, color: Colors.white),
      ),
    );
  }
}

class _DeviceToolbar extends StatelessWidget {
  const _DeviceToolbar({
    required this.ui,
    required this.gridMode,
    required this.sortMode,
    required this.onlineOnly,
    required this.livePreviewMode,
    required this.onGridModeChanged,
    required this.onSortModeChanged,
    required this.onOnlineOnlyChanged,
    required this.onLivePreviewModeChanged,
  });

  final DeviceUiMetrics ui;
  final bool gridMode;
  final _DeviceSortMode sortMode;
  final bool onlineOnly;
  final bool livePreviewMode;
  final ValueChanged<bool> onGridModeChanged;
  final ValueChanged<_DeviceSortMode> onSortModeChanged;
  final ValueChanged<bool> onOnlineOnlyChanged;
  final ValueChanged<bool> onLivePreviewModeChanged;

  @override
  Widget build(BuildContext context) {
    final colors = MiuixTheme.of(context).colors;
    final isLarge = ui.isLargeUi;
    final btnMin = isLarge ? 42.0 : 34.0;
    final label = TextStyle(
      fontFamily: OsmiumTheme.fontFamily,
      fontSize: isLarge ? 15.5 : 14,
      fontWeight: FontWeight.w600,
      color: colors.onSurface,
    );

    return Padding(
      padding: EdgeInsets.symmetric(vertical: isLarge ? 4 : 2),
      child: Row(
        children: [
          Expanded(
            child: Align(
              alignment: Alignment.centerLeft,
              child: MiuixOverlayIconDropdownMenu.entries(
                collapseOnSelection: true,
                minHeight: btnMin,
                minWidth: btnMin,
                entries: [
                  MiuixDropdownEntry(
                    items: [
                      MiuixDropdownItem(
                        text: '全部设备',
                        selected: !onlineOnly,
                        onClick: () => onOnlineOnlyChanged(false),
                      ),
                      MiuixDropdownItem(
                        text: '在线设备',
                        selected: onlineOnly,
                        onClick: () => onOnlineOnlyChanged(true),
                      ),
                    ],
                  ),
                  MiuixDropdownEntry(
                    items: [
                      for (final mode in _DeviceSortMode.values)
                        MiuixDropdownItem(
                          text: mode.label,
                          selected: mode == sortMode,
                          onClick: () => onSortModeChanged(mode),
                        ),
                    ],
                  ),
                ],
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 6),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Flexible(
                        child: Text.rich(
                          TextSpan(
                            text: onlineOnly ? '在线设备' : '全部设备',
                            children: [
                              TextSpan(
                                text: '  ·  ${sortMode.label}',
                                style: label.copyWith(
                                  fontWeight: FontWeight.w500,
                                  color: colors.onSurfaceVariantSummary,
                                ),
                              ),
                            ],
                          ),
                          style: label,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      const SizedBox(width: 2),
                      Icon(
                        Icons.unfold_more_rounded,
                        size: isLarge ? 20 : 17,
                        color: colors.onSurfaceVariantSummary,
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
          const SizedBox(width: 8),
          MiuixPressable(
            onPressed: () => onLivePreviewModeChanged(!livePreviewMode),
            borderRadius: BorderRadius.circular(999),
            feedbackType: MiuixPressFeedbackType.sink,
            sinkAmount: 0.95,
            child: Container(
              height: isLarge ? 38 : null,
              padding: EdgeInsets.symmetric(
                horizontal: isLarge ? 14 : 10,
                vertical: isLarge ? 8 : 6,
              ),
              decoration: BoxDecoration(
                color: livePreviewMode
                    ? const Color(0xFF10B981).withValues(alpha: 0.14)
                    : colors.surfaceContainer,
                borderRadius: BorderRadius.circular(999),
                border: Border.all(
                  color: livePreviewMode
                      ? const Color(0xFF10B981).withValues(alpha: 0.35)
                      : colors.outline.withValues(alpha: 0.4),
                  width: 0.75,
                ),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (livePreviewMode)
                    Container(
                      width: isLarge ? 8 : 6.5,
                      height: isLarge ? 8 : 6.5,
                      margin: const EdgeInsets.only(right: 6),
                      decoration: const BoxDecoration(
                        shape: BoxShape.circle,
                        color: Color(0xFF10B981),
                      ),
                    )
                  else
                    Padding(
                      padding: const EdgeInsets.only(right: 5),
                      child: Icon(
                        Icons.wallpaper_rounded,
                        size: isLarge ? 16 : 13.5,
                        color: colors.onSurfaceVariantSummary,
                      ),
                    ),
                  Text(
                    livePreviewMode ? '实时画面' : '电脑壁纸',
                    style: TextStyle(
                      fontFamily: OsmiumTheme.fontFamily,
                      fontSize: isLarge ? 13.5 : 12,
                      fontWeight: FontWeight.w600,
                      color: livePreviewMode
                          ? const Color(0xFF10B981)
                          : colors.onSurfaceVariantSummary,
                    ),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(width: 8),
          MiuixOverlayIconDropdownMenu(
            minHeight: btnMin,
            minWidth: btnMin,
            entry: MiuixDropdownEntry(
              items: [
                MiuixDropdownItem(
                  text: '列表',
                  selected: !gridMode,
                  icon: const Icon(Icons.view_agenda_outlined, size: 18),
                  onClick: () => onGridModeChanged(false),
                ),
                MiuixDropdownItem(
                  text: '网格',
                  selected: gridMode,
                  icon: const Icon(Icons.grid_view_rounded, size: 18),
                  onClick: () => onGridModeChanged(true),
                ),
              ],
            ),
            child: Icon(
              gridMode ? Icons.grid_view_rounded : Icons.view_agenda_outlined,
              size: isLarge ? 23 : 19,
              color: colors.onSurface,
              semanticLabel: '视图',
            ),
          ),
        ],
      ),
    );
  }
}

class _CollapsibleSectionHeader extends StatelessWidget {
  const _CollapsibleSectionHeader({
    required this.title,
    required this.ui,
    required this.expanded,
    required this.onTap,
  });

  final String title;
  final DeviceUiMetrics ui;
  final bool expanded;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colors = MiuixTheme.of(context).colors;

    return MiuixPressable(
      onPressed: onTap,
      borderRadius: BorderRadius.circular(14),
      child: Padding(
        padding: EdgeInsets.fromLTRB(
          2,
          ui.isLargeUi ? 10 : 8,
          4,
          ui.isLargeUi ? 12 : 10,
        ),
        child: Row(
          children: [
            Expanded(
              child: Text(
                title,
                style: TextStyle(
                  fontFamily: OsmiumTheme.fontFamily,
                  fontSize: ui.isLargeUi ? 19 : 17,
                  fontWeight: FontWeight.w600,
                  color: colors.onSurface,
                ),
              ),
            ),
            AnimatedRotation(
              turns: expanded ? 0 : -0.25,
              duration: OsmiumMotion.durationOr(context, OsmiumMotion.small),
              curve: MiuixMotion.standardDecelerate,
              child: Icon(
                Icons.keyboard_arrow_down_rounded,
                size: 22,
                color: colors.onSurfaceVariantSummary,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _InspectorActionTile extends StatelessWidget {
  const _InspectorActionTile({
    required this.icon,
    required this.label,
    required this.enabled,
    required this.onTap,
    this.danger = false,
  });

  final IconData icon;
  final String label;
  final bool enabled;
  final VoidCallback onTap;
  final bool danger;

  @override
  Widget build(BuildContext context) {
    final theme = MiuixTheme.of(context);
    final colors = theme.colors;
    final isDark = theme.brightness == Brightness.dark;
    final fg = danger
        ? OsmiumColors.dangerFg(isDark)
        : (enabled ? colors.onSurface : colors.onSurfaceVariantSummary);
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: enabled ? onTap : null,
      child: Opacity(
        opacity: enabled ? 1.0 : 0.45,
        child: Container(
          height: 46,
          padding: const EdgeInsets.symmetric(horizontal: 10),
          decoration: BoxDecoration(
            color: danger
                ? OsmiumColors.dangerBg(isDark)
                : colors.surfaceContainer,
            borderRadius: BorderRadius.circular(12),
            border: Border.all(
              color: colors.outline.withValues(alpha: 0.24),
              width: 0.75,
            ),
          ),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(icon, size: 18, color: fg),
              const SizedBox(width: 6),
              Flexible(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontFamily: OsmiumTheme.fontFamily,
                    fontSize: 13.5,
                    fontWeight: FontWeight.w600,
                    color: fg,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _DeviceWallpaperCard extends StatelessWidget {
  const _DeviceWallpaperCard({
    super.key,
    required this.device,
    required this.ui,
    this.selected = false,
    this.wallpaperPath,
    this.liveFrameBytes,
    this.liveScreenLocked = false,
    this.previewLiveMode = true,
    this.routeBadge,
    this.selfAccountControlling = false,
    this.presenceSyncing = false,
    required this.compact,
    this.allowDirectWhenOffline = false,
    required this.powerBusy,
    required this.onConnect,
    required this.onFileTransfer,
    this.onAgentMonitor,
    required this.onViewOnly,
    required this.onMore,
    required this.onPowerAction,
  });

  final AccountDeviceDto device;
  final DeviceUiMetrics ui;
  final bool selected;
  final String? wallpaperPath;
  final Uint8List? liveFrameBytes;
  final bool liveScreenLocked;
  final bool previewLiveMode;
  final PeerRouteBadge? routeBadge;
  final bool selfAccountControlling;
  final bool presenceSyncing;
  final bool compact;
  final bool allowDirectWhenOffline;
  final bool powerBusy;
  final VoidCallback onConnect;
  final VoidCallback onFileTransfer;
  final VoidCallback? onAgentMonitor;
  final VoidCallback onViewOnly;
  final VoidCallback onMore;
  final ValueChanged<String> onPowerAction;

  @override
  Widget build(BuildContext context) {
    final theme = MiuixTheme.of(context);
    final colors = theme.colors;
    final isDark = theme.brightness == Brightness.dark;
    final online = device.isOnline;
    final controlled = device.isBeingControlled;
    final hasLiveFrame =
        online &&
        previewLiveMode &&
        liveFrameBytes != null &&
        liveFrameBytes!.isNotEmpty;
    final hasWallpaper = wallpaperPath != null && wallpaperPath!.isNotEmpty;
    final showWakeBtn =
        device.isComputerDevice &&
        device.allowRemotePower &&
        !online &&
        device.wolMacs.isNotEmpty;
    final showOnlinePowerBtns =
        device.isComputerDevice && device.allowRemotePower && online;
    final showQuickDock =
        online && (device.isComputerDevice || device.allowRemote);

    final String idFormatted = DeviceIdentity.formatDeviceId(device.deviceId);
    final bool syncingOffline = !online && presenceSyncing;
    final bool canConnectCard =
        online ||
        syncingOffline ||
        (allowDirectWhenOffline && device.allowRemote);
    final String subtitle = !online
        ? (syncingOffline
              ? '$idFormatted · 正在检测在线状态…'
              : (allowDirectWhenOffline
                    ? '$idFormatted · 可尝试直连'
                    : '$idFormatted · 离线'))
        : (controlled
              ? (selfAccountControlling
                    ? '$idFormatted · 本账号受控中'
                    : '$idFormatted · 受控中')
              : (device.osVersion.isNotEmpty && !compact
                    ? '$idFormatted · ${device.osVersion}'
                    : idFormatted));

    final bool shortViewport = MediaQuery.sizeOf(context).height < 500;
    final double cardHeight = compact
        ? (shortViewport ? 148 : 182)
        : (shortViewport
              ? 172
              : (ui.isLargeUi
                    ? (showQuickDock ? 256 : 220)
                    : (showQuickDock ? 236 : 204)));

    Widget backdrop = hasLiveFrame
        ? Image.memory(
            liveFrameBytes!,
            fit: BoxFit.cover,
            gaplessPlayback: true,
            filterQuality: FilterQuality.medium,
            errorBuilder: (_, _, _) => OsmiumWaveBackdrop(
              isDark: isDark,
              online: online,
              controlled: controlled,
            ),
          )
        : (hasWallpaper
              ? Image(
                  image: FileImage(File(wallpaperPath!)),
                  fit: BoxFit.cover,
                  gaplessPlayback: true,
                  filterQuality: FilterQuality.medium,
                  errorBuilder: (_, _, _) => OsmiumWaveBackdrop(
                    isDark: isDark,
                    online: online,
                    controlled: controlled,
                  ),
                )
              : OsmiumWaveBackdrop(
                  isDark: isDark,
                  online: online,
                  controlled: controlled,
                ));
    if (!online) {
      backdrop = ColorFiltered(
        colorFilter: OsmiumColors.grayscaleFilter,
        child: backdrop,
      );
    }

    return DecoratedBox(
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(20),
        border: selected ? Border.all(color: colors.primary, width: 2.0) : null,
      ),
      child: OsmiumSurfaceCard(
        onPressed: canConnectCard ? onConnect : onMore,
        onLongPress: onMore,
        child: SizedBox(
          height: cardHeight,
          width: double.infinity,
          child: Stack(
            fit: StackFit.expand,
            children: [
              backdrop,
              if (!online)
                ColoredBox(
                  color: (isDark ? Colors.black : Colors.white).withValues(
                    alpha: isDark ? 0.28 : 0.20,
                  ),
                ),
              if (online &&
                  device.isComputerDevice &&
                  (hasLiveFrame || liveScreenLocked))
                Positioned(
                  top: compact ? 8 : 10,
                  left: compact ? 8 : 10,
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(999),
                    child: BackdropFilter(
                      filter: OsmiumGlass.filter(14, saturation: 1.4),
                      child: Container(
                        padding: EdgeInsets.symmetric(
                          horizontal: compact ? 7 : 9,
                          vertical: compact ? 4 : 5,
                        ),
                        decoration: BoxDecoration(
                          color: Colors.black.withValues(alpha: 0.52),
                          borderRadius: BorderRadius.circular(999),
                          border: Border.all(
                            color: Colors.white.withValues(alpha: 0.18),
                            width: 0.7,
                          ),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            if (liveScreenLocked)
                              const Icon(
                                Icons.lock_rounded,
                                size: 11.5,
                                color: Color(0xFFFBBF24),
                              )
                            else
                              Container(
                                width: 6.5,
                                height: 6.5,
                                decoration: const BoxDecoration(
                                  shape: BoxShape.circle,
                                  color: Color(0xFF10B981),
                                ),
                              ),
                            const SizedBox(width: 5),
                            Text(
                              liveScreenLocked ? '锁屏' : '实时画面',
                              style: TextStyle(
                                fontFamily: OsmiumTheme.fontFamily,
                                fontSize: compact ? 10.5 : 11,
                                fontWeight: FontWeight.w600,
                                color: Colors.white,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              if (showWakeBtn ||
                  showOnlinePowerBtns ||
                  (online && device.isComputerDevice && routeBadge != null))
                Positioned(
                  top: compact ? 8 : 10,
                  right: compact ? 8 : 10,
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (online &&
                          device.isComputerDevice &&
                          routeBadge != null) ...[
                        _CardRouteBadge(badge: routeBadge!, compact: compact),
                        if (showOnlinePowerBtns)
                          SizedBox(width: compact ? 5 : 6),
                      ],
                      if (showWakeBtn)
                        _CardPowerButton(
                          icon: Icons.power_settings_new_rounded,
                          label: '开机',
                          compact: compact,
                          large: ui.isLargeUi,
                          isDark: isDark,
                          accent: true,
                          danger: false,
                          enabled: !powerBusy,
                          onTap: () => onPowerAction('wake'),
                        ),
                      if (showOnlinePowerBtns) ...[
                        _CardPowerButton(
                          icon: Icons.restart_alt_rounded,
                          label: '重启',
                          compact: compact,
                          large: ui.isLargeUi,
                          isDark: isDark,
                          accent: false,
                          danger: false,
                          enabled: !powerBusy,
                          onTap: () => onPowerAction('restart'),
                        ),
                        SizedBox(width: compact ? 5 : 8),
                        _CardPowerButton(
                          icon: Icons.power_settings_new_rounded,
                          label: '关机',
                          compact: compact,
                          large: ui.isLargeUi,
                          isDark: isDark,
                          accent: false,
                          danger: true,
                          enabled: !powerBusy,
                          onTap: () => onPowerAction('shutdown'),
                        ),
                      ],
                    ],
                  ),
                ),
              Positioned(
                left: 0,
                right: 0,
                bottom: 0,
                child: ClipRect(
                  child: BackdropFilter(
                    filter: OsmiumGlass.filter(
                      18,
                      saturation: online ? 1.6 : 1.0,
                    ),
                    child: Container(
                      padding: compact
                          ? const EdgeInsets.fromLTRB(12, 9, 4, 10)
                          : const EdgeInsets.fromLTRB(16, 11, 6, 12),
                      decoration: BoxDecoration(
                        gradient: LinearGradient(
                          begin: Alignment.topCenter,
                          end: Alignment.bottomCenter,
                          colors: [
                            online
                                ? OsmiumColors.frostedOverlay(isDark)
                                : OsmiumColors.frostedOverlayOffline(isDark),
                            online
                                ? OsmiumColors.frostedOverlayBottom(isDark)
                                : OsmiumColors.frostedOverlayOfflineBottom(
                                    isDark,
                                  ),
                          ],
                        ),
                        border: Border(
                          top: BorderSide(
                            color: OsmiumColors.frostedDivider(isDark),
                            width: 0.8,
                          ),
                        ),
                      ),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Row(
                            children: [
                              Expanded(
                                child: Column(
                                  mainAxisSize: MainAxisSize.min,
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      device.displayName,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontFamily: OsmiumTheme.fontFamily,
                                        fontSize: compact
                                            ? 14
                                            : (ui.isLargeUi ? 17.5 : 16),
                                        fontWeight: FontWeight.w600,
                                        height: 1.25,
                                        color: online
                                            ? colors.onSurface
                                            : colors.onSurface.withValues(
                                                alpha: isDark ? 0.56 : 0.52,
                                              ),
                                      ),
                                    ),
                                    const SizedBox(height: 3),
                                    Text(
                                      subtitle,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: OsmiumTheme.monoStyle(
                                        fontSize: compact
                                            ? 11
                                            : (ui.isLargeUi ? 13.5 : 12.5),
                                        color: online
                                            ? colors.onSurfaceVariantSummary
                                            : colors.onSurfaceVariantSummary
                                                  .withValues(alpha: 0.78),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                              MiuixIconButton(
                                onPressed: onMore,
                                minWidth: ui.isLargeUi ? 44 : 36,
                                minHeight: ui.isLargeUi ? 44 : 36,
                                child: Icon(
                                  Icons.more_horiz_rounded,
                                  size: ui.isLargeUi ? 24 : 20,
                                  color: online
                                      ? colors.onSurfaceVariantSummary
                                      : colors.onSurfaceVariantSummary
                                            .withValues(alpha: 0.80),
                                  semanticLabel: '更多',
                                ),
                              ),
                            ],
                          ),
                          if (showQuickDock) ...[
                            SizedBox(
                              height: compact ? 7 : (ui.isLargeUi ? 11 : 9),
                            ),
                            Padding(
                              padding: EdgeInsets.only(right: compact ? 8 : 10),
                              child: Row(
                                children: [
                                  Expanded(
                                    flex: compact ? 3 : 4,
                                    child: _CardDockChip(
                                      icon: device.isComputerDevice
                                          ? Icons.desktop_windows_rounded
                                          : (device.osVersion
                                                    .toLowerCase()
                                                    .contains('ipad')
                                                ? Icons.tablet_mac_rounded
                                                : Icons.smartphone_rounded),
                                      label: selfAccountControlling
                                          ? '接管画面'
                                          : (device.isComputerDevice
                                                ? '进入桌面'
                                                : (device.osVersion
                                                          .toLowerCase()
                                                          .contains('ipad')
                                                      ? '控制 iPad'
                                                      : '控制设备')),
                                      compact: compact,
                                      ui: ui,
                                      primary: true,
                                      isDark: isDark,
                                      onTap: onConnect,
                                    ),
                                  ),
                                  if (device.isComputerDevice) ...[
                                    SizedBox(width: compact ? 5 : 8),
                                    Expanded(
                                      flex: compact ? 3 : 4,
                                      child: _CardDockChip(
                                        icon: Icons.folder_copy_outlined,
                                        label: compact ? '传文件' : '文件传输',
                                        compact: compact,
                                        ui: ui,
                                        isDark: isDark,
                                        onTap: onFileTransfer,
                                      ),
                                    ),
                                    if (!compact && onAgentMonitor != null) ...[
                                      const SizedBox(width: 8),
                                      Expanded(
                                        flex: 3,
                                        child: _CardDockChip(
                                          icon: Icons.smart_toy_outlined,
                                          label: 'AI Agent',
                                          compact: false,
                                          ui: ui,
                                          isDark: isDark,
                                          onTap: onAgentMonitor!,
                                        ),
                                      ),
                                    ],
                                  ] else ...[
                                    SizedBox(width: compact ? 5 : 8),
                                    Expanded(
                                      flex: 3,
                                      child: _CardDockChip(
                                        icon: Icons.visibility_outlined,
                                        label: '观看',
                                        compact: compact,
                                        ui: ui,
                                        isDark: isDark,
                                        onTap: onViewOnly,
                                      ),
                                    ),
                                  ],
                                ],
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _CardDockChip extends StatelessWidget {
  const _CardDockChip({
    required this.icon,
    required this.label,
    required this.compact,
    required this.ui,
    required this.isDark,
    required this.onTap,
    this.primary = false,
  });

  final IconData icon;
  final String label;
  final bool compact;
  final DeviceUiMetrics ui;
  final bool isDark;
  final VoidCallback onTap;
  final bool primary;

  @override
  Widget build(BuildContext context) {
    final colors = MiuixTheme.of(context).colors;
    final fg = primary ? Colors.white : colors.onSurface;
    final bg = primary
        ? colors.primary
        : (isDark
              ? Colors.white.withValues(alpha: 0.12)
              : Colors.black.withValues(alpha: 0.07));
    final h = compact ? 29.0 : ui.cardActionHeight;
    final iconSize = compact ? 13.0 : ui.cardActionIconSize;
    final fontSize = compact ? 11.0 : ui.cardActionFontSize;
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: Container(
        height: h,
        decoration: BoxDecoration(
          color: bg,
          borderRadius: BorderRadius.circular(ui.isLargeUi ? 11 : 9),
        ),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(icon, size: iconSize, color: fg),
            SizedBox(width: ui.isLargeUi ? 6 : 4),
            Flexible(
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontFamily: OsmiumTheme.fontFamily,
                  fontSize: fontSize,
                  fontWeight: FontWeight.w600,
                  color: fg,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _CardPowerButton extends StatelessWidget {
  const _CardPowerButton({
    required this.icon,
    required this.label,
    required this.compact,
    this.large = false,
    required this.isDark,
    required this.accent,
    required this.danger,
    required this.enabled,
    required this.onTap,
  });

  final IconData icon;
  final String label;
  final bool compact;
  final bool large;
  final bool isDark;
  final bool accent;
  final bool danger;
  final bool enabled;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colors = MiuixTheme.of(context).colors;
    final Color fg = danger
        ? OsmiumColors.dangerFg(isDark)
        : (accent ? colors.primary : colors.onSurface);
    final Color effectiveFg = enabled ? fg : fg.withValues(alpha: 0.45);
    final Color bg = isDark
        ? Colors.black.withValues(alpha: 0.46)
        : Colors.white.withValues(alpha: 0.82);
    final Color border = isDark
        ? Colors.white.withValues(alpha: 0.16)
        : Colors.black.withValues(alpha: 0.08);
    final radius = BorderRadius.circular(999);

    return ClipRRect(
      borderRadius: radius,
      child: BackdropFilter(
        filter: OsmiumGlass.filter(16, saturation: 1.4),
        child: MiuixPressable(
          onPressed: enabled ? onTap : null,
          borderRadius: radius,
          feedbackType: MiuixPressFeedbackType.sink,
          sinkAmount: 0.94,
          child: Container(
            padding: compact
                ? const EdgeInsets.symmetric(horizontal: 8, vertical: 5)
                : (large
                      ? const EdgeInsets.symmetric(horizontal: 13, vertical: 8)
                      : const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 6,
                        )),
            decoration: BoxDecoration(
              color: bg,
              borderRadius: radius,
              border: Border.all(color: border, width: 0.75),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  icon,
                  size: compact ? 13.5 : (large ? 16.5 : 14.5),
                  color: effectiveFg,
                ),
                const SizedBox(width: 5),
                Text(
                  label,
                  style: TextStyle(
                    fontFamily: OsmiumTheme.fontFamily,
                    fontSize: compact ? 11.5 : (large ? 13 : 12),
                    fontWeight: FontWeight.w600,
                    height: 1.1,
                    color: effectiveFg,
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

/// Quiet skeleton card shown on the very first device load.
class _DevicePlaceholder extends StatefulWidget {
  const _DevicePlaceholder({required this.index});

  final int index;

  @override
  State<_DevicePlaceholder> createState() => _DevicePlaceholderState();
}

class _DevicePlaceholderState extends State<_DevicePlaceholder>
    with SingleTickerProviderStateMixin {
  late final AnimationController _breath = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1500),
    value: 0.5 + widget.index * 0.18,
  );

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (OsmiumMotion.reduced(context)) {
      _breath.value = 0.62;
    } else if (!_breath.isAnimating) {
      _breath.repeat(reverse: true, min: 0.35, max: 0.72);
    }
  }

  @override
  void dispose() {
    _breath.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final colors = MiuixTheme.of(context).colors;
    final base = colors.onSurface.withValues(alpha: 0.06);
    final strong = colors.onSurface.withValues(alpha: 0.10);

    return RepaintBoundary(
      child: OsmiumSurfaceCard(
        child: FadeTransition(
          opacity: _breath,
          child: SizedBox(
            height: 202,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Expanded(child: ColoredBox(color: strong)),
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Container(
                        width: 132,
                        height: 14,
                        decoration: BoxDecoration(
                          color: base,
                          borderRadius: BorderRadius.circular(6),
                        ),
                      ),
                      const SizedBox(height: 8),
                      Container(
                        width: 96,
                        height: 11,
                        decoration: BoxDecoration(
                          color: base,
                          borderRadius: BorderRadius.circular(6),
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

class _UnloggedHeroCard extends StatelessWidget {
  const _UnloggedHeroCard({required this.onLogin});

  final VoidCallback onLogin;

  @override
  Widget build(BuildContext context) {
    final theme = MiuixTheme.of(context);
    final isDark = theme.brightness == Brightness.dark;

    return OsmiumSurfaceCard(
      onPressed: onLogin,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SizedBox(
            height: 156,
            child: Stack(
              fit: StackFit.expand,
              children: [
                OsmiumWaveBackdrop(isDark: isDark),
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 20, 20, 18),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisAlignment: MainAxisAlignment.end,
                    children: [
                      Container(
                        width: 48,
                        height: 48,
                        padding: const EdgeInsets.all(6),
                        decoration: ShapeDecoration(
                          color: Colors.white.withValues(alpha: 0.22),
                          shape: MiuixSquircleBorder(cornerRadius: 15),
                        ),
                        child: ClipRRect(
                          borderRadius: BorderRadius.circular(11),
                          child: Image.asset(
                            'assets/images/osmium_logo.png',
                            fit: BoxFit.cover,
                          ),
                        ),
                      ),
                      const SizedBox(height: 12),
                      const Text(
                        'Osmium',
                        style: TextStyle(
                          fontFamily: OsmiumTheme.fontFamily,
                          fontSize: 22,
                          fontWeight: FontWeight.w700,
                          height: 1.15,
                          color: Colors.white,
                          shadows: [
                            Shadow(
                              color: Color(0x45000000),
                              blurRadius: 8,
                              offset: Offset(0, 1),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.all(14),
            child: SizedBox(
              width: double.infinity,
              child: MiuixTextButton(
                context.tr('登录账号'),
                onPressed: onLogin,
                colors: MiuixButtonDefaults.buttonColorsPrimary(context),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _EmptyDevicesCard extends StatelessWidget {
  const _EmptyDevicesCard({required this.onOpenConnect});

  final VoidCallback onOpenConnect;

  @override
  Widget build(BuildContext context) {
    final theme = MiuixTheme.of(context);
    final colors = theme.colors;

    return OsmiumSurfaceCard(
      padding: const EdgeInsets.fromLTRB(20, 32, 20, 24),
      child: Column(
        children: [
          OsmiumIconTile(
            icon: Icons.desktop_windows_rounded,
            size: 56,
            radius: 18,
            background: colors.secondaryContainer,
            foreground: colors.onSecondaryContainer,
          ),
          const SizedBox(height: 14),
          MiuixText(context.tr('暂无设备'), style: theme.textStyles.headline1),
          const SizedBox(height: 18),
          SizedBox(
            width: double.infinity,
            child: MiuixTextButton(
              context.tr('通过设备码连接'),
              onPressed: onOpenConnect,
              colors: MiuixButtonDefaults.buttonColorsPrimary(context),
            ),
          ),
        ],
      ),
    );
  }
}

class _NoMatchCard extends StatelessWidget {
  const _NoMatchCard({required this.onReset});

  final VoidCallback onReset;

  @override
  Widget build(BuildContext context) {
    final theme = MiuixTheme.of(context);

    return OsmiumSurfaceCard(
      padding: const EdgeInsets.fromLTRB(20, 28, 20, 22),
      child: Column(
        children: [
          MiuixText(context.tr('无匹配设备'), style: theme.textStyles.headline2),
          const SizedBox(height: 14),
          MiuixTextButton(context.tr('重置筛选'), onPressed: onReset),
        ],
      ),
    );
  }
}

class _CardRouteBadge extends StatelessWidget {
  const _CardRouteBadge({required this.badge, required this.compact});

  final PeerRouteBadge badge;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final dotColor = switch (badge.routeCode) {
      1 => const Color(0xFF22C55E), // LAN green
      2 => const Color(0xFF14B8A6), // IPv6 teal
      4 => const Color(0xFFF59E0B), // Relay amber
      5 => const Color(0xFF38BDF8), // Tailscale cyan
      _ => const Color(0xFF60A5FA), // P2P blue
    };
    final shortLabel = compact
        ? switch (badge.routeCode) {
            1 => 'LAN',
            2 => 'IPv6',
            4 => '中继',
            5 => 'TS',
            _ => 'P2P',
          }
        : badge.label;

    return ClipRRect(
      borderRadius: BorderRadius.circular(999),
      child: BackdropFilter(
        filter: OsmiumGlass.filter(14, saturation: 1.4),
        child: Container(
          padding: EdgeInsets.symmetric(
            horizontal: compact ? 7 : 9,
            vertical: compact ? 4 : 5,
          ),
          decoration: BoxDecoration(
            color: Colors.black.withValues(alpha: 0.56),
            borderRadius: BorderRadius.circular(999),
            border: Border.all(
              color: dotColor.withValues(alpha: 0.55),
              width: 0.8,
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 6,
                height: 6,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: dotColor,
                ),
              ),
              const SizedBox(width: 5),
              Text(
                shortLabel,
                style: TextStyle(
                  fontFamily: OsmiumTheme.fontFamily,
                  fontSize: compact ? 10 : 11,
                  fontWeight: FontWeight.w600,
                  color: Colors.white,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
