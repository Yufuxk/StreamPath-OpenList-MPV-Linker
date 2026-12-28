import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:streampath/presentation/theme/app_theme.dart';
import 'package:streampath/presentation/widgets/film_detail_buttons.dart';
import 'package:streampath/presentation/widgets/film_detail_dropdown.dart';
import 'package:streampath/presentation/widgets/sp_icons.dart';
import 'package:streampath/presentation/widgets/sp_menu.dart';

void main() {
  Future<List<String?>> pump(
    WidgetTester tester, {
    FilmDetailDropdownShape shape = FilmDetailDropdownShape.pill,
    ThemeData? theme,
    Color background = Colors.white,
  }) async {
    final changes = <String?>[];
    var value = '';
    await tester.pumpWidget(
      MaterialApp(
        theme: theme ?? AppTheme.dark(glass: true),
        home: Scaffold(
          backgroundColor: background,
          body: Align(
            alignment: Alignment.topRight,
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: StatefulBuilder(
                builder: (context, setState) => FilmDetailDropdown<String>(
                  label: '特典分类',
                  value: value,
                  shape: shape,
                  options: const [
                    FilmDetailDropdownOption(
                      value: '',
                      label: '全部特典',
                      count: 29,
                    ),
                    FilmDetailDropdownOption(
                      value: 'ncop',
                      label: 'NCOP',
                      count: 8,
                    ),
                  ],
                  onChanged: (next) => setState(() {
                    changes.add(next);
                    value = next!;
                  }),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    return changes;
  }

  final dropdown = find.byType(FilmDetailDropdown<String>);
  final menu = find.byType(SPMenuSurface);

  for (final (shape, height) in [
    (FilmDetailDropdownShape.pill, 36.0),
    (FilmDetailDropdownShape.action, 44.0),
  ]) {
    testWidgets('$shape 高度对齐相邻控件，菜单与字段等宽且留出间距', (tester) async {
      await pump(tester, shape: shape);
      final field = tester.getRect(dropdown);
      expect(field.height, height);
      await tester.tap(dropdown);
      await tester.pumpAndSettle();
      final panel = tester.getRect(menu);
      expect(panel.top, closeTo(field.bottom + 6, .5));
      expect(panel.left, closeTo(field.left, .5));
      expect(panel.right, closeTo(field.right, .5));
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('鼠标选择后回调并更新显示，不残留焦点', (tester) async {
    final changes = await pump(tester);
    expect(find.text('全部特典 (29)'), findsOneWidget);
    await tester.tap(dropdown);
    await tester.pumpAndSettle();
    await tester.tap(find.text('NCOP'));
    await tester.pumpAndSettle();
    expect(changes, ['ncop']);
    expect(find.text('NCOP (8)'), findsOneWidget);
    expect(menu, findsNothing);
    final field = tester.widget<SPDropdownButtonFormField<String>>(
      find.byType(SPDropdownButtonFormField<String>),
    );
    expect(field.focusNode!.hasFocus, isFalse);
  });

  testWidgets('标签居左、当前值靠右贴近箭头且纵向居中', (tester) async {
    for (final shape in FilmDetailDropdownShape.values) {
      await pump(tester, shape: shape);
      await tester.pumpAndSettle();
      final field = tester.getRect(dropdown);
      final label = tester.getRect(find.text('特典分类'));
      final value = tester.getRect(find.text('全部特典 (29)'));
      final arrow = tester.getRect(find.byIcon(SPIcons.chevronDown));
      final valueText = tester.widget<Text>(find.text('全部特典 (29)'));
      expect(label.center.dy, closeTo(field.center.dy, .01));
      expect(value.center.dy, closeTo(field.center.dy, .01));
      expect(
        label.left,
        closeTo(
          field.left + (shape == FilmDetailDropdownShape.pill ? 14 : 16),
          .01,
        ),
      );
      expect(value.left, closeTo(label.right + 10, .01));
      expect(value.right, closeTo(arrow.left - 8, .01));
      expect(valueText.textAlign, TextAlign.end);
    }
  });

  testWidgets('特典胶囊保留磨砂材质并在圆角裁剪外绘制描边', (tester) async {
    await pump(tester);
    expect(
      find.descendant(of: dropdown, matching: find.byType(BackdropFilter)),
      findsOneWidget,
    );
    final clip = find.descendant(
      of: dropdown,
      matching: find.byType(ClipRRect),
    );
    final borderLayer = tester.widget<AnimatedContainer>(
      find.descendant(
        of: dropdown,
        matching: find.byWidgetPredicate(
          (widget) =>
              widget is AnimatedContainer &&
              (widget.decoration as BoxDecoration?)?.border != null,
        ),
      ),
    );
    final pillFill = tester.widget<AnimatedContainer>(
      find.descendant(of: clip, matching: find.byType(AnimatedContainer)),
    );
    expect(
      (pillFill.decoration! as BoxDecoration).color,
      Colors.black.withValues(alpha: .6),
    );
    expect(tester.widget<ClipRRect>(clip).borderRadius, AppTheme.pillRadius);
    final foreground = borderLayer.decoration! as BoxDecoration;
    expect(foreground.borderRadius, AppTheme.pillRadius);
    final border = foreground.border! as Border;
    expect(border.top.color, Colors.white.withValues(alpha: .15));
    expect(border.top.width, 1);

    await pump(tester, shape: FilmDetailDropdownShape.action);
    await tester.pumpAndSettle();
    final actionFilters = tester.widgetList<BackdropFilter>(
      find.descendant(of: dropdown, matching: find.byType(BackdropFilter)),
    );
    expect(actionFilters, hasLength(1));
    expect(actionFilters.single.enabled, isFalse);
    final actionSurface = tester.widget<FilmDetailActionSurface>(
      find.descendant(
        of: dropdown,
        matching: find.byType(FilmDetailActionSurface),
      ),
    );
    expect(actionSurface.blur, isFalse);
    final actionFill = tester.widget<AnimatedContainer>(
      find.descendant(
        of: find.byType(FilmDetailActionSurface),
        matching: find.byType(AnimatedContainer),
      ),
    );
    final scheme = Theme.of(tester.element(dropdown)).colorScheme;
    expect(
      (actionFill.decoration! as BoxDecoration).color,
      scheme.onSurface.withValues(alpha: .08),
    );
  });

  testWidgets('动作下拉框在骨架渐显末帧不出现材质跳变', (tester) async {
    final boundary = GlobalKey();
    Future<ui.Image> capture(double opacity) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.dark(glass: true),
          home: Scaffold(
            body: RepaintBoundary(
              key: boundary,
              child: SizedBox(
                width: 500,
                height: 140,
                child: Stack(
                  children: [
                    const Positioned.fill(
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          gradient: LinearGradient(
                            colors: [
                              Color(0xFFFFE98A),
                              Color(0xFF8BE9FF),
                              Color(0xFFFFB7E0),
                            ],
                          ),
                        ),
                      ),
                    ),
                    Positioned(
                      left: 40,
                      top: 30,
                      child: Opacity(
                        opacity: opacity,
                        child: FilmDetailDropdown<String>(
                          label: '全剧版本',
                          value: '本地收藏 · Movies',
                          shape: FilmDetailDropdownShape.action,
                          options: const [
                            FilmDetailDropdownOption(
                              value: '本地收藏 · Movies',
                              label: '本地收藏 · Movies',
                            ),
                            FilmDetailDropdownOption(
                              value: 'b',
                              label: 'BluRay',
                            ),
                          ],
                          onChanged: (_) {},
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      return (await tester.runAsync(
        () async =>
            (boundary.currentContext!.findRenderObject()!
                    as RenderRepaintBoundary)
                .toImage(),
      ))!;
    }

    Future<double> meanBrightness(double opacity) async {
      final image = await capture(opacity);
      final field = tester.getRect(find.byType(FilmDetailDropdown<String>));
      final data = (await tester.runAsync(
        () => image.toByteData(format: ui.ImageByteFormat.rawRgba),
      ))!;
      image.dispose();
      var total = 0;
      var count = 0;
      for (var y = field.top.toInt() + 6; y < field.bottom.toInt() - 6; y++) {
        for (var x = field.left.toInt() + 6; x < field.right.toInt() - 6; x++) {
          final offset = (y * 500 + x) * 4;
          total +=
              data.getUint8(offset) +
              data.getUint8(offset + 1) +
              data.getUint8(offset + 2);
          count += 3;
        }
      }
      return total / count;
    }

    final visible = await meanBrightness(1);
    final fading = await meanBrightness(254 / 255);
    expect((visible - fading).abs(), lessThan(2));
  });

  testWidgets('键盘可打开和关闭，关闭后保留焦点', (tester) async {
    await pump(tester);
    final field = tester.widget<SPDropdownButtonFormField<String>>(
      find.byType(SPDropdownButtonFormField<String>),
    );
    field.focusNode!.requestFocus();
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pumpAndSettle();
    expect(menu, findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(menu, findsNothing);
    expect(field.focusNode!.hasFocus, isTrue);
  });

  testWidgets('公共下拉框默认间距保持为零', (tester) async {
    expect(
      SPDropdownButtonFormField<int>(items: const [], onChanged: null).menuGap,
      0,
    );
  });

  testWidgets('禁用的当前项保持显示但不可选择', (tester) async {
    final changes = <String?>[];
    var value = 'available';
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.dark(glass: true),
        home: Scaffold(
          body: StatefulBuilder(
            builder: (context, setState) => FilmDetailDropdown<String>(
              label: '本季版本',
              value: value,
              options: const [
                FilmDetailDropdownOption(
                  value: 'missing',
                  label: '所选版本在本季不可用',
                  enabled: false,
                ),
                FilmDetailDropdownOption(
                  value: 'available',
                  label: 'Available',
                  count: 2,
                ),
              ],
              onChanged: (next) {
                changes.add(next);
                setState(() => value = next!);
              },
            ),
          ),
        ),
      ),
    );
    expect(find.text('Available (2)'), findsOneWidget);
    await tester.tap(find.byType(FilmDetailDropdown<String>));
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<PopupMenuItem<String>>(
            find.ancestor(
              of: find.text('所选版本在本季不可用'),
              matching: find.byType(PopupMenuItem<String>),
            ),
          )
          .enabled,
      isFalse,
    );
    await tester.tap(find.text('所选版本在本季不可用'), warnIfMissed: false);
    await tester.pumpAndSettle();
    expect(changes, isEmpty);
    expect(find.text('Available (2)'), findsOneWidget);
    await tester.tap(find.text('Available'));
    await tester.pumpAndSettle();
    expect(changes, ['available']);
    expect(find.text('Available (2)'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
