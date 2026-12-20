import 'package:flutter/foundation.dart';

import '../../../data/local/film_catalog_store.dart';
import '../../../data/models/film_catalog_item.dart';
import '../../../data/models/film_relation.dart';
import '../../controllers/film_catalog_controller.dart';

/// 画布视图使用的作品资料，字段与原型一致，另持有主项目作品与 identity。
class CanvasWork {
  const CanvasWork({
    required this.source,
    required this.id,
    required this.identity,
    required this.mediaType,
    required this.title,
    required this.originalTitle,
    required this.year,
    required this.overview,
    required this.poster,
    required this.backdrop,
    required this.vote,
    required this.genres,
    required this.runtime,
    required this.certification,
    required this.countries,
    required this.releaseDate,
    required this.director,
    required this.cast,
    required this.collectionId,
    required this.resourceCount,
    required this.seasonCount,
    this.externalSourceId,
  });

  /// 主项目作品，供播放、详情等入口复用。
  final FilmWork source;

  final int id;
  final String identity;
  final String mediaType;
  final String title;
  final String? originalTitle;
  final int? year;
  final String overview;
  final String? poster;
  final String? backdrop;
  final double? vote;
  final List<String> genres;
  final int? runtime;
  final String? certification;
  final List<String> countries;
  final String? releaseDate;
  final String director;
  final List<String> cast;
  final String? collectionId;
  final int resourceCount;
  final int seasonCount;
  final String? externalSourceId;

  bool get isSeries => mediaType == 'tv';
  String get typeLabel => isSeries ? '剧集' : '电影';
}

class CanvasCollection {
  const CanvasCollection({required this.id, required this.name});

  final String id;
  final String name;
}

class CanvasRelation {
  const CanvasRelation({
    required this.first,
    required this.second,
    required this.type,
  });

  final int first, second;
  final FilmRelationType type;

  int other(int id) => first == id ? second : first;
  bool touches(int id) => first == id || second == id;
  FilmRelationType typeFrom(int? id) => id == second ? type.reverse : type;
}

class CanvasLibrary {
  CanvasLibrary._({
    required this.works,
    required this.collections,
    required this.relations,
    required this.membersByCollection,
  });

  final List<CanvasWork> works;
  final List<CanvasCollection> collections;
  final List<CanvasRelation> relations;
  final Map<String, List<CanvasWork>> membersByCollection;

  late final Map<int, CanvasWork> byId = {
    for (final work in works) work.id: work,
  };
  late final Map<int, List<CanvasRelation>> relationsByWork = () {
    final map = <int, List<CanvasRelation>>{};
    for (final relation in relations) {
      map.putIfAbsent(relation.first, () => []).add(relation);
      map.putIfAbsent(relation.second, () => []).add(relation);
    }
    return map;
  }();

  List<CanvasRelation> relationsOf(int id) => relationsByWork[id] ?? const [];

  bool matchesQuery(CanvasWork work, String query) {
    if (query.isEmpty) return true;
    final value = query.toLowerCase();
    return work.title.toLowerCase().contains(value) ||
        (work.originalTitle?.toLowerCase().contains(value) ?? false) ||
        work.director.toLowerCase().contains(value);
  }

  /// 读取本地目录库的全部作品、合集与关系边；不发网络请求。
  ///
  /// [sources] 为可用来源集合，空集合表示当前没有可见来源。
  static Future<CanvasLibrary> load(
    FilmCatalogController catalog, {
    Set<String>? sources,
    String? anchor,
    Set<String> crossLibrarySources = const {},
  }) async {
    final store = catalog.store;
    final works = await store.works(type: null, sourceIds: sources, limit: -1);
    return _readGraph(store, works, sources, anchor, crossLibrarySources);
  }

  Future<CanvasLibrary> reloadGraph(
    FilmCatalogStore store, {
    required Set<String>? sources,
    String? anchor,
    Set<String> crossLibrarySources = const {},
  }) => _readGraph(
    store,
    [
      for (final work in works)
        if (work.externalSourceId == null) work.source,
    ],
    sources,
    anchor,
    crossLibrarySources,
    previous: this,
  );

  static Future<CanvasLibrary> _readGraph(
    FilmCatalogStore store,
    List<FilmWork> works,
    Set<String>? sources,
    String? anchor,
    Set<String> crossLibrarySources, {
    CanvasLibrary? previous,
  }) async {
    final collectionIds = {
      for (final collection in await store.collections()) collection.id,
    };
    final visibleIds = {for (final work in works) work.id};
    final externalSources =
        anchor == null ||
            crossLibrarySources.isEmpty ||
            !works.any((work) => work.identity == anchor)
        ? <int, String>{}
        : await store.crossLibraryManualRelationSources(
            anchor,
            crossLibrarySources,
          );
    externalSources.removeWhere((id, _) => visibleIds.contains(id));
    final externalWorks = externalSources.isEmpty
        ? const <FilmWork>[]
        : await store.works(
            type: null,
            sourceIds: crossLibrarySources,
            workIds: externalSources.keys.toSet(),
            limit: -1,
          );
    visibleIds.addAll(externalWorks.map((work) => work.id));
    final series = <String, CanvasCollection>{};
    final collectionOfWork = <int, String>{};
    for (final member in await store.filmRelationSeriesMemberships(
      sourceIds: sources,
    )) {
      if (!visibleIds.contains(member.workId)) continue;
      final id = member.id;
      if (!(collectionIds.contains(id) ||
          id.startsWith('manual:') ||
          id.startsWith('auto:'))) {
        continue;
      }
      series.putIfAbsent(id, () => CanvasCollection(id: id, name: member.name));
      // 保持合集优先，同一作品只显示一张卡片。
      collectionOfWork.putIfAbsent(member.workId, () => id);
    }

    final canvasWorks = [...works, ...externalWorks].map((work) {
      final collectionId = collectionOfWork[work.id];
      final old = previous?.byId[work.id];
      final externalSource = externalSources[work.id];
      return old != null &&
              old.collectionId == collectionId &&
              old.externalSourceId == externalSource
          ? old
          : _canvasWork(
              work,
              collectionId: collectionId,
              externalSourceId: externalSource,
            );
    }).toList();
    if (previous == null || externalWorks.isNotEmpty) canvasWorks.sort(_byYear);
    final byIdentity = {for (final work in canvasWorks) work.identity: work};

    final relations = <CanvasRelation>[];
    for (final edge in await store.allFilmRelationEdges(sourceIds: sources)) {
      final first = byIdentity[edge.first];
      final second = byIdentity[edge.second];
      if (first == null || second == null) continue;
      relations.add(
        CanvasRelation(
          first: first.id,
          second: second.id,
          type: FilmRelationType.values.byName(edge.type),
        ),
      );
    }

    if (previous != null &&
        listEquals(canvasWorks, previous.works) &&
        mapEquals(
          {for (final entry in series.values) entry.id: entry.name},
          {for (final entry in previous.collections) entry.id: entry.name},
        ) &&
        setEquals(
          {for (final edge in relations) (edge.first, edge.second, edge.type)},
          {
            for (final edge in previous.relations)
              (edge.first, edge.second, edge.type),
          },
        )) {
      return previous;
    }

    final membersByCollection = <String, List<CanvasWork>>{};
    for (final work in canvasWorks) {
      final id = work.collectionId;
      if (id != null) (membersByCollection[id] ??= []).add(work);
    }

    return CanvasLibrary._(
      works: canvasWorks,
      collections: series.values.toList(growable: false),
      relations: relations,
      membersByCollection: membersByCollection,
    );
  }

  static CanvasWork _canvasWork(
    FilmWork work, {
    String? collectionId,
    String? externalSourceId,
  }) {
    final metadata = work.metadata;
    final credits = metadata['credits'];
    final crew = credits is Map ? credits['crew'] : null;
    final cast = credits is Map ? credits['cast'] : null;
    final directors = [
      for (final person in _people(crew))
        if (person['job'] == 'Director' && person['name'] is String)
          (person['name'] as String).trim(),
    ].where((name) => name.isNotEmpty);
    final director = directors.isNotEmpty
        ? directors.join('、')
        : _text(metadata['director']);
    return CanvasWork(
      source: work,
      id: work.id,
      identity: work.identity,
      mediaType: work.type.name,
      title: work.title,
      originalTitle: _text(work.originalTitle),
      year: work.year,
      overview: work.overview,
      poster: work.posterPath,
      backdrop: work.backdropPath,
      vote: (metadata['vote_average'] as num?)?.toDouble(),
      genres: _genreNames(metadata['genres']),
      runtime: (metadata['runtime'] as num?)?.toInt(),
      certification: _text(metadata['certification']),
      countries: _textList(metadata['origin_country']),
      releaseDate: _text(metadata['release_date']),
      director: director ?? '',
      cast: [
        for (final person in _people(cast))
          if (person['name'] is String) (person['name'] as String).trim(),
      ].where((name) => name.isNotEmpty).take(3).toList(),
      collectionId: collectionId,
      externalSourceId: externalSourceId,
      resourceCount: work.resourceCount,
      seasonCount: work.seasonCount,
    );
  }

  static Iterable<Map> _people(Object? value) sync* {
    if (value is! List) return;
    for (final person in value) {
      if (person is Map) yield person;
    }
  }

  /// 兼容 TMDB 的字符串数组与服务器／NFO 的 `{name: ...}` 对象数组。
  static List<String> _genreNames(Object? value) {
    if (value is! List) return const [];
    final names = <String>[];
    for (final entry in value) {
      final name = switch (entry) {
        final String name => name,
        final Map map when map['name'] is String => map['name'] as String,
        _ => null,
      };
      if (name != null && name.trim().isNotEmpty) names.add(name.trim());
    }
    return names;
  }

  static List<String> _textList(Object? value) {
    if (value is! List) return const [];
    return [
      for (final entry in value)
        if (entry is String && entry.trim().isNotEmpty) entry.trim(),
    ];
  }

  static String? _text(Object? value) {
    if (value is! String) return null;
    final text = value.trim();
    return text.isEmpty ? null : text;
  }

  static int _byYear(CanvasWork a, CanvasWork b) {
    final year = (a.year ?? 0).compareTo(b.year ?? 0);
    return year != 0 ? year : a.title.compareTo(b.title);
  }
}
