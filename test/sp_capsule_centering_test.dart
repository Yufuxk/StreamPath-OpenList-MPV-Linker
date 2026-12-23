import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:streampath/presentation/theme/app_theme.dart';
import 'package:streampath/presentation/widgets/film_artwork.dart';
import 'package:streampath/presentation/widgets/sp_capsule.dart';

/// 量出文字可见部分到胶囊四边的距离，返回（左右之差, 上下之差）的一半，单位物理像素。
Future<Offset> _offCenter(
  WidgetTester tester,
  GlobalKey boundary,
  Rect rect,
) async {
  final dpr = tester.view.devicePixelRatio;
  final (bytes, width) = (await tester.runAsync(() async {
    final image =
        await (boundary.currentContext!.findRenderObject()!
                as RenderRepaintBoundary)
            .toImage(pixelRatio: dpr);
    final data = (await image.toByteData(format: ui.ImageByteFormat.rawRgba))!;
    final result = (data, image.width);
    image.dispose();
    return result;
  }))!;
  // 避开描边与两端圆弧，只在内部找亮色字形。
  final inner = Rect.fromLTRB(
    rect.left * dpr + 6 * dpr,
    rect.top * dpr + 2 * dpr,
    rect.right * dpr - 6 * dpr,
    rect.bottom * dpr - 2 * dpr,
  );
  final rows = <int, double>{}, columns = <int, double>{};
  for (var y = inner.top.round(); y < inner.bottom.round(); y++) {
    for (var x = inner.left.round(); x < inner.right.round(); x++) {
      final value = math.max(0, bytes.getUint8((y * width + x) * 4) - 90) / 165;
      rows[y] = math.max(rows[y] ?? 0, value.toDouble());
      columns[x] = math.max(columns[x] ?? 0, value.toDouble());
    }
  }
  // 边缘行列按覆盖率折算，得到亚像素边界。
  (double, double) bounds(Map<int, double> lines) {
    final used = lines.entries.where((e) => e.value > .12).toList()
      ..sort((a, b) => a.key.compareTo(b.key));
    return (
      used.first.key + 1 - math.min(1, used.first.value),
      used.last.key + math.min(1, used.last.value),
    );
  }

  final (left, right) = bounds(columns);
  final (top, bottom) = bounds(rows);
  return Offset(
    (left + right) / 2 - rect.center.dx * dpr,
    (top + bottom) / 2 - rect.center.dy * dpr,
  );
}

void main() {
  for (final dpr in [1.0, 1.25, 1.5, 2.0]) {
    testWidgets('胶囊文字的可见部分居中 @$dpr', (tester) async {
      tester.view.physicalSize = Size(800 * dpr, 600 * dpr);
      tester.view.devicePixelRatio = dpr;
      addTearDown(tester.view.reset);
      await tester.runAsync(() async {
        for (final (name, file) in [
          ('Segoe UI', 'segoeui.ttf'),
          ('CapsuleCjk', 'msyh.ttc'),
        ]) {
          final bytes = await File('C:/Windows/Fonts/$file').readAsBytes();
          await (FontLoader(
            name,
          )..addFont(Future.value(ByteData.sublistView(bytes)))).load();
        }
      });
      final boundary = GlobalKey();
      const texts = ['1920 × 1080', 'HDR10 · 3840 × 2160', '正在准备播放'];
      final positions = [
        for (final (i, _) in texts.indexed)
          // 窗口模式常见的小数坐标。
          Offset(20.4 + i * 200.33, 30.7 + i * 40.45),
      ];
      final fresh = [for (final _ in texts) GlobalKey()];
      final old = [for (final _ in texts) GlobalKey()];
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.dark(),
          home: RepaintBoundary(
            key: boundary,
            child: Material(
              color: Colors.black,
              child: Stack(
                children: [
                  for (final (i, text) in texts.indexed) ...[
                    Positioned(
                      left: positions[i].dx,
                      top: positions[i].dy,
                      child: FilmPosterHover(
                        child: FilmPosterHoverAttachment(
                          child: SPCapsule(
                            text,
                            key: fresh[i],
                            elevated: i == 2,
                          ),
                        ),
                      ),
                    ),
                    // 修改前的写法，仅输出数值作对比。
                    Positioned(
                      left: positions[i].dx,
                      top: positions[i].dy + 250,
                      child: Container(
                        key: old[i],
                        padding: i == 2
                            ? const EdgeInsets.symmetric(
                                horizontal: 16,
                                vertical: 10,
                              )
                            : const EdgeInsets.symmetric(
                                horizontal: 7,
                                vertical: 3,
                              ),
                        color: const Color(0xFF141821),
                        child: Builder(
                          builder: (context) => Text(
                            text,
                            style: Theme.of(context).textTheme.bodySmall
                                ?.copyWith(color: Colors.white),
                          ),
                        ),
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      );
      for (final (i, text) in texts.indexed) {
        final box = tester.getRect(find.byKey(fresh[i]));
        // 静止时胶囊会对齐到整数像素。
        final snapped = Rect.fromLTWH(
          (box.left * dpr).round() / dpr,
          (box.top * dpr).round() / dpr,
          box.width,
          box.height,
        );
        final now = await _offCenter(tester, boundary, snapped);
        final before = await _offCenter(
          tester,
          boundary,
          tester.getRect(find.byKey(old[i])),
        );
        String f(Offset o) =>
            '横 ${o.dx.toStringAsFixed(2)} 竖 ${o.dy.toStringAsFixed(2)}';
        debugPrint('CENTER @$dpr $text 改前 ${f(before)} → 改后 ${f(now)}');
        expect(now.dy.abs(), lessThanOrEqualTo(.6), reason: text);
        expect(now.dx.abs(), lessThanOrEqualTo(.75 * dpr), reason: text);
      }
    }, skip: !Platform.isWindows);
  }
}
