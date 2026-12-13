import 'dart:async';
import 'dart:io';
import 'dart:ui' show AppExitResponse;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_miuix/miuix.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';
import 'package:permission_handler/permission_handler.dart';

import '../../core/layout/device_form_factor.dart';
import '../../core/models/account_models.dart';
import '../../core/models/device_identity.dart';
import '../../core/models/file_browser_sorter.dart';
import '../../core/models/osmium_settings.dart';
import '../../core/theme/osmium_motion.dart';
import '../../core/theme/osmium_theme.dart';
import '../../core/utils/platform_info.dart';
import '../../services/session/aux_channel.dart';
import '../../services/session/remote_session_controller.dart';
import '../../services/storage/storage_manager_service.dart';
import '../../state/app_controller.dart';
import '../shared/home_widgets.dart';
import '../storage/storage_manager_page.dart';

/// Standalone multi-threaded file & folder transfer window for Mobile,
/// mirroring the Windows dual-pane `FileTransferWindow` experience.
class StandaloneFileTransferPage extends ConsumerStatefulWidget {
  const StandaloneFileTransferPage({
    super.key,
    required this.device,
    this.initialSendPaths,
    this.backgroundGraceDuration = const Duration(seconds: 15),
    this.backgroundTransferPollInterval = const Duration(seconds: 2),
    @visibleForTesting this.sessionControllerForTest,
  });

  final AccountDeviceDto device;
  final List<String>? initialSendPaths;
  final Duration backgroundGraceDuration;
  final Duration backgroundTransferPollInterval;
  @visibleForTesting
  final RemoteSessionController? sessionControllerForTest;

  @override
  ConsumerState<StandaloneFileTransferPage> createState() =>
      _StandaloneFileTransferPageState();
}

class _StandaloneFileTransferPageState
    extends ConsumerState<StandaloneFileTransferPage>
    with WidgetsBindingObserver {
  RemoteSessionController? _controller;
  int _tabIndex = 0; // 0 = Remote PC, 1 = Phone, 2 = Transfers
  bool _tabletTransfersExpanded = false;
  bool _initialSendTriggered = false;
  bool _exiting = false;
  bool _inBackground = false;
  Timer? _backgroundGraceTimer;
  Timer? _bgTransferWatchTimer;
  StreamSubscription<String>? _lifecycleSub;
  AppLifecycleListener? _appLifecycleListener;

  // Remote PC browser state
  String _remotePath = '';
  String _remoteParent = '';
  String _remoteHostName = '';
  List<RemoteFsEntry> _remoteEntries = const [];
  FileSortState _remoteSort = const FileSortState();
  final Set<String> _selectedRemotePaths = <String>{};
  String? _focusedRemotePath;
  bool _remoteLoading = false;
  String? _remoteError;
  bool _initialRemoteLoaded = false;

  // Local device browser state
  String _localPath = PlatformInfo.isAndroid ? '/storage/emulated/0/Download' : '';
  String _localMinRoot = PlatformInfo.isAndroid ? '/storage/emulated/0' : '';
  List<LocalFsItem> _localEntries = const [];
  FileSortState _localSort = const FileSortState();
  final Set<String> _selectedLocalPaths = <String>{};
  String? _focusedLocalPath;
  bool _localLoading = false;
  String? _localError;

  // Remote file double-tap auto-open tracking (groupId -> expected local path)
  final Map<String, String> _pendingAutoOpenGroups = <String, String>{};
  final Set<String> _openedAutoGroups = <String>{};
  final Set<String> _refreshedCompletedGroups = <String>{};

  // New folder dialog state
  bool _mkdirDialogVisible = false;
  final TextEditingController _mkdirCtrl = TextEditingController();

  String? _bannerToast;
  Timer? _toastTimer;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _appLifecycleListener = AppLifecycleListener(
      onExitRequested: _onExitRequested,
    );
    _lifecycleSub = ref
        .read(platformBridgeProvider)
        .lifecycleEvents
        .listen(_onNativeLifecycleEvent);
    if (widget.initialSendPaths != null &&
        widget.initialSendPaths!.isNotEmpty) {
      _tabIndex = 2;
      _tabletTransfersExpanded = true;
    }
    _startConnection();
    unawaited(_initLocalDirectory());
  }

  bool get _hasLiveConnection {
    final p = _controller?.phase ?? SessionPhase.idle;
    return p != SessionPhase.idle &&
        p != SessionPhase.ended &&
        p != SessionPhase.failed;
  }

  Future<AppExitResponse> _onExitRequested() async {
    _cancelBackgroundTimers();
    final ctrl = _controller;
    if (ctrl != null) {
      await ctrl.disconnect(
        notifySignaling: true,
        resetState: false,
        reason: '应用退出',
      );
    }
    return AppExitResponse.exit;
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    switch (state) {
      case AppLifecycleState.inactive:
      case AppLifecycleState.hidden:
        break;
      case AppLifecycleState.paused:
        _handleEnterBackground();
        break;
      case AppLifecycleState.resumed:
        _handleResumeForeground();
        break;
      case AppLifecycleState.detached:
        unawaited(_exitPage(reason: '应用退出', immediateRouteRemove: true));
        break;
    }
  }

  void _onNativeLifecycleEvent(String event) {
    if (!mounted || _exiting) return;
    switch (event) {
      case 'task_removed':
      case 'app_terminating':
        unawaited(_exitPage(reason: '应用退出', immediateRouteRemove: true));
        break;
      case 'background_expiring':
        unawaited(
          _exitPage(
            reason: '系统后台挂起前断开',
            notifyTitle: '已自动断开文件传输连接',
            notifyBody:
                '系统即将挂起后台任务，已自动断开与 ${widget.device.displayName} 的文件通道',
            immediateRouteRemove: true,
          ),
        );
        break;
      case 'app_backgrounded':
        _handleEnterBackground();
        break;
      case 'app_foregrounded':
        _handleResumeForeground();
        break;
    }
  }

  void _cancelBackgroundTimers() {
    _backgroundGraceTimer?.cancel();
    _backgroundGraceTimer = null;
    _bgTransferWatchTimer?.cancel();
    _bgTransferWatchTimer = null;
  }

  void _handleEnterBackground() {
    if (_exiting || _inBackground) return;
    _inBackground = true;
    final ctrl = _controller;
    if (ctrl == null || !_hasLiveConnection) return;

    final active = ctrl.activeDirectTransferCount;
    if (active > 0) {
      if (PlatformInfo.isAndroid) {
        unawaited(
          ref
              .read(platformBridgeProvider)
              .showSessionStatusNotification(
                title: '正在后台传输文件（$active 项）',
                body:
                    '传输完成后将按断连策略自动释放与 ${widget.device.displayName} 的连接',
                ongoing: true,
              ),
        );
      }
      _bgTransferWatchTimer?.cancel();
      _bgTransferWatchTimer = Timer.periodic(
        widget.backgroundTransferPollInterval,
        (_) => _checkBackgroundTransferIdle(),
      );
    } else {
      _applyIdleBackgroundPolicy(finishedTransfer: false);
    }
  }

  void _checkBackgroundTransferIdle() {
    if (!_inBackground || _exiting || !mounted) {
      _bgTransferWatchTimer?.cancel();
      _bgTransferWatchTimer = null;
      return;
    }
    final ctrl = _controller;
    if (ctrl == null || !_hasLiveConnection) {
      _bgTransferWatchTimer?.cancel();
      _bgTransferWatchTimer = null;
      return;
    }
    if (ctrl.activeDirectTransferCount == 0) {
      _bgTransferWatchTimer?.cancel();
      _bgTransferWatchTimer = null;
      _applyIdleBackgroundPolicy(finishedTransfer: true);
    }
  }

  void _applyIdleBackgroundPolicy({required bool finishedTransfer}) {
    if (!_inBackground || _exiting || !mounted || !_hasLiveConnection) return;
    final policy = ref
        .read(appControllerProvider)
        .settings
        .backgroundSessionPolicy;
    final bridge = ref.read(platformBridgeProvider);
    final devName = widget.device.displayName;

    switch (policy) {
      case BackgroundSessionPolicy.immediate:
        unawaited(
          _exitPage(
            reason: '退回桌面自动断开',
            notifyTitle: finishedTransfer ? '文件传输完成并已断开' : '已断开文件传输连接',
            notifyBody: '已自动释放与 $devName 的文件通道连接',
          ),
        );
        break;
      case BackgroundSessionPolicy.grace15s:
        if (PlatformInfo.isAndroid) {
          final secs = widget.backgroundGraceDuration.inSeconds.clamp(1, 300);
          unawaited(
            bridge.showSessionStatusNotification(
              title: finishedTransfer ? '文件传输已完成' : '文件传输通道后台空闲中',
              body: '$secs 秒后将自动断开与 $devName 的连接',
              ongoing: true,
            ),
          );
        }
        _backgroundGraceTimer?.cancel();
        _backgroundGraceTimer = Timer(widget.backgroundGraceDuration, () {
          if (!_inBackground || _exiting || !mounted) return;
          final ctrl = _controller;
          if (ctrl == null || !_hasLiveConnection) {
            unawaited(bridge.cancelSessionStatusNotification());
            return;
          }
          if (ctrl.activeDirectTransferCount > 0) {
            // A transfer resumed before grace expired; resume watching it.
            _bgTransferWatchTimer?.cancel();
            _bgTransferWatchTimer = Timer.periodic(
              widget.backgroundTransferPollInterval,
              (_) => _checkBackgroundTransferIdle(),
            );
            return;
          }
          unawaited(
            _exitPage(
              reason: '退回桌面超时自动断开',
              notifyTitle: finishedTransfer ? '文件传输完成并已断开' : '已自动断开文件传输连接',
              notifyBody: '后台空闲超时，已彻底释放与 $devName 的连接',
            ),
          );
        });
        break;
      case BackgroundSessionPolicy.keepAlive:
        if (PlatformInfo.isAndroid) {
          unawaited(
            bridge.showSessionStatusNotification(
              title: finishedTransfer ? '文件传输已完成（后台保持中）' : '文件传输通道后台保持中',
              body: '已连接 $devName · 划掉应用将立即断开',
              ongoing: true,
            ),
          );
        }
        break;
    }
  }

  void _handleResumeForeground() {
    if (!_inBackground) return;
    _inBackground = false;
    _cancelBackgroundTimers();
    unawaited(
      ref.read(platformBridgeProvider).cancelSessionStatusNotification(),
    );
  }

  Future<void> _exitPage({
    String reason = '用户主动断开',
    String? notifyTitle,
    String? notifyBody,
    bool immediateRouteRemove = false,
  }) async {
    if (_exiting) return;
    _exiting = true;
    _cancelBackgroundTimers();
    final bridge = ref.read(platformBridgeProvider);
    if (notifyTitle != null && notifyBody != null) {
      unawaited(
        bridge.showSessionStatusNotification(
          title: notifyTitle,
          body: notifyBody,
          ongoing: false,
        ),
      );
    } else {
      unawaited(bridge.cancelSessionStatusNotification());
    }
    final ctrl = _controller;
    if (ctrl != null) {
      await ctrl.disconnect(
        notifySignaling: true,
        resetState: false,
        reason: reason,
      );
    }
    if (mounted) {
      final nav = Navigator.of(context);
      final myRoute = ModalRoute.of(context);
      if (myRoute != null &&
          myRoute.isActive &&
          (_inBackground || immediateRouteRemove || !myRoute.isCurrent) &&
          nav.canPop()) {
        nav.removeRoute(myRoute);
      } else if (nav.canPop()) {
        nav.pop();
      }
    }
  }

  Future<String> _resolveDefaultLocalDir() async {
    if (PlatformInfo.isIOS) {
      var dl = PlatformInfo.defaultDownloadDir;
      var docs = PlatformInfo.documentsDir;
      if (docs.isEmpty || dl.isEmpty) {
        try {
          final appDoc = await getApplicationDocumentsDirectory();
          docs = appDoc.path;
          dl = '${appDoc.path}/OsmiumReceived';
        } catch (_) {}
      }
      if (docs.isNotEmpty) _localMinRoot = docs;
      if (dl.isNotEmpty) {
        try {
          final dir = Directory(dl);
          if (!dir.existsSync()) dir.createSync(recursive: true);
        } catch (_) {}
        return dl;
      }
      return docs;
    }
    if (PlatformInfo.isMacOS) {
      final home = PlatformInfo.homeDir;
      if (home.isNotEmpty) _localMinRoot = home;
      final dl = PlatformInfo.defaultDownloadDir;
      if (dl.isNotEmpty) {
        try {
          final dir = Directory(dl);
          if (!dir.existsSync()) dir.createSync(recursive: true);
        } catch (_) {}
        return dl;
      }
      try {
        final d = await getDownloadsDirectory();
        if (d != null) return d.path;
      } catch (_) {}
      return home;
    }
    _localMinRoot = '/storage/emulated/0';
    return '/storage/emulated/0/Download';
  }

  Future<void> _initLocalDirectory() async {
    final defaultDir = await _resolveDefaultLocalDir();
    final repo = ref.read(settingsRepositoryProvider);
    final saved = (await repo.loadLastLocalTransferPath()).trim();
    if (!mounted) return;
    final savedValid = saved.isNotEmpty &&
        Directory(saved).existsSync() &&
        (!PlatformInfo.isIOS ||
            (_localMinRoot.isNotEmpty && saved.startsWith(_localMinRoot)));
    if (savedValid) {
      await _loadLocalDirectory(saved, persistPath: false);
    } else if (defaultDir.isNotEmpty) {
      await _loadLocalDirectory(defaultDir, persistPath: false);
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _appLifecycleListener?.dispose();
    _appLifecycleListener = null;
    _cancelBackgroundTimers();
    unawaited(_lifecycleSub?.cancel());
    _lifecycleSub = null;
    _toastTimer?.cancel();
    _mkdirCtrl.dispose();
    final ctrl = _controller;
    _controller = null;
    if (ctrl != null) {
      ctrl.removeListener(_onControllerChanged);
      if (widget.sessionControllerForTest == null) {
        ctrl.dispose();
      }
    }
    super.dispose();
  }

  void _showBannerToast(String msg) {
    if (!mounted || msg.trim().isEmpty) return;
    _toastTimer?.cancel();
    setState(() => _bannerToast = msg);
    _toastTimer = Timer(const Duration(seconds: 3), () {
      if (mounted) setState(() => _bannerToast = null);
    });
  }

  void _startConnection() {
    final testCtrl = widget.sessionControllerForTest;
    if (testCtrl != null) {
      _controller?.removeListener(_onControllerChanged);
      testCtrl.addListener(_onControllerChanged);
      _controller = testCtrl;
      _initialRemoteLoaded = false;
      setState(() {});
      return;
    }
    final app = ref.read(appControllerProvider);
    final prev = _controller;
    if (prev != null) {
      prev.removeListener(_onControllerChanged);
      prev.dispose();
    }

    final ctrl = RemoteSessionController(
      engine: ref.read(osmiumEngineProvider),
      platformBridge: ref.read(platformBridgeProvider),
      signaling: app.signaling,
      initialSettings: app.settings,
      refreshAuthToken: app.refreshLtokenForRemoteConnect,
      onVerifiedRoute: (deviceId, routeLabel) {
        app.recordVerifiedRoute(deviceId, routeLabel);
      },
    );
    ctrl.addListener(_onControllerChanged);
    _controller = ctrl;
    _initialRemoteLoaded = false;

    final currentUid = app.account?.userId ?? '';
    final controlledByOther =
        widget.device.isBeingControlled &&
        widget.device.controllerUserId.isNotEmpty &&
        currentUid.isNotEmpty &&
        widget.device.controllerUserId.toLowerCase() !=
            currentUid.toLowerCase();

    unawaited(
      ctrl.connect(
        SessionConnectRequest(
          targetDeviceId: widget.device.deviceId,
          targetDeviceName: widget.device.displayName,
          sameAccount: true,
          viewOnly: false,
          fileTransferOnly: true,
          controlledByOtherAccount: controlledByOther,
        ),
        ltoken: app.accountService.currentLtoken,
      ),
    );
    setState(() {});
  }

  void _onControllerChanged() {
    if (!mounted) return;
    final ctrl = _controller;
    if (ctrl == null) return;
    final toast = ctrl.toastMessage;
    if (toast != null && toast.isNotEmpty) {
      ctrl.clearToast();
      _showBannerToast(toast);
    }
    if (ctrl.phase == SessionPhase.streaming && !_initialRemoteLoaded) {
      _initialRemoteLoaded = true;
      unawaited(_initRemoteDirectory());
      if (!_initialSendTriggered &&
          widget.initialSendPaths != null &&
          widget.initialSendPaths!.isNotEmpty) {
        _initialSendTriggered = true;
        unawaited(_triggerInitialSharedSend(widget.initialSendPaths!));
      }
    }
    _checkPendingAutoOpen(ctrl.directTransfers);
    setState(() {});
  }

  Future<void> _triggerInitialSharedSend(List<String> paths) async {
    final ctrl = _controller;
    if (ctrl == null || paths.isEmpty) return;
    final remoteDir = await ctrl.getRemoteDefaultDirectory();
    if (!mounted || _controller != ctrl) return;
    final gid = await ctrl.sendDirectPaths(
      paths,
      targetDirectory: remoteDir,
    );
    if (!mounted) return;
    if (gid != null) {
      final destHint = (remoteDir != null && remoteDir.isNotEmpty)
          ? remoteDir
          : '电脑默认接收目录';
      _showBannerToast('正在发送 ${paths.length} 个项目至 $destHint');
    } else {
      _showBannerToast('未找到可发送的共享文件');
    }
  }

  Future<void> _initRemoteDirectory() async {
    final repo = ref.read(settingsRepositoryProvider);
    final saved = (await repo.loadLastRemoteTransferPath(
      widget.device.deviceId,
    )).trim();
    if (!mounted) return;
    await _loadRemoteDirectory(
      saved,
      fallbackToRootOnFailure: saved.isNotEmpty,
      persistPath: false,
    );
  }

  void _checkPendingAutoOpen(List<DirectTransferSnapshot> items) {
    for (final snap in items) {
      if (snap.status == DirectTransferStatus.completed &&
          !snap.isOutgoing &&
          _refreshedCompletedGroups.add(snap.groupId)) {
        _tabletTransfersExpanded = true;
        if (mounted &&
            _localPath.isNotEmpty &&
            snap.savedPath != null &&
            snap.savedPath!.startsWith(_localPath)) {
          unawaited(_loadLocalDirectory(_localPath, persistPath: false));
        }
      }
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
            unawaited(_openLocalFile(path));
          }
        }
      } else if (snap.status == DirectTransferStatus.failed ||
          snap.status == DirectTransferStatus.cancelled ||
          snap.status == DirectTransferStatus.rejected) {
        _pendingAutoOpenGroups.remove(snap.groupId);
      }
    }
  }

  Future<void> _openLocalFile(String path) async {
    final ok = await ref.read(platformBridgeProvider).openLocalFile(path);
    if (!ok && mounted) {
      _showBannerToast(
        PlatformInfo.isIOS
            ? '无法直接预览该文件，可点「分享」用其他 App 打开或存到「文件」'
            : '无法打开文件，请确认已安装对应的查看应用',
      );
    }
  }

  Future<void> _shareLocalFile(String path) async {
    final ok = await ref.read(platformBridgeProvider).shareLocalFile(path);
    if (!ok && mounted) {
      _showBannerToast('无法调起系统分享面板');
    }
  }

  Future<void> _revealInFiles(String path) async {
    final ok = await ref.read(platformBridgeProvider).revealInFiles(path);
    if (!ok && mounted) {
      _showBannerToast(
        PlatformInfo.isIOS
            ? '请在系统「文件」App → ${PlatformInfo.isIPad ? "我的 iPad" : "我的 iPhone"} → Osmium Next 中查看'
            : '无法打开系统文件管理器',
      );
    }
  }

  Future<void> _saveMediaToPhotos(String path) async {
    final ok = await ref.read(platformBridgeProvider).saveToPhotos(path);
    if (mounted) {
      _showBannerToast(ok ? '已保存到系统相册' : '保存相册失败，请检查相册写入权限');
    }
  }

  Future<void> _openRemoteFile(RemoteFsEntry entry) async {
    final ctrl = _controller;
    if (ctrl == null || ctrl.phase != SessionPhase.streaming) return;
    try {
      final tmp = await getTemporaryDirectory();
      final devKey = DeviceIdentity.normalizeDeviceId(widget.device.deviceId);
      final hash = entry.fullPath.toLowerCase().hashCode.toUnsigned(32).toRadixString(16);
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
        await _openLocalFile(expectedFile.path);
        return;
      }
      _showBannerToast('正在下载并打开「${entry.name}」…');
      final res = await ctrl.requestRemotePull(
        [entry.fullPath],
        destDir: cacheDir.path,
      );
      if (!mounted) return;
      final gid = res?.groupId;
      if (res != null && res.ok && gid != null && gid.isNotEmpty) {
        _pendingAutoOpenGroups[gid] = expectedFile.path;
        _checkPendingAutoOpen(ctrl.directTransfers);
      } else {
        _showBannerToast(res?.error ?? '下载预览失败');
      }
    } catch (e) {
      if (mounted) _showBannerToast('打开远端文件失败: $e');
    }
  }

  Future<void> _loadRemoteDirectory(
    String path, {
    bool fallbackToRootOnFailure = false,
    bool persistPath = true,
  }) async {
    final ctrl = _controller;
    if (ctrl == null || ctrl.phase != SessionPhase.streaming) return;
    setState(() {
      _remoteLoading = true;
      _remoteError = null;
      _selectedRemotePaths.clear();
      _focusedRemotePath = null;
    });
    final res = await ctrl.listRemoteDirectory(path);
    if (!mounted) return;
    if (res == null || !res.ok) {
      if (fallbackToRootOnFailure && path.isNotEmpty) {
        unawaited(
          ref
              .read(settingsRepositoryProvider)
              .saveLastRemoteTransferPath(widget.device.deviceId, ''),
        );
        await _loadRemoteDirectory(
          '',
          fallbackToRootOnFailure: false,
          persistPath: false,
        );
        return;
      }
      setState(() {
        _remoteLoading = false;
        _remoteError = res?.error ?? '无法读取远程目录';
      });
      return;
    }
    setState(() {
      _remoteLoading = false;
      _remoteError = null;
      _remotePath = res.currentPath;
      _remoteParent = res.parentPath;
      if (res.hostName.isNotEmpty) _remoteHostName = res.hostName;
      _remoteEntries = FileBrowserSorter.sortRemoteEntries(
        res.entries,
        _remoteSort,
      );
    });
    if (persistPath) {
      unawaited(
        ref
            .read(settingsRepositoryProvider)
            .saveLastRemoteTransferPath(widget.device.deviceId, res.currentPath),
      );
    }
  }

  Future<void> _loadLocalDirectory(
    String path, {
    bool persistPath = true,
  }) async {
    setState(() {
      _localLoading = true;
      _localError = null;
      _selectedLocalPaths.clear();
      _focusedLocalPath = null;
    });
    try {
      if (Platform.isAndroid) {
        final storage = await Permission.manageExternalStorage.status;
        if (!storage.isGranted) {
          await Permission.storage.request();
        }
      }
      final dir = Directory(path);
      if (!await dir.exists()) {
        setState(() {
          _localLoading = false;
          _localPath = path;
          _localEntries = const [];
          _localError = '目录不存在或无权访问，可使用下方「从系统选择」发送任意文件';
        });
        return;
      }
      final raw = dir.listSync(followLinks: false);
      final items = FileBrowserSorter.sortLocalEntries(
        raw.map(LocalFsItem.fromEntity).toList(growable: false),
        _localSort,
      );
      if (!mounted) return;
      setState(() {
        _localLoading = false;
        _localPath = dir.path;
        _localEntries = items;
      });
      if (persistPath) {
        unawaited(
          ref
              .read(settingsRepositoryProvider)
              .saveLastLocalTransferPath(dir.path),
        );
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _localLoading = false;
        _localPath = path;
        _localEntries = const [];
        _localError = '无权直接枚举此目录（可使用「从系统选择文件/文件夹」绕过系统存储限制）';
      });
    }
  }

  Future<void> _downloadSelectedRemote() async {
    final ctrl = _controller;
    if (ctrl == null || _selectedRemotePaths.isEmpty) return;
    OsmiumHaptics.confirm();
    final paths = _selectedRemotePaths.toList(growable: false);
    setState(() => _selectedRemotePaths.clear());
    final res = await ctrl.requestRemotePull(paths);
    if (!mounted) return;
    if (res != null && res.ok) {
      _showBannerToast('已启动高速下载（共 ${paths.length} 项）');
      setState(() => _tabIndex = 2);
    } else {
      _showBannerToast(res?.error ?? '发起下载失败');
    }
  }

  Future<void> _uploadSelectedLocal() async {
    final ctrl = _controller;
    if (ctrl == null || _selectedLocalPaths.isEmpty) return;
    OsmiumHaptics.confirm();
    final paths = _selectedLocalPaths.toList(growable: false);
    setState(() => _selectedLocalPaths.clear());
    final targetDir = _remotePath.isNotEmpty ? _remotePath : null;
    final gid = await ctrl.sendDirectPaths(
      paths,
      targetDirectory: targetDir,
    );
    if (!mounted) return;
    if (gid != null) {
      setState(() => _tabIndex = 2);
    } else {
      _showBannerToast('发起上传失败，请检查文件读取权限');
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

  void _toggleLocalSort(FileSortColumn col) {
    OsmiumHaptics.selection();
    setState(() {
      _localSort = _localSort.toggle(col);
      _localEntries = FileBrowserSorter.sortLocalEntries(
        _localEntries,
        _localSort,
      );
    });
  }

  Future<void> _pickAndUploadPhotos() async {
    final ctrl = _controller;
    if (ctrl == null || ctrl.phase != SessionPhase.streaming) return;
    OsmiumHaptics.selection();
    final paths = await ref.read(platformBridgeProvider).pickPhotosMedia();
    if (paths.isEmpty || !mounted) return;
    final targetDir = _remotePath.isNotEmpty ? _remotePath : null;
    final gid = await ctrl.sendDirectPaths(
      paths,
      targetDirectory: targetDir,
    );
    if (!mounted) return;
    if (gid != null) {
      _showBannerToast('已加入 ${paths.length} 张相册媒体上传');
      setState(() => _tabIndex = 2);
    } else {
      _showBannerToast('发起相册上传失败，请检查相册权限');
    }
  }

  Future<void> _pickAndUploadFiles({required bool folder}) async {
    final ctrl = _controller;
    if (ctrl == null || ctrl.phase != SessionPhase.streaming) return;
    OsmiumHaptics.selection();
    List<String> paths = const [];
    if (folder) {
      final dir = await FilePicker.platform.getDirectoryPath();
      if (dir != null && dir.isNotEmpty) paths = [dir];
    } else {
      final res = await FilePicker.platform.pickFiles(allowMultiple: true);
      if (res != null && res.files.isNotEmpty) {
        paths = res.files
            .map((f) => f.path ?? '')
            .where((p) => p.isNotEmpty)
            .toList(growable: false);
      }
    }
    if (paths.isEmpty || !mounted) return;
    final targetDir = _remotePath.isNotEmpty ? _remotePath : null;
    final gid = await ctrl.sendDirectPaths(
      paths,
      targetDirectory: targetDir,
    );
    if (!mounted) return;
    if (gid != null) {
      setState(() => _tabIndex = 2);
    }
  }

  Future<void> _openStorageManager() async {
    OsmiumHaptics.selection();
    await Navigator.of(context).push<void>(
      MaterialPageRoute(builder: (_) => const StorageManagerPage()),
    );
    if (mounted && _localPath.isNotEmpty) {
      unawaited(_loadLocalDirectory(_localPath, persistPath: false));
    }
  }

  Future<void> _deleteSelectedLocal() async {
    if (_selectedLocalPaths.isEmpty) return;
    final targets = _selectedLocalPaths.toList(growable: false);
    OsmiumHaptics.confirm();
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('删除选中的 ${targets.length} 项本地文件？'),
        content: const Text('此操作将从本机永久删除所选文件或文件夹，不可撤销。'),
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

    final entries = targets
        .map(
          (p) => StorageEntry(
            path: p,
            name: p.replaceAll('\\', '/').split('/').last,
            sizeBytes: 0,
            modifiedUtcMs: 0,
            isDirectory: Directory(p).existsSync(),
            category: StorageEntryCategory.received,
            locationLabel: '本地文件',
          ),
        )
        .toList(growable: false);
    final res = await ref.read(storageManagerProvider).deleteEntries(entries);
    if (!mounted) return;
    setState(() => _selectedLocalPaths.clear());
    _showBannerToast(
      '已删除 ${res.deletedCount} 项，释放 ${StorageManagerService.formatBytes(res.freedBytes)}',
    );
    if (_localPath.isNotEmpty) {
      unawaited(_loadLocalDirectory(_localPath, persistPath: false));
    }
  }

  Future<void> _confirmCreateRemoteFolder() async {
    final name = _mkdirCtrl.text.trim();
    setState(() => _mkdirDialogVisible = false);
    _mkdirCtrl.clear();
    if (name.isEmpty || _remotePath.isEmpty) return;
    final ctrl = _controller;
    if (ctrl == null) return;
    final res = await ctrl.createRemoteDirectory(_remotePath, name);
    if (!mounted) return;
    if (res != null && res.ok) {
      _showBannerToast('已创建文件夹「$name」');
      await _loadRemoteDirectory(_remotePath);
    } else {
      _showBannerToast(res?.error ?? '新建文件夹失败');
    }
  }

  static String _formatBytes(int bytes) {
    if (bytes < 0) return '--';
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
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

  IconData _iconForRemoteEntry(RemoteFsEntry e) {
    switch (e.specialKind) {
      case 'drive':
        return Icons.storage_rounded;
      case 'desktop':
        return Icons.desktop_windows_rounded;
      case 'documents':
        return Icons.description_rounded;
      case 'downloads':
        return Icons.download_rounded;
      case 'pictures':
        return Icons.image_rounded;
      case 'videos':
        return Icons.movie_rounded;
      case 'music':
        return Icons.music_note_rounded;
      default:
        return e.isDirectory
            ? Icons.folder_rounded
            : Icons.insert_drive_file_outlined;
    }
  }

  Color _colorForRemoteEntry(RemoteFsEntry e, MiuixColors colors) {
    switch (e.specialKind) {
      case 'drive':
        return const Color(0xFF64748B);
      case 'desktop':
        return const Color(0xFF0EA5E9);
      case 'downloads':
        return const Color(0xFF10B981);
      case 'pictures':
        return const Color(0xFF3B82F6);
      case 'videos':
        return const Color(0xFF6366F1);
      case 'music':
        return const Color(0xFFEF4444);
      default:
        return e.isDirectory
            ? const Color(0xFFEAB308)
            : colors.onSurfaceVariantSummary;
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = MiuixTheme.of(context);
    final colors = theme.colors;
    final isDark = theme.brightness == Brightness.dark;
    final appSettings = ref.watch(
      appControllerProvider.select((app) => app.settings),
    );
    final layout = DeviceLayoutResolver.of(
      context,
      override: appSettings.formFactorOverride,
    );
    final ui = layout.ui;
    final useDualPane = layout.useTwoPaneDetail;
    final ctrl = _controller;
    final phase = ctrl?.phase ?? SessionPhase.idle;
    final connected = phase == SessionPhase.streaming;
    final transfers = ctrl?.directTransfers ?? const <DirectTransferSnapshot>[];
    final activeCount = transfers
        .where(
          (t) =>
              t.status == DirectTransferStatus.transferring ||
              t.status == DirectTransferStatus.queued ||
              t.status == DirectTransferStatus.paused,
        )
        .length;
    final routeLabel = ctrl?.diagnostics.selectedRoute ?? '';

    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) async {
        if (didPop) return;
        if (_mkdirDialogVisible) {
          setState(() => _mkdirDialogVisible = false);
          return;
        }
        await _exitPage();
      },
      child: MiuixScaffold(
      content: (_) {
        return Stack(
          children: [
            SafeArea(
              child: Column(
                children: [
                  _buildTopBar(
                    colors: colors,
                    isDark: isDark,
                    connected: connected,
                    routeLabel: routeLabel,
                    ui: ui,
                    useDualPane: useDualPane,
                    transferCount: transfers.length,
                    activeCount: activeCount,
                  ),
                  if (connected && !useDualPane)
                    _buildTabBar(
                      colors: colors,
                      isDark: isDark,
                      transferCount: transfers.length,
                      activeCount: activeCount,
                    ),
                  Expanded(
                    child: !connected
                        ? _buildConnectionState(
                            colors: colors,
                            isDark: isDark,
                            phase: phase,
                            statusText: ctrl?.statusText ?? '正在连接…',
                            errorMessage: ctrl?.errorMessage,
                          )
                        : useDualPane
                        ? Column(
                            key: const ValueKey<String>(
                              'standaloneFileTransferDualPane',
                            ),
                            children: [
                              Expanded(
                                child: Row(
                                  crossAxisAlignment:
                                      CrossAxisAlignment.stretch,
                                  children: [
                                    Expanded(
                                      child: Column(
                                        children: [
                                          _dualPaneHeader(
                                            colors: colors,
                                            icon: Icons.computer_rounded,
                                            title: '远程电脑',
                                          ),
                                          Expanded(
                                            child: _buildRemoteBrowserTab(
                                              colors,
                                              isDark,
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                    Container(
                                      width: 1,
                                      color: colors.outline.withValues(
                                        alpha: 0.28,
                                      ),
                                    ),
                                    Expanded(
                                      child: Column(
                                        children: [
                                          _dualPaneHeader(
                                            colors: colors,
                                            icon: PlatformInfo.isMacOS
                                                ? Icons.laptop_mac_rounded
                                                : Icons.tablet_mac_rounded,
                                            title: '${layout.deviceNoun}存储',
                                          ),
                                          Expanded(
                                            child: _buildLocalBrowserTab(
                                              colors,
                                              isDark,
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                              if (_tabletTransfersExpanded || activeCount > 0)
                                Container(
                                  height: 210,
                                  decoration: BoxDecoration(
                                    border: Border(
                                      top: BorderSide(
                                        color: colors.outline.withValues(
                                          alpha: 0.35,
                                        ),
                                      ),
                                    ),
                                  ),
                                  child: _buildTransfersTab(
                                    colors,
                                    isDark,
                                    transfers,
                                  ),
                                ),
                            ],
                          )
                        : IndexedStack(
                            index: _tabIndex,
                            children: [
                              _buildRemoteBrowserTab(colors, isDark),
                              _buildLocalBrowserTab(colors, isDark),
                              _buildTransfersTab(colors, isDark, transfers),
                            ],
                          ),
                  ),
                ],
              ),
            ),
            if (_bannerToast != null)
              Positioned(
                left: 20,
                right: 20,
                bottom: MediaQuery.paddingOf(context).bottom + 24,
                child: IgnorePointer(
                  child: Center(
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 16,
                        vertical: 10,
                      ),
                      decoration: BoxDecoration(
                        color: isDark
                            ? const Color(0xEE23272F)
                            : const Color(0xEE181C24),
                        borderRadius: BorderRadius.circular(14),
                        boxShadow: [
                          BoxShadow(
                            color: Colors.black.withValues(alpha: 0.24),
                            blurRadius: 16,
                            offset: const Offset(0, 6),
                          ),
                        ],
                      ),
                      child: Text(
                        _bannerToast!,
                        textAlign: TextAlign.center,
                        style: const TextStyle(
                          fontFamily: OsmiumTheme.fontFamily,
                          fontSize: 13,
                          fontWeight: FontWeight.w500,
                          color: Colors.white,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            MiuixOverlayDialog(
              show: _mkdirDialogVisible,
              title: '新建远程文件夹',
              onDismissRequest: () =>
                  setState(() => _mkdirDialogVisible = false),
              content: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  MiuixTextField(
                    cornerRadius: OsmiumFieldDefaults.cornerRadius,
                    insideMargin: OsmiumFieldDefaults.floatingMargin,
                    controller: _mkdirCtrl,
                    label: '文件夹名称',
                    singleLine: true,
                    autofocus: true,
                    onSubmitted: (_) => _confirmCreateRemoteFolder(),
                  ),
                  const SizedBox(height: 16),
                  Row(
                    children: [
                      Expanded(
                        child: MiuixTextButton(
                          '取消',
                          onPressed: () =>
                              setState(() => _mkdirDialogVisible = false),
                        ),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: MiuixTextButton(
                          '创建',
                          onPressed: _confirmCreateRemoteFolder,
                          colors: MiuixButtonDefaults.buttonColorsPrimary(
                            context,
                          ),
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ],
        );
      },
      ),
    );
  }

  Widget _dualPaneHeader({
    required MiuixColors colors,
    required IconData icon,
    required String title,
  }) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
      decoration: BoxDecoration(
        color: colors.surfaceContainer.withValues(alpha: 0.45),
        border: Border(
          bottom: BorderSide(color: colors.outline.withValues(alpha: 0.22)),
        ),
      ),
      child: Row(
        children: [
          Icon(icon, size: 18, color: colors.primary),
          const SizedBox(width: 8),
          Text(
            title,
            style: TextStyle(
              fontFamily: OsmiumTheme.fontFamily,
              fontSize: 14.5,
              fontWeight: FontWeight.w700,
              color: colors.onSurface,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildTopBar({
    required MiuixColors colors,
    required bool isDark,
    required bool connected,
    required String routeLabel,
    required DeviceUiMetrics ui,
    required bool useDualPane,
    required int transferCount,
    required int activeCount,
  }) {
    final hostTitle = _remoteHostName.isNotEmpty
        ? _remoteHostName
        : widget.device.displayName;
    final subtitle = connected
        ? '${routeLabel.isNotEmpty ? "$routeLabel · " : ""}高速多线程 · 无大小上限'
        : DeviceIdentity.formatDeviceId(widget.device.deviceId);
    final isLarge = ui.isLargeUi;

    return Container(
      padding: EdgeInsets.fromLTRB(
        isLarge ? 14 : 8,
        isLarge ? 10 : 8,
        isLarge ? 16 : 12,
        isLarge ? 10 : 8,
      ),
      decoration: BoxDecoration(
        border: Border(
          bottom: BorderSide(
            color: colors.outline.withValues(alpha: 0.45),
            width: 0.6,
          ),
        ),
      ),
      child: Row(
        children: [
          MiuixIconButton(
            onPressed: () => unawaited(_exitPage()),
            minWidth: ui.topBarButtonSize,
            minHeight: ui.topBarButtonSize,
            child: Icon(
              Icons.arrow_back_ios_new_rounded,
              size: isLarge ? 22 : 19,
              color: colors.onSurface,
            ),
          ),
          const SizedBox(width: 6),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Flexible(
                      child: Text(
                        '文件传输 · $hostTitle',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontFamily: OsmiumTheme.fontFamily,
                          fontSize: isLarge ? 18 : 16,
                          fontWeight: FontWeight.w600,
                          color: colors.onSurface,
                        ),
                      ),
                    ),
                    const SizedBox(width: 6),
                    Container(
                      width: 8,
                      height: 8,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: connected
                            ? const Color(0xFF10B981)
                            : colors.primary,
                      ),
                    ),
                  ],
                ),
                Text(
                  subtitle,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontFamily: OsmiumTheme.fontFamily,
                    fontSize: isLarge ? 13 : 11.5,
                    color: colors.onSurfaceVariantSummary,
                  ),
                ),
              ],
            ),
          ),
          if (connected && useDualPane) ...[
            _SmallPillBtn(
              icon: Icons.swap_vert_rounded,
              label: activeCount > 0
                  ? '传输中 ($activeCount)'
                  : '传输列表 ($transferCount)',
              colors: colors,
              accent: _tabletTransfersExpanded || activeCount > 0,
              onTap: () {
                OsmiumHaptics.selection();
                setState(
                  () => _tabletTransfersExpanded = !_tabletTransfersExpanded,
                );
              },
            ),
            const SizedBox(width: 8),
          ],
          if (connected)
            MiuixIconButton(
              onPressed: () {
                OsmiumHaptics.selection();
                if (useDualPane) {
                  unawaited(_loadRemoteDirectory(_remotePath));
                  unawaited(_loadLocalDirectory(_localPath));
                } else if (_tabIndex == 0) {
                  unawaited(_loadRemoteDirectory(_remotePath));
                } else if (_tabIndex == 1) {
                  unawaited(_loadLocalDirectory(_localPath));
                }
              },
              minWidth: ui.topBarButtonSize,
              minHeight: ui.topBarButtonSize,
              child: Icon(
                Icons.refresh_rounded,
                size: isLarge ? 23 : 20,
                color: colors.onSurface,
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildTabBar({
    required MiuixColors colors,
    required bool isDark,
    required int transferCount,
    required int activeCount,
  }) {
    Widget tabBtn(int index, IconData icon, String label, {int badge = 0}) {
      final selected = _tabIndex == index;
      return Expanded(
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () {
            OsmiumHaptics.selection();
            setState(() => _tabIndex = index);
          },
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 180),
            padding: const EdgeInsets.symmetric(vertical: 9),
            decoration: BoxDecoration(
              color: selected
                  ? colors.primary.withValues(alpha: isDark ? 0.22 : 0.13)
                  : Colors.transparent,
              borderRadius: BorderRadius.circular(11),
            ),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(
                  icon,
                  size: 16,
                  color: selected
                      ? colors.primary
                      : colors.onSurfaceVariantSummary,
                ),
                const SizedBox(width: 5),
                Text(
                  label,
                  style: TextStyle(
                    fontFamily: OsmiumTheme.fontFamily,
                    fontSize: 13,
                    fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                    color: selected
                        ? colors.primary
                        : colors.onSurfaceVariantSummary,
                  ),
                ),
                if (badge > 0) ...[
                  const SizedBox(width: 5),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 5,
                      vertical: 1,
                    ),
                    decoration: BoxDecoration(
                      color: activeCount > 0
                          ? colors.primary
                          : colors.onSurfaceVariantSummary.withValues(
                              alpha: 0.22,
                            ),
                      borderRadius: BorderRadius.circular(999),
                    ),
                    child: Text(
                      '$badge',
                      style: TextStyle(
                        fontFamily: OsmiumTheme.fontFamily,
                        fontSize: 10.5,
                        fontWeight: FontWeight.w700,
                        color: activeCount > 0
                            ? Colors.white
                            : colors.onSurface,
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      );
    }

    final deviceNoun = DeviceLayoutResolver.of(context).deviceNoun;
    final deviceIcon = PlatformInfo.isMacOS
        ? Icons.laptop_mac_rounded
        : (PlatformInfo.isIPad || DeviceLayoutResolver.of(context).isTablet)
        ? Icons.tablet_mac_rounded
        : Icons.smartphone_rounded;
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 6),
      child: Container(
        padding: const EdgeInsets.all(4),
        decoration: BoxDecoration(
          color: colors.surfaceContainer,
          borderRadius: BorderRadius.circular(14),
        ),
        child: Row(
          children: [
            tabBtn(0, Icons.computer_rounded, '远程电脑'),
            tabBtn(1, deviceIcon, '$deviceNoun文件'),
            tabBtn(
              2,
              Icons.swap_vert_rounded,
              '传输队列',
              badge: transferCount,
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildConnectionState({
    required MiuixColors colors,
    required bool isDark,
    required SessionPhase phase,
    required String statusText,
    required String? errorMessage,
  }) {
    final isFailed = phase == SessionPhase.failed || phase == SessionPhase.ended;
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 28),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              isFailed ? Icons.cloud_off_rounded : Icons.folder_shared_rounded,
              size: 46,
              color: isFailed ? OsmiumColors.dangerFg(isDark) : colors.primary,
            ),
            const SizedBox(height: 16),
            Text(
              widget.device.displayName,
              style: TextStyle(
                fontFamily: OsmiumTheme.fontFamily,
                fontSize: 18,
                fontWeight: FontWeight.w600,
                color: colors.onSurface,
              ),
            ),
            const SizedBox(height: 8),
            if (!isFailed) ...[
              const SizedBox(
                width: 24,
                height: 24,
                child: CircularProgressIndicator(strokeWidth: 2.4),
              ),
              const SizedBox(height: 12),
            ],
            Text(
              isFailed ? (errorMessage ?? statusText) : statusText,
              textAlign: TextAlign.center,
              style: TextStyle(
                fontFamily: OsmiumTheme.fontFamily,
                fontSize: 13.5,
                color: isFailed
                    ? OsmiumColors.dangerFg(isDark)
                    : colors.onSurfaceVariantSummary,
              ),
            ),
            const SizedBox(height: 20),
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                MiuixTextButton(
                  '返回',
                  onPressed: () => Navigator.of(context).pop(),
                ),
                if (isFailed) ...[
                  const SizedBox(width: 12),
                  MiuixTextButton(
                    '重新连接',
                    onPressed: _startConnection,
                    colors: MiuixButtonDefaults.buttonColorsPrimary(context),
                  ),
                ],
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildSortHeaderBar({
    required FileSortState state,
    required ValueChanged<FileSortColumn> onToggle,
    required MiuixColors colors,
    required String keyPrefix,
  }) {
    final cols = const [
      (FileSortColumn.name, '名称'),
      (FileSortColumn.modified, '修改日期'),
      (FileSortColumn.type, '类型'),
      (FileSortColumn.size, '大小'),
    ];
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 0, 12, 6),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
        decoration: BoxDecoration(
          color: colors.surfaceContainer.withValues(alpha: 0.7),
          borderRadius: BorderRadius.circular(10),
        ),
        child: Row(
          children: [
            for (final (col, label) in cols)
              Expanded(
                flex: col == FileSortColumn.name ? 3 : 2,
                child: GestureDetector(
                  key: ValueKey<String>('${keyPrefix}_sort_${col.name}'),
                  behavior: HitTestBehavior.opaque,
                  onTap: () => onToggle(col),
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 6,
                      vertical: 5,
                    ),
                    decoration: BoxDecoration(
                      color: state.column == col
                          ? colors.primary.withValues(alpha: 0.16)
                          : Colors.transparent,
                      borderRadius: BorderRadius.circular(7),
                    ),
                    alignment: col == FileSortColumn.size
                        ? Alignment.centerRight
                        : Alignment.centerLeft,
                    child: Text(
                      '$label${state.indicatorFor(col)}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontFamily: OsmiumTheme.fontFamily,
                        fontSize: 11.5,
                        fontWeight: state.column == col
                            ? FontWeight.w700
                            : FontWeight.w500,
                        color: state.column == col
                            ? colors.primary
                            : colors.onSurfaceVariantSummary,
                      ),
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildRemoteBrowserTab(MiuixColors colors, bool isDark) {
    final selectedCount = _selectedRemotePaths.length;
    return Column(
      children: [
        SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          padding: const EdgeInsets.fromLTRB(12, 4, 12, 6),
          child: Row(
            children: [
              _SmallPillBtn(
                icon: Icons.home_rounded,
                label: '此电脑',
                colors: colors,
                onTap: () => _loadRemoteDirectory(''),
              ),
              const SizedBox(width: 6),
              if (_remotePath.isNotEmpty) ...[
                _SmallPillBtn(
                  icon: Icons.arrow_upward_rounded,
                  label: '上级',
                  colors: colors,
                  onTap: () => _loadRemoteDirectory(_remoteParent),
                ),
                const SizedBox(width: 6),
                _SmallPillBtn(
                  icon: Icons.create_new_folder_outlined,
                  label: '新建',
                  colors: colors,
                  onTap: () => setState(() => _mkdirDialogVisible = true),
                ),
                const SizedBox(width: 6),
              ],
              _SmallPillBtn(
                key: const ValueKey<String>('standalone_upload_photos_btn'),
                icon: Icons.photo_library_rounded,
                label: '相册',
                accent: true,
                colors: colors,
                onTap: _pickAndUploadPhotos,
              ),
              const SizedBox(width: 6),
              _SmallPillBtn(
                icon: Icons.upload_file_rounded,
                label: '传文件',
                accent: true,
                colors: colors,
                onTap: () => _pickAndUploadFiles(folder: false),
              ),
              const SizedBox(width: 6),
              _SmallPillBtn(
                icon: Icons.drive_folder_upload_rounded,
                label: '传文件夹',
                accent: true,
                colors: colors,
                onTap: () => _pickAndUploadFiles(folder: true),
              ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(14, 0, 14, 6),
          child: Align(
            alignment: Alignment.centerLeft,
            child: Text(
              _remotePath.isEmpty ? '位置：此电脑（盘符与常用目录）' : '位置：$_remotePath',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: OsmiumTheme.monoStyle(
                fontSize: 11.5,
                color: colors.onSurfaceVariantSummary,
              ),
            ),
          ),
        ),
        _buildSortHeaderBar(
          state: _remoteSort,
          onToggle: _toggleRemoteSort,
          colors: colors,
          keyPrefix: 'remote',
        ),
        Expanded(
          child: _remoteLoading
              ? const Center(child: CircularProgressIndicator(strokeWidth: 2.4))
              : _remoteError != null
              ? Center(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        _remoteError!,
                        style: TextStyle(
                          fontFamily: OsmiumTheme.fontFamily,
                          color: OsmiumColors.dangerFg(isDark),
                        ),
                      ),
                      const SizedBox(height: 12),
                      MiuixTextButton(
                        '重试',
                        onPressed: () => _loadRemoteDirectory(_remotePath),
                      ),
                    ],
                  ),
                )
              : _remoteEntries.isEmpty
              ? Center(
                  child: Text(
                    '此文件夹为空',
                    style: TextStyle(
                      fontFamily: OsmiumTheme.fontFamily,
                      color: colors.onSurfaceVariantSummary,
                    ),
                  ),
                )
              : ListView.separated(
                  padding: const EdgeInsets.fromLTRB(12, 2, 12, 16),
                  itemCount: _remoteEntries.length,
                  separatorBuilder: (_, _) => const SizedBox(height: 6),
                  itemBuilder: (_, idx) {
                    final e = _remoteEntries[idx];
                    final selected = _selectedRemotePaths.contains(e.fullPath);
                    final focused = _focusedRemotePath == e.fullPath;
                    final canSelect = !e.isDrive;
                    return Material(
                      color: selected
                          ? colors.primary.withValues(
                              alpha: isDark ? 0.18 : 0.10,
                            )
                          : focused
                          ? colors.onSurface.withValues(
                              alpha: isDark ? 0.08 : 0.05,
                            )
                          : colors.surfaceContainer,
                      borderRadius: BorderRadius.circular(13),
                      child: Row(
                        children: [
                          if (canSelect)
                            GestureDetector(
                              behavior: HitTestBehavior.opaque,
                              onTap: () {
                                OsmiumHaptics.selection();
                                setState(() {
                                  if (selected) {
                                    _selectedRemotePaths.remove(e.fullPath);
                                  } else {
                                    _selectedRemotePaths.add(e.fullPath);
                                  }
                                });
                              },
                              child: Padding(
                                padding: const EdgeInsets.fromLTRB(
                                  12,
                                  12,
                                  10,
                                  12,
                                ),
                                child: Icon(
                                  selected
                                      ? Icons.check_box_rounded
                                      : Icons.check_box_outline_blank_rounded,
                                  size: 21,
                                  color: selected
                                      ? colors.primary
                                      : colors.onSurfaceVariantSummary
                                            .withValues(alpha: 0.6),
                                ),
                              ),
                            )
                          else
                            const SizedBox(width: 12),
                          Expanded(
                            child: InkWell(
                              borderRadius: const BorderRadius.horizontal(
                                right: Radius.circular(13),
                              ),
                              onTap: () {
                                OsmiumHaptics.selection();
                                setState(() => _focusedRemotePath = e.fullPath);
                              },
                              onDoubleTap: () {
                                OsmiumHaptics.confirm();
                                if (e.isDirectory || e.isDrive) {
                                  unawaited(_loadRemoteDirectory(e.fullPath));
                                } else {
                                  unawaited(_openRemoteFile(e));
                                }
                              },
                              child: Padding(
                                padding: const EdgeInsets.fromLTRB(
                                  0,
                                  10,
                                  12,
                                  10,
                                ),
                                child: Row(
                                  children: [
                                    Icon(
                                      _iconForRemoteEntry(e),
                                      size: 22,
                                      color: _colorForRemoteEntry(e, colors),
                                    ),
                                    const SizedBox(width: 10),
                                    Expanded(
                                      child: Column(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.start,
                                        children: [
                                          Text(
                                            e.name,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: TextStyle(
                                              fontFamily:
                                                  OsmiumTheme.fontFamily,
                                              fontSize: 14,
                                              fontWeight: FontWeight.w500,
                                              color: colors.onSurface,
                                            ),
                                          ),
                                          const SizedBox(height: 2),
                                          Text(
                                            () {
                                              final date =
                                                  FileBrowserSorter.formatShortDate(
                                                    e.modifiedUtcMs,
                                                  );
                                              if (e.isDirectory || e.isDrive) {
                                                final base = e.typeLabel.isNotEmpty
                                                    ? e.typeLabel
                                                    : '文件夹';
                                                return date.isNotEmpty
                                                    ? '$base · $date'
                                                    : '$base · 双击进入';
                                              }
                                              final type = e.typeLabel.isNotEmpty
                                                  ? e.typeLabel
                                                  : FileBrowserSorter
                                                        .extensionTypeLabel(
                                                          e.name,
                                                        );
                                              return '${_formatBytes(e.sizeBytes)} · $type${date.isNotEmpty ? " · $date" : ""}';
                                            }(),
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: OsmiumTheme.monoStyle(
                                              fontSize: 11.5,
                                              color:
                                                  colors.onSurfaceVariantSummary,
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                    if (e.isDirectory || e.isDrive)
                                      Icon(
                                        Icons.chevron_right_rounded,
                                        size: 20,
                                        color: colors.onSurfaceVariantSummary,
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
        if (selectedCount > 0)
          Container(
            padding: const EdgeInsets.fromLTRB(14, 10, 14, 12),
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
                Text(
                  '已选 $selectedCount 项',
                  style: TextStyle(
                    fontFamily: OsmiumTheme.fontFamily,
                    fontSize: 13.5,
                    fontWeight: FontWeight.w600,
                    color: colors.onSurface,
                  ),
                ),
                const Spacer(),
                MiuixTextButton(
                  '取消选择',
                  onPressed: () =>
                      setState(() => _selectedRemotePaths.clear()),
                ),
                const SizedBox(width: 8),
                MiuixTextButton(
                  '下载到${DeviceLayoutResolver.of(context).deviceNoun}',
                  onPressed: _downloadSelectedRemote,
                  colors: MiuixButtonDefaults.buttonColorsPrimary(context),
                ),
              ],
            ),
          ),
      ],
    );
  }

  Widget _buildLocalBrowserTab(MiuixColors colors, bool isDark) {
    final layout = DeviceLayoutResolver.of(context);
    final deviceNoun = layout.deviceNoun;
    final quickDirs = <(String, String)>[
      if (PlatformInfo.isIOS) ...[
        if (PlatformInfo.defaultDownloadDir.isNotEmpty)
          ('Osmium 接收', PlatformInfo.defaultDownloadDir),
        if (PlatformInfo.documentsDir.isNotEmpty)
          ('应用文档', PlatformInfo.documentsDir),
      ] else if (PlatformInfo.isMacOS) ...[
        if (PlatformInfo.homeDir.isNotEmpty)
          ('下载', '${PlatformInfo.homeDir}/Downloads'),
        if (PlatformInfo.defaultDownloadDir.isNotEmpty)
          ('Osmium', PlatformInfo.defaultDownloadDir),
        if (PlatformInfo.homeDir.isNotEmpty)
          ('桌面', '${PlatformInfo.homeDir}/Desktop'),
        if (PlatformInfo.homeDir.isNotEmpty)
          ('文稿', '${PlatformInfo.homeDir}/Documents'),
      ] else ...[
        ('下载', '/storage/emulated/0/Download'),
        ('Osmium', '/storage/emulated/0/Download/Osmium'),
        ('文档', '/storage/emulated/0/Documents'),
        ('相册', '/storage/emulated/0/DCIM'),
        ('图片', '/storage/emulated/0/Pictures'),
      ],
    ];
    final selectedCount = _selectedLocalPaths.length;
    final canGoParent = _localPath.isNotEmpty &&
        _localPath.contains('/') &&
        (_localMinRoot.isEmpty ||
            (_localPath != _localMinRoot &&
                _localPath.startsWith('$_localMinRoot/')));

    return Column(
      children: [
        SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          padding: const EdgeInsets.fromLTRB(12, 4, 12, 6),
          child: Row(
            children: [
              _SmallPillBtn(
                key: const ValueKey<String>('standalone_local_photos_btn'),
                icon: Icons.photo_library_rounded,
                label: '相册',
                accent: true,
                colors: colors,
                onTap: _pickAndUploadPhotos,
              ),
              const SizedBox(width: 6),
              _SmallPillBtn(
                icon: Icons.upload_file_rounded,
                label: PlatformInfo.isIOS ? '从「文件」选文件' : '系统选文件',
                accent: true,
                colors: colors,
                onTap: () => _pickAndUploadFiles(folder: false),
              ),
              const SizedBox(width: 6),
              _SmallPillBtn(
                icon: Icons.create_new_folder_rounded,
                label: PlatformInfo.isIOS ? '从「文件」选文件夹' : '系统选文件夹',
                accent: true,
                colors: colors,
                onTap: () => _pickAndUploadFiles(folder: true),
              ),
              if (PlatformInfo.isApple) ...[
                const SizedBox(width: 6),
                _SmallPillBtn(
                  icon: Icons.folder_special_rounded,
                  label: PlatformInfo.isIOS ? '打开「文件」App' : '在访达中显示',
                  colors: colors,
                  onTap: () => _revealInFiles(
                    _localPath.isNotEmpty
                        ? _localPath
                        : PlatformInfo.defaultDownloadDir,
                  ),
                ),
              ],
              const SizedBox(width: 6),
              _SmallPillBtn(
                key: const ValueKey<String>('standalone_storage_manager_btn'),
                icon: Icons.cleaning_services_rounded,
                label: '清理空间',
                colors: colors,
                onTap: _openStorageManager,
              ),
              const SizedBox(width: 8),
              for (final q in quickDirs) ...[
                _SmallPillBtn(
                  icon: Icons.folder_open_rounded,
                  label: q.$1,
                  colors: colors,
                  onTap: () => _loadLocalDirectory(q.$2),
                ),
                const SizedBox(width: 6),
              ],
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(14, 0, 14, 6),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  '$deviceNoun：${PlatformInfo.formatDisplayPath(_localPath)} → 电脑：${_remotePath.isEmpty ? "默认下载目录" : _remotePath}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: OsmiumTheme.monoStyle(
                    fontSize: 11,
                    color: colors.onSurfaceVariantSummary,
                  ),
                ),
              ),
              if (canGoParent) ...[
                const SizedBox(width: 6),
                GestureDetector(
                  onTap: () => _loadLocalDirectory(Directory(_localPath).parent.path),
                  child: Text(
                    '上级',
                    style: TextStyle(
                      fontFamily: OsmiumTheme.fontFamily,
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: colors.primary,
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
        _buildSortHeaderBar(
          state: _localSort,
          onToggle: _toggleLocalSort,
          colors: colors,
          keyPrefix: 'local',
        ),
        Expanded(
          child: _localLoading
              ? const Center(child: CircularProgressIndicator(strokeWidth: 2.4))
              : _localError != null
              ? Center(
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 24),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          _localError!,
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            fontFamily: OsmiumTheme.fontFamily,
                            fontSize: 13,
                            color: colors.onSurfaceVariantSummary,
                          ),
                        ),
                        const SizedBox(height: 14),
                        MiuixTextButton(
                          '从系统选择文件上传',
                          onPressed: () => _pickAndUploadFiles(folder: false),
                          colors: MiuixButtonDefaults.buttonColorsPrimary(
                            context,
                          ),
                        ),
                      ],
                    ),
                  ),
                )
              : _localEntries.isEmpty
              ? Center(
                  child: Text(
                    '该目录暂无文件',
                    style: TextStyle(
                      fontFamily: OsmiumTheme.fontFamily,
                      color: colors.onSurfaceVariantSummary,
                    ),
                  ),
                )
              : ListView.separated(
                  padding: const EdgeInsets.fromLTRB(12, 2, 12, 16),
                  itemCount: _localEntries.length,
                  separatorBuilder: (_, _) => const SizedBox(height: 6),
                  itemBuilder: (_, idx) {
                    final item = _localEntries[idx];
                    final isDir = item.isDirectory;
                    final name = item.name;
                    final selected = _selectedLocalPaths.contains(item.path);
                    final focused = _focusedLocalPath == item.path;
                    final size = item.sizeBytes;
                    final date = FileBrowserSorter.formatShortDate(
                      item.modifiedUtcMs,
                    );
                    return Material(
                      color: selected
                          ? colors.primary.withValues(
                              alpha: isDark ? 0.18 : 0.10,
                            )
                          : focused
                          ? colors.onSurface.withValues(
                              alpha: isDark ? 0.08 : 0.05,
                            )
                          : colors.surfaceContainer,
                      borderRadius: BorderRadius.circular(13),
                      child: Row(
                        children: [
                          GestureDetector(
                            behavior: HitTestBehavior.opaque,
                            onTap: () {
                              OsmiumHaptics.selection();
                              setState(() {
                                if (selected) {
                                  _selectedLocalPaths.remove(item.path);
                                } else {
                                  _selectedLocalPaths.add(item.path);
                                }
                              });
                            },
                            child: Padding(
                              padding: const EdgeInsets.fromLTRB(
                                12,
                                12,
                                10,
                                12,
                              ),
                              child: Icon(
                                selected
                                    ? Icons.check_box_rounded
                                    : Icons.check_box_outline_blank_rounded,
                                size: 21,
                                color: selected
                                    ? colors.primary
                                    : colors.onSurfaceVariantSummary.withValues(
                                        alpha: 0.6,
                                      ),
                              ),
                            ),
                          ),
                          Expanded(
                            child: InkWell(
                              borderRadius: const BorderRadius.horizontal(
                                right: Radius.circular(13),
                              ),
                              onTap: () {
                                OsmiumHaptics.selection();
                                setState(
                                  () => _focusedLocalPath = item.path,
                                );
                              },
                              onDoubleTap: () {
                                OsmiumHaptics.confirm();
                                if (isDir) {
                                  unawaited(_loadLocalDirectory(item.path));
                                } else {
                                  unawaited(_openLocalFile(item.path));
                                }
                              },
                              child: Padding(
                                padding: const EdgeInsets.fromLTRB(
                                  0,
                                  10,
                                  12,
                                  10,
                                ),
                                child: Row(
                                  children: [
                                    Icon(
                                      isDir
                                          ? Icons.folder_rounded
                                          : Icons.insert_drive_file_outlined,
                                      size: 22,
                                      color: isDir
                                          ? const Color(0xFFEAB308)
                                          : colors.onSurfaceVariantSummary,
                                    ),
                                    const SizedBox(width: 10),
                                    Expanded(
                                      child: Column(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.start,
                                        children: [
                                          Text(
                                            name,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: TextStyle(
                                              fontFamily:
                                                  OsmiumTheme.fontFamily,
                                              fontSize: 14,
                                              fontWeight: FontWeight.w500,
                                              color: colors.onSurface,
                                            ),
                                          ),
                                          const SizedBox(height: 2),
                                          Text(
                                            isDir
                                                ? (date.isNotEmpty
                                                      ? '文件夹 · $date'
                                                      : '文件夹 · 双击进入')
                                                : '${_formatBytes(size)} · ${item.typeLabel}${date.isNotEmpty ? " · $date" : ""}',
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: OsmiumTheme.monoStyle(
                                              fontSize: 11.5,
                                              color:
                                                  colors.onSurfaceVariantSummary,
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                    if (isDir)
                                      Icon(
                                        Icons.chevron_right_rounded,
                                        size: 20,
                                        color: colors.onSurfaceVariantSummary,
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
        if (selectedCount > 0)
          Container(
            padding: const EdgeInsets.fromLTRB(14, 10, 14, 12),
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
                Text(
                  '已选 $selectedCount 项',
                  style: TextStyle(
                    fontFamily: OsmiumTheme.fontFamily,
                    fontSize: 13.5,
                    fontWeight: FontWeight.w600,
                    color: colors.onSurface,
                  ),
                ),
                const Spacer(),
                MiuixTextButton(
                  '取消选择',
                  onPressed: () =>
                      setState(() => _selectedLocalPaths.clear()),
                ),
                const SizedBox(width: 8),
                MiuixTextButton(
                  '删除',
                  key: const ValueKey<String>('standalone_local_delete_btn'),
                  onPressed: _deleteSelectedLocal,
                  colors: MiuixButtonColors(
                    color: OsmiumColors.dangerBg(isDark),
                    disabledColor: colors.disabledSecondaryVariant,
                    contentColor: OsmiumColors.dangerFg(isDark),
                    disabledContentColor: colors.disabledOnSecondaryVariant,
                  ),
                ),
                const SizedBox(width: 8),
                MiuixTextButton(
                  '发送到电脑',
                  onPressed: _uploadSelectedLocal,
                  colors: MiuixButtonDefaults.buttonColorsPrimary(context),
                ),
              ],
            ),
          ),
      ],
    );
  }

  Widget _buildTransfersTab(
    MiuixColors colors,
    bool isDark,
    List<DirectTransferSnapshot> transfers,
  ) {
    final ctrl = _controller;
    final reversed = transfers.reversed.toList(growable: false);

    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 4, 12, 6),
          child: Row(
            children: [
              _SmallPillBtn(
                icon: Icons.pause_rounded,
                label: '全部暂停',
                colors: colors,
                onTap: () => ctrl?.pauseAllDirectTransfers(),
              ),
              const SizedBox(width: 6),
              _SmallPillBtn(
                icon: Icons.play_arrow_rounded,
                label: '全部继续',
                colors: colors,
                onTap: () => ctrl?.resumeAllDirectTransfers(),
              ),
              const Spacer(),
              _SmallPillBtn(
                icon: Icons.cleaning_services_outlined,
                label: '清除已完结',
                colors: colors,
                onTap: () => ctrl?.clearFinishedDirectTransfers(),
              ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(14, 0, 14, 6),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  '${DeviceLayoutResolver.of(context).deviceNoun}接收位置：${PlatformInfo.friendlyReceiveDirLabel(ctrl?.downloadDirectoryPath ?? '')}',
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: OsmiumTheme.monoStyle(
                    fontSize: 11,
                    color: colors.onSurfaceVariantSummary,
                  ),
                ),
              ),
              if (PlatformInfo.isApple) ...[
                const SizedBox(width: 8),
                _SmallPillBtn(
                  icon: Icons.folder_open_rounded,
                  label: PlatformInfo.isIOS ? '在「文件」中查看' : '在访达中显示',
                  colors: colors,
                  onTap: () => _revealInFiles(
                    (ctrl?.downloadDirectoryPath ?? '').isNotEmpty
                        ? ctrl!.downloadDirectoryPath
                        : PlatformInfo.defaultDownloadDir,
                  ),
                ),
              ],
            ],
          ),
        ),
        Expanded(
          child: reversed.isEmpty
              ? Center(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        Icons.swap_vert_circle_outlined,
                        size: 40,
                        color: colors.onSurfaceVariantSummary.withValues(
                          alpha: 0.4,
                        ),
                      ),
                      const SizedBox(height: 10),
                      Text(
                        '暂无传输任务',
                        style: TextStyle(
                          fontFamily: OsmiumTheme.fontFamily,
                          fontSize: 14.5,
                          fontWeight: FontWeight.w600,
                          color: colors.onSurface,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        '在「远程电脑」勾选即可高速下载，或在「${DeviceLayoutResolver.of(context).deviceNoun}文件」发送任意大小文件与文件夹',
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          fontFamily: OsmiumTheme.fontFamily,
                          fontSize: 12,
                          color: colors.onSurfaceVariantSummary,
                        ),
                      ),
                    ],
                  ),
                )
              : ListView.separated(
                  padding: const EdgeInsets.fromLTRB(12, 4, 12, 16),
                  itemCount: reversed.length,
                  separatorBuilder: (_, _) => const SizedBox(height: 8),
                  itemBuilder: (_, idx) {
                    final item = reversed[idx];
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
                      onTap: canOpenLocal
                          ? () {
                              OsmiumHaptics.selection();
                              unawaited(_openLocalFile(item.savedPath!));
                            }
                          : null,
                      child: Container(
                        padding: const EdgeInsets.all(12),
                        decoration: BoxDecoration(
                          color: colors.surfaceContainer,
                          borderRadius: BorderRadius.circular(14),
                          border: canOpenLocal
                              ? Border.all(
                                  color: colors.primary.withValues(alpha: 0.35),
                                  width: 0.9,
                                )
                              : null,
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            Row(
                              children: [
                                Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 6,
                                    vertical: 2,
                                  ),
                                  decoration: BoxDecoration(
                                    color:
                                        (item.isOutgoing
                                                ? colors.primary
                                                : const Color(0xFF10B981))
                                            .withValues(alpha: 0.14),
                                    borderRadius: BorderRadius.circular(6),
                                  ),
                                  child: Text(
                                    item.isOutgoing ? '↑ 上传' : '↓ 下载',
                                    style: TextStyle(
                                      fontFamily: OsmiumTheme.fontFamily,
                                      fontSize: 11,
                                      fontWeight: FontWeight.w600,
                                      color: item.isOutgoing
                                          ? colors.primary
                                          : const Color(0xFF10B981),
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 8),
                                Expanded(
                                  child: Text(
                                    item.displayName,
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
                                const SizedBox(width: 6),
                                Text(
                                  isRunning ? '$pct%' : _statusLabel(item.status),
                                  style: OsmiumTheme.monoStyle(
                                    fontSize: 12,
                                    fontWeight: FontWeight.w600,
                                    color: isError
                                        ? OsmiumColors.dangerFg(isDark)
                                        : colors.primary,
                                  ),
                                ),
                              ],
                            ),
                            const SizedBox(height: 8),
                            ClipRRect(
                              borderRadius: BorderRadius.circular(3),
                              child: LinearProgressIndicator(
                                value: item.progress,
                                minHeight: 5,
                                backgroundColor: colors.outline.withValues(
                                  alpha: 0.25,
                                ),
                                valueColor: AlwaysStoppedAnimation(
                                  isError
                                      ? OsmiumColors.dangerFg(isDark)
                                      : colors.primary,
                                ),
                              ),
                            ),
                            const SizedBox(height: 8),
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
                                      fontSize: 11,
                                      color: colors.onSurfaceVariantSummary,
                                    ),
                                  ),
                                ),
                                if (canOpenLocal) ...[
                                  const SizedBox(width: 6),
                                  _SmallPillBtn(
                                    icon: PlatformInfo.isIOS
                                        ? Icons.visibility_rounded
                                        : Icons.open_in_new_rounded,
                                    label: PlatformInfo.isIOS ? '预览' : '打开',
                                    colors: colors,
                                    accent: true,
                                    onTap: () {
                                      OsmiumHaptics.selection();
                                      unawaited(_openLocalFile(item.savedPath!));
                                    },
                                  ),
                                  const SizedBox(width: 6),
                                  _SmallPillBtn(
                                    icon: PlatformInfo.isApple
                                        ? Icons.ios_share_rounded
                                        : Icons.share_rounded,
                                    label: PlatformInfo.isMacOS ? '访达' : '分享',
                                    colors: colors,
                                    onTap: () {
                                      OsmiumHaptics.selection();
                                      unawaited(_shareLocalFile(item.savedPath!));
                                    },
                                  ),
                                  if (PlatformInfo.isIOS &&
                                      !item.isFolder &&
                                      PlatformInfo.isMediaFilePath(
                                        item.savedPath!,
                                      )) ...[
                                    const SizedBox(width: 6),
                                    _SmallPillBtn(
                                      icon: Icons.photo_library_outlined,
                                      label: '存相册',
                                      colors: colors,
                                      onTap: () {
                                        OsmiumHaptics.selection();
                                        unawaited(
                                          _saveMediaToPhotos(item.savedPath!),
                                        );
                                      },
                                    ),
                                  ],
                                ],
                                if (isRunning || isPaused) ...[
                                  _SmallIconCircle(
                                    icon: isPaused
                                        ? Icons.play_arrow_rounded
                                        : Icons.pause_rounded,
                                    colors: colors,
                                    onTap: () {
                                      OsmiumHaptics.selection();
                                      if (isPaused) {
                                        ctrl?.resumeDirectTransfer(item.groupId);
                                      } else {
                                        ctrl?.pauseDirectTransfer(item.groupId);
                                      }
                                    },
                                  ),
                                  const SizedBox(width: 6),
                                  _SmallIconCircle(
                                    icon: Icons.close_rounded,
                                    colors: colors,
                                    danger: true,
                                    isDark: isDark,
                                    onTap: () {
                                      OsmiumHaptics.selection();
                                      ctrl?.cancelDirectTransfer(item.groupId);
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
                                  color: colors.onSurfaceVariantSummary,
                                ),
                              ),
                            ],
                            if (item.errorMessage != null &&
                                item.errorMessage!.isNotEmpty) ...[
                              const SizedBox(height: 4),
                              Text(
                                item.errorMessage!,
                                style: TextStyle(
                                  fontFamily: OsmiumTheme.fontFamily,
                                  fontSize: 11.5,
                                  color: OsmiumColors.dangerFg(isDark),
                                ),
                              ),
                            ],
                          ],
                        ),
                      ),
                    );
                  },
                ),
        ),
      ],
    );
  }
}

class _SmallPillBtn extends StatelessWidget {
  const _SmallPillBtn({
    super.key,
    required this.icon,
    required this.label,
    required this.colors,
    required this.onTap,
    this.accent = false,
  });

  final IconData icon;
  final String label;
  final MiuixColors colors;
  final VoidCallback onTap;
  final bool accent;

  @override
  Widget build(BuildContext context) {
    final isLarge = DeviceLayoutResolver.of(context).ui.isLargeUi;
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: Container(
        padding: EdgeInsets.symmetric(
          horizontal: isLarge ? 14 : 10,
          vertical: isLarge ? 9 : 6,
        ),
        decoration: BoxDecoration(
          color: accent
              ? colors.primary.withValues(alpha: 0.14)
              : colors.surfaceContainer,
          borderRadius: BorderRadius.circular(isLarge ? 12 : 10),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              icon,
              size: isLarge ? 17 : 14,
              color: accent ? colors.primary : colors.onSurface,
            ),
            SizedBox(width: isLarge ? 6 : 4),
            Text(
              label,
              style: TextStyle(
                fontFamily: OsmiumTheme.fontFamily,
                fontSize: isLarge ? 13.5 : 12,
                fontWeight: FontWeight.w600,
                color: accent ? colors.primary : colors.onSurface,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _SmallIconCircle extends StatelessWidget {
  const _SmallIconCircle({
    required this.icon,
    required this.colors,
    required this.onTap,
    this.danger = false,
    this.isDark = false,
  });

  final IconData icon;
  final MiuixColors colors;
  final VoidCallback onTap;
  final bool danger;
  final bool isDark;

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
              ? OsmiumColors.dangerFg(isDark).withValues(alpha: 0.14)
              : colors.onSurface.withValues(alpha: 0.08),
          borderRadius: BorderRadius.circular(ui.isLargeUi ? 10 : 8),
        ),
        child: Icon(
          icon,
          size: ui.isLargeUi ? 20 : 16,
          color: danger ? OsmiumColors.dangerFg(isDark) : colors.onSurface,
        ),
      ),
    );
  }
}
