import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_miuix/miuix.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/layout/device_form_factor.dart';
import '../../core/localization/app_localizations.dart';
import '../../core/models/device_identity.dart';
import '../../core/models/mirrored_notification.dart';
import '../../core/theme/osmium_motion.dart';
import '../../core/theme/osmium_theme.dart';
import '../../core/utils/platform_info.dart';
import '../../state/app_controller.dart';
import '../shared/home_widgets.dart';

class NotificationsTab extends ConsumerStatefulWidget {
  const NotificationsTab({super.key, required this.bottomInset});

  final double bottomInset;

  @override
  ConsumerState<NotificationsTab> createState() => _NotificationsTabState();
}

class _NotificationsTabState extends ConsumerState<NotificationsTab>
    with WidgetsBindingObserver {
  final TextEditingController _msgCtrl = TextEditingController();
  bool _scrolled = false;
  String _filter = 'all'; // all | otp | message | notification
  String _selectedTargetId = ''; // empty = all online devices
  bool _sending = false;
  String _statusBanner = '';
  bool _postNotifGranted = true;
  bool _listenerEnabled = false;
  bool _listenerConnected = false;
  bool _batteryIgnored = true;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(_refreshPermissions());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _msgCtrl.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      unawaited(_refreshPermissions());
    }
  }

  Future<void> _refreshPermissions() async {
    final bridge = ref.read(platformBridgeProvider);
    final postOk = await bridge.isPostNotificationsGranted();
    final listenOk = await bridge.isNotificationListenerEnabled();
    final listenConn = await bridge.isNotificationListenerConnected();
    final batteryOk = await bridge.isIgnoringBatteryOptimizations();
    if (!mounted) return;
    setState(() {
      _postNotifGranted = postOk;
      _listenerEnabled = listenOk;
      _listenerConnected = listenConn;
      _batteryIgnored = batteryOk;
    });
  }

  void _toast(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(msg),
          behavior: SnackBarBehavior.floating,
          duration: const Duration(seconds: 2),
        ),
      );
  }

  Future<void> _sendQuickMessage(AppController app) async {
    final text = _msgCtrl.text.trim();
    if (text.isEmpty || _sending) return;
    setState(() {
      _sending = true;
      _statusBanner = '正在直连发送…';
    });
    OsmiumHaptics.selection();
    final res = await app.broadcastLocalNotificationDetailed(
      appName: '信息传递助手',
      title: '来自 ${app.identity.deviceName}',
      body: text,
      kind: 'message',
      force: true,
      targetDeviceId: _selectedTargetId.isEmpty ? null : _selectedTargetId,
    );
    if (!mounted) return;
    setState(() {
      _sending = false;
      _statusBanner = res.summary;
      if (res.deliveredCount > 0) {
        _msgCtrl.clear();
      }
    });
    _toast(res.summary);
  }

  Future<void> _sendTest(AppController app) async {
    if (_sending) return;
    setState(() {
      _sending = true;
      _statusBanner = '正在探测并推送测试通知…';
    });
    OsmiumHaptics.selection();
    final res = await app.broadcastLocalNotificationDetailed(
      appName: 'Osmium Next',
      title: context.tr('跨设备通知测试'),
      body: '验证码 648291 · 来自 ${app.identity.deviceName}',
      kind: 'test',
      force: true,
      targetDeviceId: _selectedTargetId.isEmpty ? null : _selectedTargetId,
    );
    if (!mounted) return;
    setState(() {
      _sending = false;
      _statusBanner = res.summary;
    });
    _toast(res.summary);
  }

  String _formatTime(int tsMs) {
    if (tsMs <= 0) return '';
    final dt = DateTime.fromMillisecondsSinceEpoch(tsMs);
    final now = DateTime.now();
    final diff = now.difference(dt);
    if (diff.inSeconds < 45) return '刚刚';
    if (diff.inMinutes < 60) return '${diff.inMinutes}分钟前';
    if (dt.year == now.year && dt.month == now.month && dt.day == now.day) {
      return '${dt.hour.toString().padLeft(2, '0')}:${dt.minute.toString().padLeft(2, '0')}';
    }
    return '${dt.month}/${dt.day} ${dt.hour.toString().padLeft(2, '0')}:${dt.minute.toString().padLeft(2, '0')}';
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
    final localId = DeviceIdentity.normalizeDeviceId(app.identity.deviceId);
    final onlinePeers = app.accountDevices
        .where(
          (d) =>
              d.isOnline &&
              DeviceIdentity.normalizeDeviceId(d.deviceId) != localId,
        )
        .toList(growable: false);
    if (_selectedTargetId.isNotEmpty &&
        !onlinePeers.any(
          (p) =>
              DeviceIdentity.normalizeDeviceId(p.deviceId) == _selectedTargetId,
        )) {
      _selectedTargetId = '';
    }

    final allItems = app.notifications;
    final filtered = allItems
        .where((n) {
          return switch (_filter) {
            'otp' => n.hasOtp,
            'message' => n.kind == 'message' || n.kind == 'test',
            'notification' => n.kind == 'notification',
            _ => true,
          };
        })
        .toList(growable: false);

    final cardColor = isDark
        ? Colors.white.withValues(alpha: 0.055)
        : colors.surfaceContainer;
    final borderColor = colors.outline.withValues(alpha: isDark ? 0.16 : 0.12);

    final syncCard = Container(
      padding: EdgeInsets.all(isLarge ? 18 : 14),
      decoration: BoxDecoration(
        color: cardColor,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: borderColor),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                width: isLarge ? 44 : 36,
                height: isLarge ? 44 : 36,
                decoration: BoxDecoration(
                  color: colors.primary.withValues(alpha: 0.14),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Icon(
                  Icons.notifications_active_rounded,
                  color: colors.primary,
                  size: isLarge ? 24 : 20,
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '跨设备通知双向同步',
                      style: TextStyle(
                        fontFamily: OsmiumTheme.fontFamily,
                        fontSize: isLarge ? 16.5 : 15,
                        fontWeight: FontWeight.w600,
                        color: colors.onSurface,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      app.settings.enableNotificationMirroring
                          ? (app.signaling.activeDirectPeerPort > 0
                                ? (PlatformInfo.isAndroid
                                      ? 'TCP ${app.signaling.activeDirectPeerPort} 后台监听中 · 划掉后仍可接收通知${app.pendingNotificationRetryCount > 0 ? ' · 待补发 ${app.pendingNotificationRetryCount} 条' : ''}'
                                      : 'TCP ${app.signaling.activeDirectPeerPort} 局域网 / Tailscale 直连监听中 · 验证码与消息秒达${app.pendingNotificationRetryCount > 0 ? ' · 待补发 ${app.pendingNotificationRetryCount} 条' : ''}')
                                : '局域网 / Tailscale 直连优先 · 自动识别验证码')
                          : '已暂停系统通知自动镜像（仍可使用信息传递助手）',
                      style: TextStyle(
                        fontFamily: OsmiumTheme.fontFamily,
                        fontSize: isLarge ? 13 : 12,
                        color: colors.onSurface.withValues(alpha: 0.62),
                      ),
                    ),
                  ],
                ),
              ),
              Switch(
                value: app.settings.enableNotificationMirroring,
                onChanged: (v) async {
                  OsmiumHaptics.selection();
                  await app.updateSettings(
                    app.settings.copyWith(enableNotificationMirroring: v),
                  );
                  if (v && !_postNotifGranted) {
                    await ref
                        .read(platformBridgeProvider)
                        .requestPostNotificationsPermission();
                  }
                  await _refreshPermissions();
                },
              ),
            ],
          ),
          const SizedBox(height: 12),
          Wrap(
            spacing: isLarge ? 10 : 8,
            runSpacing: isLarge ? 10 : 8,
            children: [
              _PermChip(
                label: _postNotifGranted ? '系统弹窗已授权' : '点此允许系统弹窗',
                ok: _postNotifGranted,
                large: isLarge,
                onTap: () async {
                  await ref
                      .read(platformBridgeProvider)
                      .requestPostNotificationsPermission();
                  await _refreshPermissions();
                },
              ),
              if (Platform.isAndroid)
                _PermChip(
                  label: _listenerEnabled
                      ? (_listenerConnected ? '通知读取运行中' : '通知读取已开(重连中)')
                      : '点此开启通知读取',
                  ok: _listenerEnabled,
                  large: isLarge,
                  onTap: () async {
                    await ref
                        .read(platformBridgeProvider)
                        .openNotificationListenerSettings();
                  },
                ),
              if (Platform.isAndroid)
                _PermChip(
                  label: _batteryIgnored ? '后台常驻已放行' : '点此允许后台常驻',
                  ok: _batteryIgnored,
                  large: isLarge,
                  onTap: () async {
                    await ref
                        .read(platformBridgeProvider)
                        .requestIgnoreBatteryOptimizations();
                    await _refreshPermissions();
                  },
                ),
              _ActionPill(
                icon: Icons.send_to_mobile_rounded,
                label: '发测试通知',
                large: isLarge,
                onTap: () => unawaited(_sendTest(app)),
              ),
            ],
          ),
        ],
      ),
    );

    final composerCard = Container(
      padding: EdgeInsets.all(isLarge ? 18 : 14),
      decoration: BoxDecoration(
        color: cardColor,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: borderColor),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                Icons.bolt_rounded,
                size: isLarge ? 20 : 16,
                color: colors.primary,
              ),
              const SizedBox(width: 6),
              Text(
                '信息传递助手',
                style: TextStyle(
                  fontFamily: OsmiumTheme.fontFamily,
                  fontSize: isLarge ? 16 : 14,
                  fontWeight: FontWeight.w600,
                  color: colors.onSurface,
                ),
              ),
              const Spacer(),
              if (_statusBanner.isNotEmpty)
                Flexible(
                  child: Text(
                    _statusBanner,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontFamily: OsmiumTheme.fontFamily,
                      fontSize: isLarge ? 12.5 : 11.5,
                      color: colors.primary,
                    ),
                  ),
                ),
            ],
          ),
          if (onlinePeers.isNotEmpty) ...[
            const SizedBox(height: 12),
            SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                children: [
                  _SelectPill(
                    label: '全部在线设备 (${onlinePeers.length})',
                    selected: _selectedTargetId.isEmpty,
                    large: isLarge,
                    onTap: () => setState(() => _selectedTargetId = ''),
                  ),
                  const SizedBox(width: 8),
                  for (final dev in onlinePeers) ...[
                    _SelectPill(
                      label: dev.displayName,
                      selected:
                          _selectedTargetId ==
                          DeviceIdentity.normalizeDeviceId(dev.deviceId),
                      large: isLarge,
                      onTap: () => setState(
                        () => _selectedTargetId =
                            DeviceIdentity.normalizeDeviceId(dev.deviceId),
                      ),
                    ),
                    const SizedBox(width: 8),
                  ],
                ],
              ),
            ),
          ],
          const SizedBox(height: 12),
          Row(
            children: [
              Expanded(
                child: TextField(
                  controller: _msgCtrl,
                  minLines: isLarge ? 2 : 1,
                  maxLines: 4,
                  textInputAction: TextInputAction.send,
                  onSubmitted: (_) => unawaited(_sendQuickMessage(app)),
                  style: TextStyle(
                    fontFamily: OsmiumTheme.fontFamily,
                    fontSize: isLarge ? 15 : 14,
                    color: colors.onSurface,
                  ),
                  decoration: InputDecoration(
                    hintText: '输入文字、链接或验证码，秒传至电脑…',
                    hintStyle: TextStyle(
                      fontFamily: OsmiumTheme.fontFamily,
                      fontSize: isLarge ? 14.5 : 13.5,
                      color: colors.onSurface.withValues(alpha: 0.45),
                    ),
                    filled: true,
                    fillColor: isDark
                        ? Colors.white.withValues(alpha: 0.06)
                        : colors.surface,
                    contentPadding: EdgeInsets.symmetric(
                      horizontal: isLarge ? 14 : 12,
                      vertical: isLarge ? 12 : 10,
                    ),
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(12),
                      borderSide: BorderSide(color: borderColor),
                    ),
                    enabledBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(12),
                      borderSide: BorderSide(color: borderColor),
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 10),
              FilledButton(
                onPressed: _sending
                    ? null
                    : () => unawaited(_sendQuickMessage(app)),
                style: FilledButton.styleFrom(
                  minimumSize: Size(isLarge ? 62 : 52, isLarge ? 50 : 44),
                  padding: EdgeInsets.symmetric(horizontal: isLarge ? 18 : 14),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(12),
                  ),
                ),
                child: _sending
                    ? const SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          color: Colors.white,
                        ),
                      )
                    : Icon(Icons.send_rounded, size: isLarge ? 21 : 18),
              ),
            ],
          ),
        ],
      ),
    );

    final filterBar = Row(
      children: [
        Expanded(
          child: SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              children: [
                _SelectPill(
                  label: '全部 (${allItems.length})',
                  selected: _filter == 'all',
                  large: isLarge,
                  onTap: () => setState(() => _filter = 'all'),
                ),
                const SizedBox(width: 8),
                _SelectPill(
                  label: '验证码',
                  selected: _filter == 'otp',
                  large: isLarge,
                  onTap: () => setState(() => _filter = 'otp'),
                ),
                const SizedBox(width: 8),
                _SelectPill(
                  label: '快捷消息',
                  selected: _filter == 'message',
                  large: isLarge,
                  onTap: () => setState(() => _filter = 'message'),
                ),
                const SizedBox(width: 8),
                _SelectPill(
                  label: '系统通知',
                  selected: _filter == 'notification',
                  large: isLarge,
                  onTap: () => setState(() => _filter = 'notification'),
                ),
              ],
            ),
          ),
        ),
        if (allItems.isNotEmpty)
          TextButton(
            onPressed: () {
              OsmiumHaptics.selection();
              app.clearNotifications();
            },
            child: Text(
              '清空',
              style: TextStyle(
                fontFamily: OsmiumTheme.fontFamily,
                fontSize: isLarge ? 14 : 12.5,
                color: colors.onSurface.withValues(alpha: 0.65),
              ),
            ),
          ),
      ],
    );

    final List<Widget> timelineWidgets = filtered.isEmpty
        ? [
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 44),
              decoration: BoxDecoration(
                color: cardColor,
                borderRadius: BorderRadius.circular(18),
                border: Border.all(color: borderColor),
              ),
              child: Column(
                children: [
                  Icon(
                    Icons.mark_chat_read_outlined,
                    size: isLarge ? 44 : 38,
                    color: colors.onSurface.withValues(alpha: 0.35),
                  ),
                  const SizedBox(height: 12),
                  Text(
                    '暂无跨设备通知记录',
                    style: TextStyle(
                      fontFamily: OsmiumTheme.fontFamily,
                      fontSize: isLarge ? 16.5 : 15,
                      fontWeight: FontWeight.w600,
                      color: colors.onSurface.withValues(alpha: 0.78),
                    ),
                  ),
                  const SizedBox(height: 6),
                  Text(
                    '电脑与平板/手机在同一局域网或 Tailscale 下即可直连秒达，支持一键复制验证码。',
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontFamily: OsmiumTheme.fontFamily,
                      fontSize: isLarge ? 13.5 : 12.5,
                      color: colors.onSurface.withValues(alpha: 0.54),
                    ),
                  ),
                ],
              ),
            ),
          ]
        : [
            for (final item in filtered) ...[
              _NotificationCard(
                item: item,
                timeText: _formatTime(item.timestampMs),
                cardColor: cardColor,
                borderColor: borderColor,
                large: isLarge,
                onCopyOtp: item.hasOtp
                    ? () {
                        Clipboard.setData(ClipboardData(text: item.otpCode));
                        OsmiumHaptics.confirm();
                        _toast('已复制验证码 ${item.otpCode}');
                      }
                    : null,
                onCopyBody: () {
                  final txt = item.body.isNotEmpty ? item.body : item.title;
                  Clipboard.setData(ClipboardData(text: txt));
                  OsmiumHaptics.selection();
                  _toast('已复制内容');
                },
                onDelete: () => app.deleteNotification(item.id),
              ),
              SizedBox(height: isLarge ? 12 : 10),
            ],
          ];

    return MiuixScaffold(
      content: (_) => Stack(
        children: [
          NotificationListener<ScrollNotification>(
            onNotification: (n) {
              if (n.metrics.axis == Axis.vertical) {
                final next = n.metrics.pixels > 4;
                if (next != _scrolled) setState(() => _scrolled = next);
              }
              return false;
            },
            child: Center(
              child: ConstrainedBox(
                constraints: BoxConstraints(maxWidth: layout.contentMaxWidth),
                child: layout.useTwoPaneDetail
                    ? Row(
                        key: const ValueKey<String>(
                          'notificationsTabletTwoPane',
                        ),
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          SizedBox(
                            width: ui.isSpaciousTablet ? 400 : 350,
                            child: ListView(
                              physics: const AlwaysScrollableScrollPhysics(
                                parent: BouncingScrollPhysics(),
                              ),
                              padding: EdgeInsets.fromLTRB(
                                ui.pageHorizontalPadding,
                                headerHeight + 14,
                                12,
                                widget.bottomInset + 24,
                              ),
                              children: [
                                syncCard,
                                const SizedBox(height: 14),
                                composerCard,
                              ],
                            ),
                          ),
                          Expanded(
                            child: ListView(
                              physics: const AlwaysScrollableScrollPhysics(
                                parent: BouncingScrollPhysics(),
                              ),
                              padding: EdgeInsets.fromLTRB(
                                12,
                                headerHeight + 14,
                                ui.pageHorizontalPadding,
                                widget.bottomInset + 24,
                              ),
                              children: [
                                filterBar,
                                const SizedBox(height: 14),
                                ...timelineWidgets,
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
                          SliverPadding(
                            padding: EdgeInsets.fromLTRB(
                              ui.pageHorizontalPadding,
                              headerHeight + 10,
                              ui.pageHorizontalPadding,
                              widget.bottomInset + 24,
                            ),
                            sliver: SliverList(
                              delegate: SliverChildListDelegate([
                                syncCard,
                                const SizedBox(height: 12),
                                composerCard,
                                const SizedBox(height: 14),
                                filterBar,
                                const SizedBox(height: 10),
                                ...timelineWidgets,
                              ]),
                            ),
                          ),
                        ],
                      ),
              ),
            ),
          ),
          Positioned(
            top: 0,
            left: 0,
            right: 0,
            child: OsmiumTopHeader(
              title: context.tr('跨设备通知'),
              scrolled: _scrolled,
              layout: layout,
              actions: [
                IconButton(
                  onPressed: () {
                    OsmiumHaptics.selection();
                    unawaited(_refreshPermissions());
                    app.markAllNotificationsRead();
                  },
                  icon: Icon(
                    Icons.done_all_rounded,
                    color: colors.onSurface,
                    size: ui.topBarIconSize + 1,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _PermChip extends StatelessWidget {
  const _PermChip({
    required this.label,
    required this.ok,
    required this.onTap,
    this.large = false,
  });

  final String label;
  final bool ok;
  final VoidCallback onTap;
  final bool large;

  @override
  Widget build(BuildContext context) {
    final accent = ok ? const Color(0xFF22C55E) : const Color(0xFFF59E0B);
    return GestureDetector(
      onTap: onTap,
      child: Container(
        padding: EdgeInsets.symmetric(
          horizontal: large ? 13 : 10,
          vertical: large ? 8 : 5,
        ),
        decoration: BoxDecoration(
          color: accent.withValues(alpha: 0.14),
          borderRadius: BorderRadius.circular(large ? 12 : 10),
          border: Border.all(color: accent.withValues(alpha: 0.4)),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              ok ? Icons.check_circle_rounded : Icons.warning_amber_rounded,
              size: large ? 16 : 13.5,
              color: accent,
            ),
            const SizedBox(width: 5),
            Text(
              label,
              style: TextStyle(
                fontFamily: OsmiumTheme.fontFamily,
                fontSize: large ? 13 : 11.5,
                fontWeight: FontWeight.w600,
                color: accent,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _ActionPill extends StatelessWidget {
  const _ActionPill({
    required this.icon,
    required this.label,
    required this.onTap,
    this.large = false,
  });

  final IconData icon;
  final String label;
  final VoidCallback onTap;
  final bool large;

  @override
  Widget build(BuildContext context) {
    final colors = MiuixTheme.of(context).colors;
    return GestureDetector(
      onTap: onTap,
      child: Container(
        padding: EdgeInsets.symmetric(
          horizontal: large ? 13 : 10,
          vertical: large ? 8 : 5,
        ),
        decoration: BoxDecoration(
          color: colors.primary.withValues(alpha: 0.14),
          borderRadius: BorderRadius.circular(large ? 12 : 10),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: large ? 16 : 13.5, color: colors.primary),
            const SizedBox(width: 5),
            Text(
              label,
              style: TextStyle(
                fontFamily: OsmiumTheme.fontFamily,
                fontSize: large ? 13 : 11.5,
                fontWeight: FontWeight.w600,
                color: colors.primary,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _SelectPill extends StatelessWidget {
  const _SelectPill({
    required this.label,
    required this.selected,
    required this.onTap,
    this.large = false,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;
  final bool large;

  @override
  Widget build(BuildContext context) {
    final colors = MiuixTheme.of(context).colors;
    return GestureDetector(
      onTap: onTap,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 140),
        padding: EdgeInsets.symmetric(
          horizontal: large ? 15 : 11,
          vertical: large ? 9 : 6,
        ),
        decoration: BoxDecoration(
          color: selected
              ? colors.primary.withValues(alpha: 0.18)
              : colors.onSurface.withValues(alpha: 0.06),
          borderRadius: BorderRadius.circular(large ? 13 : 12),
          border: Border.all(
            color: selected
                ? colors.primary.withValues(alpha: 0.55)
                : Colors.transparent,
          ),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontFamily: OsmiumTheme.fontFamily,
            fontSize: large ? 13.5 : 12,
            fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
            color: selected
                ? colors.primary
                : colors.onSurface.withValues(alpha: 0.72),
          ),
        ),
      ),
    );
  }
}

class _NotificationCard extends StatelessWidget {
  const _NotificationCard({
    required this.item,
    required this.timeText,
    required this.cardColor,
    required this.borderColor,
    this.large = false,
    this.onCopyOtp,
    required this.onCopyBody,
    required this.onDelete,
  });

  final MirroredNotificationItem item;
  final String timeText;
  final Color cardColor;
  final Color borderColor;
  final bool large;
  final VoidCallback? onCopyOtp;
  final VoidCallback onCopyBody;
  final VoidCallback onDelete;

  @override
  Widget build(BuildContext context) {
    final colors = MiuixTheme.of(context).colors;
    final dirColor = item.isOutgoing
        ? const Color(0xFF38BDF8)
        : const Color(0xFF22C55E);
    return Container(
      padding: EdgeInsets.all(large ? 16 : 13),
      decoration: BoxDecoration(
        color: cardColor,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: borderColor),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              _NotificationAppLogo(
                appName: item.appName,
                iconDataUri: item.appIconDataUri,
                size: large ? 42 : 36,
              ),
              SizedBox(width: large ? 12 : 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Container(
                          padding: EdgeInsets.symmetric(
                            horizontal: large ? 9 : 7,
                            vertical: large ? 3.5 : 2,
                          ),
                          decoration: BoxDecoration(
                            color: dirColor.withValues(alpha: 0.14),
                            borderRadius: BorderRadius.circular(7),
                          ),
                          child: Text(
                            item.isOutgoing
                                ? '发出 · ${item.targetSummary}'
                                : '来自 ${item.sourceDeviceName}',
                            style: TextStyle(
                              fontFamily: OsmiumTheme.fontFamily,
                              fontSize: large ? 12.5 : 11,
                              fontWeight: FontWeight.w600,
                              color: dirColor,
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        if (item.appName.isNotEmpty)
                          Flexible(
                            child: Text(
                              item.appName,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontFamily: OsmiumTheme.fontFamily,
                                fontSize: large ? 13 : 11.5,
                                fontWeight: FontWeight.w600,
                                color: colors.onSurface.withValues(alpha: 0.68),
                              ),
                            ),
                          ),
                        const Spacer(),
                        Text(
                          timeText,
                          style: TextStyle(
                            fontFamily: OsmiumTheme.fontFamily,
                            fontSize: large ? 12.5 : 11,
                            color: colors.onSurface.withValues(alpha: 0.45),
                          ),
                        ),
                      ],
                    ),
                    SizedBox(height: large ? 7 : 5),
                    if (item.title.isNotEmpty)
                      Text(
                        item.title,
                        style: TextStyle(
                          fontFamily: OsmiumTheme.fontFamily,
                          fontSize: large ? 16 : 14.5,
                          fontWeight: FontWeight.w600,
                          color: colors.onSurface,
                        ),
                      ),
                    if (item.body.isNotEmpty && item.body != item.title) ...[
                      const SizedBox(height: 4),
                      Text(
                        item.body,
                        style: TextStyle(
                          fontFamily: OsmiumTheme.fontFamily,
                          fontSize: large ? 14.5 : 13.5,
                          height: 1.45,
                          color: colors.onSurface.withValues(alpha: 0.78),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ],
          ),
          SizedBox(height: large ? 12 : 9),
          Row(
            children: [
              if (onCopyOtp != null) ...[
                GestureDetector(
                  onTap: onCopyOtp,
                  child: Container(
                    padding: EdgeInsets.symmetric(
                      horizontal: large ? 14 : 10,
                      vertical: large ? 8 : 5,
                    ),
                    decoration: BoxDecoration(
                      color: colors.primary,
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          Icons.key_rounded,
                          size: large ? 16 : 13.5,
                          color: Colors.white,
                        ),
                        const SizedBox(width: 6),
                        Text(
                          '复制验证码 ${item.otpCode}',
                          style: TextStyle(
                            fontFamily: OsmiumTheme.fontFamily,
                            fontSize: large ? 13.5 : 12,
                            fontWeight: FontWeight.w600,
                            color: Colors.white,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(width: 10),
              ],
              GestureDetector(
                onTap: onCopyBody,
                child: Container(
                  padding: EdgeInsets.symmetric(
                    horizontal: large ? 13 : 9,
                    vertical: large ? 8 : 5,
                  ),
                  decoration: BoxDecoration(
                    color: colors.onSurface.withValues(alpha: 0.08),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Text(
                    '复制全文',
                    style: TextStyle(
                      fontFamily: OsmiumTheme.fontFamily,
                      fontSize: large ? 13 : 11.5,
                      color: colors.onSurface.withValues(alpha: 0.82),
                    ),
                  ),
                ),
              ),
              const Spacer(),
              if (item.transportLabel.isNotEmpty)
                Text(
                  item.transportLabel,
                  style: TextStyle(
                    fontFamily: OsmiumTheme.fontFamily,
                    fontSize: large ? 12 : 10.5,
                    color: colors.onSurface.withValues(alpha: 0.45),
                  ),
                ),
              const SizedBox(width: 8),
              GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: onDelete,
                child: Padding(
                  padding: EdgeInsets.all(large ? 8 : 4),
                  child: Icon(
                    Icons.delete_outline_rounded,
                    size: large ? 21 : 17,
                    color: colors.onSurface.withValues(alpha: 0.50),
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _NotificationAppLogo extends StatelessWidget {
  const _NotificationAppLogo({
    required this.appName,
    required this.iconDataUri,
    this.size = 36,
  });

  final String appName;
  final String iconDataUri;
  final double size;

  static final Map<String, Uint8List?> _decodedCache = {};

  static Uint8List? _decodeIcon(String uri) {
    final trimmed = uri.trim();
    if (trimmed.isEmpty) return null;
    if (_decodedCache.containsKey(trimmed)) return _decodedCache[trimmed];
    try {
      final comma = trimmed.indexOf(',');
      final b64 = comma >= 0 ? trimmed.substring(comma + 1) : trimmed;
      final bytes = base64Decode(b64);
      if (_decodedCache.length > 96) _decodedCache.clear();
      _decodedCache[trimmed] = bytes.isNotEmpty ? bytes : null;
      return _decodedCache[trimmed];
    } catch (_) {
      _decodedCache[trimmed] = null;
      return null;
    }
  }

  static (Color bg, String label, IconData? icon) _brandStyle(String name) {
    final lower = name.trim().toLowerCase();
    if (lower.contains('codex') || lower.contains('openai')) {
      return (const Color(0xFF10A37F), 'CX', null);
    }
    if (lower.contains('antigravity')) {
      return (const Color(0xFF4285F4), 'AG', Icons.auto_awesome_rounded);
    }
    if (lower.contains('claude') || lower.contains('anthropic')) {
      return (const Color(0xFFD97757), 'CL', null);
    }
    if (lower.contains('hermes')) {
      return (const Color(0xFF7C3AED), 'HM', null);
    }
    if (lower.contains('微信') || lower.contains('wechat')) {
      return (const Color(0xFF07C160), '微', null);
    }
    if (lower.contains('qq')) {
      return (const Color(0xFF12B7F5), 'QQ', null);
    }
    if (lower.contains('telegram')) {
      return (const Color(0xFF26A5E4), 'TG', null);
    }
    if (lower.contains('discord')) {
      return (const Color(0xFF5865F2), 'DC', null);
    }
    if (lower.contains('飞书') ||
        lower.contains('lark') ||
        lower.contains('feishu')) {
      return (const Color(0xFF3370FF), '飞', null);
    }
    if (lower.contains('钉钉') || lower.contains('dingtalk')) {
      return (const Color(0xFF0089FF), '钉', null);
    }
    if (lower.contains('信息') || lower.contains('消息') || lower.contains('sms')) {
      return (const Color(0xFF0EA5E9), '信', Icons.chat_bubble_rounded);
    }
    final clean = name.trim();
    final glyph = clean.isNotEmpty ? clean.substring(0, 1).toUpperCase() : 'N';
    final palette = [
      const Color(0xFF3B82F6),
      const Color(0xFF8B5CF6),
      const Color(0xFF10B981),
      const Color(0xFFF59E0B),
      const Color(0xFFEC4899),
      const Color(0xFF06B6D4),
    ];
    final color = palette[clean.hashCode.abs() % palette.length];
    return (color, glyph, null);
  }

  @override
  Widget build(BuildContext context) {
    final bytes = _decodeIcon(iconDataUri);
    final radius = BorderRadius.circular(size * 0.28);
    if (bytes != null) {
      return ClipRRect(
        borderRadius: radius,
        child: Container(
          width: size,
          height: size,
          color: Colors.white.withValues(alpha: 0.08),
          child: Image.memory(
            bytes,
            width: size,
            height: size,
            fit: BoxFit.cover,
            gaplessPlayback: true,
            errorBuilder: (_, _, _) => _fallback(radius),
          ),
        ),
      );
    }
    return _fallback(radius);
  }

  Widget _fallback(BorderRadius radius) {
    final (bg, glyph, icon) = _brandStyle(appName);
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        color: bg.withValues(alpha: 0.20),
        borderRadius: radius,
        border: Border.all(color: bg.withValues(alpha: 0.42), width: 0.9),
      ),
      alignment: Alignment.center,
      child: icon != null
          ? Icon(icon, size: size * 0.50, color: bg)
          : Text(
              glyph,
              style: TextStyle(
                fontFamily: OsmiumTheme.fontFamily,
                fontSize: glyph.length > 1 ? size * 0.34 : size * 0.44,
                fontWeight: FontWeight.w700,
                color: bg,
              ),
            ),
    );
  }
}
