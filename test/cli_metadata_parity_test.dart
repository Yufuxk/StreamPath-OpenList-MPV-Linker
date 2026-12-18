import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:streampath/data/local/film_catalog_store.dart';
import 'package:streampath/data/models/film_catalog_item.dart';
import 'package:streampath/data/models/film_metadata_edit.dart';
import 'package:streampath/data/models/film_playlist.dart';
import 'package:streampath/data/models/media_source.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final executable = Platform.environment['STREAMPATH_CLI_RELEASE'];

  test(
    'CLI 与桌面资料编辑产生一致的绑定和播放列表',
    () async {
      sqfliteFfiInit();
      final tempRoot = Platform.environment['STREAMPATH_TEST_TEMP'];
      final temp =
          await (tempRoot == null ? Directory.systemTemp : Directory(tempRoot))
              .createTemp('cli_metadata_parity_');
      addTearDown(() => temp.delete(recursive: true));
      final media = await Directory(p.join(temp.path, '动画 テスト')).create();
      final desktop = p.join(temp.path, 'desktop');
      final independent = p.join(temp.path, 'independent');

      Future<Map<String, dynamic>> cli(
        String root,
        List<String> arguments,
      ) async {
        final out = await Process.run(
          executable!,
          ['--data-dir', root, '--json', ...arguments],
          stdoutEncoding: utf8,
          stderrEncoding: utf8,
        );
        expect(
          out.exitCode,
          0,
          reason: '${arguments.join(' ')}: ${out.stdout} ${out.stderr}',
        );
        return jsonDecode(out.stdout as String) as Map<String, dynamic>;
      }

      String catalog(String root) => p.join(root, 'library', 'film_catalog.db');

      Future<int> seed(String root) async {
        await cli(root, ['init']);
        final source =
            (await cli(root, [
                  'source',
                  'add',
                  '--type',
                  'local',
                  '--name',
                  'Fixture',
                  '--path',
                  media.path,
                ]))['data']['id']
                as String;
        final store = await FilmCatalogStore.open(catalog(root));
        try {
          final id = await store.addRoot(
            sourceId: source,
            kind: MediaSourceKind.local,
            path: '',
            type: FilmMediaType.tv,
            name: 'Fixture',
          );
          final catalogRoot = (await store.root(id))!;
          final generation = await store.beginScan(id);
          await store.stage(catalogRoot, generation, [
            for (final name in ['第一话.mkv', '第三话.mkv', '目标作.mkv'])
              FilmScanEntry(
                path: name,
                parentPath: '',
                name: name,
                mediaKind: 'video',
              ),
          ]);
          await store.commitScan(id, generation, cancelled: () => false);
          final resources = await store.resources(rootId: id);
          await store.bind(
            resources.where((r) => r.name != '目标作.mkv').toList(),
            const FilmWork(
              type: FilmMediaType.tv,
              tmdbId: 101,
              title: '旧标题',
              originalTitle: 'Original',
              overview: 'Original summary',
              language: 'ja-JP',
              year: 2020,
            ),
          );
          await store.bind(
            [resources.singleWhere((r) => r.name == '目标作.mkv')],
            const FilmWork(
              type: FilmMediaType.tv,
              tmdbId: 102,
              title: '目标作品',
              originalTitle: 'Target',
              overview: 'Candidate summary',
              language: 'ja-JP',
              year: 2021,
            ),
          );
          final bound = await store.resources(rootId: id);
          await store.mapEpisodes({
            for (final row in bound) row: (1, row.name == '第三话.mkv' ? 3 : 1),
          });
          final first = (await store.resources(
            rootId: id,
          )).singleWhere((r) => r.name == '第一话.mkv');
          await store.createPlaylist(
            'Pinned',
            source,
            MediaSourceKind.local,
            'Fixture',
            FilmPlaylistScope.resource(first),
          );
          await store.createPlaylist(
            'Follow',
            source,
            MediaSourceKind.local,
            'Fixture',
            FilmPlaylistScope.work(first.workId!),
          );
          return first.id;
        } finally {
          await store.close();
        }
      }

      Future<Object> businessState(String root) async {
        final db = await databaseFactoryFfi.openDatabase(
          catalog(root),
          options: OpenDatabaseOptions(readOnly: true),
        );
        try {
          final rows = await db.rawQuery(
            '''SELECT title,original_title,year,overview,metadata_json
            FROM works WHERE tmdb_id=101''',
          );
          final work = {...rows.single};
          work['metadata_json'] = jsonDecode(work['metadata_json'] as String);
          final resources = await db.rawQuery(
            '''SELECT r.name,w.identity_key,r.binding_origin,r.season_number,
            r.episode_number,r.episode_mapping_origin,r.review_required
            FROM resources r LEFT JOIN works w ON w.id=r.work_id ORDER BY r.name''',
          );
          final entries = await db.rawQuery(
            '''SELECT p.name,i.position,i.target_key,i.pinned_path,i.work_id,
            i.season_number,i.episode_number,i.excluded
            FROM film_playlist_items i JOIN film_playlists p ON p.id=i.playlist_id
            ORDER BY p.name,i.position''',
          );
          return {'work': work, 'resources': resources, 'entries': entries};
        } finally {
          await db.close();
        }
      }

      final guiId = await seed(desktop);
      final cliId = await seed(independent);
      Future<void> applyCorrection(Map<String, Object> payload) async {
        final head = await cli(independent, ['history', 'status']);
        final draft = await File(p.join(temp.path, 'correct.json'))
            .writeAsString(
              jsonEncode({
                'schemaVersion': 1,
                'kind': 'metadata.correct',
                'baseRevision': head['revision'],
                'payload': {'workIdentity': 'tmdb:tv:101', ...payload},
              }),
            );
        final plan = await cli(independent, [
          'metadata',
          'plan',
          '--file',
          draft.path,
        ]);
        await cli(independent, [
          'plan',
          'apply',
          plan['data']['planId'] as String,
        ]);
      }

      await applyCorrection({
        'fields': {'title': '修订 テスト', 'overview': '校正简介'},
        'episodeMappings': [
          {'resourceId': cliId, 'season': 2, 'episode': 4},
        ],
      });

      final store = await FilmCatalogStore.open(catalog(desktop));
      try {
        final resource = (await store.resource(guiId))!;
        final metadata = await store.metadataSnapshot(
          FilmMetadataTarget.work(resource.workId!),
        );
        await store.saveMetadata(
          metadata,
          {'title': '修订 テスト', 'overview': '校正简介'},
          episodeMappings: {resource: (2, 4)},
        );
      } finally {
        await store.close();
      }
      expect(await businessState(independent), await businessState(desktop));

      await applyCorrection({
        'replaceMatches': [
          {
            'resourceId': cliId,
            'targetWorkIdentity': 'tmdb:tv:102',
            'season': 0,
            'episode': 2,
          },
        ],
      });
      final candidateStore = await FilmCatalogStore.open(catalog(desktop));
      try {
        final candidate = (await candidateStore.resources()).singleWhere(
          (row) => row.name == '目标作.mkv',
        );
        await candidateStore.bind([
          (await candidateStore.resource(guiId))!,
        ], (await candidateStore.work(candidate.workId!))!);
        await candidateStore.mapEpisodes({
          (await candidateStore.resource(guiId))!: (0, 2),
        });
      } finally {
        await candidateStore.close();
      }
      expect(await businessState(independent), await businessState(desktop));
    },
    skip: executable == null
        ? 'Set STREAMPATH_CLI_RELEASE to the Windows Release CLI executable.'
        : null,
  );
}
