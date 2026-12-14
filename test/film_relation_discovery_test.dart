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
import 'package:streampath/domain/services/bangumi_relation_provider.dart';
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
    _ => fact.name,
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
    bool Function()? cancelled,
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
      cancelled: cancelled ?? () => false,
    );
  }

  test('精确分型上映，确认与来源范围控制投影，反向证据不推导传递边', () async {
    await add(_a);
    await add(_b, source: 'local:b', review: true);
    await add(_c);
    await record(_facts(third: true));
    expect((await store.filmRelations(_a.identity)).relations, isEmpty);
    expect(await store.allFilmRelationEdges(), isEmpty);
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
      await store.allFilmRelationEdges(),
      contains((
        first: _b.identity,
        second: _a.identity,
        type: FilmRelationType.mainStory.name,
      )),
    );
    expect(await store.allFilmRelationEdges(sourceIds: {'local:a'}), isEmpty);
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
    expect(await store.allFilmRelationEdges(), isEmpty);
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
    expect((await store.allFilmRelationEdges()).single.type, 'other');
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
    await record(_facts(edge: false, revision: 4), cancelled: () => true);
    expect((await store.filmRelations(_a.identity)).relations, hasLength(1));
    await record(_facts(edge: false, revision: 4));
    expect((await store.filmRelations(_a.identity)).relations, isEmpty);
    await record(_facts(revision: 3));
    expect((await store.filmRelations(_a.identity)).relations, isEmpty);
  });

  test('提交最后阶段取消会完整回滚，保留已确认关系和待处理任务', () async {
    await add(_a);
    await add(_b);
    await record(_facts());
    final before = await store.allFilmRelationEdges();
    expect(before, hasLength(1));
    var checks = 0;
    await record(
      _facts(edge: false, revision: 2),
      cancelled: () => ++checks >= 4,
    );
    expect(checks, greaterThanOrEqualTo(4));
    expect(await store.allFilmRelationEdges(), before);
    expect(await store.dueFilmDiscovery(DateTime.now()), hasLength(1));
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

  test('启动时离线更新旧版 Bangumi 身份，保留季级关系审核与人工决定', () async {
    await add(_a);
    await add(_b);
    const revision = 1796159071000;
    const version = '0123456789012345678901234567890123456789';
    final folder = await Directory.systemTemp.createTemp('sp-bangumi-old-');
    addTearDown(() => folder.delete(recursive: true));
    await File(
      p.join(folder.path, 'index-$revision-1796159071000000-$version.json'),
    ).writeAsString(
      jsonEncode({
        'schema': 1,
        'revision': revision,
        'version': version,
        'subjects': [
          [
            11,
            2019,
            {},
            [
              ['tv', _a.id, 'season:1'],
            ],
          ],
          [
            12,
            2020,
            {},
            [
              ['tv', _a.id, 'season:2'],
            ],
          ],
          [
            13,
            2021,
            {},
            [
              ['tv', _a.id, 'unknown'],
            ],
          ],
          [
            21,
            2020,
            {},
            [
              ['movie', _b.id, 'wholeWork'],
            ],
          ],
        ],
        'claims': [
          [12, 21, 4],
        ],
      }),
    );
    final now = DateTime.now();
    await store.enqueueFilmDiscovery(
      provider: 'bangumi',
      identities: {_a.identity},
      now: now,
    );
    final job = (await store.dueFilmDiscovery(now, provider: 'bangumi')).single;
    await store.commitFilmDiscovery(
      provider: 'bangumi',
      jobs: {job: _a},
      result: FilmDiscoveryResult(
        mappings: {
          _a: [
            for (final id in ['11', '12', '13']) _map(_a, id, verified: false),
          ],
          _b: [_map(_b, '21')],
        },
        scopes: {
          (lookup: _a, externalId: '11'): parseFilmDiscoveryScope('season:1')!,
          (lookup: _a, externalId: '12'): parseFilmDiscoveryScope('season:2')!,
          (lookup: _a, externalId: '13'): unknownFilmDiscoveryScope,
        },
        entities: [
          for (final id in ['11', '13', '21'])
            _entity(id, [], revision: revision),
          _entity('12', [_claim('12', '21')], revision: revision),
        ],
        mappingVersion: version,
        reviewOnly: true,
        hits: {_a},
      ),
      now: now,
      cancelled: () => false,
    );
    expect(
      (await store.filmRelations(
        _a.identity,
        forManagement: true,
      )).identityCandidates,
      hasLength(3),
    );
    Future<void> choose(bool? accepted) => store.saveFilmRelations(
      _a.identity,
      edges: [],
      members: [],
      identityDecisions: [
        (provider: 'bangumi', externalId: '11', accept: accepted),
      ],
    );
    await choose(true);
    final discovery = FilmRelationDiscovery(
      store: store,
      providers: [BangumiFilmRelationProvider.managed(folder)],
      isBusy: () async => false,
      activeSources: () => null,
    );
    addTearDown(discovery.close);
    await discovery.start();
    expect(discovery.enabled, isFalse);
    final snapshot = await store.filmRelations(
      _a.identity,
      forManagement: true,
    );
    expect(
      {
        for (final item in snapshot.identityCandidates)
          item.externalId: item.selected,
      },
      {'11': true, '13': false},
    );
    expect(snapshot.relations, isEmpty);
    expect(
      snapshot.candidates.single.evidence.single.decision,
      FilmDiscoveryDecision.scoped,
    );
    expect(discovery.progress.candidates, 2);
    expect(
      discovery.progress.providerStates['bangumi']![FilmDiscoveryState.checked],
      1,
    );
    await choose(null);
    expect(
      (await store.filmRelations(
        _a.identity,
        forManagement: true,
      )).identityCandidates.single.externalId,
      '13',
    );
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
    await restoreVersion17Fixture(old);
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

  test('v17 带错误和冷却的任务迁入 Wikidata，各源独立失败、取消与重试', () async {
    await add(_a);
    final now = DateTime(2026, 12, 3);
    await store.enqueueFilmDiscovery(
      identities: {_a.identity},
      now: now,
      priority: true,
    );
    await store.close();
    final db = await databaseFactoryFfi.openDatabase(path);
    await restoreVersion17Fixture(db);
    final due = now.add(const Duration(hours: 1));
    await db.update('film_discovery_jobs', {
      'attempts': 2,
      'generation': 4,
      'due_at': due.millisecondsSinceEpoch,
      'error': 'network',
    });
    await db.insert('catalog_preferences', {
      'key': 'film_relation_discovery_provider_due',
      'value_json': '${due.millisecondsSinceEpoch}',
    });
    await db.setVersion(17);
    await db.close();
    store = await FilmCatalogStore.open(path);
    expect(await store.filmDiscoveryCooldown('wikidata'), due);
    expect(await store.filmDiscoveryCooldown('bangumi'), isNull);
    expect(await store.dueFilmDiscovery(now), isEmpty);
    final wiki = (await store.dueFilmDiscovery(due)).single;
    expect(wiki, (
      provider: 'wikidata',
      identity: _a.identity,
      generation: 4,
      attempts: 2,
    ));
    await store.enqueueFilmDiscovery(provider: 'bangumi', now: now);
    final bangumi = (await store.dueFilmDiscovery(
      now,
      provider: 'bangumi',
    )).single;
    await store.finishFilmDiscoveryJob(
      bangumi,
      FilmDiscoveryState.failed,
      due,
      error: 'offline',
    );
    final progress = await store.filmDiscoveryProgress();
    expect(progress.taskCount, 2);
    expect(progress.count(FilmDiscoveryState.queued), 1);
    expect(progress.providerStates['bangumi']?[FilmDiscoveryState.failed], 1);
    await store.enqueueFilmDiscovery(
      provider: 'bangumi',
      now: now,
      force: true,
      onlyFailed: true,
    );
    await store.cancelFilmDiscovery(provider: 'wikidata');
    expect(await store.dueFilmDiscovery(due), isEmpty);
    expect(
      await store.dueFilmDiscovery(now, provider: 'bangumi'),
      hasLength(1),
    );
    await store.clearFilmDiscovery(provider: 'wikidata');
    expect((await store.filmDiscoveryProgress()).taskCount, 1);
  });

  test('多源证据去重、冲突和季级关系共享审核口径', () async {
    await add(_a);
    await add(_b);
    await add(_c);
    await record(_facts());
    Future<void> bangumi({required bool reversed, bool scoped = false}) async {
      final now = DateTime.now();
      await store.enqueueFilmDiscovery(
        provider: 'bangumi',
        identities: {_a.identity},
        now: now,
        force: true,
      );
      final job = (await store.dueFilmDiscovery(
        now,
        provider: 'bangumi',
      )).single;
      await store.commitFilmDiscovery(
        provider: 'bangumi',
        jobs: {job: _a},
        now: now,
        cancelled: () => false,
        result: FilmDiscoveryResult(
          mappings: {
            _a: [_map(_a, '11')],
            _b: [_map(_b, '12')],
            _c: [_map(_c, '13')],
          },
          entities: [
            _entity('11', [
              if (!reversed) _claim('11', '12'),
              if (scoped) _claim('11', '13', fact: FilmDiscoveryFact.sequel),
            ]),
            _entity('12', [if (reversed) _claim('12', '11')]),
          ],
          hits: {_a},
          scopes: {
            if (scoped)
              (lookup: _a, externalId: '11'): (
                season: 2,
                firstEpisode: null,
                lastEpisode: null,
                wholeWork: false,
              ),
          },
        ),
      );
    }

    await bangumi(reversed: false);
    var snapshot = await store.filmRelations(_a.identity, forManagement: true);
    expect(snapshot.relations, hasLength(1));
    expect(await store.allFilmRelationEdges(), hasLength(1));
    expect(snapshot.evidence[_b.identity], hasLength(2));
    await bangumi(reversed: true);
    snapshot = await store.filmRelations(_a.identity, forManagement: true);
    expect(snapshot.relations, isEmpty);
    expect(await store.allFilmRelationEdges(), isEmpty);
    expect(
      snapshot.candidates.single.evidence.map((e) => e.decision),
      everyElement(FilmDiscoveryDecision.conflict),
    );
    expect((await store.filmDiscoveryProgress()).candidates, 1);
    expect(await store.filmDiscoveryReview(), hasLength(1));
    await bangumi(reversed: true, scoped: true);
    snapshot = await store.filmRelations(_a.identity, forManagement: true);
    expect(snapshot.relations.single.target.identity, _b.identity);
    expect(snapshot.candidates.single.target.identity, _c.identity);
    expect(snapshot.candidates.single.evidence.single.ownerScope.season, 2);
    expect(await store.allFilmRelationEdges(), hasLength(1));
    expect(await store.filmDiscoveryReview(), hasLength(1));
    await store.clearFilmDiscovery(provider: 'bangumi');
    expect((await store.filmRelations(_a.identity)).relations, hasLength(1));
  });

  test('SQLite 备份保留 Wikidata 并排除 Bangumi 任务、证据与启用偏好', () async {
    await add(_a);
    await add(_b);
    await record(_facts());
    final now = DateTime.now();
    await store.setFilmDiscoveryProviderEnabled('bangumi', true);
    await store.saveFilmDiscoveryCooldown(
      'bangumi',
      now.millisecondsSinceEpoch,
    );
    await store.enqueueFilmDiscovery(
      provider: 'bangumi',
      identities: {_a.identity},
      now: now,
    );
    final job = (await store.dueFilmDiscovery(now, provider: 'bangumi')).single;
    await store.commitFilmDiscovery(
      provider: 'bangumi',
      jobs: {job: _a},
      now: now,
      cancelled: () => false,
      result: FilmDiscoveryResult(
        mappings: {
          _a: [_map(_a, '10')],
          _b: [_map(_b, '11')],
        },
        entities: [
          _entity('10', [_claim('10', '11')]),
        ],
        hits: {_a},
      ),
    );
    final original = await store.filmRelations(_a.identity);
    expect(original.evidence[_b.identity], hasLength(2));
    final path = p.join(temp.path, 'user-copy.db');
    await store.backupTo(path);
    final backup = await FilmCatalogStore.open(path);
    try {
      final snapshot = await backup.filmRelations(_a.identity);
      expect(snapshot.evidence[_b.identity]!.single.provider, 'wikidata');
      expect((await backup.filmDiscoveryProgress()).taskCount, 1);
      expect(await backup.filmDiscoveryProviderEnabled('bangumi'), isFalse);
      expect(await backup.filmDiscoveryCooldown('bangumi'), isNull);
    } finally {
      await backup.close();
    }
    expect(
      (await store.filmRelations(_a.identity)).evidence[_b.identity],
      hasLength(2),
    );
  });

  test('已安装 Bangumi 的精确电影证据进入审核', () async {
    await add(_b);
    await add(_c);
    final now = DateTime.now();
    await store.enqueueFilmDiscovery(
      provider: 'bangumi',
      identities: {_b.identity},
      now: now,
    );
    final job = (await store.dueFilmDiscovery(now, provider: 'bangumi')).single;
    await store.commitFilmDiscovery(
      provider: 'bangumi',
      jobs: {job: _b},
      now: now,
      cancelled: () => false,
      result: FilmDiscoveryResult(
        mappings: {
          _b: [_map(_b, '10')],
          _c: [_map(_c, '11')],
        },
        entities: [
          _entity('10', [
            _claim('10', '11', fact: FilmDiscoveryFact.alternative),
          ]),
        ],
        hits: {_b},
        reviewOnly: true,
      ),
    );
    final snapshot = await store.filmRelations(
      _b.identity,
      forManagement: true,
    );
    expect(snapshot.relations, isEmpty);
    expect(
      snapshot.candidates.single.suggestedType,
      FilmRelationType.alternative,
    );
    expect(
      snapshot.candidates.single.evidence.single.decision,
      FilmDiscoveryDecision.reviewOnly,
    );
    final reviews = await store.filmDiscoveryReview(
      provider: 'bangumi',
      reason: FilmDiscoveryDecision.reviewOnly,
    );
    expect(reviews, hasLength(1));
  });

  test('有问题的根拆分为独立失败，另一数据源完成同一作品', () async {
    await add(_a);
    await add(_b);
    await store.setFilmDiscoveryEnabled(true);
    await store.setFilmDiscoveryProviderEnabled('bangumi', true);
    final wiki = _FixtureProvider('wikidata', (keys) {
      if (keys.contains(_a)) {
        throw const FilmDiscoveryRequestException(
          'missingEntity',
          isolateItems: true,
        );
      }
      return const FilmDiscoveryResult(mappings: {}, entities: [], hits: {});
    });
    final anime = _FixtureProvider(
      'bangumi',
      (keys) => const FilmDiscoveryResult(mappings: {}, entities: [], hits: {}),
    );
    final service = FilmRelationDiscovery(
      store: store,
      providers: [wiki, anime],
      isBusy: () async => false,
      activeSources: () => {'local:a'},
    );
    addTearDown(service.close);
    final complete = Completer<void>();
    service.addListener(() {
      final state = service.progress.providerStates;
      if (state['bangumi']?[FilmDiscoveryState.noEvidence] == 2 &&
          state['wikidata']?[FilmDiscoveryState.failed] == 1 &&
          !complete.isCompleted) {
        complete.complete();
      }
    });
    await service.start();
    await service.discover();
    await complete.future.timeout(const Duration(seconds: 8));
    expect(wiki.calls.map((batch) => batch.length), [2, 1, 1]);
    expect(anime.calls.single, unorderedEquals([_a, _b]));
    expect(
      service.progress.providerStates['wikidata']?[FilmDiscoveryState
          .noEvidence],
      1,
    );
    await service.setProviderEnabled('bangumi', false);
    expect(service.providerEnabled('bangumi'), isFalse);
    expect(service.providerEnabled('wikidata'), isTrue);
    await service.close();
  });

  test('Wikidata 批量与兼容接口投影一致，冷缓存请求减半且热读复用实体', () async {
    final works = [
      for (var i = 1; i <= 10; i++) (type: _movie, id: 140000 + i),
    ];
    final legacyClient = _wikidataFixture(works, legacy: true);
    final batchClient = _wikidataFixture(works);
    final legacy = WikidataFilmRelationProvider(
      version: 'test',
      client: legacyClient,
    );
    final batch = WikidataFilmRelationProvider(
      version: 'test',
      client: batchClient,
    );
    addTearDown(legacy.close);
    addTearDown(batch.close);
    final oldClock = Stopwatch()..start();
    final original = await legacy.discover(works, CancelToken());
    final legacyMs = oldClock.elapsedMilliseconds;
    final batchClock = Stopwatch()..start();
    final result = await batch.discover(works, CancelToken());
    final batchMs = batchClock.elapsedMilliseconds;
    expect(result.mappings, original.mappings);
    expect(result.entityRevisions, original.entityRevisions);
    expect(
      result.entities.map((entity) => entity.id),
      original.entities.map((entity) => entity.id),
    );
    final oldRequests = legacy.requestCount - 1;
    final coldRequests = batch.requestCount;
    expect(oldRequests, 12);
    expect(coldRequests, 3);
    final warmClock = Stopwatch()..start();
    await batch.discover(works, CancelToken());
    final warmRequests = batch.requestCount - coldRequests;
    expect(warmRequests, 2);
    expect(batch.cacheHits, 10);
    stdout.writeln(
      'Wikidata fixture: compatibility $oldRequests requests / ${legacyMs}ms, '
      'batch $coldRequests requests / ${batchMs}ms, '
      'warm $warmRequests requests / ${warmClock.elapsedMilliseconds}ms.',
    );
  });

  test('Action API maxlag 遵守冷却，缺失实体可独立隔离', () async {
    final limited = WikidataFilmRelationProvider(
      version: 'test',
      client: _wikidataFixture([_b], actionError: 'maxlag'),
    );
    addTearDown(limited.close);
    await expectLater(
      limited.discover([_b], CancelToken()),
      throwsA(
        isA<FilmDiscoveryRequestException>()
            .having((error) => error.code, 'code', 'maxlag')
            .having(
              (error) => error.retryAfter,
              'retryAfter',
              const Duration(seconds: 30),
            )
            .having((error) => error.isolateItems, 'isolateItems', false),
      ),
    );
    expect(limited.requestCount, 2);
    final missing = WikidataFilmRelationProvider(
      version: 'test',
      client: _wikidataFixture([_b], actionError: 'missing'),
    );
    addTearDown(missing.close);
    await expectLater(
      missing.discover([_b], CancelToken()),
      throwsA(
        isA<FilmDiscoveryRequestException>()
            .having((error) => error.code, 'code', 'missingEntity')
            .having((error) => error.isolateItems, 'isolateItems', true),
      ),
    );
    expect(missing.requestCount, 2);
  });

  test('查询服务持续延迟后等待完整冷却才使用官方实体兼容读取', () async {
    var now = DateTime(2026, 12, 3);
    final provider = WikidataFilmRelationProvider(
      version: 'test',
      clock: () => now,
      client: _wikidataFixture([_b], actionError: 'queryServiceLag'),
    );
    addTearDown(provider.close);
    final lag = throwsA(
      isA<FilmDiscoveryRequestException>().having(
        (error) => error.code,
        'code',
        'maxlag',
      ),
    );
    await expectLater(provider.discover([_b], CancelToken()), lag);
    await expectLater(provider.discover([_b], CancelToken()), lag);
    expect(provider.requestCount, 2);
    now = now.add(const Duration(seconds: 30));
    await expectLater(provider.discover([_b], CancelToken()), lag);
    await expectLater(provider.discover([_b], CancelToken()), lag);
    expect(provider.requestCount, 4);
    now = now.add(const Duration(seconds: 30));
    final result = await provider.discover([_b], CancelToken());
    expect(result.mappings[_b]!.single.verified, isTrue);
    expect(provider.requestCount, 7);
  });

  test('外部系列与 V1 独立，后台新增成员时保留这次拖动顺序', () async {
    await add(_a);
    await add(_b);
    await add(_c);
    await record(_facts(series: true));
    final before = await store.filmRelations(_a.identity);
    expect(before.selectedSeries?.id, 'auto:wikidata:Q9');
    expect(
      (await store.filmRelationSeriesMemberships()).where(
        (member) => member.id == before.selectedSeries?.id,
      ),
      hasLength(2),
    );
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
      providers: [provider],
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
      providers: [provider],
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
      final result = await _runPublicWikidataSmoke(live, [
        original,
        spinoff,
        film,
      ]);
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
        result: result,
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
      final result = await _runPublicWikidataSmoke(live, [first, second]);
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

class _FixtureProvider implements FilmRelationProvider {
  _FixtureProvider(this.id, this.answer);

  @override
  final String id;
  final FilmDiscoveryResult Function(List<FilmDiscoveryLookup>) answer;
  final calls = <List<FilmDiscoveryLookup>>[];

  @override
  Future<FilmDiscoveryResult> discover(
    List<FilmDiscoveryLookup> lookups,
    CancelToken cancellation, {
    Set<String> previousOwners = const {},
  }) async {
    calls.add(lookups);
    return answer(lookups);
  }

  @override
  void close() {}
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

Future<FilmDiscoveryResult> _runPublicWikidataSmoke(
  WikidataFilmRelationProvider provider,
  List<FilmDiscoveryLookup> works,
) async {
  for (var attempt = 1; ; attempt++) {
    try {
      return await HttpOverrides.runWithHttpOverrides(
        () => provider.discover(works, CancelToken()),
        _SmokeHttpOverrides(),
      );
    } on FilmDiscoveryRequestException catch (error) {
      if (!error.retryable || attempt == 3) rethrow;
      final delay = error.retryAfter ?? const Duration(seconds: 6);
      if (delay > const Duration(seconds: 30)) rethrow;
      await Future<void>.delayed(delay);
    }
  }
}

class _SmokeHttpOverrides extends HttpOverrides {}

Dio _wikidataFixture(
  List<FilmDiscoveryLookup> works, {
  bool legacy = false,
  String? actionError,
}) {
  final dio = Dio();
  Map<String, Object> snak(Object value) => {
    'rank': 'normal',
    'mainsnak': {
      'snaktype': 'value',
      'datavalue': {'value': value},
    },
  };
  final entities = {
    for (var i = 0; i < works.length; i++)
      'Q${i + 1}': {
        'id': 'Q${i + 1}',
        'type': 'item',
        'lastrevid': i + 1,
        'claims': {
          'P31': [
            snak({'id': 'Q11424'}),
          ],
          'P4947': [snak('${works[i].id}')],
        },
      },
  };
  dio.interceptors.add(
    InterceptorsWrapper(
      onRequest: (request, handler) {
        final query = request.queryParameters['query'] as String?;
        final body = <String, Object>{};
        if (query != null) {
          body['results'] = {
            'bindings': [
              if (query.contains('VALUES (?property ?value ?kind ?id)'))
                for (var i = 0; i < works.length; i++)
                  if (query.contains('"${works[i].id}"'))
                    {
                      'work': {
                        'value': 'http://www.wikidata.org/entity/Q${i + 1}',
                      },
                      'kind': {'value': 'movie'},
                      'id': {'value': '${works[i].id}'},
                    },
            ],
          };
        } else if (request.queryParameters['action'] == 'wbgetentities') {
          expect(request.queryParameters['maxlag'], '5');
          final ids = (request.queryParameters['ids'] as String).split('|');
          expect(ids.length, lessThanOrEqualTo(10));
          if (legacy ||
              actionError == 'maxlag' ||
              actionError == 'queryServiceLag') {
            body['error'] = {
              'code': legacy ? 'nosuchmodule' : 'maxlag',
              if (actionError == 'queryServiceLag')
                'type': 'wikibase-queryservice',
            };
          } else {
            body['entities'] = {
              for (final id in ids)
                id: actionError == 'missing'
                    ? {'id': id, 'missing': ''}
                    : entities[id],
            };
          }
        } else {
          final id = request.uri.pathSegments.last.split('.').first;
          body['entities'] = {id: entities[id]};
        }
        const headers = {
          'content-type': ['application/json'],
          'retry-after': ['30'],
        };
        handler.resolve(
          Response<ResponseBody>(
            requestOptions: request,
            statusCode: 200,
            headers: Headers.fromMap(headers),
            data: ResponseBody.fromString(
              jsonEncode(body),
              200,
              headers: headers,
            ),
          ),
        );
      },
    ),
  );
  return dio;
}
