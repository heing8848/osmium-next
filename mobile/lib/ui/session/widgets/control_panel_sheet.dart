import 'dart:math' as math;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/physics.dart';
import 'package:flutter_miuix/miuix.dart';

import '../../../core/constants/osmium_constants.dart';
import '../../../core/layout/device_form_factor.dart';
import '../../../core/models/host_status.dart';
import '../../../core/models/osmium_settings.dart';
import '../../../core/models/session_scenarios.dart';
import '../../../core/theme/osmium_motion.dart';
import '../../../core/theme/osmium_theme.dart';
import '../../../core/utils/platform_info.dart';
import '../../../services/session/aux_channel.dart';
import '../../../services/session/remote_session_controller.dart';
import 'session_signals.dart';
import 'virtual_keyboard_overlay.dart';

/// Frosted session secondary menu docked flush against the [SessionRail].
/// Slides out from the right rail in landscape and up from the bottom rail in portrait.
class ControlPanelSheet extends StatefulWidget {
  static const Key surfaceKey = ValueKey('control-panel-surface');

  const ControlPanelSheet({
    super.key,
    required this.controller,
    required this.signals,
    required this.settings,
    required this.onSettingsChanged,
    required this.onOpenKeyboard,
    this.onOpenFileTransfer,
    this.onSendSavedPassword,
    this.onOpenPasswordSettings,
    required this.onClose,
    required this.onDisconnect,
    this.railInset = 0,
    this.visible = true,
  });

  final RemoteSessionController controller;
  final SessionSignals signals;

  /// Thickness occupied by the adjacent docked [SessionRail] along its edge
  /// (width in landscape, height in portrait, including safe-area inset).
  final double railInset;

  /// Kept mounted while false so the sheet can spring away instead of vanishing.
  final bool visible;
  final OsmiumSettings settings;
  final ValueChanged<OsmiumSettings> onSettingsChanged;
  final ValueChanged<KeyboardOverlayMode> onOpenKeyboard;
  final VoidCallback? onOpenFileTransfer;
  final VoidCallback? onSendSavedPassword;
  final VoidCallback? onOpenPasswordSettings;
  final VoidCallback onClose;
  final VoidCallback onDisconnect;

  @override
  State<ControlPanelSheet> createState() => _ControlPanelSheetState();
}

class _ControlPanelSheetState extends State<ControlPanelSheet>
    with TickerProviderStateMixin {
  late final AnimationController _slide;
  late final AnimationController _dragSpring;
  double _dragExtent = 0;

  /// A restart or shutdown waiting to be confirmed.
  _PendingPower? _confirm;

  @override
  void initState() {
    super.initState();
    _slide =
        AnimationController(
          vsync: this,
          duration: OsmiumMotion.pagePush,
          reverseDuration: OsmiumMotion.pagePop,
          value: widget.visible ? 1 : 0,
        )..addStatusListener((status) {
          if (status == AnimationStatus.dismissed &&
              mounted &&
              _dragExtent > 0) {
            setState(() => _dragExtent = 0);
          }
        });
    _dragSpring = AnimationController.unbounded(vsync: this, value: 0)
      ..addListener(() {
        if (mounted) setState(() => _dragExtent = _dragSpring.value);
      });
  }

  @override
  void didUpdateWidget(covariant ControlPanelSheet oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.visible == oldWidget.visible) return;
    _confirm = null;
    if (widget.visible) {
      // Reopening: drop any leftover drag offset and come back up.
      _dragSpring.stop();
      setState(() => _dragExtent = 0);
      if (OsmiumMotion.reduced(context)) {
        _slide.value = 1;
      } else {
        _slide.forward();
      }
    } else if (OsmiumMotion.reduced(context)) {
      setState(() => _dragExtent = 0);
      _slide.value = 0;
    } else {
      // Keep the drag offset so a drag-dismiss continues downwards smoothly.
      _slide.reverse();
    }
  }

  @override
  void dispose() {
    _slide.dispose();
    _dragSpring.dispose();
    super.dispose();
  }

  double _panelWidth(Size size) {
    final targetW = DeviceLayoutResolver.of(
      context,
      override: widget.settings.formFactorOverride,
    ).ui.sessionDrawerWidth;
    return math.min(targetW, math.max(240.0, size.width - widget.railInset - 40));
  }

  double _portraitMaxHeight(Size size, EdgeInsets pad) => math.min(
    size.height * 0.72,
    math.max(200.0, size.height - widget.railInset - pad.top - 16),
  );

  double get _dismissExtent {
    final size = MediaQuery.sizeOf(context);
    final pad = MediaQuery.paddingOf(context);
    return size.width > size.height
        ? _panelWidth(size)
        : _portraitMaxHeight(size, pad);
  }

  void _onDragUpdate(DragUpdateDetails details) {
    final delta = details.primaryDelta ?? 0;
    // Only the dismiss direction resists; the other way is rubber-banded.
    setState(() {
      _dragExtent = _dragExtent + delta > 0 ? _dragExtent + delta : 0;
    });
  }

  void _onDragEnd(DragEndDetails details) {
    final velocity = details.primaryVelocity ?? 0;
    if (_dragExtent > _dismissExtent * 0.24 || velocity > 700) {
      widget.onClose();
      return;
    }
    if (OsmiumMotion.reduced(context)) {
      setState(() => _dragExtent = 0);
      return;
    }
    _dragSpring.animateWith(
      SpringSimulation(OsmiumMotion.sheetExit, _dragExtent, 0, velocity * 0.35),
    );
  }

  void _openFileManager() {
    widget.onClose();
    widget.onOpenFileTransfer?.call();
  }

  @override
  Widget build(BuildContext context) {
    final size = MediaQuery.sizeOf(context);
    final pad = MediaQuery.paddingOf(context);
    final isLandscape = size.width > size.height;
    final panelWidth = _panelWidth(size);
    final portraitMaxHeight = _portraitMaxHeight(size, pad);
    final extent = isLandscape ? panelWidth : portraitMaxHeight;

    return AnimatedBuilder(
      animation: Listenable.merge([_slide, _dragSpring]),
      builder: (context, child) {
        final t = _slide.value.clamp(0.0, 1.0);
        if (t == 0 && _dragExtent <= 0) return const SizedBox.shrink();
        final curve = _slide.status == AnimationStatus.reverse
            ? OsmiumMotion.exitCurve
            : OsmiumMotion.pushCurve;
        final eased = curve.transform(t).clamp(0.0, 1.0);
        final offset = (1 - eased) * extent;
        final dx = isLandscape ? offset + _dragExtent : 0.0;
        final dy = isLandscape ? 0.0 : offset + _dragExtent;
        return IgnorePointer(
          ignoring: t < 0.02 && _dragExtent <= 0,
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
                      child: GestureDetector(
                        onTap: () {},
                        onHorizontalDragUpdate: isLandscape
                            ? _onDragUpdate
                            : null,
                        onHorizontalDragEnd: isLandscape ? _onDragEnd : null,
                        onVerticalDragUpdate: isLandscape
                            ? null
                            : _onDragUpdate,
                        onVerticalDragEnd: isLandscape ? null : _onDragEnd,
                        child: child,
                      ),
                    ),
                  ),
                ),
              ),
              AnimatedSwitcher(
                duration: OsmiumMotion.durationOr(context, OsmiumMotion.small),
                switchInCurve: Curves.easeOutCubic,
                switchOutCurve: Curves.easeInCubic,
                transitionBuilder: (child, animation) => FadeTransition(
                  opacity: animation,
                  child: ScaleTransition(
                    scale: Tween<double>(begin: 0.94, end: 1).animate(animation),
                    child: child,
                  ),
                ),
                child: switch (_confirm) {
                  null => const SizedBox.shrink(),
                  final pending => _PowerConfirm(
                    key: ValueKey(pending),
                    pending: pending,
                    hostName: widget.signals.hostName.value,
                    onCancel: () => setState(() => _confirm = null),
                    onConfirm: () {
                      if (_confirm != pending) return;
                      OsmiumHaptics.confirm();
                      widget.controller.sendSystemAction(pending.code);
                      setState(() => _confirm = null);
                      widget.onClose();
                    },
                  ),
                },
              ),
            ],
          ),
        );
      },
      child: ListenableBuilder(
        listenable: widget.signals.revision,
        builder: (context, _) {
          final scrollView = SingleChildScrollView(
            padding: EdgeInsets.only(
              top: 10,
              bottom: (isLandscape ? pad.bottom : 0) + 14,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const _SectionTitle('操作', first: true),
                _buildControlGroup(),
                const _SectionTitle('设备形态与折叠底座'),
                _buildFormFactorGroup(),
                const _SectionTitle('显示'),
                _buildDisplayGroup(),
                const _SectionTitle('声音与传输'),
                _buildAudioTransferGroup(),
                const _SectionTitle('系统'),
                _buildSystemGroup(),
              ],
            ),
          );

          return SizedBox(
            width: isLandscape ? panelWidth : double.infinity,
            height: isLandscape ? double.infinity : null,
            child: ConstrainedBox(
              constraints: isLandscape
                  ? const BoxConstraints.expand()
                  : BoxConstraints(maxHeight: portraitMaxHeight),
              child: _PanelShell(
                surfaceKey: ControlPanelSheet.surfaceKey,
                docked: true,
                isLandscape: isLandscape,
                child: Padding(
                  padding: EdgeInsets.fromLTRB(
                    14,
                    isLandscape ? pad.top + 14 : 8,
                    14,
                    0,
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
                        const SizedBox(height: 12),
                      ],
                      _buildHeader(),
                      const SizedBox(height: 14),
                      _buildQuickTiles(),
                      const SizedBox(height: 12),
                      Container(
                        height: 0.75,
                        color: OsmiumColors.sessionGlassHairline,
                      ),
                      if (isLandscape)
                        Expanded(child: scrollView)
                      else
                        Flexible(child: scrollView),
                    ],
                  ),
                ),
              ),
            ),
          );
        },
      ),
    );
  }

  Widget _buildHeader() {
    return Row(
      children: [
        Expanded(
          child: ValueListenableBuilder<String>(
            valueListenable: widget.signals.hostName,
            builder: (context, name, _) => Text(
              name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                fontFamily: OsmiumTheme.fontFamily,
                fontSize: 16,
                fontWeight: FontWeight.w600,
                height: 1.25,
                color: Colors.white,
              ),
            ),
          ),
        ),
        const SizedBox(width: 10),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
          decoration: BoxDecoration(
            color: OsmiumColors.accentOnGlass.withValues(alpha: 0.14),
            borderRadius: BorderRadius.circular(7),
            border: Border.all(
              color: OsmiumColors.accentOnGlass.withValues(alpha: 0.28),
              width: 0.75,
            ),
          ),
          child: ValueListenableBuilder<SessionStatsSnapshot>(
            valueListenable: widget.signals.stats,
            builder: (context, stats, _) => Text(
              '${stats.routeLabel} ${stats.rttMs}ms',
              style: OsmiumTheme.monoStyle(
                fontSize: 10.5,
                fontWeight: FontWeight.w600,
                color: OsmiumColors.accentOnGlass,
              ),
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildQuickTiles() {
    final ctrl = widget.controller;
    final tiles = [
      _QuickTile(
        icon: Icons.logout_rounded,
        label: '退出远控',
        danger: true,
        onTap: widget.onDisconnect,
      ),
      _QuickTile(
        icon: Icons.screen_rotation_rounded,
        label: switch (ctrl.orientationMode) {
          1 => '竖屏',
          2 => '横屏',
          _ => '跟随系统',
        },
        active: ctrl.orientationMode != 0,
        onTap: () async {
          await ctrl.cycleOrientation();
          widget.onSettingsChanged(
            widget.settings.copyWith(
              screenOrientationMode: ctrl.orientationMode,
            ),
          );
        },
      ),
      _QuickTile(
        icon: ctrl.audioMuted
            ? Icons.volume_off_rounded
            : Icons.volume_up_rounded,
        label: '声音',
        active: !ctrl.audioMuted,
        onTap: () {
          ctrl.toggleMute();
          widget.onSettingsChanged(
            widget.settings.copyWith(enableAudio: !ctrl.audioMuted),
          );
        },
      ),
      _QuickTile(
        icon: ctrl.viewOnly
            ? Icons.visibility_rounded
            : Icons.visibility_outlined,
        label: '仅观看',
        active: ctrl.viewOnly,
        onTap: ctrl.viewOnlyLocked ? null : ctrl.toggleViewOnly,
      ),
      _QuickTile(
        icon: Icons.refresh_rounded,
        label: '刷新画面',
        onTap: () {
          ctrl.requestIdr();
          widget.onClose();
        },
      ),
    ];
    return Row(
      children: [
        for (var i = 0; i < tiles.length; i++) ...[
          if (i > 0) const SizedBox(width: 8),
          Expanded(child: tiles[i]),
        ],
      ],
    );
  }

  Widget _buildControlGroup() {
    final s = widget.settings;
    final ctrl = widget.controller;
    final isDirect = s.controlMode == ControlMode.directTouch;
    final isPrecision = s.controlMode == ControlMode.precisionMouse;
    final isGame = s.controlMode == ControlMode.gameRelative;

    return _Group(
      children: [
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 8),
          child: _Segmented(
            height: 38,
            labels: const ['屏幕触控', '鼠标指针', '游戏视角'],
            icons: const [
              Icons.touch_app_rounded,
              Icons.near_me_rounded,
              Icons.sports_esports_rounded,
            ],
            selected: s.controlMode.index.clamp(0, 2),
            onSelect: (i) => widget.onSettingsChanged(
              s.copyWith(controlMode: ControlMode.values[i.clamp(0, 2)]),
            ),
          ),
        ),
        _ToggleRow(
          label: '3D 游戏自动切相对视角',
          subtitle: ctrl.hostStatus.virtualMouseHardware
              ? '硬件 HID 键鼠已就绪 · 检测到锁视角自动启用 360° 转向'
              : '检测到电脑游戏隐藏/锁定光标时自动启用 360° 转向',
          value: s.autoGameRelativeMouse,
          onChanged: (v) => widget.onSettingsChanged(
            s.copyWith(autoGameRelativeMouse: v),
          ),
        ),
        if (isDirect) ...[
          _ToggleRow(
            label: '游戏自动硬件直触拖拽',
            subtitle: s.autoGameDirectTouch
                ? '已开启：检测到 PC 游戏时自动走硬件鼠标并支持单指直接拖拽/拾取，桌面仍保持单指滚轮'
                : '关闭时游戏内也遵循下方手动设置',
            value: s.autoGameDirectTouch,
            onChanged: (v) => widget.onSettingsChanged(
              s.copyWith(autoGameDirectTouch: v),
            ),
          ),
          if (!s.nativeWindowsTouch)
            _ToggleRow(
              label: '全局单指滑屏直接拖拽',
              subtitle: s.directTouchDragMode
                  ? '已开启（桌面与游戏均适用）：单指滑屏按住左键拖动，双指滑动滚轮'
                  : '默认关闭：桌面单指上下滑滚动页面 · 游戏场景自动单指拖拽',
              value: s.directTouchDragMode,
              onChanged: (v) => widget.onSettingsChanged(
                s.copyWith(directTouchDragMode: v),
              ),
            ),
          _ToggleRow(
            label: 'Windows 原生触屏（仅手写/白板）',
            subtitle: s.nativeWindowsTouch
                ? '已开启 PT_TOUCH（仅非游戏桌面生效；Unity/PC 游戏将自动保持硬件鼠标）'
                : '推荐关闭：采用硬件 HID 鼠标直触（完美兼容 PC 游戏与桌面滚动）',
            value: s.nativeWindowsTouch,
            onChanged: (v) => widget.onSettingsChanged(
              s.copyWith(nativeWindowsTouch: v),
            ),
          ),
          if (s.nativeWindowsTouch)
            _ToggleRow(
              label: '允许电脑平板虚拟键盘',
              subtitle: '关闭可避免与当前输入法键盘重叠',
              value: s.allowHostTabletKeyboard,
              onChanged: (v) => widget.onSettingsChanged(
                s.copyWith(allowHostTabletKeyboard: v),
              ),
            ),
        ],
        if (!isDirect) ...[
          _SliderRow(
            label: isGame ? '视角灵敏度' : '指针速度',
            valueText: '${s.cursorSensitivity.toStringAsFixed(2)}x',
            value: s.cursorSensitivity,
            min: 0.4,
            max: 2.5,
            onChanged: (v) =>
                widget.onSettingsChanged(s.copyWith(cursorSensitivity: v)),
          ),
          if (isPrecision) ...[
            _ToggleRow(
              label: '悬浮鼠标按键栏',
              subtitle: '提供左/右键按住拖拽、中键自由拖与滚轮上下拖条',
              value: s.showPrecisionMousePad,
              onChanged: (v) => widget.onSettingsChanged(
                s.copyWith(showPrecisionMousePad: v),
              ),
            ),
            _ToggleRow(
              label: '放大镜',
              subtitle: '支持「轻点一下再按住拖」与「长按拖动物件」',
              value: s.precisionMagnifierEnabled,
              onChanged: (v) => widget.onSettingsChanged(
                s.copyWith(precisionMagnifierEnabled: v),
              ),
            ),
          ],
        ],
        _SliderRow(
          label: '滚轮灵敏度',
          valueText: '${s.scrollSensitivity.toStringAsFixed(2)}x',
          value: s.scrollSensitivity.clamp(0.4, 2.5),
          min: 0.4,
          max: 2.5,
          onChanged: (v) =>
              widget.onSettingsChanged(s.copyWith(scrollSensitivity: v)),
        ),
        _ToggleRow(
          label: '反转滚轮方向',
          value: s.reverseScrollDirection,
          onChanged: (v) =>
              widget.onSettingsChanged(s.copyWith(reverseScrollDirection: v)),
        ),
        _ToggleRow(
          label: '双指缩放',
          subtitle: '双指捏合缩放，放大后双指拖动平移画面，单指保持原操控',
          value: s.pinchZoomEnabled,
          onChanged: (v) =>
              widget.onSettingsChanged(s.copyWith(pinchZoomEnabled: v)),
        ),
        _ToggleRow(
          label: '触控自动弹收键盘',
          subtitle: '触控模式下点输入框自动弹起，点外部自动收起',
          value: s.autoShowIme,
          onChanged: (v) =>
              widget.onSettingsChanged(s.copyWith(autoShowIme: v)),
        ),
        _LabeledRow(
          label: '默认弹出键盘',
          child: _Segmented(
            key: const ValueKey<String>('controlPanelPreferredKeyboardSeg'),
            labels: [
              DeviceLayoutResolver.of(
                context,
                override: s.formFactorOverride,
              ).systemKeyboardShortLabel,
              '电脑键盘',
            ],
            selected: s.preferredKeyboardType.index,
            onSelect: (i) => widget.onSettingsChanged(
              s.copyWith(
                preferredKeyboardType:
                    PreferredKeyboardType.values[i.clamp(0, 1)],
              ),
            ),
          ),
        ),
        _LabeledRow(
          label: '工具栏样式',
          child: _Segmented(
            labels: const ['悬浮球', '悬浮胶囊', '经典栏'],
            selected: s.toolbarLayoutStyle.index,
            onSelect: (i) => widget.onSettingsChanged(
              s.copyWith(
                toolbarLayoutStyle: ToolbarLayoutStyle.values[i.clamp(0, 2)],
              ),
            ),
          ),
        ),
        if (s.toolbarLayoutStyle != ToolbarLayoutStyle.edgeRail)
          _SliderRow(
            label: '悬浮透明度',
            valueText: '${(s.floatingBubbleOpacity * 100).round()}%',
            value: s.floatingBubbleOpacity.clamp(0.25, 1.0),
            min: 0.25,
            max: 1.0,
            onChanged: (v) =>
                widget.onSettingsChanged(s.copyWith(floatingBubbleOpacity: v)),
          ),
        if (!PlatformInfo.isIOS)
          _ToggleRow(
            label: '外接鼠标捕获',
            value: ctrl.pointerCaptureActive,
            onChanged: (_) async {
              await ctrl.togglePointerCapture();
              if (mounted) {
                widget.onSettingsChanged(
                  s.copyWith(pointerCaptureEnabled: ctrl.pointerCaptureActive),
                );
              }
            },
          ),
        Padding(
          padding: const EdgeInsets.only(top: 4, bottom: 8),
          child: Row(
            children: [
              Expanded(
                child: _GroupButton(
                  icon: Icons.keyboard_alt_outlined,
                  label: DeviceLayoutResolver.of(
                    context,
                    override: s.formFactorOverride,
                  ).systemKeyboardShortLabel,
                  onTap: () {
                    widget.onClose();
                    widget.onOpenKeyboard(KeyboardOverlayMode.systemIme);
                  },
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: _GroupButton(
                  icon: Icons.keyboard_rounded,
                  label: '电脑键盘',
                  onTap: () {
                    widget.onClose();
                    widget.onOpenKeyboard(KeyboardOverlayMode.pcFull);
                  },
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildFormFactorGroup() {
    final s = widget.settings;
    final layout = DeviceLayoutResolver.of(
      context,
      override: s.formFactorOverride,
      autoTabletopDock: s.foldableAutoTabletopDock,
      squareBottomDock: s.foldableSquareBottomDock,
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: Row(
            children: [
              const Icon(
                Icons.devices_fold_rounded,
                size: 14,
                color: OsmiumColors.accentOnGlass,
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  '当前形态：${layout.badgeLabel}',
                  style: TextStyle(
                    fontFamily: OsmiumTheme.fontFamily,
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: Colors.white.withValues(alpha: 0.85),
                  ),
                ),
              ),
            ],
          ),
        ),
        Wrap(
          spacing: 6,
          runSpacing: 6,
          children: [
            for (final mode in FormFactorOverride.values)
              GestureDetector(
                onTap: () {
                  OsmiumHaptics.selection();
                  widget.onSettingsChanged(
                    s.copyWith(formFactorOverride: mode),
                  );
                },
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 6,
                  ),
                  decoration: BoxDecoration(
                    color: s.formFactorOverride == mode
                        ? OsmiumColors.accentOnGlass.withValues(alpha: 0.28)
                        : Colors.white.withValues(alpha: 0.08),
                    borderRadius: BorderRadius.circular(9),
                    border: Border.all(
                      color: s.formFactorOverride == mode
                          ? OsmiumColors.accentOnGlass
                          : Colors.white.withValues(alpha: 0.10),
                      width: 0.8,
                    ),
                  ),
                  child: Text(
                    mode.shortLabel,
                    style: TextStyle(
                      fontFamily: OsmiumTheme.fontFamily,
                      fontSize: 11.5,
                      fontWeight: s.formFactorOverride == mode
                          ? FontWeight.w700
                          : FontWeight.w500,
                      color: s.formFactorOverride == mode
                          ? Colors.white
                          : Colors.white.withValues(alpha: 0.78),
                    ),
                  ),
                ),
              ),
          ],
        ),
        const SizedBox(height: 8),
        if (!PlatformInfo.isApple)
          _ToggleRow(
            label: '半折悬停自动展开底座',
            value: s.foldableAutoTabletopDock,
            onChanged: (v) => widget.onSettingsChanged(
              s.copyWith(foldableAutoTabletopDock: v),
            ),
          ),
        _ToggleRow(
          label:
              '${DeviceLayoutResolver.of(context, override: s.formFactorOverride).deviceNoun}人体工学操控翼 / 快捷栏',
          value: s.tabletShortcutBarEnabled,
          onChanged: (v) => widget.onSettingsChanged(
            s.copyWith(tabletShortcutBarEnabled: v),
          ),
        ),
        if (s.tabletShortcutBarEnabled)
          _LabeledRow(
            label: '布局',
            child: _Segmented(
              labels: [
                for (final p in TabletDockPlacement.values) p.shortLabel,
              ],
              selected: s.tabletDockPlacement.index.clamp(
                0,
                TabletDockPlacement.values.length - 1,
              ),
              onSelect: (i) {
                widget.onSettingsChanged(
                  s.copyWith(
                    tabletDockPlacement: TabletDockPlacement.values[i],
                  ),
                );
              },
            ),
          ),
      ],
    );
  }

  Widget _buildDisplayGroup() {
    final s = widget.settings;
    final ctrl = widget.controller;
    final displays = ctrl.hostStatus.displays;
    final hostStatus = ctrl.hostStatus;
    final virtualOn = hostStatus.virtualDisplayActive;
    final resolutions = virtualOn
        ? ctrl.computeAspectMatchedResolutions()
        : const [
            (1280, 720, '720P'),
            (1920, 1080, '1080P'),
            (2560, 1440, '2K'),
            (3840, 2160, '4K'),
          ];
    const fps = OsmiumConstants.fpsPresets;
    const virtualDpis = [100, 125, 150, 175, 200, 225, 250, 300, 350];
    final matched = ctrl.computeDeviceMatchedResolution();
    final activeDpi = virtualOn && hostStatus.virtualDisplayDpiPercent >= 100
        ? hostStatus.virtualDisplayDpiPercent
        : s.virtualDisplayDpiPercent;
    final activeOrient = virtualOn
        ? hostStatus.virtualDisplayOrientation
        : s.virtualDisplayOrientation;
    final activeProj = virtualOn
        ? hostStatus.virtualDisplayProjectionMode.clamp(0, 3)
        : s.virtualDisplayProjectionMode.clamp(0, 3);
    final deviceNoun = DeviceLayoutResolver.of(
      context,
      override: s.formFactorOverride,
    ).deviceNoun;

    void applyVideo(OsmiumSettings next) {
      widget.onSettingsChanged(next);
      ctrl.applySettings(next, updateVideo: true);
    }

    return _Group(
      children: [
        if (!ctrl.viewOnly) ...[
          _ToggleRow(
            label: '超级虚拟屏',
            value: virtualOn,
            onChanged: (v) {
              widget.onSettingsChanged(s.copyWith(enableVirtualDisplay: v));
              ctrl.configureVirtualDisplay(
                enabled: v,
                projectionMode: s.virtualDisplayProjectionMode,
              );
            },
          ),
          _LabeledRow(
            label: '投影模式',
            child: _Segmented(
              key: const ValueKey<String>('vddProjectionModeSegmented'),
              labels: VirtualDisplayProjectionModes.shortLabels,
              selected: activeProj,
              onSelect: (mode) {
                final next = s.copyWith(
                  enableVirtualDisplay: true,
                  virtualDisplayProjectionMode: mode,
                );
                widget.onSettingsChanged(next);
                ctrl.applySettings(next);
                ctrl.configureVirtualDisplay(
                  enabled: true,
                  projectionMode: mode,
                );
              },
            ),
          ),
          Padding(
            padding: const EdgeInsets.only(left: 4, right: 4, bottom: 8),
            child: Text(
              VirtualDisplayProjectionModes.description(
                activeProj,
                deviceNoun: deviceNoun,
              ),
              style: TextStyle(
                fontFamily: OsmiumTheme.fontFamily,
                fontSize: 11.5,
                height: 1.35,
                color: Colors.white.withValues(alpha: 0.54),
              ),
            ),
          ),
          _ToggleRow(
            label: '匹配本机比例 (${matched.$1}×${matched.$2})',
            value: s.virtualDisplayMatchDeviceScreen,
            onChanged: (v) {
              final next = s.copyWith(virtualDisplayMatchDeviceScreen: v);
              widget.onSettingsChanged(next);
              ctrl.applySettings(next);
              if (virtualOn) {
                ctrl.configureVirtualDisplay(enabled: true);
              }
            },
          ),
          _LabeledRow(
            label: '缩放',
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                children: [
                  for (final d in virtualDpis) ...[
                    _ScalePill(
                      label: '$d%',
                      selected: activeDpi == d,
                      onTap: () {
                        final next = s.copyWith(virtualDisplayDpiPercent: d);
                        widget.onSettingsChanged(next);
                        ctrl.applySettings(next);
                        if (virtualOn) {
                          ctrl.configureVirtualDisplay(
                            enabled: true,
                            dpiPercent: d,
                          );
                        }
                      },
                    ),
                    const SizedBox(width: 5),
                  ],
                ],
              ),
            ),
          ),
          if (!PlatformInfo.isMacOS)
            _ToggleRow(
              label:
                  '跟随${DeviceLayoutResolver.of(context, override: s.formFactorOverride).deviceNoun}方向旋转',
              value: s.virtualDisplayAutoOrientation,
              onChanged: (v) {
                final next = s.copyWith(virtualDisplayAutoOrientation: v);
                widget.onSettingsChanged(next);
                ctrl.applySettings(next);
                if (virtualOn && v) {
                  ctrl.configureVirtualDisplay(enabled: true, silentToast: true);
                }
              },
            ),
          _LabeledRow(
            label: '方向',
            child: _Segmented(
              labels: const ['横0°', '竖90°', '横180°', '竖270°'],
              selected: activeOrient.clamp(0, 3),
              onSelect: (i) {
                final next = s.copyWith(
                  virtualDisplayAutoOrientation: false,
                  virtualDisplayOrientation: i,
                );
                widget.onSettingsChanged(next);
                ctrl.applySettings(next);
                if (virtualOn) {
                  ctrl.configureVirtualDisplay(enabled: true, orientation: i);
                }
              },
            ),
          ),
        ],
        if (displays.length > 1)
          _LabeledRow(
            label: '显示器',
            child: _Segmented(
              labels: [for (final d in displays) '${d.index + 1}'],
              selected: displays.indexWhere(
                (d) => d.index == ctrl.hostStatus.activeDisplayIndex,
              ),
              onSelect: (i) => ctrl.switchDisplay(displays[i].index),
            ),
          ),
        _LabeledRow(
          label: '分辨率',
          child: SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              children: [
                for (var i = 0; i < resolutions.length; i++) ...[
                  _ScalePill(
                    label: resolutions[i].$3,
                    selected: virtualOn
                        ? (s.virtualDisplayMatchDeviceScreen
                            ? i == 0
                            : (s.desiredWidth == resolutions[i].$1 &&
                                s.desiredHeight == resolutions[i].$2))
                        : (s.desiredWidth == resolutions[i].$1 &&
                            s.desiredHeight == resolutions[i].$2),
                    onTap: () {
                      final isNativeMatch = virtualOn && i == 0;
                      applyVideo(
                        s.copyWith(
                          desiredWidth: resolutions[i].$1,
                          desiredHeight: resolutions[i].$2,
                          virtualDisplayMatchDeviceScreen: virtualOn
                              ? isNativeMatch
                              : s.virtualDisplayMatchDeviceScreen,
                        ),
                      );
                      if (virtualOn && !ctrl.viewOnly) {
                        ctrl.configureVirtualDisplay(
                          enabled: true,
                          width: resolutions[i].$1,
                          height: resolutions[i].$2,
                        );
                      }
                    },
                  ),
                  const SizedBox(width: 5),
                ],
              ],
            ),
          ),
        ),
        _LabeledRow(
          label: '帧率',
          child: _Segmented(
            mono: true,
            labels: [for (final f in fps) '$f'],
            selected: fps.indexOf(s.desiredFps),
            onSelect: (i) => applyVideo(s.copyWith(desiredFps: fps[i])),
          ),
        ),
        _ToggleRow(
          label: '自动码率',
          value: s.autoBitrate,
          onChanged: (v) => applyVideo(
            s.copyWith(
              autoBitrate: v,
              desiredBitrateKbps: v ? null : s.streamBitrateKbps.clamp(2000, 50000),
            ),
          ),
        ),
        if (!s.autoBitrate)
          _SliderRow(
            label: '码率',
            valueText:
                '${(s.desiredBitrateKbps / 1000).toStringAsFixed(0)} Mbps',
            value: (s.desiredBitrateKbps / 1000.0).clamp(2.0, 50.0),
            min: 2.0,
            max: 50.0,
            onChanged: (v) =>
                applyVideo(s.copyWith(desiredBitrateKbps: v.round() * 1000)),
          ),
        _ToggleRow(
          label: 'HDR',
          value: s.enableHdr,
          onChanged: (v) => applyVideo(s.copyWith(enableHdr: v)),
        ),
        _ToggleRow(
          label: 'YUV 4:4:4',
          value: s.enableYuv444,
          onChanged: (v) => applyVideo(s.copyWith(enableYuv444: v)),
        ),
        _LabeledRow(
          label: 'OSD',
          child: _Segmented(
            labels: const ['关', '简', '标', '详'],
            selected: OsdLevel.values.indexOf(s.osdLevel),
            onSelect: (i) => widget.onSettingsChanged(
              s.copyWith(osdLevel: OsdLevel.values[i]),
            ),
          ),
        ),
        if (s.enableConnectionDiagnostics)
          Padding(
            padding: const EdgeInsets.only(top: 4, bottom: 8),
            child: Text(
              '链路诊断：${ctrl.diagnostics.summaryLine}',
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: OsmiumTheme.monoStyle(
                fontSize: 11,
                color: Colors.white.withValues(alpha: 0.68),
              ),
            ),
          ),
      ],
    );
  }

  Widget _buildAudioTransferGroup() {
    final ctrl = widget.controller;

    return _Group(
      children: [
        _ToggleRow(
          label: '麦克风穿透',
          subtitle: '已自动记住开关状态，下次重连自动恢复',
          value: ctrl.micEnabled,
          onChanged: (_) async {
            await ctrl.toggleMicPassthrough();
            if (mounted) {
              widget.onSettingsChanged(
                widget.settings.copyWith(enableVirtualMic: ctrl.micEnabled),
              );
            }
          },
        ),
        _ToggleRow(
          label: '虚拟声卡（被控端静音）',
          value: ctrl.virtualSpeaker,
          onChanged: (_) {
            ctrl.toggleVirtualSpeaker();
            widget.onSettingsChanged(
              widget.settings.copyWith(muteHostSpeakers: ctrl.virtualSpeaker),
            );
          },
        ),
        _ToggleRow(
          label: '自动共享剪贴板',
          value: widget.settings.sharedClipboardEnabled,
          onChanged: (v) => widget.onSettingsChanged(
            widget.settings.copyWith(sharedClipboardEnabled: v),
          ),
        ),
        if (ctrl.hostStatus.allowPrivacyScreen)
          _ToggleRow(
            label: '被控端隐私幕布',
            subtitle: '遮蔽被控端物理显示器（自动记住）',
            value: ctrl.hostStatus.privacyScreenActive,
            onChanged: (v) {
              ctrl.setPrivacyScreenEnabled(v);
              widget.onSettingsChanged(
                widget.settings.copyWith(autoPrivacyScreen: v),
              );
            },
          ),
        Padding(
          padding: const EdgeInsets.only(top: 4, bottom: 8),
          child: Column(
            children: [
              Row(
                children: [
                  Expanded(
                    child: _GroupButton(
                      icon: Icons.content_paste_go_rounded,
                      label: '同步剪贴板',
                      onTap: () {
                        ctrl.pushLocalClipboard();
                        widget.onClose();
                      },
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: _GroupButton(
                      icon: Icons.image_outlined,
                      label: '传图到剪贴板',
                      onTap: () async {
                        widget.onClose();
                        final picked = await FilePicker.platform.pickFiles(
                          type: FileType.image,
                          allowMultiple: false,
                        );
                        final path = picked?.files.firstOrNull?.path;
                        if (path != null && path.isNotEmpty) {
                          await ctrl.pushPickedClipboardImage(path);
                        }
                      },
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              _GroupButton(
                icon: Icons.folder_copy_outlined,
                label: '文件传输',
                onTap: _openFileManager,
              ),
            ],
          ),
        ),
        ValueListenableBuilder<AuxTransferProgressEvent?>(
          valueListenable: widget.signals.transfer,
          builder: (context, progress, _) {
            return AnimatedSize(
              duration: OsmiumMotion.durationOr(context, OsmiumMotion.small),
              curve: MiuixMotion.standardDecelerate,
              alignment: Alignment.topCenter,
              child: progress == null
                  ? const SizedBox(width: double.infinity)
                  : Padding(
                      padding: const EdgeInsets.only(bottom: 10),
                      child: _TransferProgress(progress: progress),
                    ),
            );
          },
        ),
      ],
    );
  }

  Widget _buildSystemGroup() {
    final ctrl = widget.controller;

    Widget action(
      IconData icon,
      String label,
      VoidCallback onTap, {
      bool danger = false,
    }) => Expanded(
      child: _QuickTile(
        icon: icon,
        label: label,
        danger: danger,
        compact: true,
        onTap: onTap,
      ),
    );

    void sendAndClose(int code) {
      ctrl.sendSystemAction(code);
      widget.onClose();
    }

    return _Group(
      padding: const EdgeInsets.all(8),
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(4, 2, 4, 8),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Icon(
                    Icons.phonelink_off_rounded,
                    size: 14,
                    color: Colors.white.withValues(alpha: 0.7),
                  ),
                  const SizedBox(width: 6),
                  Text(
                    '退回桌面断连策略',
                    style: TextStyle(
                      fontFamily: OsmiumTheme.fontFamily,
                      fontSize: 12.5,
                      fontWeight: FontWeight.w600,
                      color: Colors.white.withValues(alpha: 0.9),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              _Segmented(
                key: const ValueKey<String>('controlPanelBackgroundPolicy'),
                height: 32,
                labels: BackgroundSessionPolicy.values
                    .map((e) => e.shortLabel)
                    .toList(growable: false),
                selected: widget.settings.backgroundSessionPolicy.index.clamp(
                  0,
                  BackgroundSessionPolicy.values.length - 1,
                ),
                onSelect: (i) => widget.onSettingsChanged(
                  widget.settings.copyWith(
                    backgroundSessionPolicy: BackgroundSessionPolicy.values[
                      i.clamp(0, BackgroundSessionPolicy.values.length - 1)
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 5),
              Text(
                widget.settings.backgroundSessionPolicy.description,
                style: TextStyle(
                  fontFamily: OsmiumTheme.fontFamily,
                  fontSize: 11,
                  height: 1.35,
                  color: Colors.white.withValues(alpha: 0.56),
                ),
              ),
            ],
          ),
        ),
        if (widget.onSendSavedPassword != null ||
            widget.onOpenPasswordSettings != null) ...[
          Row(
            children: [
              if (widget.onSendSavedPassword != null)
                action(
                  Icons.password_rounded,
                  '一键填密码/PIN',
                  () {
                    widget.onClose();
                    widget.onSendSavedPassword?.call();
                  },
                ),
              if (widget.onSendSavedPassword != null &&
                  widget.onOpenPasswordSettings != null)
                const SizedBox(width: 8),
              if (widget.onOpenPasswordSettings != null)
                action(
                  Icons.vpn_key_outlined,
                  '自动密码设置',
                  () {
                    widget.onClose();
                    widget.onOpenPasswordSettings?.call();
                  },
                ),
            ],
          ),
          const SizedBox(height: 8),
        ],
        Row(
          children: [
            action(
              Icons.security_rounded,
              'Ctrl+Alt+Del',
              () => sendAndClose(1),
            ),
            const SizedBox(width: 8),
            action(Icons.analytics_outlined, '任务管理器', () => sendAndClose(2)),
            const SizedBox(width: 8),
            action(Icons.lock_outline_rounded, '锁屏', () => sendAndClose(3)),
          ],
        ),
        const SizedBox(height: 8),
        Row(
          children: [
            if (ctrl.hostStatus.allowRemoteDriverMgmt)
              action(
                Icons.memory_rounded,
                (ctrl.hostStatus.hasUsbIpDriver &&
                        ctrl.hostStatus.hasVirtualDisplayDriver)
                    ? '重装驱动'
                    : '安装驱动',
                () => sendAndClose(4),
              ),
            if (ctrl.hostStatus.allowRemoteDriverMgmt)
              const SizedBox(width: 8),
            action(
              Icons.restart_alt_rounded,
              '重启主机',
              () => setState(() => _confirm = _PendingPower.restart),
              danger: true,
            ),
            const SizedBox(width: 8),
            action(
              Icons.power_settings_new_rounded,
              '关机',
              () => setState(() => _confirm = _PendingPower.shutdown),
              danger: true,
            ),
          ],
        ),
      ],
    );
  }
}

class _PanelShell extends StatelessWidget {
  const _PanelShell({
    required this.child,
    this.surfaceKey,
    this.docked = false,
    this.isLandscape = false,
  });

  final Widget child;
  final Key? surfaceKey;
  final bool docked;
  final bool isLandscape;

  static const double _radius = 18;

  @override
  Widget build(BuildContext context) {
    if (docked) {
      final border = isLandscape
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
            );
      return ClipRect(
        key: surfaceKey,
        child: BackdropFilter(
          filter: OsmiumGlass.filter(28),
          child: ColoredBox(
            color: OsmiumColors.sessionGlassPanelFill,
            child: DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: [
                    Colors.white.withValues(alpha: 0.06),
                    Colors.transparent,
                  ],
                  stops: const [0, 0.35],
                ),
                border: border,
              ),
              child: child,
            ),
          ),
        ),
      );
    }

    final shape = BorderRadius.circular(_radius);
    return DecoratedBox(
      key: surfaceKey,
      decoration: BoxDecoration(
        borderRadius: shape,
        boxShadow: const [
          BoxShadow(
            color: Color(0x5A000000),
            blurRadius: 30,
            offset: Offset(0, 10),
          ),
        ],
      ),
      child: ClipRRect(
        borderRadius: shape,
        child: BackdropFilter(
          filter: OsmiumGlass.filter(28),
          child: ColoredBox(
            color: OsmiumColors.sessionGlassPanelFill,
            child: DecoratedBox(
              decoration: BoxDecoration(
                borderRadius: shape,
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: [
                    Colors.white.withValues(alpha: 0.08),
                    Colors.transparent,
                  ],
                  stops: const [0, 0.4],
                ),
                border: Border.all(
                  color: OsmiumColors.sessionGlassBorder,
                  width: 0.85,
                ),
              ),
              child: child,
            ),
          ),
        ),
      ),
    );
  }
}

enum _PendingPower {
  restart(8, Icons.restart_alt_rounded, '重启', '重启'),
  shutdown(9, Icons.power_settings_new_rounded, '关闭', '关机');

  const _PendingPower(this.code, this.icon, this.verb, this.action);

  /// System action code sent to the host.
  final int code;
  final IconData icon;
  final String verb;
  final String action;
}

/// Second step before a restart or shutdown reaches the host.
class _PowerConfirm extends StatelessWidget {
  const _PowerConfirm({
    super.key,
    required this.pending,
    required this.hostName,
    required this.onCancel,
    required this.onConfirm,
  });

  final _PendingPower pending;
  final String hostName;
  final VoidCallback onCancel;
  final VoidCallback onConfirm;

  @override
  Widget build(BuildContext context) {
    final target = hostName.isEmpty ? '远程主机' : hostName;
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onCancel,
      child: ColoredBox(
        color: Colors.black.withValues(alpha: 0.32),
        child: Center(
          child: GestureDetector(
            onTap: () {},
            child: SizedBox(
              width: 296,
              child: _PanelShell(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(20, 24, 20, 18),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Icon(
                        pending.icon,
                        size: 30,
                        color: OsmiumColors.dangerFgDark,
                      ),
                      const SizedBox(height: 12),
                      Text(
                        '${pending.verb} $target？',
                        textAlign: TextAlign.center,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontFamily: OsmiumTheme.fontFamily,
                          fontSize: 16,
                          fontWeight: FontWeight.w600,
                          height: 1.35,
                          color: Colors.white,
                        ),
                      ),
                      const SizedBox(height: 22),
                      Row(
                        children: [
                          Expanded(
                            child: _ConfirmButton(
                              label: '取消',
                              onTap: onCancel,
                            ),
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: _ConfirmButton(
                              key: const ValueKey('power-confirm'),
                              label: pending.action,
                              danger: true,
                              onTap: onConfirm,
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _ConfirmButton extends StatelessWidget {
  const _ConfirmButton({
    super.key,
    required this.label,
    required this.onTap,
    this.danger = false,
  });

  final String label;
  final VoidCallback onTap;
  final bool danger;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: Container(
        height: 44,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: danger
              ? OsmiumColors.dangerFgDark.withValues(alpha: 0.9)
              : Colors.white.withValues(alpha: 0.09),
          borderRadius: BorderRadius.circular(12),
          border: danger
              ? null
              : Border.all(
                  color: OsmiumColors.sessionGlassHairline,
                  width: 0.75,
                ),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontFamily: OsmiumTheme.fontFamily,
            fontSize: 14,
            fontWeight: FontWeight.w600,
            color: danger ? Colors.white : Colors.white.withValues(alpha: 0.9),
          ),
        ),
      ),
    );
  }
}

class _SectionTitle extends StatelessWidget {
  const _SectionTitle(this.text, {this.first = false});

  final String text;
  final bool first;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: EdgeInsets.fromLTRB(4, first ? 2 : 18, 4, 8),
      child: Text(
        text,
        style: TextStyle(
          fontFamily: OsmiumTheme.fontFamily,
          fontSize: 12.5,
          fontWeight: FontWeight.w600,
          color: Colors.white.withValues(alpha: 0.5),
        ),
      ),
    );
  }
}

/// A rounded glass card holding one section's rows.
class _Group extends StatelessWidget {
  const _Group({
    required this.children,
    this.padding = const EdgeInsets.symmetric(horizontal: 12, vertical: 2),
  });

  final List<Widget> children;
  final EdgeInsetsGeometry padding;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: padding,
      decoration: BoxDecoration(
        color: Colors.white.withValues(alpha: 0.055),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(
          color: OsmiumColors.sessionGlassHairline,
          width: 0.75,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: children,
      ),
    );
  }
}

class _QuickTile extends StatelessWidget {
  const _QuickTile({
    required this.icon,
    required this.label,
    required this.onTap,
    this.active = false,
    this.danger = false,
    this.compact = false,
  });

  final IconData icon;
  final String label;

  /// Null shows the tile in its current state without taking taps.
  final VoidCallback? onTap;
  final bool active;
  final bool danger;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final bg = danger
        ? OsmiumColors.dangerBgDark.withValues(alpha: 0.6)
        : active
        ? OsmiumColors.accentOnGlass.withValues(alpha: 0.2)
        : Colors.white.withValues(alpha: compact ? 0.06 : 0.075);
    final borderColor = danger
        ? OsmiumColors.dangerFgDark.withValues(alpha: 0.28)
        : active
        ? OsmiumColors.accentOnGlass.withValues(alpha: 0.5)
        : OsmiumColors.sessionGlassHairline;
    final fg = danger
        ? OsmiumColors.dangerFgDark
        : active
        ? OsmiumColors.accentOnGlass
        : Colors.white.withValues(alpha: 0.9);

    final ui = DeviceLayoutResolver.of(context).ui;
    final large = ui.isLargeUi;

    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap == null
          ? null
          : () {
              OsmiumHaptics.selection();
              onTap!();
            },
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 160),
        height: compact ? (large ? 62 : 54) : ui.drawerQuickTileHeight,
        decoration: BoxDecoration(
          color: bg,
          borderRadius: BorderRadius.circular(compact ? 10 : 13),
          border: Border.all(color: borderColor, width: 0.75),
        ),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(icon, size: compact ? (large ? 22 : 18) : (large ? 25 : 21), color: fg),
            SizedBox(height: compact ? 4 : 6),
            Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontFamily: OsmiumTheme.fontFamily,
                fontSize: large ? 12.5 : (compact ? 11 : 10.5),
                fontWeight: FontWeight.w500,
                color: fg,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _GroupButton extends StatelessWidget {
  const _GroupButton({
    required this.icon,
    required this.label,
    required this.onTap,
  });

  final IconData icon;
  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final ui = DeviceLayoutResolver.of(context).ui;
    final large = ui.isLargeUi;
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () {
        OsmiumHaptics.selection();
        onTap();
      },
      child: Container(
        height: ui.drawerControlHeight,
        decoration: BoxDecoration(
          color: Colors.white.withValues(alpha: 0.07),
          borderRadius: BorderRadius.circular(large ? 12 : 10),
          border: Border.all(
            color: OsmiumColors.sessionGlassHairline,
            width: 0.75,
          ),
        ),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(
              icon,
              size: large ? 19 : 16,
              color: Colors.white.withValues(alpha: 0.85),
            ),
            const SizedBox(width: 7),
            Flexible(
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontFamily: OsmiumTheme.fontFamily,
                  fontSize: large ? 14 : 12.5,
                  fontWeight: FontWeight.w500,
                  color: Colors.white,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Equal-width segmented choice; [selected] of -1 highlights nothing.
class _Segmented extends StatelessWidget {
  const _Segmented({
    super.key,
    required this.labels,
    required this.selected,
    required this.onSelect,
    this.icons,
    this.height = 32,
    this.mono = false,
  });

  final List<String> labels;
  final List<IconData>? icons;
  final int selected;
  final ValueChanged<int> onSelect;
  final double height;
  final bool mono;

  @override
  Widget build(BuildContext context) {
    final large = DeviceLayoutResolver.of(context).ui.isLargeUi;
    final effectiveHeight = large ? math.max(height + 8, 42.0) : height;
    return Container(
      height: effectiveHeight,
      padding: const EdgeInsets.all(2.5),
      decoration: BoxDecoration(
        color: Colors.black.withValues(alpha: 0.22),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(
          color: OsmiumColors.sessionGlassHairline,
          width: 0.75,
        ),
      ),
      child: Row(
        children: [
          for (var i = 0; i < labels.length; i++)
            Expanded(
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () {
                  if (i == selected) return;
                  OsmiumHaptics.selection();
                  onSelect(i);
                },
                child: AnimatedContainer(
                  duration: OsmiumMotion.durationOr(
                    context,
                    OsmiumMotion.quick,
                  ),
                  curve: MiuixMotion.standardDecelerate,
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    color: i == selected
                        ? Colors.white.withValues(alpha: 0.16)
                        : Colors.transparent,
                    borderRadius: BorderRadius.circular(7.5),
                    border: Border.all(
                      color: i == selected
                          ? Colors.white.withValues(alpha: 0.1)
                          : Colors.transparent,
                      width: 0.75,
                    ),
                  ),
                  child: _segmentLabel(i),
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _segmentLabel(int i) {
    final on = i == selected;
    final color = on ? Colors.white : Colors.white.withValues(alpha: 0.58);
    final text = Text(
      labels[i],
      maxLines: 1,
      overflow: TextOverflow.clip,
      style: mono
          ? OsmiumTheme.monoStyle(
              fontSize: 11.5,
              fontWeight: FontWeight.w600,
              color: color,
            )
          : TextStyle(
              fontFamily: OsmiumTheme.fontFamily,
              fontSize: 12.5,
              fontWeight: on ? FontWeight.w600 : FontWeight.w500,
              color: color,
            ),
    );
    final icon = icons?[i];
    if (icon == null) return text;
    return Row(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        Icon(icon, size: 15, color: on ? OsmiumColors.accentOnGlass : color),
        const SizedBox(width: 6),
        Flexible(child: text),
      ],
    );
  }
}

class _LabeledRow extends StatelessWidget {
  const _LabeledRow({required this.label, required this.child});

  final String label;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 7),
      child: Row(
        children: [
          SizedBox(
            width: 50,
            child: Text(
              label,
              style: TextStyle(
                fontFamily: OsmiumTheme.fontFamily,
                fontSize: 13.5,
                color: Colors.white.withValues(alpha: 0.86),
              ),
            ),
          ),
          Expanded(child: child),
        ],
      ),
    );
  }
}

class _SliderRow extends StatelessWidget {
  const _SliderRow({
    required this.label,
    required this.valueText,
    required this.value,
    required this.min,
    required this.max,
    required this.onChanged,
  });

  final String label;
  final String valueText;
  final double value;
  final double min;
  final double max;
  final ValueChanged<double> onChanged;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 7),
      child: Column(
        // The slider sizes to its constraints; loose ones collapse it to zero.
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Text(
                label,
                style: TextStyle(
                  fontFamily: OsmiumTheme.fontFamily,
                  fontSize: 13.5,
                  color: Colors.white.withValues(alpha: 0.86),
                ),
              ),
              const Spacer(),
              Text(
                valueText,
                style: OsmiumTheme.monoStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: OsmiumColors.accentOnGlass,
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          MiuixSlider(
            value: value.clamp(min, max),
            min: min,
            max: max,
            height: 24,
            onValueChanged: onChanged,
          ),
        ],
      ),
    );
  }
}

class _ToggleRow extends StatelessWidget {
  const _ToggleRow({
    required this.label,
    this.subtitle,
    required this.value,
    required this.onChanged,
  });

  final String label;
  final String? subtitle;
  final bool value;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: subtitle == null ? 46 : 58,
      child: Row(
        children: [
          Expanded(
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontFamily: OsmiumTheme.fontFamily,
                    fontSize: 13.5,
                    color: Colors.white.withValues(alpha: 0.92),
                  ),
                ),
                if (subtitle != null)
                  Text(
                    subtitle!,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontFamily: OsmiumTheme.fontFamily,
                      fontSize: 11,
                      color: Colors.white.withValues(alpha: 0.5),
                    ),
                  ),
              ],
            ),
          ),
          MiuixSwitch(value: value, onChanged: onChanged),
        ],
      ),
    );
  }
}

class _ScalePill extends StatelessWidget {
  const _ScalePill({
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () {
        OsmiumHaptics.selection();
        onTap();
      },
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 140),
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        decoration: BoxDecoration(
          color: selected
              ? OsmiumColors.accentOnGlass.withValues(alpha: 0.24)
              : Colors.black.withValues(alpha: 0.22),
          borderRadius: BorderRadius.circular(8),
          border: Border.all(
            color: selected
                ? OsmiumColors.accentOnGlass.withValues(alpha: 0.55)
                : OsmiumColors.sessionGlassHairline,
            width: 0.75,
          ),
        ),
        child: Text(
          label,
          style: OsmiumTheme.monoStyle(
            fontSize: 11.5,
            fontWeight: FontWeight.w600,
            color: selected
                ? OsmiumColors.accentOnGlass
                : Colors.white.withValues(alpha: 0.72),
          ),
        ),
      ),
    );
  }
}

class _TransferProgress extends StatelessWidget {
  const _TransferProgress({required this.progress});

  final AuxTransferProgressEvent progress;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: Colors.black.withValues(alpha: 0.18),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(
          color: OsmiumColors.sessionGlassHairline,
          width: 0.75,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  progress.summaryName,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontFamily: OsmiumTheme.fontFamily,
                    fontSize: 12.5,
                    color: Colors.white,
                  ),
                ),
              ),
              Text(
                progress.failed
                    ? '失败'
                    : progress.completed
                    ? '已完成'
                    : '${(progress.progress * 100).round()}%',
                style: OsmiumTheme.monoStyle(
                  fontSize: 11.5,
                  color: progress.failed
                      ? OsmiumColors.dangerFgDark
                      : OsmiumColors.accentOnGlass,
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          ClipRRect(
            borderRadius: BorderRadius.circular(2),
            child: LinearProgressIndicator(
              value: progress.progress,
              minHeight: 4,
              backgroundColor: Colors.white12,
              valueColor: const AlwaysStoppedAnimation(
                OsmiumColors.accentOnGlass,
              ),
            ),
          ),
        ],
      ),
    );
  }
}
