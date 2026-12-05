import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/physics.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter_miuix/miuix.dart';

import '../../../core/models/host_status.dart';
import '../../../core/models/osmium_settings.dart';
import '../../../core/theme/osmium_motion.dart';
import '../../../core/theme/osmium_theme.dart';
import '../../../services/session/remote_session_controller.dart';
import 'session_signals.dart';

enum _TwoFingerMode { undecided, pinch, scroll }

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
/// - One finger: tap clicks; sliding pans the zoomed picture, or moves the
///   pointer when there is nothing to pan; holding arms a press that drags with
///   the left button once the finger moves, or right-clicks on release.
/// - [ControlMode.directTouch] acts where the finger is. [ControlMode.precisionMouse]
///   acts at a relative trackpad cursor that the zoomed view follows.
/// - Two fingers: pinch zooms (1x..4x), sliding scrolls, a tap right-clicks.
/// - Haptics only confirm what the eye cannot: the hold arming, the drag lock.
/// - On hosts that take Windows touch input, one finger in
///   [ControlMode.directTouch] is forwarded as a touchscreen contact and
///   Windows recognises taps, holds and swipes itself. When the picture is
///   zoomed, a quick single-finger slide pans the zoomed view instead (hold
///   first to drag on the host). Two fingers stay the phone's: pinch zooms the
///   picture, sliding scrolls the host, and a tap right-clicks.
class TouchControlLayer extends StatefulWidget {
  static const Key zoomBadgeKey = ValueKey('zoom-reset-badge');

  const TouchControlLayer({
    super.key,
    required this.controller,
    required this.signals,
    required this.videoReveal,
    required this.controlMode,
    this.nativeWindowsTouch = false,
    this.directTouchDragMode = false,
    this.autoGameRelative = true,
    this.onExitGameRelative,
    required this.sensitivity,
    required this.magnifierEnabled,
    this.pinchZoomEnabled = true,
    required this.enableHaptics,
    required this.onUserInteraction,
    this.keyboardBar,
    this.showBottomDock = true,
  });

  final RemoteSessionController controller;
  final SessionSignals signals;

  /// 0..1: fades and slightly scales the video in when the first frame lands.
  final Animation<double> videoReveal;
  final ControlMode controlMode;
  final bool nativeWindowsTouch;
  final bool directTouchDragMode;
  final bool autoGameRelative;
  final VoidCallback? onExitGameRelative;
  final double sensitivity;
  final bool magnifierEnabled;
  final bool pinchZoomEnabled;
  final bool enableHaptics;
  final VoidCallback onUserInteraction;

  /// Visible height of the keyboard bar above the system IME; with the IME
  /// it is what the picture lifts the host caret clear of.
  final ValueListenable<double>? keyboardBar;
  final bool showBottomDock;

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

  // How far the picture is raised to keep the host caret above a keyboard.
  double _lift = 0.0;
  double _liftGoal = 0.0;
  double _imeInset = 0.0;
  late final AnimationController _liftAnim;

  // Virtual cursor normalized coordinates [0..1] for precisionMouse mode.
  // Driven as a notifier so pointer movement repaints the cursor layer only.
  final ValueNotifier<Offset> _cursorNorm = ValueNotifier(
    const Offset(0.5, 0.5),
  );
  bool _precisionDragging = false;
  bool _isFineMoving = false;
  Timer? _fineMoveFadeTimer;
  late final AnimationController _loupe;
  late final AnimationController _zoomSpring;
  late final Listenable _cursorRepaint;

  // InputMouseButton ids: 1 left, 2 middle, 3 right.
  static const int _leftButton = 1;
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
  // Two-finger jitter allowed before a tap becomes a pinch or a scroll.
  static const double _pinchSlop = 18.0;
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
  bool _directZoomedOnDown = false;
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
  Duration _pendingHoverClickHold = const Duration(milliseconds: 48);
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
  // position on the host display. Whether the host takes touch (and whether
  // the picture is zoomed) is decided when a gesture starts, so a status push
  // or settling zoom cannot split one gesture in two.
  int? _touchPointer;
  Offset _touchDownAt = Offset.zero;
  Offset _touchLastPos = Offset.zero;
  Offset _touchNorm = Offset.zero;
  bool _touchDownSent = false;
  bool _touchTravelled = false;
  bool _touchZoomed = false;
  bool _touchPanning = false;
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
  int? _gameLookPointer;
  Offset? _gameLookDownPos;
  Offset? _gameLookLastPos;
  bool _gameLookMoved = false;
  bool _gameLookLongArmed = false;
  Timer? _gameLookLongTimer;
  final Map<int, ({Offset downPos, bool moved, bool longArmed, Timer? timer})>
  _gameAuxPointers = {};
  static const double _gameLookSlop = 3.0;
  static const Duration _gameLongTapDuration = Duration(milliseconds: 380);

  bool get _isGameRelativeActive =>
      widget.controlMode == ControlMode.gameRelative ||
      (widget.autoGameRelative &&
          widget.signals.hostStatus.value.smartFullscreenEngaged &&
          !_manualDesktopOverride);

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
    _cursorRepaint = Listenable.merge([_cursorNorm, _loupe]);
    widget.signals.textFocus.addListener(_updateLift);
    widget.signals.hostStatus.addListener(_onHostStatusChanged);
    widget.keyboardBar?.addListener(_updateLift);
    _wasSmartLocked = widget.signals.hostStatus.value.smartFullscreenEngaged;
    _wasGameRelativeActive = _isGameRelativeActive;
  }

  void _onHostStatusChanged() {
    if (!mounted) return;
    final smartLocked = widget.signals.hostStatus.value.smartFullscreenEngaged;
    if (smartLocked && !_wasSmartLocked) {
      _manualDesktopOverride = false;
    } else if (!smartLocked && _wasSmartLocked) {
      _manualDesktopOverride = false;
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
      widget.signals.textFocus.addListener(_updateLift);
      widget.signals.hostStatus.addListener(_onHostStatusChanged);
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
        widget.controlMode != oldWidget.controlMode) {
      _clearStuckPointerState();
    }
    if (!widget.pinchZoomEnabled && oldWidget.pinchZoomEnabled) {
      if (_touchPointer != null) _touchLift(TouchPhase.cancel);
      _cancelSingleFingerPending();
      _resetSingle();
      _multiTapTimer?.cancel();
      _multiTapEligible = false;
      _twoMode = _TwoFingerMode.undecided;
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
    _cancelSingleFingerPending();
    _resetSingle();
    _multiTapTimer?.cancel();
    _multiTapEligible = false;
    _twoMode = _TwoFingerMode.undecided;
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
    // Leaving mid-drag must not leave the host's left button held down.
    if (_dragging || _precisionDragging) {
      widget.controller.sendMouseButton(_leftButton, false);
    }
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

  double _liftTarget() {
    final focus = widget.signals.textFocus.value;
    final caret = focus.caret;
    final cover = _imeInset + (widget.keyboardBar?.value ?? 0.0);
    if (!focus.active || caret == null || cover <= 0 || _lastViewport.isEmpty) {
      return 0.0;
    }
    final resting = _computeVideoRect(_lastViewport).translate(0, _lift);
    final caretBottom = resting.top + caret.bottom * resting.height;
    final clearance = _lastViewport.height - cover - 16;
    return (caretBottom - clearance).clamp(0.0, cover);
  }

  void _onLiftTick() {
    if (!mounted) return;
    setState(() => _lift = _liftAnim.value);
  }

  void _hapticMedium() {
    if (widget.enableHaptics) OsmiumHaptics.confirm();
  }

  void _hapticHeavy() {
    if (widget.enableHaptics) OsmiumHaptics.lock();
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
  /// taking video aspect ratio, zoom, and pan into account.
  Rect _computeVideoRect(Size viewport) {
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

  /// Springs zoom back to 1 after a pinch released below it, and re-clamps a
  /// pan that no longer fits the final zoom.
  void _settleZoom(Size viewport) {
    final target = _zoom.clamp(1.0, 4.0);
    if ((_zoom - target).abs() < 0.001) {
      final clamped = _clampPan(_pan, _zoom, viewport);
      if (clamped != _pan) setState(() => _pan = clamped);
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
      _zoomSpring.animateWith(
        SpringSimulation(OsmiumMotion.standard, _zoom, target, 0),
      );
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
  Offset _pointAt(Offset pos, Size viewport) {
    final norm = _viewportToNorm(pos, _computeVideoRect(viewport));
    _sendPointer(norm);
    return norm;
  }

  void _sendPointer(Offset norm) {
    _cursorNorm.value = norm;
    widget.controller.sendAbsoluteMouse(norm.dx, norm.dy);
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

  /// When zoomed, the picture follows the precision cursor near the edges.
  void _keepCursorInView(Size viewport) {
    if (!_zoomed) return;
    const margin = 56.0;
    final p = _cursorPosition(viewport);
    double dx = 0;
    double dy = 0;
    if (p.dx < margin) {
      dx = margin - p.dx;
    } else if (p.dx > viewport.width - margin) {
      dx = viewport.width - margin - p.dx;
    }
    if (p.dy < margin) {
      dy = margin - p.dy;
    } else if (p.dy > viewport.height - margin) {
      dy = viewport.height - margin - p.dy;
    }
    if (dx == 0 && dy == 0) return;
    final next = _clampPan(_pan + Offset(dx, dy), _zoom, viewport);
    if (next != _pan) setState(() => _pan = next);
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

  void _onPointerDown(PointerDownEvent e, Size viewport) {
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    _pruneStalePointers(nowMs);
    _pointerLastSeenMs[e.pointer] = nowMs;
    _flushPendingHoverClick();
    widget.onUserInteraction();
    if (_isGameRelativeActive) {
      _onGamePointerDown(e);
      return;
    }
    final nativeTouch =
        widget.controlMode == ControlMode.directTouch &&
        widget.nativeWindowsTouch &&
        widget.controller.hostStatus.touchInput;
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
    _directZoomedOnDown = _zoomed;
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
      // Hardware Mouse Direct Touch:
      // - Position host cursor on press so hover-sensitive UI/game buttons and
      //   scrollable lists immediately know the target under the finger.
      // - Never press Left Button prematurely on down or short pauses!
      // - Default: 1-finger swipe scrolls with the mouse wheel; holding 320ms
      //   arms Right-Click on release or Left-Button Drag on slide.
      if (!_directZoomedOnDown) {
        final followUp = _followUpNorm(e.localPosition);
        final norm =
            followUp ??
            _viewportToNorm(e.localPosition, _computeVideoRect(viewport));
        _directDownNorm = norm;
        _sendPointer(norm);
        _lastDirectAbsMoveMs = nowMs;
      }
      _longPressTimer = Timer(_holdDelay, () => _arm(viewport));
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
      if (_directZoomedOnDown) {
        _directDownNorm = _pointAt(_downPos!, viewport);
        _lastDirectAbsMoveMs = DateTime.now().millisecondsSinceEpoch;
      } else if (_directDownNorm != null) {
        _sendPointer(_directDownNorm!);
      }
      _addRipple(_downPos!, rightClick: true);
    } else {
      _setLoupe(true);
      setState(() {});
    }
  }

  void _onPointerMove(PointerMoveEvent e, Size viewport) {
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
          ? (widget.directTouchDragMode && !_directZoomedOnDown && !_armed
                ? _directSlideSlop
                : _touchSlop)
          : (_armed ? _touchSlop : _precisionHoldCancelSlop);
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
          _sendPointer(startNorm);
          _dragging = true;
          widget.controller.sendMouseButton(_leftButton, true);
        } else if (!_directZoomedOnDown &&
            widget.directTouchDragMode &&
            !_dragging) {
          // Explicit drag-swipe mode (card/RTS/map-drag games).
          final startNorm =
              _directDownNorm ??
              _viewportToNorm(_downPos!, _computeVideoRect(viewport));
          _sendPointer(startNorm);
          _dragging = true;
          widget.controller.sendMouseButton(_leftButton, true);
        } else if (!_directZoomedOnDown && !_dragging) {
          // Default directTouch 1-finger swipe -> natural Mouse Wheel scroll
          // at the swipe origin without ever holding Left Mouse Button!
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
      if (_directScrollAxis != _ScrollAxis.horizontal) {
        _directScrollAccumY += step.dy;
        if (_directScrollAccumY.abs() >= _directScrollStepY) {
          final steps = (_directScrollAccumY / _directScrollStepY).truncate();
          _directScrollAccumY -= steps * _directScrollStepY;
          if (steps != 0) {
            _directScrollEmitted = true;
            widget.controller.sendMouseWheel(dy: steps * 120);
          }
        }
      }
      if (_directScrollAxis != _ScrollAxis.vertical) {
        _directScrollAccumX += step.dx;
        if (_directScrollAccumX.abs() >= _directScrollStepX) {
          final steps = (_directScrollAccumX / _directScrollStepX).truncate();
          _directScrollAccumX -= steps * _directScrollStepX;
          if (steps != 0) {
            _directScrollEmitted = true;
            widget.controller.sendMouseWheel(dx: -steps * 120);
          }
        }
      }
    } else {
      setState(() => _pan = _clampPan(_pan + step, _zoom, viewport));
    }
  }

  void _onTwoFingerMove(Size viewport) {
    final pts = _activePointers.values.toList();
    final dist = (pts[0] - pts[1]).distance;
    final focal = (pts[0] + pts[1]) / 2;
    final prevFocal = _lastMultiFocal;
    _lastMultiFocal = focal;

    if (_twoMode == _TwoFingerMode.undecided) {
      final slid = (focal - _multiStartFocal).distance > _scrollSlop;
      if (widget.pinchZoomEnabled &&
          (dist - _initialPinchDist).abs() > _pinchSlop) {
        // Rebase so the zoom grows from here instead of jumping by the
        // threshold.
        _twoMode = _TwoFingerMode.pinch;
        _initialPinchDist = dist;
        _initialZoom = _zoom;
      } else if (slid) {
        _twoMode = _TwoFingerMode.scroll;
        if (widget.controlMode == ControlMode.directTouch) {
          // Windows scrolls whatever sits under the pointer.
          _pointAt(_multiStartFocal, viewport);
        }
      } else {
        return;
      }
      _multiTapEligible = false;
      return;
    }

    if (_twoMode == _TwoFingerMode.pinch) {
      final ratio = _initialPinchDist > 12 ? dist / _initialPinchDist : 1.0;
      // A little rubber-band below 1.0; the release springs it back.
      final nextZoom = (_initialZoom * ratio).clamp(0.88, 4.0);
      // Keep the content under the fingers anchored while it scales.
      final center = viewport.center(Offset.zero);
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
    _scrollAccumY += deltaFocal.dy;
    _scrollAccumX += deltaFocal.dx;
    if (_scrollAccumY.abs() >= 14) {
      final steps = (_scrollAccumY / 14).truncate();
      _scrollAccumY -= steps * 14;
      widget.controller.sendMouseWheel(dy: steps * 120);
    }
    if (_scrollAccumX.abs() >= 18) {
      final steps = (_scrollAccumX / 18).truncate();
      _scrollAccumX -= steps * 18;
      widget.controller.sendMouseWheel(dx: -steps * 120);
    }
  }

  void _onPointerUp(PointerUpEvent e, Size viewport) {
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
          _pointAt(e.localPosition, viewport);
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
          if (_armed) {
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
    if (_activePointers.length < 2 && _twoMode == _TwoFingerMode.pinch) {
      _twoMode = _TwoFingerMode.undecided;
      _syncZoomBadge(autoHide: true);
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
    _touchLastPos = e.localPosition;
    final followUp = _followUpNorm(e.localPosition);
    _touchTapPos = followUp != null ? _lastTapPos! : e.localPosition;
    _touchNorm =
        followUp ??
        _viewportToNorm(e.localPosition, _computeVideoRect(viewport));
    _touchDownSent = false;
    _touchTravelled = false;
    _touchZoomed = _zoomed;
    _touchPanning = false;
    _touchDownTimer = Timer(
      _touchZoomed ? _holdDelay : _touchDownDelay,
      _onTouchHoldTimer,
    );
  }

  void _onTouchHoldTimer() {
    if (!mounted || _touchPointer == null || _touchDownSent || _touchPanning) {
      return;
    }
    if (_touchZoomed) _hapticMedium();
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
    if (_touchPanning) {
      final step = e.localPosition - _touchLastPos;
      _touchLastPos = e.localPosition;
      setState(() => _pan = _clampPan(_pan + step, _zoom, viewport));
      return;
    }
    if (!_touchTravelled) {
      // One phone pixel spans several host pixels; jitter would read as a
      // drag and break press-and-hold.
      if ((e.localPosition - _touchDownAt).distance <= _touchSlop) return;
      _touchTravelled = true;
      _forgetTap();
      if (_touchZoomed && !_touchDownSent) {
        // When zoomed in, a quick single-finger slide pans the local view
        // instead of dragging on the host.
        _touchDownTimer?.cancel();
        _touchDownTimer = null;
        _touchPanning = true;
        final step = e.localPosition - _touchLastPos;
        _touchLastPos = e.localPosition;
        setState(() => _pan = _clampPan(_pan + step, _zoom, viewport));
        return;
      }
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
    final quickTap = phase == TouchPhase.up && !_touchPanning && !_touchDownSent;
    if (phase == TouchPhase.up && !_touchPanning) {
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
    if (phase == TouchPhase.up && !_touchPanning && !_touchTravelled) {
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
    _touchZoomed = false;
    _touchPanning = false;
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
    Duration holdDuration = const Duration(milliseconds: 48),
  }) {
    Offset ripplePos;
    var movedJustNow = false;
    if (widget.controlMode != ControlMode.directTouch) {
      widget.controller.sendAbsoluteMouse(
        _cursorNorm.value.dx,
        _cursorNorm.value.dy,
      );
      ripplePos = _cursorPosition(viewport);
    } else if (right) {
      _forgetTap();
      _pointAt(at, viewport);
      movedJustNow = true;
      ripplePos = at;
    } else if (_directDownNorm != null && !_directZoomedOnDown) {
      // Cursor was already positioned on PointerDown; keep the exact spot.
      _sendPointer(_directDownNorm!);
      ripplePos = at;
      _rememberTap(at, _directDownNorm!);
    } else if (_lastTapPos != null &&
        (at - _lastTapPos!).distance <= _doubleTapSlop) {
      _sendPointer(_lastTapNorm!);
      movedJustNow = true;
      ripplePos = _lastTapPos!;
      _rememberTap(ripplePos, _lastTapNorm!);
    } else {
      _rememberTap(at, _pointAt(at, viewport));
      movedJustNow = true;
      ripplePos = at;
    }
    final btn = right ? _rightButton : _leftButton;
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final elapsedSinceMove = movedJustNow ? 0 : (nowMs - _lastDirectAbsMoveMs);
    if (ensureHover && elapsedSinceMove < 14) {
      // Guarantee at least ~1 frame of hover before LeftDown so hover-gated
      // PC game UI buttons register reliably on the very first tap.
      final waitMs = (14 - elapsedSinceMove).clamp(1, 16);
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
    if (_twoMode == _TwoFingerMode.pinch) _settleZoom(viewport);
    _twoMode = _TwoFingerMode.undecided;
  }

  /// A third finger lifted: continue with the remaining two from where they
  /// are, without a jump.
  void _rebaseTwoFinger() {
    final pts = _activePointers.values.toList();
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
    _singleConsumed = true;
  }

  void _resetSingle() {
    _downPos = null;
    _lastSinglePos = null;
    _directDownNorm = null;
    _directZoomedOnDown = false;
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

  void _togglePrecisionDrag() {
    if (!_precisionDragging) _hapticHeavy();
    setState(() => _precisionDragging = !_precisionDragging);
    _setLoupe(_precisionDragging || _isFineMoving);
    widget.controller.sendMouseButton(_leftButton, _precisionDragging);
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
                        child: Texture(
                          textureId: id,
                          filterQuality: FilterQuality.medium,
                        ),
                      ),
                    ),
                  ),
                );
              },
            ),

            // Gesture surface
            Listener(
              behavior: HitTestBehavior.opaque,
              onPointerDown: (e) => _onPointerDown(e, viewport),
              onPointerMove: (e) => _onPointerMove(e, viewport),
              onPointerUp: (e) => _onPointerUp(e, viewport),
              onPointerCancel: (e) => _onPointerCancel(e, viewport),
              child: const SizedBox.expand(),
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
                      dragging: _precisionDragging || _dragging || _armed,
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
                top: MediaQuery.paddingOf(context).top + 8,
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
              top: MediaQuery.paddingOf(context).top + 12,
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

            // Precision mouse quick action dock (shown in classic edgeRail layout;
            // in floating bubble/pill layouts mouse actions live inside the draggable bubble)
            if (widget.controlMode == ControlMode.precisionMouse &&
                !_isGameRelativeActive &&
                widget.showBottomDock)
              Positioned(
                bottom: MediaQuery.paddingOf(context).bottom + 14,
                left: 0,
                right: 0,
                child: Center(
                  child: _PrecisionMouseDock(
                    dragging: _precisionDragging,
                    onLeftClick: () =>
                        _click(viewport, right: false, at: Offset.zero),
                    onToggleDrag: _togglePrecisionDrag,
                    onRightClick: () =>
                        _click(viewport, right: true, at: Offset.zero),
                    onWheelUp: () => widget.controller.sendMouseWheel(dy: 120),
                    onWheelDown: () =>
                        widget.controller.sendMouseWheel(dy: -120),
                  ),
                ),
              ),
          ],
        );
      },
    );
  }

  Offset _cursorPosition(Size viewport) =>
      _normToViewport(_cursorNorm.value, _computeVideoRect(viewport));
}

class _PrecisionMouseDock extends StatelessWidget {
  const _PrecisionMouseDock({
    required this.dragging,
    required this.onLeftClick,
    required this.onToggleDrag,
    required this.onRightClick,
    required this.onWheelUp,
    required this.onWheelDown,
  });

  final bool dragging;
  final VoidCallback onLeftClick;
  final VoidCallback onToggleDrag;
  final VoidCallback onRightClick;
  final VoidCallback onWheelUp;
  final VoidCallback onWheelDown;

  @override
  Widget build(BuildContext context) {
    return DecoratedBox(
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(9),
        boxShadow: const [
          BoxShadow(
            color: Color(0x4D000000),
            blurRadius: 16,
            offset: Offset(0, 6),
          ),
        ],
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(9),
        child: BackdropFilter(
          filter: OsmiumGlass.filter(18),
          child: Container(
            height: 38,
            padding: const EdgeInsets.symmetric(horizontal: 5),
            decoration: BoxDecoration(
              color: const Color(0x750E121B),
              borderRadius: BorderRadius.circular(9),
              border: Border.all(
                color: OsmiumColors.sessionGlassBorder,
                width: 0.8,
              ),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                _DockBtn(label: '左键', onTap: onLeftClick),
                _DockDivider(),
                _DockBtn(
                  label: dragging ? '拖拽中' : '拖拽',
                  active: dragging,
                  onTap: onToggleDrag,
                ),
                _DockDivider(),
                _DockBtn(label: '右键', onTap: onRightClick),
                _DockDivider(),
                _DockIconBtn(
                  icon: Icons.keyboard_arrow_up_rounded,
                  onTap: onWheelUp,
                ),
                _DockIconBtn(
                  icon: Icons.keyboard_arrow_down_rounded,
                  onTap: onWheelDown,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _DockBtn extends StatelessWidget {
  const _DockBtn({
    required this.label,
    required this.onTap,
    this.active = false,
  });

  final String label;
  final VoidCallback onTap;
  final bool active;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: Container(
        height: 28,
        padding: const EdgeInsets.symmetric(horizontal: 12),
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: active
              ? OsmiumColors.accentOnGlass.withValues(alpha: 0.22)
              : Colors.transparent,
          borderRadius: BorderRadius.circular(6),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontFamily: OsmiumTheme.fontFamily,
            fontSize: 12.5,
            fontWeight: FontWeight.w600,
            color: active
                ? OsmiumColors.accentOnGlass
                : Colors.white.withValues(alpha: 0.92),
          ),
        ),
      ),
    );
  }
}

class _DockIconBtn extends StatelessWidget {
  const _DockIconBtn({required this.icon, required this.onTap});

  final IconData icon;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: SizedBox(
        width: 32,
        height: 32,
        child: Icon(
          icon,
          size: 19,
          color: Colors.white.withValues(alpha: 0.88),
        ),
      ),
    );
  }
}

class _DockDivider extends StatelessWidget {
  @override
  Widget build(BuildContext context) {
    return Container(
      width: 0.8,
      height: 16,
      margin: const EdgeInsets.symmetric(horizontal: 2),
      color: Colors.white.withValues(alpha: 0.14),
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
