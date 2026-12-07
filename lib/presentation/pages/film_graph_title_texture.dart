part of 'film_relation_graph_page.dart';

/// 页面级标题纹理缓存：卡片卸载后保留已生成的位图，LRU 只淘汰未被引用的条目。
class FilmGraphTitleTextureCache {
  FilmGraphTitleTextureCache({
    this.maxBytes = 48 * 1024 * 1024,
    this.maxEntries = 600,
  });

  final int maxBytes;
  final int maxEntries;
  final _entries = <Object, _FilmGraphTitleTextureEntry>{};
  int _bytes = 0;
  int _creations = 0;

  int get entryCount => _entries.length;
  int get byteSize => _bytes;
  int get creations => _creations;

  ({ui.Image image, Size size}) _acquire(
    Object key,
    _FilmGraphTitleTextureEntry Function() create,
  ) {
    final existing = _entries.remove(key);
    if (existing != null) {
      _entries[key] = existing;
      existing.refs++;
      return (image: existing.image, size: existing.size);
    }
    final entry = create()..refs = 1;
    _entries[key] = entry;
    _bytes += entry.bytes;
    _creations++;
    _evict();
    return (image: entry.image, size: entry.size);
  }

  void release(Object key) {
    final entry = _entries[key];
    if (entry == null || entry.refs == 0) return;
    entry.refs--;
    _evict();
  }

  /// 为单画布墙面解析标题纹理；调用方持有 key，并在卡片离开可见集时释放。
  Object titleKey({
    required String title,
    int? year,
    required TextStyle titleStyle,
    TextStyle? yearStyle,
    required double width,
    required double density,
    required int maxLines,
    required TextScaler scaler,
    required TextDirection direction,
    TextHeightBehavior? heightBehavior,
    TextWidthBasis widthBasis = TextWidthBasis.parent,
    TextAlign align = TextAlign.start,
  }) => (
    title,
    year,
    titleStyle,
    yearStyle,
    heightBehavior,
    widthBasis,
    align,
    scaler,
    direction,
    width,
    density,
    maxLines,
  );

  ({Object key, ui.Image image, Size size}) resolveTitle({
    required String title,
    int? year,
    required TextStyle titleStyle,
    TextStyle? yearStyle,
    required double width,
    required double density,
    required int maxLines,
    required TextScaler scaler,
    required TextDirection direction,
    TextHeightBehavior? heightBehavior,
    TextWidthBasis widthBasis = TextWidthBasis.parent,
    TextAlign align = TextAlign.start,
  }) {
    final key = titleKey(
      title: title,
      year: year,
      titleStyle: titleStyle,
      yearStyle: yearStyle,
      width: width,
      density: density,
      maxLines: maxLines,
      scaler: scaler,
      direction: direction,
      heightBehavior: heightBehavior,
      widthBasis: widthBasis,
      align: align,
    );
    final entry = _acquire(
      key,
      () => _createTitleTexture(
        title: title,
        year: year,
        titleStyle: titleStyle,
        yearStyle: yearStyle,
        width: width,
        density: density,
        maxLines: maxLines,
        scaler: scaler,
        direction: direction,
        heightBehavior: heightBehavior,
        widthBasis: widthBasis,
        align: align,
      ),
    );
    return (key: key, image: entry.image, size: entry.size);
  }

  void releaseTitle(Object key) => release(key);

  void _evict() {
    while (_bytes > maxBytes || _entries.length > maxEntries) {
      Object? victimKey;
      for (final entry in _entries.entries) {
        if (entry.value.refs == 0) {
          victimKey = entry.key;
          break;
        }
      }
      if (victimKey == null) return;
      final victim = _entries.remove(victimKey)!;
      _bytes -= victim.bytes;
      victim.image.dispose();
    }
  }

  void clear() {
    for (final entry in _entries.values) {
      entry.image.dispose();
    }
    _entries.clear();
    _bytes = 0;
  }
}

class _FilmGraphTitleTextureEntry {
  _FilmGraphTitleTextureEntry(this.image, this.size)
    : bytes = image.width * image.height * 4;

  final ui.Image image;
  final Size size;
  final int bytes;
  int refs = 0;
}

_FilmGraphTitleTextureEntry _createTitleTexture({
  required String title,
  required int? year,
  required TextStyle titleStyle,
  required TextStyle? yearStyle,
  required double width,
  required double density,
  required int maxLines,
  required TextScaler scaler,
  required TextDirection direction,
  required TextHeightBehavior? heightBehavior,
  required TextWidthBasis widthBasis,
  required TextAlign align,
}) {
  const padding = FilmGraphTitleTexture.padding;
  final innerWidth = width - padding * 2;
  final titlePainter = TextPainter(
    text: TextSpan(text: title, style: titleStyle),
    textAlign: align,
    textDirection: direction,
    textScaler: scaler,
    textHeightBehavior: heightBehavior,
    textWidthBasis: widthBasis,
    maxLines: maxLines,
    ellipsis: '…',
  )..layout(maxWidth: innerWidth);
  final yearPainter = year == null
      ? null
      : (TextPainter(
          text: TextSpan(text: '$year', style: yearStyle),
          textAlign: align,
          textDirection: direction,
          textScaler: scaler,
          textHeightBehavior: heightBehavior,
          textWidthBasis: widthBasis,
          maxLines: 1,
        )..layout(maxWidth: innerWidth));
  final logicalHeight =
      titlePainter.height + (yearPainter?.height ?? 0) + padding * 2;
  final pixelWidth = (width * density).ceil();
  final pixelHeight = (logicalHeight * density).ceil();
  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder)
    ..scale(pixelWidth / width, pixelHeight / logicalHeight);
  titlePainter.paint(canvas, const Offset(padding, padding));
  yearPainter?.paint(canvas, Offset(padding, padding + titlePainter.height));
  final picture = recorder.endRecording();
  final image = picture.toImageSync(pixelWidth, pixelHeight);
  picture.dispose();
  titlePainter.dispose();
  yearPainter?.dispose();
  return _FilmGraphTitleTextureEntry(image, Size(width, logicalHeight));
}

/// 封面标题纹理：把标题与年份合成为一张透明图片，镜头平移和缩放时只重新采样
/// 这张图片，字形不再逐帧按新的亚像素相位重新栅格化。
class FilmGraphTitleTexture extends StatefulWidget {
  const FilmGraphTitleTexture({
    super.key,
    required this.title,
    required this.year,
    required this.style,
    required this.yearStyle,
    this.cache,
    this.dim = 0,
    this.density = oversample,
    this.maxLines = 2,
    this.paint = true,
  });

  /// 纹理四周的透明边距，覆盖字形抗锯齿轮廓与上伸下伸。
  static const padding = 2.0;

  /// 纹理相对逻辑像素的采样倍率，覆盖图谱最大镜头倍率 1.75；再高会让常用
  /// 1.22 倍镜头走 mipmap 降采样，反而损失笔画锐度。
  static const oversample = 1.8;
  static const dimAmount = .42;

  final String title;
  final int? year;
  final TextStyle? style;
  final TextStyle? yearStyle;
  final FilmGraphTitleTextureCache? cache;
  final double dim;

  /// 纹理相对逻辑像素的采样倍率；卡片按当前镜头倍率传入。
  final double density;
  final int maxLines;
  final bool paint;

  @override
  State<FilmGraphTitleTexture> createState() => _FilmGraphTitleTextureState();
}

class _FilmGraphTitleTextureState extends State<FilmGraphTitleTexture> {
  ui.Image? _image;
  ui.Image? _dimImage;
  Size _size = Size.zero;
  Object? _key;
  Object? _cacheKey;

  @override
  void dispose() {
    _releaseCache();
    _image?.dispose();
    _dimImage?.dispose();
    super.dispose();
  }

  void _releaseCache() {
    final key = _cacheKey;
    if (key == null) return;
    _cacheKey = null;
    widget.cache?.release(key);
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
          widget.density,
          widget.maxLines,
        );
        if (key != _key) {
          _key = key;
          _apply(
            key,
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
        final mix = (widget.dim / FilmGraphTitleTexture.dimAmount).clamp(
          0.0,
          1.0,
        );
        if (mix > .01) _dimImage ??= _darken(_image!);
        if (!widget.paint) return SizedBox.fromSize(size: _size);
        return Semantics(
          label: widget.year == null ? null : '${widget.year}',
          child: SizedBox.fromSize(
            size: _size,
            child: CustomPaint(
              painter: _TitleTexturePainter(_image!, _size, _dimImage, mix),
            ),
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

  void _apply(
    Object key, {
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
    _releaseCache();
    if (widget.cache case final cache?) {
      final entry = cache._acquire(
        key,
        () => _create(
          titleStyle: titleStyle,
          yearStyle: yearStyle,
          heightBehavior: heightBehavior,
          widthBasis: widthBasis,
          align: align,
          scaler: scaler,
          direction: direction,
          dpr: dpr,
          width: width,
        ),
      );
      _cacheKey = key;
      _image?.dispose();
      _dimImage?.dispose();
      _dimImage = null;
      // 缓存持有原图；组件持有 clone，可安全跨卡片卸载复用。
      _image = entry.image.clone();
      _size = entry.size;
      return;
    }
    final entry = _create(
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
    _image?.dispose();
    _dimImage?.dispose();
    _dimImage = null;
    _image = entry.image;
    _size = entry.size;
  }

  /// 压暗版本只生成一次，避免每帧对标题纹理做颜色滤波。
  ui.Image _darken(ui.Image source) {
    const factor = .58;
    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder);
    final rect = Rect.fromLTWH(
      0,
      0,
      source.width.toDouble(),
      source.height.toDouble(),
    );
    canvas.drawImageRect(
      source,
      rect,
      rect,
      Paint()
        ..colorFilter = ColorFilter.matrix([
          factor,
          0,
          0,
          0,
          0,
          0,
          factor,
          0,
          0,
          0,
          0,
          0,
          factor,
          0,
          0,
          0,
          0,
          0,
          1,
          0,
        ]),
    );
    final picture = recorder.endRecording();
    final image = picture.toImageSync(source.width, source.height);
    picture.dispose();
    return image;
  }

  _FilmGraphTitleTextureEntry _create({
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
      maxLines: widget.maxLines,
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
    final density = dpr * widget.density;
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
    return _FilmGraphTitleTextureEntry(image, Size(width, logicalHeight));
  }
}

class _TitleTexturePainter extends CustomPainter {
  const _TitleTexturePainter(this.image, this.size, this.dimImage, this.mix);

  final ui.Image image;
  final ui.Image? dimImage;
  final Size size;
  final double mix;

  @override
  void paint(Canvas canvas, Size size) {
    final source = Rect.fromLTWH(
      0,
      0,
      image.width.toDouble(),
      image.height.toDouble(),
    );
    final destination = Offset.zero & this.size;
    final dim = dimImage;
    if (dim == null || mix <= .001) {
      canvas.drawImageRect(
        image,
        source,
        destination,
        Paint()..filterQuality = FilterQuality.low,
      );
      return;
    }
    if (mix >= .999) {
      canvas.drawImageRect(
        dim,
        source,
        destination,
        Paint()..filterQuality = FilterQuality.low,
      );
      return;
    }
    canvas.drawImageRect(
      image,
      source,
      destination,
      Paint()
        ..filterQuality = FilterQuality.low
        ..colorFilter = ColorFilter.matrix([
          1,
          0,
          0,
          0,
          0,
          0,
          1,
          0,
          0,
          0,
          0,
          0,
          1,
          0,
          0,
          0,
          0,
          0,
          1 - mix,
          0,
        ]),
    );
    canvas.drawImageRect(
      dim,
      source,
      destination,
      Paint()
        ..filterQuality = FilterQuality.low
        ..colorFilter = ColorFilter.matrix([
          1,
          0,
          0,
          0,
          0,
          0,
          1,
          0,
          0,
          0,
          0,
          0,
          1,
          0,
          0,
          0,
          0,
          0,
          mix,
          0,
        ]),
    );
  }

  @override
  bool shouldRepaint(_TitleTexturePainter oldDelegate) =>
      !identical(oldDelegate.image, image) ||
      !identical(oldDelegate.dimImage, dimImage) ||
      oldDelegate.size != size ||
      oldDelegate.mix != mix;
}
