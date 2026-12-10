import 'dart:math' as math;

/// 从最近一次实际显示的位置起步，保留同向滚轮尚未走完的距离。
class SmoothWheelMotion {
  static const _distanceScale = 1.3;

  /// 起点速度按积压行程除以该时间常数取值，与 Folia 墙面滚轮的 80ms 追赶一致。
  static const _catchUpMs = 80.0;

  /// 积压行程的速度上限：更长的积压按距离延长时间，而不是在固定时间内瞬移。
  static const _maxVelocity = 14000.0;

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
    // 同向续接取曲线在事件时刻的位置，未渲染的位移留在新曲线上；反向和首次输入从实际位置起步。
    final start = continuing ? positionAt(elapsed) : pixels;
    final base = continuing ? previousTarget : pixels;
    final step = delta * _distanceScale;
    final pending = math.max(step.abs(), maxPending);
    final target = (base + step)
        .clamp(start - pending, start + pending)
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
      _retarget(start, target, elapsed, 36, velocityAt(elapsed));
      return;
    }

    _direction = delta.sign;
    final quick =
        interval != null &&
        interval > Duration.zero &&
        interval < const Duration(milliseconds: 50);
    final baseDuration = math.min(105.0, 68 + delta.abs() * .37);
    final distance = (target - start).abs();
    final durationMs = math.max(
      (baseDuration - (quick ? 12 : 0)).round(),
      (distance / _maxVelocity * 1000).round(),
    );
    // 反向从零速度重新加速；同向和首次输入按积压行程起步，积压越大首帧越快。
    final initialVelocity = reversing
        ? 0.0
        : delta.sign * math.min(distance * 1000 / _catchUpMs, _maxVelocity);
    _retarget(start, target, elapsed, durationMs, initialVelocity);
  }

  void _retarget(
    double start,
    double target,
    Duration elapsed,
    int durationMs,
    double velocity,
  ) {
    _start = start;
    _target = target;
    _startTime = elapsed;
    final distance = target - start;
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
