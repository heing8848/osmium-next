import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/physics.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter_miuix/miuix.dart';

import '../../../core/layout/device_form_factor.dart';
import '../../../core/models/host_status.dart';
import '../../../core/models/osmium_settings.dart';
import '../../../core/models/session_scenarios.dart';
import '../../../core/theme/osmium_motion.dart';
import '../../../core/theme/osmium_theme.dart';
import '../../../services/session/remote_session_controller.dart';
import 'session_signals.dart';

enum _TwoFingerMode { undecided, pinch, viewportPan, scroll }

enum _ScrollAxis { none, vertical, horizontal, both }

class _TapRipple {
  _TapRipple({
    required this.position,
    required this.isRightClick,
    required this.startUs,
  });

  final Offset position;
  final bool isRightClick;

  /// Microseconds on [_TouchControlLayerState._rippleTicker] when the ripple
  /// started. Ages are measured against the ticker, never against wall time.
  final int startUs;
}

/// Lets the ripple painter repaint from a ticker without rebuilding widgets.
class _RippleRepaint extends ChangeNotifier {
  void tick() => notifyListeners();
}

/// Core remote video canvas & gesture engine.
/// - One finger ALWAYS operates the remote desktop normally (even when the
///   picture is zoomed in): tap clicks at the zoomed coordinate, sliding scrolls
///   or drags on the host (or moves the trackpad cursor in [ControlMode.precisionMouse]),
///   holding arms a press that drags with the left button once the finger moves,
///   or right-clicks on release. Single-finger dragging NEVER pans the zoomed view.
/// - [ControlMode.directTouch] acts where the finger is. [ControlMode.precisionMouse]
///   acts at a relative trackpad cursor.
/// - Two fingers: pinch zooms (1x..4x) around the midpoint; while zoomed in,
///   sliding two fingers together pans/drags the zoomed picture (and seamlessly
///   switches to pinch when finger distance changes); at 1x zoom, sliding two
///   fingers scrolls the host; a two-finger tap right-clicks at any zoom.
/// - Haptics only confirm what the eye cannot: the hold arming, the drag lock.
/// - On hosts that take Windows touch input, one finger in
///   [ControlMode.directTouch] is forwarded as a touchscreen contact at the
///   accurate zoomed coordinate so Windows recognises taps, holds and swipes
///   itself, while two fingers handle pinch zoom, zoomed viewport pan, 1x scroll
///   and right-click.
class TouchControlLayer extends StatefulWidget {
  static const Key zoomBadgeKey = ValueKey('zoom-reset-badge');
  static const Key videoTextureKey = ValueKey('remote-video-texture');
  static const Key videoCroppedTextureBoxKey = ValueKey(
    'remote-video-cropped-texture-box',
  );
  static const Key mousePadLeftKey = ValueKey('mouse-pad-left');

  /// Computes the expanded texture rect inside a clipped video surface box
  /// when the platform surface producer (e.g. Android Impeller
  /// `ImageReaderSurfaceProducer`) ignores MediaCodec's crop rect and renders
  /// the full aligned HardwareBuffer (e.g. 960x448 for 960x432, or 1920x1088
  /// for 1920x1080). Returns `null` when no client-side crop compensation is
  /// needed.
  @visibleForTesting
  static Rect? computeTextureCropRect(Size dstSize, SessionVideoInfo info) {
    if (info.surfaceHandlesCrop) return null;
    if (dstSize.width <= 0 || dstSize.height <= 0) return null;
    final bufW = info.bufferSize.width;
    final bufH = info.bufferSize.height;
    final crop = info.cropRect;
    if (bufW <= 0 || bufH <= 0 || crop.width <= 0 || crop.height <= 0) {
      return null;
    }
    if (crop.left < 0 ||
        crop.top < 0 ||
        crop.left + crop.width > bufW + 0.5 ||
        crop.top + crop.height > bufH + 0.5) {
      return null;
    }
    final hasPad =
        (bufW - crop.width).abs() > 0.5 ||
        (bufH - crop.height).abs() > 0.5 ||
        crop.left > 0.5 ||
        crop.top > 0.5;
    if (!hasPad) return null;
    final scaleX = bufW / crop.width;
    final scaleY = bufH / crop.height;
    // Guard against pathological metadata; hardware codec alignment padding is
    // <= 128px, well below 1.5x.
    if (scaleX < 1.0 || scaleY < 1.0 || scaleX > 1.5 || scaleY > 1.5) {
      return null;
    }
    return Rect.fromLTWH(
      -(crop.left / crop.width) * dstSize.width,
      -(crop.top / crop.height) * dstSize.height,
      dstSize.width * scaleX,
      dstSize.height * scaleY,
    );
  }
  static const Key mousePadRightKey = ValueKey('mouse-pad-right');
  static const Key mousePadMiddleKey = ValueKey('mouse-pad-middle');
  static const Key mousePadScrollStripKey = ValueKey('mouse-pad-scroll-strip');
  static const Key mousePadWheelUpKey = ValueKey('mouse-pad-wheel-up');
  static const Key mousePadWheelDownKey = ValueKey('mouse-pad-wheel-down');

  const TouchControlLayer({
    super.key,
    required this.controller,
    required this.signals,
    required this.videoReveal,
    required this.controlMode,
    this.nativeWindowsTouch = false,
    this.directTouchDragMode = false,
    this.autoGameDirectTouch = true,
    this.autoSwitchScenario = true,
    this.manualScenarioId = '',
    this.appScenarioMappings = const <String, String>{},
    this.gameOverlayEnabled = false,
    this.autoGameRelative = true,
    this.onExitGameRelative,
    required this.sensitivity,
    this.scrollSensitivity = 1.0,
    this.reverseScrollDirection = false,
    required this.magnifierEnabled,
    this.pinchZoomEnabled = true,
    required this.enableHaptics,
    required this.onUserInteraction,
    this.onDirectTouchTap,
    this.keyboardBar,
    this.keyboardOpen = false,
    this.showBottomDock = true,
    this.showPrecisionMousePad = true,
    this.mousePadCollapsed = false,
    this.onMousePadCollapsedChanged,
    this.mousePadAlignment = const Alignment(-0.92, 0.72),
    this.onMousePadAlignmentChanged,
    this.topOverlayInset = 0.0,
    this.layout,
  });

  final RemoteSessionController controller;
  final SessionSignals signals;

  /// 0..1: fades and slightly scales the video in when the first frame lands.
  final Animation<double> videoReveal;
  final ControlMode controlMode;
  final bool nativeWindowsTouch;
  final bool directTouchDragMode;
  final bool autoGameDirectTouch;
  final bool autoSwitchScenario;
  final String manualScenarioId;
  final Map<String, String> appScenarioMappings;
  final bool gameOverlayEnabled;
  final bool autoGameRelative;
  final VoidCallback? onExitGameRelative;
  final double sensitivity;
  final double scrollSensitivity;
  final bool reverseScrollDirection;
  final bool magnifierEnabled;
  final bool pinchZoomEnabled;
  final bool enableHaptics;
  final VoidCallback onUserInteraction;
  final ValueChanged<Offset>? onDirectTouchTap;

  /// Visible height of the keyboard bar above the system IME; with the IME
  /// it is what the picture lifts the host caret clear of.
  final ValueListenable<double>? keyboardBar;
  final bool keyboardOpen;
  final bool showBottomDock;
  final bool showPrecisionMousePad;
  final bool mousePadCollapsed;
  final ValueChanged<bool>? onMousePadCollapsedChanged;
  final Alignment mousePadAlignment;
  final ValueChanged<Alignment>? onMousePadAlignmentChanged;
  final double topOverlayInset;
  final DeviceLayoutMetrics? layout;

  @override
  State<TouchControlLayer> createState() => TouchControlLayerState();
}

class TouchControlLayerState extends State<TouchControlLayer>
    with TickerProviderStateMixin, WidgetsBindingObserver {
  // Video zoom & pan transform
  double _zoom = 1.0;
  Offset _pan = Offset.zero;
  Size _lastViewport = Size.zero;
  bool _zoomBadgeVisible = false;
  Timer? _zoomBadgeTimer;
  static const Duration _zoomBadgeHold = Duration(seconds: 3);

  // How far the picture is raised to keep the host caret or tapped input clear
  // of the soft keyboard so typing at the bottom stays visible in the upper half.
  double _lift = 0.0;
  double _liftGoal = 0.0;
  double _imeInset = 0.0;
  Offset? _lastInteractionNorm;
  late final AnimationController _liftAnim;

  // Virtual cursor normalized coordinates [0..1] for precisionMouse mode.
  // Driven as a notifier so pointer movement repaints the cursor layer only.
  final ValueNotifier<Offset> _cursorNorm = ValueNotifier(
    const Offset(0.5, 0.5),
  );
  bool _precisionDragging = false;
  final Set<int> _heldDockButtons = <int>{};
  final Map<int, Timer> _dockBtnReleaseTimers = <int, Timer>{};
  final Map<int, int> _dockBtnDownMs = <int, int>{};
  String _manualOverrideFgExe = '';
  bool _isFineMoving = false;
  Timer? _fineMoveFadeTimer;
  late final AnimationController _loupe;
  late final AnimationController _zoomSpring;
  late Listenable _cursorRepaint;

  // InputMouseButton ids: 1 left, 2 middle, 3 right.
  static const int _leftButton = 1;
  static const int _middleButton = 2;
  static const int _rightButton = 3;

  static const Duration _holdDelay = Duration(milliseconds: 320);
  static const Duration _precisionTapCommitDelay = Duration(milliseconds: 185);
  static const Duration _precisionTapDragWindow = Duration(milliseconds: 420);
  static const Duration _precisionTapDragHoldDelay = Duration(
    milliseconds: 130,
  );
  static const Duration _precisionFollowUpHoldDelay = Duration(
    milliseconds: 180,
  );
  static const Duration _twoFingerTapWindow = Duration(milliseconds: 400);
  static const double _touchSlop = 8.0;
  static const double _directSlideSlop = 6.0;
  static const double _directScrollStepY = 16.0;
  static const double _directScrollStepX = 22.0;
  static const double _directScrollFlickMin = 10.0;
  static const double _precisionHoldCancelSlop = 12.0;
  static const double _precisionTapDragSlop = 24.0;
  // Two-finger jitter allowed before a tap becomes a pinch, viewport pan, or scroll.
  static const double _pinchSlop = 18.0;
  static const double _zoomedPinchSlop = 12.0;
  static const double _twoFingerPanSlop = 10.0;
  static const double _scrollSlop = 14.0;
  // Tight enough that rapid taps on adjacent game UI buttons/cards/slots are
  // never hijacked onto the previous tap's coordinates.
  static const Duration _doubleTapWindow = Duration(milliseconds: 380);
  static const double _doubleTapSlop = 14.0;

  // The last left tap in direct touch, kept briefly so the next tap can land
  // on the exact same host pixel.
  Offset? _lastTapPos;
  Offset? _lastTapNorm;
  Timer? _doubleTapTimer;

  // Single-finger tracking
  final Map<int, Offset> _activePointers = {};
  final Map<int, TouchContact> _remoteContacts = {};
  final Map<int, int> _pointerLastSeenMs = {};
  static const int _stalePointerTimeoutMs = 1500;
  Offset? _downPos;
  Offset? _lastSinglePos;
  Offset? _directDownNorm;
  int _lastDirectAbsMoveMs = 0;
  bool _directDragArmedForGesture = false;
  bool _directScrollActive = false;
  _ScrollAxis _directScrollAxis = _ScrollAxis.none;
  double _directScrollAccumX = 0.0;
  double _directScrollAccumY = 0.0;
  bool _directScrollEmitted = false;
  bool _movedBeyondSlop = false;
  bool _armed = false;
  bool _dragging = false;
  // Set once a second finger joins; the finger left behind does nothing.
  bool _singleConsumed = false;
  Timer? _longPressTimer;
  Timer? _hoverClickTimer;
  int? _pendingHoverClickBtn;
  Duration _pendingHoverClickHold = const Duration(milliseconds: 56);
  Timer? _precisionTapCommitTimer;
  Timer? _precisionTapDragHoldTimer;
  Timer? _doubleClickSecondTimer;
  bool _precisionTapPending = false;
  bool _precisionTapDragCandidate = false;
  bool _precisionTapDragConsumedPendingTap = false;
  int _lastPrecisionTapUpMs = 0;
  Offset? _lastPrecisionTapPos;
  Size _pendingPrecisionTapViewport = Size.zero;

  // Native touch: the lone finger forwarded as a touchscreen contact and its
  // position on the host display.
  int? _touchPointer;
  Offset _touchDownAt = Offset.zero;
  Offset _touchNorm = Offset.zero;
  bool _touchDownSent = false;
  bool _touchTravelled = false;
  bool _touchMovePending = false;
  // A tap right after a tap nearby lands on that tap's host spot, so Windows
  // pairs the two into a double tap (see [_click]).
  Offset _touchTapPos = Offset.zero;
  Timer? _touchDownTimer;
  Timer? _touchTapUpTimer;
  Offset? _pendingTapUpNorm;
  // Minimum hold duration for quick touch taps so Windows Shell / UWP / browsers
  // reliably register synthetic touch taps instead of dropping 0ms down+up pairs.
  static const Duration _quickTapHoldDuration = Duration(milliseconds: 35);
  // With zoom off every contact is forwarded; a lone one is pinned to its
  // landing spot (or the previous tap's) until it slides past the slop.
  int? _soloPointer;
  Offset _soloDownAt = Offset.zero;
  Offset _soloTapPos = Offset.zero;
  Offset _soloNorm = Offset.zero;
  Timer? _touchHeartbeat;
  // Long enough for the second finger of a pinch to land before the host
  // sees the first.
  static const Duration _touchDownDelay = Duration(milliseconds: 80);
  // The host cancels contacts it has not heard about for 1.5 s.
  static const Duration _touchHeartbeatInterval = Duration(milliseconds: 250);

  // Two-finger tracking
  _TwoFingerMode _twoMode = _TwoFingerMode.undecided;
  final Set<int> _twoFingerMovedSet = <int>{};
  double _initialPinchDist = 0.0;
  double _initialZoom = 1.0;
  Offset _lastMultiFocal = Offset.zero;
  Offset _multiStartFocal = Offset.zero;
  Offset _multiTapPos = Offset.zero;
  bool _multiTapEligible = false;
  Timer? _multiTapTimer;
  double _scrollAccumY = 0.0;
  double _scrollAccumX = 0.0;

  // Unbounded 360-degree relative camera tracking for 3D / FPS games.
  bool _manualDesktopOverride = false;
  bool _wasSmartLocked = false;
  bool _wasGameRelativeActive = false;
  bool _wasEffectiveNativeTouch = false;
  int? _gameLookPointer;
  Offset? _gameLookDownPos;
  Offset? _gameLookLastPos;
  bool _gameLookMoved = false;
  bool _gameLookLongArmed = false;
  Timer? _gameLookLongTimer;
  final Map<int, ({Offset downPos, bool moved, bool longArmed, Timer? timer})>
  _gameAuxPointers = {};
  static const double _gameLookSlop = 1.2;
  static const Duration _gameLongTapDuration = Duration(milliseconds: 380);

  bool get _isGameRelativeActive =>
      widget.controlMode == ControlMode.gameRelative ||
      (widget.autoGameRelative &&
          widget.signals.hostStatus.value.smartFullscreenEngaged &&
          !_manualDesktopOverride);

  bool get _isGamingScenario {
    final manual = widget.manualScenarioId.trim();
    if (manual.isNotEmpty) {
      return SessionScenario.fromId(manual) == SessionScenario.gaming;
    }
    if (!widget.autoSwitchScenario) return false;
    return SessionActionCatalog.resolveAutoScenario(
          appContext: widget.signals.appContext.value,
          textFocusActive: false,
          appBindings: widget.appScenarioMappings,
        ) ==
        SessionScenario.gaming;
  }

  /// True when 1-finger slide in [ControlMode.directTouch] should perform
  /// immediate Left-Button Drag (either manually toggled or auto-engaged for
  /// PC games while desktop apps keep natural 1-finger wheel scrolling).
  bool get _effectiveDirectDragMode =>
      widget.directTouchDragMode ||
      (widget.autoGameDirectTouch && _isGamingScenario);

  /// In PC games, bypass Windows PT_TOUCH (`InjectTouchInput`, which hides the
  /// cursor and breaks Unity/Unreal hover & drag) when [autoGameDirectTouch]
  /// is enabled so direct touch always drives real Hardware HID Mouse input.
  bool get _effectiveNativeWindowsTouch =>
      widget.controlMode == ControlMode.directTouch &&
      widget.nativeWindowsTouch &&
      widget.controller.hostStatus.touchInput &&
      !(widget.autoGameDirectTouch && _isGamingScenario);

  @visibleForTesting
  bool get debugEffectiveDirectDragMode => _effectiveDirectDragMode;

  @visibleForTesting
  bool get debugEffectiveNativeWindowsTouch => _effectiveNativeWindowsTouch;

  // Subtle tap feedback ripples, animated by one ticker + repaint notifier.
  final List<_TapRipple> _ripples = [];
  late final _RippleRepaint _rippleRepaint;
  late final Ticker _rippleTicker;
  int _rippleClockUs = 0;
  static const int _rippleLifeUs = 340000;

  int _buildCount = 0;

  /// Test hooks: proves stats ticks don't rebuild the video surface and that
  /// the ripple ticker starts and clears on its own.
  @visibleForTesting
  int get debugBuildCount => _buildCount;

  @visibleForTesting
  int get activeRippleCount => _ripples.length;

  @visibleForTesting
  bool get debugRippleTicking => _rippleTicker.isTicking;

  @visibleForTesting
  double get debugZoom => _zoom;

  @visibleForTesting
  Offset get debugPan => _pan;

  @visibleForTesting
  double get debugLift => _lift;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _rippleRepaint = _RippleRepaint();
    _rippleTicker = createTicker(_onRippleTick);
    _loupe = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 180),
      reverseDuration: const Duration(milliseconds: 260),
    );
    _zoomSpring = AnimationController.unbounded(vsync: this)
      ..addListener(_onZoomSpringTick);
    _liftAnim = AnimationController.unbounded(vsync: this)
      ..addListener(_onLiftTick);
    _cursorRepaint = Listenable.merge([
      _cursorNorm,
      _loupe,
      widget.signals.video,
    ]);
    widget.signals.textFocus.addListener(_updateLift);
    widget.signals.hostStatus.addListener(_onHostStatusChanged);
    widget.signals.appContext.addListener(_onAppContextChanged);
    widget.keyboardBar?.addListener(_updateLift);
    _wasSmartLocked = widget.signals.hostStatus.value.smartFullscreenEngaged;
    _wasGameRelativeActive = _isGameRelativeActive;
    _wasEffectiveNativeTouch = _effectiveNativeWindowsTouch;
  }

  void _onAppContextChanged() {
    if (!mounted) return;
    final nativeNow = _effectiveNativeWindowsTouch;
    if (nativeNow != _wasEffectiveNativeTouch) {
      _wasEffectiveNativeTouch = nativeNow;
      _cancelRemoteContacts();
      if (_touchPointer != null) {
        _touchLift(TouchPhase.cancel);
      }
    }
  }

  void _onHostStatusChanged() {
    if (!mounted) return;
    final smartLocked = widget.signals.hostStatus.value.smartFullscreenEngaged;
    final fgExe = widget.signals.appContext.value.exe.trim().toLowerCase();
    if (smartLocked && !_wasSmartLocked) {
      // Keep user's manual "切桌面" override if the foreground desktop app has
      // not changed (prevents oscillating focus from re-hijacking normal apps).
      if (!_manualDesktopOverride ||
          (fgExe.isNotEmpty &&
              _manualOverrideFgExe.isNotEmpty &&
              fgExe != _manualOverrideFgExe)) {
        _manualDesktopOverride = false;
        _manualOverrideFgExe = '';
      }
    } else if (!smartLocked && _wasSmartLocked) {
      if (fgExe.isNotEmpty &&
          _manualOverrideFgExe.isNotEmpty &&
          fgExe != _manualOverrideFgExe) {
        _manualDesktopOverride = false;
        _manualOverrideFgExe = '';
      }
    }
    _wasSmartLocked = smartLocked;
    final activeNow = _isGameRelativeActive;
    if (activeNow != _wasGameRelativeActive) {
      _wasGameRelativeActive = activeNow;
      _clearStuckPointerState();
      if (activeNow && _zoomed) {
        _clearZoom();
      }
      setState(() {});
    } else {
      setState(() {});
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final ime = MediaQuery.viewInsetsOf(context).bottom;
    if (ime != _imeInset) {
      _imeInset = ime;
      WidgetsBinding.instance.addPostFrameCallback((_) => _updateLift());
    }
  }

  @override
  void didUpdateWidget(covariant TouchControlLayer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.signals != oldWidget.signals) {
      oldWidget.signals.textFocus.removeListener(_updateLift);
      oldWidget.signals.hostStatus.removeListener(_onHostStatusChanged);
      oldWidget.signals.appContext.removeListener(_onAppContextChanged);
      widget.signals.textFocus.addListener(_updateLift);
      widget.signals.hostStatus.addListener(_onHostStatusChanged);
      widget.signals.appContext.addListener(_onAppContextChanged);
      _cursorRepaint = Listenable.merge([
        _cursorNorm,
        _loupe,
        widget.signals.video,
      ]);
      _wasEffectiveNativeTouch = _effectiveNativeWindowsTouch;
    }
    if (widget.controlMode != oldWidget.controlMode ||
        widget.autoGameRelative != oldWidget.autoGameRelative) {
      _manualDesktopOverride = false;
      final activeNow = _isGameRelativeActive;
      if (activeNow != _wasGameRelativeActive) {
        _wasGameRelativeActive = activeNow;
        _clearStuckPointerState();
        if (activeNow && _zoomed) _clearZoom();
      }
    }
    if (widget.keyboardBar != oldWidget.keyboardBar) {
      oldWidget.keyboardBar?.removeListener(_updateLift);
      widget.keyboardBar?.addListener(_updateLift);
    }
    if (widget.keyboardOpen != oldWidget.keyboardOpen) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _updateLift());
    }
    if (widget.magnifierEnabled != oldWidget.magnifierEnabled) {
      _setLoupe(
        widget.magnifierEnabled && _isFineMoving ||
            _precisionDragging && widget.magnifierEnabled,
      );
    }
    if (widget.pinchZoomEnabled != oldWidget.pinchZoomEnabled ||
        widget.controlMode != oldWidget.controlMode ||
        widget.nativeWindowsTouch != oldWidget.nativeWindowsTouch) {
      _cancelRemoteContacts();
    }
    if (widget.nativeWindowsTouch != oldWidget.nativeWindowsTouch ||
        widget.directTouchDragMode != oldWidget.directTouchDragMode ||
        widget.autoGameDirectTouch != oldWidget.autoGameDirectTouch ||
        widget.manualScenarioId != oldWidget.manualScenarioId ||
        widget.controlMode != oldWidget.controlMode) {
      _wasEffectiveNativeTouch = _effectiveNativeWindowsTouch;
      _clearStuckPointerState();
    }
    if (!widget.pinchZoomEnabled && oldWidget.pinchZoomEnabled) {
      if (_touchPointer != null) _touchLift(TouchPhase.cancel);
      _cancelSingleFingerPending();
      _resetSingle();
      _multiTapTimer?.cancel();
      _multiTapEligible = false;
      _twoMode = _TwoFingerMode.undecided;
      _twoFingerMovedSet.clear();
      _activePointers.clear();
      _clearZoom();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.inactive ||
        state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden) {
      _clearStuckPointerState();
    }
  }

  void _clearStuckPointerState() {
    _cancelRemoteContacts();
    _flushPendingTapUp();
    _hoverClickTimer?.cancel();
    _hoverClickTimer = null;
    _pendingHoverClickBtn = null;
    _precisionTapCommitTimer?.cancel();
    _precisionTapCommitTimer = null;
    _precisionTapPending = false;
    _precisionTapDragHoldTimer?.cancel();
    _precisionTapDragHoldTimer = null;
    _doubleClickSecondTimer?.cancel();
    _doubleClickSecondTimer = null;
    _precisionTapDragCandidate = false;
    _precisionTapDragConsumedPendingTap = false;
    if (_touchPointer != null) _touchLift(TouchPhase.cancel);
    if (_dragging || _precisionDragging) {
      widget.controller.sendMouseButton(_leftButton, false);
      _dragging = false;
      _precisionDragging = false;
    }
    _syncDesktopMouseButtons(0);
    _desktopMouseDownNorm = null;
    _releaseAllDockButtons();
    _cancelSingleFingerPending();
    _resetSingle();
    _multiTapTimer?.cancel();
    _multiTapEligible = false;
    _twoMode = _TwoFingerMode.undecided;
    _twoFingerMovedSet.clear();
    _activePointers.clear();
    _pointerLastSeenMs.clear();
    _gameLookLongTimer?.cancel();
    _gameLookLongTimer = null;
    _gameLookLongArmed = false;
    _gameLookPointer = null;
    _gameLookDownPos = null;
    _gameLookLastPos = null;
    _gameLookMoved = false;
    for (final aux in _gameAuxPointers.values) {
      aux.timer?.cancel();
    }
    _gameAuxPointers.clear();
  }

  void _pruneStalePointers(int nowMs) {
    final staleActive = <int>[];
    for (final ptr in _activePointers.keys) {
      final seen = _pointerLastSeenMs[ptr] ?? 0;
      if (nowMs - seen > _stalePointerTimeoutMs) {
        staleActive.add(ptr);
      }
    }
    for (final ptr in staleActive) {
      _activePointers.remove(ptr);
      _pointerLastSeenMs.remove(ptr);
      if (_touchPointer == ptr) {
        _touchLift(TouchPhase.cancel);
      }
    }
    if (staleActive.isNotEmpty && _activePointers.isEmpty) {
      _cancelSingleFingerPending();
      _resetSingle();
      _multiTapTimer?.cancel();
      _multiTapEligible = false;
      _twoMode = _TwoFingerMode.undecided;
      _twoFingerMovedSet.clear();
    }

    if (_remoteContacts.isNotEmpty) {
      bool anyStaleRemote = false;
      for (final ptr in _remoteContacts.keys) {
        final seen = _pointerLastSeenMs[ptr] ?? 0;
        if (nowMs - seen > _stalePointerTimeoutMs) {
          anyStaleRemote = true;
          break;
        }
      }
      if (anyStaleRemote) {
        _cancelRemoteContacts();
        _pointerLastSeenMs.clear();
      }
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _cancelRemoteContacts();
    _flushPendingTapUp();
    if (_touchPointer != null) _touchLift(TouchPhase.cancel);
    // Leaving mid-drag must not leave the host's left/middle/right button held down.
    if (_dragging || _precisionDragging) {
      widget.controller.sendMouseButton(_leftButton, false);
    }
    _syncDesktopMouseButtons(0);
    _releaseAllDockButtons(notifyUi: false);
    _longPressTimer?.cancel();
    _gameLookLongTimer?.cancel();
    for (final aux in _gameAuxPointers.values) {
      aux.timer?.cancel();
    }
    _gameAuxPointers.clear();
    _hoverClickTimer?.cancel();
    _precisionTapCommitTimer?.cancel();
    _precisionTapDragHoldTimer?.cancel();
    _doubleClickSecondTimer?.cancel();
    _multiTapTimer?.cancel();
    _doubleTapTimer?.cancel();
    _fineMoveFadeTimer?.cancel();
    _zoomBadgeTimer?.cancel();
    _rippleTicker.dispose();
    _rippleRepaint.dispose();
    widget.signals.textFocus.removeListener(_updateLift);
    widget.signals.hostStatus.removeListener(_onHostStatusChanged);
    widget.signals.appContext.removeListener(_onAppContextChanged);
    widget.keyboardBar?.removeListener(_updateLift);
    _loupe.dispose();
    _zoomSpring.dispose();
    _liftAnim.dispose();
    _cursorNorm.dispose();
    super.dispose();
  }

  /// Raises the picture just enough for the host caret to clear whatever
  /// keyboard covers the bottom of the screen, and lets it back down after.
  void _updateLift() {
    if (!mounted) return;
    final goal = _liftTarget();
    if ((goal - _liftGoal).abs() < 0.5) return;
    _liftGoal = goal;
    if (OsmiumMotion.reduced(context)) {
      _liftAnim.value = goal;
    } else {
      _liftAnim.animateTo(
        goal,
        duration: const Duration(milliseconds: 220),
        curve: Curves.easeOutCubic,
      );
    }
  }

  double _maxKeyboardLift(Size viewport, double cover) {
    if (cover <= 0 || viewport.isEmpty) return 0.0;
    final resting = _computeVideoRect(viewport).translate(0, _lift);
    return math.max(
      cover,
      (resting.bottom - (viewport.height - cover) + 28.0).clamp(
        0.0,
        viewport.height * 0.85,
      ),
    );
  }

  double _liftTarget() {
    final cover = _imeInset + (widget.keyboardBar?.value ?? 0.0);
    if (cover <= 0 || _lastViewport.isEmpty) {
      return 0.0;
    }
    final resting = _computeVideoRect(_lastViewport).translate(0, _lift);
    final topPad = mounted ? MediaQuery.paddingOf(context).top : 0.0;
    final maxUsefulLift = _maxKeyboardLift(_lastViewport, cover);
    final visibleTop = topPad + 36.0;
    final visibleBottom = math.max(
      visibleTop + 40.0,
      _lastViewport.height - cover - 36.0,
    );

    // Mouse Mode (precisionMouse): NEVER lock the viewport onto host caret!
    // Follow the live virtual mouse cursor so moving the cursor up/down while
    // typing naturally reveals the upper or lower half of the desktop.
    if (widget.controlMode == ControlMode.precisionMouse) {
      final cursorYResting =
          resting.top + _cursorNorm.value.dy.clamp(0.0, 1.0) * resting.height;
      final cursorYCurrent = cursorYResting - _lift;
      if (cursorYCurrent > visibleBottom) {
        return (cursorYResting - visibleBottom).clamp(0.0, maxUsefulLift);
      }
      if (cursorYCurrent < visibleTop && _lift > 0) {
        return (cursorYResting - visibleTop).clamp(0.0, maxUsefulLift);
      }
      return _lift.clamp(0.0, maxUsefulLift);
    }

    // Touch Mode (directTouch): keep the focused text caret or tapped input
    // comfortably visible above the soft keyboard.
    final focus = widget.signals.textFocus.value;
    final caret = focus.caret;
    final double targetNormY;
    final double extraLinePx;
    if (focus.active && caret != null) {
      targetNormY = caret.bottom.clamp(0.0, 1.0);
      extraLinePx = 4.0;
    } else if (_lastInteractionNorm != null) {
      targetNormY = _lastInteractionNorm!.dy.clamp(0.0, 1.0);
      extraLinePx = 22.0;
    } else if (widget.keyboardOpen) {
      targetNormY = _cursorNorm.value.dy.clamp(0.0, 1.0);
      extraLinePx = 22.0;
    } else {
      return 0.0;
    }
    final targetBottom = resting.top + targetNormY * resting.height + extraLinePx;
    if (targetBottom <= visibleBottom) return 0.0;
    return (targetBottom - visibleBottom).clamp(0.0, maxUsefulLift);
  }

  void _recordInteractionNorm(Offset norm, {bool allowRelift = true}) {
    _lastInteractionNorm = norm;
    if (!allowRelift) return;
    final cover = _imeInset + (widget.keyboardBar?.value ?? 0.0);
    if (cover > 0) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _updateLift());
    }
  }

  void _onLiftTick() {
    if (!mounted) return;
    setState(() => _lift = _liftAnim.value);
  }

  void _hapticMedium() {
    if (widget.enableHaptics) OsmiumHaptics.confirm();
  }

  void _onRippleTick(Duration elapsed) {
    _rippleClockUs = elapsed.inMicroseconds;
    _ripples.removeWhere((r) => _rippleClockUs - r.startUs > _rippleLifeUs);
    _rippleRepaint.tick();
    if (_ripples.isEmpty) _rippleTicker.stop();
  }

  void _addRipple(Offset pos, {bool rightClick = false}) {
    if (!_rippleTicker.isTicking) {
      _rippleClockUs = 0;
      _rippleTicker.start();
    }
    _ripples.add(
      _TapRipple(
        position: pos,
        isRightClick: rightClick,
        startUs: _rippleClockUs,
      ),
    );
    _rippleRepaint.tick();
  }

  double _aspectFrom(Size video) => (video.width > 0 && video.height > 0)
      ? (video.width / video.height)
      : (16.0 / 9.0);

  /// Computes the rendered video rectangle inside the full widget viewport,
  /// taking video aspect ratio, zoom, and pan into account. Uses
  /// `widget.signals.video.value.size` as the single source of truth so touch
  /// and virtual cursor mapping stay identical to the painted Texture rect.
  Rect _computeVideoRect(Size viewport) {
    final sigSize = widget.signals.video.value.size;
    if (sigSize.width > 0 && sigSize.height > 0) {
      return _rectFor(viewport, _aspectFrom(sigSize));
    }
    final stats = widget.controller.stats;
    final host = widget.controller.hostStatus;
    final videoW = (stats.videoWidth > 0 ? stats.videoWidth : host.streamWidth)
        .toDouble();
    final videoH =
        (stats.videoHeight > 0 ? stats.videoHeight : host.streamHeight)
            .toDouble();
    return _rectFor(viewport, _aspectFrom(Size(videoW, videoH)));
  }

  Rect _rectFor(Size viewport, double aspect) {
    final viewAspect = viewport.width / math.max(1.0, viewport.height);
    double baseW;
    double baseH;
    if (viewAspect > aspect) {
      baseH = viewport.height;
      baseW = baseH * aspect;
    } else {
      baseW = viewport.width;
      baseH = baseW / aspect;
    }

    final scaledW = baseW * _zoom;
    final scaledH = baseH * _zoom;
    final cx = viewport.width / 2 + _pan.dx;
    final cy = viewport.height / 2 + _pan.dy - _lift;
    return Rect.fromCenter(
      center: Offset(cx, cy),
      width: scaledW,
      height: scaledH,
    );
  }

  /// Keeps the picture's edges from pulling inside the viewport; an axis that
  /// still fits stays centred.
  Offset _clampPan(Offset rawPan, double zoom, Size viewport) {
    if (zoom <= 1.01) return Offset.zero;
    final base = _computeVideoRect(viewport).size / _zoom;
    final maxDx = math.max(0.0, (base.width * zoom - viewport.width) / 2);
    final maxDy = math.max(0.0, (base.height * zoom - viewport.height) / 2);
    return Offset(
      rawPan.dx.clamp(-maxDx, maxDx),
      rawPan.dy.clamp(-maxDy, maxDy),
    );
  }

  bool get _zoomed => _zoom > 1.01;

  /// Fades the precision loupe in and out; it never pops.
  void _setLoupe(bool want) {
    if (!mounted) return;
    final reduced = OsmiumMotion.reduced(context);
    if (!widget.magnifierEnabled) want = false;
    if (want) {
      if (_loupe.value < 1) {
        if (reduced) {
          _loupe.value = 1;
        } else {
          _loupe.forward();
        }
      }
    } else if (_loupe.value > 0) {
      if (reduced) {
        _loupe.value = 0;
      } else {
        _loupe.reverse();
      }
    }
  }

  void _syncZoomBadge({required bool autoHide}) {
    _zoomBadgeTimer?.cancel();
    if (_zoom <= 1.05) {
      if (_zoomBadgeVisible) setState(() => _zoomBadgeVisible = false);
      return;
    }
    if (!_zoomBadgeVisible) setState(() => _zoomBadgeVisible = true);
    if (autoHide) {
      _zoomBadgeTimer = Timer(_zoomBadgeHold, () {
        if (mounted && _zoomBadgeVisible) {
          setState(() => _zoomBadgeVisible = false);
        }
      });
    }
  }

  /// Springs zoom back to 1 after a pinch released near/below it, and re-clamps
  /// any pan that no longer fits the final zoom.
  void _settleZoom(Size viewport) {
    final target = _zoom <= 1.05 ? 1.0 : _zoom.clamp(1.0, 4.0);
    if ((_zoom - target).abs() < 0.001) {
      final clamped = _clampPan(_pan, target, viewport);
      if (_zoom != target || clamped != _pan) {
        setState(() {
          _zoom = target;
          _pan = clamped;
        });
      }
      _syncZoomBadge(autoHide: true);
      return;
    }
    if (OsmiumMotion.reduced(context)) {
      setState(() {
        _zoom = target;
        _pan = _clampPan(_pan, target, viewport);
      });
      _syncZoomBadge(autoHide: true);
    } else {
      _zoomSpring
          .animateWith(
            SpringSimulation(OsmiumMotion.standard, _zoom, target, 0),
          )
          .whenComplete(() {
            if (!mounted || _zoomSpring.isAnimating) return;
            if (target <= 1.01 && (_zoom != 1.0 || _pan != Offset.zero)) {
              setState(() {
                _zoom = 1.0;
                _pan = Offset.zero;
              });
            }
          });
      _syncZoomBadge(autoHide: true);
    }
  }

  void _onZoomSpringTick() {
    if (!mounted) return;
    final next = _zoomSpring.value.clamp(0.88, 4.0);
    setState(() {
      _zoom = next;
      _pan = _clampPan(_pan, next, _lastViewport);
      if (_zoom <= 1.05 && _zoomBadgeVisible) {
        _zoomBadgeTimer?.cancel();
        _zoomBadgeVisible = false;
      }
    });
  }

  Offset _viewportToNorm(Offset localPos, Rect videoRect) {
    final nx = ((localPos.dx - videoRect.left) / math.max(1.0, videoRect.width))
        .clamp(0.0, 1.0);
    final ny = ((localPos.dy - videoRect.top) / math.max(1.0, videoRect.height))
        .clamp(0.0, 1.0);
    return Offset(nx, ny);
  }

  Offset _normToViewport(Offset norm, Rect videoRect) {
    return Offset(
      videoRect.left + norm.dx * videoRect.width,
      videoRect.top + norm.dy * videoRect.height,
    );
  }

  /// Moves the host pointer to [pos] on screen (direct touch semantics).
  Offset _pointAt(Offset pos, Size viewport, {bool reliable = false}) {
    final norm = _viewportToNorm(pos, _computeVideoRect(viewport));
    _sendPointer(norm, reliable: reliable);
    return norm;
  }

  void _sendPointer(Offset norm, {bool reliable = false}) {
    _cursorNorm.value = norm;
    _recordInteractionNorm(norm);
    if (reliable) {
      widget.controller.sendAbsoluteMouseReliable(norm.dx, norm.dy);
    } else {
      widget.controller.sendAbsoluteMouse(norm.dx, norm.dy);
    }
  }

  /// Moves the precision cursor by a finger step, slowed down for tiny steps so
  /// small Windows targets stay hittable.
  void _moveCursorBy(Offset step, Size viewport) {
    final videoRect = _computeVideoRect(viewport);
    final speed = step.distance;
    final accel = speed < 3.5
        ? 0.38
        : speed < 10.0
        ? 0.85
        : (1.0 + ((speed - 10.0) * 0.045)).clamp(1.0, 2.2);
    final gain = widget.sensitivity * accel;
    final current = _cursorNorm.value;
    final next = Offset(
      (current.dx + step.dx * gain / math.max(1.0, videoRect.width)).clamp(
        0.0,
        1.0,
      ),
      (current.dy + step.dy * gain / math.max(1.0, videoRect.height)).clamp(
        0.0,
        1.0,
      ),
    );
    // The cursor moves through a notifier, so dragging in precision mode
    // repaints the cursor layer only — never the whole video surface.
    _cursorNorm.value = next;
    _lastInteractionNorm = next;
    _isFineMoving = true;
    _setLoupe(true);
    _fineMoveFadeTimer?.cancel();
    _fineMoveFadeTimer = Timer(const Duration(milliseconds: 550), () {
      _isFineMoving = false;
      if (mounted) _setLoupe(_precisionDragging || _dragging);
    });
    widget.controller.sendAbsoluteMouse(next.dx, next.dy);
    _keepCursorInView(viewport);
  }

  /// Keeps the precision cursor clear of the soft keyboard when it covers the
  /// lower part of the screen. Never hijacks zoomed viewport panning — panning
  /// a zoomed view is strictly controlled by two-finger drag.
  void _keepCursorInView(Size viewport) {
    final cover = _imeInset + (widget.keyboardBar?.value ?? 0.0);
    if (cover <= 0 || widget.controlMode != ControlMode.precisionMouse) return;

    const margin = 44.0;
    final topPad = mounted ? MediaQuery.paddingOf(context).top : 0.0;
    final visibleTop = topPad + margin;
    final visibleBottom = math.max(
      visibleTop + 36.0,
      viewport.height - cover - margin,
    );

    final p = _cursorPosition(viewport);
    final maxLift = _maxKeyboardLift(viewport, cover);
    var nextLift = _lift;
    if (p.dy < visibleTop && _lift > 0) {
      // Moving cursor UP reveals the upper portion of the desktop smoothly.
      nextLift = (_lift - (visibleTop - p.dy)).clamp(0.0, maxLift);
    } else if (p.dy > visibleBottom && _lift < maxLift) {
      // Moving cursor DOWN lifts the desktop so cursor clears the keyboard.
      nextLift = (_lift + (p.dy - visibleBottom)).clamp(0.0, maxLift);
    }
    if ((nextLift - _lift).abs() > 0.25) {
      _liftAnim.stop();
      _liftGoal = nextLift;
      _liftAnim.value = nextLift;
      setState(() => _lift = nextLift);
    }
  }

  void _onGamePointerDown(PointerDownEvent e) {
    if (_gameLookPointer == null) {
      _gameLookPointer = e.pointer;
      _gameLookDownPos = e.localPosition;
      _gameLookLastPos = e.localPosition;
      _gameLookMoved = false;
      _gameLookLongArmed = false;
      _gameLookLongTimer?.cancel();
      final ptr = e.pointer;
      final downPos = e.localPosition;
      _gameLookLongTimer = Timer(_gameLongTapDuration, () {
        if (!mounted || _gameLookPointer != ptr || _gameLookMoved) return;
        _gameLookLongArmed = true;
        _hapticMedium();
        _addRipple(downPos, rightClick: true);
      });
      return;
    }
    final ptr = e.pointer;
    final downPos = e.localPosition;
    _gameAuxPointers[ptr]?.timer?.cancel();
    final auxTimer = Timer(_gameLongTapDuration, () {
      final cur = _gameAuxPointers[ptr];
      if (!mounted || cur == null || cur.moved) return;
      _gameAuxPointers[ptr] = (
        downPos: cur.downPos,
        moved: false,
        longArmed: true,
        timer: null,
      );
      _hapticMedium();
      _addRipple(downPos, rightClick: true);
    });
    _gameAuxPointers[ptr] = (
      downPos: downPos,
      moved: false,
      longArmed: false,
      timer: auxTimer,
    );
  }

  void _onGamePointerMove(PointerMoveEvent e) {
    if (e.pointer == _gameLookPointer &&
        _gameLookDownPos != null &&
        _gameLookLastPos != null) {
      if (!_gameLookMoved) {
        if ((e.localPosition - _gameLookDownPos!).distance <= _gameLookSlop) {
          return;
        }
        _gameLookMoved = true;
        _gameLookLongArmed = false;
        _gameLookLongTimer?.cancel();
        _gameLookLongTimer = null;
      }
      final step = e.localPosition - _gameLookLastPos!;
      _gameLookLastPos = e.localPosition;
      if (step.dx == 0 && step.dy == 0) return;
      final dist = step.distance;
      final accel = dist < 4.0
          ? 1.0
          : (1.0 + ((dist - 4.0) * 0.032)).clamp(1.0, 2.0);
      final gain = widget.sensitivity.clamp(0.4, 3.0) * 1.85 * accel;
      widget.controller.sendRelativeMouse(step.dx * gain, step.dy * gain);
      return;
    }
    final aux = _gameAuxPointers[e.pointer];
    if (aux != null && !aux.moved) {
      if ((e.localPosition - aux.downPos).distance > _touchSlop) {
        aux.timer?.cancel();
        _gameAuxPointers[e.pointer] = (
          downPos: aux.downPos,
          moved: true,
          longArmed: false,
          timer: null,
        );
      }
    }
  }

  void _onGamePointerUp(PointerEvent e, {required bool cancelled}) {
    if (e.pointer == _gameLookPointer) {
      final moved = _gameLookMoved;
      final longArmed = _gameLookLongArmed;
      final downPos = _gameLookDownPos ?? e.localPosition;
      _gameLookLongTimer?.cancel();
      _gameLookLongTimer = null;
      _gameLookLongArmed = false;
      _gameLookPointer = null;
      _gameLookDownPos = null;
      _gameLookLastPos = null;
      _gameLookMoved = false;
      if (!cancelled && !moved) {
        if (longArmed) {
          widget.controller.sendMouseClick(_rightButton);
          _addRipple(downPos, rightClick: true);
        } else {
          widget.controller.sendMouseClick(_leftButton);
          _addRipple(downPos);
        }
      }
      return;
    }
    final aux = _gameAuxPointers.remove(e.pointer);
    aux?.timer?.cancel();
    if (aux != null && !cancelled && !aux.moved) {
      if (aux.longArmed) {
        widget.controller.sendMouseClick(_rightButton);
        _addRipple(aux.downPos, rightClick: true);
      } else {
        // Secondary finger tap while aiming fires Left Click seamlessly!
        widget.controller.sendMouseClick(_leftButton);
        _addRipple(aux.downPos);
      }
    }
  }

  void _flushPendingHoverClick() {
    if (_hoverClickTimer == null) return;
    _hoverClickTimer!.cancel();
    _hoverClickTimer = null;
    final btn = _pendingHoverClickBtn;
    _pendingHoverClickBtn = null;
    if (btn != null && mounted) {
      widget.controller.sendMouseClick(
        btn,
        holdDuration: _pendingHoverClickHold,
      );
    }
  }

  // Desktop mouse button bitmask for macOS / iPadOS pointer / OTG mouse input.
  int _desktopMouseButtonsMask = 0;
  Offset? _desktopMouseDownNorm;
  bool _desktopPointerHovering = false;
  double _panZoomWheelAccumX = 0;
  double _panZoomWheelAccumY = 0;
  double _panZoomStartScale = 1.0;

  static bool _isDesktopPointerKind(PointerDeviceKind kind) {
    return kind == PointerDeviceKind.mouse ||
        kind == PointerDeviceKind.trackpad ||
        kind == PointerDeviceKind.stylus ||
        kind == PointerDeviceKind.invertedStylus;
  }

  static int _flutterButtonBitToOsmium(int bit) {
    if (bit == kPrimaryMouseButton) return 1;
    // Osmium protocol button IDs: 1 = Left, 2 = Middle, 3 = Right, 4 = Back, 5 = Forward.
    if (bit == kMiddleMouseButton) return 2;
    if (bit == kSecondaryMouseButton) return 3;
    if (bit == kBackMouseButton) return 4;
    if (bit == kForwardMouseButton) return 5;
    return 0;
  }

  static const List<int> _desktopButtonBits = [
    kPrimaryMouseButton,
    kSecondaryMouseButton,
    kMiddleMouseButton,
    kBackMouseButton,
    kForwardMouseButton,
  ];

  void _syncDesktopMouseButtons(int nextMask) {
    if (nextMask == _desktopMouseButtonsMask) return;
    for (final bit in _desktopButtonBits) {
      final wasDown = (_desktopMouseButtonsMask & bit) != 0;
      final isDown = (nextMask & bit) != 0;
      if (wasDown != isDown) {
        final btn = _flutterButtonBitToOsmium(bit);
        if (btn > 0) {
          widget.controller.sendMouseButton(btn, isDown);
        }
      }
    }
    _desktopMouseButtonsMask = nextMask;
  }

  void _onDesktopPointerHover(PointerHoverEvent e, Size viewport) {
    if (!_isDesktopPointerKind(e.kind)) return;
    if (!_desktopPointerHovering && mounted) {
      setState(() => _desktopPointerHovering = true);
    }
    if (_isGameRelativeActive) {
      if (e.delta.distanceSquared > 0) {
        widget.controller.sendRelativeMouse(
          e.delta.dx * widget.sensitivity,
          e.delta.dy * widget.sensitivity,
        );
      }
      return;
    }
    final norm = _viewportToNorm(e.localPosition, _computeVideoRect(viewport));
    _cursorNorm.value = norm;
    _lastInteractionNorm = norm;
    widget.controller.sendAbsoluteMouse(norm.dx, norm.dy);
  }

  void _onDesktopPointerPanZoomStart(PointerPanZoomStartEvent e) {
    widget.onUserInteraction();
    _zoomSpring.stop();
    _panZoomWheelAccumX = 0;
    _panZoomWheelAccumY = 0;
    _panZoomStartScale = _zoom;
  }

  void _onDesktopPointerPanZoomUpdate(
    PointerPanZoomUpdateEvent e,
    Size viewport,
  ) {
    if (widget.pinchZoomEnabled && (e.scale - 1.0).abs() > 0.04) {
      final nextZoom = (_panZoomStartScale * e.scale).clamp(1.0, 4.0);
      final center = viewport.center(Offset(0, -_lift));
      final focal = e.localPosition;
      final anchored =
          focal -
          center -
          (focal - center - _pan) * (nextZoom / _zoom) +
          e.panDelta;
      setState(() {
        _zoom = nextZoom <= 1.05 ? 1.0 : nextZoom;
        _pan = _zoom <= 1.01
            ? Offset.zero
            : _clampPan(anchored, _zoom, viewport);
        _zoomBadgeTimer?.cancel();
        _zoomBadgeVisible = _zoom > 1.05;
      });
      return;
    }
    if (widget.pinchZoomEnabled && _zoomed) {
      if (e.panDelta != Offset.zero) {
        setState(() {
          _pan = _clampPan(_pan + e.panDelta, _zoom, viewport);
          _zoomBadgeTimer?.cancel();
          _zoomBadgeVisible = _zoom > 1.05;
        });
      }
      return;
    }
    final norm = _viewportToNorm(e.localPosition, _computeVideoRect(viewport));
    _cursorNorm.value = norm;
    if (!_isGameRelativeActive) {
      widget.controller.sendAbsoluteMouse(norm.dx, norm.dy);
    }
    final sens = widget.scrollSensitivity.clamp(0.4, 2.5);
    final sign = widget.reverseScrollDirection ? -1 : 1;
    _panZoomWheelAccumY += e.panDelta.dy * sens;
    _panZoomWheelAccumX += e.panDelta.dx * sens;
    const stepPx = 12.0;
    var stepsY = 0;
    while (_panZoomWheelAccumY.abs() >= stepPx) {
      stepsY += _panZoomWheelAccumY > 0 ? 1 : -1;
      _panZoomWheelAccumY -= (_panZoomWheelAccumY > 0 ? stepPx : -stepPx);
    }
    var stepsX = 0;
    while (_panZoomWheelAccumX.abs() >= stepPx) {
      stepsX += _panZoomWheelAccumX > 0 ? 1 : -1;
      _panZoomWheelAccumX -= (_panZoomWheelAccumX > 0 ? stepPx : -stepPx);
    }
    if (stepsX != 0 || stepsY != 0) {
      widget.controller.sendMouseWheel(
        dx: stepsX * 120 * sign,
        dy: stepsY * 120 * sign,
      );
    }
  }

  void _onDesktopPointerPanZoomEnd(PointerPanZoomEndEvent e) {
    _panZoomWheelAccumX = 0;
    _panZoomWheelAccumY = 0;
    if (_zoomed) {
      _syncZoomBadge(autoHide: true);
    }
  }

  void _onDesktopPointerSignal(PointerSignalEvent e, Size viewport) {
    if (e is! PointerScrollEvent) return;
    widget.onUserInteraction();
    final norm = _viewportToNorm(e.localPosition, _computeVideoRect(viewport));
    _cursorNorm.value = norm;
    widget.controller.sendAbsoluteMouse(norm.dx, norm.dy);
    final sign = widget.reverseScrollDirection ? -1 : 1;
    final scale = 3.0 * widget.scrollSensitivity.clamp(0.4, 2.5);
    final dy = (-e.scrollDelta.dy * scale).round().clamp(-1200, 1200) * sign;
    final dx = (e.scrollDelta.dx * scale).round().clamp(-1200, 1200) * sign;
    if (dx != 0 || dy != 0) {
      widget.controller.sendMouseWheel(dx: dx, dy: dy);
    }
  }

  void _onPointerDown(PointerDownEvent e, Size viewport) {
    if (_isDesktopPointerKind(e.kind)) {
      widget.onUserInteraction();
      final norm = _viewportToNorm(e.localPosition, _computeVideoRect(viewport));
      _cursorNorm.value = norm;
      _lastInteractionNorm = norm;
      _desktopMouseDownNorm = norm;
      if (!_isGameRelativeActive) {
        widget.controller.sendAbsoluteMouseReliable(norm.dx, norm.dy);
      }
      final mask = e.buttons != 0 ? e.buttons : kPrimaryMouseButton;
      _syncDesktopMouseButtons(mask);
      return;
    }
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    _pruneStalePointers(nowMs);
    _pointerLastSeenMs[e.pointer] = nowMs;
    _flushPendingHoverClick();
    widget.onUserInteraction();
    if (_isGameRelativeActive) {
      _onGamePointerDown(e);
      return;
    }
    final nativeTouch = _effectiveNativeWindowsTouch;
    if (_remoteContacts.isNotEmpty ||
        (_activePointers.isEmpty && nativeTouch && !widget.pinchZoomEnabled)) {
      if (_remoteContacts.length >= TouchContact.maxContacts) return;
      final usedIds = _remoteContacts.values
          .map((contact) => contact.id)
          .toSet();
      final id = Iterable<int>.generate(TouchContact.maxContacts)
          .firstWhere((id) => !usedIds.contains(id));
      if (_remoteContacts.isEmpty) {
        final followUp = _followUpNorm(e.localPosition);
        _soloPointer = e.pointer;
        _soloDownAt = e.localPosition;
        _soloTapPos = followUp != null ? _lastTapPos! : e.localPosition;
        _soloNorm =
            followUp ??
            _viewportToNorm(e.localPosition, _computeVideoRect(viewport));
      } else {
        _soloPointer = null;
        _forgetTap();
      }
      _setRemoteContact(
        e,
        viewport,
        id,
        TouchPhase.down,
        norm: e.pointer == _soloPointer ? _soloNorm : null,
      );
      _addRipple(e.localPosition);
      _touchHeartbeat ??= Timer.periodic(
        _touchHeartbeatInterval,
        (_) => widget.controller.sendTouch(_remoteContacts.values.toList()),
      );
      return;
    }
    if (_activePointers.isEmpty) {
      if (nativeTouch) {
        _activePointers[e.pointer] = e.localPosition;
        _touchDown(e, viewport);
        return;
      }
    } else if (_touchPointer != null) {
      // A second finger makes the gesture the phone's; the host forgets the
      // first one without clicking.
      _touchLift(TouchPhase.cancel);
    }
    _activePointers[e.pointer] = e.localPosition;

    if (_activePointers.length == 2) {
      _zoomSpring.stop();
      _cancelSingleFingerPending();
      _forgetTap();
      final pts = _activePointers.values.toList();
      _initialPinchDist = (pts[0] - pts[1]).distance;
      _initialZoom = _zoom;
      _lastMultiFocal = (pts[0] + pts[1]) / 2;
      _multiStartFocal = _lastMultiFocal;
      // Between the fingers, not under whichever happened to land first.
      _multiTapPos = _lastMultiFocal;
      _twoMode = _TwoFingerMode.undecided;
      _twoFingerMovedSet.clear();
      _scrollAccumX = 0;
      _scrollAccumY = 0;
      _multiTapEligible = true;
      _multiTapTimer?.cancel();
      _multiTapTimer = Timer(_twoFingerTapWindow, () {
        _multiTapEligible = false;
      });
      return;
    }

    if (_activePointers.length > 2) {
      _multiTapEligible = false;
      return;
    }

    _downPos = e.localPosition;
    _lastSinglePos = e.localPosition;
    _directDownNorm = null;
    _directDragArmedForGesture = _effectiveDirectDragMode;
    _directScrollActive = false;
    _directScrollAxis = _ScrollAxis.none;
    _directScrollAccumX = 0.0;
    _directScrollAccumY = 0.0;
    _directScrollEmitted = false;
    _movedBeyondSlop = false;
    _armed = false;
    _dragging = false;
    _singleConsumed = false;
    _precisionTapDragCandidate = false;
    _precisionTapDragConsumedPendingTap = false;
    _longPressTimer?.cancel();
    _precisionTapDragHoldTimer?.cancel();

    if (widget.controlMode == ControlMode.directTouch) {
      // Hardware Mouse Direct Touch (works identically at 1x and when zoomed in):
      // - Reliably position host cursor on press (mapped through zoomed videoRect)
      //   so hover-sensitive UI/game elements immediately receive cursor hover.
      // - Never press Left Button prematurely on down or short pauses!
      // - Desktop apps: 1-finger swipe scrolls naturally; 320ms hold arms
      //   Right-Click on release or Left-Button Drag on slide.
      // - PC games (or directTouchDragMode): 1-finger swipe immediately drags
      //   with Left Button held.
      // - Panning a zoomed viewport is exclusively handled by 2-finger drag.
      final followUp = _followUpNorm(e.localPosition);
      final norm =
          followUp ??
          _viewportToNorm(e.localPosition, _computeVideoRect(viewport));
      _directDownNorm = norm;
      _sendPointer(norm, reliable: true);
      _lastDirectAbsMoveMs = nowMs;
      _longPressTimer = Timer(_holdDelay, () => _arm(viewport));
      return;
    }

    // ControlMode.precisionMouse: when a floating mouse button (L/M/R) is held
    // by another thumb, skip tap-drag/long-press timers so this finger drives
    // the cursor immediately for crisp multi-touch drag!
    if (_heldDockButtons.isNotEmpty) {
      return;
    }

    // ControlMode.precisionMouse: check for QQ-Remote / laptop-trackpad
    // "tap once, then press & hold/slide to drag" (Tap-then-Hold-Drag).
    final tapAgeMs = nowMs - _lastPrecisionTapUpMs;
    final nearLastTap =
        _lastPrecisionTapPos != null &&
        (e.localPosition - _lastPrecisionTapPos!).distance <=
            _precisionTapDragSlop;
    if (_precisionTapPending) {
      if (nearLastTap) {
        // Intercept the pending click before it fires so dragging window title
        // bars, files, or game items never triggers an accidental double-click!
        _precisionTapCommitTimer?.cancel();
        _precisionTapCommitTimer = null;
        _precisionTapPending = false;
        _precisionTapDragCandidate = true;
        _precisionTapDragConsumedPendingTap = true;
        _precisionTapDragHoldTimer = Timer(
          _precisionTapDragHoldDelay,
          _activatePrecisionTapDrag,
        );
        return;
      } else {
        _commitPendingPrecisionTap();
      }
    } else if (_lastPrecisionTapUpMs > 0 &&
        tapAgeMs <= _precisionTapDragWindow.inMilliseconds &&
        nearLastTap &&
        !_precisionDragging) {
      // Follow-up press within 185..420ms after Tap #1 (QQ-Remote style: tap
      // once to select, then hold 180ms to grab & drag; sliding immediately
      // still moves the cursor normally so you never accidentally drag after clicking).
      _precisionTapDragCandidate = true;
      _precisionTapDragConsumedPendingTap = false;
      _precisionTapDragHoldTimer = Timer(
        _precisionFollowUpHoldDelay,
        _activatePrecisionTapDrag,
      );
      return;
    }

    _longPressTimer = Timer(_holdDelay, () => _arm(viewport));
  }

  void _commitPendingPrecisionTap() {
    _precisionTapCommitTimer?.cancel();
    _precisionTapCommitTimer = null;
    if (!_precisionTapPending) return;
    _precisionTapPending = false;
    if (!mounted) return;
    final vp = _pendingPrecisionTapViewport.isEmpty
        ? _lastViewport
        : _pendingPrecisionTapViewport;
    if (vp.isEmpty) return;
    _click(vp, right: false, at: Offset.zero);
  }

  void _activatePrecisionTapDrag() {
    _precisionTapDragHoldTimer?.cancel();
    _precisionTapDragHoldTimer = null;
    if (!mounted ||
        _singleConsumed ||
        _activePointers.length != 1 ||
        !_precisionTapDragCandidate ||
        _dragging ||
        _precisionDragging) {
      return;
    }
    _dragging = true;
    _precisionTapDragConsumedPendingTap = false;
    _hapticMedium();
    widget.controller.sendAbsoluteMouse(
      _cursorNorm.value.dx,
      _cursorNorm.value.dy,
    );
    widget.controller.sendMouseButton(_leftButton, true);
    _setLoupe(true);
    setState(() {});
  }

  /// The hold registered: moving now drags with Left Button, lifting right-clicks.
  void _arm(Size viewport) {
    if (!mounted ||
        _movedBeyondSlop ||
        _singleConsumed ||
        _activePointers.length != 1 ||
        _downPos == null) {
      return;
    }
    _armed = true;
    _hapticMedium();
    if (widget.controlMode == ControlMode.directTouch) {
      if (_directDownNorm != null) {
        _sendPointer(_directDownNorm!);
      } else {
        _directDownNorm = _pointAt(_downPos!, viewport);
        _lastDirectAbsMoveMs = DateTime.now().millisecondsSinceEpoch;
      }
      _addRipple(_downPos!, rightClick: true);
    } else {
      _setLoupe(true);
      setState(() {});
    }
  }

  void _onPointerMove(PointerMoveEvent e, Size viewport) {
    if (_isDesktopPointerKind(e.kind)) {
      final norm = _viewportToNorm(e.localPosition, _computeVideoRect(viewport));
      _cursorNorm.value = norm;
      _lastInteractionNorm = norm;
      if (_isGameRelativeActive) {
        widget.controller.sendRelativeMouse(
          e.delta.dx * widget.sensitivity,
          e.delta.dy * widget.sensitivity,
        );
      } else {
        widget.controller.sendAbsoluteMouse(norm.dx, norm.dy);
      }
      final keepButtonsOnZeroMove =
          e.kind == PointerDeviceKind.stylus ||
          e.kind == PointerDeviceKind.invertedStylus ||
          e.kind == PointerDeviceKind.trackpad;
      final nextMask = (keepButtonsOnZeroMove && e.buttons == 0)
          ? (_desktopMouseButtonsMask != 0
              ? _desktopMouseButtonsMask
              : (e.kind == PointerDeviceKind.trackpad ? 0 : kPrimaryMouseButton))
          : e.buttons;
      _syncDesktopMouseButtons(nextMask);
      return;
    }
    _pointerLastSeenMs[e.pointer] = DateTime.now().millisecondsSinceEpoch;
    if (_isGameRelativeActive ||
        e.pointer == _gameLookPointer ||
        _gameAuxPointers.containsKey(e.pointer)) {
      _onGamePointerMove(e);
      return;
    }
    final remote = _remoteContacts[e.pointer];
    if (remote != null) {
      if (e.pointer == _soloPointer &&
          (e.localPosition - _soloDownAt).distance > _touchSlop) {
        _soloPointer = null;
        _forgetTap();
      }
      _setRemoteContact(
        e,
        viewport,
        remote.id,
        TouchPhase.move,
        norm: e.pointer == _soloPointer ? _soloNorm : null,
      );
      return;
    }
    if (e.pointer == _touchPointer) {
      _activePointers[e.pointer] = e.localPosition;
      _touchMove(e, viewport);
      return;
    }
    if (!_activePointers.containsKey(e.pointer)) return;
    _activePointers[e.pointer] = e.localPosition;

    if (_activePointers.length == 2) {
      // Pair both pointers' per-frame moves before measuring finger distance so
      // a fast parallel 2-finger pan never sees a half-frame phantom pinch spike.
      // If the same finger moves twice in a row (1-thumb-anchored pinch), process
      // immediately so stationary-thumb zooming stays responsive at full frame rate.
      if (_twoFingerMovedSet.isEmpty) {
        _twoFingerMovedSet.add(e.pointer);
        return;
      }
      if (_twoFingerMovedSet.contains(e.pointer)) {
        _onTwoFingerMove(viewport);
        return;
      }
      _twoFingerMovedSet.clear();
      _onTwoFingerMove(viewport);
      return;
    }

    if (_activePointers.length != 1 ||
        _singleConsumed ||
        _downPos == null ||
        _lastSinglePos == null) {
      return;
    }

    if (!_movedBeyondSlop) {
      final slop = widget.controlMode == ControlMode.directTouch
          ? (_directDragArmedForGesture && !_armed
                ? _directSlideSlop
                : _touchSlop)
          : (_heldDockButtons.isNotEmpty
                ? 3.0
                : (_armed ? _touchSlop : _precisionHoldCancelSlop));
      if ((e.localPosition - _downPos!).distance <= slop) return;
      _movedBeyondSlop = true;
      _longPressTimer?.cancel();
      _precisionTapDragHoldTimer?.cancel();
      _forgetTap();

      if (widget.controlMode == ControlMode.directTouch) {
        if (_armed && !_dragging) {
          // User held 320ms then slid -> intentional Left-Button Drag.
          _armed = false;
          final startNorm =
              _directDownNorm ??
              _viewportToNorm(_downPos!, _computeVideoRect(viewport));
          _sendPointer(startNorm, reliable: true);
          _dragging = true;
          widget.controller.sendMouseButton(_leftButton, true);
        } else if (_directDragArmedForGesture && !_dragging) {
          // Game-aware or explicit drag-swipe mode (auto-chess/card/RTS/map-drag games).
          final startNorm =
              _directDownNorm ??
              _viewportToNorm(_downPos!, _computeVideoRect(viewport));
          _sendPointer(startNorm, reliable: true);
          _dragging = true;
          widget.controller.sendMouseButton(_leftButton, true);
        } else if (!_dragging) {
          // Default directTouch 1-finger swipe -> natural Mouse Wheel scroll
          // at the swipe origin without ever holding Left Mouse Button or
          // hijacking into viewport pan (even while zoomed in).
          final startNorm =
              _directDownNorm ??
              _viewportToNorm(_downPos!, _computeVideoRect(viewport));
          _sendPointer(startNorm);
          final total = e.localPosition - _downPos!;
          final ax = total.dx.abs();
          final ay = total.dy.abs();
          _directScrollAxis = ay >= ax * 1.15
              ? _ScrollAxis.vertical
              : (ax >= ay * 1.35 ? _ScrollAxis.horizontal : _ScrollAxis.both);
          _directScrollAccumX = 0.0;
          _directScrollAccumY = 0.0;
          _directScrollEmitted = false;
          _directScrollActive = true;
        }
      } else if (_precisionTapDragConsumedPendingTap &&
          !_dragging &&
          !_precisionDragging) {
        // User tapped once and immediately slid to move the cursor (did not
        // hold for Tap-then-Hold-Drag): commit Tap #1 cleanly and move cursor!
        _precisionTapDragCandidate = false;
        _precisionTapDragConsumedPendingTap = false;
        _click(viewport, right: false, at: Offset.zero);
      } else if (_armed && !_precisionDragging && !_dragging) {
        _armed = false;
        _dragging = true;
        widget.controller.sendAbsoluteMouse(
          _cursorNorm.value.dx,
          _cursorNorm.value.dy,
        );
        widget.controller.sendMouseButton(_leftButton, true);
        setState(() {});
      }
    }

    // Measured from the last applied position, so the slop is not lost.
    final step = e.localPosition - _lastSinglePos!;
    _lastSinglePos = e.localPosition;

    if (widget.controlMode == ControlMode.precisionMouse) {
      _moveCursorBy(step, viewport);
    } else if (_dragging) {
      _pointAt(e.localPosition, viewport);
    } else if (_directScrollActive) {
      final scrollSign = widget.reverseScrollDirection ? -1 : 1;
      final stepY = (_directScrollStepY / widget.scrollSensitivity.clamp(0.4, 2.5));
      final stepX = (_directScrollStepX / widget.scrollSensitivity.clamp(0.4, 2.5));
      if (_directScrollAxis != _ScrollAxis.horizontal) {
        _directScrollAccumY += step.dy;
        if (_directScrollAccumY.abs() >= stepY) {
          final steps = (_directScrollAccumY / stepY).truncate();
          _directScrollAccumY -= steps * stepY;
          if (steps != 0) {
            _directScrollEmitted = true;
            widget.controller.sendMouseWheel(dy: steps * 120 * scrollSign);
          }
        }
      }
      if (_directScrollAxis != _ScrollAxis.vertical) {
        _directScrollAccumX += step.dx;
        if (_directScrollAccumX.abs() >= stepX) {
          final steps = (_directScrollAccumX / stepX).truncate();
          _directScrollAccumX -= steps * stepX;
          if (steps != 0) {
            _directScrollEmitted = true;
            widget.controller.sendMouseWheel(dx: -steps * 120 * scrollSign);
          }
        }
      }
    }
  }

  void _onTwoFingerMove(Size viewport) {
    final pts = _activePointers.values.toList();
    final dist = (pts[0] - pts[1]).distance;
    final focal = (pts[0] + pts[1]) / 2;
    final prevFocal = _lastMultiFocal;
    _lastMultiFocal = focal;

    final canViewportTransform = widget.pinchZoomEnabled;
    final pinchThreshold = _zoomed ? _zoomedPinchSlop : _pinchSlop;
    final panOrScrollThreshold =
        (canViewportTransform && _zoomed) ? _twoFingerPanSlop : _scrollSlop;

    if (_twoMode == _TwoFingerMode.undecided) {
      final distDelta = dist - _initialPinchDist;
      final slid = (focal - _multiStartFocal).distance > panOrScrollThreshold;
      if (canViewportTransform && distDelta.abs() > pinchThreshold) {
        // Deadzone rebase so gentle pinches don't jump while fast pinches
        // respond immediately without swallowing the first frame.
        _twoMode = _TwoFingerMode.pinch;
        _initialPinchDist = math.max(
          12.0,
          _initialPinchDist +
              (distDelta > 0 ? pinchThreshold : -pinchThreshold),
        );
        _initialZoom = _zoom;
        _multiTapEligible = false;
      } else if (slid) {
        _multiTapEligible = false;
        if (canViewportTransform && _zoomed) {
          // While zoomed in, 2-finger drag pans the zoomed viewport instead of
          // sending remote scroll events.
          _twoMode = _TwoFingerMode.viewportPan;
        } else {
          _twoMode = _TwoFingerMode.scroll;
          if (widget.controlMode == ControlMode.directTouch) {
            // Windows scrolls whatever sits under the pointer.
            _pointAt(_multiStartFocal, viewport);
          }
          return;
        }
      } else {
        return;
      }
    }

    if (_twoMode == _TwoFingerMode.viewportPan) {
      final distDelta = dist - _initialPinchDist;
      if (canViewportTransform && distDelta.abs() > _zoomedPinchSlop) {
        // Seamlessly transition from 2-finger viewport pan into pinch zoom+pan
        // when the user pinches inward/outward without lifting fingers.
        _twoMode = _TwoFingerMode.pinch;
        _initialPinchDist = math.max(
          12.0,
          _initialPinchDist +
              (distDelta > 0 ? _zoomedPinchSlop : -_zoomedPinchSlop),
        );
        _initialZoom = _zoom;
      } else {
        final deltaFocal = focal - prevFocal;
        if (deltaFocal != Offset.zero) {
          setState(() {
            _pan = _clampPan(_pan + deltaFocal, _zoom, viewport);
            _zoomBadgeTimer?.cancel();
            _zoomBadgeVisible = _zoom > 1.05;
          });
        }
        return;
      }
    }

    if (_twoMode == _TwoFingerMode.pinch) {
      final ratio = _initialPinchDist >= 12.0 ? dist / _initialPinchDist : 1.0;
      // A little rubber-band below 1.0; the release springs it back.
      final nextZoom = (_initialZoom * ratio).clamp(0.88, 4.0);
      // Keep the content under the fingers anchored while it scales (including
      // any vertical keyboard _lift offset).
      final center = viewport.center(Offset(0, -_lift));
      final anchored =
          focal - center - (prevFocal - center - _pan) * (nextZoom / _zoom);
      setState(() {
        _pan = _clampPan(anchored, nextZoom, viewport);
        _zoom = nextZoom;
        _zoomBadgeTimer?.cancel();
        _zoomBadgeVisible = nextZoom > 1.05;
      });
      return;
    }

    final deltaFocal = focal - prevFocal;
    final scrollSign = widget.reverseScrollDirection ? -1 : 1;
    final stepY = 14.0 / widget.scrollSensitivity.clamp(0.4, 2.5);
    final stepX = 18.0 / widget.scrollSensitivity.clamp(0.4, 2.5);
    _scrollAccumY += deltaFocal.dy;
    _scrollAccumX += deltaFocal.dx;
    if (_scrollAccumY.abs() >= stepY) {
      final steps = (_scrollAccumY / stepY).truncate();
      _scrollAccumY -= steps * stepY;
      widget.controller.sendMouseWheel(dy: steps * 120 * scrollSign);
    }
    if (_scrollAccumX.abs() >= stepX) {
      final steps = (_scrollAccumX / stepX).truncate();
      _scrollAccumX -= steps * stepX;
      widget.controller.sendMouseWheel(dx: -steps * 120 * scrollSign);
    }
  }

  void _onPointerUp(PointerUpEvent e, Size viewport) {
    if (_isDesktopPointerKind(e.kind)) {
      final norm = _viewportToNorm(e.localPosition, _computeVideoRect(viewport));
      _cursorNorm.value = norm;
      final downNorm = _desktopMouseDownNorm;
      _desktopMouseDownNorm = null;
      // Only send a pre-up reliable move on real drag displacement (>0.2% of viewport)
      // so stationary physical mouse clicks never trigger accidental micro-drags.
      if (!_isGameRelativeActive &&
          (downNorm == null || (norm - downNorm).distance > 0.002)) {
        widget.controller.sendAbsoluteMouseReliable(norm.dx, norm.dy);
      }
      final isStylus = e.kind == PointerDeviceKind.stylus ||
          e.kind == PointerDeviceKind.invertedStylus;
      final nextMask = (isStylus || e.buttons == _desktopMouseButtonsMask)
          ? 0
          : e.buttons;
      _syncDesktopMouseButtons(nextMask);
      return;
    }
    _pointerLastSeenMs.remove(e.pointer);
    if (e.pointer == _gameLookPointer ||
        _gameAuxPointers.containsKey(e.pointer)) {
      _onGamePointerUp(e, cancelled: false);
      return;
    }
    if (_remoteContacts.containsKey(e.pointer)) {
      final tap = e.pointer == _soloPointer;
      _finishRemoteContact(
        e,
        viewport,
        TouchPhase.up,
        norm: tap ? _soloNorm : null,
      );
      if (tap) {
        _soloPointer = null;
        _rememberTap(_soloTapPos, _soloNorm);
      }
      return;
    }
    if (e.pointer == _touchPointer) {
      _activePointers.remove(e.pointer);
      _touchLift(TouchPhase.up, at: e.localPosition, viewport: viewport);
      return;
    }
    if (!_activePointers.containsKey(e.pointer)) return;
    final count = _activePointers.length;
    _activePointers.remove(e.pointer);

    if (count >= 2) {
      if (count == 2) _endTwoFinger(viewport);
      if (_activePointers.length == 2) _rebaseTwoFinger();
      return;
    }

    _longPressTimer?.cancel();
    _precisionTapDragHoldTimer?.cancel();
    if (!_singleConsumed) {
      if (_dragging) {
        if (widget.controlMode == ControlMode.directTouch && _movedBeyondSlop) {
          _pointAt(e.localPosition, viewport, reliable: true);
        }
        widget.controller.sendMouseButton(_leftButton, false);
        if (widget.controlMode == ControlMode.directTouch &&
            !_movedBeyondSlop &&
            _downPos != null &&
            _directDownNorm != null) {
          _rememberTap(_downPos!, _directDownNorm!);
        }
        if (widget.controlMode == ControlMode.precisionMouse) {
          _dragging = false;
          _armed = false;
          _setLoupe(_precisionDragging || _isFineMoving);
          setState(() {});
        }
      } else if (_directScrollActive) {
        if (!_directScrollEmitted && _downPos != null) {
          final total = e.localPosition - _downPos!;
          if (_directScrollAxis != _ScrollAxis.horizontal &&
              total.dy.abs() >= _directScrollFlickMin) {
            widget.controller.sendMouseWheel(dy: total.dy < 0 ? -120 : 120);
          } else if (_directScrollAxis != _ScrollAxis.vertical &&
              total.dx.abs() >= _directScrollFlickMin) {
            widget.controller.sendMouseWheel(dx: total.dx < 0 ? 120 : -120);
          }
        }
      } else if (!_movedBeyondSlop) {
        if (widget.controlMode == ControlMode.precisionMouse) {
          if (_heldDockButtons.isNotEmpty) {
            // Another finger is actively holding L/M/R on the mouse pad; never
            // emit a conflicting tap-click on the canvas.
          } else if (_armed) {
            _armed = false;
            _setLoupe(_precisionDragging || _isFineMoving);
            setState(() {});
            _click(viewport, right: true, at: _downPos ?? e.localPosition);
          } else if (_precisionTapDragCandidate) {
            // Quick lift on Tap #2 -> crisp Double-Click!
            _lastPrecisionTapUpMs = 0;
            _lastPrecisionTapPos = null;
            if (_precisionTapDragConsumedPendingTap) {
              _click(
                viewport,
                right: false,
                at: Offset.zero,
                holdDuration: const Duration(milliseconds: 30),
              );
              _doubleClickSecondTimer?.cancel();
              _doubleClickSecondTimer = Timer(
                const Duration(milliseconds: 65),
                () {
                  _doubleClickSecondTimer = null;
                  if (mounted) {
                    _click(
                      viewport,
                      right: false,
                      at: Offset.zero,
                      holdDuration: const Duration(milliseconds: 35),
                    );
                  }
                },
              );
            } else {
              _click(viewport, right: false, at: Offset.zero);
            }
          } else if (_precisionDragging) {
            _click(viewport, right: false, at: Offset.zero);
          } else {
            // Defer single-click briefly (185ms) so a rapid follow-up press+hold
            // becomes a clean Tap-then-Hold-Drag without double-clicking.
            _lastPrecisionTapUpMs = DateTime.now().millisecondsSinceEpoch;
            _lastPrecisionTapPos = e.localPosition;
            _pendingPrecisionTapViewport = viewport;
            _precisionTapPending = true;
            _precisionTapCommitTimer?.cancel();
            _precisionTapCommitTimer = Timer(
              _precisionTapCommitDelay,
              _commitPendingPrecisionTap,
            );
          }
        } else {
          final isRight = _armed;
          _armed = false;
          _click(
            viewport,
            right: isRight,
            at: _downPos ?? e.localPosition,
            ensureHover: true,
          );
        }
      } else if (widget.controlMode == ControlMode.precisionMouse && _armed) {
        _armed = false;
        _setLoupe(_precisionDragging || _isFineMoving);
        setState(() {});
      }
    }
    _resetSingle();
  }

  void _onPointerCancel(PointerCancelEvent e, Size viewport) {
    if (_isDesktopPointerKind(e.kind)) {
      _syncDesktopMouseButtons(0);
      return;
    }
    _pointerLastSeenMs.remove(e.pointer);
    if (e.pointer == _gameLookPointer ||
        _gameAuxPointers.containsKey(e.pointer)) {
      _onGamePointerUp(e, cancelled: true);
      return;
    }
    if (_remoteContacts.containsKey(e.pointer)) {
      _finishRemoteContact(
        e,
        viewport,
        TouchPhase.cancel,
        norm: e.pointer == _soloPointer ? _soloNorm : null,
      );
      if (e.pointer == _soloPointer) {
        _soloPointer = null;
        _forgetTap();
      }
      return;
    }
    if (e.pointer == _touchPointer) {
      _activePointers.remove(e.pointer);
      _touchLift(TouchPhase.cancel);
      return;
    }
    if (_activePointers.remove(e.pointer) == null) return;
    _cancelSingleFingerPending();
    if (_activePointers.length < 2 &&
        (_twoMode == _TwoFingerMode.pinch ||
            _twoMode == _TwoFingerMode.viewportPan)) {
      final endedMode = _twoMode;
      _twoMode = _TwoFingerMode.undecided;
      _twoFingerMovedSet.clear();
      if (endedMode == _TwoFingerMode.pinch) {
        _settleZoom(viewport);
      } else {
        _syncZoomBadge(autoHide: true);
      }
    } else if (_activePointers.length < 2) {
      _twoFingerMovedSet.clear();
    }
    if (_activePointers.isEmpty) _resetSingle();
  }

  void _setRemoteContact(
    PointerEvent event,
    Size viewport,
    int id,
    TouchPhase phase, {
    Offset? norm,
  }) {
    norm ??= _viewportToNorm(event.localPosition, _computeVideoRect(viewport));
    if (phase == TouchPhase.down) {
      _recordInteractionNorm(norm);
    }
    _remoteContacts[event.pointer] = TouchContact(
      id: id,
      phase: phase,
      x: norm.dx,
      y: norm.dy,
    );
    widget.controller.sendTouch(_remoteContacts.values.toList());
    if (phase == TouchPhase.down) {
      _remoteContacts[event.pointer] = TouchContact(
        id: id,
        phase: TouchPhase.move,
        x: norm.dx,
        y: norm.dy,
      );
    }
  }

  void _finishRemoteContact(
    PointerEvent event,
    Size viewport,
    TouchPhase phase, {
    Offset? norm,
  }) {
    _setRemoteContact(
      event,
      viewport,
      _remoteContacts[event.pointer]!.id,
      phase,
      norm: norm,
    );
    _remoteContacts.remove(event.pointer);
    if (_remoteContacts.isEmpty) {
      _touchHeartbeat?.cancel();
      _touchHeartbeat = null;
    }
  }

  void _cancelRemoteContacts() {
    if (_remoteContacts.isEmpty) return;
    widget.controller.sendTouch([
      for (final contact in _remoteContacts.values)
        TouchContact(
          id: contact.id,
          phase: TouchPhase.cancel,
          x: contact.x,
          y: contact.y,
        ),
    ]);
    _remoteContacts.clear();
    _soloPointer = null;
    _touchHeartbeat?.cancel();
    _touchHeartbeat = null;
  }

  void _flushPendingTapUp() {
    _touchTapUpTimer?.cancel();
    _touchTapUpTimer = null;
    final norm = _pendingTapUpNorm;
    _pendingTapUpNorm = null;
    if (norm != null) {
      widget.controller.sendTouch([
        TouchContact(id: 0, phase: TouchPhase.up, x: norm.dx, y: norm.dy),
      ]);
    }
  }

  void _touchDown(PointerDownEvent e, Size viewport) {
    _flushPendingTapUp();
    _touchPointer = e.pointer;
    _touchDownAt = e.localPosition;
    final followUp = _followUpNorm(e.localPosition);
    _touchTapPos = followUp != null ? _lastTapPos! : e.localPosition;
    _touchNorm =
        followUp ??
        _viewportToNorm(e.localPosition, _computeVideoRect(viewport));
    _recordInteractionNorm(_touchNorm);
    _touchDownSent = false;
    _touchTravelled = false;
    _touchDownTimer = Timer(_touchDownDelay, _onTouchHoldTimer);
  }

  void _onTouchHoldTimer() {
    if (!mounted || _touchPointer == null || _touchDownSent) {
      return;
    }
    _sendTouchDown();
  }

  /// The finger stayed alone long enough, travelled, or lifted: it is the
  /// host's now.
  void _sendTouchDown() {
    _touchDownTimer?.cancel();
    _touchDownTimer = null;
    if (_touchPointer == null || _touchDownSent) return;
    _touchDownSent = true;
    _sendTouch(TouchPhase.down);
    _addRipple(_touchDownAt);
    _touchHeartbeat = Timer.periodic(
      _touchHeartbeatInterval,
      (_) => _sendTouch(TouchPhase.move),
    );
  }

  void _touchMove(PointerMoveEvent e, Size viewport) {
    if (!_touchTravelled) {
      // One phone pixel spans several host pixels; jitter would read as a
      // drag and break press-and-hold.
      if ((e.localPosition - _touchDownAt).distance <= _touchSlop) return;
      _touchTravelled = true;
      _forgetTap();
      // A drag starts where the finger landed, not on a borrowed tap spot.
      if (!_touchDownSent) {
        _touchNorm = _viewportToNorm(_touchDownAt, _computeVideoRect(viewport));
      }
      _sendTouchDown();
    }
    _touchNorm = _viewportToNorm(e.localPosition, _computeVideoRect(viewport));
    // Moves delivered together go out as one frame.
    if (_touchMovePending) return;
    _touchMovePending = true;
    scheduleMicrotask(() {
      if (_touchMovePending && _touchPointer != null) {
        _sendTouch(TouchPhase.move);
      }
    });
  }

  void _touchLift(TouchPhase phase, {Offset? at, Size? viewport}) {
    final quickTap = phase == TouchPhase.up && !_touchDownSent;
    if (phase == TouchPhase.up) {
      _sendTouchDown();
      if (_touchTravelled && at != null && viewport != null) {
        _touchNorm = _viewportToNorm(at, _computeVideoRect(viewport));
      }
    }
    if (quickTap && _touchDownSent) {
      // Hold synthetic touch contact briefly (35ms) before lifting so Windows never
      // discards back-to-back down+up contacts as ERROR_NOT_READY or zero-duration glitches.
      final upNorm = _touchNorm;
      _pendingTapUpNorm = upNorm;
      _touchTapUpTimer?.cancel();
      _touchTapUpTimer = Timer(_quickTapHoldDuration, () {
        _touchTapUpTimer = null;
        if (!mounted || _pendingTapUpNorm == null) return;
        final norm = _pendingTapUpNorm!;
        _pendingTapUpNorm = null;
        widget.controller.sendTouch([
          TouchContact(id: 0, phase: TouchPhase.up, x: norm.dx, y: norm.dy),
        ]);
      });
    } else if (_touchDownSent) {
      _sendTouch(phase);
    }
    if (phase == TouchPhase.up && !_touchTravelled) {
      _rememberTap(_touchTapPos, _touchNorm);
    } else {
      _forgetTap();
    }
    _touchDownTimer?.cancel();
    _touchDownTimer = null;
    _touchHeartbeat?.cancel();
    _touchHeartbeat = null;
    _touchPointer = null;
    _touchDownSent = false;
    _touchMovePending = false;
  }

  void _sendTouch(TouchPhase phase) {
    _touchMovePending = false;
    widget.controller.sendTouch([
      TouchContact(id: 0, phase: phase, x: _touchNorm.dx, y: _touchNorm.dy),
    ]);
  }

  /// Left or right click: at the finger in direct touch, at the cursor in
  /// precision mode. The ripple is the feedback; no vibration.
  void _click(
    Size viewport, {
    required bool right,
    required Offset at,
    bool ensureHover = false,
    Duration holdDuration = const Duration(milliseconds: 56),
  }) {
    Offset ripplePos;
    var movedJustNow = false;
    if (widget.controlMode != ControlMode.directTouch) {
      widget.controller.sendAbsoluteMouseReliable(
        _cursorNorm.value.dx,
        _cursorNorm.value.dy,
      );
      ripplePos = _cursorPosition(viewport);
    } else if (right) {
      _forgetTap();
      _pointAt(at, viewport, reliable: true);
      movedJustNow = true;
      ripplePos = at;
    } else if (_directDownNorm != null) {
      // Cursor was already positioned reliably on PointerDown; keep the exact spot.
      _sendPointer(_directDownNorm!);
      ripplePos = at;
      _rememberTap(at, _directDownNorm!);
    } else if (_lastTapPos != null &&
        (at - _lastTapPos!).distance <= _doubleTapSlop) {
      _sendPointer(_lastTapNorm!, reliable: true);
      movedJustNow = true;
      ripplePos = _lastTapPos!;
      _rememberTap(ripplePos, _lastTapNorm!);
    } else {
      _rememberTap(at, _pointAt(at, viewport, reliable: true));
      movedJustNow = true;
      ripplePos = at;
    }
    final btn = right ? _rightButton : _leftButton;
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final elapsedSinceMove = movedJustNow ? 0 : (nowMs - _lastDirectAbsMoveMs);
    if (ensureHover && elapsedSinceMove < 24) {
      // Guarantee at least ~1 full render frame of hover before LeftDown so
      // hover-gated PC game UI buttons & 3D Unity objects register on tap #1.
      final waitMs = (24 - elapsedSinceMove).clamp(1, 24);
      _hoverClickTimer?.cancel();
      _pendingHoverClickBtn = btn;
      _pendingHoverClickHold = holdDuration;
      _hoverClickTimer = Timer(Duration(milliseconds: waitMs), () {
        _hoverClickTimer = null;
        final pendingBtn = _pendingHoverClickBtn;
        _pendingHoverClickBtn = null;
        if (mounted && pendingBtn != null) {
          widget.controller.sendMouseClick(
            pendingBtn,
            holdDuration: _pendingHoverClickHold,
          );
        }
      });
    } else {
      _hoverClickTimer?.cancel();
      _hoverClickTimer = null;
      _pendingHoverClickBtn = null;
      widget.controller.sendMouseClick(btn, holdDuration: holdDuration);
    }
    _addRipple(ripplePos, rightClick: right);
  }

  /// The last tap's host spot when a tap at [pos] can pair with it.
  Offset? _followUpNorm(Offset pos) =>
      _lastTapPos != null && (pos - _lastTapPos!).distance <= _doubleTapSlop
      ? _lastTapNorm
      : null;

  void _rememberTap(Offset pos, Offset norm) {
    _lastTapPos = pos;
    _lastTapNorm = norm;
    _doubleTapTimer?.cancel();
    _doubleTapTimer = Timer(_doubleTapWindow, _forgetTap);
    if (widget.controlMode == ControlMode.directTouch) {
      widget.onDirectTouchTap?.call(norm);
    }
  }

  void _forgetTap() {
    _doubleTapTimer?.cancel();
    _lastTapPos = null;
    _lastTapNorm = null;
  }

  void _endTwoFinger(Size viewport) {
    _multiTapTimer?.cancel();
    if (_multiTapEligible) {
      _click(
        viewport,
        right: true,
        at: _multiTapPos,
        ensureHover: widget.controlMode == ControlMode.directTouch,
      );
    }
    _multiTapEligible = false;
    final endedMode = _twoMode;
    _twoMode = _TwoFingerMode.undecided;
    _twoFingerMovedSet.clear();
    if (endedMode == _TwoFingerMode.pinch) {
      _settleZoom(viewport);
    } else if (endedMode == _TwoFingerMode.viewportPan) {
      _syncZoomBadge(autoHide: true);
    }
  }

  /// A third finger lifted: continue with the remaining two from where they
  /// are, without a jump.
  void _rebaseTwoFinger() {
    final pts = _activePointers.values.toList();
    _twoFingerMovedSet.clear();
    _initialPinchDist = (pts[0] - pts[1]).distance;
    _initialZoom = _zoom;
    _lastMultiFocal = (pts[0] + pts[1]) / 2;
    _multiStartFocal = _lastMultiFocal;
  }

  void _cancelSingleFingerPending() {
    _longPressTimer?.cancel();
    _precisionTapDragHoldTimer?.cancel();
    if (_precisionTapPending) {
      _precisionTapCommitTimer?.cancel();
      _precisionTapCommitTimer = null;
      _precisionTapPending = false;
    }
    if (_dragging) {
      _dragging = false;
      widget.controller.sendMouseButton(_leftButton, false);
      if (widget.controlMode == ControlMode.precisionMouse && mounted) {
        _setLoupe(_precisionDragging || _isFineMoving);
        setState(() {});
      }
    }
    if (_armed && widget.controlMode == ControlMode.precisionMouse && mounted) {
      _armed = false;
      _setLoupe(_precisionDragging || _isFineMoving);
      setState(() {});
    }
    _directScrollActive = false;
    _singleConsumed = true;
  }

  void _resetSingle() {
    _downPos = null;
    _lastSinglePos = null;
    _directDownNorm = null;
    _directDragArmedForGesture = false;
    _directScrollActive = false;
    _directScrollAxis = _ScrollAxis.none;
    _directScrollAccumX = 0.0;
    _directScrollAccumY = 0.0;
    _directScrollEmitted = false;
    _movedBeyondSlop = false;
    _armed = false;
    _dragging = false;
    _singleConsumed = false;
    _precisionTapDragCandidate = false;
    _precisionTapDragConsumedPendingTap = false;
  }

  void _resetZoom() {
    setState(_clearZoom);
  }

  void _clearZoom() {
    _forgetTap();
    _zoomSpring.stop();
    _zoomBadgeTimer?.cancel();
    _zoom = 1.0;
    _pan = Offset.zero;
    _zoomBadgeVisible = false;
  }

  void _onDockButtonDown(int button) {
    final pendingRelease = _dockBtnReleaseTimers.remove(button);
    if (pendingRelease != null) {
      pendingRelease.cancel();
      // Always finish the prior quick-tap release before starting a new press so
      // rapid double-taps on the mouse dock never merge into a single long-press!
      widget.controller.sendMouseButton(button, false);
    }
    _longPressTimer?.cancel();
    _precisionTapCommitTimer?.cancel();
    _precisionTapCommitTimer = null;
    _precisionTapPending = false;
    _precisionTapDragHoldTimer?.cancel();
    _precisionTapDragCandidate = false;
    _precisionTapDragConsumedPendingTap = false;
    _armed = false;
    widget.controller.sendAbsoluteMouseReliable(
      _cursorNorm.value.dx,
      _cursorNorm.value.dy,
    );
    widget.controller.sendMouseButton(button, true);
    _heldDockButtons.add(button);
    _dockBtnDownMs[button] = DateTime.now().millisecondsSinceEpoch;
    if (widget.enableHaptics) OsmiumHaptics.selection();
    _setLoupe(_heldDockButtons.isNotEmpty || _precisionDragging || _isFineMoving);
    if (mounted) setState(() {});
  }

  void _onDockButtonUp(int button, {bool cancelled = false}) {
    if (!_heldDockButtons.remove(button)) return;
    final downMs = _dockBtnDownMs.remove(button) ?? 0;
    final elapsed = DateTime.now().millisecondsSinceEpoch - downMs;
    _setLoupe(_heldDockButtons.isNotEmpty || _precisionDragging || _isFineMoving);
    if (mounted) setState(() {});
    if (!cancelled && elapsed >= 0 && elapsed < 24) {
      _dockBtnReleaseTimers[button]?.cancel();
      _dockBtnReleaseTimers[button] = Timer(
        Duration(milliseconds: 24 - elapsed),
        () {
          _dockBtnReleaseTimers.remove(button);
          widget.controller.sendAbsoluteMouseReliable(
            _cursorNorm.value.dx,
            _cursorNorm.value.dy,
          );
          widget.controller.sendMouseButton(button, false);
        },
      );
    } else {
      widget.controller.sendAbsoluteMouseReliable(
        _cursorNorm.value.dx,
        _cursorNorm.value.dy,
      );
      widget.controller.sendMouseButton(button, false);
    }
  }

  void _releaseAllDockButtons({bool notifyUi = true}) {
    final toRelease = <int>{..._heldDockButtons, ..._dockBtnReleaseTimers.keys};
    for (final timer in _dockBtnReleaseTimers.values) {
      timer.cancel();
    }
    _dockBtnReleaseTimers.clear();
    _heldDockButtons.clear();
    _dockBtnDownMs.clear();
    if (toRelease.isEmpty) return;
    for (final btn in toRelease) {
      widget.controller.sendMouseButton(btn, false);
    }
    if (notifyUi && mounted) {
      _setLoupe(_precisionDragging || _isFineMoving);
      setState(() {});
    }
  }

  @override
  Widget build(BuildContext context) {
    _buildCount++;

    return LayoutBuilder(
      builder: (context, constraints) {
        final viewport = Size(constraints.maxWidth, constraints.maxHeight);
        if (viewport != _lastViewport) {
          _pan = _clampPan(_pan, _zoom, viewport);
          _lastViewport = viewport;
          if (_imeInset > 0 || (widget.keyboardBar?.value ?? 0.0) > 0) {
            WidgetsBinding.instance.addPostFrameCallback((_) => _updateLift());
          }
        }
        final zoomVisible = _zoom > 1.05 && _zoomBadgeVisible;

        return Stack(
          fit: StackFit.expand,
          children: [
            // Full-bleed black canvas + hardware-decoded SurfaceProducer Texture
            Container(color: Colors.black),

            // Only this subtree follows the video; it repaints on its own.
            ValueListenableBuilder<SessionVideoInfo>(
              valueListenable: widget.signals.video,
              builder: (context, info, _) {
                final id = info.textureId;
                if (id == null || id < 0) return const SizedBox.shrink();
                final rect = _rectFor(viewport, _aspectFrom(info.size));
                final textureWidget = Texture(
                  key: TouchControlLayer.videoTextureKey,
                  textureId: id,
                  filterQuality: FilterQuality.medium,
                );
                final expandedCropRect =
                    TouchControlLayer.computeTextureCropRect(rect.size, info);
                final videoChild = expandedCropRect == null
                    ? textureWidget
                    : ClipRect(
                        child: Stack(
                          clipBehavior: Clip.none,
                          children: [
                            Positioned.fromRect(
                              key: TouchControlLayer.videoCroppedTextureBoxKey,
                              rect: expandedCropRect,
                              child: textureWidget,
                            ),
                          ],
                        ),
                      );
                return Positioned.fromRect(
                  rect: rect,
                  child: RepaintBoundary(
                    child: FadeTransition(
                      opacity: widget.videoReveal,
                      child: ScaleTransition(
                        scale: Tween<double>(begin: 1.03, end: 1).animate(
                          CurvedAnimation(
                            parent: widget.videoReveal,
                            curve: MiuixMotion.standardDecelerate,
                          ),
                        ),
                        child: videoChild,
                      ),
                    ),
                  ),
                );
              },
            ),

            // Gesture & desktop pointer surface (mouse / iPadOS trackpad / Apple Pencil)
            MouseRegion(
              cursor: _desktopPointerHovering
                  ? SystemMouseCursors.none
                  : MouseCursor.defer,
              onExit: (_) {
                if (_desktopPointerHovering && mounted) {
                  setState(() => _desktopPointerHovering = false);
                }
              },
              child: Listener(
                behavior: HitTestBehavior.opaque,
                onPointerHover: (e) => _onDesktopPointerHover(e, viewport),
                onPointerSignal: (e) => _onDesktopPointerSignal(e, viewport),
                onPointerPanZoomStart: _onDesktopPointerPanZoomStart,
                onPointerPanZoomUpdate: (e) =>
                    _onDesktopPointerPanZoomUpdate(e, viewport),
                onPointerPanZoomEnd: _onDesktopPointerPanZoomEnd,
                onPointerDown: (e) => _onPointerDown(e, viewport),
                onPointerMove: (e) => _onPointerMove(e, viewport),
                onPointerUp: (e) => _onPointerUp(e, viewport),
                onPointerCancel: (e) => _onPointerCancel(e, viewport),
                child: const SizedBox.expand(),
              ),
            ),

            // Precision virtual cursor & optional fine-control crosshair loupe
            if (widget.controlMode == ControlMode.precisionMouse &&
                !_isGameRelativeActive)
              IgnorePointer(
                child: RepaintBoundary(
                  child: CustomPaint(
                    size: viewport,
                    painter: _PrecisionCursorPainter(
                      norm: _cursorNorm,
                      rectOf: () => _computeVideoRect(viewport),
                      dragging:
                          _precisionDragging ||
                          _dragging ||
                          _armed ||
                          _heldDockButtons.isNotEmpty,
                      loupe: _loupe,
                      repaint: _cursorRepaint,
                    ),
                  ),
                ),
              ),

            // 360-degree relative gaming camera badge (compact top-center status pill)
            if (_isGameRelativeActive ||
                (widget.autoGameRelative &&
                    widget.signals.hostStatus.value.smartFullscreenEngaged &&
                    _manualDesktopOverride))
              Positioned(
                top: MediaQuery.paddingOf(context).top + 8 + widget.topOverlayInset,
                left: 0,
                right: 0,
                child: Center(
                  child: _GameCameraModeBadge(
                    active: _isGameRelativeActive,
                    hardwareHid:
                        widget.signals.hostStatus.value.virtualMouseHardware,
                    isAuto: widget.controlMode != ControlMode.gameRelative,
                    onToggle: () {
                      if (widget.controlMode == ControlMode.gameRelative) {
                        widget.onExitGameRelative?.call();
                      } else {
                        setState(() {
                          _manualDesktopOverride = !_manualDesktopOverride;
                          _manualOverrideFgExe = _manualDesktopOverride
                              ? widget.signals.appContext.value.exe
                                    .trim()
                                    .toLowerCase()
                              : '';
                          _wasGameRelativeActive = _isGameRelativeActive;
                          _clearStuckPointerState();
                        });
                      }
                    },
                  ),
                ),
              ),

            // Tap visual ripples: driven by a ticker + repaint notifier
            IgnorePointer(
              child: RepaintBoundary(
                child: CustomPaint(
                  size: viewport,
                  painter: _TapRipplePainter(
                    ripples: _ripples,
                    nowUs: () => _rippleClockUs,
                    repaint: _rippleRepaint,
                  ),
                ),
              ),
            ),

            // Zoom reset badge; fades in during zoom and hides 3s after
            Positioned(
              key: TouchControlLayer.zoomBadgeKey,
              top: MediaQuery.paddingOf(context).top + 12 + widget.topOverlayInset,
              right: MediaQuery.paddingOf(context).right + 16,
              child: IgnorePointer(
                ignoring: !zoomVisible,
                child: AnimatedOpacity(
                  opacity: zoomVisible ? 1 : 0,
                  duration: OsmiumMotion.durationOr(
                    context,
                    OsmiumMotion.quick,
                  ),
                  curve: MiuixMotion.standardDecelerate,
                  child: AnimatedScale(
                    scale: zoomVisible ? 1 : 0.9,
                    duration: OsmiumMotion.durationOr(
                      context,
                      OsmiumMotion.quick,
                    ),
                    curve: MiuixMotion.standardDecelerate,
                    child: GestureDetector(
                      onTap: _resetZoom,
                      child: ClipRRect(
                        borderRadius: BorderRadius.circular(7),
                        child: BackdropFilter(
                          filter: OsmiumGlass.filter(14),
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 10,
                              vertical: 5,
                            ),
                            decoration: BoxDecoration(
                              color: OsmiumColors.sessionGlassFill,
                              borderRadius: BorderRadius.circular(7),
                              border: Border.all(
                                color: OsmiumColors.sessionGlassBorder,
                                width: 0.75,
                              ),
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                const Icon(
                                  Icons.zoom_out_map_rounded,
                                  size: 13.5,
                                  color: Colors.white,
                                ),
                                const SizedBox(width: 5),
                                Text(
                                  '${_zoom.toStringAsFixed(1)}x',
                                  style: OsmiumTheme.monoStyle(
                                    fontSize: 11.5,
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
                  ),
                ),
              ),
            ),

            // Ultra-compact icon-only floating Precision Mouse controls:
            // Bottom-center Left/Right circular mouse buttons + right-edge
            // Middle-click circle & sleek vertical scroll slider pill (zero text).
            if (widget.controlMode == ControlMode.precisionMouse &&
                !_isGameRelativeActive &&
                widget.showPrecisionMousePad &&
                !widget.keyboardOpen)
              ..._buildCompactIconMouseOverlays(context),
          ],
        );
      },
    );
  }

  List<Widget> _buildCompactIconMouseOverlays(BuildContext context) {
    final pad = MediaQuery.paddingOf(context);
    final ui = (widget.layout ?? DeviceLayoutResolver.of(context)).ui;
    final leftHeld =
        _heldDockButtons.contains(_leftButton) || _precisionDragging;
    final rightHeld = _heldDockButtons.contains(_rightButton);
    final middleHeld = _heldDockButtons.contains(_middleButton);
    final scrollSign = widget.reverseScrollDirection ? -1 : 1;

    return [
      // Bottom-center icon-only Left / Right circular mouse buttons (scaled for tablets)
      Positioned(
        left: pad.left + 12,
        right: pad.right + 12,
        bottom: pad.bottom + (ui.isLargeUi ? 20 : 14),
        child: Center(
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              _IconMouseCircleButton(
                key: TouchControlLayer.mousePadLeftKey,
                zone: _MouseZone.left,
                active: leftHeld,
                size: ui.mouseButtonSize,
                onDown: () => _onDockButtonDown(_leftButton),
                onUp: (cancelled) =>
                    _onDockButtonUp(_leftButton, cancelled: cancelled),
              ),
              SizedBox(width: ui.isLargeUi ? 20 : 14),
              _IconMouseCircleButton(
                key: TouchControlLayer.mousePadRightKey,
                zone: _MouseZone.right,
                active: rightHeld,
                size: ui.mouseButtonSize,
                onDown: () => _onDockButtonDown(_rightButton),
                onUp: (cancelled) =>
                    _onDockButtonUp(_rightButton, cancelled: cancelled),
              ),
            ],
          ),
        ),
      ),
      // Right-edge Middle-click circle + vertical scroll slider pill (scaled for tablets).
      if (!widget.gameOverlayEnabled)
        Positioned(
          right: pad.right + (ui.isLargeUi ? 16 : 10),
          top: pad.top + 12 + widget.topOverlayInset,
          bottom: pad.bottom + 12,
          child: Center(
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                _IconMouseCircleButton(
                  key: TouchControlLayer.mousePadMiddleKey,
                  zone: _MouseZone.middle,
                  active: middleHeld,
                  size: ui.mouseMiddleButtonSize,
                  onDown: () => _onDockButtonDown(_middleButton),
                  onUp: (cancelled) =>
                      _onDockButtonUp(_middleButton, cancelled: cancelled),
                ),
                SizedBox(width: ui.isLargeUi ? 14 : 10),
                _CompactVerticalScrollPill(
                  width: ui.mouseScrollWidth,
                  height: ui.mouseScrollHeight,
                  enableHaptics: widget.enableHaptics,
                  scrollSensitivity: widget.scrollSensitivity,
                  onWheelDelta: (dy) =>
                      widget.controller.sendMouseWheel(dy: dy * scrollSign),
                ),
              ],
            ),
          ),
        ),
    ];
  }

  Offset _cursorPosition(Size viewport) =>
      _normToViewport(_cursorNorm.value, _computeVideoRect(viewport));
}

enum _MouseZone { left, right, middle }

class _IconMouseCircleButton extends StatelessWidget {
  const _IconMouseCircleButton({
    super.key,
    required this.zone,
    required this.active,
    required this.size,
    required this.onDown,
    required this.onUp,
  });

  final _MouseZone zone;
  final bool active;
  final double size;
  final VoidCallback onDown;
  final ValueChanged<bool> onUp;

  @override
  Widget build(BuildContext context) {
    return Listener(
      behavior: HitTestBehavior.opaque,
      onPointerDown: (_) => onDown(),
      onPointerUp: (_) => onUp(false),
      onPointerCancel: (_) => onUp(true),
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 90),
        width: size,
        height: size,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: active
              ? const Color(0xCC243B5E)
              : const Color(0x9E262930),
          border: Border.all(
            color: active
                ? const Color(0xE06EA8FE)
                : const Color(0x2EFFFFFF),
            width: active ? 1.4 : 0.9,
          ),
          boxShadow: const [
            BoxShadow(
              color: Color(0x45000000),
              blurRadius: 10,
              offset: Offset(0, 4),
            ),
          ],
        ),
        child: Center(
          child: CustomPaint(
            size: Size(size * 0.42, size * 0.56),
            painter: _MouseZoneIconPainter(zone: zone, active: active),
          ),
        ),
      ),
    );
  }
}

class _MouseZoneIconPainter extends CustomPainter {
  const _MouseZoneIconPainter({required this.zone, required this.active});

  final _MouseZone zone;
  final bool active;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    final bodyRRect = RRect.fromRectAndRadius(
      rect,
      Radius.circular(size.width * 0.46),
    );
    final baseColor = active
        ? const Color(0xFFEAF1FF)
        : const Color(0xFFD2D6DE);
    final highlightColor = active
        ? const Color(0xFF7CB4FF)
        : const Color(0xFF4A90F7);
    final dividerColor = const Color(0x9920242B);

    // Base mouse silhouette
    canvas.save();
    canvas.clipRRect(bodyRRect);
    canvas.drawRect(rect, Paint()..color = baseColor);

    final topSplitY = size.height * 0.43;
    final midX = size.width * 0.5;

    // Highlight active mouse zone (left half / right half / center scroll wheel)
    if (zone == _MouseZone.left) {
      canvas.drawRect(
        Rect.fromLTRB(0, 0, midX, topSplitY),
        Paint()..color = highlightColor,
      );
    } else if (zone == _MouseZone.right) {
      canvas.drawRect(
        Rect.fromLTRB(midX, 0, size.width, topSplitY),
        Paint()..color = highlightColor,
      );
    }

    // Subtle crisp split lines separating L / R / palm
    final linePaint = Paint()
      ..color = dividerColor
      ..strokeWidth = 1.15;
    canvas.drawLine(Offset(0, topSplitY), Offset(size.width, topSplitY), linePaint);
    canvas.drawLine(Offset(midX, 0), Offset(midX, topSplitY), linePaint);

    // Scroll wheel capsule in the top center
    final wheelRect = RRect.fromRectAndRadius(
      Rect.fromCenter(
        center: Offset(midX, topSplitY * 0.54),
        width: size.width * 0.24,
        height: topSplitY * 0.58,
      ),
      const Radius.circular(3),
    );
    canvas.drawRRect(
      wheelRect,
      Paint()
        ..color = zone == _MouseZone.middle
            ? highlightColor
            : const Color(0xFF393E48),
    );
    if (zone == _MouseZone.middle) {
      canvas.drawRRect(
        wheelRect,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.0
          ..color = const Color(0xCCFFFFFF),
      );
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(_MouseZoneIconPainter old) =>
      old.zone != zone || old.active != active;
}

class _CompactVerticalScrollPill extends StatefulWidget {
  const _CompactVerticalScrollPill({
    this.width = 30,
    this.height = 146,
    required this.enableHaptics,
    required this.scrollSensitivity,
    required this.onWheelDelta,
  });

  final double width;
  final double height;
  final bool enableHaptics;
  final double scrollSensitivity;
  final ValueChanged<int> onWheelDelta;

  @override
  State<_CompactVerticalScrollPill> createState() =>
      _CompactVerticalScrollPillState();
}

class _CompactVerticalScrollPillState
    extends State<_CompactVerticalScrollPill> {
  double _scrollAccumY = 0.0;
  double _thumbOffset = 0.0;
  bool _stripDragging = false;
  Timer? _nudgeRepeatTimer;
  static const double _baseScrollStepPx = 12.0;

  @override
  void dispose() {
    _nudgeRepeatTimer?.cancel();
    super.dispose();
  }

  void _startNudge(int dy) {
    widget.onWheelDelta(dy);
    if (widget.enableHaptics) OsmiumHaptics.selection();
    _nudgeRepeatTimer?.cancel();
    _nudgeRepeatTimer = Timer(const Duration(milliseconds: 240), () {
      _nudgeRepeatTimer = Timer.periodic(
        const Duration(milliseconds: 85),
        (_) => widget.onWheelDelta(dy),
      );
    });
  }

  void _stopNudge() {
    _nudgeRepeatTimer?.cancel();
    _nudgeRepeatTimer = null;
  }

  @override
  Widget build(BuildContext context) {
    final stepPx =
        _baseScrollStepPx / widget.scrollSensitivity.clamp(0.4, 2.5);
    final w = widget.width;
    final h = widget.height;
    final large = w >= 40;
    final arrowH = large ? 34.0 : 24.0;
    final arrowIconSize = large ? 24.0 : 18.0;
    final thumbW = (w * 0.72).clamp(22.0, 36.0);
    final thumbH = (h * 0.34).clamp(50.0, 74.0);
    final thumbTravel = (h - arrowH * 2 - thumbH) * 0.42;

    return Container(
      width: w,
      height: h,
      decoration: BoxDecoration(
        color: _stripDragging
            ? const Color(0xB81E2B40)
            : const Color(0x8E262930),
        borderRadius: BorderRadius.circular(w * 0.5),
        border: Border.all(
          color: _stripDragging
              ? const Color(0xCC6EA8FE)
              : const Color(0x28FFFFFF),
          width: _stripDragging ? 1.1 : 0.85,
        ),
        boxShadow: const [
          BoxShadow(
            color: Color(0x45000000),
            blurRadius: 10,
            offset: Offset(0, 4),
          ),
        ],
      ),
      child: Column(
        children: [
          Listener(
            key: TouchControlLayer.mousePadWheelUpKey,
            behavior: HitTestBehavior.opaque,
            onPointerDown: (_) => _startNudge(120),
            onPointerUp: (_) => _stopNudge(),
            onPointerCancel: (_) => _stopNudge(),
            child: SizedBox(
              width: w,
              height: arrowH,
              child: Center(
                child: Icon(
                  Icons.arrow_drop_up_rounded,
                  size: arrowIconSize,
                  color: const Color(0x99FFFFFF),
                ),
              ),
            ),
          ),
          Expanded(
            child: Listener(
              key: TouchControlLayer.mousePadScrollStripKey,
              behavior: HitTestBehavior.opaque,
              onPointerDown: (_) {
                _scrollAccumY = 0.0;
                setState(() {
                  _stripDragging = true;
                  _thumbOffset = 0.0;
                });
              },
              onPointerMove: (e) {
                _scrollAccumY += e.delta.dy;
                final nextThumb = (_thumbOffset + e.delta.dy * 0.52)
                    .clamp(
                      -math.max(20.0, thumbTravel),
                      math.max(20.0, thumbTravel),
                    )
                    .toDouble();
                if (_scrollAccumY.abs() >= stepPx) {
                  final steps = (_scrollAccumY / stepPx).truncate();
                  _scrollAccumY -= steps * stepPx;
                  if (steps != 0) {
                    widget.onWheelDelta(-steps * 120);
                    if (widget.enableHaptics) {
                      OsmiumHaptics.selection();
                    }
                  }
                }
                if (mounted) {
                  setState(() => _thumbOffset = nextThumb);
                }
              },
              onPointerUp: (_) {
                _scrollAccumY = 0.0;
                if (mounted) {
                  setState(() {
                    _stripDragging = false;
                    _thumbOffset = 0.0;
                  });
                }
              },
              onPointerCancel: (_) {
                _scrollAccumY = 0.0;
                if (mounted) {
                  setState(() {
                    _stripDragging = false;
                    _thumbOffset = 0.0;
                  });
                }
              },
              child: Center(
                child: Transform.translate(
                  offset: Offset(0, _thumbOffset),
                  child: AnimatedContainer(
                    duration: const Duration(milliseconds: 90),
                    width: thumbW,
                    height: thumbH,
                    decoration: BoxDecoration(
                      color: _stripDragging
                          ? const Color(0xFFF2F6FF)
                          : const Color(0xE2D5DAE3),
                      borderRadius: BorderRadius.circular(thumbW * 0.5),
                      boxShadow: const [
                        BoxShadow(
                          color: Color(0x38000000),
                          blurRadius: 6,
                          offset: Offset(0, 2),
                        ),
                      ],
                    ),
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Icon(
                          Icons.arrow_drop_up_rounded,
                          size: large ? 20 : 16,
                          color: const Color(0xFF4A90F7),
                        ),
                        Container(
                          width: large ? 5.5 : 4.5,
                          height: large ? 5.5 : 4.5,
                          decoration: const BoxDecoration(
                            shape: BoxShape.circle,
                            color: Color(0xFF4A90F7),
                          ),
                        ),
                        Icon(
                          Icons.arrow_drop_down_rounded,
                          size: large ? 20 : 16,
                          color: const Color(0xFF4A90F7),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
          Listener(
            key: TouchControlLayer.mousePadWheelDownKey,
            behavior: HitTestBehavior.opaque,
            onPointerDown: (_) => _startNudge(-120),
            onPointerUp: (_) => _stopNudge(),
            onPointerCancel: (_) => _stopNudge(),
            child: SizedBox(
              width: w,
              height: arrowH,
              child: Center(
                child: Icon(
                  Icons.arrow_drop_down_rounded,
                  size: arrowIconSize,
                  color: const Color(0x99FFFFFF),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _PrecisionCursorPainter extends CustomPainter {
  _PrecisionCursorPainter({
    required this.norm,
    required this.rectOf,
    required this.dragging,
    required this.loupe,
    super.repaint,
  });

  final ValueListenable<Offset> norm;
  final Rect Function() rectOf;
  final bool dragging;
  final Animation<double> loupe;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = rectOf();
    final position = Offset(
      rect.left + norm.value.dx * rect.width,
      rect.top + norm.value.dy * rect.height,
    );
    final draggingNow = dragging;

    // Precision crosshair loupe: fades and scales in with the controller.
    final loupeT = loupe.value;
    if (loupeT > 0.001) {
      final scale = 0.86 + 0.14 * loupeT;
      final alpha = loupeT;
      final ringPaint = Paint()
        ..color = (draggingNow ? OsmiumColors.accentOnGlass : Colors.white)
            .withValues(alpha: 0.55 * alpha)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.4;
      canvas.drawCircle(position, 22 * scale, ringPaint);

      final hairPaint = Paint()
        ..color = OsmiumColors.accentOnGlass.withValues(alpha: 0.72 * alpha)
        ..strokeWidth = 1.0;
      final inner = 4 * scale;
      final outer = 11 * scale;
      canvas.drawLine(
        Offset(position.dx - outer, position.dy),
        Offset(position.dx - inner, position.dy),
        hairPaint,
      );
      canvas.drawLine(
        Offset(position.dx + inner, position.dy),
        Offset(position.dx + outer, position.dy),
        hairPaint,
      );
      canvas.drawLine(
        Offset(position.dx, position.dy - outer),
        Offset(position.dx, position.dy - inner),
        hairPaint,
      );
      canvas.drawLine(
        Offset(position.dx, position.dy + inner),
        Offset(position.dx, position.dy + outer),
        hairPaint,
      );
    }

    // Crisp classic Windows-style high-contrast cursor arrow
    final path = Path()
      ..moveTo(position.dx, position.dy)
      ..lineTo(position.dx, position.dy + 19)
      ..lineTo(position.dx + 4.8, position.dy + 14.5)
      ..lineTo(position.dx + 8.6, position.dy + 22)
      ..lineTo(position.dx + 11.4, position.dy + 20.6)
      ..lineTo(position.dx + 7.6, position.dy + 13.2)
      ..lineTo(position.dx + 13.8, position.dy + 13.2)
      ..close();

    canvas.drawPath(
      path,
      Paint()
        ..color = Colors.black.withValues(alpha: 0.85)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2.4
        ..strokeJoin = StrokeJoin.round,
    );
    canvas.drawPath(
      path,
      Paint()
        ..color = draggingNow ? OsmiumColors.accentOnGlass : Colors.white
        ..style = PaintingStyle.fill,
    );
  }

  @override
  bool shouldRepaint(covariant _PrecisionCursorPainter oldDelegate) =>
      oldDelegate.norm != norm ||
      oldDelegate.rectOf != rectOf ||
      oldDelegate.dragging != dragging ||
      oldDelegate.loupe != loupe;
}

class _TapRipplePainter extends CustomPainter {
  _TapRipplePainter({
    required this.ripples,
    required this.nowUs,
    super.repaint,
  });

  /// Repaints are driven by the ticker's [CustomPaint.repaint] listenable; the
  /// painter only samples the clock when it is asked to paint.
  final List<_TapRipple> ripples;

  /// Microseconds since the ripple ticker started.
  final int Function() nowUs;

  @override
  void paint(Canvas canvas, Size size) {
    final now = nowUs();
    for (final r in ripples) {
      final elapsedUs = (now - r.startUs).clamp(0, 340000);
      final t = elapsedUs / 340000.0;
      // Ease-out expansion, ease-in-out fade: grows fast, dissolves gently.
      final grow = 1 - math.pow(1 - t, 3.0).toDouble();
      final radius = 8.0 + grow * 26.0;
      final alpha = (1.0 - t) * (1.0 - t) * 0.7;
      final color = r.isRightClick
          ? const Color(0xFFFBBF24)
          : OsmiumColors.accentOnGlass;
      canvas.drawCircle(
        r.position,
        radius,
        Paint()
          ..color = color.withValues(alpha: alpha)
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2.0,
      );
    }
  }

  @override
  bool shouldRepaint(covariant _TapRipplePainter oldDelegate) =>
      oldDelegate.ripples != ripples || oldDelegate.nowUs != nowUs;
}

class _GameCameraModeBadge extends StatelessWidget {
  const _GameCameraModeBadge({
    required this.active,
    required this.hardwareHid,
    required this.isAuto,
    required this.onToggle,
  });

  final bool active;
  final bool hardwareHid;
  final bool isAuto;
  final VoidCallback onToggle;

  @override
  Widget build(BuildContext context) {
    final accent = active
        ? (hardwareHid ? const Color(0xFF34D399) : const Color(0xFF38BDF8))
        : const Color(0xFFF59E0B);
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onToggle,
      child: ClipRRect(
        borderRadius: BorderRadius.circular(14),
        child: BackdropFilter(
          filter: OsmiumGlass.filter(12),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
            decoration: BoxDecoration(
              color: const Color(0x8A0E121B),
              borderRadius: BorderRadius.circular(14),
              border: Border.all(
                color: accent.withValues(alpha: 0.45),
                width: 0.8,
              ),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  width: 6.5,
                  height: 6.5,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: accent,
                  ),
                ),
                const SizedBox(width: 6),
                Text(
                  active
                      ? (hardwareHid ? '360° 游戏视角 · HID' : '360° 游戏视角')
                      : '已切回桌面指针',
                  style: const TextStyle(
                    fontFamily: OsmiumTheme.fontFamily,
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                    color: Colors.white,
                  ),
                ),
                const SizedBox(width: 6),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 6,
                    vertical: 1.5,
                  ),
                  decoration: BoxDecoration(
                    color: Colors.white.withValues(alpha: 0.12),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Text(
                    active ? (isAuto ? '切桌面' : '退出') : '恢复视角',
                    style: TextStyle(
                      fontFamily: OsmiumTheme.fontFamily,
                      fontSize: 10,
                      fontWeight: FontWeight.w600,
                      color: Colors.white.withValues(alpha: 0.9),
                    ),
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
