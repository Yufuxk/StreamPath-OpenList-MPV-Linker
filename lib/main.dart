import 'domain/services/mpv_window_coordinator.dart';
import 'presentation/pages/embedded_mpv_player_page.dart';
import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:hive/hive.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';

import 'core/utils/app_paths.dart';
import 'core/utils/cli_data_lease.dart';
import 'core/utils/clipboard_history_fix.dart';
import 'data/local/stream_path_config_store.dart';
import 'data/local/directory_cache.dart';
import 'data/local/playback_history_store.dart';
import 'data/local/audio_playback_history_store.dart';
import 'data/local/playback_progress_db.dart';
import 'data/local/media_library_store.dart';
import 'data/models/app_language.dart';
import 'data/models/server_profile.dart';
import 'domain/services/cache_cleanup_service.dart';
import 'domain/services/app_update_service.dart';
import 'domain/services/iso_playback_service.dart';
import 'domain/services/mpv_watch_later_sync.dart';
import 'domain/services/film_library_transfer.dart';
import 'features/cache_control/cache_policy_service.dart';
import 'features/cache_control/iso_cache_coordinator.dart';
import 'features/cache_control/intelligence/cache_intelligence_service.dart';
import 'features/cache_control/store/cache_intelligence_config_store.dart';
import 'features/cache_control/store/cache_intelligence_learning_store.dart';
import 'features/cache_control/store/cache_policy_config_store.dart';
import 'features/cache_control/store/media_metadata_store.dart';
import 'features/cache_expiration/store/cache_expiration_config_store.dart';
import 'features/video_cache/video_cache_models.dart';
import 'presentation/pages/auto_connect_gate.dart';
import 'presentation/pages/app_shell_page.dart';
import 'presentation/pages/settings_page.dart';
import 'presentation/localization/app_localizations.dart';
import 'presentation/state/app_state.dart';
import 'presentation/theme/app_theme.dart';
import 'presentation/theme/appearance_controller.dart';
import 'presentation/theme/film_shader_warm_up.dart';
import 'presentation/widgets/window_title_bar.dart';
import 'presentation/widgets/film_fast_task_ui.dart';
import 'presentation/widgets/app_background.dart';
import 'presentation/widgets/startup_overlay.dart';

/// StreamPath 应用入口。
///
/// 先迁移数据布局，再并行初始化缓存、进度、配置和历史，最后进入 UI。
Future<void> main(List<String> arguments) async {
  WidgetsFlutterBinding.ensureInitialized();

  final dataDirectory = await AppPaths.dataDirectory();
  if (Platform.isWindows) {
    try {
      await CliDataLease.holdForProcess(
        dataDirectory,
        adoptionId: arguments.contains('--enable-cli')
            ? ServerProfile.newId()
            : null,
      );
    } on FileSystemException catch (error) {
      stderr.writeln(
        'Could not acquire the StreamPath data root: ${error.message}',
      );
      exit(5);
    } on FormatException catch (error) {
      stderr.writeln(error.message);
      exit(8);
    }
  }

  // 数据迁移必须早于任何日志或数据库写入。
  await AppPaths.migrateLegacyLayout();
  await FilmLibraryTransfer.recover(dataDirectory);
  final shaderWarmUp = Platform.isWindows
      ? warmFilmShaders()
      : Future<void>.value();
  final clipboardInstall = ClipboardHistoryFix.install();

  // 目录缓存与配置均位于便携数据目录。
  final directories = await Future.wait([
    AppPaths.cacheDirectory(),
    AppPaths.configDirectory(),
  ]);
  final cacheDir = directories[0];
  final configDir = directories[1];
  final cacheExpirationStore = CacheExpirationConfigStore.forPath(
    p.join(configDir.path, CacheExpirationConfigStore.configFileName),
  );
  await cacheExpirationStore.ensureDefault();
  await cacheExpirationStore.load();
  retentionPolicyProvider() => cacheExpirationStore.current;
  Hive.init(cacheDir.path);
  final directoryCache = DirectoryCache(
    policyProvider: retentionPolicyProvider,
  );

  // 全局清理从未再次打开的 MPV 续播文件；扫描不阻塞应用启动。
  const watchLaterSync = MpvWatchLaterSync();
  unawaited(
    Future.wait<int>([
      watchLaterSync.purgeExpiredFiles(
        Directory(p.join(cacheDir.path, 'mpv-watch-later')),
        maxAge: retentionPolicyProvider().playbackRetention,
      ),
      watchLaterSync.purgeExpiredFiles(
        Directory(p.join(cacheDir.path, 'mpv-audio-watch-later')),
        maxAge: retentionPolicyProvider().playbackRetention,
      ),
    ]).then<void>((_) {}),
  );

  // 配置先于 SQLite 加载，使旧进度迁移能绑定到稳定 profileId。
  final configStore = await StreamPathConfigStore.create();
  await configStore.loadForStartup();

  // 其余互不依赖的本地存储并行初始化。
  final directoryCacheInit = directoryCache.init();
  final progressServiceFuture = PlaybackProgressService.create(
    policyProvider: retentionPolicyProvider,
    legacyProfileId: configStore.current.profileId,
  );
  final audioProgressServiceFuture =
      PlaybackProgressService.createAudio(
            policyProvider: retentionPolicyProvider,
            legacyProfileId: configStore.current.profileId,
          )
          .then<PlaybackProgressService?>((service) => service)
          .catchError((_) => null);
  final playbackHistoryStoreFuture = PlaybackHistoryStore.create(
    policyProvider: retentionPolicyProvider,
  );
  final audioPlaybackHistoryStoreFuture = AudioPlaybackHistoryStore.create(
    policyProvider: retentionPolicyProvider,
  ).then<AudioPlaybackHistoryStore?>((store) => store).catchError((_) => null);
  final mediaLibraryStoreFuture = MediaLibraryStore.create()
      .then<MediaLibraryStore?>((store) => store)
      .catchError((_) => null);

  await directoryCacheInit;
  final progressService = await progressServiceFuture;
  final audioProgressService = await audioProgressServiceFuture;
  final playbackHistoryStore = await playbackHistoryStoreFuture;
  final audioPlaybackHistoryStore = await audioPlaybackHistoryStoreFuture;
  final mediaLibraryStore = await mediaLibraryStoreFuture;
  if (mediaLibraryStore != null) {
    try {
      await mediaLibraryStore.applyConfig(configStore.current.mediaLibrary);
    } catch (_) {
      // 个人资产容量应用失败不阻止应用启动，后续写入仍使用已加载限制。
    }
  }
  await clipboardInstall;

  // 缓存策略是独立增强层，初始化失败不得改变基础播放链路。
  final cachePolicyStore = CachePolicyConfigStore.forPath(
    p.join(configDir.path, CachePolicyConfigStore.configFileName),
  );
  final cacheIntelligenceStore = CacheIntelligenceConfigStore.forPath(
    p.join(configDir.path, CacheIntelligenceConfigStore.configFileName),
  );
  await Future.wait<void>([
    cachePolicyStore.ensureDefault(),
    cacheIntelligenceStore.ensureDefault(),
  ]);
  final learningStore = CacheIntelligenceLearningStore.forPath(
    p.join(cacheDir.path, CacheIntelligenceLearningStore.fileName),
  );
  final metadataStore = MediaMetadataStore.forPath(
    p.join(cacheDir.path, MediaMetadataStore.fileName),
    policyProvider: retentionPolicyProvider,
  );
  // 媒体元数据在自己的串行队列中后台过期；学习数据不接入自动清理。
  unawaited(metadataStore.purgeExpired());
  final cacheIntelligence = LocalCacheIntelligenceService(
    configStore: cacheIntelligenceStore,
    learningStore: learningStore,
  );
  final cachePolicy = CachePolicyService(
    store: cachePolicyStore,
    metadataStore: metadataStore,
    intelligence: cacheIntelligence,
  );
  late final AppState appState;
  final cacheCleaner = CacheCleanupService(
    preservedPathsProvider: () async {
      await appState.restoreVideoCache();
      if (appState.videoCacheRestoreError case final error?) {
        throw CacheCleanupBlockedException(error);
      }
      return {
        for (final file
            in appState.videoCache?.files.values ?? const <VideoCacheFile>[])
          p.join(file.data['root'] as String, 'StreamPathCache'),
      };
    },
    preservedCacheNames: {
      CacheIntelligenceLearningStore.fileName,
      'iso_catalog.json',
      'film_iso_catalog.json',
      IsoPlaybackService.filmProgressMigrationMarker,
    },
    storeClearers: [() async => cachePolicy.clearRuntimeCache()],
    scopedStoreClearers: {
      CacheCleanupScope.directory: [directoryCache.clear],
      CacheCleanupScope.playback: [
        playbackHistoryStore.clear,
        if (audioPlaybackHistoryStore != null) audioPlaybackHistoryStore.clear,
      ],
      CacheCleanupScope.metadata: [
        () async {
          if (!await metadataStore.clear()) {
            throw const CacheCleanupException('清空媒体元数据失败');
          }
        },
      ],
    },
  );
  final learningDataCleaner = CacheCleanupService(
    deleteRuntimeFiles: false,
    storeClearers: [
      () async {
        if (!await learningStore.clear()) {
          throw const CacheCleanupException('清空缓存学习数据失败');
        }
      },
    ],
  );

  final windowCoordinator = MpvWindowCoordinator(
    menuLanguage: () => configStore.current.language.configValue,
    menuShortcuts: () => configStore.current.mpvMenuShortcuts,
    menuBaseDirectory: Directory(p.join(cacheDir.path, 'mpv-window-menus')),
    capabilityFile: File(
      p.join(configDir.path, 'mpv_embedding_capability.json'),
    ),
  );
  WidgetsBinding.instance.addPostFrameCallback(
    (_) => unawaited(
      windowCoordinator.configure(configStore.current.toPlayerConfig()),
    ),
  );
  IsoPlaybackService? isoPlaybackService;
  final isoService = IsoPlaybackService(
    windowCoordinator: windowCoordinator,
    configStore: configStore,
    cacheCoordinator: IsoCacheCoordinator(
      policyService: cachePolicy,
      intelligence: cacheIntelligence,
      verifiedUhdDiscKey: const String.fromEnvironment(
        'SP_UHD_FORWARD_CACHE_DISC_KEY',
      ),
    ),
  );
  try {
    await isoService.initialize();
    isoPlaybackService = isoService;
  } on FileSystemException {
    // ISO 远程播放模块初始化失败不影响既有浏览、视频和音频功能。
    isoService.dispose();
  }

  // 组装 WebDAV、播放器、缓存与界面状态。
  appState = AppState(
    windowCoordinator: windowCoordinator,
    configStore: configStore,
    playbackHistoryStore: playbackHistoryStore,
    progressService: progressService,
    audioPlaybackHistoryStore: audioPlaybackHistoryStore,
    audioProgressService: audioProgressService,
    mediaLibraryStore: mediaLibraryStore,
    directoryCache: directoryCache,
    cachePolicy: cachePolicy,
    cachePolicyConfigStore: cachePolicyStore,
    cacheIntelligenceConfigStore: cacheIntelligenceStore,
    cacheExpirationConfigStore: cacheExpirationStore,
    cacheCleaner: cacheCleaner,
    learningDataCleaner: learningDataCleaner,
    isoPlaybackService: isoPlaybackService,
  );
  try {
    await appState.navigationLocations.load();
  } on FileSystemException catch (error) {
    // ignore: avoid_print
    print('Navigation location restore failed: $error');
  } on FormatException catch (error) {
    // ignore: avoid_print
    print('Navigation location restore failed: $error');
  }
  await appState.restoreVideoCache();
  appState.schedulePlaybackArtifactPrune();
  appState.startFilmScanSchedule();

  // 地址与用户名完整时直接尝试自动连接，密码允许为空。
  final autoConnect =
      configStore.current.isConnectionComplete &&
      configStore.current.mountedProfileIds.contains(
        configStore.current.profileId,
      );
  final appearanceController = AppearanceController(
    initialConfig: configStore.current.appearance,
  );
  // 持久化为磨砂样式时先完成窗口合成，再绘制首帧，避免窗口先黑后亮。
  await appearanceController.restoreForStartup();
  // 暂时固定深色主题，启动阶段不再读取 Windows 系统强调色。
  await shaderWarmUp;
  final updates = AppUpdateService(
    appDirectory: Directory(p.dirname(Platform.resolvedExecutable)),
    version: AppReleaseVersion.parse(
      const String.fromEnvironment(
        'STREAMPATH_VERSION',
        defaultValue: '1.0.0+1',
      ),
    ),
    installed: AppPaths.isInstalled,
  );
  WidgetsBinding.instance.addPostFrameCallback(
    (_) => unawaited(updates.start()),
  );
  runApp(
    StreamPathApp(
      appState: appState,
      appearanceController: appearanceController,
      autoConnect: autoConnect,
      updates: updates,
    ),
  );
}

/// 应用根组件：注入全局状态 + 主题。
class StreamPathApp extends StatefulWidget {
  const StreamPathApp({
    super.key,
    required this.appState,
    required this.appearanceController,
    required this.autoConnect,
    this.updates,
  });

  final AppState appState;
  final AppearanceController appearanceController;

  /// 是否跳过登录页并自动尝试连接。
  final bool autoConnect;
  final AppUpdateService? updates;

  @override
  State<StreamPathApp> createState() => _StreamPathAppState();
}

class _StreamPathAppState extends State<StreamPathApp> {
  AppState get appState => widget.appState;
  AppearanceController get appearanceController => widget.appearanceController;
  bool get autoConnect => widget.autoConnect;
  AppUpdateService? get updates => widget.updates;
  MpvPlaybackNavigation? _mpvNavigation;
  Timer? _cliRevisionPoll;
  bool _cliRefreshing = false;

  @override
  void initState() {
    super.initState();
    final coordinator = appState.windowCoordinator;
    if (coordinator != null) {
      _mpvNavigation = MpvPlaybackNavigation(coordinator);
    }
    if (CliDataLease.bridge != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) unawaited(_startCliBridge());
      });
    }
  }

  Future<void> _startCliBridge() async {
    final bridge = CliDataLease.bridge!;
    try {
      final catalog = await appState.getFilmCatalogStore();
      if (!mounted) return;
      if (!bridge.start()) {
        debugPrint('Could not start the StreamPath CLI bridge.');
        return;
      }
      var seen = 0;
      var seenConfig = 0;
      var seenRelations = 0;
      _cliRevisionPoll = Timer.periodic(const Duration(milliseconds: 250), (
        _,
      ) async {
        final revision = bridge.revision;
        final configRevision = bridge.configRevision;
        final relationRevision = bridge.relationRevision;
        if (_cliRefreshing ||
            (revision <= seen &&
                configRevision <= seenConfig &&
                relationRevision <= seenRelations)) {
          return;
        }
        _cliRefreshing = true;
        try {
          final config = await appState.configStore.reloadCliCommit();
          if (!mounted) return;
          if (config != null) {
            final appearance = config.appearance;
            await appearanceController.apply(
              appearanceController.config.copyWith(
                fontFamily: appearance.fontFamily,
                clearFontFamily: appearance.fontFamily == null,
                accentColor: appearance.accentColor,
              ),
            );
            if (!mounted) return;
            appState.refreshCliConfig();
          }
          catalog.notifyCliCommit(
            relationsChanged: relationRevision > seenRelations,
          );
          seen = revision;
          seenConfig = configRevision;
          seenRelations = relationRevision;
        } on Exception catch (error) {
          debugPrint(
            'Could not refresh a StreamPath CLI commit: ${error.runtimeType}',
          );
        } finally {
          _cliRefreshing = false;
        }
      });
    } on Exception catch (error) {
      debugPrint('Could not start the StreamPath CLI bridge: $error');
    }
  }

  @override
  void dispose() {
    _cliRevisionPoll?.cancel();
    _mpvNavigation?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return MultiProvider(
      providers: [
        ChangeNotifierProvider.value(value: appState),
        ChangeNotifierProvider.value(value: appearanceController),
        Provider<AppUpdateService?>.value(value: updates),
      ],
      child: AnimatedBuilder(
        animation: Listenable.merge([appearanceController, appState]),
        builder: (context, child) {
          final appearance = appearanceController.config;
          final glass = appearanceController.glassActive;
          final actualBackdrop =
              appearanceController.lastResult?.actualBackdrop ??
              WindowBackdropType.none;
          return MaterialApp(
            navigatorKey: _mpvNavigation?.navigatorKey,
            scaffoldMessengerKey: _mpvNavigation?.messengerKey,
            navigatorObservers: [?_mpvNavigation],
            onGenerateTitle: (context) =>
                context.l10n.text('StreamPath — WebDAV 浏览器'),
            debugShowCheckedModeBanner: false,
            locale: appState.language.locale,
            supportedLocales: AppLanguage.values.map(
              (language) => language.locale,
            ),
            localizationsDelegates: const [
              AppLocalizations.delegate,
              GlobalMaterialLocalizations.delegate,
              GlobalWidgetsLocalizations.delegate,
              GlobalCupertinoLocalizations.delegate,
            ],
            color: glass ? Colors.transparent : null,
            // 暂时固定深色主题，不跟随 Windows 明暗模式。
            themeMode: ThemeMode.dark,
            theme: AppTheme.light(
              glass: glass,
              glassOpacity: appearance.glassOpacity,
              windowBackdrop: actualBackdrop,
              fontFamily: appearance.fontFamily,
              fontWeightOffset: appearance.fontWeightOffset,
              accentColor: appearance.accentColor,
            ),
            darkTheme: AppTheme.dark(
              glass: glass,
              glassOpacity: appearance.glassOpacity,
              windowBackdrop: actualBackdrop,
              fontFamily: appearance.fontFamily,
              fontWeightOffset: appearance.fontWeightOffset,
              accentColor: appearance.accentColor,
            ),
            builder: (context, navigator) => StartupOverlay(
              ready: appState.startupReady,
              frameBuilder: (reveal, content) => AppBackground(
                reveal: reveal,
                child: _buildWindowChrome(content),
              ),
              child: navigator ?? const SizedBox.shrink(),
            ),
            home: FilmFastRecoveryHost(app: appState, child: child!),
          );
        },
        child: autoConnect ? const AutoConnectGate() : const AppShellPage(),
      ),
    );
  }

  /// Windows 下自绘窗口控件叠在沉浸背景上，其他页面与 AppBar 衔接。
  /// 非 Windows 构建保留系统窗口装饰。
  ///
  /// 标题栏位于 Navigator 之上，而 Overlay 在 Navigator 内部，因此把标题栏
  /// 和页面内容整体放入一个 OverlayEntry，为标题栏按钮的 Tooltip 提供
  /// Overlay 挂载点。
  Widget _buildWindowChrome(Widget? navigator) {
    final content = navigator ?? const SizedBox.shrink();
    if (kIsWeb || !Platform.isWindows) {
      return content;
    }
    return Overlay(
      initialEntries: [
        OverlayEntry(
          builder: (context) => Consumer<AppState>(
            builder: (context, app, _) => ListenableBuilder(
              listenable: Listenable.merge([
                app.filmDetailChrome,
                app.filmLibraryActive,
                app.fullSpeedExclusive,
                if (app.windowCoordinator != null) app.windowCoordinator!,
                if (_mpvNavigation != null) _mpvNavigation!.embeddedVisible,
              ]),
              child: content,
              builder: (context, child) {
                final progress = app.filmDetailChrome.value;
                final playing = _mpvNavigation?.embeddedVisible.value ?? false;
                final immersive =
                    playing ||
                    !playing &&
                        (progress != null || app.filmLibraryActive.value);
                return Stack(
                  children: [
                    Positioned.fill(
                      top: immersive ? 0 : WindowTitleBar.height,
                      child: MediaQuery(
                        data: MediaQuery.of(context).copyWith(
                          padding: MediaQuery.paddingOf(context).copyWith(
                            top: immersive && !playing
                                ? WindowTitleBar.height
                                : 0,
                          ),
                        ),
                        child: ExcludeFocus(
                          excluding: app.fullSpeedExclusive.value,
                          child: AbsorbPointer(
                            absorbing: app.fullSpeedExclusive.value,
                            child: child!,
                          ),
                        ),
                      ),
                    ),
                    if (app.fullSpeedExclusive.value)
                      Positioned.fill(
                        child: FilmFastTaskProgress(
                          catalog: app.getFilmCatalog(),
                        ),
                      ),
                    Positioned(
                      top: 0,
                      left: 0,
                      right: 0,
                      child: Offstage(
                        offstage: playing,
                        child: Theme(
                          data: playing
                              ? Theme.of(context).copyWith(
                                  scaffoldBackgroundColor: Colors.black,
                                  appBarTheme: const AppBarTheme(
                                    backgroundColor: Colors.black,
                                  ),
                                  colorScheme: Theme.of(context).colorScheme
                                      .copyWith(
                                        brightness: Brightness.dark,
                                        onSurface: Colors.white,
                                        onSurfaceVariant: Colors.white70,
                                      ),
                                )
                              : Theme.of(context),
                          child: WindowTitleBar(
                            taskLocked: app.fullSpeedExclusive.value,
                            closeGuards: app.windowExitGuards,
                            onCloseDecisionRequired: () async {
                              if (updates?.status ==
                                  AppUpdateStatus.installing) {
                                await updates!.cancelRestart();
                              }
                            },
                            isTrayModeEnabled: () => app
                                .configStore
                                .current
                                .appearance
                                .trayModeEnabled,
                            onTrayScanRequested: app.scanFilmLibraryFromTray,
                            onTrayFastScanRequested: () async {
                              await app.onTrayFastScanRequested?.call();
                            },
                            onTraySettingsRequested: () {
                              if (app.fullSpeedExclusive.value) return;
                              app.onTraySettingsRequested?.call();
                              final navigation = _mpvNavigation;
                              if (navigation?.embeddedVisible.value == true) {
                                navigation!.navigatorKey.currentState
                                    ?.push<void>(
                                      PageRouteBuilder<void>(
                                        pageBuilder: (_, _, _) =>
                                            const SettingsPage(),
                                        transitionDuration: Duration.zero,
                                        reverseTransitionDuration:
                                            Duration.zero,
                                      ),
                                    );
                              }
                            },
                            detailScrollProgress: immersive
                                ? progress ?? 0
                                : null,
                            onCloseRequested: () async {
                              if (updates?.status ==
                                  AppUpdateStatus.installing) {
                                try {
                                  if (!await app.prepareForUpdate().timeout(
                                    const Duration(seconds: 8),
                                  )) {
                                    throw const AppUpdateBlocked();
                                  }
                                  await updates!.confirmClosePrepared();
                                } catch (_) {
                                  await updates!.cancelRestart();
                                  rethrow;
                                }
                              } else {
                                await app.prepareForWindowClose();
                              }
                            },
                          ),
                        ),
                      ),
                    ),
                    if (updates != null)
                      Positioned.fill(
                        child: ListenableBuilder(
                          listenable: updates!,
                          builder: (context, _) =>
                              updates!.status == AppUpdateStatus.installing
                              ? const Stack(
                                  children: [
                                    ModalBarrier(
                                      dismissible: false,
                                      color: Colors.black26,
                                    ),
                                    Center(child: CircularProgressIndicator()),
                                  ],
                                )
                              : const SizedBox.shrink(),
                        ),
                      ),
                  ],
                );
              },
            ),
          ),
        ),
      ],
    );
  }
}
