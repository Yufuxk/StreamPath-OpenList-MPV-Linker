import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';

import '../theme/app_theme.dart';

/// 悬浮胶囊的统一材质：封面角标与播放提示共用同一底色、描边和字形。
///
/// 底色自带足够的不透明度，不依赖背景模糊，因此亮色画面上依然清楚，
/// 也不会给滚动中的封面墙增加 BackdropFilter。
/// 作品脉络、详情与橱窗页的毛玻璃胶囊仍由 FilmInformationPill 绘制。
class SPCapsule extends StatelessWidget {
  const SPCapsule(this.text, {super.key, this.elevated = false});

  final String text;

  /// 独立浮在页面上的提示使用更大的留白和投影；贴在封面上的角标保持紧凑。
  final bool elevated;

  /// 统一底色；深色主题取带一点蓝的墨色，与控制栏材质同一色相。
  static Color surfaceColor(ThemeData theme) =>
      theme.brightness == Brightness.dark
      ? const Color(0xFF141821).withValues(alpha: .84)
      : theme.colorScheme.surface.withValues(alpha: .90);

  static Color borderColor(ThemeData theme) =>
      theme.brightness == Brightness.dark
      ? Colors.white.withValues(alpha: .18)
      : const Color(0xFF506078).withValues(alpha: .22);

  static BoxDecoration decoration(ThemeData theme, {bool elevated = false}) {
    final dark = theme.brightness == Brightness.dark;
    final surface = surfaceColor(theme);
    // 渐变会让 BoxDecoration 忽略 color，所以把高光直接混进底色。
    final lit = Color.lerp(surface, Colors.white, dark ? .055 : .5)!;
    return BoxDecoration(
      gradient: LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: [
          lit.withValues(alpha: surface.a),
          surface,
        ],
        stops: const [0, .7],
      ),
      border: Border.all(color: borderColor(theme)),
      borderRadius: AppTheme.pillRadius,
      boxShadow: elevated
          ? [
              BoxShadow(
                color: Colors.black.withValues(alpha: dark ? .36 : .16),
                blurRadius: 20,
                spreadRadius: -4,
                offset: const Offset(0, 6),
              ),
            ]
          : null,
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final dark = theme.brightness == Brightness.dark;
    final base = elevated
        ? theme.textTheme.labelLarge!
        : theme.textTheme.labelMedium!;
    final style = base.copyWith(
      color: dark ? AppTheme.darkTitleColor : theme.colorScheme.onSurface,
      fontWeight: AppTheme.fontWeight(context, FontWeight.w400),
      // 字距会在末字后多留一份空隙，使整行偏左。
      letterSpacing: 0,
    );
    final scaler = MediaQuery.textScalerOf(context);
    return DecoratedBox(
      decoration: decoration(theme, elevated: elevated),
      child: Padding(
        padding: EdgeInsets.symmetric(horizontal: elevated ? 19 : 10),
        child: _OpticalLine(
          height: scaler.scale(base.fontSize!) * (elevated ? 2.86 : 2),
          // 汉字字面中心略高于数字和大写字母的中心。
          inkCenter:
              scaler.scale(base.fontSize!) * (_cjk.hasMatch(text) ? .38 : .357),
          devicePixelRatio: MediaQuery.devicePixelRatioOf(context),
          child: DefaultTextStyle(style: style, child: SPCapsuleLabel(text)),
        ),
      ),
    );
  }

  static final _cjk = RegExp(r'[\u3040-\u30ff\u3400-\u9fff\uf900-\ufaff]');
}

/// 胶囊文字；分隔符降低亮度，让数值和名称先被读到。
class SPCapsuleLabel extends StatelessWidget {
  const SPCapsuleLabel(this.text, {super.key});

  final String text;
  static final _separator = RegExp(r' [·/×] ');

  @override
  Widget build(BuildContext context) {
    final color = DefaultTextStyle.of(context).style.color!;
    final muted = TextStyle(color: color.withValues(alpha: color.a * .55));
    final spans = <InlineSpan>[];
    text.splitMapJoin(
      _separator,
      onMatch: (match) {
        spans.add(TextSpan(text: match[0], style: muted));
        return '';
      },
      onNonMatch: (value) {
        if (value.isNotEmpty) spans.add(TextSpan(text: value));
        return '';
      },
    );
    return Text.rich(
      TextSpan(children: spans),
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
    );
  }
}

/// 按字形可见部分而不是行框居中。
///
/// 行框包含字体自带的上下留白，各字体并不对称；这里改用基线定位，
/// 并把高度与基线都落在物理像素上，文字与底色的间距不再随位置变化。
class _OpticalLine extends SingleChildRenderObjectWidget {
  const _OpticalLine({
    required this.height,
    required this.inkCenter,
    required this.devicePixelRatio,
    required Widget super.child,
  });

  final double height, inkCenter, devicePixelRatio;

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderOpticalLine(height, inkCenter, devicePixelRatio);

  @override
  void updateRenderObject(
    BuildContext context,
    _RenderOpticalLine renderObject,
  ) => renderObject.update(height, inkCenter, devicePixelRatio);
}

class _RenderOpticalLine extends RenderShiftedBox {
  _RenderOpticalLine(this._height, this._inkCenter, this._ratio) : super(null);

  double _height, _inkCenter, _ratio;

  void update(double height, double inkCenter, double ratio) {
    if (height == _height && inkCenter == _inkCenter && ratio == _ratio) return;
    _height = height;
    _inkCenter = inkCenter;
    _ratio = ratio;
    markNeedsLayout();
  }

  /// 先让基线落在整数像素，再由字形中心反推高度，上下误差不超过四分之一像素。
  (double height, double baseline) get _line {
    final baseline = ((_height / 2 + _inkCenter) * _ratio).roundToDouble();
    final height = (2 * (baseline - _inkCenter * _ratio)).roundToDouble();
    return (height / _ratio, baseline / _ratio);
  }

  double _snapWidth(double width, BoxConstraints constraints) =>
      constraints.constrainWidth((width * _ratio).ceilToDouble() / _ratio);

  @override
  double computeMinIntrinsicHeight(double width) => _line.$1;

  @override
  double computeMaxIntrinsicHeight(double width) => _line.$1;

  @override
  Size computeDryLayout(covariant BoxConstraints constraints) => Size(
    _snapWidth(child!.getDryLayout(constraints.loosen()).width, constraints),
    constraints.constrainHeight(_line.$1),
  );

  @override
  void performLayout() {
    child!.layout(constraints.loosen(), parentUsesSize: true);
    final (height, baseline) = _line;
    size = Size(
      _snapWidth(child!.size.width, constraints),
      constraints.constrainHeight(height),
    );
    final ascent = child!.getDistanceToBaseline(TextBaseline.alphabetic)!;
    (child!.parentData! as BoxParentData).offset = Offset(
      (size.width - child!.size.width) / 2,
      baseline - ascent,
    );
  }
}
