import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:streampath/data/local/film_catalog_store.dart';
import 'package:streampath/data/models/film_catalog_item.dart';
import 'package:streampath/data/models/media_source.dart';
import 'package:streampath/domain/services/film_catalog_image_cache.dart';
import 'package:streampath/domain/services/tmdb_metadata_service.dart';
import 'package:streampath/presentation/controllers/film_catalog_controller.dart';
import 'package:streampath/presentation/pages/film_relation_canvas_page.dart';
import 'package:streampath/presentation/state/app_state.dart';
import 'package:streampath/presentation/theme/app_theme.dart';
import 'package:streampath/presentation/widgets/cinematic_states.dart';
import 'package:streampath/presentation/widgets/film_artwork.dart';
import 'package:streampath/presentation/widgets/film_relation_canvas/canvas_world_box.dart';

import 'helpers/pump_until.dart';

class _ImageRequests extends FilmCatalogImageCache {
  _ImageRequests(super.directory, super.tmdb);

  final paths = <String>[];
  final _pending = Completer<File>();

  @override
  Future<File> get(String path, {String target = 'w342'}) {
    paths.add(path);
    return _pending.future;
  }
}

void main() {
  setUpAll(sqfliteFfiInit);

  testWidgets('千级画布按视口挂载，首选冷图等待聚焦并支持远处搜索定位', (tester) async {
    tester.view.physicalSize = const Size(1600, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    const count = 1200;
    final (temp, catalog, images) = (await tester.runAsync(() async {
      final temp = await Directory.systemTemp.createTemp('sp_canvas_scale_');
      final store = await FilmCatalogStore.open(
        p.join(temp.path, 'catalog.db'),
      );
      final id = await store.addRoot(
        sourceId: 'local:canvas',
        kind: MediaSourceKind.local,
        path: 'Movies',
        type: FilmMediaType.movie,
        name: 'Movies',
      );
      final root = (await store.root(id))!;
      final generation = await store.beginScan(id);
      await store.stage(root, generation, [
        for (var i = 0; i < count; i++)
          FilmScanEntry(
            path: 'Movies/$i.mkv',
            parentPath: 'Movies',
            name: '$i.mkv',
            mediaKind: 'video',
          ),
      ]);
      await store.commitScan(id, generation, cancelled: () => false);
      final resources = await store.resources(rootId: id);
      for (var i = 0; i < count; i++) {
        final name = i.toString().padLeft(4, '0');
        await store.bind(
          [resources[i]],
          FilmWork(
            type: FilmMediaType.movie,
            tmdbId: i + 100,
            title: 'Film $name',
            originalTitle: 'Film $name',
            overview: '',
            language: 'en',
            posterPath: '/poster$i.png',
            backdropPath: '/backdrop$i.png',
          ),
        );
      }
      final tmdb = TmdbMetadataService();
      final images = _ImageRequests(temp, tmdb);
      return (
        temp,
        FilmCatalogController(
          store: store,
          tmdb: tmdb,
          images: images,
          sourceFor: (_) => throw StateError('unused'),
        ),
        images,
      );
    }))!;
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(() async {
        await catalog.close();
        await temp.delete(recursive: true);
      });
    });

    await tester.pumpWidget(
      Provider<AppState?>.value(
        value: null,
        child: MaterialApp(
          theme: AppTheme.dark(),
          home: FilmRelationCanvasPage(
            catalog: catalog,
            onOpenItem: (_) async {},
          ),
        ),
      ),
    );
    final first = find.text('Film 0002');
    await pumpUntil(tester, () => first.evaluate().isNotEmpty, reason: '首屏封面');
    expect(find.byType(FilmArtwork).evaluate().length, lessThan(90));
    expect(images.paths, isNot(contains('/poster1199.png')));

    await tester.tap(first);
    await tester.pump();
    final actions = find.byKey(
      const ValueKey('film-relation-canvas-open-detail'),
    );
    expect(actions, findsOneWidget);
    expect(find.byType(CinematicSkeleton), findsWidgets);
    await tester.pump(const Duration(milliseconds: 16));
    await tester.pump(const Duration(milliseconds: 16));
    expect(images.paths, isNot(contains('/backdrop2.png')));
    for (var i = 0; i < 30; i++) {
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(
      images.paths.where((path) => path == '/backdrop2.png'),
      hasLength(1),
    );

    await tester.dragFrom(const Offset(210, 620), const Offset(0, -1300));
    for (var i = 0; i < 38; i++) {
      await tester.pump(const Duration(milliseconds: 16));
    }
    final heldPoster = find.byWidgetPredicate(
      (widget) => widget is FilmPosterHover && widget.hold,
    );
    expect(heldPoster, findsOneWidget);
    expect(heldPoster.hitTestable(), findsNothing);

    final search = find.byType(TextField);
    await tester.enterText(search, 'Film 1199');
    await tester.testTextInput.receiveAction(TextInputAction.search);
    for (var i = 0; i < 38; i++) {
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(find.text('Film 1199').hitTestable(), findsWidgets);
    expect(find.byType(FilmArtwork).evaluate().length, lessThan(90));
    expect(images.paths, contains('/poster1199.png'));
    expect(images.paths, contains('/backdrop1199.png'));
    final world = tester.widget<CanvasWorldBox>(find.byType(CanvasWorldBox));
    final clip = (world.child as ClipRect).clipper!.getClip(world.worldSize);
    final poster = find.byWidgetPredicate(
      (widget) => widget is FilmArtwork && widget.path == '/poster1199.png',
    );
    expect(poster.hitTestable(), findsOneWidget);
    final centerInWorld =
        tester.getCenter(poster) -
        tester.getTopLeft(find.byType(CanvasWorldBox));
    expect(clip.contains(centerInWorld), isTrue);
    expect(clip.height, lessThan(1100));
    expect(clip.top, greaterThan(1000));
  });
}
