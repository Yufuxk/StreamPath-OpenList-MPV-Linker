part of 'film_catalog_store.dart';

Future<void> _upgradeServerCatalog(Database db) async {
  await db.execute(
    'ALTER TABLE server_sync_pending RENAME TO server_sync_pending_legacy',
  );
  await db.execute('''CREATE TABLE server_sync_pending (
    source_id TEXT NOT NULL, account TEXT NOT NULL, item_id TEXT NOT NULL,
    state_json TEXT NOT NULL, PRIMARY KEY(source_id,account,item_id))''');
  // 旧队列不携带可靠的账号归属，保留在隔离账号下。
  await db.execute(
    '''INSERT INTO server_sync_pending
    SELECT source_id, '', item_id, state_json FROM server_sync_pending_legacy''',
  );
  await db.execute('DROP TABLE server_sync_pending_legacy');
  await db.execute(
    "ALTER TABLE server_items ADD COLUMN subtitles_json TEXT NOT NULL DEFAULT '[]'",
  );
  await db.execute('''CREATE TABLE server_work_metadata (
    source_id TEXT NOT NULL, item_id TEXT NOT NULL,
    work_id INTEGER NOT NULL REFERENCES works(id) ON DELETE CASCADE,
    data_json TEXT NOT NULL, PRIMARY KEY(source_id,item_id))''');
  await db.execute(
    'CREATE INDEX server_work_by_work ON server_work_metadata(work_id,source_id,item_id)',
  );
  await db.execute('''CREATE TABLE server_season_metadata (
    source_id TEXT NOT NULL, work_id INTEGER NOT NULL REFERENCES works(id) ON DELETE CASCADE,
    season_number INTEGER NOT NULL, data_json TEXT NOT NULL,
    PRIMARY KEY(source_id,work_id,season_number))''');
  await db.execute('''CREATE TABLE server_library_members (
    root_id INTEGER NOT NULL REFERENCES catalog_roots(id) ON DELETE CASCADE,
    resource_id INTEGER NOT NULL REFERENCES resources(id) ON DELETE CASCADE,
    PRIMARY KEY(root_id,resource_id))''');
  await db.execute(
    'CREATE INDEX server_library_by_resource ON server_library_members(resource_id,root_id)',
  );
}

String _sourceListSql(Set<String>? ids) => ids == null
    ? ''
    : ids.isEmpty
    ? 'AND 0'
    : 'AND c.source_id IN (${List.filled(ids.length, '?').join(',')})';

({String sql, List<Object> args}) _visibleFilmRows({
  String? sourceId,
  Set<String>? sourceIds,
  int? rootId,
  bool mainLibrary = false,
  int? workId,
}) {
  final fields = [
    for (final (column, field) in [
      ('title', 'title'),
      ('original_title', 'original_title'),
      ('overview', 'overview'),
      ('year', 'year'),
      ('poster_path', 'poster_path'),
      ('backdrop_path', 'backdrop_path'),
    ])
      "CASE WHEN m.rowid IS NULL THEN w.$column "
          "WHEN json_type(w.metadata_json, '\$._manual.patch.$field') IS NOT NULL "
          "THEN json_extract(w.metadata_json, '\$._manual.patch.$field') "
          "ELSE json_extract(m.data_json, '\$.$column') END AS $column",
  ].join(',');
  return (
    sql:
        '''WITH eligible AS (
      SELECT r.*, c.source_id, c.source_kind FROM resources r
      JOIN catalog_roots c ON c.id=r.root_id
      WHERE r.availability='present' AND r.work_id IS NOT NULL
      AND ${FilmCatalogStore._rootEnabledSql} AND ${FilmCatalogStore._libraryMembershipEnabledSql}
      ${sourceId == null ? '' : 'AND c.source_id=?'}
      ${_sourceListSql(sourceIds)}
      ${mainLibrary ? 'AND ${FilmCatalogStore._mainLibrarySql}' : ''}
      ${rootId == null ? '' : 'AND ${FilmCatalogStore._requestedRootSql}'}
      ${workId == null ? '' : 'AND r.work_id=?'}
    ), projected AS (
      SELECT w.id,w.media_type,w.tmdb_id,w.identity_key,
        CASE WHEN m.rowid IS NULL THEN w.metadata_origin ELSE 'server' END AS metadata_origin,
        $fields,
        CASE WHEN m.rowid IS NULL THEN w.metadata_json ELSE
          json_patch(json_extract(m.data_json,'\$.metadata_json'),
            COALESCE(json_extract(w.metadata_json,'\$._manual.patch'),'{}')) END AS metadata_json,
        w.metadata_language,w.metadata_fetched_at,
        m.data_json AS server_projection,w.metadata_json AS stored_metadata
      FROM works w LEFT JOIN server_work_metadata m ON m.rowid=(
        SELECT sm.rowid FROM server_work_metadata sm
        WHERE sm.work_id=w.id AND EXISTS (
          SELECT 1 FROM eligible r WHERE r.work_id=w.id AND r.source_id=sm.source_id)
        AND (w.metadata_origin='server' OR NOT EXISTS (
          SELECT 1 FROM eligible r WHERE r.work_id=w.id AND r.source_kind NOT IN ('jellyfin','emby')))
        ORDER BY sm.source_id, sm.item_id LIMIT 1
      )
    )''',
    args: [
      ?sourceId,
      ...?sourceIds,
      if (rootId != null) ...[rootId, rootId],
      ?workId,
    ],
  );
}

FilmWork _visibleFilmWork(Map<String, Object?> row) {
  if (row['server_projection'] case final String projection) {
    final raw = (jsonDecode(projection) as Map).cast<String, Object?>();
    final source = filmWorkMetadata(
      FilmWork.fromRow({...raw, 'id': row['id']}),
    );
    final patch = filmMetadataOverrides(
      jsonDecode(row['stored_metadata'] as String) as Map,
    );
    final effective = filmApplyMetadata(source, patch);
    return FilmWork.fromRow({
      ...row,
      for (final key in filmMetadataRowFields) key: effective[key],
      'metadata_json': jsonEncode(
        effective..removeWhere((key, _) => filmMetadataRowFields.contains(key)),
      ),
    });
  }
  return FilmWork.fromRow(row);
}

String _serverId(Object? value) {
  if (value is! String || !RegExp(r'^[A-Za-z0-9._-]+$').hasMatch(value)) {
    throw const FilmCatalogException('invalidMetadata');
  }
  return value;
}

String? _serverImage(String source, Map item, String type, {String? index}) {
  final tags = item['ImageTags'] as Map?;
  final tag = type == 'Backdrop'
      ? (item['BackdropImageTags'] as List?)?.firstOrNull
      : tags?[type];
  if (tag is! String) return null;
  return FilmImageReference(
    'server',
    source,
    _serverId(item['Id']),
    type: type,
    tag: tag,
    index: index,
  ).encode();
}

FilmWork _serverWork(
  MediaConnection config,
  String serverId,
  Map item,
  FilmMediaType type,
  String language,
) {
  final provider = item['ProviderIds'] as Map?;
  final tmdb = int.tryParse('${provider?['Tmdb'] ?? ''}') ?? 0;
  final title = item['Name'] as String;
  final people = (item['People'] as List? ?? [])
      .whereType<Map>()
      .map(
        (person) => <String, dynamic>{
          if (person['Id'] != null) 'id': person['Id'],
          if (person['Id'] != null)
            'identity': 'server:$serverId:${person['Id']}',
          'name': person['Name'],
          'character': person['Role'],
          'job': person['Type'],
          if (person['Id'] != null && person['PrimaryImageTag'] != null)
            'profile_path': FilmImageReference(
              'server',
              config.id,
              _serverId(person['Id']),
              type: 'Primary',
              tag: person['PrimaryImageTag'] as String,
            ).encode(),
        },
      )
      .toList();
  final runtime = ((item['RunTimeTicks'] as num? ?? 0) / 600000000).round();
  return FilmWork(
    type: type,
    tmdbId: tmdb > 0 ? tmdb : 0,
    identityKey: 'server:$serverId:${_serverId(item['Id'])}',
    metadataOrigin: 'server',
    title: title,
    originalTitle: item['OriginalTitle'] as String? ?? title,
    year: (item['ProductionYear'] as num?)?.toInt(),
    overview: item['Overview'] as String? ?? '',
    language: language,
    posterPath: _serverImage(config.id, item, 'Primary'),
    backdropPath: _serverImage(config.id, item, 'Backdrop', index: '0'),
    metadata: {
      'logo_path': _serverImage(config.id, item, 'Logo'),
      'poster_candidates': [
        if (_serverImage(config.id, item, 'Primary') case final String image)
          {'path': image},
      ],
      'logo_candidates': [
        if (_serverImage(config.id, item, 'Logo') case final String image)
          {'path': image},
      ],
      'backdrop_candidates': [
        for (
          var i = 0;
          i < (item['BackdropImageTags'] as List? ?? []).length;
          i++
        )
          {
            'path': FilmImageReference(
              'server',
              config.id,
              _serverId(item['Id']),
              type: 'Backdrop',
              tag: (item['BackdropImageTags'] as List)[i] as String,
              index: '$i',
            ).encode(),
          },
      ],
      'certification': item['OfficialRating'] as String?,
      'vote_average': item['CommunityRating'] as num?,
      'release_date': (item['PremiereDate'] as String?)?.split('T').first,
      'server_date_created': item['DateCreated'] as String?,
      'genres': [
        for (final genre in item['Genres'] as List? ?? []) {'name': genre},
      ],
      'production_countries': [
        for (final country in item['ProductionLocations'] as List? ?? [])
          {'name': country},
      ],
      'origin_country': item['ProductionLocations'] as List? ?? [],
      if (runtime > 0) 'runtime': runtime,
      'credits': {
        'cast': people.where((p) => p['job'] == 'Actor').toList(),
        'crew': people.where((p) => p['job'] != 'Actor').toList(),
      },
      'server_item_id': item['Id'],
      'server_source_id': config.id,
    },
  );
}

extension FilmCatalogServerData on FilmCatalogStore {
  Future<void> setServerEnabled(String source, bool enabled) =>
      setPreference('server_enabled:$source', enabled);

  Future<void> setServerLibraryMode(MediaConnection config) =>
      setPreference('server_main:${config.id}', config.includeInMainLibrary);

  Future<void> rememberServerIdentity(String source, String server) async {
    if (await preference('server_identity:$source') != server) {
      await setPreference('server_identity:$source', server);
    }
  }

  Future<void> reconcileServerSources(Set<String> sources) async {
    final owners = <String>{
      for (final row in await _db.query(
        'film_playlists',
        columns: ['source_id'],
        where: "kind='server'",
        distinct: true,
      ))
        row['source_id'] as String,
      for (final root in await roots())
        if (root.sourceKind.isMediaServer) root.sourceId,
      for (final row in await _db.query(
        'film_collections',
        columns: ['id'],
        where: "id LIKE 'server:%'",
      ))
        (row['id'] as String).substring(
          'server:'.length,
          (row['id'] as String).lastIndexOf(':'),
        ),
    };
    for (final source in owners.difference(sources)) {
      await removeServerData(source);
    }
  }

  Future<void> removeServerData(
    String source, {
    bool preservePending = false,
  }) async {
    await _db.transaction((txn) async {
      await txn.delete(
        'film_playlists',
        where: "source_id=? AND kind='server'",
        whereArgs: [source],
      );
      final prefix = 'server:$source:';
      for (final row in await txn.query('film_collections', columns: ['id'])) {
        if ((row['id'] as String).startsWith(prefix)) {
          await txn.delete(
            'film_collections',
            where: 'id=?',
            whereArgs: [row['id']],
          );
        }
      }
      await txn.delete(
        'catalog_roots',
        where: 'source_id=?',
        whereArgs: [source],
      );
      await txn.delete(
        'server_items',
        where: 'source_id=?',
        whereArgs: [source],
      );
      for (final table in [
        'server_work_metadata',
        'server_season_metadata',
        if (!preservePending) 'server_sync_pending',
      ]) {
        await txn.delete(table, where: 'source_id=?', whereArgs: [source]);
      }
      await txn.delete(
        'catalog_preferences',
        where: 'key IN (?, ?, ?)',
        whereArgs: [
          'server_identity:$source',
          'server_enabled:$source',
          'server_main:$source',
        ],
      );
    });
    _changed();
  }

  Future<void> saveServerSeason(
    MediaConnection config,
    Map<String, dynamic> item,
    int work, {
    DatabaseExecutor? transaction,
  }) async {
    final season = (item['IndexNumber'] as num?)?.toInt();
    if (season == null || season < 0) return;
    final db = transaction ?? _db;
    final previous = await _serverSeason(db, config.id, work, season);
    await _writeServerSeason(db, config.id, work, season, {
      ...previous,
      'season_number': season,
      'name': item['Name'],
      'overview': item['Overview'] ?? '',
      'poster_path': _serverImage(config.id, item, 'Primary'),
      'episodes': previous['episodes'] ?? [],
    });
    if (transaction == null) _changed();
  }

  Future<Map<String, dynamic>> _serverSeason(
    DatabaseExecutor db,
    String source,
    int work,
    int season,
  ) async {
    final rows = await db.query(
      'server_season_metadata',
      where: 'source_id=? AND work_id=? AND season_number=?',
      whereArgs: [source, work, season],
    );
    return rows.isEmpty
        ? {}
        : (jsonDecode(rows.single['data_json'] as String) as Map)
              .cast<String, dynamic>();
  }

  Future<void> _writeServerSeason(
    DatabaseExecutor db,
    String source,
    int work,
    int season,
    Map<String, dynamic> data,
  ) => db.insert('server_season_metadata', {
    'source_id': source,
    'work_id': work,
    'season_number': season,
    'data_json': jsonEncode(data),
  }, conflictAlgorithm: ConflictAlgorithm.replace);

  Future<Map<String, dynamic>?> serverSeason(
    String source,
    int work,
    int season,
  ) async {
    final data = await _serverSeason(_db, source, work, season);
    final base = await this.season(work, season);
    return data.isEmpty ? base : _mergeSeasonMetadata(data, base ?? {});
  }

  Future<void> finishServerCollections(
    String source,
    Set<String> itemIds,
  ) async {
    final prefix = 'server:$source:';
    await _db.transaction((txn) async {
      final collections = await txn.query('film_collections', columns: ['id']);
      for (final row in collections) {
        final id = row['id'] as String;
        if (id.startsWith(prefix) &&
            !itemIds.contains(id.substring(prefix.length))) {
          await txn.delete('film_collections', where: 'id=?', whereArgs: [id]);
        }
      }
    });
    _changed();
  }

  Future<List<Map<String, Object?>>> serverDirectory(
    String source,
    String path,
  ) async {
    validateFilmPath(path);
    final prefix = path.isEmpty ? '' : '$path/';
    final escaped = prefix
        .replaceAll('\\', '\\\\')
        .replaceAll('%', '\\%')
        .replaceAll('_', '\\_');
    final rows = await _readDb.rawQuery(
      '''SELECT DISTINCT r.relative_path FROM resources r JOIN catalog_roots c ON c.id=r.root_id
      WHERE c.source_id=? AND r.availability='present' AND r.relative_path LIKE ? ESCAPE '\\' ''',
      [source, '$escaped%'],
    );
    final names = <String, bool>{};
    for (final row in rows) {
      final tail = (row['relative_path'] as String).substring(prefix.length);
      final separator = tail.indexOf('/');
      names[separator < 0 ? tail : tail.substring(0, separator)] =
          separator >= 0;
    }
    return [
      for (final row in names.entries)
        {'name': row.key, 'directory': row.value},
    ];
  }

  Future<bool> applyServerUserData(
    String source,
    String item,
    Map<String, dynamic> userData,
  ) async {
    if (userData['Played'] is! bool ||
        userData['PlaybackPositionTicks'] is! num) {
      return false;
    }
    final account =
        await preference('server_identity:$source') as String? ?? '';
    final watchKeys = <Object>{};
    final applied = await _db.transaction((txn) async {
      if ((await txn.query(
        'server_sync_pending',
        where: 'source_id=? AND account=? AND item_id=?',
        whereArgs: [source, account, item],
      )).isNotEmpty) {
        return false;
      }
      final rows = await txn.rawQuery(
        '''SELECT r.*,c.media_type FROM resources r
        JOIN catalog_roots c ON c.id=r.root_id JOIN server_items s ON s.resource_id=r.id WHERE s.source_id=? AND s.item_id=?''',
        [source, item],
      );
      final keys = <(int, int, int)>{};
      final position =
          ((userData['PlaybackPositionTicks'] as num? ?? 0) / 10000).round();
      final watched = userData['Played'] == true;
      final now = DateTime.now().millisecondsSinceEpoch;
      for (final row in rows) {
        if (row['work_id'] == null ||
            row['media_type'] == 'tv' && row['episode_number'] == null) {
          continue;
        }
        watchKeys.add(row['work_id'] as int);
        watchKeys.add(
          row['media_type'] == 'movie' && row['extra_status'] == 'extra'
              ? ('resource', row['id'], row['work_id'])
              : (
                  source,
                  row['work_id'],
                  row['media_type'] == 'movie' ? -1 : row['season_number'],
                  row['media_type'] == 'movie' ? -1 : row['episode_number'],
                ),
        );
        if (row['media_type'] == 'movie' && row['extra_status'] == 'extra') {
          await txn.insert(
            'film_resource_watch_state',
            {
              'resource_id': row['id'],
              'work_id': row['work_id'],
              'watched': watched ? 1 : 0,
              'position_ms': watched ? 0 : position,
              'observed_at': now,
            },
            conflictAlgorithm: ConflictAlgorithm.replace,
          );
          continue;
        }
        final key = (
          row['work_id'] as int,
          row['season_number'] as int? ?? -1,
          row['episode_number'] as int? ?? -1,
        );
        if (!keys.add(key)) continue;
        await txn.rawInsert(
          '''INSERT INTO film_watch_state(source_id,work_id,season_number,episode_number,watched,position_ms,observed_at)
          VALUES(?,?,?,?,?,?,?) ON CONFLICT(source_id,work_id,season_number,episode_number) DO UPDATE SET
          watched=excluded.watched,position_ms=excluded.position_ms,observed_at=excluded.observed_at''',
          [
            source,
            key.$1,
            key.$2,
            key.$3,
            watched ? 1 : 0,
            watched ? 0 : position,
            now,
          ],
        );
      }
      await txn.update(
        'server_items',
        {'user_data_json': jsonEncode(userData)},
        where: 'source_id=? AND item_id=?',
        whereArgs: [source, item],
      );
      return true;
    });
    if (applied) {
      _pendingWatchKeys?.addAll(watchKeys);
      _notifyChange(watch: true, data: false);
    }
    return applied;
  }

  Future<Map<FilmMediaType, FilmCatalogRoot>> serverRoots(
    MediaConnection config,
  ) async {
    final result = <FilmMediaType, FilmCatalogRoot>{};
    final current = await roots();
    for (final type in FilmMediaType.values) {
      final path = type == FilmMediaType.movie ? 'movies' : 'series';
      final existing = current
          .where((r) => r.sourceId == config.id && r.path == path)
          .firstOrNull;
      final id =
          existing?.id ??
          await addRoot(
            sourceId: config.id,
            kind: config.kind,
            path: path,
            type: type,
            name: config.name,
          );
      result[type] = (await root(id))!;
    }
    return result;
  }

  Future<void> replaceServerCatalog(
    MediaConnection config,
    String serverId,
    Map<FilmMediaType, FilmCatalogRoot> roots,
    Map<FilmMediaType, int> generations, {
    required List<Map<String, dynamic>> works,
    required List<Map<String, dynamic>> seasons,
    required List<Map<String, dynamic>> episodes,
    required Map<String, ({String name, Set<String> items})>? libraries,
    required bool Function() cancelled,
  }) async {
    await _openServerSnapshot();
    final language = await this.language();
    final changed = {for (final type in FilmMediaType.values) type: <int>{}};
    await _db.transaction((txn) async {
      void check() {
        if (cancelled()) throw const FilmCatalogException('cancelled');
      }

      final ids = <String, int>{};
      await txn.delete(
        'server_season_metadata',
        where: 'source_id=?',
        whereArgs: [config.id],
      );
      for (final item in works) {
        check();
        final type = item['Type'] == 'Movie'
            ? FilmMediaType.movie
            : FilmMediaType.tv;
        final id = await saveServerWork(
          config,
          serverId,
          item,
          type,
          transaction: txn,
          metadataLanguage: language,
        );
        ids[item['Id'] as String] = id;
        if (type == FilmMediaType.movie) {
          if (await saveServerResources(
            config,
            roots[type]!,
            generations[type]!,
            item,
            id,
            transaction: txn,
          )) {
            changed[type]!.add(id);
          }
        }
      }
      for (final season in seasons) {
        check();
        final work = ids[season['SeriesId'] ?? season['ParentId']];
        if (work != null) {
          await saveServerSeason(config, season, work, transaction: txn);
        }
      }
      for (final episode in episodes) {
        check();
        final work = ids[episode['SeriesId']];
        if (work != null) {
          if (await saveServerResources(
            config,
            roots[FilmMediaType.tv]!,
            generations[FilmMediaType.tv]!,
            episode,
            work,
            transaction: txn,
          )) {
            changed[FilmMediaType.tv]!.add(work);
          }
        }
      }
      for (final entry in roots.entries) {
        await txn.update(
          'catalog_roots',
          {'display_name': config.name},
          where: 'id=?',
          whereArgs: [entry.value.id],
        );
        await _commitScan(
          txn,
          entry.value.id,
          generations[entry.key]!,
          cancelled: cancelled,
        );
      }
      if (libraries != null) {
        await _replaceServerLibraries(txn, config, libraries);
      }
      check();
    });
    for (final entry in roots.entries) {
      if (changed[entry.key]!.isNotEmpty) {
        _notifyFilmDiscovery((
          rootId: entry.value.id,
          identities: null,
          workIds: changed[entry.key]!,
        ));
      }
    }
    _changed();
  }

  Future<void> _replaceServerLibraries(
    DatabaseExecutor txn,
    MediaConnection config,
    Map<String, ({String name, Set<String> items})> libraries,
  ) async {
    await txn.rawDelete(
      "DELETE FROM server_library_members WHERE root_id IN (SELECT id FROM catalog_roots WHERE source_id=? AND root_path LIKE 'libraries/%')",
      [config.id],
    );
    await txn.update(
      'catalog_roots',
      {'scan_status': 'idle'},
      where: "source_id=? AND root_path LIKE 'libraries/%'",
      whereArgs: [config.id],
    );
    final now = DateTime.now().millisecondsSinceEpoch;
    for (final entry in libraries.entries) {
      final path = 'libraries/${_serverId(entry.key)}';
      await txn.rawInsert(
        '''INSERT INTO catalog_roots
        (source_id,source_kind,root_path,root_path_key,display_name,media_type,created_at,scan_status,last_success_at)
        VALUES (?,?,?,?,?,'mixed',?,'completed',?) ON CONFLICT(source_id,root_path_key)
        DO UPDATE SET display_name=excluded.display_name, scan_status='completed', last_success_at=excluded.last_success_at''',
        [
          config.id,
          config.kind.name,
          path,
          path,
          '${config.name} · ${entry.value.name}',
          now,
          now,
        ],
      );
      final rows = await txn.query(
        'catalog_roots',
        columns: ['id'],
        where: 'source_id=? AND root_path=?',
        whereArgs: [config.id, path],
      );
      final root = rows.single['id'];
      final items = entry.value.items.toList();
      for (var start = 0; start < items.length; start += 400) {
        final batch = items.skip(start).take(400).toList();
        await txn.rawInsert(
          '''INSERT OR IGNORE INTO server_library_members(root_id,resource_id)
          SELECT ?, s.resource_id FROM server_items s JOIN resources r ON r.id=s.resource_id
          WHERE s.source_id=? AND r.availability='present'
          AND s.item_id IN (${List.filled(batch.length, '?').join(',')})''',
          [root, config.id, ...batch],
        );
      }
    }
  }

  Future<int?> serverWorkId(String source, String item) async =>
      (await _db.query(
            'server_work_metadata',
            columns: ['work_id'],
            where: 'source_id=? AND item_id=?',
            whereArgs: [source, item],
          )).firstOrNull?['work_id']
          as int?;

  Future<String?> serverWorkItem(String source, int workId) async {
    final rows = await _db.query(
      'server_work_metadata',
      columns: ['item_id'],
      where: 'source_id=? AND work_id=?',
      whereArgs: [source, workId],
      orderBy: 'item_id',
      limit: 1,
    );
    return rows.firstOrNull?['item_id'] as String?;
  }

  Future<int> saveServerWork(
    MediaConnection config,
    String serverId,
    Map<String, dynamic> item,
    FilmMediaType type, {
    Transaction? transaction,
    String? metadataLanguage,
  }) async {
    final language = metadataLanguage ?? await this.language();
    Future<int> save(Transaction txn) async {
      final work = _serverWork(config, serverId, item, type, language);
      final row = (await txn.query(
        'works',
        where: 'identity_key=?',
        whereArgs: [work.identity],
      )).firstOrNull;
      final current = row == null ? null : FilmWork.fromRow(row);
      final existing = await txn.query(
        'server_work_metadata',
        where: 'source_id=? AND item_id=?',
        whereArgs: [config.id, item['Id']],
      );
      final old = existing.firstOrNull;
      final previous = old == null
          ? null
          : (jsonDecode(old['data_json'] as String) as Map);
      final incoming = work.toRow();
      final metadata = {...work.metadata};
      if (previous != null) {
        final fields = jsonDecode(previous['metadata_json'] as String) as Map;
        for (final (key, field) in [
          ('certification', 'OfficialRating'),
          ('vote_average', 'CommunityRating'),
          ('genres', 'Genres'),
          ('release_date', 'PremiereDate'),
        ]) {
          if (!item.containsKey(field) && fields.containsKey(key)) {
            metadata[key] = fields[key];
          }
        }
      }
      incoming['metadata_json'] = jsonEncode(metadata);
      final payload = jsonEncode(incoming);
      if (current != null &&
          old?['work_id'] == current.id &&
          old?['data_json'] == payload) {
        return current.id;
      }
      final id =
          current == null || current.metadata['server_source_id'] == config.id
          ? await _saveWork(
              txn,
              FilmWork.fromRow({...incoming, 'id': 0}),
              row: incoming,
            )
          : current.id;
      await txn.insert('server_work_metadata', {
        'source_id': config.id,
        'item_id': item['Id'],
        'work_id': id,
        'data_json': payload,
      }, conflictAlgorithm: ConflictAlgorithm.replace);
      return id;
    }

    final id = transaction == null
        ? await _db.transaction(save)
        : await save(transaction);
    if (transaction == null) _changed();
    return id;
  }

  Future<bool> saveServerResources(
    MediaConnection config,
    FilmCatalogRoot root,
    int generation,
    Map<String, dynamic> item,
    int workId, {
    Transaction? transaction,
  }) async {
    final itemId = _serverId(item['Id']);
    final versions = (item['MediaSources'] as List? ?? [])
        .whereType<Map>()
        .toList();
    if (versions.isEmpty) {
      versions.add({'Id': '', 'Container': item['Container'] ?? 'mkv'});
    }
    final season = root.type == FilmMediaType.tv
        ? (item['ParentIndexNumber'] as num?)?.toInt()
        : null;
    final episode = root.type == FilmMediaType.tv
        ? (item['IndexNumber'] as num?)?.toInt()
        : null;
    final entries = <FilmScanEntry>[];
    final versionIds = <String>[];
    for (final version in versions) {
      final remoteId = version['Id'] == '' ? '' : _serverId(version['Id']);
      final id = remoteId.isEmpty ? itemId : remoteId;
      final extension = version['Container'] as String? ?? 'mkv';
      if (!RegExp(r'^[A-Za-z0-9]+$').hasMatch(extension)) {
        throw const FilmCatalogException('invalidMetadata');
      }
      final name = '$id.$extension';
      final directory = '${root.path}/$itemId/$id';
      versionIds.add(remoteId);
      entries.add(
        FilmScanEntry(
          path: '$directory/$name',
          parentPath: directory,
          name: name,
          mediaKind: 'video',
        ),
      );
    }
    var bindingChanged = false;
    Future<void> save(Transaction txn) async {
      await _stage(txn, root, generation, entries);
      for (var i = 0; i < entries.length; i++) {
        final entry = entries[i];
        final rows = await txn.query(
          'resources',
          where: 'root_id=? AND path_key=?',
          whereArgs: [root.id, entry.path],
        );
        final resource = rows.single;
        if (resource['extra_origin'] != 'manual') {
          final originalPath = versions[i]['Path'] as String?;
          final originalName = originalPath
              ?.replaceAll('\\', '/')
              .split('/')
              .last;
          if (originalName != null && originalName.isNotEmpty) {
            final extra = FilmExtraClassifier(
              extraRules,
            ).classify(name: originalName, path: originalName, rootPath: '');
            await txn.update(
              'resources',
              {
                ..._extraValues(extra, extraRules.classificationVersion),
                'extra_evidence_json': jsonEncode({
                  ...extra.evidence,
                  'source_name': originalName.split('?').first,
                }),
              },
              where: 'id=?',
              whereArgs: [resource['id']],
            );
          }
        }
        if (resource['binding_origin'] != 'manual') {
          bindingChanged |=
              resource['work_id'] != workId && resource['review_required'] == 0;
          final preserveEpisode =
              resource['work_id'] == workId &&
              resource['episode_mapping_origin'] == 'manual';
          final hasEpisode = season != null && episode != null && episode > 0;
          await txn.update(
            'resources',
            {
              'work_id': workId,
              'binding_origin': 'server',
              if (!preserveEpisode) ...{
                'season_number': hasEpisode ? season : null,
                'episode_number': hasEpisode ? episode : null,
                'episode_mapping_origin': hasEpisode ? 'server' : 'unset',
              },
            },
            where: 'id=?',
            whereArgs: [resource['id']],
          );
        }
        await txn.rawInsert(
          '''INSERT INTO server_items(source_id,item_id,resource_id,media_source_id,user_data_json,subtitles_json)
          VALUES(?,?,?,?,?,?) ON CONFLICT(source_id,item_id,media_source_id) DO UPDATE SET
          resource_id=excluded.resource_id,
          user_data_json=CASE WHEN excluded.user_data_json='{}' THEN server_items.user_data_json ELSE excluded.user_data_json END,
          subtitles_json=excluded.subtitles_json''',
          [
            config.id,
            itemId,
            resource['id'],
            versionIds[i],
            jsonEncode(item['UserData'] ?? {}),
            jsonEncode(
              _serverSubtitles(
                versions[i]['MediaStreams'] ??
                    (versions.length == 1 ? item['MediaStreams'] : null),
              ),
            ),
          ],
        );
        await saveServerVersion(
          resource['id'] as int,
          path: versions[i]['Path'] as String?,
          name: versions[i]['Name'] as String?,
          transaction: txn,
        );
      }
      if (root.type == FilmMediaType.tv &&
          season != null &&
          episode != null &&
          episode > 0) {
        final data = await _serverSeason(txn, config.id, workId, season);
        data['season_number'] = season;
        final episodes = (data['episodes'] as List? ?? [])
            .whereType<Map>()
            .where((row) => row['episode_number'] != episode)
            .toList();
        episodes.add({
          'id': itemId,
          'name': item['Name'],
          'overview': item['Overview'] ?? '',
          'season_number': season,
          'episode_number': episode,
          'runtime': ((item['RunTimeTicks'] as num? ?? 0) / 600000000).round(),
          'still_path':
              _serverImage(config.id, item, 'Primary') ??
              _serverImage(config.id, item, 'Thumb'),
        });
        data['episodes'] = episodes;
        await _writeServerSeason(txn, config.id, workId, season, data);
      }
    }

    if (transaction == null) {
      await _db.transaction(save);
      _changed();
    } else {
      await save(transaction);
    }
    return bindingChanged;
  }

  Future<List<Map<String, Object?>>> serverResources(
    String source, {
    String? itemId,
  }) => _readDb.rawQuery(
    '''SELECT s.*, r.relative_path,
    r.name, r.parent_path, r.work_id, r.season_number, r.episode_number FROM server_items s JOIN resources r ON r.id=s.resource_id
    WHERE s.source_id=? ${itemId == null ? '' : 'AND s.item_id=?'} AND r.availability='present' ORDER BY r.relative_path''',
    [source, ?itemId],
  );
  Future<Map<String, Object?>?> serverResource(
    String source,
    String path,
  ) async => (await _readDb.rawQuery(
    '''SELECT s.*
    FROM server_items s JOIN resources r ON r.id=s.resource_id WHERE s.source_id=? AND r.relative_path=?''',
    [source, path],
  )).firstOrNull;

  Future<Map<String, ({String item, String version, int index, String format})>>
  serverSubtitles(String source, String parent) async {
    final rows = await _readDb.rawQuery(
      '''SELECT s.item_id,s.media_source_id,s.subtitles_json,r.name
      FROM server_items s JOIN resources r ON r.id=s.resource_id
      WHERE s.source_id=? AND r.parent_path=? AND r.availability='present'
      AND s.media_source_id<>'' AND s.subtitles_json<>'[]' ''',
      [source, parent],
    );
    return {
      for (final row in rows)
        for (final stream
            in (jsonDecode(row['subtitles_json'] as String) as List)
                .cast<Map>())
          "${p.basenameWithoutExtension(row['name'] as String)}.sp-sub-${stream['index']}.${stream['language']}.${stream['format']}":
              (
                item: row['item_id'] as String,
                version: row['media_source_id'] as String,
                index: stream['index'] as int,
                format: stream['format'] as String,
              ),
    };
  }

  Future<void> saveServerCollection(
    MediaConnection config,
    Map<String, dynamic> item,
    List<int> members,
  ) async {
    final id = 'server:${config.id}:${_serverId(item['Id'])}';
    await _db.transaction((txn) async {
      await txn.rawInsert(
        '''INSERT INTO film_collections(id,name,poster_path) VALUES(?,?,?) ON CONFLICT(id)
        DO UPDATE SET name=excluded.name,poster_path=excluded.poster_path''',
        [id, item['Name'], _serverImage(config.id, item, 'Primary')],
      );
      await txn.delete(
        'collection_members',
        where: 'collection_id=?',
        whereArgs: [id],
      );
      for (final work in members.toSet()) {
        await txn.insert('collection_members', {
          'collection_id': id,
          'work_id': work,
        }, conflictAlgorithm: ConflictAlgorithm.ignore);
      }
    });
    _changed();
  }

  Future<void> queueServerState(
    String source,
    String item,
    Map<String, dynamic> state,
  ) async {
    final account =
        await preference('server_identity:$source') as String? ?? '';
    await _db.transaction((txn) async {
      final previous = await txn.query(
        'server_sync_pending',
        where: 'source_id=? AND account=? AND item_id=?',
        whereArgs: [source, account, item],
      );
      final merged = <String, dynamic>{
        if (previous.isNotEmpty)
          ...Map<String, dynamic>.from(
            jsonDecode(previous.single['state_json'] as String) as Map,
          ),
        ...state,
      };
      await txn.insert('server_sync_pending', {
        'source_id': source,
        'account': account,
        'item_id': item,
        'state_json': jsonEncode(merged),
      }, conflictAlgorithm: ConflictAlgorithm.replace);
    });
  }

  Future<List<Map<String, dynamic>>> pendingServerStates(String source) async {
    final account =
        await preference('server_identity:$source') as String? ?? '';
    return (await _readDb.query(
          'server_sync_pending',
          where: 'source_id=? AND account=?',
          whereArgs: [source, account],
        ))
        .map(
          (row) => <String, dynamic>{
            'itemId': row['item_id'],
            'state': jsonDecode(row['state_json'] as String),
          },
        )
        .toList();
  }

  Future<void> acknowledgeServerState(
    String source,
    String item,
    Map<String, dynamic> state,
  ) async {
    final account =
        await preference('server_identity:$source') as String? ?? '';
    await _db.delete(
      'server_sync_pending',
      where: 'source_id=? AND account=? AND item_id=? AND state_json=?',
      whereArgs: [source, account, item, jsonEncode(state)],
    );
  }
}

List<Map<String, Object>> _serverSubtitles(Object? streams) => [
  for (final row in (streams as List? ?? []).whereType<Map>())
    if (row['Type'] == 'Subtitle' &&
        row['IsExternal'] == true &&
        row['Index'] is int &&
        const [
          'srt',
          'subrip',
          'ass',
          'ssa',
          'vtt',
          'webvtt',
        ].contains(row['Codec']))
      {
        'index': row['Index'] as int,
        'format': switch (row['Codec']) {
          'subrip' => 'srt',
          'webvtt' => 'vtt',
          final String codec => codec,
          _ => throw const FilmCatalogException('invalidMetadata'),
        },
        'language': switch (row['Language']) {
          final String code when RegExp(r'^[A-Za-z-]+$').hasMatch(code) => code,
          _ => 'und',
        },
      },
];
