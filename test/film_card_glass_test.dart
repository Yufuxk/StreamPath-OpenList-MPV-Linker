import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:streampath/presentation/theme/app_theme.dart';
import 'package:streampath/presentation/widgets/film_card_glass.dart';
import 'package:streampath/presentation/widgets/skeleton_scope.dart';

void main() {
  testWidgets('卡片骨架在等待和退场期间保持可透光的背景模糊', (tester) async {
    final boundary = GlobalKey();
    final reveal = ValueNotifier(1.0);
    final entering = ValueNotifier(false);
    addTearDown(reveal.dispose);
    addTearDown(entering.dispose);
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.dark(glass: true),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(disableAnimations: true),
          child: child!,
        ),
        home: Scaffold(
          body: Align(
            alignment: Alignment.topLeft,
            child: RepaintBoundary(
              key: boundary,
              child: SizedBox(
                width: 240,
                height: 180,
                child: Stack(
                  children: [
                    Positioned.fill(
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          for (var i = 0; i < 20; i++)
                            Expanded(
                              child: ColoredBox(
                                color: i < 10
                                    ? (i.isEven
                                          ? Colors.black
                                          : const Color(0xFF404040))
                                    : (i.isEven
                                          ? Colors.white
                                          : const Color(0xFFBFBFBF)),
                              ),
                            ),
                        ],
                      ),
                    ),
                    Positioned(
                      left: 32,
                      right: 32,
                      top: 28,
                      bottom: 28,
                      child: ValueListenableBuilder<bool>(
                        valueListenable: entering,
                        builder: (_, opening, child) => opening
                            ? SkeletonScope(ready: false, child: child!)
                            : child!,
                        child: ValueListenableBuilder<double>(
                          valueListenable: reveal,
                          builder: (_, progress, child) => SkeletonRegion(
                            localReveal: AlwaysStoppedAnimation(progress),
                            separateSurface: true,
                            child: child!,
                          ),
                          child: const FilmCardGlass(child: SizedBox.expand()),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );

    Future<List<int>> sample(double progress, {bool opening = false}) async {
      entering.value = opening;
      reveal.value = progress;
      await tester.pump();
      return (await tester.runAsync(() async {
        final renderObject =
            boundary.currentContext!.findRenderObject()!
                as RenderRepaintBoundary;
        final image = await renderObject.toImage();
        final pixels = (await image.toByteData(
          format: ui.ImageByteFormat.rawRgba,
        ))!;
        final values = pixels.buffer.asUint8List();
        image.dispose();
        return values;
      }))!;
    }

    final entrance = await sample(1, opening: true);
    final switching = await sample(0);
    expect(switching, entrance);
    List<int> row(List<int> rgba) => [
      for (var x = 60; x < 180; x++) rgba[(240 * 90 + x) * 4],
    ];
    final placeholder = row(switching);
    expect(placeholder[105] - placeholder[10], greaterThan(45));
    expect((placeholder[10] - placeholder[22]).abs(), lessThan(8));
    final filter = find.byType(BackdropFilter);
    final filterState = tester.renderObject(filter);
    final covered = row(await sample(SkeletonRegion.localPrepaintProgress));
    double meanDifference(List<int> before, List<int> after) =>
        [
          for (var i = 0; i < before.length; i++) (before[i] - after[i]).abs(),
        ].reduce((sum, value) => sum + value) /
        before.length;
    expect(meanDifference(covered, placeholder), lessThan(2));
    final fading = row(await sample(.8));
    expect(
      find.ancestor(of: filter, matching: find.bySubtype<Opacity>()),
      findsNothing,
    );
    final visible = row(await sample(1));
    expect(meanDifference(visible, fading), lessThan(3));
    expect(tester.renderObject(filter), same(filterState));
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
