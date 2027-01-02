import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:streampath/core/utils/app_paths.dart';
import 'package:streampath/data/local/stream_path_config_store.dart';
import 'package:streampath/data/models/app_language.dart';
import 'package:streampath/data/models/connection_config.dart';
import 'package:streampath/data/models/media_entry.dart';
import 'package:streampath/data/models/mpv_scheme.dart';
import 'package:streampath/data/models/external_audio_track.dart';
import 'package:streampath/data/models/playback_media_info.dart';
import 'package:streampath/data/models/player_config.dart';
import 'package:streampath/data/models/stream_path_config.dart';
import 'package:streampath/data/models/subtitle_item.dart';
import 'package:streampath/data/models/video_queue.dart';
import 'package:streampath/domain/services/external_player_service.dart';
import 'package:streampath/domain/services/mpv_watch_later_sync.dart';
import 'package:streampath/domain/services/player_process_controller.dart';
import 'package:streampath/domain/services/webdav_font_cache.dart';
import 'package:streampath/domain/services/webdav_font_localizer.dart';
import 'package:streampath/domain/services/webdav_font_matcher.dart';
import 'package:streampath/domain/services/webdav_subtitle_localizer.dart';

class _SharedProbeController extends PlayerProcessController {
  final probeStarted = Completer<void>();
  final releaseProbe = Completer<PlayerProcessLiveness>();
  int probeCalls = 0;
  int terminateCalls = 0;

  @override
  Future<PlayerProcessIdentity?> capture(int pid) async =>
      PlayerProcessIdentity(
        pid: pid,
        executablePath: r'C:\TestMPV\mpv.exe',
        creationTime: pid + 9000,
      );

  @override
  Future<PlayerProcessLiveness> probeOwned(PlayerProcessIdentity? expected) {
    probeCalls++;
    if (!probeStarted.isCompleted) probeStarted.complete();
    return releaseProbe.future;
  }

  @override
  Future<PlayerTerminationOutcome> terminateIfOwned({
    required int pid,
    required PlayerProcessIdentity? expected,
    String? ipcPipeName,
    required bool requirePipeOwner,
  }) async {
    terminateCalls++;
    return PlayerTerminationOutcome.terminated;
  }
}

/// launch 集成测试：mpv 字幕注入脚本 + 多集续播（预写 watch_later）。
///
/// 背景（实测确认）：
/// - mpv 的 `--{ ... --}` per-file 作用域对全局选项（--sub-file/--start）
///   不生效，多集字幕改由 sub-add 脚本按 playlist-pos 注入；
/// - 多集续播改由预写首集 watch_later 文件（mpv 原生恢复）；
/// - 单集和多集字幕统一由 sub-add 脚本注入；
/// - 多集每次 `file-loaded` 都按当前 `playlist-pos` 注入对应集字幕；
/// - 自动注入开启时关闭 mpv 自身跨目录字幕搜索，自动选择可独立关闭。
void main() {
  // 用「存在且立即退出」的程序替代真实 mpv，避免测试真启动播放器。
  final exe = Platform.isWindows
      ? r'C:\Windows\System32\where.exe'
      : '/bin/true';

  const sub = SubtitleItem(
    name: '01.srt',
    url: 'http://h/dav/01.srt',
    language: SubtitleLanguage.exact,
  );
  const subZh = SubtitleItem(
    name: '02.chs.srt',
    url: 'http://h/dav/02.chs.srt',
    language: SubtitleLanguage.chinese,
  );

  Future<String> createFakeMpv(Directory dir) async {
    final fakeMpv = File(
      '${dir.path}${Platform.pathSeparator}'
      'mpv-test${Platform.isWindows ? '.exe' : ''}',
    );
    await File(exe).copy(fakeMpv.path);
    return fakeMpv.path;
  }

  Future<(ExternalPlayerService, Directory)> makeService({
    String executable = 'mpv',
    List<String> args = const [
      '--sub-file={subfile}',
      '{url}',
      '--start={start}',
    ],
    bool subtitleInjectionEnabled = true,
    bool externalAudioInjectionEnabled = true,
    AppLanguage language = AppLanguage.simplifiedChinese,
    bool webDavFontCacheEnabled = false,
    bool subtitleAutoSelectEnabled = true,
    bool resumeEnabled = true,
    bool autoSeasonTransitionEnabled = false,
    bool argInjectionAllEnabled = true,
    bool argInjectionAnimeEnabled = false,
    bool argInjectionMovieEnabled = false,
    bool argInjectionSeriesEnabled = false,
    MpvSchemeSettings mpvSchemes = const MpvSchemeSettings.empty(),
    PlayerProcessController? processController,
    bool useDefaultWatchLaterDirectory = false,
    WebDavFontCache? fontCache,
    void Function(String)? onCacheWarning,
    WebDavSubtitleLocalizer? subtitleLocalizer,
  }) async {
    final dir = Directory.systemTemp.createTempSync('sp_launch_');
    var resolvedExecutable = executable;
    if (executable == 'mpv') {
      resolvedExecutable = await createFakeMpv(dir);
    }
    final cfg = StreamPathConfigStore.forPath(
      '${dir.path}${Platform.pathSeparator}cfg.json',
    );
    await cfg.save(
      StreamPathConfig.fromParts(
        PlayerConfig(
          name: 'mpv',
          executable: resolvedExecutable,
          args: args,
          subtitleInjectionEnabled: subtitleInjectionEnabled,
          externalAudioInjectionEnabled: externalAudioInjectionEnabled,
          webDavFontCacheEnabled: webDavFontCacheEnabled,
          subtitleAutoSelectEnabled: subtitleAutoSelectEnabled,
          resumeEnabled: resumeEnabled,
          autoSeasonTransitionEnabled: autoSeasonTransitionEnabled,
          argInjectionAllEnabled: argInjectionAllEnabled,
          argInjectionAnimeEnabled: argInjectionAnimeEnabled,
          argInjectionMovieEnabled: argInjectionMovieEnabled,
          argInjectionSeriesEnabled: argInjectionSeriesEnabled,
          mpvSchemes: mpvSchemes,
        ),
        const ConnectionConfig(baseUrl: 'http://h/dav'),
        language: language,
      ),
    );
    return (
      ExternalPlayerService(
        configStore: cfg,
        watchLaterDir: useDefaultWatchLaterDirectory
            ? null
            : Directory('${dir.path}${Platform.pathSeparator}wl'),
        processController: processController,
        fontCache: fontCache,
        onCacheWarning: onCacheWarning,
        subtitleLocalizer: subtitleLocalizer,
      ),
      dir,
    );
  }

  test('启动时未能读取身份且 PID 已退出时不保留占用状态', () async {
    final (service, dir) = await makeService(
      processController: PlayerProcessController(
        snapshotLoader: (_) async => const PlayerProcessLookupResult.notFound(),
      ),
    );
    addTearDown(() => dir.delete(recursive: true));
    final launched = await service.launch(
      entries: const [MediaEntry(url: 'http://h/dav/01.mkv')],
    );
    expect(await service.isPlayerRunning(launched.sessionId), isFalse);
    expect(await service.isSessionStateUnknown(launched.sessionId), isFalse);
    await service.waitForExitSync(launched.sessionId);
  });

  test('远程音轨独立于字幕开关，使用同源凭据与逐季脚本', () async {
    final (service, dir) = await makeService(
      subtitleInjectionEnabled: false,
      autoSeasonTransitionEnabled: true,
    );
    addTearDown(() async {
      try {
        await dir.delete(recursive: true);
      } catch (_) {}
    });
    const entry = MediaEntry(
      url: 'http://h/dav/01.mkv',
      externalAudioTracks: [
        ExternalAudioTrack(name: '01.zh.flac', url: 'http://h/dav/01.zh.flac'),
        ExternalAudioTrack(
          name: '01.en.flac',
          url: 'http://other/dav/01.en.flac',
        ),
      ],
    );
    final result = await service.launch(
      entries: const [entry],
      username: 'viewer',
      password: '',
      nextSeason: const SeasonPlaybackEntries(entries: [entry]),
    );
    final audioScripts = result.args
        .where(
          (arg) =>
              arg.startsWith('--script=') &&
              arg.contains('streampath-external-audio'),
        )
        .toList();
    expect(audioScripts, hasLength(2));
    final script = await File(
      audioScripts.first.substring('--script='.length),
    ).readAsString();
    expect(script, contains('http://viewer:@h/dav/01.zh.flac'));
    expect(script, contains('http://other/dav/01.en.flac'));
    expect(script, isNot(contains('viewer:@other')));
    expect(script, contains('local PLAYLIST = '));
    expect(result.args, isNot(anyElement(startsWith('--http-header-fields'))));
    await service.waitForExitSync(result.sessionId);
    service.releaseSession(result.sessionId);
    for (
      var i = 0;
      i < 100 &&
          File(audioScripts.first.substring('--script='.length)).existsSync();
      i++
    ) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(
      File(audioScripts.first.substring('--script='.length)).existsSync(),
      isFalse,
    );
  });

  test('本地 MPV 生成外挂音轨脚本，关闭开关或使用其他播放器时跳过', () async {
    const entry = MediaEntry(
      url: r'C:\影片 01.mkv',
      externalAudioTracks: [
        ExternalAudioTrack(name: '影片 01.flac', url: r'C:\影片 01.flac'),
      ],
    );
    for (final mode in ['disabled', 'local', 'other']) {
      final (service, dir) = await makeService(
        externalAudioInjectionEnabled: mode != 'disabled',
        executable: mode == 'other' ? exe : 'mpv',
        language: AppLanguage.english,
      );
      addTearDown(() async {
        try {
          await dir.delete(recursive: true);
        } catch (_) {}
      });
      final result = await service.launchLocal(
        entries: const [entry],
        sourceId: 'local',
      );
      final scripts = result.args.where(
        (arg) => arg.contains('streampath-external-audio'),
      );
      expect(scripts, hasLength(mode == 'local' ? 1 : 0));
      if (mode == 'local') {
        final script = await File(
          scripts.single.substring('--script='.length),
        ).readAsString();
        expect(script, contains(r'C:\\影片 01.flac'));
        expect(script, contains('External audio failed to load: {name}'));
      }
      await service.waitForExitSync(result.sessionId);
    }
  });

  test('自动切季开启时单集也保留 MPV 并允许稍后暂存下一季', () async {
    final (service, dir) = await makeService(autoSeasonTransitionEnabled: true);
    addTearDown(() async {
      await service.terminateSession('lazy-season');
      if (dir.existsSync()) await dir.delete(recursive: true);
    });
    final result = await service.launch(
      sessionId: 'lazy-season',
      entries: const [MediaEntry(url: 'http://h/dav/Show.S01E01.mkv')],
    );
    expect(result.seasonPlaylistPath, isNotNull);
    expect(result.nextSeasonPlaylistPath, isNull);
    expect(result.args, contains('--idle=yes'));
    expect(result.args.any((arg) => arg.startsWith('--playlist=')), isTrue);
    final current = result.args.singleWhere(
      (arg) =>
          arg.startsWith('--script=') && arg.contains('streampath-current'),
    );
    final lua = await File(
      current.substring('--script='.length),
    ).readAsString();
    expect(lua, contains('local function advance_season'));
    expect(lua, contains('on_after_end_file'));
  });

  test('显式 WebDAV 来源决定候选季 M3U 的同源凭据范围', () async {
    final (service, dir) = await makeService();
    addTearDown(() async {
      await service.waitForExitSync('other-profile-season');
      await service.terminateSession('other-profile-season');
      if (dir.existsSync()) await dir.delete(recursive: true);
    });
    final result = await service.launch(
      sessionId: 'other-profile-season',
      entries: const [
        MediaEntry(url: 'http://other.test/dav/Show.S01E01.mkv'),
        MediaEntry(url: 'http://h/dav/unrelated.mkv'),
      ],
      username: 'user',
      password: 'secret',
      webDavSourceUrl: 'http://other.test/dav',
      webDavSourceId: 'profile-other',
    );
    final playlist = result.args
        .firstWhere((arg) => arg.startsWith('--playlist='))
        .substring('--playlist='.length);
    final content = await File(playlist).readAsString();
    expect(content, contains('user:secret@other.test'));
    expect(content, contains('http://h/dav/unrelated.mkv'));
    expect(content, isNot(contains('user:secret@h')));
  });

  test('视频 runtime 的 watcher 与 isPlayerRunning 共享同一探活查询', () async {
    final controller = _SharedProbeController();
    final (service, dir) = await makeService(processController: controller);
    addTearDown(() async {
      if (!controller.releaseProbe.isCompleted) {
        controller.releaseProbe.complete(PlayerProcessLiveness.exited);
      }
      await service.terminateSession('shared-liveness');
      try {
        await dir.delete(recursive: true);
      } catch (_) {}
    });

    await service.launch(
      entries: const [MediaEntry(url: 'http://h/dav/01.mp4')],
      sessionId: 'shared-liveness',
    );
    await controller.probeStarted.future;

    final running = service.isPlayerRunning('shared-liveness');
    await Future<void>.delayed(Duration.zero);
    expect(controller.probeCalls, 1);

    controller.releaseProbe.complete(PlayerProcessLiveness.alive);
    expect(await running, isTrue);
    expect(
      await service.terminateSession('shared-liveness'),
      PlayerTerminationOutcome.terminated,
    );
    expect(controller.terminateCalls, 1);
  });

  /// 取字幕脚本（single-subtitle / playlist-subtitles）；current.lua
  /// 状态上报脚本不算（单集模式也注入）。
  String? scriptArgOf(List<String> args) {
    for (final a in args) {
      if (!a.startsWith('--script=')) continue;
      final path = a.substring('--script='.length);
      final name = p.basename(path);
      if (!name.startsWith('streampath-current-') &&
          !name.startsWith('streampath-titles-')) {
        return path;
      }
    }
    return null;
  }

  /// 取 current.lua 状态上报脚本路径（单集/多集均注入）。
  String? currentScriptOf(List<String> args) {
    for (final a in args) {
      if (!a.startsWith('--script=')) continue;
      final path = a.substring('--script='.length);
      if (p.basename(path).startsWith('streampath-current-')) return path;
    }
    return null;
  }

  group('launch 单集：外挂字幕注入与自动选择', () {
    test('本地播放列表直接按集使用本地字体路径', () async {
      final (service, dir) = await makeService();
      addTearDown(() async {
        await service.terminateSession('local-playlist-fonts');
        await dir.delete(recursive: true);
      });
      final firstFontDir = Directory(p.join(dir.path, 'root-fonts'))
        ..createSync();
      final secondFontDir = Directory(p.join(dir.path, 'ova-fonts'))
        ..createSync();
      final result = await service.launchLocal(
        entries: [
          MediaEntry(url: p.join(dir.path, 'E01.mkv')),
          MediaEntry(url: p.join(dir.path, 'OVA.mkv')),
        ],
        sourceId: 'local:test',
        sessionId: 'local-playlist-fonts',
        localFontDirectories: [firstFontDir.path, secondFontDir.path],
      );
      final fontScriptPath = result.args
          .where((arg) => arg.startsWith('--script='))
          .map((arg) => arg.substring('--script='.length))
          .firstWhere(
            (path) => p.basename(path).startsWith('streampath-font-directory-'),
          );
      final script = await File(fontScriptPath).readAsString();

      expect(script, contains(firstFontDir.path.replaceAll('\\', '\\\\')));
      expect(script, contains(secondFontDir.path.replaceAll('\\', '\\\\')));
      expect(script, contains('get_property_number("playlist-pos", -1)'));
      expect(
        result.artifactPaths.where(
          (path) => p.basename(path).startsWith('streampath-fonts-'),
        ),
        isEmpty,
      );
    });

    test('播放列表按集绑定 WebDAV 字体目录', () async {
      final (service, dir) = await makeService();
      addTearDown(() async {
        await service.terminateSession('playlist-fonts');
        await dir.delete(recursive: true);
      });
      const rootFonts = WebDavFontDirectory(
        name: 'Fonts',
        requestPath: 'Show/Fonts',
        entryKey: 'http://h/dav/Show/Fonts/',
        files: [
          WebDavFontFile(
            name: 'root.ttf',
            url: 'http://h/dav/Show/Fonts/root.ttf',
            size: 1,
          ),
        ],
      );
      const ovaFonts = WebDavFontDirectory(
        name: 'Fonts',
        requestPath: 'Show/Extras/Fonts',
        entryKey: 'http://h/dav/Show/Extras/Fonts/',
        files: [
          WebDavFontFile(
            name: 'ova.ttf',
            url: 'http://h/dav/Show/Extras/Fonts/ova.ttf',
            size: 1,
          ),
        ],
      );
      final result = await service.launch(
        entries: const [
          MediaEntry(url: 'http://h/dav/Show/E01.mkv'),
          MediaEntry(url: 'http://h/dav/Show/Extras/OVA.mkv'),
        ],
        sessionId: 'playlist-fonts',
        webDavFontsByEntry: const [rootFonts, ovaFonts],
        webDavFontLoader: (url, {required maxBytes, required timeout}) async =>
            [url.contains('ova.ttf') ? 2 : 1],
      );
      final fontScriptPath = result.args
          .where((arg) => arg.startsWith('--script='))
          .map((arg) => arg.substring('--script='.length))
          .firstWhere(
            (path) => p.basename(path).startsWith('streampath-font-directory-'),
          );
      final script = await File(fontScriptPath).readAsString();
      final fontDirs = result.artifactPaths
          .where((path) => p.basename(path).startsWith('streampath-fonts-'))
          .toList();
      expect(fontDirs, hasLength(2));
      expect(script, contains('get_property_number("playlist-pos", -1)'));
      expect(script, contains(fontDirs[0].replaceAll('\\', '\\\\')));
      expect(script, contains(fontDirs[1].replaceAll('\\', '\\\\')));
      expect(File(p.join(fontDirs[0], '0.ttf')).readAsBytesSync(), [1]);
      expect(File(p.join(fontDirs[1], '0.ttf')).readAsBytesSync(), [2]);
    });

    test('子目录字体下载失败时串用已准备的根目录字体', () async {
      final (service, dir) = await makeService();
      addTearDown(() async {
        await service.terminateSession('shared-playlist-fonts');
        await dir.delete(recursive: true);
      });
      const rootFonts = WebDavFontDirectory(
        name: 'Fonts',
        requestPath: 'Show/Fonts',
        entryKey: 'http://h/dav/Show/Fonts/',
        files: [
          WebDavFontFile(
            name: 'root.ttf',
            url: 'http://h/dav/Show/Fonts/root.ttf',
            size: 1,
          ),
        ],
      );
      const childFonts = WebDavFontDirectory(
        name: 'Fonts',
        requestPath: 'Show/Extras/Fonts',
        entryKey: 'http://h/dav/Show/Extras/Fonts/',
        files: [
          WebDavFontFile(
            name: 'child.ttf',
            url: 'http://h/dav/Show/Extras/Fonts/child.ttf',
            size: 1,
          ),
        ],
      );
      final result = await service.launch(
        entries: const [
          MediaEntry(url: 'http://h/dav/Show/E01.mkv'),
          MediaEntry(url: 'http://h/dav/Show/Extras/OVA.mkv'),
        ],
        sessionId: 'shared-playlist-fonts',
        webDavFonts: rootFonts,
        webDavFontsByEntry: const [rootFonts, childFonts],
        webDavFontLoader: (url, {required maxBytes, required timeout}) async {
          if (url.contains('child.ttf')) {
            throw const FileSystemException('unavailable');
          }
          return [1];
        },
      );
      final scriptPath = result.args
          .where((arg) => arg.startsWith('--script='))
          .map((arg) => arg.substring('--script='.length))
          .firstWhere(
            (path) => p.basename(path).startsWith('streampath-font-directory-'),
          );
      final script = await File(scriptPath).readAsString();
      final dirs = result.artifactPaths
          .where((path) => p.basename(path).startsWith('streampath-fonts-'))
          .toList();
      expect(dirs, hasLength(1));
      final escaped = dirs.single.replaceAll('\\', '\\\\');
      expect(RegExp(RegExp.escape(escaped)).allMatches(script), hasLength(2));
    });

    test('WebDAV 字体落入隔离目录并由会话脚本注入', () async {
      final (service, dir) = await makeService();
      addTearDown(() async {
        await service.terminateSession('webdav-fonts');
        try {
          await dir.delete(recursive: true);
        } catch (_) {}
      });
      var loadCount = 0;
      const fonts = WebDavFontDirectory(
        name: 'Fonts',
        requestPath: 'Series/Fonts',
        entryKey: 'http://h/dav/Series/Fonts/',
        files: [
          WebDavFontFile(
            name: 'subtitle.ttf',
            url: 'http://h/dav/Series/Fonts/subtitle.ttf',
            size: 4,
          ),
        ],
      );

      final result = await service.launch(
        entries: const [MediaEntry(url: 'http://h/dav/Series/01.mp4')],
        sessionId: 'webdav-fonts',
        webDavFonts: fonts,
        webDavFontLoader: (url, {required maxBytes, required timeout}) async {
          loadCount++;
          return [0, 1, 2, 3];
        },
      );

      final fontScriptPath = result.args
          .where((arg) => arg.startsWith('--script='))
          .map((arg) => arg.substring('--script='.length))
          .firstWhere(
            (path) => p.basename(path).startsWith('streampath-font-directory-'),
          );
      final script = await File(fontScriptPath).readAsString();
      final fontDirectoryPath = result.artifactPaths.firstWhere(
        (path) => p.basename(path).startsWith('streampath-fonts-'),
      );

      expect(loadCount, 1);
      expect(script, contains('mp.add_hook("on_load", 5'));
      expect(
        script,
        contains(
          'mp.set_property("file-local-options/" .. OPTION, '
          'video_source().fonts or FONT_DIR)',
        ),
      );
      expect(script, contains(fontDirectoryPath.replaceAll('\\', '\\\\')));
      expect(
        result.args.any((arg) => arg.startsWith('--sub-fonts-dir=')),
        isFalse,
        reason: '旧版 MPV 不得因未知命令行选项启动失败',
      );
      expect(
        Directory(
          fontDirectoryPath,
        ).listSync().whereType<File>().single.readAsBytesSync(),
        [0, 1, 2, 3],
      );
      await service.terminateSession('webdav-fonts');
      expect(await Directory(fontDirectoryPath).exists(), isFalse);
    });

    test('普通视频启动优先流式写入 WebDAV 字体', () async {
      final (service, dir) = await makeService();
      addTearDown(() async {
        await service.terminateSession('streamed-fonts');
        if (await dir.exists()) await dir.delete(recursive: true);
      });
      const fonts = WebDavFontDirectory(
        name: 'Fonts',
        requestPath: 'Series/Fonts',
        entryKey: 'http://h/dav/Series/Fonts/',
        files: [
          WebDavFontFile(
            name: 'subtitle.ttf',
            url: 'http://h/dav/Series/Fonts/subtitle.ttf',
            size: 4,
          ),
        ],
      );

      final reports = <WebDavFontLocalizationProgress>[];
      final stages = <String>[];
      final result = await service.launch(
        entries: const [MediaEntry(url: 'http://h/dav/Series/01.mp4')],
        sessionId: 'streamed-fonts',
        webDavFonts: fonts,
        onFontProgress: reports.add,
        onPreparationStage: stages.add,
        webDavFontLoader: (url, {required maxBytes, required timeout}) =>
            throw StateError('Byte loader must not run'),
        webDavFontFileLoader:
            (
              url,
              destination, {
              required maxBytes,
              required timeout,
              onProgress,
            }) async {
              await destination.writeAsBytes([0, 1]);
              onProgress?.call(2);
              await destination.writeAsBytes([2, 3], mode: FileMode.append);
              onProgress?.call(4);
              return 4;
            },
      );

      final directory = Directory(
        result.artifactPaths.firstWhere(
          (path) => p.basename(path).startsWith('streampath-fonts-'),
        ),
      );
      expect(directory.listSync().whereType<File>().single.readAsBytesSync(), [
        0,
        1,
        2,
        3,
      ]);
      expect(
        reports.any((p) => p.receivedBytes == 2 && p.expectedBytes == 4),
        isTrue,
      );
      expect(reports.last.completedFiles, 1);
      expect(reports.last.receivedBytes, 4);
      expect(stages, contains('正在启动播放器…'));
    });

    test(
      'all font downloads can fail without blocking player launch',
      () async {
        final warnings = <String>[];
        final (service, dir) = await makeService(onCacheWarning: warnings.add);
        addTearDown(() async {
          await service.terminateSession('failed-fonts');
          await dir.delete(recursive: true);
        });
        const fonts = WebDavFontDirectory(
          name: 'Fonts',
          requestPath: 'Series/Fonts',
          entryKey: 'http://h/dav/Series/Fonts/',
          files: [
            WebDavFontFile(
              name: 'unavailable.ttf',
              url: 'http://h/dav/Series/Fonts/unavailable.ttf',
              size: 4,
            ),
          ],
        );
        final stages = <String>[];
        final reports = <WebDavFontLocalizationProgress>[];
        final result = await service.launch(
          entries: const [MediaEntry(url: 'http://h/dav/Series/01.mp4')],
          sessionId: 'failed-fonts',
          webDavFonts: fonts,
          webDavFontLoader: (url, {required maxBytes, required timeout}) =>
              throw const FileSystemException('Font unavailable'),
          onFontProgress: reports.add,
          onPreparationStage: stages.add,
        );
        expect(reports.last.summary?.failed, 1);
        expect(warnings, ['外挂字体未准备完整，部分字幕可能使用替代字体']);
        expect(stages, contains('正在启动播放器…'));
        expect(
          result.args.any((arg) => arg.contains('streampath-font-directory-')),
          isFalse,
        );
      },
    );

    test('普通视频重开复用续播字体缓存并保持 MPV 字体注入', () async {
      final cacheDirectory = Directory.systemTemp.createTempSync(
        'sp_font_launch_cache_',
      );
      final cache = WebDavFontCache(directory: cacheDirectory);
      final (service, dir) = await makeService(
        webDavFontCacheEnabled: true,
        fontCache: cache,
      );
      addTearDown(() async {
        await service.terminateSession('font-cache-first');
        await service.terminateSession('font-cache-second');
        await dir.delete(recursive: true);
        await cacheDirectory.delete(recursive: true);
      });
      const fonts = WebDavFontDirectory(
        name: 'Fonts',
        requestPath: 'Series/Fonts',
        entryKey: 'http://h/dav/Series/Fonts/',
        files: [
          WebDavFontFile(
            name: 'subtitle.ttf',
            url: 'http://h/dav/Series/Fonts/subtitle.ttf',
            size: 4,
          ),
        ],
      );
      var downloads = 0;
      Future<List<int>> loader(
        String url, {
        required int maxBytes,
        required Duration timeout,
      }) async {
        downloads++;
        return [0, 1, 2, 3];
      }

      final first = await service.launch(
        entries: const [MediaEntry(url: 'http://h/dav/Series/01.mp4')],
        sessionId: 'font-cache-first',
        webDavFonts: fonts,
        webDavFontLoader: loader,
      );
      Future<String> fontScript(PlayerLaunchResult result) async {
        final scriptPath = result.args
            .where((arg) => arg.startsWith('--script='))
            .map((arg) => arg.substring('--script='.length))
            .firstWhere(
              (path) =>
                  p.basename(path).startsWith('streampath-font-directory-'),
            );
        return File(scriptPath).readAsString();
      }

      final firstScript = await fontScript(first);
      await service.terminateSession('font-cache-first');
      final cachedDirectory = cacheDirectory
          .listSync()
          .whereType<Directory>()
          .single;
      expect(await cachedDirectory.exists(), isTrue);

      final reports = <WebDavFontLocalizationProgress>[];
      final second = await service.launch(
        entries: const [MediaEntry(url: 'http://h/dav/Series/01.mp4')],
        sessionId: 'font-cache-second',
        webDavFonts: fonts,
        webDavFontLoader: loader,
        onFontProgress: reports.add,
      );
      expect(downloads, 1);
      expect(reports.single.fromCache, isTrue);
      for (final script in [firstScript, await fontScript(second)]) {
        expect(script, contains(cachedDirectory.path.replaceAll('\\', '\\\\')));
      }
      await service.terminateSession('font-cache-second');
      await cache.prune(() async => <String>{});
      expect(await cachedDirectory.exists(), isFalse);
    });

    test('自动注入关闭时不读取或注入 WebDAV 字体', () async {
      final (service, dir) = await makeService(subtitleInjectionEnabled: false);
      addTearDown(() async {
        await service.terminateSession('webdav-fonts-disabled');
        try {
          await dir.delete(recursive: true);
        } catch (_) {}
      });
      var loadCount = 0;
      const fonts = WebDavFontDirectory(
        name: 'Fonts',
        requestPath: 'Fonts',
        entryKey: 'http://h/dav/Fonts/',
        files: [
          WebDavFontFile(
            name: 'subtitle.ttf',
            url: 'http://h/dav/Fonts/subtitle.ttf',
            size: 1,
          ),
        ],
      );

      final result = await service.launch(
        entries: const [MediaEntry(url: 'http://h/dav/01.mp4')],
        sessionId: 'webdav-fonts-disabled',
        webDavFonts: fonts,
        webDavFontLoader: (url, {required maxBytes, required timeout}) async {
          loadCount++;
          return [1];
        },
      );

      expect(loadCount, 0);
      expect(
        result.args.any((arg) => arg.contains('streampath-font-directory-')),
        isFalse,
      );
    });

    test('MPV 仅向同源 URL 内嵌空密码凭据且不使用全局认证头', () async {
      final (service, _) = await makeService();
      final result = await service.launch(
        entries: [MediaEntry(url: 'http://h/dav/01.mp4', subtitle: sub)],
        username: 'guest',
        password: '',
      );

      expect(result.args, contains('http://guest:@h/dav/01.mp4'));
      expect(
        result.args.any((arg) => arg.startsWith('--http-header-fields=')),
        isFalse,
      );
      final subtitleScript = await File(
        scriptArgOf(result.args)!,
      ).readAsString();
      expect(subtitleScript, contains('http://guest:@h/dav/01.srt'));
    });

    test('无凭据来源将同源字幕取回本地，退出后清理会话文件', () async {
      final subtitleRoot = await Directory.systemTemp.createTemp(
        'sp_sub_localize_',
      );
      addTearDown(() async {
        if (await subtitleRoot.exists()) {
          await subtitleRoot.delete(recursive: true);
        }
      });
      final (service, dir) = await makeService(
        subtitleLocalizer: WebDavSubtitleLocalizer(directory: subtitleRoot),
      );
      addTearDown(() async {
        try {
          await dir.delete(recursive: true);
        } catch (_) {}
      });
      final bytes = [0xef, 0xbb, 0xbf, ...'[Script Info]\n'.codeUnits];
      var loads = 0;

      final result = await service.launch(
        entries: [MediaEntry(url: 'http://h/dav/01.mp4', subtitle: sub)],
        sessionId: 'localized-subtitle',
        webDavFontLoader: (url, {required maxBytes, required timeout}) async {
          loads++;
          return bytes;
        },
      );

      expect(loads, 1);
      final script = await File(scriptArgOf(result.args)!).readAsString();
      final localPath = result.artifactPaths.firstWhere(
        (path) => path.endsWith('.srt'),
      );
      expect(script, contains(localPath.replaceAll('\\', '\\\\')));
      expect(script, isNot(contains('http://h/dav/01.srt')));
      expect(await File(localPath).readAsBytes(), bytes);

      await service.waitForExitSync('localized-subtitle');
      service.releaseSession('localized-subtitle');
      for (var i = 0; i < 100 && File(localPath).existsSync(); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(File(localPath).existsSync(), isFalse);
    });

    test('可嵌入凭据时不重复下载同源字幕', () async {
      final (service, dir) = await makeService();
      addTearDown(() async {
        try {
          await dir.delete(recursive: true);
        } catch (_) {}
      });
      var loads = 0;

      final result = await service.launch(
        entries: [MediaEntry(url: 'http://h/dav/01.mp4', subtitle: sub)],
        username: 'guest',
        password: '',
        webDavFontLoader: (url, {required maxBytes, required timeout}) async {
          loads++;
          return const [1];
        },
      );

      expect(loads, 0);
      final script = await File(scriptArgOf(result.args)!).readAsString();
      expect(script, contains('http://guest:@h/dav/01.srt'));
    });

    test('自动注入关闭时不下载字幕且不生成字幕脚本', () async {
      final subtitleRoot = await Directory.systemTemp.createTemp(
        'sp_sub_disabled_',
      );
      addTearDown(() => subtitleRoot.delete(recursive: true));
      final (service, dir) = await makeService(
        subtitleInjectionEnabled: false,
        subtitleLocalizer: WebDavSubtitleLocalizer(directory: subtitleRoot),
      );
      addTearDown(() async {
        try {
          await dir.delete(recursive: true);
        } catch (_) {}
      });
      var loads = 0;

      final result = await service.launch(
        entries: [MediaEntry(url: 'http://h/dav/01.mp4', subtitle: sub)],
        sessionId: 'disabled-subtitle',
        webDavFontLoader: (url, {required maxBytes, required timeout}) async {
          loads++;
          return const [1];
        },
      );

      expect(loads, 0);
      expect(scriptArgOf(result.args), isNull);
      expect(subtitleRoot.listSync().whereType<File>(), isEmpty);
    });

    test('播放器启动失败会清理已下载的字幕文件', () async {
      final subtitleRoot = await Directory.systemTemp.createTemp(
        'sp_sub_failure_',
      );
      addTearDown(() async {
        if (await subtitleRoot.exists()) {
          try {
            await subtitleRoot.delete(recursive: true);
          } catch (_) {}
        }
      });
      final (service, dir) = await makeService(
        executable: p.join(
          Directory.systemTemp.path,
          'missing-mpv-subtitle-${DateTime.now().microsecondsSinceEpoch}.exe',
        ),
        subtitleLocalizer: WebDavSubtitleLocalizer(directory: subtitleRoot),
      );
      addTearDown(() async {
        try {
          await dir.delete(recursive: true);
        } catch (_) {}
      });
      var loads = 0;

      await expectLater(
        service.launch(
          entries: [MediaEntry(url: 'http://h/dav/01.mp4', subtitle: sub)],
          sessionId: 'failed-subtitle',
          webDavFontLoader: (url, {required maxBytes, required timeout}) async {
            loads++;
            return const [1, 2, 3];
          },
        ),
        throwsA(isA<Exception>()),
      );

      expect(loads, 1);
      expect(
        subtitleRoot.existsSync()
            ? subtitleRoot.listSync(recursive: true).whereType<File>()
            : const <File>[],
        isEmpty,
      );
    });

    test('多集播放列表按集使用各自的本地字幕副本', () async {
      final subtitleRoot = await Directory.systemTemp.createTemp(
        'sp_sub_playlist_',
      );
      addTearDown(() => subtitleRoot.delete(recursive: true));
      final (service, dir) = await makeService(
        subtitleLocalizer: WebDavSubtitleLocalizer(directory: subtitleRoot),
      );
      addTearDown(() async {
        try {
          await dir.delete(recursive: true);
        } catch (_) {}
      });
      var loads = 0;

      final result = await service.launch(
        entries: [
          MediaEntry(url: 'http://h/dav/01.mp4', subtitle: sub),
          MediaEntry(url: 'http://h/dav/02.mp4', subtitle: subZh),
        ],
        sessionId: 'localized-playlist',
        webDavFontLoader: (url, {required maxBytes, required timeout}) async {
          loads++;
          return [loads];
        },
      );

      expect(loads, 2);
      final script = await File(scriptArgOf(result.args)!).readAsString();
      final localPaths = result.artifactPaths
          .where((path) => path.endsWith('.srt'))
          .toList();
      expect(localPaths, hasLength(2));
      for (final path in localPaths) {
        expect(script, contains(path.replaceAll('\\', '\\\\')));
      }
      expect(script, isNot(contains('http://h/dav/01.srt')));
      expect(script, isNot(contains('http://h/dav/02.chs.srt')));
    });

    test('隐式播放首集与自动切季字幕走同一本地化流程', () async {
      final subtitleRoot = await Directory.systemTemp.createTemp(
        'sp_sub_season_',
      );
      addTearDown(() => subtitleRoot.delete(recursive: true));
      final (service, dir) = await makeService(
        subtitleLocalizer: WebDavSubtitleLocalizer(directory: subtitleRoot),
      );
      addTearDown(() async {
        try {
          await dir.delete(recursive: true);
        } catch (_) {}
      });
      var loads = 0;
      final plan = ImplicitVideoPlan(
        items: [
          VideoQueueItem(
            versions: const [VideoQueueVersion(path: '01.mp4', name: '01.mp4')],
          ),
        ],
        index: 0,
        prepare: (version) async => const PreparedVideoItem(
          entry: MediaEntry(url: 'http://h/dav/01.mp4'),
        ),
        activated: (index, version) async {},
      );

      final result = await service.launch(
        entries: [
          MediaEntry(
            url: 'http://h/dav/01.mp4',
            catalogPath: '01.mp4',
            subtitle: sub,
          ),
        ],
        sessionId: 'localized-implicit',
        implicitPlan: plan,
        webDavFontLoader: (url, {required maxBytes, required timeout}) async {
          loads++;
          return [loads];
        },
      );

      expect(loads, 1);
      final current = result.args
          .where((arg) => arg.startsWith('--script='))
          .map((arg) => arg.substring('--script='.length))
          .firstWhere(
            (path) =>
                p.basename(path).startsWith('streampath-season-resources-') &&
                p.basename(path).contains('_current'),
          );
      final localPath = result.artifactPaths.firstWhere(
        (path) => path.endsWith('.srt'),
      );
      expect(
        await File(current).readAsString(),
        contains(localPath.replaceAll('\\', '\\\\')),
      );
    });

    test('自动切季的下一季字幕使用本地副本', () async {
      final subtitleRoot = await Directory.systemTemp.createTemp(
        'sp_sub_next_season_',
      );
      addTearDown(() => subtitleRoot.delete(recursive: true));
      final (service, dir) = await makeService(
        autoSeasonTransitionEnabled: true,
        subtitleLocalizer: WebDavSubtitleLocalizer(directory: subtitleRoot),
      );
      addTearDown(() async {
        try {
          await dir.delete(recursive: true);
        } catch (_) {}
      });
      var loads = 0;

      final result = await service.launch(
        entries: const [MediaEntry(url: 'http://h/dav/01.mp4')],
        sessionId: 'localized-next-season',
        nextSeason: const SeasonPlaybackEntries(
          entries: [MediaEntry(url: 'http://h/dav/02.mp4', subtitle: subZh)],
        ),
        webDavFontLoader: (url, {required maxBytes, required timeout}) async {
          loads++;
          return [loads];
        },
      );

      expect(loads, 1);
      final next = result.args
          .where((arg) => arg.startsWith('--script='))
          .map((arg) => arg.substring('--script='.length))
          .firstWhere(
            (path) =>
                p.basename(path).startsWith('streampath-season-resources-') &&
                p.basename(path).contains('_next'),
          );
      final localPath = result.artifactPaths.firstWhere(
        (path) => path.endsWith('.srt'),
      );
      expect(
        await File(next).readAsString(),
        contains(localPath.replaceAll('\\', '\\\\')),
      );
    });

    test('自动注入和自动选择开启时以 select 模式加入匹配字幕', () async {
      final (service, _) = await makeService();
      final result = await service.launch(
        entries: [MediaEntry(url: 'http://h/dav/01.mp4', subtitle: sub)],
      );
      final scriptPath = scriptArgOf(result.args);
      expect(scriptPath, isNotNull, reason: '应注入 --script= 参数');
      final file = File(scriptPath!);
      expect(file.existsSync(), isTrue, reason: '脚本文件应已写入');
      final content = await file.readAsString();
      expect(content, contains('file-loaded'));
      expect(content, contains('local MODE = "select"'));
      expect(
        content,
        contains('mp.commandv("sub-add", URL, MODE, TITLE, LANG)'),
      );
      expect(content, contains('http://h/dav/01.srt'));
      expect(content, contains('01.srt'));
      expect(result.args, contains('--sub-auto=no'));
      expect(result.args.any((a) => a.startsWith('--sub-file=')), isFalse);
      // mpv 注入 named pipe IPC 参数（实时状态/进度通道；pipe 名唯一）。
      expect(
        result.args.any(
          (a) =>
              a.startsWith('--input-ipc-server=') &&
              a.contains(r'\\.\pipe\mpvsocket_'),
        ),
        isTrue,
        reason: '应注入唯一的 mpv IPC pipe 参数',
      );
    });

    test('两次 launch 生成不同的 IPC pipe 名（防串台）', () async {
      final (service, _) = await makeService();
      String? pipeOf(PlayerLaunchResult r) {
        for (final a in r.args) {
          if (a.startsWith('--input-ipc-server=')) {
            return a.substring('--input-ipc-server='.length);
          }
        }
        return null;
      }

      final first = await service.launch(
        entries: const [MediaEntry(url: 'http://h/dav/01.mp4')],
      );
      final second = await service.launch(
        entries: const [MediaEntry(url: 'http://h/dav/01.mp4')],
      );
      final p1 = pipeOf(first);
      final p2 = pipeOf(second);
      expect(p1, isNotNull);
      expect(p2, isNotNull);
      expect(p1, isNot(p2), reason: '每次播放 pipe 名应唯一');
      expect(
        p1,
        matches(RegExp(r'^\\\\.\\pipe\\mpvsocket_\d+_\d+$')),
        reason: 'pipe 名应包含进程时间 nonce 与单调序号，避免应用重启后复用',
      );
    });

    test('同一 sessionId 重启时所有磁盘工件使用新 epoch', () async {
      var currentPid = 0;
      final controller = PlayerProcessController(
        snapshotLoader: (pid) async {
          currentPid = pid;
          return PlayerProcessLookupResult.found(
            PlayerProcessIdentity(
              pid: pid,
              executablePath: r'C:\TestMPV\mpv.exe',
              creationTime: pid + 1000,
            ),
          );
        },
        pipeServerPidLoader: (_) async => currentPid,
        processTreeTerminator: (_) async => true,
      );
      final (service, dir) = await makeService(processController: controller);
      addTearDown(() async {
        await service.terminateSession('stable-session');
        try {
          await dir.delete(recursive: true);
        } catch (_) {}
      });

      final first = await service.launch(
        entries: const [MediaEntry(url: 'http://h/dav/01.mp4')],
        sessionId: 'stable-session',
      );
      expect(
        await service.terminateSession('stable-session'),
        PlayerTerminationOutcome.terminated,
      );
      await File(first.statusFilePath!).writeAsString('0\nold-url\n1\n');
      await File(first.commandFilePath!).writeAsString('pause');
      await File(
        first.progressFilePath!,
      ).writeAsString('{"outcome":"position","reason":"error"}\n');

      final second = await service.launch(
        entries: const [MediaEntry(url: 'http://h/dav/01.mp4')],
        sessionId: 'stable-session',
      );

      expect(second.statusFilePath, isNot(first.statusFilePath));
      expect(second.commandFilePath, isNot(first.commandFilePath));
      expect(second.progressFilePath, isNot(first.progressFilePath));
      final firstScripts = first.args
          .where((arg) => arg.startsWith('--script='))
          .toSet();
      final secondScripts = second.args
          .where((arg) => arg.startsWith('--script='))
          .toSet();
      expect(firstScripts.intersection(secondScripts), isEmpty);
      expect(await File(first.commandFilePath!).readAsString(), 'pause');
    });

    test('Process.start 失败后清理本次已生成的视频脚本工件', () async {
      final missing = p.join(
        Directory.systemTemp.path,
        'missing-mpv-${DateTime.now().microsecondsSinceEpoch}.exe',
      );
      final (service, dir) = await makeService(executable: missing);
      addTearDown(() async {
        try {
          await dir.delete(recursive: true);
        } catch (_) {}
      });

      await expectLater(
        service.launch(
          entries: const [MediaEntry(url: 'http://h/dav/01.mp4')],
          sessionId: 'failed-launch',
        ),
        throwsA(isA<Exception>()),
      );

      final watchLater = Directory(p.join(dir.path, 'wl'));
      final artifacts = watchLater.existsSync()
          ? watchLater
                .listSync()
                .whereType<File>()
                .map((file) => p.basename(file.path))
                .where((name) => name.startsWith('streampath-'))
                .toList()
          : const <String>[];
      expect(artifacts, isEmpty);
    });

    test('默认目录多集续播启动失败会清理 cache 与 watch_later 的本代工件', () async {
      final nonce = DateTime.now().microsecondsSinceEpoch;
      final sessionId = 'default-base-leak-$nonce';
      final missing = p.join(
        Directory.systemTemp.path,
        'missing-mpv-default-base-$nonce.exe',
      );
      final (service, dir) = await makeService(
        executable: missing,
        useDefaultWatchLaterDirectory: true,
      );
      final cache = await AppPaths.cacheDirectory();
      final watchLater = Directory(p.join(cache.path, 'mpv-watch-later'));

      Iterable<File> ownedArtifacts() sync* {
        for (final base in [cache, watchLater]) {
          if (!base.existsSync()) continue;
          yield* base.listSync().whereType<File>().where(
            (file) => p.basename(file.path).contains(sessionId),
          );
        }
      }

      addTearDown(() async {
        for (final file in ownedArtifacts().toList()) {
          try {
            await file.delete();
          } catch (_) {}
        }
        try {
          await dir.delete(recursive: true);
        } catch (_) {}
      });

      await expectLater(
        service.launch(
          entries: const [
            MediaEntry(url: 'http://h/dav/01.mp4'),
            MediaEntry(url: 'http://h/dav/02.mp4'),
          ],
          sessionId: sessionId,
          resumeSeconds: 30,
          username: 'guest',
          password: '',
        ),
        throwsA(isA<Exception>()),
      );

      expect(ownedArtifacts(), isEmpty);
    });

    test('终止只经过注入的完整进程身份边界，不调用真实 taskkill', () async {
      var currentPid = 0;
      var terminateCalls = 0;
      final controller = PlayerProcessController(
        snapshotLoader: (pid) async {
          currentPid = pid;
          return PlayerProcessLookupResult.found(
            PlayerProcessIdentity(
              pid: pid,
              executablePath: r'C:\TestMPV\mpv.exe',
              creationTime: 133700000000000010,
            ),
          );
        },
        pipeServerPidLoader: (_) async => currentPid,
        processTreeTerminator: (_) async {
          terminateCalls++;
          return true;
        },
      );
      final (service, _) = await makeService(processController: controller);

      final result = await service.launch(
        entries: const [MediaEntry(url: 'http://h/dav/01.mp4')],
        sessionId: 'safe-process',
      );
      expect(result.processIdentity?.pid, result.process.pid);
      expect(result.processIdentity?.executablePath, r'C:\TestMPV\mpv.exe');
      expect(result.processIdentity?.creationTime, 133700000000000010);

      final outcome = await service.terminateSession('safe-process');

      expect(outcome, PlayerTerminationOutcome.terminated);
      expect(terminateCalls, 1);
    });

    test('并发终止保持同一 runtime 并只执行一次身份终止', () async {
      var currentPid = 0;
      var terminateCalls = 0;
      final allowTermination = Completer<bool>();
      final controller = PlayerProcessController(
        snapshotLoader: (pid) async {
          currentPid = pid;
          return PlayerProcessLookupResult.found(
            PlayerProcessIdentity(
              pid: pid,
              executablePath: r'C:\TestMPV\mpv.exe',
              creationTime: 133700000000000012,
            ),
          );
        },
        pipeServerPidLoader: (_) async => currentPid,
        processTreeTerminator: (_) async {
          terminateCalls++;
          return allowTermination.future;
        },
      );
      final (service, dir) = await makeService(processController: controller);
      addTearDown(() async {
        if (!allowTermination.isCompleted) allowTermination.complete(true);
        try {
          await dir.delete(recursive: true);
        } catch (_) {}
      });
      await service.launch(
        entries: const [MediaEntry(url: 'http://h/dav/01.mp4')],
        sessionId: 'coalesced-termination',
      );

      final first = service.terminateSession('coalesced-termination');
      final second = service.terminateSession('coalesced-termination');
      await Future<void>.delayed(const Duration(milliseconds: 250));
      expect(terminateCalls, 1);
      allowTermination.complete(true);

      expect(await first, PlayerTerminationOutcome.terminated);
      expect(await second, PlayerTerminationOutcome.terminated);
      expect(terminateCalls, 1);
    });

    test('同 session 双启动在旧探活阻塞时由后进入请求保持所有权', () async {
      const legacyPid = 41001;
      final probeStarted = Completer<void>();
      final releaseProbe = Completer<PlayerProcessLookupResult>();
      final lookups = <int, int>{};
      var latestPid = legacyPid;
      final controller = PlayerProcessController(
        snapshotLoader: (pid) {
          final count = lookups.update(
            pid,
            (value) => value + 1,
            ifAbsent: () => 1,
          );
          if (pid == legacyPid && count == 1) {
            probeStarted.complete();
            return releaseProbe.future;
          }
          if (pid == legacyPid || count > 1) {
            return Future.value(const PlayerProcessLookupResult.notFound());
          }
          latestPid = pid;
          return Future.value(
            PlayerProcessLookupResult.found(
              PlayerProcessIdentity(
                pid: pid,
                executablePath: r'C:\TestMPV\mpv.exe',
                creationTime: pid + 7000,
              ),
            ),
          );
        },
        pipeServerPidLoader: (_) async => latestPid,
        processTreeTerminator: (_) async => true,
      );
      final (service, dir) = await makeService(processController: controller);
      addTearDown(() async {
        if (!releaseProbe.isCompleted) {
          releaseProbe.complete(const PlayerProcessLookupResult.notFound());
        }
        await service.terminateSession('launch-race');
        try {
          await dir.delete(recursive: true);
        } catch (_) {}
      });
      await service.restoreSession(
        sessionId: 'launch-race',
        pid: legacyPid,
        executablePath: r'C:\TestMPV\legacy.exe',
        creationTime: 70001,
        ipcPipeName: r'\\.\pipe\legacy-launch-race',
      );

      final stale = service.launch(
        entries: const [MediaEntry(url: 'http://h/dav/old.mp4')],
        sessionId: 'launch-race',
      );
      await probeStarted.future;
      final current = await service.launch(
        entries: const [MediaEntry(url: 'http://h/dav/new.mp4')],
        sessionId: 'launch-race',
      );
      releaseProbe.complete(const PlayerProcessLookupResult.notFound());

      await expectLater(stale, throwsA(isA<Exception>()));
      expect(current.sessionId, 'launch-race');
    });

    test('launch 探活阻塞期间 terminate 会取消尚未注册的启动', () async {
      const legacyPid = 41002;
      final probeStarted = Completer<void>();
      final releaseProbe = Completer<PlayerProcessLookupResult>();
      var legacyLookups = 0;
      final controller = PlayerProcessController(
        snapshotLoader: (pid) {
          if (pid == legacyPid && legacyLookups++ == 0) {
            probeStarted.complete();
            return releaseProbe.future;
          }
          return Future.value(const PlayerProcessLookupResult.notFound());
        },
        pipeServerPidLoader: (_) async => null,
        processTreeTerminator: (_) async => true,
      );
      final (service, dir) = await makeService(processController: controller);
      addTearDown(() async {
        if (!releaseProbe.isCompleted) {
          releaseProbe.complete(const PlayerProcessLookupResult.notFound());
        }
        await service.terminateSession('terminate-during-launch');
        try {
          await dir.delete(recursive: true);
        } catch (_) {}
      });
      await service.restoreSession(
        sessionId: 'terminate-during-launch',
        pid: legacyPid,
        executablePath: r'C:\TestMPV\legacy.exe',
        creationTime: 70002,
        ipcPipeName: r'\\.\pipe\legacy-terminate-launch',
      );

      final pending = service.launch(
        entries: const [MediaEntry(url: 'http://h/dav/new.mp4')],
        sessionId: 'terminate-during-launch',
      );
      await probeStarted.future;
      await service.terminateSession('terminate-during-launch');
      releaseProbe.complete(const PlayerProcessLookupResult.notFound());

      await expectLater(pending, throwsA(isA<Exception>()));
    });

    test('旧持久会话只有 PID 和 pipe 时拒绝终止', () async {
      var terminateCalls = 0;
      final controller = PlayerProcessController(
        snapshotLoader: (pid) async => PlayerProcessLookupResult.found(
          PlayerProcessIdentity(
            pid: pid,
            executablePath: r'C:\TestMPV\mpv.exe',
            creationTime: 133700000000000011,
          ),
        ),
        pipeServerPidLoader: (_) async => 12121,
        processTreeTerminator: (_) async {
          terminateCalls++;
          return true;
        },
      );
      final (service, _) = await makeService(processController: controller);
      await service.restoreSession(
        sessionId: 'legacy-process',
        pid: 12121,
        ipcPipeName: r'\\.\pipe\legacy-process',
      );

      expect(await service.isPlayerRunning('legacy-process'), isTrue);
      final outcome = await service.terminateSession('legacy-process');

      expect(outcome, PlayerTerminationOutcome.refused);
      expect(terminateCalls, 0);
    });

    test('MPV 已关闭并重启后，无 PID 的继续播放会话可直接再次启动', () async {
      // 回归：用户关闭 MPV 后监控收敛会清空历史的 pid/pipe 但保留记录；
      // 应用重启后该历史被 restoreSession 恢复为无 PID 的幽灵会话。
      // 点击继续播放必须直接放行，而不是提示「该播放会话仍在运行」。
      var lookups = 0;
      final controller = PlayerProcessController(
        snapshotLoader: (pid) async {
          lookups++;
          return lookups == 1
              ? PlayerProcessLookupResult.found(
                  PlayerProcessIdentity(
                    pid: pid,
                    executablePath: r'C:\TestMPV\mpv.exe',
                    creationTime: pid + 9600,
                  ),
                )
              : const PlayerProcessLookupResult.notFound();
        },
        pipeServerPidLoader: (_) async => null,
        processTreeTerminator: (_) async => true,
      );
      final (service, dir) = await makeService(processController: controller);
      addTearDown(() async {
        await service.terminateSession('resume-after-restart');
        try {
          await dir.delete(recursive: true);
        } catch (_) {}
      });
      await service.restoreSession(
        sessionId: 'resume-after-restart',
        pid: null,
        executablePath: null,
        creationTime: null,
        ipcPipeName: null,
        launchEpoch: 'stale-epoch',
      );

      final result = await service.launch(
        entries: const [MediaEntry(url: 'http://h/dav/01.mp4')],
        sessionId: 'resume-after-restart',
      );

      expect(result.sessionId, 'resume-after-restart');
      expect(result.launchEpoch, isNot('stale-epoch'));

      // 幽灵会话已被释放并替换：再次点击继续播放同样直接放行。
      final second = await service.launch(
        entries: const [MediaEntry(url: 'http://h/dav/02.mp4')],
        sessionId: 'resume-after-restart',
      );
      expect(second.launchEpoch, isNot(result.launchEpoch));
    });

    test('两个显式会话使用完全独立的 IPC、状态文件和播放列表资源', () async {
      final (service, _) = await makeService();
      const entries = [
        MediaEntry(url: 'http://h/dav/01.mp4', title: 'S01E01.mkv'),
        MediaEntry(url: 'http://h/dav/02.mp4', title: 'S01E02.mkv'),
      ];

      final first = await service.launch(
        entries: entries,
        sessionId: 'first-session',
      );
      final second = await service.launch(
        entries: entries,
        sessionId: 'second-session',
      );

      expect(first.sessionId, 'first-session');
      expect(second.sessionId, 'second-session');
      expect(first.ipcPipeName, isNot(second.ipcPipeName));
      expect(first.statusFilePath, isNot(second.statusFilePath));
      expect(first.commandFilePath, isNot(second.commandFilePath));
      expect(first.progressFilePath, isNot(second.progressFilePath));
      expect(first.progressFilePath, contains('first-session'));
      expect(second.progressFilePath, contains('second-session'));

      String playlistPath(PlayerLaunchResult result) => result.args
          .firstWhere((arg) => arg.startsWith('--playlist='))
          .substring('--playlist='.length);
      expect(playlistPath(first), contains('first-session'));
      expect(playlistPath(second), contains('second-session'));
      expect(playlistPath(first), isNot(playlistPath(second)));

      final firstScripts = first.args
          .where((arg) => arg.startsWith('--script='))
          .toList();
      final secondScripts = second.args
          .where((arg) => arg.startsWith('--script='))
          .toList();
      expect(firstScripts, isNotEmpty);
      expect(secondScripts, isNotEmpty);
      expect(
        firstScripts.every((arg) => arg.contains('first-session')),
        isTrue,
      );
      expect(
        secondScripts.every((arg) => arg.contains('second-session')),
        isTrue,
      );
      expect(firstScripts.toSet().intersection(secondScripts.toSet()), isEmpty);
    });

    test('mpv 无字幕时不注入字幕脚本（但注入状态上报脚本）', () async {
      final (service, _) = await makeService();
      final result = await service.launch(
        entries: const [MediaEntry(url: 'http://h/dav/01.mp4')],
      );
      expect(scriptArgOf(result.args), isNull, reason: '无字幕脚本');
      final currentPath = currentScriptOf(result.args);
      expect(currentPath, isNotNull, reason: '单集也注入 current.lua（暂停/开始状态同步）');
      // 关键防回归：idle-active 写 -1 播完标记必须受 has_loaded 约束，
      // 防止启动瞬间（未加载文件）误写 -1 导致 UI 误清「继续播放」历史。
      final content = await File(currentPath!).readAsString();
      expect(content, contains('has_loaded'));
      expect(content, contains('if val and has_loaded and QUEUE == "" then'));
      expect(content, contains('local PROGRESS ='));
      expect(content, contains('mp.register_event("end-file"'));
    });

    test('自动注入开启但自动选择关闭时以 auto 模式加入并恢复原字幕轨道', () async {
      final (service, _) = await makeService(subtitleAutoSelectEnabled: false);
      final result = await service.launch(
        entries: [MediaEntry(url: 'http://h/dav/01.mp4', subtitle: sub)],
      );
      final scriptPath = scriptArgOf(result.args);
      expect(scriptPath, isNotNull);
      final content = await File(scriptPath!).readAsString();
      expect(content, contains('local MODE = "auto"'));
      expect(
        content,
        contains('mp.commandv("sub-add", URL, MODE, TITLE, LANG)'),
      );
      expect(
        content,
        contains('local previous_sid = mp.get_property("sid", "no")'),
      );
      expect(content, contains('mp.set_property("sid", previous_sid)'));
      expect(content, isNot(contains('local MODE = "select"')));
      expect(result.args, contains('--sub-auto=no'));
      expect(result.args.any((a) => a.startsWith('--sub-file=')), isFalse);
    });

    test('自动注入关闭时不注入字幕参数、脚本或 mpv 自动搜索限制', () async {
      final (service, _) = await makeService(subtitleInjectionEnabled: false);
      final result = await service.launch(
        entries: [MediaEntry(url: 'http://h/dav/01.mp4', subtitle: sub)],
      );
      expect(scriptArgOf(result.args), isNull);
      expect(result.args.any((a) => a.startsWith('--sub-file=')), isFalse);
      expect(result.args, isNot(contains('--sub-auto=no')));
    });

    test('非 mpv 播放器不注入脚本', () async {
      final (service, _) = await makeService(executable: exe);
      final result = await service.launch(
        entries: [MediaEntry(url: 'http://h/dav/01.mp4', subtitle: sub)],
      );
      expect(scriptArgOf(result.args), isNull);
    });

    test('clearStaleFinishedMark：残留 -1 标记清除、正常状态保留', () async {
      final dir = Directory.systemTemp.createTempSync('sp_stale_');

      // 残留「已播完」标记（首行 -1）→ 应删除。
      final stale = File('${dir.path}${Platform.pathSeparator}stale.txt');
      stale.writeAsStringSync('-1\n\n');
      expect(await ExternalPlayerService.clearStaleFinishedMark(stale), isTrue);
      expect(stale.existsSync(), isFalse);

      // 正常状态文件（首行非 -1）→ 保留。
      final normal = File('${dir.path}${Platform.pathSeparator}normal.txt');
      normal.writeAsStringSync('0\nhttp://h/dav/01.mp4\n1');
      expect(
        await ExternalPlayerService.clearStaleFinishedMark(normal),
        isFalse,
      );
      expect(normal.existsSync(), isTrue);

      // 文件不存在 → 无操作。
      final missing = File('${dir.path}${Platform.pathSeparator}missing.txt');
      expect(
        await ExternalPlayerService.clearStaleFinishedMark(missing),
        isFalse,
      );
    });

    test('mpv 单集模板含 subfile 占位符时仍统一使用脚本注入', () async {
      final dir = Directory.systemTemp.createTempSync('sp_launch_');
      final cfg = StreamPathConfigStore.forPath(
        '${dir.path}${Platform.pathSeparator}cfg.json',
      );
      await cfg.save(
        StreamPathConfig.fromParts(
          PlayerConfig(
            name: 'mpv',
            executable: await createFakeMpv(dir),
            args: const ['--sub-file={subfile} --start={start}', '{url}'],
          ),
          const ConnectionConfig(),
        ),
      );
      final service = ExternalPlayerService(
        configStore: cfg,
        watchLaterDir: Directory('${dir.path}${Platform.pathSeparator}wl'),
      );
      final result = await service.launch(
        entries: [MediaEntry(url: 'http://h/dav/01.mp4', subtitle: sub)],
        resumeSeconds: null, // 无进度
      );
      expect(result.args.any((a) => a.startsWith('--sub-file=')), isFalse);
      expect(scriptArgOf(result.args), isNotNull, reason: '外挂字幕应由 Lua 脚本注入');
      // 无进度时禁用恢复并强制从头播放，而非沿用模板的空 --start=。
      expect(result.args, contains('--no-resume-playback'));
      expect(result.args, contains('--start=0'));
    });
  });

  group('launch 标题：mpv 显示当前集文件名而非长 URL', () {
    test('单集注入 --force-media-title 且 URL 原样保留', () async {
      final (service, _) = await makeService();
      final result = await service.launch(
        entries: const [
          MediaEntry(
            url: 'http://h/dav/1.EpisodeData/01.mp4',
            title: 'AIR －S01E01－微风~breeze~.mkv',
          ),
        ],
      );
      expect(
        result.args,
        contains('--force-media-title=AIR －S01E01－微风~breeze~.mkv'),
      );
      expect(
        result.args,
        contains('http://h/dav/1.EpisodeData/01.mp4'),
        reason: '直链播放地址必须保持不变',
      );
    });

    test('单集 title 缺省时回退 URL 末段文件名', () async {
      final (service, _) = await makeService();
      final result = await service.launch(
        entries: const [MediaEntry(url: 'http://h/dav/01.mp4')],
      );
      expect(result.args, contains('--force-media-title=01.mp4'));
    });

    test('单个本地或离线缓存文件保留条目标题和单文件起播参数', () async {
      final (service, dir) = await makeService();
      final path = '${dir.path}${Platform.pathSeparator}缓存影片 #%.mkv';
      const title = 'StreamPath 显示标题';
      final result = await service.launch(
        entries: [MediaEntry(url: path, title: title, subtitle: sub)],
        resumeSeconds: 90,
      );
      final playlistArg = result.args.singleWhere(
        (arg) => arg.startsWith('--playlist='),
      );
      final m3u = File(playlistArg.substring('--playlist='.length));
      final lines = await m3u.readAsLines();
      expect(lines, contains('#EXTINF:0,$title'));
      expect(lines.last, path);
      expect(result.args, contains('--force-media-title=$title'));
      expect(result.args, contains('--start=90'));
      expect(result.args, isNot(contains(path)));
      final subtitleScript = File(scriptArgOf(result.args)!);
      expect(await subtitleScript.readAsString(), contains('sub-add'));
    });

    test('本地单文件保留内嵌 URL 的自定义启动参数', () async {
      final (service, dir) = await makeService(
        args: ['--title={url}', '{url}'],
      );
      final path = '${dir.path}${Platform.pathSeparator}original.mkv';
      final result = await service.launch(
        entries: [MediaEntry(url: path, title: 'StreamPath 显示标题')],
      );
      expect(result.args, containsAll(['--title=$path', path]));
      expect(result.args.any((arg) => arg.startsWith('--playlist=')), isFalse);
    });

    test('非 mpv 播放器不注入标题参数', () async {
      final (service, _) = await makeService(executable: exe);
      final result = await service.launch(
        entries: const [
          MediaEntry(url: 'http://h/dav/01.mp4', title: '01.mp4'),
        ],
      );
      expect(
        result.args.any((a) => a.contains('--force-media-title')),
        isFalse,
      );
    });
  });

  group('TS 时间轴与续播（不复现 1.084s 起点）', () {
    test('TS 无进度时只重定位时间轴，不注入 --start=0 seek', () async {
      final (service, _) = await makeService();
      final result = await service.launch(
        entries: const [MediaEntry(url: 'http://h/dav/movie.m2ts')],
        resumeSeconds: null,
      );

      expect(result.args, contains('--rebase-start-time=yes'));
      expect(result.args, contains('--no-resume-playback'));
      expect(result.args, isNot(contains('--start=0')));
    });

    test('TS 单集上次进度仍按重定位后的相对秒数恢复', () async {
      final (service, _) = await makeService();
      final result = await service.launch(
        entries: const [MediaEntry(url: 'http://h/dav/movie.ts')],
        resumeSeconds: 90,
      );

      expect(result.args, contains('--rebase-start-time=yes'));
      expect(result.args, contains('--start=90'));
      expect(result.args, isNot(contains('--start=0')));
    });

    test('TS 多集上次进度写入起点集 watch_later', () async {
      final (service, dir) = await makeService();
      const startUrl = 'http://h/dav/02.m2ts';
      final result = await service.launch(
        entries: const [
          MediaEntry(url: 'http://h/dav/01.m2ts'),
          MediaEntry(url: startUrl),
        ],
        playlistStart: 1,
        resumeSeconds: 90,
      );

      final watchLater = File(
        '${dir.path}${Platform.pathSeparator}wl'
        '${Platform.pathSeparator}${MpvWatchLaterSync.md5FileName(startUrl)}',
      );
      expect(result.args, contains('--rebase-start-time=yes'));
      expect(result.args, isNot(contains('--start=0')));
      expect(await watchLater.readAsString(), contains('start=90'));
    });
  });

  group('launch 多集：m3u 播放列表 + sub-add 脚本 + 预写 watch_later 续播', () {
    test('多集生成 m3u（EXTINF 标题 + EXTVLCOPT + 直链 URL）并注入播放列表脚本', () async {
      final (service, dir) = await makeService();
      final result = await service.launch(
        entries: const [
          MediaEntry(
            url: 'http://h/dav/1.EpisodeData/01.mp4',
            title: 'AIR S01E01.mkv',
            subtitle: sub,
          ),
          MediaEntry(url: 'http://h/dav/1.EpisodeData/02.mp4'),
          MediaEntry(url: 'http://h/dav/1.EpisodeData/03.mp4', subtitle: subZh),
        ],
      );
      // M3U 保存播放项标题与原始直链。
      final m3u = File(
        result.args
            .singleWhere((argument) => argument.startsWith('--playlist='))
            .substring('--playlist='.length),
      );
      expect(m3u.existsSync(), isTrue, reason: '应生成 m3u 播放列表');
      final content = await m3u.readAsString();
      expect(content, startsWith('#EXTM3U'));
      expect(content, contains('#EXTINF:0,AIR S01E01.mkv'));
      expect(content, contains('#EXTVLCOPT:force-media-title=AIR S01E01.mkv'));
      expect(
        content,
        contains('#EXTINF:0,02.mp4'),
        reason: '无 title 的集回退 URL 末段文件名',
      );
      expect(content, contains('http://h/dav/1.EpisodeData/01.mp4'));
      expect(content, contains('http://h/dav/1.EpisodeData/02.mp4'));
      expect(content, contains('http://h/dav/1.EpisodeData/03.mp4'));
      // 参数：--playlist 指向 m3u，不再逐集传 URL。
      expect(result.args, contains('--playlist=${m3u.path}'));
      expect(result.args.any((a) => a.contains('http://h/')), isFalse);
      expect(result.args.any((a) => a.contains('--{')), isFalse);
      // 字幕脚本仍按 playlist-pos 注入（含每集字幕映射）。
      final scriptPath = scriptArgOf(result.args);
      expect(scriptPath, isNotNull);
      final subScript = await File(scriptPath!).readAsString();
      expect(subScript, contains('SUBS[0] = "http://h/dav/01.srt"'));
      expect(subScript, contains('SUBS[2] = "http://h/dav/02.chs.srt"'));
      expect(subScript, contains('local MODE = "select"'));
      expect(subScript, contains('register_event("file-loaded"'));
      expect(subScript, contains('get_property_number("playlist-pos", -1)'));
      expect(
        subScript,
        contains('local url = routed and routed.url or SUBS[pos]'),
      );
      expect(
        subScript,
        matches(
          r'mp\.commandv\("sub-add", url, MODE, routed and routed\.name or '
          r'TITLES\[pos\],\s+routed and routed\.lang or LANGS\[pos\]\)',
        ),
      );
      expect(
        subScript,
        contains('if MODE == "auto" then'),
        reason: '自动选择开启时恢复 sid 的分支存在但不会执行',
      );
      expect(subScript, isNot(contains('SUBS[1]')));
      expect(result.args, contains('--sub-auto=no'));
      expect(result.args.any((a) => a.contains('--sub-file')), isFalse);
      // 无进度时禁用恢复并强制从头；不出现其他 --start 值。
      expect(result.args, contains('--no-resume-playback'));
      expect(result.args.where((a) => a.contains('--start=')).toList(), [
        '--start=0',
      ]);
    });

    test('关闭自动选择后，自动切集仍按 playlist-pos 逐集注入匹配字幕', () async {
      final (service, _) = await makeService(subtitleAutoSelectEnabled: false);
      final result = await service.launch(
        entries: const [
          MediaEntry(url: 'http://h/dav/S01E01.mkv', subtitle: sub),
          MediaEntry(url: 'http://h/dav/S01E02.mkv', subtitle: subZh),
        ],
      );
      final scriptPath = scriptArgOf(result.args);
      expect(scriptPath, isNotNull);
      final content = await File(scriptPath!).readAsString();
      expect(content, contains('local MODE = "auto"'));
      expect(content, contains('SUBS[0] = "http://h/dav/01.srt"'));
      expect(content, contains('SUBS[1] = "http://h/dav/02.chs.srt"'));
      expect(content, contains('register_event("file-loaded"'));
      expect(content, contains('get_property_number("playlist-pos", -1)'));
      expect(
        content,
        contains('local url = routed and routed.url or SUBS[pos]'),
      );
      expect(
        content,
        matches(
          r'mp\.commandv\("sub-add", url, MODE, routed and routed\.name or '
          r'TITLES\[pos\],\s+routed and routed\.lang or LANGS\[pos\]\)',
        ),
      );
      expect(content, contains('mp.set_property("sid", previous_sid)'));
    });

    test('多集注入标题兜底脚本（老版本 mpv 用）', () async {
      final (service, _) = await makeService();
      final result = await service.launch(
        entries: const [
          MediaEntry(
            url: 'http://h/dav/1.EpisodeData/AIR S01E01.mkv',
            title: 'AIR S01E01.mkv',
          ),
          MediaEntry(url: 'http://h/dav/1.EpisodeData/02.mp4'),
        ],
      );
      String? titlesScript;
      for (final a in result.args) {
        if (!a.startsWith('--script=')) continue;
        final path = a.substring('--script='.length);
        if (!p.basename(path).startsWith('streampath-titles-')) continue;
        titlesScript = path;
        break;
      }
      expect(titlesScript, isNotNull, reason: '应注入标题兜底脚本');
      final content = await File(titlesScript!).readAsString();
      // 自动切集检测上报脚本也应注入（多集模式）。
      String? currentScript;
      for (final a in result.args) {
        if (!a.startsWith('--script=')) continue;
        final path = a.substring('--script='.length);
        if (!p.basename(path).startsWith('streampath-current-')) continue;
        currentScript = path;
        break;
      }
      expect(currentScript, isNotNull, reason: '应注入当前播放状态上报脚本');
      final currentContent = await File(currentScript!).readAsString();
      expect(currentContent, contains('playlist-pos'));
      expect(currentContent, contains('file-loaded'));
      expect(currentContent, contains('mpv-current-'));
      // 下边栏同步：暂停状态上报 + 命令执行 + 退出/空闲复位。
      expect(currentContent, contains('observe_property("pause"'));
      expect(currentContent, contains('mpv-command-'));
      expect(currentContent, contains('add_periodic_timer'));
      expect(currentContent, contains('set_property_bool("pause", true)'));
      expect(currentContent, contains('set_property_bool("pause", false)'));
      expect(currentContent, contains('get_property_number("time-pos"'));
      expect(currentContent, contains('get_property_number("duration"'));
      expect(currentContent, contains('register_event("shutdown"'));
      expect(currentContent, contains('idle-active'));
      // 播放列表播完（最后一个视频结束）时写 pos=-1 标记，
      // 软件据此清除「继续播放」历史。
      expect(currentContent, contains('-1'));
      expect(content, contains('TITLES[0] = "AIR S01E01.mkv"'));
      expect(
        content,
        contains('TITLES[1] = "02.mp4"'),
        reason: '无 title 的集回退 URL 末段文件名',
      );
      expect(content, contains('force-media-title'));
      expect(content, contains('file-loaded'));
    });

    test('多集且首集有进度时预写 watch_later 文件（mpv 原生恢复续播）', () async {
      final (service, dir) = await makeService();
      const url = 'http://h/dav/01.mp4';
      await service.launch(
        entries: const [
          MediaEntry(url: url),
          MediaEntry(url: 'http://h/dav/02.mp4'),
        ],
        resumeSeconds: 90,
      );
      final wlFile = File(
        '${dir.path}${Platform.pathSeparator}wl'
        '${Platform.pathSeparator}${MpvWatchLaterSync.md5FileName(url)}',
      );
      expect(wlFile.existsSync(), isTrue, reason: '应预写首集 watch_later');
      expect(await wlFile.readAsString(), contains('start=90'));
    });

    test('playlistStart>0 时续播预写的是播放起点集的 watch_later', () async {
      final (service, dir) = await makeService();
      const firstUrl = 'http://h/dav/01.mp4';
      const startUrl = 'http://h/dav/02.mp4';
      await service.launch(
        entries: const [
          MediaEntry(url: firstUrl),
          MediaEntry(url: startUrl),
          MediaEntry(url: 'http://h/dav/03.mp4'),
        ],
        playlistStart: 1,
        resumeSeconds: 90,
      );
      // 起点集(第 2 集)的 watch_later 被预写,第 1 集不受影响。
      final startWl = File(
        '${dir.path}${Platform.pathSeparator}wl'
        '${Platform.pathSeparator}${MpvWatchLaterSync.md5FileName(startUrl)}',
      );
      expect(startWl.existsSync(), isTrue);
      expect(await startWl.readAsString(), contains('start=90'));
      final firstWl = File(
        '${dir.path}${Platform.pathSeparator}wl'
        '${Platform.pathSeparator}${MpvWatchLaterSync.md5FileName(firstUrl)}',
      );
      expect(firstWl.existsSync(), isFalse);
    });

    test('无续播进度时清除起点集旧 watch_later（已看完的集从头播）', () async {
      final (service, dir) = await makeService();
      const startUrl = 'http://h/dav/02.mp4';
      final wlDir = Directory('${dir.path}${Platform.pathSeparator}wl');
      wlDir.createSync(recursive: true);
      // 模拟旧 watch_later：位置在片尾（会导致 mpv 秒切下一集）。
      final wlFile = File(
        '${wlDir.path}${Platform.pathSeparator}${MpvWatchLaterSync.md5FileName(startUrl)}',
      );
      wlFile.writeAsStringSync('start=3599');

      await service.launch(
        entries: const [
          MediaEntry(url: 'http://h/dav/01.mp4'),
          MediaEntry(url: startUrl),
        ],
        playlistStart: 1,
        resumeSeconds: null, // 已看完 → 从头播
      );
      expect(
        wlFile.existsSync(),
        isFalse,
        reason: '旧 watch_later 应被清除,mpv 从头播放该集',
      );
    });

    test('清除 watch_later 兼容 sanitize 命名（注释行匹配兜底）', () async {
      final (service, dir) = await makeService();
      const startUrl = 'http://h/dav/02.mp4';
      final wlDir = Directory('${dir.path}${Platform.pathSeparator}wl');
      wlDir.createSync(recursive: true);
      // 文件名不是 MD5（模拟 --write-filename-in-watch-later-config），
      // 但首行注释引用了该 URL。
      File(
        '${wlDir.path}${Platform.pathSeparator}wl_02.mp4',
      ).writeAsStringSync('# $startUrl\nstart=3599\n');

      await service.launch(
        entries: const [
          MediaEntry(url: 'http://h/dav/01.mp4'),
          MediaEntry(url: startUrl),
        ],
        playlistStart: 1,
        resumeSeconds: null,
      );
      expect(
        File('${wlDir.path}${Platform.pathSeparator}wl_02.mp4').existsSync(),
        isFalse,
        reason: '扫描兜底应删除注释匹配的旧 watch_later',
      );
    });

    test('多集无进度时不写 watch_later 且强制 --start=0（第一次点击即从头播）', () async {
      final (service, dir) = await makeService();
      const url = 'http://h/dav/01.mp4';
      final result = await service.launch(
        entries: const [
          MediaEntry(url: url),
          MediaEntry(url: 'http://h/dav/02.mp4'),
        ],
        resumeSeconds: null,
      );
      expect(
        result.args,
        contains('--no-resume-playback'),
        reason: '禁用 watch_later 恢复,即使旧记录残留也从头播放',
      );
      expect(result.args, contains('--start=0'));
      final wlFile = File(
        '${dir.path}${Platform.pathSeparator}wl'
        '${Platform.pathSeparator}${MpvWatchLaterSync.md5FileName(url)}',
      );
      expect(wlFile.existsSync(), isFalse);
    });

    test('预写 watch_later 保留已有记录并更新 start 行', () async {
      final (service, dir) = await makeService();
      const url = 'http://h/dav/01.mp4';
      final wlDir = Directory('${dir.path}${Platform.pathSeparator}wl');
      wlDir.createSync(recursive: true);
      final wlFile = File(
        '${wlDir.path}${Platform.pathSeparator}${MpvWatchLaterSync.md5FileName(url)}',
      );
      wlFile.writeAsStringSync('sid=1\nstart=30\n');

      await service.launch(
        entries: const [
          MediaEntry(url: url),
          MediaEntry(url: 'http://h/dav/02.mp4'),
        ],
        resumeSeconds: 120,
      );
      final content = await wlFile.readAsString();
      expect(content, contains('sid=1'), reason: '其他记录应保留');
      expect(content, contains('start=120'), reason: 'start 行应更新');
      expect(content.contains('start=30'), isFalse);
    });
  });

  group('启动参数分类注入', () {
    const shaderArg =
        '--glsl-shaders=~~/shaders/Anime4K/Anime4K_Clamp_Highlights.glsl';
    const categoryArgs = [shaderArg, '--sub-file={subfile}', '{url}'];

    const scheme = MpvScheme(
      'anime',
      'Anime4K',
      r'D:\配置\动漫  {url}',
      profile: 'anime',
    );

    test('自动方案按列表实际起点的来源路径匹配并保留字面目录', () async {
      final (service, dir) = await makeService(
        args: ['--config-dir=old', '--profile=old', ...categoryArgs],
        mpvSchemes: MpvSchemeSettings(
          schemes: [scheme],
          automatic: true,
          categoryIds: {MpvMediaCategory.animeSeries: scheme.id},
        ),
      );
      addTearDown(() => dir.delete(recursive: true));
      final queried = <(String, String)>[];
      service.mediaInfoResolver = (source, path) async {
        queried.add((source, path));
        return const PlaybackMediaInfo(isSeries: true, isAnime: true);
      };
      final result = await service.launch(
        webDavSourceId: 'video-source',
        playlistStart: 1,
        entries: const [
          MediaEntry(
            url: 'http://h/dav/movie.mkv',
            catalogPath: 'Movie/movie.mkv',
          ),
          MediaEntry(
            url: 'http://127.0.0.1/cache/episode.mkv',
            catalogPath: 'Anime/episode.strm',
          ),
        ],
      );
      expect(queried, [('video-source', 'Anime/episode.strm')]);
      expect(result.args.take(3), [
        '--config-dir=${scheme.directory}',
        '--profile=anime',
        shaderArg,
      ]);
      expect(
        result.args.where((arg) => arg.startsWith('--playlist=')),
        hasLength(1),
      );
      expect(result.args, contains('--playlist-start=1'));
      await service.waitForExitSync(result.sessionId);
    });

    test('分类查询失败时单文件沿用手动方案和真实媒体参数', () async {
      final (service, dir) = await makeService(
        args: ['--config-dir=old', '--profile=old', ...categoryArgs],
        mpvSchemes: MpvSchemeSettings(
          schemes: [scheme],
          automatic: true,
          manualId: scheme.id,
          categoryIds: {MpvMediaCategory.animeSeries: scheme.id},
        ),
      );
      addTearDown(() => dir.delete(recursive: true));
      service.mediaInfoResolver = (_, _) async =>
          throw const FormatException('broken metadata');
      final result = await service.launch(
        webDavSourceId: 'video-source',
        entries: const [
          MediaEntry(url: 'http://h/dav/one.mkv', catalogPath: 'one.mkv'),
        ],
      );
      expect(result.args.take(3), [
        '--config-dir=${scheme.directory}',
        '--profile=anime',
        shaderArg,
      ]);
      expect(result.args, contains('http://h/dav/one.mkv'));
      await service.waitForExitSync(result.sessionId);
    });

    test('非 MPV 以原模板打开指定起点并保留路径字面量', () async {
      const video = r'C:\媒体资料\本地视频  {片源} {start}.mkv';
      const subtitle = r'C:\媒体资料\字幕  {中文}.srt';
      final (service, dir) = await makeService(
        executable: exe,
        args: ['--config-dir=old', '--profile=old', '--sub={subfile}', '{url}'],
        mpvSchemes: MpvSchemeSettings(
          schemes: [scheme],
          automatic: true,
          manualId: scheme.id,
          categoryIds: {MpvMediaCategory.animeSeries: scheme.id},
        ),
      );
      addTearDown(() => dir.delete(recursive: true));
      var queries = 0;
      service.mediaInfoResolver = (_, _) async {
        ++queries;
        return const PlaybackMediaInfo(isSeries: true, isAnime: true);
      };
      final result = await service.launch(
        entries: const [
          MediaEntry(url: 'http://h/dav/one.mkv', catalogPath: 'one.mkv'),
          MediaEntry(
            url: video,
            catalogPath: 'two.mkv',
            subtitle: SubtitleItem(
              name: 'two.srt',
              url: subtitle,
              language: SubtitleLanguage.exact,
            ),
          ),
        ],
        playlistStart: 1,
      );
      expect(result.args, [
        '--config-dir=old',
        '--profile=old',
        '--sub=$subtitle',
        video,
      ]);
      expect(queries, 0);
      await service.waitForExitSync(result.sessionId);
    });

    test('全部注入开启时不查询元数据，附加参数照常注入', () async {
      var calls = 0;
      final (service, dir) = await makeService(args: categoryArgs);
      addTearDown(() async {
        try {
          await dir.delete(recursive: true);
        } catch (_) {}
      });
      service.mediaInfoResolver = (sourceId, path) async {
        calls++;
        return const PlaybackMediaInfo(isSeries: false, isAnime: false);
      };
      final result = await service.launch(
        entries: const [
          MediaEntry(url: 'http://h/dav/01.mkv', catalogPath: 'Anime/01.mkv'),
        ],
      );
      expect(result.args, contains(shaderArg));
      expect(calls, 0);
      await service.waitForExitSync(result.sessionId);
    });

    test('分类命中动漫时注入附加参数', () async {
      final (service, dir) = await makeService(
        args: categoryArgs,
        argInjectionAllEnabled: false,
        argInjectionAnimeEnabled: true,
      );
      addTearDown(() async {
        try {
          await dir.delete(recursive: true);
        } catch (_) {}
      });
      final lookups = <String>[];
      service.mediaInfoResolver = (sourceId, path) async {
        lookups.add('$sourceId|$path');
        return const PlaybackMediaInfo(isSeries: true, isAnime: true);
      };
      final result = await service.launch(
        entries: const [
          MediaEntry(url: 'http://h/dav/01.mkv', catalogPath: 'Anime/01.mkv'),
        ],
        webDavSourceId: 'dav',
      );
      expect(result.args, contains(shaderArg));
      expect(result.args, contains('http://h/dav/01.mkv'));
      expect(lookups, ['dav|Anime/01.mkv']);
      await service.waitForExitSync(result.sessionId);
    });

    test('分类未命中时只保留播放地址', () async {
      final (service, dir) = await makeService(
        args: categoryArgs,
        argInjectionAllEnabled: false,
        argInjectionAnimeEnabled: true,
      );
      addTearDown(() async {
        try {
          await dir.delete(recursive: true);
        } catch (_) {}
      });
      service.mediaInfoResolver = (sourceId, path) async =>
          const PlaybackMediaInfo(isSeries: false, isAnime: false);
      final result = await service.launch(
        entries: const [
          MediaEntry(url: 'http://h/dav/01.mkv', catalogPath: 'Movie/01.mkv'),
        ],
      );
      expect(result.args, isNot(contains(shaderArg)));
      expect(result.args, contains('http://h/dav/01.mkv'));
      await service.waitForExitSync(result.sessionId);
    });

    test('无元数据与无来源路径时按未命中处理', () async {
      for (final catalogPath in [null, 'Unknown/01.mkv']) {
        final (service, dir) = await makeService(
          args: categoryArgs,
          argInjectionAllEnabled: false,
          argInjectionAnimeEnabled: true,
        );
        addTearDown(() async {
          try {
            await dir.delete(recursive: true);
          } catch (_) {}
        });
        service.mediaInfoResolver = (sourceId, path) async => null;
        final result = await service.launch(
          entries: [
            MediaEntry(url: 'http://h/dav/01.mkv', catalogPath: catalogPath),
          ],
        );
        expect(result.args, isNot(contains(shaderArg)));
        expect(result.args, contains('http://h/dav/01.mkv'));
        await service.waitForExitSync(result.sessionId);
      }
    });

    test('多集列表命中动漫时静态参数进入全局参数', () async {
      final (service, dir) = await makeService(
        args: categoryArgs,
        argInjectionAllEnabled: false,
        argInjectionAnimeEnabled: true,
        autoSeasonTransitionEnabled: true,
      );
      addTearDown(() async {
        try {
          await dir.delete(recursive: true);
        } catch (_) {}
      });
      service.mediaInfoResolver = (sourceId, path) async =>
          const PlaybackMediaInfo(isSeries: true, isAnime: true);
      final result = await service.launch(
        entries: const [
          MediaEntry(url: 'http://h/dav/01.mkv', catalogPath: 'Anime/01.mkv'),
          MediaEntry(url: 'http://h/dav/02.mkv', catalogPath: 'Anime/02.mkv'),
        ],
      );
      expect(result.args, contains(shaderArg));
      expect(
        result.args.where((arg) => arg.startsWith('--playlist=')),
        hasLength(1),
      );
      await service.waitForExitSync(result.sessionId);
    });
  });
}
