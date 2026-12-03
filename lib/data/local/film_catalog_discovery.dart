part of 'film_catalog_store.dart';

const _filmDiscoveryEnabledKey = 'film_relation_discovery_enabled';
const _filmDiscoveryPausedKey = 'film_relation_discovery_paused';
const _filmDiscoveryCacheTables = [
  'film_discovery_entities',
  'film_discovery_mappings',
  'film_discovery_claims',
  'film_discovery_jobs',
];

const _filmDiscoveryLabelsColumn =
    'ALTER TABLE film_discovery_entities ADD COLUMN labels_json TEXT';

const _filmDiscoverySchema = [
  'ALTER TABLE film_relation_edges ADD COLUMN auto_override INTEGER NOT NULL DEFAULT 0',
  '''CREATE TABLE film_discovery_entities (
    provider TEXT NOT NULL, external_id TEXT NOT NULL, revision INTEGER NOT NULL,
    series_label TEXT, checked_at INTEGER NOT NULL,
    PRIMARY KEY(provider,external_id))''',
  '''CREATE TABLE film_discovery_mappings (
    provider TEXT NOT NULL, identity TEXT NOT NULL, external_id TEXT NOT NULL,
    verified INTEGER NOT NULL, year INTEGER,
    PRIMARY KEY(provider,identity,external_id))''',
  'CREATE INDEX film_discovery_mappings_external ON film_discovery_mappings(provider,external_id,identity)',
  '''CREATE TABLE film_discovery_claims (
    provider TEXT NOT NULL, owner TEXT NOT NULL, statement TEXT NOT NULL,
    target TEXT NOT NULL, fact TEXT NOT NULL, property TEXT NOT NULL,
    rank TEXT NOT NULL, qualified INTEGER NOT NULL, reference TEXT,
    PRIMARY KEY(provider,owner,statement))''',
  'CREATE INDEX film_discovery_claims_target ON film_discovery_claims(provider,target,fact)',
  'CREATE INDEX film_discovery_claims_fact ON film_discovery_claims(fact,provider,owner)',
  '''CREATE TABLE film_discovery_jobs (
    identity TEXT PRIMARY KEY, state TEXT NOT NULL, attempts INTEGER NOT NULL,
    due_at INTEGER NOT NULL, priority INTEGER NOT NULL, generation INTEGER NOT NULL,
    error TEXT)''',
  'CREATE INDEX film_discovery_jobs_due ON film_discovery_jobs(state,due_at,priority)',
  '''CREATE TABLE film_relation_rejections (
    first_identity TEXT NOT NULL, second_identity TEXT NOT NULL,
    PRIMARY KEY(first_identity,second_identity), CHECK(first_identity < second_identity))''',
  'CREATE INDEX film_relation_rejections_second ON film_relation_rejections(second_identity)',
  '''CREATE TABLE film_discovery_choices (
    provider TEXT NOT NULL, identity TEXT NOT NULL, external_id TEXT NOT NULL,
    accepted INTEGER NOT NULL CHECK(accepted IN (0,1)),
    PRIMARY KEY(provider,identity,external_id))''',
  'CREATE UNIQUE INDEX film_discovery_choice_identity ON film_discovery_choices(provider,identity) WHERE accepted=1',
  'CREATE UNIQUE INDEX film_discovery_choice_external ON film_discovery_choices(provider,external_id) WHERE accepted=1',
];

String _sqlList(int length) => List.filled(length, '?').join(',');

const _discoveryWorkFilter = '''
  w.tmdb_id>0 AND w.media_type IN ('movie','tv')
  AND w.identity_key='tmdb:' || w.media_type || ':' || w.tmdb_id
''';

int _discoveryTime(DateTime time) => time.millisecondsSinceEpoch;

extension FilmCatalogDiscovery on FilmCatalogStore {
  Future<bool> filmDiscoveryEnabled() async =>
      await preference(_filmDiscoveryEnabledKey) == true;

  Future<void> cacheFilmDiscoveryLabels(
    String provider,
    Map<String, Map<String, String>> labels,
  ) async {
    final batch = _db.batch();
    for (final entry in labels.entries) {
      batch.update(
        'film_discovery_entities',
        {'labels_json': jsonEncode(entry.value)},
        where: 'provider=? AND external_id=? AND labels_json IS NULL',
        whereArgs: [provider, entry.key],
      );
    }
    await batch.commit(noResult: true);
  }

  Future<bool> filmDiscoveryPaused() async =>
      await preference(_filmDiscoveryPausedKey) == true;

  Future<void> setFilmDiscoveryEnabled(bool value) =>
      _writeDiscoveryPreference(_filmDiscoveryEnabledKey, value);

  Future<void> saveFilmDiscoveryCooldown(String key, int due) async {
    await _db.insert('catalog_preferences', {
      'key': key,
      'value_json': jsonEncode(due),
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  Future<void> setFilmDiscoveryPaused(bool value) =>
      _writeDiscoveryPreference(_filmDiscoveryPausedKey, value);

  Future<void> _writeDiscoveryPreference(String key, bool value) async {
    await _db.insert('catalog_preferences', {
      'key': key,
      'value_json': jsonEncode(value),
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  Future<int> enqueueFilmDiscovery({
    Set<String>? identities,
    Set<int>? workIds,
    int? rootId,
    String? sourceId,
    Set<String>? sourceIds,
    required DateTime now,
    bool priority = false,
    bool force = false,
    bool reuseCached = false,
  }) async {
    if (identities?.isEmpty == true ||
        workIds?.isEmpty == true ||
        sourceIds?.isEmpty == true) {
      return 0;
    }
    final due = _discoveryTime(now);
    var added = 0;
    var cursor = '';
    for (;;) {
      final result = await _db.transaction((txn) async {
        final rows = await txn.rawQuery(
          '''
          SELECT w.identity_key FROM works w
          WHERE $_discoveryWorkFilter AND w.identity_key>?
            AND ${_relationAvailability(sourceId, sourceIds, verified: true, rootId: rootId)}
            ${identities == null ? '' : 'AND w.identity_key IN (${_sqlList(identities.length)})'}
            ${workIds == null ? '' : 'AND w.id IN (${_sqlList(workIds.length)})'}
            ${reuseCached ? '''
              AND NOT EXISTS (SELECT 1 FROM film_discovery_mappings m
                JOIN film_discovery_entities e ON e.provider=m.provider AND e.external_id=m.external_id
                WHERE m.identity=w.identity_key AND m.verified=1 AND e.checked_at>=?
                AND EXISTS (SELECT 1 FROM film_discovery_claims c
                  WHERE c.provider=m.provider AND c.owner=m.external_id))
            ''' : ''}
          ORDER BY w.identity_key LIMIT 100
        ''',
          [
            cursor,
            ..._relationScopeArgs(sourceId, sourceIds, rootId: rootId),
            ...?identities,
            ...?workIds,
            if (reuseCached) due - const Duration(days: 21).inMilliseconds,
          ],
        );
        var count = 0;
        for (final row in rows) {
          final identity = row['identity_key'] as String;
          count += await txn.rawUpdate(
            '''
            INSERT INTO film_discovery_jobs(identity,state,attempts,due_at,priority,generation)
            VALUES (?, 'queued',0,?,?,1)
            ON CONFLICT(identity) DO UPDATE SET
              state='queued', attempts=0, due_at=excluded.due_at, error=NULL,
              priority=MAX(priority,excluded.priority),generation=generation+1
            WHERE film_discovery_jobs.state<>'queued' AND (? OR due_at<=?)
              OR film_discovery_jobs.state='queued' AND ? AND priority=0
          ''',
            [
              identity,
              due,
              priority ? 1 : 0,
              force ? 1 : 0,
              due,
              priority ? 1 : 0,
            ],
          );
        }
        return (rows: rows, count: count);
      });
      added += result.count;
      if (result.rows.length < 100) return added;
      cursor = result.rows.last['identity_key'] as String;
      await Future<void>.delayed(Duration.zero);
    }
  }

  Future<List<FilmDiscoveryJob>> dueFilmDiscovery(DateTime now) async {
    final rows = await _db.query(
      'film_discovery_jobs',
      columns: ['identity', 'generation', 'attempts'],
      where: "state='queued' AND due_at<=?",
      whereArgs: [_discoveryTime(now)],
      orderBy: 'priority DESC,due_at,identity',
      limit: 10,
    );
    return [
      for (final row in rows)
        (
          identity: row['identity'] as String,
          generation: row['generation'] as int,
          attempts: row['attempts'] as int,
        ),
    ];
  }

  Future<DateTime?> nextFilmDiscovery() async {
    final rows = await _db.rawQuery(
      "SELECT MIN(due_at) AS due FROM film_discovery_jobs WHERE state='queued'",
    );
    final due = rows.single['due'] as int?;
    return due == null ? null : DateTime.fromMillisecondsSinceEpoch(due);
  }

  Future<FilmDiscoveryProgress> filmDiscoveryProgress({
    FilmDiscoveryProgress? cached,
    Set<String>? sourceIds,
  }) async {
    final rows = await _db.rawQuery(
      'SELECT state,COUNT(*) AS n FROM film_discovery_jobs GROUP BY state',
    );
    final states = {
      for (final row in rows)
        FilmDiscoveryState.values.byName(row['state'] as String):
            row['n'] as int,
    };
    if (cached != null) {
      return FilmDiscoveryProgress(
        states: states,
        relations: cached.relations,
        candidates: cached.candidates,
        series: cached.series,
      );
    }
    final counts = (await _db.rawQuery(
      '''
      WITH ${_discoveryReviewSql(null, sourceIds)}, groups AS (
        SELECT a.series_id FROM ($_discoverySeriesMembers) a
        JOIN works w ON w.identity_key=a.work_identity
        LEFT JOIN film_series_members m ON m.series_id=a.series_id AND m.work_identity=a.work_identity
        WHERE COALESCE(m.excluded,0)=0 AND ${_relationAvailability(null, sourceIds, verified: true)}
        GROUP BY a.series_id HAVING COUNT(*)>=2
      )
      SELECT (SELECT COUNT(*) FROM effective_pairs WHERE types=1) AS relations,
        (SELECT COUNT(*) FROM review_items) AS candidates,
        (SELECT COUNT(*) FROM groups) AS series
    ''',
      [
        ..._discoveryReviewArgs(null, sourceIds),
        ..._relationScopeArgs(null, sourceIds),
      ],
    )).single;
    return FilmDiscoveryProgress(
      states: states,
      relations: counts['relations'] as int,
      candidates: counts['candidates'] as int,
      series: counts['series'] as int,
    );
  }

  Future<List<FilmDiscoveryReviewItem>> filmDiscoveryReview({
    String? sourceId,
    Set<String>? sourceIds,
    int limit = 50,
    int offset = 0,
  }) async {
    final rows = await _db.rawQuery(
      '''
      WITH ${_discoveryReviewSql(sourceId, sourceIds)}
      SELECT w.*, r.target AS review_target, target.title AS review_title,
        target.year AS review_year
      FROM review_items r
      JOIN works w ON w.identity_key=r.anchor
      LEFT JOIN works target ON target.identity_key=r.target
      ORDER BY w.title COLLATE NOCASE, w.identity_key,
        target.title COLLATE NOCASE, target.identity_key
      LIMIT ? OFFSET ?
    ''',
      [..._discoveryReviewArgs(sourceId, sourceIds), limit, offset],
    );
    return [
      for (final row in rows)
        (
          work: FilmWork.fromRow(row),
          targetIdentity: row['review_target'] as String?,
          targetTitle: row['review_title'] as String?,
          targetYear: row['review_year'] as int?,
        ),
    ];
  }

  Future<void> finishFilmDiscoveryJob(
    FilmDiscoveryJob job,
    FilmDiscoveryState state,
    DateTime due, {
    String? error,
  }) => _finishDiscoveryJob(_db, job, state, due, error: error);

  Future<void> cancelFilmDiscovery() async {
    await _db.rawUpdate('''
      UPDATE film_discovery_jobs SET state='cancelled',generation=generation+1,due_at=0
      WHERE state='queued'
    ''');
  }

  Future<void> clearFilmDiscovery() async {
    await _db.transaction((txn) async {
      for (final table in _filmDiscoveryCacheTables.reversed) {
        await txn.delete(table);
      }
    });
    _notifyFilmRelations();
  }

  Future<Set<String>> previousFilmDiscoveryOwners(
    String provider,
    Iterable<FilmDiscoveryLookup> lookups,
  ) async {
    final ids = lookups.map((lookup) => lookup.identity).toList();
    if (ids.isEmpty) return {};
    final rows = await _db.rawQuery(
      '''
      SELECT DISTINCT c.owner FROM film_discovery_mappings m
      JOIN film_discovery_claims c ON c.provider=m.provider AND c.target=m.external_id
      WHERE m.provider=? AND m.identity IN (${_sqlList(ids.length)}) AND c.fact<>'membership'
    ''',
      [provider, ...ids],
    );
    return {for (final row in rows) row['owner'] as String};
  }

  Future<void> commitFilmDiscovery({
    required String provider,
    required Map<FilmDiscoveryJob, FilmDiscoveryLookup> jobs,
    required FilmDiscoveryResult result,
    required DateTime now,
    required bool Function() cancelled,
    Set<String>? sourceIds,
  }) async {
    final changed = await _db.transaction((txn) async {
      if (cancelled()) return <String>{};
      final accepted = <FilmDiscoveryJob, FilmDiscoveryLookup>{};
      for (final entry in jobs.entries) {
        final rows = await txn.rawQuery(
          '''
          SELECT 1 FROM film_discovery_jobs j JOIN works w ON w.identity_key=j.identity
          WHERE j.identity=? AND j.generation=? AND j.state='queued'
          AND ${_relationAvailability(null, sourceIds, verified: true)}
        ''',
          [
            entry.key.identity,
            entry.key.generation,
            ..._relationScopeArgs(null, sourceIds),
          ],
        );
        if (rows.isNotEmpty) {
          accepted[entry.key] = entry.value;
        } else {
          await _finishDiscoveryJob(
            txn,
            entry.key,
            FilmDiscoveryState.skipped,
            now,
          );
        }
      }
      if (cancelled() || accepted.length != jobs.length) return <String>{};
      final keys = {
        for (final entity in result.entities) entity.id,
        for (final entity in result.entities)
          for (final claim in entity.claims) claim.target,
        for (final mappings in result.mappings.values)
          for (final mapping in mappings) mapping.externalId,
      };
      for (final lookup in result.mappings.keys) {
        final rows = await txn.query(
          'film_discovery_mappings',
          columns: ['external_id'],
          where: 'provider=? AND identity=?',
          whereArgs: [provider, lookup.identity],
        );
        keys.addAll(rows.map((row) => row['external_id'] as String));
      }
      final affected = await _affectedDiscoveryWorks(txn, provider, keys);
      final nowMs = _discoveryTime(now);
      final batch = txn.batch();
      result.mappings.forEach((lookup, mappings) {
        batch.delete(
          'film_discovery_mappings',
          where: 'provider=? AND identity=?',
          whereArgs: [provider, lookup.identity],
        );
        for (final mapping in mappings) {
          batch.insert('film_discovery_mappings', {
            'provider': provider,
            'identity': lookup.identity,
            'external_id': mapping.externalId,
            'verified': mapping.verified ? 1 : 0,
            'year': mapping.year,
          });
        }
        affected.add(lookup.identity);
      });
      for (final entity in result.entities) {
        final present = await txn.query(
          'film_discovery_entities',
          columns: ['revision'],
          where: 'provider=? AND external_id=?',
          whereArgs: [provider, entity.id],
        );
        if (present.isNotEmpty &&
            (present.single['revision'] as int) > entity.revision) {
          continue;
        }
        batch.insert('film_discovery_entities', {
          'provider': provider,
          'external_id': entity.id,
          'revision': entity.revision,
          'series_label': entity.seriesLabel,
          'labels_json': jsonEncode(entity.labels),
          'checked_at': nowMs,
        }, conflictAlgorithm: ConflictAlgorithm.replace);
        batch.delete(
          'film_discovery_claims',
          where: 'provider=? AND owner=?',
          whereArgs: [provider, entity.id],
        );
        for (final claim in entity.claims) {
          batch.insert('film_discovery_claims', {
            'provider': provider,
            'owner': entity.id,
            'statement': claim.id,
            'target': claim.target,
            'fact': claim.fact.name,
            'property': claim.property,
            'rank': claim.rank,
            'qualified': claim.qualified ? 1 : 0,
            'reference': claim.reference,
          });
        }
      }
      if (cancelled()) return <String>{};
      await batch.commit(noResult: true);
      affected.addAll(await _affectedDiscoveryWorks(txn, provider, keys));
      for (final entry in accepted.entries) {
        final hit = result.hits.contains(entry.value);
        await _finishDiscoveryJob(
          txn,
          entry.key,
          hit ? FilmDiscoveryState.checked : FilmDiscoveryState.noEvidence,
          now.add(Duration(days: hit ? 21 : 5)),
        );
      }
      if (cancelled()) throw const FilmCatalogException('cancelled');
      return affected;
    });
    if (changed.isNotEmpty) _notifyFilmRelations(changed);
  }
}

String _discoveryReviewSql(String? sourceId, Set<String>? sourceIds) =>
    '''
  pairs AS (
    SELECT MIN(a.identity,b.identity) AS first, MAX(a.identity,b.identity) AS second,
      CASE WHEN c.fact='spinOff' AND c.qualified=0 AND a.verified=1 AND b.verified=1
        AND (a.year IS NULL OR aw.year IS NULL OR ABS(a.year-aw.year)<=1)
        AND (b.year IS NULL OR w.year IS NULL OR ABS(b.year-w.year)<=1)
        THEN CASE WHEN a.identity<b.identity THEN 1 ELSE 2 END END AS directed
    FROM film_discovery_claims c
    JOIN film_discovery_mappings a ON a.provider=c.provider AND a.external_id=c.owner
    JOIN film_discovery_mappings b ON b.provider=c.provider AND b.external_id=c.target
    JOIN film_discovery_entities e ON e.provider=c.provider AND e.external_id=c.owner
    JOIN works aw ON aw.identity_key=a.identity
    JOIN works w ON w.identity_key=b.identity
    WHERE c.fact<>'membership' AND a.identity<>b.identity
      AND ${_discoveryChoiceAllowed('a')} AND ${_discoveryChoiceAllowed('b')}
      AND ${_relationAvailability(sourceId, sourceIds, verified: true)}
      AND ${_relationAvailability(sourceId, sourceIds, verified: true, workAlias: 'aw')}
  ), effective_pairs AS (
    SELECT p.first,p.second,COUNT(DISTINCT p.directed) AS types FROM pairs p
    WHERE NOT EXISTS (SELECT 1 FROM film_relation_edges e
      WHERE e.first_identity=p.first AND e.second_identity=p.second)
    AND NOT EXISTS (SELECT 1 FROM film_relation_rejections r
      WHERE r.first_identity=p.first AND r.second_identity=p.second)
    GROUP BY p.first,p.second
  ), review_items AS (
    SELECT first AS anchor,second AS target FROM effective_pairs WHERE types<>1
    UNION ALL
    SELECT DISTINCT m.identity,NULL FROM film_discovery_mappings m
    JOIN works w ON w.identity_key=m.identity
    WHERE m.verified=0
      AND ${_discoveryChoiceAllowed('m')}
      AND NOT EXISTS (SELECT 1 FROM film_discovery_choices c
        WHERE c.provider=m.provider AND c.identity=m.identity AND c.external_id=m.external_id)
      AND ${_relationAvailability(sourceId, sourceIds, verified: true)}
  )
''';

List<Object> _discoveryReviewArgs(String? sourceId, Set<String>? sourceIds) => [
  for (var i = 0; i < 3; i++) ..._relationScopeArgs(sourceId, sourceIds),
];

Future<void> _finishDiscoveryJob(
  DatabaseExecutor db,
  FilmDiscoveryJob job,
  FilmDiscoveryState state,
  DateTime due, {
  String? error,
}) async {
  await db.update(
    'film_discovery_jobs',
    {
      'state': state.name,
      'due_at': _discoveryTime(due),
      'attempts': error == null ? 0 : job.attempts + 1,
      'error': error,
    },
    where: "identity=? AND generation=? AND state='queued'",
    whereArgs: [job.identity, job.generation],
  );
}

Future<Set<String>> _affectedDiscoveryWorks(
  DatabaseExecutor db,
  String provider,
  Set<String> keys,
) async {
  if (keys.isEmpty) return {};
  if (keys.length > 200) {
    final ids = keys.toList();
    final affected = <String>{};
    for (var offset = 0; offset < ids.length; offset += 200) {
      affected.addAll(
        await _affectedDiscoveryWorks(
          db,
          provider,
          ids.skip(offset).take(200).toSet(),
        ),
      );
    }
    return affected;
  }
  final args = _sqlList(keys.length);
  final rows = await db.rawQuery(
    '''
    WITH touched(id) AS (
      SELECT external_id FROM film_discovery_mappings WHERE provider=? AND external_id IN ($args)
      UNION SELECT owner FROM film_discovery_claims WHERE provider=? AND target IN ($args)
      UNION SELECT target FROM film_discovery_claims WHERE provider=? AND owner IN ($args)
    ), related(id) AS (
      SELECT id FROM touched UNION
      SELECT owner FROM film_discovery_claims WHERE provider=? AND fact='membership' AND target IN touched
    )
    SELECT DISTINCT identity FROM film_discovery_mappings WHERE provider=? AND external_id IN related
  ''',
    [
      provider,
      ...keys,
      provider,
      ...keys,
      provider,
      ...keys,
      provider,
      provider,
    ],
  );
  return rows.map((row) => row['identity'] as String).toSet();
}

(String, String) _discoveryPair(String a, String b) =>
    a.compareTo(b) < 0 ? (a, b) : (b, a);

String _discoveryChoiceAllowed(String mapping) =>
    '''
  NOT EXISTS (SELECT 1 FROM film_discovery_choices ch
    WHERE ch.provider=$mapping.provider AND (
      (ch.identity=$mapping.identity AND ch.external_id=$mapping.external_id AND ch.accepted=0)
      OR (ch.identity=$mapping.identity AND ch.external_id<>$mapping.external_id AND ch.accepted=1)
      OR (ch.external_id=$mapping.external_id AND ch.identity<>$mapping.identity AND ch.accepted=1)
    ))
''';

final _discoverySeriesMembers =
    '''
  SELECT DISTINCT ('auto:' || c.provider || ':' || c.target) AS series_id,
    c.provider, e.series_label AS name, m.identity AS work_identity
  FROM film_discovery_claims c
  JOIN film_discovery_mappings m ON m.provider=c.provider AND m.external_id=c.owner AND m.verified=1
  JOIN film_discovery_entities e ON e.provider=c.provider AND e.external_id=c.target
  JOIN works mw ON mw.identity_key=m.identity
  WHERE c.fact='membership' AND c.qualified=0 AND e.series_label IS NOT NULL
    AND (mw.year IS NULL OR m.year IS NULL OR ABS(mw.year-m.year)<=1)
    AND ${_discoveryChoiceAllowed('m')}
''';

typedef _DiscoveredEdge = ({
  FilmRelationWork target,
  FilmRelationType type,
  FilmRelationEvidence evidence,
});

Future<List<_DiscoveredEdge>> _discoveredEdges(
  DatabaseExecutor db,
  String anchor,
  String? sourceId,
  Set<String>? sourceIds,
) async {
  final rows = await db.rawQuery(
    '''
    WITH pairs AS (
      SELECT c.*, a.identity AS anchor_identity, b.identity AS other_identity,
        a.year AS anchor_year,b.year AS other_year,a.verified AS av,b.verified AS bv,1 AS outgoing
      FROM film_discovery_mappings a
      JOIN film_discovery_claims c ON c.provider=a.provider AND c.owner=a.external_id
      JOIN film_discovery_mappings b ON b.provider=c.provider AND b.external_id=c.target
      WHERE a.identity=? AND ${_discoveryChoiceAllowed('a')} AND ${_discoveryChoiceAllowed('b')}
      UNION ALL
      SELECT c.*, b.identity,a.identity,b.year,a.year,b.verified,a.verified,0
      FROM film_discovery_mappings b
      JOIN film_discovery_claims c ON c.provider=b.provider AND c.target=b.external_id
      JOIN film_discovery_mappings a ON a.provider=c.provider AND a.external_id=c.owner
      WHERE b.identity=? AND ${_discoveryChoiceAllowed('a')} AND ${_discoveryChoiceAllowed('b')}
    )
    SELECT p.*,e.revision,e.checked_at,w.*,aw.year AS local_anchor_year,
     ${_relationAvailability(sourceId, sourceIds, verified: true)} AS relation_available
    FROM pairs p
    JOIN film_discovery_entities e ON e.provider=p.provider AND e.external_id=p.owner
    JOIN works w ON w.identity_key=p.other_identity
    JOIN works aw ON aw.identity_key=p.anchor_identity
    WHERE p.fact<>'membership' AND p.anchor_identity<>p.other_identity
      AND ${_relationAvailability(null, null, verified: true)}
      AND ${_relationAvailability(sourceId, sourceIds, verified: true, workAlias: 'aw')}
    ORDER BY w.title COLLATE NOCASE, p.other_identity, p.provider,p.owner,p.statement
  ''',
    [
      anchor,
      anchor,
      ..._relationScopeArgs(sourceId, sourceIds),
      ..._relationScopeArgs(sourceId, sourceIds),
    ],
  );
  return [
    for (final row in rows)
      (
        target: _relationWork(row, row['other_identity'] as String),
        type: row['fact'] == 'sequence'
            ? FilmRelationType.other
            : row['outgoing'] == 1
            ? FilmRelationType.sideStory
            : FilmRelationType.mainStory,
        evidence: (
          provider: row['provider'] as String,
          statement: row['statement'] as String,
          owner: row['owner'] as String,
          externalTarget: row['target'] as String,
          property: row['property'] as String,
          rank: row['rank'] as String,
          reference: row['reference'] as String?,
          revision: row['revision'] as int,
          checkedAt: row['checked_at'] as int,
          decision:
              row['av'] != 1 ||
                  row['bv'] != 1 ||
                  !_discoveryYearAgrees(
                    row['local_anchor_year'],
                    row['anchor_year'],
                  ) ||
                  !_discoveryYearAgrees(row['year'], row['other_year'])
              ? FilmDiscoveryDecision.ambiguous
              : row['qualified'] == 1
              ? FilmDiscoveryDecision.qualified
              : row['fact'] == 'sequence'
              ? FilmDiscoveryDecision.sequence
              : FilmDiscoveryDecision.automatic,
        ),
      ),
  ];
}

bool _discoveryYearAgrees(Object? local, Object? external) =>
    local is! int || external is! int || (local - external).abs() <= 1;

Future<Set<String>> _rejectedDiscoveryTargets(
  DatabaseExecutor db,
  String anchor,
) async {
  final rows = await db.rawQuery(
    '''
    SELECT second_identity AS target FROM film_relation_rejections WHERE first_identity=?
    UNION ALL SELECT first_identity FROM film_relation_rejections WHERE second_identity=?
  ''',
    [anchor, anchor],
  );
  return rows.map((row) => row['target'] as String).toSet();
}

Object _relationEvidenceVersion(FilmRelationEvidence evidence) => (
  evidence.provider,
  evidence.owner,
  evidence.statement,
  evidence.revision,
  evidence.externalTarget,
);

Future<void> _setDiscoveryRejection(
  DatabaseExecutor db,
  String anchor,
  String target, {
  required bool rejected,
}) async {
  final (first, second) = _discoveryPair(anchor, target);
  if (rejected) {
    await db.insert('film_relation_rejections', {
      'first_identity': first,
      'second_identity': second,
    }, conflictAlgorithm: ConflictAlgorithm.ignore);
  } else {
    await db.delete(
      'film_relation_rejections',
      where: 'first_identity=? AND second_identity=?',
      whereArgs: [first, second],
    );
  }
}

Future<List<FilmRelationWork>> _discoveryRejectedWorks(
  DatabaseExecutor db,
  Set<String> identities,
  String? sourceId,
  Set<String>? sourceIds,
) async {
  final rows = await db.rawQuery(
    '''
    SELECT w.*, ${_relationAvailability(sourceId, sourceIds)} AS relation_available
    FROM works w WHERE w.identity_key IN (${_sqlList(identities.length)})
    ORDER BY w.title COLLATE NOCASE, w.identity_key
  ''',
    [..._relationScopeArgs(sourceId, sourceIds), ...identities],
  );
  return [
    for (final row in rows) _relationWork(row, row['identity_key'] as String),
  ];
}

Future<List<FilmIdentityCandidate>> _discoveryIdentityCandidates(
  DatabaseExecutor db,
  String anchor,
) async {
  final rows = await db.rawQuery(
    '''
    SELECT m.provider,m.external_id,m.year,e.labels_json,
      COALESCE(c.accepted,0) AS accepted
    FROM film_discovery_mappings m
    LEFT JOIN film_discovery_choices c
      ON c.provider=m.provider AND c.identity=m.identity AND c.external_id=m.external_id
    LEFT JOIN film_discovery_entities e
      ON e.provider=m.provider AND e.external_id=m.external_id
    WHERE m.identity=? AND m.verified=0 AND (c.accepted IS NULL OR c.accepted=1)
    ORDER BY m.provider,m.external_id
  ''',
    [anchor],
  );
  return [
    for (final row in rows)
      (
        provider: row['provider'] as String,
        externalId: row['external_id'] as String,
        selected: row['accepted'] == 1,
        year: row['year'] as int?,
        labels: row['labels_json'] == null
            ? null
            : Map<String, String>.from(
                jsonDecode(row['labels_json'] as String) as Map,
              ),
      ),
  ];
}

Future<void> _setDiscoveryIdentityDecision(
  DatabaseExecutor db,
  String anchor,
  FilmIdentityDecision decision,
) async {
  final args = [decision.provider, anchor, decision.externalId];
  final rows = await db.query(
    'film_discovery_mappings',
    columns: ['verified'],
    where: 'provider=? AND identity=? AND external_id=?',
    whereArgs: args,
  );
  if (rows.isEmpty || rows.single['verified'] != 0) {
    throw const FilmCatalogException('filmRelationConflict');
  }
  if (decision.accept) {
    final conflicting = await db.query(
      'film_discovery_choices',
      columns: ['identity'],
      where: 'provider=? AND external_id=? AND accepted=1 AND identity<>?',
      whereArgs: [decision.provider, decision.externalId, anchor],
    );
    if (conflicting.isNotEmpty) {
      throw const FilmCatalogException('filmRelationConflict');
    }
    await db.delete(
      'film_discovery_choices',
      where: 'provider=? AND identity=? AND accepted=1',
      whereArgs: [decision.provider, anchor],
    );
  }
  await db.insert('film_discovery_choices', {
    'provider': decision.provider,
    'identity': anchor,
    'external_id': decision.externalId,
    'accepted': decision.accept ? 1 : 0,
  }, conflictAlgorithm: ConflictAlgorithm.replace);
}
