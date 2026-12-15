import 'package:flutter_test/flutter_test.dart';
import 'package:streampath/presentation/widgets/film_relation_canvas/canvas_pan_controller.dart';

void main() {
  testWidgets('按住暂停再同向拖动，镜头连续前进并及时追上指针', (tester) async {
    final pan = CanvasPanController(vsync: tester);
    addTearDown(pan.dispose);
    pan.dragStart(eventTime: Duration.zero);
    await tester.pump();
    for (var i = 1; i <= 20; i++) {
      pan.dragBy(
        const Offset(0, -8),
        eventTime: Duration(milliseconds: i * 16),
      );
      await tester.pump(const Duration(milliseconds: 16));
    }
    await tester.pump(const Duration(milliseconds: 32));
    expect(pan.position.dy, -160);
    expect(tester.binding.hasScheduledFrame, isFalse);
    await tester.pump(const Duration(milliseconds: 200));

    for (var i = 1; i <= 12; i++) {
      final before = pan.position.dy;
      pan.dragBy(
        const Offset(0, -8),
        eventTime: Duration(milliseconds: 552 + i * 16),
      );
      await tester.pump(const Duration(milliseconds: 16));
      expect(pan.position.dy, lessThanOrEqualTo(before));
      expect(before - pan.position.dy, lessThanOrEqualTo(8));
      expect(pan.position.dy - pan.debugDragTarget.dy, lessThanOrEqualTo(16));
    }
    await tester.pump(const Duration(milliseconds: 48));
    expect(pan.position, pan.debugDragTarget);
  });

  testWidgets('高频鼠标分批到达时仍按 16ms 采样，保留反向转折', (tester) async {
    final pan = CanvasPanController(vsync: tester);
    addTearDown(pan.dispose);
    pan.dragStart(eventTime: Duration.zero);
    await tester.pump();
    var sent = 0;
    for (var frame = 1; frame <= 12; frame++) {
      final elapsed = frame * 16;
      final received = elapsed - (frame.isEven ? 5 : 0);
      while (sent < received) {
        sent++;
        pan.dragBy(
          Offset(sent <= 80 ? 1 : -1, 0),
          eventTime: Duration(milliseconds: sent),
        );
      }
      await tester.pump(const Duration(milliseconds: 16));
      final sample = elapsed - 16;
      expect(pan.position.dx, sample <= 80 ? sample : 160 - sample);
    }
    await tester.pump(const Duration(milliseconds: 32));
    expect(pan.position, pan.debugDragTarget);
  });
}
