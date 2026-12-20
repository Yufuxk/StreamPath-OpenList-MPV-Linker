part of 'film_catalog_store.dart';

const _relationSchema = [
  'CREATE INDEX film_series_collection_work ON collection_members(work_id, collection_id)',
  '''CREATE TABLE film_relation_edges (
    first_identity TEXT NOT NULL,
    second_identity TEXT NOT NULL,
    type TEXT NOT NULL,
    PRIMARY KEY(first_identity, second_identity),
    CHECK(first_identity <> second_identity)
  )''',
  'CREATE INDEX film_relation_edges_second ON film_relation_edges(second_identity)',
  'CREATE TABLE film_series (id TEXT PRIMARY KEY, name TEXT NOT NULL)',
  '''CREATE TABLE film_series_members (
    series_id TEXT NOT NULL,
    work_identity TEXT NOT NULL,
    excluded INTEGER NOT NULL CHECK(excluded IN (0,1)),
    PRIMARY KEY(series_id, work_identity)
  )''',
  'CREATE INDEX film_series_members_work ON film_series_members(work_identity, excluded)',
  '''CREATE TABLE film_series_guides (
    series_id TEXT PRIMARY KEY,
    work_order_json TEXT NOT NULL
  )''',
];

extension FilmCatalogRelations on FilmCatalogStore {
  Future<Map<int, String>> crossLibraryManualRelationSources(
    String anchor,
    Set<String> sourceIds,
  ) async {
    if (sourceIds.isEmpty) return const {};
    final rows = await _readDb.rawQuery(
      '''WITH related(identity) AS (
      SELECT second_identity FROM film_relation_edges WHERE first_identity=?1
      UNION SELECT first_identity FROM film_relation_edges WHERE second_identity=?1
      UNION SELECT peer.work_identity FROM film_series_members member
      JOIN film_series series ON series.id=member.series_id
      JOIN film_series_members peer ON peer.series_id=series.id AND peer.excluded=0
      WHERE member.work_identity=?1 AND member.excluded=0 AND peer.work_identity<>?1
    )
    SELECT w.id,MIN(c.source_id) AS source_id FROM related
    JOIN works w ON w.identity_key=related.identity
    JOIN resources r ON r.work_id=w.id AND r.availability='present'
    JOIN catalog_roots c ON c.id=r.root_id
    WHERE c.source_id IN (SELECT value FROM json_each(?2))
      AND ${FilmCatalogStore._rootEnabledSql}
      AND ${FilmCatalogStore._libraryMembershipEnabledSql}
    GROUP BY w.id''',
      [anchor, jsonEncode(sourceIds.toList())],
    );
    return {
      for (final row in rows) row['id'] as int: row['source_id'] as String,
    };
  }

  /// 读取人工边与通过审核口径的自动边，供画布按 identity 匹配可见作品。
  Future<List<({String first, String second, String type})>>
  allFilmRelationEdges({Set<String>? sourceIds}) async {
    final rows = await _db.rawQuery(
      '''WITH ${_effectiveDiscoveryPairsSql(null, sourceIds)}
      SELECT first_identity,second_identity,type FROM film_relation_edges
      UNION ALL
      SELECT first,second,directed FROM effective_pairs WHERE types=1''',
      [for (var i = 0; i < 2; i++) ..._relationScopeArgs(null, sourceIds)],
    );
    return [
      for (final row in rows)
        (
          first: row['first_identity'] as String,
          second: row['second_identity'] as String,
          type: row['type'] as String,
        ),
    ];
  }

  /// 批量读取合集及具名作品系列的成员，避免为每个系列重复读取影片资料。
  Future<List<({String id, String name, int workId})>>
  filmRelationSeriesMemberships({Set<String>? sourceIds}) async {
    final rows = await _db.rawQuery(
      '''SELECT c.id,c.name,w.id AS work_id,0 AS priority
      FROM collection_members m JOIN film_collections c ON c.id=m.collection_id
      JOIN works w ON w.id=m.work_id
      LEFT JOIN film_series_members o ON o.series_id=c.id AND o.work_identity=w.identity_key
      WHERE COALESCE(o.excluded,0)=0
      UNION
      SELECT o.series_id,COALESCE(c.name,s.name,e.series_label),w.id,
        CASE WHEN c.id IS NOT NULL THEN 0 WHEN s.id IS NOT NULL THEN 1 ELSE 2 END
      FROM film_series_members o JOIN works w ON w.identity_key=o.work_identity
      LEFT JOIN film_collections c ON c.id=o.series_id AND c.tmdb_id>0
      LEFT JOIN film_series s ON s.id=o.series_id
      LEFT JOIN film_discovery_entities e ON o.series_id='auto:' || e.provider || ':' || e.external_id
      WHERE o.excluded=0 AND COALESCE(c.name,s.name,e.series_label) IS NOT NULL
      UNION
      SELECT a.series_id,a.name,w.id,2 FROM ($_discoverySeriesMembers) a
      JOIN works w ON w.identity_key=a.work_identity
      LEFT JOIN film_series_members o ON o.series_id=a.series_id AND o.work_identity=a.work_identity
      WHERE COALESCE(o.excluded,0)=0 AND ${_relationAvailability(null, sourceIds, verified: true)}
      ORDER BY priority,name COLLATE NOCASE,id''',
      _relationScopeArgs(null, sourceIds),
    );
    return [
      for (final row in rows)
        (
          id: row['id'] as String,
          name: row['name'] as String,
          workId: row['work_id'] as int,
        ),
    ];
  }

  Future<void> setFilmRelationPreference(String key, bool value) async {
    await _db.insert('catalog_preferences', {
      'key': key,
      'value_json': jsonEncode(value),
    }, conflictAlgorithm: ConflictAlgorithm.replace);
    if (key == 'show_film_relations') {
      _showFilmRelations = value;
    } else {
      _filmRelationsAvailableOnly = value;
    }
    _notifyFilmRelations();
  }

  Future<FilmRelationSnapshot> filmRelations(
    String anchor, {
    String? sourceId,
    Set<String>? sourceIds,
    String? seriesId,
    bool forManagement = false,
    bool preview = false,
    bool directOnly = false,
    Set<String> crossLibrarySources = const {},
  }) async {
    final series = directOnly
        ? const <FilmSeries>[]
        : await _seriesFor(
            _db,
            anchor,
            sourceId: sourceId,
            sourceIds: sourceIds,
            includeExcluded: forManagement,
          );
    final edges = await _db.rawQuery(
      '''SELECT e.*, w.*,
        ${_relationAvailability(sourceId, sourceIds)} AS relation_available
      FROM film_relation_edges e
      LEFT JOIN works w ON w.identity_key =
        CASE WHEN e.first_identity=? THEN e.second_identity ELSE e.first_identity END
      WHERE (e.first_identity=? OR e.second_identity=?)
      ${preview && _filmRelationsAvailableOnly ? 'AND relation_available=1' : ''}
      ORDER BY w.title COLLATE NOCASE, e.first_identity, e.second_identity
      ${preview ? 'LIMIT 15' : ''}''',
      [..._relationScopeArgs(sourceId, sourceIds), anchor, anchor, anchor],
    );
    final relations = <FilmDirectRelation>[
      for (final row in edges)
        (
          target: _relationWork(
            row,
            (row['first_identity'] == anchor
                    ? row['second_identity']
                    : row['first_identity'])
                as String,
          ),
          type: _relativeRelationType(row, anchor),
        ),
    ];
    final manualTargets = relations
        .map((entry) => entry.target.identity)
        .toSet();
    final auto = await _discoveredEdges(_db, anchor, sourceId, sourceIds);
    final refused = auto.isEmpty && !forManagement
        ? const <String>{}
        : await _rejectedDiscoveryTargets(_db, anchor);
    final byTarget = <String, List<_DiscoveredEdge>>{};
    for (final edge in auto) {
      byTarget.putIfAbsent(edge.target.identity, () => []).add(edge);
    }
    final automatic = <String>{};
    final evidence = <String, List<FilmRelationEvidence>>{};
    final candidates = <FilmRelationCandidate>[];
    for (final entry in byTarget.entries) {
      final target = entry.value.first.target;
      final strong = entry.value
          .where(
            (edge) => edge.evidence.decision == FilmDiscoveryDecision.automatic,
          )
          .map((edge) => edge.type)
          .toSet();
      final supporting = [for (final edge in entry.value) edge.evidence];
      final conflict = supporting.any(
        (row) => row.decision == FilmDiscoveryDecision.conflict,
      );
      evidence[entry.key] = supporting;
      if (manualTargets.contains(entry.key) || refused.contains(entry.key)) {
        continue;
      }
      if (strong.length == 1) {
        automatic.add(entry.key);
        if (!preview || !_filmRelationsAvailableOnly || target.available) {
          relations.add((target: target, type: strong.single));
        }
      } else if (forManagement && target.available) {
        candidates.add((
          target: target,
          suggestedType: conflict
              ? FilmRelationType.other
              : entry.value.first.type,
          evidence: supporting,
        ));
      }
    }
    if (relations.length > 1 && automatic.isNotEmpty) {
      relations.sort((a, b) {
        final title = (a.target.work?.title.toLowerCase() ?? '').compareTo(
          b.target.work?.title.toLowerCase() ?? '',
        );
        return title != 0
            ? title
            : a.target.identity.compareTo(b.target.identity);
      });
    }
    FilmSeries? selected;
    List<FilmSeriesMember> members = [];
    final requested = series.where((group) => group.id == seriesId).firstOrNull;
    for (final candidate in requested == null ? series : [requested]) {
      final groupMembers = await _seriesMembers(
        candidate.id,
        sourceId: sourceId,
        sourceIds: sourceIds,
        preview: preview,
        anchor: anchor,
      );
      if (!forManagement &&
          requested == null &&
          !groupMembers.any(
            (member) =>
                member.target.identity != anchor &&
                !member.excluded &&
                (!_filmRelationsAvailableOnly || member.target.available),
          )) {
        continue;
      }
      selected = candidate;
      members = groupMembers;
      break;
    }
    // 只补齐详情页实际使用的卡片，沿用影视库的来源和资源计数口径。
    final memberKeys = members.map((entry) => entry.target.identity).toSet();
    final visibleRelations = preview
        ? relations
              .where((entry) => !memberKeys.contains(entry.target.identity))
              .take(15)
              .toList()
        : relations;
    final cardTargets = [
      for (final entry in visibleRelations) entry.target,
      for (final entry in members) entry.target,
    ];
    final cardIds = preview
        ? {
            for (final target in cardTargets)
              if (target.identity != anchor && target.available)
                target.work!.id,
          }
        : <int>{};
    final cards = cardIds.isEmpty
        ? <int, FilmWork>{}
        : {
            for (final work in await works(
              type: null,
              sourceId: sourceId,
              sourceIds: sourceIds,
              workIds: cardIds,
              limit: cardIds.length,
            ))
              work.id: work,
          };
    FilmRelationWork card(FilmRelationWork target) => FilmRelationWork(
      target.identity,
      cards[target.work?.id] ?? target.work,
      available: target.available,
    );
    return FilmRelationSnapshot(
      series: series,
      relations: cards.isEmpty
          ? visibleRelations
          : [
              for (final entry in visibleRelations)
                (target: card(entry.target), type: entry.type),
            ],
      selectedSeries: selected,
      members: cards.isEmpty || selected == null
          ? members
          : [
              for (final entry in members)
                (
                  target: card(entry.target),
                  automatic: entry.automatic,
                  manual: entry.manual,
                  excluded: entry.excluded,
                ),
            ],
      automaticRelations: automatic,
      evidence: evidence,
      candidates: candidates,
      identityCandidates: forManagement
          ? await _discoveryIdentityCandidates(_db, anchor)
          : const [],
      rejected: forManagement && refused.isNotEmpty
          ? await _discoveryRejectedWorks(_db, refused, sourceId, sourceIds)
          : const [],
      savedOrder: selected == null || preview
          ? const []
          : await _guideOrder(_db, selected.id),
      hasCrossLibraryManual:
          crossLibrarySources.isNotEmpty &&
          (await crossLibraryManualRelationSources(
            anchor,
            crossLibrarySources,
          )).isNotEmpty,
    );
  }

  Future<FilmWork?> availableRelationWork(
    String identity, {
    String? sourceId,
    Set<String>? sourceIds,
    bool verified = false,
  }) async {
    final rows = await _db.rawQuery(
      '''SELECT w.* FROM works w WHERE w.identity_key=?
      AND ${_relationAvailability(sourceId, sourceIds, verified: verified)}''',
      [identity, ..._relationScopeArgs(sourceId, sourceIds)],
    );
    return rows.isEmpty ? null : FilmWork.fromRow(rows.single);
  }

  Future<void> saveFilmRelations(
    String anchor, {
    required List<FilmRelationEdit> edges,
    required List<FilmSeriesMemberEdit> members,
    Map<String, bool> pairDecisions = const {},
    Map<String, List<FilmRelationEvidence>> expectedEvidence = const {},
    List<FilmIdentityDecision> identityDecisions = const [],
    String? sourceId,
    Set<String>? sourceIds,
  }) async {
    await _db.transaction((txn) async {
      final discovered = edges.isEmpty && pairDecisions.isEmpty
          ? const <_DiscoveredEdge>[]
          : await _discoveredEdges(txn, anchor, sourceId, sourceIds);
      final rejected = discovered.isEmpty && pairDecisions.isEmpty
          ? const <String>{}
          : await _rejectedDiscoveryTargets(txn, anchor);
      for (final entry in expectedEvidence.entries) {
        final actual = discovered
            .where((edge) => edge.target.identity == entry.key)
            .map((edge) => edge.evidence)
            .toList();
        if (!listEquals(
          entry.value.map(_relationEvidenceVersion).toList(),
          actual.map(_relationEvidenceVersion).toList(),
        )) {
          throw const FilmCatalogException('filmRelationConflict');
        }
      }
      for (final decision in identityDecisions) {
        await _setDiscoveryIdentityDecision(txn, anchor, decision);
      }
      for (final entry in pairDecisions.entries) {
        if (entry.key == anchor ||
            !await _canEditRelationWork(txn, anchor, sourceId, sourceIds)) {
          throw const FilmCatalogException('invalidFilmRelation');
        }
        if (entry.value && !rejected.contains(entry.key) ||
            !entry.value &&
                !discovered.any((edge) => edge.target.identity == entry.key)) {
          throw const FilmCatalogException('filmRelationConflict');
        }
        await _setDiscoveryRejection(
          txn,
          anchor,
          entry.key,
          rejected: !entry.value,
        );
      }
      for (final edit in edges) {
        if (edit.target == anchor) {
          throw const FilmCatalogException('invalidFilmRelation');
        }
        final (first, second) = anchor.compareTo(edit.target) < 0
            ? (anchor, edit.target)
            : (edit.target, anchor);
        const pair = 'first_identity=? AND second_identity=?';
        final existing = await txn.query(
          'film_relation_edges',
          where: pair,
          whereArgs: [first, second],
        );
        final supporting = discovered.where(
          (edge) => edge.target.identity == edit.target,
        );
        final types = supporting
            .where(
              (edge) =>
                  edge.evidence.decision == FilmDiscoveryDecision.automatic,
            )
            .map((edge) => edge.type)
            .toSet();
        final previous = existing.isNotEmpty
            ? _relativeRelationType(existing.single, anchor)
            : !rejected.contains(edit.target) && types.length == 1
            ? types.single
            : null;
        if (previous != edit.previous) {
          throw const FilmCatalogException('filmRelationConflict');
        }
        final type = edit.type;
        if (type == null) {
          await txn.delete(
            'film_relation_edges',
            where: pair,
            whereArgs: [first, second],
          );
          if (supporting.isNotEmpty ||
              existing.singleOrNull?['auto_override'] == 1) {
            await _setDiscoveryRejection(
              txn,
              anchor,
              edit.target,
              rejected: true,
            );
          }
          continue;
        }
        if (!await _canEditRelationWork(txn, anchor, sourceId, sourceIds) ||
            (previous == null &&
                !await _canEditRelationWork(
                  txn,
                  edit.target,
                  sourceId,
                  sourceIds,
                ))) {
          throw const FilmCatalogException('invalidFilmRelation');
        }
        await txn.insert('film_relation_edges', {
          'first_identity': first,
          'second_identity': second,
          'type': (first == anchor ? type : type.reverse).name,
          'auto_override':
              supporting.isNotEmpty ||
                  existing.singleOrNull?['auto_override'] == 1
              ? 1
              : 0,
        }, conflictAlgorithm: ConflictAlgorithm.replace);
        var seriesId = edit.seriesId;
        final newName = edit.newSeriesName?.trim();
        if (newName != null) {
          if (newName.isEmpty) {
            throw const FilmCatalogException('invalidCollectionName');
          }
          seriesId =
              'manual:${DateTime.now().microsecondsSinceEpoch}:${Random.secure().nextInt(1 << 32)}';
          await txn.insert('film_series', {'id': seriesId, 'name': newName});
          await _setSeriesMember(txn, seriesId, anchor, excluded: false);
        } else if (seriesId != null) {
          final series = await _seriesFor(
            txn,
            anchor,
            sourceId: sourceId,
            sourceIds: sourceIds,
          );
          if (!series.any((group) => group.id == seriesId)) {
            throw const FilmCatalogException('filmRelationConflict');
          }
        }
        if (seriesId != null) {
          if (!await _canEditRelationWork(
            txn,
            edit.target,
            sourceId,
            sourceIds,
          )) {
            throw const FilmCatalogException('invalidFilmRelation');
          }
          await _setSeriesMember(txn, seriesId, edit.target, excluded: false);
        }
      }
      if (members.isEmpty) return;
      final editableSeries = {
        for (final group in await _seriesFor(
          txn,
          anchor,
          sourceId: sourceId,
          sourceIds: sourceIds,
          includeExcluded: true,
        ))
          group.id,
      };
      for (final edit in members) {
        if (!editableSeries.contains(edit.seriesId)) {
          throw const FilmCatalogException('filmRelationConflict');
        }
        if (edit.action == FilmSeriesMemberAction.excludeAutomatic) {
          await _setSeriesMember(
            txn,
            edit.seriesId,
            edit.target,
            excluded: true,
          );
        } else {
          await txn.delete(
            'film_series_members',
            where: 'series_id=? AND work_identity=? AND excluded=?',
            whereArgs: [
              edit.seriesId,
              edit.target,
              edit.action == FilmSeriesMemberAction.restoreAutomatic ? 1 : 0,
            ],
          );
        }
      }
    });
    _notifyFilmRelations();
  }

  Future<void> saveFilmGuide(
    String seriesId, {
    required List<String> previous,
    required List<String> order,
    ({
      String anchor,
      String? sourceId,
      Set<String>? sourceIds,
      Set<String> visible,
    })?
    scope,
  }) async {
    await _db.transaction((txn) async {
      var saved = order;
      if (!listEquals(previous, await _guideOrder(txn, seriesId))) {
        throw const FilmCatalogException('filmRelationConflict');
      }
      if (order.toSet().length != order.length) {
        throw const FilmCatalogException('invalidFilmRelation');
      }
      if (scope != null) {
        final groups = await _seriesFor(
          txn,
          scope.anchor,
          sourceId: scope.sourceId,
          sourceIds: scope.sourceIds,
        );
        if (seriesId.startsWith('server:') ||
            !groups.any((group) => group.id == seriesId)) {
          throw const FilmCatalogException('filmRelationConflict');
        }
        final members = await _seriesMembers(
          seriesId,
          db: txn,
          sourceId: scope.sourceId,
          sourceIds: scope.sourceIds,
          preview: false,
          anchor: scope.anchor,
        );
        final active = members.where((member) => !member.excluded);
        final visible = {
          for (final member in active)
            if (!_filmRelationsAvailableOnly || member.target.available)
              member.target.identity,
        };
        final all = {
          ...previous,
          for (final member in active) member.target.identity,
        };
        if (!setEquals(visible, scope.visible) ||
            !setEquals(all, order.toSet())) {
          final additions = all.difference(order.toSet());
          if (!seriesId.startsWith('auto:') ||
              !visible.containsAll(scope.visible) ||
              !all.containsAll(order) ||
              active.any(
                (member) =>
                    additions.contains(member.target.identity) &&
                    (!member.automatic || member.manual),
              ) ||
              visible
                  .difference(scope.visible)
                  .any((id) => !additions.contains(id))) {
            throw const FilmCatalogException('filmRelationConflict');
          }
          saved = [
            ...order,
            for (final member in active)
              if (additions.contains(member.target.identity))
                member.target.identity,
          ];
        }
      }
      if (saved.isEmpty) {
        await txn.delete(
          'film_series_guides',
          where: 'series_id=?',
          whereArgs: [seriesId],
        );
      } else {
        await txn.insert('film_series_guides', {
          'series_id': seriesId,
          'work_order_json': jsonEncode(saved),
        }, conflictAlgorithm: ConflictAlgorithm.replace);
      }
    });
    _notifyFilmRelations();
  }

  Future<List<FilmSeries>> _seriesFor(
    DatabaseExecutor db,
    String anchor, {
    String? sourceId,
    Set<String>? sourceIds,
    bool includeExcluded = false,
  }) async {
    final rows = await db.rawQuery(
      '''SELECT c.id AS id, c.name AS name, 0 AS priority
      FROM works w JOIN collection_members cm ON cm.work_id=w.id
      JOIN film_collections c ON c.id=cm.collection_id
      LEFT JOIN film_series_members o ON o.series_id=c.id AND o.work_identity=w.identity_key
      WHERE w.identity_key=? AND w.media_type='movie' AND w.tmdb_id>0 AND c.tmdb_id>0
      AND (
        (o.excluded IS NULL AND ${_relationAvailability(sourceId, sourceIds, verified: true)})
        ${includeExcluded ? 'OR o.excluded=1' : ''}
      )
      UNION
      SELECT o.series_id, COALESCE(s.name, c.name, e.series_label),
        CASE WHEN c.id IS NOT NULL THEN 0 WHEN s.id IS NOT NULL THEN 1 ELSE 2 END
      FROM film_series_members o
      LEFT JOIN film_series s ON s.id=o.series_id
      LEFT JOIN film_collections c ON c.id=o.series_id AND c.tmdb_id>0
      LEFT JOIN film_discovery_entities e ON o.series_id='auto:' || e.provider || ':' || e.external_id
        AND e.series_label IS NOT NULL
      WHERE o.work_identity=? AND o.excluded=0 AND
        (s.id IS NOT NULL OR c.id IS NOT NULL OR e.series_label IS NOT NULL)
      UNION
      SELECT a.series_id, a.name, 2 FROM ($_discoverySeriesMembers) a
      JOIN works w ON w.identity_key=a.work_identity
      LEFT JOIN film_series_members o ON o.series_id=a.series_id AND o.work_identity=a.work_identity
      WHERE a.work_identity=? AND (
        (COALESCE(o.excluded,0)=0 AND ${_relationAvailability(sourceId, sourceIds, verified: true)})
        ${includeExcluded ? 'OR o.excluded=1' : ''})
      ORDER BY priority, id''',
      [
        anchor,
        ..._relationScopeArgs(sourceId, sourceIds),
        anchor,
        anchor,
        ..._relationScopeArgs(sourceId, sourceIds),
      ],
    );
    return [
      for (final row in rows)
        (id: row['id'] as String, name: row['name'] as String),
    ];
  }

  Future<List<FilmSeriesMember>> _seriesMembers(
    String seriesId, {
    DatabaseExecutor? db,
    String? sourceId,
    Set<String>? sourceIds,
    required bool preview,
    required String anchor,
  }) async {
    final rows = await (db ?? _db).rawQuery(
      '''WITH automatic AS (
        SELECT w.identity_key FROM collection_members cm
        JOIN film_collections c ON c.id=cm.collection_id AND c.tmdb_id>0
        JOIN works w ON w.id=cm.work_id AND w.media_type='movie' AND w.tmdb_id>0
        WHERE cm.collection_id=? AND EXISTS (
          SELECT 1 FROM resources r WHERE r.work_id=w.id AND r.review_required=0
        )
        UNION SELECT a.work_identity AS identity_key FROM ($_discoverySeriesMembers) a
        WHERE a.series_id=?
      ), candidates AS (
        SELECT identity_key FROM automatic
        UNION SELECT work_identity FROM film_series_members WHERE series_id=?
      ), contents AS (
        SELECT k.identity_key AS member_identity, w.*,
          a.identity_key IS NOT NULL AS relation_automatic,
          COALESCE(o.excluded, 0) AS relation_excluded,
          o.excluded=0 AS relation_manual,
          CASE WHEN o.excluded=0
            THEN ${_relationAvailability(sourceId, sourceIds)}
            ELSE ${_relationAvailability(sourceId, sourceIds, verified: true)}
          END AS relation_available
        FROM candidates k LEFT JOIN works w ON w.identity_key=k.identity_key
        LEFT JOIN automatic a ON a.identity_key=k.identity_key
        LEFT JOIN film_series_members o ON o.series_id=? AND o.work_identity=k.identity_key
      )
      SELECT * FROM contents
      ${preview ? '''WHERE relation_excluded=0 AND member_identity<>? ${_filmRelationsAvailableOnly ? 'AND relation_available=1' : ''}
      ORDER BY YEAR IS NULL, YEAR, member_identity LIMIT 15''' : ''}''',
      [
        seriesId,
        seriesId,
        seriesId,
        ..._relationScopeArgs(sourceId, sourceIds),
        ..._relationScopeArgs(sourceId, sourceIds),
        seriesId,
        if (preview) anchor,
      ],
    );
    final members = [
      for (final row in rows)
        (
          target: _relationWork(row, row['member_identity'] as String),
          automatic: row['relation_automatic'] == 1,
          manual: row['relation_manual'] == 1,
          excluded: row['relation_excluded'] == 1,
        ),
    ];
    members.sort((a, b) => FilmRelationWork.compareRelease(a.target, b.target));
    return members;
  }
}

Future<bool> _canEditRelationWork(
  DatabaseExecutor db,
  String identity,
  String? sourceId,
  Set<String>? sourceIds,
) async => (await db.rawQuery(
  'SELECT 1 FROM works w WHERE w.identity_key=? AND ${_relationAvailability(sourceId, sourceIds)}',
  [identity, ..._relationScopeArgs(sourceId, sourceIds)],
)).isNotEmpty;

Future<void> _setSeriesMember(
  DatabaseExecutor db,
  String seriesId,
  String identity, {
  required bool excluded,
}) async {
  await db.insert('film_series_members', {
    'series_id': seriesId,
    'work_identity': identity,
    'excluded': excluded ? 1 : 0,
  }, conflictAlgorithm: ConflictAlgorithm.replace);
}

Future<List<String>> _guideOrder(DatabaseExecutor db, String seriesId) async {
  final rows = await db.query(
    'film_series_guides',
    where: 'series_id=?',
    whereArgs: [seriesId],
  );
  return rows.isEmpty
      ? const []
      : (jsonDecode(rows.single['work_order_json'] as String) as List)
            .cast<String>();
}

FilmRelationType _relativeRelationType(
  Map<String, Object?> row,
  String anchor,
) {
  final type = FilmRelationType.values.byName(row['type'] as String);
  return row['first_identity'] == anchor ? type : type.reverse;
}

FilmRelationWork _relationWork(Map<String, Object?> row, String identity) =>
    FilmRelationWork(
      identity,
      row['id'] == null ? null : FilmWork.fromRow(row),
      available: row['relation_available'] == 1,
    );

String _relationAvailability(
  String? sourceId,
  Set<String>? sourceIds, {
  bool verified = false,
  int? rootId,
  String workAlias = 'w',
}) =>
    '''EXISTS (SELECT 1 FROM resources r JOIN catalog_roots c ON c.id=r.root_id
      WHERE r.work_id=$workAlias.id AND r.availability='present' AND ${FilmCatalogStore._rootEnabledSql}
      AND ${FilmCatalogStore._libraryMembershipEnabledSql}
      ${verified ? 'AND r.review_required=0' : ''}
      ${rootId == null ? '' : 'AND c.id=?'}
      ${sourceId == null ? '' : 'AND c.source_id=?'}
      ${sourceIds == null
        ? ''
        : sourceIds.isEmpty
        ? 'AND 0'
        : 'AND c.source_id IN (${List.filled(sourceIds.length, '?').join(',')})'})''';

List<Object> _relationScopeArgs(
  String? sourceId,
  Set<String>? sourceIds, {
  int? rootId,
}) => [?rootId, ?sourceId, ...?sourceIds];
