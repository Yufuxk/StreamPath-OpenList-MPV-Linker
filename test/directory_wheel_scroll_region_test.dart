import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:streampath/presentation/controllers/smooth_wheel_scroll_controller.dart';
import 'package:streampath/presentation/widgets/directory_wheel_scroll_region.dart';

void main() {
  setUp(() => SmoothWheelScrollController.debugSystemAnimationsEnabled = true);
  tearDown(
    () => SmoothWheelScrollController.debugSystemAnimationsEnabled = null,
  );

  testWidgets('列表被命中层覆盖时，目录区域仍可把滚轮交给显式控制器', (tester) async {
    final controller = ScrollController();
    addTearDown(controller.dispose);

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: DirectoryWheelScrollRegion(
            controller: controller,
            child: Stack(
              key: const ValueKey('covered-directory'),
              fit: StackFit.expand,
              children: [
                ListView.builder(
                  controller: controller,
                  itemCount: 100,
                  itemBuilder: (_, index) =>
                      ListTile(title: Text('item $index')),
                ),
                const ColoredBox(color: Color(0x01000000)),
              ],
            ),
          ),
        ),
      ),
    );

    expect(controller.offset, 0);
    final location = tester.getCenter(
      find.byKey(const ValueKey('covered-directory')),
    );
    final pointer = TestPointer(1, ui.PointerDeviceKind.mouse);
    await tester.sendEventToBinding(pointer.hover(location));
    await tester.sendEventToBinding(
      PointerScrollEvent(position: location, scrollDelta: const Offset(0, 120)),
    );
    await tester.pump();

    expect(controller.offset, greaterThan(0));
  });

  testWidgets('正常列表自行接管滚轮时不会被兜底重复滚动', (tester) async {
    final controller = ScrollController();
    addTearDown(controller.dispose);

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: DirectoryWheelScrollRegion(
            controller: controller,
            child: ListView.builder(
              controller: controller,
              itemCount: 100,
              itemBuilder: (_, index) => ListTile(title: Text('item $index')),
            ),
          ),
        ),
      ),
    );

    final location = tester.getCenter(find.byType(ListView));
    final pointer = TestPointer(1, ui.PointerDeviceKind.mouse);
    await tester.sendEventToBinding(pointer.hover(location));
    await tester.sendEventToBinding(
      PointerScrollEvent(position: location, scrollDelta: const Offset(0, 120)),
    );
    await tester.pump();

    expect(controller.offset, 120);
  });

  for (final covered in [false, true]) {
    testWidgets(
      'Windows 滚轮逐帧移动且只消费一次，覆盖命中 $covered',
      (tester) async {
        final controller = SmoothWheelScrollController();
        addTearDown(controller.dispose);
        await tester.pumpWidget(
          MaterialApp(
            home: DirectoryWheelScrollRegion(
              controller: controller,
              child: Stack(
                fit: StackFit.expand,
                children: [
                  ListView.builder(
                    controller: controller,
                    itemExtent: 50,
                    itemCount: 100,
                    itemBuilder: (_, index) => Text('$index'),
                  ),
                  if (covered) const ColoredBox(color: Color(0x01000000)),
                ],
              ),
            ),
          ),
        );
        await tester.sendEventToBinding(
          const PointerScrollEvent(
            kind: ui.PointerDeviceKind.mouse,
            position: Offset(400, 300),
            scrollDelta: Offset(0, 100),
          ),
        );
        expect(controller.offset, 0);
        await tester.pump(const Duration(milliseconds: 16));
        expect(controller.offset, inExclusiveRange(0, 130));
        await tester.pumpAndSettle();
        expect(controller.offset, 130);
        expect(controller.isWheelScrolling, isFalse);
      },
      variant: const TargetPlatformVariant({TargetPlatform.windows}),
    );
  }
}
