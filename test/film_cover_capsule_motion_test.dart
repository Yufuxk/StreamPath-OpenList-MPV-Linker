import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:streampath/presentation/widgets/film_artwork.dart';

/// 底色只写红色通道，文字只写绿色通道：
/// 红+绿 的重心是胶囊本体，绿色重心是文字，两者之差即“文字相对底色的抖动”。
void main() {
  // 全屏时卡片落在整数像素；窗口模式下栏宽与 16:9 高度带来小数坐标。
  const layouts = {
    '全屏整数坐标': Rect.fromLTWH(24, 60, 300, 168),
    '窗口小数坐标': Rect.fromLTWH(24.4, 60.7, 287.33, 161.62),
    '窄窗口小数坐标': Rect.fromLTWH(346.25, 54.75, 241.6, 135.9),
  };
  for (final dpr in [1.0, 1.25, 1.5, 2.0]) {
    for (final layout in layouts.entries) {
      testWidgets('封面胶囊悬停时文字与底色同步移动：${layout.key} @$dpr', (tester) async {
        tester.view.physicalSize = Size(660 * dpr, 400 * dpr);
        tester.view.devicePixelRatio = dpr;
        addTearDown(tester.view.reset);
        await tester.runAsync(() async {
          final bytes = await File(
            'C:/Windows/Fonts/segoeui.ttf',
          ).readAsBytes();
          await (FontLoader(
            'CapsuleText',
          )..addFont(Future.value(ByteData.sublistView(bytes)))).load();
        });
        final boundary = GlobalKey(), capsule = GlobalKey();
        Future<void> frame(bool hovered) => tester.pumpWidget(
          MaterialApp(
            home: RepaintBoundary(
              key: boundary,
              child: ColoredBox(
                color: Colors.black,
                child: Stack(
                  children: [
                    Positioned.fromRect(
                      rect: layout.value,
                      child: FilmPosterHover(
                        hovered: hovered,
                        child: FilmPosterHoverSurface(
                          showBorder: false,
                          child: Stack(
                            fit: StackFit.expand,
                            children: [
                              const ColoredBox(color: Colors.black),
                              PositionedDirectional(
                                top: 8,
                                start: 8,
                                child: FilmPosterHoverAttachment(
                                  child: Container(
                                    key: capsule,
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 9,
                                      vertical: 3,
                                    ),
                                    color: const Color(0xFFFF0000),
                                    child: const Text(
                                      '1920 × 1080',
                                      style: TextStyle(
                                        fontFamily: 'CapsuleText',
                                        fontSize: 12,
                                        height: 1.5,
                                        color: Color(0xFF00FF00),
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
        await frame(false);
        final relative = <Offset>[], error = <Offset>[];
        final clarity = <double>[];
        // 第一帧为静止画面，作为后续轨迹的基准。
        for (final hovered in [false, true, false, true]) {
          await frame(hovered);
          for (var i = 0; i < (relative.isEmpty ? 1 : 14); i++) {
            await tester.pump(const Duration(milliseconds: 16));
            final outer =
                boundary.currentContext!.findRenderObject()!
                    as RenderRepaintBoundary;
            final box =
                capsule.currentContext!.findRenderObject()! as RenderBox;
            final rect = MatrixUtils.transformRect(
              box.getTransformTo(outer),
              Offset.zero & box.size,
            );
            final (bytes, width, height) = (await tester.runAsync(() async {
              final image = await outer.toImage(pixelRatio: dpr);
              final data = await image.toByteData(
                format: ui.ImageByteFormat.rawRgba,
              );
              final result = (data!, image.width, image.height);
              image.dispose();
              return result;
            }))!;
            var body = Offset.zero, text = Offset.zero;
            var bodyWeight = 0.0, textWeight = 0.0, contrast = 0.0;
            for (
              var y = math.max(0, (rect.top * dpr).floor() - 3);
              y < math.min(height, (rect.bottom * dpr).ceil() + 3);
              y++
            ) {
              for (
                var x = math.max(0, (rect.left * dpr).floor() - 3);
                x < math.min(width, (rect.right * dpr).ceil() + 3);
                x++
              ) {
                final at = (y * width + x) * 4;
                final green = bytes.getUint8(at + 1).toDouble();
                final all = green + bytes.getUint8(at);
                final position = Offset(x + .5, y + .5);
                body += position * all;
                bodyWeight += all;
                text += position * green;
                textWeight += green;
                // 文字上下边缘的反差，发虚时明显下降。
                contrast += math.pow(
                  green - bytes.getUint8(at + 1 - width * 4),
                  2,
                );
              }
            }
            clarity.add(contrast);
            body /= bodyWeight;
            relative.add(text / textWeight - body);
            error.add(body - rect.center * dpr);
          }
        }
        double spread(Iterable<double> values) =>
            values.reduce(math.max) - values.reduce(math.min);
        final jitterX = spread(relative.map((o) => o.dx));
        final jitterY = spread(relative.map((o) => o.dy));
        // 相邻两帧的突跳比总幅度更接近肉眼看到的“抖”。
        var step = 0.0;
        for (var i = 1; i < relative.length; i++) {
          step = math.max(step, (relative[i] - relative[i - 1]).distance);
        }
        final sharpest = clarity.first;
        final softest = clarity.reduce(math.min) / sharpest;
        final drift = error
            .map((o) => (o - error.first).distance)
            .reduce(math.max);
        debugPrint(
          'CAPSULE ${layout.key} dpr=$dpr 文字相对底色 x=${jitterX.toStringAsFixed(3)}px '
          'y=${jitterY.toStringAsFixed(3)}px 相邻帧突跳=${step.toStringAsFixed(3)}px '
          '偏离理论轨迹=${drift.toStringAsFixed(3)}px '
          '最低清晰度=${softest.toStringAsFixed(2)} 末帧=${(clarity.last / sharpest).toStringAsFixed(2)}',
        );
        // 纯饱和的测试色会截掉锐化过冲，重心因此有约 0.15 像素的测量偏差；
        // 旧写法在同样条件下为 0.44～0.64 像素。
        expect(jitterX, lessThan(.25));
        expect(jitterY, lessThan(.25));
        // 1:1 位图停在半个像素时只剩约 0.3，位移途中不能再发虚。
        expect(softest, greaterThan(.5));
        expect(clarity.last / sharpest, greaterThan(.95));
        // 终点对齐到整数像素，每个方向最多半个像素。
        expect(drift, lessThan(.75));
        expect(tester.takeException(), isNull);
      }, skip: !Platform.isWindows);
    }
  }
}
