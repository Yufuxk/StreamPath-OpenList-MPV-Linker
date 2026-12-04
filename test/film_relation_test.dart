import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:streampath/data/local/film_catalog_store.dart';
import 'package:streampath/data/models/film_catalog_item.dart';
import 'package:streampath/data/models/film_relation.dart';
import 'package:streampath/data/models/media_source.dart';

import 'support/legacy_film_catalog.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(sqfliteFfiInit);
  late Directory temp;
  late String path;
  late FilmCatalogStore store;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('film_relations_');
    path = p.join(temp.path, 'catalog.db');
    store = await FilmCatalogStore.open(path);
  });

  tearDown(() async {
    await store.close();
    await temp.delete(recursive: true);
  });

  Future<FilmWork> add(
    String title,
    int id, {
    String source = 'local:a',
    FilmMediaType type = FilmMediaType.movie,
    int? collection,
    int? year,
    String? date,
    bool provisional = false,
  }) async {
    final rootId = await store.addRoot(
      sourceId: source,
      kind: MediaSourceKind.local,
      path: title,
      type: type,
      name: title,
    );
    final root = (await store.root(rootId))!;
    final generation = await store.beginScan(rootId);
    final name = '$title.mkv';
    final resourcePath = '$title/$name';
    await store.stage(root, generation, [
      FilmScanEntry(
        path: resourcePath,
        parentPath: title,
        name: name,
        mediaKind: 'video',
      ),
    ]);
    await store.commitScan(rootId, generation, cancelled: () => false);
    final work = FilmWork(
      type: type,
      tmdbId: id,
      title: title,
      originalTitle: title,
      overview: '',
      language: 'en',
      year: year,
      metadata: {
        if (collection != null)
          'belongs_to_collection': {
            'id': collection,
            'name': 'Collection $collection',
          },
        'release_date': ?date,
      },
    );
    final resource = (await store.resources(rootId: rootId)).single;
    if (provisional) {
      await store.applyMetadata(rootId, {
        resource.pathKey: FilmScanMatch(
          work: work,
          bindingVersion: resource.bindingVersion,
          origin: 'search',
          reviewRequired: true,
        ),
      });
    } else {
      await store.bind([resource], work);
    }
    return (await store.works(type: type, rootId: rootId)).single;
  }

  test('图谱分页覆盖无关联作品，补齐可见节点之间的真实关系', () async {
    final a = await add('Central story', 101, collection: 93);
    final b = await add('Branch sequel', 102, collection: 93);
    final c = await add('Second branch', 103);
    final d = await add('Unrelated title', 104);
    final elsewhere = await add('Remote title', 105, source: 'local:b');
    final sources = {'local:a'};
    await store.saveFilmRelations(
      a.identity,
      members: const [],
      edges: [
        (
          target: b.identity,
          previous: null,
          type: FilmRelationType.sequel,
          seriesId: null,
          newSeriesName: null,
        ),
      ],
    );
    await store.saveFilmRelations(
      b.identity,
      members: const [],
      edges: [
        (
          target: c.identity,
          previous: null,
          type: FilmRelationType.sideStory,
          seriesId: null,
          newSeriesName: null,
        ),
      ],
    );
    final first = await store.filmGraphWall(sourceIds: sources, pageSize: 2);
    final next = await store.filmGraphWall(
      sourceIds: sources,
      after: first.works.last.id,
      pageSize: 2,
    );
    expect(first.works.map((work) => work.identity), [a.identity, b.identity]);
    expect(next.works.map((work) => work.identity), [c.identity, d.identity]);
    expect(first.hasPrevious, isFalse);
    expect(first.hasNext, isTrue);
    expect(next.hasNext, isFalse);
    expect(
      (await store.filmGraphWall(sourceIds: {}, pageSize: 2)).works,
      isEmpty,
    );
    expect(
      (await store.filmGraphWall(sourceIds: sources, query: 'remote')).works,
      isEmpty,
    );
    expect(
      (await store.filmGraphWall(sourceIds: {'local:b'})).works.single.id,
      elsewhere.id,
    );
    final series = await add('TV title', 106, type: FilmMediaType.tv);
    final counts = await store.filmGraphWallSize(sourceIds: sources);
    expect(counts, (movie: 4, tv: 1));
    final ranked = await store.filmGraphWallSlice(
      counts: counts,
      start: 1,
      length: 3,
      sourceIds: sources,
    );
    expect(ranked.map((work) => work.identity), [
      series.identity,
      b.identity,
      c.identity,
    ]);
    final mixed = await store.filmGraphMixedWall(
      cursor: (movie: 0, tv: 0),
      sourceIds: sources,
      pageSize: 2,
    );
    expect(mixed.works.map((work) => work.identity), [
      a.identity,
      series.identity,
    ]);
    final mixedNext = await store.filmGraphMixedWall(
      cursor: mixed.next!,
      sourceIds: sources,
      pageSize: 2,
    );
    expect(mixedNext.works.map((work) => work.identity), [
      b.identity,
      c.identity,
    ]);
    expect(
      (await store.filmGraphMixedWall(
        cursor: mixedNext.next!,
        sourceIds: sources,
        pageSize: 2,
      )).works.single.identity,
      d.identity,
    );
    final previous = await store.filmGraphWall(
      sourceIds: sources,
      before: next.works.first.id,
      pageSize: 2,
    );
    expect(previous.works.map((work) => work.identity), [
      a.identity,
      b.identity,
    ]);
    final graph = await store.filmGraphNeighborhood(
      a.identity,
      sourceIds: sources,
    );
    expect(graph.nodes.map((node) => node.identity), [b.identity]);
    final ids = {a.identity, b.identity, c.identity, d.identity};
    final edges = await store.filmGraphEdges(ids, sourceIds: sources);
    expect(
      edges.map((edge) => (edge.from, edge.to, edge.type)),
      unorderedEquals([
        (a.identity, b.identity, FilmRelationType.sequel),
        (b.identity, c.identity, FilmRelationType.sideStory),
      ]),
    );
    final group = (await store.filmGraphGroups(ids, sourceIds: sources)).single;
    expect(group.members, {a.identity, b.identity});
    await store.saveFilmGraphPosition('wall:0', a.identity, (32, -19));
    expect(await store.filmGraphPositions('wall:0'), {
      a.identity: (32.0, -19.0),
    });
    expect((await store.filmRelations(a.identity)).savedOrder, isEmpty);
    final zip = await store.portableSnapshot(collections: true);
    expect(zip.toString(), isNot(contains('film_graph_v1:')));
    await store.saveFilmGraphPosition('wall:0', '', null);
    expect(await store.filmGraphPositions('wall:0'), isEmpty);
  });

  test('只信任明确的电影合集与已确认绑定，按来源解析和稳定排序', () async {
    final dated = await add(
      'Dated',
      1,
      collection: 20,
      year: 2020,
      date: '2020-07-10',
    );
    final yearOnly = await add(
      'Year',
      2,
      collection: 20,
      year: 2020,
      date: '2020-02-30',
    );
    final unknown = await add('Unknown', 3, source: 'local:b', collection: 20);
    final sameIdTv = await add(
      'Television',
      1,
      type: FilmMediaType.tv,
      collection: 20,
    );
    final provisional = await add(
      'Fuzzy',
      4,
      collection: 20,
      provisional: true,
    );
    expect(
      (await store.resourceAt('local:a', 'Fuzzy/Fuzzy.mkv'))?.reviewRequired,
      isTrue,
    );

    final snapshot = await store.filmRelations(
      dated.identity,
      sourceId: 'local:a',
    );
    expect(snapshot.selectedSeries?.id, 'tmdb:20');
    expect(snapshot.relations, isEmpty);
    expect(snapshot.members.map((row) => row.target.identity), [
      dated.identity,
      yearOnly.identity,
      unknown.identity,
    ]);
    expect(snapshot.members.map((row) => row.target.available), [
      true,
      true,
      false,
    ]);
    expect(snapshot.members.map((row) => row.target.releaseLabel), [
      '2020-07-10',
      '2020',
      null,
    ]);
    expect(
      await store.availableRelationWork(unknown.identity, sourceId: 'local:a'),
      isNull,
    );
    expect((await store.filmRelations(sameIdTv.identity)).series, isEmpty);
    expect((await store.filmRelations(provisional.identity)).series, isEmpty);
    expect(
      (await store.filmRelations(
        dated.identity,
        sourceId: 'local:a',
        preview: true,
      )).members.map((member) => member.target.identity),
      [yearOnly.identity],
    );

    final otherRoot = (await store.resourceAt(
      'local:b',
      'Unknown/Unknown.mkv',
    ))!.rootId;
    await store.setRootEnabled(otherRoot, false);
    await store.setFilmRelationPreference(
      'film_relations_available_only',
      false,
    );
    final visible = await store.filmRelations(
      dated.identity,
      sourceId: 'local:a',
      preview: true,
    );
    final unavailable = visible.members.singleWhere(
      (member) => member.target.identity == unknown.identity,
    );
    expect(unavailable.target.available, isFalse);

    await store.confirmScrapeReview(
      (await store.resourceAt('local:a', 'Fuzzy/Fuzzy.mkv'))!,
    );
    expect((await store.filmRelations(dated.identity)).members, hasLength(4));
  });

  test('关系与成员分开保存，支持反向语义和事务回滚', () async {
    final a = await add('First', 1);
    final b = await add('Second', 2, type: FilmMediaType.tv);
    final c = await add('Third', 3);
    await expectLater(
      store.saveFilmRelations(
        a.identity,
        edges: [
          _edge(b, FilmRelationType.sequel),
          _edge(a, FilmRelationType.sideStory),
        ],
        members: [],
      ),
      throwsA(isA<FilmCatalogException>()),
    );
    expect((await store.filmRelations(a.identity)).relations, isEmpty);
    await store.saveFilmRelations(
      a.identity,
      edges: [_edge(b, FilmRelationType.sequel)],
      members: [],
    );
    expect((await store.filmRelations(a.identity)).selectedSeries, isNull);
    expect(
      (await store.filmRelations(b.identity)).relations.single.type,
      FilmRelationType.prequel,
    );

    await store.saveFilmRelations(
      a.identity,
      edges: [
        _edge(
          b,
          FilmRelationType.sequel,
          previous: FilmRelationType.sequel,
          newSeries: 'Custom',
        ),
        _edge(c, FilmRelationType.sideStory),
      ],
      members: [],
    );
    final created = await store.filmRelations(a.identity);
    expect(created.members.map((member) => member.target.identity), [
      a.identity,
      b.identity,
    ]);
    expect(
      (await store.filmRelations(c.identity)).relations.single.type,
      FilmRelationType.mainStory,
    );
    expect((await store.filmRelations(c.identity)).series, isEmpty);

    await store.saveFilmRelations(
      a.identity,
      edges: [_edge(b, null, previous: FilmRelationType.sequel)],
      members: [],
    );
    final remaining = await store.filmRelations(a.identity);
    expect(remaining.members.map((member) => member.target.identity), [
      a.identity,
      b.identity,
    ]);
    expect(remaining.relations.single.target.identity, c.identity);
  });

  test('全系列排除与恢复、跨来源共用顺序、重启及新成员追加', () async {
    final a = await add('Alpha', 1, collection: 70, year: 2020);
    final b = await add(
      'Beta',
      2,
      source: 'local:b',
      collection: 70,
      year: 2021,
    );
    final c = await add('Gamma', 3, collection: 70, year: 2022);
    const id = 'tmdb:70';
    final order = [b.identity, a.identity, c.identity];
    await store.saveFilmGuide(id, previous: [], order: order);
    await store.saveFilmRelations(
      a.identity,
      edges: [_edge(b, FilmRelationType.sequel)],
      members: [
        (
          seriesId: id,
          target: b.identity,
          action: FilmSeriesMemberAction.excludeAutomatic,
        ),
      ],
    );
    var series = await store.filmRelations(c.identity, sourceId: 'local:a');
    expect(series.savedOrder, order);
    expect(
      series.members
          .singleWhere((row) => row.target.identity == b.identity)
          .excluded,
      isTrue,
    );
    expect(
      (await store.filmRelations(b.identity, sourceId: 'local:b')).series,
      isEmpty,
    );
    expect(
      (await store.filmRelations(b.identity)).relations.single.type,
      FilmRelationType.prequel,
    );
    await store.setFilmRelationPreference('show_film_relations', false);
    await store.close();
    store = await FilmCatalogStore.open(path);
    expect(store.showFilmRelations, isFalse);
    expect((await store.filmRelations(a.identity)).savedOrder, order);

    await store.saveFilmRelations(
      b.identity,
      edges: [],
      members: [
        (
          seriesId: id,
          target: b.identity,
          action: FilmSeriesMemberAction.restoreAutomatic,
        ),
      ],
    );
    final d = await add(
      'Delta',
      4,
      source: 'local:b',
      collection: 70,
      year: 2023,
    );
    series = await store.filmRelations(b.identity, sourceId: 'local:b');
    expect(series.guideOrder, [...order, d.identity]);
    expect(
      series.members
          .where((row) => row.target.available)
          .map((row) => row.target.identity),
      [b.identity, d.identity],
    );
    await expectLater(
      store.saveFilmGuide(id, previous: [], order: [d.identity]),
      throwsA(isA<FilmCatalogException>()),
    );
    final scopedOrder = [d.identity, a.identity, c.identity, b.identity];
    final scope = (
      anchor: b.identity,
      sourceId: 'local:b',
      sourceIds: <String>{'local:b'},
      visible: {b.identity, d.identity},
    );
    await expectLater(
      store.saveFilmGuide(
        id,
        previous: order,
        order: scopedOrder,
        scope: (
          anchor: scope.anchor,
          sourceId: scope.sourceId,
          sourceIds: scope.sourceIds,
          visible: {b.identity},
        ),
      ),
      throwsA(
        isA<FilmCatalogException>().having(
          (error) => error.code,
          'code',
          'filmRelationConflict',
        ),
      ),
    );
    await expectLater(
      store.saveFilmGuide(
        'server:readonly',
        previous: [],
        order: scopedOrder,
        scope: scope,
      ),
      throwsA(isA<FilmCatalogException>()),
    );
    expect((await store.filmRelations(b.identity)).savedOrder, order);
    await store.saveFilmGuide(
      id,
      previous: order,
      order: scopedOrder,
      scope: scope,
    );
    expect((await store.filmRelations(a.identity)).savedOrder, scopedOrder);
    await store.saveFilmGuide(id, previous: scopedOrder, order: []);
    expect((await store.filmRelations(b.identity)).guideOrder, [
      a.identity,
      b.identity,
      c.identity,
      d.identity,
    ]);
  });

  test('从 v14 升级保留原绑定与合集，并建立升级前备份', () async {
    final first = await add('Old', 1, collection: 51);
    final second = await add('Other', 2, collection: 51);
    final oldResource = await store.resourceAt('local:a', 'Old/Old.mkv');
    await store.close();
    final legacy = await databaseFactoryFfi.openDatabase(path);
    await restoreVersion14Fixture(legacy);
    await legacy.setVersion(14);
    await legacy.close();

    store = await FilmCatalogStore.open(path);
    expect(
      (await store.resourceAt('local:a', 'Old/Old.mkv'))?.id,
      oldResource?.id,
    );
    final state = await store.filmRelations(first.identity);
    expect(state.members.map((member) => member.target.identity), [
      first.identity,
      second.identity,
    ]);
    expect(
      temp.listSync().any((file) => file.path.contains('.before-v15-')),
      isTrue,
    );
  });
}

FilmRelationEdit _edge(
  FilmWork target,
  FilmRelationType? type, {
  FilmRelationType? previous,
  String? newSeries,
}) => (
  target: target.identity,
  previous: previous,
  type: type,
  seriesId: null,
  newSeriesName: newSeries,
);
