part of 'film_catalog_store.dart';

const _filmDiscoveryEnabledKey = 'film_relation_discovery_enabled';
const _legacyDiscoveryCooldownKey = 'film_relation_discovery_provider_due';
String _discoveryCooldownKey(String provider) =>
    'film_relation_discovery_due:$provider';
String _discoveryProviderKey(String provider) =>
    'film_relation_discovery_enabled:$provider';

const _filmDiscoveryV18 = [
  "ALTER TABLE film_discovery_mappings ADD COLUMN scope_key TEXT NOT NULL DEFAULT 'wholeWork'",
  'ALTER TABLE film_discovery_mappings ADD COLUMN mapping_version TEXT',
  "ALTER TABLE film_discovery_choices ADD COLUMN scope_key TEXT NOT NULL DEFAULT 'wholeWork'",
  'DROP INDEX film_discovery_choice_identity',
  'CREATE UNIQUE INDEX film_discovery_choice_identity ON film_discovery_choices(provider,identity,scope_key) WHERE accepted=1',
  'ALTER TABLE film_discovery_jobs RENAME TO film_discovery_jobs_v17',
  'DROP INDEX film_discovery_jobs_due',
  '''CREATE TABLE film_discovery_jobs (
    provider TEXT NOT NULL, identity TEXT NOT NULL, state TEXT NOT NULL,
    attempts INTEGER NOT NULL, due_at INTEGER NOT NULL, priority INTEGER NOT NULL,
    generation INTEGER NOT NULL, error TEXT, PRIMARY KEY(provider,identity))''',
  '''INSERT INTO film_discovery_jobs
    SELECT 'wikidata',identity,state,attempts,due_at,priority,generation,error
    FROM film_discovery_jobs_v17''',
  'DROP TABLE film_discovery_jobs_v17',
  'CREATE INDEX film_discovery_jobs_due ON film_discovery_jobs(provider,state,due_at,priority)',
  "UPDATE catalog_preferences SET key='film_relation_discovery_due:wikidata' WHERE key='$_legacyDiscoveryCooldownKey'",
];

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

class _FilmDiscoveryInvalidated implements Exception {
  const _FilmDiscoveryInvalidated();
}

extension FilmCatalogDiscovery on FilmCatalogStore {
  Future<bool> filmDiscoveryEnabled() async =>
      await preference(_filmDiscoveryEnabledKey) == true;

  Future<void> cacheFilmDiscoveryLabels(
    String provider,
    Map<String, Map<String, String>> labels, {
    bool Function()? cancelled,
  }) async {
    try {
      await _db.transaction((txn) async {
        if (cancelled?.call() == true) return;
        final batch = txn.batch();
        for (final entry in labels.entries) {
          batch.update(
            'film_discovery_entities',
            {'labels_json': jsonEncode(entry.value)},
            where: 'provider=? AND external_id=? AND labels_json IS NULL',
            whereArgs: [provider, entry.key],
          );
        }
        await batch.commit(noResult: true);
        if (cancelled?.call() == true) throw const _FilmDiscoveryInvalidated();
      });
    } on _FilmDiscoveryInvalidated {
      return;
    }
  }

  Future<bool> filmDiscoveryPaused() async =>
      await preference(_filmDiscoveryPausedKey) == true;

  Future<void> setFilmDiscoveryEnabled(bool value) =>
      _writeDiscoveryPreference(_filmDiscoveryEnabledKey, value);

  Future<bool> filmDiscoveryProviderEnabled(String provider) async =>
      (await preference(_discoveryProviderKey(provider)) as bool?) ??
      (provider == 'wikidata');

  Future<void> setFilmDiscoveryProviderEnabled(String provider, bool enabled) =>
      _writeDiscoveryPreference(_discoveryProviderKey(provider), enabled);

  Future<DateTime?> filmDiscoveryCooldown(String provider) async {
    final due = await preference(_discoveryCooldownKey(provider)) as int?;
    return due == null ? null : DateTime.fromMillisecondsSinceEpoch(due);
  }

  Future<void> saveFilmDiscoveryCooldown(String provider, int due) async {
    await _db.insert('catalog_preferences', {
      'key': _discoveryCooldownKey(provider),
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
    String provider = 'wikidata',
    Set<FilmMediaType>? mediaTypes,
    bool onlyFailed = false,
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
            ${mediaTypes == null ? '' : 'AND w.media_type IN (${_sqlList(mediaTypes.length)})'}
            ${workIds == null ? '' : 'AND w.id IN (${_sqlList(workIds.length)})'}
            ${reuseCached ? '''
              AND NOT EXISTS (SELECT 1 FROM film_discovery_mappings m
                JOIN film_discovery_entities e ON e.provider=m.provider AND e.external_id=m.external_id
                WHERE m.provider=? AND m.identity=w.identity_key AND m.verified=1 AND e.checked_at>=?
                AND EXISTS (SELECT 1 FROM film_discovery_claims c
                  WHERE c.provider=m.provider AND c.owner=m.external_id))
            ''' : ''}
          ORDER BY w.identity_key LIMIT 100
        ''',
          [
            cursor,
            ..._relationScopeArgs(sourceId, sourceIds, rootId: rootId),
            ...?identities,
            if (mediaTypes != null) ...mediaTypes.map((type) => type.name),
            ...?workIds,
            if (reuseCached) ...[
              provider,
              due - const Duration(days: 21).inMilliseconds,
            ],
          ],
        );
        var count = 0;
        for (final row in rows) {
          final identity = row['identity_key'] as String;
          count += await txn.rawUpdate(
            '''
            INSERT INTO film_discovery_jobs(provider,identity,state,attempts,due_at,priority,generation)
            SELECT ?, ?, 'queued',0,?,?,1 WHERE ?=0 OR EXISTS (
              SELECT 1 FROM film_discovery_jobs j
              WHERE j.provider=? AND j.identity=? AND j.state='failed')
            ON CONFLICT(provider,identity) DO UPDATE SET
              state='queued', attempts=0, due_at=excluded.due_at, error=NULL,
              priority=MAX(priority,excluded.priority),generation=generation+1
            WHERE film_discovery_jobs.state<>'queued' AND (? OR due_at<=?)
              OR film_discovery_jobs.state='queued' AND ? AND priority=0
          ''',
            [
              provider,
              identity,
              due,
              priority ? 1 : 0,
              onlyFailed ? 1 : 0,
              provider,
              identity,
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

  Future<List<FilmDiscoveryJob>> dueFilmDiscovery(
    DateTime now, {
    String provider = 'wikidata',
  }) async {
    final rows = await _db.query(
      'film_discovery_jobs',
      columns: ['identity', 'generation', 'attempts'],
      where: "provider=? AND state='queued' AND due_at<=?",
      whereArgs: [provider, _discoveryTime(now)],
      orderBy: 'priority DESC,due_at,identity',
      limit: 10,
    );
    return [
      for (final row in rows)
        (
          provider: provider,
          identity: row['identity'] as String,
          generation: row['generation'] as int,
          attempts: row['attempts'] as int,
        ),
    ];
  }

  Future<DateTime?> nextFilmDiscovery({required String provider}) async {
    final rows = await _db.rawQuery(
      "SELECT MIN(due_at) AS due FROM film_discovery_jobs WHERE provider=? AND state='queued'",
      [provider],
    );
    final due = rows.single['due'] as int?;
    return due == null ? null : DateTime.fromMillisecondsSinceEpoch(due);
  }

  Future<FilmDiscoveryProgress> filmDiscoveryProgress({
    FilmDiscoveryProgress? cached,
    Set<String>? sourceIds,
    Set<String>? enabledProviders,
  }) async {
    final taskRows = await _db.rawQuery(
      'SELECT provider,state,COUNT(*) AS n FROM film_discovery_jobs GROUP BY provider,state',
    );
    final providerStates = <String, Map<FilmDiscoveryState, int>>{};
    for (final row in taskRows) {
      providerStates.putIfAbsent(
            row['provider'] as String,
            () => {},
          )[FilmDiscoveryState.values.byName(row['state'] as String)] =
          row['n'] as int;
    }
    final providerFilter = enabledProviders == null
        ? ''
        : enabledProviders.isEmpty
        ? 'WHERE 0'
        : 'WHERE provider IN (${_sqlList(enabledProviders.length)})';
    final rows = await _db.rawQuery(
      '''
      SELECT state, COUNT(*) AS n FROM (
        SELECT CASE MAX(CASE state
          WHEN 'queued' THEN 6 WHEN 'failed' THEN 5 WHEN 'checked' THEN 4
          WHEN 'noEvidence' THEN 3 WHEN 'skipped' THEN 2 ELSE 1 END)
          WHEN 6 THEN 'queued' WHEN 5 THEN 'failed' WHEN 4 THEN 'checked'
          WHEN 3 THEN 'noEvidence' WHEN 2 THEN 'skipped' ELSE 'cancelled' END AS state
        FROM film_discovery_jobs $providerFilter
        GROUP BY identity
      ) GROUP BY state
    ''',
      [...?enabledProviders],
    );
    final states = {
      for (final row in rows)
        FilmDiscoveryState.values.byName(row['state'] as String):
            row['n'] as int,
    };
    if (cached != null) {
      return FilmDiscoveryProgress(
        states: states,
        providerStates: providerStates,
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
      providerStates: providerStates,
      relations: counts['relations'] as int,
      candidates: counts['candidates'] as int,
      series: counts['series'] as int,
    );
  }

  Future<List<FilmDiscoveryReviewItem>> filmDiscoveryReview({
    String? sourceId,
    Set<String>? sourceIds,
    String? provider,
    bool? identityOnly,
    FilmDiscoveryDecision? reason,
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
      WHERE (? IS NULL OR (r.target IS NULL)=?)
        AND EXISTS (SELECT 1 FROM review_details d
          WHERE d.anchor=r.anchor AND d.target IS r.target
          AND (? IS NULL OR d.provider=?)
          AND (? IS NULL OR d.reason=? OR (?='qualified' AND d.reason='scoped')))
      ORDER BY w.title COLLATE NOCASE, w.identity_key,
        target.title COLLATE NOCASE, target.identity_key
      LIMIT ? OFFSET ?
    ''',
      [
        ..._discoveryReviewArgs(sourceId, sourceIds),
        if (identityOnly == null) ...[
          null,
          null,
        ] else ...[
          1,
          identityOnly ? 1 : 0,
        ],
        provider,
        provider,
        reason?.name,
        reason?.name,
        reason?.name,
        limit,
        offset,
      ],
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

  Future<void> cancelFilmDiscovery({String? provider}) async {
    await _db.rawUpdate(
      '''
      UPDATE film_discovery_jobs SET state='cancelled',generation=generation+1,due_at=0
      WHERE state='queued' ${provider == null ? '' : 'AND provider=?'}
    ''',
      [?provider],
    );
  }

  Future<void> clearFilmDiscovery({String? provider}) async {
    await _db.transaction((txn) async {
      for (final table in _filmDiscoveryCacheTables.reversed) {
        await txn.delete(
          table,
          where: provider == null ? null : 'provider=?',
          whereArgs: provider == null ? null : [provider],
        );
      }
    });
    _notifyFilmRelations();
  }

  Future<void> reconcileBangumiScopedMappings({
    required int revision,
    required String version,
    required Future<Set<(String, String, String)>> Function() verifiedMappings,
  }) async {
    final rows = await _db.rawQuery(
      '''
      SELECT m.identity,m.external_id,m.scope_key,m.verified
      FROM film_discovery_mappings m JOIN film_discovery_entities e
        ON e.provider=m.provider AND e.external_id=m.external_id
      WHERE m.provider='bangumi' AND m.mapping_version=? AND e.revision=?
        AND m.scope_key<>'wholeWork'
    ''',
      [version, revision],
    );
    if (rows.isEmpty) return;
    final verified = await verifiedMappings();
    final batch = _db.batch();
    var changed = false;
    for (final row in rows) {
      final identity = row['identity'] as String;
      final externalId = row['external_id'] as String;
      final scope = row['scope_key'] as String;
      final previous = row['verified'] as int;
      final value = verified.contains((identity, externalId, scope)) ? 1 : 0;
      if (previous == value) continue;
      changed = true;
      batch.update(
        'film_discovery_mappings',
        {'verified': value},
        where:
            "provider='bangumi' AND identity=? AND external_id=? AND scope_key=? AND mapping_version=? AND verified=?",
        whereArgs: [identity, externalId, scope, version, previous],
      );
    }
    if (!changed) return;
    await batch.commit(noResult: true);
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
    try {
      final changed = await _db.transaction((txn) async {
        if (cancelled()) return <String>{};
        final accepted = <FilmDiscoveryJob, FilmDiscoveryLookup>{};
        for (final entry in jobs.entries) {
          if (entry.key.provider != provider) {
            throw StateError('Discovery job provider mismatch');
          }
          final rows = await txn.rawQuery(
            '''
          SELECT 1 FROM film_discovery_jobs j JOIN works w ON w.identity_key=j.identity
          WHERE j.provider=? AND j.identity=? AND j.generation=? AND j.state='queued'
          AND ${_relationAvailability(null, sourceIds, verified: true)}
        ''',
            [
              provider,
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
        final unavailableMappings = <FilmDiscoveryLookup>{};
        final acceptedLookups = accepted.values.toSet();
        final revisions = {
          ...result.entityRevisions,
          for (final entity in result.entities) entity.id: entity.revision,
        };
        for (final lookup in result.mappings.keys) {
          if (!acceptedLookups.contains(lookup)) {
            final jobs = await txn.query(
              'film_discovery_jobs',
              columns: ['identity'],
              where:
                  "provider=? AND identity=? AND state IN ('queued','failed','cancelled')",
              whereArgs: [provider, lookup.identity],
            );
            if (jobs.isNotEmpty) {
              unavailableMappings.add(lookup);
              continue;
            }
          }
          final revisionsForLookup = await txn.rawQuery(
            '''
            SELECT m.external_id,e.revision FROM film_discovery_mappings m
            JOIN film_discovery_entities e ON e.provider=m.provider AND e.external_id=m.external_id
            WHERE m.provider=? AND m.identity=?
          ''',
            [provider, lookup.identity],
          );
          if (revisionsForLookup.any(
            (row) =>
                (revisions[row['external_id']] ?? (row['revision'] as int)) <
                (row['revision'] as int),
          )) {
            unavailableMappings.add(lookup);
          }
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
          if (unavailableMappings.contains(lookup)) return;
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
              'scope_key':
                  (result.scopes[(
                            lookup: lookup,
                            externalId: mapping.externalId,
                          )] ??
                          wholeFilmDiscoveryWork)
                      .key,
              'mapping_version': result.mappingVersion,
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
          final metadataOnly = result.metadataOnlyEntities.contains(entity.id);
          if (metadataOnly && present.isNotEmpty) {
            batch.update(
              'film_discovery_entities',
              {'labels_json': jsonEncode(entity.labels)},
              where: 'provider=? AND external_id=? AND labels_json IS NULL',
              whereArgs: [provider, entity.id],
            );
            continue;
          }
          batch.insert(
            'film_discovery_entities',
            {
              'provider': provider,
              'external_id': entity.id,
              'revision': entity.revision,
              'series_label': entity.seriesLabel,
              'labels_json': jsonEncode(entity.labels),
              'checked_at': nowMs,
            },
            conflictAlgorithm: ConflictAlgorithm.replace,
          );
          if (metadataOnly) continue;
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
              // 人工审核声明沿用旧版的保守投影标记。
              'qualified': claim.qualified || result.reviewOnly ? 1 : 0,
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
        if (cancelled()) throw const _FilmDiscoveryInvalidated();
        return affected;
      });
      if (changed.isNotEmpty) _notifyFilmRelations(changed);
    } on _FilmDiscoveryInvalidated {
      return;
    }
  }
}

String _discoveryDecisionSql(
  String claim, {
  required String ownerScope,
  required String targetScope,
  required String ownerVerified,
  required String targetVerified,
  required String ownerYearDelta,
  required String targetYearDelta,
}) =>
    '''
  CASE
    WHEN $claim.fact='unknown' THEN 'unknown'
    WHEN $ownerScope<>'wholeWork' OR $targetScope<>'wholeWork' THEN 'scoped'
    WHEN $ownerVerified<>1 OR $targetVerified<>1
      OR ABS($ownerYearDelta)>1 OR ABS($targetYearDelta)>1
      THEN 'ambiguous'
    WHEN $claim.qualified=1 AND $claim.provider='bangumi' THEN 'reviewOnly'
    WHEN $claim.qualified=1 THEN 'qualified'
    WHEN $claim.fact='sequence' THEN 'sequence'
    ELSE 'automatic'
  END
''';

String _discoveryTypeSql(String claim) =>
    "CASE $claim.fact WHEN 'spinOff' THEN 'sideStory' "
    "WHEN 'sequence' THEN 'other' WHEN 'unknown' THEN 'other' ELSE $claim.fact END";

String _reverseDiscoveryTypeSql(String type) =>
    '''
  CASE $type
    ${FilmRelationType.values.map((value) => "WHEN '${value.name}' THEN '${value.reverse.name}'").join(' ')}
  END
''';

String _discoveryStrongCount(String reason, String type) =>
    "COUNT(DISTINCT CASE WHEN $reason='automatic' THEN $type END)";

String _discoveryReviewSql(String? sourceId, Set<String>? sourceIds) =>
    '''
  pairs AS (
    SELECT MIN(a.identity,b.identity) AS first, MAX(a.identity,b.identity) AS second,
      c.provider, ${_discoveryDecisionSql('c', ownerScope: 'a.scope_key', targetScope: 'b.scope_key', ownerVerified: 'a.verified', targetVerified: 'b.verified', ownerYearDelta: 'a.year-aw.year', targetYearDelta: 'b.year-w.year')} AS reason,
      CASE WHEN a.identity<b.identity THEN ${_discoveryTypeSql('c')}
        ELSE ${_reverseDiscoveryTypeSql(_discoveryTypeSql('c'))} END AS directed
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
    SELECT p.first,p.second,${_discoveryStrongCount('p.reason', 'p.directed')} AS types FROM pairs p
    WHERE NOT EXISTS (SELECT 1 FROM film_relation_edges e
      WHERE e.first_identity=p.first AND e.second_identity=p.second)
    AND NOT EXISTS (SELECT 1 FROM film_relation_rejections r
      WHERE r.first_identity=p.first AND r.second_identity=p.second)
    GROUP BY p.first,p.second
  ), review_details AS (
    SELECT e.first AS anchor,e.second AS target,p.provider,
      CASE WHEN e.types>1 AND p.reason='automatic' THEN 'conflict' ELSE p.reason END AS reason
    FROM effective_pairs e JOIN pairs p ON p.first=e.first AND p.second=e.second
    WHERE e.types<>1
    UNION ALL
    SELECT DISTINCT m.identity,NULL,m.provider,'ambiguous' FROM film_discovery_mappings m
    JOIN works w ON w.identity_key=m.identity
    WHERE m.verified=0
      AND ${_discoveryChoiceAllowed('m')}
      AND NOT EXISTS (SELECT 1 FROM film_discovery_choices c
        WHERE c.provider=m.provider AND c.identity=m.identity AND c.external_id=m.external_id)
      AND ${_relationAvailability(sourceId, sourceIds, verified: true)}
  ), review_items AS (
    SELECT DISTINCT anchor,target FROM review_details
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
    where: "provider=? AND identity=? AND generation=? AND state='queued'",
    whereArgs: [job.provider, job.identity, job.generation],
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
      OR (ch.identity=$mapping.identity AND ch.scope_key=$mapping.scope_key
        AND ch.external_id<>$mapping.external_id AND ch.accepted=1)
      OR (ch.external_id=$mapping.external_id AND ch.identity<>$mapping.identity AND ch.accepted=1)
    ))
''';

final _discoverySeriesMembers = _discoverySeriesMembersSql();

String _discoverySeriesMembersSql([String restriction = '']) =>
    '''
  SELECT DISTINCT ('auto:' || c.provider || ':' || c.target) AS series_id,
    c.provider, e.series_label AS name, m.identity AS work_identity
  FROM film_discovery_claims c
  JOIN film_discovery_mappings m ON m.provider=c.provider AND m.external_id=c.owner AND m.verified=1
  JOIN film_discovery_entities e ON e.provider=c.provider AND e.external_id=c.target
  JOIN works mw ON mw.identity_key=m.identity
  WHERE c.fact='membership' AND c.qualified=0 AND e.series_label IS NOT NULL
    AND m.scope_key='wholeWork'
    AND (mw.year IS NULL OR m.year IS NULL OR ABS(mw.year-m.year)<=1)
    AND ${_discoveryChoiceAllowed('m')} $restriction
''';

typedef _DiscoveredEdge = ({
  String anchor,
  FilmRelationWork target,
  FilmRelationType type,
  FilmRelationEvidence evidence,
});

Future<List<_DiscoveredEdge>> _discoveredEdges(
  DatabaseExecutor db,
  String anchor,
  String? sourceId,
  Set<String>? sourceIds, {
  Set<String>? anchors,
  Set<String>? targets,
}) async {
  final identities = anchors ?? {anchor};
  final anchorSlots = List.filled(identities.length, '?').join(',');
  final targetSlots = List.filled(targets?.length ?? 0, '?').join(',');
  final rows = await db.rawQuery(
    '''
    WITH pairs AS (
      SELECT c.*, a.identity AS anchor_identity, b.identity AS other_identity,
        a.year AS anchor_year,b.year AS other_year,a.verified AS av,b.verified AS bv,
        a.scope_key AS anchor_scope,b.scope_key AS other_scope,
        COALESCE(a.mapping_version,b.mapping_version) AS mapping_version,1 AS outgoing
      FROM film_discovery_mappings a
      JOIN film_discovery_claims c ON c.provider=a.provider AND c.owner=a.external_id
      JOIN film_discovery_mappings b ON b.provider=c.provider AND b.external_id=c.target
      WHERE a.identity IN ($anchorSlots)
      ${targets == null ? '' : 'AND b.identity IN ($targetSlots)'}
      AND ${_discoveryChoiceAllowed('a')} AND ${_discoveryChoiceAllowed('b')}
      UNION ALL
      SELECT c.*, b.identity,a.identity,b.year,a.year,b.verified,a.verified,
        b.scope_key,a.scope_key,COALESCE(a.mapping_version,b.mapping_version),0
      FROM film_discovery_mappings b
      JOIN film_discovery_claims c ON c.provider=b.provider AND c.target=b.external_id
      JOIN film_discovery_mappings a ON a.provider=c.provider AND a.external_id=c.owner
      WHERE b.identity IN ($anchorSlots)
      ${targets == null ? '' : 'AND a.identity IN ($targetSlots)'}
      AND ${_discoveryChoiceAllowed('a')} AND ${_discoveryChoiceAllowed('b')}
    ), projected AS (
      SELECT p.*, e.revision,e.checked_at,w.*,
        ${_relationAvailability(sourceId, sourceIds, verified: true)} AS relation_available,
        CASE WHEN p.outgoing=1 THEN ${_discoveryTypeSql('p')}
          ELSE ${_reverseDiscoveryTypeSql(_discoveryTypeSql('p'))} END AS directed,
        ${_discoveryDecisionSql('p', ownerScope: 'p.anchor_scope', targetScope: 'p.other_scope', ownerVerified: 'p.av', targetVerified: 'p.bv', ownerYearDelta: 'p.anchor_year-aw.year', targetYearDelta: 'p.other_year-w.year')} AS reason
      FROM pairs p
      JOIN film_discovery_entities e ON e.provider=p.provider AND e.external_id=p.owner
      JOIN works w ON w.identity_key=p.other_identity
      JOIN works aw ON aw.identity_key=p.anchor_identity
      WHERE p.fact<>'membership' AND p.anchor_identity<>p.other_identity
        AND ${_relationAvailability(null, null, verified: true)}
        AND ${_relationAvailability(sourceId, sourceIds, verified: true, workAlias: 'aw')}
    ), grouped AS (
      SELECT anchor_identity, other_identity, ${_discoveryStrongCount('reason', 'directed')} AS types
      FROM projected GROUP BY anchor_identity, other_identity
    )
    SELECT p.*, CASE WHEN g.types>1 AND p.reason='automatic' THEN 'conflict'
      ELSE p.reason END AS decision
    FROM projected p JOIN grouped g USING (anchor_identity, other_identity)
    ORDER BY p.title COLLATE NOCASE, p.other_identity, p.provider,p.owner,p.statement
  ''',
    [
      ...identities,
      ...?targets,
      ...identities,
      ...?targets,
      ..._relationScopeArgs(sourceId, sourceIds),
      ..._relationScopeArgs(sourceId, sourceIds),
    ],
  );
  return [
    for (final row in rows)
      (
        anchor: row['anchor_identity'] as String,
        target: _relationWork(row, row['other_identity'] as String),
        type: FilmRelationType.values.byName(row['directed'] as String),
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
          decision: FilmDiscoveryDecision.values.byName(
            row['decision'] as String,
          ),
          ownerScope: parseFilmDiscoveryScope(
            row[row['outgoing'] == 1 ? 'anchor_scope' : 'other_scope']
                as String,
          )!,
          targetScope: parseFilmDiscoveryScope(
            row[row['outgoing'] == 1 ? 'other_scope' : 'anchor_scope']
                as String,
          )!,
          mappingVersion: row['mapping_version'] as String?,
        ),
      ),
  ];
}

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
  evidence.ownerScope,
  evidence.targetScope,
  evidence.mappingVersion,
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
    SELECT m.provider,m.external_id,m.year,m.scope_key,e.labels_json,
      COALESCE(c.accepted,0) AS accepted
    FROM film_discovery_mappings m
    LEFT JOIN film_discovery_choices c
      ON c.provider=m.provider AND c.identity=m.identity AND c.external_id=m.external_id
    LEFT JOIN film_discovery_entities e
      ON e.provider=m.provider AND e.external_id=m.external_id
    WHERE m.identity=? AND (m.verified=0 OR c.accepted=1)
      AND (c.accepted IS NULL OR c.accepted=1)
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
        scope: parseFilmDiscoveryScope(row['scope_key'] as String)!,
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
  final rows = await db.rawQuery('''
    SELECT m.verified,m.scope_key,c.accepted FROM film_discovery_mappings m
    LEFT JOIN film_discovery_choices c
      ON c.provider=m.provider AND c.identity=m.identity AND c.external_id=m.external_id
    WHERE m.provider=? AND m.identity=? AND m.external_id=?
  ''', args);
  if (rows.isEmpty ||
      (rows.single['verified'] == 1 && rows.single['accepted'] != 1)) {
    throw const FilmCatalogException('filmRelationConflict');
  }
  if (decision.accept == null) {
    await db.delete(
      'film_discovery_choices',
      where: 'provider=? AND identity=? AND external_id=?',
      whereArgs: args,
    );
    return;
  }
  final scope = rows.single['scope_key'] as String;
  if (decision.accept == true) {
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
      where: 'provider=? AND identity=? AND scope_key=? AND accepted=1',
      whereArgs: [decision.provider, anchor, scope],
    );
  }
  await db.insert('film_discovery_choices', {
    'provider': decision.provider,
    'identity': anchor,
    'external_id': decision.externalId,
    'accepted': decision.accept! ? 1 : 0,
    'scope_key': scope,
  }, conflictAlgorithm: ConflictAlgorithm.replace);
}
