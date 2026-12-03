import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'package:flutter/foundation.dart';

import 'package:dio/dio.dart';

import '../../data/local/tmdb_credential_store.dart';
import '../../data/models/film_catalog_item.dart';
import 'film_logo_selector.dart';
import 'tmdb_http_client.dart';

/// 从候选 Logo 中挑出最终下载的版本。
typedef LogoChooser = Future<String?> Function(List<LogoChoice> candidates);

typedef TmdbIdentitySeason = ({
  int number,
  String title,
  int? year,
  String? poster,
});

/// 固定 TMDB API 域名、串行请求与连接故障时的备用入口。
class TmdbMetadataService {
  TmdbMetadataService({
    TmdbCredentialStore? credentials,
    Dio? dio,
    this.retryDelay,
    this.retryBudget = const Duration(seconds: 60),
  }) : credentials = credentials ?? const TmdbCredentialStore(),
       _dio = dio ?? createTmdbDio();
  final TmdbCredentialStore credentials;
  final Dio _dio;
  final Future<void> Function(Duration)? retryDelay;
  final Duration retryBudget;
  final retryUntil = ValueNotifier<DateTime?>(null);
  final _retryWaits = <Object, DateTime>{};
  final _random = Random();
  String _apiHost = 'api.themoviedb.org';
  String? _token;
  bool _loadedToken = false;
  bool _authenticationFailed = false;
  DateTime? _retryAt;
  Future<void> _tail = Future.value();
  Future<Map<String, dynamic>>? _configuration;
  final Map<String, Future<FilmWork>> _workRequests = {};
  final Map<String, Future<Map<String, dynamic>>> _seasonRequests = {};
  final CancelToken _cancel = CancelToken();
  CancelToken _normalCancel = CancelToken();
  void pauseStandardRequests() {
    _normalCancel.cancel();
    _normalCancel = CancelToken();
  }

  Future<void> _waitForRetry(Duration delay, CancelToken token) async {
    final key = Object();
    final until = DateTime.now().add(delay);
    _retryWaits[key] = until;
    if (retryUntil.value == null || until.isBefore(retryUntil.value!)) {
      retryUntil.value = until;
    }
    try {
      await _wait(delay, cancellationToken: token);
    } finally {
      _retryWaits.remove(key);
      if (!_cancel.isCancelled) {
        retryUntil.value = _retryWaits.isEmpty
            ? null
            : _retryWaits.values.reduce((a, b) => a.isBefore(b) ? a : b);
      }
    }
  }

  bool _fullSpeed = false;
  bool _fastStopping = false;
  CancelToken? _fastCancel;
  int _fastActive = 0;
  final _fastWaiters = <Completer<void>>[];
  Future<void> _fastStartTail = Future.value();
  DateTime? _lastFastStart;
  final _requests = <String, Future<Map<String, dynamic>>>{};

  void beginFullSpeed() {
    _fullSpeed = true;
    _fastStopping = false;
    _fastCancel = CancelToken();
    _lastFastStart = null;
  }

  void stopFullSpeed() {
    _fastStopping = true;
    _fastCancel?.cancel();
    for (final waiter in _fastWaiters) {
      waiter.complete();
    }
    _fastWaiters.clear();
  }

  void endFullSpeed() {
    _fullSpeed = false;
    _fastStopping = false;
    _fastCancel = null;
  }

  Future<Map<String, dynamic>> _fastRequest(
    String endpoint,
    Map<String, dynamic> query,
  ) async {
    while (_fastActive >= 8 && !_fastStopping) {
      final waiter = Completer<void>();
      _fastWaiters.add(waiter);
      await waiter.future;
    }
    if (_fastStopping) throw const FilmCatalogException('cancelled');
    _fastActive++;
    try {
      return await _get(endpoint, query, _fastCancel!);
    } finally {
      _fastActive--;
      if (_fastWaiters.isNotEmpty) _fastWaiters.removeAt(0).complete();
    }
  }

  Future<void> _awaitFastStart() async {
    final start = _fastStartTail.then((_) async {
      if (_fastStopping) throw const FilmCatalogException('cancelled');
      if (_lastFastStart != null) {
        final wait =
            const Duration(milliseconds: 50) -
            DateTime.now().difference(_lastFastStart!);
        if (wait > Duration.zero) await _wait(wait);
      }
      if (_fastStopping) throw const FilmCatalogException('cancelled');
      _lastFastStart = DateTime.now();
    });
    _fastStartTail = start.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    await start;
  }

  bool get busy =>
      _requests.isNotEmpty ||
      _workRequests.isNotEmpty ||
      _seasonRequests.isNotEmpty;

  Future<bool> hasToken() async {
    if (!_loadedToken) {
      _token = await credentials.read();
      _loadedToken = true;
    }
    return _token?.isNotEmpty == true;
  }

  Future<void> saveToken(String token) async {
    await credentials.write(token);
    _token = token.trim();
    _loadedToken = true;
    _authenticationFailed = false;
  }

  Future<void> clearToken() async {
    await credentials.delete();
    _token = null;
    _loadedToken = true;
    _authenticationFailed = false;
  }

  Future<void> verify() async {
    _authenticationFailed = false;
    await configuration(refresh: true);
  }

  void close() {
    _cancel.cancel();
    _normalCancel.cancel();
    stopFullSpeed();
    _dio.close(force: true);
  }

  Future<Map<String, dynamic>> _request(
    String endpoint,
    Map<String, dynamic> query,
  ) {
    final key = '$endpoint:${jsonEncode(query)}';
    return _requests.putIfAbsent(key, () {
      final token = _normalCancel;
      final task = _fullSpeed
          ? _fastRequest(endpoint, query)
          : _tail.then((_) => _get(endpoint, query, token));
      if (!_fullSpeed) {
        _tail = task.then<void>((_) {}, onError: (Object _, StackTrace _) {});
      }
      return task.whenComplete(() {
        _requests.remove(key);
      });
    });
  }

  void _checkCancelled([CancelToken? token]) {
    if (_cancel.isCancelled || _fastStopping || token?.isCancelled == true) {
      throw const FilmCatalogException('cancelled');
    }
  }

  Future<void> _wait(
    Duration duration, {
    CancelToken? cancellationToken,
  }) async {
    final token = cancellationToken ?? _fastCancel ?? _normalCancel;
    _checkCancelled(token);
    if (duration <= Duration.zero) return;
    final timer = Completer<void>();
    final scheduled = retryDelay == null
        ? Timer(duration, timer.complete)
        : null;
    final cancellation = Completer<void>();
    final poll = Timer.periodic(const Duration(milliseconds: 50), (_) {
      if ((token.isCancelled || _cancel.isCancelled || _fastStopping) &&
          !cancellation.isCompleted) {
        cancellation.completeError(const FilmCatalogException('cancelled'));
      }
    });
    try {
      await Future.any([
        retryDelay?.call(duration) ?? timer.future,
        cancellation.future,
      ]);
      _checkCancelled(token);
    } finally {
      scheduled?.cancel();
      poll.cancel();
    }
  }

  Future<Map<String, dynamic>> _get(
    String endpoint,
    Map<String, dynamic> query,
    CancelToken token,
  ) async {
    final budget = Stopwatch()..start();
    var host = _apiHost;
    var temporaryFailures = 0;
    var connectionFailures = 0;
    FilmCatalogException? lastConnectionError;
    while (true) {
      _checkCancelled(token);
      if (!await hasToken()) throw const FilmCatalogException('noToken');
      if (_authenticationFailed) {
        throw const FilmCatalogException('invalidToken');
      }
      if (_retryAt != null) {
        final wait = _retryAt!.difference(DateTime.now());
        if (wait > Duration.zero) {
          if (wait + budget.elapsed > retryBudget) {
            throw const FilmCatalogException('rateLimited');
          }
          await _waitForRetry(wait, token);
        }
      }
      if (_fullSpeed) await _awaitFastStart();
      _checkCancelled(token);
      // 排队期间其他请求可能刚刚收到限流响应。
      if (_retryAt != null && DateTime.now().isBefore(_retryAt!)) continue;
      final remaining = retryBudget - budget.elapsed;
      if (remaining <= Duration.zero) {
        throw lastConnectionError ??
            const FilmCatalogException('metadataTimeout');
      }
      try {
        return await _getOnce(endpoint, query, host, token, remaining);
      } on FilmCatalogException catch (error) {
        _checkCancelled(token);
        final connection =
            error.code == 'metadataConnectionFailed' ||
            error.code == 'metadataTimeout';
        if (!connection &&
            error.code != 'metadataTemporarilyUnavailable' &&
            error.code != 'rateLimited') {
          rethrow;
        }
        if (budget.elapsed >= retryBudget ||
            (!connection && ++temporaryFailures >= 3)) {
          if (error.code == 'metadataTemporarilyUnavailable') {
            throw const FilmCatalogException('metadataRequestFailed');
          }
          if (connection && lastConnectionError != null) {
            throw lastConnectionError;
          }
          rethrow;
        }
        if (error.code != 'rateLimited') {
          if (connection) {
            lastConnectionError = error;
            host = host == 'api.themoviedb.org'
                ? 'api.tmdb.org'
                : 'api.themoviedb.org';
          }
          final exponent = connection
              ? min(connectionFailures++, 4)
              : temporaryFailures - 1;
          final backoff = Duration(
            milliseconds: 250 * (1 << exponent) + _random.nextInt(125),
          );
          final left = retryBudget - budget.elapsed;
          final delay = backoff < left ? backoff : left;
          await _waitForRetry(delay, token);
        }
      }
    }
  }

  Future<Map<String, dynamic>> _getOnce(
    String endpoint,
    Map<String, dynamic> query,
    String host,
    CancelToken parent,
    Duration remaining,
  ) async {
    if (remaining <= Duration.zero) {
      throw const FilmCatalogException('metadataTimeout');
    }
    final requestCancel = CancelToken();
    var expired = false;
    final deadline = Timer(remaining, () {
      expired = true;
      requestCancel.cancel();
    });
    final cancellation = Timer.periodic(const Duration(milliseconds: 50), (_) {
      if (parent.isCancelled || _cancel.isCancelled || _fastStopping) {
        requestCancel.cancel();
      }
    });
    try {
      final response = await _dio.get<Object>(
        'https://$host/3/$endpoint',
        queryParameters: query,
        cancelToken: requestCancel,
        options: Options(
          followRedirects: false,
          maxRedirects: 0,
          headers: {'Authorization': 'Bearer $_token'},
          validateStatus: (status) =>
              status != null && status >= 200 && status < 600,
        ),
      );
      switch (response.statusCode) {
        case 200:
          break;
        case 401 || 403:
          final data = response.data;
          final status = response.statusCode!;
          if (data is! Map<String, dynamic> || data['status_code'] is! int) {
            throw const FilmCatalogException('metadataConnectionFailed');
          }
          final code = data['status_code'];
          final authentication = status == 401
              ? const {
                  3,
                  7,
                  10,
                  14,
                  16,
                  17,
                  30,
                  31,
                  32,
                  33,
                  35,
                  36,
                  38,
                  39,
                }.contains(code)
              : code == 45;
          if (!authentication) {
            throw const FilmCatalogException('metadataRequestFailed');
          }
          _authenticationFailed = true;
          throw const FilmCatalogException('invalidToken');
        case 404:
          throw const FilmCatalogException('metadataNotFound');
        case 429:
          final header = response.headers.value('retry-after');
          DateTime? until;
          final seconds = int.tryParse(header ?? '');
          if (seconds != null) {
            until = DateTime.now().add(Duration(seconds: max(0, seconds)));
          } else if (header != null) {
            try {
              until = HttpDate.parse(header);
            } on FormatException {
              until = null;
            }
          }
          until ??= DateTime.now().add(const Duration(seconds: 1));
          if (_retryAt == null || until.isAfter(_retryAt!)) _retryAt = until;
          throw const FilmCatalogException('rateLimited');
        case 500 || 502 || 503 || 504:
          throw const FilmCatalogException('metadataTemporarilyUnavailable');
        default:
          throw const FilmCatalogException('metadataRequestFailed');
      }
      final data = response.data;
      if (data is! Map<String, dynamic>) {
        throw const FilmCatalogException('invalidMetadata');
      }
      _apiHost = host;
      return data;
    } on DioException catch (error) {
      if (expired) throw const FilmCatalogException('metadataTimeout');
      if (_cancel.isCancelled ||
          _fastStopping ||
          error.type == DioExceptionType.cancel) {
        throw const FilmCatalogException('cancelled');
      }
      if (error.error case final FilmCatalogException cause) throw cause;
      if (error.error is HandshakeException) {
        throw const FilmCatalogException('metadataTlsFailed');
      }
      if (error.error is SocketException || error.error is HttpException) {
        throw const FilmCatalogException('metadataConnectionFailed');
      }
      throw FilmCatalogException(switch (error.type) {
        DioExceptionType.connectionTimeout ||
        DioExceptionType.sendTimeout ||
        DioExceptionType.receiveTimeout => 'metadataTimeout',
        DioExceptionType.connectionError => 'metadataConnectionFailed',
        DioExceptionType.badCertificate => 'metadataTlsFailed',
        _ => 'metadataRequestFailed',
      });
    } finally {
      deadline.cancel();
      cancellation.cancel();
    }
  }

  Future<Map<String, dynamic>> configuration({bool refresh = false}) async {
    if (refresh) _configuration = null;
    try {
      return await (_configuration ??= _request('configuration', {}));
    } on FilmCatalogException {
      _configuration = null;
      rethrow;
    }
  }

  Future<List<FilmWork>> search(
    FilmMediaType type,
    String query,
    String language, {
    int? year,
    int page = 1,
  }) async {
    final data = await _request('search/${type.name}', {
      'query': query,
      'language': language,
      'page': page,
      if (type == FilmMediaType.movie && year != null)
        'primary_release_year': year,
    });
    final rows = data['results'];
    if (rows is! List) throw const FilmCatalogException('invalidMetadata');
    return rows.map((r) {
      if (r is! Map<String, dynamic>) {
        throw const FilmCatalogException('invalidMetadata');
      }
      return _parseWork(type, r, language, detail: false);
    }).toList();
  }

  Future<FilmWork> details(
    FilmMediaType type,
    int id,
    String language, {
    Future<String?> Function(List<LogoChoice> candidates)? chooseLogo,
  }) async {
    if (id <= 0) throw const FilmCatalogException('invalidMetadata');
    final key = '${type.name}:$id:$language';
    try {
      return await (_workRequests[key] ??= () async {
        final data = await _request('${type.name}/$id', {
          'language': language,
          'append_to_response': type == FilmMediaType.movie
              ? 'credits,release_dates'
              : 'credits,content_ratings',
        });
        final images = await _request('${type.name}/$id/images', {});
        final backdrops = images['backdrops'];
        if (images['id'] != id || backdrops is! List) {
          throw const FilmCatalogException('invalidMetadata');
        }
        Map? best;
        final logos = (images['logos'] as List? ?? [])
            .whereType<Map>()
            .where(
              (logo) =>
                  logo['file_path'] is String &&
                  (logo['file_path'] as String).toLowerCase().endsWith('.png'),
            )
            .toList();
        final originalLanguage = data['original_language'] as String?;
        // 语言偏好：原产地 > 中文 > 英文 > 其他；同一层内按票数与分辨率排序。
        int languagePriority(Map logo) {
          final code = (logo['iso_639_1'] as String?)?.toLowerCase();
          if (code == null || code.isEmpty) return 3;
          if (code == originalLanguage) return 0;
          if (code.startsWith('zh')) return 1;
          if (code == 'en') return 2;
          return 3;
        }

        logos.sort((a, b) {
          final priority = languagePriority(a).compareTo(languagePriority(b));
          if (priority != 0) return priority;
          final votes = ((b['vote_average'] as num?) ?? 0).compareTo(
            (a['vote_average'] as num?) ?? 0,
          );
          return votes != 0
              ? votes
              : ((b['width'] as num?) ?? 0).compareTo(
                  (a['width'] as num?) ?? 0,
                );
        });
        final choices = [
          for (final logo in logos)
            LogoChoice(
              logo['file_path'] as String,
              (logo['width'] as int?) ?? 0,
              languagePriority(logo),
            ),
        ];
        final chosen = chooseLogo == null ? null : await chooseLogo(choices);
        for (final image in backdrops) {
          if (image is! Map ||
              image['width'] is! int ||
              image['height'] is! int ||
              image['file_path'] is! String ||
              image['width'] <= 0 ||
              image['height'] <= 0) {
            throw const FilmCatalogException('invalidMetadata');
          }
          if (image['width'] <= image['height']) continue;
          if (best == null ||
              image['width'] * image['height'] >
                  best['width'] * best['height']) {
            best = image;
          }
        }
        final work = _parseWork(type, {
          ...data,
          'images': images,
          if (best != null) 'backdrop_path': best['file_path'],
          'backdrop_width': best?['width'],
          'backdrop_height': best?['height'],
          'backdrop_selection': 'highestResolution',
          'logo_path':
              chosen != null && choices.any((choice) => choice.path == chosen)
              ? chosen
              : chooseLogo == null
              ? choices.firstOrNull?.path
              : null,
          if (chooseLogo != null)
            'logo_selection_version': logoSelectionVersion,
          'logo_candidates': [
            for (final logo in logos)
              {
                'path': logo['file_path'],
                'width': logo['width'],
                'height': logo['height'],
                'language': logo['iso_639_1'],
              },
          ],
          'presentation_version': 5,
        }, language);
        if (work.tmdbId != id) {
          throw const FilmCatalogException('invalidMetadata');
        }
        return work;
      }());
    } finally {
      _workRequests.remove(key);
    }
  }

  Future<List<String>> matchingTitles(FilmMediaType type, int id) async {
    final data = await _request('${type.name}/$id', {
      'append_to_response': 'alternative_titles,translations',
    });
    final alternatives = data['alternative_titles'];
    final translations = data['translations'];
    final rows = alternatives is Map
        ? alternatives[type == FilmMediaType.movie ? 'titles' : 'results']
        : null;
    final localized = translations is Map ? translations['translations'] : null;
    if (data['id'] != id || rows is! List || localized is! List) {
      throw const FilmCatalogException('invalidMetadata');
    }
    final titles = <String>{};
    for (final row in rows) {
      if (row is! Map || row['title'] is! String) {
        throw const FilmCatalogException('invalidMetadata');
      }
      titles.add(row['title'] as String);
    }
    for (final row in localized) {
      final value = row is Map ? row['data'] : null;
      final title = value is Map
          ? value[type == FilmMediaType.movie ? 'title' : 'name']
          : null;
      if (title is! String) {
        throw const FilmCatalogException('invalidMetadata');
      }
      if (title.isNotEmpty) titles.add(title);
    }
    return titles.toList();
  }

  Future<List<TmdbIdentitySeason>> identitySeasons(
    int id,
    String language,
  ) async {
    final data = await _request('tv/$id', {'language': language});
    if (data['id'] != id || data['seasons'] is! List) {
      throw const FilmCatalogException('invalidMetadata');
    }
    return [
      for (final row in data['seasons'] as List)
        if (row case {
          'name': final String title,
          'season_number': final int number,
        } when number > 0 && title.trim().isNotEmpty)
          (
            number: number,
            title: title,
            year: DateTime.tryParse(row['air_date'] as String? ?? '')?.year,
            poster: row['poster_path'] as String?,
          ),
    ];
  }

  Future<Map<String, dynamic>> season(
    int id,
    int number,
    String language,
  ) async {
    if (id <= 0 || number < 0) {
      throw const FilmCatalogException('invalidMetadata');
    }
    final key = '$id:$number:$language';
    try {
      return await (_seasonRequests[key] ??= () async {
        final data = await _request('tv/$id/season/$number', {
          'language': language,
        });
        final rows = data['episodes'];
        if (data['season_number'] != number || rows is! List) {
          throw const FilmCatalogException('invalidMetadata');
        }
        if (data['poster_path'] != null && data['poster_path'] is! String) {
          throw const FilmCatalogException('invalidMetadata');
        }
        final episodes = <Map<String, dynamic>>[];
        for (final row in rows) {
          if (row is! Map ||
              row['episode_number'] is! int ||
              row['episode_number'] <= 0 ||
              row['season_number'] != number ||
              row['name'] is! String) {
            throw const FilmCatalogException('invalidMetadata');
          }
          episodes.add({
            'episode_number': row['episode_number'],
            'name': row['name'],
            'overview': row['overview'] is String ? row['overview'] : '',
            'air_date': row['air_date'],
            'runtime': row['runtime'],
            'still_path': row['still_path'],
          });
        }
        return {
          'season_number': number,
          'name': data['name'] is String ? data['name'] : '',
          'poster_path': data['poster_path'],
          'overview': data['overview'] is String ? data['overview'] : '',
          'air_date': data['air_date'],
          'episodes': episodes,
        };
      }());
    } finally {
      _seasonRequests.remove(key);
    }
  }

  /// 图片候选独立于资料刷新，不按当前文字语言裁掉其他图片。
  Future<Map<String, List<Map<String, dynamic>>>> imageCandidates(
    FilmMediaType type,
    int id, {
    int? season,
    int? episode,
  }) async {
    var route = '${type.name}/$id';
    if (season != null) route += '/season/$season';
    if (episode != null) route += '/episode/$episode';
    final data = await _request('$route/images', {});
    return {
      for (final entry in {
        'poster_path': episode == null ? 'posters' : 'stills',
        'backdrop_path': 'backdrops',
        'logo_path': 'logos',
      }.entries)
        entry.key: [
          for (final row in (data[entry.value] as List? ?? []).whereType<Map>())
            if (row['file_path'] is String)
              {
                'path': row['file_path'],
                'width': row['width'],
                'height': row['height'],
                'language': row['iso_639_1'],
              },
        ],
    };
  }

  FilmWork _parseWork(
    FilmMediaType type,
    Map<String, dynamic> data,
    String language, {
    bool detail = true,
  }) {
    final title = data[type == FilmMediaType.movie ? 'title' : 'name'];
    final original =
        data[type == FilmMediaType.movie ? 'original_title' : 'original_name'];
    final id = data['id'];
    if (id is! int ||
        id <= 0 ||
        title is! String ||
        title.isEmpty ||
        original is! String ||
        original.isEmpty) {
      throw const FilmCatalogException('invalidMetadata');
    }
    final date =
        data[type == FilmMediaType.movie ? 'release_date' : 'first_air_date'];
    final genres = data['genres'];
    if (detail && genres is! List) {
      throw const FilmCatalogException('invalidMetadata');
    }
    if ((data['poster_path'] != null && data['poster_path'] is! String) ||
        (data['backdrop_path'] != null && data['backdrop_path'] is! String)) {
      throw const FilmCatalogException('invalidMetadata');
    }
    return FilmWork(
      type: type,
      tmdbId: id,
      title: title,
      originalTitle: original,
      overview: data['overview'] is String ? data['overview'] : '',
      language: language,
      year: date is String && date.length >= 4
          ? int.tryParse(date.substring(0, 4))
          : null,
      posterPath: data['poster_path'] as String?,
      backdropPath: data['backdrop_path'] as String?,
      fetchedAt: DateTime.now().toUtc().millisecondsSinceEpoch,
      metadata: {
        'genres': genres is List
            ? [
                for (final g in genres)
                  if (g is Map && g['name'] is String) g['name'],
              ]
            : <String>[],
        'vote_average': data['vote_average'],
        'origin_country': (data['origin_country'] as List? ?? [])
            .whereType<String>()
            .toList(),
        'vote_count': data['vote_count'],
        'release_date': date is String ? date : '',
        'runtime': type == FilmMediaType.movie ? data['runtime'] : null,
        if (detail) ...{
          ..._certification(type, data),
          'certification_version': 1,
          'belongs_to_collection': data['belongs_to_collection'],
          'logo_path': data['logo_path'],
          'logo_candidates': data['logo_candidates'],
          'poster_candidates': data['images']?['posters'],
          'backdrop_candidates': data['images']?['backdrops'],
          'tagline': data['tagline'],
          'original_language': data['original_language'],
          'production_companies': data['production_companies'],
          if (data.containsKey('logo_selection_version'))
            'logo_selection_version': data['logo_selection_version'],
          'credits': data['credits'],
          'presentation_version': data['presentation_version'],
          'backdrop_width': data['backdrop_width'],
          'backdrop_height': data['backdrop_height'],
          'backdrop_selection': data['backdrop_selection'],
        },
      },
    );
  }

  Map<String, dynamic> _certification(
    FilmMediaType type,
    Map<String, dynamic> data,
  ) {
    final ratings = <String, String>{};
    final results =
        data[type == FilmMediaType.movie ? 'release_dates' : 'content_ratings'];
    if (results is Map && results['results'] is List) {
      for (final row in (results['results'] as List).whereType<Map>()) {
        final country = row['iso_3166_1'];
        if (country is! String) continue;
        final values = type == FilmMediaType.movie
            ? (row['release_dates'] as List? ?? []).whereType<Map>().map(
                (release) => release['certification'],
              )
            : [row['rating']];
        for (final value in values.whereType<String>()) {
          if (value.trim().isNotEmpty) {
            ratings.putIfAbsent(country, () => value.trim());
            break;
          }
        }
      }
    }
    // 优先美区，其次原产地，最后按地区码稳定选择。
    final countries = <String>{
      'US',
      ...(data['origin_country'] as List? ?? []).whereType<String>(),
      ...ratings.keys.toList()..sort(),
    };
    for (final country in countries) {
      if (ratings[country] case final String rating) {
        return {'certification': rating, 'certification_country': country};
      }
    }
    return {'certification': 'NR'};
  }
}
