import 'dart:math' as math;

/// 从最近一次实际显示的位置起步，保留同向滚轮尚未走完的距离。
class SmoothWheelMotion {
  static const _distanceScale = 1.3;

  double _start = 0;
  double _initialSlope = 0;
  Duration _startTime = Duration.zero;
  Duration _duration = Duration.zero;
  Duration? _lastEventTime;
  double _direction = 0;
  double _target = 0;

  double get target => _target;

  bool isDone(Duration elapsed) => elapsed - _startTime >= _duration;

  void addDelta({
    required double pixels,
    required double delta,
    required double minExtent,
    required double maxExtent,
    required double maxPending,
    required Duration elapsed,
    required Duration eventTime,
  }) {
    if (delta == 0) return;
    final pendingMotion = pixels != _target;
    final continuing = pendingMotion && _direction == delta.sign;
    final reversing = pendingMotion && _direction == -delta.sign;
    final previousTarget = _target;
    final base = continuing ? previousTarget : pixels;
    final step = delta * _distanceScale;
    final pending = math.max(step.abs(), maxPending);
    final target = (base + step)
        .clamp(pixels - pending, pixels + pending)
        .clamp(minExtent, maxExtent);
    final interval = _lastEventTime == null
        ? null
        : eventTime - _lastEventTime!;
    _lastEventTime = eventTime;

    if (continuing && target == previousTarget) {
      // 先完成当前视口的边缘行程，后续信号按实际位置交给祖先。
      if ((target != minExtent && target != maxExtent) ||
          _startTime + _duration - elapsed <=
              const Duration(milliseconds: 36)) {
        return;
      }
      _retarget(pixels, target, elapsed, 36, velocityAt(elapsed));
      return;
    }

    _direction = delta.sign;
    final extraDistance = math.max(
      0.0,
      (target - pixels).abs() / _distanceScale - delta.abs(),
    );
    final quick =
        interval != null &&
        interval > Duration.zero &&
        interval < const Duration(milliseconds: 50);
    final baseDuration = math.min(105.0, 68 + delta.abs() * .37);
    final durationMs =
        (baseDuration + math.min(28, extraDistance / 12) - (quick ? 12 : 0))
            .round();
    // 新一格从非零切线起步，反向时从当前像素重新加速。
    final initialVelocity = continuing
        ? velocityAt(elapsed)
        : reversing
        ? 0.0
        : (target - pixels) * .9 / (durationMs / 1000);
    _retarget(pixels, target, elapsed, durationMs, initialVelocity);
  }

  void _retarget(
    double pixels,
    double target,
    Duration elapsed,
    int durationMs,
    double velocity,
  ) {
    _start = pixels;
    _target = target;
    _startTime = elapsed;
    final distance = target - pixels;
    _duration = distance == 0
        ? Duration.zero
        : Duration(milliseconds: durationMs);
    // 限制 Hermite 起始切线，使曲线单调并以零速度停在目标。
    _initialSlope = distance == 0
        ? 0
        : (velocity * durationMs / 1000 / distance).clamp(0, 3);
  }

  double _progress(Duration elapsed) =>
      ((elapsed - _startTime).inMicroseconds / _duration.inMicroseconds).clamp(
        0,
        1,
      );

  double positionAt(Duration elapsed) {
    if (isDone(elapsed)) return _target;
    final t = _progress(elapsed);
    final remaining = 1 - t;
    final progress =
        t * t * (3 - 2 * t) + _initialSlope * t * remaining * remaining;
    return _start + (_target - _start) * progress;
  }

  double velocityAt(Duration elapsed) {
    if (isDone(elapsed)) return 0;
    final t = _progress(elapsed);
    final slope = (1 - t) * (6 * t + _initialSlope * (1 - 3 * t));
    return (_target - _start) * slope * 1000000 / _duration.inMicroseconds;
  }
}
