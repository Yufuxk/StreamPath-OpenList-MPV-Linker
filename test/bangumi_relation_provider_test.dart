import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:streampath/data/models/film_catalog_item.dart';
import 'package:streampath/data/models/film_relation_discovery.dart';
import 'package:streampath/domain/services/bangumi_relation_provider.dart';

const film = (type: FilmMediaType.movie, id: 10);
const show = (type: FilmMediaType.tv, id: 10);
const second = (type: FilmMediaType.movie, id: 20);
const unmapped = (type: FilmMediaType.movie, id: 99);

void main() {
  late Directory temp;
  setUp(
    () async =>
        temp = await Directory.systemTemp.createTemp('bangumi-fixture-'),
  );
  tearDown(() async => temp.delete(recursive: true));

  test('离线归档保留关系语义、范围、反查与同号类型隔离', () async {
    final provider = await _fixture(temp);
    addTearDown(provider.close);
    final result = await provider.discover([
      show,
      film,
      unmapped,
    ], CancelToken());
    expect(result.mappings[unmapped], isEmpty);
    expect(result.mappings[film]!.single.verified, isTrue);
    expect(result.mappings[second]!.single.externalId, '20');
    expect(
      {
        for (final mapping in result.mappings[show]!)
          mapping.externalId: mapping.verified,
      },
      {
        '31': true,
        '32': true,
        '33': true,
        '34': false,
        '35': false,
        '36': false,
      },
    );
    expect(result.scopes[(lookup: show, externalId: '31')]!.season, 1);
    expect(result.scopes[(lookup: show, externalId: '32')]!.firstEpisode, 13);
    expect(
      result.scopes[(lookup: show, externalId: '33')],
      unknownFilmDiscoveryScope,
    );
    expect(
      result.entities
          .singleWhere((entity) => entity.id == '10')
          .claims
          .single
          .fact,
      FilmDiscoveryFact.alternative,
    );
    expect(
      result.entities
          .singleWhere((entity) => entity.id == '32')
          .claims
          .map((claim) => claim.fact),
      [
        FilmDiscoveryFact.sequel,
        FilmDiscoveryFact.summary,
        FilmDiscoveryFact.unknown,
      ],
    );
    expect(result.metadataOnlyEntities, {'20'});
    expect(result.hits, {show, film});

    final inverse = await provider.discover([second], CancelToken());
    expect(
      inverse.entities
          .singleWhere((entity) => entity.id == '10')
          .claims
          .single
          .target,
      '20',
    );
    expect(inverse.entities, hasLength(2));
    expect(temp.listSync().whereType<Directory>(), isEmpty);
  });

  test('拒绝错误哈希、路径穿越、缺失关系和不合法季范围', () async {
    await expectLater(_fixture(temp, unsafe: true), throwsFormatException);
    await expectLater(
      _fixture(temp, missingRelations: true),
      throwsFormatException,
    );
    await expectLater(_fixture(temp, corruptHash: true), throwsFormatException);
    await expectLater(
      _fixture(temp, invalidRange: true),
      throwsFormatException,
    );
    expect(
      File(p.join(temp.parent.path, 'bangumi-escape.txt')).existsSync(),
      isFalse,
    );
    expect(temp.listSync().whereType<Directory>(), isEmpty);
  });

  test('取消的索引加载和发现均不返回部分结果', () async {
    final cancelled = CancelToken()..cancel();
    await expectLater(
      _fixture(temp, cancellation: cancelled),
      throwsA(isA<DioException>()),
    );
    final provider = await _fixture(temp);
    await expectLater(
      provider.discover([show], cancelled),
      throwsA(isA<DioException>()),
    );
  });
  test('下载校验、安装、离线重启与清除走同一生产入口', () async {
    final files = await _fixtureFiles(temp, padded: true);
    final archive = await files.zip.readAsBytes();
    final mapping = await files.mapping.readAsBytes();
    final manifest = await files.manifest.readAsBytes();
    final client = Dio();
    var requests = 0;
    client.interceptors.add(
      InterceptorsWrapper(
        onRequest: (request, handler) {
          requests++;
          final path = request.uri.path;
          final content = switch (path) {
            '/repos/open-ani/bangumi-tmdb/releases/latest' => utf8.encode(
              jsonEncode({
                'tag_name': 'data-0123456789012345678901234567890123456789',
                'assets': [
                  {'name': 'subjects.json', 'size': mapping.length},
                ],
              }),
            ),
            '/repos/bangumi/Archive/releases/tags/archive' => utf8.encode(
              jsonEncode({
                'assets': [
                  {
                    'name': p.basename(files.zip.path),
                    'size': archive.length,
                    'digest': 'sha256:${sha256.convert(archive)}',
                  },
                ],
              }),
            ),
            _ when path.endsWith('/manifest.json') => manifest,
            _ when path.endsWith('/subjects.json') => mapping,
            _ => archive,
          };
          final range = request.headers['Range'] as String?;
          if (range != null) {
            final positions = RegExp(r'^bytes=(\d+)-(\d+)$').firstMatch(range)!;
            final start = int.parse(positions[1]!);
            final end = int.parse(positions[2]!);
            final data = Uint8List.sublistView(archive, start, end + 1);
            handler.resolve(
              Response<ResponseBody>(
                requestOptions: request,
                statusCode: 206,
                headers: Headers.fromMap({
                  'content-range': ['bytes $start-$end/${archive.length}'],
                }),
                data: ResponseBody.fromBytes(data, 206),
              ),
            );
          } else {
            handler.resolve(
              Response<ResponseBody>(
                requestOptions: request,
                statusCode: 200,
                data: ResponseBody.fromBytes(content, 200),
              ),
            );
          }
        },
      ),
    );
    final directory = Directory(p.join(temp.path, 'data'));
    final provider = BangumiFilmRelationProvider.managed(
      directory,
      client: client,
    );
    await provider.restoreInstallation();
    expect(provider.installedVersion, isNull);
    final offer = await provider.checkUpdate(CancelToken());
    expect(offer.archiveBytes, archive.length);
    final progress = <BangumiInstallProgress>[];
    var published = false;
    expect(
      await provider.install(
        offer,
        CancelToken(),
        checkpoint: () async {},
        onProgress: progress.add,
        beforePublish: () async {
          published = true;
        },
      ),
      isTrue,
    );
    expect(published, isTrue);
    expect(progress.last.indexing, isTrue);
    expect(progress.last.received, archive.length + mapping.length);
    expect(requests, 6);
    final installedVersion = provider.installedVersion;
    final result = await provider.discover([film, show], CancelToken());
    expect(result.reviewOnly, isTrue);
    expect(result.scopes[(lookup: show, externalId: '32')]!.firstEpisode, 13);
    expect(requests, 6);
    final index = directory.listSync().whereType<File>().single;
    final previous = jsonDecode(await index.readAsString()) as Map;
    previous.remove('scopeParts');
    for (final row in previous['subjects'] as List) {
      for (final target in row[3] as List) {
        if (target.length > 3) target.removeLast();
      }
    }
    await index.writeAsString(jsonEncode(previous));
    provider.close();

    final restored = BangumiFilmRelationProvider.managed(
      directory,
      client: Dio()..interceptors.addAll(client.interceptors),
    );
    addTearDown(restored.close);
    await restored.restoreInstallation();
    expect(restored.installedVersion, installedVersion);
    expect(
      (await restored.discover([
        film,
      ], CancelToken())).mappings[film]!.single.externalId,
      '10',
    );
    expect(
      await restored.verifiedScopedMappings(),
      contains((show.identity, '31', 'season:1')),
    );
    expect(
      await restored.verifiedScopedMappings(),
      isNot(contains((show.identity, '33', 'unknown'))),
    );
    final mappingUpdate = await restored.checkUpdate(CancelToken());
    expect(mappingUpdate.mappingOnly, isTrue);
    expect(mappingUpdate.downloadBytes, mapping.length);
    final beforeUpdate = requests;
    expect(
      await restored.install(
        mappingUpdate,
        CancelToken(),
        checkpoint: () async {},
        onProgress: (_) {},
        beforePublish: () async {},
      ),
      isTrue,
    );
    expect(requests - beforeUpdate, 1);
    expect(
      await restored.verifiedScopedMappings(),
      contains((show.identity, '33', 'unknown')),
    );
    expect(
      (await restored.checkUpdate(CancelToken())).alreadyInstalled,
      isTrue,
    );
    final retryStage = await temp.createTemp('failed-update-');
    await expectLater(
      restored.installFiles(
        archive: files.zip,
        subjects: files.mapping,
        manifest: files.manifest,
        stage: retryStage,
        cancellation: CancelToken(),
        beforePublish: () async =>
            throw const FormatException('Simulated catalog commit failure'),
      ),
      throwsFormatException,
    );
    expect(restored.installedVersion, installedVersion);
    expect(directory.listSync().map((file) => p.extension(file.path)), [
      '.json',
    ]);
    await restored.removeInstallation();
    expect(restored.installedVersion, isNull);
    expect(directory.listSync(), isEmpty);
  });

  final realRoot = const String.fromEnvironment('BANGUMI_TEST_DATA');
  test(
    '通过生产客户端读取官方发布清单与下载大小',
    () async {
      await HttpOverrides.runWithHttpOverrides(() async {
        final provider = BangumiFilmRelationProvider.managed(temp);
        try {
          final offer = await provider.checkUpdate(CancelToken());
          expect(offer.archiveName, endsWith('.zip'));
          expect(offer.archiveBytes, greaterThan(0));
          expect(offer.mappingBytes, greaterThan(0));
          expect(offer.diskBytes, greaterThan(offer.archiveBytes));
          stdout.writeln(
            'Bangumi official offer: ${offer.archiveName}; archive ${offer.archiveBytes}; mapping ${offer.mappingBytes}.',
          );
        } finally {
          provider.close();
        }
      }, _BangumiLiveHttpOverrides());
    },
    skip: realRoot.isEmpty,
    timeout: const Timeout(Duration(minutes: 2)),
  );

  test(
    '官方归档与映射安装后可离线查阅公开季级样本',
    () async {
      final root = Directory(realRoot);
      final manifest = File(p.join(root.path, 'manifest.json'));
      final meta = jsonDecode(await manifest.readAsString()) as Map;
      final installed = await Directory(
        p.join(temp.path, 'installed'),
      ).create();
      final stage = await temp.createTemp('test-stage-');
      final provider = BangumiFilmRelationProvider.managed(installed);
      addTearDown(provider.close);
      final watch = Stopwatch()..start();
      await provider.installFiles(
        archive: File(
          p.join(root.path, (meta['archive'] as Map)['name'] as String),
        ),
        subjects: File(p.join(root.path, 'subjects.json')),
        manifest: manifest,
        stage: stage,
        cancellation: CancelToken(),
        beforePublish: () async {},
      );
      const television = (type: FilmMediaType.tv, id: 1429);
      const movie = (type: FilmMediaType.movie, id: 379088);
      const clannad = (type: FilmMediaType.tv, id: 24835);
      const oneRoom = (type: FilmMediaType.tv, id: 69298);
      const hikaru = (type: FilmMediaType.tv, id: 278196);
      final found = await provider.discover([
        television,
        movie,
        clannad,
        oneRoom,
        hikaru,
      ], CancelToken());
      expect(found.reviewOnly, isTrue);
      expect(
        found.entities.any(
          (entity) => entity.claims.any(
            (claim) =>
                claim.target == '101266' &&
                claim.fact == FilmDiscoveryFact.summary,
          ),
        ),
        isTrue,
      );
      expect(
        found.scopes[(lookup: television, externalId: '55770')]!.wholeWork,
        isFalse,
      );
      expect(
        found.mappings[movie]!.any((mapping) => mapping.externalId == '101266'),
        isTrue,
      );
      for (final (work, subjects) in [
        (clannad, {'51', '876', '37873', '37874'}),
        (oneRoom, {'198395', '226507', '301233'}),
        (hikaru, {'496086', '589302'}),
      ]) {
        expect(
          found.mappings[work]!
              .where((mapping) => mapping.verified)
              .map((mapping) => mapping.externalId)
              .toSet(),
          containsAll(subjects),
        );
      }
      stdout.writeln(
        'Bangumi real index: ${watch.elapsedMilliseconds} ms; ${(await installed.list().single as File).lengthSync()} bytes.',
      );
    },
    skip: realRoot.isEmpty,
    timeout: const Timeout(Duration(minutes: 4)),
  );
}

Future<BangumiFilmRelationProvider> _fixture(
  Directory directory, {
  bool unsafe = false,
  bool corruptHash = false,
  bool missingRelations = false,
  bool invalidRange = false,
  CancelToken? cancellation,
}) async {
  final files = await _fixtureFiles(
    directory,
    unsafe: unsafe,
    corruptHash: corruptHash,
    missingRelations: missingRelations,
    invalidRange: invalidRange,
  );
  return BangumiFilmRelationProvider.open(
    archive: files.zip,
    subjects: files.mapping,
    manifest: files.manifest,
    cancellation: cancellation ?? CancelToken(),
  );
}

Future<({File zip, File mapping, File manifest})> _fixtureFiles(
  Directory directory, {
  bool unsafe = false,
  bool corruptHash = false,
  bool missingRelations = false,
  bool invalidRange = false,
  bool padded = false,
}) async {
  const date = 'dump-2026-12-01.210431Z.zip';
  final archive = Archive();
  void jsonLines(String name, List<Map<String, Object>> rows) {
    archive.addFile(ArchiveFile.string(name, rows.map(jsonEncode).join('\n')));
  }

  jsonLines('subject.jsonlines', [
    for (final id in [10, 20, 31, 32, 33, 34, 35, 36])
      {'id': id, 'type': 2, 'name': 'Example $id', 'date': '2019-01-01'},
  ]);
  if (!missingRelations) {
    jsonLines('subject-relations.jsonlines', [
      {'subject_id': 10, 'related_subject_id': 20, 'relation_type': 10},
      {'subject_id': 32, 'related_subject_id': 31, 'relation_type': 3},
      {'subject_id': 32, 'related_subject_id': 10, 'relation_type': 4},
      {'subject_id': 32, 'related_subject_id': 10, 'relation_type': 8},
      {'subject_id': 32, 'related_subject_id': 10, 'relation_type': 98},
    ]);
  }
  if (unsafe) {
    archive.addFile(
      ArchiveFile.string('../bangumi-escape.txt', 'invalid fixture'),
    );
  }
  if (padded) {
    archive.addFile(
      ArchiveFile.bytes('unused.jsonlines', Uint8List(9 * 1024 * 1024))
        ..compression = CompressionType.none,
    );
  }
  final bytes = ZipEncoder().encode(archive);
  final zip = await File(p.join(directory.path, date)).writeAsBytes(bytes);
  final subjects = utf8.encode(
    jsonEncode({
      'schemaVersion': 1,
      'subjects': [
        {
          'bangumiId': 10,
          'targets': [
            {'type': 'movie', 'id': 10},
          ],
        },
        {
          'bangumiId': 20,
          'targets': [
            {'type': 'movie', 'id': 20},
          ],
        },
        {
          'bangumiId': 31,
          'targets': [
            {'type': 'tv', 'id': 10, 'season': 1},
          ],
        },
        {
          'bangumiId': 32,
          'targets': [
            {
              'type': 'tv',
              'id': 10,
              'season': 2,
              'episode': 13,
              'episodeEnd': invalidRange ? 1 : 24,
            },
          ],
        },
        {
          'bangumiId': 33,
          'targets': [
            {'type': 'tv', 'id': 10, 'season': 3},
            {'type': 'tv', 'id': 10, 'season': 0, 'episode': 2},
          ],
        },
        {
          'bangumiId': 34,
          'targets': [
            {
              'type': 'tv',
              'id': 10,
              'season': 4,
              'episode': 1,
              'episodeEnd': 2,
            },
          ],
        },
        {
          'bangumiId': 35,
          'targets': [
            {
              'type': 'tv',
              'id': 10,
              'season': 4,
              'episode': 2,
              'episodeEnd': 3,
            },
          ],
        },
        {
          'bangumiId': 36,
          'targets': [
            {'type': 'tv', 'id': 10},
          ],
        },
      ],
    }),
  );
  final mapping = await File(
    p.join(directory.path, 'subjects.json'),
  ).writeAsBytes(subjects);
  final manifest = await File(p.join(directory.path, 'manifest.json'))
      .writeAsString(
        jsonEncode({
          'schemaVersion': 1,
          'sourceCommit': '0123456789012345678901234567890123456789',
          'archive': {'name': date, 'sha256': sha256.convert(bytes).toString()},
          'files': {
            'subjects.json': {
              'sha256': corruptHash
                  ? 'mismatch'
                  : sha256.convert(subjects).toString(),
            },
          },
        }),
      );
  return (zip: zip, mapping: mapping, manifest: manifest);
}

class _BangumiLiveHttpOverrides extends HttpOverrides {}
