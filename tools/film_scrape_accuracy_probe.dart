// 刮削准确性探针：用生产扫描与匹配链路跑指定清单，TMDB 响应可录制／离线重放。
// ignore_for_file: invalid_use_of_visible_for_testing_member
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:streampath/data/local/film_catalog_store.dart';
import 'package:streampath/data/local/tmdb_credential_store.dart';
import 'package:streampath/data/local/windows_credential_text_store.dart';
import 'package:streampath/data/local/profile_credential_store.dart';
import 'package:streampath/data/models/film_catalog_item.dart';
import 'package:streampath/data/models/media_source.dart';
import 'package:streampath/data/remote/webdav_client.dart';
import 'package:streampath/domain/services/film_catalog_image_cache.dart';
import 'package:streampath/domain/services/tmdb_metadata_service.dart';
import 'package:streampath/domain/services/tmdb_http_client.dart';
import 'package:streampath/domain/services/webdav_media_source_adapter.dart';
import 'package:streampath/domain/services/webdav_service.dart';
import 'package:streampath/presentation/controllers/film_catalog_controller.dart';

import 'film_scrape_vcr.dart';

const _defaultRoots = [
  {
    'path': 'QuarkFilmsData_STRM/0.MoviesData',
    'type': 'movie',
    'name': 'Movies',
  },
  {
    'path': 'QuarkFilmsData_STRM/1.EpisodeData',
    'type': 'tv',
    'name': 'Episode',
  },
];

String _env(String name, {String? fallback}) {
  final value = Platform.environment[name];
  if (value == null || value.isEmpty) {
    if (fallback != null) return fallback;
    throw StateError('Missing environment variable $name');
  }
  return value;
}

class _OfflineTmdbCredentials extends TmdbCredentialStore {
  const _OfflineTmdbCredentials();

  @override
  Future<String> read() async => 'offline-fixture';
}

class _ProbeTmdbCredentials extends TmdbCredentialStore {
  const _ProbeTmdbCredentials(this.path);
  final String path;

  @override
  Future<String?> read() => WindowsCredentialTextStore(
    TmdbCredentialStore.targetName,
    libraryPath: path,
  ).read();
}

/// 使用清单构造只读的 PROPFIND 应答，不访问真实服务器。
Dio _fixtureDio(Map<String, Map<String, bool>> tree, Set<String> listed) {
  final dio = Dio();
  dio.interceptors.add(
    InterceptorsWrapper(
      onRequest: (options, handler) {
        if (options.method != 'PROPFIND' ||
            options.uri.host != 'fixture.invalid' ||
            options.headers['Depth'] != '1') {
          throw StateError('Unexpected fixture request ${options.uri}');
        }
        final parent = options.uri.pathSegments
            .skip(1)
            .where((part) => part.isNotEmpty)
            .join('/');
        final children = tree[parent];
        if (children == null && !listed.contains(parent)) {
          handler.reject(
            DioException(
              requestOptions: options,
              message: 'Unknown fixture directory $parent',
            ),
          );
          return;
        }
        final xml = StringBuffer('<d:multistatus xmlns:d="DAV:">');
        for (final child
            in children?.entries ?? const <MapEntry<String, bool>>[]) {
          final full = parent.isEmpty ? child.key : '$parent/${child.key}';
          final href = Uri(path: '/dav/$full${child.value ? '/' : ''}');
          xml.write(
            '<d:response><d:href>$href</d:href><d:propstat><d:prop>'
            '<d:displayname>${const HtmlEscape().convert(p.posix.basename(full))}</d:displayname>'
            '<d:resourcetype>${child.value ? '<d:collection/>' : ''}</d:resourcetype>'
            '</d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>',
          );
        }
        xml.write('</d:multistatus>');
        handler.resolve(
          Response(
            requestOptions: options,
            statusCode: 207,
            data: xml.toString(),
          ),
        );
      },
    ),
  );
  return dio;
}

Dio _fixtureTmdbDio(List<Map> entries) {
  String key(String title) =>
      title.toLowerCase().replaceAll(RegExp(r'[\s._]+'), '');
  String type(Map row) => row['kind'] as String;
  Map<String, Object?> work(Map row) {
    final movie = type(row) == 'movie';
    return {
      'id': row['id'],
      movie ? 'title' : 'name': row['title'],
      movie ? 'original_title' : 'original_name': row['original'],
      movie ? 'release_date' : 'first_air_date': "${row['year']}-01-01",
      'genres': [],
      'vote_count': 100,
    };
  }

  final byId = {for (final row in entries) (type(row), row['id']): row};
  return Dio()
    ..interceptors.add(
      InterceptorsWrapper(
        onRequest: (request, handler) {
          final segments = request.uri.pathSegments;
          final endpoint = segments.skip(1).toList();
          Object response;
          if (endpoint.first == 'search') {
            final title = key(request.queryParameters['query'] as String);
            final year = request.queryParameters['primary_release_year']
                ?.toString();
            response = {
              'results': [
                for (final row in entries)
                  if (type(row) == endpoint[1] &&
                      (year == null || row['year'].toString() == year) &&
                      (key(row['title'] as String) == title ||
                          key(row['original'] as String) == title))
                    work(row),
              ],
            };
          } else {
            final id = int.parse(endpoint[1]);
            final row = byId[(endpoint.first, id)];
            if (row == null) {
              handler.resolve(
                Response(
                  requestOptions: request,
                  statusCode: 404,
                  data: <String, Object?>{},
                ),
              );
              return;
            }
            response = switch (endpoint.elementAtOrNull(2)) {
              'images' => {'id': id, 'backdrops': [], 'logos': []},
              'season' => {
                'season_number': int.parse(endpoint[3]),
                'episodes': [
                  for (var i = 1; i <= 6; i++)
                    {
                      'episode_number': i,
                      'season_number': int.parse(endpoint[3]),
                      'name': 'Episode $i',
                    },
                ],
              },
              _ => {
                ...work(row),
                'alternative_titles': {
                  type(row) == 'movie' ? 'titles' : 'results': [],
                },
                'translations': {'translations': []},
              },
            };
          }
          handler.resolve(
            Response(requestOptions: request, statusCode: 200, data: response),
          );
        },
      ),
    );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  test(
    'scrape accuracy over a manifest',
    () async {
      sqfliteFfiInit();
      final manifestFile = File(_env('ACCURACY_MANIFEST'));
      final outputFile = File(_env('ACCURACY_OUTPUT'));
      final cacheDirectory = _env('ACCURACY_CACHE', fallback: '');
      final offline = _env('ACCURACY_OFFLINE', fallback: '0') == '1';
      final realConfig = _env('ACCURACY_REAL_CONFIG', fallback: '');
      final manifest =
          jsonDecode(await manifestFile.readAsString()) as Map<String, dynamic>;
      final roots =
          jsonDecode(
                _env(
                  'ACCURACY_ROOTS',
                  fallback: manifest['roots'] == null
                      ? jsonEncode(_defaultRoots)
                      : jsonEncode(manifest['roots']),
                ),
              )
              as List;
      final tree = <String, Map<String, bool>>{};
      if (realConfig.isEmpty) {
        final entries = (manifest['entries'] as List)
            .cast<Map<String, dynamic>>();
        for (final entry in entries) {
          final parent = entry['parent'] as String;
          (tree[parent] ??= {})[entry['name'] as String] =
              entry['directory'] as bool;
        }
      }
      // 清单里的请求记录用于区分“已枚举的空目录”和“未枚举目录”。
      final listed = <String>{
        if (realConfig.isEmpty)
          for (final request in (manifest['requests'] as List? ?? const []))
            if ((request as Map)['path'] case final String path)
              path.substring('/dav/'.length),
      };
      final temp = await Directory.systemTemp.createTemp('sp-accuracy-');
      final database = p.join(temp.path, 'catalog.db');
      var store = await FilmCatalogStore.open(database);
      final adapter = RecordingHttpAdapter(cacheDirectory, offline: offline);
      final fixtureTmdb = (manifest['fixtureTmdb'] as List?)?.cast<Map>();
      var liveTmdbRequests = 0;
      final liveTmdb = _env('ACCURACY_LIVE_TMDB', fallback: '0') == '1'
          ? (createTmdbDio()
              ..interceptors.add(
                InterceptorsWrapper(
                  onRequest: (request, handler) {
                    liveTmdbRequests++;
                    handler.next(request);
                  },
                ),
              ))
          : null;
      final tmdb = TmdbMetadataService(
        credentials: offline || fixtureTmdb != null
            ? const _OfflineTmdbCredentials()
            : _ProbeTmdbCredentials(
                _env(
                  'ACCURACY_CREDENTIAL_LIBRARY',
                  fallback: p.absolute(
                    'build/windows/x64/runner/Release/streampath_credentials.dll',
                  ),
                ),
              ),
        dio: fixtureTmdb == null
            ? liveTmdb ?? (Dio()..httpClientAdapter = adapter)
            : _fixtureTmdbDio(fixtureTmdb),
      );
      final images = FilmCatalogImageCache(
        Directory(p.join(temp.path, 'artwork')),
        tmdb,
        dio: Dio()
          ..interceptors.add(
            InterceptorsWrapper(
              onRequest: (options, handler) => handler.reject(
                DioException(
                  requestOptions: options,
                  message: 'Probe does not download artwork',
                ),
              ),
            ),
          ),
      );
      WebDavClient client;
      if (realConfig.isEmpty) {
        client = WebDavClient(
          baseUrl: 'https://fixture.invalid/dav',
          dio: _fixtureDio(tree, listed),
        );
      } else {
        final config = jsonDecode(await File(realConfig).readAsString()) as Map;
        final profile = (config['profiles'] as List).cast<Map>().singleWhere(
          (profile) =>
              Uri.parse(profile['serverUrl'] as String).origin ==
              'http://192.168.2.124:5244',
        );
        final credentials = await const WindowsProfileCredentialStore().read(
          profile['profileId'] as String,
        );
        if (credentials == null || credentials.webDavPassword.isEmpty) {
          throw StateError(
            'The designated WebDAV profile has no saved password',
          );
        }
        client = WebDavClient(
          baseUrl: 'http://192.168.2.124:5244/dav',
          username: profile['username'] as String?,
          password: credentials.webDavPassword,
        );
      }
      final source = WebDavMediaSourceAdapter(
        WebDAVService(client: client, profileId: 'accuracy-fixture'),
      );
      FilmCatalogController controller() => FilmCatalogController(
        store: store,
        tmdb: tmdb,
        images: images,
        sourceFor: (_) => source,
        ownsResources: false,
        scanRemoteInterval: realConfig.isEmpty
            ? Duration.zero
            : const Duration(seconds: 1),
      );
      var catalog = controller();
      final mode = _env('ACCURACY_MODE', fallback: 'fast');
      final fast = mode != 'normal';
      final results = <Map<String, Object?>>[];
      final runs = <Map<String, Object?>>[];
      try {
        for (final spec in roots.cast<Map<String, dynamic>>()) {
          final id = await store.addRoot(
            sourceId: 'accuracy-fixture',
            kind: MediaSourceKind.webdav,
            path: spec['path'] as String,
            type: FilmRootMode.values.byName(spec['type'] as String).type,
            name: (spec['name'] as String?) ?? (spec['type'] as String),
          );
          final root = (await store.root(id))!;
          final stopwatch = Stopwatch()..start();
          int? checkpoint;
          String? error;
          if (mode == 'resume') {
            var finished = false;
            final running = catalog.startFastTask([root]).whenComplete(() {
              finished = true;
            });
            while (!finished) {
              final task = await store.fastTask();
              if (task != null && task.active && task.processed >= 20) {
                await catalog.pauseFastTask();
                checkpoint = (await store.fastTask())?.processed;
                break;
              }
              await Future<void>.delayed(const Duration(milliseconds: 80));
            }
            await running;
            if (checkpoint == null) {
              throw StateError('The probe did not checkpoint a running task');
            }
            await catalog.close();
            await store.close();
            store = await FilmCatalogStore.open(database);
            catalog = controller();
            await catalog.resumeFastTask();
            error = (await store.fastTask())?.error ?? catalog.error;
            if (error == null) {
              await catalog.startFastTask([(await store.root(id))!]);
              error = (await store.fastTask())?.error ?? catalog.error;
            }
          } else if (fast) {
            await catalog.startFastTask([root]);
            error = (await store.fastTask())?.error ?? catalog.error;
          } else {
            await catalog.scan(root);
            await catalog.waitForScraping();
            error = catalog.error ?? catalog.scrapeError;
          }
          runs.add({
            'rootId': id,
            'type': root.mode.name,
            'path': root.path,
            'error': error,
            'scrapeError': fast ? null : catalog.scrapeError,
            'paused': fast ? false : catalog.scrapePaused,
            'processed': fast ? null : catalog.scrapeProcessed,
            'total': fast ? null : catalog.scrapeTotal,
            'status': (await store.root(id))!.status,
            'elapsedMs': stopwatch.elapsedMilliseconds,
            'checkpointProcessed': checkpoint,
          });
          final works = {
            for (final work in await store.works(type: null, limit: 5000))
              work.id: work,
          };
          for (final resource in await store.resources(rootId: id)) {
            final work = resource.workId == null
                ? null
                : works[resource.workId];
            results.add({
              'rootId': id,
              'type': resource.type?.name,
              'path': resource.path,
              'parent': resource.parentPath,
              'name': resource.name,
              'mediaKind': resource.mediaKind,
              'workId': resource.workId,
              'tmdbId': work?.tmdbId,
              'title': work?.title,
              'origin': resource.bindingOrigin,
              'reviewRequired': resource.reviewRequired,
              'season': resource.season,
              'episode': resource.episode,
              'mappingOrigin': resource.mappingOrigin,
              'versionKey': resource.versionKey,
            });
          }
        }
        await outputFile.parent.create(recursive: true);
        await outputFile.writeAsString(
          jsonEncode({
            'manifest': manifestFile.path,
            'offline': offline,
            'realWebDav': realConfig.isNotEmpty,
            'tmdbRequests': {
              'recorded': adapter.recorded,
              'replayed': adapter.replayed,
              'live': liveTmdbRequests,
            },
            'runs': runs,
            'resources': results,
          }),
        );
        // 逐条打印便于在测试日志中定位异常。
        stdout.writeln(
          'ACCURACY_RUNS ${jsonEncode(runs.map((r) => {'path': r['path'], 'processed': r['processed'], 'error': r['error'] ?? r['scrapeError']}).toList())}',
        );
        stdout.writeln(
          'ACCURACY_TMDB recorded=${adapter.recorded} replayed=${adapter.replayed} live=$liveTmdbRequests',
        );
        expect(
          runs.every(
            (run) =>
                run['status'] == 'completed' &&
                run['error'] == null &&
                run['scrapeError'] == null,
          ),
          isTrue,
        );
      } finally {
        await catalog.close();
        tmdb.close();
        images.close();
        await store.close();
        if (!p.isWithin(
              Directory.systemTemp.absolute.path,
              temp.absolute.path,
            ) ||
            !p.basename(temp.path).startsWith('sp-accuracy-')) {
          throw StateError('Unexpected probe cleanup directory');
        }
        await temp.delete(recursive: true);
      }
    },
    timeout: const Timeout(Duration(minutes: 180)),
  );
}
