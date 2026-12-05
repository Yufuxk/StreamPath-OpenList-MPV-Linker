part of 'film_relation_graph_page.dart';

/// 封面标题纹理：把标题与年份合成为一张透明图片，镜头平移和缩放时只重新采样
/// 这张图片，字形不再逐帧按新的亚像素相位重新栅格化。
class FilmGraphTitleTexture extends StatefulWidget {
  const FilmGraphTitleTexture({
    super.key,
    required this.title,
    required this.year,
    required this.style,
    required this.yearStyle,
  });

  /// 纹理四周的透明边距，覆盖字形抗锯齿轮廓与上伸下伸。
  static const padding = 2.0;

  /// 纹理相对逻辑像素的采样倍率，覆盖图谱最大镜头倍率 1.75；再高会让常用
  /// 1.22 倍镜头走 mipmap 降采样，反而损失笔画锐度。
  static const oversample = 1.8;

  final String title;
  final int? year;
  final TextStyle? style;
  final TextStyle? yearStyle;

  @override
  State<FilmGraphTitleTexture> createState() => _FilmGraphTitleTextureState();
}

class _FilmGraphTitleTextureState extends State<FilmGraphTitleTexture> {
  ui.Image? _image;
  Size _size = Size.zero;
  Object? _key;

  @override
  void dispose() {
    _image?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final defaults = DefaultTextStyle.of(context);
    final scaler = MediaQuery.textScalerOf(context);
    final direction = Directionality.of(context);
    final dpr = MediaQuery.devicePixelRatioOf(context);
    final bold = MediaQuery.boldTextOf(context);
    final titleStyle = _effectiveStyle(defaults.style, widget.style, bold);
    final yearStyle = _effectiveStyle(defaults.style, widget.yearStyle, bold);
    final heightBehavior =
        defaults.textHeightBehavior ??
        DefaultTextHeightBehavior.maybeOf(context);
    final widthBasis = defaults.textWidthBasis;
    final align = defaults.textAlign ?? TextAlign.start;
    return LayoutBuilder(
      builder: (context, constraints) {
        final width = constraints.maxWidth;
        final key = (
          widget.title,
          widget.year,
          titleStyle,
          yearStyle,
          heightBehavior,
          widthBasis,
          align,
          scaler,
          direction,
          dpr,
          width,
        );
        if (key != _key) {
          _key = key;
          _record(
            titleStyle: titleStyle,
            yearStyle: yearStyle,
            heightBehavior: heightBehavior,
            widthBasis: widthBasis,
            align: align,
            scaler: scaler,
            direction: direction,
            dpr: dpr,
            width: width,
          );
        }
        return Semantics(
          label: widget.year == null ? null : '${widget.year}',
          child: SizedBox.fromSize(
            size: _size,
            child: CustomPaint(painter: _TitleTexturePainter(_image!, _size)),
          ),
        );
      },
    );
  }

  /// 与 [Text] 相同的样式继承规则。
  TextStyle _effectiveStyle(TextStyle base, TextStyle? style, bool bold) {
    final effective = style == null || style.inherit
        ? base.merge(style)
        : style;
    return bold
        ? effective.merge(const TextStyle(fontWeight: FontWeight.bold))
        : effective;
  }

  void _record({
    required TextStyle titleStyle,
    required TextStyle yearStyle,
    required TextHeightBehavior? heightBehavior,
    required TextWidthBasis widthBasis,
    required TextAlign align,
    required TextScaler scaler,
    required TextDirection direction,
    required double dpr,
    required double width,
  }) {
    const padding = FilmGraphTitleTexture.padding;
    final innerWidth = width - padding * 2;
    final title = TextPainter(
      text: TextSpan(text: widget.title, style: titleStyle),
      textAlign: align,
      textDirection: direction,
      textScaler: scaler,
      textHeightBehavior: heightBehavior,
      textWidthBasis: widthBasis,
      maxLines: 2,
      ellipsis: '…',
    )..layout(maxWidth: innerWidth);
    final year = widget.year == null
        ? null
        : (TextPainter(
            text: TextSpan(text: '${widget.year}', style: yearStyle),
            textAlign: align,
            textDirection: direction,
            textScaler: scaler,
            textHeightBehavior: heightBehavior,
            textWidthBasis: widthBasis,
            maxLines: 1,
          )..layout(maxWidth: innerWidth));
    final logicalHeight = title.height + (year?.height ?? 0) + padding * 2;
    final density = dpr * FilmGraphTitleTexture.oversample;
    final pixelWidth = (width * density).ceil();
    final pixelHeight = (logicalHeight * density).ceil();
    final recorder = ui.PictureRecorder();
    // 按纹理实际像素反推采样倍率，保证绘制回逻辑尺寸时位置与排版完全一致。
    final canvas = Canvas(recorder)
      ..scale(pixelWidth / width, pixelHeight / logicalHeight);
    title.paint(canvas, const Offset(padding, padding));
    year?.paint(canvas, Offset(padding, padding + title.height));
    final picture = recorder.endRecording();
    final image = picture.toImageSync(pixelWidth, pixelHeight);
    picture.dispose();
    title.dispose();
    year?.dispose();
    _image?.dispose();
    _image = image;
    _size = Size(width, logicalHeight);
  }
}

class _TitleTexturePainter extends CustomPainter {
  const _TitleTexturePainter(this.image, this.size);

  final ui.Image image;
  final Size size;

  @override
  void paint(Canvas canvas, Size size) {
    // 纹理按 1.8 倍逻辑像素生成：镜头缩放大于 1 时采样倍率不足 1.8，
    // 双线性足够且更省栅格时间；缩到 1 倍以下时才用 mipmap 抑制锯齿。
    final matrix = canvas.getTransform();
    final scale = math.sqrt(matrix[0] * matrix[0] + matrix[1] * matrix[1]);
    canvas.drawImageRect(
      image,
      Rect.fromLTWH(0, 0, image.width.toDouble(), image.height.toDouble()),
      Offset.zero & this.size,
      Paint()
        ..filterQuality = scale < 1 ? FilterQuality.medium : FilterQuality.low,
    );
  }

  @override
  bool shouldRepaint(_TitleTexturePainter oldDelegate) =>
      !identical(oldDelegate.image, image) || oldDelegate.size != size;
}
