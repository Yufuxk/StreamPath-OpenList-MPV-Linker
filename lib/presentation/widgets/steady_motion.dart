import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';

/// 让带文字的小组件在位移动画中作为一个整体移动。
///
/// 引擎会把文字的纵向位置取整到物理像素，而底色按小数像素平滑移动，
/// 两者每帧错开最多约 0.6 像素，看起来就是文字在胶囊里抖。
/// 动画期间改为移动同一张 1:1 位图，静止时仍直接绘制原组件。
///
/// 位图停在小数像素时，双线性插值会把文字抹软，取整又会让运动一格一格地跳；
/// 所以位移保持连续，改用 shaders/steady_motion.frag 的锐化插值取样。
class SteadyMotion extends SingleChildRenderObjectWidget {
  const SteadyMotion({
    super.key,
    required this.animation,
    required Widget super.child,
  });

  /// 0 为静止位置；父级位移必须随该值线性变化。
  final Animation<double> animation;

  @override
  RenderObject createRenderObject(BuildContext context) => RenderSteadyMotion(
    animation,
    MediaQuery.devicePixelRatioOf(context),
    Scrollable.maybeOf(context)?.position.isScrollingNotifier,
  );

  @override
  void updateRenderObject(
    BuildContext context,
    RenderSteadyMotion renderObject,
  ) => renderObject
    ..animation = animation
    ..scrolling = Scrollable.maybeOf(context)?.position.isScrollingNotifier
    ..devicePixelRatio = MediaQuery.devicePixelRatioOf(context);
}

class RenderSteadyMotion extends RenderProxyBox {
  static ui.FragmentProgram? _program;
  static bool _requested = false;

  /// 首次出现胶囊时加载，远早于第一次悬停；加载失败则退回双线性插值。
  static Future<void> _loadProgram() async {
    if (_requested) return;
    _requested = true;
    try {
      _program = await ui.FragmentProgram.fromAsset(
        'shaders/steady_motion.frag',
      );
    } catch (error) {
      debugPrint('steady_motion.frag 加载失败：$error');
    }
  }

  RenderSteadyMotion(this._animation, this._devicePixelRatio, this._scrolling);

  ValueListenable<bool>? _scrolling;
  set scrolling(ValueListenable<bool>? value) {
    if (identical(value, _scrolling)) return;
    if (attached) {
      _scrolling?.removeListener(_scrollChanged);
      value?.addListener(_scrollChanged);
    }
    _scrolling = value;
  }

  /// 静止画面与整数像素之间的差；滚动停下后只在差值改变时重绘一次。
  Offset _snap = Offset.zero;

  void _scrollChanged() {
    if (_scrolling!.value || _animation.value != 0) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!attached || !hasSize || _animation.value != 0) return;
      if ((_snapOf(_physicalOrigin()) - _snap).distance > .02) markNeedsPaint();
    });
  }

  static Offset _snapOf(Offset? origin) => origin == null
      ? Offset.zero
      : Offset(origin.dx.roundToDouble(), origin.dy.roundToDouble()) - origin;

  Animation<double> _animation;
  set animation(Animation<double> value) {
    if (identical(value, _animation)) return;
    if (attached) {
      _unlisten();
      _animation = value;
      _listen();
    } else {
      _animation = value;
    }
    _reset();
    markNeedsPaint();
  }

  double _devicePixelRatio;
  set devicePixelRatio(double value) {
    if (value == _devicePixelRatio) return;
    _devicePixelRatio = value;
    _reset();
    markNeedsPaint();
  }

  ui.Image? _image;
  ui.FragmentShader? _shader;
  bool _ticking = false;

  /// 静止时未对齐的物理坐标。
  Offset? _rest;

  /// 整段位移取整后与真实位移之差，按进度摊入，起点和终点都落在整数像素上。
  Offset? _settle;

  bool get isUsingImage => _image != null;

  void _listen() {
    _animation.addListener(_tick);
    _animation.addStatusListener(_statusChanged);
    _scrolling?.addListener(_scrollChanged);
  }

  void _unlisten() {
    _animation.removeListener(_tick);
    _animation.removeStatusListener(_statusChanged);
    _scrolling?.removeListener(_scrollChanged);
  }

  @override
  void attach(PipelineOwner owner) {
    super.attach(owner);
    _loadProgram();
    _listen();
  }

  @override
  void detach() {
    _unlisten();
    _reset();
    super.detach();
  }

  @override
  void dispose() {
    _reset();
    _shader?.dispose();
    super.dispose();
  }

  void _reset() {
    _image?.dispose();
    _image = null;
    _rest = null;
    _settle = null;
  }

  void _tick() {
    _ticking = true;
    markNeedsPaint();
    _ticking = false;
  }

  void _statusChanged(AnimationStatus _) {
    // 动画从静止出发的瞬间记录坐标，滚动后再次悬停会重新取值。
    if (_animation.value == 0 && hasSize) {
      // 位图留着给下次悬停复用；反复生成会偶发 50 毫秒级的尖峰帧。
      _settle = null;
      _rest = _physicalOrigin();
    }
  }

  /// 列表中被保留但暂未显示的卡片没有有效坐标，返回 null 并按原位置绘制。
  Offset? _physicalOrigin() {
    final origin =
        MatrixUtils.transformPoint(getTransformTo(null), Offset.zero) *
        _devicePixelRatio;
    return origin.isFinite ? origin : null;
  }

  @override
  void markNeedsPaint() {
    // 文字或主题变化同样会走到这里，旧位图必须作废。
    if (!_ticking) {
      _image?.dispose();
      _image = null;
    }
    super.markNeedsPaint();
  }

  @override
  void performLayout() {
    final previous = hasSize ? size : null;
    super.performLayout();
    if (previous != null && previous != size) _reset();
  }

  ui.Image _rasterize() {
    // 四周各留一个物理像素，位移中的边缘可以正常过渡到透明。
    final bounds = Rect.fromLTWH(
      -1 / _devicePixelRatio,
      -1 / _devicePixelRatio,
      ((size.width * _devicePixelRatio).ceilToDouble() + 2) / _devicePixelRatio,
      ((size.height * _devicePixelRatio).ceilToDouble() + 2) /
          _devicePixelRatio,
    );
    final layer = OffsetLayer();
    final context = PaintingContext(layer, bounds);
    super.paint(context, Offset.zero);
    // 与框架 SnapshotWidget 相同的离屏绘制方式。
    // ignore: invalid_use_of_protected_member
    context.stopRecordingIfNeeded();
    final image = layer.toImageSync(bounds, pixelRatio: _devicePixelRatio);
    layer.dispose();
    return image;
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    final progress = _animation.value;
    if (progress == 0 || _rest == null || size.isEmpty) {
      if (progress == 0) _snap = _snapOf(_physicalOrigin());
      super.paint(context, offset + _snap / _devicePixelRatio);
      return;
    }
    if (_settle == null) {
      final origin = _physicalOrigin();
      if (origin == null) {
        super.paint(context, offset);
        return;
      }
      final travel = (origin - _rest!) / progress;
      _settle =
          Offset(travel.dx.roundToDouble(), travel.dy.roundToDouble()) - travel;
      _snap = _snapOf(_rest!);
    }
    final image = _image ??= _rasterize();
    final origin = _physicalOrigin();
    if (origin == null) return;
    final target = origin + _snap + _settle! * progress;
    final shift =
        (Offset(_ease(target.dx), _ease(target.dy)) -
            origin -
            const Offset(1, 1)) /
        _devicePixelRatio;
    final bounds =
        (offset + shift) &
        Size(image.width / _devicePixelRatio, image.height / _devicePixelRatio);
    final shader = _shader ??= _program?.fragmentShader();
    if (shader == null) {
      context.canvas.drawImageRect(
        image,
        Offset.zero & Size(image.width.toDouble(), image.height.toDouble()),
        bounds,
        Paint()..filterQuality = FilterQuality.low,
      );
      return;
    }
    shader
      ..setFloat(0, bounds.left)
      ..setFloat(1, bounds.top)
      ..setFloat(2, image.width.toDouble())
      ..setFloat(3, image.height.toDouble())
      ..setFloat(4, _devicePixelRatio)
      ..setImageSampler(0, image);
    context.canvas.drawRect(bounds, Paint()..shader = shader);
  }

  /// 每走一个物理像素都在整数位置附近略作停留，最多偏离 0.1 像素，速度仍然连续。
  static double _ease(double value) {
    final base = value.floorToDouble();
    final t = value - base;
    return base + t * t * (3 - 2 * t);
  }
}
