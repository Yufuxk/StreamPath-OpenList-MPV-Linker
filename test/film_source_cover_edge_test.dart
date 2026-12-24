import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:streampath/data/local/media_library_store.dart';
import 'package:streampath/data/local/playback_history_store.dart';
import 'package:streampath/data/local/playback_progress_db.dart';
import 'package:streampath/data/local/stream_path_config_store.dart';
import 'package:streampath/data/models/app_language.dart';
import 'package:streampath/data/models/film_catalog_item.dart';
import 'package:streampath/data/models/media_source.dart';
import 'package:streampath/domain/services/film_catalog_image_cache.dart';
import 'package:streampath/presentation/controllers/film_catalog_controller.dart';
import 'package:streampath/presentation/localization/app_localizations.dart';
import 'package:streampath/presentation/pages/film_library_page.dart';
import 'package:streampath/presentation/state/app_state.dart';
import 'package:streampath/presentation/theme/app_theme.dart';
import 'package:streampath/presentation/widgets/film_artwork.dart';
import 'package:streampath/presentation/widgets/film_shelf.dart';

import 'helpers/shell_test_app_state.dart';

void main() {
  setUpAll(sqfliteFfiInit);

  testWidgets('纯黑来源封面在静止与悬停时不叠加亮色描边', (tester) async {
    const pageSize = Size(1280, 900);
    tester.view.physicalSize = pageSize;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    late Directory temp;
    late ShellTestAppState app;
    late FilmCatalogController catalog;
    late PlaybackProgressService progress;
    await tester.runAsync(() async {
      temp = await Directory.systemTemp.createTemp('film_source_cover_edge_');
      final config = StreamPathConfigStore.forPath(
        p.join(temp.path, 'config.json'),
      );
      progress = await PlaybackProgressService.open(
        inMemoryDatabasePath,
        factory: databaseFactoryFfi,
      );
      app = ShellTestAppState(
        configStore: config,
        playbackHistoryStore: PlaybackHistoryStore.forPath(
          p.join(temp.path, 'history.json'),
        ),
        mediaLibraryStore: MediaLibraryStore.forPath(
          p.join(temp.path, 'records.json'),
        ),
        progressService: progress,
      );
      catalog = await app.getFilmCatalog();

      // 纯黑源图能放大任何叠加在图片上的亮边。
      final recorder = ui.PictureRecorder();
      Canvas(recorder).drawRect(
        const Rect.fromLTWH(0, 0, 560, 336),
        Paint()..color = Colors.black,
      );
      final picture = recorder.endRecording();
      final image = await picture.toImage(560, 336);
      final bytes = (await image.toByteData(
        format: ui.ImageByteFormat.png,
      ))!.buffer.asUint8List();
      image.dispose();
      picture.dispose();
      final blackCover = File(p.join(temp.path, 'black.png'));
      await blackCover.writeAsBytes(bytes);
      await catalog.images.directory.create(recursive: true);
      for (final target in ['w342', 'w780']) {
        await File(
          p.join(
            catalog.images.directory.path,
            '${FilmCatalogImageCache.cacheKey('/black.jpg', target)}.img',
          ),
        ).writeAsBytes(bytes);
      }

      final rootId = await catalog.store.addRoot(
        sourceId: 'local:fixture',
        kind: MediaSourceKind.local,
        path: 'Movies',
        type: FilmMediaType.movie,
        name: 'BLACK SOURCE',
      );
      final generation = await catalog.store.beginScan(rootId);
      await catalog.store
          .stage((await catalog.store.root(rootId))!, generation, const [
            FilmScanEntry(
              path: 'Movies/a.mkv',
              parentPath: 'Movies',
              name: 'a.mkv',
              mediaKind: 'video',
            ),
          ]);
      await catalog.store.commitScan(
        rootId,
        generation,
        cancelled: () => false,
      );
      await catalog.store.bind(
        await catalog.store.resources(),
        const FilmWork(
          type: FilmMediaType.movie,
          tmdbId: 1,
          title: 'Black Artwork',
          originalTitle: 'Black Artwork',
          overview: 'Offline fixture',
          language: 'zh-CN',
          posterPath: '/black.jpg',
          metadata: {'presentation_version': 3},
        ),
      );
      await catalog.refresh();
      catalog.rootCoverFiles[rootId] = blackCover;
    });
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      PaintingBinding.instance.imageCache.clear();
      PaintingBinding.instance.imageCache.clearLiveImages();
      await tester.runAsync(() async {
        await app.closeTestStores();
        app.dispose();
        await progress.close();
        await temp.delete(recursive: true);
      });
    });

    Future<void> settle() async {
      for (var i = 0; i < 25; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)),
        );
        await tester.pump(const Duration(milliseconds: 50));
      }
    }

    final boundaryKey = GlobalKey();
    await tester.pumpWidget(
      ChangeNotifierProvider<AppState>.value(
        value: app,
        child: MaterialApp(
          locale: AppLanguage.simplifiedChinese.locale,
          supportedLocales: AppLanguage.values.map((l) => l.locale),
          localizationsDelegates: const [
            AppLocalizations.delegate,
            GlobalMaterialLocalizations.delegate,
            GlobalWidgetsLocalizations.delegate,
            GlobalCupertinoLocalizations.delegate,
          ],
          theme: AppTheme.dark(),
          home: RepaintBoundary(
            key: boundaryKey,
            child: FilmLibraryPage(onOpenItem: (_) async {}),
          ),
        ),
      ),
    );
    await settle();
    final shelf = find.byWidgetPredicate(
      (w) => w is FilmShelf && w.title == '媒体来源',
    );
    final card = find
        .descendant(of: shelf, matching: find.byType(FilmPosterHover))
        .first;
    await tester.ensureVisible(card);
    await settle();
    final surface = find.descendant(
      of: card,
      matching: find.byType(FilmPosterHoverSurface),
    );
    expect(tester.widget<FilmPosterHoverSurface>(surface).showBorder, isFalse);
    final shade = find.descendant(
      of: card,
      matching: find.byWidgetPredicate(
        (w) => w is CustomPaint && w.painter is FilmEntryGradient,
      ),
    );

    Future<ByteData> capture() async {
      final data = await tester.runAsync(() async {
        final boundary =
            boundaryKey.currentContext!.findRenderObject()!
                as RenderRepaintBoundary;
        final image = await boundary.toImage();
        final result = await image.toByteData(
          format: ui.ImageByteFormat.rawRgba,
        );
        image.dispose();
        return result;
      });
      return data!;
    }

    int red(ByteData pixels, int x, int y) =>
        pixels.getUint8((y * pageSize.width.toInt() + x) * 4);

    final resting = await capture();
    final rect = tester.getRect(card);
    final left = rect.left.toInt(), right = rect.right.toInt() - 1;
    final top = rect.top.toInt(), bottom = rect.bottom.toInt() - 1;
    final midX = rect.center.dx.toInt(), midY = rect.center.dy.toInt();
    for (final (x, y) in [
      (midX, top),
      (midX, bottom),
      (left, midY),
      (right, midY),
    ]) {
      expect(red(resting, x, y), 0, reason: '纯黑来源封面边缘不应出现亮色描边：($x, $y)');
    }

    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: Offset.zero);
    await mouse.moveTo(tester.getCenter(card));
    await tester.pump(const Duration(milliseconds: 220));
    final hovered = await capture();
    final boundaryBox = tester.renderObject<RenderBox>(find.byKey(boundaryKey));
    final shadeBox = tester.renderObject<RenderBox>(shade);
    final painted = MatrixUtils.transformRect(
      shadeBox.getTransformTo(boundaryBox),
      Offset.zero & shadeBox.size,
    );
    final edgeX = painted.left.ceil();
    final edgeY = painted.center.dy.floor();
    for (final x in [edgeX + 1, edgeX + 2, edgeX + 3]) {
      expect(
        red(hovered, x, edgeY),
        0,
        reason: '放大后的纯黑来源封面左缘不应出现亮色描边：($x, $edgeY)',
      );
    }
    await mouse.moveTo(Offset.zero);
    await mouse.removePointer();
    expect(tester.takeException(), isNull);
  });
}
