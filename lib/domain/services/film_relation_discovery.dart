import 'dart:async';
import 'dart:math';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';

import '../../data/local/film_catalog_store.dart';
import '../../data/models/film_relation_discovery.dart';
import 'film_relation_provider.dart';

/// 主影视库拥有任务，来源视图和详情页共用同一队列。
class FilmRelationDiscovery extends ChangeNotifier {
  FilmRelationDiscovery({
    required this.store,
    required this.provider,
    required this.isBusy,
    required this.activeSources,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  final FilmCatalogStore store;
  final FilmRelationProvider provider;
  final Future<bool> Function() isBusy;
  final Set<String>? Function() activeSources;
  final DateTime Function() _clock;
  final _random = Random();

  static const _providerDue = 'film_relation_discovery_provider_due';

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
  bool _wakeRequested = false;
  CancelToken? _request;
  final _labelRequests = <CancelToken>{};
  DateTime? _notBefore;
  bool _closed = false;
  int _suspended = 0;

  bool get _active =>
      ready && enabled && !paused && !_closed && _suspended == 0;

  Future<void> start() async {
    enabled = await store.filmDiscoveryEnabled();
    paused = await store.filmDiscoveryPaused();
    if (await store.preference(_providerDue) case final int due) {
      _notBefore = DateTime.fromMillisecondsSinceEpoch(due);
    }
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
  }) async {
    if (!enabled || _closed) return;
    lastError = null;
    final job = _enqueueDiscovery(identities, sourceId, rootId, refresh);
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
  ) async {
    await store.enqueueFilmDiscovery(
      identities: identities,
      sourceId: sourceId,
      rootId: rootId,
      sourceIds: activeSources(),
      now: _clock(),
      priority: identities != null || rootId != null || sourceId != null,
      force: refresh,
    );
    await _refresh();
    _wake();
  }

  Future<void> cancel() => withSuspended(() async {
    await store.cancelFilmDiscovery();
    await _refresh();
  });

  Future<void> clear() => withSuspended(() async {
    _waitingInputs.clear();
    await store.clearFilmDiscovery();
    lastError = null;
    await _refresh(force: true);
  });

  Future<T> withSuspended<T>(Future<T> Function() operation) async {
    ++_suspended;
    _stop();
    try {
      await _runTask;
      await _inputTask;
      await Future.wait(_manualInputs);
      return await operation();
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
      for (var offset = 0; offset < identities.length; offset += 100) {
        await store.enqueueFilmDiscovery(
          identities: identities.skip(offset).take(100).toSet(),
          sourceIds: sources,
          now: now,
          reuseCached: true,
        );
      }
      for (var offset = 0; offset < workIds.length; offset += 100) {
        await store.enqueueFilmDiscovery(
          workIds: workIds.skip(offset).take(100).toSet(),
          sourceIds: sources,
          now: now,
          reuseCached: true,
        );
      }
      for (final root in roots) {
        await store.enqueueFilmDiscovery(
          rootId: root,
          sourceIds: sources,
          now: now,
          reuseCached: true,
        );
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
      final now = _clock();
      final jobs = await store.dueFilmDiscovery(now);
      if (jobs.isEmpty) {
        if (_evidenceDirty) await _refresh(force: true);
        final next = await store.nextFilmDiscovery();
        return next?.difference(now);
      }
      if (await isBusy()) return const Duration(seconds: 5);
      if (_notBefore case final until? when until.isAfter(now)) {
        return until.difference(now);
      }
      if (!_active) return null;
      final requests = <FilmDiscoveryJob, FilmDiscoveryLookup>{};
      final sources = activeSources();
      for (final job in jobs) {
        final work = await store.availableRelationWork(
          job.identity,
          sourceIds: sources,
          verified: true,
        );
        if (work == null || work.tmdbId <= 0) {
          await store.finishFilmDiscoveryJob(
            job,
            FilmDiscoveryState.skipped,
            now,
          );
        } else {
          requests[job] = (type: work.type, id: work.tmdbId);
        }
      }
      if (requests.isEmpty) {
        await _refresh();
        return Duration.zero;
      }
      if (!_active) return null;
      final token = _request = CancelToken();
      var expired = false;
      final deadline = Timer(const Duration(minutes: 2), () {
        expired = true;
        token.cancel();
      });
      running = true;
      _notify();
      try {
        final previousOwners = await store.previousFilmDiscoveryOwners(
          provider.id,
          requests.values,
        );
        if (!_active || token.isCancelled) return null;
        final result = await provider.discover(
          requests.values.toList(),
          token,
          previousOwners: previousOwners,
        );
        if (!token.isCancelled && _active) {
          await store.commitFilmDiscovery(
            provider: provider.id,
            jobs: requests,
            result: result,
            now: _clock(),
            cancelled: () => token.isCancelled || !_active,
            sourceIds: activeSources(),
          );
          lastError = null;
          _evidenceDirty = true;
        }
      } on FilmDiscoveryRequestException catch (error) {
        if (!token.isCancelled && _active) {
          await _retry(
            requests.keys,
            error.code,
            error.retryable,
            error.retryAfter,
          );
        }
      } on DioException {
        if ((!token.isCancelled || expired) && _active) {
          await _retry(
            requests.keys,
            expired ? 'timeout' : 'network',
            true,
            null,
          );
        }
      } on TimeoutException {
        if (!token.isCancelled && _active) {
          await _retry(requests.keys, 'timeout', true, null);
        }
      } on FormatException {
        if (!token.isCancelled && _active) {
          await _retry(requests.keys, 'invalidResponse', false, null);
        }
      } finally {
        deadline.cancel();
        _request = null;
        running = false;
        await _refresh();
      }
      return const Duration(seconds: 1);
    } on Exception catch (error) {
      if (_active) _recordStorageError(error);
      return null;
    }
  }

  Future<void> _retry(
    Iterable<FilmDiscoveryJob> jobs,
    String code,
    bool retry,
    Duration? after,
  ) async {
    lastError = code;
    final attempt = jobs.map((job) => job.attempts).reduce(max);
    final delay = Duration(
      seconds: 4 * (1 << min(attempt, 3)) + _random.nextInt(4),
    );
    final timeout = after != null && after > delay ? after : delay;
    final now = _clock();
    if (retry) {
      final until = now.add(timeout);
      _notBefore = until;
      await store.saveFilmDiscoveryCooldown(
        _providerDue,
        until.millisecondsSinceEpoch,
      );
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
    final source = provider;
    if (!_active || source is! WikidataFilmRelationProvider) return false;
    final ids = {
      for (final row in candidates)
        if (row.provider == source.id && row.labels == null) row.externalId,
    };
    if (ids.isEmpty) return false;
    final load = _fetchIdentityLabels(source, ids);
    final pending = load.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    _manualInputs.add(pending);
    try {
      return await load;
    } finally {
      _manualInputs.remove(pending);
    }
  }

  Future<bool> _fetchIdentityLabels(
    WikidataFilmRelationProvider source,
    Set<String> ids,
  ) async {
    final cancellation = CancelToken();
    _labelRequests.add(cancellation);
    try {
      final labels = await source.identityLabels(ids, cancellation);
      if (cancellation.isCancelled || !_active) return false;
      await store.cacheFilmDiscoveryLabels(source.id, labels);
      return labels.isNotEmpty;
    } on DioException catch (error) {
      if (CancelToken.isCancel(error)) return false;
      rethrow;
    } finally {
      _labelRequests.remove(cancellation);
    }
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
    for (final request in _labelRequests) {
      request.cancel();
    }
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _stop();
    await _inputs?.cancel();
    await _inputTask;
    await Future.wait(_manualInputs);
    await _runTask;
    provider.close();
    dispose();
  }
}
