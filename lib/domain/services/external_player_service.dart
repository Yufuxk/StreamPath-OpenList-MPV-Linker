import '../../data/models/video_queue.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:meta/meta.dart';
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:path/path.dart' as p;

import '../../core/cache/cache_retention_policy.dart';
import '../../core/errors/app_exception.dart';
import '../../core/utils/app_paths.dart';
import '../../core/utils/url_utils.dart';
import '../../data/local/stream_path_config_store.dart';
import '../../data/local/playback_progress_db.dart';
import '../../data/models/media_entry.dart';
import '../../data/models/episode_network_failure_mode.dart';
import '../../features/mpv_manager/mpv_launch_preview.dart';
import '../../data/models/media_source.dart';
import '../../data/models/subtitle_item.dart';
import '../../data/models/playback_media_entry.dart';
import '../../data/models/app_language.dart';
import '../../data/models/openlist_recovery_config.dart';
import '../../data/models/playback_media_info.dart';
import '../../data/models/player_config.dart';
import '../../features/cache_control/cache_policy_service.dart';
import '../../features/cache_control/providers/media_probe.dart';
import '../../features/cache_control/models/cache_policy_result.dart';
import '../../features/cache_control/models/cache_policy_session_state.dart';
import '../../features/cache_control/utils/container_rules.dart';
import '../../features/cache_control/monitor/playback_monitor.dart';
import 'mpv_playback_progress_sync.dart';
import 'mpv_idle_completion_marker.dart';
import 'mpv_session_controller.dart';
import 'mpv_window_coordinator.dart';
import 'mpv_scripts.dart';
import 'playback_startup_trace.dart';
import 'mpv_watch_later_sync.dart';
import 'openlist_process_restart_service.dart';
import 'openlist_recovery_service.dart';
import 'player_process_controller.dart';
import 'session_progress_sync_coordinator.dart';
import 'webdav_font_localizer.dart';
import 'webdav_font_cache.dart';
import 'webdav_font_matcher.dart';
import 'webdav_service.dart' show WebDavCredentialSnapshot;
import 'webdav_subtitle_localizer.dart';

/// 测试或平台适配可注入的 mpv 缓存属性更新器。
typedef MpvCacheIpcUpdater =
    Future<bool> Function(
      String pipeName, {
      required int? demuxerMaxBytes,
      required int? cacheSecs,
      bool? cacheEnabled,
      bool? seekableCacheEnabled,
    });

/// 解析分类注入所需的影片元数据；无法确定时返回 null。
typedef PlaybackMediaInfoResolver =
    Future<PlaybackMediaInfo?> Function(String sourceId, String path);

/// 播放器启动结果（供 UI 诊断展示实际参数）。
class PlayerLaunchResult {
  const PlayerLaunchResult({
    required this.process,
    required this.args,
    required this.sessionId,
    required this.launchEpoch,
    this.processIdentity,
    this.ipcPipeName,
    this.statusFilePath,
    this.commandFilePath,
    this.progressFilePath,
    this.nextSeasonPlaylistPath,
    this.seasonPlaylistPath,
    this.artifactPaths = const [],
  });

  final Process process;
  final List<String> args;
  final String sessionId;
  final String launchEpoch;
  final PlayerProcessIdentity? processIdentity;
  final String? ipcPipeName;
  final String? statusFilePath;
  final String? commandFilePath;
  final String? progressFilePath;
  final String? nextSeasonPlaylistPath;
  final String? seasonPlaylistPath;
  final List<String> artifactPaths;
}

class SeasonPlaybackEntries {
  const SeasonPlaybackEntries({
    required this.entries,
    this.localFontDirectories = const [],
    this.webDavFontsByEntry = const [],
  });

  final List<MediaEntry> entries;
  final List<String?> localFontDirectories;
  final List<WebDavFontDirectory?> webDavFontsByEntry;
}

/// 一次播放从启动到自动恢复共用的不可变配置快照。
class _PlaybackLaunchContext {
  const _PlaybackLaunchContext({
    required this.player,
    required this.serverUrl,
    required this.recovery,
    required this.profileId,
    required this.username,
    required this.password,
    required this.isLocal,
    this.language = AppLanguage.simplifiedChinese,
  });

  factory _PlaybackLaunchContext.capture({
    required PlayerConfig player,
    required String serverUrl,
    required OpenListRecoveryConfig recovery,
    required String profileId,
    required String? username,
    required String? password,
    AppLanguage language = AppLanguage.simplifiedChinese,
  }) {
    return _PlaybackLaunchContext(
      player: PlayerConfig(
        name: player.name,
        executable: player.executable,
        args: List<String>.unmodifiable(player.args),
        mpvSchemes: player.mpvSchemes,
        videoWindowMode: player.videoWindowMode,
        argInjectionAllEnabled: player.argInjectionAllEnabled,
        argInjectionAnimeEnabled: player.argInjectionAnimeEnabled,
        argInjectionMovieEnabled: player.argInjectionMovieEnabled,
        argInjectionSeriesEnabled: player.argInjectionSeriesEnabled,
        subtitleInjectionEnabled: player.subtitleInjectionEnabled,
        subtitleAutoSelectEnabled: player.subtitleAutoSelectEnabled,
        resumeEnabled: player.resumeEnabled,
        menuProgressSharingEnabled: player.menuProgressSharingEnabled,
        specialPlaylistMode: player.specialPlaylistMode,
        scanSpecialChildFolders: player.scanSpecialChildFolders,
        scanSpecialSiblingFolders: player.scanSpecialSiblingFolders,
        sharePlaylistFonts: player.sharePlaylistFonts,
        webDavFontCacheEnabled: player.webDavFontCacheEnabled,
        externalAudioInjectionEnabled: player.externalAudioInjectionEnabled,
        videoPlaylistSimpleNaming: player.videoPlaylistSimpleNaming,
        discTitleSelectionPolicy: player.discTitleSelectionPolicy,
        videoPlaylistInsertDecimalEpisodes:
            player.videoPlaylistInsertDecimalEpisodes,
        implicitPlaylistWindowSize: player.implicitPlaylistWindowSize,
        episodeNetworkFailureMode: player.episodeNetworkFailureMode,
        autoSeasonTransitionEnabled: player.autoSeasonTransitionEnabled,
        allowSeasonGap: player.allowSeasonGap,
        hiddenExtensionsEnabled: player.hiddenExtensionsEnabled,
        hiddenExtensions: List<String>.unmodifiable(player.hiddenExtensions),
        defaultSortMode: player.defaultSortMode,
        defaultSortDirection: player.defaultSortDirection,
        playerStartupTimeoutSeconds: player.playerStartupTimeoutSeconds,
      ),
      serverUrl: serverUrl,
      recovery: OpenListRecoveryConfig(
        enabled: recovery.enabled,
        restartDirectory: recovery.restartDirectory,
        baseUrl: recovery.baseUrl,
        username: recovery.username,
        password: recovery.password,
        token: recovery.token,
      ),
      profileId: profileId,
      username: username,
      password: password,
      isLocal: false,
      language: language,
    );
  }

  factory _PlaybackLaunchContext.local({
    required PlayerConfig player,
    required String sourceId,
    required AppLanguage language,
  }) => _PlaybackLaunchContext.capture(
    player: player,
    serverUrl: '',
    recovery: const OpenListRecoveryConfig(),
    profileId: sourceId,
    username: null,
    password: null,
    language: language,
  )._asLocal();

  _PlaybackLaunchContext _asLocal() => _PlaybackLaunchContext(
    player: player,
    serverUrl: serverUrl,
    recovery: recovery,
    profileId: profileId,
    username: username,
    password: password,
    isLocal: true,
    language: language,
  );

  final PlayerConfig player;
  final AppLanguage language;
  final String serverUrl;
  final OpenListRecoveryConfig recovery;
  final String profileId;
  final String? username;
  final String? password;
  final bool isLocal;
}

enum PlaybackRecoveryStage { preparing, relaunched, failed, networkStopped }

/// MPV 播放失败自动恢复状态，供界面更新提示和新进程身份。
class PlaybackRecoveryEvent {
  const PlaybackRecoveryEvent({
    required this.player,
    required this.sessionId,
    required this.launchEpoch,
    required this.stage,
    required this.message,
    this.launchResult,
    this.previousSeasonPlaylistPath,
  });

  final ExternalPlayerService player;
  final String sessionId;
  final String launchEpoch;
  final PlaybackRecoveryStage stage;
  final String message;
  final PlayerLaunchResult? launchResult;
  final String? previousSeasonPlaylistPath;
}

class _ImplicitQueueEntry {
  _ImplicitQueueEntry({
    required this.index,
    required this.generation,
    required this.catalogPath,
    required this.url,
    required this.playlist,
    this.initialIds = const [],
    this.checkBeforeLoad = false,
    this.entryId,
  });

  final int index, generation;
  final String catalogPath, url, playlist;
  final List<int> initialIds;
  final bool checkBeforeLoad;
  final loaded = Completer<bool>();
  int? entryId;

  Map<String, dynamic> toJson() => {
    'index': index,
    'generation': generation,
    'catalog_path': catalogPath,
    'url': url,
    'playlist': playlist,
    'initial_ids': initialIds,
    'check_before_load': checkBeforeLoad,
    'entry_id': entryId,
  };

  factory _ImplicitQueueEntry.fromJson(Map<String, dynamic> json) {
    if (json['index'] is! int ||
        json['generation'] is! int ||
        json['catalog_path'] is! String ||
        json['url'] is! String ||
        json['playlist'] is! String ||
        json['initial_ids'] is! List ||
        (json['initial_ids'] as List).any((id) => id is! int) ||
        json['check_before_load'] is! bool ||
        (json['entry_id'] != null && json['entry_id'] is! int)) {
      throw const FormatException('Invalid playback queue entry');
    }
    return _ImplicitQueueEntry(
      index: json['index'] as int,
      generation: json['generation'] as int,
      catalogPath: json['catalog_path'] as String,
      url: json['url'] as String,
      playlist: json['playlist'] as String,
      initialIds: List<int>.from(json['initial_ids'] as List),
      checkBeforeLoad: json['check_before_load'] as bool,
      entryId: json['entry_id'] as int?,
    );
  }
}

class _PendingFontPlaylist {
  _PendingFontPlaylist(this.path, this.items, {this.initialPosition});

  final String path;
  final Map<int, PreparedVideoItem> items;
  final int? initialPosition;

  ({String path, Set<int> positions, int? initialPosition}) get script => (
    path: path,
    positions: items.keys.toSet(),
    initialPosition: initialPosition,
  );

  List<String> get artifacts => [
    '$path.request',
    '$path.response',
    '$path.response.tmp',
  ];
}

typedef MediaProbeSnapshot = ({
  String sourceId,
  String target,
  String snapshotPath,
  String? resourcePath,
});

class _PlayerSessionRuntime {
  _PlayerSessionRuntime({
    required this.sessionId,
    required this.pid,
    required this.isMpv,
    this.processIdentity,
    required this.livenessTracker,
    this.statusFilePath,
    this.commandFilePath,
    this.progressFilePath,
    this.ipcPipeName,
    required this.epoch,
    required this.launchEpoch,
    required this.artifactSessionId,
    required this.progressGeneration,
    required this.ownershipGeneration,
    this.currentTrackUrl,
    this.currentPlaylistPos,
    this.entries = const [],
    this.watchLaterUrls = const [],
    this.username,
    this.password,
    this.profileId = '',
    this.launchContext,
    this.schemeStartupArguments,
    this.webDavFonts,
    this.webDavFontsByEntry,
    this.localFontDirectories,
    this.webDavFontLoader,
    this.webDavFontFileLoader,
    this.artifactPaths = const [],
  });

  ImplicitVideoPlan? implicitPlan;
  String? queueFilePath;
  int queueGeneration = 0;
  int queueSerial = 0;
  bool rollingQueue = false;
  bool restoreArtifactsFailed = false;
  bool routesVideoSources = false;
  MpvPropertySubscription? videoSourceEvents;
  final videoSourcePlaylists = <String, (int, int)>{};
  String? openedVideoSource;
  int videoSourceRequest = 0;

  /// 隐式窗口包含当前项在内的最大集数。
  int get implicitWindowSize =>
      launchContext!.player.implicitPlaylistWindowSize;

  final Map<int, _ImplicitQueueEntry> queueEntries = {};
  int queueOffset = 0;
  bool queueBusy = false;
  bool queueWindowBusy = false;
  int? pendingQueueIndex;
  final Set<String> queueAttemptedPaths = {};
  final Set<int> completedQueueGenerations = {};
  final String sessionId;
  final int? pid;
  final bool isMpv;
  final PlayerProcessIdentity? processIdentity;
  final PlayerProcessLivenessTracker livenessTracker;
  final String? statusFilePath;
  final String? commandFilePath;
  final String? progressFilePath;

  /// mpv IPC named pipe（`--input-ipc-server`，动态缓存更新用）。
  final String? ipcPipeName;

  /// 服务生命周期内唯一的 runtime 代际；不因 sessionId 复用而重复。
  final int epoch;
  final String launchEpoch;
  final String artifactSessionId;
  final int progressGeneration;
  final int ownershipGeneration;
  String? currentTrackUrl;
  String? currentReportedTrack;
  int? currentPlaylistPos;
  final List<MediaEntry> entries;
  final List<String> watchLaterUrls;
  String? username;
  String? password;
  final String profileId;
  _PlaybackLaunchContext? launchContext;
  final MpvStartupArguments? schemeStartupArguments;
  final WebDavFontDirectory? webDavFonts;
  final List<WebDavFontDirectory?>? webDavFontsByEntry;
  final List<String?>? localFontDirectories;
  WebDavFontBytesLoader? webDavFontLoader;
  WebDavFontFileLoader? webDavFontFileLoader;
  final List<String> artifactPaths;
  final persistentFontPaths = <String>{};

  /// 本次播放会话按 URL 复用的字幕本地化结果（失败结果同样缓存）。
  final Map<String, Future<SubtitleItem?>> subtitleLocalizations = {};
  String? seasonPlanFilePath;
  String? seasonMarkerFilePath;
  String? currentSeasonPlaylistPath;
  int? currentStageLength;
  final Map<String, SeasonPlaybackEntries> recoverySeasons = {};
  int seasonStageNumber = 1;
  bool? restoredExternalAudioInjectionEnabled;
  AppLanguage? restoredExternalAudioLanguage;
  int trackGeneration = 0;
  int failureJournalByteOffset = 0;
  int temporaryProgressJournalByteOffset = 0;

  Future<void>? exitSyncFuture;
  bool exitSyncPending = false;
  bool exitProgressSynced = false;
  int? exitEofIndex;
  MpvPlaybackFailureRecord? exitNetworkFailure;
  bool networkStopNotified = false;
  Future<PlayerTerminationOutcome>? terminationFuture;
}

class _PlaybackRecoveryState {
  int attempts = 0;
  bool recovering = false;
}

class _CacheIpcState {
  int revision = 0;
  int? appliedGeneration;
  int? appliedCacheSecs;
  (int, int?)? monitoredRestart;
  bool? appliedCacheEnabled;
  bool? appliedSeekableCacheEnabled;
  int? demuxerMaxBytes;
  int? cacheSecs;
  bool? cacheEnabled;
  bool? seekableCacheEnabled;
  Future<void> tail = Future<void>.value();
}

/// 外部播放器联动服务。
///
/// 职责：
///  1. 读取 [StreamPathConfigStore] 中的播放器配置，展开参数模板
///     （`{url}`/`{subfile}`/`{start}` 占位符）；
///  2. 认证注入：只向 WebDAV 同源 URL 内嵌凭据，避免重定向泄露认证头；
///  3. 自动切集：多集经 m3u 播放列表 + `--playlist-start` 指定起点，
///     每集字幕由注入的 Lua 脚本按 `playlist-pos` 用 `sub-add` 添加，
///     是否自动选中由独立配置控制（脚本生成见 [MpvScripts]）；
///  4. 进度写回：附加 `--save-position-on-quit --watch-later-directory`，
///     退出后合并 Lua 逐媒体结果日志与 watch_later，并把每集位置与时长
///     写回 SQLite；
///  5. 续播：多集预写起点集 watch_later 由 mpv 原生恢复，单集走
///     `--start` 模板参数；无进度时清除旧记录并禁用恢复；
///  6. 完整错误捕获：配置缺失 / 可执行文件不存在 / 启动失败。
class ExternalPlayerService {
  final MpvWindowCoordinator? windowCoordinator;
  ExternalPlayerService({
    required StreamPathConfigStore configStore,
    this.windowCoordinator,
    this._progressService,
    this._watchLaterDir,
    this._cachePolicy,
    this.onCacheWarning,
    this.onPlaybackRecovery,
    this.onVideoProgress,
    this.videoResetBefore,
    this.mediaInfoResolver,
    void Function(String message)? cacheLogger,
    this._cacheIpcUpdater,
    PlaybackLinkRecoveryProvider? linkRecoveryProvider,
    PlaybackServerRestarter? serverRestarter,
    PlayerProcessController? processController,
    WebDavFontLocalizer? fontLocalizer,
    WebDavFontCache? fontCache,
    WebDavSubtitleLocalizer? subtitleLocalizer,
  }) : _configStore = configStore, // ignore: prefer_initializing_formals
       _cacheLogger = cacheLogger ?? _defaultCacheLogger,
       _linkRecoveryProvider =
           linkRecoveryProvider ?? OpenListRecoveryService(),
       _serverRestarter = serverRestarter ?? OpenListProcessRestartService(),
       _processController = processController ?? PlayerProcessController(),
       _subtitleLocalizer =
           subtitleLocalizer ?? const WebDavSubtitleLocalizer(),
       _fontLocalizer = fontLocalizer ?? const WebDavFontLocalizer() {
    _fontCache = fontCache ?? WebDavFontCache(localizer: _fontLocalizer);
  }

  final StreamPathConfigStore _configStore;

  ExternalPlayerService forFilmLibrary(
    PlaybackProgressService progress,
    Directory watchLater,
  ) => ExternalPlayerService(
    configStore: _configStore,
    windowCoordinator: windowCoordinator,
    progressService: progress,
    watchLaterDir: watchLater,
    cachePolicy: _cachePolicy,
    onCacheWarning: onCacheWarning,
    onPlaybackRecovery: onPlaybackRecovery,
    onVideoProgress: onVideoProgress,
    videoResetBefore: videoResetBefore,
    mediaInfoResolver: mediaInfoResolver,
    cacheLogger: _cacheLogger,
    cacheIpcUpdater: _cacheIpcUpdater,
    linkRecoveryProvider: _linkRecoveryProvider,
    serverRestarter: _serverRestarter,
    processController: _processController,
    fontLocalizer: _fontLocalizer,
    fontCache: _fontCache,
  );

  final PlaybackProgressService? _progressService;

  /// MPV 智能缓存控制系统门面（可选）。null 时完全不注入缓存参数，
  /// 行为与未接入时一致；非 mpv 播放器同样不受影响。
  final CachePolicyProvider? _cachePolicy;

  /// 播放中动态保护的用户警告回调（如网络带宽持续不足）；
  /// null 时仅记录日志。集成方（UI）负责展示。
  final void Function(String message)? onCacheWarning;

  /// 播放失败自动恢复状态；界面可据此更新 PID/IPC 与显示中文提示。
  final void Function(PlaybackRecoveryEvent event)? onPlaybackRecovery;
  Future<void> Function(VideoProgressUpdate)? onVideoProgress;
  Future<DateTime?> Function(String sourceId, String path)? videoResetBefore;

  /// 分类注入的影片元数据解析器；null 时按无元数据处理。
  PlaybackMediaInfoResolver? mediaInfoResolver;
  Future<void> Function()? beforeNetworkLoad;
  Future<PreparedVideoItem?> Function(String sourceId, String path)?
  cachedVideoSource;
  Future<(PreparedVideoItem, WebDavCredentialSnapshot?)> Function(
    String sourceId,
    VideoQueueVersion version,
  )?
  prepareVideoSource;

  final PlaybackLinkRecoveryProvider _linkRecoveryProvider;
  final PlaybackServerRestarter _serverRestarter;
  final PlayerProcessController _processController;
  final WebDavFontLocalizer _fontLocalizer;
  final WebDavSubtitleLocalizer _subtitleLocalizer;
  late final WebDavFontCache _fontCache;

  Future<void> pruneWebDavFontCache(
    Future<Set<String>> Function() loadActiveSessionKeys, {
    Set<String> preservedPaths = const {},
  }) => _fontCache.prune(
    () async => {
      ...await loadActiveSessionKeys(),
      for (final runtime in _sessions.values)
        WebDavFontCache.sessionKey(runtime.profileId, runtime.sessionId),
    },
    preservedPaths: preservedPaths,
    activePaths: () => {
      for (final runtime in _sessions.values) ...[
        ...runtime.persistentFontPaths,
        ...runtime.artifactPaths.where(
          (path) => p.basename(path).startsWith('streampath-fonts-'),
        ),
      ],
      for (final paths in _preparingFontPaths.values) ...paths,
    },
  );

  final _preparingFontPaths = <int, Set<String>>{};

  Future<void> pruneWebDavSubtitleCache(
    Future<Set<String>> Function() loadActiveSessionIds,
  ) => _subtitleLocalizer.prune(loadActiveSessionIds);

  /// 缓存系统集成层诊断日志；默认输出到 flutter run 控制台。
  final void Function(String message) _cacheLogger;

  /// 测试/平台适配注入；null 时使用 Windows named pipe 实现。
  final MpvCacheIpcUpdater? _cacheIpcUpdater;

  /// watch_later 目录；null 时使用「数据目录/mpv-watch-later」。
  Directory? _watchLaterDir;

  List<MediaProbeSnapshot> get mediaProbeSnapshots {
    final snapshots = <MediaProbeSnapshot>[];
    for (final runtime in _sessions.values) {
      final statusPath = runtime.statusFilePath;
      final plan = runtime.implicitPlan;
      if (statusPath == null ||
          (plan != null && runtime.pendingQueueIndex != null)) {
        continue;
      }
      // 隐式切集以已确认加载的逻辑条目为准，缓存监控可独立关闭。
      final index = plan?.index ?? runtime.currentPlaylistPos;
      final entry =
          index != null && index >= 0 && index < runtime.entries.length
          ? runtime.entries[index]
          : null;
      final target = plan == null
          ? runtime.currentReportedTrack ?? runtime.currentTrackUrl
          : entry?.url;
      if (target == null) continue;
      snapshots.add((
        sourceId: runtime.profileId,
        target: target,
        snapshotPath: '$statusPath.media.json',
        resourcePath: entry?.catalogPath,
      ));
    }
    return snapshots;
  }

  Future<bool> anyPlayerRunning() async {
    for (final session in _sessions.keys.toList()) {
      if (await isPlayerRunning(session)) return true;
    }
    return false;
  }

  final Map<String, _PlayerSessionRuntime> _sessions = {};
  int _networkPreparations = 0;
  Future<bool> hasNetworkPlayback() async {
    if (_networkPreparations > 0) return true;
    for (final runtime in _sessions.values.toList()) {
      final index = runtime.currentPlaylistPos ?? 0;
      final entry = index >= 0 && index < runtime.entries.length
          ? runtime.entries[index]
          : null;
      final source = runtime.openedVideoSource ?? entry?.url;
      if ((source != null &&
                  ['http', 'https'].contains(Uri.tryParse(source)?.scheme) ||
              entry == null &&
                  runtime.launchContext?.isLocal != true &&
                  !runtime.profileId.startsWith('local:')) &&
          !runtime.livenessTracker.unknownRetryExhausted &&
          await isPlayerRunning(runtime.sessionId)) {
        return true;
      }
    }
    return false;
  }

  Set<String> get playbackFiles => {
    for (final session in _sessions.values) ...[
      if (session.openedVideoSource case final path? when p.isAbsolute(path))
        path,
      for (final entry in session.entries)
        if (entry.progressTarget != null) entry.url,
    ],
  };
  final Map<String, _PlaybackRecoveryState> _recoveryStates = {};
  final Map<String, int> _launchOwnership = {};
  final SessionProgressSyncCoordinator _progressSyncCoordinator =
      SessionProgressSyncCoordinator();
  int _launchSequence = 0;
  int _ownershipSequence = 0;
  int _anonymousSessionSequence = 0;
  int _runtimeEpoch = 0;
  String? _lastSessionId;

  /// 「会话 id → 认证头」映射（播放列表切集重算时复用 WebDAV 凭据）。
  final Map<String, String?> _authHeaders = {};

  /// 各会话切集代际令牌（快速连续切集时丢弃过期切集结果，防止
  /// 旧集探测完成后用旧基准覆盖新集监控的窄竞态）。
  final Map<String, _CacheIpcState> _cacheIpcStates = {};

  // ignore: avoid_print — 缓存诊断按用户要求输出到运行终端。
  static void _defaultCacheLogger(String message) => print(message);

  void _logCache(String message) {
    try {
      _cacheLogger('[SPCacheSystem] $message');
    } catch (_) {
      // 日志失败不影响播放链路。
    }
  }

  bool _ownsLaunch(String sessionId, int generation) =>
      _launchOwnership[sessionId] == generation;

  void _ensureLaunchOwnership(String sessionId, int generation) {
    if (!_ownsLaunch(sessionId, generation)) {
      throw AppException.process('该播放启动已被同会话的新请求取代');
    }
  }

  /// 调用方确认播放器均已退出后，等待最终进度提交。
  Future<void> finishStoppedSessions() async {
    await Future.wait([
      for (final runtime in _sessions.values)
        if (runtime.exitSyncFuture != null) runtime.exitSyncFuture!,
    ]);
  }

  /// 在连接或用户刷新成功后更新本机 OpenList/AList 进程身份。
  Future<void> captureOpenListProcessIdentity() async {
    try {
      final config = await _configStore.load();
      final baseUrl = config.openListRecovery.baseUrl.trim().isNotEmpty
          ? config.openListRecovery.baseUrl
          : config.serverUrl;
      if (baseUrl.trim().isNotEmpty) {
        await _serverRestarter.capture(baseUrl);
      }
    } catch (_) {
      // 进程识别是第三次恢复的可选前置；失败不影响连接、浏览或播放。
    }
  }

  /// 启动外部播放器播放 [entries]（一个或多个视频，自动切集）。
  ///
  /// [entries] 为完整播放列表（含点击集之前的集）；[playlistStart] 为
  /// 播放起点索引（从该集开始播放，之前集仍在播放列表中可手动切回）。
  /// [resumeSeconds] 为**播放起点视频**的续播位置（后续集由 mpv 自身的
  /// watch_later 续播机制接管）。
  /// [username]/[password] 为 WebDAV 凭据（用于播放器认证注入）。
  Future<PlayerLaunchResult> launch({
    required List<MediaEntry> entries,
    String? sessionId,
    int playlistStart = 0,
    int? resumeSeconds,
    String? username,
    String? password,
    String? webDavSourceUrl,
    String? webDavSourceId,
    bool automaticRecovery = false,
    WebDavFontDirectory? webDavFonts,
    List<WebDavFontDirectory?>? webDavFontsByEntry,
    List<String?>? localFontDirectories,
    WebDavFontBytesLoader? webDavFontLoader,
    WebDavFontFileLoader? webDavFontFileLoader,
    void Function(WebDavFontLocalizationProgress progress)? onFontProgress,
    void Function(String stage)? onPreparationStage,
    SeasonPlaybackEntries? nextSeason,
    ImplicitVideoPlan? implicitPlan,
  }) => _launch(
    entries: entries,
    sessionId: sessionId,
    playlistStart: playlistStart,
    resumeSeconds: resumeSeconds,
    username: username,
    password: password,
    webDavSourceUrl: webDavSourceUrl,
    webDavSourceId: webDavSourceId,
    automaticRecovery: automaticRecovery,
    webDavFonts: webDavFonts,
    webDavFontsByEntry: webDavFontsByEntry,
    localFontDirectories: localFontDirectories,
    webDavFontLoader: webDavFontLoader,
    webDavFontFileLoader: webDavFontFileLoader,
    onFontProgress: onFontProgress,
    onPreparationStage: onPreparationStage,
    nextSeason: nextSeason,
    implicitPlan: implicitPlan,
  );

  /// 播放本地视频；不接入 WebDAV 认证、OpenList 恢复或网络缓存。
  Future<PlayerLaunchResult> launchLocal({
    required List<MediaEntry> entries,
    required String sourceId,
    String? sessionId,
    int playlistStart = 0,
    int? resumeSeconds,
    List<String?>? localFontDirectories,
    SeasonPlaybackEntries? nextSeason,
    ImplicitVideoPlan? implicitPlan,
  }) => _launch(
    entries: entries,
    sessionId: sessionId,
    playlistStart: playlistStart,
    resumeSeconds: resumeSeconds,
    localSourceId: sourceId,
    localFontDirectories: localFontDirectories,
    nextSeason: nextSeason,
    implicitPlan: implicitPlan,
  );

  Future<PlayerLaunchResult> _launch({
    required List<MediaEntry> entries,
    String? sessionId,
    int playlistStart = 0,
    int? resumeSeconds,
    String? username,
    String? password,
    String? webDavSourceUrl,
    String? webDavSourceId,
    bool automaticRecovery = false,
    String? localSourceId,
    WebDavFontDirectory? webDavFonts,
    List<WebDavFontDirectory?>? webDavFontsByEntry,
    List<String?>? localFontDirectories,
    WebDavFontBytesLoader? webDavFontLoader,
    WebDavFontFileLoader? webDavFontFileLoader,
    void Function(WebDavFontLocalizationProgress progress)? onFontProgress,
    void Function(String stage)? onPreparationStage,
    SeasonPlaybackEntries? nextSeason,
    ImplicitVideoPlan? implicitPlan,
  }) async {
    if (entries.isEmpty) {
      throw AppException.config('播放列表为空，无法启动播放器');
    }
    if (playlistStart < 0 || playlistStart >= entries.length) {
      playlistStart = 0;
    }
    final resolvedSessionId =
        sessionId ?? 'session_${++_anonymousSessionSequence}';
    final ownershipGeneration = ++_ownershipSequence;
    _launchOwnership[resolvedSessionId] = ownershipGeneration;
    final existing = _sessions[resolvedSessionId];
    try {
      if (existing != null) {
        // 仅当存在可校验的进程身份或 PID 时才需要守卫。MPV 被用户直接
        // 关闭后，监控收敛会清空历史的 pid/pipe 但保留「继续播放」记录；
        // 重启后这类历史被恢复为 pid 与身份均为 null 的会话，probeOwned
        // 对其必然返回 unknown，若按 unknown 拒绝将永远无法再次播放。
        if (existing.processIdentity != null || existing.pid != null) {
          final liveness = existing.processIdentity == null
              ? await _processController.probeUnidentified(existing.pid!)
              : await _processController.probeOwned(existing.processIdentity);
          _ensureLaunchOwnership(resolvedSessionId, ownershipGeneration);
          if (liveness != PlayerProcessLiveness.exited) {
            throw AppException.process('该播放会话仍在运行，请先关闭或删除后再继续');
          }
        }
        if (identical(_sessions[resolvedSessionId], existing)) {
          _sessions.remove(resolvedSessionId);
          _cleanupCacheRuntime(existing);
        }
      }
      final fullConfig = await _configStore.load();
      _ensureLaunchOwnership(resolvedSessionId, ownershipGeneration);
      final launchContext = localSourceId == null
          ? _PlaybackLaunchContext.capture(
              player: fullConfig.toPlayerConfig(),
              serverUrl: webDavSourceUrl ?? fullConfig.serverUrl,
              recovery: fullConfig.openListRecovery,
              profileId: webDavSourceId ?? fullConfig.profileId,
              username: username,
              password: password,
              language: fullConfig.language,
            )
          : _PlaybackLaunchContext.local(
              player: fullConfig.toPlayerConfig(),
              sourceId: localSourceId,
              language: fullConfig.language,
            );
      return await _launchWithContext(
        entries: entries,
        sessionId: resolvedSessionId,
        playlistStart: playlistStart,
        resumeSeconds: resumeSeconds,
        automaticRecovery: automaticRecovery,
        launchContext: launchContext,
        ownershipGeneration: ownershipGeneration,
        webDavFonts: webDavFonts,
        webDavFontsByEntry: webDavFontsByEntry,
        localFontDirectories: localFontDirectories,
        webDavFontLoader: webDavFontLoader,
        webDavFontFileLoader: webDavFontFileLoader,
        onFontProgress: onFontProgress,
        onPreparationStage: onPreparationStage,
        nextSeason: nextSeason,
        implicitPlan: implicitPlan,
      );
    } catch (_) {
      if (_ownsLaunch(resolvedSessionId, ownershipGeneration)) {
        if (existing != null &&
            identical(_sessions[resolvedSessionId], existing)) {
          _launchOwnership[resolvedSessionId] = existing.ownershipGeneration;
        } else if (_sessions[resolvedSessionId] == null) {
          _launchOwnership.remove(resolvedSessionId);
          _recoveryStates.remove(resolvedSessionId);
        }
      }
      rethrow;
    } finally {
      _preparingFontPaths.remove(ownershipGeneration);
    }
  }

  Future<PlayerLaunchResult> _launchWithContext({
    required List<MediaEntry> entries,
    required _PlaybackLaunchContext launchContext,
    String? sessionId,
    int playlistStart = 0,
    int? resumeSeconds,
    bool automaticRecovery = false,
    required int ownershipGeneration,
    MpvStartupArguments? frozenSchemeArguments,
    WebDavFontDirectory? webDavFonts,
    List<WebDavFontDirectory?>? webDavFontsByEntry,
    List<String?>? localFontDirectories,
    WebDavFontBytesLoader? webDavFontLoader,
    WebDavFontFileLoader? webDavFontFileLoader,
    void Function(WebDavFontLocalizationProgress progress)? onFontProgress,
    void Function(String stage)? onPreparationStage,
    SeasonPlaybackEntries? nextSeason,
    ImplicitVideoPlan? implicitPlan,
  }) async {
    if (entries.isEmpty) {
      throw AppException.config('播放列表为空，无法启动播放器');
    }
    if (playlistStart < 0 || playlistStart >= entries.length) {
      playlistStart = 0;
    }
    final trace = PlaybackStartupTrace.current;
    trace?.mark('externalPlayerPreparationStart');
    final config = launchContext.player;
    final startEntry = entries[playlistStart];
    // 分类查询与后续准备并行，恢复复用已经解析的方案参数。
    final mediaInfo = frozenSchemeArguments == null
        ? (_resolveMediaInfo(startEntry, launchContext.profileId, config)
            ..ignore())
        : null;
    final launchNumber = ++_launchSequence;
    // 本次注入的缓存策略结果（供播放中动态监控的初值/码率基准）。
    CachePolicySessionState? cacheSession;
    final resolvedSessionId = sessionId ?? 'session_$launchNumber';
    final launchEpoch =
        '${DateTime.now().microsecondsSinceEpoch}_$launchNumber';
    final artifactSessionId = '${resolvedSessionId}__e$launchEpoch';
    final artifactPaths = <String>{};
    final persistentFontPaths = <String>{};
    final deferredFontLists = <_PendingFontPlaylist>[];
    _PendingFontPlaylist? currentDeferredFonts;
    _PendingFontPlaylist? nextDeferredFonts;
    Future<void> ensureOwned() async {
      if (_ownsLaunch(resolvedSessionId, ownershipGeneration)) return;
      await _deleteLaunchArtifacts(
        sessionId: resolvedSessionId,
        launchEpoch: launchEpoch,
        artifactSessionId: artifactSessionId,
        artifactPaths: artifactPaths,
      );
      _ensureLaunchOwnership(resolvedSessionId, ownershipGeneration);
    }

    _ensureLaunchOwnership(resolvedSessionId, ownershipGeneration);
    final progressGeneration = await _progressSyncCoordinator.claimAndDrain(
      resolvedSessionId,
    );
    await ensureOwned();

    // ── 1. 配置校验 ───────────────────────────────────────────
    if (config.executable.trim().isEmpty) {
      throw AppException.config('未配置播放器路径，请先在「设置」中配置');
    }

    // ── 2. 认证注入 ───────────────────────────────────────────
    if (startEntry.progressTarget == null &&
        ['http', 'https'].contains(Uri.tryParse(startEntry.url)?.scheme)) {
      await beforeNetworkLoad?.call();
    }
    final isMpv = config.isMpv;
    if (!launchContext.isLocal && isMpv && launchContext.recovery.enabled) {
      unawaited(_serverRestarter.capture(launchContext.recovery.baseUrl));
    }
    final username = launchContext.username;
    final password = launchContext.password;
    final authHeader = (username != null && username.isNotEmpty)
        ? 'Basic ${base64Encode(utf8.encode('$username:${password ?? ''}'))}'
        : null;

    String authUrl(String url) =>
        authHeader != null && isSameOrigin(launchContext.serverUrl, url)
        ? embedCredentials(url, username!, password ?? '')
        : url;
    final watchLaterUrls = entries
        .map((entry) => authUrl(entry.url))
        .toList(growable: false);

    final startSec = config.resumeEnabled ? resumeSeconds : null;
    final subtitleInjectionEnabled = config.subtitleInjectionEnabled;
    final subtitleAutoSelectEnabled =
        subtitleInjectionEnabled && config.subtitleAutoSelectEnabled;
    final scriptBase = isMpv ? await _scriptBase() : null;
    await ensureOwned();

    // ── 3. 组装参数 ───────────────────────────────────────────
    final implicit = isMpv && implicitPlan != null;
    final seasonTransition =
        isMpv && !implicit && config.autoSeasonTransitionEnabled;
    final hasNextSeason =
        seasonTransition && nextSeason != null && nextSeason.entries.isNotEmpty;
    final episodeFailureMode =
        (implicitPlan?.items.length ?? entries.length) > 1 || hasNextSeason
        ? config.episodeNetworkFailureMode
        : null;
    final recoverySeason = seasonTransition
        ? SeasonPlaybackEntries(
            entries: entries,
            localFontDirectories: localFontDirectories ?? const [],
            webDavFontsByEntry: webDavFontsByEntry ?? const [],
          )
        : null;
    final recoveryNextSeason = hasNextSeason ? nextSeason : null;
    final listMode =
        isMpv && (implicit || entries.length > 1 || seasonTransition);
    final routeVideoSources =
        listMode && !launchContext.isLocal && cachedVideoSource != null;
    // 缓存来源的 WebDAV 客户端不带来源凭据，同源字幕必须先取回本地；
    // 可直接嵌入凭据的来源继续由 MPV 直接加载。
    final subtitleLocalizations = <String, Future<SubtitleItem?>>{};
    if (isMpv &&
        subtitleInjectionEnabled &&
        webDavFontLoader != null &&
        !launchContext.isLocal &&
        (username == null || username.isEmpty)) {
      entries = await _subtitleLocalizer.localizeEntries(
        entries: entries,
        serverUrl: launchContext.serverUrl,
        sessionToken: artifactSessionId,
        loader: webDavFontLoader,
        cache: subtitleLocalizations,
        registerArtifact: artifactPaths.add,
      );
      if (hasNextSeason) {
        nextSeason = SeasonPlaybackEntries(
          entries: await _subtitleLocalizer.localizeEntries(
            entries: nextSeason.entries,
            serverUrl: launchContext.serverUrl,
            sessionToken: artifactSessionId,
            loader: webDavFontLoader,
            cache: subtitleLocalizations,
            registerArtifact: artifactPaths.add,
          ),
          localFontDirectories: nextSeason.localFontDirectories,
          webDavFontsByEntry: nextSeason.webDavFontsByEntry,
        );
      }
      await ensureOwned();
    }
    // 每次启动使用唯一 named pipe，作为会话身份与未来 IPC 扩展入口。
    final pipeToken = launchEpoch;
    final ipcPipe = isMpv ? '${r'\\.\pipe\mpvsocket_'}$pipeToken' : null;
    String? progressFilePath;
    String? seasonPlanFilePath;
    String? seasonMarkerFilePath;
    Directory? sessionDataDir;
    // EXTINF 将显示标题绑定到每个播放项。
    final playlistPath = listMode
        ? await MpvScripts.ensurePlaylistM3u(
            entries,
            authUrl,
            scriptBase!,
            sessionId: artifactSessionId,
          )
        : null;
    if (playlistPath != null) artifactPaths.add(playlistPath);
    final queueFile = implicit
        ? p.join(scriptBase!.path, 'mpv-queue-$artifactSessionId.json')
        : null;
    final initialQueueEntry = implicit
        ? _ImplicitQueueEntry(
            index: implicitPlan.index,
            generation: 0,
            catalogPath: entries.first.catalogPath!,
            url: authUrl(entries.first.url),
            playlist: playlistPath!,
          )
        : null;
    if (queueFile != null) {
      await File(queueFile).writeAsString(
        jsonEncode({
          'index': implicitPlan!.index,
          'generation': 0,
          'catalog_path': entries.first.catalogPath,
          'playlist': playlistPath,
          'version': 2,
          'serial': 0,
          'entries': [initialQueueEntry!.toJson()],
        }),
        flush: true,
      );
      artifactPaths.add(queueFile);
    }
    final nextPlaylistPath = hasNextSeason
        ? await MpvScripts.ensurePlaylistM3u(
            nextSeason!.entries,
            authUrl,
            scriptBase!,
            sessionId: '${artifactSessionId}_next',
          )
        : null;
    if (nextPlaylistPath != null) artifactPaths.add(nextPlaylistPath);
    await ensureOwned();
    final startup =
        frozenSchemeArguments ??
        resolveMpvStartupArguments(config, await mediaInfo);
    final userArgs = startup.arguments;
    final singleUrl = listMode ? null : authUrl(entries.first.url);
    String? singlePlaylistPath;
    // 旧版 MPV 直开文件时不会把 force-media-title 写入播放项。
    if (isMpv &&
        singleUrl != null &&
        p.isAbsolute(singleUrl) &&
        entries.first.title?.trim().isNotEmpty == true &&
        userArgs.every(
          (arg) =>
              startup.schemeLiterals.contains(arg) ||
              !arg.contains('{url}') ||
              arg.trim() == '{url}',
        )) {
      try {
        singlePlaylistPath = await MpvScripts.ensurePlaylistM3u(
          entries,
          authUrl,
          scriptBase!,
          sessionId: artifactSessionId,
        );
        artifactPaths.add(singlePlaylistPath);
      } on FileSystemException {
        debugPrint('Could not prepare titled playlist for local video');
      }
      await ensureOwned();
    }
    trace?.mark('playlistPrepared', {'entries': entries.length});
    final args = listMode
        ? _buildListArgs(
            userArgs: userArgs,
            playlistPath: playlistPath!,
            playlistStart: playlistStart,
            schemeLiterals: startup.schemeLiterals,
          )
        : _buildArgs(
            userArgs,
            singlePlaylistPath == null
                ? singleUrl!
                : '--playlist=$singlePlaylistPath',
            (!isMpv &&
                    subtitleInjectionEnabled &&
                    entries.first.subtitle != null)
                ? authUrl(entries.first.subtitle!.url)
                : null,
            startSec,
            schemeLiterals: startup.schemeLiterals,
          );

    if (implicit) {
      args.addAll(['--idle=yes', '--keep-open=no', '--force-window=yes']);
    }
    if (routeVideoSources) args.add('--prefetch-playlist=no');
    if (isMpv) {
      // 播放列表由 StreamPath 管理；关闭 mpv 常见的 autoload.lua 自动补全。
      args.addAll([
        '--script-opts-append=autoload-disabled=yes',
        '--script-opts-append=playlistmanager-prefer_titles=all',
      ]);
    }
    if (isMpv) args.add('--fullscreen=yes');
    // MPV 使用 URL userinfo 完成源站 Basic 认证。四个实测版本均会在
    // 跨来源重定向时移除该凭据，而全局 http-header-fields 会继续转发。
    if (isMpv) {
      final resourceEntries = hasNextSeason
          ? [...entries, ...nextSeason!.entries]
          : entries;
      List<String?> seasonFontPaths = List.filled(resourceEntries.length, null);
      if (subtitleInjectionEnabled) {
        _preparingFontPaths[ownershipGeneration] = persistentFontPaths;
        final fontPaths = List<String?>.filled(resourceEntries.length, null);
        if (localFontDirectories != null) {
          for (
            var i = 0;
            i < entries.length && i < localFontDirectories.length;
            i++
          ) {
            fontPaths[i] = localFontDirectories[i];
          }
        }
        if (hasNextSeason) {
          for (
            var i = 0;
            i < nextSeason!.localFontDirectories.length &&
                i < nextSeason.entries.length;
            i++
          ) {
            fontPaths[entries.length + i] = nextSeason.localFontDirectories[i];
          }
        }
        final sources = [
          for (var i = 0; i < entries.length; i++)
            (webDavFontsByEntry == null
                ? webDavFonts
                : webDavFontsByEntry.elementAtOrNull(i)),
          if (hasNextSeason)
            for (var i = 0; i < nextSeason!.entries.length; i++)
              nextSeason.webDavFontsByEntry.elementAtOrNull(i),
        ];
        final mediaPathsByKey = <String, Set<String>>{};
        for (var i = 0; i < sources.length; i++) {
          final key = sources[i]?.entryKey;
          final path = resourceEntries[i].catalogPath;
          if (key != null && path != null) {
            mediaPathsByKey.putIfAbsent(key, () => {}).add(path);
          }
        }
        final localizedByKey = <String, WebDavFontLocalizationResult?>{};
        final offlineFontPaths = <String, String?>{};
        var remainingFiles = WebDavFontLocalizer.maxFontFiles;
        var remainingBytes = WebDavFontLocalizer.maxSessionBytes;
        final timer = Stopwatch()..start();
        final order = [
          playlistStart,
          for (var i = 0; i < sources.length; i++)
            if (i != playlistStart) i,
        ];
        for (final i in order) {
          final source = sources[i];
          if (fontPaths[i] != null) continue;
          final entry = resourceEntries[i];
          if (source == null) continue;
          if (webDavFontLoader == null) continue;
          if (!localizedByKey.containsKey(source.entryKey)) {
            final remaining =
                (i == playlistStart
                    ? const Duration(seconds: 30)
                    : const Duration(seconds: 2)) -
                timer.elapsed;
            if (remaining <= Duration.zero ||
                remainingFiles <= 0 ||
                remainingBytes <= 0) {
              continue;
            }
            final resolveStarted = timer.elapsed;
            final resolved = await source.resolve().timeout(
              remaining,
              onTimeout: () => null,
            );
            if (resolved == null) continue;
            if (resolved.isUnavailable) {
              if (config.webDavFontCacheEnabled && entry.catalogPath != null) {
                final path = entry.catalogPath!;
                if (!offlineFontPaths.containsKey(path)) {
                  final fallback = await _offlineFonts(
                    launchContext.profileId,
                    resolvedSessionId,
                    path,
                    persistentFontPaths,
                  );
                  offlineFontPaths[path] = fallback?.directory.path;
                }
                fontPaths[i] = offlineFontPaths[path];
              }
              if (i == playlistStart && fontPaths[i] == null) _warnAboutFonts();
              continue;
            }
            if (resolved.files.isEmpty) continue;
            final localized = await _prepareRemoteFonts(
              source: resolved,
              profileId: launchContext.profileId,
              sessionId: resolvedSessionId,
              base: scriptBase!,
              id: '${artifactSessionId}_$i',
              loader: webDavFontLoader,
              fileLoader: webDavFontFileLoader,
              maxFiles: remainingFiles,
              maxBytes: remainingBytes,
              timeout: remaining - (timer.elapsed - resolveStarted),
              enabled: config.webDavFontCacheEnabled,
              mediaPaths: mediaPathsByKey[source.entryKey] ?? const {},
              onProgress: onFontProgress,
              retainPaths: persistentFontPaths,
            );
            localizedByKey[source.entryKey] = localized;
            if (localized != null) {
              if (!localized.persistent) {
                artifactPaths.addAll(localized.files.map((file) => file.path));
                artifactPaths.add(localized.directory.path);
              }
              remainingFiles -= localized.files.length;
              for (final file in localized.files) {
                remainingBytes -= await file.length();
              }
            }
            await ensureOwned();
          }
          fontPaths[i] = localizedByKey[source.entryKey]?.directory.path;
        }
        final sharedFontPath = webDavFontsByEntry == null || webDavFonts == null
            ? null
            : localizedByKey[webDavFonts.entryKey]?.directory.path;
        if (sharedFontPath != null) {
          for (var i = 0; i < entries.length; i++) {
            fontPaths[i] ??= sharedFontPath;
          }
        }
        if (!implicit && webDavFontLoader != null) {
          _PendingFontPlaylist? pending(int start, int end, {int? initial}) {
            final items = <int, PreparedVideoItem>{};
            for (var i = start; i < end; i++) {
              final source = sources[i];
              if (source != null &&
                  !(source.isUnavailable && fontPaths[i] != null) &&
                  localizedByKey[source.entryKey]?.summary.complete != true) {
                items[i - start] = PreparedVideoItem(
                  entry: resourceEntries[i],
                  remoteFonts: source,
                );
              }
            }
            if (items.isEmpty || end - start == 1 && initial != null) {
              return null;
            }
            final playlist = _PendingFontPlaylist(
              p.join(
                scriptBase!.path,
                'streampath-font-request-${MpvScripts.safeSessionToken(artifactSessionId)}_$start',
              ),
              items,
              initialPosition: initial,
            );
            artifactPaths.addAll(playlist.artifacts);
            deferredFontLists.add(playlist);
            return playlist;
          }

          currentDeferredFonts = pending(
            0,
            entries.length,
            initial: playlistStart,
          );
          if (hasNextSeason) {
            nextDeferredFonts = pending(entries.length, sources.length);
          }
        }
        seasonFontPaths = fontPaths;
        if (!seasonTransition &&
            !implicit &&
            (routeVideoSources ||
                currentDeferredFonts != null ||
                fontPaths.any((path) => path != null))) {
          final fontScript = fontPaths.length == 1 && fontPaths.first != null
              ? await MpvScripts.ensureFontDirectory(
                  fontPaths.first!,
                  scriptBase!,
                  sessionId: artifactSessionId,
                )
              : await MpvScripts.ensurePlaylistFontDirectories(
                  fontPaths,
                  scriptBase!,
                  sessionId: artifactSessionId,
                  deferredFonts: currentDeferredFonts?.script,
                  playlistUrls: currentDeferredFonts == null
                      ? const []
                      : watchLaterUrls,
                );
          await ensureOwned();
          artifactPaths.add(fontScript);
          args.add('--script=$fontScript');
        }
      }
      trace?.mark('fontsPrepared');
      // 自动字幕由 StreamPath 严格按同目录候选注入；关闭 mpv 自身的
      // 模糊搜索，避免 mpv.conf/sub-file-paths 从字幕备份目录载入字幕。
      if (subtitleInjectionEnabled) {
        args.add('--sub-auto=no');
      }
      // named pipe 按播放实例唯一并覆盖 mpv.conf 中的固定配置；当前
      // 稳定控制主通道为每会话 Lua 状态/命令文件，pipe 保留为会话
      // 身份校验与后续无阻塞 IPC 扩展入口。
      args.add('--input-ipc-server=$ipcPipe');
      // 单文件的 media-title 独立于播放项的 EXTINF 标题。
      if (!listMode) {
        // 标题来自服务器（文件/目录名），剥离控制字符防止参数注入
        // 与日志混淆（与 m3u 路径的 _sanitizeTitle 处理一致）。
        final rawTitle =
            entries.first.title ??
            MpvScripts.fallbackTitleFromUrl(entries.first.url);
        final title = rawTitle.replaceAll(RegExp(r'[\x00-\x1F\x7F]'), ' ');
        if (title.trim().isNotEmpty) {
          args.add('--force-media-title=$title');
        }
      }
      if (config.resumeEnabled) {
        final dir = await _ensureWatchLaterDir();
        await ensureOwned();
        try {
          await const MpvWatchLaterSync().purgeExpiredRecords(
            dir,
            watchLaterUrls,
            maxAge:
                _progressService?.retention ??
                const DefaultCacheRetentionPolicy().playbackRetention,
          );
        } catch (_) {
          // 续播缓存维护失败不阻断播放器启动。
        }
        await ensureOwned();
        args.addAll([
          '--save-position-on-quit',
          '--watch-later-directory=${dir.path}',
        ]);
      }
      // TS 的随机起始时间戳显式归零，但不执行 --start=0 seek。
      // mpv 官方说明 rebase 只移动时间轴，适合 transport stream。
      if (entries.any((entry) => isTsContainerUrl(entry.url))) {
        args.add('--rebase-start-time=yes');
      }
      // StreamPath 只注入明确匹配的同级目录字幕。自动选择开启时使用
      // sub-add select；关闭时使用 auto 并恢复原 sid，仅加入轨道且
      // 保留当前内封字幕。
      if (!seasonTransition &&
          !implicit &&
          subtitleInjectionEnabled &&
          (routeVideoSources || entries.any((e) => e.subtitle != null))) {
        final subtitleScript = listMode
            ? await MpvScripts.ensurePlaylistSubtitles(
                entries,
                authUrl,
                scriptBase!,
                autoSelect: subtitleAutoSelectEnabled,
                sessionId: artifactSessionId,
              )
            : await MpvScripts.ensureSingleSubtitle(
                entries.first.subtitle!,
                authUrl,
                scriptBase!,
                autoSelect: subtitleAutoSelectEnabled,
                sessionId: artifactSessionId,
              );
        await ensureOwned();
        artifactPaths.add(subtitleScript);
        args.add('--script=$subtitleScript');
      }
      trace?.mark('subtitlesPrepared');
      // 多集标题兜底脚本（与字幕脚本独立，始终注入）。
      if (listMode && !seasonTransition && !implicit) {
        final titlesScript = await MpvScripts.ensureTitles(
          entries,
          scriptBase!,
          sessionId: artifactSessionId,
        );
        await ensureOwned();
        artifactPaths.add(titlesScript);
        args.add('--script=$titlesScript');
      }
      if (seasonTransition || implicit) {
        final currentResources = await MpvScripts.ensureSeasonResources(
          entries,
          seasonFontPaths.sublist(0, entries.length),
          authUrl,
          playlistPath!,
          scriptBase!,
          subtitleInjectionEnabled: subtitleInjectionEnabled,
          autoSelect: subtitleAutoSelectEnabled,
          sessionId: '${artifactSessionId}_current',
          queueGeneration: implicit ? 0 : null,
          deferredFonts: currentDeferredFonts?.script,
        );
        artifactPaths.add(currentResources);
        args.add('--script=$currentResources');
        if (hasNextSeason) {
          final nextResources = await MpvScripts.ensureSeasonResources(
            nextSeason!.entries,
            seasonFontPaths.sublist(entries.length),
            authUrl,
            nextPlaylistPath!,
            scriptBase,
            subtitleInjectionEnabled: subtitleInjectionEnabled,
            autoSelect: subtitleAutoSelectEnabled,
            sessionId: '${artifactSessionId}_next',
            deferredFonts: nextDeferredFonts?.script,
          );
          artifactPaths.add(nextResources);
          args.add('--script=$nextResources');
        }
      }
      if (config.externalAudioInjectionEnabled) {
        for (final audioSeason in [
          (entries: entries, playlist: playlistPath, id: artifactSessionId),
          if (hasNextSeason)
            (
              entries: nextSeason!.entries,
              playlist: nextPlaylistPath,
              id: '${artifactSessionId}_next',
            ),
        ]) {
          if (!routeVideoSources &&
              !audioSeason.entries.any(
                (entry) => entry.externalAudioTracks.isNotEmpty,
              )) {
            continue;
          }
          final audioScript = await MpvScripts.ensureExternalAudioTracks(
            audioSeason.entries,
            authUrl,
            scriptBase!,
            playlistPath: audioSeason.playlist,
            deferUntilPlaylistChange: audioSeason.id != artifactSessionId,
            language: launchContext.language,
            sessionId: audioSeason.id,
            queueGeneration: implicit ? 0 : null,
          );
          artifactPaths.add(audioScript);
          await ensureOwned();
          args.add('--script=$audioScript');
        }
      }
      // 当前播放状态上报脚本：file-loaded（含自动切集）与暂停变化时
      // 写 mpv-current.txt，供软件同步「继续播放」条（单集同样注入）。
      {
        final dataDir = await AppPaths.cacheDirectory(); // mpv 会话产物
        await ensureOwned();
        sessionDataDir = dataDir;
        final currentPath = p.join(
          dataDir.path,
          sessionStatusFileName(resolvedSessionId, launchEpoch: launchEpoch),
        );
        final commandPath = p.join(
          dataDir.path,
          sessionCommandFileName(resolvedSessionId, launchEpoch: launchEpoch),
        );
        progressFilePath = p.join(
          dataDir.path,
          sessionProgressFileName(resolvedSessionId, launchEpoch: launchEpoch),
        );
        artifactPaths.addAll([
          currentPath,
          '$currentPath.media.json',
          '$currentPath.media.json.tmp',
          commandPath,
          progressFilePath,
        ]);
        if (seasonTransition) {
          seasonPlanFilePath = p.join(
            dataDir.path,
            'mpv-season-plan-$artifactSessionId.json',
          );
          seasonMarkerFilePath = p.join(
            dataDir.path,
            'mpv-season-marker-$artifactSessionId.txt',
          );
          await File(seasonPlanFilePath).writeAsString(
            jsonEncode({'from': playlistPath, 'to': nextPlaylistPath ?? ''}),
            flush: true,
          );
          artifactPaths.addAll([seasonPlanFilePath, seasonMarkerFilePath]);
          args.add('--idle=yes');
        }
        try {
          final progressFile = File(progressFilePath);
          if (await progressFile.exists()) await progressFile.delete();
        } on FileSystemException {
          // 旧日志清理失败不阻断播放器；同步侧会忽略不完整 JSON 行。
        }
        await ensureOwned();
        // 启动前清除残留的「已播完」标记（首行 -1），避免 mpv 加载
        // 文件期间 UI 轮询误读旧状态。
        await clearStaleFinishedMark(File(currentPath));
        await ensureOwned();
        final currentScript = await MpvScripts.ensureCurrent(
          currentPath,
          commandPath,
          scriptBase!,
          sessionId: artifactSessionId,
          progressFile: progressFilePath,
          launchEpoch: launchEpoch,
          queueFile: queueFile,
          preferPlaylistTitles: true,
          episodeFailureMode: episodeFailureMode,
          seasonPlanFile: seasonPlanFilePath,
          seasonMarkerFile: seasonMarkerFilePath,
          routeVideoSources: routeVideoSources,
          videoSourceResume: config.resumeEnabled,
        );
        await ensureOwned();
        artifactPaths.add(currentScript);
        args.add('--script=$currentScript');
      }
      // 多集续播：`--start` 是全局选项（作用于每一集），因此改为
      // 预写播放起点集的 watch_later 文件，由 mpv 原生恢复；后续集
      // 由 mpv 自身的 watch_later 机制接管。无续播进度（含已看完）
      // 时：清除起点集旧记录并禁用恢复，保证从头播放。
      if (config.resumeEnabled) {
        final startEntry = entries[playlistStart];
        if (listMode && startSec != null) {
          await _writeResumeStart(authUrl(startEntry.url), startSec);
          await ensureOwned();
        } else if (startSec == null) {
          await _clearWatchLater(startEntry.url);
          await ensureOwned();
          final playerUrl = authUrl(startEntry.url);
          if (playerUrl != startEntry.url) {
            await _clearWatchLater(playerUrl);
            await ensureOwned();
          }
          args.add('--no-resume-playback');
          // TS 续播由时间轴重映射处理，MPV 参数仍从媒体起点读取。
          if (!isTsContainerUrl(startEntry.url)) {
            args.add('--start=0');
          }
        }
      }
      // ── 6. 智能缓存策略注入（独立增强层） ─────────────────
      // MPV 缓存控制系统：按媒体/内存/网络生成缓存参数，追加在
      // 参数末尾（mpv 后者覆盖前者）。门面契约保证不抛出，外层
      // 再兜底一次：任何异常只跳过注入，绝不阻断播放。
      // 同时登记「URL → 会话」映射并订阅码率就绪回调，供后台
      // 码率上报后通过 mpv IPC 动态更新本次播放缓存参数。
      if (!launchContext.isLocal &&
          entries[playlistStart].progressTarget == null &&
          _cachePolicy != null) {
        trace?.mark('cachePolicyRequested');
        try {
          final startEntry = entries[playlistStart];
          final sameOrigin = isSameOrigin(
            launchContext.serverUrl,
            startEntry.url,
          );
          final file = startEntry.webDavFile;
          final sourceMetadata =
              sameOrigin &&
                  file != null &&
                  file.sourceKind == MediaSourceKind.webdav &&
                  file.size > 0
              ? MediaProbeResult(
                  contentLengthBytes: file.size,
                  etag: file.etag,
                  lastModified: file.lastModifiedHeader,
                )
              : null;
          final cacheArgs = await _cachePolicy.buildCacheArgs(
            sessionId: resolvedSessionId,
            url: startEntry.url,
            authHeader: sameOrigin ? authHeader : null,
            sourceMetadata: sourceMetadata,
            userArgs: userArgs,
            runtimeTs:
                isTsContainerUrl(entries[playlistStart].url) &&
                startSec != null &&
                startSec > 0,
          );
          await ensureOwned();
          args.addAll(cacheArgs);
          // 凭**本次会话状态**（非 URL 历史结果）决定是否启动监控。
          cacheSession = _cachePolicy.sessionState(resolvedSessionId);
          _authHeaders[resolvedSessionId] = authHeader;
          _cachePolicy.onPolicyReady = _handlePolicyReady;
        } catch (_) {
          // 缓存增强层失败：跳过注入，不影响播放。
        }
      }
    }

    trace?.mark('cachePolicyReady', {
      'injected': cacheSession?.injected ?? false,
      'tsOnly': cacheSession?.tsOnly ?? false,
      'tsRuntime': cacheSession?.tsRuntime ?? false,
      'local': launchContext.isLocal,
    });
    if (isMpv && trace != null) {
      try {
        final diagnostic = await MpvScripts.ensureStartupTrace(
          trace.mpvOutput,
          trace.base,
          sessionId: trace.id,
        );
        args.add('--script=$diagnostic');
      } on FileSystemException {
        trace.mark('mpvTraceUnavailable');
      }
    }
    // ── 4. 启动进程 ───────────────────────────────────────────
    onPreparationStage?.call('正在启动播放器…');
    await ensureOwned();
    final windowLaunch = isMpv
        ? await windowCoordinator?.prepare(
            config,
            entries[playlistStart].title ??
                p.basename(entries[playlistStart].url),
          )
        : null;
    MpvWindowCoordinator.applyArguments(args, windowLaunch);
    final Process process;
    try {
      // detached 模式：子进程独立运行、正常弹出播放器窗口。
      // 注意：detached 拿不到 exitCode，退出检测改由 tasklist
      // 轮询探活完成（见 _watchExitAndSync）。
      trace?.mark('processStartRequested', {
        'args': PlaybackStartupTrace.redactArgs(args),
      });
      process = await Process.start(
        config.executable,
        args,
        mode: ProcessStartMode.detached,
      );
    } on FileSystemException catch (e) {
      await windowCoordinator?.abandon(windowLaunch);
      await _deleteLaunchArtifacts(
        sessionId: resolvedSessionId,
        launchEpoch: launchEpoch,
        artifactSessionId: artifactSessionId,
        artifactPaths: artifactPaths,
      );
      if (_ownsLaunch(resolvedSessionId, ownershipGeneration)) {
        _cachePolicy?.stopMonitor(resolvedSessionId, clearSession: true);
        _authHeaders.remove(resolvedSessionId);
        _cacheIpcStates.remove(resolvedSessionId);
      }
      throw AppException.process('无法启动播放器「${config.executable}」：文件不存在或路径错误', e);
    } on ProcessException catch (e) {
      await windowCoordinator?.abandon(windowLaunch);
      await _deleteLaunchArtifacts(
        sessionId: resolvedSessionId,
        launchEpoch: launchEpoch,
        artifactSessionId: artifactSessionId,
        artifactPaths: artifactPaths,
      );
      if (_ownsLaunch(resolvedSessionId, ownershipGeneration)) {
        _cachePolicy?.stopMonitor(resolvedSessionId, clearSession: true);
        _authHeaders.remove(resolvedSessionId);
        _cacheIpcStates.remove(resolvedSessionId);
      }
      throw AppException.process('播放器启动失败：${e.message}（请检查可执行文件与系统 PATH）', e);
    }
    trace?.mark('processCreated', {'pid': process.pid});
    final processIdentity = await _processController.capture(process.pid);
    if (windowLaunch != null) {
      unawaited(
        windowCoordinator!.bind(
          windowLaunch,
          processIdentity,
          ipcPipe!,
          launchedPid: process.pid,
        ),
      );
    }

    if (!_ownsLaunch(resolvedSessionId, ownershipGeneration)) {
      final termination = await _terminateCapturedProcess(
        pid: process.pid,
        expected: processIdentity,
        ipcPipeName: ipcPipe,
        requirePipeOwner: isMpv,
      );
      await _deleteLaunchArtifacts(
        sessionId: resolvedSessionId,
        launchEpoch: launchEpoch,
        artifactSessionId: artifactSessionId,
        artifactPaths: artifactPaths,
      );
      if (!termination.isSafeToRelaunch) {
        throw AppException.process('启动已过期，且无法确认旧播放器进程归属');
      }
      _ensureLaunchOwnership(resolvedSessionId, ownershipGeneration);
    }

    if (!automaticRecovery) {
      _recoveryStates[resolvedSessionId] = _PlaybackRecoveryState();
    } else {
      _recoveryStates.putIfAbsent(
        resolvedSessionId,
        _PlaybackRecoveryState.new,
      );
    }

    // ── 5. 注册独立会话并监听退出 ─────────────────────────────
    final dataDir = sessionDataDir;
    final livenessTracker = PlayerProcessLivenessTracker(
      controller: _processController,
      expectedIdentity: processIdentity,
      unverifiedPid: processIdentity == null ? process.pid : null,
      initialStatus: processIdentity == null
          ? PlayerProcessLiveness.unknown
          : PlayerProcessLiveness.alive,
    );
    final runtime = _PlayerSessionRuntime(
      sessionId: resolvedSessionId,
      pid: process.pid,
      isMpv: isMpv,
      processIdentity: processIdentity,
      livenessTracker: livenessTracker,
      statusFilePath: isMpv
          ? p.join(
              dataDir!.path,
              sessionStatusFileName(
                resolvedSessionId,
                launchEpoch: launchEpoch,
              ),
            )
          : null,
      commandFilePath: isMpv
          ? p.join(
              dataDir!.path,
              sessionCommandFileName(
                resolvedSessionId,
                launchEpoch: launchEpoch,
              ),
            )
          : null,
      progressFilePath: progressFilePath,
      ipcPipeName: ipcPipe,
      epoch: ++_runtimeEpoch,
      launchEpoch: launchEpoch,
      artifactSessionId: artifactSessionId,
      progressGeneration: progressGeneration,
      ownershipGeneration: ownershipGeneration,
      currentTrackUrl: entries[playlistStart].url,
      currentPlaylistPos: playlistStart,
      entries: (seasonTransition || implicit)
          ? <MediaEntry>[...entries, if (hasNextSeason) ...nextSeason!.entries]
          : List<MediaEntry>.unmodifiable(entries),
      watchLaterUrls: (seasonTransition || implicit)
          ? <String>[
              ...watchLaterUrls,
              if (hasNextSeason)
                ...nextSeason!.entries.map((entry) => authUrl(entry.url)),
            ]
          : List<String>.unmodifiable(watchLaterUrls),
      username: username,
      password: password,
      profileId: launchContext.profileId,
      launchContext: launchContext,
      schemeStartupArguments: config.hasMpvSchemeSelection ? startup : null,
      webDavFonts: webDavFonts,
      webDavFontsByEntry: webDavFontsByEntry,
      localFontDirectories: localFontDirectories,
      webDavFontLoader: webDavFontLoader,
      webDavFontFileLoader: webDavFontFileLoader,
      artifactPaths:
          (seasonTransition ||
              implicit ||
              routeVideoSources ||
              deferredFontLists.isNotEmpty)
          ? List<String>.of(artifactPaths)
          : List<String>.unmodifiable(artifactPaths),
    );
    runtime.persistentFontPaths.addAll(persistentFontPaths);
    runtime.subtitleLocalizations.addAll(subtitleLocalizations);
    runtime.routesVideoSources = routeVideoSources;
    if (routeVideoSources && !implicit) {
      runtime.videoSourcePlaylists[playlistPath!] = (0, entries.length);
      if (nextPlaylistPath != null) {
        runtime.videoSourcePlaylists[nextPlaylistPath] = (
          entries.length,
          nextSeason!.entries.length,
        );
      }
    }
    if (recoverySeason != null) {
      runtime.recoverySeasons[playlistPath!] = recoverySeason;
      if (nextPlaylistPath != null && recoveryNextSeason != null) {
        runtime.recoverySeasons[nextPlaylistPath] = recoveryNextSeason;
      }
    }
    if (seasonTransition || implicit) {
      runtime
        ..seasonPlanFilePath = seasonPlanFilePath
        ..seasonMarkerFilePath = seasonMarkerFilePath
        ..currentSeasonPlaylistPath = playlistPath
        ..currentStageLength = entries.length;
      await _writeSeasonEntries(runtime);
    }
    if (implicit) {
      runtime.implicitPlan = implicitPlan;
      runtime.queueFilePath = queueFile;
      runtime.rollingQueue = true;
      runtime.queueEntries[0] = initialQueueEntry!;
      final first = entries.first;
      runtime.entries
        ..clear()
        ..addAll(
          implicitPlan.items.map(
            (item) => MediaEntry(
              url: '',
              catalogPath: item.versions.first.path,
              title: item.versions.first.name,
            ),
          ),
        );
      runtime.watchLaterUrls
        ..clear()
        ..addAll(List.filled(runtime.entries.length, ''));
      runtime.entries[implicitPlan.index] = first;
      runtime.watchLaterUrls[implicitPlan.index] = authUrl(first.url);
      runtime.currentPlaylistPos = implicitPlan.index;
      implicitPlan.selected[implicitPlan.index] = implicitPlan
          .items[implicitPlan.index]
          .versions
          .firstWhere((v) => v.path == first.catalogPath);
      if (webDavFontsByEntry?.firstOrNull?.isUnavailable != true) {
        implicitPlan.prepared[first.catalogPath!] = PreparedVideoItem(
          entry: first,
          localFontDirectory: localFontDirectories?.firstOrNull,
          remoteFonts: webDavFontsByEntry?.firstOrNull,
        );
      }
    }
    if (implicit || routeVideoSources) await _writeSeasonEntries(runtime);
    _sessions[resolvedSessionId] = runtime;
    if (routeVideoSources) _watchVideoSources(runtime);
    _preparingFontPaths.remove(ownershipGeneration);
    for (final fonts in deferredFontLists) {
      unawaited(_watchDeferredFonts(runtime, fonts, scriptBase!));
    }
    if (implicit) unawaited(_watchImplicitQueue(runtime));
    _lastSessionId = resolvedSessionId;
    // 第二阶段：播放中动态监控（内存压力/网络异常/卡顿记录）。
    // 仅在本次会话状态为「正常注入且非 TS 直链」时启动；监控输出
    // 经 IPC 推送动态调整缓存参数，警告经 [onCacheWarning] 通知 UI。
    final session = cacheSession;
    if (isMpv &&
        _cachePolicy != null &&
        session != null &&
        session.shouldMonitor &&
        !isTsContainerUrl(entries[playlistStart].url)) {
      try {
        // shouldMonitor 已保证 result 非空（正常注入且非 TS 直链）。
        final injected = session.result!;
        _cachePolicy.startMonitor(
          sessionId: resolvedSessionId,
          url: entries[playlistStart].url,
          statusFilePath: runtime.statusFilePath!,
          initialDemuxerMaxBytes: injected.demuxerMaxBytes,
          initialCacheSecs: injected.cacheSecs,
          fileSizeBytes: injected.fileSizeBytes,
          bitrateMbps: injected.bitrateMbps,
          memoryBudgetBytes: injected.memoryBudgetBytes,
          minCacheSecs: injected.minCacheSecs,
          maxCacheSecs: injected.maxCacheSecs,
          fullCache: injected.fullCache,
          // 监控闭包**直接捕获本会话 sessionId**：同 URL 双会话并发
          // 时各推各的，不经过 URL 映射查找。
          onAdjustment: (a) => _handleCacheAdjustment(
            resolvedSessionId,
            a,
            runtime: runtime,
            generation: runtime.trackGeneration,
          ),
          onWarning: (msg) => _handleCacheWarning(resolvedSessionId, msg),
        );
      } catch (_) {
        // 增强层：监控启动失败静默，不影响播放。
      }
    }
    // 曲目检测始终启动：首集为 TS 时仍需发现后续非 TS；TS 稳定起播
    // 后也由此进入轻量顺序预读阶段。runtime 已注册，无需一秒竞态等待。
    if (!launchContext.isLocal &&
        entries[playlistStart].progressTarget == null &&
        isMpv &&
        _cachePolicy != null) {
      unawaited(
        _monitorDurationForCache(
          runtime,
          entries[playlistStart].url,
          userArgs: userArgs,
        ),
      );
    }
    final exitSync = _startExitSync(runtime);
    unawaited(exitSync);

    return PlayerLaunchResult(
      process: process,
      args: args,
      sessionId: resolvedSessionId,
      launchEpoch: launchEpoch,
      processIdentity: processIdentity,
      ipcPipeName: ipcPipe,
      statusFilePath: runtime.statusFilePath,
      commandFilePath: runtime.commandFilePath,
      progressFilePath: runtime.progressFilePath,
      nextSeasonPlaylistPath: nextPlaylistPath,
      seasonPlaylistPath: seasonTransition ? playlistPath : null,
      artifactPaths: runtime.artifactPaths,
    );
  }

  /// 校验可执行文件是否真实存在（仅当配置为绝对/相对路径时）。
  ///
  /// 仅含命令名（如 `mpv`）时交给系统 PATH 解析，返回 null（未知）。
  /// 返回非 null 表示存在问题描述。
  String? validateExecutable(PlayerConfig config) {
    final exe = config.executable.trim();
    if (exe.isEmpty) return '播放器路径不能为空';
    if (exe.contains('\\') || exe.contains('/')) {
      if (!File(exe).existsSync()) {
        return '文件不存在：$exe';
      }
    }
    return null;
  }

  // ── 智能缓存动态更新（mpv 时长上报 → 平均码率 → IPC 推送） ──

  /// 播放开始后监控 mpv 状态文件的 duration（第 5 行），上报缓存模块。
  ///
  /// mkv/mp4 等容器的时长在文件头部，mpv 打开即写入状态文件；
  /// 缓存模块据此计算平均码率（大小 ÷ 时长）并动态更新本次播放。
  /// 增强层：会话退出/读取失败/超时一律静默。
  ///
  /// [userArgs] 为本次播放的用户模板参数（首集注入时已使用）：
  /// 切集重算必须沿用，否则用户手动缓存参数会在下一集被自动策略
  /// 覆盖（尊重手动配置的语义不能随切集丢失）。
  Future<void> _monitorDurationForCache(
    _PlayerSessionRuntime runtime,
    String url, {
    List<String> userArgs = const [],
  }) async {
    final policy = _cachePolicy;
    if (policy == null) return;
    final sessionId = runtime.sessionId;
    if (runtime.statusFilePath == null) return;
    final file = File(runtime.statusFilePath!);
    // 状态文件必须由**本次播放**写入（mtime 不早于监控启动）：
    // 上次播放残留的文件（异常退出未清除）会被此检查拦截，避免
    // 把旧时长误报为本次播放。
    final launchCutoff = DateTime.now().subtract(const Duration(seconds: 1));
    // 当前正在播放的曲目（播放列表切集后更新为新集 URL）。
    var lastTrackUrl = url;
    // 每集时长上报一次（去重，切集后新集重新上报）。
    final reportedDurationGenerations = <int>{};
    final tsRuntimeEnabledGenerations = <int>{};
    final cacheTargetReachedGenerations = <int>{};
    final tsMonitorRequestedRestarts = <(int, int?)>{};
    (int, int?, double)? previousTsSample;
    // 持续轮询直到播放器退出：每轮**先读状态文件**（播放器退出前的
    // 最后数据仍处理），再检查进程存活——避免进程快速退出时漏掉
    // 已写入的状态（同时使测试不依赖进程存活时长）。
    while (true) {
      await Future<void>.delayed(const Duration(seconds: 1));
      if (!identical(_sessions[sessionId], runtime)) return;
      try {
        if (!file.existsSync()) {
          if (!await _shouldContinueRuntimeWork(runtime)) return;
          continue;
        }
        final lines = await file.readAsLines();
        if (lines.length < 2) {
          if (!await _shouldContinueRuntimeWork(runtime)) return;
          continue;
        }
        if (runtime.queueFilePath != null &&
            (lines.length < 26 ||
                lines[25] != '1' ||
                int.tryParse(lines[23]) != runtime.queueGeneration)) {
          if (!await _shouldContinueRuntimeWork(runtime)) return;
          continue;
        }
        // ── 播放列表切集检测（状态文件第 2 行为当前 path） ──
        // 与正在监控的曲目不同（URL 编码规范化比较）→ 新集：
        // 重新探测/计算缓存参数并推送，同时更新监控基准。
        if (lines.length >= 2) {
          final track = _openedTrack(lines);
          final playlistPos = int.tryParse(lines.first.trim());
          final playlistEntryChanged =
              playlistPos != null &&
              playlistPos >= 0 &&
              runtime.currentPlaylistPos != null &&
              playlistPos != runtime.currentPlaylistPos;
          if (track.isNotEmpty &&
              (!_sameTrack(track, lastTrackUrl) || playlistEntryChanged)) {
            lastTrackUrl = track;
            // 代际令牌：递增使在途的旧切集调用过期——快速连续切集时
            // （前集探测 HEAD 可能 1.5s 超时，慢于轮询 1s），旧集完成
            // 后不得用旧基准覆盖新集的监控/推送。
            runtime.currentTrackUrl = track;
            runtime.currentReportedTrack = stripUserInfo(lines[1].trim());
            runtime.currentPlaylistPos = playlistPos;
            final generation = ++runtime.trackGeneration;
            // 在同一后台 watcher 内等待策略完成，避免同轮 duration 先于
            // HEAD/认证探测写入 null 大小；不阻塞播放器或 UI。
            await _handleTrackChanged(
              track,
              runtime,
              policy,
              file.path,
              userArgs: userArgs,
              generation: generation,
            );
            if (!_isRuntimeCurrent(runtime, generation)) continue;
          }
        }
        if (!['http', 'https'].contains(Uri.tryParse(lastTrackUrl)?.scheme)) {
          if (!await _shouldContinueRuntimeWork(runtime)) return;
          continue;
        }
        final currentState = policy.sessionState(sessionId);
        final timePos = lines.length > 3 ? double.tryParse(lines[3]) : null;
        final seeking = lines.length > 13
            ? switch (lines[13].trim()) {
                '1' => true,
                '0' => false,
                _ => null,
              }
            : null;
        final restartSerial = lines.length > 14
            ? int.tryParse(lines[14].trim())
            : null;
        // 连续健康采样确认当前曲目已推进，restart 本身不代表缓存暂停结束。
        final currentGeneration = runtime.trackGeneration;
        final healthy =
            seeking == false &&
            lines.length > 9 &&
            lines[9].trim() == '0' &&
            lines[2].trim() == '0' &&
            restartSerial != null &&
            restartSerial > 0 &&
            timePos != null &&
            timePos >= 0;
        final previous = previousTsSample;
        final advancing =
            healthy &&
            previous != null &&
            previous.$1 == currentGeneration &&
            previous.$2 == restartSerial &&
            timePos >= previous.$3 + 0.25;
        previousTsSample = healthy
            ? (currentGeneration, restartSerial, timePos)
            : null;
        final ipcState = _cacheIpcStates[sessionId];
        if (isTsContainerUrl(lastTrackUrl) &&
            seeking == true &&
            ipcState != null &&
            ipcState.monitoredRestart != null) {
          policy.stopMonitor(sessionId);
          ipcState.monitoredRestart = null;
          tsMonitorRequestedRestarts.remove((currentGeneration, restartSerial));
        }
        if (isTsContainerUrl(lastTrackUrl) &&
            currentState?.tsOnly == true &&
            (seeking == true || (restartSerial != null && restartSerial > 0)) &&
            !tsRuntimeEnabledGenerations.contains(currentGeneration)) {
          final enabled = await _enableTsRuntimeCache(
            runtime,
            lastTrackUrl,
            policy,
            file.path,
            userArgs: userArgs,
            generation: currentGeneration,
            startMonitor: false,
          );
          if (enabled) tsRuntimeEnabledGenerations.add(currentGeneration);
        }
        if (isTsContainerUrl(lastTrackUrl) &&
            advancing &&
            policy.sessionState(sessionId)?.tsRuntime == true &&
            tsMonitorRequestedRestarts.add((
              currentGeneration,
              restartSerial,
            ))) {
          PlaybackStartupTrace.current?.mark('tsPlaybackAdvancing', {
            'generation': currentGeneration,
          });
          _applyPolicyState(
            runtime,
            lastTrackUrl,
            policy,
            file.path,
            generation: currentGeneration,
            seekableCacheEnabled: false,
            expectedRestartSerial: restartSerial,
          );
        }
        final target = _cacheIpcStates[sessionId]?.appliedCacheSecs;
        final forward = lines.length > 15 ? double.tryParse(lines[15]) : null;
        if (target != null &&
            forward != null &&
            forward >= target &&
            _cacheIpcStates[sessionId]?.appliedGeneration ==
                currentGeneration &&
            cacheTargetReachedGenerations.add(currentGeneration)) {
          PlaybackStartupTrace.current?.mark('cacheTargetReached', {
            'generation': currentGeneration,
            'forwardSec': forward,
            'targetSec': target,
          });
        }
        // ── 当前集时长上报（mpv 打开 mkv/mp4 即写入） ──
        final duration = lines.length > 4 ? double.tryParse(lines[4]) : null;
        if (duration != null &&
            duration > 0 &&
            policy.sessionState(sessionId)?.shouldMonitor == true &&
            (!isTsContainerUrl(lastTrackUrl) ||
                (advancing &&
                    _cacheIpcStates[sessionId]?.monitoredRestart ==
                        (runtime.trackGeneration, restartSerial))) &&
            file.lastModifiedSync().isAfter(launchCutoff) &&
            reportedDurationGenerations.add(runtime.trackGeneration)) {
          final resolution = lines.length > 12 && lines[12].trim().isNotEmpty
              ? lines[12].trim()
              : null;
          final observedSize = currentState?.usedDirectoryMetadata == true
              ? await _readOpenedMediaSize(runtime, file.path, lastTrackUrl)
              : null;
          if (!_isRuntimeCurrent(runtime, currentGeneration)) continue;
          policy.recordDuration(
            sessionId,
            lastTrackUrl,
            duration,
            resolution: resolution,
            observedFileSizeBytes: observedSize,
          );
        }
      } catch (e) {
        _logCache('Duration monitor: status file read failed, stopped ($e)');
        return; // 增强层：监控失败静默。
      }
      if (!await _shouldContinueRuntimeWork(runtime)) return;
    }
  }

  Future<int?> _readOpenedMediaSize(
    _PlayerSessionRuntime runtime,
    String statusPath,
    String url,
  ) async {
    try {
      final value = jsonDecode(
        await File('$statusPath.media.json').readAsString(),
      );
      if (value is Map &&
          value['epoch'] == runtime.launchEpoch &&
          value['path'] is String &&
          _sameTrack(value['path'] as String, url)) {
        final size = value['size'];
        if (size is num && size.isFinite && size >= 1) return size.toInt();
      }
    } on FileSystemException {
      // MPV 原子替换媒体快照期间可能尚不可读。
    } on FormatException {
      _logCache('Invalid MPV media snapshot');
    }
    return null;
  }

  /// 播放列表切集：重新计算新集的缓存参数并推送 mpv。
  ///
  /// 首集参数（--cache-secs/--demuxer-max-bytes）对 mpv 全局生效，
  /// 但不同集的码率/大小不同，切集后按新集重新探测与计算更精确；
  /// 同时重新注册监控基准（后续动态调整定位到新集）。
  /// [generation] 为本次切集的代际令牌：await 探测期间若又发生了
  /// 更新的切集（代际已递增），本结果过期，副作用（IPC 推送/监控
  /// 重建）全部丢弃——防止旧基准覆盖新集。
  /// 增强层：任何失败静默，mpv 继续使用当前参数。
  Future<void> _handleTrackChanged(
    String track,
    _PlayerSessionRuntime runtime,
    CachePolicyProvider policy,
    String statusFilePath, {
    List<String> userArgs = const [],
    int generation = 0,
  }) async {
    final sessionId = runtime.sessionId;
    if (!['http', 'https'].contains(Uri.tryParse(track)?.scheme)) {
      policy.stopMonitor(sessionId, clearSession: true);
      return;
    }
    try {
      _logCache(
        'Track changed: ${_redactUrlForLog(track)} '
        '-> recomputing cache args',
      );
      await policy.buildCacheArgs(
        sessionId: sessionId,
        url: track,
        authHeader: isSameOrigin(runtime.launchContext?.serverUrl ?? '', track)
            ? _authHeaders[sessionId]
            : null,
        // 沿用用户手动缓存参数（与首集一致：尊重手动配置）。
        userArgs: userArgs,
      );
      if (!await _statusStillMatchesTrack(
        statusFilePath,
        track,
        runtime.currentPlaylistPos,
      )) {
        if (_isRuntimeCurrent(runtime, generation)) {
          ++runtime.trackGeneration;
        }
        return;
      }
      // 过期检查：期间又发生了更新的切集 → 本结果丢弃（窄竞态防护）。
      if (!_isRuntimeCurrent(runtime, generation)) return;
      // 更新播放中动态监控的基准（新集码率/大小/缓存初值）。
      // 注意：TS 直链/跳过分支的会话状态不允许启动动态监控，
      // 此时必须停止上一集遗留的监控——否则旧监控会继续以旧基准
      // 采样同一状态文件的新集数据，产生错误调整。
      _applyPolicyState(
        runtime,
        track,
        policy,
        statusFilePath,
        generation: generation,
        seekableCacheEnabled: !isTsContainerUrl(track),
      );
    } catch (_) {
      // 增强层：切集重算失败静默，不影响播放。
    }
  }

  Future<bool> _statusStillMatchesTrack(
    String statusFilePath,
    String expectedTrack,
    int? expectedPlaylistPos,
  ) async {
    try {
      final lines = await File(statusFilePath).readAsLines();
      if (lines.length < 2) return true;
      final currentTrack = _openedTrack(lines);
      final currentPlaylistPos = int.tryParse(lines.first.trim());
      if (currentTrack.isEmpty) return true;
      return _sameTrack(currentTrack, expectedTrack) &&
          (expectedPlaylistPos == null ||
              currentPlaylistPos == null ||
              currentPlaylistPos == expectedPlaylistPos);
    } on FileSystemException {
      // Lua 原子替换状态文件的短暂空窗不判定为切集。
      return true;
    }
  }

  Future<bool> _enableTsRuntimeCache(
    _PlayerSessionRuntime runtime,
    String track,
    CachePolicyProvider policy,
    String statusFilePath, {
    required List<String> userArgs,
    required int generation,
    bool startMonitor = true,
    int? expectedRestartSerial,
  }) async {
    try {
      await policy.buildCacheArgs(
        sessionId: runtime.sessionId,
        url: track,
        authHeader: isSameOrigin(runtime.launchContext?.serverUrl ?? '', track)
            ? _authHeaders[runtime.sessionId]
            : null,
        userArgs: userArgs,
        runtimeTs: true,
      );
      if (!_isRuntimeCurrent(runtime, generation)) return false;
      _applyPolicyState(
        runtime,
        track,
        policy,
        statusFilePath,
        generation: generation,
        seekableCacheEnabled: false,
        startMonitor: startMonitor,
        expectedRestartSerial: expectedRestartSerial,
      );
      return policy.sessionState(runtime.sessionId)?.shouldMonitor == true;
    } catch (_) {
      return false;
    }
  }

  void _applyPolicyState(
    _PlayerSessionRuntime runtime,
    String track,
    CachePolicyProvider policy,
    String statusFilePath, {
    required int generation,
    required bool seekableCacheEnabled,
    bool startMonitor = true,
    int? expectedRestartSerial,
  }) {
    if (!_isRuntimeCurrent(runtime, generation)) return;
    final state = policy.sessionState(runtime.sessionId);
    PlaybackStartupTrace.current?.mark('cachePolicyTransition', {
      'generation': generation,
      'tsOnly': state?.tsOnly,
      'tsRuntime': state?.tsRuntime,
      'shouldMonitor': state?.shouldMonitor,
    });
    if (state?.tsOnly == true) {
      policy.stopMonitor(runtime.sessionId);
      _queueCacheUpdate(
        runtime,
        generation: generation,
        reset: true,
        cacheEnabled: false,
        seekableCacheEnabled: false,
      );
      return;
    }
    final result = state?.result;
    if (state?.shouldMonitor != true || result == null || result.skipped) {
      policy.stopMonitor(runtime.sessionId);
      return;
    }
    Future<void> monitorAfterApplied() async {
      if (!startMonitor) return;
      if (isTsContainerUrl(track)) {
        final latest = await File(statusFilePath).readAsLines();
        if (!_isRuntimeCurrent(runtime, generation) ||
            latest.length <= 14 ||
            latest[13].trim() != '0' ||
            latest[9].trim() != '0' ||
            latest[2].trim() != '0' ||
            (expectedRestartSerial != null &&
                int.tryParse(latest[14]) != expectedRestartSerial)) {
          return;
        }
      }
      policy.startMonitor(
        sessionId: runtime.sessionId,
        url: track,
        statusFilePath: statusFilePath,
        initialDemuxerMaxBytes: result.demuxerMaxBytes,
        initialCacheSecs: result.cacheSecs,
        fileSizeBytes: result.fileSizeBytes,
        bitrateMbps: result.bitrateMbps,
        memoryBudgetBytes: result.memoryBudgetBytes,
        minCacheSecs: result.minCacheSecs,
        maxCacheSecs: result.maxCacheSecs,
        fullCache: result.fullCache,
        onAdjustment: (adjustment) => _handleCacheAdjustment(
          runtime.sessionId,
          adjustment,
          runtime: runtime,
          generation: generation,
        ),
        onWarning: (message) => _handleCacheWarning(runtime.sessionId, message),
      );
      if (isTsContainerUrl(track)) {
        _cacheIpcStates[runtime.sessionId]?.monitoredRestart = (
          generation,
          expectedRestartSerial,
        );
      }
    }

    _queueCacheUpdate(
      runtime,
      generation: generation,
      reset: true,
      cacheEnabled: true,
      seekableCacheEnabled: seekableCacheEnabled,
      demuxerMaxBytes: result.demuxerMaxBytes,
      cacheSecs: result.cacheSecs,
      onApplied: isTsContainerUrl(track) ? monitorAfterApplied : null,
    );
    if (!isTsContainerUrl(track)) monitorAfterApplied();
  }

  /// 日志用 URL 脱敏：仅保留 `scheme://host[:port]/path`（签名 token
  /// 等 query 参数不落终端日志；与缓存模块诊断快照规则一致）。
  static String _redactUrlForLog(String value) {
    final uri = Uri.tryParse(value);
    if (uri == null) return '<unparseable>';
    final buffer = StringBuffer()
      ..write(uri.scheme)
      ..write('://')
      ..write(uri.host);
    if (uri.hasPort) {
      buffer
        ..write(':')
        ..write(uri.port);
    }
    buffer.write(uri.path.isEmpty ? '/' : uri.path);
    return buffer.toString();
  }

  /// 该切集调用是否为该会话最新的一次（代际一致）。
  bool _isRuntimeCurrent(_PlayerSessionRuntime runtime, int generation) =>
      identical(_sessions[runtime.sessionId], runtime) &&
      runtime.trackGeneration == generation;

  /// URL 规范化比较（mpv 状态文件的 path 与 launch 的 url 可能存在
  /// 百分号编码差异，如 %20 与空格）。
  static bool _sameTrack(String a, String b) {
    if (a == b) return true;
    try {
      if (Uri.decodeFull(a) == Uri.decodeFull(b)) return true;
    } catch (_) {}
    return false;
  }

  static String _openedTrack(List<String> lines) => stripUserInfo(
    lines.length > 26 && lines[26].isNotEmpty ? lines[26] : lines[1].trim(),
  );

  /// 码率就绪回调（携带 sessionId：同 URL 双会话并发不串线）。
  ///
  /// 增强层原则：会话不存在/已退出/推送失败一律静默，不影响播放。
  void _handlePolicyReady(
    String sessionId,
    String url,
    CachePolicyResult result,
  ) {
    if (result.skipped) return;
    final runtime = _sessions[sessionId];
    final state = _cachePolicy?.sessionState(sessionId);
    if (runtime == null ||
        state?.shouldMonitor != true ||
        !_sameTrack(runtime.currentTrackUrl ?? '', url)) {
      return;
    }
    _queueCacheUpdate(
      runtime,
      generation: runtime.trackGeneration,
      reset: true,
      cacheEnabled: true,
      seekableCacheEnabled: !isTsContainerUrl(url),
      demuxerMaxBytes: result.demuxerMaxBytes,
      cacheSecs: result.cacheSecs,
    );
  }

  /// 播放中动态调整回调（携带 sessionId，直接推送本会话）：
  /// 经 mpv IPC 推送调整后的缓存参数。
  ///
  /// 增强层原则：会话不存在/已退出/推送失败一律静默。
  void _handleCacheAdjustment(
    String sessionId,
    CacheAdjustment adjustment, {
    required _PlayerSessionRuntime runtime,
    required int generation,
  }) {
    if (runtime.sessionId != sessionId ||
        runtime.queueFilePath != null && runtime.currentTrackUrl == null ||
        !_isRuntimeCurrent(runtime, generation)) {
      return;
    }
    _queueCacheUpdate(
      runtime,
      generation: generation,
      demuxerMaxBytes: adjustment.demuxerMaxBytes,
      cacheSecs: adjustment.cacheSecs,
    );
  }

  /// 播放中动态保护的用户警告（携带 sessionId：同 URL 双会话时 UI
  /// 可区分来源）：消息带会话标识后仅转发 UI 回调（弹窗中文提示）；
  /// 终端诊断日志由监控模块内部输出英文。
  void _handleCacheWarning(String sessionId, String message) {
    onCacheWarning?.call('[会话 $sessionId] $message');
  }

  /// 按 session 串行并合并缓存目标。旧任务在真正写入前再次核对
  /// runtime/曲目代际；失败最多重试三次，避免 monitor 已更新内部状态
  /// 而播放器永远停留在旧值。
  void _queueCacheUpdate(
    _PlayerSessionRuntime runtime, {
    required int generation,
    int? demuxerMaxBytes,
    int? cacheSecs,
    bool? cacheEnabled,
    bool? seekableCacheEnabled,
    bool reset = false,
    Future<void> Function()? onApplied,
  }) {
    if (!_isRuntimeCurrent(runtime, generation) ||
        !runtime.isMpv ||
        runtime.ipcPipeName == null) {
      return;
    }
    final state = _cacheIpcStates.putIfAbsent(
      runtime.sessionId,
      _CacheIpcState.new,
    );
    if (reset) {
      state
        ..demuxerMaxBytes = null
        ..cacheSecs = null
        ..cacheEnabled = null
        ..seekableCacheEnabled = null;
    }
    if (demuxerMaxBytes != null) state.demuxerMaxBytes = demuxerMaxBytes;
    if (cacheSecs != null) state.cacheSecs = cacheSecs;
    if (cacheEnabled != null) state.cacheEnabled = cacheEnabled;
    if (seekableCacheEnabled != null) {
      state.seekableCacheEnabled = seekableCacheEnabled;
    }
    final revision = ++state.revision;
    state.tail = state.tail
        .then((_) async {
          // 新目标已经入队时直接丢弃旧目标，由最后一项一次性写完整状态。
          if (state.revision != revision ||
              !_isRuntimeCurrent(runtime, generation)) {
            return;
          }
          Object? lastError;
          for (var attempt = 0; attempt < 3; attempt++) {
            if (!_isRuntimeCurrent(runtime, generation) ||
                state.revision != revision) {
              return;
            }
            try {
              if (!await _shouldContinueRuntimeWork(runtime)) {
                _logCache(
                  'IPC cache update skipped: session=${runtime.sessionId}, '
                  'player not running | requested ${_cacheIpcSummary(state)}',
                );
                return;
              }
              PlaybackStartupTrace.current?.mark('cacheIpcSent', {
                'generation': generation,
                'revision': revision,
                'attempt': attempt + 1,
              });
              final ok = await _runIpcUpdate(
                runtime.ipcPipeName!,
                demuxerMaxBytes: state.demuxerMaxBytes,
                cacheSecs: state.cacheSecs,
                cacheEnabled:
                    state.appliedGeneration == generation &&
                        state.appliedCacheEnabled == state.cacheEnabled
                    ? null
                    : state.cacheEnabled,
                seekableCacheEnabled:
                    state.appliedGeneration == generation &&
                        state.appliedSeekableCacheEnabled ==
                            state.seekableCacheEnabled
                    ? null
                    : state.seekableCacheEnabled,
              );
              PlaybackStartupTrace.current?.mark('cacheIpcResult', {
                'generation': generation,
                'revision': revision,
                'attempt': attempt + 1,
                'applied': ok,
                'cacheEnabled': state.cacheEnabled,
                'cacheSecs': state.cacheSecs,
                'demuxerMaxBytes': state.demuxerMaxBytes,
              });
              if (ok &&
                  _isRuntimeCurrent(runtime, generation) &&
                  state.revision == revision) {
                state.appliedGeneration = generation;
                state.appliedCacheSecs = state.cacheSecs;
                state.appliedCacheEnabled = state.cacheEnabled;
                state.appliedSeekableCacheEnabled = state.seekableCacheEnabled;
                await onApplied?.call();
                _logCache(
                  'IPC cache update applied: session=${runtime.sessionId} | '
                  '${_cacheIpcSummary(state)}',
                );
                return;
              }
              lastError = StateError('mpv returned no success response');
            } catch (e) {
              lastError = e;
            }
            await Future<void>.delayed(
              Duration(milliseconds: 150 * (attempt + 1)),
            );
          }
          _logCache(
            'IPC cache update failed after 3 attempts: '
            'session=${runtime.sessionId} | requested '
            '${_cacheIpcSummary(state)} | player may keep previous values'
            '${lastError != null ? ' | error=$lastError' : ''}',
          );
        })
        .catchError((_) {
          // 增强层：队列异常静默，后续新目标仍可继续入队。
        });
  }

  /// 在独立 isolate 中通过 named pipe 更新 mpv 缓存属性。
  ///
  /// 字段为 null 时跳过对应属性（部分更新）。win32 CreateFile 打开
  /// named pipe 在服务端忙时会同步阻塞主线程（最长约 20 秒），绝不
  /// 能跑在 UI isolate（曾导致软件间歇性"未响应"）。
  Future<bool> _runIpcUpdate(
    String pipeName, {
    required int? demuxerMaxBytes,
    required int? cacheSecs,
    bool? cacheEnabled,
    bool? seekableCacheEnabled,
  }) async {
    final injected = _cacheIpcUpdater;
    if (injected != null) {
      return injected(
        pipeName,
        demuxerMaxBytes: demuxerMaxBytes,
        cacheSecs: cacheSecs,
        cacheEnabled: cacheEnabled,
        seekableCacheEnabled: seekableCacheEnabled,
      );
    }
    return Isolate.run(() async {
      final controller = MpvSessionController(pipeName: pipeName);
      final connected = await controller.connect(
        timeout: const Duration(seconds: 3),
        retryInterval: const Duration(milliseconds: 200),
      );
      if (!connected) return false;
      try {
        if (seekableCacheEnabled != null) {
          await controller.setProperty(
            'demuxer-seekable-cache',
            seekableCacheEnabled ? 'yes' : 'no',
          );
        }
        if (demuxerMaxBytes != null) {
          await controller.setProperty('demuxer-max-bytes', demuxerMaxBytes);
        }
        if (cacheSecs != null) {
          await controller.setProperty('cache-secs', cacheSecs);
        }
        if (cacheEnabled != null) {
          await controller.setProperty('cache', cacheEnabled ? 'yes' : 'no');
        }
        return true;
      } finally {
        await controller.disconnect();
      }
    });
  }

  static String _cacheIpcSummary(_CacheIpcState state) {
    final values = <String>[
      if (state.cacheEnabled != null)
        'cache=${state.cacheEnabled! ? 'yes' : 'no'}',
      if (state.cacheSecs != null) 'cache-secs=${state.cacheSecs}',
      if (state.demuxerMaxBytes != null)
        'demuxer-max-bytes=${state.demuxerMaxBytes} '
            '(${_formatCacheBytes(state.demuxerMaxBytes!)})',
      if (state.seekableCacheEnabled != null)
        'demuxer-seekable-cache='
            '${state.seekableCacheEnabled! ? 'yes' : 'no'}',
    ];
    return values.isEmpty ? 'no cache properties' : values.join(', ');
  }

  static String _formatCacheBytes(int bytes) {
    if (bytes >= 1024 * 1024 * 1024) {
      return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)}GiB';
    }
    if (bytes >= 1024 * 1024) {
      return '${(bytes / (1024 * 1024)).toStringAsFixed(1)}MiB';
    }
    if (bytes >= 1024) {
      return '${(bytes / 1024).toStringAsFixed(1)}KiB';
    }
    return '${bytes}B';
  }

  // ── 单集参数（模板渲染） ────────────────────────────────────

  /// 分类注入：解析本次播放条目的影片元数据。
  ///
  /// 分类注入与启用的自动方案共用一次实际起播条目查询。
  Future<PlaybackMediaInfo?> _resolveMediaInfo(
    MediaEntry entry,
    String sourceId,
    PlayerConfig config,
  ) async {
    final resolver = mediaInfoResolver;
    final path = entry.catalogPath;
    if ((config.argInjectionAllEnabled && !config.needsMpvSchemeCategory) ||
        resolver == null ||
        path == null) {
      return null;
    }
    final trace = PlaybackStartupTrace.current;
    trace?.mark('mediaCategoryLookupStart');
    try {
      return await resolver(sourceId, path);
    } on Exception {
      debugPrint('Playback media category lookup failed');
      return null;
    } finally {
      trace?.mark('mediaCategoryLookupFinished');
    }
  }

  /// 展开参数模板；返回最终参数列表。
  ///
  /// [userArgs] 为分类过滤后的模板行；含占位符但值为空的参数整条移除
  /// （如无字幕时的 `--sub-file={subfile}`）；模板若未包含 `{url}`，
  /// 则把视频地址追加到末尾兜底。
  List<String> _buildArgs(
    List<String> userArgs,
    String videoUrl,
    String? subUrl,
    int? startSec, {
    Set<String> schemeLiterals = const {},
  }) {
    final values = <String, String>{
      'url': videoUrl,
      'subfile': subUrl ?? '',
      'start': startSec?.toString() ?? '',
    };

    final args = <String>[];
    for (final template in userArgs) {
      final resolved = schemeLiterals.contains(template)
          ? template
          : _resolveTemplate(template, values);
      if (resolved != null) args.add(resolved);
    }

    // 兜底：模板里没有任何 {url} 占位符时，保证视频地址一定传入。
    final hasUrlPlaceholder = userArgs.any(
      (a) => !schemeLiterals.contains(a) && a.contains('{url}'),
    );
    if (!hasUrlPlaceholder) args.add(videoUrl);

    return args;
  }

  /// 展开单个参数模板；无值占位符从模板中剔除，剔除后若只剩
  /// 「空选项外壳」（如 `--start=`）则整项移除（返回 null）。
  ///
  /// 与旧行为（含任一空值占位符即整项移除）的区别：同一参数项含多个
  /// 占位符时（如 `--sub-file={subfile} --start={start}`），无值的
  /// `{start}` 不再导致有值的 `{subfile}` 一起丢失。
  String? _resolveTemplate(String template, Map<String, String> values) {
    var out = template;
    for (final entry in values.entries) {
      out = out.replaceAll('{${entry.key}}', entry.value);
    }
    return _stripEmptyTokens(out);
  }

  /// 剔除空 token：残留占位符（无值未替换）与空选项外壳（`--start=`）。
  /// 结果为空返回 null（该参数项移除）。
  static String? _stripEmptyTokens(String raw) {
    final tokens = raw.split(RegExp(r'\s+')).where((t) => t.isNotEmpty);
    final kept = tokens
        .where((t) {
          if (t.contains('{') || t.contains('}')) return false; // 残留占位符
          if (RegExp(r'^--?[\w.-]+=$').hasMatch(t)) {
            return false; // --start= 空外壳
          }
          return true;
        })
        .join(' ');
    return kept.isEmpty ? null : kept;
  }

  // ── 播放列表参数（自动切集） ────────────────────────────────

  /// 组装播放列表参数：仅注入全局项与各集 URL。
  ///
  /// 说明：mpv 的 `--{ ... --}` per-file 作用域只对 per-file 选项有效，
  /// 而 `--sub-file`/`--start` 是全局选项，在作用域内不生效，
  /// 因此字幕与续播分别由：
  /// - 字幕：`--script=` 注入的 sub-add 脚本（每集按 playlist-pos 注入）；
  /// - 续播：预写首集 watch_later 文件（mpv 原生恢复）。
  @visibleForTesting
  List<String> buildListArgs({
    required PlayerConfig config,
    required String playlistPath,
    int playlistStart = 0,
    List<String>? userArgs,
  }) {
    return _buildListArgs(
      userArgs: userArgs ?? config.args,
      playlistPath: playlistPath,
      playlistStart: playlistStart,
    );
  }

  List<String> _buildListArgs({
    required List<String> userArgs,
    required String playlistPath,
    required int playlistStart,
    Set<String> schemeLiterals = const {},
  }) {
    final args = <String>[];

    // 无占位符的静态模板项 → 全局参数。
    for (final t in userArgs) {
      if (schemeLiterals.contains(t) || !t.contains('{')) args.add(t);
    }

    // 多集由 M3U 的 EXTINF 绑定条目标题，播放地址原样保留。
    // 含 {url} 的模板项在多集模式下不再逐集展开。
    args.add('--playlist=$playlistPath');
    // 播放起点：从点击的集开始（之前的集仍在播放列表中）。
    if (playlistStart > 0) {
      args.add('--playlist-start=$playlistStart');
    }
    return args;
  }

  // ── 退出检测与进度写回 ───────────────────────────────────────

  /// detached 模式无法读取 exitCode，改用系统命令轮询探活：
  Future<void> _startExitSync(_PlayerSessionRuntime runtime) {
    runtime.exitSyncPending = true;
    return runtime.exitSyncFuture = _watchExitAndSync(runtime).whenComplete(() {
      runtime.exitSyncPending = false;
    });
  }

  /// 进程消失后执行进度同步（逐媒体日志 + watch_later → 进度库）。
  Future<void> _watchExitAndSync(_PlayerSessionRuntime runtime) async {
    // watcher、界面查询和诊断共享同一个 tracker；unknown 只允许继续等待，
    // 探活重试耗尽时保留 runtime，不清理也不把状态改成已退出。
    await _calibrateVideoClock(runtime);
    final tracker = runtime.livenessTracker;
    while (true) {
      final liveness = await tracker.sample();
      if (!_ownsLaunch(runtime.sessionId, runtime.ownershipGeneration) ||
          !identical(_sessions[runtime.sessionId], runtime)) {
        return;
      }
      if (liveness == PlayerProcessLiveness.exited) break;
      if (liveness == PlayerProcessLiveness.unknown) {
        if (tracker.unknownRetryExhausted) return;
      } else if (await _hasOwnedIdleCompletion(runtime)) {
        final termination = await _terminateRuntimeProcess(runtime);
        if (termination == PlayerTerminationOutcome.alreadyExited) break;
        // 只有确认已发出定向终止时才继续等待退出；身份未知或终止失败
        // 均保持会话，避免 watcher 反复尝试破坏性操作。
        if (termination != PlayerTerminationOutcome.terminated) return;
      }
      await _reportCurrentVideoProgress(runtime);
      await _syncTemporaryProgress(runtime);
      // 探活未知时不能把残留的失败日志解释为当前进程失败，
      // 否则恢复链可能在无法确认归属时终止或重启播放器。
      if (liveness == PlayerProcessLiveness.alive &&
          await _tryHandlePlaybackFailure(runtime)) {
        return;
      }
      final delay = tracker.nextProbeDelay;
      if (delay == null) return;
      await Future<void>.delayed(delay);
    }
    // 初次打开失败时 MPV 可能在一个轮询周期内退出；进程消失后再读一次
    // JSONL，避免遗漏 shutdown 前刚写入的 end-file error。
    await _syncTemporaryProgress(runtime);
    if (await _tryHandlePlaybackFailure(runtime)) return;
    // 只更新仍指向本 runtime 的会话；同 ID 已重新启动时不干预新进程。
    if (!identical(_sessions[runtime.sessionId], runtime)) return;
    await _reportCurrentVideoProgress(runtime, stopped: true);
    // 会话退出：停止本会话的播放中动态监控并清理认证头与切集代际。
    _cleanupCacheRuntime(runtime);
    if (runtime.isMpv) {
      runtime.exitProgressSynced = true;
      try {
        runtime.exitEofIndex = await _syncProgress(
          runtime,
          runtime.entries,
          onExit: true,
        );
      } catch (e) {
        // ignore: avoid_print
        print(
          'Playback progress synchronization failed '
          '(error-type=${e.runtimeType})',
        );
      }
      if (!runtime.networkStopNotified &&
          runtime.exitNetworkFailure?.networkAction ==
              EpisodeNetworkFailureMode.stop &&
          identical(_sessions[runtime.sessionId], runtime) &&
          _ownsLaunch(runtime.sessionId, runtime.ownershipGeneration)) {
        runtime.networkStopNotified = true;
        _emitPlaybackRecovery(
          runtime,
          PlaybackRecoveryStage.networkStopped,
          runtime.exitNetworkFailure!.error.startsWith('HTTP media')
              ? '网络播放超时，可从播放栏重试当前集'
              : '网络连接异常，播放已停止',
        );
      }
    }
  }

  Future<bool> _hasOwnedIdleCompletion(_PlayerSessionRuntime runtime) async {
    final path = runtime.statusFilePath;
    if (path == null ||
        runtime.launchEpoch.isEmpty ||
        runtime.entries.isEmpty) {
      return false;
    }
    try {
      final marker = MpvIdleCompletionMarker.parse(
        await File(path).readAsLines(),
      );
      return marker?.matches(
            expectedLastPlaylistPos:
                (runtime.queueFilePath != null
                    ? runtime.entries.length
                    : runtime.currentStageLength ?? runtime.entries.length) -
                1,
            expectedLaunchEpoch: runtime.launchEpoch,
          ) ??
          false;
    } on FileSystemException {
      return false;
    }
  }

  Future<void> _syncTemporaryProgress(_PlayerSessionRuntime runtime) async {
    final progressService = _progressService;
    final path = runtime.progressFilePath;
    if (progressService == null || path == null || runtime.entries.isEmpty) {
      return;
    }
    try {
      await _restoreManualVideoResets(runtime);
      final nextOffset = await _progressSyncCoordinator.run<int>(
        sessionId: runtime.sessionId,
        generation: runtime.progressGeneration,
        action: () =>
            const MpvPlaybackProgressSynchronizer().syncTemporaryCheckpoints(
              progressService: progressService,
              profileId: runtime.profileId,
              entries: runtime.entries,
              journalFile: File(path),
              startLine: runtime.temporaryProgressJournalByteOffset,
              ignoreBefore: _manualResets[runtime.profileId] ?? const {},
              expectedEpoch: runtime.launchEpoch.isEmpty
                  ? null
                  : runtime.launchEpoch,
            ),
      );
      if (nextOffset != null) {
        runtime.temporaryProgressJournalByteOffset = nextOffset;
      }
    } catch (_) {
      // 临时播放点属于容错增强；落库失败不影响播放器退出监听。
    }
  }

  Future<bool> _tryHandlePlaybackFailure(_PlayerSessionRuntime runtime) async {
    if (!runtime.isMpv || runtime.entries.isEmpty) return false;
    // 已确认退出的进程仍可能在关闭前写下加载错误。
    if (runtime.livenessTracker.status == PlayerProcessLiveness.unknown) {
      return false;
    }
    final launchContext = runtime.launchContext;
    if (launchContext == null) return false;
    final config = launchContext.recovery;
    if (!config.enabled) return false;
    final state = _recoveryStates[runtime.sessionId];
    if (state == null || state.recovering || state.attempts >= 3) return false;
    if (!_ownsLaunch(runtime.sessionId, runtime.ownershipGeneration) ||
        !identical(_sessions[runtime.sessionId], runtime)) {
      return true;
    }
    final failure = await _readNextPlaybackFailure(runtime);
    if (!_ownsLaunch(runtime.sessionId, runtime.ownershipGeneration) ||
        !identical(_sessions[runtime.sessionId], runtime)) {
      return true;
    }
    if (failure == null || failure.networkAction != null) return false;
    if (runtime.entries[_failureEntryIndex(runtime, failure)].progressTarget !=
        null) {
      return false;
    }
    state.recovering = true;

    final entryIndex = _failureEntryIndex(runtime, failure);
    final entry = runtime.entries[entryIndex];
    var stopped = false;
    while (state.attempts < 3) {
      state.attempts++;
      final attempt = state.attempts;
      _emitPlaybackRecovery(
        runtime,
        PlaybackRecoveryStage.preparing,
        attempt == 3
            ? '前两次恢复未解决播放错误，正在安全重启本机 OpenList/AList（3/3）…'
            : '检测到 MPV 播放失败，正在恢复链接（$attempt/3）…',
      );

      if (!stopped) {
        final termination = await _stopRuntimeForRecovery(runtime);
        if (!_isRecoveryCurrent(runtime, state)) return true;
        if (!termination.isSafeToRelaunch) {
          state.recovering = false;
          _emitPlaybackRecovery(
            runtime,
            PlaybackRecoveryStage.failed,
            '无法确认旧 MPV 仍属于当前播放会话，已停止自动恢复且未终止进程',
          );
          return true;
        }
        stopped = true;
      }

      var serverRestarted = false;
      if (attempt == 3) {
        final restart = await _serverRestarter.restart(
          config.baseUrl,
          directory: config.restartDirectory,
        );
        if (!_isRecoveryCurrent(runtime, state)) return true;
        if (!restart.success) {
          state.recovering = false;
          _emitPlaybackRecovery(
            runtime,
            PlaybackRecoveryStage.failed,
            '第三次自动恢复失败：${restart.message}，已保留继续播放记录',
          );
          return true;
        }
        serverRestarted = true;
      }

      OpenListRecoveryResult? preparation;
      try {
        preparation = await _linkRecoveryProvider.prepare(
          config: config,
          mediaUrl: entry.url,
          webDavUsername: launchContext.username,
          webDavPassword: launchContext.password,
          // 第二次才强制刷新；第三次先等待刚重启的服务自行加载存储。
          forceStorageReload: attempt == 2,
          serverRestarted: serverRestarted,
        );
      } catch (_) {
        // 前两次准备异常继续进入下一层恢复；第三次才形成最终失败。
      }
      if (!_isRecoveryCurrent(runtime, state)) return true;
      if (preparation?.terminal ?? false) {
        state.recovering = false;
        _emitPlaybackRecovery(
          runtime,
          PlaybackRecoveryStage.failed,
          '${preparation!.message}，已停止自动恢复并保留继续播放记录',
        );
        return true;
      }
      if (preparation == null || preparation.retryable) {
        if (attempt < 3) continue;
        state.recovering = false;
        _emitPlaybackRecovery(
          runtime,
          PlaybackRecoveryStage.failed,
          preparation == null
              ? '第三次自动恢复发生异常，已保留继续播放记录'
              : '第三次自动恢复失败：${preparation.message}，已保留继续播放记录',
        );
        return true;
      }

      final rawPosition = failure.positionSeconds;
      final resumeSeconds = rawPosition == null || rawPosition < 0
          ? null
          : (rawPosition.floor() - 2).clamp(0, 1 << 31).toInt();
      try {
        final implicitPlan = runtime.implicitPlan;
        implicitPlan?.index = entryIndex;
        final current = runtime.entries[entryIndex];
        final prepared = implicitPlan?.prepared[current.catalogPath];
        final previousSeason = runtime.recoverySeasons.entries
            .where(
              (season) => season.value.entries.any(
                (item) =>
                    item.catalogPath == current.catalogPath &&
                    _sameTrack(item.url, current.url),
              ),
            )
            .firstOrNull;
        final currentSeason = previousSeason?.value;
        final nextSeason = previousSeason == null
            ? null
            : runtime.recoverySeasons.entries
                  .skipWhile((season) => season.key != previousSeason.key)
                  .skip(1)
                  .firstOrNull
                  ?.value;
        final PlayerLaunchResult result;
        try {
          result = await _launchWithContext(
            entries: implicitPlan == null
                ? currentSeason?.entries ?? runtime.entries
                : [current],
            implicitPlan: implicitPlan,
            nextSeason: nextSeason,
            launchContext: launchContext,
            sessionId: runtime.sessionId,
            playlistStart: implicitPlan != null
                ? 0
                : currentSeason?.entries.indexWhere(
                        (item) =>
                            item.catalogPath == current.catalogPath &&
                            _sameTrack(item.url, current.url),
                      ) ??
                      entryIndex,
            resumeSeconds: resumeSeconds,
            automaticRecovery: true,
            frozenSchemeArguments: runtime.schemeStartupArguments,
            ownershipGeneration: runtime.ownershipGeneration,
            webDavFonts: implicitPlan == null ? runtime.webDavFonts : null,
            webDavFontsByEntry: implicitPlan == null
                ? currentSeason?.webDavFontsByEntry ??
                      runtime.webDavFontsByEntry
                : [
                    prepared != null
                        ? prepared.remoteFonts
                        : current.catalogPath == null
                        ? null
                        : WebDavFontDirectory.unavailable(current.catalogPath!),
                  ],
            localFontDirectories: implicitPlan == null
                ? currentSeason?.localFontDirectories ??
                      runtime.localFontDirectories
                : [prepared?.localFontDirectory],
            webDavFontLoader: runtime.webDavFontLoader,
            webDavFontFileLoader: runtime.webDavFontFileLoader,
          );
        } finally {
          _preparingFontPaths.remove(runtime.ownershipGeneration);
        }
        if (!_isRecoveryCurrent(runtime, state)) {
          await terminateLaunch(result);
          return true;
        }
        state.recovering = false;
        _emitPlaybackRecovery(
          runtime,
          PlaybackRecoveryStage.relaunched,
          serverRestarted
              ? 'OpenList/AList 已安全重启，播放器已从失败位置恢复'
              : preparation.storageReloaded
              ? 'OpenList/AList 存储已刷新，播放器已从失败位置恢复'
              : '已重新获取播放链接，播放器已从失败位置恢复',
          launchResult: result,
          previousSeasonPlaylistPath: previousSeason?.key,
        );
      } on AppException catch (error) {
        state.recovering = false;
        _emitPlaybackRecovery(
          runtime,
          PlaybackRecoveryStage.failed,
          '链接已恢复，但重新启动播放器失败：${error.message}',
        );
      } catch (_) {
        state.recovering = false;
        _emitPlaybackRecovery(
          runtime,
          PlaybackRecoveryStage.failed,
          '自动恢复过程中出现异常，已保留继续播放记录',
        );
      }
      return true;
    }
    return true;
  }

  bool _isRecoveryCurrent(
    _PlayerSessionRuntime runtime,
    _PlaybackRecoveryState state,
  ) =>
      _ownsLaunch(runtime.sessionId, runtime.ownershipGeneration) &&
      identical(_recoveryStates[runtime.sessionId], state);

  Future<MpvPlaybackFailureRecord?> _readNextPlaybackFailure(
    _PlayerSessionRuntime runtime,
  ) async {
    final path = runtime.progressFilePath;
    if (path == null) return null;
    try {
      final file = File(path);
      if (!await file.exists()) return null;
      final chunk = await const MpvCompleteJsonlReader().read(
        file,
        startOffset: runtime.failureJournalByteOffset,
      );
      runtime.failureJournalByteOffset = chunk.nextOffset;
      final expectedEpoch = runtime.launchEpoch.isEmpty
          ? null
          : runtime.launchEpoch;
      MpvPlaybackFailureRecord? latest;
      for (final line in chunk.lines) {
        final failure = MpvPlaybackFailureRecord.tryParse(
          line,
          expectedEpoch: expectedEpoch,
        );
        if (failure != null) {
          latest = failure;
        } else if (latest != null &&
            runtime.livenessTracker.status == PlayerProcessLiveness.exited &&
            MpvProgressJournalRecord.tryParse(
                  line,
                  expectedEpoch: expectedEpoch,
                )?.reason !=
                null) {
          // 同批日志中后续的正常结束记录优先于更早的读取错误。
          latest = null;
        }
      }
      return latest;
    } on FileSystemException {
      return null;
    }
  }

  int _failureEntryIndex(
    _PlayerSessionRuntime runtime,
    MpvPlaybackFailureRecord failure,
  ) {
    final pos = failure.playlistPos ?? runtime.currentPlaylistPos ?? 0;
    final failedPath = stripUserInfo(failure.path);
    if (failedPath.isNotEmpty) {
      bool matches(int index) =>
          _sameTrack(failedPath, stripUserInfo(runtime.entries[index].url));
      if (pos >= 0 && pos < runtime.entries.length && matches(pos)) return pos;
      for (var index = 0; index < runtime.entries.length; index++) {
        if (matches(index)) return index;
      }
    }
    if (pos >= 0 && pos < runtime.entries.length) return pos;
    return 0;
  }

  Future<PlayerTerminationOutcome> _stopRuntimeForRecovery(
    _PlayerSessionRuntime runtime,
  ) async {
    final termination = await _terminateRuntimeProcess(runtime);
    if (!termination.isSafeToRelaunch) return termination;
    if (identical(_sessions[runtime.sessionId], runtime)) {
      _sessions.remove(runtime.sessionId);
      _cleanupCacheRuntime(runtime);
    }
    try {
      await _syncProgress(runtime, runtime.entries);
    } catch (_) {
      // 失败位置已经包含在恢复事件中；进度同步异常不得阻断取链恢复。
    }
    await _deleteSessionArtifacts(runtime);
    return termination;
  }

  Future<PlayerTerminationOutcome> _terminateRuntimeProcess(
    _PlayerSessionRuntime runtime,
  ) async {
    final pending = runtime.terminationFuture;
    if (pending != null) return pending;
    final operation = _terminateRuntimeProcessOnce(runtime);
    runtime.terminationFuture = operation;
    try {
      return await operation;
    } finally {
      if (identical(runtime.terminationFuture, operation)) {
        runtime.terminationFuture = null;
      }
    }
  }

  Future<PlayerTerminationOutcome> _terminateRuntimeProcessOnce(
    _PlayerSessionRuntime runtime,
  ) async {
    final pid = runtime.pid;
    if (pid == null) {
      return PlayerTerminationOutcome.alreadyExited;
    }
    final tracker = runtime.livenessTracker;
    var liveness = tracker.status;
    if (liveness == PlayerProcessLiveness.unknown) {
      // 新启动请求可能正等待同一个探活；终止不能再等待该查询，
      // 否则会破坏“后进入启动抢占旧请求”的所有权收敛。
      if (tracker.hasInFlightProbe) {
        return PlayerTerminationOutcome.refused;
      }
      liveness = await tracker.sample();
    }
    if (liveness == PlayerProcessLiveness.unknown) {
      return PlayerTerminationOutcome.refused;
    }
    if (liveness == PlayerProcessLiveness.exited) {
      return PlayerTerminationOutcome.alreadyExited;
    }
    return _processController.terminateIfOwned(
      pid: pid,
      expected: runtime.processIdentity,
      ipcPipeName: runtime.ipcPipeName,
      requirePipeOwner: runtime.isMpv,
    );
  }

  Future<PlayerTerminationOutcome> _terminateCapturedProcess({
    required int pid,
    required PlayerProcessIdentity? expected,
    required String? ipcPipeName,
    required bool requirePipeOwner,
  }) async {
    var outcome = await _processController.terminateIfOwned(
      pid: pid,
      expected: expected,
      ipcPipeName: ipcPipeName,
      requirePipeOwner: requirePipeOwner,
    );
    if (!requirePipeOwner || expected == null) return outcome;
    // Process.start 返回后 named pipe 可能仍在建立。只针对这次启动捕获的
    // 完整身份做短暂重试，绝不按映像名或宽泛 PID 清理其他 MPV。
    for (
      var attempt = 0;
      attempt < 20 && !outcome.isSafeToRelaunch;
      attempt++
    ) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
      outcome = await _processController.terminateIfOwned(
        pid: pid,
        expected: expected,
        ipcPipeName: ipcPipeName,
        requirePipeOwner: true,
      );
    }
    return outcome;
  }

  void _emitPlaybackRecovery(
    _PlayerSessionRuntime runtime,
    PlaybackRecoveryStage stage,
    String message, {
    PlayerLaunchResult? launchResult,
    String? previousSeasonPlaylistPath,
  }) {
    try {
      onPlaybackRecovery?.call(
        PlaybackRecoveryEvent(
          player: this,
          sessionId: runtime.sessionId,
          launchEpoch: runtime.launchEpoch,
          stage: stage,
          message: message,
          launchResult: launchResult,
          previousSeasonPlaylistPath: previousSeasonPlaylistPath,
        ),
      );
    } catch (_) {
      // 界面提示异常不影响恢复链路。
    }
  }

  /// 合并 Lua 逐媒体结果与 watch_later，写回播放进度库。
  Future<int?> _syncProgress(
    _PlayerSessionRuntime runtime,
    List<MediaEntry> entries, {
    bool onExit = false,
  }) => _progressSyncCoordinator.run<int?>(
    sessionId: runtime.sessionId,
    generation: runtime.progressGeneration,
    action: () async {
      final path = runtime.progressFilePath;
      final journal = path == null ? null : File(path);
      final chunk = journal == null
          ? null
          : await const MpvCompleteJsonlReader().read(journal);
      for (final line in chunk?.lines ?? const <String>[]) {
        final record = jsonDecode(line) as Map<String, dynamic>;
        if (record['epoch'] == runtime.launchEpoch &&
            (record['outcome'] == 'position' ||
                record['outcome'] == 'completed')) {
          if (onExit) {
            final failure = MpvPlaybackFailureRecord.tryParse(line);
            runtime.exitNetworkFailure = failure?.networkAction == null
                ? null
                : failure;
          }
          await _reportJournalProgress(runtime, record);
        }
      }
      await _restoreManualVideoResets(runtime);
      final ps = _progressService;
      final dir = _watchLaterDir;
      if (ps == null || dir == null) return null;
      final epoch = runtime.launchEpoch;
      final startedUs = int.tryParse(epoch.split('_').first);
      return const MpvPlaybackProgressSynchronizer().sync(
        progressService: ps,
        profileId: runtime.profileId,
        watchLaterDirectory: dir,
        entries: entries,
        watchLaterUrls: runtime.watchLaterUrls,
        journalFile: journal,
        expectedEpoch: epoch.isEmpty ? null : epoch,
        watchLaterNotBefore: startedUs == null
            ? null
            : DateTime.fromMicrosecondsSinceEpoch(startedUs),
        ignoreBefore: _manualResets[runtime.profileId] ?? const {},
      );
    },
  );

  Future<Directory> _ensureWatchLaterDir() async {
    final dir =
        _watchLaterDir ??
        Directory(
          p.join((await AppPaths.cacheDirectory()).path, 'mpv-watch-later'),
        );
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    _watchLaterDir = dir;
    return dir;
  }

  Future<MpvWatchLaterRecord?> portableWatchLater(String target) async {
    final directory =
        _watchLaterDir ??
        Directory(
          p.join((await AppPaths.cacheDirectory()).path, 'mpv-watch-later'),
        );
    if (!await directory.exists()) return null;
    return (await const MpvWatchLaterSync().buildIndex(directory, [
      target,
    ])).recordFor(target);
  }

  /// 脚本/播放列表文件存放目录（watch_later 目录或数据目录）。
  Future<Directory> _scriptBase() async =>
      _watchLaterDir ?? await AppPaths.cacheDirectory(); // 脚本/播放列表产物

  final _manualResets = <String, Map<String, DateTime>>{};
  final _manualPathResets = <String, Map<String, DateTime>>{};
  Future<void> _restoreManualVideoResets(_PlayerSessionRuntime runtime) async {
    final lookup = videoResetBefore;
    if (lookup == null) return;
    final paths = _manualPathResets.putIfAbsent(runtime.profileId, () => {});
    final urls = _manualResets.putIfAbsent(runtime.profileId, () => {});
    for (final entry in runtime.entries) {
      final path = entry.catalogPath;
      if (path == null || entry.url.isEmpty) continue;
      final cutoff = paths[path] ??=
          await lookup(runtime.profileId, path) ??
          DateTime.fromMillisecondsSinceEpoch(0);
      if (cutoff.millisecondsSinceEpoch > 0) {
        urls[stripUserInfo(entry.url)] = cutoff;
      }
    }
  }

  void setPendingVideo(String sessionId, int index) {
    final runtime = _sessions[sessionId];
    if (runtime?.implicitPlan != null) runtime!.pendingQueueIndex = index;
  }

  bool acceptsVideoSample(String sourceId, String path, DateTime observed) =>
      observed.isAfter(
        _manualPathResets[sourceId]?[path] ??
            DateTime.fromMillisecondsSinceEpoch(0),
      );
  Future<void> clearVideoResume(
    String sourceId,
    Set<String> paths,
    Set<String> urls,
    DateTime cutoff,
  ) async {
    final resets = _manualResets.putIfAbsent(sourceId, () => {});
    final pathResets = _manualPathResets.putIfAbsent(sourceId, () => {});
    for (final path in paths) {
      pathResets[path] = cutoff;
    }
    final candidates = <String>{...urls};
    for (final runtime in _sessions.values.where(
      (r) => r.profileId == sourceId,
    )) {
      for (var i = 0; i < runtime.entries.length; i++) {
        if (!paths.contains(runtime.entries[i].catalogPath)) continue;
        candidates.add(runtime.entries[i].url);
        if (i < runtime.watchLaterUrls.length) {
          candidates.add(runtime.watchLaterUrls[i]);
        }
      }
    }
    final directory = await _ensureWatchLaterDir();
    for (final url in candidates.where((u) => u.isNotEmpty)) {
      resets[stripUserInfo(url)] = cutoff;
      await _progressService?.deleteProgress(
        stripUserInfo(url),
        profileId: sourceId,
      );
      await _progressService?.deleteTemporaryProgress(
        stripUserInfo(url),
        profileId: sourceId,
      );
      await MpvWatchLaterSync().deleteRecord(directory, url);
    }
  }

  bool hasPendingVideo(String sessionId) =>
      _sessions[sessionId]?.pendingQueueIndex != null;
  bool _queueControlEnabled = true;

  /// 应用退出后保留当前 MPV，停止应用管理的后续切集。
  Future<void> stopImplicitPlaybackControl() async {
    _queueControlEnabled = false;
    for (final runtime in _sessions.values.toList()) {
      if ((!runtime.rollingQueue && !runtime.routesVideoSources) ||
          runtime.ipcPipeName == null) {
        continue;
      }
      if (await runtime.livenessTracker.probe() ==
          PlayerProcessLiveness.exited) {
        continue;
      }
      try {
        if (runtime.routesVideoSources) {
          await _sendVideoSourceMessage(runtime, ['streampath-video-disable']);
        }
        if (runtime.rollingQueue) {
          await _sendQueueMessage(runtime, ['streampath-queue-suspend']);
        }
      } on StateError {
        // 播放器已退出时无需再撤回后继。
      } on TimeoutException {
        // IPC 断开时播放器由原进程存活检测收尾。
      }
    }
  }

  Future<void> attachImplicitPlan(
    String sessionId,
    ImplicitVideoPlan plan, {
    String? serverUrl,
    String? username,
    String? password,
    WebDavFontBytesLoader? fontLoader,
    WebDavFontFileLoader? fontFileLoader,
  }) async {
    final runtime = _sessions[sessionId];
    if (runtime == null ||
        runtime.queueFilePath == null ||
        runtime.ipcPipeName == null ||
        runtime.implicitPlan != null) {
      return;
    }
    runtime.implicitPlan = plan;
    final config = _configStore.current;
    runtime.launchContext = serverUrl == null
        ? _PlaybackLaunchContext.local(
            player: config.toPlayerConfig(),
            sourceId: runtime.profileId,
            language: config.language,
          )
        : _PlaybackLaunchContext.capture(
            player: config.toPlayerConfig(),
            serverUrl: serverUrl,
            recovery: config.openListRecovery,
            profileId: runtime.profileId,
            username: username,
            password: password,
            language: config.language,
          );
    runtime.username = username;
    runtime.password = password;
    runtime.webDavFontLoader = fontLoader;
    runtime.webDavFontFileLoader = fontFileLoader;
    if (runtime.rollingQueue) {
      await _sendQueueMessage(runtime, ['streampath-queue-resume']);
      for (final entry in runtime.queueEntries.values) {
        plan.selected[entry.index] = plan.items[entry.index].versions
            .firstWhere((version) => version.path == entry.catalogPath);
      }
    }
    // 历史 EOF 只恢复待播位置；存活的加载握手由新宿主接管。
    Map<String, dynamic>? waitingLoad;
    if (runtime.progressFilePath != null &&
        await File(runtime.progressFilePath!).exists()) {
      final file = File(runtime.progressFilePath!);
      final chunk = await const MpvCompleteJsonlReader().read(file);
      runtime.queueOffset = chunk.nextOffset;
      for (final line in chunk.lines) {
        final record = jsonDecode(line) as Map<String, dynamic>;
        if (runtime.rollingQueue &&
            record['epoch'] == runtime.launchEpoch &&
            runtime.queueEntries.containsKey(record['queue_generation'])) {
          if (record['outcome'] == 'loading') {
            waitingLoad = record;
          } else if (waitingLoad?['file_generation'] ==
                  record['file_generation'] &&
              (record['outcome'] == 'loaded' || record['reason'] != null)) {
            waitingLoad = null;
          }
        }
        if (record['epoch'] != runtime.launchEpoch ||
            record['queue_generation'] != runtime.queueGeneration) {
          continue;
        }
        await _reportJournalProgress(runtime, record);
        if (record['outcome'] == 'loaded') {
          final index = (record['playlist_pos'] as num).toInt();
          plan.index = index;
          runtime.currentPlaylistPos = index;
          runtime.pendingQueueIndex = null;
          await plan.activated(index, plan.selected[index]!);
        } else if (record['outcome'] == 'completed' &&
            record['reason'] == 'eof') {
          final next = (record['playlist_pos'] as int) + 1;
          if (next < plan.items.length) {
            runtime.pendingQueueIndex = next;
            await plan.pending?.call(next);
          } else {
            await _finishImplicitQueue(runtime);
            return;
          }
        }
      }
    }
    if (waitingLoad != null) {
      final entry = runtime.queueEntries[waitingLoad['queue_generation']]!;
      if (!await _allowQueuedVideo(runtime, entry, waitingLoad)) {
        await _selectImplicitEntry(runtime, entry.index, retry: true);
      }
    }
    unawaited(_watchImplicitQueue(runtime));
    if (runtime.rollingQueue && runtime.pendingQueueIndex == null) {
      await _trimImplicitWindow(runtime);
      unawaited(_prepareFollowingVideo(runtime, plan.index));
    }
  }

  /// 保持当前项之后最多 window-1 项已准备并已挂入。
  Future<void> _prepareFollowingVideo(
    _PlayerSessionRuntime runtime,
    int index,
  ) async {
    final plan = runtime.implicitPlan!;
    final generation = runtime.queueGeneration;
    // 旧版单项链路沿用只准备下一项。
    final window = runtime.rollingQueue
        ? runtime.implicitWindowSize
        : PlayerConfig.defaultImplicitPlaylistWindowSize;
    final limit = index + window;
    final last = limit < plan.items.length ? limit : plan.items.length;
    bool inWindow(String path) {
      for (var next = index; next < last; next++) {
        if (plan.items[next].versions.any((v) => v.path == path)) return true;
      }
      return false;
    }

    plan.prepared.removeWhere((path, _) => !inWindow(path));
    for (var next = index + 1; next < last; next++) {
      if (plan.items[next].unavailable) return;
      if (runtime.queueEntries.values.any((entry) => entry.index == next)) {
        continue;
      }
      try {
        final (version, ready) = await plan.items[next].prepareVersion(
          plan.prepare,
          preferred: plan.selected[index],
          isAvailable: plan.isAvailable,
          cached: plan.prepared,
        );
        final prepared = ready;
        if (!_queueControlEnabled ||
            !identical(_sessions[runtime.sessionId], runtime) ||
            plan.index != index ||
            runtime.queueGeneration != generation) {
          return;
        }
        if (prepared.localFontDirectory != null ||
            prepared.remoteFonts != null &&
                !prepared.remoteFonts!.isUnavailable ||
            !runtime.launchContext!.player.subtitleInjectionEnabled) {
          plan.prepared[version.path] = prepared;
        }
        if (runtime.rollingQueue) {
          final appended = await _selectImplicitEntry(
            runtime,
            next,
            appendFromGeneration: generation,
          );
          if (!appended) return;
        }
      } on AppException {
        return;
      } on FileSystemException {
        return;
      }
    }
  }

  Future<WebDavFontLocalizationResult?> _offlineFonts(
    String profileId,
    String sessionId,
    String path,
    Set<String> retainPaths,
  ) async {
    try {
      return await _fontCache.forCachedMedia(
        sourceId: profileId,
        mediaPath: path,
        retentionSessionId: sessionId,
        retainPaths: retainPaths,
      );
    } on FileSystemException {
      _warnAboutFonts();
      return null;
    }
  }

  void _warnAboutFonts() => onCacheWarning?.call('外挂字体未准备完整，部分字幕可能使用替代字体');

  Future<WebDavFontLocalizationResult?> _prepareRemoteFonts({
    required WebDavFontDirectory source,
    required String profileId,
    required String sessionId,
    required Directory base,
    required String id,
    required WebDavFontBytesLoader loader,
    required WebDavFontFileLoader? fileLoader,
    required int maxFiles,
    required int maxBytes,
    required Duration timeout,
    required bool enabled,
    required Iterable<String> mediaPaths,
    required Set<String> retainPaths,
    void Function(WebDavFontLocalizationProgress)? onProgress,
  }) async {
    try {
      WebDavFontSummary? summary;
      final result = await _fontCache.localize(
        source: source,
        sourceId: profileId,
        retentionSessionId: sessionId,
        sessionBase: base,
        sessionId: id,
        loader: loader,
        fileLoader: fileLoader,
        enabled: enabled,
        maxFiles: maxFiles,
        maxBytes: maxBytes,
        timeout: timeout,
        mediaPaths: mediaPaths,
        retainPaths: retainPaths,
        onProgress: (progress) {
          summary = progress.summary ?? summary;
          onProgress?.call(progress);
        },
      );
      if (summary case final outcome? when !outcome.complete) {
        debugPrint(
          'External fonts: expected=${outcome.expected} '
          'succeeded=${outcome.succeeded} failed=${outcome.failed} '
          'skipped=${outcome.skipped} cacheHits=${outcome.cacheHits} issues=${outcome.issues}',
        );
        _warnAboutFonts();
      }
      return result;
    } on FileSystemException {
      _warnAboutFonts();
      return null;
    }
  }

  Future<String?> _queuedFontDirectory(
    _PlayerSessionRuntime runtime,
    PreparedVideoItem prepared,
    Directory base,
    String id, {
    WebDavFontBytesLoader? bytesLoader,
    WebDavFontFileLoader? fileLoader,
  }) async {
    final config =
        runtime.launchContext?.player ?? _configStore.current.toPlayerConfig();
    if (!config.subtitleInjectionEnabled) return null;
    if (prepared.localFontDirectory case final path?) return path;
    WebDavFontDirectory? source;
    try {
      source = await prepared.remoteFonts?.resolve();
    } on TimeoutException {
      _warnAboutFonts();
    }
    final loader = bytesLoader ?? runtime.webDavFontLoader;
    final path = prepared.entry.catalogPath;
    final result = source != null && !source.isUnavailable && loader != null
        ? await _prepareRemoteFonts(
            source: source,
            profileId: runtime.profileId,
            sessionId: runtime.sessionId,
            base: base,
            id: id,
            loader: loader,
            fileLoader: fileLoader ?? runtime.webDavFontFileLoader,
            enabled: config.webDavFontCacheEnabled,
            maxFiles: WebDavFontLocalizer.maxFontFiles,
            maxBytes: WebDavFontLocalizer.maxSessionBytes,
            timeout: const Duration(seconds: 30),
            mediaPaths: [?path],
            retainPaths: runtime.persistentFontPaths,
          )
        : config.webDavFontCacheEnabled &&
              source?.isUnavailable == true &&
              path != null
        ? await _offlineFonts(
            runtime.profileId,
            runtime.sessionId,
            path,
            runtime.persistentFontPaths,
          )
        : null;
    if (result == null) {
      if (source?.isUnavailable == true) _warnAboutFonts();
      return null;
    }
    if (result.persistent) {
      runtime.persistentFontPaths.add(result.directory.path);
    } else {
      runtime.artifactPaths.addAll([
        ...result.files.map((file) => file.path),
        result.directory.path,
      ]);
    }
    return result.directory.path;
  }

  /// MPV 只为当前加载的条目请求延迟字体，旧响应由序号隔离。
  Future<void> _watchDeferredFonts(
    _PlayerSessionRuntime runtime,
    _PendingFontPlaylist playlist,
    Directory base, {
    WebDavFontBytesLoader? loader,
    WebDavFontFileLoader? fileLoader,
  }) async {
    final request = File('${playlist.path}.request');
    final response = File('${playlist.path}.response');
    final temp = File('${response.path}.tmp');
    final requestFormat = RegExp(r'^(\d+):(\d+)$');
    var handled = 0;
    List<String> previousTemporaryFonts = const [];
    bool active() =>
        _queueControlEnabled &&
        identical(_sessions[runtime.sessionId], runtime);
    Future<void> respond(Map<String, Object?> data) async {
      await temp.writeAsString(jsonEncode(data), flush: true);
      await temp.rename(response.path);
    }

    Future<void> cleanTemporaryFonts() async {
      if (previousTemporaryFonts.isEmpty) return;
      await _deleteLaunchArtifacts(
        sessionId: runtime.sessionId,
        launchEpoch: runtime.launchEpoch,
        artifactSessionId: runtime.artifactSessionId,
        artifactPaths: previousTemporaryFonts,
      );
      runtime.artifactPaths.removeWhere(previousTemporaryFonts.contains);
    }

    while (active()) {
      try {
        final raw = await request.exists() ? await request.readAsString() : '';
        final match = requestFormat.firstMatch(raw);
        if (match != null) {
          final serial = int.parse(match[1]!);
          final item = playlist.items[int.parse(match[2]!)];
          if (serial > handled && item != null && active()) {
            handled = serial;
            await respond({'serial': serial, 'pending': true});
            await cleanTemporaryFonts();
            final id = '${p.basename(playlist.path)}_$serial';
            final path = await _queuedFontDirectory(
              runtime,
              item,
              base,
              id,
              bytesLoader: loader,
              fileLoader: fileLoader,
            );
            previousTemporaryFonts =
                path == null || runtime.persistentFontPaths.contains(path)
                ? const []
                : runtime.artifactPaths
                      .where(
                        (artifact) =>
                            p.equals(path, artifact) ||
                            p.isWithin(path, artifact),
                      )
                      .toList();
            if (!identical(_sessions[runtime.sessionId], runtime)) {
              await cleanTemporaryFonts();
              return;
            }
            await respond({'serial': serial, 'path': path});
          }
        }
      } on FileSystemException {
        // Lua 有自身截止时间，交换文件不可用时仍继续播放。
        if (active()) _warnAboutFonts();
      }
      if (active()) {
        await Future<void>.delayed(const Duration(milliseconds: 150));
      }
    }
  }

  /// 缓存来源没有可嵌入的凭据时，按播放会话复用同源字幕本地副本。
  Future<MediaEntry> _localizeSubtitleEntry(
    _PlayerSessionRuntime runtime,
    MediaEntry entry, {
    String? username,
    String? serverUrl,
  }) async {
    final subtitle = entry.subtitle;
    final loader = runtime.webDavFontLoader;
    if (subtitle == null ||
        loader == null ||
        (username ?? runtime.username ?? '').isNotEmpty) {
      return entry;
    }
    final localized = await runtime.subtitleLocalizations.putIfAbsent(
      subtitle.url,
      () => _subtitleLocalizer.localize(
        subtitle: subtitle,
        serverUrl: serverUrl ?? runtime.launchContext?.serverUrl ?? '',
        sessionToken: runtime.artifactSessionId,
        loader: loader,
        registerArtifact: (path) {
          if (!runtime.artifactPaths.contains(path)) {
            runtime.artifactPaths.add(path);
          }
        },
      ),
    );
    if (localized == null) return entry;
    return MediaEntry(
      url: entry.url,
      progressTarget: entry.progressTarget,
      webDavFile: entry.webDavFile,
      title: entry.title,
      catalogPath: entry.catalogPath,
      subtitle: localized,
      externalAudioTracks: entry.externalAudioTracks,
    );
  }

  Future<void> _calibrateVideoClock(_PlayerSessionRuntime runtime) async {
    if (runtime.ipcPipeName == null) return;
    final controller = MpvSessionController(pipeName: runtime.ipcPipeName!);
    try {
      if (await controller.connect(timeout: const Duration(seconds: 2))) {
        await controller.command([
          'script-message',
          'streampath-clock',
          DateTime.now().millisecondsSinceEpoch.toString(),
        ]);
      }
    } on StateError {
      return;
    } on TimeoutException {
      return;
    } finally {
      await controller.dispose();
    }
  }

  Future<void> _watchImplicitQueue(_PlayerSessionRuntime runtime) async {
    while (_queueControlEnabled &&
        identical(_sessions[runtime.sessionId], runtime)) {
      final path = runtime.progressFilePath;
      if (path != null && await File(path).exists()) {
        final chunk = await const MpvCompleteJsonlReader().read(
          File(path),
          startOffset: runtime.queueOffset,
        );
        runtime.queueOffset = chunk.nextOffset;
        for (final line in chunk.lines) {
          if (!_queueControlEnabled ||
              !identical(_sessions[runtime.sessionId], runtime)) {
            return;
          }
          final record = jsonDecode(line) as Map<String, dynamic>;
          final generation = (record['queue_generation'] as num?)?.toInt();
          final queued = runtime.queueEntries[generation];
          if (record['epoch'] != runtime.launchEpoch ||
              (runtime.rollingQueue
                  ? queued == null
                  : generation != runtime.queueGeneration)) {
            continue;
          }
          final plan = runtime.implicitPlan!;
          final index = (record['playlist_pos'] as num).toInt();
          if (index < 0 || index >= plan.items.length) continue;
          if (queued != null && queued.index != index) continue;
          final physical = record['path'] as String? ?? '';
          if (physical.isNotEmpty &&
              !_sameTrack(
                stripUserInfo(physical),
                stripUserInfo(runtime.entries[index].url),
              )) {
            continue;
          }
          if (record['outcome'] == 'loading' &&
              queued?.checkBeforeLoad == true) {
            if (!await _allowQueuedVideo(runtime, queued!, record)) {
              if (_queueControlEnabled &&
                  identical(runtime.queueEntries[generation], queued)) {
                await _selectImplicitEntry(runtime, index, retry: true);
              }
            }
          } else if (record['outcome'] == 'loaded') {
            if (queued != null) {
              queued.entryId = (record['playlist_entry_id'] as num).toInt();
              runtime.queueGeneration = queued.generation;
              runtime.currentSeasonPlaylistPath = queued.playlist;
              plan.selected[index] = plan.items[index].versions.firstWhere(
                (version) => version.path == queued.catalogPath,
              );
            }
            plan.index = index;
            runtime.currentPlaylistPos = index;
            runtime.pendingQueueIndex = null;
            if (queued != null && !queued.loaded.isCompleted) {
              queued.loaded.complete(true);
            }
            await plan.activated(index, plan.selected[index]!);
            if (runtime.rollingQueue) await _trimImplicitWindow(runtime);
            unawaited(_prepareFollowingVideo(runtime, index));
          } else if (record['outcome'] == 'completed' &&
              record['reason'] == 'eof' &&
              runtime.completedQueueGenerations.add(
                (record['file_generation'] as num?)?.toInt() ??
                    runtime.queueGeneration,
              )) {
            await _reportJournalProgress(runtime, record);
            while (runtime.queueWindowBusy && _queueControlEnabled) {
              await Future<void>.delayed(const Duration(milliseconds: 10));
            }
            if (!_queueControlEnabled ||
                (runtime.rollingQueue &&
                    !identical(runtime.queueEntries[generation], queued))) {
              continue;
            }
            if (runtime.queueBusy) continue;
            final next = index + 1;
            if (next < plan.items.length) {
              runtime.pendingQueueIndex = next;
              await plan.pending?.call(next);
              if (!runtime.rollingQueue ||
                  !runtime.queueEntries.values.any(
                    (entry) => entry.index == next && entry.entryId != null,
                  )) {
                await _selectImplicitEntry(runtime, next);
              }
            } else if (plan.loop) {
              final first = plan.items.indexWhere((item) => !item.unavailable);
              if (first < 0) {
                await _finishImplicitQueue(runtime);
                return;
              }
              await _selectImplicitEntry(runtime, first);
            } else {
              await _finishImplicitQueue(runtime);
              return;
            }
          } else if (record['outcome'] == 'position') {
            if (record['network_action'] != null &&
                queued != null &&
                !queued.loaded.isCompleted) {
              queued.loaded.complete(false);
            }
            if (record['network_action'] == 'stop') {
              runtime.pendingQueueIndex = null;
              return;
            }
            if (record['network_action'] == 'autoSkip') {
              await _reportJournalProgress(runtime, record);
              while (runtime.queueWindowBusy && _queueControlEnabled) {
                await Future<void>.delayed(const Duration(milliseconds: 10));
              }
              if (!_queueControlEnabled ||
                  !identical(_sessions[runtime.sessionId], runtime) ||
                  generation != runtime.queueGeneration) {
                continue;
              }
              final next = index + 1;
              if (next == plan.items.length) {
                await _sendQueueMessage(runtime, ['streampath-queue-stop']);
                return;
              }
              if (!runtime.queueEntries.values.any(
                (entry) => entry.index == next && entry.entryId != null,
              )) {
                await _selectImplicitEntry(runtime, next);
              }
              continue;
            }
            if (record['reason'] == 'error') {
              runtime.pendingQueueIndex = index;
              await plan.pending?.call(index);
              final failedVersion = plan.selected[index];
              if (failedVersion != null) {
                runtime.queueAttemptedPaths.add(failedVersion.path);
              }
              if (plan.items[index].versions.any(
                (v) => !runtime.queueAttemptedPaths.contains(v.path),
              )) {
                await _selectImplicitEntry(runtime, index, retry: true);
              } else if (runtime.launchContext?.recovery.enabled != true) {
                plan.failed?.call('无法切换播放集数，请关闭播放器后重试');
              }
            }
            await _reportJournalProgress(runtime, record);
          }
        }
      }
      if (runtime.livenessTracker.status == PlayerProcessLiveness.exited) {
        return;
      }
      await Future<void>.delayed(const Duration(milliseconds: 400));
    }
  }

  Future<void> _finishImplicitQueue(_PlayerSessionRuntime runtime) async {
    await runtime.implicitPlan?.completed?.call();
    final controller = MpvSessionController(pipeName: runtime.ipcPipeName!);
    try {
      if (await controller.connect(timeout: const Duration(seconds: 2))) {
        await controller.command([
          'script-message',
          'streampath-queue-finished',
        ]);
      }
    } finally {
      await controller.dispose();
    }
  }

  Future<void> _sendQueueMessage(
    _PlayerSessionRuntime runtime,
    List<String> message,
  ) async {
    final controller = MpvSessionController(pipeName: runtime.ipcPipeName!);
    try {
      if (await controller.connect(timeout: const Duration(seconds: 2))) {
        await controller.command(['script-message', ...message]);
      }
    } finally {
      await controller.dispose();
    }
  }

  void _watchVideoSources(_PlayerSessionRuntime runtime) {
    final events = MpvPropertySubscription(runtime.ipcPipeName!, [
      'playlist-count',
    ]);
    runtime.videoSourceEvents = events;
    var ready = false;
    events.events.listen(
      (event) {
        if (!identical(_sessions[runtime.sessionId], runtime)) return;
        if (!ready && event.name == 'playlist-count') {
          ready = true;
          unawaited(
            _sendVideoSourceMessage(runtime, ['streampath-video-ready']),
          );
        }
        if (event.name != 'client-message') return;
        final values = (event.value as List).cast<String>();
        if (values.firstOrNull == 'streampath-video-opening' &&
            values.length == 2) {
          runtime.openedVideoSource = stripUserInfo(values[1]);
        } else if (values.firstOrNull == 'streampath-video-request' &&
            values.length == 6) {
          unawaited(_replyVideoSource(runtime, values));
        }
      },
      onError: (Object error) async {
        if (runtime.terminationFuture == null &&
            await runtime.livenessTracker.sample() ==
                PlayerProcessLiveness.alive) {
          debugPrint(
            'MPV video source events unavailable (${error.runtimeType})',
          );
        }
      },
    );
    events.start();
  }

  Future<void> _sendVideoSourceMessage(
    _PlayerSessionRuntime runtime,
    List<String> message,
  ) async {
    try {
      await _sendQueueMessage(runtime, message);
    } on StateError {
      // 播放器可在等待响应期间关闭。
    } on TimeoutException {
      debugPrint('MPV video source response timed out');
    }
  }

  Future<void> _replyVideoSource(
    _PlayerSessionRuntime runtime,
    List<String> request,
  ) async {
    final [_, token, generation, playlist, position, url] = request;
    final serial = int.parse(token);
    runtime.videoSourceRequest = serial;
    final index = int.parse(position);
    final physical = stripUserInfo(url);
    MediaEntry? entry;
    if (runtime.queueFilePath != null) {
      final queued = runtime.queueEntries[int.tryParse(generation)];
      if (queued != null && _sameTrack(stripUserInfo(queued.url), physical)) {
        entry = runtime.entries[queued.index];
      }
    } else {
      final range = runtime.videoSourcePlaylists[playlist];
      final expected = range != null && index >= 0 && index < range.$2
          ? runtime.entries[range.$1 + index]
          : null;
      if (expected != null && _sameTrack(expected.url, physical)) {
        entry = expected;
      } else {
        // 旧版 MPV 缺少 playlist-path。原生重排后也仅按唯一地址识别。
        final entries = range != null
            ? runtime.entries.getRange(range.$1, range.$1 + range.$2)
            : playlist.isEmpty
            ? runtime.entries
            : const <MediaEntry>[];
        final matches = entries
            .where((item) => _sameTrack(item.url, physical))
            .take(2)
            .toList();
        if (matches.length == 1) entry = matches.single;
      }
    }
    final result = <String, Object?>{};
    final path = entry?.catalogPath;
    if (entry != null && path != null) {
      try {
        final cached = await cachedVideoSource?.call(runtime.profileId, path);
        var prepared = cached;
        WebDavCredentialSnapshot? credentials;
        if (cached == null &&
            (entry.needsVideoSource ||
                entry.progressTarget != null && p.isAbsolute(entry.url))) {
          final version = VideoQueueVersion(
            path: path,
            name: p.posix.basename(path),
          );
          final resolved = await prepareVideoSource?.call(
            runtime.profileId,
            version,
          );
          if (resolved != null) (prepared, credentials) = resolved;
        }
        if (prepared != null &&
            (cached != null || !_sameTrack(entry.url, prepared.entry.url))) {
          final config =
              runtime.launchContext?.player ??
              _configStore.current.toPlayerConfig();
          final origin =
              runtime.launchContext?.serverUrl ?? credentials?.baseUrl;
          final username = runtime.username ?? credentials?.username;
          final password = runtime.password ?? credentials?.password;
          String auth(String value) =>
              username?.isNotEmpty == true &&
                  origin != null &&
                  isSameOrigin(origin, value)
              ? embedCredentials(value, username!, password ?? '')
              : value;
          final subtitle = prepared.entry.subtitle;
          result.addAll({
            'url': auth(prepared.entry.url),
            'progress': stripUserInfo(prepared.entry.persistentTarget),
            if (cached != null) 'cached': true,
            if (config.subtitleInjectionEnabled) ...{
              'fonts': ?prepared.localFontDirectory,
              if (subtitle != null)
                'subtitle': {
                  'url': auth(subtitle.url),
                  'name': subtitle.name,
                  'lang': subtitle.language == SubtitleLanguage.chinese
                      ? 'chi'
                      : 'und',
                },
            },
            if (config.externalAudioInjectionEnabled)
              'audio': [
                for (final track in prepared.entry.externalAudioTracks)
                  {'url': auth(track.url), 'name': track.name},
              ],
          });
          if (config.resumeEnabled &&
              (entry.needsVideoSource ||
                  entry.persistentTarget != prepared.entry.persistentTarget)) {
            final progress = await _progressService?.getResumeProgress(
              prepared.entry.persistentTarget,
              profileId: runtime.profileId,
            );
            result['start'] = progress != null && !progress.isFinishedNearEnd()
                ? progress.resumeSeconds ?? 0
                : 0;
          }
        }
      } on AppException {
        // 原来源准备失败时由 MPV 处理当前项的打开结果。
      } on FileSystemException {
        // 缓存盘离线时仍可打开原媒体地址。
      }
    }
    if (!_queueControlEnabled ||
        !identical(_sessions[runtime.sessionId], runtime) ||
        runtime.videoSourceRequest != serial) {
      return;
    }
    final opened = result['url'] as String? ?? url;
    final network = ['http', 'https'].contains(Uri.tryParse(opened)?.scheme);
    if (network) _networkPreparations++;
    try {
      if (network) await beforeNetworkLoad?.call();
      if (!identical(_sessions[runtime.sessionId], runtime) ||
          runtime.videoSourceRequest != serial) {
        return;
      }
      await _sendVideoSourceMessage(runtime, [
        'streampath-video-response',
        token,
        jsonEncode(result),
      ]);
    } finally {
      if (network) _networkPreparations--;
    }
  }

  Future<void> _writeImplicitQueue(
    _PlayerSessionRuntime runtime,
    MpvSessionController controller,
  ) async {
    final current = runtime.queueEntries[runtime.queueGeneration]!;
    final file = File(runtime.queueFilePath!);
    final temporary = File('${file.path}.tmp');
    final payload = jsonEncode({
      ...current.toJson(),
      'version': 2,
      'serial': runtime.queueSerial,
      'entries': runtime.queueEntries.values
          .map((entry) => entry.toJson())
          .toList(),
    });
    await temporary.writeAsString(payload, flush: true);
    await temporary.rename(file.path);
    try {
      await controller.command([
        'change-list',
        'script-opts',
        // 追加而非 set，保留 autoload-disabled 等其它脚本选项。
        // append 不需要 %长度% 前缀，原始 JSON 会完整保存。
        'append',
        'streampath-queue=$payload',
      ]);
    } on TimeoutException {
      // 队列可能包含认证地址，异常不携带完整参数。
      throw TimeoutException('MPV queue mapping update timed out');
    }
  }

  Future<bool> _allowQueuedVideo(
    _PlayerSessionRuntime runtime,
    _ImplicitQueueEntry entry,
    Map<String, dynamic> record,
  ) async {
    while (runtime.queueBusy && _queueControlEnabled) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    if (!_queueControlEnabled ||
        !identical(_sessions[runtime.sessionId], runtime) ||
        !identical(runtime.queueEntries[entry.generation], entry)) {
      return true;
    }
    runtime.queueBusy = true;
    final controller = MpvSessionController(pipeName: runtime.ipcPipeName!);
    runtime.queueWindowBusy = true;
    try {
      final plan = runtime.implicitPlan!;
      final version = plan.items[entry.index].versions.firstWhere(
        (version) => version.path == entry.catalogPath,
      );
      runtime.pendingQueueIndex = entry.index;
      runtime.queueAttemptedPaths
        ..clear()
        ..add(version.path);
      plan.selected[entry.index] = version;
      await plan.pending?.call(entry.index);
      if (!await controller.connect(timeout: const Duration(seconds: 2))) {
        return true;
      }
      final list = await controller.getProperty('playlist') as List;
      final pos = (await controller.getProperty('playlist-pos') as num).toInt();
      if (pos < 0 || (list[pos] as Map)['id'] != record['playlist_entry_id']) {
        return true;
      }
      if (plan.isAvailable != null && !await plan.isAvailable!(version)) {
        await _sendQueueMessage(runtime, ['streampath-queue-abort']);
        return false;
      }
      if (!_queueControlEnabled ||
          !identical(_sessions[runtime.sessionId], runtime)) {
        return true;
      }
      runtime.queueGeneration = entry.generation;
      runtime.currentSeasonPlaylistPath = entry.playlist;
      entry.entryId = (record['playlist_entry_id'] as num).toInt();
      runtime.trackGeneration++;
      runtime.currentTrackUrl = null;
      await _writeImplicitQueue(runtime, controller);
      await _writeSeasonEntries(runtime);
      final progress = await _progressService?.getResumeProgress(
        record['progress_target'] as String? ??
            runtime.entries[entry.index].persistentTarget,
        profileId: runtime.profileId,
      );
      final start =
          runtime.launchContext!.player.resumeEnabled &&
              progress != null &&
              !progress.isFinishedNearEnd()
          ? (progress.resumeSeconds ?? 0)
          : 0;
      if (!runtime.routesVideoSources &&
          ['http', 'https'].contains(Uri.tryParse(entry.url)?.scheme)) {
        await beforeNetworkLoad?.call();
      }
      await _sendQueueMessage(runtime, [
        'streampath-queue-continue',
        '${entry.generation}',
        '${record['file_generation']}',
        '$start',
      ]);
      return true;
    } on AppException catch (error) {
      await _sendQueueMessage(runtime, ['streampath-queue-abort']);
      runtime.implicitPlan!.failed?.call(error.message);
      return true;
    } on FileSystemException catch (error) {
      await _sendQueueMessage(runtime, ['streampath-queue-abort']);
      runtime.implicitPlan!.failed?.call(error.message);
      return true;
    } finally {
      await controller.dispose();
      runtime.queueBusy = false;
      runtime.queueWindowBusy = false;
    }
  }

  Future<void> _trimImplicitWindow(_PlayerSessionRuntime runtime) async {
    if (runtime.queueBusy || !_queueControlEnabled) return;
    runtime.queueBusy = true;
    runtime.queueWindowBusy = true;
    final controller = MpvSessionController(pipeName: runtime.ipcPipeName!);
    try {
      if (!await controller.connect(timeout: const Duration(seconds: 2))) {
        return;
      }
      final list = await controller.getProperty('playlist') as List;
      final pos = (await controller.getProperty('playlist-pos') as num).toInt();
      final current = runtime.queueEntries[runtime.queueGeneration]!;
      if (pos < 0 || (list[pos] as Map)['id'] != current.entryId) return;
      final keepEnd = current.index + runtime.implicitWindowSize;
      final retired = runtime.queueEntries.values
          .where(
            (entry) =>
                entry.generation != current.generation &&
                (entry.index <= current.index ||
                    entry.index >= keepEnd ||
                    !list.any((item) => (item as Map)['id'] == entry.entryId)),
          )
          .toList();
      final ids = retired.map((entry) => entry.entryId).toSet();
      for (var i = list.length - 1; i >= 0; i--) {
        if (ids.contains((list[i] as Map)['id'])) {
          await controller.command(['playlist-remove', i]);
        }
      }
      for (final entry in retired) {
        runtime.queueEntries.remove(entry.generation);
      }
      await _writeImplicitQueue(runtime, controller);
      await _writeSeasonEntries(runtime);
    } finally {
      await controller.dispose();
      runtime.queueBusy = false;
      runtime.queueWindowBusy = false;
    }
  }

  Future<void> _reportJournalProgress(
    _PlayerSessionRuntime runtime,
    Map<String, dynamic> record,
  ) async {
    final position = record['position'] as num?;
    if (record['network_action'] != null && position == null) return;
    final index = (record['playlist_pos'] as num?)?.toInt();
    if (index == null || index < 0 || index >= runtime.entries.length) return;
    final physical = record['path'] as String? ?? '';
    if (physical.isNotEmpty &&
        !_sameTrack(
          stripUserInfo(physical),
          stripUserInfo(runtime.entries[index].url),
        )) {
      return;
    }
    final path = runtime.entries[index].catalogPath;
    if (path == null || record['recorded_at'] is! num) return;
    await onVideoProgress?.call(
      VideoProgressUpdate(
        sourceId: runtime.profileId,
        path: path,
        positionMs: ((position ?? 0) * 1000).round(),
        durationMs: record['duration'] is num
            ? ((record['duration'] as num) * 1000).round()
            : null,
        recordedAt: DateTime.fromMillisecondsSinceEpoch(
          (record['recorded_at'] as num).toInt(),
        ),
        completed: record['outcome'] == 'completed',
      ),
    );
  }

  Future<void> _reportCurrentVideoProgress(
    _PlayerSessionRuntime runtime, {
    bool stopped = false,
  }) async {
    if (onVideoProgress == null || runtime.statusFilePath == null) return;
    final file = File(runtime.statusFilePath!);
    try {
      if (!await file.exists()) return;
      final modified = await file.lastModified();
      final lines = await file.readAsLines();
      if (lines.length < 5) return;
      if (runtime.queueFilePath != null &&
          (lines.length < 26 ||
              lines[25] != '1' ||
              int.tryParse(lines[23]) != runtime.queueGeneration)) {
        return;
      }
      final index = int.tryParse(lines.first);
      if (index == null || index < 0 || index >= runtime.entries.length) return;
      final entry = runtime.entries[index];
      if (entry.catalogPath == null ||
          !_sameTrack(stripUserInfo(lines[1]), stripUserInfo(entry.url))) {
        return;
      }
      final position = double.tryParse(lines[3]);
      final duration = double.tryParse(lines[4]);
      if (position == null || position < 0) return;
      await onVideoProgress!.call(
        VideoProgressUpdate(
          sourceId: runtime.profileId,
          path: entry.catalogPath!,
          positionMs: (position * 1000).round(),
          durationMs: duration != null && duration > 0
              ? (duration * 1000).round()
              : null,
          recordedAt: modified,
          paused: lines[2] == 'yes' || lines[2] == 'true' || lines[2] == '1',
          stopped: stopped,
        ),
      );
    } on FileSystemException {
      return;
    }
  }

  Future<bool> _selectImplicitEntry(
    _PlayerSessionRuntime runtime,
    int index, {
    String? versionPath,
    bool retry = false,
    int? appendFromGeneration,
  }) async {
    final plan = runtime.implicitPlan!;
    final append = appendFromGeneration != null;
    bool canAppend() =>
        _queueControlEnabled &&
        identical(_sessions[runtime.sessionId], runtime) &&
        !runtime.queueBusy &&
        runtime.queueGeneration == appendFromGeneration &&
        index > plan.index &&
        index < plan.index + runtime.implicitWindowSize &&
        runtime.pendingQueueIndex == null &&
        !runtime.queueEntries.values.any((entry) => entry.index == index);

    while (!append && runtime.queueWindowBusy && _queueControlEnabled) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    if (!_queueControlEnabled ||
        runtime.queueBusy ||
        index < 0 ||
        index >= plan.items.length ||
        (append && !canAppend())) {
      return false;
    }
    var ownsQueue = !append;
    if (ownsQueue) {
      runtime.queueBusy = true;
      runtime.pendingQueueIndex = index;
      if (!retry) runtime.queueAttemptedPaths.clear();
    }
    var networkPreparation = false;
    try {
      if (!append) await plan.pending?.call(index);
      final item = plan.items[index];
      if (item.unavailable) {
        plan.failed?.call('播放列表条目不可用，请检查来源或资源');
        return false;
      }
      var preferred = versionPath == null
          ? plan.selected[plan.index]
          : item.versions.firstWhere((v) => v.path == versionPath);
      if (versionPath == null && plan.isCached != null) {
        for (final candidate in item.orderedVersions(preferred)) {
          if (await plan.isCached!(candidate)) {
            preferred = candidate;
            break;
          }
        }
      }
      final (version, ready) = await item.prepareVersion(
        plan.prepare,
        preferred: preferred,
        isAvailable: plan.isAvailable,
        cached: plan.prepared,
        excluded: append ? const {} : runtime.queueAttemptedPaths,
      );
      var prepared = ready;
      if (!append) runtime.queueAttemptedPaths.add(version.path);
      if (!_queueControlEnabled ||
          !identical(_sessions[runtime.sessionId], runtime)) {
        return false;
      }
      prepared = PreparedVideoItem(
        entry: await _localizeSubtitleEntry(runtime, prepared.entry),
        localFontDirectory: prepared.localFontDirectory,
        remoteFonts: prepared.remoteFonts,
      );
      if (append && !canAppend()) return false;
      final entry = prepared.entry;
      if (!append &&
          !runtime.routesVideoSources &&
          entry.progressTarget == null &&
          ['http', 'https'].contains(Uri.tryParse(entry.url)?.scheme)) {
        networkPreparation = true;
        _networkPreparations++;
        await beforeNetworkLoad?.call();
      }
      if (!append) await syncActiveProgress(runtime.sessionId);
      final base = await _scriptBase();
      final generation = runtime.rollingQueue
          ? ++runtime.queueSerial
          : runtime.queueGeneration + 1;
      final id = '${runtime.artifactSessionId}_item$generation';
      final fonts = await _queuedFontDirectory(runtime, prepared, base, id);
      if (append) {
        // 下载附件时允许播放器继续切集，写入队列前重新检查当前窗口。
        if (!canAppend()) return false;
        runtime.queueBusy = true;
        runtime.queueWindowBusy = true;
        ownsQueue = true;
      }
      if (prepared.remoteFonts?.isUnavailable != true) {
        plan.prepared[version.path] = prepared;
      }
      final context = runtime.launchContext!;
      String auth(String url) =>
          runtime.username != null &&
              runtime.username!.isNotEmpty &&
              isSameOrigin(context.serverUrl, url)
          ? embedCredentials(url, runtime.username!, runtime.password ?? '')
          : url;
      final playlist = await MpvScripts.ensurePlaylistM3u(
        [entry],
        auth,
        base,
        sessionId: id,
      );
      final controller = MpvSessionController(pipeName: runtime.ipcPipeName!);
      try {
        if (!await controller.connect(timeout: const Duration(seconds: 2))) {
          return false;
        }
        final oldPlaylist = await controller.getProperty('playlist') as List;
        final resources = await MpvScripts.ensureSeasonResources(
          [entry],
          [fonts],
          auth,
          playlist,
          base,
          subtitleInjectionEnabled: context.player.subtitleInjectionEnabled,
          autoSelect: context.player.subtitleAutoSelectEnabled,
          sessionId: id,
          initialPlaylistIds: [
            for (final item in oldPlaylist) (item as Map)['id'] as int,
          ],
          queueGeneration: runtime.rollingQueue ? generation : null,
        );
        runtime.artifactPaths.addAll([playlist, resources]);
        await controller.command(['load-script', resources]);
        if (context.player.externalAudioInjectionEnabled &&
            (runtime.routesVideoSources ||
                entry.externalAudioTracks.isNotEmpty)) {
          final script = await MpvScripts.ensureExternalAudioTracks(
            [entry],
            auth,
            base,
            playlistPath: playlist,
            deferUntilPlaylistChange: true,
            initialPlaylistIds: [
              for (final item in oldPlaylist) (item as Map)['id'] as int,
            ],
            language: context.language,
            sessionId: id,
            queueGeneration: runtime.rollingQueue ? generation : null,
          );
          runtime.artifactPaths.add(script);
          await controller.command(['load-script', script]);
        }
        if (!append) {
          final progress = await _progressService?.getResumeProgress(
            entry.progressTarget ?? entry.url,
            profileId: runtime.profileId,
          );
          await controller.setProperty(
            'options/start',
            context.player.resumeEnabled &&
                    progress != null &&
                    !progress.isFinishedNearEnd()
                ? (progress.resumeSeconds ?? 0).toString()
                : '0',
          );
        }
        runtime.entries[index] = entry;
        runtime.watchLaterUrls[index] = auth(entry.url);
        if (!append) {
          runtime.queueGeneration = generation;
          runtime.trackGeneration++;
          runtime.currentTrackUrl = null;
          runtime.currentSeasonPlaylistPath = playlist;
        }
        plan.selected[index] = version;
        if (runtime.rollingQueue) {
          if (!append) runtime.queueEntries.clear();
          final queued = _ImplicitQueueEntry(
            index: index,
            generation: generation,
            catalogPath: version.path,
            url: auth(entry.url),
            playlist: playlist,
            initialIds: [
              for (final item in oldPlaylist) (item as Map)['id'] as int,
            ],
            checkBeforeLoad: append,
          );
          runtime.queueEntries[generation] = queued;
          await _writeImplicitQueue(runtime, controller);
          await _writeSeasonEntries(runtime);
          if (!_queueControlEnabled) return false;
          if (!append) {
            await controller.command([
              'script-message',
              'streampath-queue-abort',
            ]);
          }
          await controller.command([
            'loadlist',
            playlist,
            append ? 'append-play' : 'replace',
          ]);
          final list = await controller.getProperty('playlist') as List;
          if (!_queueControlEnabled ||
              !identical(_sessions[runtime.sessionId], runtime)) {
            return false;
          }
          queued.entryId =
              (list.singleWhere(
                        (item) =>
                            !queued.initialIds.contains((item as Map)['id']),
                      )
                      as Map)['id']
                  as int;
          await _writeImplicitQueue(runtime, controller);
        } else {
          final queueFile = File(runtime.queueFilePath!);
          await queueFile.writeAsString(
            jsonEncode({
              'index': index,
              'generation': generation,
              'catalog_path': version.path,
              'playlist': playlist,
            }),
            flush: true,
          );
          await _writeSeasonEntries(runtime);
          await controller.command(['loadlist', playlist, 'replace']);
        }
        if (!append) await controller.setProperty('pause', false);
      } finally {
        await controller.dispose();
      }
      return true;
    } on AppException catch (error) {
      if (!append) plan.failed?.call(error.message);
      return false;
    } on FileSystemException catch (error) {
      if (!append) plan.failed?.call(error.message);
      return false;
    } on StateError catch (error) {
      if (append) rethrow;
      if (!append) plan.failed?.call(error.message);
      return false;
    } on TimeoutException {
      if (!append) plan.failed?.call('无法切换播放集数，请关闭播放器后重试');
      return false;
    } finally {
      if (networkPreparation) _networkPreparations--;
      if (ownsQueue) {
        runtime.queueBusy = false;
        runtime.queueWindowBusy = false;
      }
    }
  }

  Future<void> _writeSeasonEntries(_PlayerSessionRuntime runtime) async {
    final base = await AppPaths.cacheDirectory();
    final file = File(
      p.join(base.path, 'mpv-season-entries-${runtime.artifactSessionId}.json'),
    );
    if (!runtime.artifactPaths.contains(file.path)) {
      runtime.artifactPaths.add(file.path);
    }
    final temporary = File('${file.path}.tmp');
    await temporary.writeAsString(
      jsonEncode({
        'entries': [
          for (final entry in runtime.entries)
            {
              'url': entry.url,
              'progressTarget': entry.progressTarget,
              'title': entry.title,
              'catalogPath': entry.catalogPath,
            },
        ],
        'artifacts': runtime.artifactPaths,
        'fontCachePaths': runtime.persistentFontPaths.toList(),
        'stageNumber': runtime.seasonStageNumber,
        'queueFile': runtime.queueFilePath,
        'queueGeneration': runtime.queueGeneration,
        if (runtime.routesVideoSources)
          'videoSourcePlaylists': {
            for (final row in runtime.videoSourcePlaylists.entries)
              row.key: [row.value.$1, row.value.$2],
          },
        'externalAudioInjectionEnabled':
            runtime.launchContext?.player.externalAudioInjectionEnabled ??
            runtime.restoredExternalAudioInjectionEnabled,
        'externalAudioLanguage':
            (runtime.launchContext?.language ??
                    runtime.restoredExternalAudioLanguage)
                ?.configValue,
      }),
      flush: true,
    );
    if (await file.exists()) await file.delete();
    await temporary.rename(file.path);
  }

  Future<void> _restoreSeasonEntries(_PlayerSessionRuntime runtime) async {
    final base = await AppPaths.cacheDirectory();
    final file = File(
      p.join(base.path, 'mpv-season-entries-${runtime.artifactSessionId}.json'),
    );
    if (!await file.exists()) return;
    final json = jsonDecode(await file.readAsString());
    if (json is! Map<String, dynamic> ||
        (json['entries'] != null && json['entries'] is! List) ||
        (json['artifacts'] != null &&
            (json['artifacts'] is! List ||
                (json['artifacts'] as List).any((path) => path is! String))) ||
        (json['queueFile'] != null && json['queueFile'] is! String) ||
        (json['queueGeneration'] != null && json['queueGeneration'] is! num) ||
        (json['stageNumber'] != null && json['stageNumber'] is! num) ||
        (json['externalAudioInjectionEnabled'] != null &&
            json['externalAudioInjectionEnabled'] is! bool)) {
      throw const FormatException('Invalid playback session artifacts');
    }
    for (final value in (json['entries'] as List? ?? const [])) {
      if (value is! Map<String, dynamic> ||
          value['url'] is! String ||
          (value['title'] != null && value['title'] is! String) ||
          (value['catalogPath'] != null && value['catalogPath'] is! String) ||
          (value['progressTarget'] != null &&
              value['progressTarget'] is! String)) {
        throw const FormatException('Invalid playback media entry');
      }
      final entry = MediaEntry(
        url: value['url'] as String,
        title: value['title'] as String?,
        catalogPath: value['catalogPath'] as String?,
        progressTarget: value['progressTarget'] as String?,
      );
      runtime.entries.add(entry);
      runtime.watchLaterUrls.add(entry.url);
    }
    runtime.artifactPaths.addAll(
      (json['artifacts'] as List? ?? const []).whereType<String>(),
    );
    runtime.persistentFontPaths.addAll(
      (json['fontCachePaths'] as List? ?? const []).whereType<String>(),
    );
    runtime.queueFilePath = json['queueFile'] as String?;
    runtime.queueGeneration = (json['queueGeneration'] as num?)?.toInt() ?? 0;
    if (json['videoSourcePlaylists']
        case final Map<String, dynamic> playlists) {
      runtime.routesVideoSources = true;
      for (final row in playlists.entries) {
        final range = row.value;
        if (range is! List ||
            range.length != 2 ||
            range[0] is! int ||
            range[1] is! int ||
            range[0] < 0 ||
            range[1] < 1 ||
            range[0] + range[1] > runtime.entries.length) {
          throw const FormatException('Invalid video source playlist');
        }
        runtime.videoSourcePlaylists[row.key] = (
          range[0] as int,
          range[1] as int,
        );
      }
    }
    runtime.queueSerial = runtime.queueGeneration;
    if (runtime.queueFilePath != null) {
      final queue = jsonDecode(
        await File(runtime.queueFilePath!).readAsString(),
      );
      if (queue is! Map<String, dynamic>) {
        throw const FormatException('Invalid playback queue');
      }
      runtime.rollingQueue = queue['version'] == 2;
      if (runtime.rollingQueue) {
        if (queue['generation'] is! int ||
            queue['serial'] is! int ||
            queue['entries'] is! List) {
          throw const FormatException('Invalid rolling playback queue');
        }
        runtime.queueGeneration = queue['generation'] as int;
        runtime.queueSerial = queue['serial'] as int;
        for (final value in queue['entries'] as List) {
          if (value is! Map<String, dynamic>) {
            throw const FormatException('Invalid rolling playback entry');
          }
          final entry = _ImplicitQueueEntry.fromJson(value);
          runtime.queueEntries[entry.generation] = entry;
        }
      }
    }
    runtime.seasonStageNumber = (json['stageNumber'] as num?)?.toInt() ?? 1;
    runtime.restoredExternalAudioInjectionEnabled =
        json['externalAudioInjectionEnabled'] as bool?;
    if (json['externalAudioLanguage'] != null) {
      runtime.restoredExternalAudioLanguage = AppLanguage.fromJson(
        json['externalAudioLanguage'],
      );
    }
  }

  /// 为已运行的 MPV 会话准备下一个季列表，并在资源脚本加载成功后提交切换计划。
  Future<String?> stageNextSeason(
    String sessionId, {
    required SeasonPlaybackEntries season,
    required String currentPlaylistPath,
    String? username,
    String? password,
    String? serverUrl,
    WebDavFontBytesLoader? webDavFontLoader,
    WebDavFontFileLoader? webDavFontFileLoader,
  }) async {
    final runtime = _sessions[sessionId];
    if (runtime == null ||
        !runtime.isMpv ||
        runtime.ipcPipeName == null ||
        runtime.seasonPlanFilePath == null ||
        runtime.currentSeasonPlaylistPath != currentPlaylistPath ||
        season.entries.isEmpty) {
      return null;
    }
    final base = await _scriptBase();
    final origin = serverUrl ?? runtime.launchContext?.serverUrl ?? '';
    final user = username ?? runtime.username;
    final secret = password ?? runtime.password;
    String authUrl(String url) =>
        user != null && user.isNotEmpty && isSameOrigin(origin, url)
        ? embedCredentials(url, user, secret ?? '')
        : url;
    final stage = runtime.seasonStageNumber + 1;
    final stageId = '${runtime.artifactSessionId}_stage$stage';
    final loader = webDavFontLoader ?? runtime.webDavFontLoader;
    final fileLoader = webDavFontFileLoader ?? runtime.webDavFontFileLoader;
    final seasonEntries = loader != null && (user == null || user.isEmpty)
        ? await _subtitleLocalizer.localizeEntries(
            entries: season.entries,
            serverUrl: origin,
            sessionToken: stageId,
            loader: loader,
            cache: runtime.subtitleLocalizations,
            registerArtifact: (path) {
              if (!runtime.artifactPaths.contains(path)) {
                runtime.artifactPaths.add(path);
              }
            },
          )
        : season.entries;
    final playlist = await MpvScripts.ensurePlaylistM3u(
      seasonEntries,
      authUrl,
      base,
      sessionId: stageId,
    );
    final fontPaths = List<String?>.generate(
      seasonEntries.length,
      (index) => index < season.localFontDirectories.length
          ? season.localFontDirectories[index]
          : null,
    );
    final config = _configStore.current;
    final pendingFonts = config.subtitleInjectionEnabled && loader != null
        ? <int, PreparedVideoItem>{
            for (
              var i = 0;
              i < seasonEntries.length && i < season.webDavFontsByEntry.length;
              i++
            )
              if (fontPaths[i] == null && season.webDavFontsByEntry[i] != null)
                i: PreparedVideoItem(
                  entry: seasonEntries[i],
                  remoteFonts: season.webDavFontsByEntry[i],
                ),
          }
        : <int, PreparedVideoItem>{};
    final deferredFonts = pendingFonts.isEmpty
        ? null
        : _PendingFontPlaylist(
            p.join(
              base.path,
              'streampath-font-request-${MpvScripts.safeSessionToken(stageId)}',
            ),
            pendingFonts,
          );
    final resources = await MpvScripts.ensureSeasonResources(
      seasonEntries,
      fontPaths,
      authUrl,
      playlist,
      base,
      subtitleInjectionEnabled: config.subtitleInjectionEnabled,
      autoSelect: config.subtitleAutoSelectEnabled,
      sessionId: stageId,
      deferredFonts: deferredFonts?.script,
    );
    runtime.artifactPaths.addAll([
      playlist,
      resources,
      ...?deferredFonts?.artifacts,
    ]);
    if (deferredFonts != null) {
      unawaited(
        _watchDeferredFonts(
          runtime,
          deferredFonts,
          base,
          loader: loader,
          fileLoader: fileLoader,
        ),
      );
    }
    final launchContext = runtime.launchContext;
    final controller = MpvSessionController(pipeName: runtime.ipcPipeName!);
    try {
      if (!await controller.connect(timeout: const Duration(seconds: 2))) {
        return null;
      }
      await controller.command(['load-script', resources]);
      if ((launchContext?.player.externalAudioInjectionEnabled ??
              runtime.restoredExternalAudioInjectionEnabled ??
              config.externalAudioInjectionEnabled) &&
          (runtime.routesVideoSources ||
              seasonEntries.any(
                (entry) => entry.externalAudioTracks.isNotEmpty,
              ))) {
        // Lua 初始化可晚于 loadlist，先固定旧列表身份。
        final currentPlaylist =
            await controller.getProperty('playlist') as List;
        final audioScript = await MpvScripts.ensureExternalAudioTracks(
          seasonEntries,
          authUrl,
          base,
          playlistPath: playlist,
          deferUntilPlaylistChange: true,
          initialPlaylistIds: [
            for (final item in currentPlaylist) (item as Map)['id'] as int,
          ],
          language:
              launchContext?.language ??
              runtime.restoredExternalAudioLanguage ??
              config.language,
          sessionId: stageId,
        );
        runtime.artifactPaths.add(audioScript);
        await controller.command(['load-script', audioScript]);
      }
    } finally {
      await controller.disconnect();
    }
    if (!identical(_sessions[sessionId], runtime) ||
        runtime.currentSeasonPlaylistPath != currentPlaylistPath) {
      return null;
    }
    if (runtime.routesVideoSources) {
      runtime.videoSourcePlaylists[playlist] = (
        runtime.entries.length,
        seasonEntries.length,
      );
    }
    runtime.entries.addAll(seasonEntries);
    runtime.recoverySeasons[playlist] = season;
    runtime.watchLaterUrls.addAll(
      seasonEntries.map((entry) => authUrl(entry.url)),
    );
    runtime.seasonStageNumber = stage;
    await _writeSeasonEntries(runtime);
    final plan = File(runtime.seasonPlanFilePath!);
    final temporary = File('${plan.path}.tmp');
    await temporary.writeAsString(
      jsonEncode({'from': currentPlaylistPath, 'to': playlist}),
      flush: true,
    );
    if (await plan.exists()) await plan.delete();
    await temporary.rename(plan.path);
    return playlist;
  }

  void commitSeasonTransition(
    String sessionId, {
    required String playlistPath,
    required int playlistLength,
  }) {
    final runtime = _sessions[sessionId];
    if (runtime == null) return;
    if (runtime.currentSeasonPlaylistPath != playlistPath) {
      runtime.recoverySeasons.remove(runtime.currentSeasonPlaylistPath);
    }
    runtime
      ..currentSeasonPlaylistPath = playlistPath
      ..currentStageLength = playlistLength;
  }

  /// 手动切季只对已准备好的当前会话列表执行换表。
  Future<bool> skipToNextSeason(
    String sessionId, {
    required String currentPlaylistPath,
    required String nextPlaylistPath,
  }) async {
    final runtime = _sessions[sessionId];
    if (runtime == null ||
        !runtime.isMpv ||
        runtime.ipcPipeName == null ||
        runtime.seasonPlanFilePath == null ||
        runtime.currentSeasonPlaylistPath != currentPlaylistPath ||
        !await File(nextPlaylistPath).exists() ||
        !await isPlayerRunning(sessionId)) {
      return false;
    }
    final plan = jsonDecode(
      await File(runtime.seasonPlanFilePath!).readAsString(),
    );
    if (plan is! Map ||
        plan['from'] != currentPlaylistPath ||
        plan['to'] != nextPlaylistPath) {
      return false;
    }
    final controller = MpvSessionController(pipeName: runtime.ipcPipeName!);
    try {
      if (!await controller.connect(timeout: const Duration(seconds: 2))) {
        return false;
      }
      final loaded = await controller.getProperty('playlist-path');
      if (loaded is! String ||
          loaded.replaceAll('\\', '/').toLowerCase() !=
              currentPlaylistPath.replaceAll('\\', '/').toLowerCase()) {
        return false;
      }
      await syncActiveProgress(sessionId);
      if (windowCoordinator?.active?.pipeName != runtime.ipcPipeName) {
        await controller.setProperty('fullscreen', true);
      }
      await controller.command(['loadlist', nextPlaylistPath, 'replace']);
      try {
        await controller.setProperty('pause', false);
      } on StateError {
        // 换表已成功时不把恢复播放命令失败当作换表失败。
      }
      return true;
    } finally {
      await controller.disconnect();
    }
  }

  /// 恢复持久化会话的 PID/pipe 身份；应用重启后可继续独立探活和控制。
  Future<void> restoreSession({
    required String sessionId,
    String? profileId,
    required int? pid,
    String? executablePath,
    int? creationTime,
    String? ipcPipeName,
    String? launchEpoch,
    String? currentSeasonPlaylistPath,
    int? currentStageLength,
  }) async {
    if (_sessions.containsKey(sessionId)) return;
    final dataDir = await AppPaths.cacheDirectory(); // mpv 会话产物
    final processIdentity = PlayerProcessIdentity.fromStored(
      pid: pid,
      executablePath: executablePath,
      creationTime: creationTime,
    );
    final runtime = _PlayerSessionRuntime(
      sessionId: sessionId,
      pid: pid,
      isMpv: ipcPipeName != null,
      processIdentity: processIdentity,
      livenessTracker: PlayerProcessLivenessTracker(
        controller: _processController,
        expectedIdentity: processIdentity,
        unverifiedPid: pid,
      ),
      statusFilePath: p.join(
        dataDir.path,
        sessionStatusFileName(sessionId, launchEpoch: launchEpoch),
      ),
      commandFilePath: p.join(
        dataDir.path,
        sessionCommandFileName(sessionId, launchEpoch: launchEpoch),
      ),
      progressFilePath: p.join(
        dataDir.path,
        sessionProgressFileName(sessionId, launchEpoch: launchEpoch),
      ),
      ipcPipeName: ipcPipeName,
      epoch: ++_runtimeEpoch,
      launchEpoch: launchEpoch ?? '',
      artifactSessionId: launchEpoch == null || launchEpoch.isEmpty
          ? sessionId
          : '${sessionId}__e$launchEpoch',
      progressGeneration: _progressSyncCoordinator.claim(sessionId),
      ownershipGeneration: ++_ownershipSequence,
      profileId: profileId ?? _configStore.current.profileId,
      entries: <MediaEntry>[],
      watchLaterUrls: <String>[],
      artifactPaths: <String>[],
    );
    final planPath = p.join(
      dataDir.path,
      'mpv-season-plan-${runtime.artifactSessionId}.json',
    );
    try {
      await _restoreSeasonEntries(runtime);
      if (await File(planPath).exists()) {
        runtime
          ..seasonPlanFilePath = planPath
          ..seasonMarkerFilePath = p.join(
            dataDir.path,
            'mpv-season-marker-${runtime.artifactSessionId}.txt',
          )
          ..currentSeasonPlaylistPath = currentSeasonPlaylistPath
          ..currentStageLength = currentStageLength;
      }
    } on FileSystemException {
      runtime.restoreArtifactsFailed = true;
    } on FormatException {
      runtime.restoreArtifactsFailed = true;
    }
    if (runtime.restoreArtifactsFailed) {
      // 会话身份和进度保留；坏工件不参与自动控制或退出清理。
      runtime
        ..entries.clear()
        ..watchLaterUrls.clear()
        ..artifactPaths.clear()
        ..queueEntries.clear()
        ..queueFilePath = null
        ..rollingQueue = false;
      debugPrint('Playback session artifacts could not be restored');
    }
    _sessions[sessionId] = runtime;
    if (runtime.routesVideoSources &&
        !runtime.restoreArtifactsFailed &&
        runtime.ipcPipeName != null &&
        cachedVideoSource != null) {
      _watchVideoSources(runtime);
    }
    _launchOwnership[sessionId] = runtime.ownershipGeneration;
    _lastSessionId = sessionId;
  }

  /// 探测指定会话播放器是否仍在运行；不传 ID 时兼容最近会话。
  Future<bool> isPlayerRunning([String? sessionId]) async {
    final id = sessionId ?? _lastSessionId;
    final runtime = id == null ? null : _sessions[id];
    if (runtime?.pid == null) return false;
    final liveness = await runtime!.livenessTracker.sample();
    // unknown 不能降级为 false；否则 UI 会误删仍可能存活的会话。
    return liveness != PlayerProcessLiveness.exited;
  }

  bool hasRestoreFailure(String sessionId) =>
      _sessions[sessionId]?.restoreArtifactsFailed == true;

  Future<bool> isSessionStateUnknown(String sessionId) async {
    final runtime = _sessions[sessionId];
    return runtime?.pid != null &&
        await runtime!.livenessTracker.sample() ==
            PlayerProcessLiveness.unknown;
  }

  Future<void> refreshPlaybackStatus(String sessionId) async {
    final runtime = _sessions[sessionId];
    if (runtime == null) return;
    final liveness = await runtime.livenessTracker.sample();
    if (liveness == PlayerProcessLiveness.unknown) return;
    if (liveness == PlayerProcessLiveness.alive) {
      await syncActiveProgress(sessionId);
      return;
    }
    await runtime.exitSyncFuture;
    if (!identical(_sessions[sessionId], runtime)) return;
    await _startExitSync(runtime);
  }

  /// 缓存与 IPC 后台任务需要在探活未知重试耗尽时停止，
  /// 但公共运行状态仍对 UI 保持保守的 true。
  Future<bool> _shouldContinueRuntimeWork(_PlayerSessionRuntime runtime) async {
    final tracker = runtime.livenessTracker;
    final liveness = await tracker.sample();
    if (liveness == PlayerProcessLiveness.exited) return false;
    return !tracker.unknownRetryExhausted;
  }

  /// 对当前存活的 MPV 会话执行一次只读 JSON-RPC 查询；没有活动会话时返回 null。
  Future<bool?> diagnoseMpvIpc() async {
    for (final runtime in _sessions.values) {
      final pipe = runtime.ipcPipeName;
      if (!runtime.isMpv || pipe == null) {
        continue;
      }
      final liveness = await runtime.livenessTracker.sample();
      // 只有确认 alive 才建立 IPC；unknown 时返回 null，避免把探活失败
      // 误报为 IPC/播放器故障。
      if (liveness != PlayerProcessLiveness.alive) {
        continue;
      }
      final controller = MpvSessionController(pipeName: pipe);
      try {
        if (!await controller.connect(timeout: const Duration(seconds: 2))) {
          return false;
        }
        await controller.getProperty('mpv-version');
        return true;
      } catch (_) {
        return false;
      } finally {
        await controller.dispose();
      }
    }
    return null;
  }

  /// 等待对应进程退出后的播放进度同步完成。
  ///
  /// UI 可能比后台退出监听更早发现进程消失；等待此 Future 后再判断
  /// 99% 完成状态，避免把刚播到片尾的会话误降级为“继续播放”。
  Future<void> waitForExitSync(
    String sessionId, {
    Duration timeout = const Duration(seconds: 4),
  }) async {
    final runtime = _sessions[sessionId];
    if (runtime == null) return;
    // 重启恢复及探活一度未知的会话，确认退出后仍有机会同步本次日志。
    if (runtime.isMpv &&
        !runtime.exitProgressSynced &&
        !runtime.exitSyncPending &&
        runtime.entries.isNotEmpty &&
        await runtime.livenessTracker.sample() ==
            PlayerProcessLiveness.exited &&
        identical(_sessions[sessionId], runtime) &&
        !runtime.exitProgressSynced &&
        !runtime.exitSyncPending) {
      _startExitSync(runtime);
    }
    final future = runtime.exitSyncFuture;
    if (future == null) return;
    try {
      await future.timeout(timeout);
    } catch (_) {
      // 超时或同步失败时继续使用状态文件与已有进度，不阻塞下边栏。
    }
  }

  bool isPlaybackRecovering(String sessionId) =>
      _recoveryStates[sessionId]?.recovering ?? false;

  bool videoExitSyncPending(String sessionId) =>
      isPlaybackRecovering(sessionId) ||
      (_sessions[sessionId]?.exitSyncPending ?? false);

  /// 在新启动认领先前等待旧代次已经开始的实时进度写入。
  Future<void> persistVideoLaunchProgress(
    String sessionId,
    String? launchEpoch,
    Future<void> Function() persist,
  ) async {
    final runtime = _sessions[sessionId];
    if (runtime == null || runtime.launchEpoch != (launchEpoch ?? '')) return;
    await _progressSyncCoordinator.run<void>(
      sessionId: sessionId,
      generation: runtime.progressGeneration,
      action: () async {
        if (runtime.livenessTracker.status != PlayerProcessLiveness.exited) {
          await persist();
        }
      },
    );
  }

  MpvPlaybackFailureRecord? videoExitNetworkFailure(
    String sessionId, {
    required String? launchEpoch,
  }) {
    final runtime = _sessions[sessionId];
    if (runtime == null ||
        runtime.exitSyncPending ||
        runtime.launchEpoch != launchEpoch ||
        !_progressSyncCoordinator.isCurrent(
          sessionId,
          runtime.progressGeneration,
        )) {
      return null;
    }
    return runtime.exitNetworkFailure;
  }

  /// 只接受进程退出同步确认的 EOF，并绑定原播放代次与队列。
  int? videoExitEofIndex(
    String sessionId, {
    required String? launchEpoch,
    required List<String> playlistPaths,
    required int playlistLength,
  }) {
    final runtime = _sessions[sessionId];
    final index = runtime?.exitEofIndex;
    if (runtime == null ||
        index == null ||
        launchEpoch != runtime.launchEpoch ||
        !_progressSyncCoordinator.isCurrent(
          sessionId,
          runtime.progressGeneration,
        )) {
      return null;
    }
    if (runtime.entries.length == playlistLength) return index;
    // 显式跨季进程保留多季的进度条目，使用资源路径确认当前季。
    final path = runtime.entries[index].catalogPath;
    if (path == null) return null;
    final currentIndex = playlistPaths.indexOf(path);
    return currentIndex < 0 ? null : currentIndex;
  }

  /// 自动切集时同步当前会话已产生的 JSONL 与 watch_later。
  Future<void> syncActiveProgress(String sessionId) async {
    final runtime = _sessions[sessionId];
    if (runtime == null || runtime.entries.isEmpty) return;
    await _syncProgress(runtime, runtime.entries);
  }

  /// 跨来源切季先正常退出 MPV；退出确认前不得启动下一来源。
  Future<bool> closeForFilmBoundary(
    String sessionId, {
    int? expectedPid,
  }) async {
    final runtime = _sessions[sessionId];
    if (runtime == null) return expectedPid == null;
    if (expectedPid != null && runtime.pid != expectedPid) return false;
    await syncActiveProgress(sessionId);
    if (await runtime.livenessTracker.sample() !=
        PlayerProcessLiveness.exited) {
      if (runtime.ipcPipeName == null) return false;
      final controller = MpvSessionController(pipeName: runtime.ipcPipeName!);
      try {
        if (!await controller.connect(timeout: const Duration(seconds: 2))) {
          return false;
        }
        await controller.command(['quit']);
      } finally {
        await controller.dispose();
      }
      final deadline = DateTime.now().add(const Duration(seconds: 5));
      while (await runtime.livenessTracker.sample() !=
          PlayerProcessLiveness.exited) {
        if (DateTime.now().isAfter(deadline)) return false;
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
    }
    final synchronized = runtime.exitSyncFuture;
    if (synchronized != null) {
      try {
        await synchronized.timeout(const Duration(seconds: 4));
      } on TimeoutException {
        return false;
      }
    }
    return true;
  }

  Future<void> sendPause([String? sessionId]) =>
      _sendPauseCmd(sessionId ?? _lastSessionId, true);

  Future<void> sendResume([String? sessionId]) async {
    final id = sessionId ?? _lastSessionId;
    final runtime = _sessions[id];
    if (runtime?.implicitPlan != null && runtime!.pendingQueueIndex != null) {
      await _selectImplicitEntry(runtime, runtime.pendingQueueIndex!);
    } else {
      await _sendPauseCmd(id, false);
    }
  }

  /// 在已有 MPV 列表内切集，状态和进度仍由原会话通道同步。
  Future<bool> selectPlaylistEntry(
    String sessionId,
    int index, {
    String? versionPath,
  }) async {
    final runtime = _sessions[sessionId];
    if (runtime == null ||
        !runtime.isMpv ||
        runtime.ipcPipeName == null ||
        await runtime.livenessTracker.sample() != PlayerProcessLiveness.alive) {
      return false;
    }
    if (runtime.implicitPlan != null) {
      if (!await _selectImplicitEntry(
        runtime,
        index,
        versionPath: versionPath,
      )) {
        return false;
      }
      final queued = runtime.queueEntries[runtime.queueGeneration];
      if (queued == null ||
          queued.index != index ||
          !['http', 'https'].contains(Uri.tryParse(queued.url)?.scheme)) {
        return true;
      }
      return queued.loaded.future.timeout(
        const Duration(seconds: 16),
        onTimeout: () {
          if (runtime.queueGeneration == queued.generation) {
            runtime.pendingQueueIndex = null;
          }
          return false;
        },
      );
    }
    if (runtime.queueFilePath != null) return false;
    final controller = MpvSessionController(pipeName: runtime.ipcPipeName!);
    try {
      if (!await controller.connect(timeout: const Duration(seconds: 2))) {
        return false;
      }
      await syncActiveProgress(sessionId);
      await controller.setProperty('playlist-pos', index);
      await controller.setProperty('pause', false);
      return true;
    } finally {
      await controller.dispose();
    }
  }

  Future<void> _sendPauseCmd(String? sessionId, bool pause) async {
    if (sessionId == null) return;
    final runtime = _sessions[sessionId];
    final path = runtime?.commandFilePath;
    if (path != null) {
      await _writeCommandFile(path, pause ? 'pause' : 'resume');
    }
  }

  Future<void> _writeCommandFile(String path, String command) async {
    try {
      await File(path).writeAsString(command, flush: true);
    } catch (_) {
      // 命令发送失败（目录不可写等）静默。
    }
  }

  /// 页面在启动完成前失效时，只收敛 [result] 对应的那次启动。
  Future<PlayerTerminationOutcome> terminateLaunch(
    PlayerLaunchResult result,
  ) async {
    final runtime = _sessions[result.sessionId];
    final termination =
        runtime != null && runtime.launchEpoch == result.launchEpoch
        ? await _terminateRuntimeProcess(runtime)
        : await _terminateCapturedProcess(
            pid: result.process.pid,
            expected: result.processIdentity,
            ipcPipeName: result.ipcPipeName,
            requirePipeOwner: result.ipcPipeName != null,
          );
    if (!termination.isSafeToRelaunch) return termination;
    if (runtime != null &&
        runtime.launchEpoch == result.launchEpoch &&
        identical(_sessions[result.sessionId], runtime)) {
      _sessions.remove(result.sessionId);
      _cleanupCacheRuntime(runtime);
      _recoveryStates.remove(result.sessionId);
      if (_ownsLaunch(result.sessionId, runtime.ownershipGeneration)) {
        _launchOwnership.remove(result.sessionId);
      }
    }
    await _deleteLaunchArtifacts(
      sessionId: result.sessionId,
      launchEpoch: result.launchEpoch,
      artifactSessionId: '${result.sessionId}__e${result.launchEpoch}',
      artifactPaths: result.artifactPaths,
    );
    return termination;
  }

  /// 终止并移除指定播放会话，只作用于该会话 PID。
  Future<PlayerTerminationOutcome> terminateSession(String sessionId) async {
    _recoveryStates.remove(sessionId);
    final runtime = _sessions[sessionId];
    _launchOwnership.remove(sessionId);
    var termination = PlayerTerminationOutcome.alreadyExited;
    if (runtime != null) {
      await Future<void>.delayed(const Duration(milliseconds: 150));
      termination = await _terminateRuntimeProcess(runtime);
      if (!termination.isSafeToRelaunch) {
        return termination;
      }
      if (identical(_sessions[sessionId], runtime)) {
        _sessions.remove(sessionId);
        _cleanupCacheRuntime(runtime);
      }
    }
    if (runtime != null) {
      await _deleteSessionArtifacts(runtime);
    } else {
      await _deleteLaunchArtifacts(
        sessionId: sessionId,
        launchEpoch: null,
        artifactSessionId: sessionId,
      );
    }
    if (_lastSessionId == sessionId) {
      _lastSessionId = _sessions.isEmpty ? null : _sessions.keys.last;
    }
    return termination;
  }

  /// 播放列表自然结束后释放会话控制资源，不额外终止已经退出/空闲的进程。
  void releaseSession(String sessionId) {
    _recoveryStates.remove(sessionId);
    final runtime = _sessions.remove(sessionId);
    if (runtime != null &&
        _ownsLaunch(sessionId, runtime.ownershipGeneration)) {
      _launchOwnership.remove(sessionId);
    }
    if (runtime != null) _cleanupCacheRuntime(runtime);
    if (runtime != null) unawaited(_deleteSessionArtifacts(runtime));
    if (_lastSessionId == sessionId) {
      _lastSessionId = _sessions.isEmpty ? null : _sessions.keys.last;
    }
  }

  void _cleanupCacheRuntime(_PlayerSessionRuntime runtime) {
    unawaited(runtime.videoSourceEvents?.dispose());
    runtime.livenessTracker.stop();
    runtime.trackGeneration++;
    _cachePolicy?.stopMonitor(runtime.sessionId, clearSession: true);
    _authHeaders.remove(runtime.sessionId);
    _cacheIpcStates.remove(runtime.sessionId);
  }

  Future<void> _deleteSessionArtifacts(_PlayerSessionRuntime runtime) =>
      _deleteLaunchArtifacts(
        sessionId: runtime.sessionId,
        launchEpoch: runtime.launchEpoch.isEmpty ? null : runtime.launchEpoch,
        artifactSessionId: runtime.artifactSessionId,
        artifactPaths: runtime.artifactPaths,
      );

  Future<void> _deleteLaunchArtifacts({
    required String sessionId,
    required String? launchEpoch,
    required String artifactSessionId,
    Iterable<String> artifactPaths = const [],
  }) async {
    try {
      final exactPaths = artifactPaths.toSet();
      if (exactPaths.isNotEmpty) {
        final directories = <Directory>[];
        for (final path in exactPaths) {
          final file = File(path);
          if (await file.exists()) {
            try {
              await file.delete();
            } catch (_) {}
            continue;
          }
          final directory = Directory(path);
          if (await directory.exists()) {
            directories.add(directory);
          }
        }
        // 目录只做非递归删除：必须已经由上方精确文件列表清空，避免
        // 任意异常路径扩大清理范围。
        for (final directory in directories.reversed) {
          try {
            await directory.delete();
          } catch (_) {}
        }
        return;
      }
      final dataDir = await AppPaths.cacheDirectory(); // mpv 会话产物
      final base = await _scriptBase();
      final statusPath = p.join(
        dataDir.path,
        sessionStatusFileName(sessionId, launchEpoch: launchEpoch),
      );
      final paths = <String>[
        statusPath,
        '$statusPath.media.json',
        '$statusPath.media.json.tmp',
        p.join(
          dataDir.path,
          sessionCommandFileName(sessionId, launchEpoch: launchEpoch),
        ),
        p.join(
          dataDir.path,
          sessionProgressFileName(sessionId, launchEpoch: launchEpoch),
        ),
        p.join(dataDir.path, 'mpv-season-plan-$artifactSessionId.json'),
        p.join(dataDir.path, 'mpv-season-marker-$artifactSessionId.txt'),
        p.join(dataDir.path, 'mpv-season-entries-$artifactSessionId.json'),
        ...MpvScripts.sessionArtifactNames(
          artifactSessionId,
        ).map((name) => p.join(base.path, name)),
      ];
      for (final path in paths) {
        final file = File(path);
        if (await file.exists()) {
          try {
            await file.delete();
          } catch (_) {}
        }
      }
    } catch (_) {}
  }

  static String sessionStatusFileName(
    String sessionId, {
    String? launchEpoch,
  }) => 'mpv-current-${_artifactToken(sessionId, launchEpoch)}.txt';

  static String sessionCommandFileName(
    String sessionId, {
    String? launchEpoch,
  }) => 'mpv-command-${_artifactToken(sessionId, launchEpoch)}.txt';

  static String sessionProgressFileName(
    String sessionId, {
    String? launchEpoch,
  }) => 'mpv-progress-${_artifactToken(sessionId, launchEpoch)}.jsonl';

  static String _artifactToken(String sessionId, String? launchEpoch) {
    final session = MpvScripts.safeSessionToken(sessionId);
    if (launchEpoch == null || launchEpoch.isEmpty) return session;
    return '${session}__e${MpvScripts.safeSessionToken(launchEpoch)}';
  }

  /// 清除 mpv 状态文件中残留的「已播完」标记（首行 `-1`），
  /// 供启动播放前调用；正常状态（首行非 -1）原样保留。
  ///
  /// 返回是否执行了删除。读取/删除失败静默（不影响播放，UI 侧另有
  /// mtime 新鲜度校验兜底）。
  @visibleForTesting
  static Future<bool> clearStaleFinishedMark(File statusFile) async {
    try {
      if (!await statusFile.exists()) return false;
      final lines = await statusFile.readAsLines();
      if (lines.isNotEmpty && lines.first.trim() == '-1') {
        await statusFile.delete();
        return true;
      }
    } catch (_) {
      // 读取/删除失败（占用/权限）静默。
    }
    return false;
  }

  // ── 多集续播（预写 watch_later） ────────────────────────────

  /// 把 [seconds] 写入 [url] 对应的 mpv watch_later 文件（仅更新/追加
  /// `start=` 行，保留文件中其他记录），使 mpv 加载时原生恢复续播。
  Future<void> _writeResumeStart(String url, int seconds) async {
    final dir = await _ensureWatchLaterDir();
    final file = File(p.join(dir.path, MpvWatchLaterSync.md5FileName(url)));

    var content = '';
    if (await file.exists()) {
      try {
        content = await file.readAsString();
      } on FileSystemException {
        content = '';
      }
    }

    final lines = content.split('\n');
    final out = <String>[];
    var replaced = false;
    for (final line in lines) {
      if (RegExp(r'^\s*start\s*=', caseSensitive: false).hasMatch(line)) {
        out.add('start=$seconds');
        replaced = true;
      } else {
        out.add(line);
      }
    }
    if (!replaced) {
      out.add('start=$seconds');
    }
    await file.writeAsString(out.join('\n'));
  }

  /// 清除指定 [url] 的 watch_later 文件（无续播进度/已看完时调用，
  /// 避免 mpv 从旧位置恢复）。
  ///
  /// 双通道删除：① MD5 文件名直删（mpv 默认命名）；② 目录扫描 +
  /// 首行注释匹配兜底（兼容 `--write-filename-in-watch-later-config`
  /// 的 sanitize 命名），确保残留片尾记录一定被清掉。
  Future<void> _clearWatchLater(String url) async {
    final dir = await _ensureWatchLaterDir();
    await const MpvWatchLaterSync().deleteRecord(dir, url);
  }
}
