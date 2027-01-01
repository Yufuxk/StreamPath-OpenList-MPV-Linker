import '../../core/utils/window_exit_guard.dart';
import '../../domain/services/mpv_window_coordinator.dart';
import 'package:flutter/services.dart';
import '../../domain/services/film_scan_scheduler.dart';
import '../../features/video_cache/video_cache_service.dart';
import '../../features/video_cache/video_cache_models.dart';
import '../../features/video_cache/video_cache_source.dart';
import '../../data/local/media_connection_store.dart';
import '../../data/models/media_connection.dart';
import '../../domain/services/native_storage_source.dart';
import '../../domain/services/media_server_api.dart';
import '../../domain/services/media_server_source.dart';
import '../../domain/services/media_server_library.dart';
import '../../domain/services/media_server_sync.dart';
import '../../domain/services/film_file_metadata.dart';
import '../../domain/services/film_library_transfer.dart';
import '../../data/models/video_playlist_mode.dart';
import '../../domain/services/video_entry_preparer.dart';
import 'dart:convert';
import '../../data/models/video_queue.dart';
import 'dart:async';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart' show DatabaseException;

import 'package:flutter/foundation.dart';

import '../../core/errors/app_exception.dart';
import '../../core/utils/url_utils.dart';
import '../../data/local/playback_history_store.dart';
import '../../data/local/audio_playback_history_store.dart';
import '../../data/local/stream_path_config_store.dart';
import '../../data/local/directory_cache.dart';
import '../../data/local/playback_progress_db.dart';
import '../../data/local/media_library_store.dart';
import '../../data/local/film_catalog_store.dart';
import '../../data/models/film_catalog_item.dart';
import '../../data/models/playback_media_info.dart';
import '../../data/models/player_config.dart';
import '../../data/models/media_source.dart';
import '../../domain/services/film_catalog_image_cache.dart';
import '../../domain/services/bangumi_relation_provider.dart';
import '../../domain/services/film_relation_discovery.dart';
import '../../domain/services/film_relation_provider.dart';
import '../../domain/services/tmdb_metadata_service.dart';
import '../../domain/services/webdav_media_source_adapter.dart';
import '../../domain/repositories/media_directory_source.dart';
import '../controllers/film_catalog_controller.dart';
import '../controllers/film_media_probe_controller.dart';
import '../../domain/services/playback_startup_trace.dart';
import '../../data/local/navigation_location_store.dart';
import '../../data/local/global_search_index.dart';
import '../../core/utils/app_paths.dart';
import '../../data/remote/webdav_client.dart';
import '../../data/models/local_root_config.dart';
import '../../data/models/appearance_config.dart';
import '../../data/models/server_profile.dart';
import '../../data/models/app_language.dart';
import '../../data/models/stream_path_config.dart';
import '../../data/models/media_library_config.dart';
import '../../data/models/media_library_item.dart';
import '../../data/models/web_dav_file.dart';
import '../../data/models/playback_history.dart';
import '../../domain/services/external_player_service.dart';
import '../../domain/services/webdav_font_cache.dart';
import '../../domain/services/audio_companion_matcher.dart';
import '../../domain/services/audio_player_service.dart';
import '../../domain/services/cache_cleanup_service.dart';
import '../../domain/services/diagnostic_service.dart';
import '../../domain/services/iso_playback_service.dart';
import '../../domain/services/local_disc_playback_service.dart';
import '../../domain/services/local_media_source.dart';
import '../../domain/services/openlist_index_service.dart';
import '../../domain/services/openlist_api_client.dart';
import '../../domain/services/subtitle_matcher.dart';
import '../../domain/services/webdav_service.dart';
import '../../domain/services/webdav_font_matcher.dart';
import '../../features/cache_control/cache_policy_service.dart';
import '../../features/cache_control/store/cache_intelligence_config_store.dart';
import '../../features/cache_control/store/cache_policy_config_store.dart';
import '../../features/cache_expiration/store/cache_expiration_config_store.dart';

/// 应用全局状态（provider 单例）。
///
/// 持有所有核心服务实例与当前连接信息；页面通过
/// `context.read<AppState>()` 获取，通过 [ChangeNotifier] 感知变化。
class AppState extends ChangeNotifier {
  Future<VideoCacheService>? _videoCache;
  VideoCacheService? videoCache;
  final videoCacheReady = ValueNotifier<VideoCacheService?>(null);
  Timer? _downloadPlaybackTimer;
  void Function()? _videoCacheDownloadListener;
  bool _checkingDownloads = false;
  int _downloadPreparation = 0;
  bool _downloadSessionsRestored = false;
  Completer<void>? _downloadPlaybackIdle;
  String? videoCacheRestoreError;
  final _invalidVideoCaches = <String>{};
  String get _videoCacheDataPath {
    final config = p.dirname(_configStore.configFilePath);
    return p.basename(config) == 'config' ? p.dirname(config) : config;
  }

  String get defaultVideoCacheDirectory =>
      videoCache?.defaultDirectory ??
      p.join(_videoCacheDataPath, 'video_cache');

  String get videoCacheDirectory =>
      videoCache?.targetDirectory ?? defaultVideoCacheDirectory;

  Future<VideoCacheService> getVideoCache() => _videoCache ??= () async {
    await getMediaConnections();
    final service = await VideoCacheService.open(
      resolveTransfer: videoCacheTransfer,
      dataDirectory: Directory(_videoCacheDataPath),
    );
    videoCache = service;
    if (_disposed || _closing) {
      await service.close();
      return service;
    }
    videoCacheReady.value = service;
    void watchTasks() {
      if (service.hasPending) {
        _downloadPlaybackTimer ??= Timer.periodic(
          const Duration(seconds: 1),
          (_) => unawaited(_updateDownloadPlayback()),
        );
      } else {
        _downloadPlaybackTimer?.cancel();
        _downloadPlaybackTimer = null;
      }
    }

    _videoCacheDownloadListener = watchTasks;
    service.changes.addListener(watchTasks);
    watchTasks();
    await _updateDownloadPlayback();
    return service;
  }();

  Future<void> restoreVideoCache() async {
    final data = _videoCacheDataPath;
    if (_videoCache != null ||
        await File(p.join(data, 'library', 'video_cache.db')).exists() ||
        await File(p.join(data, 'config', 'video_cache.json')).exists()) {
      try {
        await getVideoCache();
      } on VideoCacheException {
        videoCacheRestoreError = '视频缓存索引无法读取，请检查缓存目录。';
        _videoCache = null;
      } on FileSystemException {
        videoCacheRestoreError = '视频缓存索引无法读取，请检查缓存目录。';
        _videoCache = null;
      } on FormatException {
        videoCacheRestoreError = '视频缓存索引无法读取，请检查缓存目录。';
        _videoCache = null;
      }
    }
  }

  Future<void> _updateDownloadPlayback() async {
    if (_checkingDownloads || videoCache == null || _closing || _disposed) {
      return;
    }
    _checkingDownloads = true;
    _downloadPlaybackIdle = Completer<void>();
    try {
      final network =
          !_downloadSessionsRestored ||
          _downloadPreparation > 0 ||
          await _playerService.hasNetworkPlayback() ||
          (await _filmPlayerService?.hasNetworkPlayback() ?? false) ||
          (await _audioPlayerService?.hasNetworkPlayback() ?? false) ||
          (_isoPlaybackService?.hasNetworkPlayback ?? false) ||
          (_filmIsoPlaybackService?.hasNetworkPlayback ?? false);
      await videoCache!.setPlaybackSuspended(network);
    } on VideoCacheException catch (error) {
      onImplicitVideoError?.call(error.message);
    } finally {
      _checkingDownloads = false;
      _downloadPlaybackIdle!.complete();
    }
  }

  void downloadsPlaybackRestored() {
    _downloadSessionsRestored = true;
    unawaited(_updateDownloadPlayback());
  }

  Future<Map<String, dynamic>> videoCacheTransfer(
    String id,
    String path,
    bool strm,
  ) async {
    final connections = await getMediaConnections();
    final connection = connections.connections
        .where((c) => c.id == id)
        .firstOrNull;
    if (connection != null) {
      if (!connection.enabled) throw const VideoCacheException('缓存来源不可用');
      final secrets = await connections.secrets(id);
      final identity = videoCacheId(
        '${connection.kind.name}\n${connection.url}\n${connection.username}\n${secrets['serverId'] ?? ''}\n${secrets['userId'] ?? ''}',
      );
      if (connection.kind.isNativeStorage && !strm) {
        return {
          'kind': 'native',
          'config': connection.toJson(),
          'password': secrets['password'] as String? ?? '',
          'identity': identity,
          'progress': PlaybackProgressService.logicalTarget(id, path),
        };
      }
      if (connection.kind.isMediaServer) {
        final api = mediaServerApi(connection, credentials: secrets);
        try {
          final user = (await api.request('Users/${api.userId}')).data as Map;
          if ((user['Policy'] as Map?)?['EnableContentDownloading'] == false) {
            throw const VideoCacheException('缓存来源认证失败或没有下载权限');
          }
          final row = await (await getFilmCatalogStore()).serverResource(
            id,
            path,
          );
          if (row == null) throw const VideoCacheException('缓存来源文件不存在');
          final info = await api.playback(
            row['item_id'] as String,
            mediaSourceId: row['media_source_id'] == ''
                ? null
                : row['media_source_id'] as String,
          );
          return {
            'kind': 'http',
            'url': info.url,
            'origin': connection.url,
            'headers': api.authenticationHeaders(),
            'identity': identity,
            'progress': PlaybackProgressService.logicalTarget(id, path),
          };
        } finally {
          api.close();
        }
      }
      await mountMediaConnection(id);
      final source = nativeSource(id)!;
      final parent = p.posix.dirname(path);
      final entry = (await source.fetchDirectory(
        parent == '.' ? '' : parent,
      )).where((e) => e.logicalPath == path).firstOrNull;
      if (entry == null) throw const VideoCacheException('缓存来源文件不存在');
      final url = await source.service.fetchStrmUrl(entry);
      if (url == null) throw const VideoCacheException('缓存来源文件不存在');
      // 同来源指针交给下载专用原生连接，外部 HTTP 地址不附带存储凭据。
      final target = Uri.parse(url), bridge = Uri.parse(source.bridge.baseUrl);
      if (target.origin == bridge.origin) {
        final relative = target.pathSegments
            .skip(bridge.pathSegments.where((s) => s.isNotEmpty).length)
            .join('/');
        return {
          'kind': 'native',
          'config': connection.toJson(),
          'password': secrets['password'] as String? ?? '',
          'nativePath': relative,
          'identity': identity,
          'progress': PlaybackProgressService.logicalTarget(id, path),
        };
      }
      return {
        'kind': 'http',
        'url': url,
        'origin': connection.url,
        'headers': <String, String>{},
        'identity': identity,
        'progress': PlaybackProgressService.logicalTarget(id, path),
      };
    }
    final profile = _configStore.current.profiles
        .where((p) => p.profileId == id)
        .firstOrNull;
    if (profile == null) throw const VideoCacheException('缓存来源不可用');
    final service = WebDAVService(
      client: WebDavClient(
        baseUrl: profile.serverUrl,
        username: profile.username,
        password: profile.password,
      ),
      profileId: id,
    );
    var url = service.fullUrl(path);
    if (strm) {
      final value = await service.fetchStrmUrl(
        WebDavFile(name: p.posix.basename(path), href: url, isDirectory: false),
      );
      if (value == null) throw const VideoCacheException('缓存来源文件不存在');
      url = value;
    }
    final clean = Uri.parse(
      url,
    ).replace(userInfo: '', query: '', fragment: '').toString();
    return {
      'kind': 'http',
      'url': url,
      'origin': profile.serverUrl,
      'headers': {
        if (profile.username.isNotEmpty)
          'Authorization':
              'Basic ${base64Encode(utf8.encode('${profile.username}:${profile.password}'))}',
      },
      'identity': videoCacheId(
        'webdav\n${profile.serverUrl}\n${profile.username}',
      ),
      'progress': clean,
    };
  }

  Future<String?> videoCacheIdentity(String id) async {
    final connection = mediaConnections.where((c) => c.id == id).firstOrNull;
    if (connection != null) {
      if (!connection.enabled) return null;
      final secrets = await (await getMediaConnections()).secrets(id);
      return videoCacheId(
        '${connection.kind.name}\n${connection.url}\n${connection.username}\n${secrets['serverId'] ?? ''}\n${secrets['userId'] ?? ''}',
      );
    }
    final profile = _configStore.current.profiles
        .where((p) => p.profileId == id)
        .firstOrNull;
    return profile == null
        ? null
        : videoCacheId('webdav\n${profile.serverUrl}\n${profile.username}');
  }

  Future<CachedPlaybackTarget?> cachedTarget(
    String source,
    String path, {
    bool notifyInvalid = false,
  }) async {
    final cache = videoCache;
    if (cache == null) return null;
    final identity = await videoCacheIdentity(source);
    if (identity == null) return null;
    final target = await cache.lookup(source, path, identity: identity);
    final key = '$source\n$identity\n$path';
    if (target != null) {
      _invalidVideoCaches.remove(key);
    } else if (notifyInvalid &&
        cache.bundles.values.any(
          (b) =>
              b['source'] == source &&
              b['path'] == path &&
              b['identity'] == identity &&
              cache.complete(b),
        ) &&
        _invalidVideoCaches.add(key)) {
      onImplicitVideoError?.call('本地视频缓存已失效，将尝试在线播放。');
    }
    return target;
  }

  Future<PreparedVideoItem?> cachedVideo(String source, String path) async =>
      (await cachedTarget(source, path))?.prepared();

  Future<(PreparedVideoItem, WebDavCredentialSnapshot?)> _prepareDeferredVideo(
    String sourceId,
    VideoQueueVersion version,
  ) async {
    try {
      await mountMediaConnectionIfConfigured(sourceId);
      final source = directorySource(sourceId);
      final item = await VideoEntryPreparer(
        source: source,
        config: _configStore.current.toPlayerConfig(),
        subtitleMatcher: _subtitleMatcher,
        fontMatcher: _webDavFontMatcher,
        titles: const {},
      ).prepare(version);
      return (
        item,
        source is WebDavMediaSourceAdapter
            ? source.service.credentialSnapshot
            : null,
      );
    } on FilmCatalogException catch (error) {
      throw AppException.config('所选版本不可用', error);
    }
  }

  void _connectVideoCachePlayback(ExternalPlayerService player) {
    player.cachedVideoSource = cachedVideo;
    player.prepareVideoSource = _prepareDeferredVideo;
    player.beforeNetworkLoad = () async {
      try {
        await videoCache?.setPlaybackSuspended(true);
      } on VideoCacheException catch (error) {
        onImplicitVideoError?.call(error.message);
      }
    };
  }

  Set<String> get cachedPlaybackFiles => {
    ..._playerService.playbackFiles,
    ...?_filmPlayerService?.playbackFiles,
    ..._localDiscPlaybackService.playbackFiles,
    ...?_filmLocalDiscPlaybackService?.playbackFiles,
    ...?_isoPlaybackService?.cachedPlaybackFiles,
    ...?_filmIsoPlaybackService?.cachedPlaybackFiles,
  };

  Future<MediaDirectorySource> videoCacheSource(
    String id, {
    MediaDirectorySource? original,
  }) async {
    final cache = await getVideoCache();
    final identity = await videoCacheIdentity(id);
    if (!cache.hasSource(id) || identity == null) {
      if (original != null) return original;
      await mountMediaConnectionIfConfigured(id);
      return directorySource(id);
    }
    final kind = mediaSourceKind(id);
    final profile = _configStore.current.profiles
        .where((p) => p.profileId == id)
        .firstOrNull;
    final base =
        profile?.serverUrl ?? 'https://cache.invalid/${videoCacheId(id)}/';
    return VideoCacheSource(
      cache,
      MediaSourceDescriptor(sourceId: id, kind: kind, displayName: id),
      identity: identity,
      baseUrl: base,
      playbackCredentials: profile == null
          ? null
          : () {
              final current = _configStore.current.profiles
                  .where((p) => p.profileId == id)
                  .firstOrNull;
              if (current == null ||
                  current.serverUrl != base ||
                  current.username != profile.username) {
                return null;
              }
              return WebDavCredentialSnapshot(
                baseUrl: base,
                username: current.username,
                password: current.password,
              );
            },
      mountedWebDav: kind == MediaSourceKind.webdav
          ? () => mountedService(id)
          : null,
      mountedNative: kind.isNativeStorage ? () => nativeSource(id) : null,
      persistent: (path) => kind == MediaSourceKind.webdav
          ? resolveHref(base, path)
          : PlaybackProgressService.logicalTarget(id, path),
      remote: () async {
        await mountMediaConnectionIfConfigured(id);
        return directorySource(id);
      },
    );
  }

  AppState({
    required StreamPathConfigStore configStore,
    this.windowCoordinator,
    required PlaybackHistoryStore playbackHistoryStore,
    required PlaybackProgressService progressService,
    AudioPlaybackHistoryStore? audioPlaybackHistoryStore,
    PlaybackProgressService? audioProgressService,
    MediaLibraryStore? mediaLibraryStore,
    DirectoryCache? directoryCache,
    ExternalPlayerService? playerService,
    AudioPlayerService? audioPlayerService,
    SubtitleMatcher? subtitleMatcher,
    WebDavFontMatcher? webDavFontMatcher,
    CachePolicyProvider? cachePolicy,
    CachePolicyConfigStore? cachePolicyConfigStore,
    CacheIntelligenceConfigStore? cacheIntelligenceConfigStore,
    CacheExpirationConfigStore? cacheExpirationConfigStore,
    CacheCleaner? cacheCleaner,
    CacheCleaner? learningDataCleaner,
    IsoPlaybackService? isoPlaybackService,
    LocalDiscPlaybackService? localDiscPlaybackService,
    OpenListIndexService? openListIndexService,
    OpenListIndexUpdateScheduler? openListIndexScheduler,
    NavigationLocationStore? navigationLocationStore,
    VideoCacheService? videoCacheService,
  }) : _configStore = configStore,
       // ignore: prefer_initializing_formals
       _cachePolicyConfigStore = cachePolicyConfigStore,
       // ignore: prefer_initializing_formals
       _cacheIntelligenceConfigStore = cacheIntelligenceConfigStore,
       // ignore: prefer_initializing_formals
       _cacheExpirationConfigStore = cacheExpirationConfigStore,
       // ignore: prefer_initializing_formals
       _playbackHistoryStore = playbackHistoryStore,
       _filmPlaybackHistoryStore = playbackHistoryStore.forFilmLibrary(),
       _progressService = progressService,
       // ignore: prefer_initializing_formals
       _audioPlaybackHistoryStore = audioPlaybackHistoryStore,
       _audioProgressService = audioProgressService,
       // ignore: prefer_initializing_formals
       _mediaLibraryStore = mediaLibraryStore,
       _filmMediaLibraryStore = mediaLibraryStore?.forFilmLibrary(),
       _directoryCache = directoryCache ?? DirectoryCache(),
       navigationLocations =
           navigationLocationStore ??
           NavigationLocationStore(
             File(
               p.join(
                 p.dirname(configStore.configFilePath),
                 'navigation_locations.json',
               ),
             ),
             mode: configStore.current.appearance.directoryMemoryMode,
           ),
       // ignore: prefer_initializing_formals
       _cacheCleaner = cacheCleaner,
       // ignore: prefer_initializing_formals
       _learningDataCleaner = learningDataCleaner,
       // ignore: prefer_initializing_formals
       _isoPlaybackService = isoPlaybackService,
       _language = configStore.current.language,
       _subtitleMatcher = subtitleMatcher ?? const SubtitleMatcher(),
       _webDavFontMatcher = webDavFontMatcher ?? const WebDavFontMatcher() {
    // 警告流与播放器服务的警告接线放构造器 body（initializer 中
    // 不能引用 this 字段）。
    _cacheWarnings = StreamController<String>.broadcast();
    _playbackRecoveryEvents =
        StreamController<PlaybackRecoveryEvent>.broadcast();
    _playerService =
        playerService ??
        ExternalPlayerService(
          windowCoordinator: windowCoordinator,
          configStore: configStore,
          progressService: progressService,
          cachePolicy: cachePolicy,
          onCacheWarning: (message) => _cacheWarnings.add(message),
          onPlaybackRecovery: (event) => _playbackRecoveryEvents.add(event),
        );
    _playerService.onVideoProgress = _recordVideoWatch;
    _connectVideoCachePlayback(_playerService);
    _playerService.videoResetBefore = (source, path) async =>
        (await getFilmCatalogStore()).manualWatchResetAt(source, path);
    _playerService.mediaInfoResolver = _lookupPlaybackMediaInfo;
    _audioPlayerService =
        audioPlayerService ??
        (audioProgressService == null
            ? null
            : AudioPlayerService(
                configStore: configStore,
                progressService: audioProgressService,
              ));
    _localDiscPlaybackService =
        localDiscPlaybackService ??
        LocalDiscPlaybackService(
          windowCoordinator: windowCoordinator,
          configStore: configStore,
          progressService: progressService,
          mediaLibraryStore: mediaLibraryStore,
        );
    _openListIndexService = openListIndexService ?? OpenListIndexService();
    _openListIndexScheduler =
        openListIndexScheduler ??
        OpenListIndexUpdateScheduler(service: _openListIndexService);
    refreshOpenListIndexSchedule();
    if (videoCacheService != null) {
      videoCache = videoCacheService;
      _videoCache = Future.value(videoCacheService);
      videoCacheReady.value = videoCacheService;
    }
  }

  final StreamPathConfigStore _configStore;
  final MpvWindowCoordinator? windowCoordinator;
  final CachePolicyConfigStore? _cachePolicyConfigStore;
  final CacheIntelligenceConfigStore? _cacheIntelligenceConfigStore;
  final CacheExpirationConfigStore? _cacheExpirationConfigStore;
  final PlaybackHistoryStore _playbackHistoryStore;
  final PlaybackHistoryStore _filmPlaybackHistoryStore;
  final PlaybackProgressService _progressService;
  final AudioPlaybackHistoryStore? _audioPlaybackHistoryStore;
  final PlaybackProgressService? _audioProgressService;
  final MediaLibraryStore? _mediaLibraryStore;
  final MediaLibraryStore? _filmMediaLibraryStore;
  final DirectoryCache _directoryCache;
  final NavigationLocationStore navigationLocations;
  Future<GlobalSearchIndex>? _globalSearchIndex;
  final searchSourceStatuses =
      ValueNotifier<
        Map<String, ({String message, Map<String, Object?> arguments})>
      >(const {});

  void reportSearchSourceStatus(
    String sourceId,
    String message, [
    Map<String, Object?> arguments = const {},
  ]) {
    if (_disposed) return;
    searchSourceStatuses.value = {
      ...searchSourceStatuses.value,
      sourceId: (message: message, arguments: arguments),
    };
  }

  Future<FilmCatalogStore>? _filmCatalogStore;
  Future<FilmCatalogStore> getFilmCatalogStore() =>
      _filmCatalogStore ??= () async {
        final library = await AppPaths.libraryDirectory();
        final store = await FilmCatalogStore.open(
          p.join(library.path, 'film_catalog.db'),
        );
        try {
          await store.applyFavoritesLimit(
            _configStore.current.mediaLibrary.maxFavoritesPerSource,
          );
        } on Exception catch (error) {
          debugPrint('Film favorites limit could not be applied: $error');
        }
        await importFilmWatchProgress(store);
        return store;
      }();

  /// 光盘入口以同一份播放器设置判断是否需要查询媒体分类。
  Future<PlaybackMediaInfo?> playbackMediaInfo(
    String sourceId,
    String path, {
    PlayerConfig? player,
  }) async {
    final config = player ?? _configStore.current.toPlayerConfig();
    if (config.argInjectionAllEnabled && !config.needsMpvSchemeCategory) {
      return null;
    }
    return _lookupPlaybackMediaInfo(sourceId, path);
  }

  Future<PlaybackMediaInfo?> _lookupPlaybackMediaInfo(
    String sourceId,
    String path,
  ) async {
    try {
      final store = await getFilmCatalogStore();
      return await store.playbackMediaInfoAt(sourceId, path);
    } on Exception catch (error) {
      debugPrint('Playback media info lookup failed: $error');
      return null;
    }
  }

  void Function(String)? onImplicitVideoError;
  Future<void> restoreImplicitVideoControls() async {
    if (_disposed) return;
    for (final film in [false, true]) {
      final histories = film
          ? _filmPlaybackHistoryStore
          : _playbackHistoryStore;
      final rows = (await histories.loadAll())
          .where(
            (h) =>
                h.queueItems.isNotEmpty &&
                h.playerPid != null &&
                h.sourceId != null,
          )
          .toList();
      if (rows.isEmpty) continue;
      if (film) await initializeFilmPlayback();
      final player = film ? _filmPlayerService! : _playerService;
      final records = film ? _filmMediaLibraryStore : _mediaLibraryStore;
      for (final history in rows) {
        final sourceId = history.sourceId!;
        final cachedSource = videoCache?.hasSource(sourceId) == true
            ? await videoCacheSource(sourceId)
            : null;
        if (cachedSource == null &&
            (mediaSourceKind(sourceId).isNativeStorage ||
                mediaSourceKind(sourceId).isMediaServer)) {
          try {
            await mountMediaConnection(sourceId);
          } on FilmCatalogException {
            continue;
          }
        }
        final service =
            (cachedSource as WebDavMediaSourceAdapter?)?.service ??
            _nativeSources[sourceId]?.service ??
            _serverSources[sourceId]?.service ??
            mountedService(sourceId) ??
            (_webDavService?.sourceId == sourceId ? _webDavService : null);
        final local = localRoots
            .where((r) => r.sourceId == sourceId && r.enabled)
            .firstOrNull;
        if (service == null && local == null) continue;
        final MediaDirectorySource source = local != null
            ? localMediaSource(local)
            : cachedSource ??
                  _nativeSources[sourceId] ??
                  _serverSources[sourceId] ??
                  WebDavMediaSourceAdapter(service!);
        await player.restoreSession(
          sessionId: history.sessionId,
          profileId: sourceId,
          pid: history.playerPid,
          executablePath: history.playerExecutablePath,
          creationTime: history.playerCreationTime,
          ipcPipeName: history.ipcPipeName,
          launchEpoch: history.launchEpoch,
        );
        if (player.hasRestoreFailure(history.sessionId)) continue;
        final store = await getFilmCatalogStore();
        final items = history.queueItems;
        final preparer = VideoEntryPreparer(
          source: source,
          cached: (path) => cachedVideo(sourceId, path),
          config: _configStore.current.toPlayerConfig(),
          subtitleMatcher: _subtitleMatcher,
          fontMatcher: _webDavFontMatcher,
          titles: _configStore.current.videoPlaylistSimpleNaming
              ? await store.videoPlaylistTitles(
                  sourceId,
                  items.expand((i) => i.versions.map((v) => v.path)).toList(),
                )
              : <String, String>{},
        );
        await preparer.prepareSharedFonts(
          history.videoQueueRootPath ?? history.dirCrumbs.join('/'),
          startPath: history.playlistRelativePaths[history.videoIndex],
        );
        Future<void> target(
          int index,
          VideoQueueVersion version, {
          bool loaded = false,
        }) async {
          final current = (await histories.loadAll())
              .where((h) => h.sessionId == history.sessionId)
              .firstOrNull;
          if (current == null) return;
          if (!loaded) {
            await histories.upsert(current.copyWith(pendingVideoIndex: index));
            notifyListeners();
            return;
          }
          final paths = List<String>.of(current.playlistRelativePaths),
              names = List<String>.of(current.playlistFileNames);
          paths[index] = version.path;
          names[index] = version.name;
          final parent = p.posix.dirname(version.path);
          final updated = current.copyWith(
            videoIndex: index,
            fileName: version.name,
            dirCrumbs: parent == '.' ? [] : parent.split('/'),
            playlistRelativePaths: paths,
            playlistFileNames: names,
            clearPendingVideoIndex: true,
            updatedAt: DateTime.now(),
          );
          await histories.upsert(updated);
          await records?.recordPlayback(
            MediaLibraryItem(
              sourceId: sourceId,
              sourceKind: source.descriptor.kind,
              parentPath: parent == '.' ? '' : parent,
              name: version.name,
              playbackMode: local != null
                  ? PlaybackMode.localFile
                  : PlaybackMode.legacyTitle,
              kind: version.name.endsWith('.strm')
                  ? MediaLibraryKind.strm
                  : MediaLibraryKind.video,
            ),
            playbackSessionId: history.sessionId,
            playlistIndex: index,
            playlistCount: items.length,
          );
          notifyListeners();
        }

        final plan = ImplicitVideoPlan(
          loop:
              history.playlistLoop && history.crossSourcePlaylistOrder.isEmpty,
          completed: history.filmNextItem == null
              ? null
              : () async {
                  final current = (await histories.loadAll())
                      .where((h) => h.sessionId == history.sessionId)
                      .firstOrNull;
                  if (current != null && !current.filmBoundaryReady) {
                    await histories.upsert(
                      current.copyWith(filmBoundaryReady: true),
                    );
                  }
                },
          isCached: (version) async =>
              await cachedTarget(sourceId, version.path) != null,
          items: items,
          index: history.videoIndex,
          prepare: preparer.prepare,
          isAvailable: film
              ? (version) => store.playbackVersionAvailable(sourceId, version)
              : null,
          activated: (i, v) => target(i, v, loaded: true),
          pending: (i) => target(i, items[i].versions.first),
          failed: (message) => onImplicitVideoError?.call(message),
        );
        for (var i = 0; i < items.length; i++) {
          final version = items[i].versions
              .where((v) => v.path == history.playlistRelativePaths[i])
              .firstOrNull;
          if (version != null &&
              (i <= history.videoIndex || items[i].versions.length == 1)) {
            plan.selected[i] = version;
          }
        }
        await player.attachImplicitPlan(
          history.sessionId,
          plan,
          serverUrl: service?.baseUrl,
          username: service?.credentialSnapshot.username,
          password: service?.credentialSnapshot.password,
          fontLoader: service?.fetchFileBytes,
          fontFileLoader: service?.downloadFile,
        );
      }
    }
  }

  @visibleForTesting
  Future<void> importFilmWatchProgress(FilmCatalogStore store) async {
    final snapshots = await Future.wait([
      for (final progress in [
        _progressService,
        _filmProgressService,
      ].whereType<PlaybackProgressService>())
        progress.resumeProgressSnapshot(),
    ]);
    if (snapshots.every((s) => s.isEmpty)) return;
    final paths = <String, String>{};
    final directories = <String, Map<String, List<WebDavFile>>>{};
    final cache = await AppPaths.cacheDirectory();
    for (final histories in [
      _playbackHistoryStore,
      _filmPlaybackHistoryStore,
    ]) {
      for (final history in await histories.loadAll()) {
        final epoch = history.launchEpoch;
        final artifact = epoch == null || epoch.isEmpty
            ? history.sessionId
            : '${history.sessionId}__e$epoch';
        final file = File(
          p.join(cache.path, 'mpv-season-entries-$artifact.json'),
        );
        if (!await file.exists()) continue;
        final data =
            jsonDecode(await file.readAsString()) as Map<String, dynamic>;
        for (final entry in data['entries'] as List? ?? []) {
          if (entry['catalogPath'] is String &&
              entry['url'] is String &&
              (entry['url'] as String).isNotEmpty) {
            paths['${history.sourceId}\u0000${entry['catalogPath']}'] =
                entry['url'] as String;
          }
        }
      }
    }
    for (var offset = 0; ; offset += 128) {
      final resources = await store.resources(limit: 128, offset: offset);
      for (final r in resources) {
        if (r.availability != 'present' ||
            r.workId == null ||
            r.mediaKind != 'video' && r.mediaKind != 'strm' ||
            r.type == FilmMediaType.tv &&
                (r.season == null || r.episode == null)) {
          continue;
        }
        if (r.sourceKind == MediaSourceKind.webdav &&
            !directories.containsKey(r.sourceId)) {
          final index = <String, List<WebDavFile>>{};
          for (final directory in await _directoryCache.visitedDirectoriesAsync(
            r.sourceId,
          )) {
            index
                .putIfAbsent(normalizeLibraryPath(directory.path), () => [])
                .addAll(directory.entries);
          }
          directories[r.sourceId] = index;
        }
        final url =
            paths['${r.sourceId}\u0000${r.path}'] ??
            (r.mediaKind == 'strm'
                ? null
                : _resolveMediaLibraryTarget(
                    r.playbackItem,
                    allowLogicalPath: true,
                    cachedDirectories: directories,
                  ));
        if (url == null) continue;
        for (final snapshot in snapshots) {
          final sample = snapshot[(r.sourceId, url)];
          if (sample != null &&
              sample.positionMs > 0 &&
              sample.updatedAt != null) {
            await store.recordVideoProgress(
              VideoProgressUpdate(
                sourceId: r.sourceId,
                path: r.path,
                positionMs: sample.positionMs,
                durationMs: sample.durationMs,
                recordedAt: sample.updatedAt!,
              ),
            );
          }
        }
      }
      if (resources.length < 128) break;
      // 分批归还事件循环，加载遮罩与原生窗口消息继续推进。
      await Future<void>.delayed(Duration.zero);
    }
  }

  Future<void> _recordVideoWatch(VideoProgressUpdate update) async {
    if (_disposed || catalogWritesSuspended) return;
    await (await getFilmCatalogStore()).recordVideoProgress(update);
    await _serverSync[update.sourceId]?.progress(update);
  }

  Future<void> markFilmWatched(
    List<FilmResource> selected,
    bool watched,
  ) async {
    final store = await getFilmCatalogStore();
    final selectedDiscs = <int, FilmResource>{};
    final episodes = <(String, int), Set<(int?, int?)>>{};
    for (final r in selected) {
      if (!r.canMarkWatched) continue;
      if (r.isDisc || r.usesResourceWatch) {
        selectedDiscs[r.id] = r;
      } else {
        episodes.putIfAbsent((r.sourceId, r.workId!), () => {}).add((
          r.season,
          r.episode,
        ));
      }
    }
    final resources = selectedDiscs.values.toList();
    for (final group in episodes.entries) {
      final (sourceId, workId) = group.key;
      final candidates = await store.resources(
        workId: workId,
        sourceId: sourceId,
      );
      resources.addAll(
        candidates.where(
          (v) =>
              v.canMarkWatched &&
              !v.isDisc &&
              !v.usesResourceWatch &&
              (v.type == FilmMediaType.movie ||
                  group.value.contains((v.season, v.episode))),
        ),
      );
    }
    final cutoff = DateTime.now();
    await store.markWatched(resources, watched, observedAt: cutoff);
    for (final source
        in resources
            .where((r) => r.sourceKind.isMediaServer)
            .map((r) => r.sourceId)
            .toSet()) {
      final sync = _serverSync[source];
      if (sync != null) {
        await sync.watched(
          resources.where((r) => r.sourceId == source).toList(),
          watched,
        );
      } else {
        for (final resource in resources.where((r) => r.sourceId == source)) {
          final row = await store.serverResource(source, resource.path);
          if (row != null) {
            await store.queueServerState(source, row['item_id'] as String, {
              'watched': watched,
              'positionMs': 0,
            });
          }
        }
      }
    }
    // 光盘仅标记整片，不修改原有节目级续播点。
    if (resources.every((r) => r.isDisc)) return;
    await initializeFilmPlayback();
    final bySource = <String, List<FilmResource>>{};
    for (final r in resources.where((r) => !r.isDisc)) {
      bySource.putIfAbsent(r.sourceId, () => []).add(r);
    }
    for (final group in bySource.entries) {
      final urls = <String>{};
      final directories = <String, Map<String, List<WebDavFile>>>{};
      for (final r in group.value) {
        final target = _resolveMediaLibraryTarget(
          r.playbackItem,
          allowLogicalPath: true,
          cachedDirectories: directories,
        );
        if (target != null) urls.add(target);
      }
      final paths = group.value.map((r) => r.path).toSet();
      final cache = await AppPaths.cacheDirectory();
      for (final histories in [
        _playbackHistoryStore,
        _filmPlaybackHistoryStore,
      ]) {
        for (final history in (await histories.loadAll()).where(
          (h) => h.sourceId == group.key,
        )) {
          final epoch = history.launchEpoch;
          final artifact = epoch == null || epoch.isEmpty
              ? history.sessionId
              : '${history.sessionId}__e$epoch';
          final file = File(
            p.join(cache.path, 'mpv-season-entries-$artifact.json'),
          );
          if (!await file.exists()) continue;
          final data =
              jsonDecode(await file.readAsString()) as Map<String, dynamic>;
          for (final entry in data['entries'] as List? ?? []) {
            if (paths.contains(entry['catalogPath']) &&
                entry['url'] is String &&
                (entry['url'] as String).isNotEmpty) {
              urls.add(entry['url'] as String);
            }
          }
        }
      }
      await _playerService.clearVideoResume(group.key, paths, urls, cutoff);
      await _filmPlayerService?.clearVideoResume(
        group.key,
        paths,
        urls,
        cutoff,
      );
      for (final histories in [
        _playbackHistoryStore,
        _filmPlaybackHistoryStore,
      ]) {
        final records = identical(histories, _playbackHistoryStore)
            ? _mediaLibraryStore
            : _filmMediaLibraryStore;
        for (final history in (await histories.loadAll()).where(
          (h) => h.sourceId == group.key && h.kind == PlaybackHistoryKind.video,
        )) {
          final current = history.playlistRelativePaths.elementAtOrNull(
            history.videoIndex,
          );
          if (!paths.contains(current)) continue;
          if (watched) {
            var next = history.videoIndex + 1;
            while (next < history.playlistRelativePaths.length &&
                paths.contains(history.playlistRelativePaths[next])) {
              next++;
            }
            if (next >= history.playlistRelativePaths.length) {
              await histories.remove(history.sessionId);
              await records?.dismissVideoContinueSession(
                group.key,
                history.sessionId,
              );
            } else {
              final path = history.playlistRelativePaths[next],
                  parent = history.playlistRelativePaths[next].split('/')
                    ..removeLast();
              final player = identical(histories, _playbackHistoryStore)
                  ? _playerService
                  : _filmPlayerService!;
              final running =
                  history.videoPlaylistMode == VideoPlaylistMode.implicit &&
                  await player.isPlayerRunning(history.sessionId);
              if (running) player.setPendingVideo(history.sessionId, next);
              final updated = history.copyWith(
                pendingVideoIndex: running ? next : null,
                videoIndex: running ? history.videoIndex : next,
                fileName: running
                    ? history.fileName
                    : history.playlistFileNames[next],
                dirCrumbs: running ? history.dirCrumbs : parent,
                updatedAt: DateTime.now(),
                clearPendingVideoIndex: !running,
              );
              await histories.upsert(updated);
              final resource = await store.resourceAt(group.key, path);
              if (resource != null) {
                if (resource.mediaKind != 'strm') {
                  final progress = identical(histories, _playbackHistoryStore)
                      ? _progressService
                      : _filmProgressService!;
                  final target = _resolveMediaLibraryTarget(
                    resource.playbackItem,
                    allowLogicalPath: true,
                  );
                  if (target != null &&
                      await progress.getResumeProgress(
                            target,
                            profileId: group.key,
                          ) ==
                          null) {
                    await progress.saveProgress(
                      url: target,
                      profileId: group.key,
                      positionMs: 0,
                    );
                  }
                }
                await records?.advanceVideoRecord(
                  resource.playbackItem,
                  sessionId: history.sessionId,
                  playlistIndex: next,
                  playlistCount: history.playlistRelativePaths.length,
                );
              }
            }
          }
        }
      }
    }
    notifyListeners();
  }

  FilmScanScheduler? _filmScanScheduler;
  VoidCallback? onTraySettingsRequested;
  final windowExitGuards = <WindowExitGuard>{};
  Future<void> Function()? onTrayFastScanRequested;
  bool catalogWritesSuspended = false;
  final fullSpeedExclusive = ValueNotifier(false);

  Future<void> _withFullSpeedExclusive(
    Future<void> Function() operation,
  ) async {
    if (_closing || fullSpeedExclusive.value || catalogWritesSuspended) {
      throw const FilmCatalogException('fullSpeedStartBlocked');
    }
    fullSpeedExclusive.value = true;
    var nativeLocked = false;
    try {
      if (_downloadPreparation > 0 ||
          await anyPlaybackActive(
            catalog: _filmCatalogValue,
            ignoreFullSpeed: true,
          )) {
        throw const FilmCatalogException('fullSpeedStartBlocked');
      }
      try {
        await const MethodChannel(
          'streampath/appearance',
        ).invokeMethod<void>('setTaskLocked', true);
        nativeLocked = true;
      } on MissingPluginException {
        // 非 Windows 和单元测试没有窗口通道。
      }
      catalogWritesSuspended = true;
      await videoCache?.setPlaybackSuspended(true);
      final probe = _filmCatalogValue?.mediaProbe;
      if (probe == null) {
        await operation();
      } else {
        await probe.withPlaybackPriority(operation);
      }
    } finally {
      try {
        if (nativeLocked) {
          await const MethodChannel(
            'streampath/appearance',
          ).invokeMethod<void>('setTaskLocked', false);
        }
      } finally {
        fullSpeedExclusive.value = false;
        if (!_closing) await videoCache?.setPlaybackSuspended(false);
      }
    }
  }

  Future<FilmLibraryTransfer> filmTransfer() async {
    final catalog = await getFilmCatalog();
    await initializeFilmPlayback();
    return FilmLibraryTransfer(
      store: catalog.store,
      images: catalog.images,
      records: {
        if (_mediaLibraryStore != null) 'normal': _mediaLibraryStore,
        if (_filmMediaLibraryStore != null) 'film': _filmMediaLibraryStore,
      },
      progress: {
        'normal': _progressService,
        'film': _filmProgressService!,
        if (_audioProgressService != null) 'audio': _audioProgressService,
      },
      targetFor: (item) =>
          _resolveMediaLibraryTarget(item, allowLogicalPath: true),
      dataDirectory: await AppPaths.dataDirectory(),
      players: {'normal': _playerService, 'film': _filmPlayerService!},
      isoServices: {
        'normal': ?_isoPlaybackService,
        'film': ?_filmIsoPlaybackService,
      },
    );
  }

  Future<Map<String, int>> importFilmTransfer(
    FilmTransferPreview preview,
    Set<String> categories,
    Map<String, String> sources,
  ) async {
    if (_closing) throw const FilmCatalogException('cancelled');
    final catalog = await getFilmCatalog();
    if (categories.contains('playback') && await anyPlaybackActive()) {
      throw const FilmCatalogException('importPlaybackActive');
    }
    final transfer = await filmTransfer();
    if (_closing) throw const FilmCatalogException('cancelled');
    catalogWritesSuspended = true;
    final finished = Completer<void>();
    _filmImportFinished = finished.future;
    try {
      await Future.wait(_serverSync.values.map((sync) => sync.waitForIdle()));
      await Future.wait(
        _serverLibraries.values.map((library) => library.waitForIdle()),
      );
      return await catalog.withWritesSuspended(() async {
        Future<Map<String, int>> operation() => transfer.import(
          preview,
          categories,
          sources,
          sourceKinds: {
            for (final source in sources.values)
              source: mediaSourceKind(source),
          },
          matches: (item) async {
            if (await catalog.store.resourceAt(
                  item.sourceId,
                  item.targetPath,
                ) !=
                null) {
              return true;
            }
            try {
              await mountMediaConnectionIfConfigured(item.sourceId);
              final rows = await directorySource(
                item.sourceId,
              ).fetchDirectory(item.parentPath, forceRefresh: true);
              return rows.where(item.matches).length == 1;
            } on FilmCatalogException {
              return false;
            } on AppException {
              return false;
            }
          },
        );
        if (_mediaLibraryStore != null) {
          return _mediaLibraryStore.withWritesSuspended(() async {
            if (_filmMediaLibraryStore != null) {
              return _filmMediaLibraryStore.withWritesSuspended(operation);
            }
            return operation();
          });
        }
        return operation();
      });
    } finally {
      catalogWritesSuspended = _closing;
      try {
        if (!_closing) {
          await _applyServerCatalogConfiguration(catalog.store);
          await catalog.refresh();
        }
      } finally {
        catalogWritesSuspended = _closing;
        finished.complete();
        _filmImportFinished = null;
      }
    }
  }

  Future<MediaConnectionStore>? _mediaConnections;
  MediaConnectionStore? _mediaConnectionsValue;
  final _nativeSources = <String, NativeStorageSource>{};
  final _serverApis = <String, MediaServerApi>{};
  final _serverSources = <String, MediaServerSource>{};
  final _serverLibraries = <String, MediaServerLibrary>{};
  final _serverSync = <String, MediaServerSync>{};
  final _serverRefreshes = <String, Future<void>>{};
  final _serverRefreshErrors = <String, String>{};
  final _serverMetadataAt = <String, DateTime>{};
  MediaServerSource? serverSource(String id) => _serverSources[id];
  String? serverSyncError(String id) =>
      _serverRefreshErrors[id] ??
      _serverLibraries[id]?.auxiliaryError ??
      _serverSync[id]?.error;
  bool mediaServerRefreshing(String id) => _serverRefreshes.containsKey(id);
  bool mediaServerMetadataDue(String id) =>
      _serverMetadataAt[id] == null ||
      DateTime.now().difference(_serverMetadataAt[id]!) >=
          const Duration(minutes: 10);
  bool mediaSourcesVisible = false;
  Future<void> refreshMediaServer(String id, {bool metadata = true}) {
    if (!metadata) return _refreshMediaServer(id, metadata: false);
    return _serverRefreshes.putIfAbsent(id, () {
      final task = _refreshMediaServer(id, metadata: true);
      return task.whenComplete(() {
        _serverRefreshes.remove(id);
        if (!_disposed) notifyListeners();
      });
    });
  }

  Future<void> _refreshMediaServer(String id, {required bool metadata}) async {
    try {
      await _refreshMountedMediaServer(id, metadata: metadata);
      _serverRefreshErrors.remove(id);
    } on FilmCatalogException catch (error) {
      if (error.code != 'cancelled' && error.code != 'sourceUnavailable') {
        _serverRefreshErrors[id] = error.code;
      }
      rethrow;
    } finally {
      if (!_disposed) notifyListeners();
    }
  }

  Future<void> _refreshMountedMediaServer(
    String id, {
    required bool metadata,
  }) async {
    await mountMediaConnection(id);
    if (_disposed || catalogWritesSuspended) return;
    final sync = _serverSync[id];
    final library = _serverLibraries[id];
    if (sync == null || library == null) {
      throw const FilmCatalogException('sourceUnavailable');
    }
    if (metadata && !await anyPlaybackActive()) {
      if (_serverApis[id]?.authenticationFailed == true) {
        await verifyMediaServer(id);
      }
      await sync.flushPending();
      if (catalogWritesSuspended || _serverLibraries[id] != library) return;
      await library.refresh();
      if (_serverLibraries[id] == library) {
        _serverMetadataAt[id] = DateTime.now();
      }
    }
    if (!catalogWritesSuspended && _serverSync[id] == sync) {
      await sync.refresh();
    }
  }

  final _serverVerifying = <String, Future<void>>{};
  Future<void> verifyMediaServer(String id) => _serverVerifying.putIfAbsent(
    id,
    () => _verifyMediaServer(id).whenComplete(() {
      _serverVerifying.remove(id);
    }),
  );

  Future<void> _verifyMediaServer(String id) async {
    await mountMediaConnection(id);
    final api = _serverApis[id];
    if (api == null) throw const FilmCatalogException('sourceUnavailable');
    try {
      await api.verify();
    } on FilmCatalogException catch (error) {
      if (error.code != 'serverAuthenticationFailed') rethrow;
      final store = await getMediaConnections();
      final identity = api.accountIdentity;
      final credentials = await store.secrets(id);
      final password = credentials['password'] as String?;
      if (password == null) rethrow;
      final candidate = mediaServerApi(api.config);
      try {
        final authenticated = await candidate.authenticate(password);
        if (candidate.accountIdentity != identity || _serverApis[id] != api) {
          rethrow;
        }
        final current = store.connections.singleWhere((row) => row.id == id);
        await store.save(current, secrets: authenticated);
        api.token = candidate.token;
        api.authenticationFailed = false;
      } finally {
        candidate.close();
      }
    }
  }

  MediaServerApi? serverApi(String id) => _serverApis[id];
  Future<bool> refreshServerWork(String id, int workId) async {
    if (catalogWritesSuspended) return false;
    final store = await getFilmCatalogStore();
    if (await store.serverWorkItem(id, workId) == null) return false;
    await mountMediaConnection(id);
    final library = _serverLibraries[id];
    if (library == null) throw const FilmCatalogException('sourceUnavailable');
    await library.refreshWork(workId);
    return true;
  }

  final _nativeMounting = <String, Future<void>>{};
  final _nativeConnectingSources = <String, NativeStorageSource>{};
  List<MediaConnection> get mediaConnections =>
      _mediaConnectionsValue?.connections ?? const [];
  NativeStorageSource? nativeSource(String id) => _nativeSources[id];
  Future<void> mountMediaConnectionIfConfigured(String id) async {
    await getMediaConnections();
    if (mediaConnections.any((row) => row.id == id)) {
      await mountMediaConnection(id);
    } else if (!id.startsWith('local:') && mountedService(id) == null) {
      await mountProfile(id);
    }
  }

  Future<MediaConnectionStore> getMediaConnections() =>
      _mediaConnections ??= () async {
        final store = MediaConnectionStore(
          File(
            p.join(
              p.dirname(_configStore.configFilePath),
              'media_sources.json',
            ),
          ),
          coordinate: _configStore.coordinateCliConfig,
        );
        await store.load();
        _mediaConnectionsValue = store;
        if (!_disposed) notifyListeners();
        return store;
      }();
  MediaSourceKind mediaSourceKind(String id) => id.startsWith('local:')
      ? MediaSourceKind.local
      : mediaConnections.where((row) => row.id == id).firstOrNull?.kind ??
            MediaSourceKind.webdav;
  MediaDirectorySource directorySource(String id) {
    if (_nativeSources[id] case final source?) return source;
    if (_serverSources[id] case final source?) return source;
    final root = localRoots
        .where((r) => r.sourceId == id && r.enabled)
        .firstOrNull;
    if (root != null) return localMediaSource(root);
    if (mountedService(id) case final service?) {
      return WebDavMediaSourceAdapter(service);
    }
    throw const FilmCatalogException('sourceUnavailable');
  }

  Future<void> mountMediaConnection(String id) => _nativeMounting.putIfAbsent(
    id,
    () =>
        () async {
          final store = await getMediaConnections();
          final config = store.connections
              .where((row) => row.id == id)
              .firstOrNull;
          if (config == null || !config.enabled) {
            throw const FilmCatalogException('sourceUnavailable');
          }
          final secrets = await store.secrets(id);
          if (config.kind.isMediaServer) {
            if (_serverApis.containsKey(id)) return;
            final api = mediaServerApi(config, credentials: secrets);
            try {
              if (api.token == null) {
                final authenticated = await api.authenticate(
                  secrets['password'] as String? ?? '',
                );
                if (!store.connections.contains(config)) {
                  api.close();
                  throw const FilmCatalogException('sourceUnavailable');
                }
                await store.save(config, secrets: authenticated);
              } else {
                try {
                  await api.verify();
                } on FilmCatalogException catch (error) {
                  final password = secrets['password'] as String?;
                  if (error.code != 'serverAuthenticationFailed' ||
                      password == null) {
                    rethrow;
                  }
                  final identity = api.accountIdentity;
                  final authenticated = await api.authenticate(password);
                  if (identity != api.accountIdentity ||
                      !store.connections.contains(config)) {
                    rethrow;
                  }
                  await store.save(config, secrets: authenticated);
                }
              }
              if (_disposed) {
                api.close();
                return;
              }
              if (!store.connections.contains(config)) {
                api.close();
                throw const FilmCatalogException('sourceUnavailable');
              }
              final catalog = await getFilmCatalogStore();
              await catalog.rememberServerIdentity(
                id,
                '${api.serverId!}:${api.userId!}',
              );
              final source = await MediaServerSource.open(catalog, api);
              if (_disposed || !store.connections.contains(config)) {
                await source.close();
                api.close();
                if (!_disposed) {
                  throw const FilmCatalogException('sourceUnavailable');
                }
                return;
              }
              _serverApis[id] = api;
              _serverSources[id] = source;
              _serverLibraries[id] = MediaServerLibrary(
                catalog,
                api,
                canPublish: () =>
                    !catalogWritesSuspended && _downloadPreparation == 0,
                playbackActive: () => anyPlaybackActive(),
              );
              _serverSync[id] = MediaServerSync(
                catalog,
                source,
                onErrorChanged: () {
                  if (!_disposed) notifyListeners();
                },
                onUserData: (item) async {
                  if (catalogWritesSuspended) return;
                  await initializeFilmPlayback();
                  final userData = item['UserData'] as Map? ?? {};
                  final position =
                      ((userData['PlaybackPositionTicks'] as num? ?? 0) / 10000)
                          .round();
                  final watched = userData['Played'] == true;
                  final duration = ((item['RunTimeTicks'] as num? ?? 0) / 10000)
                      .round();
                  final versions = await catalog.serverResources(
                    id,
                    itemId: item['Id'] as String,
                  );
                  for (final row in versions) {
                    final resource = await catalog.resourceAt(
                      id,
                      row['relative_path'] as String,
                    );
                    if (resource == null) continue;
                    final target = PlaybackProgressService.logicalTarget(
                      id,
                      resource.path,
                    );
                    final previous = await _filmProgressService!.getProgress(
                      target,
                      profileId: id,
                    );
                    if (watched || position <= 0) {
                      if (previous != null) {
                        await _filmProgressService!.deleteProgress(
                          target,
                          profileId: id,
                        );
                      }
                    } else if (previous?.positionMs != position ||
                        previous?.durationMs != duration) {
                      await _filmProgressService!.saveProgress(
                        url: target,
                        profileId: id,
                        positionMs: position,
                        durationMs: duration > 0 ? duration : null,
                      );
                      await _filmMediaLibraryStore?.recordRemoteContinue(
                        resource.playbackItem,
                      );
                    }
                  }
                },
              );
              _progressService.registerSessionOrigin(id, source.bridge.baseUrl);
              _filmProgressService?.registerSessionOrigin(
                id,
                source.bridge.baseUrl,
              );
              notifyListeners();
            } catch (_) {
              api.close();
              rethrow;
            }
            return;
          }
          if (_nativeSources.containsKey(id)) return;
          if (_disposed || _closing) return;
          if (!store.connections.contains(config)) {
            throw const FilmCatalogException('sourceUnavailable');
          }
          final source = await NativeStorageSource.open(
            config,
            secrets['password'] as String? ?? '',
          );
          if (_disposed || _closing) {
            await source.close();
            return;
          }
          _nativeConnectingSources[id] = source;
          try {
            await source.fetchDirectory('', forceRefresh: true);
            if (_disposed || _closing || !store.connections.contains(config)) {
              await source.close();
              if (!_disposed && !_closing) {
                throw const FilmCatalogException('sourceUnavailable');
              }
              return;
            }
            _nativeSources[id] = source;
            _progressService.registerSessionOrigin(id, source.bridge.baseUrl);
            _filmProgressService?.registerSessionOrigin(
              id,
              source.bridge.baseUrl,
            );
            notifyListeners();
          } catch (_) {
            await source.close();
            rethrow;
          } finally {
            _nativeConnectingSources.remove(id);
          }
        }().whenComplete(() {
          _nativeMounting.remove(id);
        }),
  );
  Future<void> saveMediaConnection(
    MediaConnection config, {
    Map<String, dynamic>? secrets,
    bool syncAfterSave = false,
  }) async {
    final store = await getMediaConnections();
    final previous = store.connections
        .where((row) => row.id == config.id)
        .firstOrNull;
    if (config.kind.isMediaServer &&
        previous != null &&
        previous.enabled == config.enabled &&
        previous.url == config.url &&
        previous.username == config.username &&
        secrets == null) {
      await store.save(config);
      await (await getFilmCatalogStore()).setServerLibraryMode(config);
      if (!_disposed) notifyListeners();
      return;
    }
    if ((_nativeSources.containsKey(config.id) ||
            _serverSources.containsKey(config.id)) &&
        await anyPlaybackActive()) {
      throw const FilmCatalogException('sourcePlaybackActive');
    }
    final oldSecrets =
        config.kind.isMediaServer && previous != null && secrets != null
        ? await store.secrets(config.id)
        : null;
    final replaces =
        oldSecrets != null &&
        (oldSecrets['userId'] != secrets!['userId'] ||
            oldSecrets['serverId'] != secrets['serverId']);
    final saved = replaces
        ? MediaConnection.fromJson({
            ...config.toJson(),
            'id': MediaConnection.newId(config.kind),
          })
        : config;
    if (replaces) {
      // 先隔离旧账号的目录，避免编辑后的首轮请求失败时仍可见。
      await (await getFilmCatalogStore()).setServerEnabled(config.id, false);
    }
    try {
      await store.save(
        saved,
        secrets: secrets,
        replaces: replaces ? config.id : null,
      );
    } on Exception {
      if (replaces && store.connections.contains(previous)) {
        await (await getFilmCatalogStore()).setServerEnabled(
          config.id,
          previous!.enabled,
        );
      }
      rethrow;
    }
    await _closeMediaConnection(config.id);
    if (config.kind.isMediaServer) {
      final catalog = await getFilmCatalogStore();
      if (replaces) {
        await catalog.removeServerData(config.id, preservePending: true);
      }
      await catalog.setServerLibraryMode(saved);
      await catalog.setServerEnabled(saved.id, saved.enabled);
      if (saved.enabled && syncAfterSave) {
        await mountMediaConnection(saved.id);
        unawaited(
          refreshMediaServer(saved.id).onError<FilmCatalogException>((_, _) {}),
        );
      }
    }
    if (!_disposed) notifyListeners();
  }

  Future<void> _closeMediaConnection(String id) async {
    _nativeConnectingSources[id]?.reader.cancelCurrent();
    _serverApis.remove(id)?.close();
    final library = _serverLibraries.remove(id);
    final sync = _serverSync.remove(id);
    final source = _serverSources.remove(id);
    _serverMetadataAt.remove(id);
    _serverRefreshErrors.remove(id);
    await _nativeSources.remove(id)?.close();
    await library?.close();
    await sync?.close();
    await source?.close();
  }

  Future<void> removeMediaConnection(String id) async {
    if ((_nativeSources.containsKey(id) || _serverSources.containsKey(id)) &&
        await anyPlaybackActive()) {
      throw const FilmCatalogException('sourcePlaybackActive');
    }
    final connections = await getMediaConnections();
    final server = connections.connections.any(
      (row) => row.id == id && row.kind.isMediaServer,
    );
    await connections.remove(id);
    await _closeMediaConnection(id);
    if (server) await (await getFilmCatalogStore()).removeServerData(id);
    if (!_disposed) notifyListeners();
  }

  void startFilmScanSchedule() {
    startupReady.addListener(_startFilmSchedule);
    _startFilmSchedule();
  }

  void _startFilmSchedule() {
    if (!startupReady.value || _disposed || _closing) return;
    unawaited(
      getFilmCatalog().then((catalog) {
        if (_disposed || _closing) return;
        (_filmScanScheduler ??= FilmScanScheduler(
          store: catalog.store,
          isBusy: () => anyPlaybackActive(catalog: catalog),
          scan: (roots) => _scanBackgroundFilmRoots(catalog, roots),
        )).start();
      }),
    );
  }

  Future<FilmScanRequestResult> scanFilmLibraryFromTray() async {
    final scheduler = _filmScanScheduler;
    if (scheduler == null || _closing || _disposed) {
      return FilmScanRequestResult.unavailable;
    }
    try {
      return await scheduler.scanNow();
    } on DatabaseException catch (error) {
      debugPrint('Cannot read scheduled film roots: ${error.runtimeType}');
      return FilmScanRequestResult.unavailable;
    }
  }

  Future<FilmScanRequestResult> _scanBackgroundFilmRoots(
    FilmCatalogController catalog,
    List<FilmCatalogRoot> roots,
  ) async {
    var outcome = FilmScanRequestResult.noEligibleRoots;
    final ok = await catalog.run(() async {
      final available = await _availableBackgroundFilmRoots(catalog, roots);
      if (available.isEmpty) return;
      for (final sourceId in {
        for (final root in available)
          if (root.sourceKind.isNativeStorage) root.sourceId,
      }) {
        if (_closing || _disposed) {
          outcome = FilmScanRequestResult.unavailable;
          return;
        }
        await mountMediaConnection(sourceId);
      }
      if (await anyPlaybackActive(catalog: catalog)) {
        outcome = FilmScanRequestResult.busy;
      } else if (_closing || _disposed) {
        outcome = FilmScanRequestResult.unavailable;
      } else {
        await catalog.scanRoots(available);
        outcome = switch (catalog.scanError) {
          null => FilmScanRequestResult.ran,
          'scanBusy' || 'fastTaskPending' => FilmScanRequestResult.busy,
          _ => FilmScanRequestResult.unavailable,
        };
      }
    });
    return ok ? outcome : FilmScanRequestResult.unavailable;
  }

  Future<List<FilmCatalogRoot>> trayFastScanRoots(
    FilmCatalogController catalog,
  ) async {
    final scheduler = _filmScanScheduler;
    if (scheduler == null || _closing || _disposed) return const [];
    final roots = await scheduler.enabledRoots();
    return _availableBackgroundFilmRoots(
      catalog,
      roots.where((root) => !root.sourceKind.isMediaServer),
    );
  }

  Future<List<FilmCatalogRoot>> _availableBackgroundFilmRoots(
    FilmCatalogController catalog,
    Iterable<FilmCatalogRoot> roots,
  ) async {
    final available = <FilmCatalogRoot>[];
    for (final root in roots) {
      final enabled = switch (root.sourceKind) {
        final kind when kind.isNativeStorage || kind.isMediaServer =>
          mediaConnections.any(
            (connection) =>
                connection.id == root.sourceId && connection.enabled,
          ),
        MediaSourceKind.local => localRoots.any(
          (local) => local.sourceId == root.sourceId && local.enabled,
        ),
        _ => _configStore.current.mountedProfileIds.contains(root.sourceId),
      };
      if (enabled && !await catalog.store.fastOwnsRoot(root.id)) {
        available.add(root);
      }
    }
    return available;
  }

  Future<bool> anyPlaybackActive({
    FilmCatalogController? catalog,
    bool ignoreFullSpeed = false,
  }) async =>
      (!ignoreFullSpeed && fullSpeedExclusive.value) ||
      (catalog?.standardTasksActive ?? false) ||
      _downloadPreparation > 0 ||
      catalogWritesSuspended ||
      (catalog?.busy ?? false) ||
      (catalog?.scraping ?? false) ||
      await _hasRunningPlayback() ||
      await _playerService.anyPlayerRunning() ||
      (await _filmPlayerService?.anyPlayerRunning() ?? false) ||
      await _localDiscPlaybackService.anyPlayerRunning() ||
      (await _filmLocalDiscPlaybackService?.anyPlayerRunning() ?? false) ||
      (await _isoPlaybackService?.hasActivePlayback() ?? false) ||
      (await _filmIsoPlaybackService?.hasActivePlayback() ?? false);
  Future<FilmCatalogController>? _filmCatalog;
  FilmCatalogController? _filmCatalogValue;
  bool _disposed = false;
  bool _closing = false;
  Future<void>? _filmImportFinished;
  Future<void>? _closePreparation;

  Future<bool> updateBlocked() => anyPlaybackActive(catalog: _filmCatalogValue);

  /// 更新关闭先等待播放器结束后的进度写入，不主动结束播放器。
  Future<bool> prepareForUpdate() async {
    if (await updateBlocked()) return false;
    await _playerService.stopImplicitPlaybackControl();
    await _filmPlayerService?.stopImplicitPlaybackControl();
    await _playerService.finishStoppedSessions();
    await _filmPlayerService?.finishStoppedSessions();
    await _audioPlayerService?.finishStoppedSessions();
    await prepareForClose();
    return true;
  }

  Future<void> prepareForClose() => _closePreparation ??= _prepareForClose()
      .catchError((Object error, StackTrace stack) {
        _closing = false;
        _closePreparation = null;
        Error.throwWithStackTrace(error, stack);
      });

  String _closeStage = 'player window';

  Future<void> prepareForWindowClose() => prepareForClose().timeout(
    const Duration(seconds: 5),
    onTimeout: () {
      debugPrint('Window close preparation timed out at $_closeStage');
    },
  );

  Future<void> _prepareForClose() async {
    _closing = true;
    _closeStage = 'player window';
    await windowCoordinator?.prepareForClose();
    _closeStage = 'catalog task';
    await _filmCatalogValue?.pauseFastTask();
    if (_videoCacheDownloadListener case final listener?) {
      videoCache?.changes.removeListener(listener);
      _videoCacheDownloadListener = null;
    }
    _closeStage = 'video cache';
    _downloadPlaybackTimer?.cancel();
    await _downloadPlaybackIdle?.future;
    if (_videoCache != null) await (await _videoCache!).close();
    _closeStage = 'catalog import';
    catalogWritesSuspended = true;
    await _filmImportFinished;
    _filmScanScheduler?.stop();
    _closeStage = 'playlist control';
    await _playerService.stopImplicitPlaybackControl();
    await _filmPlayerService?.stopImplicitPlaybackControl();
    _filmCatalogValue?.cancel();
    _filmCatalogValue?.mediaProbe?.stop();
    // 先解除服务器请求等待，再等待扫描提交取消状态。
    for (final api in _serverApis.values) {
      api.close();
    }
    for (final source in _nativeConnectingSources.values.toList()) {
      source.reader.cancelCurrent();
    }
    _closeStage = 'catalog scan';
    await _filmScanScheduler?.close();
    if (_filmCatalog != null) {
      await (await _filmCatalog!).withWritesSuspended(() async {});
    }
    _closeStage = 'media sources';
    await _finishPendingNativeMounts();
    for (final library in _serverLibraries.values) {
      await library.close();
    }
    for (final sync in _serverSync.values) {
      await sync.close();
    }
    for (final source in _nativeSources.values) {
      await source.close();
    }
    for (final source in _serverSources.values) {
      await source.close();
    }
  }

  Future<void> _finishPendingNativeMounts() => Future.wait([
    for (final mounting in _nativeMounting.values.toList())
      () async {
        try {
          await mounting;
        } on FilmCatalogException {
          // 挂载调用方接收连接错误，退出继续释放其他来源。
        }
      }(),
  ]);

  Future<void> _applyServerCatalogConfiguration(FilmCatalogStore store) async {
    final connections = await getMediaConnections();
    final servers = connections.connections
        .where((row) => row.kind.isMediaServer)
        .toList();
    await store.reconcileServerSources(servers.map((row) => row.id).toSet());
    for (final server in servers) {
      final identity = await connections.secrets(server.id);
      if (identity['serverId'] is String && identity['userId'] is String) {
        final current = '${identity['serverId']}:${identity['userId']}';
        final previous = await store.preference('server_identity:${server.id}');
        if (previous != null && previous != current) {
          await store.removeServerData(server.id, preservePending: true);
        }
        await store.rememberServerIdentity(server.id, current);
      }
      await store.setServerLibraryMode(server);
      await store.setServerEnabled(server.id, server.enabled);
    }
  }

  Future<FilmCatalogController> getFilmCatalog() => _filmCatalog ??= () async {
    await getMediaConnections();
    await initializeFilmPlayback();
    final cache = await AppPaths.cacheDirectory();
    final store = await getFilmCatalogStore();
    await _applyServerCatalogConfiguration(store);
    final tmdb = TmdbMetadataService();
    final discovery = FilmRelationDiscovery(
      store: store,
      providers: [
        BangumiFilmRelationProvider.managed(
          Directory(p.join(cache.path, 'bangumi_relationships')),
        ),
        WikidataFilmRelationProvider(
          version: const String.fromEnvironment(
            'STREAMPATH_VERSION',
            defaultValue: '1.0.0-dev',
          ),
        ),
      ],
      isBusy: () => anyPlaybackActive(catalog: _filmCatalogValue),
      activeSources: () => {
        ...configStore.current.mountedProfileIds,
        for (final root in localRoots)
          if (root.enabled) root.sourceId,
        for (final connection in mediaConnections)
          if (connection.enabled) connection.id,
      },
    );
    final controller = FilmCatalogController(
      store: store,
      tmdb: tmdb,
      ownedRelationDiscovery: discovery,
      images: FilmCatalogImageCache(
        Directory(p.join(cache.path, 'film_artwork')),
        tmdb,
        managedArtworkDirectory: Directory(
          p.join((await AppPaths.libraryDirectory()).path, 'imported_artwork'),
        ),
        readReference: (ref, maxBytes) async {
          if (ref.origin == 'asset') {
            if (!RegExp(
              r'^imported_artwork/[a-f0-9]{64}\.bin$',
            ).hasMatch(ref.path)) {
              throw const FilmCatalogException('invalidImage');
            }
            final file = File(
              p.join((await AppPaths.libraryDirectory()).path, ref.path),
            );
            if (await file.length() > maxBytes) {
              throw const FilmCatalogException('imageTooLarge');
            }
            return file.readAsBytes();
          }
          await mountMediaConnectionIfConfigured(ref.sourceId);
          if (ref.origin == 'server') {
            return _serverApis[ref.sourceId]!.image(
              ref.path,
              ref.type!,
              ref.tag!,
              index: ref.index,
            );
          }
          final source = directorySource(ref.sourceId);
          if (source is NativeStorageSource) {
            return source.readFile(ref.path, maxBytes: maxBytes);
          }
          if (source is LocalMediaSource) {
            final file = File(await source.resolveRelativePath(ref.path));
            if (await file.length() > maxBytes) {
              throw const FilmCatalogException('imageTooLarge');
            }
            return file.readAsBytes();
          }
          final webdav = source as WebDavMediaSourceAdapter;
          return Uint8List.fromList(
            await webdav.service.fetchFileBytes(
              webdav.service.resolveUrl(ref.path),
              maxBytes: maxBytes,
              timeout: const Duration(seconds: 30),
            ),
          );
        },
      ),
      mediaProbe: FilmMediaProbeController(
        store: store,
        sourceFor: _filmSource,
        snapshots: () => [
          ..._playerService.mediaProbeSnapshots,
          ..._filmPlayerService!.mediaProbeSnapshots,
          ..._localDiscPlaybackService.mediaProbeSnapshots,
          ..._filmLocalDiscPlaybackService!.mediaProbeSnapshots,
          ...?_isoPlaybackService?.mediaProbeSnapshots,
          ...?_filmIsoPlaybackService?.mediaProbeSnapshots,
        ],
        relativePathFor: _filmSnapshotPath,
        isPlaying: () async =>
            await _playerService.anyPlayerRunning() ||
            await _filmPlayerService!.anyPlayerRunning() ||
            await _localDiscPlaybackService.anyPlayerRunning() ||
            await _filmLocalDiscPlaybackService!.anyPlayerRunning() ||
            (await _isoPlaybackService?.hasActivePlayback() ?? false) ||
            (await _filmIsoPlaybackService?.hasActivePlayback() ?? false),
      ),
      sourceFor: _filmSource,
      fullSpeedGuard: _withFullSpeedExclusive,
      prepareFastSources: (roots) async {
        for (final root in roots) {
          await mountMediaConnectionIfConfigured(root.sourceId);
        }
      },
      serverRefresh: (root) => refreshMediaServer(root.sourceId),
      mainLibrary: true,
      filesFor: (root) async {
        if (root.sourceKind.isMediaServer) return null;
        final config = mediaConnections
            .where((row) => row.id == root.sourceId)
            .firstOrNull;
        return FilmFileMetadata(
          _filmSource(root),
          root,
          localMode:
              config?.localMetadata ??
              await store.preference('local_metadata:${root.sourceId}') == true,
          canWrite:
              config?.canWrite ??
              (await store.preference('write_back:${root.sourceId}') == true &&
                  await store.preference('read_only:${root.sourceId}') != true),
        );
      },
    );
    _filmCatalogValue = controller;
    await controller.reloadFastTask();
    if (!_disposed) {
      controller.mediaProbe!.start();
      await discovery.start();
    }
    return controller;
  }();

  MediaDirectorySource _filmSource(FilmCatalogRoot root) {
    if (root.sourceKind.isNativeStorage || root.sourceKind.isMediaServer) {
      return directorySource(root.sourceId);
    }
    if (root.sourceKind == MediaSourceKind.local) {
      final local = localRoots
          .where((r) => r.sourceId == root.sourceId && r.enabled)
          .firstOrNull;
      if (local == null) {
        throw const FilmCatalogException('sourceUnavailable');
      }
      return localMediaSource(local);
    }
    final service = mountedService(root.sourceId);
    if (!_configStore.current.mountedProfileIds.contains(root.sourceId) ||
        service == null) {
      throw const FilmCatalogException('sourceUnavailable');
    }
    return WebDavMediaSourceAdapter(service);
  }

  String? _filmSnapshotPath(FilmPlaybackSnapshot snapshot) {
    if (snapshot.resourcePath != null) {
      return validateFilmPath(snapshot.resourcePath!);
    }
    if (snapshot.sourceId.startsWith('local:')) {
      final root = localRoots
          .where((r) => r.sourceId == snapshot.sourceId && r.enabled)
          .firstOrNull;
      if (root == null || !p.isAbsolute(snapshot.target)) return null;
      if (p.equals(root.path, snapshot.target)) return '';
      return p.isWithin(root.path, snapshot.target)
          ? p.relative(snapshot.target, from: root.path).replaceAll('\\', '/')
          : null;
    }
    final service =
        nativeSource(snapshot.sourceId)?.service ??
        serverSource(snapshot.sourceId)?.service ??
        mountedService(snapshot.sourceId);
    final target = Uri.tryParse(snapshot.target);
    if (service == null || target == null) return null;
    final base = Uri.parse(service.baseUrl);
    if (base.scheme != target.scheme ||
        base.host != target.host ||
        base.port != target.port) {
      return null;
    }
    final prefix = base.pathSegments.where((s) => s.isNotEmpty).toList();
    if (target.pathSegments.length < prefix.length) return null;
    for (var i = 0; i < prefix.length; i++) {
      if (prefix[i] != target.pathSegments[i]) return null;
    }
    return target.pathSegments
        .skip(prefix.length)
        .where((s) => s.isNotEmpty)
        .join('/');
  }

  Future<T> withMediaPlaybackPriority<T>(Future<T> Function() operation) =>
      PlaybackStartupTrace.run(() => _withMediaPlaybackPriority(operation));

  Future<T> _withMediaPlaybackPriority<T>(
    Future<T> Function() operation,
  ) async {
    PlaybackStartupTrace.current?.mark('playbackPreparationStart');
    if (fullSpeedExclusive.value) {
      throw const FilmCatalogException('fullSpeedPlaybackBlocked');
    }
    _downloadPreparation++;
    try {
      try {
        await videoCache?.setPlaybackSuspended(true);
      } on VideoCacheException catch (error) {
        onImplicitVideoError?.call(error.message);
      }
      PlaybackStartupTrace.current?.mark('offlineDownloadsSuspended');
      final catalog = _filmCatalog;
      if (catalog == null) {
        PlaybackStartupTrace.current?.mark('playbackPriorityAcquired');
        return await operation();
      }
      final probe = (await catalog).mediaProbe;
      PlaybackStartupTrace.current?.mark('filmCatalogReady');
      Future<T> acquired() {
        PlaybackStartupTrace.current?.mark('playbackPriorityAcquired');
        return operation();
      }

      return await (probe == null
          ? acquired()
          : probe.withPlaybackPriority(acquired));
    } finally {
      _downloadPreparation--;
      unawaited(_updateDownloadPlayback());
    }
  }

  Future<GlobalSearchIndex> getGlobalSearchIndex() =>
      _globalSearchIndex ??= () async {
        final dir = await AppPaths.cacheDirectory();
        return GlobalSearchIndex.open(p.join(dir.path, 'global_search.db'));
      }();
  final CacheCleaner? _cacheCleaner;
  final CacheCleaner? _learningDataCleaner;
  final IsoPlaybackService? _isoPlaybackService;
  Future<void>? _filmPlaybackReady;
  PlaybackProgressService? _filmProgressService;
  ExternalPlayerService? _filmPlayerService;
  LocalDiscPlaybackService? _filmLocalDiscPlaybackService;
  IsoPlaybackService? _filmIsoPlaybackService;

  Future<void> initializeFilmPlayback() => _filmPlaybackReady ??= () async {
    final sources = {
      ...localRoots.map((r) => r.sourceId),
      ..._configStore.current.profiles.map((p) => p.profileId),
    };
    final media = <(String, String)>{};
    final isoKeys = <String>{};
    final records = _filmMediaLibraryStore;
    if (records != null) {
      for (final source in sources) {
        for (final record in [
          ...await records.playbackHistory(source, audio: false),
          ...await records.playbackHistory(source, audio: false, iso: true),
        ]) {
          final target = resolveMediaLibraryTarget(
            record.item,
            allowLogicalPath: true,
          );
          if (target != null) {
            media.add((source, target));
            if (record.item.kind == MediaLibraryKind.iso &&
                record.item.sourceKind == MediaSourceKind.webdav) {
              isoKeys.add(
                IsoPlaybackService.libraryKey(
                  profileId: source,
                  resolvedUrl: target,
                ),
              );
              isoKeys.add(
                IsoPlaybackService.libraryKey(
                  profileId: source,
                  resolvedUrl: target,
                  playbackMode: record.item.playbackMode,
                ),
              );
            }
          }
        }
      }
    }
    final progress = await _progressService.forFilmLibrary(media);
    for (final source in _nativeSources.values) {
      progress.registerSessionOrigin(source.config.id, source.bridge.baseUrl);
    }
    for (final source in _serverSources.values) {
      progress.registerSessionOrigin(
        source.api.config.id,
        source.bridge.baseUrl,
      );
    }
    final player = _playerService.forFilmLibrary(
      progress,
      Directory(
        p.join(
          _filmPlaybackHistoryStore.directory.path,
          'film_mpv_watch_later',
        ),
      ),
    );
    final localDisc = _localDiscPlaybackService.forFilmLibrary(
      progress,
      records,
    );
    IsoPlaybackService? iso;
    try {
      if (_isoPlaybackService != null) {
        final histories = await _filmPlaybackHistoryStore.loadAll();
        isoKeys.addAll(histories.map((h) => h.isoKey).whereType<String>());
        iso = await _isoPlaybackService.forFilmLibrary(_configStore, isoKeys);
      }
    } catch (_) {
      localDisc.dispose();
      await progress.close();
      rethrow;
    }
    _filmProgressService = progress;
    _filmPlayerService = player;
    _connectVideoCachePlayback(player);
    if (_filmCatalogStore != null) {
      await importFilmWatchProgress(await _filmCatalogStore!);
    }
    _filmLocalDiscPlaybackService = localDisc;
    _filmIsoPlaybackService = iso;
    try {
      await records?.applyConfig(_configStore.current.mediaLibrary);
    } on Exception catch (error) {
      debugPrint('Film media library limits could not be applied: $error');
    }
    if (_disposed) await _closeFilmPlayback();
  }();

  Future<void> _closeFilmPlayback() async {
    _filmIsoPlaybackService?.dispose();
    _filmLocalDiscPlaybackService?.dispose();
    await _filmProgressService?.close();
  }

  String? resolveMediaLibraryTarget(
    MediaLibraryItem item, {
    bool allowLogicalPath = false,
  }) => _resolveMediaLibraryTarget(item, allowLogicalPath: allowLogicalPath);

  String? _resolveMediaLibraryTarget(
    MediaLibraryItem item, {
    bool allowLogicalPath = false,
    Map<String, Map<String, List<WebDavFile>>>? cachedDirectories,
  }) {
    if (item.kind == MediaLibraryKind.directory ||
        item.kind == MediaLibraryKind.strm) {
      return null;
    }
    if (item.sourceKind.isNativeStorage || item.sourceKind.isMediaServer) {
      final target = PlaybackProgressService.logicalTarget(
        item.sourceId,
        item.targetPath,
      );
      return item.discRootPath == null ? target : '$target/';
    }
    if (item.sourceKind == MediaSourceKind.local) {
      final root = localRoots
          .where((r) => r.sourceId == item.sourceId)
          .firstOrNull;
      if (root == null) return null;
      final path =
          item.kind == MediaLibraryKind.iso &&
              item.parentPath.isEmpty &&
              item.name == root.displayName
          ? ''
          : item.targetPath;
      return localMediaSource(root).lexicalPath(path);
    }
    final profile = _configStore.current.profiles
        .where((p) => p.profileId == item.sourceId)
        .firstOrNull;
    if (profile == null) return null;
    if (item.discRootPath != null) {
      return '${joinUrl(profile.serverUrl, item.discRootPath!).replaceAll(RegExp(r'/+$'), '')}/';
    }
    Iterable<WebDavFile> entries;
    final parent = item.normalizedParentPath;
    if (cachedDirectories != null) {
      // 批量处理期间每个来源只解码一次目录缓存，按父目录查找。
      final directories = cachedDirectories.putIfAbsent(item.sourceId, () {
        final result = <String, List<WebDavFile>>{};
        for (final snapshot in _directoryCache.visitedDirectories(
          item.sourceId,
        )) {
          result
              .putIfAbsent(normalizeLibraryPath(snapshot.path), () => [])
              .addAll(snapshot.entries);
        }
        return result;
      });
      entries = directories[parent] ?? const [];
    } else {
      final file = _directoryCache.visitedFile(item);
      entries = file == null ? const [] : [file];
    }
    final file = entries.where(item.matches).firstOrNull;
    if (file != null) {
      return stripUserInfo(resolveHref(profile.serverUrl, file.href));
    }
    return allowLogicalPath
        ? stripUserInfo(joinUrl(profile.serverUrl, item.targetPath))
        : null;
  }

  late final LocalDiscPlaybackService _localDiscPlaybackService;
  AppLanguage _language;
  late final ExternalPlayerService _playerService;
  late final AudioPlayerService? _audioPlayerService;
  final SubtitleMatcher _subtitleMatcher;
  final WebDavFontMatcher _webDavFontMatcher;
  final AudioCompanionMatcher _audioCompanionMatcher =
      const AudioCompanionMatcher();
  late final OpenListIndexService _openListIndexService;
  late final OpenListIndexUpdateScheduler _openListIndexScheduler;

  /// 播放中动态保护的用户警告（网络带宽持续不足等）；UI 订阅后
  /// 以 SnackBar 展示。
  late final StreamController<String> _cacheWarnings;
  late final StreamController<PlaybackRecoveryEvent> _playbackRecoveryEvents;

  /// 清理不再被播放会话或续播记录引用的 WebDAV 字体与临时字幕。
  Future<void> prunePlaybackArtifacts() async {
    final histories = <PlaybackHistory>[
      ...await _playbackHistoryStore.loadAll(),
      ...await _filmPlaybackHistoryStore.loadAll(),
    ];
    final activeFontKeys = <String>{};
    final activeSessions = <String>{};
    for (final history in histories) {
      if (history.kind != PlaybackHistoryKind.video) continue;
      final sourceId = history.sourceId;
      if (sourceId == null || sourceId.isEmpty) continue;
      activeFontKeys.add(
        WebDavFontCache.sessionKey(sourceId, history.sessionId),
      );
      activeSessions.add(history.sessionId);
    }
    for (final library in [
      _mediaLibraryStore,
      _filmMediaLibraryStore,
    ].whereType<MediaLibraryStore>()) {
      for (final profile in _configStore.current.profiles) {
        final records = await library.playbackHistory(
          profile.profileId,
          audio: false,
        );
        for (final record in records) {
          if (record.continueDismissed || !record.item.kind.isVideoLane) {
            continue;
          }
          final sessionId = record.playbackSessionId;
          if (sessionId == null) continue;
          activeFontKeys.add(
            WebDavFontCache.sessionKey(record.item.sourceId, sessionId),
          );
          activeSessions.add(sessionId);
        }
      }
    }
    await _playerService.pruneWebDavFontCache(
      () async => activeFontKeys,
      preservedPaths: {
        for (final file in videoCache?.files.values ?? const <VideoCacheFile>[])
          p.join(file.data['root'] as String, 'StreamPathCache'),
      },
    );
    await _playerService.pruneWebDavSubtitleCache(() async => activeSessions);
  }

  void schedulePlaybackArtifactPrune() {
    unawaited(
      prunePlaybackArtifacts().catchError((Object error) {
        debugPrint('Playback artifact prune failed: $error');
      }),
    );
  }

  /// 播放中动态保护警告流（如「网络带宽不足以流畅播放」）。
  Stream<String> get cacheWarnings => _cacheWarnings.stream;

  /// MPV 播放失败自动恢复状态（准备、重新启动或失败）。
  Stream<PlaybackRecoveryEvent> get playbackRecoveryEvents =>
      _playbackRecoveryEvents.stream;

  WebDAVService? _webDavService;
  // null 表示普通页面；详情页保存滚动顶栏的显现进度。
  final ValueNotifier<double?> filmDetailChrome = ValueNotifier(null);
  final ValueNotifier<bool> filmLibraryActive = ValueNotifier(true);
  final ValueNotifier<bool> startupReady = ValueNotifier(false);
  final Map<String, WebDAVService> _mountedServices = {};
  final Map<String, String> _mountErrors = {};
  String? _username;
  String? _password;

  // ── 对外访问 ─────────────────────────────────────────────────

  /// 当前 WebDAV 服务；未连接时为 null。
  WebDAVService? get webDavService => _webDavService;
  WebDAVService? mountedService(String profileId) =>
      _mountedServices[profileId];
  String? mountError(String profileId) => _mountErrors[profileId];
  bool isProfileConnected(String profileId) =>
      _mountedServices.containsKey(profileId);

  /// 已连接的用户名（显示用）。
  String? get username => _username;

  /// 已连接的密码（供外部播放器认证注入，仅内存持有）。
  String? get password => _password;

  @override
  void dispose() {
    if (_videoCacheDownloadListener case final listener?) {
      videoCache?.changes.removeListener(listener);
      _videoCacheDownloadListener = null;
    }
    videoCacheReady.dispose();
    _downloadPlaybackTimer?.cancel();
    if (!_closing && _videoCache != null) {
      unawaited(_videoCache!.then((s) => s.close()));
    }
    _disposed = true;
    startupReady.removeListener(_startFilmSchedule);
    _filmScanScheduler?.stop();
    for (final source in _nativeConnectingSources.values.toList()) {
      source.reader.cancelCurrent();
    }
    if (_mediaConnections != null) {
      unawaited(() async {
        await _finishPendingNativeMounts();
        for (final source in _nativeSources.values) {
          await source.close();
        }
        for (final library in _serverLibraries.values) {
          await library.close();
        }
        for (final sync in _serverSync.values) {
          await sync.close();
        }
        for (final source in _serverSources.values) {
          await source.close();
        }
        for (final api in _serverApis.values) {
          api.close();
        }
        await (await _mediaConnections!).close();
      }());
    }
    unawaited(_playerService.stopImplicitPlaybackControl());
    unawaited(_filmPlayerService?.stopImplicitPlaybackControl());
    _filmCatalogValue?.mediaProbe?.stop();
    if (_filmCatalog != null) {
      unawaited(
        _filmCatalog!.then((controller) async {
          await _filmScanScheduler?.close();
          await controller.close();
        }),
      );
    }
    if (_filmCatalog == null && _filmCatalogStore != null) {
      unawaited(_filmCatalogStore!.then((s) => s.close()));
    }
    searchSourceStatuses.dispose();
    filmDetailChrome.dispose();
    filmLibraryActive.dispose();
    unawaited(() async {
      await _filmCatalogValue?.pauseFastTask();
      fullSpeedExclusive.dispose();
    }());
    startupReady.dispose();
    _isoPlaybackService?.dispose();
    unawaited(_closeFilmPlayback());
    _localDiscPlaybackService.dispose();
    _openListIndexScheduler.dispose();
    _cacheWarnings.close();
    _playbackRecoveryEvents.close();
    super.dispose();
  }

  StreamPathConfigStore get configStore => _configStore;
  CachePolicyConfigStore? get cachePolicyConfigStore => _cachePolicyConfigStore;
  CacheIntelligenceConfigStore? get cacheIntelligenceConfigStore =>
      _cacheIntelligenceConfigStore;
  CacheExpirationConfigStore? get cacheExpirationConfigStore =>
      _cacheExpirationConfigStore;
  PlaybackHistoryStore get playbackHistoryStore => _playbackHistoryStore;
  PlaybackHistoryStore get filmPlaybackHistoryStore =>
      _filmPlaybackHistoryStore;
  PlaybackProgressService get progressService => _progressService;
  PlaybackProgressService get filmProgressService => _filmProgressService!;
  ExternalPlayerService get filmPlayerService => _filmPlayerService!;
  LocalDiscPlaybackService get filmLocalDiscPlaybackService =>
      _filmLocalDiscPlaybackService!;
  IsoPlaybackService? get filmIsoPlaybackService => _filmIsoPlaybackService;
  AudioPlaybackHistoryStore? get audioPlaybackHistoryStore =>
      _audioPlaybackHistoryStore;
  PlaybackProgressService? get audioProgressService => _audioProgressService;
  MediaLibraryStore? get mediaLibraryStore => _mediaLibraryStore;
  MediaLibraryStore? get filmMediaLibraryStore => _filmMediaLibraryStore;

  Future<void> applyMediaLibraryConfig(MediaLibraryConfig previous) async {
    final config = _configStore.current.mediaLibrary;
    try {
      await _mediaLibraryStore?.applyConfig(config);
      final film = _filmMediaLibraryStore;
      if (film != null &&
          (_filmPlaybackReady != null ||
              previous.maxRecentPlaybackPerLane !=
                  config.maxRecentPlaybackPerLane)) {
        await initializeFilmPlayback();
        await film.applyConfig(config);
      }
      if (previous.maxFavoritesPerSource != config.maxFavoritesPerSource) {
        await (await getFilmCatalogStore()).applyFavoritesLimit(
          config.maxFavoritesPerSource,
        );
      }
    } finally {
      if (!_disposed) notifyListeners();
    }
  }

  DirectoryCache get directoryCache => _directoryCache;
  String? get mediaSourceId => _webDavService?.sourceId;
  ExternalPlayerService get playerService => _playerService;
  AudioPlayerService? get audioPlayerService => _audioPlayerService;
  IsoPlaybackService? get isoPlaybackService => _isoPlaybackService;
  LocalDiscPlaybackService get localDiscPlaybackService =>
      _localDiscPlaybackService;
  SubtitleMatcher get subtitleMatcher => _subtitleMatcher;
  WebDavFontMatcher get webDavFontMatcher => _webDavFontMatcher;
  AudioCompanionMatcher get audioCompanionMatcher => _audioCompanionMatcher;
  bool get canClearCache => _cacheCleaner != null;
  bool get canClearLearningData => _learningDataCleaner != null;
  AppLanguage get language => _language;
  List<LocalRootConfig> get localRoots => _configStore.current.localRoots;

  LocalMediaSource localMediaSource(LocalRootConfig root) =>
      LocalMediaSource(root);

  /// 添加或编辑本地根目录；相同最终路径会复用既有 rootId。
  Future<LocalRootConfig> saveLocalRoot({
    required String path,
    String? displayName,
    String? rootId,
    bool enabled = true,
  }) async {
    final candidate = await LocalRootConfig.fromDirectory(
      path: path,
      displayName: displayName,
      rootId: rootId,
      enabled: enabled,
    );
    final current = await _configStore.load();
    final duplicate = current.localRoots
        .where(
          (root) =>
              root.rootId != rootId &&
              root.path.toLowerCase() == candidate.path.toLowerCase(),
        )
        .firstOrNull;
    final resolved = duplicate == null
        ? candidate
        : LocalRootConfig(
            rootId: duplicate.rootId,
            displayName: candidate.displayName,
            path: candidate.path,
            enabled: enabled,
          );
    await _configStore.save(current.upsertLocalRoot(resolved));
    notifyListeners();
    return resolved;
  }

  Future<void> removeLocalRoot(String rootId) async {
    final current = await _configStore.load();
    await _configStore.save(current.removeLocalRoot(rootId));
    await navigationLocations.forget('local:$rootId');
    if (_globalSearchIndex != null) {
      await (await _globalSearchIndex!).removeSource('local:$rootId');
    }
    notifyListeners();
  }

  Future<void> setLocalRootEnabled(String rootId, bool enabled) async {
    final current = await _configStore.load();
    final root = current.localRoots
        .where((item) => item.rootId == rootId)
        .firstOrNull;
    if (root == null || root.enabled == enabled) return;
    await _configStore.save(
      current.upsertLocalRoot(root.copyWith(enabled: enabled)),
    );
    notifyListeners();
  }

  /// 配置完成持久化后更新当前界面语言。
  void applyLanguage(AppLanguage language) {
    if (_language == language) return;
    _language = language;
    notifyListeners();
  }

  void refreshCliConfig() {
    _language = _configStore.current.language;
    refreshOpenListIndexSchedule();
    notifyListeners();
  }

  Future<List<OpenListIndexEntry>> searchOpenListIndex(String query) {
    final profile = _configStore.current.activeProfile;
    if (profile == null) return Future.value(const []);
    return _openListIndexService.search(profile: profile, query: query);
  }

  Future<List<OpenListIndexEntry>> searchOpenListIndexForProfile(
    ServerProfile profile,
    String query,
  ) => _openListIndexService.search(profile: profile, query: query);

  Future<void> setSidebarMode(SidebarDisplayMode mode) async {
    final current = _configStore.current;
    if (current.appearance.sidebarMode == mode) return;
    await _configStore.save(
      current.copyWithGlobalSettings(
        player: current.toPlayerConfig(),
        appearance: current.appearance.copyWith(sidebarMode: mode),
        mediaLibrary: current.mediaLibrary,
      ),
    );
    notifyListeners();
  }

  Future<void> setSidebarCompact(bool compact) async {
    final current = _configStore.current;
    if (current.appearance.sidebarCompact == compact) return;
    await _configStore.save(
      current.copyWithGlobalSettings(
        player: current.toPlayerConfig(),
        appearance: current.appearance.copyWith(sidebarCompact: compact),
        mediaLibrary: current.mediaLibrary,
      ),
    );
    notifyListeners();
  }

  Future<void> applyDirectoryMemoryMode() => navigationLocations.setMode(
    _configStore.current.appearance.directoryMemoryMode,
  );

  Future<OpenListIndexUpdateResult> updateOpenListIndex({
    ServerProfile? profile,
  }) {
    final target = profile ?? _configStore.current.activeProfile;
    if (target == null) {
      return Future.value(
        const OpenListIndexUpdateResult(accepted: false, message: '请先保存服务器档案'),
      );
    }
    return _openListIndexService.updateIndex(target);
  }

  Future<OpenListIndexProgress> getOpenListIndexProgress({
    ServerProfile? profile,
  }) {
    final target = profile ?? _configStore.current.activeProfile;
    if (target == null) {
      return Future.error(const FormatException('请先保存服务器档案'));
    }
    return _openListIndexService.getIndexProgress(target);
  }

  Future<OpenListCapabilities> getOpenListCapabilities({
    ServerProfile? profile,
  }) {
    final target = profile ?? _configStore.current.activeProfile;
    if (target == null) {
      return Future.value(OpenListCapabilities.unknown());
    }
    return _openListIndexService.getCapabilities(target);
  }

  void refreshOpenListIndexSchedule() {
    _openListIndexScheduler.configure(_configStore.current.activeProfile);
  }

  DiagnosticService createDiagnosticService() => DiagnosticService(
    configStore: _configStore,
    progressService: _progressService,
    audioProgressService: _audioProgressService,
    directoryCache: _directoryCache,
    playerService: _playerService,
    webDavService: _webDavService,
  );

  /// 播放器全部停止时，为视频和音频 SQLite 创建一致性备份并重建索引。
  Future<List<DatabaseMaintenanceResult>>
  repairDatabasesNonDestructive() async {
    if (await _hasRunningPlayback()) {
      throw const CacheCleanupBlockedException('请先关闭正在运行的播放器，再维护数据库');
    }
    final results = <DatabaseMaintenanceResult>[
      await _progressService.repairNonDestructive(),
    ];
    final audio = _audioProgressService;
    if (audio != null) results.add(await audio.repairNonDestructive());
    return results;
  }

  /// 清空缓存前确认没有播放器进程仍在使用会话文件。
  Future<CacheCleanupResult> clearCache({
    CacheCleanupScope scope = CacheCleanupScope.all,
  }) async {
    final cleaner = _cacheCleaner;
    if (cleaner == null) {
      throw const CacheCleanupException('缓存清理服务尚未初始化');
    }
    if (await _hasRunningPlayback()) {
      throw const CacheCleanupBlockedException('请先关闭正在运行的播放器，再清理缓存');
    }
    if (await _isoPlaybackService?.hasActivePlayback() ?? false) {
      throw const CacheCleanupBlockedException('请先关闭正在运行的 ISO 播放器，再清理缓存');
    }
    final clearProgress =
        scope == CacheCleanupScope.all || scope == CacheCleanupScope.playback;
    if (clearProgress) await initializeFilmPlayback();
    if (await _filmIsoPlaybackService?.hasActivePlayback() ?? false) {
      throw const CacheCleanupBlockedException('请先关闭正在运行的 ISO 播放器，再清理缓存');
    }
    await _releaseStoppedPlaybackSessions();
    if (clearProgress) {
      await _clearUnreferencedProgress(_progressService, _mediaLibraryStore);
      if (_audioProgressService case final audio?) {
        await _clearUnreferencedProgress(
          audio,
          _mediaLibraryStore,
          audio: true,
        );
      }
      await _clearUnreferencedProgress(
        _filmProgressService!,
        _filmMediaLibraryStore,
      );
    }
    if ((scope == CacheCleanupScope.all ||
            scope == CacheCleanupScope.metadata) &&
        _filmCatalog != null) {
      try {
        final catalog = await _filmCatalog!;
        await catalog.images.clear();
        await catalog.store.clearProbeMetadata();
      } on FilmCatalogException catch (error) {
        throw CacheCleanupException(filmCatalogErrorText(error.code), error);
      }
    }
    final result = await cleaner.clear(scope: scope);
    if (clearProgress) {
      await _filmPlaybackHistoryStore.clear();
      await _isoPlaybackService?.clearLastProgrammes();
      await _filmIsoPlaybackService?.clearLastProgrammes();
      await _mediaLibraryStore?.clearDiscResume();
      await _filmMediaLibraryStore?.clearDiscResume();
    }
    notifyListeners();
    return result;
  }

  Future<void> _clearUnreferencedProgress(
    PlaybackProgressService service,
    MediaLibraryStore? store, {
    bool audio = false,
  }) async {
    final preserved = <(String, String)>{};
    final directories = <String, Map<String, List<WebDavFile>>>{};
    final snapshot = await service.resumeProgressSnapshot();
    for (final item
        in await store?.playbackProgressItems(audio: audio) ??
            <MediaLibraryItem>[]) {
      if (item.kind == MediaLibraryKind.strm) continue;
      final url = _resolveMediaLibraryTarget(
        item,
        allowLogicalPath: true,
        cachedDirectories: directories,
      );
      if (url != null) {
        preserved.add((item.sourceId, url));
      } else {
        // 暂时不可用的来源仍保留媒体中心引用的进度。
        preserved.addAll(snapshot.keys.where((key) => key.$1 == item.sourceId));
      }
    }
    await service.clearAll(preserved: preserved);
  }

  /// 只清空本地智能缓存的匿名聚合学习数据。
  Future<CacheCleanupResult> clearLearningData() async {
    final cleaner = _learningDataCleaner;
    if (cleaner == null) {
      throw const CacheCleanupException('学习数据清理服务尚未初始化');
    }
    if (await _hasRunningPlayback()) {
      throw const CacheCleanupBlockedException('请先关闭正在运行的播放器，再清理学习数据');
    }
    final result = await cleaner.clear();
    notifyListeners();
    return result;
  }

  Future<bool> _hasRunningPlayback() async {
    if (await _playerService.isPlayerRunning()) return true;
    if (await _filmPlayerService?.anyPlayerRunning() ?? false) return true;
    if (await _localDiscPlaybackService.anyPlayerRunning()) return true;
    if (await _filmLocalDiscPlaybackService?.anyPlayerRunning() ?? false) {
      return true;
    }
    final filmHistories = await _filmPlaybackHistoryStore.loadAll();
    if (filmHistories.isNotEmpty) await initializeFilmPlayback();
    final filmIds = filmHistories.map((h) => h.sessionId).toSet();
    final videoHistories = [
      ...await _playbackHistoryStore.loadAll(),
      ...filmHistories,
    ];
    for (final history in videoHistories) {
      final player = filmIds.contains(history.sessionId)
          ? _filmPlayerService!
          : _playerService;
      await player.restoreSession(
        sessionId: history.sessionId,
        profileId: history.sourceId,
        pid: history.playerPid,
        executablePath: history.playerExecutablePath,
        creationTime: history.playerCreationTime,
        ipcPipeName: history.ipcPipeName,
      );
      if (await player.isPlayerRunning(history.sessionId)) return true;
    }

    final audioService = _audioPlayerService;
    final audioStore = _audioPlaybackHistoryStore;
    if (audioService == null || audioStore == null) return false;
    final audioHistories = await audioStore.loadAll();
    for (final history in audioHistories) {
      await audioService.restoreSession(
        sessionId: history.sessionId,
        profileId: history.sourceId,
        pid: history.playerPid,
        executablePath: history.playerExecutablePath,
        creationTime: history.playerCreationTime,
        ipcPipeName: history.ipcPipeName,
      );
      if (await audioService.isPlayerRunning(history.sessionId)) return true;
    }
    return false;
  }

  Future<void> _releaseStoppedPlaybackSessions() async {
    final videoHistories = [
      ...await _playbackHistoryStore.loadAll(),
      ...await _filmPlaybackHistoryStore.loadAll(),
    ];
    for (final history in videoHistories) {
      _playerService.releaseSession(history.sessionId);
      _filmPlayerService?.releaseSession(history.sessionId);
    }
    final audioService = _audioPlayerService;
    final audioStore = _audioPlaybackHistoryStore;
    if (audioService == null || audioStore == null) return;
    final audioHistories = await audioStore.loadAll();
    for (final history in audioHistories) {
      audioService.releaseSession(history.sessionId);
    }
  }

  // ── 连接管理 ─────────────────────────────────────────────────

  /// 建立 WebDAV 连接：创建服务并验证（拉取根目录）。
  ///
  /// 验证失败（认证/网络等）时抛出 [AppException]，调用方负责提示。
  Future<void> connect({
    required String baseUrl,
    required String username,
    required String password,
    String? profileId,
  }) async {
    final resolvedProfileId = profileId ?? _configStore.current.profileId;
    final service = await _verifyConnection(
      baseUrl: baseUrl,
      username: username,
      password: password,
      profileId: resolvedProfileId,
    );
    _commitConnection(
      service: service,
      username: username,
      password: password,
      profileId: resolvedProfileId,
    );
  }

  Future<void> mountProfile(String profileId) async {
    final config = _configStore.current;
    if (config.disabledMountedProfileIds.contains(profileId)) {
      throw AppException.config(filmCatalogErrorText('sourceUnavailable'));
    }
    final profile = config.profiles
        .where((item) => item.profileId == profileId)
        .firstOrNull;
    if (profile == null || !profile.isConnectionComplete) {
      throw AppException.config('服务器档案缺少地址或用户名');
    }
    if (!config.mountedProfileIds.contains(profileId)) {
      await _configStore.save(
        config.withMountedProfileIds([
          ...config.configuredMountedProfileIds,
          profileId,
        ]),
      );
      notifyListeners();
    }
    try {
      final service = await _verifyConnection(
        baseUrl: profile.serverUrl,
        username: profile.username,
        password: profile.password,
        profileId: profileId,
      );
      if (!_configStore.current.mountedProfileIds.contains(profileId)) return;
      _mountedServices[profileId] = service;
      _mountErrors.remove(profileId);
      notifyListeners();
      await restoreImplicitVideoControls();
    } on AppException catch (error) {
      _mountErrors[profileId] = error.message;
      notifyListeners();
      rethrow;
    }
  }

  WebDAVService? _configuredMountedService(ServerProfile profile) {
    final service = _mountedServices[profile.profileId];
    final credentials = service?.credentialSnapshot;
    return credentials != null &&
            credentials.baseUrl == profile.serverUrl &&
            credentials.username == profile.username &&
            credentials.password == profile.password
        ? service
        : null;
  }

  Future<void> refreshMountedProfile(String profileId) async {
    final config = _configStore.current;
    if (!config.mountedProfileIds.contains(profileId)) {
      throw AppException.config(filmCatalogErrorText('sourceUnavailable'));
    }
    final profile = config.profiles.firstWhere(
      (profile) => profile.profileId == profileId,
    );
    final service = _configuredMountedService(profile);
    if (service == null) return mountProfile(profileId);
    try {
      await service.verifyConnection();
      if (_mountErrors.remove(profileId) != null && !_disposed) {
        notifyListeners();
      }
    } on AppException catch (error) {
      if (_configStore.current.mountedProfileIds.contains(profileId)) {
        _mountErrors[profileId] = error.message;
        if (!_disposed) notifyListeners();
      }
      rethrow;
    }
  }

  Future<void> setMountedProfileEnabled(String profileId, bool enabled) async {
    if (!enabled &&
        _mountedServices.containsKey(profileId) &&
        await anyPlaybackActive()) {
      throw const FilmCatalogException('sourcePlaybackActive');
    }
    final config = _configStore.current;
    if (!config.configuredMountedProfileIds.contains(profileId)) {
      throw AppException.config(filmCatalogErrorText('sourceUnavailable'));
    }
    await _configStore.save(
      config.withMountedProfileEnabled(profileId, enabled),
    );
    if (_disposed) return;
    if (!enabled) {
      _mountErrors.remove(profileId);
      if (_webDavService?.sourceId == profileId) {
        disconnect();
        return;
      }
      _mountedServices.remove(profileId);
    }
    notifyListeners();
  }

  Future<void> restoreMountedProfiles() async {
    final config = _configStore.current;
    await Future.wait([
      for (final profileId in config.mountedProfileIds)
        if (!_mountedServices.containsKey(profileId))
          mountProfile(profileId).onError((AppException error, _) {
            // 离线档案留在挂载列表，用户可以手动重试。
          }),
    ]);
    await restoreImplicitVideoControls();
  }

  Future<void> activateMountedProfile(String profileId) async {
    final config = _configStore.current;
    if (!config.mountedProfileIds.contains(profileId)) {
      throw AppException.config('该服务器未挂载');
    }
    final profile = config.profiles
        .where((item) => item.profileId == profileId)
        .firstOrNull;
    if (profile == null) throw AppException.config('服务器档案不存在');
    var service = _configuredMountedService(profile);
    if (service == null || _mountErrors.containsKey(profileId)) {
      await mountProfile(profileId);
      service = _mountedServices[profileId];
      if (service == null) throw AppException.config('服务器挂载已移除');
    }
    final current = _configStore.current;
    if (!current.mountedProfileIds.contains(profileId)) {
      throw AppException.config(filmCatalogErrorText('sourceUnavailable'));
    }
    if (current.profileId != profileId) {
      await _configStore.save(current.activateProfile(profileId));
    }
    _commitConnection(
      service: service,
      username: profile.username,
      password: profile.password,
      profileId: profileId,
    );
  }

  Future<void> unmountProfile(String profileId) async {
    final config = _configStore.current;
    await _configStore.save(
      config.withMountedProfileIds(
        config.configuredMountedProfileIds
            .where((id) => id != profileId)
            .toList(),
      ),
    );
    _mountedServices.remove(profileId);
    await navigationLocations.forget(profileId);
    if (_globalSearchIndex != null) {
      await (await _globalSearchIndex!).removeSource(profileId);
    }
    _mountErrors.remove(profileId);
    if (_webDavService?.sourceId == profileId) {
      disconnect();
    } else {
      notifyListeners();
    }
  }

  Future<void> saveWebDavMountProfile(ServerProfile profile) async {
    final config = _configStore.current;
    if (config.disabledMountedProfileIds.contains(profile.profileId)) {
      await _configStore.save(config.upsertProfile(profile, activate: false));
      if (!_disposed) notifyListeners();
      return;
    }
    await connectAndActivateProfile(
      profile: profile,
      config: config
          .upsertProfile(profile)
          .withMountedProfileIds(
            {...config.configuredMountedProfileIds, profile.profileId}.toList(),
          ),
    );
  }

  /// 验证候选档案后同时提交活动配置与内存连接。
  Future<StreamPathConfig> connectAndActivateProfile({
    required ServerProfile profile,
    required StreamPathConfig config,
    StreamPathConfig? base,
  }) async {
    final expected = base ?? _configStore.current;
    if (config.disabledMountedProfileIds.contains(profile.profileId)) {
      throw AppException.config(filmCatalogErrorText('sourceUnavailable'));
    }
    if (!config.profiles.any(
      (candidate) => candidate.profileId == profile.profileId,
    )) {
      throw ArgumentError.value(profile.profileId, 'profile', '服务器档案不存在');
    }
    late final WebDAVService service;
    try {
      service = await _verifyConnection(
        baseUrl: profile.serverUrl,
        username: profile.username,
        password: profile.password,
        profileId: profile.profileId,
      );
    } on AppException catch (error) {
      throw AppException.network('重新连接失败：${error.message}', error);
    } catch (error) {
      throw AppException.network('重新连接失败：$error', error);
    }

    final activated = config.activateProfile(profile.profileId);
    await _configStore.save(activated, base: expected);
    _commitConnection(
      service: service,
      username: profile.username,
      password: profile.password,
      profileId: profile.profileId,
    );
    return activated;
  }

  Future<WebDAVService> _verifyConnection({
    required String baseUrl,
    required String username,
    required String password,
    required String profileId,
  }) async {
    final client = WebDavClient(
      baseUrl: baseUrl,
      username: username,
      password: password,
    );
    final service = WebDAVService(
      client: client,
      profileId: profileId,
      cache: _directoryCache,
    );

    // 登录必须真实访问服务器；旧账号的目录缓存不能充当认证结果。
    await service.verifyConnection();
    return service;
  }

  void _commitConnection({
    required WebDAVService service,
    required String username,
    required String password,
    required String profileId,
  }) {
    final changed =
        !identical(_webDavService, service) ||
        _username != username ||
        _password != password ||
        _mountErrors.containsKey(profileId);
    _webDavService = service;
    _mountedServices[profileId] = service;
    _mountErrors.remove(profileId);
    _username = username;
    _password = password;
    _progressService.useProfile(profileId);
    _audioProgressService?.useProfile(profileId);
    unawaited(_playerService.captureOpenListProcessIdentity());
    if (changed) notifyListeners();
  }

  /// 断开连接并清空状态。
  void disconnect() {
    final profileId = _webDavService?.sourceId;
    if (profileId != null) _mountedServices.remove(profileId);
    _webDavService = null;
    _username = null;
    _password = null;
    final storedProfileId = _configStore.current.profileId;
    _progressService.useProfile(storedProfileId);
    _audioProgressService?.useProfile(storedProfileId);
    notifyListeners();
  }
}
