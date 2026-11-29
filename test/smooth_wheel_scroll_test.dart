import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:streampath/presentation/controllers/smooth_wheel_scroll_controller.dart';
import 'package:streampath/presentation/widgets/directory_scroll_view.dart';
import 'package:streampath/presentation/widgets/directory_wheel_scroll_region.dart';
import 'package:streampath/presentation/widgets/transition_content.dart';

const _windows = TargetPlatformVariant({TargetPlatform.windows});
const _frame = Duration(milliseconds: 16);

Future<void> _wheel(
  WidgetTester tester, {
  Offset at = const Offset(400, 200),
  Offset delta = const Offset(0, 120),
  PointerDeviceKind kind = PointerDeviceKind.mouse,
}) => tester.sendEventToBinding(
  PointerScrollEvent(position: at, scrollDelta: delta, kind: kind),
);

Widget _list(
  ScrollController controller, {
  Axis axis = Axis.vertical,
  bool reverse = false,
  int count = 100,
  bool covered = false,
}) => DirectoryWheelScrollRegion(
  controller: controller,
  child: Stack(
    fit: StackFit.expand,
    children: [
      ListView.builder(
        controller: controller,
        scrollDirection: axis,
        reverse: reverse,
        itemExtent: 50,
        itemCount: count,
        itemBuilder: (_, index) => Text('item $index'),
      ),
      if (covered) const ColoredBox(color: Color(0x01000000)),
    ],
  ),
);

void main() {
  setUp(() => SmoothWheelScrollController.debugSystemAnimationsEnabled = true);
  tearDown(
    () => SmoothWheelScrollController.debugSystemAnimationsEnabled = null,
  );

  testWidgets('嵌套列表由内层获胜，到达边缘后祖先接管', (tester) async {
    final outer = SmoothWheelScrollController();
    final inner = SmoothWheelScrollController();
    addTearDown(outer.dispose);
    addTearDown(inner.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: DirectoryWheelScrollRegion(
          controller: outer,
          child: ListView(
            controller: outer,
            children: [
              SizedBox(height: 300, child: _list(inner, count: 8)),
              const SizedBox(height: 1400),
            ],
          ),
        ),
      ),
    );
    await _wheel(tester);
    await tester.pump(_frame);
    expect(inner.offset, inExclusiveRange(0, 100));
    expect(outer.offset, 0);

    await _wheel(tester);
    await tester.pump(const Duration(milliseconds: 50));
    expect(inner.offset, 100);
    expect(outer.offset, 0);
    await _wheel(tester);
    await tester.pumpAndSettle();
    expect(inner.offset, 100);
    expect(outer.offset, 156);
  }, variant: _windows);

  for (final covered in [true, false]) {
    testWidgets('RTL 横滚及 Shift 改轴一致，命中覆盖 $covered', (tester) async {
      final controller = SmoothWheelScrollController(initialScrollOffset: 400);
      addTearDown(controller.dispose);
      await tester.pumpWidget(
        MaterialApp(
          home: Directionality(
            textDirection: TextDirection.rtl,
            child: _list(controller, axis: Axis.horizontal, covered: covered),
          ),
        ),
      );
      await _wheel(tester, delta: const Offset(80, 0));
      await tester.pumpAndSettle();
      expect(controller.offset, 296);
      await _wheel(tester);
      await tester.pumpAndSettle();
      expect(controller.offset, 296);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await _wheel(tester);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.pumpAndSettle();
      expect(controller.offset, 140);
    }, variant: _windows);
  }

  testWidgets('轨迹板信号原生接管，触摸与平移缩放手势直接更新位置', (tester) async {
    final controller = SmoothWheelScrollController(initialScrollOffset: 200);
    addTearDown(controller.dispose);
    await tester.pumpWidget(MaterialApp(home: _list(controller)));
    await _wheel(tester);
    await tester.pump(_frame);
    final old = controller.offset;
    await _wheel(
      tester,
      kind: PointerDeviceKind.trackpad,
      delta: const Offset(0, 13),
    );
    expect(controller.offset, old + 13);
    expect(controller.isWheelScrolling, isFalse);

    final finger = await tester.startGesture(const Offset(400, 200));
    await finger.moveBy(const Offset(0, -70));
    expect(controller.offset, greaterThan(old + 13));
    expect(controller.isWheelScrolling, isFalse);
    await finger.up();
    await tester.pumpAndSettle();

    await _wheel(tester);
    await tester.pump(_frame);
    final beforePan = controller.offset;
    final pan = await tester.startGesture(
      const Offset(400, 200),
      kind: PointerDeviceKind.trackpad,
    );
    await pan.panZoomUpdate(Offset.zero, pan: const Offset(0, -90));
    expect(controller.offset, greaterThan(beforePan));
    expect(controller.isWheelScrolling, isFalse);
    await pan.panZoomEnd();
    await tester.pumpAndSettle();
  }, variant: _windows);

  testWidgets('减少动画时仍立即滚动，应用失焦取消进行中的运动', (tester) async {
    final controller = SmoothWheelScrollController();
    addTearDown(controller.dispose);
    Future<void> mount(bool reduced) => tester.pumpWidget(
      MaterialApp(
        home: MediaQuery(
          data: MediaQueryData(disableAnimations: reduced),
          child: _list(controller),
        ),
      ),
    );
    await mount(true);
    await _wheel(tester);
    expect(controller.offset, 120);
    await mount(false);
    SmoothWheelScrollController.debugSystemAnimationsEnabled = false;
    await _wheel(tester);
    expect(controller.offset, 240);
    SmoothWheelScrollController.debugSystemAnimationsEnabled = true;
    await _wheel(tester);
    await tester.pump(_frame);
    final old = controller.offset;
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await tester.pumpAndSettle();
    expect(controller.offset, old);
    expect(controller.isWheelScrolling, isFalse);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
  }, variant: _windows);

  testWidgets('页签转场冻结离场正文的滚动位置', (tester) async {
    final controller = SmoothWheelScrollController();
    final moving = ValueNotifier(false);
    addTearDown(controller.dispose);
    addTearDown(moving.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: ValueListenableBuilder<bool>(
          valueListenable: moving,
          child: _list(controller),
          builder: (context, moving, child) =>
              StreamPathTransitionScope(isTransitioning: moving, child: child!),
        ),
      ),
    );
    await _wheel(tester);
    await tester.pump(_frame);
    moving.value = true;
    await tester.pump();
    final duringTransition = controller.offset;
    await tester.pumpAndSettle();
    expect(controller.offset, duringTransition);
    moving.value = false;
    await tester.pumpAndSettle();
    expect(controller.offset, duringTransition);
    expect(controller.isWheelScrolling, isFalse);
  }, variant: _windows);

  testWidgets('滚动条拖动、ensureVisible 与页面覆盖接管位置', (tester) async {
    final controller = SmoothWheelScrollController();
    final nav = GlobalKey<NavigatorState>();
    addTearDown(controller.dispose);
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: nav,
        theme: ThemeData(
          scrollbarTheme: const ScrollbarThemeData(
            thickness: WidgetStatePropertyAll(12),
            crossAxisMargin: 0,
          ),
        ),
        home: DirectoryScrollView(
          controller: controller,
          thumbVisibility: true,
          builder: (scroll) => ListView(
            controller: scroll,
            children: [
              for (var i = 0; i < 35; i++)
                SizedBox(height: 50, child: Text('row $i')),
            ],
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await _wheel(tester);
    await tester.pump(_frame);
    final beforeDrag = controller.offset;
    final drag = await tester.startGesture(
      const Offset(797, 60),
      kind: PointerDeviceKind.mouse,
    );
    await drag.moveBy(const Offset(0, 60));
    await drag.moveBy(const Offset(0, 30));
    await tester.pump();
    expect(controller.offset, greaterThan(beforeDrag + 30));
    expect(controller.isWheelScrolling, isFalse);
    await drag.up();
    await tester.pumpAndSettle();

    controller.jumpTo(0);
    await tester.pump();
    await _wheel(tester);
    await tester.pump(_frame);
    await Scrollable.ensureVisible(tester.element(find.text('row 5')));
    expect(controller.offset, 250);
    await tester.pumpAndSettle();
    expect(controller.offset, 250);

    await _wheel(tester);
    await tester.pump(_frame);
    final beforeRoute = controller.offset;
    nav.currentState!.push<void>(
      MaterialPageRoute<void>(
        builder: (_) => const Scaffold(body: Text('modal')),
      ),
    );
    await tester.pumpAndSettle();
    expect(controller.offset, beforeRoute);
    nav.currentState!.pop();
    await tester.pumpAndSettle();
    expect(controller.offset, beforeRoute);
  }, variant: _windows);

  testWidgets('controller 更换和卸载取消活动，多个 position 按命中分别滚动', (tester) async {
    var detached = 0;
    var attached = 0;
    final first = SmoothWheelScrollController(
      onAttach: (_) => attached++,
      onDetach: (_) => detached++,
    );
    final replacement = SmoothWheelScrollController();
    addTearDown(first.dispose);
    addTearDown(replacement.dispose);
    Future<void> mount(ScrollController scroll) => tester.pumpWidget(
      MaterialApp(
        scrollBehavior: const MaterialScrollBehavior().copyWith(
          scrollbars: false,
        ),
        home: Row(
          children: [
            Expanded(child: _list(scroll)),
            Expanded(child: _list(scroll)),
          ],
        ),
      ),
    );
    await mount(first);
    expect(attached, 2);
    await _wheel(tester, at: const Offset(200, 180));
    await tester.pump(_frame);
    final positions = first.positions.toList();
    final old = positions.first.pixels;
    expect(old, inExclusiveRange(0, 156));
    expect(positions.last.pixels, 0);
    await mount(replacement);
    expect(detached, 2);
    await tester.pumpAndSettle();
    expect(positions.first.pixels, old);
    await _wheel(tester, at: const Offset(600, 180));
    await tester.pump(_frame);
    expect(replacement.positions.last.pixels, greaterThan(0));
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
    expect(replacement.hasClients, isFalse);
    expect(tester.takeException(), isNull);
  }, variant: _windows);

  testWidgets('键盘与窗口尺寸变化接管活动，连续滚轮触发一次预取', (tester) async {
    final controller = SmoothWheelScrollController();
    final focus = FocusNode();
    final listHeight = ValueNotifier<double>(300);
    addTearDown(controller.dispose);
    addTearDown(focus.dispose);
    addTearDown(listHeight.dispose);
    var loads = 0;
    controller.addListener(() {
      if (loads == 0 && controller.position.extentAfter < 120) loads++;
    });
    await tester.pumpWidget(
      MaterialApp(
        home: ValueListenableBuilder<double>(
          valueListenable: listHeight,
          builder: (context, height, _) => Align(
            alignment: Alignment.topCenter,
            child: SizedBox(
              height: height,
              child: DirectoryScrollView(
                controller: controller,
                builder: (scroll) => ListView(
                  controller: scroll,
                  children: [
                    Focus(focusNode: focus, child: const SizedBox(height: 50)),
                    const SizedBox(height: 700),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
    focus.requestFocus();
    await tester.pump();
    await _wheel(tester);
    await tester.pump(_frame);
    await tester.sendKeyEvent(LogicalKeyboardKey.pageDown);
    await tester.pumpAndSettle();
    expect(controller.offset, greaterThan(120));
    expect(controller.isWheelScrolling, isFalse);

    await _wheel(tester);
    await tester.pump(_frame);
    await _wheel(tester);
    await tester.pump(_frame);
    listHeight.value = 600;
    await tester.pumpAndSettle();
    expect(controller.offset, 150);
    expect(controller.isWheelScrolling, isFalse);
    expect(loads, 1);
  }, variant: _windows);
}
