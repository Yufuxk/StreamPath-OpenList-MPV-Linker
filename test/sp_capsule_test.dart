import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:streampath/presentation/playback/playback_request_notice.dart';
import 'package:streampath/presentation/theme/app_theme.dart';
import 'package:streampath/presentation/widgets/sp_capsule.dart';

double _luminance(int r, int g, int b) =>
    Color.fromARGB(255, r, g, b).computeLuminance();

void main() {
  for (final (name, theme) in [
    ('深色', AppTheme.dark()),
    ('深色玻璃', AppTheme.dark(glass: true)),
    ('浅色', AppTheme.light()),
    ('浅色玻璃', AppTheme.light(glass: true)),
  ]) {
    for (final page in [Colors.white, Colors.black]) {
      testWidgets(
        '播放提示自带底色且文字清楚：$name，背景 ${page == Colors.white ? '白' : '黑'}',
        (tester) async {
          final boundary = GlobalKey();
          await tester.pumpWidget(
            RepaintBoundary(
              key: boundary,
              child: MaterialApp(
                theme: theme,
                home: ColoredBox(
                  color: page,
                  child: Builder(
                    builder: (context) => GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTap: () => showPlaybackRequestNotice(context),
                    ),
                  ),
                ),
              ),
            ),
          );
          await tester.tapAt(const Offset(20, 20));
          await tester.pump();
          final rect = tester.getRect(find.byType(SPCapsule));
          final style = DefaultTextStyle.of(
            tester.element(find.text('正在准备播放…')),
          ).style;
          final pixel = await tester.runAsync(() async {
            final image =
                await (boundary.currentContext!.findRenderObject()!
                        as RenderRepaintBoundary)
                    .toImage();
            final data = (await image.toByteData(
              format: ui.ImageByteFormat.rawRgba,
            ))!;
            // 文字左侧留白处即胶囊叠在页面上的实际底色。
            final at =
                (rect.center.dy.round() * image.width + rect.left.round() + 9) *
                4;
            final result = (
              data.getUint8(at),
              data.getUint8(at + 1),
              data.getUint8(at + 2),
            );
            image.dispose();
            return result;
          });
          final (r, g, b) = pixel!;
          final surface = Color.fromARGB(255, r, g, b);
          final text = Color.alphaBlend(style.color!, surface);
          final light = [text.computeLuminance(), _luminance(r, g, b)]..sort();
          final contrast = (light[1] + .05) / (light[0] + .05);
          debugPrint('CONTRAST $name $page ${contrast.toStringAsFixed(1)}');
          expect(contrast, greaterThan(7));
          await tester.pump(const Duration(seconds: 1));
          expect(find.byType(SPCapsule), findsNothing);
        },
      );
    }
  }

  testWidgets('分隔符只改变亮度，文字内容保持不变', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.dark(),
        home: const Center(child: SPCapsule('OVA / OAD · HDR10 · 1920 × 1080')),
      ),
    );
    expect(find.text('OVA / OAD · HDR10 · 1920 × 1080'), findsOneWidget);
    expect(find.byType(BackdropFilter), findsNothing);
  });
}
