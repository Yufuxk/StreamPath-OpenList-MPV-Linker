part of 'film_catalog_store.dart';

extension FilmCatalogGraph on FilmCatalogStore {
  Future<FilmGraphWallPage> filmGraphWall({
    int? after,
    int? before,
    int offset = 0,
    String query = '',
    FilmMediaType? type,
    String? sourceId,
    Set<String>? sourceIds,
    int pageSize = 48,
  }) async {
    final size = pageSize.clamp(1, 64);
    final previous = before != null;
    final availability = _relationAvailability(sourceId, sourceIds);
    final search = query.trim();
    final rows = await _db.rawQuery(
      '''SELECT w.* FROM works w NOT INDEXED
      WHERE w.id ${previous ? '<' : '>'} ?
      ${type == null ? '' : 'AND w.media_type=?'} AND $availability
      ${search.isEmpty ? '' : 'AND (instr(lower(w.title),lower(?))>0 OR instr(lower(w.original_title),lower(?))>0)'}
      ORDER BY w.id ${previous ? 'DESC' : 'ASC'} LIMIT ? OFFSET ?''',
      [
        before ?? after ?? 0,
        if (type != null) type.name,
        ..._relationScopeArgs(sourceId, sourceIds),
        if (search.isNotEmpty) ...[search, search],
        size + 1,
        offset,
      ],
    );
    final works = rows.take(size).map(FilmWork.fromRow).toList(growable: false);
    return (
      works: previous ? works.reversed.toList(growable: false) : works,
      hasPrevious: previous ? rows.length > size : after != null,
      hasNext: previous || rows.length > size,
    );
  }

  Future<({List<FilmWork> works, FilmGraphWallCursor? next})>
  filmGraphMixedWall({
    required FilmGraphWallCursor cursor,
    String query = '',
    String? sourceId,
    Set<String>? sourceIds,
    int pageSize = 48,
  }) async {
    final size = pageSize.clamp(1, 64);
    Future<FilmGraphWallPage> read(FilmMediaType type, int? after) =>
        after == null
        ? Future.value((
            works: const <FilmWork>[],
            hasNext: false,
            hasPrevious: false,
          ))
        : filmGraphWall(
            after: after,
            query: query,
            type: type,
            sourceId: sourceId,
            sourceIds: sourceIds,
            pageSize: size,
          );
    final (movies, shows) = await (
      read(FilmMediaType.movie, cursor.movie),
      read(FilmMediaType.tv, cursor.tv),
    ).wait;
    final works = <FilmWork>[];
    var movie = 0, tv = 0;
    while (works.length < size) {
      if (movie == movies.works.length && tv == shows.works.length) break;
      if (movie < movies.works.length) works.add(movies.works[movie++]);
      if (works.length < size && tv < shows.works.length) {
        works.add(shows.works[tv++]);
      }
    }
    final moreMovies = movie < movies.works.length || movies.hasNext;
    final moreShows = tv < shows.works.length || shows.hasNext;
    return (
      works: works,
      next: moreMovies || moreShows
          ? (
              movie: moreMovies
                  ? (movie == 0 ? cursor.movie : movies.works[movie - 1].id)
                  : null,
              tv: moreShows
                  ? (tv == 0 ? cursor.tv : shows.works[tv - 1].id)
                  : null,
            )
          : null,
    );
  }

  Future<({int movie, int tv})> filmGraphWallSize({
    String query = '',
    String? sourceId,
    Set<String>? sourceIds,
  }) async {
    final search = query.trim();
    final rows = await _db.rawQuery(
      '''SELECT w.media_type, count(*) AS total FROM works w
      WHERE ${_relationAvailability(sourceId, sourceIds)}
      ${search.isEmpty ? '' : 'AND (instr(lower(w.title),lower(?))>0 OR instr(lower(w.original_title),lower(?))>0)'}
      GROUP BY w.media_type''',
      [
        ..._relationScopeArgs(sourceId, sourceIds),
        if (search.isNotEmpty) ...[search, search],
      ],
    );
    final counts = {
      for (final row in rows) row['media_type']: row['total'] as int,
    };
    return (movie: counts['movie'] ?? 0, tv: counts['tv'] ?? 0);
  }

  Future<List<FilmWork>> filmGraphWallSlice({
    required ({int movie, int tv}) counts,
    required int start,
    required int length,
    String query = '',
    String? sourceId,
    Set<String>? sourceIds,
  }) async {
    final shared = min(counts.movie, counts.tv);
    (int, int) through(int index) {
      final paired = min(index, shared * 2);
      final remaining = max(0, index - paired);
      return (
        min(
          counts.movie,
          (paired + 1) ~/ 2 + (counts.movie > shared ? remaining : 0),
        ),
        min(counts.tv, paired ~/ 2 + (counts.tv > shared ? remaining : 0)),
      );
    }

    final (movieFrom, tvFrom) = through(start);
    final (movieTo, tvTo) = through(start + length);
    Future<List<FilmWork>> read(FilmMediaType type, int from, int to) async {
      if (from == to) return const [];
      return (await filmGraphWall(
        offset: from,
        type: type,
        query: query,
        sourceId: sourceId,
        sourceIds: sourceIds,
        pageSize: to - from,
      )).works;
    }

    final (movies, shows) = await (
      read(FilmMediaType.movie, movieFrom, movieTo),
      read(FilmMediaType.tv, tvFrom, tvTo),
    ).wait;
    var movie = 0, tv = 0;
    return [
      for (var rank = start; rank < start + length; rank++)
        if (rank < shared * 2 ? rank.isEven : counts.movie > counts.tv)
          if (movie < movies.length) movies[movie++] else ...const <FilmWork>[]
        else if (tv < shows.length)
          shows[tv++],
    ];
  }

  Future<FilmGraphNeighborhood> filmGraphNeighborhood(
    String anchor, {
    String? seriesId,
    String? sourceId,
    Set<String>? sourceIds,
    bool directOnly = false,
    String? afterRelation,
    String? afterMember,
    bool loadRelations = true,
    bool loadMembers = true,
    int relationLimit = 16,
    int memberLimit = 31,
  }) async {
    final series = await _seriesFor(
      _db,
      anchor,
      sourceId: sourceId,
      sourceIds: sourceIds,
    );
    final group = seriesId == null
        ? (directOnly ? null : series.firstOrNull)
        : series.where((group) => group.id == seriesId).firstOrNull;
    final relationSize = relationLimit.clamp(1, 32);
    final memberSize = memberLimit.clamp(1, 48);
    final candidates = !loadRelations
        ? const <String>[]
        : await _graphNeighborKeys(
            anchor,
            afterRelation ?? '',
            relationSize + 1,
          );
    final candidateKeys = candidates.take(relationSize).toSet()..remove(anchor);
    final links = candidateKeys.isEmpty
        ? const <FilmGraphEdge>[]
        : await _graphLinks(
            {anchor},
            candidateKeys,
            sourceId: sourceId,
            sourceIds: sourceIds,
          );
    final verification = <String, bool>{
      for (final edge in links)
        (edge.from == anchor ? edge.to : edge.from): !edge.manual,
    };
    final targets = verification.isEmpty
        ? const <String, (FilmRelationWork, FilmRelationWork)>{}
        : await _graphWorks(verification.keys.toSet(), sourceId, sourceIds);
    final members = group == null || !loadMembers
        ? const <FilmSeriesMember>[]
        : await _seriesMembers(
            group.id,
            sourceId: sourceId,
            sourceIds: sourceIds,
            preview: false,
            anchor: anchor,
            afterIdentity: afterMember,
            pageSize: memberSize + 1,
          );
    final selectedMembers = members.take(memberSize).toList();
    final nodes = <String, FilmGraphNode>{
      for (final member in selectedMembers)
        member.target.identity: FilmGraphNode(
          member.target,
          verified: member.automatic && !member.manual,
        ),
    };
    for (final entry in verification.entries) {
      final target = targets[entry.key];
      final relation = target == null
          ? FilmRelationWork(entry.key, null, available: false)
          : entry.value
          ? target.$2
          : target.$1;
      if (!relation.available && _filmRelationsAvailableOnly) continue;
      final previous = nodes[entry.key];
      if (previous == null ||
          relation.available && (!entry.value || !previous.target.available)) {
        nodes[entry.key] = FilmGraphNode(relation, verified: entry.value);
      }
    }
    return (
      nodes: nodes.values.toList(),
      series: series,
      group: group == null
          ? null
          : (
              series: group,
              members: {
                anchor,
                for (final row in selectedMembers) row.target.identity,
              },
            ),
      nextRelation: candidates.length > relationSize
          ? candidates[relationSize - 1]
          : null,
      nextMember: members.length > memberSize
          ? selectedMembers.last.target.identity
          : null,
    );
  }

  Future<List<String>> _graphNeighborKeys(
    String anchor,
    String after,
    int limit,
  ) async {
    final rows = await _db.rawQuery(
      '''WITH first_end AS (
        SELECT second_identity AS identity FROM film_relation_edges
        WHERE first_identity=? AND second_identity>? ORDER BY second_identity LIMIT ?
      ), second_end AS (
        SELECT first_identity AS identity FROM film_relation_edges
        WHERE second_identity=? AND first_identity>? ORDER BY first_identity LIMIT ?
      ), outgoing AS (
        SELECT DISTINCT b.identity AS identity FROM film_discovery_mappings a
        JOIN film_discovery_claims c ON c.provider=a.provider AND c.owner=a.external_id
        JOIN film_discovery_mappings b ON b.provider=c.provider AND b.external_id=c.target
        WHERE a.identity=? AND b.identity>? AND c.fact<>'membership'
        ORDER BY b.identity LIMIT ?
      ), incoming AS (
        SELECT DISTINCT a.identity AS identity FROM film_discovery_mappings b
        JOIN film_discovery_claims c ON c.provider=b.provider AND c.target=b.external_id
        JOIN film_discovery_mappings a ON a.provider=c.provider AND a.external_id=c.owner
        WHERE b.identity=? AND a.identity>? AND c.fact<>'membership'
        ORDER BY a.identity LIMIT ?
      )
      SELECT identity FROM first_end UNION SELECT identity FROM second_end
      UNION SELECT identity FROM outgoing UNION SELECT identity FROM incoming
      ORDER BY identity LIMIT ?''',
      [
        for (var i = 0; i < 4; i++) ...[anchor, after, limit],
        limit,
      ],
    );
    return [for (final row in rows) row['identity'] as String];
  }

  Future<Map<String, (FilmRelationWork, FilmRelationWork)>> _graphWorks(
    Set<String> keys,
    String? sourceId,
    Set<String>? sourceIds,
  ) async {
    final slots = List.filled(keys.length, '?').join(',');
    final rows = await _db.rawQuery(
      '''SELECT w.*, ${_relationAvailability(sourceId, sourceIds)} AS relation_available,
      ${_relationAvailability(sourceId, sourceIds, verified: true)} AS verified_available
      FROM works w WHERE w.identity_key IN ($slots)''',
      [
        ..._relationScopeArgs(sourceId, sourceIds),
        ..._relationScopeArgs(sourceId, sourceIds),
        ...keys,
      ],
    );
    return {
      for (final row in rows)
        row['identity_key'] as String: (
          _relationWork(row, row['identity_key'] as String),
          FilmRelationWork(
            row['identity_key'] as String,
            FilmWork.fromRow(row),
            available: row['verified_available'] == 1,
          ),
        ),
    };
  }

  Future<List<FilmGraphNode>> refreshFilmGraphNodes(
    Iterable<FilmGraphNode> nodes, {
    String? sourceId,
    Set<String>? sourceIds,
  }) async {
    final byId = {for (final node in nodes) node.identity: node};
    if (byId.isEmpty || sourceIds?.isEmpty == true) return const [];
    final works = await _graphWorks(byId.keys.toSet(), sourceId, sourceIds);
    final result = <FilmGraphNode>[];
    for (final entry in byId.entries) {
      final found = works[entry.key];
      final verified = entry.value.verified;
      final target = found == null
          ? FilmRelationWork(entry.key, null, available: false)
          : verified
          ? found.$2
          : found.$1;
      if (target.available || !filmRelationsAvailableOnly) {
        result.add(FilmGraphNode(target, verified: verified));
      }
    }
    return result;
  }

  Future<List<FilmGraphEdge>> filmGraphEdges(
    Set<String> identities, {
    Set<String>? nearby,
    String? sourceId,
    Set<String>? sourceIds,
  }) {
    final targets = nearby ?? identities;
    if (identities.isEmpty || targets.length < 2) return Future.value(const []);
    return _graphLinks(
      identities,
      targets,
      sourceId: sourceId,
      sourceIds: sourceIds,
    );
  }

  Future<List<FilmGraphEdge>> _graphLinks(
    Set<String> anchors,
    Set<String> targets, {
    String? sourceId,
    Set<String>? sourceIds,
  }) async {
    final a = List.filled(anchors.length, '?').join(',');
    final b = List.filled(targets.length, '?').join(',');
    final predicate =
        '''
      (first_identity IN ($a) AND second_identity IN ($b))
      OR (second_identity IN ($a) AND first_identity IN ($b))
    ''';
    final args = [...anchors, ...targets, ...anchors, ...targets];
    final manual = await _db.rawQuery(
      'SELECT first_identity,second_identity,type FROM film_relation_edges WHERE $predicate',
      args,
    );
    final rejected = await _db.rawQuery(
      'SELECT first_identity,second_identity FROM film_relation_rejections WHERE $predicate',
      args,
    );
    (String, String) pair(Map<String, Object?> row) =>
        (row['first_identity'] as String, row['second_identity'] as String);
    final denied = rejected.map(pair).toSet();
    final claims = await _discoveredEdges(
      _db,
      anchors.first,
      sourceId,
      sourceIds,
      anchors: anchors,
      targets: targets,
    );
    final edges = <(String, String), FilmGraphEdge>{
      for (final row in manual)
        pair(row): _graphEdge(
          pair(row).$1,
          pair(row).$2,
          FilmRelationType.values.byName(row['type'] as String),
          manual: true,
        ),
    };
    for (final claim in claims) {
      final target = claim.target.identity;
      final key = _discoveryPair(claim.anchor, target);
      final current = edges[key];
      if (claim.evidence.decision == FilmDiscoveryDecision.conflict ||
          denied.contains(key) && current == null) {
        continue;
      }
      final next = _graphEdge(claim.anchor, target, claim.type, manual: false);
      if (current != null) {
        if (current.from == next.from &&
            current.to == next.to &&
            current.type == next.type) {
          current.providers.add(claim.evidence.provider);
        }
      } else if (claim.evidence.decision == FilmDiscoveryDecision.automatic) {
        next.providers.add(claim.evidence.provider);
        edges[key] = next;
      }
    }
    return edges.values.toList(growable: false);
  }

  Future<List<FilmGraphGroup>> filmGraphGroups(
    Set<String> identities, {
    String? sourceId,
    Set<String>? sourceIds,
  }) async {
    if (identities.length < 2) return const [];
    final slots = List.filled(identities.length, '?').join(',');
    final availability = _relationAvailability(
      sourceId,
      sourceIds,
      verified: true,
    );
    final scope = _relationScopeArgs(sourceId, sourceIds);
    final rows = await _db.rawQuery(
      '''SELECT c.id AS series_id,c.name,w.identity_key AS member
      FROM works w JOIN collection_members cm ON cm.work_id=w.id
      JOIN film_collections c ON c.id=cm.collection_id AND c.tmdb_id>0
      LEFT JOIN film_series_members o ON o.series_id=c.id AND o.work_identity=w.identity_key
      WHERE w.identity_key IN ($slots) AND w.media_type='movie' AND w.tmdb_id>0
        AND (o.excluded=0 OR (o.excluded IS NULL AND $availability))
      UNION
      SELECT a.series_id,a.name,a.work_identity FROM (${_discoverySeriesMembersSql('AND m.identity IN ($slots)')}) a
      JOIN works w ON w.identity_key=a.work_identity
      LEFT JOIN film_series_members o ON o.series_id=a.series_id AND o.work_identity=a.work_identity
      WHERE (o.excluded=0 OR (o.excluded IS NULL AND $availability))
      UNION
      SELECT o.series_id,COALESCE(s.name,c.name,e.series_label),o.work_identity
      FROM film_series_members o LEFT JOIN film_series s ON s.id=o.series_id
      LEFT JOIN film_collections c ON c.id=o.series_id AND c.tmdb_id>0
      LEFT JOIN film_discovery_entities e ON o.series_id='auto:' || e.provider || ':' || e.external_id
      WHERE o.work_identity IN ($slots) AND o.excluded=0
        AND (s.id IS NOT NULL OR c.id IS NOT NULL OR e.series_label IS NOT NULL)
      ORDER BY series_id, member''',
      [...identities, ...scope, ...identities, ...scope, ...identities],
    );
    final groups = <String, FilmGraphGroup>{};
    for (final row in rows) {
      final id = row['series_id'] as String;
      groups
          .putIfAbsent(
            id,
            () => (
              series: (id: id, name: row['name'] as String),
              members: <String>{},
            ),
          )
          .members
          .add(row['member'] as String);
    }
    return groups.values.where((group) => group.members.length > 1).toList();
  }

  Future<void> saveFilmGraphPosition(
    String scope,
    String identity,
    (double, double)? position,
  ) async {
    final key = 'film_graph_v1:$scope';
    await _db.transaction((txn) async {
      final rows = await txn.query(
        'catalog_preferences',
        where: 'key=?',
        whereArgs: [key],
      );
      final saved = rows.isEmpty
          ? <String, Object?>{}
          : (jsonDecode(rows.single['value_json'] as String) as Map)
                .cast<String, Object?>();
      if (position == null) {
        saved.clear();
      } else {
        saved.remove(identity);
        saved[identity] = [position.$1, position.$2];
        if (saved.length > 160) saved.remove(saved.keys.first);
      }
      await txn.insert('catalog_preferences', {
        'key': key,
        'value_json': jsonEncode(saved),
      }, conflictAlgorithm: ConflictAlgorithm.replace);
      await txn.rawDelete('''DELETE FROM catalog_preferences WHERE key IN (
        SELECT key FROM catalog_preferences WHERE key GLOB 'film_graph_v1:*'
        ORDER BY rowid DESC LIMIT -1 OFFSET 96)''');
    });
  }

  Future<Map<String, (double, double)>> filmGraphPositions(String scope) async {
    final raw = await preference('film_graph_v1:$scope');
    if (raw is! Map) return const {};
    final positions = <String, (double, double)>{};
    for (final entry in raw.entries) {
      if (entry.key is! String) continue;
      if (entry.value case [
        final num x,
        final num y,
      ] when x.isFinite && y.isFinite && x.abs() < 100000 && y.abs() < 100000) {
        positions[entry.key as String] = (x.toDouble(), y.toDouble());
      }
    }
    return positions;
  }
}

FilmGraphEdge _graphEdge(
  String from,
  String to,
  FilmRelationType type, {
  required bool manual,
}) {
  final reverse = switch (type) {
    FilmRelationType.prequel ||
    FilmRelationType.mainStory ||
    FilmRelationType.original => true,
    FilmRelationType.sameSeries ||
    FilmRelationType.alternative ||
    FilmRelationType.other => from.compareTo(to) > 0,
    _ => false,
  };
  return (
    from: reverse ? to : from,
    to: reverse ? from : to,
    type: reverse ? type.reverse : type,
    providers: <String>{},
    manual: manual,
  );
}
