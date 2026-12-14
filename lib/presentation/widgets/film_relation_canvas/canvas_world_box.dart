import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

/// 世界坐标容器：子级按世界尺寸布局，但命中测试不限制在视口尺寸内。
///
/// 普通 `OverflowBox` / `Stack` 会先用自身视口尺寸过滤命中点，导致平移到
/// 初始视口之外的海报无法点击或悬浮；这里只放宽命中测试，绘制仍由外层
/// `ClipRect` 裁剪。
class CanvasWorldBox extends SingleChildRenderObjectWidget {
  const CanvasWorldBox({
    super.key,
    required this.worldSize,
    required super.child,
  });

  final Size worldSize;

  @override
  RenderObject createRenderObject(BuildContext context) =>
      RenderCanvasWorldBox(worldSize);

  @override
  void updateRenderObject(
    BuildContext context,
    RenderCanvasWorldBox renderObject,
  ) {
    renderObject.worldSize = worldSize;
  }
}

class RenderCanvasWorldBox extends RenderProxyBox {
  RenderCanvasWorldBox(this._worldSize);

  Size _worldSize;

  set worldSize(Size value) {
    if (_worldSize == value) return;
    _worldSize = value;
    markNeedsLayout();
  }

  @override
  void performLayout() {
    final child = this.child;
    if (child != null) {
      child.layout(BoxConstraints.tight(_worldSize), parentUsesSize: false);
    }
    size = constraints.constrain(_worldSize);
  }

  @override
  bool hitTest(BoxHitTestResult result, {required Offset position}) {
    final child = this.child;
    if (child == null) return false;
    return hitTestChildren(result, position: position);
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    final child = this.child;
    if (child != null) context.paintChild(child, offset);
  }
}
