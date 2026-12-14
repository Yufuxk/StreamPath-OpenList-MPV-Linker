import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:streampath/data/local/film_catalog_store.dart';
import 'package:streampath/data/models/film_catalog_item.dart';
import 'package:streampath/data/models/film_relation.dart';
import 'package:streampath/data/models/media_source.dart';
import 'package:streampath/domain/services/film_catalog_image_cache.dart';
import 'package:streampath/data/local/tmdb_credential_store.dart';
import 'package:streampath/domain/services/tmdb_metadata_service.dart';
import 'package:streampath/presentation/controllers/film_catalog_controller.dart';
import 'package:streampath/presentation/pages/film_relation_canvas_page.dart';
import 'package:streampath/presentation/state/app_state.dart';
import 'package:streampath/presentation/theme/app_theme.dart';
import 'package:streampath/presentation/widgets/film_relation_canvas/canvas_layout.dart';

import 'helpers/pump_until.dart';

void main() {
  setUpAll(sqfliteFfiInit);

  testWidgets('作品脉络读取本地库并按入口影片初始定位选中', (tester) async {
    tester.view.physicalSize = const Size(1600, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final fixture = (await tester.runAsync(() async {
      final temp = await Directory.systemTemp.createTemp('film_canvas_ui_');
      final store = await FilmCatalogStore.open(
        p.join(temp.path, 'catalog.db'),
      );
      final rootId = await store.addRoot(
        sourceId: 'local:canvas',
        kind: MediaSourceKind.local,
        path: 'Movies',
        type: FilmMediaType.movie,
        name: 'Movies',
      );
      final root = (await store.root(rootId))!;
      final generation = await store.beginScan(rootId);
      await store.stage(root, generation, [
        for (final name in [for (var i = 0; i < 12; i++) '${String.fromCharCode(97 + i)}.mkv'])
          FilmScanEntry(
            path: 'Movies/$name',
            parentPath: 'Movies',
            name: name,
            mediaKind: 'video',
          ),
      ]);
      await store.commitScan(rootId, generation, cancelled: () => false);
      final resources = await store.resources(rootId: rootId);
      final a = FilmWork(
        type: FilmMediaType.movie,
        tmdbId: 710,
        title: '作品甲',
        originalTitle: 'Work A',
        overview: '简介甲',
        language: 'zh-CN',
        year: 2001,
        metadata: {
          'vote_average': 8.1,
          'genres': ['剧情'],
          'credits': {
            'crew': [
              {'name': '导演甲', 'job': 'Director'},
            ],
            'cast': [
              {'name': '演员甲'},
              {'name': '演员乙'},
            ],
          },
        },
      );
      final b = FilmWork(
        type: FilmMediaType.movie,
        tmdbId: 720,
        title: '作品乙',
        originalTitle: 'Work B',
        overview: '简介乙',
        language: 'zh-CN',
        year: 2002,
      );
      await store.bind([
        resources.firstWhere((resource) => resource.name == 'a.mkv'),
      ], a);
      await store.bind([
        resources.firstWhere((resource) => resource.name == 'b.mkv'),
      ], b);
      final disabledId = await store.addRoot(
        sourceId: 'local:disabled',
        kind: MediaSourceKind.local,
        path: 'Disabled',
        type: FilmMediaType.movie,
        name: 'Disabled',
      );
      final disabled = (await store.root(disabledId))!;
      final disabledScan = await store.beginScan(disabledId);
      await store.stage(disabled, disabledScan, [
        const FilmScanEntry(
          path: 'Disabled/0.mkv',
          parentPath: 'Disabled',
          name: '0.mkv',
          mediaKind: 'video',
        ),
      ]);
      await store.commitScan(disabledId, disabledScan, cancelled: () => false);
      await store.bind(await store.resources(rootId: disabledId), a);
      await store.setRootEnabled(disabledId, false);
      final extras = resources
          .where((resource) => resource.name != 'a.mkv' && resource.name != 'b.mkv')
          .toList();
      for (var i = 0; i < extras.length; i++) {
        await store.bind(
          [extras[i]],
          FilmWork(
            type: FilmMediaType.movie,
            tmdbId: 730 + i,
            title: '作品${i + 3}',
            originalTitle: 'Work ${i + 3}',
            overview: '简介${i + 3}',
            language: 'zh-CN',
            year: 2003 + i,
          ),
        );
      }
      final works = await store.works(
        type: null,
        sourceIds: {'local:canvas'},
        limit: -1,
      );
      final first = works.firstWhere((work) => work.title == '作品甲');
      final second = works.firstWhere((work) => work.title == '作品乙');
      final collectionId = await store.createCollection('测试合集');
      for (final work in works) {
        await store.addCollectionMember(collectionId, work.id);
      }
      await store.saveFilmRelations(
        first.identity,
        edges: [
          (
            target: second.identity,
            previous: null,
            type: FilmRelationType.sequel,
            seriesId: null,
            newSeriesName: null,
          ),
        ],
        members: const [],
        sourceId: 'local:canvas',
        sourceIds: {'local:canvas'},
      );
      final tmdb = TmdbMetadataService(credentials: _NoCredentials());
      final catalog = FilmCatalogController(
        store: store,
        tmdb: tmdb,
        images: FilmCatalogImageCache(
          Directory(p.join(temp.path, 'images')),
          tmdb,
        ),
        sourceFor: (_) => throw const FilmCatalogException(
          'sourceUnavailable',
        ),
      );
      return (temp, catalog, first, second);
    }))!;
    final (temp, catalog, first, second) = fixture;
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(() async {
        await catalog.close();
        await temp.delete(recursive: true);
      });
    });

    String? playbackSource;
    await tester.pumpWidget(
      MultiProvider(
        providers: [
          Provider<AppState?>.value(value: null),
        ],
        child: MaterialApp(
          theme: AppTheme.dark(),
          home: FilmRelationCanvasPage(
            catalog: catalog,
            initialIdentity: first.identity,
            sidebarInset: 64,
            onOpenItem: (item) async {
              playbackSource = item.sourceId;
            },
          ),
        ),
      ),
    );
    expect(find.text('作品脉络'), findsOneWidget);

    await pumpUntil(
      tester,
      () => find.text('作品甲').evaluate().isNotEmpty,
      reason: '目录库作品应挂载到画布',
    );
    for (var i = 0; i < 30; i++) {
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(find.text('直接关联'), findsOneWidget);
    expect(find.text('测试合集'), findsOneWidget);
    final card = find.byKey(ValueKey(first.id));
    expect(card, findsOneWidget);
    final center = tester.getCenter(card);
    expect(center.dx, closeTo(596, 3));
    expect(center.dy, closeTo(524, 3));
    expect(find.text('作品乙'), findsWidgets);
    expect(
      find.byKey(const ValueKey('film-relation-canvas-open-detail')),
      findsOneWidget,
    );
    expect(CanvasMetrics.panMargin, 220);
    await tester.tap(find.text('播放'));
    await pumpUntil(
      tester,
      () => playbackSource != null,
      reason: '资料面板应提交播放条目',
    );
    expect(playbackSource, 'local:canvas');

    await tester.tap(find.text('作品乙').last);
    for (var i = 0; i < 30; i++) {
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(find.text('前作'), findsWidgets);

    final selectedCard = find.byKey(ValueKey(second.id));
    final selectedCenter = tester.getCenter(selectedCard);
    await tester.runAsync(
      () => catalog.store.saveFilmRelations(
        first.identity,
        edges: [
          (
            target: second.identity,
            previous: FilmRelationType.sequel,
            type: null,
            seriesId: null,
            newSeriesName: null,
          ),
        ],
        members: [],
      ),
    );
    await pumpUntil(
      tester,
      () => find.text('直接关联').evaluate().isEmpty,
      reason: '打开的画布应接收关系变更',
    );
    expect(tester.getCenter(selectedCard), selectedCenter);
    expect(find.text('同系列作品'), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
  });
}

class _NoCredentials extends TmdbCredentialStore {
  @override
  Future<String?> read() async => null;
}
