import 'package:path/path.dart' as p;
import 'dart:typed_data';
import 'dart:io';
import '../../core/errors/app_exception.dart';

import '../../core/utils/video_filename_parser.dart';
import '../../data/local/film_catalog_store.dart';
import '../../data/models/film_catalog_item.dart';
import 'film_logo_selector.dart';
import 'season_video_playlist_collector.dart';
import 'special_video_playlist_collector.dart';
import 'tmdb_metadata_service.dart';
import 'film_file_metadata.dart';
import 'film_extra_classifier.dart';

class FilmMatchHint {
  const FilmMatchHint(this.title, this.year, this.ids, this.episode);
  final String title;
  final int? year;
  final Set<int> ids;
  final (int, int)? episode;
  bool get conflicting => ids.length > 1;
}

typedef _ApproximateTitle = ({int id, double score, bool sameYear, int votes});
typedef _TitleMatch = ({
  FilmWork? work,
  Set<int> ambiguous,
  List<_ApproximateTitle> candidates,
  bool fuzzy,
});
const _noTitleMatch = (
  work: null,
  ambiguous: <int>{},
  candidates: <_ApproximateTitle>[],
  fuzzy: false,
);
typedef _TitleQueryKey = (FilmMediaType, String, int?, bool);
typedef _TypedId = (FilmMediaType, int);
typedef _WorkFolder = ({String path, String title, int? year});
typedef _EpisodeGroup = (String, String, int?);
typedef _EntryMatch = ({
  FilmWork? work,
  String origin,
  bool wait,
  bool ambiguous,
  _ApproximateTitle? approximate,
  bool reviewRequired,
});

/// 核验 ID、标题与相近名称，歧义保留人工确认。
class FilmCatalogMatcher {
  FilmCatalogMatcher(
    this.store,
    this.tmdb, {
    this.filesFor,
    this.artworkBytes,
    this.logoBytes,
  });

  /// 匹配规则版本；升级后自动重算非人工绑定。
  static const matchingVersion = 1;
  final FilmCatalogStore store;
  final TmdbMetadataService tmdb;
  final Future<FilmFileMetadata?> Function(FilmCatalogRoot)? filesFor;
  final Future<Uint8List> Function(String)? artworkBytes;
  final Future<Uint8List> Function(String)? logoBytes;
  static final _explicitId = RegExp(
    r'\{tmdb-(\d+)\}|\[tmdb-(\d+)\]|\[tmdbid-(\d+)\]',
    caseSensitive: false,
  );
  static final _singleEpisode = RegExp(
    r'(?<![a-z0-9])s(\d{1,2})[ ._-]*e(\d{1,4})(?![a-z0-9])',
    caseSensitive: false,
  );
  static final _episodeTail = RegExp(
    r'^(?:[ ._+&~–—-]|to|and)*(?:e\d|s\d{1,2}[ ._-]*e\d|\d{1,4}(?![a-z0-9]))',
    caseSensitive: false,
  );
  static final _directoryYear = RegExp(r'(?<!\d)((?:19|20)\d{2})(?!\d)');
  static final _postEpisodeYear = RegExp(
    r'^[ ._-]+((?:19|20)\d{2})(?=$|[ ._-])',
  );
  static final _fractionalEpisodeDescription = RegExp(
    r'^[ ._-]+\d+\.\d+\s*(?:集|话|話|回)(?=$|[ ._+&~–—-])',
  );

  /// 番剧三位以上编号视为绝对集号，季号未知时留给人工映射。
  static final _absoluteEpisode = RegExp(
    r'(?:[ ._]+-[ ._]+|\[)(\d{3,4})(?:v\d+)?(?![a-z0-9])',
  );
  static final _resolution = RegExp(
    r'(?<![a-z0-9])(?:[248]k|(?:480|576|720|1080|1440|2160|4320)[pi]|\d{3,4}x\d{3,4})(?![a-z0-9])',
    caseSensitive: false,
  );

  static FilmMatchHint hint(FilmResource resource) {
    return scanHint(
      resource.name,
      resource.parentPath,
      resource.rootPath,
      type: resource.type,
    );
  }

  static FilmMatchHint scanHint(
    String name,
    String parentPath,
    String rootPath, {
    FilmMediaType? type,
  }) {
    final names = <String>[name];
    var directory = parentPath;
    while (filmPathWithin(directory, rootPath)) {
      if (directory.isNotEmpty) names.add(directory.split('/').last);
      if (directory == rootPath || directory.isEmpty) break;
      directory = p.posix.dirname(directory);
      if (directory == '.') directory = '';
    }
    final ids = <int>{};
    for (final name in names) {
      for (final match in _explicitId.allMatches(name)) {
        final id = int.parse(match[1] ?? match[2] ?? match[3]!);
        if (id > 0) ids.add(id);
      }
    }
    final matches = _singleEpisode.allMatches(name).toList();
    (int, int)? episode;
    int? episodeYear;
    if (matches.length == 1) {
      final tail = name.substring(matches.single.end);
      final year = _postEpisodeYear.firstMatch(tail);
      // 后置年份和描述性小数集号不表示合并集，整数季集仍须唯一。
      final episodeTail = tail
          .replaceFirst(_postEpisodeYear, '')
          .replaceFirst(_fractionalEpisodeDescription, '');
      if (!_episodeTail.hasMatch(episodeTail)) {
        final s = int.parse(matches.single[1]!);
        final e = int.parse(matches.single[2]!);
        if (e > 0) {
          episode = (s, e);
          episodeYear = year == null ? null : int.parse(year[1]!);
        }
      }
    }
    // 季集前的画质标记不参与作品名识别，季集仍从原文件名提取。
    var info = const VideoFilenameParser().parse(
      type == FilmMediaType.tv && episode != null
          ? name.replaceAll(_resolution, ' ')
          : name,
      movie: type == FilmMediaType.movie,
    );
    final clean = p
        .basenameWithoutExtension(name)
        .replaceAll(_explicitId, '')
        .trim();
    var title = info?.title ?? clean.replaceAll(RegExp(r'[._]+'), ' ');
    // 季集标记缺失时用解析结果补全，季号缺失再取最近的季目录。
    // 已存在 SxxExx 标记的文件由上面的合并集判定负责；三位以上的
    // 番剧编号按绝对集号处理，不在此补全。
    if (episode == null &&
        type == FilmMediaType.tv &&
        info != null &&
        !_singleEpisode.hasMatch(name) &&
        !(info.season == null && _absoluteEpisode.hasMatch(name))) {
      final number = info.special == null
          ? int.tryParse(info.episodes ?? '')
          : null;
      if (number != null && number > 0) {
        var season = info.season;
        if (season == null) {
          for (final folder in names.skip(1)) {
            final value = SeasonVideoPlaylistCollector.seasonFromFolder(folder);
            if (value != null) {
              season = value;
              break;
            }
          }
        }
        episode = (season ?? 1, number);
      }
    }
    // 解析失败时仍要去掉版本标记与尾部年份，避免年份进入检索词。
    final fallback = info == null ? VideoFilenameParser.fallback(name) : null;
    var fallbackYear = fallback?.year;
    if (info == null && fallback != null && fallback.title.isNotEmpty) {
      title = fallback.title;
    }
    // 只有季集标记的文件从作品目录取名，忽略中间的季目录。
    if (episode != null && info == null) {
      for (final folder in names.skip(1)) {
        final cleanFolder = folder
            .replaceAll(_explicitId, '')
            .replaceFirst(RegExp(r'^(?:19|20)\d{2}\s*[-–—]\s*'), '')
            .replaceFirst(RegExp(r'^\d{1,2}[.、]\s*'), '')
            .replaceAll(RegExp(r'^[《「『]+|[》」』]+$'), '')
            .trim();
        final parsed = const VideoFilenameParser().parse('$cleanFolder.mkv');
        final candidate =
            parsed?.title ??
            cleanFolder.replaceAll(RegExp(r'[._]+'), ' ').trim();
        if (RegExp(
          r'^(?:s\d+|season\s*\d+|第.+季|specials?|extras?|特[别別]篇|特典)$',
          caseSensitive: false,
        ).hasMatch(candidate)) {
          continue;
        }
        if (candidate.isNotEmpty) {
          title = candidate;
          info = parsed;
          fallbackYear = null;
          break;
        }
      }
    }
    var year = info?.year ?? fallbackYear ?? episodeYear;
    if (type == FilmMediaType.tv && episode != null && year == null) {
      for (final folder in names.skip(1)) {
        final years = _directoryYear.allMatches(folder).toList();
        if (years.length == 1) {
          year = int.parse(years.single[1]!);
          break;
        }
      }
    }
    return FilmMatchHint(title.trim(), year, ids, episode);
  }

  /// 容器名称是否只是季、特典或纯数字，不能代表作品身份。
  static bool genericContainerTitle(String title) {
    final value = title.trim();
    if (value.length < 2) return true;
    if (RegExp(r'^\d{1,4}$').hasMatch(value)) return true;
    if (SpecialVideoPlaylistCollector.isSpecialName(value)) return true;
    return SeasonVideoPlaylistCollector.seasonFromFolder(value) != null;
  }

  /// 条目容器（根下第一层目录）的名称与年份，作为文件名检索失败时的兜底依据。
  static ({String title, int? year})? containerHint(
    String parentPath,
    String rootPath,
  ) {
    final parent = parentPath.replaceAll('\\', '/');
    final root = rootPath.replaceAll('\\', '/');
    if (parent == root || !filmPathWithin(parent, root)) return null;
    final prefix = root.isEmpty ? '' : '$root/';
    final inside = parent.substring(prefix.length);
    if (inside.isEmpty) return null;
    return _folderHint(inside.split('/').first);
  }

  static ({String title, int? year})? _folderHint(String name) {
    var label = name.replaceFirst(RegExp(r'^\d{1,2}[.、]\s*'), '').trim();
    if (label.isEmpty) return null;
    final leadingYear = RegExp(
      r'^((?:19|20)\d{2})\s*[-–—]\s*',
    ).firstMatch(label);
    final trailingYear = RegExp(
      r'(?:[\s.-]+|[（(])((?:19|20)\d{2})[）)]?$',
    ).firstMatch(label);
    final year = int.tryParse(leadingYear?[1] ?? trailingYear?[1] ?? '');
    if (leadingYear != null) {
      label = label.substring(leadingYear.end);
    } else if (trailingYear != null) {
      label = label.substring(0, trailingYear.start);
    }
    label = label
        .replaceAll(RegExp(r'[《》「」『』]'), ' ')
        .replaceAll(RegExp(r'^[\s\-–—.:：]+|[\s\-–—.:：]+$'), '')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    final stripped = VideoFilenameParser.stripVersionMarkers(label);
    final title = stripped.isEmpty ? label : stripped;
    return title.isEmpty ? null : (title: title, year: year);
  }

  static Iterable<_WorkFolder> _ancestors(String parent, String root) sync* {
    for (
      var directory = parent;
      directory != root && filmPathWithin(directory, root);
      directory = p.posix.dirname(directory) == '.'
          ? ''
          : p.posix.dirname(directory)
    ) {
      final name = p.posix.basename(directory);
      if (genericContainerTitle(name)) continue;
      final folder = _folderHint(name);
      if (folder == null || genericContainerTitle(folder.title)) continue;
      yield (path: directory, title: folder.title, year: folder.year);
    }
  }

  static _WorkFolder? _namedFolder(
    FilmScanEntry entry,
    FilmCatalogRoot root,
    FilmMatchHint hint,
  ) {
    final key = _identityKey(hint.title);
    _WorkFolder? result;
    for (final folder in _ancestors(entry.parentPath, root.path)) {
      if (_identityKey(folder.title) == key &&
          (folder.year == null ||
              hint.year == null ||
              hint.episode != null ||
              folder.year == hint.year)) {
        result = folder;
      }
    }
    return result;
  }

  static FilmMediaType? _categoryType(String parent, String root) {
    for (final folder in _ancestors(parent, root)) {
      final type = switch (_identityKey(folder.title)) {
        'movie' ||
        'movies' ||
        'moviesdata' ||
        'films' ||
        '电影' ||
        '電影' => FilmMediaType.movie,
        'tv' ||
        'tvshows' ||
        'series' ||
        'episodedata' ||
        '剧集' ||
        '劇集' => FilmMediaType.tv,
        _ => null,
      };
      if (type != null) return type;
    }
    return null;
  }

  Future<FilmWork> _details(FilmMediaType type, int id, String language) async {
    final read = logoBytes;
    final cached = read == null ? null : await store.cachedWork(type, id);
    final previous = cached?.metadata['logo_path'] as String?;
    return tmdb.details(
      type,
      id,
      language,
      chooseLogo: read == null
          ? null
          : (candidates) async {
              if (previous != null &&
                  cached?.metadata['logo_selection_version'] ==
                      logoSelectionVersion &&
                  candidates.any((c) => c.path == previous)) {
                return previous;
              }
              return selectBestLogo(
                candidates,
                read: read,
                preferredPath: previous,
              );
            },
    );
  }

  Future<FilmWork> lookup(
    FilmMediaType type,
    int id, {
    bool refresh = false,
  }) async {
    final language = await store.language();
    final cached = await store.cachedWork(type, id);
    if (!refresh &&
        cached?.language == language &&
        (type != FilmMediaType.movie ||
            cached!.metadataOrigin != 'network' ||
            cached.metadata.containsKey('belongs_to_collection') ||
            !await tmdb.hasToken())) {
      return cached!;
    }
    return _details(type, id, language);
  }

  Future<FilmScanMetadataSession> scanSession(
    FilmCatalogRoot root, {
    required bool Function() cancelled,
    bool lazyBindings = false,
  }) async {
    final bindings = lazyBindings
        ? <String, FilmScanBinding>{}
        : await store.scanBindings(root.id);
    final local = await filesFor?.call(root);
    var enabled = false;
    String? credentialError;
    try {
      enabled = local?.localMode != true && await tmdb.hasToken();
    } on FilmCatalogException catch (cause) {
      credentialError = cause.code;
    }
    return FilmScanMetadataSession(
        this,
        root,
        bindings,
        enabled || local != null,
        await store.language(),
        cancelled,
      )
      ..lazyBindings = lazyBindings
      ..error = credentialError
      ..files = local
      ..networkEnabled = enabled
      ..staleBindings = await store.matcherVersion() < matchingVersion;
  }

  Future<Map<String, dynamic>?> loadSeason(
    FilmWork work,
    int number, {
    bool refresh = false,
  }) async {
    final language = await store.language();
    final cached = await store.season(work.id, number, language: language);
    if (filesFor != null) {
      final resources = await store.resources(workId: work.id, limit: 1);
      if (resources.isNotEmpty) {
        final root = (await store.root(resources.first.rootId))!;
        if ((await filesFor!(root))?.localMode == true && !refresh) {
          return cached;
        }
      }
    }
    if (work.tmdbId <= 0 || work.metadataOrigin != 'network') return cached;
    if (!refresh && cached != null) return cached;
    Map<String, dynamic> metadata;
    try {
      metadata = await tmdb.season(work.tmdbId, number, language);
    } on FilmCatalogException catch (cause) {
      // TMDB 未收录的季使用作品资料展示，其他请求错误继续上报。
      if (cause.code == 'metadataNotFound') return null;
      rethrow;
    }
    await store.saveSeason(work.id, number, language, metadata);
    return metadata;
  }

  /// 整理已提交资源，人工关联与人工季集始终优先。
  Future<void> organize(int rootId, {bool Function()? cancelled}) async {
    if (!await tmdb.hasToken()) return;
    final details = <(FilmMediaType, int), FilmWork>{};
    final seasons = <(int, int)>{};
    var offset = 0;
    while (true) {
      if (cancelled?.call() == true) return;
      final batch = await store.resources(
        rootId: rootId,
        limit: 200,
        offset: offset,
      );
      if (batch.isEmpty) break;
      offset += batch.length;
      for (final initial in batch) {
        if (cancelled?.call() == true) return;
        if (initial.availability != 'present') continue;
        var resource = initial;
        final suggestion = hint(resource);
        if (resource.workId == null && !suggestion.conflicting) {
          final folderWork = resource.type == FilmMediaType.tv
              ? await store.directoryWork(resource)
              : null;
          if (folderWork != null &&
              suggestion.ids.isNotEmpty &&
              suggestion.ids.single != folderWork.tmdbId) {
            continue;
          }
          FilmWork? work;
          if (suggestion.ids.isNotEmpty && resource.type != null) {
            final key = (resource.type!, suggestion.ids.single);
            work = details[key] ??= await lookup(key.$1, key.$2);
          } else {
            work = folderWork;
          }
          if (work == null) continue;
          if (cancelled?.call() == true) return;
          await store.bind(
            [resource],
            work,
            origin: suggestion.ids.isNotEmpty ? 'explicit' : 'folder',
          );
          resource = (await store.resource(resource.id))!;
        }
        if (resource.type != FilmMediaType.tv ||
            resource.workId == null ||
            resource.mappingOrigin == 'manual' ||
            suggestion.episode == null) {
          continue;
        }
        if (suggestion.conflicting && resource.bindingOrigin != 'manual') {
          continue;
        }
        final work = (await store.work(resource.workId!))!;
        final episode = suggestion.episode!;
        final key = (work.id, episode.$1);
        if (seasons.add(key)) await loadSeason(work, episode.$1);
        if (cancelled?.call() == true) return;
        if (resource.season != episode.$1 || resource.episode != episode.$2) {
          await store.mapEpisodes({resource: episode}, origin: 'filename');
        }
      }
    }
  }

  Future<void> confirm(
    List<FilmResource> resources,
    FilmMediaType type,
    int id, {
    String? directoryPath,
  }) async {
    final work = await lookup(type, id);
    await store.bind(resources, work, directoryPath: directoryPath);
    for (final resource in resources) {
      final root = (await store.root(resource.rootId))!;
      final files = await filesFor?.call(root);
      if (files?.canWrite != true) continue;
      try {
        final current = (await store.resourceAt(
          resource.sourceId,
          resource.path,
        ))!;
        await files!.writeWork(
          work,
          current,
          seriesDirectory: directoryPath,
          seasonMetadata: current.season == null
              ? null
              : await store.season(current.workId!, current.season!),
          poster: work.posterPath == null
              ? null
              : await artworkBytes?.call(work.posterPath!),
          backdrop: work.backdropPath == null
              ? null
              : await artworkBytes?.call(work.backdropPath!),
        );
      } on FilmCatalogException {
        throw const FilmCatalogException('metadataWriteFailed');
      } on FileSystemException {
        throw const FilmCatalogException('metadataWriteFailed');
      } on AppException {
        throw const FilmCatalogException('metadataWriteFailed');
      }
    }
    // 作品关联先保存，季资料请求错误由界面单独显示。
  }

  Future<void> verifyEpisodes(List<int> resourceIds) async {
    final seasons = <(int, int)>{};
    for (final id in resourceIds) {
      final resource = await store.resource(id);
      if (resource == null ||
          resource.type != FilmMediaType.tv ||
          resource.workId == null ||
          resource.mappingOrigin == 'manual') {
        continue;
      }
      final episode = hint(resource).episode;
      if (episode == null) continue;
      final work = (await store.work(resource.workId!))!;
      final key = (work.id, episode.$1);
      if (seasons.add(key)) await loadSeason(work, episode.$1);
      await store.mapEpisodes({resource: episode}, origin: 'filename');
    }
  }

  /// 同一作品的兄弟容器若剧集重叠且名称差异不是版本标记，保留证据最强的一方。
  /// 真实库中同级目录代表不同作品，把两个作品当作版本是身份识别错误。
  Future<int> resolveConflicts(int rootId) async {
    final root = await store.root(rootId);
    if (root == null) return 0;
    final resources = await store.resources(rootId: rootId);
    final containers = <String, List<FilmResource>>{};
    final episodes = <String, Set<(int?, int?)>>{};
    for (final resource in resources) {
      if (resource.type != FilmMediaType.tv || resource.workId == null) {
        continue;
      }
      final container = root.isMixed
          ? _namedFolder(
              FilmScanEntry(
                path: resource.path,
                parentPath: resource.parentPath,
                name: resource.name,
                mediaKind: resource.mediaKind,
              ),
              root,
              hint(resource),
            )?.path
          : _containerOf(resource);
      if (container == null) continue;
      (containers[container] ??= []).add(resource);
      (episodes[container] ??= {}).add((resource.season, resource.episode));
    }
    final byWork = <int, List<String>>{};
    for (final entry in containers.entries) {
      final workId = entry.value.first.workId!;
      (byWork[workId] ??= []).add(entry.key);
    }
    final losers = <int>[];
    for (final group in byWork.entries) {
      if (group.value.length < 2) continue;
      final labels = {
        for (final path in group.value)
          path: VideoFilenameParser.stripVersionMarkers(p.posix.basename(path)),
      };
      final conflicts = <String, Set<String>>{
        for (final path in group.value) path: <String>{},
      };
      var conflict = false;
      for (var i = 0; i < group.value.length; i++) {
        for (var j = i + 1; j < group.value.length; j++) {
          final a = group.value[i];
          final b = group.value[j];
          if (p.posix.dirname(a) != p.posix.dirname(b)) continue;
          if (_identityKey(labels[a]!) == _identityKey(labels[b]!)) continue;
          if (episodes[a]!.intersection(episodes[b]!).isEmpty) continue;
          conflict = true;
          conflicts[a]!.add(b);
          conflicts[b]!.add(a);
        }
      }
      if (!conflict) continue;
      final work = await store.work(group.key);
      if (work == null) continue;
      double score(String path) {
        final key = FilmScanMetadataSession._nameKey(labels[path]!);
        return [
              FilmScanMetadataSession._nameKey(work.title),
              FilmScanMetadataSession._nameKey(work.originalTitle),
            ]
            .map((title) => FilmScanMetadataSession._similarity(key, title))
            .reduce((x, y) => x > y ? x : y);
      }

      final pending = Set<String>.of(conflicts.keys);
      while (pending.isNotEmpty) {
        final seed = pending.first;
        final component = <String>{seed};
        final queue = <String>[seed];
        while (queue.isNotEmpty) {
          for (final next in conflicts[queue.removeLast()]!) {
            if (component.add(next)) {
              queue.add(next);
            }
          }
        }
        pending.removeAll(component);
        if (component.length < 2) continue;
        final ranked = component.toList()
          ..sort((a, b) {
            final byScore = score(b).compareTo(score(a));
            if (byScore != 0) return byScore;
            final byCount = containers[b]!.length.compareTo(
              containers[a]!.length,
            );
            return byCount != 0 ? byCount : a.compareTo(b);
          });
        for (final path in ranked.skip(1)) {
          losers.addAll(
            containers[path]!
                .where((r) => r.bindingOrigin != 'manual')
                .map((r) => r.id),
          );
        }
      }
    }
    return losers.isEmpty ? 0 : store.clearBindings(losers);
  }

  /// 特典目录内没有季集标记的媒体按 S00 顺序编号，避免长期留在待整理。
  Future<int> assignExtras(int rootId) async {
    final resources = await store.resources(rootId: rootId);
    final pending = <int, List<FilmResource>>{};
    for (final resource in resources) {
      if (resource.type != FilmMediaType.tv ||
          resource.workId == null ||
          resource.season != null ||
          resource.mappingOrigin == 'manual' ||
          !(resource.isExtra || _insideSpecials(resource))) {
        continue;
      }
      (pending[resource.workId!] ??= []).add(resource);
    }
    var assigned = 0;
    for (final entry in pending.entries) {
      var next = 1;
      for (final resource in resources) {
        if (resource.workId != entry.key ||
            resource.season != 0 ||
            resource.episode == null) {
          continue;
        }
        if (resource.episode! >= next) next = resource.episode! + 1;
      }
      final ordered = entry.value..sort((a, b) => a.path.compareTo(b.path));
      final mappings = <FilmResource, (int, int)>{};
      for (final resource in ordered) {
        mappings[resource] = (0, next++);
      }
      await store.mapEpisodes(mappings, origin: 'filename');
      assigned += mappings.length;
    }
    return assigned;
  }

  /// 资源是否位于条目容器下的特典目录中。
  static bool _insideSpecials(FilmResource resource) {
    final path = resource.path.replaceAll('\\', '/');
    final root = resource.rootPath.replaceAll('\\', '/');
    final prefix = root.isEmpty ? '' : '$root/';
    if (!path.startsWith(prefix)) return false;
    final parts = path.substring(prefix.length).split('/');
    if (parts.length < 3) return false;
    for (final part in parts.skip(1).take(parts.length - 2)) {
      if (SpecialVideoPlaylistCollector.isSpecialName(part)) return true;
    }
    return false;
  }

  /// 容器名称归一化：只去标点与大小写，不抹掉剧场版等区分后缀。
  static String _identityKey(String value) => value.toLowerCase().replaceAll(
    RegExp(r'''[\s._:\-–—'’"()\[\]{}!?，。：、！？」「『』《》·・~～〜]+'''),
    '',
  );

  static String? _containerOf(FilmResource resource) {
    final parent = resource.parentPath.replaceAll('\\', '/');
    final root = resource.rootPath.replaceAll('\\', '/');
    if (parent == root) return null;
    final prefix = root.isEmpty ? '' : '$root/';
    if (!parent.startsWith(prefix)) return null;
    final rest = parent.substring(prefix.length);
    if (rest.isEmpty) return null;
    return '$prefix${rest.split('/').first}';
  }

  Future<Map<FilmResource, (int, int)>> mappingPreview(
    List<FilmResource> resources,
    int season,
    int firstEpisode,
  ) async {
    if (resources.isEmpty ||
        season < 0 ||
        firstEpisode <= 0 ||
        resources.first.workId == null ||
        resources.any((r) => r.workId != resources.first.workId)) {
      throw const FilmCatalogException('invalidEpisode');
    }
    final mappings = <FilmResource, (int, int)>{};
    for (var i = 0; i < resources.length; i++) {
      final episode = firstEpisode + i;
      mappings[resources[i]] = (season, episode);
    }
    return mappings;
  }

  Future<void> refresh(FilmWork work) async {
    await store.refreshWork(
      await lookup(work.type, work.tmdbId, refresh: true),
    );
    if (work.type == FilmMediaType.tv) {
      final resources = await store.resources(workId: work.id);
      final numbers = resources
          .map((r) => r.season ?? hint(r).episode?.$1)
          .whereType<int>()
          .toSet();
      for (final number in numbers) {
        await loadSeason(work, number, refresh: true);
      }
    }
  }
}

/// 刮削任务共享作品与季缓存，扫描任务只提供发现的文件。
class FilmScanMetadataSession {
  FilmScanMetadataSession(
    this.matcher,
    this.root,
    this._existing,
    this.enabled,
    this.language,
    this.cancelled,
  );
  final FilmCatalogMatcher matcher;
  final FilmCatalogRoot root;
  final bool enabled;
  final String language;
  final bool Function() cancelled;
  final Map<String, FilmScanBinding> _existing;
  final matches = <String, FilmScanMatch>{};
  final _lookupRequests = <_TypedId, Future<FilmWork>>{};
  final _queryRequests = <_TitleQueryKey, Future<_TitleMatch>>{};
  final _titleRequests = <_TypedId, Future<List<String>>>{};
  final _seasonLoads = <(int, int), Future<Map<String, dynamic>?>>{};
  final _queries = <_TitleQueryKey, _TitleMatch>{};
  final _works = <_TypedId, FilmWork>{};
  final _titles = <_TypedId, List<String>>{};
  final _seasons = <(int, int), Map<String, dynamic>?>{};
  static final _bilingualTitle = RegExp(
    r'^([\u3400-\u9fff][\u3400-\u9fff\s\d:：·!?！？~～–—-]*?)\s+([a-zA-Z].*)$',
  );
  static final _subtitleSeparator = RegExp(r'[：:～〜]|\s[–—-]\s');
  static final _titleNumber = RegExp(r'\d+');
  String? error;
  bool networkEnabled = true;
  FilmFileMetadata? files;
  int scraped = 0;
  bool staleBindings = false;
  bool lazyBindings = false;
  FilmExtraClassifier? _extraClassifier;
  Future<void>? _evidenceLoad;
  final _episodes = <_EpisodeGroup, Set<(int, int)>>{};
  final _folderTypes = <String, Set<FilmMediaType>>{};
  static const needsEvidence = 'needsEpisodeEvidence';

  void releaseCommitted(Iterable<String> keys) {
    for (final key in keys) {
      matches.remove(key);
      _existing.remove(key);
    }
  }

  void resume() {
    error = null;
    networkEnabled = files?.localMode != true;
  }

  static bool canRetryAtQueueEnd(String code) => switch (code) {
    'metadataConnectionFailed' ||
    'metadataTimeout' ||
    'metadataRequestFailed' => true,
    _ => false,
  };

  static String _nameKey(String name) => name
      .toLowerCase()
      .replaceAll(RegExp(r'剧场版|劇場版'), '')
      .replaceAll(
        RegExp(r'''[\s._:\-–—'’"()\[\]{}!?，。：、！？」「『』《》·・~～〜]+'''),
        '',
      );

  // 归一化编辑距离支持错字、漏字和相邻字对调，保留续作数字。
  static double _similarity(String a, String b, {bool allowShort = false}) {
    if (a == b) return 1;
    if (a.isEmpty ||
        b.isEmpty ||
        !allowShort && (a.length < 4 || b.length < 4)) {
      return 0;
    }
    final digits = RegExp(r'\d+');
    if (digits.allMatches(a).map((m) => m[0]).join(',') !=
        digits.allMatches(b).map((m) => m[0]).join(',')) {
      return 0;
    }
    final distances = List.generate(
      a.length + 1,
      (_) => List<int>.filled(b.length + 1, 0),
    );
    for (var i = 0; i <= a.length; i++) {
      distances[i][0] = i;
    }
    for (var j = 0; j <= b.length; j++) {
      distances[0][j] = j;
    }
    for (var i = 1; i <= a.length; i++) {
      for (var j = 1; j <= b.length; j++) {
        final costs = [
          distances[i - 1][j] + 1,
          distances[i][j - 1] + 1,
          distances[i - 1][j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1),
          if (i > 1 && j > 1 && a[i - 1] == b[j - 2] && a[i - 2] == b[j - 1])
            distances[i - 2][j - 2] + 1,
        ];
        distances[i][j] = costs.reduce((x, y) => x < y ? x : y);
      }
    }
    final length = a.length > b.length ? a.length : b.length;
    return 1 - distances[a.length][b.length] / length;
  }

  static _ApproximateTitle? _closer(
    _ApproximateTitle? a,
    _ApproximateTitle? b,
  ) {
    if (a == null) return b;
    if (b == null) return a;
    if (a.score != b.score) return a.score > b.score ? a : b;
    if (a.sameYear != b.sameYear) return a.sameYear ? a : b;
    if (a.votes != b.votes) return a.votes > b.votes ? a : b;
    return a.id <= b.id ? a : b;
  }

  static _ApproximateTitle? _closest(
    Iterable<_ApproximateTitle> candidates, {
    Set<int>? compatible,
    bool requireClear = false,
  }) {
    _ApproximateTitle? best;
    for (final candidate in candidates) {
      if (compatible == null || compatible.contains(candidate.id)) {
        best = _closer(best, candidate);
      }
    }
    if (requireClear && best != null) {
      final closest = best;
      if (closest.score < .8 ||
          candidates.any(
            (other) =>
                other.id != closest.id &&
                closest.score - other.score < .08 &&
                (!closest.sameYear || other.sameYear),
          )) {
        return null;
      }
    }
    return best;
  }

  static double _approximateSimilarity(
    String title,
    String fullKey,
    String queryKey,
    String Function(String) nameKey,
    double score,
  ) {
    final separator = _subtitleSeparator.firstMatch(title);
    if (score >= .92 ||
        separator == null ||
        queryKey.length < 4 ||
        nameKey(title.substring(0, separator.start)) != queryKey) {
      return score;
    }
    String numbers(String key) =>
        _titleNumber.allMatches(key).map((m) => m[0]).join(',');
    // 主标题相同可作为近似证据，续作编号仍参与判断。
    return numbers(fullKey) == numbers(queryKey) ? .92 : score;
  }

  Future<FilmWork> _lookup(FilmMediaType type, int id) =>
      _lookupRequests.putIfAbsent(
        (type, id),
        () => _lookupUnshared(type, id).whenComplete(() {
          _lookupRequests.remove((type, id));
        }),
      );

  Future<FilmWork> _lookupUnshared(FilmMediaType type, int id) async {
    if (cancelled()) throw const FilmCatalogException('cancelled');
    if (_works[(type, id)] case final work?) return work;
    final cached = await matcher.store.cachedWork(type, id);
    if (cancelled()) throw const FilmCatalogException('cancelled');
    return _works[(type, id)] =
        cached?.language == language &&
            (type != FilmMediaType.movie ||
                cached!.metadataOrigin != 'network' ||
                cached.metadata.containsKey('belongs_to_collection'))
        ? cached!
        : await matcher._details(type, id, language);
  }

  Future<_TitleMatch> _search(
    FilmMediaType type,
    FilmMatchHint hint, {
    bool exactOnly = false,
  }) {
    final key = (
      type,
      FilmCatalogMatcher._identityKey(hint.title),
      hint.year,
      exactOnly,
    );
    return _queryRequests.putIfAbsent(
      key,
      () => _searchUnshared(key, hint).whenComplete(() {
        _queryRequests.remove(key);
      }),
    );
  }

  Future<_TitleMatch> _searchUnshared(
    _TitleQueryKey key,
    FilmMatchHint hint,
  ) async {
    if (hint.title.isEmpty) return _noTitleMatch;
    if (_queries[key] case final cached?) return cached;
    // 完整名称是主要证据，双语拆分只补充解释，不能推翻完整名称的结论。
    var result = await _matchTitles(key, hint, [hint.title]);
    if (result.work == null && result.ambiguous.isEmpty) {
      final parts = _splitBilingualTitle(hint.title);
      if (parts != null) {
        final split = await _matchTitles(key, hint, [hint.title, ...parts]);
        result = (
          work: split.work,
          ambiguous: split.ambiguous,
          candidates: [...result.candidates, ...split.candidates],
          fuzzy: split.fuzzy,
        );
      }
    }
    if (cancelled()) throw const FilmCatalogException('cancelled');
    return _queries[key] = result;
  }

  /// 仅当两段分别以中文字符与拉丁字母为主时，才视为同一作品的双语标题并列。
  static List<String>? _splitBilingualTitle(String title) {
    final match = _bilingualTitle.firstMatch(title);
    if (match == null) return null;
    final cjk = match[1]!.trim();
    final latin = match[2]!.trim();
    if (cjk.length < 2 || latin.length < 2) return null;
    if (_cjkRatio(cjk) < .6 || _latinRatio(latin) < .6) return null;
    final digits = RegExp(r'\d+');
    if (digits.allMatches(cjk).map((m) => m[0]).join(',') !=
        digits.allMatches(latin).map((m) => m[0]).join(',')) {
      return null;
    }
    return [cjk, latin];
  }

  static double _cjkRatio(String value) => value.isEmpty
      ? 0
      : value.runes.where((r) => r >= 0x3400 && r <= 0x9fff).length /
            value.runes.length;

  static double _latinRatio(String value) => value.isEmpty
      ? 0
      : value.runes
                .where(
                  (r) =>
                      (r >= 0x41 && r <= 0x5a) ||
                      (r >= 0x61 && r <= 0x7a) ||
                      r == 0x20,
                )
                .length /
            value.runes.length;

  Future<_TitleMatch> _matchTitles(
    _TitleQueryKey key,
    FilmMatchHint hint,
    List<String> names,
  ) async {
    final nameKey = hint.year == null || key.$4
        ? FilmCatalogMatcher._identityKey
        : _nameKey;
    final nameKeys = names.map(nameKey).toSet();
    final candidates = <int, FilmWork>{};
    Future<void> collect(int page) async {
      // 双语名称分别检索并合并候选，名称证据冲突时保留待整理。
      for (final name in names) {
        if (cancelled()) throw const FilmCatalogException('cancelled');
        for (final candidate in await matcher.tmdb.search(
          key.$1,
          name,
          language,
          year: hint.year,
          page: page,
        )) {
          candidates[candidate.tmdbId] = candidate;
        }
      }
    }

    await collect(1);
    // 首页候选没有可用结论时补读第二页，只额外消耗一次请求。
    if (hint.year == null && candidates.length >= 20) {
      await collect(2);
      return _rankTitles(key, hint, nameKey, nameKeys, candidates);
    }
    var result = await _rankTitles(key, hint, nameKey, nameKeys, candidates);
    if (result.work == null && candidates.length >= 20) {
      await collect(2);
      result = await _rankTitles(key, hint, nameKey, nameKeys, candidates);
    }
    return result;
  }

  Future<_TitleMatch> _rankTitles(
    _TitleQueryKey query,
    FilmMatchHint hint,
    String Function(String) nameKey,
    Set<String> nameKeys,
    Map<int, FilmWork> candidates,
  ) async {
    final type = query.$1;
    final year = hint.year;
    final eligible = {
      for (final work in candidates.values)
        if (type != FilmMediaType.movie || year == null || work.year == year)
          work.tmdbId: work,
    };
    final exact = {
      for (final work in eligible.values)
        if (nameKeys.contains(nameKey(work.title)) ||
            nameKeys.contains(nameKey(work.originalTitle)))
          work.tmdbId: work,
    };
    final approximate = <_ApproximateTitle>[];
    void consider(FilmWork work, double score) {
      if (score <= 0) return;
      approximate.add((
        id: work.tmdbId,
        score: score,
        sameYear: year != null && work.year == year,
        votes: (work.metadata['vote_count'] as num?)?.toInt() ?? 0,
      ));
    }

    for (final work in exact.values) {
      consider(work, 1);
    }
    var fuzzy = false;
    if (exact.isEmpty) {
      final scores = <(int, double)>[];
      for (final candidate in eligible.values) {
        if (cancelled()) throw const FilmCatalogException('cancelled');
        final key = (type, candidate.tmdbId);
        final titles = _titles[key] ??= await _titleRequests.putIfAbsent(
          key,
          () => matcher.tmdb
              .matchingTitles(type, candidate.tmdbId)
              .whenComplete(() {
                _titleRequests.remove(key);
              }),
        );
        var score = 0.0;
        var approximateScore = 0.0;
        for (final title in [
          candidate.title,
          candidate.originalTitle,
          ...titles,
        ]) {
          final titleKey = nameKey(title);
          for (final name in nameKeys) {
            final similarity = _similarity(titleKey, name, allowShort: true);
            if (similarity > score) score = similarity;
            final near = _approximateSimilarity(
              title,
              titleKey,
              name,
              nameKey,
              similarity,
            );
            if (near > approximateScore) approximateScore = near;
          }
        }
        scores.add((candidate.tmdbId, score));
        consider(candidate, approximateScore);
        if (score == 1) {
          exact[candidate.tmdbId] = candidate;
        }
      }
      if (!query.$4 && exact.isEmpty && scores.isNotEmpty) {
        scores.sort((a, b) => b.$2.compareTo(a.$2));
        if (scores.first.$2 >= .85 &&
            (scores.length == 1 || scores.first.$2 - scores[1].$2 >= .08)) {
          exact[scores.first.$1] = eligible[scores.first.$1]!;
          fuzzy = true;
        }
      }
    }
    // 剧集年份仅消除同名歧义，后续季的发行年可以不同于首播年。
    var matchedYear = false;
    if (type == FilmMediaType.tv && exact.length > 1 && year != null) {
      final sameYear = exact.values.where((work) => work.year == year).toList();
      if (sameYear.length == 1) {
        exact
          ..clear()
          ..[sameYear.single.tmdbId] = sameYear.single;
        matchedYear = true;
      }
    }
    FilmWork? work;
    if (exact.length == 1) {
      work = await _lookup(type, exact.keys.single);
      final titles = [
        work.title,
        work.originalTitle,
        ...?_titles[(type, work.tmdbId)],
      ];
      if (!titles.any((title) {
            return nameKeys.any(
              (name) => _similarity(nameKey(title), name) >= (fuzzy ? .85 : 1),
            );
          }) ||
          ((type == FilmMediaType.movie || matchedYear) &&
              year != null &&
              work.year != year)) {
        work = null;
      }
    }
    return (
      work: work,
      ambiguous: exact.length > 1 ? exact.keys.toSet() : const <int>{},
      candidates: approximate,
      fuzzy: fuzzy,
    );
  }

  FilmMatchHint _hintFor(FilmScanEntry entry, FilmMediaType type) =>
      FilmCatalogMatcher.scanHint(
        entry.name,
        entry.parentPath,
        root.path,
        type: type,
      );

  _EpisodeGroup _group(
    FilmScanEntry entry,
    FilmMatchHint hint,
    _WorkFolder? folder,
  ) => (
    folder?.path ?? entry.parentPath,
    FilmCatalogMatcher._identityKey(folder?.title ?? hint.title),
    folder == null ? hint.year : folder.year,
  );

  Future<void> _loadEpisodeEvidence() => _evidenceLoad ??=
      _buildEpisodeEvidence().onError<FilmCatalogException>((error, stack) {
        _evidenceLoad = null;
        Error.throwWithStackTrace(error, stack);
      });

  Future<void> _buildEpisodeEvidence() async {
    _episodes.clear();
    _folderTypes.clear();
    await for (final entry in matcher.store.committedScrapeEntries(root.id)) {
      if (cancelled()) throw const FilmCatalogException('cancelled');
      if (FilmExtraClassifier.excludedPath(entry.parentPath)) continue;
      final tv = _hintFor(entry, FilmMediaType.tv);
      if (tv.conflicting) continue;
      final extra = _extraClassifier!.classify(
        name: entry.name,
        path: entry.path,
        rootPath: root.path,
        mediaKind: entry.mediaKind,
      );
      if (extra.isExtra) continue;
      final type =
          root.type ??
          (tv.episode != null ? FilmMediaType.tv : FilmMediaType.movie);
      final hint = type == FilmMediaType.tv ? tv : _hintFor(entry, type);
      final folder = FilmCatalogMatcher._namedFolder(entry, root, hint);
      final episode = tv.episode;
      if (root.isMixed &&
          folder != null &&
          (type == FilmMediaType.movie || (episode?.$1 ?? 0) > 0)) {
        (_folderTypes[folder.path] ??= {}).add(type);
      }
      if (type == FilmMediaType.tv && episode != null && episode.$1 > 0) {
        (_episodes[_group(entry, tv, folder)] ??= {}).add(episode);
      }
    }
  }

  Future<Map<String, dynamic>?> _season(FilmWork work, int number) {
    final key = (work.tmdbId, number);
    if (_seasons.containsKey(key)) return Future.value(_seasons[key]);
    return _seasonLoads.putIfAbsent(key, () async {
      try {
        final cached = work.id == 0
            ? null
            : await matcher.store.season(work.id, number, language: language);
        if (cancelled()) throw const FilmCatalogException('cancelled');
        return _seasons[key] =
            cached ?? await matcher.tmdb.season(work.tmdbId, number, language);
      } on FilmCatalogException catch (error) {
        if (error.code != 'metadataNotFound') rethrow;
        return _seasons[key] = null;
      } finally {
        _seasonLoads.remove(key);
      }
    });
  }

  Future<FilmWork?> _matchEpisodes(Set<int> ids, Set<(int, int)> seen) async {
    final seasons = <int, Set<int>>{};
    for (final (season, episode) in seen) {
      (seasons[season] ??= {}).add(episode);
    }
    int? compatible;
    for (final id in ids) {
      // 仅核验本地实际出现的季和集，资料请求与最终入库共用缓存。
      final candidate = FilmWork(
        type: FilmMediaType.tv,
        tmdbId: id,
        title: '',
        originalTitle: '',
        overview: '',
        language: language,
      );
      var covers = true;
      for (final season in seasons.entries) {
        final data = await _season(candidate, season.key);
        final episodes = (data?['episodes'] as List?)
            ?.whereType<Map>()
            .map((row) => row['episode_number'])
            .toSet();
        if (episodes == null || !episodes.containsAll(season.value)) {
          covers = false;
          break;
        }
      }
      if (!covers) continue;
      if (compatible != null) return null;
      compatible = id;
    }
    return compatible == null ? null : _lookup(FilmMediaType.tv, compatible);
  }

  Future<_EntryMatch> _matchType(
    FilmScanEntry entry,
    FilmMediaType type,
    FilmMatchHint hint, {
    required bool extra,
    required bool inputComplete,
    required bool exactOnly,
    _WorkFolder? trusted,
  }) async {
    final named = FilmCatalogMatcher._namedFolder(entry, root, hint);
    final folder =
        trusted ??
        named ??
        (root.isMixed && !exactOnly
            ? FilmCatalogMatcher._ancestors(
                entry.parentPath,
                root.path,
              ).where((folder) => folder.year != null).firstOrNull
            : null);
    final container = folder != null
        ? (title: folder.title, year: folder.year)
        : !root.isMixed
        ? FilmCatalogMatcher.containerHint(entry.parentPath, root.path)
        : null;
    final containerHint =
        container == null ||
            FilmCatalogMatcher.genericContainerTitle(container.title)
        ? null
        : FilmMatchHint(
            container.title,
            container.year ??
                (FilmCatalogMatcher._identityKey(container.title) ==
                        FilmCatalogMatcher._identityKey(hint.title)
                    ? hint.year
                    : null),
            const {},
            null,
          );
    final original = FilmMatchHint(
      hint.title,
      hint.year ?? named?.year,
      hint.ids,
      hint.episode,
    );
    final queries = <(FilmMatchHint, String)>[
      if (containerHint != null && type == FilmMediaType.tv)
        (containerHint, 'folder'),
      if (!(type == FilmMediaType.movie && extra) && trusted == null)
        (original, 'search'),
      if (containerHint != null &&
          type == FilmMediaType.movie &&
          (extra ||
              FilmCatalogMatcher._identityKey(containerHint.title) !=
                  FilmCatalogMatcher._identityKey(hint.title))) ...[
        (containerHint, 'folder'),
        if (containerHint.year != null)
          (FilmMatchHint(containerHint.title, null, const {}, null), 'folder'),
      ],
    ];
    _ApproximateTitle? approximate;
    var ambiguous = false;
    for (final (query, origin) in queries) {
      _TitleMatch result;
      try {
        result = await _search(type, query, exactOnly: exactOnly);
      } on FilmCatalogException catch (error) {
        if (error.code == 'metadataNotFound' && origin == 'folder') continue;
        rethrow;
      }
      final hasYear = original.year != null || containerHint?.year != null;
      final requireClear = hasYear || (hint.episode?.$1 ?? 0) > 0;
      if (result.work != null &&
          (!result.fuzzy || hasYear || (hint.episode?.$1 ?? 0) > 0)) {
        return (
          work: result.work,
          origin: origin,
          wait: false,
          ambiguous: false,
          reviewRequired: result.fuzzy,
          approximate: _closest(
            result.candidates,
            compatible: {result.work!.tmdbId},
          ),
        );
      }
      Set<(int, int)>? episodes;
      if (type == FilmMediaType.tv &&
          (result.ambiguous.isNotEmpty ||
              (!hasYear && result.candidates.isNotEmpty))) {
        if (!inputComplete) {
          return (
            work: null,
            origin: origin,
            wait: true,
            ambiguous: false,
            approximate: null,
            reviewRequired: false,
          );
        }
        await _loadEpisodeEvidence();
        episodes = _episodes[_group(entry, hint, named ?? trusted)];
        if (result.ambiguous.isNotEmpty && episodes?.isNotEmpty == true) {
          final work = await _matchEpisodes(result.ambiguous, episodes!);
          return (
            work: work,
            origin: origin,
            wait: false,
            ambiguous: work == null,
            approximate: null,
            reviewRequired: false,
          );
        }
        if (result.work != null && episodes?.isNotEmpty == true) {
          return (
            work: result.work,
            origin: origin,
            wait: false,
            ambiguous: false,
            reviewRequired: result.fuzzy,
            approximate: _closest(
              result.candidates,
              compatible: {result.work!.tmdbId},
            ),
          );
        }
      }
      if (!extra ||
          origin == 'folder' && trusted != null && result.ambiguous.isEmpty) {
        approximate = _closer(
          approximate,
          _closest(result.candidates, requireClear: requireClear),
        );
      }
      if (result.ambiguous.isNotEmpty) {
        ambiguous = true;
        break;
      }
    }
    return (
      work: null,
      origin: 'search',
      wait: false,
      ambiguous: ambiguous,
      approximate: approximate,
      reviewRequired: false,
    );
  }

  Future<FilmWork?> _explicitWork(FilmMediaType? type, int id) async {
    if (type != null) return _lookup(type, id);
    FilmWork? found;
    for (final candidate in FilmMediaType.values) {
      try {
        final work = await _lookup(candidate, id);
        if (found != null) return null;
        found = work;
      } on FilmCatalogException catch (error) {
        if (error.code != 'metadataNotFound') rethrow;
      }
    }
    return found;
  }

  Future<Map<String, String>> prepare(
    List<FilmScanEntry> entries, {
    Map<int, FilmWork?>? workCache,
    bool deferLocalFallback = false,
    bool inputComplete = true,
  }) async {
    if (!enabled) return const {};
    if (lazyBindings && entries.isNotEmpty) {
      _existing.addAll(
        await matcher.store.scanBindings(
          root.id,
          paths: entries
              .map((entry) => filmPathKey(entry.path, root.sourceKind))
              .toList(),
        ),
      );
    }
    final works = workCache ?? <int, FilmWork?>{};
    Map<String, String>? failures;
    for (final entry in entries) {
      if (cancelled()) break;
      if (FilmExtraClassifier.excludedPath(entry.parentPath)) continue;
      final key = filmPathKey(entry.path, root.sourceKind);
      final existing = _existing[key];
      // 匹配算法升级后非人工绑定视为可重算；人工绑定与人工季集始终保留。
      final bound = staleBindings && existing?.bindingOrigin != 'manual'
          ? null
          : existing;
      final initialHint = _hintFor(entry, root.type ?? FilmMediaType.tv);
      var hint = initialHint;
      if (_extraClassifier?.rules != matcher.store.extraRules) {
        _extraClassifier = FilmExtraClassifier(matcher.store.extraRules);
      }
      final extra = _extraClassifier!.classify(
        name: entry.name,
        path: entry.path,
        rootPath: root.path,
        mediaKind: entry.mediaKind,
      );
      if (hint.conflicting && existing?.bindingOrigin != 'manual') continue;
      FilmWork? work;
      var reviewRequired = false;
      var origin = bound?.workId != null ? bound!.bindingOrigin : 'search';
      FilmLocalMetadata? local;
      final episodeType = initialHint.episode == null ? null : FilmMediaType.tv;
      try {
        if (files != null &&
            (files!.localMode ||
                root.isMixed && bound?.workId == null && !deferLocalFallback)) {
          local = await files!.load(entry, language, episodeType: episodeType);
        }
        if (local != null && existing?.bindingOrigin != 'manual') {
          work = local.work;
          origin = 'nfo';
        } else if (bound?.workId != null) {
          final id = bound!.workId!;
          if (!works.containsKey(id)) works[id] = await matcher.store.work(id);
          work = works[id];
        } else {
          final category = root.isMixed
              ? FilmCatalogMatcher._categoryType(entry.parentPath, root.path)
              : null;
          final explicitEpisode =
              hint.episode != null &&
              !(category == FilmMediaType.movie &&
                  extra.isExtra &&
                  !FilmCatalogMatcher._singleEpisode.hasMatch(entry.name));
          var type =
              root.type ?? (explicitEpisode ? FilmMediaType.tv : category);
          _WorkFolder? trusted;
          final folderWork =
              (type == FilmMediaType.tv || root.isMixed && extra.isExtra)
              ? await matcher.store.directoryWorkAt(
                  root.id,
                  entry.parentPath,
                  root.sourceKind,
                )
              : null;
          if (folderWork != null &&
              hint.ids.isNotEmpty &&
              hint.ids.single != folderWork.tmdbId) {
            continue;
          }
          if (hint.ids.isNotEmpty && networkEnabled) {
            work = await _explicitWork(type, hint.ids.single);
            origin = 'explicit';
          } else if (folderWork != null) {
            work = folderWork;
            origin = 'folder';
          } else if (networkEnabled) {
            if (root.isMixed && extra.isExtra) {
              if (!inputComplete) {
                (failures ??= {})[key] = needsEvidence;
                continue;
              }
              await _loadEpisodeEvidence();
              for (final folder in FilmCatalogMatcher._ancestors(
                entry.parentPath,
                root.path,
              )) {
                final types = _folderTypes[folder.path];
                if (types == null && category != null && folder.year != null) {
                  trusted = folder;
                  break;
                }
                if (types == null) continue;
                if (types.length == 1 &&
                    (type == null || types.contains(type))) {
                  type = types.single;
                  trusted = folder;
                }
                break;
              }
              if (trusted == null && type == null) continue;
            }
            final results = <FilmMediaType, _EntryMatch>{};
            for (final candidate
                in type == null ? FilmMediaType.values : [type]) {
              results[candidate] = await _matchType(
                entry,
                candidate,
                candidate == FilmMediaType.tv
                    ? initialHint
                    : _hintFor(entry, candidate),
                extra: extra.isExtra,
                inputComplete: inputComplete,
                exactOnly: type == null,
                trusted: trusted,
              );
            }
            if (category != null &&
                !explicitEpisode &&
                !extra.isExtra &&
                trusted == null &&
                results[category]?.work == null &&
                results[category]?.ambiguous == false &&
                results[category]?.wait == false) {
              final other = category == FilmMediaType.movie
                  ? FilmMediaType.tv
                  : FilmMediaType.movie;
              results[other] = await _matchType(
                entry,
                other,
                _hintFor(entry, other),
                extra: false,
                inputComplete: inputComplete,
                exactOnly: true,
              );
            }
            if (results.values.any((result) => result.wait)) {
              (failures ??= {})[key] = needsEvidence;
              continue;
            }
            final selected = results.values
                .where((result) => result.work != null)
                .toList();
            if (selected.length == 1 &&
                !results.values.any((result) => result.ambiguous)) {
              work = selected.single.work;
              origin = selected.single.origin;
              reviewRequired = selected.single.reviewRequired;
            } else if (type != null ||
                results.values.every(
                  (result) =>
                      (result.work == null && !result.ambiguous) ||
                      result.approximate != null,
                )) {
              FilmMediaType? approximateType;
              _ApproximateTitle? approximate;
              for (final result in results.entries) {
                final closer = _closer(approximate, result.value.approximate);
                if (closer != approximate) approximateType = result.key;
                approximate = closer;
              }
              if (approximate != null) {
                work = await _lookup(approximateType!, approximate.id);
                reviewRequired = true;
              }
            }
          }
        }
        if (work != null &&
            (work.language != language ||
                work.type == FilmMediaType.movie &&
                    work.metadataOrigin == 'network' &&
                    !work.metadata.containsKey('belongs_to_collection')) &&
            networkEnabled &&
            work.tmdbId > 0) {
          work = await _lookup(work.type, work.tmdbId);
        }
      } on FilmCatalogException catch (cause) {
        if (cause.code != 'metadataNotFound') {
          // 只有真实可用的本地资料才能替代失败的在线请求。
          local =
              files == null ||
                  cause.code == 'cancelled' ||
                  cancelled() ||
                  existing?.bindingOrigin == 'manual'
              ? null
              : await files!.load(entry, language, episodeType: episodeType);
          if (local == null) {
            (failures ??= {})[key] = cause.code;
            continue;
          }
          work = local.work;
          origin = 'nfo';
        }
      }
      if (work == null && files != null && !cancelled()) {
        if (deferLocalFallback) continue;
        local = await files!.load(entry, language, episodeType: episodeType);
        if (local != null) {
          work = local.work;
          origin = 'nfo';
        }
      }
      if (work == null && !networkEnabled && files?.localMode != true) {
        (failures ??= {})[key] = error ?? 'noToken';
      }
      if (work == null || cancelled()) continue;
      hint = work.type == root.type ? initialHint : _hintFor(entry, work.type);
      var metadata = local?.season;
      final episode =
          local?.episode ??
          (work.type == FilmMediaType.tv && existing?.mappingOrigin != 'manual'
              ? hint.episode
              : null);
      final number =
          local?.episode?.$1 ??
          (existing?.mappingOrigin == 'manual'
              ? existing?.season
              : hint.episode?.$1);
      if (work.type == FilmMediaType.tv &&
          number != null &&
          metadata == null &&
          origin != 'nfo' &&
          networkEnabled &&
          work.tmdbId > 0) {
        try {
          metadata = await _season(work, number);
        } on FilmCatalogException catch (cause) {
          (failures ??= {})[key] = cause.code;
          continue;
        }
      }
      if (cancelled()) break;
      matches[key] = FilmScanMatch(
        work: work,
        origin: origin,
        bindingVersion: existing?.bindingVersion ?? 0,
        episode: episode,
        seasonNumber: number,
        seasonMetadata: metadata,
        reviewRequired: reviewRequired,
      );
      scraped++;
    }
    return failures ?? const {};
  }
}
