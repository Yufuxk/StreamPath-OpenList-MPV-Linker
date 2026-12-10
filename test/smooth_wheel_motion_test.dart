import 'package:flutter_test/flutter_test.dart';
import 'package:streampath/presentation/controllers/smooth_wheel_motion.dart';

void main() {
  const zero = Duration.zero;

  void wheel(
    SmoothWheelMotion motion,
    double delta,
    Duration time, {
    double? pixels,
    double max = 2000,
    double backlog = 2400,
  }) => motion.addDelta(
    pixels: pixels ?? motion.positionAt(time),
    delta: delta,
    minExtent: 0,
    maxExtent: max,
    maxPending: backlog,
    elapsed: time,
    eventTime: time,
  );

  /// 按固定刷新率采样一段滚轮输入，返回结束时位移、峰值速度与收敛时间。
  ({double total, double peak, double settleMs}) train({
    required int events,
    required double intervalMs,
    double delta = 120,
    double hz = 60,
  }) {
    final motion = SmoothWheelMotion();
    final frameStep = 1000 / hz;
    var rendered = 0.0;
    var nextEvent = 0;
    var peak = 0.0;
    var settle = 0.0;
    for (var frame = 0; frame <= 600; frame++) {
      final time = frame * frameStep;
      while (nextEvent < events && nextEvent * intervalMs <= time + 1e-9) {
        final event = Duration(
          microseconds: (nextEvent * intervalMs * 1000).round(),
        );
        motion.addDelta(
          pixels: rendered,
          delta: delta,
          minExtent: 0,
          maxExtent: 100000,
          maxPending: 2400,
          elapsed: event,
          eventTime: event,
        );
        nextEvent++;
      }
      final elapsed = Duration(microseconds: (time * 1000).round());
      final velocity = motion.velocityAt(elapsed);
      if (velocity > peak) peak = velocity;
      rendered = motion.isDone(elapsed)
          ? motion.target
          : motion.positionAt(elapsed);
      if (nextEvent >= events && motion.isDone(elapsed)) {
        settle = time;
        break;
      }
    }
    return (total: rendered, peak: peak, settleMs: settle);
  }

  test('不同大小的单格均放大 30%，正负同幅度', () {
    for (final delta in [5.25, 120.0, 180.5, -5.25, -120.0, -180.5]) {
      final motion = SmoothWheelMotion();
      wheel(motion, delta, zero, pixels: 250);
      final midway = motion.positionAt(const Duration(milliseconds: 30));
      final target = 250 + delta * 1.3;
      expect(
        midway,
        inExclusiveRange(delta > 0 ? 250 : target, delta > 0 ? target : 250),
      );
      expect(motion.positionAt(const Duration(milliseconds: 140)), target);
      expect(motion.velocityAt(const Duration(milliseconds: 140)), 0);
    }
  });

  test('Windows 100 像素一格在 105ms 内移动 130 像素，首帧约两成', () {
    final motion = SmoothWheelMotion();
    wheel(motion, 100, zero, pixels: 100);
    expect(
      motion.positionAt(const Duration(milliseconds: 16)),
      inExclusiveRange(124, 129),
    );
    expect(motion.isDone(const Duration(milliseconds: 104)), isFalse);
    expect(motion.positionAt(const Duration(milliseconds: 105)), 230);
    expect(motion.isDone(const Duration(milliseconds: 105)), isTrue);
  });

  test('同向 30/60/100ms 输入与不同刷新率下位移一致', () {
    for (final interval in [30, 60, 100]) {
      for (final hz in [60, 120, 144]) {
        final motion = SmoothWheelMotion();
        var pixels = 100.0;
        var nextInput = 0;
        var last = pixels;
        for (var frame = 0; frame <= hz; frame++) {
          if (frame % 8 == 6) continue; // 模拟丢帧
          final time = Duration(microseconds: (frame * 1000000 / hz).round());
          while (nextInput < 5 && nextInput * interval <= time.inMilliseconds) {
            final event = Duration(milliseconds: nextInput * interval);
            wheel(motion, 120, event, pixels: pixels);
            // 续接从曲线在事件时刻的位置起步，不会把未渲染的位移丢掉。
            expect(motion.positionAt(event), greaterThanOrEqualTo(pixels));
            nextInput++;
          }
          pixels = motion.positionAt(time);
          expect(pixels, inInclusiveRange(last, 880));
          last = pixels;
        }
        expect(pixels, 880);
        expect(
          motion.isDone(Duration(milliseconds: 4 * interval + 200)),
          isTrue,
        );
      }
    }
  });

  test('高速连滚不丢格，事件越密峰值速度越高', () {
    final totals = <double>{};
    var slowest = double.infinity;
    var fastest = 0.0;
    for (final interval in [40.0, 30.0, 20.0, 16.0, 12.0, 8.0]) {
      final result = train(events: 8, intervalMs: interval);
      totals.add(result.total);
      fastest = result.peak;
      if (interval == 40) slowest = result.peak;
    }
    // 8 格全部有效位移，不再因为积压被截断而吞掉输入。
    expect(totals, hasLength(1));
    expect(totals.single, closeTo(8 * 156, .01));
    // 超快滚动的峰值速度明显高于常速连滚。
    expect(fastest, greaterThan(slowest * 2));
  });

  test('积压超过速度上限时延长行程而非一帧瞬移', () {
    final motion = SmoothWheelMotion();
    for (var i = 0; i < 20; i++) {
      wheel(motion, 120, zero, pixels: 0, max: 100000);
    }
    // 2400px 上限内积压按 14000px/s 展开，单帧位移不超过 2400 / 200ms 的一帧。
    final firstFrame = motion.positionAt(const Duration(milliseconds: 16));
    expect(firstFrame, inExclusiveRange(150, 260));
    expect(motion.positionAt(const Duration(milliseconds: 400)), motion.target);
  });

  test('同向续接保留位移并以积压速度加速，反向从零速度单调收敛', () {
    final motion = SmoothWheelMotion();
    wheel(motion, 120, zero, pixels: 400);
    const second = Duration(milliseconds: 35);
    final firstSpeed = motion.velocityAt(second);
    final secondPixel = motion.positionAt(second);
    wheel(motion, 120, second);
    expect(motion.positionAt(second), secondPixel);
    expect(motion.velocityAt(second), greaterThan(firstSpeed));
    expect(motion.target, 712);

    const reverse = Duration(milliseconds: 52);
    final origin = motion.positionAt(reverse);
    wheel(motion, -120, reverse);
    expect(motion.positionAt(reverse), origin);
    expect(motion.velocityAt(reverse), 0);
    var previous = origin;
    for (var ms = 53; ms <= 300; ms++) {
      final current = motion.positionAt(Duration(milliseconds: ms));
      expect(current, inInclusiveRange(origin - 156, previous));
      previous = current;
    }
    expect(previous, origin - 156);
  });

  test('积压有界，边缘加速抵达，零输入保持当前运动', () {
    final motion = SmoothWheelMotion();
    for (var i = 0; i < 30; i++) {
      wheel(motion, 120, zero, pixels: 0, backlog: 350);
    }
    expect(motion.target, 350);
    wheel(motion, 0, zero, pixels: 0);
    expect(motion.target, 350);
    wheel(motion, 120, zero, pixels: 0, max: 45);
    wheel(motion, 120, const Duration(milliseconds: 8), max: 45);
    expect(motion.positionAt(const Duration(milliseconds: 57)), 45);
    wheel(motion, -120, const Duration(milliseconds: 60), max: 45);
    expect(motion.positionAt(const Duration(milliseconds: 250)), 0);
  });
}
