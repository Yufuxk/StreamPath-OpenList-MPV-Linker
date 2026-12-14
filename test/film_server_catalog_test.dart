import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:streampath/data/local/film_catalog_store.dart';
import 'package:streampath/data/models/film_catalog_item.dart';
import 'package:streampath/data/models/film_image_reference.dart';
import 'package:streampath/data/models/media_connection.dart';
import 'package:streampath/data/models/media_source.dart';
import 'package:streampath/domain/services/media_server_api.dart';
import 'package:streampath/domain/services/media_server_library.dart';
import 'package:streampath/domain/services/media_server_source.dart';
import 'package:streampath/domain/services/media_server_sync.dart';

import 'support/legacy_film_catalog.dart';

void main() {
  late FilmCatalogStore store;
  late HttpServer server;
  late MediaConnection config;
  late JellyfinApi api;
  late MediaServerLibrary library;
  late Directory directory;
  var denyVerification = false;
  var incomplete = false;
  var denyPlaylists = false;
  var titlePrefix = 'Film';
  final writes = <String>[];
  const subtitle = '1\n00:00:01,000 --> 00:00:05,000\nAudit subtitle\n';

  Map<String, dynamic> film(int i) => {
    'Id': 'movie$i',
    'Type': 'Movie',
    'Name': '$titlePrefix $i',
    'ProviderIds': {'Tmdb': i + 1},
    'OfficialRating': 'PG-13',
    'CommunityRating': 8.4,
    'Genres': ['Drama'],
    'ImageTags': {'Primary': 'original'},
    'MediaSources': [
      {
        'Id': 'version$i',
        'Container': 'mp4',
        'MediaStreams': [
          {
            'Index': 2,
            'Type': 'Subtitle',
            'IsExternal': true,
            'Language': 'en',
            'Codec': 'subrip',
          },
        ],
      },
    ],
  };

  setUp(() async {
    denyVerification = false;
    incomplete = false;
    denyPlaylists = false;
    titlePrefix = 'Film';
    writes.clear();
    directory = await Directory.systemTemp.createTemp('sp_server_catalog_');
    store = await FilmCatalogStore.open('${directory.path}/catalog.db');
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      final response = request.response;
      final path = request.uri.path;
      final query = request.uri.queryParameters;
      response.headers.contentType = ContentType.json;
      Object payload = {};
      if (path == '/Users/a') {
        expect(
          request.headers.value('Authorization'),
          contains('Token="fixture"'),
        );
        if (denyVerification) response.statusCode = 401;
      } else if (path.endsWith('/Views')) {
        payload = {
          'Items': [
            {
              'Id': 'movie-library',
              'Name': 'Films',
              'CollectionType': 'movies',
            },
          ],
        };
      } else if (path.endsWith('/Items')) {
        final types = query['IncludeItemTypes'];
        final offset = int.parse(query['StartIndex']!);
        final count = types == 'Movie,Series'
            ? 101
            : query['ParentId'] != null
            ? 1
            : 0;
        if (types == 'Playlist' && denyPlaylists) response.statusCode = 403;
        payload = {
          'TotalRecordCount': count,
          'Items': [
            for (
              int i = offset;
              i < count && i < offset + 100 && !(incomplete && offset > 0);
              i++
            )
              if (incomplete)
                {...film(i), 'Name': 'Incomplete $i'}
              else
                film(i),
          ],
        };
      } else if (path.endsWith('/Items/movie0/PlaybackInfo')) {
        final playback =
            jsonDecode(await utf8.decoder.bind(request).join()) as Map;
        expect(playback.containsKey('MediaSourceId'), false);
        expect(playback['SubtitleStreamIndex'], -1);
        payload = {
          'PlaySessionId': 'test-session',
          'MediaSources': [
            {
              'Id': 'resolved-version',
              'SupportsDirectPlay': true,
              'Size': 4096,
            },
          ],
        };
      } else if (path.endsWith('/Items/movie0')) {
        payload = {...film(0), 'OfficialRating': 'R', 'CommunityRating': 9.1};
      } else if (path.endsWith('/Subtitles/2/Stream.srt')) {
        response.headers.contentType = ContentType.text;
        response.write(subtitle);
        await response.close();
        return;
      } else if (path.contains('PlayedItems')) {
        writes.add(path);
        response.statusCode = 204;
      }
      if (response.statusCode != 204) response.write(jsonEncode(payload));
      await response.close();
    });
    config = MediaConnection(
      id: 'jellyfin:fixture',
      kind: MediaSourceKind.jellyfin,
      name: 'Fixture',
      url: 'http://127.0.0.1:${server.port}',
    );
    api = JellyfinApi(
      config,
      credentials: {'serverId': 'host', 'userId': 'a', 'token': 'fixture'},
    );
    library = MediaServerLibrary(store, api);
    addTearDown(() async {
      api.close();
      await library.close();
      await server.close(force: true);
      await store.close();
      await directory.delete(recursive: true);
    });
  });

  test(
    '401 verification can recover and denied lists retain the completed catalog',
    () async {
      denyVerification = true;
      await expectLater(api.verify(), throwsA(isA<FilmCatalogException>()));
      denyVerification = false;
      await api.verify();
      expect(api.authenticationFailed, false);

      denyPlaylists = true;
      await library.refresh();
      expect(library.auxiliaryError, 'serverPlaylistUnavailable');
      expect(await store.serverResources(config.id), hasLength(101));

      incomplete = true;
      await expectLater(
        library.refresh(),
        throwsA(isA<FilmCatalogException>()),
      );
      expect(await store.serverResources(config.id), hasLength(101));
      expect(await store.works(type: null, query: 'Incomplete'), isEmpty);
    },
  );

  test(
    'browse scopes, real library, metadata refresh, and subtitles preserve the resource',
    () async {
      await library.refresh();
      final cards = await store.browseRoots(sourceId: config.id);
      final remote = cards.singleWhere(
        (root) => root.path.startsWith('libraries/'),
      );
      expect(cards.map((root) => root.path), isNot(contains('series')));
      final first = (await store.works(type: null, rootId: remote.id)).single;
      expect(first.certification, 'PG-13');
      expect(first.metadata['vote_average'], 8.4);
      expect(await store.works(type: null, mainLibrary: true), isEmpty);

      final root = (await store.serverRoots(config))[FilmMediaType.movie]!;
      final path =
          (await store.serverResources(
                config.id,
                itemId: 'movie0',
              )).single['relative_path']
              as String;
      final resource = (await store.resourceAt(config.id, path))!;
      final source = await MediaServerSource.open(store, api);
      addTearDown(source.close);
      final tracks = await source.fetchDirectory(resource.parentPath);
      final subtitleUrl = tracks
          .singleWhere((entry) => entry.name.endsWith('.srt'))
          .href;
      final client = HttpClient();
      addTearDown(() => client.close(force: true));
      final response = await (await client.getUrl(
        Uri.parse(subtitleUrl),
      )).close();
      expect(response.statusCode, 200);
      expect(await utf8.decoder.bind(response).join(), subtitle);

      await library.refreshWork(first.id);
      final refreshed = (await store.works(
        type: null,
        rootId: remote.id,
      )).single;
      expect(refreshed.id, first.id);
      expect(refreshed.certification, 'R');
      expect(refreshed.metadata['vote_average'], 9.1);
      expect((await store.resourceAt(config.id, path))!.id, resource.id);
      expect(resource.rootId, root.id);

      await store.setServerLibraryMode(
        MediaConnection.fromJson({
          ...config.toJson(),
          'includeInMainLibrary': true,
        }),
      );
      expect(
        await store.works(type: null, mainLibrary: true, sectionId: 'rating:R'),
        hasLength(1),
      );
      expect(
        (await store.categories(mainLibrary: true)).map((c) => c.section.id),
        contains('genre:Drama'),
      );
      await store.setServerEnabled(config.id, false);
      expect(await store.works(type: null, mainLibrary: true), isEmpty);
      expect(await store.browseRoots(sourceId: config.id), isEmpty);
    },
  );

  test('one canonical work uses metadata from the scoped server', () async {
    await library.refresh();
    final original = (await store.works(
      type: null,
      sourceId: config.id,
      query: 'Film 0',
    )).single;
    final other = MediaConnection(
      id: 'emby:other',
      kind: MediaSourceKind.emby,
      name: 'Other',
      url: config.url,
    );
    final root = (await store.serverRoots(other))[FilmMediaType.movie]!;
    final generation = await store.beginScan(root.id);
    final item = {
      ...film(0),
      'Name': 'Other title',
      'ImageTags': {'Primary': 'other'},
    };
    final id = await store.saveServerWork(
      other,
      'other-host',
      item,
      FilmMediaType.movie,
    );
    await store.saveServerResources(other, root, generation, item, id);
    await store.commitScan(root.id, generation, cancelled: () => false);
    expect(id, original.id);
    expect(
      (await store.works(
        type: null,
        sourceId: config.id,
        query: 'Film 0',
      )).single.title,
      'Film 0',
    );
    final alternative = (await store.works(
      type: null,
      sourceId: other.id,
    )).single;
    expect(alternative.title, 'Other title');
    expect(
      FilmImageReference.parse(alternative.posterPath!)!.sourceId,
      other.id,
    );
    expect(
      await store.works(type: null, sourceId: config.id, query: 'Other title'),
      isEmpty,
    );
  });

  test('account change cannot replay the previous account queue', () async {
    await store.rememberServerIdentity(config.id, 'host:a');
    await store.queueServerState(config.id, 'movie0', {'watched': true});
    await store.rememberServerIdentity(config.id, 'host:b');
    final next = JellyfinApi(
      config,
      credentials: {'serverId': 'host', 'userId': 'b', 'token': 'fixture'},
    );
    addTearDown(next.close);
    final source = await MediaServerSource.open(store, next);
    addTearDown(source.close);
    final sync = MediaServerSync(store, source);
    addTearDown(sync.close);
    await sync.flushPending();
    expect(writes, isEmpty);
    await store.queueServerState(config.id, 'movie0', {'watched': false});
    await sync.flushPending();
    expect(writes, ['/Users/b/PlayedItems/movie0']);
    await store.rememberServerIdentity(config.id, 'host:a');
    expect((await store.pendingServerStates(config.id)).single['state'], {
      'watched': true,
    });
  });

  test(
    'v18 ambiguous pending records migrate without being assigned to current account',
    () async {
      final path = '${directory.path}/migration.db';
      await (await FilmCatalogStore.open(path)).close();
      final old = await databaseFactoryFfi.openDatabase(path);
      await restoreVersion18Fixture(old);
      await old.insert('server_sync_pending', {
        'source_id': config.id,
        'item_id': 'movie0',
        'state_json': '{"watched":true}',
      });
      await old.setVersion(18);
      await old.close();
      final migrated = await FilmCatalogStore.open(path);
      await migrated.rememberServerIdentity(config.id, 'host:a');
      expect(await migrated.pendingServerStates(config.id), isEmpty);
      await migrated.close();
      final db = await databaseFactoryFfi.openDatabase(path);
      expect(await db.query('server_sync_pending'), [
        {
          'source_id': config.id,
          'account': '',
          'item_id': 'movie0',
          'state_json': '{"watched":true}',
        },
      ]);
      await db.close();
    },
  );

  test(
    'missing listing versions leave the actual default to PlaybackInfo',
    () async {
      final root = (await store.serverRoots(config))[FilmMediaType.movie]!;
      final generation = await store.beginScan(root.id);
      final item = film(0)..remove('MediaSources');
      final work = await store.saveServerWork(
        config,
        'host',
        item,
        FilmMediaType.movie,
      );
      await store.saveServerResources(config, root, generation, item, work);
      await store.commitScan(root.id, generation, cancelled: () => false);
      final row = (await store.serverResources(config.id)).single;
      expect(row['media_source_id'], '');
      final source = await MediaServerSource.open(store, api);
      addTearDown(source.close);
      final playback = await source.reader.prepare(
        row['relative_path'] as String,
      );
      expect(playback.mediaSourceId, 'resolved-version');
    },
  );

  test(
    'a playback request during publication rolls back staged catalog changes',
    () async {
      await library.refresh();
      titlePrefix = 'Staged';
      var checks = 0;
      final interrupted = MediaServerLibrary(
        store,
        api,
        canPublish: () => ++checks < 10,
      );
      addTearDown(interrupted.close);
      await expectLater(
        interrupted.refresh(),
        throwsA(
          isA<FilmCatalogException>().having(
            (error) => error.code,
            'code',
            'cancelled',
          ),
        ),
      );
      expect(await store.serverResources(config.id), hasLength(101));
      expect(await store.works(type: null, query: 'Staged'), isEmpty);
      expect(
        (await store.root(
          (await store.serverRoots(config))[FilmMediaType.movie]!.id,
        ))!.status,
        'cancelled',
      );
    },
  );
}
