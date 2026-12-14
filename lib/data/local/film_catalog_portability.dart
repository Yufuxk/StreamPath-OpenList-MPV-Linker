part of 'film_catalog_store.dart';

const _portableTables = [
  'catalog_roots',
  'works',
  'resources',
  'series_bindings',
  'season_metadata',
  'work_favorites',
  'film_watch_state',
  'film_disc_watch_state',
  'film_resource_watch_state',
  'root_covers',
  'catalog_preferences',
  'film_collections',
  'collection_members',
];

const _portableRelationTables = [
  'film_relation_edges',
  'film_series',
  'film_series_members',
  'film_series_guides',
  'film_relation_rejections',
  'film_discovery_choices',
];

extension FilmCatalogPortability on FilmCatalogStore {
  Future<Map<int, Map<String, Object?>>> _matchPortableResources(
    DatabaseExecutor txn,
    Map<String, dynamic> data,
    Map<String, String> sources,
  ) async {
    final incomingRoots = {
      for (final row in data['catalog_roots'] as List) row['id']: row,
    };
    final current = <String, List<Map<String, Object?>>>{};
    final ids = sources.values.toSet();
    if (ids.isEmpty) return {};
    for (var offset = 0; ; offset += 500) {
      final rows = await txn.rawQuery(
        '''SELECT r.*,c.source_id FROM resources r JOIN catalog_roots c ON c.id=r.root_id
        WHERE c.source_id IN (${List.filled(ids.length, '?').join(',')}) ORDER BY r.id LIMIT 500 OFFSET ?''',
        [...ids, offset],
      );
      for (final row in rows) {
        current
            .putIfAbsent(
              '${row['source_id']}\u0000${row['relative_path']}\u0000${row['media_kind']}',
              () => [],
            )
            .add(row);
      }
      if (rows.length < 500) break;
    }
    final result = <int, Map<String, Object?>>{};
    var processed = 0;
    for (final row in data['resources'] as List) {
      if (++processed % 500 == 0) await Future<void>.delayed(Duration.zero);
      final source = sources[incomingRoots[row['root_id']]?['source_id']];
      if (source == null) continue;
      final path = validateFilmPath(row['relative_path'] as String);
      final candidates =
          current['$source\u0000$path\u0000${row['media_kind']}'];
      if (candidates?.length == 1) {
        result[row['id'] as int] = candidates!.single;
      }
    }
    return result;
  }

  Future<Map<String, int>> previewPortable(
    Map<String, dynamic> data,
    Map<String, String> sources,
  ) async {
    final matched = await _matchPortableResources(_db, data, sources);
    return {
      'matched': matched.length,
      'skipped': (data['resources'] as List).length - matched.length,
    };
  }

  String get databasePath => _db.path;
  Future<void> backupTo(String path) async {
    if (await File(path).exists()) {
      throw FileSystemException('Backup destination already exists', path);
    }
    final draft = File(
      '$path.relation-backup-${DateTime.now().microsecondsSinceEpoch}.tmp',
    );
    try {
      await _db.execute("VACUUM INTO '${draft.path.replaceAll("'", "''")}'");
      final factory = Platform.isWindows ? databaseFactoryFfi : databaseFactory;
      final db = await factory.openDatabase(draft.path);
      final needsCleaning = await _removeBangumiBackupCache(db, path);
      if (!needsCleaning) await draft.rename(path);
    } finally {
      if (await draft.exists()) await draft.delete();
    }
  }

  Future<bool> _removeBangumiBackupCache(Database db, String path) async {
    try {
      final bangumi = await db.rawQuery(
        '''
        SELECT 1 WHERE
          EXISTS (SELECT 1 FROM film_discovery_entities WHERE provider='bangumi')
          OR EXISTS (SELECT 1 FROM film_discovery_jobs WHERE provider='bangumi')
          OR EXISTS (SELECT 1 FROM catalog_preferences WHERE key IN (?,?))
      ''',
        [_discoveryProviderKey('bangumi'), _discoveryCooldownKey('bangumi')],
      );
      if (bangumi.isEmpty) return false;
      await db.transaction((txn) async {
        for (final table in _filmDiscoveryCacheTables) {
          await txn.delete(table, where: 'provider=?', whereArgs: ['bangumi']);
        }
        await txn.delete(
          'catalog_preferences',
          where: 'key IN (?,?)',
          whereArgs: [
            _discoveryProviderKey('bangumi'),
            _discoveryCooldownKey('bangumi'),
          ],
        );
      });
      await db.execute("VACUUM INTO '${path.replaceAll("'", "''")}'");
      return true;
    } finally {
      await db.close();
    }
  }

  Future<void> restoreBackup(String path) async {
    await waitForExtraBackfill();
    // 先在副本上升级，原备份保持不变。
    final copy = File(
      '$path.restore-${DateTime.now().microsecondsSinceEpoch}.tmp',
    );
    await File(path).copy(copy.path);
    try {
      final upgraded = await FilmCatalogStore.open(copy.path);
      try {
        await upgraded.waitForExtraBackfill();
      } finally {
        await upgraded.close();
      }
      await _db.execute(
        "ATTACH DATABASE '${copy.path.replaceAll("'", "''")}' AS recovery",
      );
      try {
        await _db.transaction((txn) async {
          final tables = [
            ..._portableTables,
            ..._portableRelationTables,
            ..._filmDiscoveryCacheTables,
            'film_resource_versions',
            'resource_probes',
            'work_people',
            'server_items',
            'server_sync_pending',
            'server_work_metadata',
            'server_season_metadata',
            'server_library_members',
            'film_playlists',
            'film_playlist_items',
            'film_playlist_scopes',
          ];
          for (final table in tables.reversed) {
            await txn.delete(table);
          }
          for (final table in tables) {
            final sourceFilter = _filmDiscoveryCacheTables.contains(table)
                ? "WHERE provider<>'bangumi'"
                : table == 'catalog_preferences'
                ? "WHERE key NOT IN ('${_discoveryProviderKey('bangumi')}','${_discoveryCooldownKey('bangumi')}')"
                : '';
            await txn.execute(
              'INSERT INTO $table SELECT * FROM recovery.$table $sourceFilter',
            );
          }
        });
      } finally {
        await _db.execute('DETACH DATABASE recovery');
      }
    } finally {
      await copy.delete();
    }
    spoilerProtection = await preference('spoiler_protection') == true;
    showPosterContentCount =
        await preference('show_poster_content_count') == true;
    featuredLogoAdaptiveSize =
        await preference('featured_logo_adaptive_size') == true;
    _showFilmRelations = await preference('show_film_relations') != false;
    _filmRelationsAvailableOnly =
        await preference('film_relations_available_only') != false;
    await _loadContinueDisplayOrders();
    await _loadExtraRules();
    startExtraBackfill();
    _changed();
    _notifyFilmRelations();
  }

  Future<Map<String, dynamic>> portableSnapshot({bool collections = false}) =>
      _db.transaction((txn) async {
        final result = <String, dynamic>{};
        for (final table in _portableTables) {
          if (!collections && table == 'collection_members') continue;
          final rows = await txn.query(table);
          if (table == 'film_collections') {
            result['collection_covers'] = [
              for (final row in rows)
                {'id': row['id'], 'custom_path': row['custom_path']},
            ];
            if (!collections) continue;
            result[table] = rows
                .where((row) => (row['id'] as String).startsWith('custom:'))
                .toList();
          } else if (table == 'collection_members') {
            result[table] = rows
                .where(
                  (row) =>
                      (row['collection_id'] as String).startsWith('custom:'),
                )
                .toList();
          } else if (table == 'catalog_preferences') {
            result[table] = rows
                .where(
                  (row) => [
                    'background',
                    'sections',
                    'spoiler_protection',
                    'show_poster_content_count',
                    'featured_logo_adaptive_size',
                    'extra_rules',
                  ].contains(row['key']),
                )
                .toList();
          } else {
            result[table] = rows;
          }
        }
        if (collections) {
          for (final table in _portableRelationTables) {
            result[table] = await txn.query(table);
          }
        }
        return result;
      });

  /// 来源和资源明确匹配后合并缺失字段，已有人工选择和个人数据优先。
  Future<Map<String, int>> importPortable(
    Map<String, dynamic> data,
    Set<String> categories,
    Map<String, String> sources,
  ) async {
    final result = <String, int>{'matched': 0, 'skipped': 0, 'collections': 0};
    Iterable<Map<String, Object?>> rows(String table) =>
        (data[table] as List? ?? []).map(
          (row) => Map<String, Object?>.from(row as Map),
        );
    final discoveryWorkIds = <int>{};
    var mergedRules = extraRules;
    if (categories.contains('metadata')) {
      final incoming = rows(
        'catalog_preferences',
      ).where((r) => r['key'] == 'extra_rules').firstOrNull;
      if (incoming != null) {
        final imported = FilmExtraRules.fromJson(
          jsonDecode(incoming['value_json'] as String) as Map<String, dynamic>,
        );
        final types = [
          if (await preference('extra_rules') == null) ...[
            ...imported.types,
            ...extraRules.types.where(
              (t) => !imported.types.any((incoming) => incoming.id == t.id),
            ),
          ] else ...[
            ...extraRules.types,
            ...imported.types.where(
              (t) => t.custom && !extraRules.types.any((own) => own.id == t.id),
            ),
          ],
        ];
        try {
          FilmExtraClassifier.validateRules(types);
        } on FormatException {
          throw const FilmCatalogException('invalidImport');
        }
        mergedRules = FilmExtraRules(
          revision: extraRules.revision + 1,
          types: types,
        );
      }
    }
    await _db.transaction((txn) async {
      if (mergedRules != extraRules) {
        await txn.insert('catalog_preferences', {
          'key': 'extra_rules',
          'value_json': jsonEncode(mergedRules.toJson()),
        }, conflictAlgorithm: ConflictAlgorithm.replace);
      }
      final roots = {for (final row in rows('catalog_roots')) row['id']: row};
      final rootIds = <Object?, int>{};
      final currentRoots = await txn.query('catalog_roots');
      for (final row in roots.values) {
        final matches = currentRoots
            .where(
              (current) =>
                  current['source_id'] == sources[row['source_id']] &&
                  current['root_path'] == row['root_path'] &&
                  current['media_type'] == row['media_type'],
            )
            .toList();
        if (matches.length == 1) {
          rootIds[row['id']] = matches.single['id'] as int;
        }
      }
      final resourceIds = <int, int>{}, workIds = <int, int>{};
      final boundWorks = <int, Set<int>>{};
      final resources = await _matchPortableResources(txn, data, sources);
      final matchedIncomingWorks = <int>{};
      final collectionWorks = <int>{};
      var processed = 0;
      for (final row in rows('resources')) {
        if (++processed % 500 == 0) await Future<void>.delayed(Duration.zero);
        final source = sources[roots[row['root_id']]?['source_id']];
        if (source == null) {
          result['skipped'] = result['skipped']! + 1;
          continue;
        }
        final current = resources[row['id']];
        if (current == null) {
          result['skipped'] = result['skipped']! + 1;
          continue;
        }
        resourceIds[row['id'] as int] = current['id'] as int;
        if (row['work_id'] case final int work) {
          matchedIncomingWorks.add(work);
          if (current['work_id'] case final int id) {
            boundWorks.putIfAbsent(work, () => {}).add(id);
          }
        }
        result['matched'] = result['matched']! + 1;
      }
      for (final row in rows('works')) {
        final work = FilmWork.fromRow(row);
        final bound = boundWorks[work.id] ?? {};
        final candidates = await txn.query(
          'works',
          where:
              'media_type=? AND (identity_key=? OR ((title=? COLLATE NOCASE OR original_title=? COLLATE NOCASE) AND year IS ${work.year == null ? 'NULL' : '?'}))',
          whereArgs: [
            work.type.name,
            work.identity,
            work.title,
            work.originalTitle,
            if (work.year != null) work.year,
          ],
        );
        final valid = candidates
            .where(
              (candidate) =>
                  work.tmdbId == 0 ||
                  candidate['tmdb_id'] == null ||
                  candidate['tmdb_id'] == work.tmdbId,
            )
            .toList();
        final selected = bound.length == 1
            ? bound.single
            : valid.length == 1
            ? valid.single['id'] as int
            : null;
        if (selected != null) {
          final current = (await txn.query(
            'works',
            where: 'id=?',
            whereArgs: [selected],
          )).single;
          if (work.tmdbId > 0 &&
              current['tmdb_id'] != null &&
              current['tmdb_id'] != work.tmdbId) {
            continue;
          }
          workIds[work.id] = selected;
          if (current['media_type'] == row['media_type'] &&
              current['year'] == row['year'] &&
              (current['title'].toString().toLowerCase() ==
                      work.title.toLowerCase() ||
                  current['original_title'].toString().toLowerCase() ==
                      work.originalTitle.toLowerCase())) {
            collectionWorks.add(work.id);
          }
          if (categories.contains('metadata')) {
            final metadata =
                jsonDecode(current['metadata_json'] as String) as Map;
            final incoming = jsonDecode(row['metadata_json'] as String) as Map;
            final importedPatch = filmMetadataOverrides(incoming);
            final ownPatch = filmMetadataOverrides(metadata);
            final ownSource = metadata.containsKey('_manual')
                ? filmMetadataSource(Map<String, dynamic>.from(metadata))
                : filmWorkMetadata(FilmWork.fromRow(current));
            final importedSource = incoming.containsKey('_manual')
                ? filmMetadataSource(Map<String, dynamic>.from(incoming))
                : filmWorkMetadata(work);
            workIds[work.id] = await _saveWork(
              txn,
              FilmWork.fromRow({
                ...current,
                'tmdb_id': current['tmdb_id'] ?? row['tmdb_id'],
                for (final field in [
                  'original_title',
                  'overview',
                  'poster_path',
                  'backdrop_path',
                  'year',
                ])
                  if (current[field] == null || current[field] == '')
                    field: row[field],
                'metadata_json': jsonEncode({
                  ...incoming,
                  ...metadata,
                  if (importedPatch.isNotEmpty || ownPatch.isNotEmpty)
                    '_manual': {
                      'source': {...importedSource, ...ownSource},
                      'patch': {...importedPatch, ...ownPatch},
                    },
                }),
              }),
            );
          }
          continue;
        }
        if (bound.isNotEmpty ||
            valid.length > 1 ||
            !categories.contains('metadata') ||
            !matchedIncomingWorks.contains(work.id)) {
          continue;
        }
        workIds[work.id] = await _saveWork(
          txn,
          FilmWork.fromRow({...row, 'id': 0}),
        );
        collectionWorks.add(work.id);
      }
      if (categories.contains('metadata')) {
        for (final row in rows('resources')) {
          final current = resources[row['id']];
          final work = workIds[row['work_id']];
          if (current == null || work == null) continue;
          final values = <String, Object?>{};
          final incomingOverrides = Map<String, dynamic>.from(
            jsonDecode(row['metadata_override_json'] as String? ?? '{}') as Map,
          );
          final ownOverrides = Map<String, dynamic>.from(
            jsonDecode(current['metadata_override_json'] as String? ?? '{}')
                as Map,
          );
          if (incomingOverrides.isNotEmpty) {
            values['metadata_override_json'] = jsonEncode({
              ...incomingOverrides,
              ...ownOverrides,
            });
          }
          if (current['work_id'] == null) {
            if ((row['review_required'] ?? 0) == 0) discoveryWorkIds.add(work);
            values.addAll({
              'work_id': work,
              'binding_origin': row['binding_origin'],
              'review_required': row['review_required'] ?? 0,
              'binding_version': (current['binding_version'] as int) + 1,
            });
          }
          if (current['season_number'] == null &&
              row['season_number'] != null &&
              (current['work_id'] == null || current['work_id'] == work)) {
            values.addAll({
              'season_number': row['season_number'],
              'episode_number': row['episode_number'],
              'episode_mapping_origin': row['episode_mapping_origin'],
            });
          }
          if (current['extra_origin'] != 'manual' &&
              row['extra_origin'] == 'manual' &&
              (row['extra_kind'] == null ||
                  mergedRules.types.any((t) => t.id == row['extra_kind']))) {
            values.addAll({
              for (final field in [
                'extra_kind',
                'extra_origin',
                'extra_status',
                'extra_rule_version',
                'extra_evidence_json',
              ])
                field: row[field],
            });
          }
          if (values.isNotEmpty) {
            await txn.update(
              'resources',
              values,
              where: 'id=?',
              whereArgs: [current['id']],
            );
          }
        }
        for (final row in rows('season_metadata')) {
          if (workIds[row['work_id']] case final int work) {
            final existing = await txn.query(
              'season_metadata',
              where: 'work_id=? AND season_number=?',
              whereArgs: [work, row['season_number']],
            );
            if (existing.isNotEmpty) {
              final own = Map<String, dynamic>.from(
                jsonDecode(existing.single['metadata_json'] as String) as Map,
              );
              final incoming = Map<String, dynamic>.from(
                jsonDecode(row['metadata_json'] as String) as Map,
              );
              final combined = _mergeSeasonMetadata(
                _mergeSeasonMetadata(own, incoming),
                own,
              );
              await txn.update(
                'season_metadata',
                {'metadata_json': jsonEncode(combined)},
                where: 'work_id=? AND season_number=?',
                whereArgs: [work, row['season_number']],
              );
              continue;
            }
            await txn.insert('season_metadata', {
              ...row,
              'work_id': work,
            }, conflictAlgorithm: ConflictAlgorithm.ignore);
          }
        }
        for (final row in rows('series_bindings')) {
          final root = rootIds[row['root_id']], work = workIds[row['work_id']];
          if (root == null || work == null) continue;
          validateFilmPath(row['directory_path'] as String);
          await txn.insert('series_bindings', {
            ...row,
            'root_id': root,
            'work_id': work,
          }, conflictAlgorithm: ConflictAlgorithm.ignore);
        }
      }
      for (final table in [
        'work_favorites',
        'film_watch_state',
        'film_disc_watch_state',
        'film_resource_watch_state',
      ]) {
        if (!categories.contains(
          table == 'work_favorites' ? 'favorites' : 'playback',
        )) {
          continue;
        }
        for (final row in rows(table)) {
          final work = workIds[row['work_id']];
          if (work == null) continue;
          final source = row['source_id'] == null
              ? null
              : sources[row['source_id']];
          if (row['source_id'] != null && source == null) continue;
          final resource = resourceIds[row['resource_id']];
          if ((table == 'film_disc_watch_state' ||
                  table == 'film_resource_watch_state') &&
              resource == null) {
            continue;
          }
          await txn.insert(table, {
            ...row,
            'work_id': work,
            'source_id': ?source,
            'resource_id': ?resource,
          }, conflictAlgorithm: ConflictAlgorithm.ignore);
        }
      }
      if (categories.contains('collections')) {
        await _importPortableRelations(txn, rows);
        for (final row in rows('film_collections')) {
          final id = row['id'] as String;
          if (!id.startsWith('custom:')) {
            throw const FilmCatalogException('invalidImport');
          }
          final exists = (await txn.query(
            'film_collections',
            where: 'id=?',
            whereArgs: [id],
          )).isNotEmpty;
          await txn.insert('film_collections', {
            ...row,
            'cover_work_id': workIds[row['cover_work_id']],
          }, conflictAlgorithm: ConflictAlgorithm.ignore);
          if (!exists) result['collections'] = result['collections']! + 1;
        }
        for (final row in rows('collection_members')) {
          if (workIds[row['work_id']] case final int work
              when collectionWorks.contains(row['work_id'])) {
            await txn.insert('collection_members', {
              ...row,
              'work_id': work,
            }, conflictAlgorithm: ConflictAlgorithm.ignore);
          } else {
            result['skipped'] = result['skipped']! + 1;
          }
        }
      }
      if (categories.contains('artwork')) {
        for (final row in rows('root_covers')) {
          if (rootIds[row['root_id']] case final int root) {
            await txn.insert('root_covers', {
              ...row,
              'root_id': root,
              'work_id': workIds[row['work_id']],
            }, conflictAlgorithm: ConflictAlgorithm.ignore);
          }
        }
        for (final row in rows('collection_covers')) {
          await txn.update(
            'film_collections',
            {'custom_path': row['custom_path']},
            where: 'id=? AND custom_path IS NULL',
            whereArgs: [row['id']],
          );
        }
        for (final row in rows('catalog_preferences')) {
          final key = row['key'] as String;
          if (key == 'extra_rules' ||
              key.startsWith(FilmCatalogStore._continueDisplayOrderPrefix)) {
            continue;
          }
          await txn.insert(
            'catalog_preferences',
            row,
            conflictAlgorithm: ConflictAlgorithm.ignore,
          );
        }
      }
    });
    showPosterContentCount =
        await preference('show_poster_content_count') == true;
    featuredLogoAdaptiveSize =
        await preference('featured_logo_adaptive_size') == true;
    extraRules = mergedRules;
    startExtraBackfill();
    _changed();
    if (discoveryWorkIds.isNotEmpty) {
      _notifyFilmDiscovery((
        rootId: null,
        identities: null,
        workIds: discoveryWorkIds,
      ));
    }
    if (categories.contains('collections')) _notifyFilmRelations();
    return result;
  }
}

Future<void> _importPortableRelations(
  DatabaseExecutor txn,
  Iterable<Map<String, Object?>> Function(String) rows,
) async {
  final typed = RegExp(r'^tmdb:(movie|tv):[1-9][0-9]{0,9}$');
  final seriesId = RegExp(
    r'^(manual:[0-9]+:[0-9]+|tmdb:[0-9]+|auto:wikidata:Q[1-9][0-9]{0,14})$',
  );
  final known = <String, bool>{};
  Future<bool> identity(Object? input) async {
    if (input is! String || input.length > 256 || input.isEmpty) return false;
    if (typed.hasMatch(input)) return true;
    return known[input] ??= (await txn.query(
      'works',
      columns: ['id'],
      where: 'identity_key=?',
      whereArgs: [input],
    )).isNotEmpty;
  }

  for (final table in _portableRelationTables) {
    for (final row in rows(table)) {
      Map<String, Object?> entry;
      switch (table) {
        case 'film_relation_edges' || 'film_relation_rejections':
          final first = row['first_identity'];
          final second = row['second_identity'];
          if (!await identity(first) ||
              !await identity(second) ||
              (first as String).compareTo(second as String) >= 0) {
            continue;
          }
          entry = {'first_identity': first, 'second_identity': second};
          if (table == 'film_relation_edges') {
            final type = row['type'];
            if (!FilmRelationType.values.any((value) => value.name == type)) {
              continue;
            }
            entry['type'] = type;
            entry['auto_override'] = row['auto_override'] == 1 ? 1 : 0;
          }
        case 'film_series':
          final id = row['id'];
          final name = row['name'];
          if (id is! String ||
              !id.startsWith('manual:') ||
              !seriesId.hasMatch(id) ||
              name is! String ||
              name.trim().isEmpty ||
              name.length > 512) {
            continue;
          }
          entry = {'id': id, 'name': name};
        case 'film_series_members':
          final id = row['series_id'];
          final work = row['work_identity'];
          final excluded = row['excluded'];
          if (id is! String ||
              !seriesId.hasMatch(id) ||
              !await identity(work) ||
              (excluded != 0 && excluded != 1)) {
            continue;
          }
          entry = {
            'series_id': id,
            'work_identity': work,
            'excluded': excluded,
          };
        case 'film_series_guides':
          final id = row['series_id'];
          final order = row['work_order_json'];
          if (id is! String || !seriesId.hasMatch(id) || order is! String) {
            continue;
          }
          final decoded = jsonDecode(order);
          if (decoded is! List) continue;
          final identities = <String>{};
          for (final work in decoded) {
            if (await identity(work)) identities.add(work as String);
          }
          if (identities.isEmpty) continue;
          entry = {
            'series_id': id,
            'work_order_json': jsonEncode(identities.toList()),
          };
        case 'film_discovery_choices':
          final work = row['identity'];
          final external = row['external_id'];
          final accepted = row['accepted'];
          final provider = row['provider'];
          final scope = row['scope_key'] ?? 'wholeWork';
          final validId = switch (provider) {
            'wikidata' => RegExp(r'^Q[1-9][0-9]{0,14}$'),
            'bangumi' => RegExp(r'^[1-9][0-9]{0,9}$'),
            _ => null,
          };
          if (validId == null ||
              !await identity(work) ||
              external is! String ||
              !validId.hasMatch(external) ||
              (accepted != 0 && accepted != 1) ||
              scope is! String ||
              parseFilmDiscoveryScope(scope)?.key != scope ||
              (provider == 'wikidata' && scope != 'wholeWork')) {
            continue;
          }
          entry = {
            'provider': provider,
            'identity': work,
            'external_id': external,
            'accepted': accepted,
            'scope_key': scope,
          };
        default:
          throw StateError('Unknown portable relationship table');
      }
      await txn.insert(
        table,
        entry,
        conflictAlgorithm: ConflictAlgorithm.ignore,
      );
    }
  }
}
