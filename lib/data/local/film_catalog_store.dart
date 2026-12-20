import 'dart:convert';
import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show rootBundle;
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../models/film_catalog_item.dart';
import '../models/film_relation.dart';
import '../models/film_relation_discovery.dart';
import '../models/film_metadata_edit.dart';
import '../models/film_fast_task.dart';
import '../models/film_directory_exclusions.dart';
import '../models/media_source.dart';
import '../models/film_home_section.dart';
import '../models/media_library_config.dart';
import '../models/media_library_item.dart';
import '../models/film_watch_state.dart';
import '../models/film_extra.dart';
import '../../domain/services/film_extra_classifier.dart';
import '../../core/utils/video_filename_parser.dart';
import '../../core/utils/cli_data_lease.dart';
import '../../core/utils/file_sort.dart';
import '../models/video_queue.dart';
import '../models/film_collection.dart';
import '../models/media_connection.dart';
import '../models/film_image_reference.dart';
import '../models/film_playlist.dart';
import '../models/film_version.dart';
import '../models/playback_media_info.dart';
import '../../domain/services/film_version_resolver.dart';
import '../../domain/services/film_video_timeline.dart';

part 'film_catalog_phase5.dart';
part 'film_catalog_servers.dart';
part 'film_catalog_portability.dart';
part 'film_catalog_playlists.dart';
part 'film_catalog_versions.dart';
part 'film_catalog_fast_tasks.dart';
part 'film_catalog_extras.dart';
part 'film_catalog_metadata.dart';
part 'film_catalog_relations.dart';
part 'film_catalog_discovery.dart';

/// 永久影视目录；远端操作始终在写事务外完成。
class FilmCatalogStore extends ChangeNotifier {
  FilmCatalogStore._(this._db, this._factory);
  final Database _db;
  final DatabaseFactory _factory;
  Database? _serverSnapshotReader;
  Future<void>? _openingServerSnapshot;
  Database get _readDb => _serverSnapshotReader ?? _db;

  Future<void> _openServerSnapshot() {
    if (_db.path == inMemoryDatabasePath) return Future.value();
    return _openingServerSnapshot ??=
        () async {
          // 目录事务提交前，播放器仍能读取上次提交的资源和版本。
          final mode = await _db.rawQuery('PRAGMA journal_mode=WAL');
          if (mode.single.values.single != 'wal') {
            throw const FilmCatalogException('catalogStorageFailed');
          }
          _serverSnapshotReader = await _factory.openDatabase(
            _db.path,
            options: OpenDatabaseOptions(readOnly: true, singleInstance: false),
          );
        }().onError<Exception>((error, stack) {
          _openingServerSnapshot = null;
          Error.throwWithStackTrace(error, stack);
        });
  }

  int _maxFavoritesPerSource = MediaLibraryConfig.defaultMaxFavoritesPerSource;
  FilmExtraRules extraRules = const FilmExtraRules();
  Future<void>? _extraTask;
  bool _closing = false;
  String? extraError;
  // 同一来源的分类封面在本次运行中保持选择，重启后重新随机。
  final _categoryCovers = <(String?, String), (int, String)>{};
  int _notificationDepth = 0;
  bool _notificationPending = false;
  final _watchChanges = ChangeNotifier();
  Listenable get watchChanges => _watchChanges;
  final _dataChanges = ChangeNotifier();
  Listenable get dataChanges => _dataChanges;
  static const _continueDisplayOrderPrefix = 'continue_display_order:';
  final _continueDisplayOrders = <String, List<String>>{};
  final _continueDisplayOrderChanges = ChangeNotifier();
  Listenable get continueDisplayOrderChanges => _continueDisplayOrderChanges;
  final _presentationChanges = ChangeNotifier();
  Listenable get presentationChanges => _presentationChanges;
  final _filmRelationChanges = ChangeNotifier();
  Listenable get filmRelationChanges => _filmRelationChanges;
  Set<String>? _filmRelationIdentities;
  bool filmRelationChangeAffects(String identity) =>
      _filmRelationIdentities?.contains(identity) ?? true;
  void _notifyFilmRelations([Set<String>? identities]) {
    final previous = _filmRelationIdentities;
    _filmRelationIdentities = identities;
    try {
      _filmRelationChanges.notifyListeners();
    } finally {
      _filmRelationIdentities = previous;
    }
  }

  final _filmDiscoveryInputs = StreamController<FilmDiscoveryInput>.broadcast();
  Stream<FilmDiscoveryInput> get filmDiscoveryInputs =>
      _filmDiscoveryInputs.stream;
  void _notifyFilmDiscovery(FilmDiscoveryInput input) {
    if (!_closing && _filmDiscoveryInputs.hasListener) {
      _filmDiscoveryInputs.add(input);
    }
  }

  bool _showFilmRelations = true;
  bool get showFilmRelations => _showFilmRelations;
  bool _filmRelationsAvailableOnly = true;
  bool get filmRelationsAvailableOnly => _filmRelationsAvailableOnly;
  bool _presentationPending = false;
  void _notifyPresentation() {
    _notifyChange(watch: false, data: false);
    if (_notificationDepth > 0) {
      _presentationPending = true;
    } else {
      _presentationChanges.notifyListeners();
    }
  }

  bool _dataNotificationPending = false;
  Set<Object>? _pendingWatchKeys = {};
  Set<Object>? _watchKeys;
  Set<Object> _pendingRevealResets = {};
  Set<Object> _revealResets = {};
  Object _resourceWatchKey(FilmResource r) => r.usesResourceWatch || r.isDisc
      ? ('resource', r.id, r.workId)
      : (
          r.sourceId,
          r.workId,
          r.type == FilmMediaType.movie ? -1 : r.season,
          r.type == FilmMediaType.movie ? -1 : r.episode,
        );

  /// null 范围代表外部刷新；普通观看写入只影响同来源的逻辑剧集。
  bool watchChangeAffects({FilmResource? resource, int? workId}) =>
      _watchKeys == null ||
      (resource != null
          ? _watchKeys!.contains(_resourceWatchKey(resource))
          : workId == null || _watchKeys!.contains(workId));

  bool watchChangeResetsReveal({FilmResource? resource, int? workId}) =>
      _revealResets.contains(
        resource == null ? workId : _resourceWatchKey(resource),
      );

  void _notifyWatchResources(
    Iterable<FilmResource> resources, {
    bool resetReveal = false,
  }) {
    for (final r in resources) {
      final keys = [_resourceWatchKey(r), if (r.workId != null) r.workId!];
      _pendingWatchKeys?.addAll(keys);
      if (resetReveal) _pendingRevealResets.addAll(keys);
    }
    _notifyChange(watch: true, data: false);
  }

  void _publishWatch() {
    _watchKeys = _pendingWatchKeys;
    _pendingWatchKeys = {};
    _revealResets = _pendingRevealResets;
    _pendingRevealResets = {};
    _watchChanges.notifyListeners();
  }

  bool _watchNotificationPending = false;
  Future<T> withBatchedChanges<T>(Future<T> Function() operation) async {
    _notificationDepth++;
    try {
      return await operation();
    } finally {
      _notificationDepth--;
      // 并行来源各自完成批次时发布已保存的变更。
      if (_notificationPending) {
        _notificationPending = false;
        super.notifyListeners();
      }
      if (_watchNotificationPending) {
        _watchNotificationPending = false;
        _publishWatch();
      }
      if (_dataNotificationPending) {
        _dataNotificationPending = false;
        _dataChanges.notifyListeners();
      }
      if (_presentationPending) {
        _presentationPending = false;
        _presentationChanges.notifyListeners();
      }
    }
  }

  @override
  void notifyListeners() => _notifyChange(watch: true);

  void _notifyChange({required bool watch, bool data = true}) {
    if (watch && data) _pendingWatchKeys = null;
    if (_notificationDepth > 0) {
      _notificationPending = true;
      _watchNotificationPending |= watch;
      _dataNotificationPending |= data;
    } else {
      super.notifyListeners();
      if (watch) _publishWatch();
      if (data) _dataChanges.notifyListeners();
    }
  }

  bool spoilerProtection = false;
  bool showPosterContentCount = false;
  bool featuredLogoAdaptiveSize = false;
  static const _watchSchema = '''CREATE TABLE film_watch_state (
    source_id TEXT NOT NULL, work_id INTEGER NOT NULL REFERENCES works(id) ON DELETE CASCADE,
    season_number INTEGER NOT NULL, episode_number INTEGER NOT NULL,
    watched INTEGER NOT NULL DEFAULT 0, position_ms INTEGER NOT NULL DEFAULT 0,
    duration_ms INTEGER, observed_at INTEGER NOT NULL DEFAULT 0,
    manual_at INTEGER NOT NULL DEFAULT 0,
    PRIMARY KEY(source_id, work_id, season_number, episode_number))''';
  static const _discWatchSchema = '''CREATE TABLE film_disc_watch_state (
    resource_id INTEGER NOT NULL REFERENCES resources(id) ON DELETE CASCADE,
    work_id INTEGER NOT NULL REFERENCES works(id) ON DELETE CASCADE,
    watched INTEGER NOT NULL DEFAULT 0,
    PRIMARY KEY(resource_id, work_id))''';

  (int, int) _watchNumbers(FilmResource r) =>
      r.type == FilmMediaType.movie ? (-1, -1) : (r.season!, r.episode!);

  FilmWatchState _watchState(Map<String, Object?> row) {
    if (row['watched'] == 1) return FilmWatchState.watched;
    final position = row['position_ms'] as int? ?? 0;
    final duration = row['duration_ms'] as int?;
    return position <= 0
        ? FilmWatchState.unwatched
        : FilmWatchState(
            status: FilmWatchStatus.inProgress,
            fraction: duration == null || duration <= 0
                ? 0
                : (position / duration).clamp(0.0, 1.0),
          );
  }

  final _watchReads = <FilmResource, List<Completer<FilmWatchState?>>>{};
  Timer? _watchReadTimer;
  final _activeWatchReads = <Future<void>>{};
  void _queueWatchReads() {
    _watchReadTimer = null;
    final task = _flushWatchReads();
    _activeWatchReads.add(task);
    unawaited(task.then((_) => _activeWatchReads.remove(task)));
  }

  Future<FilmWatchState?> resourceWatchState(FilmResource r) {
    if (!r.canMarkWatched) return Future.value(null);
    final result = Completer<FilmWatchState?>();
    _watchReads.putIfAbsent(r, () => []).add(result);
    _watchReadTimer ??= Timer(Duration.zero, _queueWatchReads);
    return result.future;
  }

  Future<void> _flushWatchReads() async {
    final reads = Map.of(_watchReads);
    _watchReads.clear();
    try {
      final states = await _readWatchStates(reads.keys.toList());
      for (final entry in reads.entries) {
        for (final result in entry.value) {
          result.complete(states[_watchReadKey(entry.key)]);
        }
      }
    } catch (error, stack) {
      for (final results in reads.values) {
        for (final result in results) {
          result.completeError(error, stack);
        }
      }
    }
  }

  /// 仅合并在途读取，不保存另一份长期观看状态。
  Future<Map<int, FilmWatchState?>> resourceWatchStates(
    List<FilmResource> resources,
  ) async {
    final states = await _readWatchStates(resources);
    return {
      for (final r in resources)
        r.id: r.canMarkWatched ? states[_watchReadKey(r)] : null,
    };
  }

  Object _watchReadKey(FilmResource r) => r.usesResourceWatch
      ? ('film_resource_watch_state', r.id, r.workId)
      : r.isDisc
      ? ('film_disc_watch_state', r.id, r.workId)
      : _resourceWatchKey(r);

  Future<Map<Object, FilmWatchState>> _readWatchStates(
    List<FilmResource> resources,
  ) async {
    final groups = <String, Map<Object, List<Object?>>>{};
    for (final r in resources.where((r) => r.canMarkWatched)) {
      final table = r.usesResourceWatch
          ? 'film_resource_watch_state'
          : r.isDisc
          ? 'film_disc_watch_state'
          : 'film_watch_state';
      final List<Object?> args;
      if (r.usesResourceWatch || r.isDisc) {
        args = [r.id, r.workId];
      } else {
        final (season, episode) = _watchNumbers(r);
        args = [r.sourceId, r.workId, season, episode];
      }
      groups.putIfAbsent(table, () => {})[_watchReadKey(r)] = args;
    }
    final states = <Object, FilmWatchState>{};
    for (final group in groups.entries) {
      final logical = group.key == 'film_watch_state';
      final columns = logical
          ? ['source_id', 'work_id', 'season_number', 'episode_number']
          : ['resource_id', 'work_id'];
      final entries = group.value.entries.toList();
      // 按调用时的绑定快照读取；每批最多 800 个参数。
      for (var offset = 0; offset < entries.length; offset += 200) {
        final chunk = entries.skip(offset).take(200).toList();
        for (final entry in chunk) {
          states[entry.key] = FilmWatchState.unwatched;
        }
        final tuple = '(${List.filled(columns.length, '?').join(',')})';
        final rows = await _db.rawQuery(
          'SELECT * FROM ${group.key} WHERE (${columns.join(',')}) '
          'IN (VALUES ${List.filled(chunk.length, tuple).join(',')})',
          chunk.expand((entry) => entry.value).toList(),
        );
        for (final row in rows) {
          final key = logical
              ? (
                  row['source_id'],
                  row['work_id'],
                  row['season_number'],
                  row['episode_number'],
                )
              : (group.key, row['resource_id'], row['work_id']);
          states[key] = _watchState(row);
        }
      }
    }
    return states;
  }

  Future<DateTime?> manualWatchResetAt(String sourceId, String path) async {
    final resource = await resourceAt(sourceId, path);
    if (resource == null || !resource.canMarkWatched || resource.isDisc) {
      return null;
    }
    if (resource.usesResourceWatch) {
      final rows = await _db.query(
        'film_resource_watch_state',
        columns: ['manual_at'],
        where: 'resource_id=? AND work_id=?',
        whereArgs: [resource.id, resource.workId],
      );
      final time = rows.isEmpty ? 0 : rows.single['manual_at'] as int;
      return time == 0 ? null : DateTime.fromMillisecondsSinceEpoch(time);
    }
    final (season, episode) = _watchNumbers(resource);
    final rows = await _db.query(
      'film_watch_state',
      columns: ['manual_at'],
      where:
          'source_id=? AND work_id=? AND season_number=? AND episode_number=?',
      whereArgs: [sourceId, resource.workId, season, episode],
    );
    final time = rows.isEmpty ? 0 : rows.single['manual_at'] as int;
    return time == 0 ? null : DateTime.fromMillisecondsSinceEpoch(time);
  }

  /// 一批作品统一读取，重复版本与来源不重复计入集数。
  Future<Map<int, FilmWatchState>> workWatchStates(
    List<int> workIds, {
    int? rootId,
    Set<String>? sourceIds,
  }) async {
    if (workIds.isEmpty) return {};
    final rows = await _watchRows(
      workIds,
      rootId: rootId,
      sourceIds: sourceIds,
    );
    return {
      for (final id in workIds)
        if (rows.any((r) => r['work_id'] == id))
          id: _aggregateWatch(
            rows.where((r) => r['work_id'] == id).toList(),
            regularOnly: true,
          ),
    };
  }

  Future<FilmWatchState?> seasonWatchState(
    int workId,
    int number, {
    String? sourceId,
    int? rootId,
  }) async {
    final rows = (await _watchRows(
      [workId],
      sourceId: sourceId,
      rootId: rootId,
    )).where((r) => r['season_number'] == number).toList();
    return rows.isEmpty ? null : _aggregateWatch(rows);
  }

  Future<List<Map<String, Object?>>> _watchRows(
    List<int> ids, {
    int? rootId,
    String? sourceId,
    Set<String>? sourceIds,
  }) => _db.rawQuery(
    '''
    SELECT r.work_id, r.season_number, r.episode_number, w.media_type,
      CASE WHEN r.media_kind IN ('iso','bdmv') THEN r.id END AS disc_id,
      CASE WHEN r.media_kind IN ('iso','bdmv') THEN d.watched ELSE v.watched END AS watched,
      CASE WHEN r.media_kind IN ('iso','bdmv') THEN 0 ELSE v.position_ms END AS position_ms,
      CASE WHEN r.media_kind IN ('iso','bdmv') THEN NULL ELSE v.duration_ms END AS duration_ms FROM resources r
    JOIN catalog_roots c ON c.id=r.root_id JOIN works w ON w.id=r.work_id
    LEFT JOIN film_watch_state v ON v.source_id=c.source_id AND v.work_id=r.work_id
      AND v.season_number=CASE WHEN w.media_type='movie' THEN -1 ELSE r.season_number END
      AND v.episode_number=CASE WHEN w.media_type='movie' THEN -1 ELSE r.episode_number END
    LEFT JOIN film_disc_watch_state d ON d.resource_id=r.id AND d.work_id=r.work_id
    WHERE r.work_id IN (${List.filled(ids.length, '?').join(',')})
      AND $_rootEnabledSql
      AND r.media_kind IN ('video','strm','iso','bdmv')
      AND (w.media_type<>'movie' OR (r.extra_status<>'extra' AND
        (r.extra_status='non_extra' OR r.media_kind IN ('iso','bdmv') OR r.binding_origin IN ('search','nfo','server') OR
          r.binding_origin='explicit' AND (lower(r.name) LIKE '%{tmdb-%' OR lower(r.name) LIKE '%[tmdb-%' OR lower(r.name) LIKE '%[tmdbid-%'))))
      AND (r.media_kind IN ('iso','bdmv') OR w.media_type='movie' OR r.season_number IS NOT NULL AND r.episode_number IS NOT NULL)
      ${rootId == null ? '' : 'AND r.root_id=?'} ${sourceId == null ? '' : 'AND c.source_id=?'}
      ${sourceIds == null
        ? ''
        : sourceIds.isEmpty
        ? 'AND 0'
        : 'AND c.source_id IN (${List.filled(sourceIds.length, '?').join(',')})'}''',
    [...ids, ?rootId, ?sourceId, ...?sourceIds],
  );

  FilmWatchState _aggregateWatch(
    List<Map<String, Object?>> rows, {
    bool regularOnly = false,
  }) {
    if (regularOnly && rows.any((r) => (r['season_number'] as int? ?? 0) > 0)) {
      rows = rows
          .where(
            (r) =>
                (r['season_number'] as int? ?? 0) > 0 ||
                r['disc_id'] != null && r['season_number'] == null,
          )
          .toList();
    }
    final episodes = <String, FilmWatchState>{};
    for (final row in rows) {
      final key = row['media_type'] == 'movie'
          ? 'movie'
          : row['disc_id'] != null
          ? 'disc:${row['disc_id']}'
          : '${row['season_number']}:${row['episode_number']}';
      final state = _watchState(row);
      final previous = episodes[key];
      if (previous == null ||
          state.fraction > previous.fraction ||
          previous.status == FilmWatchStatus.unwatched &&
              state.status == FilmWatchStatus.inProgress) {
        episodes[key] = state;
      }
    }
    if (episodes.isEmpty) return FilmWatchState.unwatched;
    final fraction =
        episodes.values.fold<double>(0, (sum, s) => sum + s.fraction) /
        episodes.length;
    if (fraction == 0 &&
        episodes.values.any((s) => s.status == FilmWatchStatus.inProgress)) {
      return const FilmWatchState(status: FilmWatchStatus.inProgress);
    }
    return FilmWatchState.fromFraction(fraction);
  }

  Future<void> recordVideoProgress(VideoProgressUpdate update) async {
    final r = await resourceAt(update.sourceId, update.path);
    if (r == null || !r.canMarkWatched || r.isDisc) return;
    if (r.usesResourceWatch) return _recordExtraProgress(r, update);
    final (s, e) = _watchNumbers(r);
    final time = update.recordedAt.millisecondsSinceEpoch;
    final watched =
        update.completed ||
        update.durationMs != null &&
            update.durationMs! > 0 &&
            update.positionMs / update.durationMs! >= 0.99;
    final previous = await resourceWatchState(r);
    await _db.rawInsert(
      '''INSERT INTO film_watch_state
      (source_id,work_id,season_number,episode_number,watched,position_ms,duration_ms,observed_at)
      VALUES (?,?,?,?,?,?,?,?) ON CONFLICT(source_id,work_id,season_number,episode_number)
      DO UPDATE SET watched=MAX(film_watch_state.watched,excluded.watched),
        position_ms=excluded.position_ms,duration_ms=excluded.duration_ms,observed_at=excluded.observed_at
      WHERE excluded.observed_at>film_watch_state.manual_at
        AND (excluded.observed_at>=film_watch_state.observed_at OR excluded.watched=1)''',
      [
        r.sourceId,
        r.workId,
        s,
        e,
        watched ? 1 : 0,
        update.positionMs,
        update.durationMs,
        time,
      ],
    );
    final current = await resourceWatchState(r);
    if (previous?.status != current?.status ||
        ((previous?.fraction ?? 0) * 100).floor() !=
            ((current?.fraction ?? 0) * 100).floor()) {
      _notifyWatchResources([r]);
    }
  }

  /// 人工标记留存时间边界，拒绝旧日志与 watch_later 重新导入。
  Future<void> markWatched(
    List<FilmResource> resources,
    bool watched, {
    DateTime? observedAt,
  }) async {
    final now = (observedAt ?? DateTime.now()).millisecondsSinceEpoch;
    await _db.transaction((txn) async {
      final keys = <(String, int, int, int)>{};
      for (final r in resources.where((r) => r.canMarkWatched)) {
        if (r.usesResourceWatch) {
          await txn.insert(
            'film_resource_watch_state',
            {
              'resource_id': r.id,
              'work_id': r.workId,
              'watched': watched ? 1 : 0,
              'manual_at': now,
              'observed_at': now,
            },
            conflictAlgorithm: ConflictAlgorithm.replace,
          );
          continue;
        }
        if (r.isDisc) {
          await txn.insert('film_disc_watch_state', {
            'resource_id': r.id,
            'work_id': r.workId,
            'watched': watched ? 1 : 0,
          }, conflictAlgorithm: ConflictAlgorithm.replace);
          continue;
        }
        final (s, e) = _watchNumbers(r);
        if (!keys.add((r.sourceId, r.workId!, s, e))) continue;
        await txn.rawInsert(
          '''INSERT INTO film_watch_state
          (source_id,work_id,season_number,episode_number,watched,manual_at,observed_at)
          VALUES (?,?,?,?,?,?,?) ON CONFLICT(source_id,work_id,season_number,episode_number)
          DO UPDATE SET watched=excluded.watched,position_ms=0,duration_ms=NULL,
            manual_at=excluded.manual_at,observed_at=excluded.observed_at''',
          [r.sourceId, r.workId, s, e, watched ? 1 : 0, now, now],
        );
      }
    });
    _notifyWatchResources(resources, resetReveal: !watched);
  }

  String get path => _db.path;

  static Future<FilmCatalogStore> open(
    String path, {
    DatabaseFactory? factory,
  }) async {
    final owner =
        factory ?? (Platform.isWindows ? databaseFactoryFfi : databaseFactory);
    final coordinated =
        p.basename(path) == 'film_catalog.db' &&
        await CliDataLease.hasMarker(Directory(p.dirname(p.dirname(path))));
    final schemaVersion = coordinated ? 20 : 19;
    Future<void> installCliSchema(DatabaseExecutor db) async {
      final sql = await rootBundle.loadString('contracts/cli/catalog-v20.sql');
      for (final statement in sql.split(RegExp(r'\r?\n\r?\n'))) {
        final command = statement.trim();
        if (command.isNotEmpty) await db.execute(command);
      }
    }

    final db = await owner.openDatabase(
      path,
      options: OpenDatabaseOptions(
        version: schemaVersion,
        onConfigure: (db) async {
          await db.execute('PRAGMA foreign_keys = ON');
          final version = await db.getVersion();
          if (version > 0 &&
              version < schemaVersion &&
              path != inMemoryDatabasePath) {
            final backup =
                '$path.before-v${version + 1}-${DateTime.now().microsecondsSinceEpoch}.bak';
            await db.execute("VACUUM INTO '${backup.replaceAll("'", "''")}'");
          }
          if (version > 0 && version < 14) {
            await db.execute('PRAGMA foreign_keys = OFF');
          }
        },
        onCreate: (db, _) async {
          for (final statement in _schema) {
            await db.execute(statement);
          }
          await db.execute(_normalScrapeSchema);
          await db.execute(_watchSchema);
          await db.execute(_discWatchSchema);
          await db.execute(_versionSchema);
          for (final statement in _fastTaskSchema) {
            await db.execute(statement);
          }
          for (final statement in _phase5Schema) {
            await db.execute(statement);
          }
          await _upgradeServerCatalog(db);
          for (final statement in _playlistSchema) {
            await db.execute(statement);
          }
          for (final statement in [
            ..._relationSchema,
            ..._filmDiscoverySchema,
            _filmDiscoveryLabelsColumn,
            ..._filmDiscoveryV18,
          ]) {
            await db.execute(statement);
          }
          await _upgradeExtras(db);
          await db.execute(_reviewColumn);
          await db.execute(
            "ALTER TABLE resources ADD COLUMN metadata_override_json TEXT NOT NULL DEFAULT '{}'",
          );
          if (coordinated) await installCliSchema(db);
        },
        onUpgrade: (db, oldVersion, _) async {
          if (oldVersion < 5) await db.execute(_watchSchema);
          if (oldVersion == 1) {
            await db.execute('ALTER TABLE resources RENAME TO resources_v1');
            await db.execute(
              _schema.firstWhere(
                (s) => s.startsWith('CREATE TABLE resources '),
              ),
            );
            await db.execute(
              'INSERT INTO resources SELECT * FROM resources_v1',
            );
            await db.execute('DROP TABLE resources_v1');
            for (final statement in _schema.where(
              (s) => s.startsWith('CREATE INDEX resources_'),
            )) {
              await db.execute(statement);
            }
          }
          if (oldVersion == 2) {
            await db.execute('ALTER TABLE resources RENAME TO resources_v2');
            await db.execute(
              _schema.firstWhere(
                (s) => s.startsWith('CREATE TABLE resources '),
              ),
            );
            await db.execute(
              'INSERT INTO resources SELECT * FROM resources_v2',
            );
            await db.execute('DROP TABLE resources_v2');
            for (final statement in _schema.where(
              (s) => s.startsWith('CREATE INDEX resources_'),
            )) {
              await db.execute(statement);
            }
          }
          if (oldVersion < 3) {
            await db.execute('DROP TABLE scan_entries');
            await db.execute(
              _schema.firstWhere(
                (s) => s.startsWith('CREATE TABLE scan_entries '),
              ),
            );
            for (final statement in _schema.where(
              (s) =>
                  s.startsWith('CREATE TABLE work_favorites ') ||
                  s.startsWith('CREATE TABLE resource_probes ') ||
                  s.startsWith('CREATE TABLE root_covers '),
            )) {
              await db.execute(statement);
            }
            await db.execute(
              "ALTER TABLE catalog_settings ADD COLUMN probe_mode TEXT NOT NULL DEFAULT 'playback' CHECK(probe_mode IN ('playback','full'))",
            );
          }
          if (oldVersion < 4) {
            await db.execute(
              'ALTER TABLE root_covers RENAME TO root_covers_v3',
            );
            await db.execute(
              _schema.firstWhere(
                (s) => s.startsWith('CREATE TABLE root_covers '),
              ),
            );
            await db.execute(
              'INSERT INTO root_covers (root_id, work_id) SELECT root_id, work_id FROM root_covers_v3',
            );
            await db.execute('DROP TABLE root_covers_v3');
            await db.execute(
              _schema.firstWhere(
                (s) => s.startsWith('CREATE TABLE catalog_preferences '),
              ),
            );
          }
          if (oldVersion < 6) await db.execute(_discWatchSchema);
          if (oldVersion < 7) await _upgradePhase5(db);
          if (oldVersion < 8) {
            for (final statement in _playlistSchema) {
              await db.execute(statement);
            }
          }
          if (oldVersion < 9) await db.execute(_versionSchema);
          if (oldVersion < 10) {
            for (final statement in _fastTaskSchema) {
              await db.execute(statement);
            }
          }
          if (oldVersion < 11) await _upgradeExtras(db);
          if (oldVersion < 12) {
            await db.execute(
              "ALTER TABLE resources ADD COLUMN metadata_override_json TEXT NOT NULL DEFAULT '{}'",
            );
          }
          if (oldVersion < 13) await db.execute(_normalScrapeSchema);
          if (oldVersion < 14) {
            await db.execute(_reviewColumn);
            final sequence = await db.query(
              'sqlite_sequence',
              columns: ['seq'],
              where: "name='catalog_roots'",
            );
            await db.execute(
              _schema
                  .firstWhere(
                    (sql) => sql.startsWith('CREATE TABLE catalog_roots '),
                  )
                  .replaceFirst('catalog_roots', 'catalog_roots_v14'),
            );
            await db.execute(
              'INSERT INTO catalog_roots_v14 SELECT * FROM catalog_roots',
            );
            await db.execute('DROP TABLE catalog_roots');
            await db.execute(
              'ALTER TABLE catalog_roots_v14 RENAME TO catalog_roots',
            );
            if (sequence.isNotEmpty) {
              final previous = sequence.single['seq'] as int;
              final updated = await db.update('sqlite_sequence', {
                'seq': previous,
              }, where: "name='catalog_roots'");
              if (updated == 0) {
                await db.insert('sqlite_sequence', {
                  'name': 'catalog_roots',
                  'seq': previous,
                });
              }
            }
            if ((await db.rawQuery('PRAGMA foreign_key_check')).isNotEmpty) {
              throw const FilmCatalogException('catalogStorageFailed');
            }
          }
          if (oldVersion < 15) {
            for (final statement in _relationSchema) {
              await db.execute(statement);
            }
          }
          if (oldVersion < 16) {
            for (final statement in _filmDiscoverySchema) {
              await db.execute(statement);
            }
          }
          if (oldVersion < 17) await db.execute(_filmDiscoveryLabelsColumn);
          if (oldVersion < 18) {
            for (final statement in _filmDiscoveryV18) {
              await db.execute(statement);
            }
          }
          if (oldVersion < 19) await _upgradeServerCatalog(db);
          if (coordinated && oldVersion < 20) await installCliSchema(db);
        },
        onOpen: (db) async {
          await db.execute('PRAGMA foreign_keys = ON');
          if ((await db.rawQuery('PRAGMA foreign_key_check')).isNotEmpty) {
            throw const FilmCatalogException('catalogStorageFailed');
          }
        },
      ),
    );
    await db.transaction((txn) async {
      await txn.update(
        'catalog_roots',
        {'scan_status': 'failed', 'last_error': 'interrupted'},
        where:
            "scan_status = 'running' AND id NOT IN (SELECT root_id FROM fast_task_roots)",
      );
      await txn.delete(
        'scan_entries',
        where: 'root_id NOT IN (SELECT root_id FROM fast_task_roots)',
      );
      await txn.update('fast_tasks', {
        'status': 'paused',
      }, where: "status IN ('running','stopping')");
      await txn.execute(_resetRunningFastJobs);
    });
    final store = FilmCatalogStore._(db, owner);
    for (final row in await db.query(
      'catalog_preferences',
      where: "key LIKE 'logo_override:%'",
    )) {
      final id = int.parse((row['key'] as String).split(':').last);
      final value = jsonDecode(row['value_json'] as String);
      if (value is String && await store.work(id) != null) {
        final snapshot = await store.metadataSnapshot(
          FilmMetadataTarget.work(id),
        );
        if (!snapshot.overrides.containsKey('logo_path')) {
          await store.saveMetadata(snapshot, {'logo_path': value});
        }
      }
      await db.delete(
        'catalog_preferences',
        where: 'key=?',
        whereArgs: [row['key']],
      );
    }
    store.spoilerProtection =
        await store.preference('spoiler_protection') == true;
    store.showPosterContentCount =
        await store.preference('show_poster_content_count') == true;
    store.featuredLogoAdaptiveSize =
        await store.preference('featured_logo_adaptive_size') == true;
    store._showFilmRelations =
        await store.preference('show_film_relations') != false;
    store._filmRelationsAvailableOnly =
        await store.preference('film_relations_available_only') != false;
    await store._loadContinueDisplayOrders();
    await store._loadExtraRules();
    store.startExtraBackfill();
    return store;
  }

  Future<void> close() async {
    _closing = true;
    await _extraTask;
    _watchReadTimer?.cancel();
    await Future.wait(_activeWatchReads);
    if (_watchReads.isNotEmpty) await _flushWatchReads();
    await _filmDiscoveryInputs.close();
    await _openingServerSnapshot;
    await _serverSnapshotReader?.close();
    await _db.close();
    _watchChanges.dispose();
    _dataChanges.dispose();
    _presentationChanges.dispose();
    _filmRelationChanges.dispose();
    _continueDisplayOrderChanges.dispose();
    super.dispose();
  }

  static const _rootEnabledSql =
      '''NOT EXISTS (SELECT 1 FROM catalog_preferences p
    WHERE p.key IN ('library_enabled:' || c.id, 'server_enabled:' || c.source_id)
    AND p.value_json='false')''';
  static const _rootSelect =
      'SELECT c.*, ($_rootEnabledSql) AS enabled FROM catalog_roots c';
  static const _mainLibrarySql =
      '''(c.source_kind NOT IN ('jellyfin','emby') OR EXISTS (
      SELECT 1 FROM catalog_preferences p WHERE p.key='server_main:' || c.source_id AND p.value_json='true'))''';
  static const _requestedRootSql =
      '''(r.root_id=? OR EXISTS (SELECT 1 FROM server_library_members lm
      WHERE lm.resource_id=r.id AND lm.root_id=?))''';
  static const _libraryMembershipEnabledSql =
      '''(NOT EXISTS (SELECT 1 FROM server_library_members lm WHERE lm.resource_id=r.id)
      OR EXISTS (SELECT 1 FROM server_library_members lm WHERE lm.resource_id=r.id
      AND NOT EXISTS (SELECT 1 FROM catalog_preferences p
        WHERE p.key='library_enabled:' || lm.root_id AND p.value_json='false')))''';

  Future<List<FilmCatalogRoot>> browseRoots({
    String? sourceId,
    bool mainLibrary = false,
  }) async => (await _db.rawQuery(
    '''$_rootSelect WHERE $_rootEnabledSql
      ${sourceId == null ? '' : 'AND c.source_id=?'}
      ${mainLibrary ? 'AND $_mainLibrarySql' : ''}
      AND (c.source_kind NOT IN ('jellyfin','emby') OR
        CASE WHEN c.root_path LIKE 'libraries/%' THEN EXISTS (
          SELECT 1 FROM server_library_members lm JOIN resources r ON r.id=lm.resource_id
          WHERE lm.root_id=c.id AND r.availability='present'
          AND NOT EXISTS (SELECT 1 FROM catalog_preferences p
            WHERE p.key='library_enabled:' || r.root_id AND p.value_json='false'))
        ELSE EXISTS (SELECT 1 FROM resources r WHERE r.root_id=c.id AND r.availability='present'
          AND NOT EXISTS (SELECT 1 FROM server_library_members lm WHERE lm.resource_id=r.id))
        END)
      ORDER BY c.id''',
    [?sourceId],
  )).map(FilmCatalogRoot.fromRow).toList();

  Future<List<FilmCatalogRoot>> roots() async => (await _readDb.rawQuery(
    '$_rootSelect ORDER BY c.created_at, c.id',
  )).map(FilmCatalogRoot.fromRow).toList();

  Future<FilmCatalogRoot?> root(int id) async {
    final rows = await _db.rawQuery('$_rootSelect WHERE c.id = ?', [id]);
    return rows.isEmpty ? null : FilmCatalogRoot.fromRow(rows.single);
  }

  Future<void> setRootEnabled(int id, bool enabled) async {
    await setPreference('library_enabled:$id', enabled);
    if (enabled) {
      _notifyFilmDiscovery((rootId: id, identities: null, workIds: null));
    }
  }

  Future<bool> playbackVersionAvailable(
    String sourceId,
    VideoQueueVersion version,
  ) async {
    final resource = await resourceAt(sourceId, version.path);
    if (resource == null) return version.rootId == null;
    final rows = await _readDb.rawQuery(
      '''SELECT 1 FROM resources r JOIN catalog_roots c ON c.id=r.root_id
      WHERE r.id=? AND r.availability='present' AND $_rootEnabledSql
      AND $_libraryMembershipEnabledSql''',
      [resource.id],
    );
    return rows.isNotEmpty;
  }

  Future<FilmDirectoryExclusions> directoryExclusions() async {
    final saved = await preference('directory_exclusions');
    return saved == null
        ? const FilmDirectoryExclusions()
        : FilmDirectoryExclusions.fromJson(
            (saved as Map).cast<String, dynamic>(),
          );
  }

  /// 仅移除目录库资源，作品资料和独立播放记录保留。
  Future<void> pruneExcludedDirectories(
    FilmCatalogRoot root,
    FilmDirectoryExclusions exclusions, {
    String? scopePath,
  }) async {
    if (exclusions.names.isEmpty || root.sourceKind.isMediaServer) return;
    final scope = scopePath == null
        ? null
        : filmPathKey(scopePath, root.sourceKind);
    final removed = await _db.transaction((txn) async {
      final rows = await txn.query(
        'resources',
        columns: [
          'id',
          'path_key',
          'relative_path',
          'parent_path',
          'media_kind',
        ],
        where: 'root_id=?',
        whereArgs: [root.id],
      );
      final ids = [
        for (final row in rows)
          if ((scope == null ||
                  filmPathWithin(row['path_key'] as String, scope)) &&
              exclusions.excludesPath(
                row[row['media_kind'] == 'bdmv'
                        ? 'relative_path'
                        : 'parent_path']
                    as String,
              ))
            row['id'] as int,
      ];
      for (var offset = 0; offset < ids.length; offset += 200) {
        final batch = ids.skip(offset).take(200).toList();
        await txn.delete(
          'resources',
          where: 'id IN (${List.filled(batch.length, '?').join(',')})',
          whereArgs: batch,
        );
      }
      return ids.isNotEmpty;
    });
    if (removed) {
      await reconcilePlaylists(sourceId: root.sourceId);
      notifyListeners();
    }
  }

  Future<int> addRoot({
    required String sourceId,
    required MediaSourceKind kind,
    required String path,
    required FilmMediaType? type,
    required String name,
  }) async {
    validateFilmPath(path);
    final key = filmPathKey(path, kind);
    final id = await _db.transaction((txn) async {
      final existing = await txn.query(
        'catalog_roots',
        where: 'source_id = ?',
        whereArgs: [sourceId],
      );
      if (existing.any(
        (r) =>
            filmPathWithin(key, r['root_path_key'] as String) ||
            filmPathWithin(r['root_path_key'] as String, key),
      )) {
        throw const FilmCatalogException('overlappingRoot');
      }
      return txn.insert('catalog_roots', {
        'source_id': sourceId,
        'source_kind': kind.name,
        'root_path': path,
        'root_path_key': key,
        'media_type': type?.name ?? 'mixed',
        'display_name': name,
        'created_at': DateTime.now().toUtc().millisecondsSinceEpoch,
      });
    });
    notifyListeners();
    return id;
  }

  Future<void> removeRoot(int id) async {
    if (await fastOwnsRoot(id)) {
      throw const FilmCatalogException('fastTaskPending');
    }
    await _db.delete('catalog_roots', where: 'id = ?', whereArgs: [id]);
    notifyListeners();
  }

  Future<void> updateRoot(
    FilmCatalogRoot root, {
    required String sourceId,
    required MediaSourceKind kind,
    required String path,
    required FilmMediaType? type,
    required String name,
  }) async {
    validateFilmPath(path);
    final key = filmPathKey(path, kind);
    final modeChanged = root.type != type;
    final identityChanged =
        root.sourceId != sourceId ||
        root.sourceKind != kind ||
        filmPathKey(root.path, root.sourceKind) != key ||
        modeChanged && type != null;
    if (identityChanged && _db.path != inMemoryDatabasePath) {
      final backup =
          '${_db.path}.before-root${root.id}-${DateTime.now().microsecondsSinceEpoch}.bak';
      await _db.execute("VACUUM INTO '${backup.replaceAll("'", "''")}'");
    }
    await _db.transaction((txn) async {
      final current = await txn.query(
        'catalog_roots',
        where: 'id = ?',
        whereArgs: [root.id],
      );
      if (current.isEmpty ||
          current.single['scan_generation'] != root.generation ||
          current.single['media_type'] != root.mode.name) {
        throw const FilmCatalogException('staleScan');
      }
      if (current.single['scan_status'] == 'running') {
        throw const FilmCatalogException('scanBusy');
      }
      if (modeChanged) {
        final fast = await txn.query(
          'fast_task_roots',
          columns: ['root_id'],
          where: 'root_id=?',
          whereArgs: [root.id],
          limit: 1,
        );
        if (fast.isNotEmpty) {
          throw const FilmCatalogException('fastTaskPending');
        }
        if (root.isMixed && type != null) {
          final retained = await txn.query(
            'resources',
            columns: ['id'],
            where: 'root_id=?',
            whereArgs: [root.id],
            limit: 1,
          );
          if (retained.isNotEmpty) {
            throw const FilmCatalogException('mixedRootHasResources');
          }
        }
      }
      final others = await txn.query(
        'catalog_roots',
        where: 'source_id = ? AND id <> ?',
        whereArgs: [sourceId, root.id],
      );
      if (others.any(
        (r) =>
            filmPathWithin(key, r['root_path_key'] as String) ||
            filmPathWithin(r['root_path_key'] as String, key),
      )) {
        throw const FilmCatalogException('overlappingRoot');
      }
      if (identityChanged) {
        await txn.delete(
          'normal_scrape_jobs',
          where: 'root_id=?',
          whereArgs: [root.id],
        );
        await txn.delete(
          'resources',
          where: 'root_id = ?',
          whereArgs: [root.id],
        );
        await txn.delete(
          'series_bindings',
          where: 'root_id = ?',
          whereArgs: [root.id],
        );
        await txn.delete(
          'scan_entries',
          where: 'root_id = ?',
          whereArgs: [root.id],
        );
      }
      await txn.update(
        'catalog_roots',
        {
          'source_id': sourceId,
          'source_kind': kind.name,
          'root_path': path,
          'root_path_key': key,
          'media_type': type?.name ?? 'mixed',
          'display_name': name,
          if (identityChanged) ...{
            'scan_generation': root.generation + 1,
            'scan_status': 'idle',
            'last_success_at': null,
            'last_error': null,
          },
        },
        where: 'id = ?',
        whereArgs: [root.id],
      );
    });
    notifyListeners();
  }

  Future<int> beginScan(int id) async {
    final generation = await _db.transaction((txn) => _beginScan(txn, id));
    notifyListeners();
    return generation;
  }

  Future<int> _beginScan(DatabaseExecutor txn, int id) async {
    final rows = await txn.query(
      'catalog_roots',
      where: 'id = ?',
      whereArgs: [id],
    );
    if (rows.isEmpty) throw const FilmCatalogException('staleScan');
    final generation = (rows.single['scan_generation'] as int) + 1;
    await txn.delete('scan_entries', where: 'root_id = ?', whereArgs: [id]);
    await txn.update(
      'catalog_roots',
      {
        'scan_generation': generation,
        'scan_status': 'running',
        'last_error': null,
      },
      where: 'id = ?',
      whereArgs: [id],
    );
    return generation;
  }

  Future<void> _checkScan(DatabaseExecutor txn, int id, int generation) async {
    final rows = await txn.query(
      'catalog_roots',
      columns: ['id'],
      where: "id = ? AND scan_generation = ? AND scan_status = 'running'",
      whereArgs: [id, generation],
    );
    if (rows.isEmpty) throw const FilmCatalogException('staleScan');
  }

  Future<void> stage(
    FilmCatalogRoot root,
    int generation,
    List<FilmScanEntry> entries,
  ) async {
    await _db.transaction((txn) => _stage(txn, root, generation, entries));
    if (entries.isNotEmpty) notifyListeners();
  }

  Future<void> _stage(
    DatabaseExecutor txn,
    FilmCatalogRoot root,
    int generation,
    List<FilmScanEntry> entries,
  ) async {
    await _checkScan(txn, root.id, generation);
    final batch = txn.batch();
    final now = DateTime.now().toUtc().millisecondsSinceEpoch;
    final classifier = FilmExtraClassifier(extraRules);
    for (final entry in entries) {
      validateFilmPath(entry.path);
      if (!filmPathWithin(
        filmPathKey(entry.path, root.sourceKind),
        filmPathKey(root.path, root.sourceKind),
      )) {
        throw const FilmCatalogException('invalidPath');
      }
      batch.insert('scan_entries', {
        'root_id': root.id,
        'generation': generation,
        'relative_path': entry.path,
        'path_key': filmPathKey(entry.path, root.sourceKind),
        'parent_path': entry.parentPath,
        'name': entry.name,
        'media_kind': entry.mediaKind,
      });
      batch.rawInsert(
        '''INSERT INTO resources
        (root_id, relative_path, path_key, parent_path, name, media_kind,
         last_seen_generation, availability, created_at,
         extra_kind,extra_origin,extra_status,extra_rule_version,extra_evidence_json)
        VALUES (?, ?, ?, ?, ?, ?, ?, 'present', ?, ?, ?, ?, ?, ?)
        ON CONFLICT(root_id, path_key) DO UPDATE SET
          relative_path = excluded.relative_path, parent_path = excluded.parent_path,
          name = excluded.name, media_kind = excluded.media_kind,
          last_seen_generation = excluded.last_seen_generation, availability = 'present',
          extra_kind=CASE WHEN resources.extra_origin='manual' THEN resources.extra_kind ELSE excluded.extra_kind END,
          extra_origin=CASE WHEN resources.extra_origin='manual' THEN resources.extra_origin ELSE excluded.extra_origin END,
          extra_status=CASE WHEN resources.extra_origin='manual' OR resources.extra_status='non_extra' AND excluded.extra_status='unknown' THEN resources.extra_status ELSE excluded.extra_status END,
          extra_rule_version=CASE WHEN resources.extra_origin='manual' THEN resources.extra_rule_version ELSE excluded.extra_rule_version END,
          extra_evidence_json=CASE WHEN resources.extra_origin='manual' THEN resources.extra_evidence_json
            WHEN json_extract(resources.extra_evidence_json,'\$.directory') IS NOT NULL
            THEN json_set(excluded.extra_evidence_json,'\$.directory',json_extract(resources.extra_evidence_json,'\$.directory'))
            ELSE excluded.extra_evidence_json END
        ''',
        [
          root.id,
          entry.path,
          filmPathKey(entry.path, root.sourceKind),
          entry.parentPath,
          entry.name,
          entry.mediaKind,
          generation,
          now,
          ..._extraValues(
            root.sourceKind.isMediaServer
                ? const FilmExtraClassification()
                : classifier.classify(
                    name: entry.name,
                    path: entry.path,
                    rootPath: root.path,
                    mediaKind: entry.mediaKind,
                  ),
            extraRules.classificationVersion,
          ).values,
        ],
      );
    }
    await batch.commit(noResult: true);
  }

  Future<void> commitScan(
    int id,
    int generation, {
    required bool Function() cancelled,
    bool incremental = false,
    String? scopePath,
    Set<int> discoveryWorkIds = const {},
  }) async {
    await _db.transaction(
      (txn) => _commitScan(
        txn,
        id,
        generation,
        cancelled: cancelled,
        incremental: incremental,
        scopePath: scopePath,
      ),
    );
    if (discoveryWorkIds.isNotEmpty) {
      _notifyFilmDiscovery((
        rootId: id,
        identities: null,
        workIds: discoveryWorkIds,
      ));
    }
    notifyListeners();
  }

  Future<void> _commitScan(
    DatabaseExecutor txn,
    int id,
    int generation, {
    required bool Function() cancelled,
    bool incremental = false,
    String? scopePath,
  }) async {
    await _checkScan(txn, id, generation);
    if (cancelled()) throw const FilmCatalogException('cancelled');
    final now = DateTime.now().toUtc().millisecondsSinceEpoch;
    if (!incremental) {
      final roots = await txn.query(
        'catalog_roots',
        where: 'id=?',
        whereArgs: [id],
      );
      final root = FilmCatalogRoot.fromRow(roots.single);
      final scope = scopePath == null
          ? null
          : filmPathKey(scopePath, root.sourceKind);
      if (scope != null &&
          !filmPathWithin(scope, filmPathKey(root.path, root.sourceKind))) {
        throw const FilmCatalogException('invalidPath');
      }
      await txn.update(
        'resources',
        {'availability': 'missing'},
        where:
            'root_id = ? AND last_seen_generation <> ? ${scope == null || scope.isEmpty ? '' : "AND (path_key=? OR substr(path_key,1,?)=?)"}',
        whereArgs: [
          id,
          generation,
          if (scope != null && scope.isNotEmpty) ...[
            scope,
            scope.length + 1,
            '$scope/',
          ],
        ],
      );
    }
    if (cancelled()) throw const FilmCatalogException('cancelled');
    await txn.update(
      'catalog_roots',
      {'scan_status': 'completed', 'last_success_at': now, 'last_error': null},
      where: 'id = ?',
      whereArgs: [id],
    );
    await txn.delete(
      'scan_entries',
      where: 'root_id = ? AND generation = ?',
      whereArgs: [id, generation],
    );
  }

  static const _normalScrapeSchema = '''CREATE TABLE normal_scrape_jobs (
    root_id INTEGER NOT NULL REFERENCES catalog_roots(id) ON DELETE CASCADE,
    path_key TEXT NOT NULL, path TEXT NOT NULL, parent TEXT NOT NULL,
    name TEXT NOT NULL, media_kind TEXT NOT NULL, state TEXT NOT NULL DEFAULT 'pending',
    PRIMARY KEY(root_id,path_key))''';

  Future<void> seedNormalScraping(
    int rootId, {
    required bool incremental,
  }) async {
    await _db.transaction((txn) async {
      await txn.rawInsert(
        '''INSERT OR REPLACE INTO normal_scrape_jobs
        (root_id,path_key,path,parent,name,media_kind,state)
        SELECT root_id,path_key,relative_path,parent_path,name,media_kind,'pending'
        FROM resources WHERE root_id=? AND availability='present'
        ${incremental ? 'AND work_id IS NULL' : ''}''',
        [rootId],
      );
    });
  }

  Future<void> enqueueNormalScraping(
    FilmCatalogRoot root,
    List<FilmScanEntry> entries,
  ) async {
    await _db.transaction((txn) async {
      final batch = txn.batch();
      for (final entry in entries) {
        batch.insert('normal_scrape_jobs', {
          'root_id': root.id,
          'path_key': filmPathKey(entry.path, root.sourceKind),
          'path': entry.path,
          'parent': entry.parentPath,
          'name': entry.name,
          'media_kind': entry.mediaKind,
          'state': 'pending',
        }, conflictAlgorithm: ConflictAlgorithm.replace);
      }
      await batch.commit(noResult: true);
    });
  }

  Future<List<(FilmScanEntry, bool)>> pendingNormalScraping(
    int rootId,
  ) async => [
    for (final row in await _db.query(
      'normal_scrape_jobs',
      where:
          "root_id=? AND state IN ('pending','waiting_evidence','retry_pending','retry_failed')",
      whereArgs: [rootId],
      orderBy: 'rowid',
    ))
      (
        FilmScanEntry(
          path: row['path'] as String,
          parentPath: row['parent'] as String,
          name: row['name'] as String,
          mediaKind: row['media_kind'] as String,
        ),
        (row['state'] as String).startsWith('retry_'),
      ),
  ];

  Future<void> discardNormalScraping(List<int> rootIds) async {
    await _db.transaction((txn) async {
      for (final rootId in rootIds) {
        await txn.delete(
          'normal_scrape_jobs',
          where:
              "root_id=? AND state IN ('pending','waiting_evidence','retry_pending','retry_failed')",
          whereArgs: [rootId],
        );
      }
    });
  }

  Future<void> waitForNormalScrapeEvidence(int rootId, String key) async {
    await _db.update(
      'normal_scrape_jobs',
      {'state': 'waiting_evidence'},
      where: 'root_id=? AND path_key=?',
      whereArgs: [rootId, key],
    );
  }

  Future<void> deferNormalScraping(
    int rootId,
    String key, {
    required bool retry,
  }) async {
    await _db.update(
      'normal_scrape_jobs',
      {'state': retry ? 'retry_failed' : 'retry_pending'},
      where: 'root_id=? AND path_key=?',
      whereArgs: [rootId, key],
    );
  }

  Future<void> completeNormalScraping(
    int rootId,
    List<String> keys,
    Map<String, FilmScanMatch> matches,
  ) async {
    final result = await _db.transaction((txn) async {
      final result = await _applyMetadata(txn, rootId, matches);
      final batch = txn.batch();
      for (final key in keys) {
        batch.update(
          'normal_scrape_jobs',
          {'state': matches.containsKey(key) ? 'matched' : 'unmatched'},
          where: 'root_id=? AND path_key=?',
          whereArgs: [rootId, key],
        );
      }
      await batch.commit(noResult: true);
      return result;
    });
    if (result.$1) _notifyChange(watch: result.$2);
    if (result.$3.isNotEmpty) {
      _notifyFilmDiscovery((
        rootId: null,
        identities: result.$3,
        workIds: null,
      ));
    }
  }

  /// 刮削资料逐项关联已登记资源，保留请求期间的人工纠错。
  Future<void> applyMetadata(int id, Map<String, FilmScanMatch> matches) async {
    if (matches.isEmpty) return;
    final result = await _db.transaction(
      (txn) => _applyMetadata(txn, id, Map.of(matches)),
    );
    if (result.$1) _notifyChange(watch: result.$2);
    if (result.$3.isNotEmpty) {
      _notifyFilmDiscovery((
        rootId: null,
        identities: result.$3,
        workIds: null,
      ));
    }
  }

  Future<(bool, bool, Set<String>)> _applyMetadata(
    DatabaseExecutor txn,
    int id,
    Map<String, FilmScanMatch> prepared,
  ) async {
    var changed = false;
    var watchChanged = false;
    final roots = await txn.query(
      'catalog_roots',
      columns: ['id'],
      where: 'id = ?',
      whereArgs: [id],
    );
    if (roots.isEmpty) return (false, false, <String>{});
    final discovered = <String>{};
    final workIds = <String, int>{};
    final savedSeasons = <(int, int)>{};
    for (final entry in prepared.entries) {
      final match = entry.value;
      final rows = await txn.query(
        'resources',
        where: 'root_id = ? AND path_key = ?',
        whereArgs: [id, entry.key],
      );
      final row = rows.firstOrNull;
      // 请求期间发生的人工纠错优先于本次扫描结果。
      if (row != null && row['binding_version'] != match.bindingVersion) {
        continue;
      }
      final workKey = match.work.identity;
      var workId = workIds[workKey];
      if (workId == null) {
        final cached = await txn.query(
          'works',
          where: 'identity_key = ?',
          whereArgs: [workKey],
        );
        final incoming = match.work.toRow();
        if (cached.isNotEmpty &&
            ((cached.single['metadata_fetched_at'] as int) >
                    match.work.fetchedAt ||
                incoming.entries.every(
                  (entry) => cached.single[entry.key] == entry.value,
                ))) {
          workId = cached.single['id'] as int;
        } else {
          workId = await _saveWork(txn, match.work, row: incoming);
          changed = true;
          // 文件作品取得统一身份时会同时合并资源与观看状态。
          watchChanged |= cached.isEmpty || match.work.id != workId;
        }
        workIds[workKey] = workId;
      }
      if (match.seasonMetadata != null &&
          (match.origin == 'nfo' ||
              savedSeasons.add((workId, match.seasonNumber!)))) {
        var metadata = match.seasonMetadata!;
        if (match.origin == 'nfo') {
          final previous = await txn.query(
            'season_metadata',
            where: 'work_id=? AND season_number=?',
            whereArgs: [workId, match.seasonNumber],
          );
          final old = previous.isEmpty
              ? <String, dynamic>{}
              : jsonDecode(previous.single['metadata_json'] as String)
                    as Map<String, dynamic>;
          final episodes = <Object?, Map>{
            for (final episode
                in (old['episodes'] as List? ?? []).whereType<Map>())
              episode['episode_number']: episode,
            for (final episode
                in (metadata['episodes'] as List? ?? []).whereType<Map>())
              episode['episode_number']: episode,
          };
          metadata = {
            ...old,
            ...metadata,
            'episodes': episodes.values.toList(),
          };
        }
        final previous = await txn.query(
          'season_metadata',
          columns: ['metadata_json', 'metadata_language'],
          where: 'work_id=? AND season_number=?',
          whereArgs: [workId, match.seasonNumber],
        );
        if (previous.isEmpty ||
            previous.single['metadata_language'] != match.work.language ||
            previous.single['metadata_json'] != jsonEncode(metadata)) {
          await _saveSeason(
            txn,
            workId,
            match.seasonNumber!,
            match.work.language,
            metadata,
          );
          changed = true;
        }
      }
      if (row == null) continue;
      var version = match.bindingVersion;
      // 非人工绑定允许被新结果替换；人工作品与人工季集始终保留。
      final rebind =
          row['work_id'] != null &&
          row['work_id'] != workId &&
          row['binding_origin'] != 'manual' &&
          row['episode_mapping_origin'] != 'manual';
      if (row['work_id'] == null || rebind) {
        if (match.work.tmdbId > 0 && !match.reviewRequired) {
          discovered.add(workKey);
        }
        changed = watchChanged = true;
        await txn.update(
          'resources',
          {
            'work_id': workId,
            'binding_origin': match.origin,
            'review_required': match.reviewRequired ? 1 : 0,
            'binding_version': ++version,
            if (rebind &&
                row['extra_origin'] != 'manual' &&
                row['extra_status'] == 'non_extra')
              'extra_status': 'unknown',
            if (rebind && match.episode == null) ...{
              'season_number': null,
              'episode_number': null,
              'episode_mapping_origin': 'unset',
            },
          },
          where: 'id = ?',
          whereArgs: [row['id']],
        );
      }
      if (match.episode case final episode?) {
        if (row['episode_mapping_origin'] != 'manual' &&
            (row['season_number'] != episode.$1 ||
                row['episode_number'] != episode.$2)) {
          changed = watchChanged = true;
          await txn.update(
            'resources',
            {
              'season_number': episode.$1,
              'episode_number': episode.$2,
              'episode_mapping_origin': match.origin == 'nfo'
                  ? 'nfo'
                  : 'filename',
              'binding_version': ++version,
            },
            where: 'id = ?',
            whereArgs: [row['id']],
          );
        }
      }
      await _confirmMovieMain(txn, row, match.work);
    }
    return (changed, watchChanged, discovered);
  }

  Future<void> finishScan(
    int id,
    int generation,
    String status,
    String? error,
  ) async {
    await _db.transaction((txn) async {
      await txn.update(
        'catalog_roots',
        {'scan_status': status, 'last_error': error},
        where: 'id = ? AND scan_generation = ?',
        whereArgs: [id, generation],
      );
      await txn.delete(
        'scan_entries',
        where: 'root_id = ? AND generation = ?',
        whereArgs: [id, generation],
      );
    });
    notifyListeners();
  }

  static const _resourceTypeSql =
      "COALESCE(w.media_type, NULLIF(c.media_type, 'mixed'))";
  static const _pendingResourceSql =
      "(r.work_id IS NULL OR r.review_required=1 OR ($_resourceTypeSql = 'tv' AND r.season_number IS NULL))";
  static const _reviewColumn =
      'ALTER TABLE resources ADD COLUMN review_required INTEGER NOT NULL DEFAULT 0 CHECK(review_required IN (0,1))';
  static const _resourceSelect =
      '''SELECT r.*, v.family_key AS version_key, v.family_name AS version_name, c.source_id, c.source_kind,
      $_resourceTypeSql AS media_type, c.root_path, c.display_name, c.media_type AS root_mode,
      w.title AS matched_title, w.year AS matched_year, w.tmdb_id AS matched_tmdb_id FROM resources r
      JOIN catalog_roots c ON c.id = r.root_id
      LEFT JOIN works w ON w.id = r.work_id
      LEFT JOIN film_resource_versions v ON v.resource_id = r.id''';

  Future<Map<String, FilmScanBinding>> scanBindings(
    int rootId, {
    List<String>? paths,
  }) => _db.transaction((txn) async {
    final bindings = <String, FilmScanBinding>{};
    var afterId = 0;
    while (true) {
      final rows = await txn.query(
        'resources',
        columns: [
          'id',
          'path_key',
          'work_id',
          'binding_origin',
          'binding_version',
          'episode_mapping_origin',
          'season_number',
        ],
        where:
            'root_id = ? AND id > ? ${paths == null ? '' : 'AND path_key IN (${List.filled(paths.length, '?').join(',')})'}',
        whereArgs: [rootId, afterId, ...?paths],
        orderBy: 'id',
        limit: 512,
      );
      if (rows.isEmpty) return bindings;
      for (final row in rows) {
        bindings[row['path_key'] as String] = (
          workId: row['work_id'] as int?,
          bindingOrigin: row['binding_origin'] as String,
          bindingVersion: row['binding_version'] as int,
          mappingOrigin: row['episode_mapping_origin'] as String,
          season: row['season_number'] as int?,
        );
      }
      afterId = rows.last['id'] as int;
    }
  });

  Future<Set<String>> presentResourcePaths(int rootId) async => {
    for (final row in await _db.query(
      'resources',
      columns: ['path_key'],
      where: "root_id = ? AND availability = 'present'",
      whereArgs: [rootId],
    ))
      row['path_key'] as String,
  };

  /// 按稳定 ID 游标读取，前批落库改变 pending 条件不会跳过后批。
  Future<List<(int, FilmScanEntry)>> scrapeEntries(
    int rootId, {
    required int afterId,
    bool incremental = false,
    int limit = 512,
  }) async => [
    for (final row in await _db.query(
      'resources',
      columns: ['id', 'relative_path', 'parent_path', 'name', 'media_kind'],
      where:
          "root_id = ? AND id > ? AND availability = 'present'"
          '${incremental ? ' AND work_id IS NULL' : ''}',
      whereArgs: [rootId, afterId],
      orderBy: 'id',
      limit: limit,
    ))
      (
        row['id'] as int,
        FilmScanEntry(
          path: row['relative_path'] as String,
          parentPath: row['parent_path'] as String,
          name: row['name'] as String,
          mediaKind: row['media_kind'] as String,
        ),
      ),
  ];

  /// 展示及操作只枚举现存版本；缺失记录按原身份保留，供重扫恢复。
  Future<List<FilmResource>> resources({
    int? rootId,
    int? workId,
    String? sourceId,
    bool pending = false,
    bool enabledOnly = false,
    bool mainLibrary = false,
    int? limit,
    int offset = 0,
  }) async {
    final clauses = <String>["r.availability = 'present'"];
    if (enabledOnly) {
      clauses.addAll([_rootEnabledSql, _libraryMembershipEnabledSql]);
    }
    if (mainLibrary) clauses.add(_mainLibrarySql);
    final args = <Object?>[];
    if (rootId != null) {
      clauses.add(_requestedRootSql);
      args.addAll([rootId, rootId]);
    }
    if (workId != null) {
      clauses.add('r.work_id = ?');
      args.add(workId);
    }
    if (sourceId != null) {
      clauses.add('c.source_id = ?');
      args.add(sourceId);
    }
    if (pending) {
      clauses.add(_pendingResourceSql);
    }
    final rows = await _readDb.rawQuery(
      '$_resourceSelect ${clauses.isEmpty ? '' : 'WHERE ${clauses.join(' AND ')}'} '
      'ORDER BY ${rootId != null || pending ? 'r.id' : 'r.season_number, r.episode_number, r.relative_path, r.id'} '
      '${limit == null ? '' : 'LIMIT ? OFFSET ?'}',
      [
        ...args,
        if (limit != null) ...[limit, offset],
      ],
    );
    return (await _classifyExtraRows(rows))
        .map(FilmResource.fromRow)
        .where((r) => !FilmExtraClassifier.excludedPath(r.parentPath))
        .toList();
  }

  Future<FilmResource?> resource(int id) async {
    final rows = await _db.rawQuery('$_resourceSelect WHERE r.id = ?', [id]);
    return rows.isEmpty
        ? null
        : FilmResource.fromRow((await _classifyExtraRows(rows)).single);
  }

  Stream<FilmScanEntry> committedScrapeEntries(int rootId) async* {
    var previous = 0;
    while (true) {
      final rows = await _db.rawQuery(
        '''SELECT r.id,r.relative_path,r.parent_path,r.name,r.media_kind FROM resources r
        JOIN catalog_roots c ON c.id=r.root_id
        WHERE r.root_id=? AND c.scan_status='completed'
          AND r.availability='present' AND r.id>? ORDER BY r.id LIMIT 500''',
        [rootId, previous],
      );
      if (rows.isEmpty) return;
      previous = rows.last['id'] as int;
      for (final row in rows) {
        yield FilmScanEntry(
          path: row['relative_path'] as String,
          parentPath: row['parent_path'] as String,
          name: row['name'] as String,
          mediaKind: row['media_kind'] as String,
        );
      }
    }
  }

  Future<int> pendingCount({
    String? sourceId,
    int? rootId,
    bool mainLibrary = false,
  }) async {
    final page = await pendingResources(
      sourceId: sourceId,
      rootId: rootId,
      mainLibrary: mainLibrary,
      limit: 0,
    );
    return page.total;
  }

  /// 计数和分页共用同一快照和目录排除规则。
  Future<
    ({
      int total,
      Map<FilmPendingReason, int> counts,
      int filteredTotal,
      List<FilmResource> rows,
      List<FilmResource> selected,
    })
  >
  pendingResources({
    String? sourceId,
    int? rootId,
    bool mainLibrary = false,
    required int limit,
    String query = '',
    FilmPendingReason? reason,
    FilmPendingSort sort = FilmPendingSort.catalog,
    Set<int> selectedIds = const {},
  }) => _db.transaction((txn) async {
    final needle = query.trim().toLowerCase();
    final counts = {for (final value in FilmPendingReason.values) value: 0};
    var total = 0;
    var filteredTotal = 0;
    var afterId = 0;
    final page =
        <({int id, String name, String directory, FilmPendingReason reason})>[];
    final selected = <int>[];
    const batchSize = 512;
    while (true) {
      final rows = await txn.rawQuery(
        '''SELECT r.id, r.name, r.parent_path, r.work_id, r.review_required,
          r.season_number, $_resourceTypeSql AS media_type, c.display_name,
          r.relative_path, w.title, w.original_title
        FROM resources r JOIN catalog_roots c ON c.id = r.root_id
        LEFT JOIN works w ON w.id = r.work_id
        WHERE $_pendingResourceSql AND r.availability = 'present'
          AND $_rootEnabledSql AND r.id > ?
          ${sourceId == null ? '' : 'AND c.source_id = ?'}
          ${rootId == null ? '' : 'AND $_requestedRootSql'}
          ${mainLibrary ? 'AND $_mainLibrarySql' : ''}
          AND $_libraryMembershipEnabledSql
        ORDER BY r.id LIMIT $batchSize''',
        [
          afterId,
          ?sourceId,
          if (rootId != null) ...[rootId, rootId],
        ],
      );
      for (final row in rows) {
        final id = row['id'] as int;
        final parent = row['parent_path'] as String;
        if (FilmExtraClassifier.excludedPath(parent)) continue;
        final name = row['name'] as String;
        final root = row['display_name'] as String;
        if (needle.isNotEmpty &&
            ![
              name,
              row['relative_path'],
              root,
              row['title'],
              row['original_title'],
            ].whereType<String>().any(
              (s) => s.toLowerCase().contains(needle),
            )) {
          continue;
        }
        final unmatched = row['work_id'] == null;
        final review = row['review_required'] == 1;
        final episodes =
            !unmatched &&
            row['media_type'] == 'tv' &&
            row['season_number'] == null;
        total++;
        if (unmatched) counts.update(FilmPendingReason.unmatched, (n) => n + 1);
        if (review) counts.update(FilmPendingReason.review, (n) => n + 1);
        if (episodes) counts.update(FilmPendingReason.episodes, (n) => n + 1);
        if (!switch (reason) {
          null => true,
          FilmPendingReason.unmatched => unmatched,
          FilmPendingReason.review => review,
          FilmPendingReason.episodes => episodes,
        }) {
          continue;
        }
        filteredTotal++;
        if (selectedIds.contains(id)) selected.add(id);
        if (limit == 0 ||
            sort == FilmPendingSort.catalog && page.length >= limit) {
          continue;
        }
        page.add((
          id: id,
          name: name,
          directory: '$root/$parent',
          reason: unmatched
              ? FilmPendingReason.unmatched
              : review
              ? FilmPendingReason.review
              : FilmPendingReason.episodes,
        ));
      }
      if (sort != FilmPendingSort.catalog) {
        page.sort((a, b) {
          final order = switch (sort) {
            FilmPendingSort.name => naturalCompare(a.name, b.name),
            FilmPendingSort.directory => naturalCompare(
              a.directory,
              b.directory,
            ),
            FilmPendingSort.reason => a.reason.index.compareTo(b.reason.index),
            FilmPendingSort.catalog => 0,
          };
          return order != 0 ? order : a.id.compareTo(b.id);
        });
        if (page.length > limit) page.removeRange(limit, page.length);
      }
      if (rows.length < batchSize) break;
      afterId = rows.last['id'] as int;
    }
    final ids = {...page.map((row) => row.id), ...selected}.toList();
    final resources = <int, FilmResource>{};
    for (var offset = 0; offset < ids.length; offset += batchSize) {
      final batch = ids.skip(offset).take(batchSize).toList();
      final rows = await txn.rawQuery(
        '$_resourceSelect WHERE r.id IN (${List.filled(batch.length, '?').join(',')})',
        batch,
      );
      for (final row in await _classifyExtraRows(rows, executor: txn)) {
        final resource = FilmResource.fromRow(row);
        resources[resource.id] = resource;
      }
    }
    return (
      total: total,
      counts: counts,
      filteredTotal: filteredTotal,
      rows: [for (final row in page) resources[row.id]!],
      selected: [for (final id in selected) resources[id]!],
    );
  });

  Future<FilmLibraryStatistics> statistics({
    String? sourceId,
    bool mainLibrary = false,
  }) async {
    final row = (await _db.rawQuery(
      '''WITH classified AS (
        SELECT r.work_id, CASE
          WHEN r.media_kind IN ('iso', 'bdmv') OR w.media_type = 'movie' THEN 'movie'
          WHEN w.media_type = 'tv' AND r.season_number IS NOT NULL
            AND r.episode_number IS NOT NULL THEN 'episode'
          ELSE 'other' END AS kind
        FROM resources r JOIN catalog_roots c ON c.id = r.root_id
        LEFT JOIN works w ON w.id = r.work_id
        WHERE r.availability = 'present' AND $_rootEnabledSql AND $_libraryMembershipEnabledSql
        ${mainLibrary ? 'AND $_mainLibrarySql' : ''}
        ${sourceId == null ? '' : 'AND c.source_id = ?'}
      ) SELECT COUNT(CASE WHEN kind = 'episode' THEN 1 END) AS episodes,
        COUNT(DISTINCT CASE WHEN kind = 'episode' THEN work_id END) AS series,
        COUNT(CASE WHEN kind = 'movie' THEN 1 END) AS movies,
        COUNT(CASE WHEN kind = 'other' THEN 1 END) AS other
      FROM classified''',
      [?sourceId],
    )).single;
    return FilmLibraryStatistics(
      episodes: row['episodes'] as int,
      series: row['series'] as int,
      movies: row['movies'] as int,
      other: row['other'] as int,
    );
  }

  Future<List<FilmWork>> works({
    required FilmMediaType? type,
    String query = '',
    String? sourceId,
    int? rootId,
    FilmCatalogSortMode sortMode = FilmCatalogSortMode.title,
    FilmCatalogSortDirection sortDirection = FilmCatalogSortDirection.ascending,
    int offset = 0,
    int limit = 60,
    bool favoritesOnly = false,
    String? collectionId,
    String? personId,
    Set<String>? sourceIds,
    String? sectionId,
    Set<int>? workIds,
    bool mainLibrary = false,
  }) async {
    final daily = sectionId == 'daily'
        ? await dailySelection(sourceId: sourceId, mainLibrary: mainLibrary)
        : null;
    final visible = _visibleFilmRows(
      sourceId: sourceId,
      sourceIds: sourceIds,
      rootId: rootId,
      mainLibrary: mainLibrary,
    );
    final direction = sortDirection == FilmCatalogSortDirection.ascending
        ? 'ASC'
        : 'DESC';
    final rating =
        "COALESCE(CAST(json_extract(w.metadata_json, '\$.vote_average') AS REAL), 0)";
    final orderBy = switch (sortMode) {
      FilmCatalogSortMode.title =>
        "COALESCE(NULLIF(json_extract(w.metadata_json, '\$.sort_title'), ''), w.title) COLLATE NOCASE $direction, w.id ASC",
      FilmCatalogSortMode.added =>
        "MAX(COALESCE(unixepoch(json_extract(w.metadata_json, '\$.server_date_created'))*1000, r.created_at)) $direction, w.id ASC",
      FilmCatalogSortMode.year =>
        '(w.year IS NULL) ASC, w.year $direction, w.id ASC',
      FilmCatalogSortMode.rating =>
        '($rating <= 0) ASC, $rating $direction, w.id ASC',
    };
    final rows = await _readDb.rawQuery(
      '''${visible.sql} SELECT w.*, COUNT(r.id) AS resource_count,
      COUNT(DISTINCT r.season_number) AS season_count
      FROM projected w JOIN eligible r ON r.work_id = w.id
      WHERE (? IS NULL OR w.media_type = ?) AND (instr(lower(w.title), lower(?)) > 0
        OR instr(lower(w.original_title), lower(?)) > 0)
      ${sectionId?.startsWith('genre:') == true ? "AND EXISTS (SELECT 1 FROM json_each(w.metadata_json, '\$.genres') WHERE CASE WHEN type='object' THEN json_extract(value,'\$.name') ELSE value END = ?)" : ''}
      ${sectionId?.startsWith('country:') == true ? "AND EXISTS (SELECT 1 FROM json_each(w.metadata_json, '\$.origin_country') WHERE value = ?)" : ''}
      ${sectionId?.startsWith('decade:') == true ? 'AND w.year >= ? AND w.year < ?' : ''}
      ${sectionId?.startsWith('rating:') == true ? "AND COALESCE(NULLIF(TRIM(json_extract(w.metadata_json, '\$.certification')), ''), 'NR') = ?" : ''}
      ${favoritesOnly ? 'AND EXISTS (SELECT 1 FROM work_favorites f WHERE f.work_id = w.id)' : ''}
      ${collectionId == null ? '' : 'AND EXISTS (SELECT 1 FROM collection_members m WHERE m.work_id=w.id AND m.collection_id=?)'}
      ${personId == null ? '' : 'AND EXISTS (SELECT 1 FROM work_people p WHERE p.work_id=w.id AND p.person_id=?)'}
      ${daily == null
          ? ''
          : daily.isEmpty
          ? 'AND 0'
          : 'AND w.id IN (${List.filled(daily.length, '?').join(',')})'}
      ${workIds == null
          ? ''
          : workIds.isEmpty
          ? 'AND 0'
          : 'AND w.id IN (${List.filled(workIds.length, '?').join(',')})'}
      GROUP BY w.id ORDER BY $orderBy
      LIMIT ? OFFSET ?''',
      [
        ...visible.args,
        type?.name,
        type?.name,
        query,
        query,
        if (sectionId?.startsWith('genre:') == true ||
            sectionId?.startsWith('country:') == true)
          sectionId!.substring(sectionId.indexOf(':') + 1),
        if (sectionId?.startsWith('decade:') == true) ...[
          int.parse(sectionId!.substring(7)),
          int.parse(sectionId.substring(7)) + 10,
        ],
        if (sectionId?.startsWith('rating:') == true) sectionId!.substring(7),
        ?collectionId,
        ?personId,
        ...?daily,
        ...?workIds,
        limit,
        offset,
      ],
    );
    final result = <FilmWork>[];
    final decoding = Stopwatch()..start();
    for (final row in rows) {
      result.add(_visibleFilmWork(row));
      // 多页完整资料分批解析，让帧回调有机会执行。
      if (result.length < rows.length && decoding.elapsedMicroseconds >= 2000) {
        await Future<void>.delayed(Duration.zero);
        decoding.reset();
      }
    }
    if (daily != null) {
      result.sort((a, b) => daily.indexOf(a.id).compareTo(daily.indexOf(b.id)));
    }
    return result;
  }

  Future<FilmWork?> work(int id) async {
    final rows = await _db.query('works', where: 'id = ?', whereArgs: [id]);
    return rows.isEmpty ? null : FilmWork.fromRow(rows.single);
  }

  Future<FilmWork?> visibleWork(
    int id, {
    String? sourceId,
    bool mainLibrary = false,
  }) async {
    final visible = _visibleFilmRows(
      sourceId: sourceId,
      mainLibrary: mainLibrary,
      workId: id,
    );
    final rows = await _readDb.rawQuery(
      '''${visible.sql}
      SELECT w.* FROM projected w WHERE w.id=? AND EXISTS (SELECT 1 FROM eligible r WHERE r.work_id=w.id)''',
      [...visible.args, id],
    );
    return rows.isEmpty ? null : _visibleFilmWork(rows.single);
  }

  Future<bool> isFavorite(int workId) async => (await _db.query(
    'work_favorites',
    where: 'work_id = ?',
    whereArgs: [workId],
  )).isNotEmpty;

  Future<void> setFavorite(int workId, bool value) async {
    if (value) {
      await _db.transaction((txn) async {
        await txn.insert('work_favorites', {
          'work_id': workId,
          'created_at': DateTime.now().millisecondsSinceEpoch,
        }, conflictAlgorithm: ConflictAlgorithm.ignore);
        await _trimFavorites(txn);
      });
    } else {
      await _db.delete(
        'work_favorites',
        where: 'work_id = ?',
        whereArgs: [workId],
      );
    }
    _notifyPresentation();
  }

  Future<void> applyFavoritesLimit(int limit) async {
    _maxFavoritesPerSource = limit;
    if (await _trimFavorites(_db) > 0) _notifyPresentation();
  }

  Future<int> _trimFavorites(DatabaseExecutor db) => db.rawDelete(
    '''
    WITH memberships AS (
      SELECT DISTINCT c.source_id, f.work_id, f.created_at
      FROM work_favorites f
      JOIN resources r ON r.work_id = f.work_id
      JOIN catalog_roots c ON c.id = r.root_id
    ), ranked AS (
      SELECT work_id, ROW_NUMBER() OVER (
        PARTITION BY source_id ORDER BY created_at DESC, work_id DESC
      ) AS position
      FROM memberships
    )
    DELETE FROM work_favorites WHERE work_id IN (
      SELECT work_id FROM ranked WHERE position > ?
    )
    ''',
    [_maxFavoritesPerSource],
  );

  Future<void> clearFavorites([String? sourceId]) async {
    if (sourceId == null) {
      await _db.delete('work_favorites');
    } else {
      await _db.rawDelete(
        'DELETE FROM work_favorites WHERE work_id IN (SELECT r.work_id FROM resources r JOIN catalog_roots c ON c.id = r.root_id WHERE c.source_id = ?)',
        [sourceId],
      );
    }
    _notifyPresentation();
  }

  Future<FilmWork?> chooseRootCover(
    int rootId, {
    Future<bool> Function(FilmWork)? isCached,
  }) async {
    final previous = await _db.query(
      'root_covers',
      where: 'root_id = ?',
      whereArgs: [rootId],
    );
    final lastId = previous.firstOrNull?['work_id'];
    final visible = _visibleFilmRows(rootId: rootId);
    final rows = await _db.rawQuery(
      '''${visible.sql} SELECT DISTINCT w.* FROM projected w JOIN eligible r
      ON r.work_id=w.id WHERE w.poster_path IS NOT NULL ORDER BY CASE WHEN w.id = ? THEN 1 ELSE 0 END, RANDOM()''',
      [...visible.args, lastId],
    );
    FilmWork? work;
    for (final row in rows) {
      final candidate = _visibleFilmWork(row);
      if (isCached == null || await isCached(candidate)) {
        work = candidate;
        break;
      }
    }
    if (work == null) return null;
    await _db.insert('root_covers', {
      'root_id': rootId,
      'work_id': work.id,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
    return work;
  }

  Future<String?> customRootCover(int rootId) async =>
      (await _db.query(
            'root_covers',
            where: 'root_id = ?',
            whereArgs: [rootId],
          )).firstOrNull?['custom_path']
          as String?;

  Future<void> setCustomRootCover(int rootId, String? path) async {
    await _db.delete('root_covers', where: 'root_id = ?', whereArgs: [rootId]);
    if (path != null) {
      await _db.insert('root_covers', {'root_id': rootId, 'custom_path': path});
    }
    notifyListeners();
  }

  Future<String?> backgroundPath() async =>
      (await _db.query(
            'catalog_preferences',
            where: "key = 'background'",
          )).firstOrNull?['value_json']
          as String?;

  Future<void> setBackgroundPath(String? path) async {
    await _db.insert('catalog_preferences', {
      'key': 'background',
      'value_json': path ?? '',
    }, conflictAlgorithm: ConflictAlgorithm.replace);
    notifyListeners();
  }

  Future<List<FilmHomeSection>> homeSections() async {
    final rows = await _db.query(
      'catalog_preferences',
      where: "key = 'sections'",
    );
    final saved = rows.isEmpty
        ? FilmHomeSection.defaults
        : [
            for (final entry
                in jsonDecode(rows.single['value_json'] as String) as List)
              FilmHomeSection(
                entry['id'] as String,
                enabled: entry['enabled'] as bool,
              ),
          ];
    if (!saved.any((section) => section.id == 'daily')) {
      final index = saved.indexWhere((section) => section.id == 'continue');
      saved.insert(
        index < 0 ? 0 : index + 1,
        const FilmHomeSection('daily', enabled: true),
      );
    }
    final merged = <String, FilmHomeSection>{};
    final explicit = {
      for (final section in saved.where((s) => s.isCategoryGroup))
        section.id: section.enabled,
    };
    for (final section in saved) {
      final id = section.categoryGroup ?? section.id;
      merged[id] = FilmHomeSection(
        id,
        enabled:
            explicit[id] ?? (section.enabled || (merged[id]?.enabled ?? false)),
      );
    }
    return [
      ...merged.values,
      ...FilmHomeSection.defaults.where((s) => !merged.containsKey(s.id)),
    ];
  }

  Future<List<FilmCategory>> categories({
    String? sourceId,
    bool mainLibrary = false,
  }) async {
    final visible = _visibleFilmRows(
      sourceId: sourceId,
      mainLibrary: mainLibrary,
    );
    final rows = await _db.rawQuery(
      '''${visible.sql} SELECT DISTINCT w.id, w.year,
        w.backdrop_path, w.poster_path,
        json_extract(w.metadata_json, '\$.genres') AS genres_json,
        json_extract(w.metadata_json, '\$.origin_country') AS countries_json,
        COALESCE(NULLIF(TRIM(json_extract(w.metadata_json, '\$.certification')), ''), 'NR') AS certification
        FROM projected w JOIN eligible r ON r.work_id = w.id''',
      visible.args,
    );
    final counts = <String, int>{};
    final artworkCounts = <String, int>{};
    final sampled = <String, (int, String)>{};
    final retained = <String, (int, String)>{};
    final random = Random();
    for (final row in rows) {
      final ids = <String>{
        for (final genre
            in (jsonDecode(row['genres_json'] as String? ?? '[]') as List)
                .map((value) => value is Map ? value['name'] : value)
                .whereType<String>())
          'genre:$genre',
        for (final country
            in (jsonDecode(row['countries_json'] as String? ?? '[]') as List)
                .whereType<String>())
          'country:$country',
        if (row['year'] case final int year) 'decade:${year ~/ 10 * 10}',
        'rating:${row['certification']}',
      };
      final path =
          row['backdrop_path'] as String? ?? row['poster_path'] as String?;
      for (final id in ids) {
        counts.update(id, (count) => count + 1, ifAbsent: () => 1);
        if (path == null) continue;
        final artwork = (row['id'] as int, path);
        if (_categoryCovers[(sourceId, id)] == artwork) retained[id] = artwork;
        final count = artworkCounts.update(
          id,
          (count) => count + 1,
          ifAbsent: () => 1,
        );
        // 蓄水池采样只保留一个候选，不加载全量 FilmWork 或图片。
        if (random.nextInt(count) == 0) sampled[id] = artwork;
      }
    }
    _categoryCovers.removeWhere(
      (key, _) => key.$1 == sourceId && !counts.containsKey(key.$2),
    );
    final ids = counts.keys.toList()..sort();
    final categories = <FilmCategory>[];
    for (final id in ids) {
      final artwork = retained[id] ?? sampled[id];
      if (artwork == null) {
        _categoryCovers.remove((sourceId, id));
      } else {
        _categoryCovers[(sourceId, id)] = artwork;
      }
      categories.add(
        FilmCategory(
          section: FilmHomeSection(id),
          count: counts[id]!,
          coverPath: artwork?.$2,
        ),
      );
    }
    return categories;
  }

  Future<void> setHomeSections(List<FilmHomeSection> sections) async {
    await _db.insert('catalog_preferences', {
      'key': 'sections',
      'value_json': jsonEncode(sections.map((s) => s.toJson()).toList()),
    }, conflictAlgorithm: ConflictAlgorithm.replace);
    notifyListeners();
  }

  List<String> continueDisplayOrder(String? sourceId) =>
      _continueDisplayOrders['$_continueDisplayOrderPrefix${sourceId ?? ''}'] ??
      const [];

  Future<void> _loadContinueDisplayOrders() async {
    final rows = await _db.query(
      'catalog_preferences',
      where: 'key GLOB ?',
      whereArgs: ['$_continueDisplayOrderPrefix*'],
    );
    _continueDisplayOrders
      ..clear()
      ..addEntries(
        rows.map((row) {
          final order = jsonDecode(row['value_json'] as String) as List;
          return MapEntry(
            row['key'] as String,
            List<String>.unmodifiable(order),
          );
        }),
      );
    _continueDisplayOrderChanges.notifyListeners();
  }

  Future<void> setContinueDisplayOrder(
    String? sourceId,
    List<String> recordKeys,
  ) async {
    final key = '$_continueDisplayOrderPrefix${sourceId ?? ''}';
    final order = List<String>.unmodifiable(recordKeys);
    await _db.insert('catalog_preferences', {
      'key': key,
      'value_json': jsonEncode(order),
    }, conflictAlgorithm: ConflictAlgorithm.replace);
    _continueDisplayOrders[key] = order;
    _continueDisplayOrderChanges.notifyListeners();
  }

  Future<List<FilmWork>> artworkWorks() async => (await _db.query(
    'works',
    where: 'poster_path IS NOT NULL OR backdrop_path IS NOT NULL',
    orderBy: 'title',
  )).map(FilmWork.fromRow).toList();

  Future<Map<String, FilmPlaybackSummary>> playbackSummaries(
    List<MediaLibraryRecord> records,
  ) async {
    final summaries = <String, FilmPlaybackSummary>{};
    for (var start = 0; start < records.length; start += 200) {
      final batch = records.sublist(
        start,
        (start + 200).clamp(0, records.length),
      );
      final rows = await _db.rawQuery(
        '''SELECT c.source_id, r.path_key, r.season_number IS NOT NULL AS has_episode,
        CASE WHEN w.media_type='movie' AND r.extra_status='extra' THEN r.name ELSE w.title END AS title
        FROM resources r JOIN catalog_roots c ON c.id = r.root_id
        LEFT JOIN works w ON w.id = r.work_id
        WHERE ${List.filled(batch.length, '(c.source_id = ? AND r.path_key = ?)').join(' OR ')}''',
        [
          for (final record in batch) ...[
            record.item.sourceId,
            filmPathKey(
              record.item.discRootPath ?? record.item.targetPath,
              record.item.sourceKind,
            ),
          ],
        ],
      );
      final byPath = {
        for (final row in rows)
          (row['source_id'] as String, row['path_key'] as String): row,
      };
      for (final record in batch) {
        final item = record.item;
        final row =
            byPath[(
              item.sourceId,
              filmPathKey(item.targetPath, item.sourceKind),
            )];
        summaries[item.stableKey] = (
          title: row?['title'] as String?,
          hasEpisode: row?['has_episode'] == 1,
        );
      }
    }
    return summaries;
  }

  Future<FilmResource?> resourceAt(String sourceId, String path) async {
    final rows = await _readDb.rawQuery(
      '$_resourceSelect WHERE c.source_id = ? AND r.path_key = ?',
      [sourceId, sourceId.startsWith('local:') ? path.toLowerCase() : path],
    );
    return rows.isEmpty
        ? null
        : FilmResource.fromRow((await _classifyExtraRows(rows)).first);
  }

  /// 读取分类注入所需的影片元数据；资源未关联作品时返回 null。
  Future<PlaybackMediaInfo?> playbackMediaInfoAt(
    String sourceId,
    String path,
  ) async {
    final rows = await _db.rawQuery(
      '''SELECT w.media_type, w.metadata_json FROM resources r
      JOIN catalog_roots c ON c.id = r.root_id
      JOIN works w ON w.id = r.work_id
      WHERE c.source_id = ? AND r.path_key = ? LIMIT 1''',
      [sourceId, sourceId.startsWith('local:') ? path.toLowerCase() : path],
    );
    if (rows.isEmpty) return null;
    final metadata =
        jsonDecode(rows.first['metadata_json'] as String)
            as Map<String, dynamic>;
    return playbackMediaInfoOf(
      rows.first['media_type'] as String?,
      metadata['genres'] as List? ?? const [],
    );
  }

  /// 按真实路径读取缓存标题，不发起 TMDB 或媒体请求。
  Future<Map<String, String>> videoPlaylistTitles(
    String sourceId,
    List<String> paths,
  ) async {
    final titles = <String, String>{};
    final kind = sourceId.startsWith('local:')
        ? MediaSourceKind.local
        : MediaSourceKind.webdav;
    for (var start = 0; start < paths.length; start += 200) {
      final batch = paths.sublist(start, (start + 200).clamp(0, paths.length));
      final rows = await _db.rawQuery(
        '''SELECT r.path_key, r.season_number, r.episode_number,
        w.title, w.year, w.media_type, s.metadata_json AS season_json
        FROM resources r JOIN catalog_roots c ON c.id = r.root_id
        JOIN works w ON w.id = r.work_id
        LEFT JOIN season_metadata s ON s.work_id = w.id
          AND s.season_number = r.season_number
          AND s.metadata_language = w.metadata_language
        WHERE c.source_id = ? AND r.path_key IN (${List.filled(batch.length, '?').join(',')})''',
        [sourceId, for (final path in batch) filmPathKey(path, kind)],
      );
      for (final row in rows) {
        final title = (row['title'] as String).trim();
        if (title.isEmpty) continue;
        final season = row['season_number'] as int?;
        final episode = row['episode_number'] as int?;
        final tv = row['media_type'] == 'tv';
        if (tv && (season == null || episode == null)) continue;
        String? episodeTitle;
        if (tv && row['season_json'] != null) {
          final metadata = jsonDecode(row['season_json'] as String) as Map;
          final episodes = metadata['episodes'] as List? ?? const [];
          episodeTitle =
              episodes
                      .where((entry) => entry['episode_number'] == episode)
                      .firstOrNull?['name']
                  as String?;
        }
        final name = episodeTitle?.trim() ?? '';
        final shortened = name.runes.length > 48
            ? '${String.fromCharCodes(name.runes.take(45))}...'
            : name;
        titles[row['path_key'] as String] = [
          title,
          if (row['year'] != null) '${row['year']}',
          if (tv)
            'S${season.toString().padLeft(2, '0')}E${episode.toString().padLeft(2, '0')}',
          if (shortened.isNotEmpty) shortened,
        ].join('·');
      }
    }
    return {for (final path in paths) path: ?titles[filmPathKey(path, kind)]};
  }

  Future<Map<String, dynamic>?> probe(int resourceId) async {
    final rows = await _db.query(
      'resource_probes',
      where: 'resource_id = ?',
      whereArgs: [resourceId],
    );
    return rows.isEmpty
        ? null
        : Map<String, dynamic>.from(
            jsonDecode(rows.single['metadata_json'] as String),
          );
  }

  Future<Map<int, Map<String, dynamic>?>> probes(
    Iterable<int> resourceIds,
  ) async {
    final ids = resourceIds.toSet().toList();
    final result = <int, Map<String, dynamic>?>{for (final id in ids) id: null};
    for (var offset = 0; offset < ids.length; offset += 400) {
      final chunk = ids.skip(offset).take(400).toList();
      final rows = await _db.query(
        'resource_probes',
        columns: ['resource_id', 'metadata_json'],
        where: 'resource_id IN (${List.filled(chunk.length, '?').join(',')})',
        whereArgs: chunk,
      );
      for (final row in rows) {
        result[row['resource_id'] as int] = Map<String, dynamic>.from(
          jsonDecode(row['metadata_json'] as String),
        );
      }
    }
    return result;
  }

  Future<List<FilmResource>> unprobedResources({int limit = 1}) async =>
      (await _db.rawQuery(
        '''$_resourceSelect LEFT JOIN resource_probes p ON p.resource_id = r.id
    WHERE r.availability = ? AND r.media_kind NOT IN ('iso', 'bdmv')
    AND (p.resource_id IS NULL OR
      (r.media_kind <> 'strm' AND json_extract(p.metadata_json, '\$.state') = 'playback'
       AND COALESCE(json_extract(p.metadata_json, '\$.fullProbed'), 0) = 0))
    AND $_rootEnabledSql
    ORDER BY r.id LIMIT ?''',
        ['present', limit],
      )).map(FilmResource.fromRow).toList();

  Future<void> clearFailedProbes() async {
    await _db.delete(
      'resource_probes',
      where:
          "json_extract(metadata_json, '\$.state') IN ('failed', 'partial') OR "
          "json_extract(metadata_json, '\$.fullProbeState') IN ('failed', 'partial')",
    );
    notifyListeners();
  }

  Future<void> clearProbeMetadata() async {
    await _db.delete('resource_probes');
    notifyListeners();
  }

  Future<void> saveProbe(int resourceId, Map<String, dynamic> metadata) async {
    if (await resource(resourceId) == null) return;
    await _db.insert('resource_probes', {
      'resource_id': resourceId,
      'metadata_json': jsonEncode(metadata),
      'fetched_at': DateTime.now().millisecondsSinceEpoch,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
    notifyListeners();
  }

  Future<String> probeMode() async =>
      (await _db.query('catalog_settings')).single['probe_mode'] as String;

  Future<void> setProbeMode(String mode) async {
    await _db.update('catalog_settings', {'probe_mode': mode});
    notifyListeners();
  }

  Future<FilmWork?> cachedWork(FilmMediaType type, int tmdbId) async {
    final rows = await _db.query(
      'works',
      where: 'media_type = ? AND tmdb_id = ?',
      whereArgs: [type.name, tmdbId],
    );
    return rows.isEmpty ? null : FilmWork.fromRow(rows.single);
  }

  Future<int> _saveWork(
    DatabaseExecutor txn,
    FilmWork work, {
    Map<String, Object?>? row,
  }) async {
    if (work.title.isEmpty) {
      throw const FilmCatalogException('invalidMetadata');
    }
    final rows = await txn.query(
      'works',
      where: 'identity_key = ?',
      whereArgs: [work.identity],
    );
    final previous = work.id == 0
        ? <Map<String, Object?>>[]
        : await txn.query('works', where: 'id=?', whereArgs: [work.id]);
    final localIdentity =
        previous.isNotEmpty && previous.single['tmdb_id'] == null;
    final id = rows.isNotEmpty
        ? rows.single['id'] as int
        : localIdentity
        ? work.id
        : await txn.insert('works', row ?? work.toRow());
    final current = rows.isNotEmpty ? FilmWork.fromRow(rows.single) : null;
    final source = work.metadata.containsKey('_manual')
        ? filmMetadataSource(work.metadata)
        : filmWorkMetadata(work);
    final patch = {
      ...filmMetadataOverrides(work.metadata),
      if (localIdentity && previous.isNotEmpty)
        ...filmMetadataOverrides(
          jsonDecode(previous.single['metadata_json'] as String) as Map,
        ),
      if (current != null) ...filmMetadataOverrides(current.metadata),
    };
    final effective = filmApplyMetadata(source, patch);
    final metadata = {...effective}
      ..removeWhere((key, _) => filmMetadataRowFields.contains(key));
    final effectiveRow = {
      ...(row ?? work.toRow()),
      for (final key in filmMetadataRowFields) key: effective[key],
      'metadata_json': jsonEncode(metadata),
    };
    if (localIdentity && id != work.id) await _mergeWork(txn, work.id, id);
    if (rows.isNotEmpty || localIdentity) {
      await txn.update('works', effectiveRow, where: 'id = ?', whereArgs: [id]);
    }
    await _indexPhase5Work(
      txn,
      id,
      FilmWork.fromRow({...effectiveRow, 'id': id}),
    );
    return id;
  }

  void _changed() => notifyListeners();

  void notifyCliCommit({bool relationsChanged = false}) {
    _changed();
    if (relationsChanged) _notifyFilmRelations();
  }

  Future<void> refreshWork(FilmWork work) async {
    await _db.transaction((txn) => _saveWork(txn, work));
    notifyListeners();
  }

  Future<void> _checkResource(
    DatabaseExecutor txn,
    FilmResource snapshot, {
    bool requireCurrentEpisode = false,
  }) async {
    final rows = await txn.rawQuery(
      '''SELECT r.id FROM resources r JOIN catalog_roots c ON c.id = r.root_id
      LEFT JOIN works w ON w.id = r.work_id
      WHERE r.id = ? AND r.root_id = ? AND r.path_key = ? AND r.binding_version = ?
      ${requireCurrentEpisode ? '''AND r.work_id = ? AND r.season_number IS ?
      AND r.episode_number IS ? AND r.availability = 'present' AND $_resourceTypeSql = 'tv' AND $_rootEnabledSql''' : ''}''',
      [
        snapshot.id,
        snapshot.rootId,
        snapshot.pathKey,
        snapshot.bindingVersion,
        if (requireCurrentEpisode) ...[
          snapshot.workId,
          snapshot.season,
          snapshot.episode,
        ],
      ],
    );
    if (rows.isEmpty) throw const FilmCatalogException('staleMatch');
  }

  Future<void> bind(
    List<FilmResource> snapshots,
    FilmWork work, {
    String origin = 'manual',
    String? directoryPath,
  }) async {
    if (snapshots.isEmpty) return;
    await _db.transaction((txn) async {
      for (final resource in snapshots) {
        await _checkResource(txn, resource);
        if (resource.rootMode.type case final type? when type != work.type) {
          throw const FilmCatalogException('wrongMediaType');
        }
      }
      if (directoryPath != null) {
        validateFilmPath(directoryPath);
        final first = snapshots.first;
        if (work.type != FilmMediaType.tv ||
            snapshots.any(
              (r) =>
                  r.type == FilmMediaType.movie ||
                  r.rootId != first.rootId ||
                  !filmPathWithin(
                    filmPathKey(r.parentPath, r.sourceKind),
                    filmPathKey(directoryPath, r.sourceKind),
                  ),
            ) ||
            !filmPathWithin(
              filmPathKey(directoryPath, first.sourceKind),
              filmPathKey(first.rootPath, first.sourceKind),
            )) {
          throw const FilmCatalogException('invalidPath');
        }
      }
      final workId = await _saveWork(txn, work);
      if (work.tmdbId > 0) {
        for (final oldId
            in snapshots.map((r) => r.workId).whereType<int>().toSet()) {
          if (oldId == workId) continue;
          final old = await txn.query(
            'works',
            where: 'id=?',
            whereArgs: [oldId],
          );
          if (old.isNotEmpty && old.single['tmdb_id'] == null) {
            await _mergeWork(txn, oldId, workId);
          }
        }
      }
      for (final resource in snapshots) {
        await txn.update(
          'resources',
          {
            'work_id': workId,
            'binding_origin': origin,
            'review_required': 0,
            'binding_version': resource.bindingVersion + 1,
            'season_number': null,
            'episode_number': null,
            'episode_mapping_origin': 'unset',
            if (resource.extraOrigin != 'manual' &&
                resource.extraStatus == 'non_extra')
              'extra_status': 'unknown',
          },
          where: 'id = ?',
          whereArgs: [resource.id],
        );
        final saved = (await txn.query(
          'resources',
          where: 'id=?',
          whereArgs: [resource.id],
        )).single;
        await _confirmMovieMain(txn, saved, work);
      }
      if (directoryPath != null) {
        final first = snapshots.first;
        await txn.rawInsert(
          '''INSERT INTO series_bindings
          (root_id, directory_path, directory_path_key, work_id, confirmed_at)
          VALUES (?, ?, ?, ?, ?) ON CONFLICT(root_id, directory_path_key)
          DO UPDATE SET work_id = excluded.work_id, confirmed_at = excluded.confirmed_at''',
          [
            first.rootId,
            directoryPath,
            filmPathKey(directoryPath, first.sourceKind),
            workId,
            DateTime.now().toUtc().millisecondsSinceEpoch,
          ],
        );
      }
    });
    if (work.tmdbId > 0) {
      _notifyFilmDiscovery((
        rootId: null,
        identities: {work.identity},
        workIds: null,
      ));
    }
    for (final source in snapshots.map((r) => r.sourceId).toSet()) {
      await reconcilePlaylists(sourceId: source);
    }
    notifyListeners();
  }

  Future<void> confirmScrapeReview(FilmResource snapshot) =>
      confirmScrapeReviews([snapshot]);

  Future<void> confirmScrapeReviews(List<FilmResource> snapshots) async {
    await _db.transaction((txn) async {
      for (final snapshot in snapshots) {
        await _checkResource(txn, snapshot);
        final updated = await txn.update(
          'resources',
          {
            'review_required': 0,
            'binding_origin': 'manual',
            'binding_version': snapshot.bindingVersion + 1,
          },
          where: 'id=? AND review_required=1 AND work_id IS NOT NULL',
          whereArgs: [snapshot.id],
        );
        if (updated != 1) throw const FilmCatalogException('staleMatch');
      }
    });
    _notifyFilmDiscovery((
      rootId: null,
      identities: null,
      workIds: snapshots
          .map((resource) => resource.workId)
          .whereType<int>()
          .toSet(),
    ));
    notifyListeners();
  }

  Future<FilmWork?> directoryWork(FilmResource resource) => directoryWorkAt(
    resource.rootId,
    resource.parentPath,
    resource.sourceKind,
  );

  Future<FilmWork?> directoryWorkAt(
    int rootId,
    String parentPath,
    MediaSourceKind kind,
  ) async {
    final rows = await _db.rawQuery(
      '''SELECT w.*, b.directory_path_key FROM series_bindings b
      JOIN works w ON w.id = b.work_id WHERE b.root_id = ?
      ORDER BY length(b.directory_path_key) DESC''',
      [rootId],
    );
    final parent = filmPathKey(parentPath, kind);
    for (final row in rows) {
      if (filmPathWithin(parent, row['directory_path_key'] as String)) {
        return FilmWork.fromRow(row);
      }
    }
    return null;
  }

  Future<Map<String, dynamic>?> season(
    int workId,
    int number, {
    String? language,
  }) async {
    final rows = await _db.query(
      'season_metadata',
      where:
          'work_id = ? AND season_number = ? ${language == null ? '' : 'AND metadata_language = ?'}',
      whereArgs: [workId, number, ?language],
    );
    return rows.isEmpty
        ? null
        : Map<String, dynamic>.from(
            jsonDecode(rows.single['metadata_json'] as String),
          );
  }

  Future<Map<int, Map<String, dynamic>>> seasons(int workId) async => {
    for (final row in await _db.query(
      'season_metadata',
      where: 'work_id = ?',
      whereArgs: [workId],
    ))
      row['season_number'] as int: Map<String, dynamic>.from(
        jsonDecode(row['metadata_json'] as String),
      ),
  };

  Future<void> saveSeason(
    int workId,
    int number,
    String language,
    Map<String, dynamic> metadata,
  ) async {
    final workValue = await work(workId);
    if (workValue?.type != FilmMediaType.tv || number < 0) {
      throw const FilmCatalogException('wrongMediaType');
    }
    await _saveSeason(_db, workId, number, language, metadata);
    notifyListeners();
  }

  Future<void> _saveSeason(
    DatabaseExecutor txn,
    int workId,
    int number,
    String language,
    Map<String, dynamic> metadata, {
    bool preserveManual = true,
  }) async {
    if (preserveManual) {
      final previous = await txn.query(
        'season_metadata',
        where: 'work_id=? AND season_number=?',
        whereArgs: [workId, number],
      );
      metadata = _mergeSeasonMetadata(
        metadata,
        previous.isEmpty
            ? {}
            : Map<String, dynamic>.from(
                jsonDecode(previous.single['metadata_json'] as String) as Map,
              ),
      );
    }
    await txn.rawInsert(
      '''INSERT INTO season_metadata
      (work_id, season_number, metadata_json, metadata_language, metadata_fetched_at)
      VALUES (?, ?, ?, ?, ?) ON CONFLICT(work_id, season_number) DO UPDATE SET
      metadata_json = excluded.metadata_json, metadata_language = excluded.metadata_language,
      metadata_fetched_at = excluded.metadata_fetched_at''',
      [
        workId,
        number,
        jsonEncode(metadata),
        language,
        DateTime.now().toUtc().millisecondsSinceEpoch,
      ],
    );
  }

  Future<void> mapEpisodes(
    Map<FilmResource, (int, int)> mappings, {
    String origin = 'manual',
  }) async {
    await _db.transaction(
      (txn) => _writeEpisodeMappings(txn, mappings, origin: origin),
    );
    for (final source in mappings.keys.map((r) => r.sourceId).toSet()) {
      await reconcilePlaylists(sourceId: source);
    }
    notifyListeners();
  }

  Future<void> _writeEpisodeMappings(
    DatabaseExecutor txn,
    Map<FilmResource, (int, int)> mappings, {
    String origin = 'manual',
    int? editorWorkId,
  }) async {
    for (final entry in mappings.entries) {
      final resource = entry.key;
      await _checkResource(
        txn,
        resource,
        requireCurrentEpisode: editorWorkId != null,
      );
      if (resource.type != FilmMediaType.tv ||
          resource.workId == null ||
          editorWorkId != null && resource.workId != editorWorkId) {
        throw const FilmCatalogException('wrongMediaType');
      }
      if (entry.value.$1 < 0 || entry.value.$2 <= 0) {
        throw const FilmCatalogException('invalidEpisode');
      }
      await txn.update(
        'resources',
        {
          'season_number': entry.value.$1,
          'episode_number': entry.value.$2,
          'episode_mapping_origin': origin,
          'binding_version': resource.bindingVersion + 1,
        },
        where: 'id = ?',
        whereArgs: [resource.id],
      );
    }
  }

  /// 把疑似误配的自动绑定退回待整理；人工作品与人工季集保持原样。
  Future<int> clearBindings(Iterable<int> resourceIds) async {
    var cleared = 0;
    await _db.transaction((txn) async {
      for (final id in resourceIds) {
        final rows = await txn.query(
          'resources',
          where: 'id = ?',
          whereArgs: [id],
        );
        final row = rows.firstOrNull;
        if (row == null ||
            row['binding_origin'] == 'manual' ||
            row['episode_mapping_origin'] == 'manual') {
          continue;
        }
        await txn.update(
          'resources',
          {
            'work_id': null,
            'binding_origin': 'unset',
            'review_required': 0,
            'binding_version': (row['binding_version'] as int) + 1,
            'season_number': null,
            'episode_number': null,
            'episode_mapping_origin': 'unset',
          },
          where: 'id = ?',
          whereArgs: [id],
        );
        cleared++;
      }
    });
    if (cleared > 0) _notifyChange(watch: true);
    return cleared;
  }

  Future<String> language() async =>
      (await _db.query('catalog_settings')).single['metadata_language']
          as String;

  Future<void> setLanguage(String value) async {
    if (!['zh-CN', 'zh-TW', 'ja-JP', 'en-US'].contains(value)) {
      throw const FilmCatalogException('invalidMetadata');
    }
    await _db.update('catalog_settings', {
      'metadata_language': value,
    }, where: 'id = 1');
    notifyListeners();
  }

  static const _schema = <String>[
    '''CREATE TABLE catalog_roots (id INTEGER PRIMARY KEY AUTOINCREMENT,
      source_id TEXT NOT NULL, source_kind TEXT NOT NULL CHECK(source_kind IN ('local','webdav','smb','ftp','nfs','jellyfin','emby')),
      root_path TEXT NOT NULL, root_path_key TEXT NOT NULL,
      media_type TEXT NOT NULL CHECK(media_type IN ('movie','tv','mixed')), display_name TEXT NOT NULL,
      scan_generation INTEGER NOT NULL DEFAULT 0, scan_status TEXT NOT NULL DEFAULT 'idle'
      CHECK(scan_status IN ('idle','running','completed','failed','cancelled')),
      last_success_at INTEGER, last_error TEXT, created_at INTEGER NOT NULL,
      UNIQUE(source_id, root_path_key))''',
    '''CREATE TABLE works (id INTEGER PRIMARY KEY AUTOINCREMENT,
      media_type TEXT NOT NULL CHECK(media_type IN ('movie','tv')), tmdb_id INTEGER CHECK(tmdb_id > 0),
      identity_key TEXT NOT NULL UNIQUE, metadata_origin TEXT NOT NULL DEFAULT 'network',
      title TEXT NOT NULL, original_title TEXT NOT NULL, year INTEGER, overview TEXT NOT NULL,
      poster_path TEXT, backdrop_path TEXT, metadata_json TEXT NOT NULL,
      metadata_language TEXT NOT NULL, metadata_fetched_at INTEGER NOT NULL, UNIQUE(media_type, tmdb_id))''',
    '''CREATE TABLE resources (id INTEGER PRIMARY KEY AUTOINCREMENT,
      root_id INTEGER NOT NULL REFERENCES catalog_roots(id) ON DELETE CASCADE,
      relative_path TEXT NOT NULL, path_key TEXT NOT NULL, parent_path TEXT NOT NULL,
      name TEXT NOT NULL, media_kind TEXT NOT NULL CHECK(media_kind IN ('video','strm','iso','bdmv')),
      size_bytes INTEGER, modified_at INTEGER, last_seen_generation INTEGER NOT NULL,
      availability TEXT NOT NULL DEFAULT 'present' CHECK(availability IN ('present','missing')),
      work_id INTEGER REFERENCES works(id), binding_origin TEXT NOT NULL DEFAULT 'unset'
      CHECK(binding_origin IN ('unset','explicit','folder','search','manual','nfo','server')), binding_version INTEGER NOT NULL DEFAULT 0,
      season_number INTEGER CHECK(season_number >= 0), episode_number INTEGER CHECK(episode_number > 0),
      episode_mapping_origin TEXT NOT NULL DEFAULT 'unset' CHECK(episode_mapping_origin IN ('unset','filename','manual','nfo','server')),
      created_at INTEGER NOT NULL, UNIQUE(root_id,path_key),
      CHECK((season_number IS NULL AND episode_number IS NULL) OR (season_number IS NOT NULL AND episode_number IS NOT NULL)),
      CHECK((work_id IS NULL AND binding_origin = 'unset') OR (work_id IS NOT NULL AND binding_origin <> 'unset')),
      CHECK((episode_mapping_origin = 'unset' AND season_number IS NULL) OR (episode_mapping_origin <> 'unset' AND season_number IS NOT NULL)),
      CHECK(season_number IS NULL OR work_id IS NOT NULL))''',
    '''CREATE TABLE series_bindings (root_id INTEGER NOT NULL REFERENCES catalog_roots(id) ON DELETE CASCADE,
      directory_path TEXT NOT NULL, directory_path_key TEXT NOT NULL, work_id INTEGER NOT NULL REFERENCES works(id),
      confirmed_at INTEGER NOT NULL, PRIMARY KEY(root_id,directory_path_key))''',
    '''CREATE TABLE season_metadata (work_id INTEGER NOT NULL REFERENCES works(id) ON DELETE CASCADE,
      season_number INTEGER NOT NULL CHECK(season_number >= 0), metadata_json TEXT NOT NULL,
      metadata_language TEXT NOT NULL, metadata_fetched_at INTEGER NOT NULL, PRIMARY KEY(work_id,season_number))''',
    '''CREATE TABLE scan_entries (root_id INTEGER NOT NULL REFERENCES catalog_roots(id) ON DELETE CASCADE,
      generation INTEGER NOT NULL, relative_path TEXT NOT NULL, path_key TEXT NOT NULL,
      parent_path TEXT NOT NULL, name TEXT NOT NULL, media_kind TEXT NOT NULL CHECK(media_kind IN ('video','strm','iso','bdmv')),
      size_bytes INTEGER, modified_at INTEGER, PRIMARY KEY(root_id,generation,path_key))''',
    "CREATE TABLE catalog_settings (id INTEGER PRIMARY KEY CHECK(id = 1), metadata_language TEXT NOT NULL, probe_mode TEXT NOT NULL DEFAULT 'playback' CHECK(probe_mode IN ('playback','full')))",
    "INSERT INTO catalog_settings (id, metadata_language) VALUES (1, 'zh-CN')",
    'CREATE TABLE work_favorites (work_id INTEGER PRIMARY KEY REFERENCES works(id) ON DELETE CASCADE, created_at INTEGER NOT NULL)',
    'CREATE TABLE resource_probes (resource_id INTEGER PRIMARY KEY REFERENCES resources(id) ON DELETE CASCADE, metadata_json TEXT NOT NULL, fetched_at INTEGER NOT NULL)',
    'CREATE TABLE root_covers (root_id INTEGER PRIMARY KEY REFERENCES catalog_roots(id) ON DELETE CASCADE, work_id INTEGER REFERENCES works(id) ON DELETE CASCADE, custom_path TEXT)',
    'CREATE TABLE catalog_preferences (key TEXT PRIMARY KEY, value_json TEXT NOT NULL)',
    'CREATE INDEX resources_work ON resources(work_id,availability)',
    'CREATE INDEX resources_root_state ON resources(root_id,availability)',
    'CREATE INDEX works_title ON works(title)',
  ];
}
