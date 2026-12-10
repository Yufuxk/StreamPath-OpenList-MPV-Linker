import 'dart:async';
import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart' show ScrollDirection;
import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';
import 'package:win32/win32.dart' as win32;

import 'smooth_wheel_motion.dart';

class SmoothWheelScrollController extends ScrollController {
  SmoothWheelScrollController({
    super.initialScrollOffset,
    super.keepScrollOffset,
    super.debugLabel,
    super.onAttach,
    super.onDetach,
  });

  static bool get enabled =>
      const bool.fromEnvironment(
        'SP_SMOOTH_WHEEL_SCROLL',
        defaultValue: true,
      ) &&
      !kIsWeb &&
      defaultTargetPlatform == TargetPlatform.windows;

  @visibleForTesting
  static bool? debugSystemAnimationsEnabled;

  static bool get _systemAnimationsEnabled {
    final override = debugSystemAnimationsEnabled;
    if (override != null) return override;
    if (!Platform.isWindows) return true;
    // Windows embedder 没有通过 Flutter AccessibilityFeatures 报告此开关。
    final value = calloc<Int32>();
    try {
      return win32.SystemParametersInfo(
                win32.SPI_GETCLIENTAREAANIMATION,
                0,
                value.cast(),
                0,
              ) !=
              0 &&
          value.value != 0;
    } finally {
      calloc.free(value);
    }
  }

  bool get isWheelScrolling => positions.any(
    (position) => position is _WheelScrollPosition && position.isWheelScrolling,
  );

  void observeWheel(PointerScrollEvent event, bool Function() canAnimate) {
    for (final position in positions.whereType<_WheelScrollPosition>()) {
      position.observeWheel(event, canAnimate);
    }
  }

  void stopWheelScroll() {
    for (final position in positions.whereType<_WheelScrollPosition>()) {
      position.stopWheelScroll();
    }
  }

  @override
  ScrollPosition createScrollPosition(
    ScrollPhysics physics,
    ScrollContext context,
    ScrollPosition? oldPosition,
  ) => _WheelScrollPosition(
    physics: physics,
    context: context,
    initialPixels: initialScrollOffset,
    keepScrollOffset: keepScrollOffset,
    oldPosition: oldPosition,
    debugLabel: debugLabel,
  );

  @override
  void detach(ScrollPosition position) {
    if (position is _WheelScrollPosition) position.stopWheelScroll();
    super.detach(position);
  }

  @override
  void dispose() {
    stopWheelScroll();
    super.dispose();
  }
}

class _WheelScrollPosition extends ScrollPositionWithSingleContext {
  _WheelScrollPosition({
    required super.physics,
    required super.context,
    required super.initialPixels,
    required super.keepScrollOffset,
    required super.oldPosition,
    super.debugLabel,
  });

  PointerScrollEvent? _wheelEvent;
  bool Function()? _canAnimate;

  bool get isWheelScrolling => activity is _WheelScrollActivity;

  void observeWheel(PointerScrollEvent event, bool Function() canAnimate) {
    _wheelEvent = event;
    _canAnimate = canAnimate;
    // 观察命中链上的原始事件，仍由 Flutter resolver 决定哪个 position 收到 delta。
    scheduleMicrotask(() {
      if (!identical(_wheelEvent, event)) return;
      _wheelEvent = null;
      _canAnimate = null;
    });
  }

  void stopWheelScroll() {
    // 卸载时通知节点已经移除，Scrollable 会直接释放 position 和活动。
    if (isWheelScrolling && context.notificationContext != null) goIdle();
  }

  void finishWheelScroll(_WheelScrollActivity wheel) {
    if (identical(activity, wheel)) goIdle();
  }

  @override
  void pointerScroll(double delta) {
    final event = _wheelEvent;
    final canAnimate = _canAnimate;
    _wheelEvent = null;
    _canAnimate = null;
    if (delta == 0 ||
        event?.kind != PointerDeviceKind.mouse ||
        canAnimate == null ||
        !canAnimate() ||
        outOfRange ||
        !SmoothWheelScrollController._systemAnimationsEnabled) {
      super.pointerScroll(delta);
      return;
    }

    final current = activity;
    final wheel = current is _WheelScrollActivity
        ? current
        : _WheelScrollActivity(this, canAnimate);
    wheel.addDelta(delta, event!.timeStamp);
    updateUserScrollDirection(
      delta < 0 ? ScrollDirection.forward : ScrollDirection.reverse,
    );
    if (!identical(current, wheel)) {
      beginActivity(wheel);
      wheel.start();
    }
  }
}

class _WheelScrollActivity extends ScrollActivity with WidgetsBindingObserver {
  _WheelScrollActivity(_WheelScrollPosition position, this._canAnimate)
    : super(position) {
    _ticker = position.context.vsync.createTicker((_) => _tick(_clock.elapsed));
    WidgetsBinding.instance.addObserver(this);
  }

  final bool Function() _canAnimate;
  final _motion = SmoothWheelMotion();
  late final Ticker _ticker;
  final _clock = GestureBinding.instance.samplingClock.stopwatch()..start();

  _WheelScrollPosition get _position => delegate as _WheelScrollPosition;

  void start() => _ticker.start();

  void addDelta(double delta, Duration eventTime) {
    _motion.addDelta(
      pixels: _position.pixels,
      delta: delta,
      minExtent: _position.minScrollExtent,
      maxExtent: _position.maxScrollExtent,
      maxPending: 2400,
      elapsed: _clock.elapsed,
      eventTime: eventTime,
    );
  }

  void _tick(Duration elapsed) {
    if (!_canAnimate() || _position.outOfRange) {
      delegate.goBallistic(0);
      return;
    }
    final next = _motion.positionAt(elapsed);
    final bounded = next.clamp(
      _position.minScrollExtent,
      _position.maxScrollExtent,
    );
    final overscroll = delegate.setPixels(bounded);
    if (_motion.isDone(elapsed) || next != bounded || overscroll != 0) {
      _position.finishWheelScroll(this);
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) delegate.goIdle();
  }

  @override
  bool get shouldIgnorePointer => false;

  @override
  bool get isScrolling => true;

  @override
  double get velocity => _motion.velocityAt(_clock.elapsed);

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _ticker.dispose();
    super.dispose();
  }
}
