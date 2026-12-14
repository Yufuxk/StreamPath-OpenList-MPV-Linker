import '../../data/models/film_collection.dart';
import '../../data/models/media_source.dart';
import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../../core/errors/app_exception.dart';
import '../../data/local/film_catalog_store.dart';
import '../../data/models/film_catalog_item.dart';
import '../../data/models/film_fast_task.dart';
import '../../domain/services/film_fast_task_runner.dart';
import '../../data/models/media_library_item.dart';
import '../../data/models/film_home_section.dart';
import '../../domain/repositories/media_directory_source.dart';
import '../../domain/services/film_catalog_image_cache.dart';
import '../../domain/services/film_catalog_matcher.dart';
import '../../domain/services/film_file_metadata.dart';
import '../../domain/services/film_catalog_scanner.dart';
import '../../domain/services/film_relation_discovery.dart';
import '../../domain/services/tmdb_metadata_service.dart';
import 'film_media_probe_controller.dart';
import '../../data/models/film_directory_exclusions.dart';

class FilmCatalogController extends ChangeNotifier {
  FilmCatalogController({
    required this.store,
    required this.tmdb,
    required this.images,
    required this.sourceFor,
    this.mediaProbe,
    this.ownedRelationDiscovery,
    this.serverRefresh,
    this.sourceId,
    this.mainLibrary = false,
    this.ownsResources = true,
    this.taskOwner,
    this.fullSpeedGuard,
    this.prepareFastSources,
    Future<FilmFileMetadata?> Function(FilmCatalogRoot)? filesFor,
    Duration scanRemoteInterval = const Duration(seconds: 1),
  }) : scanner = FilmCatalogScanner(store, remoteInterval: scanRemoteInterval),
       matcher = FilmCatalogMatcher(
         store,
         tmdb,
         filesFor: filesFor,
         artworkBytes: (path) async =>
             (await images.get(path, target: 'original')).readAsBytes(),
         logoBytes: (path) async =>
             (await images.get(path, target: 'original')).readAsBytes(),
       ) {
    store.addListener(_changed);
    tmdb.retryUntil.addListener(_notifyTaskProgress);
    mediaProbe?.addListener(_notify);
  }
  final FilmCatalogStore store;
  final TmdbMetadataService tmdb;
  final FilmCatalogImageCache images;
  final MediaDirectorySource Function(FilmCatalogRoot) sourceFor;
  final FilmCatalogScanner scanner;
  final FilmCatalogMatcher matcher;
  final FilmMediaProbeController? mediaProbe;
  final FilmRelationDiscovery? ownedRelationDiscovery;
  FilmRelationDiscovery? get relationDiscovery =>
      _taskOwner.ownedRelationDiscovery;
  final Future<void> Function(FilmCatalogRoot)? serverRefresh;
  final String? sourceId;
  final bool mainLibrary;
  final bool ownsResources;
  final FilmCatalogController? taskOwner;
  final Future<void> Function(Future<void> Function())? fullSpeedGuard;
  final Future<void> Function(List<FilmCatalogRoot>)? prepareFastSources;
  FilmCatalogController get _taskOwner => taskOwner ?? this;
  final _fastTaskState = ValueNotifier<FilmFastTask?>(null);
  ValueNotifier<FilmFastTask?> get fastTaskState =>
      taskOwner?.fastTaskState ?? _fastTaskState;
  bool get standardTasksActive =>
      _taskOwner._normalActivities > 0 || _taskOwner._normalScrapers > 0;
  FilmFastTaskRunner? _fastRunner;
  Future<void>? _fastLifecycle;
  Future<void>? _fastCancellation;
  bool _fastStopRequested = false;
  bool _fastCancelling = false;
  String? _fastTaskNotice;
  String? get fastTaskNotice => _taskOwner._fastTaskNotice;
  bool get fastTaskStopping => _taskOwner._fastStopRequested;
  bool get fastTaskCancelling => _taskOwner._fastCancelling;
  bool _startingFast = false;
  int _normalActivities = 0;
  int _normalScrapers = 0;
  int fastCompletion = 0;
  int _fastProcessed = 0, _fastMatched = 0;
  bool get fullSpeedActive =>
      _taskOwner._fastRunner != null || _taskOwner._startingFast;

  bool _restoredNormalScraping = false;
  Future<void> restoreNormalScraping() async {
    if (_restoredNormalScraping || standardTasksActive || fullSpeedActive) {
      return;
    }
    if (await store.fastTask() != null) return;
    _restoredNormalScraping = true;
    final generation = _scrapeGeneration;
    for (final root in await store.roots()) {
      if (sourceId != null && root.sourceId != sourceId) continue;
      final entries = await store.pendingNormalScraping(root.id);
      if (generation != _scrapeGeneration) return;
      if (entries.isEmpty || _closed) continue;
      _beginScrapeInput();
      try {
        scrapePaused = true;
        final session = await _scrapeSession(root);
        if (generation != _scrapeGeneration) return;
        for (final retry in [false, true]) {
          final batch = [
            for (final (entry, isRetry) in entries)
              if (retry == isRetry) entry,
          ];
          if (generation == _scrapeGeneration && batch.isNotEmpty) {
            await _queueScraping(session, batch, persist: false, retry: retry);
          }
        }
      } finally {
        _endScrapeInput();
      }
    }
  }

  Future<void> reloadFastTask() async {
    final task = await store.fastTask();
    _taskOwner.fastTaskState.value = task;
    if (task != null) {
      _fastProcessed = task.processed;
      _fastMatched = task.matched;
    }
    await restoreNormalScraping();
  }

  Future<void> startFastTask(
    List<FilmCatalogRoot> selected, {
    bool scrapeOnly = false,
    bool incremental = false,
    FilmScanScope? scope,
  }) {
    if (taskOwner != null) {
      return taskOwner!.startFastTask(
        selected,
        scrapeOnly: scrapeOnly,
        incremental: incremental,
        scope: scope,
      );
    }
    if (fullSpeedActive || fastTaskCancelling) {
      return Future.error(const FilmCatalogException('scanBusy'));
    }
    final task = _startFastTask(
      selected,
      scrapeOnly: scrapeOnly,
      incremental: incremental,
      scope: scope,
    );
    _fastLifecycle = task.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    return task;
  }

  Future<void> _startFastTask(
    List<FilmCatalogRoot> selected, {
    bool scrapeOnly = false,
    bool incremental = false,
    FilmScanScope? scope,
  }) async {
    if (_startingFast ||
        _fastRunner != null ||
        standardTasksActive ||
        tmdb.busy ||
        _writesSuspended ||
        _closed) {
      throw const FilmCatalogException('scanBusy');
    }
    if (selected.isEmpty ||
        selected.any((root) => root.sourceKind.isMediaServer) ||
        (scope != null &&
            (selected.length != 1 ||
                scope.rootId != selected.single.id ||
                !filmPathWithin(
                  filmPathKey(scope.path, selected.single.sourceKind),
                  filmPathKey(selected.single.path, selected.single.sourceKind),
                )))) {
      throw const FilmCatalogException('invalidPath');
    }
    _startingFast = true;
    _fastStopRequested = false;
    _fastTaskNotice = null;
    try {
      Future<void> operation() async {
        await prepareFastSources?.call(selected);
        _checkFastContinuation();
        final current = <FilmCatalogRoot>[];
        final snapshots = <Map<String, dynamic>>[];
        for (final selectedRoot in selected) {
          final root = await store.root(selectedRoot.id);
          if (root == null) throw const FilmCatalogException('staleScan');
          _checkFastContinuation();
          current.add(root);
          snapshots.add(
            await FilmFastTaskRunner.snapshot(
              store,
              matcher,
              root,
              sourceFor(root),
            ),
          );
        }
        _checkFastContinuation();
        await store.createFastTask(
          current,
          snapshots,
          scrapeOnly: scrapeOnly,
          incremental: incremental,
          scope: scope?.path,
        );
        await _runFastTask();
      }

      await (fullSpeedGuard == null ? operation() : fullSpeedGuard!(operation));
    } finally {
      _startingFast = false;
      await reloadFastTask();
      _notify();
    }
  }

  Future<void> resumeFastTask() {
    if (taskOwner != null) return taskOwner!.resumeFastTask();
    if (fullSpeedActive || fastTaskCancelling) {
      return Future.error(const FilmCatalogException('scanBusy'));
    }
    final task = _resumeFastTask();
    _fastLifecycle = task.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    return task;
  }

  Future<void> _resumeFastTask() async {
    if (fullSpeedActive ||
        standardTasksActive ||
        tmdb.busy ||
        _writesSuspended ||
        _closed) {
      throw const FilmCatalogException('scanBusy');
    }
    _startingFast = true;
    _fastStopRequested = false;
    _fastTaskNotice = null;
    try {
      Future<void> operation() async {
        final selected = <FilmCatalogRoot>[];
        for (final taskRoot in await store.fastRoots()) {
          final root = await store.root(taskRoot.rootId);
          if (root == null) {
            throw const FilmCatalogException('fastCheckpointChanged');
          }
          selected.add(root);
        }
        if (selected.isEmpty) return;
        await prepareFastSources?.call(selected);
        _checkFastContinuation();
        await _runFastTask();
      }

      await (fullSpeedGuard == null ? operation() : fullSpeedGuard!(operation));
    } finally {
      _startingFast = false;
      await reloadFastTask();
      _notify();
    }
  }

  void _checkFastContinuation() {
    if (_fastStopRequested || _closed) {
      throw const FilmCatalogException('cancelled');
    }
  }

  Future<void> _runFastTask() async {
    _checkFastContinuation();
    final runner = FilmFastTaskRunner(
      store: store,
      matcher: matcher,
      sourceFor: sourceFor,
      onProgress: reloadFastTask,
      onStop: images.stopFullSpeed,
    );
    _fastRunner = runner;
    images.beginFullSpeed();
    try {
      await runner.run();
      if (await store.fastTask() == null) {
        fastCompletion++;
        scrapeTotal = scrapeProcessed = _fastProcessed;
        scrapedCount = _fastMatched;
        scrapeCompletion++;
        _notify();
      }
    } finally {
      images.endFullSpeed();
      _fastRunner = null;
      await reloadFastTask();
      _refreshPending = false;
      await refresh();
    }
  }

  Future<void> pauseFastTask() async {
    final owner = _taskOwner;
    owner._fastStopRequested = true;
    owner._fastRunner?.stop();
    owner._notifyTaskProgress();
    // 退出等待准备、执行和解锁全部完成，错误仍交给原调用者。
    await owner._fastLifecycle;
  }

  Future<void> discardFastTask() async {
    if (fullSpeedActive) throw const FilmCatalogException('scanBusy');
    await store.discardFastTask();
    await reloadFastTask();
    await refresh();
  }

  void reportFastTaskNotice(String code) {
    final owner = _taskOwner;
    owner._fastTaskNotice = code;
    owner._notifyTaskProgress();
  }

  Future<void> cancelFastTask() {
    final owner = _taskOwner;
    return owner._fastCancellation ??= owner._cancelFastTask();
  }

  Future<void> _cancelFastTask() async {
    _fastCancelling = true;
    try {
      await pauseFastTask();
      await discardFastTask();
      reportFastTaskNotice('fastTaskCancelled');
    } on DatabaseException {
      reportFastTaskNotice('catalogStorageFailed');
    } finally {
      _fastCancelling = false;
      _fastCancellation = null;
      _notifyTaskProgress();
    }
  }

  FilmCatalogController forSource(String id) =>
      FilmCatalogController(
          store: store,
          tmdb: tmdb,
          images: images,
          sourceFor: sourceFor,
          serverRefresh: serverRefresh,
          filesFor: matcher.filesFor,
          sourceId: id,
          ownsResources: false,
          taskOwner: _taskOwner,
        )
        .._collectionBackdropMembers = _collectionBackdropMembers
        .._collectionBackdrops = _collectionBackdrops;
  List<FilmWork> works = [];
  List<FilmCatalogRoot> roots = [];
  List<FilmCatalogRoot> browseRoots = [];
  List<FilmCatalogRoot> get managementRoots {
    final projected = {
      for (final root in roots)
        if (root.sourceKind.isMediaServer &&
            root.path.startsWith('libraries/') &&
            root.status == 'completed')
          root.sourceId,
    };
    return roots
        .where(
          (root) =>
              !root.sourceKind.isMediaServer ||
              (root.path.startsWith('libraries/')
                  ? root.status == 'completed'
                  : !projected.contains(root.sourceId)),
        )
        .toList();
  }

  FilmDirectoryExclusions _directoryExclusions =
      const FilmDirectoryExclusions();
  List<FilmCatalogRoot> get enabledRoots =>
      roots.where((root) => root.enabled).toList();

  bool isItemEnabled(MediaLibraryItem item) =>
      (item.sourceKind.isMediaServer ||
          !_directoryExclusions.excludesPath(
            item.discRootPath ?? item.parentPath,
          )) &&
      !roots.any(
        (root) =>
            !root.enabled &&
            root.sourceId == item.sourceId &&
            filmPathWithin(
              filmPathKey(
                item.discRootPath ?? item.targetPath,
                root.sourceKind,
              ),
              filmPathKey(root.path, root.sourceKind),
            ),
      );
  List<FilmCollection> collections = [];
  final Map<String, String?> collectionCovers = {};
  // 主库与来源视图共享本次运行的选择，图片请求失败时仍保留原成员。
  Map<(String?, String), FilmWork?> _collectionBackdropMembers = {};
  Map<(String?, String), Future<({int workId, String? path, String? poster})?>>
  _collectionBackdrops = {};

  Future<({int workId, String? path, String? poster})?> collectionBackdrop(
    String collectionId,
  ) async {
    final key = (sourceId, collectionId);
    final request = _collectionBackdrops.putIfAbsent(
      key,
      () => _loadCollectionBackdrop(collectionId),
    );
    var completed = false;
    try {
      final backdrop = await request;
      completed = true;
      return backdrop;
    } finally {
      if (!completed && _collectionBackdrops[key] == request) {
        _collectionBackdrops.remove(key);
      }
    }
  }

  Future<({int workId, String? path, String? poster})?> _loadCollectionBackdrop(
    String collectionId,
  ) async {
    final key = (sourceId, collectionId);
    if (!_collectionBackdropMembers.containsKey(key)) {
      final members = await store.works(
        type: null,
        sourceId: sourceId,
        mainLibrary: mainLibrary,
        collectionId: collectionId,
        limit: -1,
      );
      final scraped = members
          .where(
            (work) =>
                work.tmdbId > 0 &&
                (work.backdropPath != null ||
                    work.posterPath != null ||
                    work.fetchedAt > 0),
          )
          .toList();
      final choices = scraped.isEmpty ? members : scraped;
      _collectionBackdropMembers[key] = choices.isEmpty
          ? null
          : choices[math.Random().nextInt(choices.length)];
    }
    final member = _collectionBackdropMembers[key];
    if (member == null) return null;
    var artwork = member;
    if (artwork.backdropPath == null) {
      final language = await store.language();
      var id = member.tmdbId;
      if (id <= 0) {
        final matches = await tmdb.search(
          member.type,
          member.originalTitle.isEmpty ? member.title : member.originalTitle,
          language,
          year: member.year,
        );
        if (matches.isEmpty) {
          throw const FilmCatalogException('metadataNotFound');
        }
        id = matches.first.tmdbId;
      }
      artwork = await tmdb.details(member.type, id, language);
    }
    return (
      workId: member.id,
      path: artwork.backdropPath,
      poster: artwork.posterPath,
    );
  }

  FilmMediaType? type;
  List<FilmWork> recentWorks = [], movies = [], series = [];
  FilmLibraryStatistics statistics = const FilmLibraryStatistics();
  final Map<int, FilmWork> rootCovers = {};
  final Map<int, File> rootCoverFiles = {};
  String query = '';
  int? rootId;
  String? sectionId;
  List<FilmHomeSection> homeSections = FilmHomeSection.defaults;
  Map<String, List<FilmWork>> sectionWorks = {};
  List<FilmCategory> categories = [];
  File? backgroundFile;
  int _backgroundRevision = 0;
  int get backgroundRevision => _taskOwner._backgroundRevision;

  void reloadBackground() {
    final owner = _taskOwner;
    owner._backgroundRevision++;
    owner._notify();
    if (owner != this) _notify();
  }

  final Map<int, String> _customCovers = {};
  FilmCatalogSortMode sortMode = FilmCatalogSortMode.title;
  FilmCatalogSortDirection sortDirection = FilmCatalogSortDirection.ascending;
  void setSort(FilmCatalogSortMode mode) {
    sortMode = mode;
    sortDirection = mode.defaultDirection;
  }

  void toggleSortDirection() {
    sortDirection = sortDirection == FilmCatalogSortDirection.ascending
        ? FilmCatalogSortDirection.descending
        : FilmCatalogSortDirection.ascending;
  }

  bool hasMore = false;
  bool loading = false;
  bool busy = false;
  bool cancelling = false;
  bool _closed = false;
  final _taskChanges = ChangeNotifier();
  Listenable get taskChanges => _taskChanges;
  int pendingCount = 0;
  int _queryGeneration = 0;
  (
    FilmMediaType?,
    String,
    int?,
    FilmCatalogSortMode,
    FilmCatalogSortDirection,
    String?,
  )?
  _loadedFilter;
  String? error;
  String? scanError;
  FilmScanProgress? progress;
  int scrapedCount = 0;
  int scrapeTotal = 0;
  int scrapeProcessed = 0;
  int scrapeCompletion = 0;
  bool scrapePaused = false;
  bool scrapeCancelling = false;
  int _scrapeGeneration = 0;
  String? scrapeError;
  final _scrapeQueue = Queue<_FilmScrapeJob>();
  final _scrapeRetryQueue = Queue<_FilmScrapeJob>();
  final _scrapeEvidenceQueue = Queue<_FilmScrapeJob>();
  final _scrapeFailed = Queue<_FilmScrapeJob>();
  String? _scrapeRetryError;
  bool get _scrapeQueuesEmpty =>
      _scrapeQueue.isEmpty &&
      _scrapeRetryQueue.isEmpty &&
      _scrapeEvidenceQueue.isEmpty &&
      _scrapeFailed.isEmpty;
  final _scrapeSessions = <int, Future<FilmScanMetadataSession>>{};
  final _scrapeSeen = <(int, String)>{};
  @visibleForTesting
  int get retainedScrapeSessionCount => _scrapeSessions.length;
  @visibleForTesting
  int get retainedScrapeEntryCount => _scrapeSeen.length;
  @visibleForTesting
  Future<int> retainedScrapeMatchCount() async {
    final sessions = await Future.wait(_scrapeSessions.values);
    return sessions.fold<int>(
      0,
      (count, session) => count + session.matches.length,
    );
  }

  int _scrapeInputs = 0;
  Future<void>? _scrapeTask;
  Future<void>? _scrapeCancellation;
  Completer<void>? _scrapeWake;
  bool get scraping =>
      _scrapeTask != null ||
      (_scrapeInputs > 0 && scrapeError != 'scrapeCancelled');
  bool isScrapingRoot(int id) => scraping && _scrapeSessions.containsKey(id);
  Timer? _refreshTimer;
  bool _refreshPending = false;
  Future<void>? _scanTask;
  bool _writesSuspended = false;
  Completer<void>? _scrapeBarrier;
  Future<T> withWritesSuspended<T>(Future<T> Function() operation) async {
    _writesSuspended = true;
    cancel();
    try {
      await _scanTask;
      await _scrapeCancellation;
      await _scrapeBarrier?.future;
      Future<T> guarded() =>
          mediaProbe?.withPlaybackPriority(operation) ?? operation();
      return await (relationDiscovery?.withSuspended(guarded) ?? guarded());
    } finally {
      _writesSuspended = false;
      _wakeScraping();
    }
  }

  void _notify() {
    if (_closed) return;
    notifyListeners();
    _taskChanges.notifyListeners();
  }

  void _notifyTaskProgress() {
    if (!_closed) _taskChanges.notifyListeners();
  }

  void _changed() {
    if (store.extraError != null) error = store.extraError;
    if (fullSpeedActive) {
      _refreshPending = true;
      return;
    }
    if (_closed || _writesSuspended) return;
    if (_refreshTimer?.isActive == true) return;
    _refreshTimer = Timer(const Duration(milliseconds: 150), () {
      if (loading) {
        _refreshPending = true;
      } else {
        unawaited(refresh());
      }
    });
  }

  Future<void> refresh({bool more = false, bool home = true}) async {
    if (_closed || (more && loading)) return;
    if (!more) _refreshTimer?.cancel();
    final generation = ++_queryGeneration;
    final requestedFilter = (
      type,
      query,
      rootId,
      sortMode,
      sortDirection,
      sectionId,
    );
    if (!more && _loadedFilter != requestedFilter) {
      works = [];
      hasMore = false;
    }
    loading = true;
    _notify();
    final offset = more ? works.length : 0;
    try {
      final rootList = (await store.roots())
          .where((root) => sourceId == null || root.sourceId == sourceId)
          .toList();
      final visibleRoots = await store.browseRoots(
        sourceId: sourceId,
        mainLibrary: mainLibrary,
      );
      final exclusions = await store.directoryExclusions();
      final statistics = more
          ? this.statistics
          : await store.statistics(
              sourceId: sourceId,
              mainLibrary: mainLibrary,
            );
      if (_closed || generation != _queryGeneration) return;
      if (rootId != null && !visibleRoots.any((r) => r.id == rootId)) {
        rootId = null;
      }
      final filter = (type, query, rootId, sortMode, sortDirection, sectionId);
      final pages = (works.length + 59) ~/ 60;
      final limit = !more && _loadedFilter == filter && pages > 1
          ? pages * 60
          : 60;
      final page = await store.works(
        sourceId: sourceId,
        mainLibrary: mainLibrary,
        type: type,
        query: query,
        rootId: rootId,
        sortMode: sortMode,
        sortDirection: sortDirection,
        offset: offset,
        limit: limit,
        sectionId: sectionId,
      );
      if (_closed || generation != _queryGeneration) return;
      works = more ? [...works, ...page] : page;
      _loadedFilter = filter;
      roots = rootList;
      browseRoots = visibleRoots;
      this.statistics = statistics;
      _directoryExclusions = exclusions;
      hasMore = page.length == limit;
      _notify();
      // 海报墙翻页和筛选不等待主页栏目与来源封面。
      if (more || !home) return;
      final count = await store.pendingCount(
        rootId: rootId,
        sourceId: sourceId,
        mainLibrary: mainLibrary,
      );
      final recent = await store.works(
        type: null,
        mainLibrary: mainLibrary,
        sortMode: FilmCatalogSortMode.added,
        sortDirection: FilmCatalogSortDirection.descending,
        limit: 30,
        sourceId: sourceId,
      );
      final filmMovies = await store.works(
        sourceId: sourceId,
        mainLibrary: mainLibrary,
        type: FilmMediaType.movie,
        limit: 30,
      );
      final filmSeries = await store.works(
        type: FilmMediaType.tv,
        mainLibrary: mainLibrary,
        limit: 30,
        sourceId: sourceId,
      );
      final sections = await store.homeSections();
      final extraWorks = <String, List<FilmWork>>{};
      for (final section in sections.where(
        (s) => s.enabled && s.id == 'daily',
      )) {
        extraWorks[section.id] = await store.works(
          sourceId: sourceId,
          mainLibrary: mainLibrary,
          type: null,
          sectionId: section.id,
          limit: 30,
        );
      }
      final categoryList = sections.any((s) => s.enabled && s.isCategoryGroup)
          ? await store.categories(sourceId: sourceId, mainLibrary: mainLibrary)
          : <FilmCategory>[];
      final filmCollections = await store.collections(
        sourceId: sourceId,
        mainLibrary: mainLibrary,
      );
      for (final collection in filmCollections) {
        collectionCovers[collection.id] = await store.collectionArtwork(
          collection,
        );
      }
      final background = await store.backgroundPath();
      for (final root in visibleRoots) {
        final custom = await store.customRootCover(root.id);
        if (custom != null) {
          _customCovers[root.id] = custom;
          rootCovers.remove(root.id);
          rootCoverFiles[root.id] = File(custom);
          continue;
        }
        if (_customCovers.remove(root.id) != null) {
          rootCoverFiles.remove(root.id);
        }
        if (rootCoverFiles[root.id] case final file?) {
          if (!await file.exists()) {
            rootCovers.remove(root.id);
            rootCoverFiles.remove(root.id);
          }
        }
        if (!rootCovers.containsKey(root.id)) {
          final files = <int, File>{};
          final cover = await store.chooseRootCover(
            root.id,
            isCached: (work) async {
              final backdrop = work.backdropPath == null
                  ? null
                  : await images.cached(work.backdropPath!, 'w342') ??
                        await images.cached(work.backdropPath!, 'w780') ??
                        await images.cached(work.backdropPath!, 'original');
              final poster =
                  backdrop ?? await images.cached(work.posterPath!, 'w342');
              if (poster == null) return false;
              files[work.id] = poster;
              return true;
            },
          );
          if (cover != null) {
            rootCovers[root.id] = cover;
            rootCoverFiles[root.id] = files[cover.id]!;
          }
        }
      }
      if (_closed || generation != _queryGeneration) return;
      final rootIds = visibleRoots.map((root) => root.id).toSet();
      rootCovers.removeWhere((id, _) => !rootIds.contains(id));
      rootCoverFiles.removeWhere((id, _) => !rootIds.contains(id));
      _customCovers.removeWhere((id, _) => !rootIds.contains(id));
      roots = rootList;
      pendingCount = count;
      recentWorks = recent;
      movies = filmMovies;
      series = filmSeries;
      homeSections = sections;
      collections = filmCollections;
      sectionWorks = extraWorks;
      categories = categoryList;
      backgroundFile = background == null || background.isEmpty
          ? null
          : File(background);
      hasMore = page.length == limit;
    } on DatabaseException {
      error = 'catalogStorageFailed';
      hasMore = false;
    } finally {
      if (generation == _queryGeneration) {
        loading = false;
        _notify();
        if (_refreshPending) {
          _refreshPending = false;
          _changed();
        }
      }
    }
  }

  /// 只转换外部 I/O 错误；内部编程错误仍明确失败。
  Future<bool> run(
    Future<void> Function() action, {
    bool clearError = true,
    ValueChanged<String>? onError,
  }) async {
    if (clearError && onError == null) {
      error = null;
      _notify();
    }
    void report(String code) {
      if (onError == null) {
        error = code;
      } else {
        onError(code);
      }
    }

    try {
      await action();
      return true;
    } on FilmCatalogException catch (e) {
      report(e.code);
      return false;
    } on AppException {
      report('sourceUnavailable');
      return false;
    } on FileSystemException {
      report('catalogStorageFailed');
      return false;
    } on DatabaseException {
      report('catalogStorageFailed');
      return false;
    } finally {
      if (onError == null) _notify();
    }
  }

  Future<void> scan(
    FilmCatalogRoot root, {
    bool incremental = false,
    FilmScanScope? scope,
    FilmTaskExecutionMode executionMode = FilmTaskExecutionMode.standard,
  }) => scanRoots(
    [root],
    incremental: incremental,
    scope: scope,
    executionMode: executionMode,
  );

  Future<void> scanRoots(
    List<FilmCatalogRoot> roots, {
    bool incremental = false,
    FilmScanScope? scope,
    FilmTaskExecutionMode executionMode = FilmTaskExecutionMode.standard,
  }) async {
    if (executionMode == FilmTaskExecutionMode.fullSpeed) {
      return startFastTask(roots, incremental: incremental, scope: scope);
    }
    if (fullSpeedActive || await _ownsFastRoots(roots)) {
      scanError = 'fastTaskPending';
      _notify();
      return;
    }
    if (busy || _writesSuspended) {
      scanError = 'scanBusy';
      _notify();
      return;
    }
    busy = true;
    cancelling = false;
    scanError = null;
    final scrapeGeneration = _scrapeGeneration;
    final queueMetadata = !scrapeCancelling;
    _notify();
    _beginScrapeInput();
    final task = () async {
      try {
        final syncedServers = <String>{};
        for (final selected in roots) {
          if (cancelling || _closed) break;
          final root = await store.root(selected.id);
          if (cancelling || _closed) break;
          if (root == null) continue;
          progress = FilmScanProgress(root.id, 0, 0, root.path);
          _notify();
          await run(() async {
            if (root.sourceKind.isMediaServer) {
              if (syncedServers.add(root.sourceId)) await serverRefresh!(root);
              return;
            }
            final source = sourceFor(root);
            final metadata =
                queueMetadata && scrapeGeneration == _scrapeGeneration
                ? await _scrapeSession(root)
                : null;
            if (cancelling || _closed) return;
            await scanner.scan(
              root,
              source,
              incremental: incremental,
              scope: scope,
              onProgress: (value) {
                progress = value;
                _notifyTaskProgress();
              },
              onEntries: (entries) async {
                if (metadata != null && scrapeGeneration == _scrapeGeneration) {
                  await _queueScraping(metadata, entries);
                }
              },
            );
            await store.reconcilePlaylists(sourceId: root.sourceId);
          }, onError: (code) => scanError = code);
        }
      } finally {
        if (cancelling && scanError == null && !_closed) {
          scanError = 'cancelled';
        }
        _endScrapeInput();
        busy = false;
        progress = null;
        cancelling = false;
        await refresh();
        _notify();
      }
    }();
    // 扫描错误交给调用方，资源清理只等待任务结束。
    _scanTask = task.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    await task;
  }

  void cancel() {
    cancelling = true;
    scanner.cancel();
    _notify();
  }

  void _beginScrapeInput() {
    _taskOwner._normalActivities++;
    if (!scraping) {
      scrapeTotal = scrapeProcessed = scrapedCount = 0;
      scrapePaused = false;
      scrapeError = null;
      _scrapeSessions.clear();
      _scrapeSeen.clear();
    }
    _scrapeInputs++;
    _notify();
  }

  void _endScrapeInput() {
    _taskOwner._normalActivities--;
    _scrapeInputs--;
    _wakeScraping();
    _releaseFinishedScraping();
    _notify();
  }

  void _releaseFinishedScraping() {
    if (_scrapeInputs == 0 && _scrapeTask == null && _scrapeQueuesEmpty) {
      _scrapeSessions.clear();
      _scrapeSeen.clear();
    }
  }

  Future<FilmScanMetadataSession> _scrapeSession(FilmCatalogRoot root) =>
      _scrapeSessions.putIfAbsent(
        root.id,
        () => matcher.scanSession(
          root,
          cancelled: () => _closed || scrapePaused || scrapeCancelling,
        ),
      );

  Future<void> _queueScraping(
    FilmScanMetadataSession session,
    List<FilmScanEntry> entries, {
    bool persist = true,
    bool retry = false,
  }) async {
    if (_closed || scrapeCancelling) return;
    final generation = _scrapeGeneration;
    if (persist) {
      await store.enqueueNormalScraping(
        session.root,
        entries
            .where(
              (entry) => !_scrapeSeen.contains((session.root.id, entry.path)),
            )
            .toList(),
      );
    }
    if (generation != _scrapeGeneration) return;
    if (!session.enabled) {
      scrapeError = session.error ?? 'noToken';
      _notify();
      return;
    }
    final queue = retry ? _scrapeRetryQueue : _scrapeQueue;
    for (final entry in entries) {
      if (_scrapeSeen.add((session.root.id, entry.path))) {
        queue.add(_FilmScrapeJob(session, entry));
        scrapeTotal++;
      }
    }
    if (_scrapeTask == null && !_scrapeQueuesEmpty) {
      _startScraping();
    }
    _wakeScraping();
    _notify();
  }

  void _startScraping() {
    _taskOwner._normalScrapers++;
    _scrapeTask = _scrape().whenComplete(() {
      _taskOwner._normalScrapers--;
      _scrapeTask = null;
      if (!_closed &&
          !scrapeCancelling &&
          scrapeProcessed > 0 &&
          _scrapeInputs == 0 &&
          _scrapeQueuesEmpty) {
        scrapeCompletion++;
      }
      _releaseFinishedScraping();
      _notify();
    });
    unawaited(_scrapeTask!);
  }

  void _wakeScraping() {
    _scrapeWake?.complete();
    _scrapeWake = null;
  }

  /// 用户暂停和 TMDB 错误只影响刮削队列，不影响目录扫描。
  void toggleScraping() {
    if (scrapePaused) {
      _scrapeRetryQueue.addAll(_scrapeFailed);
      _scrapeFailed.clear();
      _scrapeRetryError = null;
      for (final queue in [_scrapeQueue, _scrapeRetryQueue]) {
        for (final job in queue) {
          job.session.resume();
        }
      }
      scrapeError = null;
      scrapePaused = false;
      _wakeScraping();
    } else {
      scrapePaused = true;
      tmdb.pauseStandardRequests();
    }
    _notify();
  }

  Future<void> cancelScraping() async {
    if (!scraping && !scrapeCancelling) return;
    await (_scrapeCancellation ??= _cancelScraping());
  }

  Future<void> _cancelScraping() async {
    scrapeCancelling = true;
    _scrapeGeneration++;
    final roots = _scrapeSessions.keys.toList();
    _taskOwner._normalActivities++;
    tmdb.pauseStandardRequests();
    _wakeScraping();
    _notify();
    try {
      await _scrapeTask;
      await store.discardNormalScraping(roots);
      _scrapeQueue.clear();
      _scrapeRetryQueue.clear();
      _scrapeEvidenceQueue.clear();
      _scrapeFailed.clear();
      _scrapeSessions.clear();
      _scrapeSeen.clear();
      _scrapeRetryError = null;
      scrapePaused = false;
      scrapeError = 'scrapeCancelled';
    } on DatabaseException {
      scrapeError = 'catalogStorageFailed';
      scrapePaused = true;
    } finally {
      _taskOwner._normalActivities--;
      scrapeCancelling = false;
      _scrapeCancellation = null;
      if (!_closed && !_scrapeQueuesEmpty && _scrapeTask == null) {
        _startScraping();
      }
      _notify();
    }
  }

  Future<void> _scrape() async {
    while (!_closed && !scrapeCancelling) {
      if (_scrapeInputs == 0 && _scrapeEvidenceQueue.isNotEmpty) {
        _scrapeQueue.addAll(_scrapeEvidenceQueue);
        _scrapeEvidenceQueue.clear();
      }
      if (_scrapeInputs == 0 && _scrapeQueuesEmpty) {
        if (scrapedCount > 0) {
          for (final rootId in _scrapeSessions.keys.toList()) {
            await matcher.resolveConflicts(rootId);
            await matcher.assignExtras(rootId);
          }
          if (await store.matcherVersion() <
              FilmCatalogMatcher.matchingVersion) {
            await store.setMatcherVersion(FilmCatalogMatcher.matchingVersion);
          }
        }
        await store.reconcilePlaylists();
        if (_scrapeInputs > 0 || !_scrapeQueuesEmpty) continue;
        return;
      }
      final retry = _scrapeQueue.isEmpty;
      final queue = retry ? _scrapeRetryQueue : _scrapeQueue;
      if (_writesSuspended || scrapePaused || (retry && _scrapeInputs > 0)) {
        _scrapeWake = Completer<void>();
        await _scrapeWake!.future;
        continue;
      }
      if (queue.isEmpty) {
        scrapeError = _scrapeRetryError;
        scrapePaused = true;
        _notify();
        continue;
      }
      final job = queue.first;
      _scrapeBarrier = Completer<void>();
      try {
        final jobs = <_FilmScrapeJob>[];
        final matches = <String, FilmScanMatch>{};
        // 完整作品资料只在当前提交批内复用，后续批次重新读取。
        final works = <int, FilmWork?>{};
        final preparation = Stopwatch()..start();
        final limit =
            job.session.root.type == FilmMediaType.tv &&
                job.session.files?.localMode != true
            ? 12
            : 1;
        final candidates = queue.take(limit).toList();
        (String, String)? failure;
        try {
          for (final next in candidates) {
            if (next.session != job.session ||
                next.entry.parentPath != job.entry.parentPath ||
                (jobs.isNotEmpty &&
                    (_closed ||
                        _writesSuspended ||
                        scrapePaused ||
                        preparation.elapsedMilliseconds >= 16))) {
              break;
            }
            final key = filmPathKey(
              next.entry.path,
              next.session.root.sourceKind,
            );
            final failures = await next.session.prepare(
              [next.entry],
              workCache: works,
              inputComplete: _scrapeInputs == 0,
            );
            final code = failures[key];
            if (_closed ||
                scrapePaused ||
                scrapeCancelling ||
                code == 'cancelled') {
              break;
            }
            if (code != null) {
              failure = (key, code);
              break;
            }
            final match = next.session.matches[key];
            // 每个 NFO 可能更新同一作品资料，保持逐项保存与合并顺序。
            if (match?.origin == 'nfo' && jobs.isNotEmpty) break;
            jobs.add(next);
            if (match != null) matches[key] = match;
            if (match?.origin == 'nfo') break;
          }
        } finally {
          // 已准备好的前缀独立提交；错误项与剩余输入保留在队列中。
          if (jobs.isNotEmpty) {
            await store.completeNormalScraping(
              job.session.root.id,
              jobs
                  .map(
                    (job) => filmPathKey(
                      job.entry.path,
                      job.session.root.sourceKind,
                    ),
                  )
                  .toList(),
              matches,
            );
            scrapedCount += matches.length;
            for (var i = 0; i < jobs.length; i++) {
              queue.removeFirst();
            }
            job.session.releaseCommitted(
              jobs.map(
                (job) =>
                    filmPathKey(job.entry.path, job.session.root.sourceKind),
              ),
            );
            scrapeProcessed += jobs.length;
            _notifyTaskProgress();
          }
        }
        if (failure case (final key, final code)) {
          if (code == FilmScanMetadataSession.needsEvidence) {
            await store.waitForNormalScrapeEvidence(job.session.root.id, key);
            _scrapeEvidenceQueue.add(queue.removeFirst());
            continue;
          }
          if (!FilmScanMetadataSession.canRetryAtQueueEnd(code)) {
            throw FilmCatalogException(code);
          }
          await store.deferNormalScraping(
            job.session.root.id,
            key,
            retry: retry,
          );
          final failed = queue.removeFirst();
          if (retry) {
            _scrapeFailed.add(failed);
            _scrapeRetryError ??= code;
          } else {
            _scrapeRetryQueue.add(failed);
          }
        }
      } on DatabaseException {
        scrapeError = 'catalogStorageFailed';
        scrapePaused = true;
        _notify();
      } on FilmCatalogException catch (error) {
        scrapeError = error.code;
        scrapePaused = true;
        _notify();
      } on AppException {
        scrapeError = 'nfoReadFailed';
        scrapePaused = true;
        _notify();
      } finally {
        _scrapeBarrier!.complete();
        _scrapeBarrier = null;
      }
    }
  }

  /// 对现有清单独立刮削，不重新读取媒体来源目录。
  Future<bool> _ownsFastRoots(List<FilmCatalogRoot> roots) async {
    for (final root in roots) {
      if (await store.fastOwnsRoot(root.id)) return true;
    }
    return fullSpeedActive;
  }

  Future<void> scrape(
    FilmCatalogRoot root, {
    bool incremental = false,
    FilmTaskExecutionMode executionMode = FilmTaskExecutionMode.standard,
  }) async {
    if (executionMode == FilmTaskExecutionMode.fullSpeed) {
      return startFastTask([root], scrapeOnly: true, incremental: incremental);
    }
    if (fullSpeedActive || await _ownsFastRoots([root])) {
      scrapeError = 'fastTaskPending';
      _notify();
      return;
    }
    if (_closed ||
        scrapeCancelling ||
        isScrapingRoot(root.id) ||
        (incremental && root.type == FilmMediaType.movie)) {
      return;
    }
    _beginScrapeInput();
    final generation = _scrapeGeneration;
    try {
      final exclusions = await store.directoryExclusions();
      await store.pruneExcludedDirectories(root, exclusions);
      final session = await _scrapeSession(root);
      if (generation != _scrapeGeneration) return;
      await store.seedNormalScraping(root.id, incremental: incremental);
      var afterId = 0;
      while (!_closed && generation == _scrapeGeneration) {
        final batch = await store.scrapeEntries(
          root.id,
          afterId: afterId,
          incremental: incremental,
        );
        if (batch.isEmpty || generation != _scrapeGeneration) break;
        afterId = batch.last.$1;
        await _queueScraping(session, [
          for (final row in batch) row.$2,
        ], persist: false);
      }
    } on FilmCatalogException catch (cause) {
      if (generation == _scrapeGeneration) scrapeError = cause.code;
    } on DatabaseException {
      if (generation == _scrapeGeneration) scrapeError = 'catalogStorageFailed';
    } finally {
      _endScrapeInput();
    }
  }

  Future<void> waitForScraping() async => _scrapeTask;

  Future<void> close() async {
    if (taskOwner == null) await (_fastCancellation ?? pauseFastTask());
    _closed = true;
    ++_queryGeneration;
    _refreshTimer?.cancel();
    store.removeListener(_changed);
    tmdb.retryUntil.removeListener(_notifyTaskProgress);
    mediaProbe?.removeListener(_notify);
    await ownedRelationDiscovery?.close();
    await mediaProbe?.close();
    cancel();
    _wakeScraping();
    if (ownsResources) {
      tmdb.close();
      images.close();
    }
    try {
      await scanner.shutdown();
      await _scanTask;
      await _scrapeCancellation;
      await _scrapeTask;
    } finally {
      _scrapeQueue.clear();
      _scrapeRetryQueue.clear();
      _scrapeEvidenceQueue.clear();
      _scrapeFailed.clear();
      _scrapeSessions.clear();
      _scrapeSeen.clear();
      if (ownsResources) await store.close();
      _fastTaskState.dispose();
      _taskChanges.dispose();
      super.dispose();
    }
  }
}

class _FilmScrapeJob {
  const _FilmScrapeJob(this.session, this.entry);
  final FilmScanMetadataSession session;
  final FilmScanEntry entry;
}

/// 错误键只在界面层翻译，不保存底层异常或敏感请求。
String filmCatalogErrorText(String code) => switch (code) {
  'invalidFilmRelation' => '作品关联无效或目标已不可用',
  'filmRelationConflict' => '关系或顺序已更新，请重新打开后编辑',
  'metadataTitleRequired' => '标题不能为空',
  'metadataInvalidNumber' => '年份、评分或时长格式不正确',
  'metadataInvalidDate' => '日期格式不正确或与年份不一致',
  'metadataPersonNameRequired' => '人员姓名不能为空',
  'imageDownloadTimeout' => '图片下载超时',
  'imageDownloadFailed' => '图片下载失败，请检查网址或网络',
  'versionConflict' => '同一版本不能包含同一集的多个文件，请分别设置版本归属',
  'playlistMissing' => '播放列表已删除',
  'playlistEmpty' => '播放列表为空',
  'invalidPlaylistName' => '请输入播放列表名称',
  'serverPlaylistUnavailable' => '服务器播放列表不可访问，已保留原有成员',
  'overlappingRoot' => '同一来源的影视目录不能相同或互相包含',
  'invalidPath' => '目录条目路径无效或超出所选来源',
  'sourceUnavailable' => '来源不可用，请在文件夹中重新挂载',
  'connectionConfigFailed' => '来源配置无效或无法保存',
  'sourceNativeUnavailable' => '原生存储组件不可用，请检查应用完整安装',
  'sourceConnectionFailed' || 'serverConnectionFailed' => '来源连接失败，请检查地址和凭据',
  'sourceRangeUnsupported' => '该来源不支持随机读取，无法播放',
  'sourceReadOnly' => '来源为只读或尚未允许写回',
  'sourceCreateUnsupported' => '该来源不支持安全创建文件，已禁用自动写回',
  'sourceReadFailed' ||
  'sourceFileMissing' ||
  'sourceListingUnsupported' => '来源文件读取失败',
  'serverAuthenticationFailed' => '服务器认证失败，请重新登录',
  'serverPermissionDenied' => '当前账号无权访问服务器内容',
  'serverRedirectUnsupported' => '服务器媒体地址发生重定向，请检查连接地址',
  'serverDirectPlayUnavailable' => '服务器未提供可直接播放的版本',
  'sourcePlaybackActive' => '来源正在播放，请结束播放后修改连接',
  'directoryReadFailed' => '读取目录失败，已保留上一份完整清单',
  'fastTaskPending' => '请先恢复或放弃未完成的全速任务',
  'fastCheckpointChanged' => '来源或刮削设置已变化，请放弃断点后重新启动任务',
  'fastTaskFailed' => '全速任务发生内部错误，任务进度已保留',
  'fastSourceAuthenticationFailed' => '来源服务器认证失败，请检查连接设置后恢复任务',
  'fastSourceRateLimited' => '来源服务器限制了请求，请稍后恢复任务',
  'fastSourceConnectionFailed' => '来源服务器连接失败或响应超时，请检查网络及连接设置',
  'fullSpeedPlaybackBlocked' => '全速任务运行期间无法开始播放',
  'fullSpeedStartBlocked' => '请等待播放、播放准备及其他后台任务结束后再启动全速模式',
  'scanBusy' => '请等待当前影视目录扫描完成',
  'cancelled' => '扫描已取消，原清单保持不变',
  'scrapeCancelled' => '刮削已取消',
  'fastTaskCancelled' => '全速任务已取消',
  'staleScan' => '扫描已失效，未提交清单',
  'interrupted' => '上次扫描中断，原清单保持不变',
  'unsupportedDirectory' => '影视库暂不收录 DVD 结构',
  'probeUnavailable' => '媒体探测组件不可用，请检查应用完整安装',
  'probeFailed' => '视频信息探测失败，可手动重试',
  'probeTimeout' => '视频信息探测超时，已停止读取',
  'probeRangeUnsupported' => '服务器未正确支持 Range，已停止探测',
  'probeSourceChanged' => '媒体内容在探测期间发生变更，已停止读取',
  'probeBudgetExceeded' => '蓝光探测达到读取上限，已停止读取',
  'probePlaybackOnly' => 'STRM 参数在播放时获取',
  'catalogStorageFailed' => '影视目录库操作失败',
  'invalidImport' => '导入包无效、损坏或包含不安全路径',
  'importRecoveryRequired' => '导入恢复尚未完成，请重新启动软件',
  'importPlaybackActive' => '播放器运行期间不能导入播放状态',
  'noToken' => '请先保存 TMDB Read Access Token',
  'invalidToken' => 'TMDB 凭据无效，请修改后验证',
  'credentialStoreFailed' => '无法访问 Windows 凭据管理器',
  'rateLimited' => 'TMDB 请求受限，请稍后手动重试',
  'metadataNotFound' => 'TMDB 中不存在该作品 ID',
  'metadataRequestFailed' => 'TMDB 请求失败，已保留现有元数据',
  'metadataTimeout' => 'TMDB 连接超时，请检查网络和系统代理',
  'metadataConnectionFailed' => '无法连接 TMDB，请检查网络和系统代理',
  'metadataTlsFailed' => 'TMDB 安全连接失败，请检查网络和证书',
  'systemProxyFailed' => '无法读取 Windows 系统代理设置',
  'invalidMetadata' => 'TMDB 返回的元数据无效',
  'invalidNfo' => '本地 NFO 格式无效，请检查文件',
  'nfoReadFailed' => '本地元数据读取失败，请检查来源权限',
  'metadataWriteFailed' => '库内匹配已保存，但 NFO 或图片写回失败',
  'staleMatch' => '文件关联已更改，请重新打开纠错窗口',
  'wrongMediaType' => '作品类型与影视目录类型不一致',
  'mixedRootHasResources' => '已有资源的混合目录不能切换为单一类型',
  'invalidEpisode' => '季集编号无效或文件尚未匹配同一剧集',
  'imageTooLarge' => '图片超过下载大小限制',
  'invalidImage' || 'imageFailed' => '图片读取失败，可手动重试',
  'imagePickerFailed' => '无法打开 Windows 图片选择器',
  'imageBusy' => '图片下载中，请稍后清理图片缓存',
  _ => '影视目录库操作失败',
};
