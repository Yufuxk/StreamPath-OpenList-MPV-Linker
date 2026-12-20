import 'dart:io';
import 'dart:async';
import 'dart:convert';
import 'package:streampath/data/models/playback_progress.dart';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:streampath/data/local/film_catalog_store.dart';
import 'package:streampath/data/local/media_library_store.dart';
import 'package:streampath/data/local/playback_history_store.dart';
import 'package:streampath/data/local/playback_progress_db.dart';
import 'package:streampath/data/local/stream_path_config_store.dart';
import 'package:streampath/data/local/tmdb_credential_store.dart';
import 'package:streampath/data/models/local_root_config.dart';
import 'package:streampath/data/models/film_catalog_item.dart';
import 'package:streampath/data/models/film_playlist.dart';
import 'package:streampath/data/models/media_entry.dart';
import 'package:streampath/data/models/media_library_item.dart';
import 'package:streampath/data/models/media_source.dart';
import 'package:streampath/data/models/playback_history.dart';
import 'package:streampath/data/models/stream_path_config.dart';
import 'package:streampath/data/models/video_queue.dart';
import 'package:streampath/domain/services/external_player_service.dart';
import 'package:streampath/domain/services/player_process_controller.dart';
import 'package:streampath/domain/services/iso_playback_service.dart';
import 'package:streampath/domain/services/film_catalog_image_cache.dart';
import 'package:streampath/domain/services/tmdb_metadata_service.dart';
import 'package:streampath/presentation/controllers/film_catalog_controller.dart';
import 'package:streampath/presentation/pages/film_library_shell.dart';
import 'package:streampath/presentation/pages/film_media_center_page.dart';
import 'package:streampath/presentation/widgets/sp_menu.dart';
import 'package:streampath/presentation/widgets/sp_icons.dart';
import 'package:streampath/presentation/state/app_state.dart';
import 'package:streampath/presentation/theme/app_theme.dart';
import 'package:streampath/presentation/widgets/film_continue_card.dart';
import 'package:streampath/presentation/pages/global_media_library_page.dart';
import 'package:streampath/presentation/pages/media_library_page.dart';
import 'package:streampath/presentation/widgets/film_shelf.dart';

import 'helpers/pump_until.dart';

void main() {
  setUpAll(sqfliteFfiInit);
  testWidgets('跨来源播放列表自然结束后切换来源并只保留新的续播会话', (tester) async {
    final prepared = (await tester.runAsync(() async {
      final temp = await Directory.systemTemp.createTemp(
        'film_cross_playlist_',
      );
      final dbPath = p.join(temp.path, 'catalog.db');
      var store = await FilmCatalogStore.open(dbPath);
      final roots = <LocalRootConfig>[];
      final resources = <FilmResource>[];
      for (final name in ['first', 'second']) {
        final folder = await Directory(p.join(temp.path, name)).create();
        await File(p.join(folder.path, 'same.mkv')).writeAsBytes([1]);
        final root = LocalRootConfig(
          rootId: name,
          displayName: name,
          path: folder.path,
        );
        roots.add(root);
        final id = await store.addRoot(
          sourceId: root.sourceId,
          kind: MediaSourceKind.local,
          path: '',
          type: FilmMediaType.movie,
          name: name,
        );
        final generation = await store.beginScan(id);
        await store.stage((await store.root(id))!, generation, const [
          FilmScanEntry(
            path: 'same.mkv',
            parentPath: '',
            name: 'same.mkv',
            mediaKind: 'video',
          ),
        ]);
        await store.commitScan(id, generation, cancelled: () => false);
        resources.add((await store.resources(rootId: id)).single);
      }
      await store.close();
      final db = await databaseFactoryFfi.openDatabase(dbPath);
      await db.insert('film_playlists', {
        'id': 'mixed',
        'name': 'Mixed',
        'source_id': crossSourcePlaylistId,
        'source_kind': 'local',
        'source_name': 'Multiple sources',
        'kind': 'custom',
        'created_at': 0,
      });
      for (final (index, r) in resources.indexed) {
        await db.insert('film_playlist_items', {
          'id': 'entry-$index',
          'playlist_id': 'mixed',
          'target_key': 'resource:${r.id}',
          'pinned_path': r.path,
          'position': index,
          'versions_json': jsonEncode([
            {'path': r.path, 'name': r.name},
          ]),
          'display_json': jsonEncode({
            'crossSource': {
              'id': r.sourceId,
              'name': roots[index].displayName,
              'pinnedResourceId': r.id,
              'pinnedRootId': r.rootId,
            },
          }),
        });
      }
      await db.close();
      store = await FilmCatalogStore.open(dbPath);
      final tmdb = TmdbMetadataService(credentials: _NoToken());
      final catalog = FilmCatalogController(
        store: store,
        tmdb: tmdb,
        images: FilmCatalogImageCache(
          Directory(p.join(temp.path, 'images')),
          tmdb,
        ),
        sourceFor: (_) => throw StateError('Unexpected scan'),
      );
      final config = StreamPathConfigStore.forPath(
        p.join(temp.path, 'config.json'),
      );
      await config.save(
        StreamPathConfig(
          localRoots: roots,
          playerExecutable: 'mpv.exe',
          subtitleInjectionEnabled: false,
        ),
      );
      final progress = await PlaybackProgressService.open(
        inMemoryDatabasePath,
        factory: databaseFactoryFfi,
      );
      final player = _PlaylistPlayer(configStore: config);
      final app = _App(
        catalog,
        configStore: config,
        playbackHistoryStore: PlaybackHistoryStore.forPath(
          p.join(temp.path, 'history.json'),
        ),
        mediaLibraryStore: MediaLibraryStore.forPath(
          p.join(temp.path, 'media.json'),
        ),
        progressService: progress,
        playerService: player,
        isoPlaybackService: _IsoPlayer(configStore: config),
      );
      await app.initializeFilmPlayback();
      return (
        temp,
        app,
        progress,
        catalog,
        player,
        roots,
        await store.playlistSnapshot('mixed'),
      );
    }))!;
    final (temp, app, progress, catalog, player, roots, snapshot) = prepared;
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(() async {
        app.dispose();
        await catalog.close();
        await progress.close();
        await temp.delete(recursive: true);
      });
    });
    final key = GlobalKey<FilmLibraryShellState>();
    await tester.pumpWidget(
      ChangeNotifierProvider<AppState>.value(
        value: app,
        child: MaterialApp(
          theme: AppTheme.dark(),
          home: FilmLibraryShell(key: key),
        ),
      ),
    );
    var started = false;
    await tester.runAsync(() async {
      unawaited(
        key.currentState!.playPlaylist(snapshot, 0).then((_) => started = true),
      );
    });
    await pumpUntil(tester, () => started, reason: '第一来源完成启动');
    final launch = player.launches.single;
    expect(launch.$1, roots.first.sourceId);
    expect(launch.$2, contains(roots.first.path));
    expect(launch.$3.items.length, 1);
    await tester.runAsync(launch.$3.completed!);
    await pumpUntil(
      tester,
      () => player.launches.length == 2,
      reason: '自然结束后启动第二来源',
    );
    final successor = player.launches.last;
    expect(successor.$1, roots.last.sourceId);
    expect(successor.$2, contains(roots.last.path));
    expect(successor.$3.completed, isNull);
    final histories = (await tester.runAsync(
      app.filmPlaybackHistoryStore.loadAll,
    ))!;
    expect(histories.single.sourceId, roots.last.sourceId);
    expect(histories.single.filmPlaylistEntryIds, ['entry-1']);
  });

  for (final mode in [
    'video',
    'orphan',
    'refused',
    'disc',
    'iso',
    'iso-refused',
    'center-continue',
    'center-recent',
  ]) {
    testWidgets('影视库关闭并删除续播 $mode', (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final prepared = await tester.runAsync(() async {
        final temp = await Directory.systemTemp.createTemp('film_remove_');
        final root = LocalRootConfig(
          rootId: 'remove',
          displayName: 'Local',
          path: temp.path,
        );
        final config = StreamPathConfigStore.forPath(
          p.join(temp.path, 'config.json'),
        );
        await config.save(StreamPathConfig(localRoots: [root]));
        final progress = await PlaybackProgressService.open(
          inMemoryDatabasePath,
          factory: databaseFactoryFfi,
        );
        final tmdb = TmdbMetadataService(credentials: _NoToken());
        final catalog = FilmCatalogController(
          store: await FilmCatalogStore.open(p.join(temp.path, 'catalog.db')),
          tmdb: tmdb,
          images: FilmCatalogImageCache(
            Directory(p.join(temp.path, 'images')),
            tmdb,
          ),
          sourceFor: (_) => throw StateError('Unexpected scan'),
        );
        final player = _Player(configStore: config)..refuse = mode == 'refused';
        final isoPlayer = _IsoPlayer(configStore: config)
          ..refuse = mode == 'iso-refused';
        final app = _App(
          catalog,
          configStore: config,
          playbackHistoryStore: PlaybackHistoryStore.forPath(
            p.join(temp.path, 'history.json'),
          ),
          mediaLibraryStore: MediaLibraryStore.forPath(
            p.join(temp.path, 'library.json'),
          ),
          progressService: progress,
          playerService: player,
          isoPlaybackService: isoPlayer,
        );
        for (final name in ['target', 'neighbor']) {
          final disc =
              (mode == 'disc' || mode.startsWith('iso')) && name == 'target';
          final item = MediaLibraryItem(
            sourceId: root.sourceId,
            sourceKind: MediaSourceKind.local,
            parentPath: '',
            name: '$name.${disc ? 'iso' : 'mkv'}',
            kind: disc ? MediaLibraryKind.iso : MediaLibraryKind.video,
            playbackMode: mode == 'disc' && name == 'target'
                ? PlaybackMode.localHdmvMenu
                : PlaybackMode.legacyTitle,
          );
          await File(p.join(temp.path, item.name)).writeAsBytes([1]);
          await app.filmMediaLibraryStore!.recordPlayback(
            item,
            playbackSessionId: name,
          );
          await app.mediaLibraryStore!.recordPlayback(
            item,
            playbackSessionId: 'browser-$name',
          );
          await progress.saveProgress(
            url: p.join(temp.path, item.name),
            positionMs: 5000,
            durationMs: 60000,
            profileId: root.sourceId,
          );
          if ((!disc || mode.startsWith('iso')) &&
              (mode != 'orphan' || name != 'target')) {
            await app.filmPlaybackHistoryStore.upsert(
              PlaybackHistory(
                sessionId: name,
                sourceId: root.sourceId,
                dirCrumbs: const [],
                fileName: item.name,
                videoIndex: 0,
                updatedAt: DateTime.now(),
                playlistFileNames: [item.name],
                kind: disc
                    ? PlaybackHistoryKind.iso
                    : PlaybackHistoryKind.video,
                playerPid: disc ? 123 : null,
                isoSessionDirectoryPath: disc ? 'target-iso' : null,
              ),
            );
          }
        }
        await app.initializeFilmPlayback();
        return (temp, app, catalog, progress, player, isoPlayer, root.sourceId);
      });
      final (temp, app, catalog, progress, player, isoPlayer, sourceId) =
          prepared!;
      final refused = mode == 'refused' || mode == 'iso-refused';
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.runAsync(() async {
          app.dispose();
          await catalog.close();
          await progress.close();
          await temp.delete(recursive: true);
        });
      });
      final shellKey = GlobalKey<FilmLibraryShellState>();
      Widget frame() => ChangeNotifierProvider<AppState>.value(
        value: app,
        child: MaterialApp(
          theme: AppTheme.dark(),
          home: mode.startsWith('center-')
              ? IndexedStack(
                  index: 1,
                  children: [
                    Navigator(
                      onGenerateRoute: (_) => MaterialPageRoute<void>(
                        builder: (_) => FilmLibraryShell(key: shellKey),
                      ),
                    ),
                    Navigator(
                      onGenerateRoute: (_) => MaterialPageRoute<void>(
                        builder: (_) => FilmMediaCenterPage(
                          onOpenItem: (_) {},
                          onContinueSelected: (_) {},
                          onContinueMenu: (record, position) => shellKey
                              .currentState!
                              .showPlaybackMenu(record, position),
                          onOpenLegacyItem: (_) {},
                        ),
                      ),
                    ),
                  ],
                )
              : const FilmLibraryShell(),
        ),
      );
      Future<void> settle() async {
        for (var i = 0; i < 15; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 100));
        }
      }

      await tester.pumpWidget(frame());
      await settle();
      if (mode.startsWith('center-')) {
        await tester.tap(
          find.text(mode == 'center-continue' ? '继续播放' : '最近播放'),
        );
        await settle();
      }
      Finder target() => find.byWidgetPredicate(
        (w) => w is FilmContinueCard && w.record.playbackSessionId == 'target',
      );
      await pumpUntil(
        tester,
        () => target().evaluate().isNotEmpty,
        reason: 'Playback records must load before opening their context menu',
      );
      expect(target(), findsOneWidget);
      if (!mode.startsWith('center-')) {
        await tester.tapAt(
          const Offset(1200, 800),
          buttons: kSecondaryMouseButton,
        );
        await settle();
        expect(find.text('刷新播放状态'), findsOneWidget);
        expect(find.text('设置全局背景'), findsOneWidget);
        await tester.tap(find.text('刷新播放状态'));
        await settle();
        expect(player.refreshed, contains('neighbor'));
        if (mode != 'orphan') expect(player.refreshed, contains('target'));
        expect(player.terminated, isEmpty);
        expect(find.byType(FilmContinueCard), findsNWidgets(2));
        expect(tester.takeException(), isNull);
      }
      if (mode == 'orphan') {
        final originalSections = catalog.homeSections;
        catalog.homeSections = [
          originalSections.firstWhere((s) => s.id == 'continue'),
          originalSections
              .firstWhere((s) => s.id == 'collections')
              .withEnabled(true),
        ];
        catalog.notifyListeners();
        await settle();
        final previousState = tester.state(find.byType(GlobalMediaLibraryPage));
        catalog.homeSections = [...catalog.homeSections.reversed];
        catalog.notifyListeners();
        await tester.pump();
        expect(
          tester.state(find.byType(GlobalMediaLibraryPage)),
          same(previousState),
        );
        expect(target(), findsOneWidget);
        catalog.homeSections = [...catalog.homeSections.reversed];
        catalog.notifyListeners();
        await tester.pump();
        final shelf = find.byWidgetPredicate(
          (w) => w is FilmShelf && w.title == '继续播放',
        );
        tester.widget<FilmShelf>(shelf).onShowAll!();
        await tester.pump();
        expect(
          find.descendant(
            of: find.byWidgetPredicate(
              (w) => w is MediaLibraryPage && w.filmContinueAll,
            ),
            matching: find.byType(FilmContinueCard),
          ),
          findsNWidgets(2),
        );
        await settle();
        await tester.tap(find.byType(BackButton));
        await tester.pumpAndSettle();
        expect(target(), findsOneWidget);
        catalog.homeSections = originalSections;
        catalog.notifyListeners();
        await settle();
        final other = MediaLibraryItem(
          sourceId: 'local:other',
          sourceKind: MediaSourceKind.local,
          parentPath: '',
          name: 'other.mkv',
          kind: MediaLibraryKind.video,
        );
        await tester.runAsync(() async {
          await app.filmMediaLibraryStore!.recordPlayback(other);
          await progress.saveProgress(
            url: p.join(temp.path, other.name),
            positionMs: 5000,
            durationMs: 60000,
            profileId: other.sourceId,
          );
        });
        final slow = _GatedProgress(progress, other.sourceId);
        addTearDown(() {
          if (!slow.gate.isCompleted) slow.gate.complete();
        });
        final view = catalog.forSource(sourceId);
        final otherView = catalog.forSource(other.sourceId);
        Widget sourceFrame(FilmCatalogController c) =>
            ChangeNotifierProvider<AppState>.value(
              value: app,
              child: MaterialApp(
                home: MediaLibraryPage(
                  filmCatalog: c,
                  sourceId: c.sourceId!,
                  store: app.filmMediaLibraryStore!,
                  directoryCache: app.directoryCache,
                  videoProgressService: slow,
                  audioProgressService: null,
                  resolveUrl: (href) => href,
                  resolveDirectTarget: (item) => p.join(temp.path, item.name),
                ),
              ),
            );
        await tester.pumpWidget(sourceFrame(view));
        await settle();
        expect(find.byType(FilmContinueCard), findsNWidgets(2));
        await tester.pumpWidget(sourceFrame(otherView));
        await settle();
        expect(find.byType(FilmContinueCard), findsNWidgets(2));
        slow.gate.complete();
        await settle();
        expect(find.byType(FilmContinueCard), findsOneWidget);
        expect(
          tester
              .widget<FilmContinueCard>(find.byType(FilmContinueCard))
              .record
              .item
              .sourceId,
          other.sourceId,
        );
        await tester.pumpWidget(frame());
        await settle();
        await tester.runAsync(() async {
          await view.close();
          await otherView.close();
        });
      }
      final pointer = tester.getCenter(target());
      await tester.tap(target(), buttons: kSecondaryMouseButton);
      if (mode.startsWith('center-')) {
        await tester.tap(target(), buttons: kSecondaryMouseButton);
      }
      await settle();
      expect(find.text('删除并关闭播放器'), findsOneWidget);
      for (final entry in tester.widgetList<PopupMenuItem<String>>(
        find.byType(PopupMenuItem<String>),
      )) {
        expect(entry.child, isA<SPMenuItemContent>());
      }
      expect(
        find.descendant(
          of: find.widgetWithText(SPMenuItemContent, '刷新播放状态'),
          matching: find.byIcon(SPIcons.refresh),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.widgetWithText(SPMenuItemContent, '删除并关闭播放器'),
          matching: find.byIcon(SPIcons.delete),
        ),
        findsOneWidget,
      );
      final firstItem = tester.getRect(
        find.byType(PopupMenuItem<String>).first,
      );
      expect(firstItem.top, closeTo(pointer.dy + 8, 2));
      if (mode.startsWith('center-')) {
        await tester.tapAt(const Offset(1100, 800));
        await tester.pumpAndSettle();
        await tester.tap(target(), buttons: kSecondaryMouseButton);
        await settle();
        expect(find.text('删除并关闭播放器'), findsOneWidget);
        expect(find.text('删除并关闭播放器', skipOffstage: false), findsOneWidget);
      }
      await tester.tap(find.text('删除并关闭播放器'));
      await settle();
      if (!refused) {
        await pumpUntil(
          tester,
          () => target().evaluate().isEmpty,
          reason: 'Playback removal must commit and refresh the continue card',
        );
      }
      expect(target(), refused ? findsOneWidget : findsNothing);
      expect(find.byType(FilmContinueCard), findsNWidgets(refused ? 2 : 1));
      final histories = await tester.runAsync(
        () => app.filmPlaybackHistoryStore.loadAll(),
      );
      expect(histories!.any((h) => h.sessionId == 'target'), refused);
      final browser = await tester.runAsync(
        () => app.mediaLibraryStore!.playbackHistory(
          sourceId,
          audio: false,
          iso: mode == 'disc' || mode.startsWith('iso'),
        ),
      );
      expect(
        browser,
        hasLength(mode == 'disc' || mode.startsWith('iso') ? 1 : 2),
      );
      if (mode != 'disc' && !mode.startsWith('iso')) {
        expect(player.terminated, ['target']);
      }
      if (mode.startsWith('iso')) expect(isoPlayer.terminated, ['target-iso']);
      if (refused) {
        expect(
          find.text(
            mode == 'refused'
                ? '无法确认视频播放器身份，已保留会话且未终止进程'
                : '无法确认 ISO 播放器身份，已保留会话且未终止进程',
          ),
          findsOneWidget,
        );
        player.refuse = false;
        isoPlayer.refuse = false;
        await tester.tap(target(), buttons: kSecondaryMouseButton);
        await settle();
        await tester.tap(find.text('删除并关闭播放器'));
        await settle();
        for (var i = 0; i < 5 && target().evaluate().isNotEmpty; i++) {
          await settle();
        }
        expect(target(), findsNothing);
      }
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpWidget(frame());
      await settle();
      if (mode.startsWith('center-')) {
        await tester.tap(
          find.text(mode == 'center-continue' ? '继续播放' : '最近播放'),
        );
        await settle();
      }
      expect(target(), findsNothing);
      expect(find.byType(FilmContinueCard), findsOneWidget);
      final neighbor = find.byType(FilmContinueCard);
      await tester.tap(neighbor, buttons: kSecondaryMouseButton);
      await settle();
      expect(find.text('删除并关闭播放器'), findsOneWidget);
      await tester.tapAt(const Offset(1100, 800));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });
  }
}

class _GatedProgress implements PlaybackProgressReader {
  _GatedProgress(this.service, this.source);
  final PlaybackProgressReader service;
  final String source;
  final gate = Completer<void>();
  @override
  void addListener(void Function(PlaybackProgressChange) listener) =>
      service.addListener(listener);
  @override
  void removeListener(void Function(PlaybackProgressChange) listener) =>
      service.removeListener(listener);
  @override
  Future<PlaybackProgress?> getProgress(String url, {String? profileId}) async {
    if (profileId == source) await gate.future;
    return service.getProgress(url, profileId: profileId);
  }

  @override
  Future<PlaybackProgress?> getResumeProgress(
    String url, {
    String? profileId,
  }) async {
    if (profileId == source) await gate.future;
    return service.getResumeProgress(url, profileId: profileId);
  }
}

class _NoToken extends TmdbCredentialStore {
  @override
  Future<String?> read() async => null;
}

class _App extends AppState {
  _App(
    this.catalog, {
    required super.configStore,
    required super.playbackHistoryStore,
    required super.mediaLibraryStore,
    required super.progressService,
    required super.playerService,
    required super.isoPlaybackService,
  });
  final FilmCatalogController catalog;
  @override
  Future<FilmCatalogStore> getFilmCatalogStore() async =>
      (await getFilmCatalog()).store;
  @override
  Future<FilmCatalogController> getFilmCatalog() async => catalog;
}

class _Player extends ExternalPlayerService {
  _Player({required super.configStore});
  @override
  ExternalPlayerService forFilmLibrary(
    PlaybackProgressService progress,
    Directory watchLater,
  ) => this;
  bool refuse = false;
  final refreshed = <String>[];
  @override
  Future<void> refreshPlaybackStatus(String sessionId) async {
    refreshed.add(sessionId);
  }

  final terminated = <String>[];
  @override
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
  }) async {}
  @override
  Future<PlayerTerminationOutcome> terminateSession(String sessionId) async {
    terminated.add(sessionId);
    return refuse
        ? PlayerTerminationOutcome.refused
        : PlayerTerminationOutcome.terminated;
  }
}

class _PlaylistPlayer extends _Player {
  _PlaylistPlayer({required super.configStore});

  final launches = <(String, String, ImplicitVideoPlan)>[];

  @override
  Future<bool> isPlayerRunning([String? sessionId]) async => true;

  @override
  Future<bool> closeForFilmBoundary(
    String sessionId, {
    int? expectedPid,
  }) async => true;

  @override
  Future<PlayerLaunchResult> launchLocal({
    ImplicitVideoPlan? implicitPlan,
    required List<MediaEntry> entries,
    required String sourceId,
    String? sessionId,
    int playlistStart = 0,
    int? resumeSeconds,
    List<String?>? localFontDirectories,
    SeasonPlaybackEntries? nextSeason,
  }) async {
    launches.add((sourceId, entries.single.url, implicitPlan!));
    return PlayerLaunchResult(
      process: _PlaylistProcess(),
      args: const [],
      sessionId: sessionId!,
      launchEpoch: sessionId,
    );
  }
}

class _PlaylistProcess extends Fake implements Process {
  @override
  int get pid => 9876;
}

class _IsoPlayer extends IsoPlaybackService {
  _IsoPlayer({required super.configStore});
  @override
  Future<IsoPlaybackService> forFilmLibrary(
    StreamPathConfigStore config,
    Set<String> keys,
  ) async => this;
  bool refuse = false;
  final terminated = <String>[];
  @override
  Future<IsoPlaybackSessionSnapshot> sessionSnapshot(
    String? sessionDirectoryPath,
  ) async =>
      const IsoPlaybackSessionSnapshot(liveness: PlayerProcessLiveness.alive);
  @override
  Future<PlayerTerminationOutcome> terminateSession(
    String? sessionDirectoryPath,
  ) async {
    terminated.add(sessionDirectoryPath!);
    return refuse
        ? PlayerTerminationOutcome.refused
        : PlayerTerminationOutcome.terminated;
  }
}
