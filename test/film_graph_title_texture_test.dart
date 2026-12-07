import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:streampath/presentation/pages/film_relation_graph_page.dart';
import 'package:streampath/presentation/theme/app_theme.dart';

const _card = Size(144, 216);
const _title = '星の物語　第一章　雪の降る夜に';
const _longTitle = 'The Last Winter of Our Lives, A Very Long Film Title';
const _year = 2026;

TextStyle _titleStyle(ThemeData theme) => theme.textTheme.titleSmall!.copyWith(
  color: Colors.white.withValues(alpha: .92),
  fontWeight: FontWeight.w600,
);

TextStyle _yearStyle(ThemeData theme) => theme.textTheme.labelSmall!.copyWith(
  color: Colors.white.withValues(alpha: .65),
);

/// 旧实现：Positioned 内由 Text 组成的 Column。
Widget _textCard(ThemeData theme, String title, int? year) => SizedBox.fromSize(
  size: _card,
  child: Stack(
    children: [
      Positioned(
        left: 9,
        right: 9,
        bottom: 12,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              title,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: _titleStyle(theme),
            ),
            if (year != null)
              Text('$year', maxLines: 1, style: _yearStyle(theme)),
          ],
        ),
      ),
    ],
  ),
);

Widget _textureCard(
  ThemeData theme,
  String title,
  int? year, {
  FilmGraphTitleTextureCache? cache,
  double dim = 0,
}) => SizedBox.fromSize(
  size: _card,
  child: Stack(
    children: [
      Positioned(
        left: 9 - FilmGraphTitleTexture.padding,
        right: 9 - FilmGraphTitleTexture.padding,
        bottom: 12 - FilmGraphTitleTexture.padding,
        child: FilmGraphTitleTexture(
          title: title,
          year: year,
          style: _titleStyle(theme),
          yearStyle: _yearStyle(theme),
          cache: cache,
          dim: dim,
        ),
      ),
    ],
  ),
);

Widget _app(Widget child) => MaterialApp(
  theme: AppTheme.dark(),
  home: Scaffold(
    body: Center(child: SizedBox(width: 600, height: 400, child: child)),
  ),
);

Finder _texture() => find.byType(FilmGraphTitleTexture);

dynamic _painter(WidgetTester tester) => tester
    .widget<CustomPaint>(
      find.descendant(of: _texture(), matching: find.byType(CustomPaint)),
    )
    .painter;

ui.Image _imageOf(WidgetTester tester) => _painter(tester).image as ui.Image;

void main() {
  testWidgets('标题纹理与文本排版的位置和尺寸一致', (tester) async {
    tester.view.physicalSize = const Size(600, 400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final theme = AppTheme.dark();
    for (final (title, year) in [
      (_title, _year as int?),
      ('短标题', null),
      (_longTitle, _year),
    ]) {
      await tester.pumpWidget(
        _app(
          Stack(
            children: [
              Positioned(left: 0, top: 0, child: _textCard(theme, title, year)),
              Positioned(
                left: 200,
                top: 0,
                child: _textureCard(theme, title, year),
              ),
            ],
          ),
        ),
      );
      final text = tester.getRect(
        find
            .descendant(
              of: find.byType(Column),
              matching: find.byType(RichText),
            )
            .last,
      );
      // Column 的尺寸即文字块尺寸，纹理位置按底部对齐后应与其重合。
      final column = tester.getRect(find.byType(Column));
      final texture = tester.getRect(_texture());
      expect(
        texture.height - FilmGraphTitleTexture.padding * 2,
        closeTo(column.height, .01),
        reason: '标题块高度一致：$title',
      );
      expect(
        texture.width - FilmGraphTitleTexture.padding * 2,
        closeTo(column.width, .01),
        reason: '标题块宽度一致：$title',
      );
      expect(
        texture.topLeft -
            const Offset(200, 0) +
            const Offset(
              FilmGraphTitleTexture.padding,
              FilmGraphTitleTexture.padding,
            ),
        offsetMoreOrLessEquals(column.topLeft, epsilon: .01),
        reason: '标题块左上角一致：$title',
      );
      expect(
        text.bottom,
        closeTo(texture.bottom - FilmGraphTitleTexture.padding, 1),
        reason: '末行贴底一致：$title',
      );
    }
  });

  testWidgets('平移和父级重建不会重新生成标题纹理', (tester) async {
    tester.view.physicalSize = const Size(600, 400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final theme = AppTheme.dark();
    Widget scene(double dx) => _app(
      Stack(
        children: [
          Positioned(
            left: 40,
            top: 40,
            child: Transform.translate(
              offset: Offset(dx, dx),
              child: _textureCard(theme, _title, _year),
            ),
          ),
        ],
      ),
    );
    await tester.pumpWidget(scene(0));
    final first = _imageOf(tester);
    expect(first.debugDisposed, isFalse);
    for (var step = 1; step <= 8; step++) {
      await tester.pumpWidget(scene(step * .37));
      expect(identical(_imageOf(tester), first), isTrue, reason: '平移不应重生成纹理');
    }
    expect(first.debugDisposed, isFalse);
  });

  testWidgets('标题或样式变化时重新生成并释放旧纹理', (tester) async {
    tester.view.physicalSize = const Size(600, 400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final theme = AppTheme.dark();
    await tester.pumpWidget(_app(_textureCard(theme, _title, _year)));
    final first = _imageOf(tester);
    await tester.pumpWidget(_app(_textureCard(theme, '换了标题', _year)));
    final second = _imageOf(tester);
    expect(identical(second, first), isFalse);
    expect(first.debugDisposed, isTrue, reason: '旧纹理被释放');
    expect(second.debugDisposed, isFalse);
    await tester.pumpWidget(const SizedBox.shrink());
    expect(second.debugDisposed, isTrue, reason: '卸载后释放纹理');
  });

  testWidgets('标题纹理仍向截图输出可见文字', (tester) async {
    tester.view.physicalSize = const Size(600, 400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final theme = AppTheme.dark();
    final key = GlobalKey();
    await tester.pumpWidget(
      _app(
        RepaintBoundary(
          key: key,
          child: SizedBox(
            width: 144,
            height: 216,
            child: ColoredBox(
              color: Colors.black,
              child: _textureCard(theme, _title, _year),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    final boundary =
        key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
    final image = (await tester.runAsync(() => boundary.toImage()))!;
    final bytes = (await tester.runAsync(
      () => image.toByteData(format: ui.ImageByteFormat.rawRgba),
    ))!;
    final raw = bytes.buffer.asUint8List();
    var lit = 0;
    for (var index = 0; index < raw.length; index += 4) {
      if (raw[index] > 120) lit++;
    }
    expect(lit, greaterThan(200), reason: '标题与年份绘制在纹理上');
    image.dispose();
  });

  testWidgets('标题压暗交叉淡入不产生整块底色', (tester) async {
    tester.view.physicalSize = const Size(600, 400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final theme = AppTheme.dark();
    final key = GlobalKey();
    await tester.pumpWidget(
      _app(
        RepaintBoundary(
          key: key,
          child: ColoredBox(
            color: Colors.red,
            child: _textureCard(theme, _title, _year, dim: .21),
          ),
        ),
      ),
    );
    await tester.pump();
    final cardRect = tester.getRect(find.byKey(key));
    final textureRect = tester.getRect(find.byType(FilmGraphTitleTexture));
    final boundary =
        key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
    final image = (await tester.runAsync(() => boundary.toImage()))!;
    final bytes = (await tester.runAsync(
      () => image.toByteData(format: ui.ImageByteFormat.rawRgba),
    ))!;
    final raw = bytes.buffer.asUint8List();
    final x = (textureRect.left - cardRect.left + 1).floor();
    final y = (textureRect.top - cardRect.top + 1).floor();
    final index = (y * image.width + x) * 4;
    expect(raw[index], greaterThan(180), reason: '透明边距仍露出红色底');
    expect(raw[index + 1], lessThan(100));
    expect(raw[index + 2], lessThan(100));
  });

  test('单画布标题解析按逻辑宽度生成并可释放', () {
    final cache = FilmGraphTitleTextureCache();
    addTearDown(cache.clear);
    final resolved = cache.resolveTitle(
      title: 'Wall title',
      year: 2026,
      titleStyle: const TextStyle(fontSize: 14, color: Colors.white),
      yearStyle: const TextStyle(fontSize: 10, color: Colors.white70),
      width: 140,
      density: 1.8,
      maxLines: 2,
      scaler: TextScaler.noScaling,
      direction: TextDirection.ltr,
    );
    expect(resolved.size.width, 140);
    expect(resolved.size.height, greaterThan(0));
    expect(resolved.image.width, greaterThanOrEqualTo(252));
    expect(cache.entryCount, 1);
    cache.releaseTitle(resolved.key);
    cache.releaseTitle(resolved.key);
    expect(cache.entryCount, 1);
  });

  testWidgets('标题纹理缓存跨卡片卸载复用，不重新生成', (tester) async {
    tester.view.physicalSize = const Size(600, 400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final theme = AppTheme.dark();
    final cache = FilmGraphTitleTextureCache();
    addTearDown(cache.clear);

    await tester.pumpWidget(
      _app(_textureCard(theme, _title, _year, cache: cache)),
    );
    final first = _imageOf(tester);
    final creations = cache.creations;
    expect(creations, 1);
    expect(cache.entryCount, 1);

    await tester.pumpWidget(_app(const SizedBox.shrink()));
    expect(first.debugDisposed, isTrue, reason: '组件释放持有的 clone');
    expect(cache.entryCount, 1, reason: '缓存保留未引用的纹理');

    await tester.pumpWidget(
      _app(_textureCard(theme, _title, _year, cache: cache)),
    );
    final second = _imageOf(tester);
    expect(cache.creations, creations, reason: '同标题直接复用缓存');
    expect(identical(second, first), isFalse);
    expect(second.debugDisposed, isFalse);

    await tester.pumpWidget(_app(const SizedBox.shrink()));
    expect(second.debugDisposed, isTrue);
  });

  testWidgets('标题纹理缓存不淘汰仍在显示的纹理', (tester) async {
    tester.view.physicalSize = const Size(600, 400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final theme = AppTheme.dark();
    final cache = FilmGraphTitleTextureCache(maxEntries: 1);
    addTearDown(cache.clear);

    await tester.pumpWidget(
      _app(
        Stack(
          children: [
            Positioned(
              left: 0,
              top: 0,
              child: _textureCard(theme, _title, _year, cache: cache),
            ),
            Positioned(
              left: 200,
              top: 0,
              child: _textureCard(theme, '另一部作品', _year, cache: cache),
            ),
          ],
        ),
      ),
    );
    expect(cache.creations, 2);
    expect(cache.entryCount, 2, reason: '两份都在使用，不能按数量淘汰');

    await tester.pumpWidget(_app(const SizedBox.shrink()));
    expect(cache.entryCount, 1, reason: '卸载后只保留容量内的一条');
  });

  testWidgets('标题纹理缓存在容量内保留旧条目', (tester) async {
    tester.view.physicalSize = const Size(600, 400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final theme = AppTheme.dark();
    final cache = FilmGraphTitleTextureCache(maxEntries: 2);
    addTearDown(cache.clear);

    await tester.pumpWidget(
      _app(_textureCard(theme, _title, _year, cache: cache)),
    );
    await tester.pumpWidget(
      _app(_textureCard(theme, '另一部作品', _year, cache: cache)),
    );
    expect(cache.entryCount, 2);
    await tester.pumpWidget(_app(const SizedBox.shrink()));
    expect(cache.entryCount, 2, reason: '容量内保留已生成纹理');
  });
}
