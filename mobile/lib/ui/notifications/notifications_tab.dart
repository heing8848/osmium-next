import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_miuix/miuix.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/layout/device_form_factor.dart';
import '../../core/models/device_identity.dart';
import '../../core/models/mirrored_notification.dart';
import '../../core/theme/osmium_motion.dart';
import '../../core/theme/osmium_theme.dart';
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
      title: '跨设备通知测试',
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
    final topPad = MediaQuery.paddingOf(context).top;
    final headerHeight = topPad + OsmiumTopHeader.barHeight;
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
    final filtered = allItems.where((n) {
      return switch (_filter) {
        'otp' => n.hasOtp,
        'message' => n.kind == 'message' || n.kind == 'test',
        'notification' => n.kind == 'notification',
        _ => true,
      };
    }).toList(growable: false);

    final cardColor = isDark
        ? Colors.white.withValues(alpha: 0.055)
        : colors.surfaceContainer;
    final borderColor = colors.outline.withValues(alpha: isDark ? 0.16 : 0.12);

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
                constraints: BoxConstraints(
                  maxWidth: DeviceLayoutResolver.of(
                    context,
                    override: app.settings.formFactorOverride,
                  ).contentMaxWidth,
                ),
                child: CustomScrollView(
                  physics: const AlwaysScrollableScrollPhysics(
                    parent: BouncingScrollPhysics(),
                  ),
                  slivers: [
                    SliverPadding(
                      padding: EdgeInsets.fromLTRB(
                        16,
                        headerHeight + 10,
                        16,
                        widget.bottomInset + 24,
                      ),
                      sliver: SliverList(
                        delegate: SliverChildListDelegate([
                          // 1. Sync toggle + permissions strip
                          Container(
                            padding: const EdgeInsets.all(14),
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
                                      width: 36,
                                      height: 36,
                                      decoration: BoxDecoration(
                                        color: colors.primary.withValues(
                                          alpha: 0.14,
                                        ),
                                        borderRadius: BorderRadius.circular(10),
                                      ),
                                      child: Icon(
                                        Icons.notifications_active_rounded,
                                        color: colors.primary,
                                        size: 20,
                                      ),
                                    ),
                                    const SizedBox(width: 11),
                                    Expanded(
                                      child: Column(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.start,
                                        children: [
                                          Text(
                                            '跨设备通知双向同步',
                                            style: TextStyle(
                                              fontFamily: OsmiumTheme.fontFamily,
                                              fontSize: 15,
                                              fontWeight: FontWeight.w600,
                                              color: colors.onSurface,
                                            ),
                                          ),
                                          Text(
                                            app.settings.enableNotificationMirroring
                                                ? (app.signaling.activeDirectPeerPort > 0
                                                      ? 'TCP ${app.signaling.activeDirectPeerPort} 后台监听中 · 划掉后仍可接收通知${app.pendingNotificationRetryCount > 0 ? ' · 待补发 ${app.pendingNotificationRetryCount} 条' : ''}'
                                                      : '局域网 / Tailscale 直连优先 · 自动识别验证码')
                                                : '已暂停系统通知自动镜像（仍可使用下方信息传递助手）',
                                            style: TextStyle(
                                              fontFamily: OsmiumTheme.fontFamily,
                                              fontSize: 12,
                                              color: colors.onSurface
                                                  .withValues(alpha: 0.62),
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                    Switch(
                                      value: app
                                          .settings
                                          .enableNotificationMirroring,
                                      onChanged: (v) async {
                                        OsmiumHaptics.selection();
                                        await app.updateSettings(
                                          app.settings.copyWith(
                                            enableNotificationMirroring: v,
                                          ),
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
                                const SizedBox(height: 10),
                                Wrap(
                                  spacing: 8,
                                  runSpacing: 8,
                                  children: [
                                    _PermChip(
                                      label: _postNotifGranted
                                          ? '系统弹窗已授权'
                                          : '点此允许系统弹窗',
                                      ok: _postNotifGranted,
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
                                            ? (_listenerConnected
                                                  ? '通知读取运行中'
                                                  : '通知读取已开(重连中)')
                                            : '点此开启通知读取',
                                        ok: _listenerEnabled,
                                        onTap: () async {
                                          await ref
                                              .read(platformBridgeProvider)
                                              .openNotificationListenerSettings();
                                        },
                                      ),
                                    if (Platform.isAndroid)
                                      _PermChip(
                                        label: _batteryIgnored
                                            ? '后台常驻已放行'
                                            : '点此允许后台常驻',
                                        ok: _batteryIgnored,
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
                                      onTap: () => unawaited(_sendTest(app)),
                                    ),
                                  ],
                                ),
                              ],
                            ),
                          ),
                          const SizedBox(height: 12),

                          // 2. Quick Message Helper Composer ("信息传递助手")
                          Container(
                            padding: const EdgeInsets.all(14),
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
                                      size: 16,
                                      color: colors.primary,
                                    ),
                                    const SizedBox(width: 6),
                                    Text(
                                      '信息传递助手',
                                      style: TextStyle(
                                        fontFamily: OsmiumTheme.fontFamily,
                                        fontSize: 14,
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
                                            fontSize: 11.5,
                                            color: colors.primary,
                                          ),
                                        ),
                                      ),
                                  ],
                                ),
                                if (onlinePeers.isNotEmpty) ...[
                                  const SizedBox(height: 10),
                                  SingleChildScrollView(
                                    scrollDirection: Axis.horizontal,
                                    child: Row(
                                      children: [
                                        _SelectPill(
                                          label:
                                              '全部在线设备 (${onlinePeers.length})',
                                          selected: _selectedTargetId.isEmpty,
                                          onTap: () => setState(
                                            () => _selectedTargetId = '',
                                          ),
                                        ),
                                        const SizedBox(width: 6),
                                        for (final dev in onlinePeers) ...[
                                          _SelectPill(
                                            label: dev.displayName,
                                            selected:
                                                _selectedTargetId ==
                                                DeviceIdentity.normalizeDeviceId(
                                                  dev.deviceId,
                                                ),
                                            onTap: () => setState(
                                              () => _selectedTargetId =
                                                  DeviceIdentity.normalizeDeviceId(
                                                    dev.deviceId,
                                                  ),
                                            ),
                                          ),
                                          const SizedBox(width: 6),
                                        ],
                                      ],
                                    ),
                                  ),
                                ],
                                const SizedBox(height: 10),
                                Row(
                                  children: [
                                    Expanded(
                                      child: TextField(
                                        controller: _msgCtrl,
                                        minLines: 1,
                                        maxLines: 3,
                                        textInputAction: TextInputAction.send,
                                        onSubmitted: (_) =>
                                            unawaited(_sendQuickMessage(app)),
                                        style: TextStyle(
                                          fontFamily: OsmiumTheme.fontFamily,
                                          fontSize: 14,
                                          color: colors.onSurface,
                                        ),
                                        decoration: InputDecoration(
                                          hintText: '输入文字、链接或验证码，秒传至电脑…',
                                          hintStyle: TextStyle(
                                            fontFamily: OsmiumTheme.fontFamily,
                                            fontSize: 13.5,
                                            color: colors.onSurface.withValues(
                                              alpha: 0.45,
                                            ),
                                          ),
                                          filled: true,
                                          fillColor: isDark
                                              ? Colors.white.withValues(
                                                  alpha: 0.06,
                                                )
                                              : colors.surface,
                                          contentPadding:
                                              const EdgeInsets.symmetric(
                                                horizontal: 12,
                                                vertical: 10,
                                              ),
                                          border: OutlineInputBorder(
                                            borderRadius: BorderRadius.circular(
                                              12,
                                            ),
                                            borderSide: BorderSide(
                                              color: borderColor,
                                            ),
                                          ),
                                          enabledBorder: OutlineInputBorder(
                                            borderRadius: BorderRadius.circular(
                                              12,
                                            ),
                                            borderSide: BorderSide(
                                              color: borderColor,
                                            ),
                                          ),
                                        ),
                                      ),
                                    ),
                                    const SizedBox(width: 8),
                                    FilledButton(
                                      onPressed: _sending
                                          ? null
                                          : () => unawaited(
                                              _sendQuickMessage(app),
                                            ),
                                      style: FilledButton.styleFrom(
                                        minimumSize: const Size(52, 44),
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 14,
                                        ),
                                        shape: RoundedRectangleBorder(
                                          borderRadius: BorderRadius.circular(
                                            12,
                                          ),
                                        ),
                                      ),
                                      child: _sending
                                          ? const SizedBox(
                                              width: 16,
                                              height: 16,
                                              child: CircularProgressIndicator(
                                                strokeWidth: 2,
                                                color: Colors.white,
                                              ),
                                            )
                                          : const Icon(
                                              Icons.send_rounded,
                                              size: 18,
                                            ),
                                    ),
                                  ],
                                ),
                              ],
                            ),
                          ),
                          const SizedBox(height: 14),

                          // 3. Filter chips + Clear
                          Row(
                            children: [
                              Expanded(
                                child: SingleChildScrollView(
                                  scrollDirection: Axis.horizontal,
                                  child: Row(
                                    children: [
                                      _SelectPill(
                                        label: '全部 (${allItems.length})',
                                        selected: _filter == 'all',
                                        onTap: () =>
                                            setState(() => _filter = 'all'),
                                      ),
                                      const SizedBox(width: 6),
                                      _SelectPill(
                                        label: '验证码',
                                        selected: _filter == 'otp',
                                        onTap: () =>
                                            setState(() => _filter = 'otp'),
                                      ),
                                      const SizedBox(width: 6),
                                      _SelectPill(
                                        label: '快捷消息',
                                        selected: _filter == 'message',
                                        onTap: () =>
                                            setState(() => _filter = 'message'),
                                      ),
                                      const SizedBox(width: 6),
                                      _SelectPill(
                                        label: '系统通知',
                                        selected: _filter == 'notification',
                                        onTap: () => setState(
                                          () => _filter = 'notification',
                                        ),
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
                                      fontSize: 12.5,
                                      color: colors.onSurface.withValues(
                                        alpha: 0.6,
                                      ),
                                    ),
                                  ),
                                ),
                            ],
                          ),
                          const SizedBox(height: 10),

                          // 4. Notification timeline
                          if (filtered.isEmpty)
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 20,
                                vertical: 38,
                              ),
                              decoration: BoxDecoration(
                                color: cardColor,
                                borderRadius: BorderRadius.circular(18),
                                border: Border.all(color: borderColor),
                              ),
                              child: Column(
                                children: [
                                  Icon(
                                    Icons.mark_chat_read_outlined,
                                    size: 38,
                                    color: colors.onSurface.withValues(
                                      alpha: 0.35,
                                    ),
                                  ),
                                  const SizedBox(height: 10),
                                  Text(
                                    '暂无跨设备通知记录',
                                    style: TextStyle(
                                      fontFamily: OsmiumTheme.fontFamily,
                                      fontSize: 15,
                                      fontWeight: FontWeight.w600,
                                      color: colors.onSurface.withValues(
                                        alpha: 0.78,
                                      ),
                                    ),
                                  ),
                                  const SizedBox(height: 4),
                                  Text(
                                    '电脑与手机在同一局域网或 Tailscale 下即可直连秒达，支持一键复制验证码。',
                                    textAlign: TextAlign.center,
                                    style: TextStyle(
                                      fontFamily: OsmiumTheme.fontFamily,
                                      fontSize: 12.5,
                                      color: colors.onSurface.withValues(
                                        alpha: 0.54,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            )
                          else
                            for (final item in filtered) ...[
                              _NotificationCard(
                                item: item,
                                timeText: _formatTime(item.timestampMs),
                                cardColor: cardColor,
                                borderColor: borderColor,
                                onCopyOtp: item.hasOtp
                                    ? () {
                                        Clipboard.setData(
                                          ClipboardData(text: item.otpCode),
                                        );
                                        OsmiumHaptics.confirm();
                                        _toast('已复制验证码 ${item.otpCode}');
                                      }
                                    : null,
                                onCopyBody: () {
                                  final txt = item.body.isNotEmpty
                                      ? item.body
                                      : item.title;
                                  Clipboard.setData(ClipboardData(text: txt));
                                  OsmiumHaptics.selection();
                                  _toast('已复制内容');
                                },
                                onDelete: () => app.deleteNotification(item.id),
                              ),
                              const SizedBox(height: 10),
                            ],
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
              title: '跨设备通知',
              scrolled: _scrolled,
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
                    size: 21,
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
  const _PermChip({required this.label, required this.ok, required this.onTap});

  final String label;
  final bool ok;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final accent = ok ? const Color(0xFF22C55E) : const Color(0xFFF59E0B);
    return GestureDetector(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
        decoration: BoxDecoration(
          color: accent.withValues(alpha: 0.14),
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: accent.withValues(alpha: 0.4)),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              ok ? Icons.check_circle_rounded : Icons.warning_amber_rounded,
              size: 13.5,
              color: accent,
            ),
            const SizedBox(width: 4),
            Text(
              label,
              style: TextStyle(
                fontFamily: OsmiumTheme.fontFamily,
                fontSize: 11.5,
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
  });

  final IconData icon;
  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colors = MiuixTheme.of(context).colors;
    return GestureDetector(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
        decoration: BoxDecoration(
          color: colors.primary.withValues(alpha: 0.14),
          borderRadius: BorderRadius.circular(10),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 13.5, color: colors.primary),
            const SizedBox(width: 4),
            Text(
              label,
              style: TextStyle(
                fontFamily: OsmiumTheme.fontFamily,
                fontSize: 11.5,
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
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colors = MiuixTheme.of(context).colors;
    return GestureDetector(
      onTap: onTap,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 140),
        padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 6),
        decoration: BoxDecoration(
          color: selected
              ? colors.primary.withValues(alpha: 0.18)
              : colors.onSurface.withValues(alpha: 0.06),
          borderRadius: BorderRadius.circular(12),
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
            fontSize: 12,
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
    this.onCopyOtp,
    required this.onCopyBody,
    required this.onDelete,
  });

  final MirroredNotificationItem item;
  final String timeText;
  final Color cardColor;
  final Color borderColor;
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
      padding: const EdgeInsets.all(13),
      decoration: BoxDecoration(
        color: cardColor,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: borderColor),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                decoration: BoxDecoration(
                  color: dirColor.withValues(alpha: 0.14),
                  borderRadius: BorderRadius.circular(6),
                ),
                child: Text(
                  item.isOutgoing
                      ? '发出 · ${item.targetSummary}'
                      : '来自 ${item.sourceDeviceName}',
                  style: TextStyle(
                    fontFamily: OsmiumTheme.fontFamily,
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                    color: dirColor,
                  ),
                ),
              ),
              const SizedBox(width: 6),
              if (item.appName.isNotEmpty)
                Flexible(
                  child: Text(
                    item.appName,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontFamily: OsmiumTheme.fontFamily,
                      fontSize: 11.5,
                      color: colors.onSurface.withValues(alpha: 0.56),
                    ),
                  ),
                ),
              const Spacer(),
              Text(
                timeText,
                style: TextStyle(
                  fontFamily: OsmiumTheme.fontFamily,
                  fontSize: 11,
                  color: colors.onSurface.withValues(alpha: 0.45),
                ),
              ),
            ],
          ),
          const SizedBox(height: 7),
          if (item.title.isNotEmpty)
            Text(
              item.title,
              style: TextStyle(
                fontFamily: OsmiumTheme.fontFamily,
                fontSize: 14.5,
                fontWeight: FontWeight.w600,
                color: colors.onSurface,
              ),
            ),
          if (item.body.isNotEmpty && item.body != item.title) ...[
            const SizedBox(height: 3),
            Text(
              item.body,
              style: TextStyle(
                fontFamily: OsmiumTheme.fontFamily,
                fontSize: 13.5,
                height: 1.4,
                color: colors.onSurface.withValues(alpha: 0.78),
              ),
            ),
          ],
          const SizedBox(height: 9),
          Row(
            children: [
              if (onCopyOtp != null) ...[
                GestureDetector(
                  onTap: onCopyOtp,
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 5,
                    ),
                    decoration: BoxDecoration(
                      color: colors.primary,
                      borderRadius: BorderRadius.circular(9),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const Icon(
                          Icons.key_rounded,
                          size: 13.5,
                          color: Colors.white,
                        ),
                        const SizedBox(width: 5),
                        Text(
                          '复制验证码 ${item.otpCode}',
                          style: const TextStyle(
                            fontFamily: OsmiumTheme.fontFamily,
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                            color: Colors.white,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(width: 8),
              ],
              GestureDetector(
                onTap: onCopyBody,
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 9,
                    vertical: 5,
                  ),
                  decoration: BoxDecoration(
                    color: colors.onSurface.withValues(alpha: 0.08),
                    borderRadius: BorderRadius.circular(9),
                  ),
                  child: Text(
                    '复制全文',
                    style: TextStyle(
                      fontFamily: OsmiumTheme.fontFamily,
                      fontSize: 11.5,
                      color: colors.onSurface.withValues(alpha: 0.8),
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
                    fontSize: 10.5,
                    color: colors.onSurface.withValues(alpha: 0.42),
                  ),
                ),
              const SizedBox(width: 6),
              GestureDetector(
                onTap: onDelete,
                child: Icon(
                  Icons.delete_outline_rounded,
                  size: 17,
                  color: colors.onSurface.withValues(alpha: 0.45),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
