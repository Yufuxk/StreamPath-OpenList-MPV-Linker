import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';

import '../../data/local/film_catalog_store.dart';
import '../../data/models/film_catalog_item.dart';
import '../../data/models/film_relation_discovery.dart';
import 'bangumi_relation_provider.dart';
import 'film_relation_provider.dart';

/// 主影视库拥有任务，来源视图和详情页共用同一队列。
class FilmRelationDiscovery extends ChangeNotifier {
  FilmRelationDiscovery({
    required this.store,
    required List<FilmRelationProvider> providers,
    required this.isBusy,
    required this.activeSources,
    DateTime Function()? clock,
  }) : _providers = {for (final provider in providers) provider.id: provider},
       _clock = clock ?? DateTime.now {
    if (_providers.length != providers.length) {
      throw ArgumentError('Duplicate film discovery provider');
    }
  }

  final FilmCatalogStore store;
  final Map<String, FilmRelationProvider> _providers;
  Iterable<String> get providerIds => _providers.keys;
  BangumiFilmRelationProvider? get _bangumi =>
      _providers['bangumi'] is BangumiFilmRelationProvider
      ? _providers['bangumi'] as BangumiFilmRelationProvider
      : null;
  BangumiDatasetVersion? get bangumiVersion => _bangumi?.installedVersion;
  bool get canInstallBangumi => _bangumi != null;
  bool get bangumiWorking => _bangumiTask != null;
  bool bangumiPaused = false;
  BangumiInstallProgress? bangumiProgress;
  String? bangumiError;
  Future<void>? _bangumiTask;
  CancelToken? _bangumiToken;

  bool _installed(String id) =>
      id != 'bangumi' || _bangumi == null || bangumiVersion != null;

  final _enabledProviders = <String>{};
  bool providerEnabled(String id) => _enabledProviders.contains(id);
  final _suspendedProviders = <String>{};
  bool _canRun(String id) =>
      _active &&
      providerEnabled(id) &&
      _installed(id) &&
      !_suspendedProviders.contains(id);
  final Future<bool> Function() isBusy;
  final Set<String>? Function() activeSources;
  final DateTime Function() _clock;
  final _random = Random();

  final providerErrors = <String, String>{};

  bool enabled = false;
  bool paused = false;
  bool running = false;
  bool ready = false;
  String? lastError;
  FilmDiscoveryProgress progress = const FilmDiscoveryProgress();
  DateTime? _evidenceMeasuredAt;
  bool _evidenceDirty = false;

  StreamSubscription<FilmDiscoveryInput>? _inputs;
  final _waitingInputs = <FilmDiscoveryInput>[];
  Timer? _inputTimer;
  Timer? _wakeTimer;
  Future<void>? _inputTask;
  final _manualInputs = <Future<void>>{};
  Future<void>? _runTask;
  Future<void>? _startTask;
  bool _wakeRequested = false;
  CancelToken? _request;
  String? _runningProvider;
  int _nextProvider = 0;
  final _labels = <_LabelRequest>[];
  final _notBefore = <String, DateTime>{};
  bool _closed = false;
  int _suspended = 0;

  bool get _active =>
      ready && enabled && !paused && !_closed && _suspended == 0;

  Future<void> _loadPreferences() async {
    enabled = await store.filmDiscoveryEnabled();
    paused = await store.filmDiscoveryPaused();
    _enabledProviders.clear();
    _notBefore.clear();
    for (final id in providerIds) {
      if (await store.filmDiscoveryProviderEnabled(id)) {
        _enabledProviders.add(id);
      }
      if (await store.filmDiscoveryCooldown(id) case final due?) {
        _notBefore[id] = due;
      }
    }
  }

  Future<void> start() => _startTask ??= _start();

  Future<void> _start() async {
    if (_closed) return;
    try {
      await _bangumi?.restoreInstallation();
      await _reconcileBangumiScopedMappings();
    } on FileSystemException catch (error) {
      bangumiError = 'bangumiStorage';
      debugPrint('Bangumi storage failed: ${error.osError?.errorCode}');
    } on FormatException catch (error) {
      bangumiError = 'bangumiDataset';
      debugPrint('Bangumi index validation failed: ${error.message}');
    }
    await _loadPreferences();
    await _refresh();
    if (_closed) return;
    _inputs = store.filmDiscoveryInputs.listen(_receiveInput);
    ready = true;
    notifyListeners();
    _wake();
  }

  Future<void> setEnabled(bool value) async {
    if (enabled == value) return;
    if (!value) {
      enabled = false;
      _stop();
    }
    await store.setFilmDiscoveryEnabled(value);
    enabled = value;
    if (value) {
      await store.setFilmDiscoveryPaused(false);
      paused = false;
      _wake();
    } else {
      await _runTask;
    }
    _notify();
  }

  Future<void> setProviderEnabled(String id, bool value) async {
    if (!_providers.containsKey(id) ||
        providerEnabled(id) == value ||
        (value && !_installed(id))) {
      return;
    }
    await _withProviderSuspended(id, () async {
      await store.setFilmDiscoveryProviderEnabled(id, value);
      if (value) {
        _enabledProviders.add(id);
      } else {
        _enabledProviders.remove(id);
      }
    });
    if (value && enabled) await discover(providerId: id);
  }

  Future<BangumiDatasetOffer?> checkBangumiUpdate() =>
      _runBangumi((token) => _bangumi!.checkUpdate(token));

  Future<void> _reconcileBangumiScopedMappings() async {
    if (_closed || bangumiVersion == null) return;
    final version = bangumiVersion!;
    await store.reconcileBangumiScopedMappings(
      revision: version.revision,
      version: version.mapping,
      verifiedMappings: _bangumi!.verifiedScopedMappings,
    );
  }

  Future<bool> installBangumi(BangumiDatasetOffer offer) async {
    final firstInstall = bangumiVersion == null;
    final installed = await _runBangumi((token) async {
      var complete = false;
      var nextPlaybackCheck = DateTime.fromMillisecondsSinceEpoch(0);
      var nextProgress = DateTime.fromMillisecondsSinceEpoch(0);
      await _withProviderSuspended('bangumi', () async {
        Future<void> checkpoint() async {
          while (!token.isCancelled) {
            final now = _clock();
            if (!bangumiPaused &&
                (now.isBefore(nextPlaybackCheck) || !await isBusy())) {
              if (!now.isBefore(nextPlaybackCheck)) {
                nextPlaybackCheck = now.add(const Duration(seconds: 1));
              }
              return;
            }
            await Future.any([
              token.whenCancel,
              Future<void>.delayed(const Duration(seconds: 1)),
            ]);
          }
          throw token.cancelError!;
        }

        complete = await _bangumi!.install(
          offer,
          token,
          checkpoint: checkpoint,
          beforePublish: offer.mappingOnly
              ? () async {}
              : () => store.clearFilmDiscovery(provider: 'bangumi'),
          onProgress: (state) {
            bangumiProgress = state;
            final now = _clock();
            if (state.indexing || !now.isBefore(nextProgress)) {
              nextProgress = now.add(const Duration(milliseconds: 250));
              _notify();
            }
          },
        );
        if (complete && offer.mappingOnly) {
          await _reconcileBangumiScopedMappings();
        }
      });
      return complete;
    });
    if (installed != true || _closed) return false;
    if (firstInstall) {
      await setProviderEnabled('bangumi', true);
    } else if (!offer.mappingOnly && enabled && providerEnabled('bangumi')) {
      await discover(providerId: 'bangumi');
    }
    return true;
  }

  Future<T?> _runBangumi<T>(Future<T> Function(CancelToken) operation) async {
    if (_bangumi == null || _closed || _suspended != 0 || bangumiWorking) {
      return null;
    }
    final token = _bangumiToken = CancelToken();
    bangumiError = null;
    final task = operation(token);
    _bangumiTask = task.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    _notify();
    try {
      return await task;
    } on Exception catch (error) {
      if (!token.isCancelled) {
        bangumiError = switch (error) {
          FilmDiscoveryRequestException() => error.code,
          FileSystemException() => 'bangumiStorage',
          FormatException() => 'bangumiDataset',
          _ => 'bangumiNetwork',
        };
        debugPrint('Bangumi dataset failed: ${error.runtimeType}');
      }
      return null;
    } finally {
      _bangumiToken = null;
      _bangumiTask = null;
      bangumiPaused = false;
      bangumiProgress = null;
      _notify();
    }
  }

  void cancelBangumiInstall() => _bangumiToken?.cancel();

  void pauseBangumiInstall(bool value) {
    bangumiPaused = value;
    _notify();
  }

  Future<void> setPaused(bool value) async {
    if (paused == value) return;
    paused = value;
    if (value) _stop();
    await store.setFilmDiscoveryPaused(value);
    if (value) {
      await _runTask;
    } else {
      _wake();
    }
    _notify();
  }

  Future<void> discover({
    Set<String>? identities,
    String? sourceId,
    int? rootId,
    bool refresh = false,
    bool onlyFailed = false,
    String? providerId,
  }) async {
    if (!enabled || _closed || _suspended > 0) return;
    lastError = null;
    final job = _enqueueDiscovery(
      identities,
      sourceId,
      rootId,
      refresh,
      onlyFailed,
      providerId,
    );
    _manualInputs.add(job);
    try {
      await job;
    } finally {
      _manualInputs.remove(job);
    }
  }

  Future<void> _enqueueDiscovery(
    Set<String>? identities,
    String? sourceId,
    int? rootId,
    bool refresh,
    bool onlyFailed,
    String? providerId,
  ) async {
    for (final provider in _providers.values) {
      final id = provider.id;
      if (!_canEnqueue(id) || (providerId != null && providerId != id)) {
        continue;
      }
      await store.enqueueFilmDiscovery(
        provider: id,
        mediaTypes: _mediaTypes(provider),
        identities: identities,
        sourceId: sourceId,
        rootId: rootId,
        sourceIds: activeSources(),
        now: _clock(),
        priority: identities != null || rootId != null || sourceId != null,
        force: refresh || onlyFailed,
        onlyFailed: onlyFailed,
      );
    }
    await _refresh();
    _wake();
  }

  bool _canEnqueue(String id) =>
      enabled &&
      !_closed &&
      _suspended == 0 &&
      providerEnabled(id) &&
      _installed(id) &&
      !_suspendedProviders.contains(id);

  Set<FilmMediaType>? _mediaTypes(FilmRelationProvider provider) =>
      provider is FilmRelationScopedProvider ? provider.mediaTypes : null;

  Future<void> cancel({String? providerId}) {
    Future<void> operation() => store.cancelFilmDiscovery(provider: providerId);
    return providerId == null
        ? withSuspended(operation)
        : _withProviderSuspended(providerId, operation);
  }

  Future<void> clear({String? providerId}) {
    Future<void> operation() async {
      if (providerId == null) {
        _waitingInputs.clear();
        providerErrors.clear();
        lastError = null;
      } else {
        providerErrors.remove(providerId);
      }
      if ((providerId == null || providerId == 'bangumi') && _bangumi != null) {
        await _bangumi!.removeInstallation();
        await store.setFilmDiscoveryProviderEnabled('bangumi', false);
        _enabledProviders.remove('bangumi');
      }
      await store.clearFilmDiscovery(provider: providerId);
    }

    return providerId == null
        ? withSuspended(operation)
        : _withProviderSuspended(providerId, operation);
  }

  Future<void> _withProviderSuspended(
    String id,
    Future<void> Function() operation,
  ) async {
    _suspendedProviders.add(id);
    if (_runningProvider == id) _request?.cancel();
    _discardLabels(id);
    try {
      if (_runningProvider == id) await _runTask;
      await _inputTask;
      await Future.wait(_manualInputs);
      await operation();
    } finally {
      _suspendedProviders.remove(id);
      await _refresh(force: true);
      _wake();
    }
  }

  Future<T> withSuspended<T>(Future<T> Function() operation) async {
    ++_suspended;
    _stop();
    try {
      await _runTask;
      await _bangumiTask;
      await _inputTask;
      await Future.wait(_manualInputs);
      final result = await operation();
      await _loadPreferences();
      await _refresh(force: true);
      return result;
    } finally {
      --_suspended;
      _scheduleInputs();
      _wake();
    }
  }

  void _receiveInput(FilmDiscoveryInput input) {
    if (!enabled || _closed) return;
    _waitingInputs.add(input);
    _scheduleInputs();
  }

  void _scheduleInputs() {
    if (!enabled ||
        _closed ||
        _suspended > 0 ||
        _waitingInputs.isEmpty ||
        _inputTask != null ||
        _inputTimer?.isActive == true) {
      return;
    }
    _inputTimer = Timer(Duration.zero, () {
      final input = List<FilmDiscoveryInput>.of(_waitingInputs);
      _waitingInputs.clear();
      _inputTask = _addInputs(input).whenComplete(() {
        _inputTask = null;
        _scheduleInputs();
      });
    });
  }

  Future<void> _addInputs(List<FilmDiscoveryInput> inputs) async {
    try {
      final identities = {
        for (final input in inputs) ...?input.identities,
      }.toList();
      final workIds = {for (final input in inputs) ...?input.workIds}.toList();
      final roots = inputs
          .map((input) => input.rootId)
          .whereType<int>()
          .toSet();
      final sources = activeSources();
      final now = _clock();
      for (final provider in _providers.values) {
        final id = provider.id;
        final mediaTypes = _mediaTypes(provider);
        for (var offset = 0; offset < identities.length; offset += 100) {
          if (!_canEnqueue(id)) break;
          await store.enqueueFilmDiscovery(
            provider: id,
            mediaTypes: mediaTypes,
            identities: identities.skip(offset).take(100).toSet(),
            sourceIds: sources,
            now: now,
            reuseCached: true,
          );
        }
        for (var offset = 0; offset < workIds.length; offset += 100) {
          if (!_canEnqueue(id)) break;
          await store.enqueueFilmDiscovery(
            provider: id,
            mediaTypes: mediaTypes,
            workIds: workIds.skip(offset).take(100).toSet(),
            sourceIds: sources,
            now: now,
            reuseCached: true,
          );
        }
        for (final root in roots) {
          if (!_canEnqueue(id)) break;
          await store.enqueueFilmDiscovery(
            provider: id,
            mediaTypes: mediaTypes,
            rootId: root,
            sourceIds: sources,
            now: now,
            reuseCached: true,
          );
        }
      }
      await _refresh();
      _wake();
    } on Exception catch (error) {
      _recordStorageError(error);
    }
  }

  void _wake([Duration delay = Duration.zero]) {
    if (!_active) return;
    if (_runTask != null) {
      _wakeRequested = true;
      return;
    }
    _wakeTimer?.cancel();
    _wakeTimer = Timer(delay, () {
      Duration? next;
      _runTask = _run().then((delay) => next = delay).whenComplete(() {
        _runTask = null;
        final requested = _wakeRequested;
        _wakeRequested = false;
        if (requested) {
          _wake();
        } else if (next != null) {
          _wake(next!);
        }
      });
    });
  }

  Future<Duration?> _run() async {
    try {
      if (!_active) return null;
      final ids = providerIds.toList();
      final now = _clock();
      Duration? next;
      for (var offset = 0; offset < ids.length; offset++) {
        final index = (_nextProvider + offset) % ids.length;
        final id = ids[index];
        if (!_canRun(id)) continue;
        final labels = _labels
            .where((request) => request.provider == id)
            .firstOrNull;
        var due = labels == null
            ? await store.nextFilmDiscovery(provider: id)
            : now;
        if (due == null) continue;
        if (_notBefore[id] case final until? when until.isAfter(due)) {
          due = until;
        }
        if (due.isAfter(now)) {
          final wait = due.difference(now);
          if (next == null || wait < next) next = wait;
          continue;
        }
        if (await isBusy()) return const Duration(seconds: 5);
        if (!_canRun(id)) continue;
        _nextProvider = (index + 1) % ids.length;
        await _runProvider(_providers[id]!, now, labels);
        return const Duration(seconds: 1);
      }
      if (_evidenceDirty) await _refresh(force: true);
      return next;
    } on Exception catch (error) {
      if (_active) _recordStorageError(error);
      return null;
    }
  }

  Future<void> _runProvider(
    FilmRelationProvider provider,
    DateTime now,
    _LabelRequest? labels,
  ) async {
    final id = provider.id;
    final cancellation = _request = CancelToken();
    _runningProvider = id;
    final sources = activeSources();
    var expired = false;
    final deadline = Timer(const Duration(minutes: 2), () {
      expired = true;
      cancellation.cancel();
    });
    bool cancelled() =>
        cancellation.isCancelled ||
        !_canRun(id) ||
        !setEquals(sources, activeSources());
    running = true;
    _notify();
    final requests = <FilmDiscoveryJob, FilmDiscoveryLookup>{};
    try {
      if (labels != null) {
        _labels.remove(labels);
        try {
          final source = provider as FilmRelationLabelProvider;
          final result = await source.identityLabels(labels.ids, cancellation);
          if (!cancelled()) {
            await store.cacheFilmDiscoveryLabels(
              id,
              result,
              cancelled: cancelled,
            );
          }
          labels.completion.complete(!cancelled() && result.isNotEmpty);
        } on FilmDiscoveryRequestException catch (error) {
          if (!cancelled()) {
            await _retry(
              id,
              const [],
              error.code,
              error.retryable,
              error.retryAfter,
            );
          }
          labels.completion.complete(false);
        } on DioException {
          if (!cancelled() || (expired && _canRun(id))) {
            await _retry(
              id,
              const [],
              expired ? 'timeout' : 'network',
              true,
              null,
            );
          }
          labels.completion.complete(false);
        } finally {
          if (!labels.completion.isCompleted) labels.completion.complete(false);
        }
        return;
      }
      for (final job in await store.dueFilmDiscovery(now, provider: id)) {
        if (cancelled()) return;
        final work = await store.availableRelationWork(
          job.identity,
          sourceIds: sources,
          verified: true,
        );
        if (cancelled()) return;
        if (work == null ||
            work.tmdbId <= 0 ||
            (_mediaTypes(provider)?.contains(work.type) == false)) {
          await store.finishFilmDiscoveryJob(
            job,
            FilmDiscoveryState.skipped,
            now,
          );
        } else {
          requests[job] = (type: work.type, id: work.tmdbId);
        }
      }
      providerErrors.remove(id);
      lastError = null;
      await _discoverBatch(
        provider,
        requests,
        cancellation,
        sources,
        cancelled,
      );
    } on DioException {
      if (!cancelled() || (expired && _canRun(id))) {
        await _retry(
          id,
          requests.keys,
          expired ? 'timeout' : 'network',
          true,
          null,
        );
      }
    } on TimeoutException {
      if (!cancelled()) await _retry(id, requests.keys, 'timeout', true, null);
    } on FormatException {
      if (!cancelled()) {
        await _retry(id, requests.keys, 'invalidResponse', false, null);
      }
    } finally {
      deadline.cancel();
      _request = null;
      _runningProvider = null;
      running = false;
      await _refresh();
    }
  }

  Future<void> _discoverBatch(
    FilmRelationProvider provider,
    Map<FilmDiscoveryJob, FilmDiscoveryLookup> requests,
    CancelToken token,
    Set<String>? sources,
    bool Function() cancelled,
  ) async {
    if (requests.isEmpty || cancelled()) return;
    final id = provider.id;
    try {
      final previousOwners = await store.previousFilmDiscoveryOwners(
        id,
        requests.values,
      );
      if (cancelled()) return;
      final result = await provider.discover(
        requests.values.toList(),
        token,
        previousOwners: previousOwners,
      );
      if (cancelled()) return;
      await store.commitFilmDiscovery(
        provider: id,
        jobs: requests,
        result: result,
        now: _clock(),
        cancelled: cancelled,
        sourceIds: sources,
      );
      _evidenceDirty = true;
    } on FilmDiscoveryRequestException catch (error) {
      if (cancelled()) return;
      if (error.isolateItems && requests.length > 1) {
        final entries = requests.entries;
        final midpoint = requests.length ~/ 2;
        for (final part in [entries.take(midpoint), entries.skip(midpoint)]) {
          await _discoverBatch(
            provider,
            Map.fromEntries(part),
            token,
            sources,
            cancelled,
          );
          if (_notBefore[id]?.isAfter(_clock()) == true) break;
        }
      } else {
        await _retry(
          id,
          requests.keys,
          error.code,
          error.retryable,
          error.retryAfter,
        );
      }
    }
  }

  Future<void> _retry(
    String id,
    Iterable<FilmDiscoveryJob> jobs,
    String code,
    bool retry,
    Duration? after,
  ) async {
    lastError = code;
    providerErrors[id] = code;
    final attempt = jobs.fold(0, (attempt, job) => max(attempt, job.attempts));
    final delay = Duration(
      seconds: 4 * (1 << min(attempt, 3)) + _random.nextInt(4),
    );
    final timeout = after != null && after > delay ? after : delay;
    final now = _clock();
    if (retry) {
      final until = now.add(timeout);
      _notBefore[id] = until;
      await store.saveFilmDiscoveryCooldown(id, until.millisecondsSinceEpoch);
    }
    for (final job in jobs) {
      final waiting = retry && job.attempts < 2;
      await store.finishFilmDiscoveryJob(
        job,
        waiting ? FilmDiscoveryState.queued : FilmDiscoveryState.failed,
        now.add(waiting ? timeout : const Duration(hours: 1)),
        error: code,
      );
    }
  }

  void _recordStorageError(Exception error) {
    lastError = 'catalogStorageFailed';
    debugPrint('Film relationship discovery failed: ${error.runtimeType}');
    _notify();
  }

  Future<bool> loadCachedIdentityLabels(
    List<FilmIdentityCandidate> candidates,
  ) async {
    final waiting = <Future<bool>>[];
    for (final provider
        in _providers.values.whereType<FilmRelationLabelProvider>()) {
      if (!_canRun(provider.id)) continue;
      final ids = {
        for (final row in candidates)
          if (row.provider == provider.id && row.labels == null) row.externalId,
      };
      if (ids.isEmpty) continue;
      final request = _LabelRequest(provider.id, ids);
      _labels.add(request);
      waiting.add(request.completion.future);
    }
    if (waiting.isEmpty) return false;
    _wake();
    return (await Future.wait(waiting)).contains(true);
  }

  void _discardLabels([String? provider]) {
    _labels.removeWhere((request) {
      if (provider != null && request.provider != provider) return false;
      request.completion.complete(false);
      return true;
    });
  }

  Future<void> refreshReviewProgress() => _refresh(force: true);

  Future<void> _refresh({bool force = false}) async {
    final now = _clock();
    final measured = _evidenceMeasuredAt;
    final reuse =
        !force &&
        measured != null &&
        now.difference(measured) < const Duration(seconds: 5);
    progress = await store.filmDiscoveryProgress(
      sourceIds: activeSources(),
      enabledProviders: _enabledProviders,
      cached: reuse ? progress : null,
    );
    if (!reuse) {
      _evidenceMeasuredAt = now;
      _evidenceDirty = false;
    }
    _notify();
  }

  void _notify() {
    if (!_closed) notifyListeners();
  }

  void _stop() {
    _wakeTimer?.cancel();
    _inputTimer?.cancel();
    _request?.cancel();
    cancelBangumiInstall();
    _discardLabels();
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _stop();
    await _startTask;
    await _inputs?.cancel();
    await _inputTask;
    await Future.wait(_manualInputs);
    await _runTask;
    await _bangumiTask;
    for (final provider in _providers.values) {
      provider.close();
    }
    dispose();
  }
}

class _LabelRequest {
  _LabelRequest(this.provider, this.ids);
  final String provider;
  final Set<String> ids;
  final completion = Completer<bool>();
}
