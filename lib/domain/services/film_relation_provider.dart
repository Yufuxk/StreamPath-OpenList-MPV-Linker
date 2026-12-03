import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';

import '../../data/models/film_catalog_item.dart';
import '../../data/models/film_relation_discovery.dart';

abstract interface class FilmRelationProvider {
  String get id;
  Future<FilmDiscoveryResult> discover(
    List<FilmDiscoveryLookup> lookups,
    CancelToken cancellation, {
    Set<String> previousOwners = const {},
  });
  void close();
}

abstract interface class FilmRelationLabelProvider
    implements FilmRelationProvider {
  Future<Map<String, Map<String, String>>> identityLabels(
    Set<String> ids,
    CancelToken cancellation,
  );
}

abstract interface class FilmRelationScopedProvider
    implements FilmRelationProvider {
  Set<FilmMediaType> get mediaTypes;
}

class FilmDiscoveryRequestException implements Exception {
  const FilmDiscoveryRequestException(
    this.code, {
    this.retryAfter,
    this.retryable = false,
    this.isolateItems = false,
  });

  final String code;
  final Duration? retryAfter;
  final bool retryable;
  final bool isolateItems;

  @override
  String toString() => 'FilmDiscoveryRequestException($code)';
}

class WikidataFilmRelationProvider implements FilmRelationLabelProvider {
  WikidataFilmRelationProvider({
    required String version,
    Dio? client,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now,
       _client =
           client ??
           Dio(
             BaseOptions(
               connectTimeout: const Duration(seconds: 15),
               receiveTimeout: const Duration(seconds: 15),
               responseType: ResponseType.stream,
               followRedirects: false,
               validateStatus: (_) => true,
               headers: {
                 'User-Agent':
                     'StreamPath/$version (https://github.com/Yufuxk/StreamPath-OpenList-MPV-Linker/issues)',
               },
             ),
           );

  final Dio _client;
  final DateTime Function() _clock;
  DateTime? _queryLagRetryAt;
  DateTime? _linkedDataUntil;
  int _queryLagRejections = 0;
  bool get _useBatchEntities =>
      _supportsBatchEntities && !(_linkedDataUntil?.isAfter(_clock()) ?? false);
  int _requestCount = 0;
  int get requestCount => _requestCount;
  static const _wdqs = 'https://query.wikidata.org/sparql';
  int _cacheHits = 0;
  int get cacheHits => _cacheHits;
  final _entityCache =
      <String, ({Map<String, dynamic> data, DateTime expires})>{};
  static const _actionApi = 'https://www.wikidata.org/w/api.php';
  static const _entityBatchSize = 10;
  bool _supportsBatchEntities = true;
  static const _entities = 'https://www.wikidata.org/wiki/Special:EntityData';
  static final _qid = RegExp(r'^Q[1-9][0-9]{0,14}$');
  static final _id = RegExp(r'^[1-9][0-9]{0,9}$');
  static const _movieClasses = {
    'Q11424',
    'Q506240',
    'Q202866',
    'Q24862',
    'Q93204',
    'Q20650540',
  };
  static const _tvClasses = {
    'Q5398426',
    'Q581714',
    'Q526877',
    'Q1259759',
    'Q63952888',
  };
  static const _nonWorkClasses = {'Q3464665', 'Q1983062', 'Q21191270'};
  static const _maxNeighbors = 100;

  @override
  String get id => 'wikidata';

  @override
  Future<FilmDiscoveryResult> discover(
    List<FilmDiscoveryLookup> lookups,
    CancelToken cancellation, {
    Set<String> previousOwners = const {},
  }) async {
    _checkQueryLagCooldown();
    final direct = await _lookup(lookups, cancellation);
    final roots = direct.values.expand((items) => items).toSet();
    if (roots.length > _maxNeighbors) {
      throw const FilmDiscoveryRequestException(
        'tooManyMappings',
        isolateItems: true,
      );
    }
    final raw = <String, Map<String, dynamic>>{};
    await _load(roots, raw, cancellation);
    final rootClaims = [for (final root in roots) ..._claims(raw[root]!)];
    final referencedGroups = rootClaims
        .where(
          (claim) =>
              claim.fact == FilmDiscoveryFact.membership && !claim.qualified,
        )
        .map((claim) => claim.target)
        .toSet();
    await _load(referencedGroups, raw, cancellation);
    final groups = referencedGroups
        .where((id) => _seriesLabel(raw[id]!) != null)
        .toSet();
    final incoming = await _neighbors(roots, groups, cancellation);
    final additional = {
      ...incoming,
      ...previousOwners.where(_qid.hasMatch),
      for (final claim in rootClaims) claim.target,
    };
    if (additional.length > _maxNeighbors) {
      throw const FilmDiscoveryRequestException(
        'tooManyNeighbors',
        isolateItems: true,
      );
    }
    await _load(additional, raw, cancellation);
    // 只取已发现所有者声明中的端点，不沿关系图递归搜索。
    final owners = {
      ...roots,
      ...incoming,
      ...previousOwners.where(_qid.hasMatch),
    };
    await _load(
      {
        for (final owner in owners)
          for (final claim in _claims(raw[owner]!)) claim.target,
      },
      raw,
      cancellation,
    );

    final typedByEntity = {
      for (final entry in raw.entries) entry.key: _typedIds(entry.value),
    };
    final reverseKeys = {for (final typed in typedByEntity.values) ...typed}
      ..removeAll(direct.keys);
    final matches = {
      ...direct,
      ...await _lookup(reverseKeys.toList(), cancellation),
    };
    final mappings = <FilmDiscoveryLookup, List<FilmDiscoveryMapping>>{};
    for (final entry in matches.entries) {
      final lookup = entry.key;
      mappings[lookup] = [
        for (final externalId in entry.value)
          if (raw[externalId] case final entity?
              when (typedByEntity[externalId]?.contains(lookup) ?? false) &&
                  _matchesType(entity, lookup.type))
            (
              lookup: lookup,
              externalId: externalId,
              verified:
                  entry.value.length == 1 &&
                  typedByEntity[externalId]!.length == 1,
              year: _year(entity, lookup.type),
            ),
      ];
      // 邻接反查可能发现尚未下载的重名实体。保留歧义，不把它当成空结果。
      if (entry.value.isNotEmpty &&
          mappings[lookup]!.isEmpty &&
          !direct.containsKey(lookup)) {
        mappings.remove(lookup);
      }
    }
    final evidence = [
      for (final entry in raw.entries)
        if (entry.value['missing'] == null)
          (
            id: entry.key,
            revision: _revision(entry.value),
            seriesLabel: _seriesLabel(entry.value),
            labels: _labels(entry.value),
            claims: owners.contains(entry.key)
                ? _claims(entry.value)
                : const <FilmDiscoveryClaim>[],
          ),
    ];
    final authoritative = owners.intersection(raw.keys.toSet());
    return FilmDiscoveryResult(
      mappings: mappings,
      entityRevisions: raw.map((id, entity) => MapEntry(id, _revision(entity))),
      metadataOnlyEntities: referencedGroups.difference(authoritative),
      entities: [
        for (final entity in evidence)
          if (authoritative.contains(entity.id) ||
              referencedGroups.contains(entity.id))
            entity,
      ],
      hits: {
        for (final lookup in lookups)
          if (direct[lookup]!.any(
            (qid) =>
                rootClaims.any((claim) => claim.target == qid) ||
                _claims(raw[qid]!).isNotEmpty ||
                incoming.any(
                  (owner) =>
                      _claims(raw[owner]!).any((claim) => claim.target == qid),
                ),
          ))
            lookup,
      },
    );
  }

  Future<Map<FilmDiscoveryLookup, Set<String>>> _lookup(
    List<FilmDiscoveryLookup> lookups,
    CancelToken cancellation,
  ) async {
    final mapped = {for (final lookup in lookups) lookup: <String>{}};
    for (var offset = 0; offset < lookups.length; offset += 10) {
      final values = [
        for (final lookup in lookups.skip(offset).take(10))
          if (_id.hasMatch('${lookup.id}'))
            '(p:${_property(lookup.type)} ps:${_property(lookup.type)} "${lookup.type.name}" "${lookup.id}")',
      ];
      if (values.isEmpty) continue;
      final rows = await _sparql('''
        SELECT DISTINCT ?work ?kind ?id WHERE {
          VALUES (?property ?value ?kind ?id) { ${values.join(' ')} }
          ?work ?property ?statement .
          ?statement ?value ?id ; wikibase:rank ?rank .
          FILTER (?rank != wikibase:DeprecatedRank)
        } LIMIT 101
      ''', cancellation);
      if (rows.length > _maxNeighbors) {
        throw const FilmDiscoveryRequestException(
          'tooManyMappings',
          isolateItems: true,
        );
      }
      for (final row in rows) {
        final qid = _resultId(row, 'work');
        final id = int.tryParse(_binding(row, 'id') ?? '');
        final kind = _binding(row, 'kind');
        if (qid == null || id == null || (kind != 'movie' && kind != 'tv')) {
          throw const FilmDiscoveryRequestException('invalidResponse');
        }
        mapped[(type: FilmMediaType.values.byName(kind!), id: id)]?.add(qid);
      }
    }
    return mapped;
  }

  Future<Set<String>> _neighbors(
    Set<String> roots,
    Set<String> groups,
    CancelToken cancellation,
  ) async {
    if (roots.isEmpty) return {};
    final query = [
      '{ VALUES ?anchor { ${roots.map((id) => 'wd:$id').join(' ')} } ?work wdt:P2512 ?anchor . }',
      if (groups.isNotEmpty)
        '{ VALUES ?group { ${groups.map((id) => 'wd:$id').join(' ')} } ?work wdt:P179 ?group . }',
    ].join(' UNION ');
    final rows = await _sparql('''
      SELECT DISTINCT ?work WHERE {
        $query
        FILTER (EXISTS { ?work wdt:P4947 ?movie } || EXISTS { ?work wdt:P4983 ?tv })
      } LIMIT 101
    ''', cancellation);
    if (rows.length > _maxNeighbors) {
      throw const FilmDiscoveryRequestException(
        'tooManyNeighbors',
        isolateItems: true,
      );
    }
    return {
      for (final row in rows)
        _resultId(row, 'work') ??
            (throw const FilmDiscoveryRequestException('invalidResponse')),
    };
  }

  @override
  Future<Map<String, Map<String, String>>> identityLabels(
    Set<String> ids,
    CancelToken cancellation,
  ) async {
    _checkQueryLagCooldown();
    final knownIds = ids.where(_qid.hasMatch).take(_maxNeighbors).toSet();
    final entities = <String, Map<String, dynamic>>{};
    if (!_useBatchEntities) {
      await _loadLegacy(knownIds, entities, cancellation);
    } else {
      try {
        await _batchEntities(
          knownIds,
          entities,
          cancellation,
          labelsOnly: true,
        );
      } on FilmDiscoveryRequestException catch (error) {
        if (error.code != 'unsupportedEntityBatch') rethrow;
        _supportsBatchEntities = false;
        await _loadLegacy(knownIds, entities, cancellation);
      }
    }
    return entities.map((id, entity) => MapEntry(id, _labels(entity)));
  }

  Future<void> _load(
    Set<String> ids,
    Map<String, Map<String, dynamic>> output,
    CancelToken cancellation,
  ) async {
    final pending = ids.difference(output.keys.toSet());
    if (output.length + pending.length > _maxNeighbors) {
      throw const FilmDiscoveryRequestException(
        'tooManyNeighbors',
        isolateItems: true,
      );
    }
    final now = DateTime.now();
    for (final key in pending.toList()) {
      if (_entityCache[key] case final cached?
          when cached.expires.isAfter(now)) {
        output[key] = cached.data;
        pending.remove(key);
        ++_cacheHits;
      }
    }
    if (pending.isEmpty) return;
    final loaded = <String, Map<String, dynamic>>{};
    if (_useBatchEntities) {
      try {
        await _batchEntities(pending, loaded, cancellation);
      } on FilmDiscoveryRequestException catch (error) {
        if (error.code != 'unsupportedEntityBatch') rethrow;
        _supportsBatchEntities = false;
      }
    }
    if (!_useBatchEntities) {
      await _loadLegacy(
        pending.difference(loaded.keys.toSet()),
        loaded,
        cancellation,
      );
    }
    output.addAll(loaded);
    for (final entry in loaded.entries) {
      _entityCache.remove(entry.key);
      _entityCache[entry.key] = (
        data: entry.value,
        expires: now.add(const Duration(minutes: 3)),
      );
      if (_entityCache.length > _maxNeighbors) {
        _entityCache.remove(_entityCache.keys.first);
      }
    }
  }

  Future<void> _batchEntities(
    Set<String> ids,
    Map<String, Map<String, dynamic>> output,
    CancelToken cancellation, {
    bool labelsOnly = false,
  }) async {
    final keys = ids.toList();
    for (var offset = 0; offset < keys.length; offset += _entityBatchSize) {
      if (cancellation.isCancelled) throw cancellation.cancelError!;
      final batch = keys.skip(offset).take(_entityBatchSize).toList();
      final document = await _get(_actionApi, {
        'action': 'wbgetentities',
        'format': 'json',
        'ids': batch.join('|'),
        'props': labelsOnly ? 'info|labels' : 'info|claims|labels',
        'languages': 'zh|zh-hans|zh-hant|zh-cn|zh-tw|en|ja',
        'maxlag': '5',
      }, cancellation);
      final redirects = document['redirects'];
      if (redirects is List && redirects.isNotEmpty) {
        throw const FilmDiscoveryRequestException(
          'redirectedEntity',
          isolateItems: true,
        );
      }
      _readEntities(document, batch, output, labelsOnly: labelsOnly);
    }
  }

  Future<void> _loadLegacy(
    Set<String> ids,
    Map<String, Map<String, dynamic>> output,
    CancelToken cancellation,
  ) async {
    for (final key in ids) {
      if (cancellation.isCancelled) throw cancellation.cancelError!;
      final document = await _get(
        '$_entities/$key.json',
        const {},
        cancellation,
      );
      _readEntities(document, [key], output);
      await Future<void>.delayed(const Duration(milliseconds: 150));
    }
  }

  void _readEntities(
    Map<String, dynamic> document,
    List<String> ids,
    Map<String, Map<String, dynamic>> output, {
    bool labelsOnly = false,
  }) {
    final entities = document['entities'];
    for (final key in ids) {
      final entity = entities is Map<String, dynamic> ? entities[key] : null;
      if (entity is Map && entity.containsKey('missing')) {
        throw const FilmDiscoveryRequestException(
          'missingEntity',
          isolateItems: true,
        );
      }
      if (entity is! Map<String, dynamic> ||
          entity['id'] != key ||
          entity['type'] != 'item' ||
          (!labelsOnly &&
              (entity['lastrevid'] is! int || entity['claims'] is! Map))) {
        throw const FilmDiscoveryRequestException(
          'invalidEntity',
          isolateItems: true,
        );
      }
      output[key] = entity;
    }
  }

  Future<List<dynamic>> _sparql(String query, CancelToken cancellation) async {
    final body = await _get(_wdqs, {
      'query': query,
      'format': 'json',
    }, cancellation);
    final results = body['results'];
    if (results is! Map || results['bindings'] is! List) {
      throw const FilmDiscoveryRequestException('invalidResponse');
    }
    return results['bindings'] as List;
  }

  void _checkQueryLagCooldown() {
    final now = _clock();
    if (_queryLagRetryAt case final due? when due.isAfter(now)) {
      throw FilmDiscoveryRequestException(
        'maxlag',
        retryAfter: due.difference(now),
        retryable: true,
      );
    }
  }

  Future<Map<String, dynamic>> _get(
    String url,
    Map<String, String> params,
    CancelToken cancellation,
  ) async {
    ++_requestCount;
    final response = await _client.get<ResponseBody>(
      url,
      queryParameters: params,
      cancelToken: cancellation,
      options: Options(
        responseType: ResponseType.stream,
        followRedirects: false,
        headers: {
          'Accept': url == _wdqs
              ? 'application/sparql-results+json'
              : 'application/json',
        },
      ),
    );
    final code = response.statusCode;
    final retry = response.headers.value('retry-after');
    final seconds = int.tryParse(retry ?? '');
    Duration? retryAfter;
    if (seconds != null && seconds >= 0) {
      retryAfter = Duration(seconds: seconds);
    } else if (retry != null) {
      try {
        final now = DateTime.now().toUtc();
        final when = HttpDate.parse(retry);
        if (when.isAfter(now)) retryAfter = when.difference(now);
      } on FormatException {
        // 无效响应头交由默认退避。
      }
    }
    if (code != 200) {
      await response.data?.stream.listen(null).cancel();
      throw FilmDiscoveryRequestException(
        'http$code',
        retryAfter: retryAfter,
        retryable: code == 429 || (code != null && code >= 500),
      );
    }
    final bytes = BytesBuilder(copy: false);
    await for (final data in response.data!.stream.timeout(
      const Duration(seconds: 15),
    )) {
      if (bytes.length + data.length > 8 * 1024 * 1024) {
        throw const FilmDiscoveryRequestException(
          'responseTooLarge',
          isolateItems: true,
        );
      }
      bytes.add(data);
    }
    final result = jsonDecode(utf8.decode(bytes.takeBytes()));
    if (result is! Map<String, dynamic>) {
      throw const FilmDiscoveryRequestException('invalidResponse');
    }
    if (result['error'] case final Map error) {
      final code = error['code'];
      if (url == _actionApi &&
          (code == 'unknown_action' || code == 'nosuchmodule')) {
        throw const FilmDiscoveryRequestException('unsupportedEntityBatch');
      }
      final lag = code == 'maxlag';
      if (lag) {
        const minimum = Duration(seconds: 5);
        final delay = retryAfter != null && retryAfter > minimum
            ? retryAfter
            : minimum;
        final now = _clock();
        _queryLagRetryAt = now.add(delay);
        // 查询服务持续延迟时，冷却结束后用现有的官方实体接口。
        if (url == _actionApi && error['type'] == 'wikibase-queryservice') {
          if (++_queryLagRejections >= 2) {
            _linkedDataUntil = now.add(const Duration(hours: 1));
            _queryLagRejections = 0;
          }
        } else {
          _queryLagRejections = 0;
        }
        throw FilmDiscoveryRequestException(
          'maxlag',
          retryAfter: delay,
          retryable: true,
        );
      }
      throw FilmDiscoveryRequestException('apiError', retryAfter: retryAfter);
    }
    if (url == _actionApi) _queryLagRejections = 0;
    return result;
  }

  static String _property(FilmMediaType type) =>
      type == FilmMediaType.movie ? 'P4947' : 'P4983';

  static String? _binding(Object? row, String key) {
    final column = row is Map ? row[key] : null;
    return column is Map && column['value'] is String
        ? column['value'] as String
        : null;
  }

  static String? _resultId(Object? row, String key) {
    final value = _binding(row, key);
    if (value == null || !value.startsWith('http://www.wikidata.org/entity/')) {
      return null;
    }
    final id = value.split('/').last;
    return _qid.hasMatch(id) ? id : null;
  }

  static Iterable<Map> _values(Map entity, String property) sync* {
    final claims = entity['claims'];
    if (claims is! Map || claims[property] is! List) return;
    for (final value in claims[property] as List) {
      if (value is Map &&
          (value['rank'] == 'normal' || value['rank'] == 'preferred')) {
        yield value;
      }
    }
  }

  static Object? _value(Map claim) {
    final snak = claim['mainsnak'];
    if (snak is! Map ||
        snak['snaktype'] != 'value' ||
        snak['datavalue'] is! Map) {
      return null;
    }
    return (snak['datavalue'] as Map)['value'];
  }

  static String? _item(Object? value) {
    final id = value is Map ? value['id'] : null;
    return id is String && _qid.hasMatch(id) ? id : null;
  }

  static Set<FilmDiscoveryLookup> _typedIds(Map entity) => {
    for (final type in FilmMediaType.values)
      for (final claim in _values(entity, _property(type)))
        if (_value(claim) case final String id when _id.hasMatch(id))
          (type: type, id: int.parse(id)),
  };

  static Set<String> _classes(Map entity) => {
    for (final claim in _values(entity, 'P31'))
      if (_item(_value(claim)) case final String id) id,
  };

  static bool _matchesType(Map entity, FilmMediaType type) {
    final classes = _classes(entity);
    if (classes.any(_nonWorkClasses.contains) ||
        _values(entity, 'P12558').isNotEmpty) {
      return false;
    }
    final movie = classes.any(_movieClasses.contains);
    final tv = classes.any(_tvClasses.contains);
    return type == FilmMediaType.movie ? movie && !tv : tv && !movie;
  }

  static int? _year(Map entity, FilmMediaType type) {
    final years = [
      for (final property in [if (type == FilmMediaType.tv) 'P580', 'P577'])
        for (final claim in _values(entity, property))
          if (_value(claim) case {
            'time': final String time,
            'precision': final int precision,
          } when precision >= 9 && RegExp(r'^\+[0-9]{4}-').hasMatch(time))
            int.parse(time.substring(1, 5)),
    ]..sort();
    return years.firstOrNull;
  }

  static int _revision(Map entity) => entity['lastrevid'] as int;

  static Map<String, String> _labels(Map entity) {
    final labels = entity['labels'];
    if (labels is! Map) return const {};
    return {
      for (final lang in [
        'zh-hans',
        'zh',
        'zh-hant',
        'zh-cn',
        'zh-tw',
        'ja',
        'en',
      ])
        if (labels[lang] case {
          'value': final String value,
        } when value.trim().isNotEmpty)
          lang: value.trim().substring(0, value.trim().length.clamp(0, 250)),
    };
  }

  static String? _seriesLabel(Map entity) {
    if (!_classes(entity).contains('Q24856')) return null;
    return _labels(entity).values.firstOrNull;
  }

  static List<FilmDiscoveryClaim> _claims(Map entity) => [
    for (final (property, fact) in [
      ('P2512', FilmDiscoveryFact.spinOff),
      ('P155', FilmDiscoveryFact.sequence),
      ('P156', FilmDiscoveryFact.sequence),
      ('P179', FilmDiscoveryFact.membership),
    ])
      for (final claim in _values(entity, property))
        if (_item(_value(claim)) case final String target)
          if (claim['id'] case final String id when id.length <= 128)
            (
              id: id,
              fact: fact,
              target: target,
              property: property,
              rank: claim['rank'] as String,
              qualified:
                  claim['qualifiers'] is Map &&
                  (claim['qualifiers'] as Map).keys.any(
                    (key) =>
                        property != 'P179' ||
                        !const {'P1545', 'P155', 'P156'}.contains(key),
                  ),
              reference: _reference(claim),
            ),
  ];

  static String? _reference(Map claim) {
    final refs = claim['references'];
    if (refs is! List) return null;
    for (final ref in refs) {
      if (ref case {'snaks': {'P854': final List urls}}) {
        for (final url in urls.whereType<Map>()) {
          final value = _value(url);
          if (value is! String || value.length > 1024) continue;
          final uri = Uri.tryParse(value);
          if (uri != null &&
              uri.scheme == 'https' &&
              uri.host.isNotEmpty &&
              uri.userInfo.isEmpty) {
            return value;
          }
        }
      }
    }
    return null;
  }

  @override
  void close() => _client.close(force: true);
}
