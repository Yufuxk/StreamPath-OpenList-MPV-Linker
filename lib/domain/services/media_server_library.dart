import '../../data/local/film_catalog_store.dart';
import '../../data/models/film_catalog_item.dart';
import 'media_server_api.dart';

/// 目录完整读取后一次提交，附属内容各有独立结果。
class MediaServerLibrary {
  MediaServerLibrary(
    this.store,
    this.api, {
    this.canPublish,
    this.playbackActive,
  });
  final FilmCatalogStore store;
  final MediaServerApi api;
  final bool Function()? canPublish;
  final Future<bool> Function()? playbackActive;
  Future<void>? _running;
  bool _closed = false;
  String? auxiliaryError;

  Future<void> waitForIdle() async => await _running;
  Future<void> refresh() =>
      _running ??= _refresh().whenComplete(() => _running = null);

  void _checkOpen() {
    if (_closed) throw const FilmCatalogException('cancelled');
  }

  Future<List<Map<String, dynamic>>> _items(
    String types, {
    String? parent,
    bool recursive = true,
  }) async => [
    await for (final page in api.items(
      types: types,
      parentId: parent,
      recursive: recursive,
    ))
      ...page,
  ];

  Future<void> _refresh() async {
    _checkOpen();
    await api.verify();
    final source = api.config.id;
    await store.rememberServerIdentity(source, api.accountIdentity!);
    final roots = await store.serverRoots(api.config);
    final generations = <FilmMediaType, int>{};
    auxiliaryError = null;
    try {
      for (final entry in roots.entries) {
        generations[entry.key] = await store.beginScan(entry.value.id);
      }
      final works = await _items('Movie,Series');
      final seasons = await _items('Season');
      final episodes = await _items('Episode');
      final known = works.map((row) => row['Id']).toSet();
      for (final episode in episodes) {
        _checkOpen();
        if (episode['SeriesId'] case final String series
            when known.add(series)) {
          works.add(await api.item(series));
        }
      }

      Map<String, ({String name, Set<String> items})>? libraries;
      await _auxiliary(() async {
        final loaded = <String, ({String name, Set<String> items})>{};
        for (final view in await api.views()) {
          _checkOpen();
          if (![
            'movies',
            'tvshows',
            'mixed',
            'homevideos',
            null,
            '',
          ].contains(view['CollectionType'])) {
            continue;
          }
          final id = view['Id'] as String;
          final items = await _items('Movie,Episode', parent: id);
          loaded[id] = (
            name: view['Name'] as String,
            items: {for (final item in items) item['Id'] as String},
          );
        }
        libraries = loaded;
      });
      _checkOpen();
      if (await playbackActive?.call() == true || canPublish?.call() == false) {
        throw const FilmCatalogException('cancelled');
      }
      await store.replaceServerCatalog(
        api.config,
        api.serverId!,
        roots,
        generations,
        works: works,
        seasons: seasons,
        episodes: episodes,
        libraries: libraries,
        cancelled: () => _closed || canPublish?.call() == false,
      );
    } catch (error) {
      for (final root in roots.values) {
        if (generations[root.type] case final generation?) {
          await store.finishScan(
            root.id,
            generation,
            error is FilmCatalogException && error.code == 'cancelled'
                ? 'cancelled'
                : 'failed',
            error is FilmCatalogException
                ? error.code
                : 'serverConnectionFailed',
          );
        }
      }
      rethrow;
    }
    await store.reconcilePlaylists(sourceId: source);
    await _auxiliary(_refreshCollections);
    await _auxiliary(_refreshPlaylists);
  }

  Future<void> _auxiliary(Future<void> Function() action) async {
    try {
      await action();
    } on FilmCatalogException catch (error) {
      if (error.code == 'cancelled' ||
          error.code == 'serverAuthenticationFailed') {
        rethrow;
      }
      auxiliaryError ??= error.code;
    }
  }

  Future<void> refreshWork(int workId) async {
    _checkOpen();
    final itemId = await store.serverWorkItem(api.config.id, workId);
    if (itemId == null) throw const FilmCatalogException('sourceFileMissing');
    final item = await api.item(itemId);
    _checkOpen();
    await store.saveServerWork(
      api.config,
      api.serverId!,
      item,
      item['Type'] == 'Movie' ? FilmMediaType.movie : FilmMediaType.tv,
    );
  }

  Future<void> _refreshCollections() async {
    final snapshots = <(Map<String, dynamic>, List<int>)>[];
    for (final item in await _items('BoxSet')) {
      _checkOpen();
      final members = <int>[];
      for (final member in await _items(
        'Movie,Series,Episode',
        parent: item['Id'] as String,
        recursive: false,
      )) {
        final id = member['Type'] == 'Episode'
            ? member['SeriesId']
            : member['Id'];
        if (id is! String) continue;
        final work = await store.serverWorkId(api.config.id, id);
        if (work != null) members.add(work);
      }
      snapshots.add((item, members));
    }
    _checkOpen();
    await store.withBatchedChanges(() async {
      for (final (item, members) in snapshots) {
        _checkOpen();
        await store.saveServerCollection(api.config, item, members);
      }
      await store.finishServerCollections(api.config.id, {
        for (final (item, _) in snapshots) item['Id'] as String,
      });
    });
  }

  Future<void> _refreshPlaylists() async {
    final ids = <String>{};
    await for (final page in api.items(types: 'Playlist')) {
      for (final list in page) {
        _checkOpen();
        if (list['MediaType'] != 'Video') continue;
        ids.add(list['Id'] as String);
        final members = <Map<String, dynamic>>[];
        try {
          await for (final page in api.playlistItems(list['Id'] as String)) {
            _checkOpen();
            members.addAll(page);
          }
          _checkOpen();
          await store.saveServerPlaylist(
            api.config,
            api.accountIdentity!,
            list,
            members,
          );
        } on FilmCatalogException catch (error) {
          if (error.code != 'serverPlaylistUnavailable') rethrow;
          auxiliaryError ??= error.code;
          await store.markServerPlaylistUnavailable(
            api.config.id,
            list['Id'] as String,
          );
        }
      }
    }
    _checkOpen();
    await store.finishServerPlaylists(api.config.id, ids);
  }

  Future<void> close() async {
    _closed = true;
    try {
      await _running;
    } on FilmCatalogException catch (error) {
      if (error.code != 'cancelled') rethrow;
    }
  }
}
