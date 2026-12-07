import 'dart:math' as math;
import 'dart:ui';

/// 画布松手后的指数衰减惯性。
///
/// 参数取自 Folia 的 Bravais 墙（`power`、时间常数、速度上下限与静止阈值），
/// 位移按 `amplitude * (1 - e^(-t / timeConstant))` 收敛，不复制其实现代码。
class FilmGraphInertia {
  const FilmGraphInertia({
    required this.from,
    required this.direction,
    required this.amplitude,
    this.timeConstant = defaultTimeConstant,
  });

  /// 松手速度（px/s）上限、投射系数、时间常数与静止阈值。
  static const power = .3;
  static const defaultTimeConstant = .28;
  static const restDelta = .5;
  static const minSpeed = 40.0;
  static const maxSpeed = 4000.0;
  static const staleRelease = Duration(milliseconds: 80);

  final Offset from;
  final Offset direction;
  final double amplitude;
  final double timeConstant;

  /// `t` 秒后的镜头位置；`t` 为负时按起点处理。
  Offset positionAt(double t) {
    final elapsed = math.max(0.0, t);
    return from +
        direction * (amplitude * (1 - math.exp(-elapsed / timeConstant)));
  }

  /// `t` 秒后尚未走完的剩余距离（px）。
  double remainingAt(double t) =>
      amplitude * math.exp(-math.max(0.0, t) / timeConstant);

  /// 剩余距离小于 [restDelta] 时视为停止。
  bool doneAt(double t) => remainingAt(t) <= restDelta;
}
