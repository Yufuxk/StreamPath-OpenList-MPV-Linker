import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../controllers/smooth_wheel_scroll_controller.dart';
import 'transition_content.dart';

/// 为桌面端滚动区域提供滚轮兜底路由。
///
/// 正常情况下，最深层的 [Scrollable] 会先通过
/// [GestureBinding.pointerSignalResolver] 接管滚轮；如果实际 Windows
/// 命中链被列表上层组件截断，本组件才作为外层候选，把滚轮交给同一个
/// [ScrollController]。使用统一解析器可避免列表与兜底逻辑重复滚动。
class DirectoryWheelScrollRegion extends StatelessWidget {
  const DirectoryWheelScrollRegion({
    super.key,
    required this.controller,
    required this.child,
    this.fallback = true,
  });

  final ScrollController controller;
  final Widget child;
  final bool fallback;

  void _registerFallback(PointerScrollEvent event, ScrollBehavior behavior) {
    if (controller.positions.length != 1) return;
    final position = controller.position;
    if (!position.hasContentDimensions ||
        !position.physics.shouldAcceptUserOffset(position)) {
      return;
    }
    final flip =
        event.kind == PointerDeviceKind.mouse &&
        HardwareKeyboard.instance.logicalKeysPressed.any(
          behavior.pointerAxisModifiers.contains,
        );
    final axis = flip ? flipAxis(position.axis) : position.axis;
    // 保留 Windows 命中兜底原有的横向 delta 兼容路径。
    final raw = axis == Axis.horizontal || (!flip && event.scrollDelta.dy == 0)
        ? event.scrollDelta.dx
        : event.scrollDelta.dy;
    final delta = axisDirectionIsReversed(position.axisDirection) ? -raw : raw;
    if (delta == 0 ||
        math.min(
              math.max(position.pixels + delta, position.minScrollExtent),
              position.maxScrollExtent,
            ) ==
            position.pixels) {
      return;
    }

    GestureBinding.instance.pointerSignalResolver.register(event, (
      resolvedEvent,
    ) {
      position.pointerScroll(delta);
      resolvedEvent.respond(allowPlatformDefault: false);
    });
  }

  @override
  Widget build(BuildContext context) {
    final behavior = ScrollConfiguration.of(context);
    final scroll = controller;
    final smooth =
        SmoothWheelScrollController.enabled &&
            scroll is SmoothWheelScrollController
        ? scroll
        : null;
    final route = smooth == null ? null : ModalRoute.of(context);
    final tickerMode = smooth == null
        ? null
        : TickerMode.getValuesNotifier(context);
    final reduceMotion =
        smooth != null &&
        (MediaQuery.maybeDisableAnimationsOf(context) ?? false);
    final active =
        smooth != null &&
        TickerMode.valuesOf(context).enabled &&
        (route?.isCurrent ?? true) &&
        !StreamPathTransitionScope.of(context) &&
        !reduceMotion;
    if (!active && smooth != null && smooth.isWheelScrolling) {
      WidgetsBinding.instance.addPostFrameCallback(
        (_) => smooth.stopWheelScroll(),
      );
    }
    return Listener(
      behavior: fallback
          ? HitTestBehavior.opaque
          : HitTestBehavior.deferToChild,
      onPointerDown: active ? (_) => smooth.stopWheelScroll() : null,
      onPointerPanZoomStart: active ? (_) => smooth.stopWheelScroll() : null,
      onPointerSignal: (event) {
        if (event is! PointerScrollEvent) return;
        if (active) {
          smooth.observeWheel(
            event,
            () =>
                context.mounted &&
                tickerMode!.value.enabled &&
                (route?.isCurrent ?? true),
          );
        }
        if (fallback) _registerFallback(event, behavior);
      },
      child: child,
    );
  }
}
