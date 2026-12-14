import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:streampath/data/local/film_catalog_store.dart';
import 'package:streampath/data/local/tmdb_credential_store.dart';
import 'package:streampath/data/models/film_catalog_item.dart';
import 'package:streampath/data/models/media_source.dart';
import 'package:streampath/domain/services/film_catalog_image_cache.dart';
import 'package:streampath/domain/services/tmdb_metadata_service.dart';
import 'package:streampath/presentation/controllers/film_catalog_controller.dart';
import 'package:streampath/presentation/pages/film_relation_canvas_page.dart';
import 'package:streampath/presentation/state/app_state.dart';
import 'package:streampath/presentation/theme/app_theme.dart';
import 'package:streampath/presentation/widgets/film_artwork.dart';

import 'helpers/pump_until.dart';

/// 作品脉络画布的变暗遮罩必须覆盖海报表面的边缘描边与封面的抗锯齿边缘，
/// 选中的封面在鼠标移出后仍保持悬停态。
void main() {
  setUpAll(sqfliteFfiInit);

  // DPR 1.25 让画布卡片落在分数设备像素上，覆盖亚像素相位下的遮罩覆盖。
  for (final dpr in <double>[1.0, 1.25]) {
    testWidgets('变暗遮罩覆盖边缘与角部、选中封面保持悬停态（DPR $dpr）', (tester) async {
      tester.view.physicalSize = Size(1600 * dpr, 1000 * dpr);
      tester.view.devicePixelRatio = dpr;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final fixture = (await tester.runAsync(() async {
        final temp = await Directory.systemTemp.createTemp('canvas_mask_');
        // 亮色合成海报：变暗后最外 1px 若未被遮罩完整覆盖会明显偏亮。
        final recorder = ui.PictureRecorder();
        Canvas(recorder).drawColor(const Color(0xFFC8C8C8), BlendMode.src);
        final picture = recorder.endRecording();
        final poster = await picture.toImage(342, 513);
        picture.dispose();
        final png = await poster.toByteData(format: ui.ImageByteFormat.png);
        poster.dispose();
        final images = Directory(p.join(temp.path, 'images'));
        await images.create(recursive: true);
        await File(
          p.join(
            images.path,
            '${FilmCatalogImageCache.cacheKey('/diag.png', 'w342')}.img',
          ),
        ).writeAsBytes(png!.buffer.asUint8List());
        final store = await FilmCatalogStore.open(
          p.join(temp.path, 'catalog.db'),
        );
        final rootId = await store.addRoot(
          sourceId: 'local:mask',
          kind: MediaSourceKind.local,
          path: 'Movies',
          type: FilmMediaType.movie,
          name: 'Movies',
        );
        final root = (await store.root(rootId))!;
        final generation = await store.beginScan(rootId);
        await store.stage(root, generation, [
          for (final name in ['a.mkv', 'b.mkv', 'c.mkv'])
            FilmScanEntry(
              path: 'Movies/$name',
              parentPath: 'Movies',
              name: name,
              mediaKind: 'video',
            ),
        ]);
        await store.commitScan(rootId, generation, cancelled: () => false);
        final resources = await store.resources(rootId: rootId);
        FilmWork work(String title) => FilmWork(
          type: FilmMediaType.movie,
          tmdbId: title.hashCode & 0x7fffffff,
          title: title,
          originalTitle: title,
          overview: '',
          language: 'zh-CN',
          year: 2001,
          posterPath: '/diag.png',
        );
        await store.bind([
          resources.firstWhere((r) => r.name == 'a.mkv'),
        ], work('作品甲'));
        await store.bind([
          resources.firstWhere((r) => r.name == 'b.mkv'),
        ], work('作品乙'));
        await store.bind([
          resources.firstWhere((r) => r.name == 'c.mkv'),
        ], work('作品丙'));
        final works = await store.works(
          type: null,
          sourceIds: {'local:mask'},
          limit: -1,
        );
        final collectionId = await store.createCollection('测试合集');
        for (final title in ['作品甲', '作品乙']) {
          await store.addCollectionMember(
            collectionId,
            works.firstWhere((work) => work.title == title).id,
          );
        }
        final tmdb = TmdbMetadataService(credentials: _NoCredentials());
        final catalog = FilmCatalogController(
          store: store,
          tmdb: tmdb,
          images: FilmCatalogImageCache(
            images,
            tmdb,
          ),
          sourceFor: (_) =>
              throw const FilmCatalogException('sourceUnavailable'),
        );
        await catalog.images.cached('/diag.png', 'w342');
        return (temp, catalog);
      }))!;
      final (temp, catalog) = fixture;
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.runAsync(() async {
          await catalog.close();
          await temp.delete(recursive: true);
        });
      });

      final boundary = GlobalKey();
      await tester.pumpWidget(
        MultiProvider(
          providers: [Provider<AppState?>.value(value: null)],
          child: MaterialApp(
            theme: AppTheme.dark(),
            home: RepaintBoundary(
              key: boundary,
              child: FilmRelationCanvasPage(
                catalog: catalog,
                sidebarInset: 0,
                onOpenItem: (_) async {},
              ),
            ),
          ),
        ),
      );
      await pumpUntil(
        tester,
        () => find.text('作品甲').evaluate().isNotEmpty,
        reason: '目录库作品应挂载到画布',
      );
      await pumpUntil(
        tester,
        () {
          final images = find.byType(RawImage).evaluate();
          return images.isNotEmpty &&
              tester
                      .widget<RawImage>(
                        find.byType(RawImage).first,
                      )
                      .image !=
                  null;
        },
        reason: '封面应完成解码',
      );
      await settle(tester);

      Finder cardOf(String title) => find.ancestor(
        of: find.text(title),
        matching: find.byType(FilmPosterHover),
      );
      Finder surfaceOf(String title) => find.descendant(
        of: cardOf(title),
        matching: find.byType(FilmPosterHoverSurface),
      );

      // 选中「作品甲」后，「作品丙」不在同系列，进入变暗态。
      await tester.tap(cardOf('作品甲'));
      await settle(tester);

      final dimmed = tester.getRect(surfaceOf('作品丙'));
      final origin = tester.getTopLeft(find.byKey(boundary));
      final pixels = (await tester.runAsync(() async {
        final outer =
            boundary.currentContext!.findRenderObject()
                as RenderRepaintBoundary;
        final image = await outer.toImage(pixelRatio: dpr);
        final bytes = await image.toByteData(
          format: ui.ImageByteFormat.rawRgba,
        );
        final (width, height) = (image.width, image.height);
        image.dispose();
        return (bytes!, width, height);
      }))!;
      double lum(int x, int y) {
        final offset = (y * pixels.$2 + x) * 4;
        return .299 * pixels.$1.getUint8(offset) +
            .587 * pixels.$1.getUint8(offset + 1) +
            .114 * pixels.$1.getUint8(offset + 2);
      }

      int px(double logical) => logical.round();
      final left = px((dimmed.left - origin.dx) * dpr);
      final right = px((dimmed.right - origin.dx) * dpr) - 1;
      final top = px((dimmed.top - origin.dy) * dpr);
      final bottom = px((dimmed.bottom - origin.dy) * dpr) - 1;
      final midY = ((top + bottom) / 2).round();
      final midX = ((left + right) / 2).round();
      final interior =
          [lum(left + 4, midY), lum(right - 4, midY), lum(midX, top + 4)]
              .reduce((a, b) => a + b) /
          3;
      // 遮罩需把最外 1px 与角部抗锯齿像素一并压暗；修复前这两处比内部亮 20 以上。
      final samples = <(String, double)>[
        ('left', lum(left, midY)),
        ('right', lum(right, midY)),
        ('top', lum(midX, top)),
        ('bottom', lum(midX, bottom)),
        for (final corner in [
          (left, top),
          (right, top),
          (left, bottom),
          (right, bottom),
        ])
          (
            'corner ${corner.$1},${corner.$2}',
            [
              for (var d = 0; d <= 2; d++)
                lum(
                  (corner.$1 + (corner.$1 == left ? d : -d)).clamp(0, 1 << 30),
                  (corner.$2 + (corner.$2 == top ? d : -d)).clamp(0, 1 << 30),
                ),
            ].reduce((a, b) => a > b ? a : b),
          ),
      ];
      for (final sample in samples) {
        expect(
          sample.$2,
          lessThanOrEqualTo(interior + 8),
          reason: '${sample.$1} 边缘不应残留描边亮线或角部高光（内部 $interior）',
        );
      }

      // 选中封面必须锁定悬停态，鼠标移出后仍保持放大。
      expect(tester.widget<FilmPosterHover>(cardOf('作品甲')).hold, isTrue);
      expect(tester.widget<FilmPosterHover>(cardOf('作品丙')).hold, isFalse);
      final gesture = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await gesture.addPointer(location: Offset.zero);
      addTearDown(gesture.removePointer);
      await gesture.moveTo(const Offset(20, 20));
      await settle(tester);
      expect(
        _hoverScale(tester, surfaceOf('作品甲')),
        closeTo(AppTheme.posterHoverScale, .001),
        reason: '选中封面鼠标移出后仍保持悬停放大',
      );
      expect(
        _hoverScale(tester, surfaceOf('作品丙')),
        closeTo(1, .001),
        reason: '未选中且未悬浮的封面不应放大',
      );
      // 悬浮变暗封面：遮罩需继续覆盖放大后的边缘与角部。
      await gesture.moveTo(tester.getCenter(cardOf('作品丙')));
      await settle(tester);
      expect(
        _hoverScale(tester, surfaceOf('作品丙')),
        closeTo(AppTheme.posterHoverScale, .001),
        reason: '鼠标悬浮的封面应放大',
      );
      final dimmedHover = tester.getRect(surfaceOf('作品丙'));
      final hoverLeft = px((dimmedHover.left - origin.dx) * dpr) + 1;
      final hoverTop = px((dimmedHover.top - origin.dy) * dpr) + 1;
      expect(
        lum(hoverLeft, hoverTop),
        lessThanOrEqualTo(interior + 8),
        reason: '悬浮放大后的变暗封面角部同样不应出现高光',
      );

      // 取消选中后收回。
      await tester.tapAt(const Offset(40, 400));
      await settle(tester);
      expect(tester.widget<FilmPosterHover>(cardOf('作品甲')).hold, isFalse);
      expect(_hoverScale(tester, surfaceOf('作品甲')), closeTo(1, .001));
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }
}

double _hoverScale(WidgetTester tester, Finder surface) {
  final transform = find.descendant(
    of: surface,
    matching: find.byWidgetPredicate(
      (widget) => widget is Transform && !widget.transformHitTests,
    ),
  );
  final render = tester.renderObject<RenderTransform>(transform);
  expect(render.needsCompositing, isFalse);
  return tester.widget<Transform>(transform).transform.getMaxScaleOnAxis();
}

Future<void> settle(WidgetTester tester) async {
  for (var i = 0; i < 24; i++) {
    await tester.pump(const Duration(milliseconds: 32));
  }
}

class _NoCredentials extends TmdbCredentialStore {
  @override
  Future<String?> read() async => null;
}
