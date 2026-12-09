import 'dart:math' as math;
import 'dart:ui' show DisplayFeature, DisplayFeatureState, DisplayFeatureType;

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

/// Primary mobile device form-factor class recognized by Osmium Next.
enum DeviceFormFactor {
  phone,
  tablet,
  foldableDual,
  foldableTri,
}

/// User-selectable workspace override (allows testing or forcing foldable/tablet
/// layouts on any phone or tablet without requiring foldable hardware).
enum FormFactorOverride {
  auto,
  phone,
  tablet,
  foldableDualTabletop,
  foldableTriSplit,
}

/// Physical or previewed hinge / screen posture for foldable & large screens.
enum FoldPosture {
  flat,
  tabletopHalfFolded,
  bookHalfFolded,
  squareUnfolded,
  triFoldSplit2Plus1,
  triFoldExpanded,
}

/// Switchable dock modules for foldable auxiliary panes (bottom half on
/// dual-fold tabletop / square mode, right 1/3 wing on tri-fold 2+1 mode).
enum FoldDockTab {
  keyboard,
  trackpad,
  macros,
}

/// Placement of the foldable auxiliary workspace dock relative to remote video.
enum FoldDockPlacement {
  none,
  bottom,
  right,
  left,
}

extension FormFactorOverrideLabels on FormFactorOverride {
  String get label {
    switch (this) {
      case FormFactorOverride.auto:
        return '自动识别';
      case FormFactorOverride.phone:
        return '手机模式';
      case FormFactorOverride.tablet:
        return '平板 / iPad 大屏';
      case FormFactorOverride.foldableDualTabletop:
        return '双折悬停 · 迷你本';
      case FormFactorOverride.foldableTriSplit:
        return '三折 2+1 侧翼控制台';
    }
  }

  String get shortLabel {
    switch (this) {
      case FormFactorOverride.auto:
        return '自动';
      case FormFactorOverride.phone:
        return '手机';
      case FormFactorOverride.tablet:
        return '平板';
      case FormFactorOverride.foldableDualTabletop:
        return '双折悬停';
      case FormFactorOverride.foldableTriSplit:
        return '三折 2+1';
    }
  }

  String get description {
    switch (this) {
      case FormFactorOverride.auto:
        return '按真机铰链传感器与屏幕尺寸自动切换手机 / 平板 / 双折 / 三折布局';
      case FormFactorOverride.phone:
        return '紧凑直触与单手导航布局';
      case FormFactorOverride.tablet:
        return '左侧常驻侧栏 + 多列设备网格 + 远控顶部快捷键 Dock';
      case FormFactorOverride.foldableDualTabletop:
        return '上半屏无遮挡远控画面，下半屏常驻 PC 键盘 / 大触控板 / 快捷键宏底座';
      case FormFactorOverride.foldableTriSplit:
        return '2/3 主屏远控画面 + 1/3 独立侧翼底座（横屏右翼 / 竖屏底翼）';
    }
  }
}

extension FoldDockTabLabels on FoldDockTab {
  String get label {
    switch (this) {
      case FoldDockTab.keyboard:
        return 'PC 键盘';
      case FoldDockTab.trackpad:
        return '大触控板';
      case FoldDockTab.macros:
        return '快捷键';
    }
  }
}

/// Immutable resolved layout geometry & capabilities for the current frame.
@immutable
class DeviceLayoutMetrics {
  final DeviceFormFactor formFactor;
  final FoldPosture posture;
  final FoldDockPlacement dockPlacement;
  final Size viewportSize;
  final Rect primaryViewportRect;
  final Rect dockViewportRect;
  final Rect? activeHingeRect;
  final List<Rect> avoidCreaseRects;
  final bool isAppleTablet;
  final bool isSimulatedOverride;
  final bool canToggleSplitDock;

  const DeviceLayoutMetrics({
    required this.formFactor,
    required this.posture,
    required this.dockPlacement,
    required this.viewportSize,
    required this.primaryViewportRect,
    required this.dockViewportRect,
    required this.activeHingeRect,
    required this.avoidCreaseRects,
    required this.isAppleTablet,
    required this.isSimulatedOverride,
    required this.canToggleSplitDock,
  });

  bool get isPhone => formFactor == DeviceFormFactor.phone;
  bool get isTablet => formFactor == DeviceFormFactor.tablet;
  bool get isFoldable =>
      formFactor == DeviceFormFactor.foldableDual ||
      formFactor == DeviceFormFactor.foldableTri;
  bool get isDualFold => formFactor == DeviceFormFactor.foldableDual;
  bool get isTriFold => formFactor == DeviceFormFactor.foldableTri;

  bool get isSplitDockActive =>
      dockPlacement != FoldDockPlacement.none &&
      dockViewportRect.width > 120 &&
      dockViewportRect.height > 110;

  bool get isLandscape => viewportSize.width >= viewportSize.height;

  /// Use left-side glass NavigationRail instead of phone floating bottom dock.
  bool get useSideRailNavigation {
    if (isPhone) return false;
    return viewportSize.width >= 680 ||
        (isTablet && viewportSize.shortestSide >= 600) ||
        posture == FoldPosture.triFoldExpanded;
  }

  /// Show expanded label rail on large tablets / tri-fold expanded / desktop.
  bool get useExpandedSideRail =>
      useSideRailNavigation && viewportSize.width >= 1020;

  /// Show two-pane split layouts in Notifications / Settings on wide screens.
  bool get useTwoPaneDetail =>
      !isPhone && viewportSize.width >= 860 && viewportSize.height >= 500;

  /// Show tablet top quick Dock + PC shortcut strip during remote sessions.
  bool get supportsTabletSessionDock =>
      isTablet ||
      posture == FoldPosture.triFoldExpanded ||
      (isFoldable && !isSplitDockActive && viewportSize.shortestSide >= 580);

  /// Recommended max content width for home tabs.
  double get contentMaxWidth {
    if (isPhone) return 720;
    if (viewportSize.width >= 1200) return 1240;
    if (viewportSize.width >= 900) return 1080;
    return math.max(720, viewportSize.width - 32);
  }

  /// Responsive device card grid column count.
  int deviceGridColumns(double availableWidth) {
    if (isPhone) return availableWidth >= 560 ? 2 : 1;
    if (availableWidth >= 1020) return 3;
    if (availableWidth >= 600) return 2;
    return 1;
  }

  /// Responsive quick-launch app icon grid column count.
  int quickLaunchColumns(double availableWidth) {
    if (availableWidth >= 1040) return 8;
    if (availableWidth >= 820) return 7;
    if (availableWidth >= 600) return 6;
    if (availableWidth >= 430) return 5;
    return 4;
  }

  String get badgeLabel {
    switch (posture) {
      case FoldPosture.tabletopHalfFolded:
        return isSimulatedOverride ? '双折悬停预览' : '双折悬停模式';
      case FoldPosture.bookHalfFolded:
        return '双折分屏模式';
      case FoldPosture.squareUnfolded:
        return isSplitDockActive ? '双折方屏底座' : '双折全展模式';
      case FoldPosture.triFoldSplit2Plus1:
        return isSimulatedOverride ? '三折 2+1 预览' : '三折 2+1 侧翼';
      case FoldPosture.triFoldExpanded:
        return '三折全展平板';
      case FoldPosture.flat:
        switch (formFactor) {
          case DeviceFormFactor.tablet:
            return isAppleTablet ? 'iPad 专属模式' : '平板大屏模式';
          case DeviceFormFactor.foldableDual:
            return '双折叠屏模式';
          case DeviceFormFactor.foldableTri:
            return '三折叠屏模式';
          case DeviceFormFactor.phone:
            return '手机直触模式';
        }
    }
  }

  String get dockHeaderLabel {
    switch (posture) {
      case FoldPosture.tabletopHalfFolded:
        return '悬停底座';
      case FoldPosture.bookHalfFolded:
        return '双折副屏';
      case FoldPosture.squareUnfolded:
        return '方屏底座';
      case FoldPosture.triFoldSplit2Plus1:
        return (dockPlacement == FoldDockPlacement.right ||
                dockPlacement == FoldDockPlacement.left)
            ? '2+1 侧翼'
            : '2+1 底翼';
      default:
        return '分屏底座';
    }
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is DeviceLayoutMetrics &&
        other.formFactor == formFactor &&
        other.posture == posture &&
        other.dockPlacement == dockPlacement &&
        other.viewportSize == viewportSize &&
        other.primaryViewportRect == primaryViewportRect &&
        other.dockViewportRect == dockViewportRect &&
        other.activeHingeRect == activeHingeRect &&
        listEquals(other.avoidCreaseRects, avoidCreaseRects) &&
        other.isAppleTablet == isAppleTablet &&
        other.isSimulatedOverride == isSimulatedOverride &&
        other.canToggleSplitDock == canToggleSplitDock;
  }

  @override
  int get hashCode => Object.hash(
        formFactor,
        posture,
        dockPlacement,
        viewportSize,
        primaryViewportRect,
        dockViewportRect,
        activeHingeRect,
        Object.hashAll(avoidCreaseRects),
        isAppleTablet,
        isSimulatedOverride,
        canToggleSplitDock,
      );
}

/// Pure resolver converting Flutter [MediaQueryData] + user preferences into
/// exact 3-form-factor layout geometry (Phone / Tablet·iPad / Dual & Tri-Fold).
class DeviceLayoutResolver {
  DeviceLayoutResolver._();

  static const double _minPrimaryWidth = 220;
  static const double _minPrimaryHeight = 160;
  static const double _minDockWidth = 180;
  static const double _minDockHeight = 150;

  static DeviceLayoutMetrics of(
    BuildContext context, {
    FormFactorOverride override = FormFactorOverride.auto,
    bool autoTabletopDock = true,
    bool squareBottomDock = true,
    bool dockCollapsedByUser = false,
    bool manualDockExpanded = false,
    TargetPlatform? platformOverride,
  }) {
    final mq = MediaQuery.of(context);
    final platform = platformOverride ?? defaultTargetPlatform;
    return resolve(
      size: mq.size,
      displayFeatures: mq.displayFeatures,
      override: override,
      autoTabletopDock: autoTabletopDock,
      squareBottomDock: squareBottomDock,
      dockCollapsedByUser: dockCollapsedByUser,
      manualDockExpanded: manualDockExpanded,
      isApplePlatform:
          platform == TargetPlatform.iOS || platform == TargetPlatform.macOS,
    );
  }

  static DeviceLayoutMetrics resolve({
    required Size size,
    required List<DisplayFeature> displayFeatures,
    FormFactorOverride override = FormFactorOverride.auto,
    bool autoTabletopDock = true,
    bool squareBottomDock = true,
    bool dockCollapsedByUser = false,
    bool manualDockExpanded = false,
    bool isApplePlatform = false,
  }) {
    final w = math.max(1.0, size.width);
    final h = math.max(1.0, size.height);
    final fullRect = Rect.fromLTWH(0, 0, w, h);
    final shortest = math.min(w, h);
    final longest = math.max(w, h);
    final aspect = w / h;

    final hinges = displayFeatures
        .where(
          (f) =>
              f.type == DisplayFeatureType.hinge ||
              f.type == DisplayFeatureType.fold,
        )
        .toList(growable: false);
    final creaseRects = hinges.map((f) => f.bounds).toList(growable: false);

    // 1. Explicit user overrides (enables testing & manual split dock on any device)
    if (override == FormFactorOverride.phone) {
      if (manualDockExpanded) {
        return _buildSyntheticBottomSplit(
          size: size,
          formFactor: DeviceFormFactor.phone,
          posture: FoldPosture.tabletopHalfFolded,
          primaryFraction: 0.54,
          isAppleTablet: false,
          isSimulatedOverride: true,
        );
      }
      return DeviceLayoutMetrics(
        formFactor: DeviceFormFactor.phone,
        posture: FoldPosture.flat,
        dockPlacement: FoldDockPlacement.none,
        viewportSize: size,
        primaryViewportRect: fullRect,
        dockViewportRect: Rect.zero,
        activeHingeRect: null,
        avoidCreaseRects: creaseRects,
        isAppleTablet: false,
        isSimulatedOverride: true,
        canToggleSplitDock: true,
      );
    }

    if (override == FormFactorOverride.tablet) {
      if (manualDockExpanded) {
        return _buildSyntheticRightOrBottomSplit(
          size: size,
          formFactor: DeviceFormFactor.tablet,
          posture: FoldPosture.triFoldSplit2Plus1,
          primaryWidthFraction: 0.68,
          primaryHeightFraction: 0.60,
          isAppleTablet: isApplePlatform,
          isSimulatedOverride: true,
        );
      }
      return DeviceLayoutMetrics(
        formFactor: DeviceFormFactor.tablet,
        posture: FoldPosture.flat,
        dockPlacement: FoldDockPlacement.none,
        viewportSize: size,
        primaryViewportRect: fullRect,
        dockViewportRect: Rect.zero,
        activeHingeRect: null,
        avoidCreaseRects: creaseRects,
        isAppleTablet: isApplePlatform,
        isSimulatedOverride: true,
        canToggleSplitDock: true,
      );
    }

    if (override == FormFactorOverride.foldableDualTabletop) {
      if (dockCollapsedByUser) {
        return DeviceLayoutMetrics(
          formFactor: DeviceFormFactor.foldableDual,
          posture: FoldPosture.tabletopHalfFolded,
          dockPlacement: FoldDockPlacement.none,
          viewportSize: size,
          primaryViewportRect: fullRect,
          dockViewportRect: Rect.zero,
          activeHingeRect: null,
          avoidCreaseRects: creaseRects,
          isAppleTablet: false,
          isSimulatedOverride: true,
          canToggleSplitDock: true,
        );
      }
      return _buildSyntheticBottomSplit(
        size: size,
        formFactor: DeviceFormFactor.foldableDual,
        posture: FoldPosture.tabletopHalfFolded,
        primaryFraction: 0.52,
        isAppleTablet: false,
        isSimulatedOverride: true,
      );
    }

    if (override == FormFactorOverride.foldableTriSplit) {
      if (dockCollapsedByUser) {
        return DeviceLayoutMetrics(
          formFactor: DeviceFormFactor.foldableTri,
          posture: FoldPosture.triFoldExpanded,
          dockPlacement: FoldDockPlacement.none,
          viewportSize: size,
          primaryViewportRect: fullRect,
          dockViewportRect: Rect.zero,
          activeHingeRect: null,
          avoidCreaseRects: creaseRects,
          isAppleTablet: false,
          isSimulatedOverride: true,
          canToggleSplitDock: true,
        );
      }
      return _buildSyntheticRightOrBottomSplit(
        size: size,
        formFactor: DeviceFormFactor.foldableTri,
        posture: FoldPosture.triFoldSplit2Plus1,
        primaryWidthFraction: 0.66,
        primaryHeightFraction: 0.62,
        isAppleTablet: false,
        isSimulatedOverride: true,
      );
    }

    // 2. Real Tri-Fold hardware (2+ DisplayFeature hinges/folds)
    if (hinges.length >= 2) {
      final halfOpened = hinges
          .where((f) => f.state == DisplayFeatureState.postureHalfOpened)
          .toList(growable: false);
      if (halfOpened.isNotEmpty && autoTabletopDock && !dockCollapsedByUser) {
        final active = halfOpened.first;
        final split = _splitAroundHinge(
          size: size,
          hinge: active.bounds,
          preferLargerPrimary: true,
        );
        if (split != null) {
          return DeviceLayoutMetrics(
            formFactor: DeviceFormFactor.foldableTri,
            posture: FoldPosture.triFoldSplit2Plus1,
            dockPlacement: split.placement,
            viewportSize: size,
            primaryViewportRect: split.primaryRect,
            dockViewportRect: split.dockRect,
            activeHingeRect: active.bounds,
            avoidCreaseRects: creaseRects,
            isAppleTablet: false,
            isSimulatedOverride: false,
            canToggleSplitDock: true,
          );
        }
      }
      if (manualDockExpanded && !dockCollapsedByUser) {
        // Use the outermost right (or bottom) crease as the 2+1 split line.
        final sorted = [...hinges]..sort((a, b) => a.bounds.left.compareTo(b.bounds.left));
        final edgeHinge = sorted.last;
        final split = _splitAroundHinge(
          size: size,
          hinge: edgeHinge.bounds,
          preferLargerPrimary: true,
        );
        if (split != null) {
          return DeviceLayoutMetrics(
            formFactor: DeviceFormFactor.foldableTri,
            posture: FoldPosture.triFoldSplit2Plus1,
            dockPlacement: split.placement,
            viewportSize: size,
            primaryViewportRect: split.primaryRect,
            dockViewportRect: split.dockRect,
            activeHingeRect: edgeHinge.bounds,
            avoidCreaseRects: creaseRects,
            isAppleTablet: false,
            isSimulatedOverride: false,
            canToggleSplitDock: true,
          );
        }
      }
      return DeviceLayoutMetrics(
        formFactor: DeviceFormFactor.foldableTri,
        posture: FoldPosture.triFoldExpanded,
        dockPlacement: FoldDockPlacement.none,
        viewportSize: size,
        primaryViewportRect: fullRect,
        dockViewportRect: Rect.zero,
        activeHingeRect: null,
        avoidCreaseRects: creaseRects,
        isAppleTablet: false,
        isSimulatedOverride: false,
        canToggleSplitDock: true,
      );
    }

    // 3. Real Dual-Fold hardware (or single-hinge Tri-Fold reporting active crease)
    if (hinges.length == 1) {
      final hinge = hinges.first;
      final hb = hinge.bounds;
      final isHorizontalHinge = hb.width >= hb.height;
      final posRatio = isHorizontalHinge
          ? (hb.center.dy / h).clamp(0.0, 1.0)
          : (hb.center.dx / w).clamp(0.0, 1.0);
      final isAsymmetricTriCrease = posRatio < 0.39 || posRatio > 0.61;
      final detectedForm = isAsymmetricTriCrease
          ? DeviceFormFactor.foldableTri
          : DeviceFormFactor.foldableDual;

      if (hinge.state == DisplayFeatureState.postureHalfOpened &&
          autoTabletopDock &&
          !dockCollapsedByUser) {
        final split = _splitAroundHinge(
          size: size,
          hinge: hb,
          preferLargerPrimary: isAsymmetricTriCrease,
        );
        if (split != null) {
          final posture = isAsymmetricTriCrease
              ? FoldPosture.triFoldSplit2Plus1
              : (isHorizontalHinge
                  ? FoldPosture.tabletopHalfFolded
                  : FoldPosture.bookHalfFolded);
          return DeviceLayoutMetrics(
            formFactor: detectedForm,
            posture: posture,
            dockPlacement: split.placement,
            viewportSize: size,
            primaryViewportRect: split.primaryRect,
            dockViewportRect: split.dockRect,
            activeHingeRect: hb,
            avoidCreaseRects: creaseRects,
            isAppleTablet: false,
            isSimulatedOverride: false,
            canToggleSplitDock: true,
          );
        }
      }

      // Flat unfolded dual-fold: square aspect (~4:3 to 1:1) benefits from
      // placing 16:9 desktop on top + turning lower black bar into collapsible dock.
      final isSquareUnfolded =
          shortest >= 540 && aspect >= 0.78 && aspect <= 1.28;
      if (isSquareUnfolded) {
        final showDock =
            (squareBottomDock || manualDockExpanded) && !dockCollapsedByUser;
        if (showDock) {
          final split = _buildSyntheticBottomSplit(
            size: size,
            formFactor: detectedForm,
            posture: FoldPosture.squareUnfolded,
            primaryFraction: 0.58,
            isAppleTablet: false,
            isSimulatedOverride: false,
            avoidCreaseRects: creaseRects,
          );
          return split;
        }
        return DeviceLayoutMetrics(
          formFactor: detectedForm,
          posture: FoldPosture.squareUnfolded,
          dockPlacement: FoldDockPlacement.none,
          viewportSize: size,
          primaryViewportRect: fullRect,
          dockViewportRect: Rect.zero,
          activeHingeRect: null,
          avoidCreaseRects: creaseRects,
          isAppleTablet: false,
          isSimulatedOverride: false,
          canToggleSplitDock: true,
        );
      }

      if (manualDockExpanded && !dockCollapsedByUser) {
        return _buildSyntheticBottomSplit(
          size: size,
          formFactor: detectedForm,
          posture: FoldPosture.tabletopHalfFolded,
          primaryFraction: 0.54,
          isAppleTablet: false,
          isSimulatedOverride: false,
          avoidCreaseRects: creaseRects,
        );
      }

      return DeviceLayoutMetrics(
        formFactor: detectedForm,
        posture: FoldPosture.flat,
        dockPlacement: FoldDockPlacement.none,
        viewportSize: size,
        primaryViewportRect: fullRect,
        dockViewportRect: Rect.zero,
        activeHingeRect: null,
        avoidCreaseRects: creaseRects,
        isAppleTablet: false,
        isSimulatedOverride: false,
        canToggleSplitDock: true,
      );
    }

    // 4. Heuristic square-unfolded foldable fallback (for OEMs that omit DisplayFeature)
    final looksLikeSquareFoldable =
        !isApplePlatform &&
        shortest >= 580 &&
        longest <= 920 &&
        aspect >= 0.84 &&
        aspect <= 1.18;
    if (looksLikeSquareFoldable) {
      if ((squareBottomDock || manualDockExpanded) && !dockCollapsedByUser) {
        return _buildSyntheticBottomSplit(
          size: size,
          formFactor: DeviceFormFactor.foldableDual,
          posture: FoldPosture.squareUnfolded,
          primaryFraction: 0.58,
          isAppleTablet: false,
          isSimulatedOverride: false,
        );
      }
      return DeviceLayoutMetrics(
        formFactor: DeviceFormFactor.foldableDual,
        posture: FoldPosture.squareUnfolded,
        dockPlacement: FoldDockPlacement.none,
        viewportSize: size,
        primaryViewportRect: fullRect,
        dockViewportRect: Rect.zero,
        activeHingeRect: null,
        avoidCreaseRects: const [],
        isAppleTablet: false,
        isSimulatedOverride: false,
        canToggleSplitDock: true,
      );
    }

    // 5. Tablet / iPad (>= 600dp shortestSide)
    if (shortest >= 600) {
      if (manualDockExpanded && !dockCollapsedByUser) {
        return _buildSyntheticRightOrBottomSplit(
          size: size,
          formFactor: DeviceFormFactor.tablet,
          posture: FoldPosture.triFoldSplit2Plus1,
          primaryWidthFraction: 0.68,
          primaryHeightFraction: 0.60,
          isAppleTablet: isApplePlatform,
          isSimulatedOverride: false,
        );
      }
      return DeviceLayoutMetrics(
        formFactor: DeviceFormFactor.tablet,
        posture: FoldPosture.flat,
        dockPlacement: FoldDockPlacement.none,
        viewportSize: size,
        primaryViewportRect: fullRect,
        dockViewportRect: Rect.zero,
        activeHingeRect: null,
        avoidCreaseRects: const [],
        isAppleTablet: isApplePlatform,
        isSimulatedOverride: false,
        canToggleSplitDock: true,
      );
    }

    // 6. Standard Phone (with optional manual split dock!)
    if (manualDockExpanded && !dockCollapsedByUser) {
      return _buildSyntheticBottomSplit(
        size: size,
        formFactor: DeviceFormFactor.phone,
        posture: FoldPosture.tabletopHalfFolded,
        primaryFraction: 0.54,
        isAppleTablet: false,
        isSimulatedOverride: false,
      );
    }

    return DeviceLayoutMetrics(
      formFactor: DeviceFormFactor.phone,
      posture: FoldPosture.flat,
      dockPlacement: FoldDockPlacement.none,
      viewportSize: size,
      primaryViewportRect: fullRect,
      dockViewportRect: Rect.zero,
      activeHingeRect: null,
      avoidCreaseRects: const [],
      isAppleTablet: false,
      isSimulatedOverride: false,
      canToggleSplitDock: true,
    );
  }

  static _HingeSplit? _splitAroundHinge({
    required Size size,
    required Rect hinge,
    required bool preferLargerPrimary,
  }) {
    final w = size.width;
    final h = size.height;
    final isHorizontal = hinge.width >= hinge.height;

    if (isHorizontal) {
      final topH = hinge.top.clamp(0.0, h);
      final bottomTop = hinge.bottom.clamp(topH, h);
      final bottomH = math.max(0.0, h - bottomTop);
      if (topH < _minPrimaryHeight || bottomH < _minDockHeight) {
        return null;
      }
      return _HingeSplit(
        placement: FoldDockPlacement.bottom,
        primaryRect: Rect.fromLTRB(0, 0, w, topH),
        dockRect: Rect.fromLTRB(0, bottomTop, w, h),
      );
    } else {
      final leftW = hinge.left.clamp(0.0, w);
      final rightLeft = hinge.right.clamp(leftW, w);
      final rightW = math.max(0.0, w - rightLeft);
      if (preferLargerPrimary && rightW > leftW) {
        if (rightW < _minPrimaryWidth || leftW < _minDockWidth) return null;
        // Keep primary screen on the larger 2-panel side; dock still on right
        // only when right is smaller; otherwise dock on right would shrink primary.
        return _HingeSplit(
          placement: FoldDockPlacement.left,
          primaryRect: Rect.fromLTRB(rightLeft, 0, w, h),
          dockRect: Rect.fromLTRB(0, 0, leftW, h),
        );
      }
      if (leftW < _minPrimaryWidth || rightW < _minDockWidth) return null;
      return _HingeSplit(
        placement: FoldDockPlacement.right,
        primaryRect: Rect.fromLTRB(0, 0, leftW, h),
        dockRect: Rect.fromLTRB(rightLeft, 0, w, h),
      );
    }
  }

  static DeviceLayoutMetrics _buildSyntheticBottomSplit({
    required Size size,
    required DeviceFormFactor formFactor,
    required FoldPosture posture,
    required double primaryFraction,
    required bool isAppleTablet,
    required bool isSimulatedOverride,
    List<Rect> avoidCreaseRects = const [],
  }) {
    final w = math.max(1.0, size.width);
    final h = math.max(1.0, size.height);
    if (h < _minPrimaryHeight + _minDockHeight + 4) {
      return DeviceLayoutMetrics(
        formFactor: formFactor,
        posture: posture,
        dockPlacement: FoldDockPlacement.none,
        viewportSize: size,
        primaryViewportRect: Rect.fromLTWH(0, 0, w, h),
        dockViewportRect: Rect.zero,
        activeHingeRect: null,
        avoidCreaseRects: avoidCreaseRects,
        isAppleTablet: isAppleTablet,
        isSimulatedOverride: isSimulatedOverride,
        canToggleSplitDock: true,
      );
    }
    final dividerH = 4.0;
    final splitY = (h * primaryFraction)
        .clamp(_minPrimaryHeight, h - _minDockHeight - dividerH);
    final hingeRect = Rect.fromLTWH(0, splitY, w, dividerH);
    return DeviceLayoutMetrics(
      formFactor: formFactor,
      posture: posture,
      dockPlacement: FoldDockPlacement.bottom,
      viewportSize: size,
      primaryViewportRect: Rect.fromLTRB(0, 0, w, splitY),
      dockViewportRect: Rect.fromLTRB(0, splitY + dividerH, w, h),
      activeHingeRect: hingeRect,
      avoidCreaseRects:
          avoidCreaseRects.isEmpty ? [hingeRect] : avoidCreaseRects,
      isAppleTablet: isAppleTablet,
      isSimulatedOverride: isSimulatedOverride,
      canToggleSplitDock: true,
    );
  }

  static DeviceLayoutMetrics _buildSyntheticRightOrBottomSplit({
    required Size size,
    required DeviceFormFactor formFactor,
    required FoldPosture posture,
    required double primaryWidthFraction,
    required double primaryHeightFraction,
    required bool isAppleTablet,
    required bool isSimulatedOverride,
  }) {
    final w = math.max(1.0, size.width);
    final h = math.max(1.0, size.height);
    final divider = 4.0;
    if (w >= h && w >= _minPrimaryWidth + _minDockWidth + divider) {
      final splitX = (w * primaryWidthFraction)
          .clamp(_minPrimaryWidth, w - _minDockWidth - divider);
      final hingeRect = Rect.fromLTWH(splitX, 0, divider, h);
      return DeviceLayoutMetrics(
        formFactor: formFactor,
        posture: posture,
        dockPlacement: FoldDockPlacement.right,
        viewportSize: size,
        primaryViewportRect: Rect.fromLTRB(0, 0, splitX, h),
        dockViewportRect: Rect.fromLTRB(splitX + divider, 0, w, h),
        activeHingeRect: hingeRect,
        avoidCreaseRects: [hingeRect],
        isAppleTablet: isAppleTablet,
        isSimulatedOverride: isSimulatedOverride,
        canToggleSplitDock: true,
      );
    }
    return _buildSyntheticBottomSplit(
      size: size,
      formFactor: formFactor,
      posture: posture,
      primaryFraction: primaryHeightFraction,
      isAppleTablet: isAppleTablet,
      isSimulatedOverride: isSimulatedOverride,
    );
  }
}

class _HingeSplit {
  final FoldDockPlacement placement;
  final Rect primaryRect;
  final Rect dockRect;

  const _HingeSplit({
    required this.placement,
    required this.primaryRect,
    required this.dockRect,
  });
}
