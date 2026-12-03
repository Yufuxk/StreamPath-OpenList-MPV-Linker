import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:streampath/data/local/film_catalog_store.dart';
import 'package:streampath/data/models/film_catalog_item.dart';
import 'package:streampath/data/models/film_relation.dart';
import 'package:streampath/data/models/film_relation_discovery.dart';
import 'package:streampath/data/models/media_source.dart';
import 'package:streampath/domain/services/film_relation_discovery.dart';
import 'package:streampath/domain/services/film_relation_provider.dart';

import 'support/legacy_film_catalog.dart';

const _movie = FilmMediaType.movie;
const _tv = FilmMediaType.tv;
const _a = (type: _tv, id: 140001);
const _b = (type: _movie, id: 140001);
const _c = (type: _movie, id: 140002);

FilmDiscoveryMapping _map(
  FilmDiscoveryLookup work,
  String external, {
  bool verified = true,
}) => (lookup: work, externalId: external, verified: verified, year: null);

FilmDiscoveryClaim _claim(
  String owner,
  String target, {
  FilmDiscoveryFact fact = FilmDiscoveryFact.spinOff,
  bool qualified = false,
}) => (
  id: '$owner:$target:${fact.name}',
  target: target,
  fact: fact,
  qualified: qualified,
  property: switch (fact) {
    FilmDiscoveryFact.spinOff => 'P2512',
    FilmDiscoveryFact.membership => 'P179',
    FilmDiscoveryFact.sequence => 'P155',
  },
  rank: 'normal',
  reference: null,
);

FilmDiscoveryEntity _entity(
  String id,
  List<FilmDiscoveryClaim> claims, {
  int revision = 1,
  String? seriesLabel,
}) => (
  id: id,
  revision: revision,
  seriesLabel: seriesLabel,
  labels: const {},
  claims: claims,
);

FilmDiscoveryResult _facts({
  bool edge = true,
  bool qualified = false,
  bool series = false,
  bool reversed = false,
  bool third = false,
  int revision = 1,
}) => FilmDiscoveryResult(
  mappings: {
    _a: [_map(_a, 'Q1')],
    _b: [_map(_b, 'Q2')],
    _c: [_map(_c, 'Q3')],
  },
  entities: [
    _entity('Q1', [
      if (edge) _claim('Q1', 'Q2', qualified: qualified),
      if (series) _claim('Q1', 'Q9', fact: FilmDiscoveryFact.membership),
    ], revision: revision),
    _entity('Q2', [
      if (reversed) _claim('Q2', 'Q1'),
      if (series) _claim('Q2', 'Q9', fact: FilmDiscoveryFact.membership),
      if (third) _claim('Q2', 'Q3'),
    ], revision: revision),
    if (series) _entity('Q9', [], seriesLabel: 'Screen series'),
    if (series && third)
      _entity('Q3', [
        _claim('Q3', 'Q9', fact: FilmDiscoveryFact.membership),
      ], revision: revision),
  ],
  hits: {if (edge || series) _a, if (edge || series) _b},
);

Future<void> main() async {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(sqfliteFfiInit);
  late Directory temp;
  late String path;
  late FilmCatalogStore store;
  setUp(() async {
    temp = await Directory.systemTemp.createTemp('relation_discovery_');
    path = p.join(temp.path, 'catalog.db');
    store = await FilmCatalogStore.open(path);
  });
  tearDown(() async {
    await store.close();
    await temp.delete(recursive: true);
  });

  Future<int> add(
    FilmDiscoveryLookup key, {
    String source = 'local:a',
    bool review = false,
    String? label,
  }) async {
    final title = label ?? 'Work${key.type.name}${key.id}';
    final id = await store.addRoot(
      sourceId: source,
      kind: MediaSourceKind.local,
      path: title,
      type: key.type,
      name: title,
    );
    final root = (await store.root(id))!;
    final generation = await store.beginScan(id);
    await store.stage(root, generation, [
      FilmScanEntry(
        path: '$title/$title.mkv',
        parentPath: title,
        name: '$title.mkv',
        mediaKind: 'video',
      ),
    ]);
    await store.commitScan(id, generation, cancelled: () => false);
    final resource = (await store.resources(rootId: id)).single;
    final work = FilmWork(
      type: key.type,
      tmdbId: key.id,
      title: title,
      originalTitle: title,
      overview: '',
      language: 'en',
      metadata: const {},
    );
    if (review) {
      await store.applyMetadata(id, {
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
    return id;
  }

  Future<void> record(
    FilmDiscoveryResult result, {
    bool cancelled = false,
  }) async {
    final now = DateTime.now();
    await store.enqueueFilmDiscovery(
      identities: {_a.identity},
      now: now,
      force: true,
    );
    final job = (await store.dueFilmDiscovery(
      now,
    )).singleWhere((job) => job.identity == _a.identity);
    await store.commitFilmDiscovery(
      provider: 'wikidata',
      jobs: {job: _a},
      result: result,
      now: now,
      cancelled: () => cancelled,
    );
  }

  test('精确分型上映，确认与来源范围控制投影，反向证据不推导传递边', () async {
    await add(_a);
    await add(_b, source: 'local:b', review: true);
    await add(_c);
    await record(_facts(third: true));
    expect((await store.filmRelations(_a.identity)).relations, isEmpty);
    final pending = (await store.resources()).singleWhere(
      (resource) => resource.reviewRequired,
    );
    await store.confirmScrapeReview(pending);
    final forward = await store.filmRelations(_a.identity);
    expect(forward.selectedSeries, isNull);
    expect(forward.relations.single.type, FilmRelationType.sideStory);
    expect(forward.relations.single.target.identity, _b.identity);
    expect(forward.evidence[_b.identity]!.single.property, 'P2512');
    expect(
      forward.relations.where((edge) => edge.target.identity == _c.identity),
      isEmpty,
    );
    final reverse = await store.filmRelations(_b.identity);
    expect(
      reverse.relations
          .singleWhere((edge) => edge.target.identity == _a.identity)
          .type,
      FilmRelationType.mainStory,
    );
    expect(
      (await store.filmRelations(_a.identity, sourceIds: {})).relations,
      isEmpty,
    );
    expect(
      (await store.filmRelations(
        _a.identity,
        sourceId: 'local:a',
      )).relations.single.target.available,
      isFalse,
    );
    await store.setRootEnabled(pending.rootId, false);
    expect((await store.filmRelations(_a.identity)).relations, isEmpty);
  });

  test('用户解除、恢复和人工覆盖经刷新、重启和清缓存保留', () async {
    await add(_a);
    await add(_b);
    await record(_facts());
    await store.saveFilmRelations(
      _a.identity,
      edges: [
        (
          target: _b.identity,
          previous: FilmRelationType.sideStory,
          type: null,
          newSeriesName: null,
          seriesId: null,
        ),
      ],
      members: [],
    );
    await record(_facts(revision: 2));
    await store.close();
    store = await FilmCatalogStore.open(path);
    final rejected = await store.filmRelations(
      _a.identity,
      forManagement: true,
    );
    expect(rejected.relations, isEmpty);
    expect(rejected.rejected.single.identity, _b.identity);
    await store.saveFilmRelations(
      _a.identity,
      edges: [],
      members: [],
      pairDecisions: {_b.identity: true},
    );
    expect(
      (await store.filmRelations(_a.identity)).relations.single.type,
      FilmRelationType.sideStory,
    );
    await store.saveFilmRelations(
      _a.identity,
      edges: [
        (
          target: _b.identity,
          previous: FilmRelationType.sideStory,
          type: FilmRelationType.other,
          newSeriesName: null,
          seriesId: null,
        ),
      ],
      members: [],
    );
    await store.clearFilmDiscovery();
    expect(
      (await store.filmRelations(_a.identity)).relations.single.type,
      FilmRelationType.other,
    );
    await store.saveFilmRelations(
      _a.identity,
      edges: [
        (
          target: _b.identity,
          previous: FilmRelationType.other,
          type: null,
          newSeriesName: null,
          seriesId: null,
        ),
      ],
      members: [],
    );
    await record(_facts(revision: 3));
    expect((await store.filmRelations(_a.identity)).relations, isEmpty);
  });

  test('限定和相反声明只提供候选，取消不会用空结果替换成功数据', () async {
    await add(_a);
    await add(_b);
    await record(_facts(qualified: true));
    var snapshot = await store.filmRelations(_a.identity, forManagement: true);
    expect(snapshot.relations, isEmpty);
    expect(
      snapshot.candidates.single.evidence.single.decision,
      FilmDiscoveryDecision.qualified,
    );
    await record(_facts(reversed: true, revision: 2));
    snapshot = await store.filmRelations(_a.identity, forManagement: true);
    expect(snapshot.candidates.single.evidence.map((e) => e.decision).toSet(), {
      FilmDiscoveryDecision.conflict,
    });
    await record(_facts(revision: 3));
    await record(_facts(edge: false, revision: 4), cancelled: true);
    expect((await store.filmRelations(_a.identity)).relations, hasLength(1));
    await record(_facts(edge: false, revision: 4));
    expect((await store.filmRelations(_a.identity)).relations, isEmpty);
    await record(_facts(revision: 3));
    expect((await store.filmRelations(_a.identity)).relations, isEmpty);
  });

  test('全库待确认与列表一致，按来源筛选且保留审核决定', () async {
    await add(_a, label: 'Anchor TV');
    await add(_b, source: 'local:b', label: 'Candidate film');
    await add(_c, label: 'Uncertain film');
    final facts = _facts(qualified: true);
    await record(
      FilmDiscoveryResult(
        mappings: {
          ...facts.mappings,
          _c: [
            _map(_c, 'Q3', verified: false),
            _map(_c, 'Q4', verified: false),
          ],
        },
        entities: facts.entities,
        hits: facts.hits,
      ),
    );

    final items = await store.filmDiscoveryReview();
    expect(items.map((row) => row.work.title), [
      'Candidate film',
      'Uncertain film',
    ]);
    expect(items.first.targetTitle, 'Anchor TV');
    expect(items.first.targetIdentity, _a.identity);
    expect(items.last.targetTitle, isNull);
    expect((await store.filmDiscoveryProgress()).candidates, items.length);
    final page = await store.filmDiscoveryReview(limit: 1, offset: 1);
    expect(page.single.work.identity, _c.identity);
    expect(
      (await store.filmDiscoveryReview(
        sourceIds: {'local:a'},
      )).single.work.identity,
      _c.identity,
    );
    expect(
      (await store.filmDiscoveryProgress(sourceIds: {'local:a'})).candidates,
      1,
    );
    expect(await store.filmDiscoveryReview(sourceIds: {}), isEmpty);

    await store.saveFilmRelations(
      _a.identity,
      edges: const [],
      members: const [],
      pairDecisions: {_b.identity: false},
    );
    expect(
      (await store.filmDiscoveryReview()).single.work.identity,
      _c.identity,
    );
    await store.saveFilmRelations(
      _c.identity,
      edges: const [],
      members: const [],
      identityDecisions: [
        (provider: 'wikidata', externalId: 'Q3', accept: true),
      ],
    );
    expect(await store.filmDiscoveryReview(), isEmpty);
    expect((await store.filmDiscoveryProgress()).candidates, 0);
  });

  test('v16 作品身份候选升级后保留并可独立补齐名称', () async {
    await add(_a);
    await record(
      FilmDiscoveryResult(
        mappings: {
          _a: [(lookup: _a, externalId: 'Q1', verified: false, year: 2007)],
        },
        entities: [_entity('Q1', [])],
        hits: const {},
      ),
    );
    await store.close();
    final old = await databaseFactoryFfi.openDatabase(path);
    await old.execute(
      'ALTER TABLE film_discovery_entities DROP COLUMN labels_json',
    );
    await old.setVersion(16);
    await old.close();
    store = await FilmCatalogStore.open(path);
    Future<FilmIdentityCandidate> candidate() async =>
        (await store.filmRelations(
          _a.identity,
          forManagement: true,
        )).identityCandidates.single;

    expect((await candidate()).labels, isNull);
    expect((await candidate()).year, 2007);
    await store.cacheFilmDiscoveryLabels('wikidata', {
      'Q1': {'en': 'Candidate title'},
    });
    await store.cacheFilmDiscoveryLabels('wikidata', {
      'Q1': {'en': 'Outdated title'},
    });
    expect((await candidate()).labels, {'en': 'Candidate title'});
    expect((await candidate()).selected, isFalse);
    expect(
      temp.listSync().any((file) => file.path.contains('before-v17')),
      isTrue,
    );
  });

  test('外部系列与 V1 独立，后台新增成员时保留这次拖动顺序', () async {
    await add(_a);
    await add(_b);
    await add(_c);
    await record(_facts(series: true));
    final before = await store.filmRelations(_a.identity);
    expect(before.selectedSeries?.id, 'auto:wikidata:Q9');
    expect(before.members.map((member) => member.target.identity).toSet(), {
      _a.identity,
      _b.identity,
    });
    await record(_facts(series: true, third: true, revision: 2));
    await store.saveFilmGuide(
      'auto:wikidata:Q9',
      previous: [],
      order: [_b.identity, _a.identity],
      scope: (
        anchor: _a.identity,
        sourceId: null,
        sourceIds: null,
        visible: {_a.identity, _b.identity},
      ),
    );
    expect((await store.filmRelations(_a.identity)).guideOrder, [
      _b.identity,
      _a.identity,
      _c.identity,
    ]);
    expect(
      (await store.filmRelations(_a.identity, directOnly: true)).selectedSeries,
      isNull,
    );
  });

  test('v15 升级与 SQLite/ZIP 数据保留人工边和用户拒绝', () async {
    await add(_a);
    await add(_b);
    await store.saveFilmRelations(
      _a.identity,
      edges: [
        (
          target: _b.identity,
          previous: null,
          type: FilmRelationType.other,
          newSeriesName: null,
          seriesId: null,
        ),
      ],
      members: [],
    );
    await store.close();
    final legacy = await databaseFactoryFfi.openDatabase(path);
    await restoreVersion15Fixture(legacy);
    await legacy.setVersion(15);
    await legacy.close();
    store = await FilmCatalogStore.open(path);
    expect(
      temp.listSync().any((file) => file.path.contains('before-v16')),
      isTrue,
    );
    expect(
      (await store.filmRelations(_a.identity)).relations.single.type,
      FilmRelationType.other,
    );
    await record(_facts());
    await store.saveFilmRelations(
      _a.identity,
      edges: [
        (
          target: _b.identity,
          previous: FilmRelationType.other,
          type: null,
          newSeriesName: null,
          seriesId: null,
        ),
      ],
      members: [],
    );
    final snapshot = await store.portableSnapshot(collections: true);
    expect(snapshot['film_relation_rejections'], hasLength(1));
    expect(snapshot.containsKey('film_discovery_claims'), isFalse);
    final backup = p.join(temp.path, 'backup.db');
    await store.backupTo(backup);
    await store.saveFilmRelations(
      _a.identity,
      edges: [],
      members: [],
      pairDecisions: {_b.identity: true},
    );
    await store.restoreBackup(backup);
    expect(
      (await store.filmRelations(_a.identity, forManagement: true)).rejected,
      hasLength(1),
    );
    await store.saveFilmRelations(
      _a.identity,
      edges: [],
      members: [],
      pairDecisions: {_b.identity: true},
    );
    await store.importPortable(snapshot, {'collections'}, const {});
    await store.importPortable(snapshot, {'collections'}, const {});
    expect(
      (await store.filmRelations(_a.identity, forManagement: true)).rejected,
      hasLength(1),
    );
  });

  test('关闭立即取消请求，晚到检查不提交，重新启动后仍可继续', () async {
    await add(_a);
    await add(_b);
    final provider = _PendingProvider();
    final service = FilmRelationDiscovery(
      store: store,
      provider: provider,
      isBusy: () async => false,
      activeSources: () => null,
    );
    await service.start();
    expect(service.enabled, isFalse);
    await service.setEnabled(true);
    await service.discover(identities: {_a.identity});
    await provider.started.future;
    final stop = service.setEnabled(false);
    expect(provider.token!.isCancelled, isTrue);
    provider.result.complete(_facts());
    await stop;
    expect((await store.filmRelations(_a.identity)).relations, isEmpty);
    expect(
      (await store.filmDiscoveryProgress()).count(FilmDiscoveryState.queued),
      1,
    );
    await service.close();
  });

  test('限流按 Retry-After 推迟，既有声明继续可读', () async {
    await add(_a);
    await add(_b);
    await record(_facts());
    final now = DateTime.now();
    final provider = _PendingProvider();
    final service = FilmRelationDiscovery(
      store: store,
      provider: provider,
      isBusy: () async => false,
      activeSources: () => null,
      clock: () => now,
    );
    addTearDown(service.close);
    await service.start();
    await service.setEnabled(true);
    await service.discover(identities: {_a.identity}, refresh: true);
    await provider.started.future;
    final settled = Completer<void>();
    void changed() {
      if (!service.running &&
          service.lastError == 'http429' &&
          !settled.isCompleted) {
        settled.complete();
      }
    }

    service.addListener(changed);
    provider.result.completeError(
      const FilmDiscoveryRequestException(
        'http429',
        retryable: true,
        retryAfter: Duration(seconds: 30),
      ),
    );
    await settled.future.timeout(const Duration(seconds: 4));
    service.removeListener(changed);
    expect(
      await store.dueFilmDiscovery(now.add(const Duration(seconds: 29))),
      isEmpty,
    );
    expect(
      await store.dueFilmDiscovery(now.add(const Duration(seconds: 31))),
      hasLength(1),
    );
    expect(
      (await store.filmRelations(_a.identity)).relations.single.type,
      FilmRelationType.sideStory,
    );
    await service.close();
  });

  test(
    'Wikidata 公开正例持久化与反向投影',
    () async {
      const original = (type: _tv, id: 1396);
      const spinoff = (type: _tv, id: 60059);
      const film = (type: _movie, id: 559969);
      for (final work in [original, spinoff, film]) {
        await add(work);
      }
      final live = WikidataFilmRelationProvider(version: '2.0-smoke');
      addTearDown(live.close);
      FilmDiscoveryResult? result;
      for (var attempt = 0; attempt < 3; attempt++) {
        try {
          result = await HttpOverrides.runWithHttpOverrides(
            () => live.discover([original, spinoff, film], CancelToken()),
            _SmokeHttpOverrides(),
          );
          break;
        } on FilmDiscoveryRequestException catch (error) {
          if (!error.retryable || attempt == 2) rethrow;
          final delay = error.retryAfter ?? const Duration(seconds: 6);
          if (delay > const Duration(seconds: 30)) rethrow;
          await Future<void>.delayed(delay);
        }
      }
      final now = DateTime.now();
      await store.enqueueFilmDiscovery(
        identities: {
          for (final work in [original, spinoff, film]) work.identity,
        },
        now: now,
      );
      final requested = {
        for (final job in await store.dueFilmDiscovery(now))
          job: [
            original,
            spinoff,
            film,
          ].singleWhere((work) => work.identity == job.identity),
      };
      await store.commitFilmDiscovery(
        provider: live.id,
        jobs: requested,
        result: result!,
        now: now,
        cancelled: () => false,
      );
      stdout.writeln('Wikidata smoke: ${live.requestCount} HTTP requests');
      final snapshot = await store.filmRelations(original.identity);
      expect(snapshot.selectedSeries, isNull);
      expect(snapshot.relations.map((edge) => edge.target.identity).toSet(), {
        spinoff.identity,
        film.identity,
      });
      expect(
        (await store.filmRelations(film.identity)).relations.single.type,
        FilmRelationType.mainStory,
      );
    },
    timeout: const Timeout(Duration(minutes: 3)),
    skip: !const bool.fromEnvironment('RUN_WIKIDATA_SMOKE'),
  );

  test(
    'Wikidata 公开 P179 系列与本地顺序',
    () async {
      const first = (type: _movie, id: 120);
      const second = (type: _movie, id: 121);
      await add(first);
      await add(second);
      final live = WikidataFilmRelationProvider(version: '2.0-series-smoke');
      addTearDown(live.close);
      final result = await HttpOverrides.runWithHttpOverrides(
        () => live.discover([first, second], CancelToken()),
        _SmokeHttpOverrides(),
      );
      final now = DateTime.now();
      await store.enqueueFilmDiscovery(
        identities: {first.identity, second.identity},
        now: now,
      );
      await store.commitFilmDiscovery(
        provider: live.id,
        jobs: {
          for (final job in await store.dueFilmDiscovery(now))
            job: job.identity == first.identity ? first : second,
        },
        result: result,
        now: now,
        cancelled: () => false,
      );
      final snapshot = await store.filmRelations(first.identity);
      expect(snapshot.selectedSeries?.id, 'auto:wikidata:Q26214973');
      expect(snapshot.members.map((member) => member.target.identity).toSet(), {
        first.identity,
        second.identity,
      });
      await store.saveFilmGuide(
        snapshot.selectedSeries!.id,
        previous: snapshot.savedOrder,
        order: [second.identity, first.identity],
      );
      expect((await store.filmRelations(first.identity)).guideOrder, [
        second.identity,
        first.identity,
      ]);
      stdout.writeln(
        'Wikidata series smoke: ${live.requestCount} HTTP requests',
      );
    },
    timeout: const Timeout(Duration(minutes: 2)),
    skip: !const bool.fromEnvironment('RUN_WIKIDATA_SMOKE'),
  );

  test(
    'Wikidata 公开样本基准',
    () async {
      const works = [
        (type: _tv, id: 1396), // Breaking Bad
        (type: _tv, id: 60059), // Better Call Saul
        (type: _movie, id: 559969), // El Camino
        (type: _tv, id: 1399), // Game of Thrones
        (type: _tv, id: 94997), // House of the Dragon
        (type: _tv, id: 1402), // The Walking Dead
        (type: _tv, id: 62286), // Fear the Walking Dead
        (type: _movie, id: 330459), // Rogue One
        (type: _tv, id: 83867), // Andor
        (type: _tv, id: 42509), // Steins;Gate
        (type: _movie, id: 225745), // Steins;Gate: The Movie
        (type: _movie, id: 620), // Ghostbusters (1984)
        (type: _movie, id: 43074), // Ghostbusters (2016)
      ];
      // 预期关系依据发行方，详见专题验证文档。
      const positives = {(0, 1), (0, 2), (3, 4), (5, 6), (7, 8), (9, 10)};
      for (final work in works) {
        await add(work);
      }
      final live = WikidataFilmRelationProvider(version: '2.0-benchmark');
      addTearDown(live.close);
      final mapped = <FilmDiscoveryLookup, List<FilmDiscoveryMapping>>{};
      final unsuccessful = <FilmDiscoveryLookup>{};
      final started = Stopwatch()..start();
      for (var offset = 0; offset < works.length; offset += 3) {
        final targets = works.skip(offset).take(3).toList();
        FilmDiscoveryResult? result;
        for (var attempt = 0; attempt < 3; attempt++) {
          try {
            result = await HttpOverrides.runWithHttpOverrides(
              () => live.discover(targets, CancelToken()),
              _SmokeHttpOverrides(),
            );
            break;
          } on FilmDiscoveryRequestException catch (error) {
            stdout.writeln('Wikidata batch ${offset ~/ 3 + 1}: ${error.code}');
            if (!error.retryable || attempt == 2) break;
            final delay = error.retryAfter ?? const Duration(seconds: 6);
            if (delay > const Duration(seconds: 45)) break;
            await Future<void>.delayed(delay);
          }
        }
        if (result == null) {
          unsuccessful.addAll(targets);
          continue;
        }
        mapped.addAll(result.mappings);
        final now = DateTime.now();
        await store.enqueueFilmDiscovery(
          identities: {for (final work in targets) work.identity},
          now: now,
        );
        final requested = {
          for (final job in await store.dueFilmDiscovery(now))
            job: targets.singleWhere((work) => work.identity == job.identity),
        };
        await store.commitFilmDiscovery(
          provider: live.id,
          jobs: requested,
          result: result,
          now: now,
          cancelled: () => false,
        );
        await Future<void>.delayed(const Duration(seconds: 1));
      }
      int tp = 0, fp = 0, fn = 0, verified = 0;
      final decisions = <Map<String, Object?>>[];
      for (var i = 0; i < works.length; i++) {
        final left = works[i];
        final relations = await store.filmRelations(
          left.identity,
          forManagement: true,
        );
        for (var j = i + 1; j < works.length; j++) {
          final right = works[j];
          final expected = positives.contains((i, j));
          final observed = relations.automaticRelations.contains(
            right.identity,
          );
          final evaluable =
              !unsuccessful.contains(left) && !unsuccessful.contains(right);
          if (evaluable) {
            ++verified;
            if (observed && expected) ++tp;
            if (observed && !expected) ++fp;
            if (!observed && expected) ++fn;
          }
          decisions.add({
            'left': left.identity,
            'right': right.identity,
            'expected': expected,
            'actual': observed
                ? 'automatic'
                : !evaluable
                ? 'unverified'
                : relations.candidates.any(
                    (candidate) => candidate.target.identity == right.identity,
                  )
                ? 'review'
                : 'noEvidence',
            'evidence': [
              for (final item
                  in relations.evidence[right.identity] ??
                      const <FilmRelationEvidence>[])
                {
                  'owner': item.owner,
                  'target': item.externalTarget,
                  'property': item.property,
                  'revision': item.revision,
                  'reason': item.decision.name,
                },
            ],
          });
        }
      }
      stdout.writeln(
        jsonEncode({
          'pairs': decisions.length,
          'evaluable': verified,
          'truePositive': tp,
          'falsePositive': fp,
          'falseNegative': fn,
          'knownPositives': positives.length,
          'precision': tp + fp == 0 ? null : tp / (tp + fp),
          'recall': tp + fn == 0 ? null : tp / (tp + fn),
          'requests': live.requestCount,
          'elapsedMs': started.elapsedMilliseconds,
          'mappings': {
            for (final work in works)
              work.identity: [
                for (final mapping
                    in mapped[work] ?? const <FilmDiscoveryMapping>[])
                  {
                    'externalId': mapping.externalId,
                    'verified': mapping.verified,
                  },
              ],
          },
          'decisions': decisions,
        }),
      );
      expect(fp, 0);
      expect(verified, greaterThanOrEqualTo(30));
      expect(mapped[works[9]]?.any((row) => row.verified), isTrue);
      expect(mapped[works[10]]?.any((row) => row.verified), isTrue);
    },
    timeout: const Timeout(Duration(minutes: 4)),
    skip: !const bool.fromEnvironment('RUN_WIKIDATA_BENCHMARK'),
  );
}

class _PendingProvider implements FilmRelationProvider {
  final started = Completer<void>();
  final result = Completer<FilmDiscoveryResult>();
  CancelToken? token;
  @override
  String get id => 'wikidata';
  @override
  Future<FilmDiscoveryResult> discover(
    List<FilmDiscoveryLookup> lookups,
    CancelToken cancellation, {
    Set<String> previousOwners = const {},
  }) {
    token = cancellation;
    started.complete();
    return result.future;
  }

  @override
  void close() {}
}

class _SmokeHttpOverrides extends HttpOverrides {}
