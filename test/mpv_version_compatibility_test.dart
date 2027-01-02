@TestOn('windows')
library;

import 'package:streampath/data/models/external_audio_track.dart';
import 'package:streampath/domain/services/video_entry_preparer.dart';
import 'package:streampath/domain/services/webdav_service.dart';
import 'package:streampath/domain/services/webdav_media_source_adapter.dart';
import 'package:streampath/domain/services/webdav_font_matcher.dart';
import 'package:streampath/domain/services/subtitle_matcher.dart';

import 'package:streampath/data/models/video_queue.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:streampath/data/local/stream_path_config_store.dart';
import 'package:streampath/data/local/playback_progress_db.dart';
import 'package:streampath/data/models/audio_media_entry.dart';
import 'package:streampath/data/models/connection_config.dart';
import 'package:streampath/data/models/media_entry.dart';
import 'package:streampath/data/models/player_config.dart';
import 'package:streampath/data/models/subtitle_item.dart';
import 'package:streampath/data/models/stream_path_config.dart';
import 'package:streampath/data/remote/webdav_client.dart';
import 'package:streampath/domain/services/audio_lyrics_localizer.dart';
import 'package:streampath/domain/services/audio_lyrics_ass_renderer.dart';
import 'package:streampath/domain/services/audio_mpv_scripts.dart';
import 'package:streampath/domain/services/external_player_service.dart';
import 'package:streampath/domain/services/iso_playback_service.dart';
import 'package:streampath/domain/services/mpv_session_controller.dart';
import 'package:streampath/domain/services/mpv_scripts.dart';
import 'package:streampath/domain/services/mpv_watch_later_sync.dart';
import 'package:streampath/domain/services/player_process_controller.dart';
import 'package:streampath/features/video_cache/video_cache_models.dart';
import 'package:streampath/features/video_cache/video_cache_service.dart';

final List<({int pid, Future<int> exitCode})> _ownedMpvProcesses = [];

void main() {
  final testRoot = Platform.environment['STREAMPATH_MPV_TEST_ROOT'];

  final mpv = Platform.environment['STREAMPATH_PATH_MPV'];
  test(
    '真实 MPV 本地单片保留播放项标题、续播和 EOF 清理',
    () async {
      final dir = await Directory.systemTemp.createTemp('sp_mkv_eof_');
      final movie = p.join(dir.path, '原文件 movie #%.mkv');
      final progress = await PlaybackProgressService.open(
        p.join(dir.path, 'progress.db'),
      );
      const source = 'local:fixture';
      const session = 'movie-eof';
      const logicalPath = 'Movies/原文件 movie #%.mkv';
      const title = 'StreamPath 单片标题';
      final config = StreamPathConfigStore.forPath(
        p.join(dir.path, 'config.json'),
      );
      final service = ExternalPlayerService(
        configStore: config,
        progressService: progress,
        watchLaterDir: Directory(p.join(dir.path, 'watch_later')),
      );
      PlayerLaunchResult? launch;
      try {
        final generated = await Process.run('ffmpeg', [
          '-hide_banner',
          '-loglevel',
          'error',
          '-f',
          'lavfi',
          '-i',
          'color=size=160x90:rate=10',
          '-t',
          '3',
          '-c:v',
          'libx264',
          '-threads',
          '1',
          movie,
        ]);
        expect(generated.exitCode, 0, reason: '${generated.stderr}');
        await config.save(
          StreamPathConfig(
            playerExecutable: mpv!,
            playerArgs: ['--no-config', '--vo=null', '--ao=null', '{url}'],
            autoSeasonTransitionEnabled: false,
          ),
        );
        await progress.saveProgress(
          url: movie,
          profileId: source,
          positionMs: 1000,
        );
        launch = await service.launchLocal(
          entries: [
            MediaEntry(url: movie, catalogPath: logicalPath, title: title),
          ],
          sourceId: source,
          sessionId: session,
        );
        final controller = MpvSessionController(pipeName: launch.ipcPipeName!);
        try {
          expect(await controller.connect(), isTrue);
          await _waitForProperty(controller, 'media-title', (v) => v == title);
          final playlist = await controller.getProperty('playlist') as List;
          expect(playlist.single['title'], title);
          expect(playlist.single['filename'], movie);
        } finally {
          await controller.dispose();
        }
        final elapsed = Stopwatch()..start();
        while (await service.isPlayerRunning(session) &&
            elapsed.elapsed < const Duration(seconds: 15)) {
          await Future<void>.delayed(const Duration(milliseconds: 100));
        }
        expect(await service.isPlayerRunning(session), isFalse);
        await service.waitForExitSync(session);
        expect(
          service.videoExitEofIndex(
            session,
            launchEpoch: launch.launchEpoch,
            playlistPaths: [logicalPath],
            playlistLength: 1,
          ),
          0,
        );
        expect(
          service.videoExitEofIndex(
            session,
            launchEpoch: 'new-launch',
            playlistPaths: [logicalPath],
            playlistLength: 1,
          ),
          isNull,
        );
        expect(
          await progress.getResumeProgress(movie, profileId: source),
          isNull,
        );
      } finally {
        if (launch != null) await service.terminateLaunch(launch);
        service.releaseSession(session);
        await progress.close();
        await dir.delete(recursive: true);
      }
    },
    skip: mpv == null ? 'Set STREAMPATH_PATH_MPV' : false,
  );

  test(
    '隐式滚动窗口提前挂入下一集且保留用户窗口状态',
    () async {
      final executable = Platform.environment['STREAMPATH_PATH_MPV']!;
      final options = await Process.run(executable, [
        '--no-config',
        '--list-options',
      ]);
      final supportsPlaylistDisplayOption = '${options.stdout}'.contains(
        '--osd-playlist-entry',
      );
      for (final fullscreen in [true, false]) {
        final dir = await Directory.systemTemp.createTemp('implicit_window_');
        final media = File(p.join(dir.path, 'same.wav'));
        await media.writeAsBytes(_silentWave(seconds: 3));
        final profile = File(p.join(dir.path, 'idle.conf'));
        await profile.writeAsString(
          '[end]\nprofile-cond=idle_active\nno-fullscreen\n',
        );
        final events = File(p.join(dir.path, 'events.jsonl'));
        final observer = File(p.join(dir.path, 'observer.lua'));
        await observer.writeAsString('''
local utils = require 'mp.utils'
local loaded = 0
if mp.get_property('osd-playlist-entry') then
    mp.add_hook('on_preloaded', 50, function()
        mp.set_property('osd-playlist-entry', 'filename')
    end)
end
mp.register_event('file-loaded', function() loaded = loaded + 1 end)
mp.observe_property('idle-active', 'bool', function(_, value)
    local file = assert(io.open(${jsonEncode(events.path.replaceAll(r'\', '/'))}, 'a'))
    file:write(utils.format_json({idle=value, loaded=loaded}) .. '\\n')
    file:close()
end)
''');
        final config = StreamPathConfigStore.forPath(
          p.join(dir.path, 'config.json'),
        );
        await config.save(
          StreamPathConfig(
            playerExecutable: executable,
            playerArgs: [
              '--no-config',
              '--vo=null',
              '--ao=null',
              '--pause=yes',
              if (supportsPlaylistDisplayOption)
                '--osd-playlist-entry=filename',
              '--script-opts-append=playlistmanager-prefer_titles=url',
              '--include=${profile.path}',
              '--script=${observer.path}',
              '--log-file=${p.join(dir.path, 'mpv.log')}',
              '{url}',
            ],
            autoSeasonTransitionEnabled: false,
          ),
        );
        final active = <int>[];
        final errors = <String>[];
        MediaEntry entry(int index) => MediaEntry(
          url: media.path,
          catalogPath: '剧集目录/${index == 2 ? 1 : index}.wav',
          title: 'Episode ${index == 2 ? 1 : index}',
        );
        final plan = ImplicitVideoPlan(
          index: 0,
          items: [
            for (var i = 0; i < 3; i++)
              VideoQueueItem(
                versions: [
                  VideoQueueVersion(
                    path: '剧集目录/${i == 2 ? 1 : i}.wav',
                    name: '${i == 2 ? 1 : i}.wav',
                  ),
                ],
              ),
          ],
          prepare: (v) async =>
              PreparedVideoItem(entry: entry(int.parse(v.name[0]))),
          activated: (i, _) async => active.add(i),
          failed: errors.add,
        );
        var service = ExternalPlayerService(
          configStore: config,
          watchLaterDir: Directory(p.join(dir.path, 'watch')),
        );
        PlayerLaunchResult? launched;
        MpvSessionController? controller;
        Future<void> waitFor(Future<bool> Function() check) async {
          for (var i = 0; i < 100; i++) {
            if (await check()) return;
            await Future<void>.delayed(const Duration(milliseconds: 100));
          }
          fail(await File(p.join(dir.path, 'mpv.log')).readAsString());
        }

        try {
          launched = await service.launchLocal(
            entries: [entry(0)],
            sourceId: 'local:fixture',
            sessionId: 'rolling-window',
            implicitPlan: plan,
          );
          controller = MpvSessionController(pipeName: launched.ipcPipeName!);
          expect(await controller.connect(), true);
          await waitFor(() async => active.contains(0));
          await controller.setProperty('fullscreen', fullscreen);
          await waitFor(
            () async => await controller!.getProperty('playlist-count') == 2,
          );
          final playlist = await controller.getProperty('playlist') as List;
          expect(playlist.map((item) => (item as Map)['title']), [
            'Episode 0',
            'Episode 1',
          ]);
          expect(playlist.map((item) => (item as Map)['filename']), [
            media.path,
            media.path,
          ]);
          if (supportsPlaylistDisplayOption) {
            expect(await controller.getProperty('osd-playlist-entry'), 'title');
          }
          final scriptOptions =
              await controller.getProperty('script-opts') as Map;
          expect(scriptOptions['playlistmanager-prefer_titles'], 'all');
          expect(await controller.getProperty('pause'), true);
          expect(service.hasPendingVideo('rolling-window'), false);
          if (!fullscreen) {
            await service.stopImplicitPlaybackControl();
            expect(await controller.getProperty('playlist-count'), 1);
            service = ExternalPlayerService(
              configStore: config,
              watchLaterDir: Directory(p.join(dir.path, 'watch')),
            );
            await service.restoreSession(
              sessionId: 'rolling-window',
              profileId: 'local:fixture',
              pid: launched.process.pid,
              executablePath: launched.processIdentity!.executablePath,
              creationTime: launched.processIdentity!.creationTime,
              ipcPipeName: launched.ipcPipeName,
              launchEpoch: launched.launchEpoch,
            );
            await service.attachImplicitPlan(
              'rolling-window',
              ImplicitVideoPlan(
                items: plan.items,
                index: 0,
                prepare: plan.prepare,
                activated: (i, _) async => active.add(i),
                failed: errors.add,
              ),
            );
            await waitFor(
              () async => await controller!.getProperty('playlist-count') == 2,
            );
            expect(await controller.getProperty('pause'), true);
          }
          await controller.setProperty('pause', false);
          await waitFor(() async => active.contains(1));
          await waitFor(() async {
            final playlist = await controller!.getProperty('playlist') as List;
            return playlist.length == 2 &&
                (playlist.first as Map)['current'] == true;
          });
          expect(await controller.getProperty('fullscreen'), fullscreen);
          expect(await controller.getProperty('media-title'), 'Episode 1');
          expect(await controller.getProperty('pid'), launched.process.pid);
          await waitFor(() async => active.contains(2));
          expect(await controller.getProperty('fullscreen'), fullscreen);
          expect(await controller.getProperty('media-title'), 'Episode 1');
          await waitFor(
            () async => !await service.isPlayerRunning('rolling-window'),
          );
          final rows = (await events.readAsLines()).map(
            (line) => jsonDecode(line) as Map,
          );
          expect(
            rows.where(
              (row) =>
                  row['idle'] == true &&
                  (row['loaded'] as int) > 0 &&
                  (row['loaded'] as int) < 3,
            ),
            isEmpty,
          );
          expect(active, fullscreen ? [0, 1, 2] : [0, 0, 1, 2]);
          final journal = (await File(
            launched.progressFilePath!,
          ).readAsLines()).map((line) => jsonDecode(line) as Map);
          expect(
            journal
                .where((row) => row['outcome'] == 'completed')
                .map((row) => row['playlist_pos']),
            [0, 1, 2],
          );
          expect(errors, isEmpty);
        } finally {
          await controller?.dispose();
          if (launched != null) {
            await service.terminateSession('rolling-window');
          }
          await dir.delete(recursive: true);
        }
      }
    },
    skip: Platform.environment['STREAMPATH_PATH_MPV'] == null
        ? 'Set STREAMPATH_PATH_MPV'
        : false,
    timeout: const Timeout(Duration(minutes: 1)),
  );

  test(
    '真实 MPV 在缓存集播放期间按顺序预挂未缓存剧集',
    () async {
      final dir = await Directory.systemTemp.createTemp('implicit_cached_eof_');
      final wave = _silentWave(seconds: 3);
      final cached = {
        for (var episode = 5; episode <= 9; episode++)
          episode: await File(
            p.join(dir.path, 'cached-$episode.wav'),
          ).writeAsBytes(wave),
      };
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((request) async {
        request.response.headers.contentType = ContentType('audio', 'wav');
        request.response.contentLength = wave.length;
        if (request.method != 'HEAD') request.response.add(wave);
        await request.response.close();
      });
      final base = 'http://127.0.0.1:${server.port}';
      final config = StreamPathConfigStore.forPath(
        p.join(dir.path, 'config.json'),
      );
      await config.save(
        StreamPathConfig(
          playerExecutable: mpv!,
          playerArgs: [
            '--no-config',
            '--vo=null',
            '--ao=null',
            '--pause=yes',
            '{url}',
          ],
          implicitPlaylistWindowSize: 5,
          subtitleInjectionEnabled: false,
        ),
      );
      final player = ExternalPlayerService(
        configStore: config,
        watchLaterDir: Directory(p.join(dir.path, 'watch')),
      );
      const session = 'cache-window-five';
      final active = <int>[];
      final errors = <String>[];
      final cacheChecks = <String>[];
      final subtitleRequested = Completer<void>();
      final delayedSubtitle = Completer<List<int>>();
      MediaEntry entry(int episode) => MediaEntry(
        url: cached[episode]?.path ?? '$base/$episode.wav',
        progressTarget: cached.containsKey(episode)
            ? '$base/$episode.wav'
            : null,
        catalogPath: '$episode.wav',
        title: 'Episode $episode',
        subtitle: episode == 11
            ? SubtitleItem(
                name: '11.srt',
                url: '$base/11.srt',
                language: SubtitleLanguage.exact,
              )
            : null,
      );
      final plan = ImplicitVideoPlan(
        index: 4,
        items: [
          for (var episode = 1; episode <= 12; episode++)
            VideoQueueItem(
              versions: [
                VideoQueueVersion(path: '$episode.wav', name: '$episode.wav'),
              ],
            ),
        ],
        isCached: (version) async {
          cacheChecks.add(version.path);
          return cached.containsKey(
            int.parse(p.basenameWithoutExtension(version.path)),
          );
        },
        prepare: (version) async => PreparedVideoItem(
          entry: entry(int.parse(p.basenameWithoutExtension(version.path))),
        ),
        activated: (index, _) async => active.add(index + 1),
        failed: errors.add,
      );
      MpvSessionController? controller;
      try {
        final launched = await player.launch(
          entries: [entry(5)],
          sessionId: session,
          webDavSourceUrl: base,
          webDavSourceId: 'fixture',
          webDavFontLoader: (url, {required maxBytes, required timeout}) {
            expect(url, '$base/11.srt');
            subtitleRequested.complete();
            return delayedSubtitle.future;
          },
          implicitPlan: plan,
        );
        final ipc = MpvSessionController(pipeName: launched.ipcPipeName!);
        controller = ipc;
        expect(await ipc.connect(), isTrue);
        await _waitUntil(
          () => active.contains(5) && cacheChecks.contains('6.wav'),
        );
        await _waitForProperty(ipc, 'playlist-count', (value) => value == 5);
        final initialWindow = await ipc.getProperty('playlist') as List;
        expect(initialWindow.map((e) => (e as Map)['title']), [
          for (var episode = 5; episode <= 9; episode++) 'Episode $episode',
        ]);
        expect(active, [5]);
        final initialSnapshot = player.mediaProbeSnapshots.single;
        expect(initialSnapshot.target, cached[5]!.path);
        expect(initialSnapshot.resourcePath, '5.wav');
        await ipc.setProperty('pause', false);
        await _waitUntil(() => active.contains(6));
        await ipc.setProperty('pause', true);
        final nextSnapshot = player.mediaProbeSnapshots.single;
        expect(nextSnapshot.target, cached[6]!.path);
        expect(nextSnapshot.resourcePath, '6.wav');
        await _waitForProperty(ipc, 'playlist', (value) {
          return value is List &&
              value.length == 5 &&
              (value.last as Map)['title'] == 'Episode 10';
        });
        final physical = await ipc.getProperty('playlist') as List;
        expect(physical.map((e) => (e as Map)['title']), [
          for (var episode = 6; episode <= 10; episode++) 'Episode $episode',
        ]);
        expect(physical.map((e) => (e as Map)['id']).toSet().length, 5);
        expect(await ipc.getProperty('pid'), launched.process.pid);
        await ipc.setProperty('pause', false);
        await subtitleRequested.future.timeout(const Duration(seconds: 10));
        await _waitUntil(() => active.contains(8)).timeout(
          const Duration(seconds: 5),
          onTimeout: () =>
              fail('A cached episode waited for a later network subtitle'),
        );
        delayedSubtitle.complete(
          utf8.encode('1\n00:00:00,000 --> 00:00:01,000\nTest\n'),
        );
        await _waitUntil(() => active.contains(10));
        final networkSnapshot = player.mediaProbeSnapshots.single;
        expect(networkSnapshot.target, '$base/10.wav');
        expect(networkSnapshot.resourcePath, '10.wav');
        await _waitUntil(() => active.contains(12));
        expect(active, [5, 6, 7, 8, 9, 10, 11, 12]);
        expect(cacheChecks, isNot(contains('5.wav')));
        expect(errors, isEmpty);
      } finally {
        if (!delayedSubtitle.isCompleted) delayedSubtitle.complete([]);
        await controller?.dispose();
        await player.terminateSession(session);
        await server.close(force: true);
        await dir.delete(recursive: true);
      }
    },
    skip: mpv == null ? 'Set STREAMPATH_PATH_MPV' : false,
    timeout: const Timeout(Duration(minutes: 1)),
  );

  test(
    '隐式切集等待来源确认期间不计入 HTTP 打开超时',
    () async {
      final dir = await Directory.systemTemp.createTemp('video_open_budget_');
      final wave = _silentWave(seconds: 10);
      final local = await File(p.join(dir.path, 'E1.wav')).writeAsBytes(wave);
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final base = 'http://127.0.0.1:${server.port}';
      var requests = 0;
      server.listen((request) async {
        requests++;
        request.response.contentLength = wave.length;
        request.response.add(wave);
        await request.response.close();
      });
      final config = StreamPathConfigStore.forPath(
        p.join(dir.path, 'config.json'),
      );
      await config.save(
        StreamPathConfig(
          playerExecutable: mpv!,
          playerArgs: [
            '--no-config',
            '--vo=null',
            '--ao=null',
            '--pause=yes',
            '{url}',
          ],
          subtitleInjectionEnabled: false,
        ),
      );
      final player = ExternalPlayerService(
        configStore: config,
        watchLaterDir: Directory(p.join(dir.path, 'watch')),
      );
      const session = 'video-open-budget';
      final entered = Completer<void>();
      final allow = Completer<bool>();
      final activated = <int>[];
      var checkBeforeOpening = false;
      final first = MediaEntry(url: local.path, catalogPath: 'E1.wav');
      final plan = ImplicitVideoPlan(
        items: [
          for (final path in ['E1.wav', 'E2.wav'])
            VideoQueueItem(
              versions: [VideoQueueVersion(path: path, name: path)],
            ),
        ],
        index: 0,
        prepare: (version) async => PreparedVideoItem(
          entry: MediaEntry(
            url: '$base/${version.path}',
            catalogPath: version.path,
          ),
        ),
        isAvailable: (version) async {
          if (!checkBeforeOpening) return true;
          entered.complete();
          return allow.future;
        },
        activated: (index, _) async => activated.add(index),
      );
      MpvSessionController? controller;
      try {
        final launch = await player.launch(
          entries: [first],
          sessionId: session,
          webDavSourceId: session,
          webDavSourceUrl: base,
          implicitPlan: plan,
        );
        final ipc = MpvSessionController(pipeName: launch.ipcPipeName!);
        controller = ipc;
        expect(await ipc.connect(), isTrue);
        await _waitForProperty(ipc, 'playlist-count', (value) => value == 2);
        checkBeforeOpening = true;
        await ipc.command(['playlist-next', 'force']);
        await entered.future.timeout(const Duration(seconds: 5));
        await Future<void>.delayed(const Duration(seconds: 16));
        expect(requests, 0);
        expect(
          await player.isPlayerRunning(session),
          isTrue,
          reason: 'The HTTP watchdog stopped MPV before any media request.',
        );
        allow.complete(true);
        try {
          await _waitUntil(() => activated.contains(1));
        } on TimeoutException {
          fail(await File(launch.progressFilePath!).readAsString());
        }
        expect(requests, 1);
      } finally {
        if (!allow.isCompleted) allow.complete(true);
        await controller?.dispose();
        await player.terminateSession(session);
        await server.close(force: true);
        await dir.delete(recursive: true);
      }
    },
    skip: mpv == null ? 'Set STREAMPATH_PATH_MPV' : false,
    timeout: const Timeout(Duration(minutes: 1)),
  );

  for (final mode in [
    'implicit',
    'implicit-network',
    'legacy',
    'legacy-deferred',
  ]) {
    test(
      '真实 MPV 静默切换播放源 $mode',
      () async {
        final dir = await Directory.systemTemp.createTemp(
          'video_source_route_',
        );
        final wave = _silentWave(seconds: 10);
        final local = await File(p.join(dir.path, 'E1.wav')).writeAsBytes(wave);
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        final base = 'http://127.0.0.1:${server.port}';
        final requests = <String>[];
        final subtitles = utf8.encode(
          '1\n00:00:00,000 --> 00:00:09,000\nCache\n',
        );
        server.listen((request) async {
          final name = p.posix.basename(request.uri.path);
          requests.add(name);
          final bytes = name.endsWith('.srt') ? subtitles : wave;
          request.response.headers.set('ETag', '"fixture"');
          request.response.headers.contentType = ContentType('audio', 'wav');
          final range = RegExp(
            r'^bytes=(\d+)-(\d+)$',
          ).firstMatch(request.headers.value('range') ?? '');
          final start = range == null ? 0 : int.parse(range[1]!);
          final end = range == null ? bytes.length - 1 : int.parse(range[2]!);
          if (range != null) {
            request.response.statusCode = HttpStatus.partialContent;
            request.response.headers.set(
              'Content-Range',
              'bytes $start-$end/${bytes.length}',
            );
          }
          request.response.contentLength = end - start + 1;
          if (request.method != 'HEAD') {
            request.response.add(bytes.sublist(start, end + 1));
          }
          await request.response.close();
        });
        final config = StreamPathConfigStore.forPath(
          p.join(dir.path, 'config.json'),
        );
        await config.save(
          StreamPathConfig(
            playerExecutable: mpv!,
            playerArgs: [
              '--no-config',
              '--vo=null',
              '--ao=null',
              '--pause=yes',
              '--prefetch-playlist=yes',
              '{url}',
            ],
            subtitleInjectionEnabled: true,
            externalAudioInjectionEnabled: true,
            autoSeasonTransitionEnabled: mode != 'legacy',
            implicitPlaylistWindowSize: 5,
          ),
        );
        const source = 'source-route-fixture';
        final resumeTarget = '$base/resume/E2.wav';
        final progress = await PlaybackProgressService.open(
          p.join(dir.path, 'progress.db'),
        );
        await progress.saveProgress(
          url: resumeTarget,
          positionMs: 2000,
          durationMs: 120000,
          profileId: source,
        );
        final cache = await VideoCacheService.open(
          dataDirectory: dir,
          resolveTransfer: (source, path, _) async => {
            'kind': 'http',
            'url': '$base/download/$path',
            'origin': base,
            'headers': <String, String>{},
            'identity': 'fixture-account',
            'progress': resumeTarget,
          },
        );
        final player = ExternalPlayerService(
          configStore: config,
          progressService: progress,
          watchLaterDir: Directory(p.join(dir.path, 'watch')),
        );
        final playbackRequests = <int>[];
        player.cachedVideoSource = (sourceId, path) async {
          expect(sourceId, source);
          return (await cache.lookup(
            sourceId,
            path,
            identity: 'fixture-account',
          ))?.prepared();
        };
        final localStart = mode != 'implicit-network';
        MediaEntry media(int episode, {bool deferred = false}) => MediaEntry(
          url: episode == 1 && localStart
              ? local.path
              : deferred
              ? 'streampath-video://entry/E$episode.wav'
              : '$base/play/E$episode.wav',
          progressTarget: episode == 1 && localStart || deferred
              ? '$base/play/E$episode.wav'
              : null,
          catalogPath: 'E$episode.wav',
          title: 'Episode $episode',
        );
        player.prepareVideoSource = (_, version) async {
          final number = int.parse(version.path[1]);
          playbackRequests.add(number);
          return (PreparedVideoItem(entry: media(number)), null);
        };
        final implicit = mode.startsWith('implicit');
        final plan = implicit
            ? ImplicitVideoPlan(
                items: [
                  for (var i = 1; i <= 5; i++)
                    VideoQueueItem(
                      versions: [
                        VideoQueueVersion(path: 'E$i.wav', name: 'E$i.wav'),
                      ],
                    ),
                ],
                index: 0,
                prepare: (v) async =>
                    PreparedVideoItem(entry: media(int.parse(v.path[1]))),
                activated: (_, _) async {},
              )
            : null;
        final cacheRoot = p.join(dir.path, 'video_cache');
        Future<VideoCacheFile> cacheFile(String name) async => VideoCacheFile({
          'id': name,
          'source': source,
          'path': name,
          'root': cacheRoot,
          'identity': 'fixture-account',
          'destination': p.join(
            cacheRoot,
            'StreamPathCache',
            'fixture-account',
            name,
          ),
          'strm': false,
          ...await cache.probe(source, name),
        });
        final file = await cacheFile('E2.wav');
        final subtitle = await cacheFile('E2.srt');
        final unfinished = await cacheFile('E3.wav');
        final target = file.destination;
        VideoCachePlan selection(
          VideoCacheFile main, {
          VideoCacheFile? subtitle,
        }) => VideoCachePlan(
          files: [main, ?subtitle],
          bundle: {
            'id': 'bundle-${main.id}',
            'source': source,
            'sourceKind': 'webdav',
            'identity': 'fixture-account',
            'path': main.path,
            'name': main.path,
            'kind': 'video',
            'main': main.id,
            'files': [main.id, ?subtitle?.id],
            'root': cacheRoot,
            'tree': p.dirname(target),
            'progress': resumeTarget,
            'fonts': <String>[],
            'audio': <String>[],
            'subtitle': subtitle?.id,
            'subtitleLanguage': 'exact',
            'directories': <String, Object>{},
          },
        );
        final completed = selection(file, subtitle: subtitle);
        final paused = selection(unfinished);
        await cache.enqueue([completed, paused]);
        await cache.pause(paused.id);
        final session = 'live-cache-$mode';
        MpvSessionController? controller;
        try {
          final launch = await player.launch(
            entries: [
              media(1),
              if (!implicit)
                for (var i = 2; i <= 5; i++)
                  media(i, deferred: mode == 'legacy-deferred'),
            ],
            sessionId: session,
            webDavSourceId: source,
            webDavSourceUrl: base,
            implicitPlan: plan,
          );
          final ipc = MpvSessionController(pipeName: launch.ipcPipeName!);
          controller = ipc;
          expect(await ipc.connect(), isTrue);
          await _waitForProperty(
            ipc,
            'duration',
            (value) => value is num && value > 9,
          );
          final listBefore = await _waitForProperty(
            ipc,
            'playlist',
            (value) => value is List && value.length == 5,
          );
          expect(cache.files[file.id]?.complete, isFalse);
          await cache.setPlaybackSuspended(false);
          await _waitUntil(() {
            final item = cache.files[file.id]!;
            expect(
              item.error,
              isNull,
              reason: 'Cache worker state: ${item.state}',
            );
            return cache.complete(completed.bundle);
          });
          requests.clear();
          expect(await ipc.getProperty('playlist'), listBefore);
          expect(await ipc.getProperty('stream-open-filename'), media(1).url);
          expect(await ipc.getProperty('pause'), isTrue);
          expect(await ipc.getProperty('prefetch-playlist'), isFalse);

          if (implicit) {
            // 让自然 EOF 选择已提前加入的下一项。
            await ipc.command(['seek', 9.8, 'absolute+exact']);
            await ipc.setProperty('pause', false);
          } else {
            await ipc.command(['playlist-next', 'force']);
          }
          await _waitForProperty(
            ipc,
            'stream-open-filename',
            (value) => value == target,
          );
          await _waitForProperty(
            ipc,
            'time-pos',
            (value) => value is num && value >= 1.9 && value < 5,
          );
          expect(requests, isNot(contains('E2.wav')));
          await _waitForProperty(
            ipc,
            'track-list',
            (value) =>
                value is List &&
                value.any((track) => (track as Map)['type'] == 'sub'),
          );
          expect(playbackRequests, isEmpty);
          expect(await ipc.getProperty('pid'), launch.process.pid);
          await _waitUntil(() => player.playbackFiles.contains(target));
          expect(await player.hasNetworkPlayback(), isFalse);

          await ipc.command(['playlist-next', 'force']);
          await _waitForProperty(
            ipc,
            'stream-open-filename',
            (value) => value == '$base/play/E3.wav',
          );
          await _waitForProperty(
            ipc,
            'duration',
            (value) => value is num && value > 9,
          );
          expect(requests, contains('E3.wav'));
          expect(cache.files[unfinished.id]?.complete, isFalse);
          expect(await player.hasNetworkPlayback(), isTrue);
          if (!implicit) {
            await File(target).delete();
            await ipc.command(['playlist-prev', 'force']);
            await _waitForProperty(
              ipc,
              'stream-open-filename',
              (value) => value == '$base/play/E2.wav',
            );
            await _waitForProperty(
              ipc,
              'duration',
              (value) => value is num && value > 9,
            );
            expect(requests, contains('E2.wav'));
            expect(await ipc.getProperty('playlist-count'), 5);
          }
        } finally {
          await controller?.dispose();
          await player.terminateSession(session);
          await cache.close();
          await progress.close();
          await server.close(force: true);
          await dir.delete(recursive: true);
        }
      },
      skip: mpv == null ? 'Set STREAMPATH_PATH_MPV' : false,
      timeout: const Timeout(Duration(minutes: 1)),
    );
  }

  for (final scenario in ['打开失败切源', '预取后停用', '全部失败']) {
    test(
      '自动同源续播保持 PID：$scenario',
      () async {
        final dir = await Directory.systemTemp.createTemp(
          'implicit_source_fallback_',
        );
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        final failedRequests = <String>[];
        server.listen((request) async {
          failedRequests.add(request.uri.path);
          // 缺失文件触发换源，传输中断则由独立的网络恢复策略处理。
          request.response.statusCode = HttpStatus.notFound;
          await request.response.close();
        });
        final media = File(p.join(dir.path, 'video.wav'));
        await media.writeAsBytes(_silentWave(seconds: 2));
        final config = StreamPathConfigStore.forPath(
          p.join(dir.path, 'config.json'),
        );
        await config.save(
          StreamPathConfig(
            playerExecutable: Platform.environment['STREAMPATH_PATH_MPV']!,
            playerArgs: [
              '--no-config',
              '--vo=null',
              '--ao=null',
              '--pause=yes',
              '--log-file=${p.join(dir.path, 'mpv.log')}',
              '{url}',
            ],
            subtitleInjectionEnabled: false,
            externalAudioInjectionEnabled: false,
            autoSeasonTransitionEnabled: false,
          ),
        );
        final active = <(int, String)>[];
        final preparedPaths = <String>[];
        final errors = <String>[];
        var disabled = false;
        final plan = ImplicitVideoPlan(
          index: 0,
          items: [
            const VideoQueueItem(
              versions: [
                VideoQueueVersion(path: 'B/0.wav', name: '0.wav', rootId: 2),
              ],
            ),
            for (var i = 1; i < 4; i++)
              VideoQueueItem(
                versions: [
                  VideoQueueVersion(
                    path: 'A/$i.wav',
                    name: '$i.wav',
                    rootId: 1,
                  ),
                  VideoQueueVersion(
                    path: 'B/$i.wav',
                    name: '$i.wav',
                    rootId: 2,
                  ),
                ],
              ),
          ],
          prepare: (version) async {
            preparedPaths.add(version.path);
            return PreparedVideoItem(
              entry: MediaEntry(
                url:
                    version.path == 'B/2.wav' ||
                        scenario == '全部失败' && version.path == 'A/2.wav'
                    ? 'http://${server.address.address}:${server.port}/${version.path}'
                    : media.path,
                catalogPath: version.path,
                title: version.path,
              ),
            );
          },
          isAvailable: (v) async => !disabled || v.rootId != 2,
          activated: (i, v) async => active.add((i, v.path)),
          failed: errors.add,
        );
        final service = ExternalPlayerService(
          configStore: config,
          watchLaterDir: Directory(p.join(dir.path, 'watch')),
        );
        const id = 'automatic-source-fallback';
        PlayerLaunchResult? launched;
        MpvSessionController? controller;
        Future<void> waitFor(Future<bool> Function() check) async {
          for (var i = 0; i < 200; i++) {
            if (await check()) return;
            await Future<void>.delayed(const Duration(milliseconds: 100));
          }
          fail(await File(p.join(dir.path, 'mpv.log')).readAsString());
        }

        try {
          launched = await service.launchLocal(
            entries: [
              MediaEntry(
                url: media.path,
                catalogPath: 'B/0.wav',
                title: 'B/0.wav',
              ),
            ],
            sourceId: 'local:fixture',
            sessionId: id,
            implicitPlan: plan,
          );
          controller = MpvSessionController(pipeName: launched.ipcPipeName!);
          expect(await controller.connect(), true);
          await waitFor(() async => active.contains((0, 'B/0.wav')));
          await controller.setProperty('pause', false);
          if (scenario == '预取后停用') {
            await waitFor(
              () async =>
                  active.contains((1, 'B/1.wav')) &&
                  plan.prepared.containsKey('B/2.wav') &&
                  await controller!.getProperty('playlist-count') == 2,
            );
            disabled = true;
          }
          if (scenario == '全部失败') {
            await waitFor(() async => errors.isNotEmpty);
            expect(active, [(0, 'B/0.wav'), (1, 'B/1.wav')]);
            expect(service.hasPendingVideo(id), true);
            expect(await controller.getProperty('pid'), launched.process.pid);
            expect(errors, hasLength(1));
            final count = failedRequests.length;
            await Future<void>.delayed(const Duration(seconds: 1));
            expect(failedRequests, hasLength(count));
            expect(failedRequests, contains('/A/2.wav'));
            expect(failedRequests, contains('/B/2.wav'));
            return;
          }
          await waitFor(() async => active.contains((3, 'A/3.wav')));
          expect(active, [
            (0, 'B/0.wav'),
            (1, 'B/1.wav'),
            (2, 'A/2.wav'),
            (3, 'A/3.wav'),
          ]);
          expect(await controller.getProperty('pid'), launched.process.pid);
          expect(await controller.getProperty('playlist-count'), 1);
          expect(failedRequests, scenario == '预取后停用' ? isEmpty : isNotEmpty);
          expect(preparedPaths, isNot(contains('A/1.wav')));
          expect(preparedPaths, isNot(contains('B/3.wav')));
          expect(errors, isEmpty);
          await waitFor(() async => !await service.isPlayerRunning(id));
        } finally {
          await controller?.dispose();
          if (launched != null) await service.terminateSession(id);
          await server.close(force: true);
          await dir.delete(recursive: true);
        }
      },
      skip: Platform.environment['STREAMPATH_PATH_MPV'] == null
          ? 'Set STREAMPATH_PATH_MPV'
          : false,
      timeout: const Timeout(Duration(minutes: 1)),
    );
  }

  test(
    '隐式队列在支持版本保持 PID，自动版本选择和 EOF 均隔离',
    () async {
      final builds = _fiveBuilds(testRoot!);
      for (final build in builds) {
        final dir = await Directory.systemTemp.createTemp('implicit_mpv_');
        final config = StreamPathConfigStore.forPath(
          p.join(dir.path, 'config.json'),
        );
        await config.save(
          StreamPathConfig(
            playerExecutable: build.executable.path,
            playerArgs: [
              '--no-config',
              '--vo=null',
              '--ao=null',
              '--pause=yes',
              '--log-file=${p.join(dir.path, 'mpv.log')}',
              '{url}',
            ],
            subtitleInjectionEnabled: true,
            externalAudioInjectionEnabled: true,
            autoSeasonTransitionEnabled: false,
          ),
        );
        final entries = <MediaEntry>[];
        final fontDirs = <String>[];
        for (var i = 0; i < 3; i++) {
          final file = File(p.join(dir.path, '$i.wav'));
          await file.writeAsBytes(_silentWave(seconds: 3));
          final subtitle = File(p.join(dir.path, '$i.srt'));
          await subtitle.writeAsString(
            '1\n00:00:00,000 --> 00:00:03,000\nEpisode $i\n',
          );
          final fontDir = await Directory(p.join(dir.path, 'font$i')).create();
          final font = File(r'C:\Windows\Fonts\arial.ttf');
          if (await font.exists()) {
            await font.copy(p.join(fontDir.path, 'arial.ttf'));
          }
          fontDirs.add(fontDir.path);
          final audio = File(p.join(dir.path, 'audio$i.wav'));
          await audio.writeAsBytes(_silentWave(seconds: 3));
          entries.add(
            MediaEntry(
              url: file.path,
              catalogPath: 'Show/$i.wav',
              title: 'Episode $i',
              subtitle: SubtitleItem(
                name: '$i.srt',
                url: subtitle.path,
                language: SubtitleLanguage.exact,
              ),
              externalAudioTracks: [
                ExternalAudioTrack(name: 'Audio $i', url: audio.path),
              ],
            ),
          );
        }
        final active = <int>[];
        final errors = <String>[];
        final progress = await PlaybackProgressService.open(
          p.join(dir.path, 'progress.db'),
        );
        final plan = ImplicitVideoPlan(
          index: 0,
          items: [
            for (var i = 0; i < 3; i++)
              VideoQueueItem(
                versions: [
                  VideoQueueVersion(path: 'Show/$i.wav', name: '$i.wav'),
                  if (i == 2)
                    const VideoQueueVersion(
                      path: 'Show/alt.wav',
                      name: 'alt.wav',
                    ),
                ],
              ),
          ],
          prepare: (v) async => PreparedVideoItem(
            entry: entries[int.parse(v.name[0])],
            localFontDirectory: fontDirs[int.parse(v.name[0])],
          ),
          failed: errors.add,
          activated: (i, v) async {
            active.add(i);
          },
        );
        final service = ExternalPlayerService(
          configStore: config,
          progressService: progress,
          watchLaterDir: Directory(p.join(dir.path, 'watch')),
        );
        final id =
            'implicit-${build.id}-${DateTime.now().microsecondsSinceEpoch}';
        PlayerLaunchResult? launched;
        MpvSessionController? controller;
        Future<void> waitFor(Future<bool> Function() check) async {
          for (var i = 0; i < 80; i++) {
            if (await check()) return;
            await Future<void>.delayed(const Duration(milliseconds: 100));
          }
          fail(
            '${build.id}: ${await File(p.join(dir.path, 'mpv.log')).readAsString()}',
          );
        }

        try {
          launched = await service.launch(
            entries: [entries.first],
            webDavSourceId: 'dav:test',
            webDavSourceUrl: 'http://fixture/dav',
            localFontDirectories: [fontDirs.first],
            sessionId: id,
            implicitPlan: plan,
          );
          controller = MpvSessionController(pipeName: launched.ipcPipeName!);
          expect(await controller.connect(), true);
          await waitFor(() async => active.contains(0));
          expect(await controller.getProperty('fullscreen'), true);
          await waitFor(
            () async => await controller!.getProperty('playlist-count') == 2,
          );
          await progress.saveProgress(
            url: entries[1].url,
            positionMs: 0,
            profileId: 'dav:test',
          );
          expect(
            (await progress.getResumeProgress(
              entries[1].url,
              profileId: 'dav:test',
            ))!.resumeSeconds,
            isNull,
          );
          await controller.setProperty('fullscreen', false);
          expect(await service.selectPlaylistEntry(id, 1), true);
          await controller.setProperty('pause', true);
          await waitFor(() async => active.contains(1));
          expect(await controller.getProperty('fullscreen'), false);
          expect(await controller.getProperty('pid'), launched.process.pid);
          expect(await controller.getProperty('media-title'), 'Episode 1');
          await waitFor(() async {
            final tracks = await controller!.getProperty('track-list') as List;
            return tracks.any((t) => t['type'] == 'sub') &&
                tracks.any(
                  (t) => t['type'] == 'audio' && t['external'] == true,
                );
          });
          final tracks = await controller.getProperty('track-list') as List;
          expect(tracks.where((t) => t['type'] == 'sub').length, 1);
          expect(
            tracks.where((t) => t['type'] == 'sub').single['external-filename'],
            endsWith('1.srt'),
          );
          expect(
            tracks
                .where((t) => t['type'] == 'audio' && t['external'] == true)
                .single['external-filename'],
            endsWith('audio1.wav'),
          );
          expect(await controller.getProperty('aid'), 1);
          final properties =
              await controller.getProperty('property-list') as List;
          if (properties.contains('sub-fonts-dir')) {
            final actualFonts = await controller.getProperty('sub-fonts-dir');
            if (actualFonts != fontDirs[1]) {
              // ignore: avoid_print
              print(
                'Font mismatch: ${jsonEncode({'fonts': actualFonts, 'path': await controller.getProperty('path'), 'playlist': await controller.getProperty('playlist'), 'time': await controller.getProperty('time-pos'), 'active': active})}',
              );
            }
            expect(actualFonts, fontDirs[1]);
          }

          final status = File(launched.statusFilePath!);
          await waitFor(() async => (await status.readAsLines()).first == '1');
          await controller.setProperty('pause', false);
          await waitFor(() async => active.contains(2));
          expect(await controller.getProperty('fullscreen'), false);
          expect(plan.selected[2]!.path, 'Show/2.wav');
          expect(await controller.getProperty('playlist-count'), 1);
          expect(await controller.getProperty('pid'), launched.process.pid);
          await waitFor(() async => !await service.isPlayerRunning(id));
          final journal = File(launched.progressFilePath!);
          final rows = (await journal.readAsLines())
              .map((l) => jsonDecode(l) as Map)
              .toList();
          expect(
            rows
                .where((r) => r['outcome'] == 'completed')
                .map((r) => r['playlist_pos']),
            [1, 2],
          );
          expect(
            rows
                .where((r) => r['outcome'] == 'completed')
                .map((r) => r['queue_generation']),
            rows
                .where(
                  (r) => r['outcome'] == 'loaded' && r['playlist_pos'] != 0,
                )
                .map((r) => r['queue_generation']),
          );
          expect((await status.readAsLines()).first, '-1');
          expect(errors, isEmpty);
          // ignore: avoid_print
          print('Implicit queue passed: ${build.id}');
        } catch (_) {
          final evidence = await Directory(
            p.join('build', 'implicit-window-failures', id),
          ).create(recursive: true);
          final log = File(p.join(dir.path, 'mpv.log'));
          if (await log.exists()) {
            await log.copy(p.join(evidence.path, 'mpv.log'));
          }
          if (launched != null) {
            for (final path in launched.artifactPaths) {
              final file = File(path);
              if (await file.exists()) {
                await file.copy(p.join(evidence.path, p.basename(path)));
              }
            }
          }
          // ignore: avoid_print
          print('Implicit queue evidence: ${evidence.path}');
          rethrow;
        } finally {
          await controller?.dispose();
          if (launched != null) await service.terminateSession(id);
          await progress.close();
          await dir.delete(recursive: true);
        }
      }
    },
    skip: testRoot == null ? 'Set STREAMPATH_MPV_TEST_ROOT' : false,
    timeout: const Timeout(Duration(minutes: 2)),
  );

  test(
    '真实 HTTP WebDAV 的 STRM、字幕、字体与外挂音轨逐集注入',
    () async {
      final dir = await Directory.systemTemp.createTemp('implicit_dav_');
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final origin = 'http://${server.address.address}:${server.port}';
      final requests = <String>[];
      final wrongAuth = <String>[];
      final payloads = <String, List<int>>{};
      for (var i = 1; i <= 2; i++) {
        payloads['/dav/S$i/E$i.strm'] = utf8.encode('$origin/media/E$i.mkv');
        final movie = File(p.join(dir.path, 'E$i.mkv'));
        final generated = await Process.run('ffmpeg', [
          '-hide_banner',
          '-loglevel',
          'error',
          '-f',
          'lavfi',
          '-i',
          'color=c=blue:size=160x90:rate=10',
          '-f',
          'lavfi',
          '-i',
          'anullsrc=r=8000:cl=mono',
          '-t',
          '4',
          '-c:v',
          'libx264',
          '-pix_fmt',
          'yuv420p',
          '-c:a',
          'pcm_s16le',
          '-threads',
          '1',
          movie.path,
        ]);
        expect(generated.exitCode, 0, reason: '${generated.stderr}');
        payloads['/media/E$i.mkv'] = await movie.readAsBytes();
        payloads['/dav/S$i/E$i.srt'] = utf8.encode(
          '1\n00:00:00,000 --> 00:00:03,000\nEpisode $i\n',
        );
        payloads['/dav/S$i/E$i.external.wav'] = _silentWave(seconds: 4);
        payloads['/dav/S$i/fonts/arial.ttf'] = await File(
          r'C:\Windows\Fonts\arial.ttf',
        ).readAsBytes();
      }
      server.listen((request) async {
        requests.add('${request.method} ${request.uri.path}');
        if (request.headers.value('authorization') !=
            'Basic ${base64Encode(utf8.encode('fixture:pass'))}') {
          if (request.headers.value('authorization') != null) {
            wrongAuth.add(request.uri.path);
          }
          request.response.headers.set(
            'WWW-Authenticate',
            'Basic realm="fixture"',
          );
          request.response.statusCode = 401;
          await request.response.close();
          return;
        }
        if (request.method == 'PROPFIND') {
          final path = request.uri.path.replaceAll(RegExp(r'/+$'), '');
          final children = <String, bool>{'$path/': true};
          if (path.endsWith('fonts')) {
            children['$path/arial.ttf'] = false;
          } else {
            final i = path.endsWith('1') ? 1 : 2;
            children.addAll({
              '$path/E$i.strm': false,
              '$path/E$i.srt': false,
              '$path/E$i.external.wav': false,
              '$path/fonts/': true,
            });
          }
          final xml = children.entries
              .map(
                (e) =>
                    '<d:response><d:href>${e.key}</d:href><d:propstat><d:prop><d:displayname>${p.posix.basename(e.key.replaceAll(RegExp(r"/+$"), ""))}</d:displayname><d:resourcetype>${e.value ? "<d:collection/>" : ""}</d:resourcetype><d:getcontentlength>${payloads[e.key]?.length ?? 0}</d:getcontentlength></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>',
              )
              .join();
          request.response
            ..statusCode = 207
            ..headers.contentType = ContentType(
              'application',
              'xml',
              charset: 'utf-8',
            )
            ..write('<d:multistatus xmlns:d="DAV:">$xml</d:multistatus>');
        } else {
          final bytes = payloads[request.uri.path];
          if (bytes == null) {
            request.response.statusCode = 404;
          } else {
            final range = request.headers.value('range');
            final start = range == null
                ? 0
                : int.parse(
                    RegExp(r'bytes=(\d+)').firstMatch(range)!.group(1)!,
                  );
            if (start >= bytes.length) {
              request.response.statusCode = 416;
            } else {
              if (range != null) {
                request.response
                  ..statusCode = 206
                  ..headers.set(
                    'Content-Range',
                    'bytes $start-${bytes.length - 1}/${bytes.length}',
                  );
              }
              request.response.headers
                ..set('Accept-Ranges', 'bytes')
                ..contentLength = bytes.length - start;
              request.response.add(bytes.sublist(start));
            }
          }
        }
        await request.response.close();
      });
      final config = StreamPathConfigStore.forPath(
        p.join(dir.path, 'config.json'),
      );
      await config.save(
        StreamPathConfig(
          playerExecutable: Platform.environment['STREAMPATH_PATH_MPV']!,
          playerArgs: [
            '--no-config',
            '--vo=null',
            '--ao=null',
            '--pause=yes',
            '--log-file=${p.join(dir.path, 'mpv.log')}',
            '{url}',
          ],
          externalAudioInjectionEnabled: true,
        ),
      );
      final dav = WebDAVService(
        client: WebDavClient(
          baseUrl: '$origin/dav',
          username: 'fixture',
          password: 'pass',
        ),
        profileId: 'dav:fixture',
      );
      final preparer = VideoEntryPreparer(
        source: WebDavMediaSourceAdapter(dav),
        config: config.current.toPlayerConfig(),
        subtitleMatcher: const SubtitleMatcher(),
        fontMatcher: const WebDavFontMatcher(),
        titles: {'S1/E1.strm': 'Episode 1', 'S2/E2.strm': 'Episode 2'},
      );
      final items = [
        for (var i = 1; i <= 2; i++)
          VideoQueueItem(
            versions: [
              VideoQueueVersion(path: 'S$i/E$i.strm', name: 'E$i.strm'),
            ],
          ),
      ];
      final first = await preparer.prepare(items.first.versions.single);
      expect(requests.where((r) => r.startsWith('GET /media')), isEmpty);
      expect(first.entry.url, '$origin/media/E1.mkv');
      expect(
        first.entry.externalAudioTracks.single.url,
        '$origin/dav/S1/E1.external.wav',
      );
      final active = <int>[];
      final plan = ImplicitVideoPlan(
        items: items,
        index: 0,
        prepare: preparer.prepare,
        activated: (i, v) async {
          active.add(i);
        },
      );
      final service = ExternalPlayerService(
        configStore: config,
        watchLaterDir: Directory(p.join(dir.path, 'watch')),
      );
      final id = 'dav-${DateTime.now().microsecondsSinceEpoch}';
      PlayerLaunchResult? launched;
      MpvSessionController? ipc;
      try {
        launched = await service.launch(
          entries: [first.entry],
          webDavSourceId: 'dav:fixture',
          webDavSourceUrl: '$origin/dav',
          username: 'fixture',
          password: 'pass',
          sessionId: id,
          implicitPlan: plan,
          webDavFontsByEntry: [first.remoteFonts],
          webDavFontLoader: dav.fetchFileBytes,
          webDavFontFileLoader: dav.downloadFile,
        );
        ipc = MpvSessionController(pipeName: launched.ipcPipeName!);
        expect(await ipc.connect(), true);
        await _waitForProperty(
          ipc,
          'track-list',
          (v) =>
              v is List &&
              v.any((t) => t['type'] == 'sub') &&
              v.any((t) => t['type'] == 'audio' && t['external'] == true),
        );
        expect(await service.selectPlaylistEntry(id, 1), true);
        await _waitForProperty(
          ipc,
          'track-list',
          (v) =>
              v is List &&
              v.any(
                (t) =>
                    t['type'] == 'sub' &&
                    (t['external-filename'] as String? ?? '').endsWith(
                      '/S2/E2.srt',
                    ),
              ),
        );
        final tracks = await ipc.getProperty('track-list') as List;
        expect(tracks.where((t) => t['type'] == 'sub'), hasLength(1));
        expect(
          tracks
              .where((t) => t['type'] == 'audio' && t['external'] == true)
              .single['external-filename'],
          endsWith('/S2/E2.external.wav'),
        );
        expect(await ipc.getProperty('width'), 160);
        expect(await ipc.getProperty('aid'), 1);
        expect(await ipc.getProperty('pid'), launched.process.pid);
        expect(await ipc.getProperty('playlist-count'), 1);
        expect(await ipc.getProperty('sub-fonts-dir'), contains('font'));
        expect(requests, contains('GET /dav/S2/fonts/arial.ttf'));
        expect(wrongAuth, isEmpty);
      } catch (error) {
        // ignore: avoid_print
        print('WebDAV requests: $requests; invalid-auth: $wrongAuth');
        final log = File(p.join(dir.path, 'mpv.log'));
        if (await log.exists()) {
          // ignore: avoid_print
          print(await log.readAsString());
        }
        rethrow;
      } finally {
        await ipc?.dispose();
        if (launched != null) await service.terminateSession(id);
        await server.close(force: true);
        await dir.delete(recursive: true);
      }
    },
    skip: Platform.environment['STREAMPATH_PATH_MPV'] == null
        ? 'Set STREAMPATH_PATH_MPV'
        : false,
  );

  test(
    '应用退出保留 MPV，本集 EOF 后等待，重启接管不自动起播',
    () async {
      final dir = await Directory.systemTemp.createTemp('implicit_restart_');
      final config = StreamPathConfigStore.forPath(
        p.join(dir.path, 'config.json'),
      );
      await config.save(
        StreamPathConfig(
          playerExecutable: Platform.environment['STREAMPATH_PATH_MPV']!,
          playerArgs: [
            '--no-config',
            '--vo=null',
            '--ao=null',
            '--pause=yes',
            '{url}',
          ],
          subtitleInjectionEnabled: false,
        ),
      );
      final entries = <MediaEntry>[];
      for (var i = 0; i < 2; i++) {
        final file = File(p.join(dir.path, '$i.wav'));
        await file.writeAsBytes(_silentWave(seconds: 1));
        entries.add(MediaEntry(url: file.path, catalogPath: 'Show/$i.wav'));
      }
      final items = [
        for (var i = 0; i < 2; i++)
          VideoQueueItem(
            versions: [VideoQueueVersion(path: 'Show/$i.wav', name: '$i.wav')],
          ),
      ];
      final active = <int>[];
      ImplicitVideoPlan plan() => ImplicitVideoPlan(
        items: items,
        index: 0,
        prepare: (v) async =>
            PreparedVideoItem(entry: entries[int.parse(v.name[0])]),
        activated: (i, v) async {
          active.add(i);
        },
      );
      final first = ExternalPlayerService(
        configStore: config,
        watchLaterDir: Directory(p.join(dir.path, 'watch')),
      );
      final second = ExternalPlayerService(
        configStore: config,
        watchLaterDir: Directory(p.join(dir.path, 'watch')),
      );
      final id = 'restart-${DateTime.now().microsecondsSinceEpoch}';
      PlayerLaunchResult? launched;
      MpvSessionController? ipc;
      try {
        launched = await first.launchLocal(
          entries: [entries.first],
          sourceId: 'local:test',
          sessionId: id,
          implicitPlan: plan(),
        );
        ipc = MpvSessionController(pipeName: launched.ipcPipeName!);
        expect(await ipc.connect(), true);
        await _waitForProperty(ipc, 'duration', (v) => v is num && v > 0);
        await _waitForProperty(ipc, 'playlist-count', (v) => v == 2);
        await first.stopImplicitPlaybackControl();
        expect(await ipc.getProperty('playlist-count'), 1);
        await ipc.setProperty('pause', false);
        await _waitForProperty(ipc, 'idle-active', (v) => v == true);
        await Future<void>.delayed(const Duration(milliseconds: 700));
        expect(await ipc.getProperty('pid'), launched.process.pid);
        expect(active, isNot(contains(1)));
        await second.restoreSession(
          sessionId: id,
          profileId: 'local:test',
          pid: launched.process.pid,
          executablePath: launched.processIdentity!.executablePath,
          creationTime: launched.processIdentity!.creationTime,
          ipcPipeName: launched.ipcPipeName,
          launchEpoch: launched.launchEpoch,
        );
        final restored = plan();
        restored.selected[0] = items[0].versions.single;
        await second.attachImplicitPlan(id, restored);
        expect(second.hasPendingVideo(id), true);
        await Future<void>.delayed(const Duration(milliseconds: 500));
        expect(await ipc.getProperty('idle-active'), true);
        await second.sendResume(id);
        await _waitForProperty(ipc, 'path', (v) => v == entries[1].url);
        expect(await ipc.getProperty('pid'), launched.process.pid);
        expect(await ipc.getProperty('playlist-count'), 1);
      } finally {
        await ipc?.dispose();
        if (launched != null) await second.terminateSession(id);
        await dir.delete(recursive: true);
      }
    },
    skip: Platform.environment['STREAMPATH_PATH_MPV'] == null
        ? 'Set STREAMPATH_PATH_MPV'
        : false,
  );

  test(
    '影视列表选择已有条目保持 MPV PID，标题与状态使用原通道',
    () async {
      final workspace = await Directory.systemTemp.createTemp(
        'film_mpv_select_',
      );
      final config = StreamPathConfigStore.forPath(
        p.join(workspace.path, 'config.json'),
      );
      await config.save(
        StreamPathConfig(
          playerExecutable: mpv!,
          playerArgs: [
            '--no-config',
            '--vo=null',
            '--ao=null',
            '--pause=yes',
            '{url}',
          ],
          autoSeasonTransitionEnabled: false,
          subtitleInjectionEnabled: false,
        ),
      );
      final service = ExternalPlayerService(
        configStore: config,
        watchLaterDir: Directory(p.join(workspace.path, 'watch_later')),
      );
      final entries = <MediaEntry>[];
      for (var i = 0; i < 2; i++) {
        final wave = File(p.join(workspace.path, '$i.wav'));
        await wave.writeAsBytes(_silentWave(seconds: 30));
        entries.add(
          MediaEntry(url: wave.path, title: 'TMDB 剧名 2023 S01E0${i + 1} 集名$i'),
        );
      }
      final sessionId = 'film-select-${DateTime.now().microsecondsSinceEpoch}';
      MpvSessionController? controller;
      PlayerLaunchResult? launched;
      try {
        launched = await service.launchLocal(
          entries: entries,
          sourceId: 'local:test',
          sessionId: sessionId,
        );
        controller = MpvSessionController(pipeName: launched.ipcPipeName!);
        expect(await controller.connect(), isTrue);
        for (var i = 0; i < 30; i++) {
          if (await controller.getProperty('media-title') ==
              entries.first.title) {
            break;
          }
          await Future<void>.delayed(const Duration(milliseconds: 100));
        }
        expect(
          await controller.getProperty('media-title'),
          entries.first.title,
        );
        expect(await service.selectPlaylistEntry(sessionId, 1), isTrue);
        for (var i = 0; i < 30; i++) {
          if (await controller.getProperty('media-title') ==
              entries.last.title) {
            break;
          }
          await Future<void>.delayed(const Duration(milliseconds: 100));
        }
        expect(await controller.getProperty('playlist-pos'), 1);
        expect(await controller.getProperty('media-title'), entries.last.title);
        expect(await controller.getProperty('pause'), isFalse);
        final lines = await File(launched.statusFilePath!).readAsLines();
        expect(lines.first, '1');
        expect(
          lines[1].replaceAll('\\', '/'),
          entries.last.url.replaceAll('\\', '/'),
        );
        expect(await service.isPlayerRunning(sessionId), isTrue);
        expect(await controller.getProperty('pid'), launched.process.pid);

        await controller.command(['playlist-move', 1, 0]);
        await controller.command(['playlist-play-index', 1]);
        await _waitForProperty(
          controller,
          'media-title',
          (v) => v == entries.first.title,
        );
        expect(await controller.getProperty('path'), entries.first.url);
      } finally {
        await controller?.dispose();
        if (launched != null) {
          final termination = await service.terminateSession(sessionId);
          expect(termination.isSafeToRelaunch, isTrue);
        }
        await workspace.delete(recursive: true);
      }
    },
    skip: mpv == null ? 'Set STREAMPATH_PATH_MPV' : false,
    timeout: const Timeout(Duration(seconds: 45)),
  );

  test(
    '实际 MPV 版本可加载状态脚本、命令通道、IPC 与进度日志',
    () async {
      final manifestBuilds = _manifestBuilds(testRoot!);
      expect(manifestBuilds, hasLength(4));
      expect(
        manifestBuilds.any(
          (build) => build.version.major == 0 && build.version.minor == 34,
        ),
        isTrue,
        reason: 'manifest 必须包含 MPV 0.34',
      );
      expect(
        manifestBuilds.any(
          (build) => build.version.major > 0 || build.version.minor >= 41,
        ),
        isTrue,
        reason: 'manifest 必须包含 MPV 0.41+',
      );
      final builds = _fiveBuilds(testRoot);
      expect(builds, hasLength(5));

      final workspace = Directory.systemTemp.createTempSync('sp_mpv_compat_');
      try {
        final media = File(p.join(workspace.path, 'silence.wav'));
        await media.writeAsBytes(_silentWave(seconds: 1), flush: true);

        for (var index = 0; index < builds.length; index++) {
          final build = builds[index];
          final executable = build.executable;

          final caseDir = Directory(p.join(workspace.path, 'case_$index'))
            ..createSync();
          final status = p.join(caseDir.path, 'current.txt');
          final command = p.join(caseDir.path, 'command.txt');
          final progress = p.join(caseDir.path, 'progress.jsonl');
          final script = await MpvScripts.ensureCurrent(
            status,
            command,
            caseDir,
            sessionId: 'compat_$index',
            progressFile: progress,
            launchEpoch: build.id,
            preferPlaylistTitles: true,
          );
          final pipe =
              r'\\.\pipe\streampath-compat-'
              '$pid-${DateTime.now().microsecondsSinceEpoch}-$index';
          final process = await Process.start(executable.path, [
            '--no-config',
            '--terminal=no',
            '--vo=null',
            '--ao=null',
            '--pause=yes',
            '--idle=no',
            '--keep-open=no',
            '--input-ipc-server=$pipe',
            '--script=$script',
            media.path,
          ]);
          final stderr = StringBuffer();
          process.stderr.transform(utf8.decoder).listen(stderr.write);
          process.stdout.drain<void>();
          final exitCodeFuture = _trackOwnedMpv(process);
          final controller = MpvSessionController(pipeName: pipe);

          try {
            expect(
              await controller.connect(timeout: const Duration(seconds: 10)),
              isTrue,
              reason: '${build.id} 未建立真实 named pipe',
            );
            expect(await controller.getProperty('mpv-version'), isNotNull);
            await controller.setProperty('cache', 'yes');
            await controller.setProperty('demuxer-seekable-cache', 'yes');
            await controller.setProperty('demuxer-max-bytes', 16777216);
            await controller.setProperty('cache-secs', 30.0);
            _expectYes(await controller.getProperty('cache'), build.id);
            _expectYes(
              await controller.getProperty('demuxer-seekable-cache'),
              build.id,
            );
            expect(
              (await controller.getProperty('demuxer-max-bytes') as num)
                  .toInt(),
              16777216,
              reason: build.id,
            );
            expect(
              (await controller.getProperty('cache-secs') as num).toDouble(),
              30.0,
              reason: build.id,
            );
            await _waitUntil(() => File(status).existsSync());
            await File(command).writeAsString('resume', flush: true);
            final exitCode = await exitCodeFuture.timeout(
              const Duration(seconds: 20),
            );
            expect(exitCode, 0, reason: '${build.id} 兼容测试失败：$stderr');
          } finally {
            await controller.dispose();
            if (!await _hasExited(exitCodeFuture)) {
              process.kill();
              await exitCodeFuture.timeout(
                const Duration(seconds: 5),
                onTimeout: () => -1,
              );
            }
          }

          final lines = (await File(status).readAsString()).split('\n');
          expect(
            lines.length,
            greaterThanOrEqualTo(18),
            reason: '${executable.path} 未写出十八行状态',
          );
          final records = await File(progress).readAsLines();
          expect(records, isNotEmpty);
          final last = jsonDecode(records.last) as Map<String, dynamic>;
          expect(last['epoch'], build.id);
          expect(last['outcome'], 'completed');
          expect(last['reason'], 'eof');
          // ignore: avoid_print
          print(
            'MPV_MATRIX pipe-properties id=${build.id} path=${executable.path} '
            'version=${build.versionHead} cache=yes seekable=yes '
            'maxBytes=16777216 cacheSecs=30',
          );
        }
      } finally {
        try {
          workspace.deleteSync(recursive: true);
        } on FileSystemException {
          // 测试进程退出后仍被杀毒软件短暂占用时交由系统临时目录回收。
        }
      }
    },
    skip: testRoot == null || testRoot.trim().isEmpty
        ? '设置 STREAMPATH_MPV_TEST_ROOT 后运行真实版本兼容测试'
        : false,
    timeout: const Timeout(Duration(minutes: 2)),
  );

  test(
    'URL 凭据可完成 Basic 认证且不会随跨来源重定向发送',
    () async {
      final executables = _manifestBuilds(
        testRoot!,
      ).map((build) => build.executable).toList(growable: false);
      expect(executables, hasLength(4));
      final media = _silentWave(seconds: 1);
      final expectedAuth = 'Basic ${base64Encode(utf8.encode('viewer:'))}';

      for (final executable in executables) {
        var originAuthenticated = false;
        String? destinationAuth;
        final destination = await HttpServer.bind(
          InternetAddress.loopbackIPv4,
          0,
        );
        destination.listen((request) async {
          destinationAuth = request.headers.value(
            HttpHeaders.authorizationHeader,
          );
          await request.drain<void>();
          request.response
            ..statusCode = HttpStatus.ok
            ..headers.contentType = ContentType('audio', 'wav')
            ..headers.contentLength = media.length
            ..add(media);
          await request.response.close();
        });

        final origin = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        origin.listen((request) async {
          await request.drain<void>();
          if (request.headers.value(HttpHeaders.authorizationHeader) !=
              expectedAuth) {
            request.response
              ..statusCode = HttpStatus.unauthorized
              ..headers.set(
                HttpHeaders.wwwAuthenticateHeader,
                'Basic realm="StreamPath test"',
              );
          } else {
            originAuthenticated = true;
            request.response
              ..statusCode = HttpStatus.found
              ..headers.set(
                HttpHeaders.locationHeader,
                'http://${destination.address.address}:'
                '${destination.port}/media.wav',
              );
          }
          await request.response.close();
        });

        try {
          final mediaUrl = Uri(
            scheme: 'http',
            userInfo: 'viewer:',
            host: origin.address.address,
            port: origin.port,
            path: '/media.wav',
          );
          final process = await Process.start(executable.path, [
            '--no-config',
            '--terminal=no',
            '--vo=null',
            '--ao=null',
            '--idle=no',
            '--keep-open=no',
            mediaUrl.toString(),
          ]);
          process.stdout.drain<void>();
          final stderrFuture = process.stderr.transform(utf8.decoder).join();
          final exitCodeFuture = _trackOwnedMpv(process);
          int exitCode;
          try {
            exitCode = await exitCodeFuture.timeout(
              const Duration(seconds: 20),
              onTimeout: () {
                process.kill();
                return -1;
              },
            );
          } finally {
            await _cleanupOwnedProcess(process, exitCodeFuture);
          }
          final stderr = await stderrFuture;
          expect(exitCode, 0, reason: '${executable.path}：$stderr');
          expect(originAuthenticated, isTrue, reason: executable.path);
          expect(destinationAuth, isNull, reason: executable.path);
        } finally {
          await origin.close(force: true);
          await destination.close(force: true);
        }
      }
    },
    skip: testRoot == null || testRoot.trim().isEmpty
        ? '设置 STREAMPATH_MPV_TEST_ROOT 后运行真实版本兼容测试'
        : false,
    timeout: const Timeout(Duration(minutes: 2)),
  );

  test(
    'ISO 参数保持自然退出且所有 MPV 版本阻断加载失败后的播放列表连跳',
    () async {
      final executables = _fiveExecutables(testRoot!);
      expect(executables, hasLength(5));
      final workspace = Directory.systemTemp.createTempSync('sp_iso_mpv_exit_');
      try {
        final media = File(p.join(workspace.path, 'silence.wav'));
        await media.writeAsBytes(_silentWave(seconds: 1), flush: true);
        final playlist = File(p.join(workspace.path, 'iso-playlist.m3u8'));
        await playlist.writeAsString(
          '#EXTM3U\n${media.path}\n${media.path}\n',
          flush: true,
        );
        final failurePlaylist = File(
          p.join(workspace.path, 'iso-failure-playlist.m3u8'),
        );
        await failurePlaylist.writeAsString(
          '#EXTM3U\n${p.join(workspace.path, 'missing-1.m2ts')}\n'
          '${p.join(workspace.path, 'missing-2.m2ts')}\n'
          '${p.join(workspace.path, 'missing-3.m2ts')}\n',
          flush: true,
        );
        final failureEvents = File(
          p.join(workspace.path, 'iso-failure-events.jsonl'),
        );
        final script = File(p.join(workspace.path, 'iso-progress.lua'));
        await script.writeAsString('''
local utils = require "mp.utils"
local LOG = ${jsonEncode(failureEvents.path)}
mp.register_event("end-file", function(event)
    local reason = event and event["reason"] or "unknown"
    if reason ~= "error" then return end
    mp.commandv("stop")
    local ok, line = pcall(utils.format_json, {reason = reason})
    if not ok or line == nil then return end
    local file = io.open(LOG, "a")
    if not file then return end
    file:write(line .. "\\n")
    file:flush()
    file:close()
end)
''', flush: true);
        final configDirectory = Directory(p.join(workspace.path, 'mpv-home'))
          ..createSync();
        await File(
          p.join(configDirectory.path, 'mpv.conf'),
        ).writeAsString('idle=yes\nkeep-open=yes\n', flush: true);

        for (final executable in executables) {
          final args = IsoPlaybackService.buildMpvArgs(
            config: PlayerConfig(
              name: 'MPV',
              executable: executable.path,
              args: const [
                '--terminal=no',
                '--vo=null',
                '--ao=null',
                '--idle=yes',
                '--keep-open=yes',
              ],
            ),
            title: 'ISO exit compatibility',
            playlistPath: playlist.path,
            playlistStart: 0,
            progressScriptPath: script.path,
          );
          final process = await Process.start(
            executable.path,
            args,
            environment: {'MPV_HOME': configDirectory.path},
          );
          process.stdout.drain<void>();
          final stderrFuture = process.stderr.transform(utf8.decoder).join();
          final exitCodeFuture = _trackOwnedMpv(process);
          int exitCode;
          try {
            exitCode = await exitCodeFuture.timeout(
              const Duration(seconds: 20),
              onTimeout: () {
                process.kill();
                return -1;
              },
            );
          } finally {
            await _cleanupOwnedProcess(process, exitCodeFuture);
          }
          expect(
            exitCode,
            0,
            reason: '${executable.path}：${await stderrFuture}',
          );

          if (await failureEvents.exists()) await failureEvents.delete();
          final failureArgs = IsoPlaybackService.buildMpvArgs(
            config: PlayerConfig(
              name: 'MPV',
              executable: executable.path,
              args: const ['--terminal=no', '--vo=null', '--ao=null'],
            ),
            title: 'ISO failure cascade compatibility',
            playlistPath: failurePlaylist.path,
            playlistStart: 0,
            progressScriptPath: script.path,
          );
          final failureProcess = await Process.start(
            executable.path,
            failureArgs,
            environment: {'MPV_HOME': configDirectory.path},
          );
          failureProcess.stdout.drain<void>();
          final failureStderr = failureProcess.stderr
              .transform(utf8.decoder)
              .join();
          final failureExitFuture = _trackOwnedMpv(failureProcess);
          int failureExitCode;
          try {
            failureExitCode = await failureExitFuture.timeout(
              const Duration(seconds: 20),
              onTimeout: () {
                failureProcess.kill();
                return -1;
              },
            );
          } finally {
            await _cleanupOwnedProcess(failureProcess, failureExitFuture);
          }
          final records = await failureEvents.readAsLines();
          expect(
            failureExitCode,
            greaterThanOrEqualTo(0),
            reason: '${executable.path}：${await failureStderr}',
          );
          expect(
            records,
            hasLength(1),
            reason: '${executable.path} 仍在一次加载失败后继续跳过播放列表',
          );
        }
      } finally {
        await workspace.delete(recursive: true);
      }
    },
    skip: testRoot == null || testRoot.trim().isEmpty
        ? '设置 STREAMPATH_MPV_TEST_ROOT 后运行真实版本兼容测试'
        : false,
    timeout: const Timeout(Duration(minutes: 2)),
  );

  test(
    '固定 MPV 版本可加载无封面音频的动态 ASS 歌词',
    () async {
      final builds = _fiveBuilds(testRoot!);
      expect(builds, hasLength(5));
      final workspace = Directory.systemTemp.createTempSync('sp_ass_compat_');
      try {
        final audio = File(p.join(workspace.path, 'song.wav'));
        final lyrics = File(p.join(workspace.path, 'song.ass'));
        await audio.writeAsBytes(_silentWave(seconds: 2), flush: true);
        final ass = const AudioLyricsAssRenderer().render(
          '[00:00.00]<00:00.00>你<00:00.40>好<00:00.80>\n'
          '[00:00.00]ni hao\n[00:00.00]Hello\n[00:01.20]Next',
        );
        expect(ass, isNotNull);
        await lyrics.writeAsString(ass!, flush: true);
        for (var index = 0; index < builds.length; index++) {
          final build = builds[index];
          final caseDir = Directory(p.join(workspace.path, 'case_$index'))
            ..createSync();
          final entries = [
            AudioMediaEntry(
              url: audio.path,
              title: 'Song',
              lyrics: AudioCompanionFile(name: 'song.lrc', url: lyrics.path),
            ),
          ];
          final playlist = await AudioMpvScripts.ensurePlaylistM3u8(
            entries,
            (value) => value,
            caseDir,
            sessionId: 'ass_$index',
          );
          final companions = await AudioMpvScripts.ensureCompanions(
            entries,
            (value) => value,
            caseDir,
            sessionId: 'ass_$index',
            lyricsInjectionEnabled: true,
            lyricsAutoSelectEnabled: true,
          );
          final process = await Process.start(build.executable.path, [
            '--no-config',
            '--terminal=yes',
            '--msg-level=all=v',
            '--vo=null',
            '--ao=null',
            '--idle=no',
            '--keep-open=no',
            '--force-window=yes',
            '--sub-auto=no',
            '--script=$companions',
            '--playlist=$playlist',
          ]);
          final stdout = process.stdout.transform(utf8.decoder).join();
          final stderr = process.stderr.transform(utf8.decoder).join();
          final exitCodeFuture = _trackOwnedMpv(process);
          int exitCode;
          try {
            exitCode = await exitCodeFuture.timeout(
              const Duration(seconds: 25),
              onTimeout: () {
                process.kill();
                return -1;
              },
            );
          } finally {
            await _cleanupOwnedProcess(process, exitCodeFuture);
          }
          final output = '${await stdout}\n${await stderr}';
          expect(exitCode, 0, reason: '${build.executable.path}: $output');
          expect(
            output,
            contains('song.ass'),
            reason: '${build.executable.path} did not load ASS lyrics',
          );
          expect(output, isNot(contains('Failed to open song.ass')));
        }
      } finally {
        try {
          workspace.deleteSync(recursive: true);
        } on FileSystemException {
          /* 临时文件被 MPV 短暂占用时由系统回收。 */
        }
      }
    },
    skip: testRoot == null || testRoot.trim().isEmpty
        ? '设置 STREAMPATH_MPV_TEST_ROOT 后运行真实版本兼容测试'
        : false,
    timeout: const Timeout(Duration(minutes: 3)),
  );

  test(
    '五个 MPV 实体覆盖音频列表、TS、字幕、watch_later、file_error 与 idle',
    () async {
      final executables = _fiveExecutables(testRoot!);
      expect(executables, hasLength(5));
      final versionHeads = executables.map(_mpvVersionHead).toSet();
      expect(versionHeads, hasLength(5), reason: '五个测试程序必须来自不同 MPV 构建');
      final workspace = Directory.systemTemp.createTempSync(
        'sp_audio_mpv_compat_',
      );
      final audio = _silentWave(seconds: 1);
      final cover = base64Decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=',
      );
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((request) async {
        final name = request.uri.pathSegments.last;
        final List<int> bytes;
        final ContentType contentType;
        if (name.endsWith('.wav')) {
          bytes = audio;
          contentType = ContentType('audio', 'wav');
        } else if (name.endsWith('.lrc')) {
          bytes = utf8.encode('[00:00.00]StreamPath 跨版本歌词\n');
          contentType = ContentType.text;
        } else {
          bytes = cover;
          contentType = ContentType('image', 'png');
        }
        await request.drain<void>();
        request.response
          ..statusCode = HttpStatus.ok
          ..headers.contentType = contentType
          ..headers.contentLength = bytes.length
          ..add(bytes);
        await request.response.close();
      });

      try {
        final origin = 'http://${server.address.address}:${server.port}';
        final client = WebDavClient(baseUrl: origin);
        for (var index = 0; index < executables.length; index++) {
          final executable = executables[index];
          final caseDir = Directory(p.join(workspace.path, 'case_$index'))
            ..createSync();
          final entries = List.generate(
            2,
            (track) => AudioMediaEntry(
              url: '$origin/song$track.wav',
              title: '曲目 ${track + 1}',
              lyrics: AudioCompanionFile(
                name: 'song$track.lrc',
                url: '$origin/song$track.lrc',
              ),
              coverArt: AudioCompanionFile(
                name: 'song$track.png',
                url: '$origin/song$track.png',
              ),
            ),
          );
          final localized = await const AudioLyricsLocalizer().localize(
            entries: entries,
            base: caseDir,
            sessionId: 'audio_compat_$index',
            loader: (url, {required maxBytes, required timeout}) =>
                client.getFileBytes(url, maxBytes: maxBytes, timeout: timeout),
          );
          expect(localized.sessionFiles, hasLength(2));

          final playlist = await AudioMpvScripts.ensurePlaylistM3u8(
            entries,
            (value) => value,
            caseDir,
            sessionId: 'audio_compat_$index',
          );
          final companions = await AudioMpvScripts.ensureCompanions(
            localized.entries,
            (value) => value,
            caseDir,
            sessionId: 'audio_compat_$index',
            lyricsInjectionEnabled: true,
            lyricsAutoSelectEnabled: true,
          );
          final companionText = await File(companions).readAsString();
          expect(companionText, isNot(contains('$origin/song0.lrc')));
          expect(companionText, contains('$origin/song0.png'));

          final status = p.join(caseDir.path, 'current.txt');
          final command = p.join(caseDir.path, 'command.txt');
          final progress = p.join(caseDir.path, 'progress.jsonl');
          final current = await AudioMpvScripts.ensureCurrent(
            status,
            command,
            progress,
            caseDir,
            sessionId: 'audio_compat_$index',
            launchEpoch: 'audio_compat_$index',
          );
          final process = await Process.start(executable.path, [
            '--no-config',
            '--terminal=no',
            '--vo=null',
            '--ao=null',
            '--idle=no',
            '--keep-open=no',
            '--audio-display=embedded-first',
            '--cover-art-auto=no',
            '--sub-auto=no',
            '--script=$companions',
            '--script=$current',
            '--playlist=$playlist',
          ]);
          process.stdout.drain<void>();
          final stderrFuture = process.stderr.transform(utf8.decoder).join();
          final exitCodeFuture = _trackOwnedMpv(process);
          int exitCode;
          try {
            exitCode = await exitCodeFuture.timeout(
              const Duration(seconds: 25),
              onTimeout: () {
                process.kill();
                return -1;
              },
            );
          } finally {
            await _cleanupOwnedProcess(process, exitCodeFuture);
          }
          final stderr = await stderrFuture;
          expect(exitCode, 0, reason: '${executable.path}：$stderr');
          final records = await File(progress).readAsLines();
          final completed = records
              .map((line) => jsonDecode(line) as Map<String, dynamic>)
              .where((record) => record['outcome'] == 'completed')
              .toList();
          expect(
            completed,
            hasLength(2),
            reason: '${executable.path} 未自然播放完整音频列表：$stderr',
          );
          expect(completed.last['playlist_pos'], 1);
          expect(completed.last['epoch'], 'audio_compat_$index');
          // ignore: avoid_print
          print(
            'MPV_MATRIX audio path=${executable.path} '
            'version=${_mpvVersionHead(executable)} completed=2 lrc=local cover=remote',
          );
        }
        await _verifyEntityMatrix(
          builds: _fiveBuilds(testRoot),
          workspace: Directory(p.join(workspace.path, 'entity_matrix'))
            ..createSync(),
        );
        await _assertNoOwnedMpvProcesses();
      } finally {
        await server.close(force: true);
        try {
          workspace.deleteSync(recursive: true);
        } on FileSystemException {
          // MPV 退出后仍被安全软件短暂占用时交由系统临时目录回收。
        }
      }
    },
    skip: testRoot == null || testRoot.trim().isEmpty
        ? '设置 STREAMPATH_MPV_TEST_ROOT 后运行真实版本兼容测试'
        : false,
    timeout: const Timeout(Duration(minutes: 5)),
  );
}

class _MpvVersion {
  const _MpvVersion(this.major, this.minor, this.patch);

  final int major;
  final int minor;
  final int patch;
}

class _MpvBuild {
  const _MpvBuild({
    required this.id,
    required this.executable,
    required this.versionHead,
    required this.version,
  });

  final String id;
  final File executable;
  final String versionHead;
  final _MpvVersion version;
}

List<_MpvBuild> _manifestBuilds(String root) {
  final manifest = File(
    p.join(Directory.current.path, 'test', 'mpv_compatibility_manifest.json'),
  );
  expect(manifest.existsSync(), isTrue, reason: '缺少 MPV 兼容性 manifest');
  final decoded =
      jsonDecode(manifest.readAsStringSync()) as Map<String, dynamic>;
  final rows = decoded['builds'] as List<dynamic>?;
  expect(rows, isNotNull);
  final builds = <_MpvBuild>[];
  for (final raw in rows!) {
    final row = raw as Map<String, dynamic>;
    final id = row['id'] as String;
    final relativePath = row['relativePath'] as String;
    final executable = File(
      p.normalize(p.join(root, relativePath.replaceAll('/', p.separator))),
    );
    expect(
      executable.existsSync(),
      isTrue,
      reason: '$id 文件不存在：${executable.path}',
    );
    final versionHead = _mpvVersionHead(executable);
    final pattern = RegExp(row['versionPattern'] as String);
    expect(versionHead, matches(pattern), reason: '$id 版本漂移：$versionHead');
    builds.add(
      _MpvBuild(
        id: id,
        executable: executable,
        versionHead: versionHead,
        version: _parseMpvVersion(versionHead),
      ),
    );
  }
  return builds;
}

List<_MpvBuild> _fiveBuilds(String root) {
  final builds = _manifestBuilds(root);
  final configured = Platform.environment['STREAMPATH_PATH_MPV'];
  final pathMpv = configured != null && configured.trim().isNotEmpty
      ? configured.trim()
      : _findPathMpv();
  if (pathMpv != null && File(pathMpv).existsSync()) {
    final executable = File(pathMpv);
    final head = _mpvVersionHead(executable);
    builds.add(
      _MpvBuild(
        id: 'system-path-mpv',
        executable: executable,
        versionHead: head,
        version: _parseMpvVersion(head),
      ),
    );
  }
  final unique = <String, _MpvBuild>{};
  for (final build in builds) {
    unique[p.normalize(build.executable.absolute.path).toLowerCase()] = build;
  }
  return unique.values.toList(growable: false);
}

List<File> _fiveExecutables(String root) =>
    _fiveBuilds(root).map((build) => build.executable).toList(growable: false);

_MpvVersion _parseMpvVersion(String head) {
  final match = RegExp(r'^mpv v?(\d+)\.(\d+)\.(\d+)').firstMatch(head);
  if (match == null) throw FormatException('无法解析 MPV 版本：$head');
  return _MpvVersion(
    int.parse(match.group(1)!),
    int.parse(match.group(2)!),
    int.parse(match.group(3)!),
  );
}

Future<void> _verifyEntityMatrix({
  required List<_MpvBuild> builds,
  required Directory workspace,
}) async {
  expect(builds, hasLength(5));
  final wave = File(p.join(workspace.path, 'four-seconds.wav'));
  await wave.writeAsBytes(_silentWave(seconds: 4), flush: true);
  final shortWave = File(p.join(workspace.path, 'one-second.wav'));
  await shortWave.writeAsBytes(_silentWave(seconds: 1), flush: true);
  final transportStream = File(p.join(workspace.path, 'sample.ts'));
  await _generateTransportStream(transportStream);
  final subtitle = File(p.join(workspace.path, 'sample.srt'));
  await subtitle.writeAsString(
    '1\r\n00:00:00,000 --> 00:00:03,000\r\nStreamPath subtitle\r\n',
    flush: true,
  );

  for (var index = 0; index < builds.length; index++) {
    final build = builds[index];
    final caseDir = Directory(p.join(workspace.path, 'entity_$index'))
      ..createSync();
    await _verifyTransportStream(
      build: build,
      media: transportStream,
      caseDir: Directory(p.join(caseDir.path, 'ts'))..createSync(),
    );
    await _verifySubtitleInjection(
      build: build,
      media: transportStream,
      subtitle: subtitle,
      caseDir: Directory(p.join(caseDir.path, 'subtitle'))..createSync(),
    );
    await _verifyWatchLater(
      build: build,
      media: wave,
      caseDir: Directory(p.join(caseDir.path, 'watch_later'))..createSync(),
    );
    await _verifyFileError(
      build: build,
      caseDir: Directory(p.join(caseDir.path, 'file_error'))..createSync(),
    );
    await _verifyIdleLifecycle(
      build: build,
      media: shortWave,
      caseDir: Directory(p.join(caseDir.path, 'idle'))..createSync(),
    );
  }
  await _verifyServiceIdleLifecycle(build: builds.last, workspace: workspace);
}

/// 以应用服务而非裸 IPC 验证 idle=yes 的自然完成生命周期。
/// 最后一项只有 250ms，短于服务 tracker 的健康探活周期，必须依靠
/// 持久化 idle 标记和退出同步收敛，不能只等 UI 轮询恰好命中。
Future<void> _verifyServiceIdleLifecycle({
  required _MpvBuild build,
  required Directory workspace,
}) async {
  final caseDir = Directory(p.join(workspace.path, 'service_idle'))
    ..createSync();
  final first = File(p.join(caseDir.path, 'service-first.wav'))
    ..writeAsBytesSync(_silentWave(seconds: 2), flush: true);
  final last = File(p.join(caseDir.path, 'service-last.wav'))
    ..writeAsBytesSync(_silentWaveWithMilliseconds(250), flush: true);
  final configStore = StreamPathConfigStore.forPath(
    p.join(caseDir.path, 'config.json'),
  );
  await configStore.save(
    StreamPathConfig.fromParts(
      PlayerConfig(
        name: 'mpv',
        executable: build.executable.path,
        args: const [
          '--no-config',
          '--terminal=no',
          '--vo=null',
          '--ao=null',
          '--idle=yes',
          '--keep-open=no',
          '{url}',
        ],
        subtitleInjectionEnabled: false,
        subtitleAutoSelectEnabled: false,
        autoSeasonTransitionEnabled: false,
        resumeEnabled: false,
      ),
      const ConnectionConfig(baseUrl: 'http://127.0.0.1/dav'),
    ),
  );
  final service = ExternalPlayerService(
    configStore: configStore,
    watchLaterDir: Directory(p.join(caseDir.path, 'watch-later')),
  );
  final sessionId = 'service-idle-${build.id}';
  try {
    final launch = await service.launch(
      sessionId: sessionId,
      entries: [
        MediaEntry(url: first.path, title: '服务第一项'),
        MediaEntry(url: last.path, title: '服务短末项'),
      ],
    );
    final deadline = DateTime.now().add(const Duration(seconds: 25));
    while (DateTime.now().isBefore(deadline) &&
        await service.isPlayerRunning(sessionId)) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    expect(
      await service.isPlayerRunning(sessionId),
      isFalse,
      reason: '${build.id} 服务级 idle 生命周期未收敛',
    );
    await service.waitForExitSync(sessionId);
    await _waitForPidExit(launch.process.pid, '${build.id} service idle');

    final statusLines = File(launch.statusFilePath!).readAsLinesSync();
    expect(statusLines, ['-1', '1', launch.launchEpoch]);
    final records = File(launch.progressFilePath!)
        .readAsLinesSync()
        .where((line) => line.trim().isNotEmpty)
        .map((line) => jsonDecode(line) as Map<String, dynamic>)
        .where((record) => record['outcome'] == 'completed')
        .toList();
    expect(records, isNotEmpty, reason: '${build.id} 服务级 idle 未写完成日志');
    expect(records.last['playlist_pos'], 1);
    expect(records.last['epoch'], launch.launchEpoch);
    // ignore: avoid_print
    print(
      'MPV_MATRIX service-idle id=${build.id} '
      'lastPlaylistPos=${records.last['playlist_pos']} pidExited=true',
    );
  } finally {
    await service.terminateSession(sessionId);
  }
}

Future<void> _generateTransportStream(File output) async {
  final result = Process.runSync('where.exe', ['ffmpeg.exe']);
  expect(result.exitCode, 0, reason: '真实 TS 验收需要 ffmpeg.exe');
  final executable = result.stdout
      .toString()
      .split(RegExp(r'\r?\n'))
      .map((line) => line.trim())
      .firstWhere((line) => line.isNotEmpty);
  final generated = await Process.run(executable, [
    '-hide_banner',
    '-loglevel',
    'error',
    '-y',
    '-f',
    'lavfi',
    '-i',
    'testsrc=size=64x64:rate=10:duration=1',
    '-f',
    'lavfi',
    '-i',
    'sine=frequency=440:sample_rate=44100:duration=1',
    '-c:v',
    'mpeg2video',
    '-pix_fmt',
    'yuv420p',
    '-c:a',
    'mp2',
    '-shortest',
    '-f',
    'mpegts',
    output.path,
  ]);
  expect(generated.exitCode, 0, reason: 'ffmpeg 生成 TS 失败：${generated.stderr}');
  expect(output.lengthSync(), greaterThan(0));
}

Future<void> _verifyTransportStream({
  required _MpvBuild build,
  required File media,
  required Directory caseDir,
}) async {
  final epoch = 'ts-${build.id}';
  final status = p.join(caseDir.path, 'status.txt');
  final command = p.join(caseDir.path, 'command.txt');
  final progress = p.join(caseDir.path, 'progress.jsonl');
  final script = await MpvScripts.ensureCurrent(
    status,
    command,
    caseDir,
    sessionId: epoch,
    progressFile: progress,
    launchEpoch: epoch,
  );
  final pipe = _uniquePipe(build.id, 'ts');
  final process = await Process.start(build.executable.path, [
    '--no-config',
    '--terminal=no',
    '--vo=null',
    '--ao=null',
    '--pause=yes',
    '--idle=no',
    '--keep-open=no',
    '--rebase-start-time=yes',
    '--input-ipc-server=$pipe',
    '--script=$script',
    media.path,
  ]);
  process.stdout.drain<void>();
  final stderrFuture = process.stderr.transform(utf8.decoder).join();
  final exitFuture = _trackOwnedMpv(process);
  final controller = MpvSessionController(pipeName: pipe);
  var exitCode = -1;
  try {
    expect(
      await controller.connect(timeout: const Duration(seconds: 10)),
      isTrue,
      reason: '${build.id} TS named pipe 未建立',
    );
    final duration = await _waitForProperty(
      controller,
      'duration',
      (value) => value is num && value > 0,
    );
    expect(duration, isA<num>(), reason: build.id);
    expect(
      (await controller.getProperty('path')).toString().toLowerCase(),
      endsWith('.ts'),
      reason: build.id,
    );
    await controller.setProperty('pause', false);
    exitCode = await _awaitOwnedExit(process, exitFuture, '${build.id} TS');
  } finally {
    await controller.dispose();
    await _cleanupOwnedProcess(process, exitFuture);
  }
  final stderr = await stderrFuture;
  expect(exitCode, 0, reason: '${build.id} TS 播放失败：$stderr');
  final records = await File(progress).readAsLines();
  final completed = records
      .map((line) => jsonDecode(line) as Map<String, dynamic>)
      .where((record) => record['outcome'] == 'completed')
      .toList();
  expect(completed, hasLength(1), reason: '${build.id} TS 未记录完整 EOF');
  expect(completed.single['epoch'], epoch);
  // ignore: avoid_print
  print('MPV_MATRIX ts id=${build.id} result=eof rebase=yes');
}

Future<void> _verifySubtitleInjection({
  required _MpvBuild build,
  required File media,
  required File subtitle,
  required Directory caseDir,
}) async {
  final script = await MpvScripts.ensureSingleSubtitle(
    SubtitleItem(
      name: p.basename(subtitle.path),
      url: subtitle.path,
      language: SubtitleLanguage.exact,
    ),
    (value) => value,
    caseDir,
    autoSelect: true,
    sessionId: 'subtitle-${build.id}',
  );
  final pipe = _uniquePipe(build.id, 'subtitle');
  final process = await Process.start(build.executable.path, [
    '--no-config',
    '--terminal=no',
    '--vo=null',
    '--ao=null',
    '--pause=yes',
    '--idle=yes',
    '--keep-open=no',
    '--sub-auto=no',
    '--input-ipc-server=$pipe',
    '--script=$script',
    media.path,
  ]);
  process.stdout.drain<void>();
  final stderrFuture = process.stderr.transform(utf8.decoder).join();
  final exitFuture = _trackOwnedMpv(process);
  final controller = MpvSessionController(pipeName: pipe);
  try {
    expect(
      await controller.connect(timeout: const Duration(seconds: 10)),
      isTrue,
      reason: '${build.id} 字幕 named pipe 未建立',
    );
    final trackList = await _waitForProperty(
      controller,
      'track-list',
      (value) =>
          value is List &&
          value.any((track) => track is Map && track['type'] == 'sub'),
    );
    expect(
      (trackList as List).any(
        (track) => track is Map && track['type'] == 'sub',
      ),
      isTrue,
      reason: '${build.id} 未通过 Lua sub-add 注入外挂字幕',
    );
    await controller.command(['quit']);
    expect(
      await _awaitOwnedExit(process, exitFuture, '${build.id} 字幕'),
      0,
      reason: '${build.id} 字幕场景失败：${await stderrFuture}',
    );
    // ignore: avoid_print
    print('MPV_MATRIX subtitle id=${build.id} result=sub-add-track');
  } finally {
    await controller.dispose();
    await _cleanupOwnedProcess(process, exitFuture);
  }
}

Future<void> _verifyWatchLater({
  required _MpvBuild build,
  required File media,
  required Directory caseDir,
}) async {
  final recordsDir = Directory(p.join(caseDir.path, 'records'))..createSync();
  final pipe = _uniquePipe(build.id, 'watch-later');
  final process = await Process.start(build.executable.path, [
    '--no-config',
    '--terminal=no',
    '--vo=null',
    '--ao=null',
    '--pause=yes',
    '--idle=yes',
    '--keep-open=no',
    '--no-resume-playback',
    '--save-position-on-quit',
    '--watch-later-directory=${recordsDir.path}',
    '--input-ipc-server=$pipe',
    media.path,
  ]);
  process.stdout.drain<void>();
  final stderrFuture = process.stderr.transform(utf8.decoder).join();
  final exitFuture = _trackOwnedMpv(process);
  final controller = MpvSessionController(pipeName: pipe);
  try {
    expect(
      await controller.connect(timeout: const Duration(seconds: 10)),
      isTrue,
      reason: '${build.id} watch_later named pipe 未建立',
    );
    await _waitForProperty(
      controller,
      'duration',
      (value) => value is num && value >= 3,
    );
    await controller.setProperty('time-pos', 1.25);
    await _waitForProperty(
      controller,
      'time-pos',
      (value) => value is num && value >= 1,
    );
    await controller.command(['quit-watch-later']);
    expect(
      await _awaitOwnedExit(process, exitFuture, '${build.id} watch_later'),
      0,
      reason: '${build.id} watch_later 退出失败：${await stderrFuture}',
    );
  } finally {
    await controller.dispose();
    await _cleanupOwnedProcess(process, exitFuture);
  }
  final index = await const MpvWatchLaterSync().buildIndex(recordsDir, [
    media.path,
  ]);
  final record = index.recordFor(media.path);
  expect(record, isNotNull, reason: '${build.id} 未写出 watch_later 记录');
  expect(record!.startSeconds, greaterThanOrEqualTo(1));
  // ignore: avoid_print
  print(
    'MPV_MATRIX watch_later id=${build.id} '
    'start=${record.startSeconds} duration=${record.durationSeconds}',
  );
}

Future<void> _verifyFileError({
  required _MpvBuild build,
  required Directory caseDir,
}) async {
  final epoch = 'file-error-${build.id}';
  final progress = p.join(caseDir.path, 'progress.jsonl');
  final script = await MpvScripts.ensureCurrent(
    p.join(caseDir.path, 'status.txt'),
    p.join(caseDir.path, 'command.txt'),
    caseDir,
    sessionId: epoch,
    progressFile: progress,
    launchEpoch: epoch,
  );
  final pipe = _uniquePipe(build.id, 'file-error');
  final missing = p.join(caseDir.path, 'definitely-missing-media.mkv');
  final process = await Process.start(build.executable.path, [
    '--no-config',
    '--terminal=no',
    '--vo=null',
    '--ao=null',
    '--idle=yes',
    '--keep-open=no',
    '--input-ipc-server=$pipe',
    '--script=$script',
    missing,
  ]);
  process.stdout.drain<void>();
  final stderrFuture = process.stderr.transform(utf8.decoder).join();
  final exitFuture = _trackOwnedMpv(process);
  final controller = MpvSessionController(pipeName: pipe);
  final progressFile = File(progress);
  late final Map<String, dynamic> failure;
  try {
    expect(
      await controller.connect(timeout: const Duration(seconds: 10)),
      isTrue,
      reason: '${build.id} file_error named pipe 未建立',
    );
    await _waitUntil(() {
      if (!progressFile.existsSync()) return false;
      try {
        return progressFile.readAsStringSync().endsWith('\n');
      } on FileSystemException {
        return false;
      }
    });
    final records = (await progressFile.readAsLines())
        .map((line) => jsonDecode(line) as Map<String, dynamic>)
        .where((record) => record['reason'] == 'error')
        .toList();
    expect(
      records,
      isNotEmpty,
      reason: '${build.id} 未记录 end-file reason=error',
    );
    failure = records.last;
    expect(failure['epoch'], epoch);
    expect(failure['file_error'], isA<String>());
    expect((failure['file_error'] as String).trim(), isNotEmpty);

    // 错误上报与加载失败后的自然退出是两个独立兼容性契约。
    await controller.command(['quit']);
    final exitCode = await _awaitOwnedExit(
      process,
      exitFuture,
      '${build.id} file_error',
    );
    expect(
      exitCode,
      0,
      reason: '${build.id} file_error 显式退出失败：${await stderrFuture}',
    );
  } finally {
    await controller.dispose();
    await _cleanupOwnedProcess(process, exitFuture);
  }
  // ignore: avoid_print
  print(
    'MPV_MATRIX file_error id=${build.id} reason=${failure['reason']} '
    'file_error=${failure['file_error']}',
  );
}

Future<void> _verifyIdleLifecycle({
  required _MpvBuild build,
  required File media,
  required Directory caseDir,
}) async {
  final epoch = 'idle-${build.id}';
  final status = p.join(caseDir.path, 'status.txt');
  final script = await MpvScripts.ensureCurrent(
    status,
    p.join(caseDir.path, 'command.txt'),
    caseDir,
    sessionId: epoch,
    progressFile: p.join(caseDir.path, 'progress.jsonl'),
    launchEpoch: epoch,
  );
  final pipe = _uniquePipe(build.id, 'idle');
  final process = await Process.start(build.executable.path, [
    '--no-config',
    '--terminal=no',
    '--vo=null',
    '--ao=null',
    '--idle=yes',
    '--keep-open=no',
    '--input-ipc-server=$pipe',
    '--script=$script',
    media.path,
  ]);
  process.stdout.drain<void>();
  final stderrFuture = process.stderr.transform(utf8.decoder).join();
  final exitFuture = _trackOwnedMpv(process);
  final controller = MpvSessionController(pipeName: pipe);
  try {
    expect(
      await controller.connect(timeout: const Duration(seconds: 10)),
      isTrue,
      reason: '${build.id} idle named pipe 未建立',
    );
    await _waitUntil(() => _statusIsIdle(status));
    expect(
      await _hasExited(exitFuture, wait: const Duration(milliseconds: 300)),
      isFalse,
      reason: '${build.id} idle=yes 应保持测试进程存活',
    );
    _expectYes(await controller.getProperty('idle-active'), build.id);
    await controller.command(['quit']);
    expect(
      await _awaitOwnedExit(process, exitFuture, '${build.id} idle'),
      0,
      reason: '${build.id} idle 精确退出失败：${await stderrFuture}',
    );
    // ignore: avoid_print
    print('MPV_MATRIX idle id=${build.id} observed=true exactQuit=true');
  } finally {
    await controller.dispose();
    await _cleanupOwnedProcess(process, exitFuture);
  }
}

Future<Object?> _waitForProperty(
  MpvSessionController controller,
  String name,
  bool Function(Object? value) predicate,
) async {
  final deadline = DateTime.now().add(const Duration(seconds: 10));
  Object? last;
  Object? lastError;
  while (DateTime.now().isBefore(deadline)) {
    try {
      last = await controller.getProperty(name);
      if (predicate(last)) return last;
    } catch (error) {
      lastError = error;
    }
    await Future<void>.delayed(const Duration(milliseconds: 100));
  }
  throw TimeoutException('等待 MPV 属性 $name 超时；last=$last；error=$lastError');
}

String _uniquePipe(String buildId, String scenario) {
  final token = '$buildId-$scenario'.replaceAll(RegExp(r'[^A-Za-z0-9-]'), '-');
  return '${r'\\.\pipe\streampath-entity-'}$token-$pid-'
      '${DateTime.now().microsecondsSinceEpoch}';
}

void _expectYes(Object? value, String buildId) {
  expect(
    value == true || value == 'yes',
    isTrue,
    reason: '$buildId 属性值不是 yes/true：$value',
  );
}

Future<int> _awaitOwnedExit(
  Process process,
  Future<int> exitFuture,
  String label,
) async {
  try {
    return await exitFuture.timeout(const Duration(seconds: 20));
  } on TimeoutException {
    process.kill();
    await exitFuture.timeout(const Duration(seconds: 5), onTimeout: () => -1);
    throw TimeoutException('$label 测试进程未在 20 秒内退出');
  }
}

Future<int> _trackOwnedMpv(Process process) {
  final exitCode = process.exitCode;
  _ownedMpvProcesses.add((pid: process.pid, exitCode: exitCode));
  return exitCode;
}

Future<void> _assertNoOwnedMpvProcesses() async {
  for (final owned in _ownedMpvProcesses) {
    expect(
      await _hasExited(owned.exitCode),
      isTrue,
      reason: '测试自行启动的 MPV PID ${owned.pid} 仍未退出',
    );
  }
}

Future<void> _cleanupOwnedProcess(
  Process process,
  Future<int> exitFuture,
) async {
  if (await _hasExited(exitFuture)) return;
  process.kill();
  await exitFuture.timeout(const Duration(seconds: 5), onTimeout: () => -1);
}

Future<bool> _hasExited(
  Future<int> exitFuture, {
  Duration wait = const Duration(milliseconds: 50),
}) => Future.any<bool>([
  exitFuture.then((_) => true),
  Future<void>.delayed(wait).then((_) => false),
]);

bool _statusIsIdle(String path) {
  try {
    final file = File(path);
    if (!file.existsSync()) return false;
    final lines = file.readAsLinesSync();
    return lines.isNotEmpty && lines.first.trim() == '-1';
  } on FileSystemException {
    return false;
  }
}

String? _findPathMpv() {
  final result = Process.runSync('where.exe', ['mpv.exe']);
  if (result.exitCode != 0) return null;
  return result.stdout
      .toString()
      .split(RegExp(r'\r?\n'))
      .map((line) => line.trim())
      .where((line) => line.isNotEmpty)
      .firstOrNull;
}

String _mpvVersionHead(File executable) {
  var probe = executable;
  var result = Process.runSync(probe.path, ['--version']);
  var output = '${result.stdout}${result.stderr}';
  if (output.trim().isEmpty) {
    final sibling = File(p.join(executable.parent.path, 'mpv.com'));
    if (sibling.existsSync()) {
      probe = sibling;
      result = Process.runSync(probe.path, ['--version']);
      output = '${result.stdout}${result.stderr}';
    }
  }
  expect(result.exitCode, 0, reason: '${probe.path} 无法输出版本信息');
  expect(output.trim(), isNotEmpty, reason: '${probe.path} 版本输出为空');
  return output
      .split(RegExp(r'\r?\n'))
      .map((line) => line.trim())
      .firstWhere((line) => line.isNotEmpty);
}

Future<void> _waitUntil(bool Function() predicate) async {
  final deadline = DateTime.now().add(const Duration(seconds: 10));
  while (DateTime.now().isBefore(deadline)) {
    if (predicate()) return;
    await Future<void>.delayed(const Duration(milliseconds: 50));
  }
  throw TimeoutException('等待 MPV 状态文件超时');
}

Future<void> _waitForPidExit(int pid, String label) async {
  final deadline = DateTime.now().add(const Duration(seconds: 5));
  while (DateTime.now().isBefore(deadline)) {
    final result = await Process.run('tasklist', [
      '/FI',
      'PID eq $pid',
      '/NH',
      '/FO',
      'CSV',
    ]);
    final found = result.stdout.toString().split(RegExp(r'\r?\n')).any((line) {
      final columns = line.split(',');
      return columns.length > 1 &&
          columns[1].replaceAll('"', '').trim() == '$pid';
    });
    if (!found) return;
    await Future<void>.delayed(const Duration(milliseconds: 100));
  }
  fail('$label：PID $pid 未退出');
}

Uint8List _silentWave({required int seconds}) {
  const sampleRate = 8000;
  const channels = 1;
  const bitsPerSample = 16;
  final dataLength = sampleRate * seconds * channels * (bitsPerSample ~/ 8);
  final bytes = ByteData(44 + dataLength);

  void ascii(int offset, String value) {
    for (var i = 0; i < value.length; i++) {
      bytes.setUint8(offset + i, value.codeUnitAt(i));
    }
  }

  ascii(0, 'RIFF');
  bytes.setUint32(4, 36 + dataLength, Endian.little);
  ascii(8, 'WAVE');
  ascii(12, 'fmt ');
  bytes.setUint32(16, 16, Endian.little);
  bytes.setUint16(20, 1, Endian.little);
  bytes.setUint16(22, channels, Endian.little);
  bytes.setUint32(24, sampleRate, Endian.little);
  bytes.setUint32(28, sampleRate * channels * 2, Endian.little);
  bytes.setUint16(32, channels * 2, Endian.little);
  bytes.setUint16(34, bitsPerSample, Endian.little);
  ascii(36, 'data');
  bytes.setUint32(40, dataLength, Endian.little);
  return bytes.buffer.asUint8List();
}

Uint8List _silentWaveWithMilliseconds(int milliseconds) {
  const sampleRate = 8000;
  const channels = 1;
  const bitsPerSample = 16;
  final dataLength =
      sampleRate * milliseconds ~/ 1000 * channels * (bitsPerSample ~/ 8);
  final bytes = ByteData(44 + dataLength);

  void ascii(int offset, String value) {
    for (var i = 0; i < value.length; i++) {
      bytes.setUint8(offset + i, value.codeUnitAt(i));
    }
  }

  ascii(0, 'RIFF');
  bytes.setUint32(4, 36 + dataLength, Endian.little);
  ascii(8, 'WAVE');
  ascii(12, 'fmt ');
  bytes.setUint32(16, 16, Endian.little);
  bytes.setUint16(20, 1, Endian.little);
  bytes.setUint16(22, channels, Endian.little);
  bytes.setUint32(24, sampleRate, Endian.little);
  bytes.setUint32(28, sampleRate * channels * 2, Endian.little);
  bytes.setUint16(32, channels * 2, Endian.little);
  bytes.setUint16(34, bitsPerSample, Endian.little);
  ascii(36, 'data');
  bytes.setUint32(40, dataLength, Endian.little);
  return bytes.buffer.asUint8List();
}
