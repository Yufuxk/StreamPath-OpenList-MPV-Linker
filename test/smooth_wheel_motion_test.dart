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
    double backlog = 720,
  }) => motion.addDelta(
    pixels: pixels ?? motion.positionAt(time),
    delta: delta,
    minExtent: 0,
    maxExtent: max,
    maxPending: backlog,
    elapsed: time,
    eventTime: time,
  );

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

  test('Windows 100 像素一格在 105ms 内移动 130 像素', () {
    final motion = SmoothWheelMotion();
    wheel(motion, 100, zero, pixels: 100);
    expect(
      motion.positionAt(const Duration(milliseconds: 16)),
      inExclusiveRange(120, 125),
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
            expect(motion.positionAt(event), pixels);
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

  test('同向重定向匹配速度，反向立即放弃旧目标并单调收敛', () {
    final motion = SmoothWheelMotion();
    wheel(motion, 120, zero, pixels: 400);
    const second = Duration(milliseconds: 35);
    final originalSpeed = motion.velocityAt(second);
    final secondPixel = motion.positionAt(second);
    wheel(motion, 120, second);
    expect(motion.positionAt(second), secondPixel);
    expect(motion.velocityAt(second), closeTo(originalSpeed, .01));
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

  test('极高速积压有界，边缘加速抵达，零输入保持当前运动', () {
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
