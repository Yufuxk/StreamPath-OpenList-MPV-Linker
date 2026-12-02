import 'dart:convert';

import 'media_library_item.dart';
import 'media_source.dart';
import 'video_playback_scope.dart';

enum FilmMediaType { movie, tv }

typedef FilmPlaybackSummary = ({String? title, bool hasEpisode});

enum FilmPendingReason { unmatched, review, episodes }

enum FilmPendingSort { catalog, name, directory, reason }

enum FilmRootMode {
  movie(FilmMediaType.movie),
  tv(FilmMediaType.tv),
  mixed(null);

  const FilmRootMode(this.type);
  final FilmMediaType? type;
}

/// 影视库海报墙的排序字段。
enum FilmCatalogSortMode { title, added, year, rating }

/// 影视库海报墙的排序方向。
enum FilmCatalogSortDirection { ascending, descending }

extension FilmCatalogSortModeDefaults on FilmCatalogSortMode {
  /// 未显式指定方向时采用的默认顺序。
  FilmCatalogSortDirection get defaultDirection =>
      this == FilmCatalogSortMode.title
      ? FilmCatalogSortDirection.ascending
      : FilmCatalogSortDirection.descending;
}

class FilmLibraryStatistics {
  const FilmLibraryStatistics({
    this.episodes = 0,
    this.series = 0,
    this.movies = 0,
    this.other = 0,
  });

  final int episodes, series, movies, other;
}

/// 可向界面公开的目录库错误，不携带 URL、凭据或底层响应。
class FilmCatalogException implements Exception {
  const FilmCatalogException(this.code);
  final String code;
  @override
  String toString() => 'FilmCatalogException($code)';
}

class FilmCatalogRoot {
  FilmCatalogRoot.fromRow(Map<String, Object?> row)
    : id = row['id'] as int,
      sourceId = row['source_id'] as String,
      sourceKind = MediaSourceKind.values.byName(row['source_kind'] as String),
      path = row['root_path'] as String,
      mode = FilmRootMode.values.byName(row['media_type'] as String),
      displayName = row['display_name'] as String,
      enabled = row['enabled'] != 0,
      generation = row['scan_generation'] as int,
      status = row['scan_status'] as String,
      lastSuccessAt = row['last_success_at'] as int?,
      lastError = row['last_error'] as String?;

  final int id;
  final String sourceId;
  final MediaSourceKind sourceKind;
  final String path;
  final FilmRootMode mode;
  FilmMediaType? get type => mode.type;
  bool get isMixed => mode == FilmRootMode.mixed;
  final String displayName;
  final bool enabled;
  final int generation;
  final String status;
  final int? lastSuccessAt;
  final String? lastError;
}

class FilmWork {
  const FilmWork({
    this.id = 0,
    required this.type,
    this.tmdbId = 0,
    this.identityKey,
    this.metadataOrigin = 'network',
    required this.title,
    required this.originalTitle,
    required this.overview,
    required this.language,
    this.year,
    this.posterPath,
    this.backdropPath,
    this.metadata = const {},
    this.fetchedAt = 0,
    this.resourceCount = 0,
    this.seasonCount = 0,
    this.missingCount = 0,
  });

  factory FilmWork.fromRow(Map<String, Object?> row) => FilmWork(
    id: row['id'] as int,
    type: FilmMediaType.values.byName(row['media_type'] as String),
    tmdbId: row['tmdb_id'] as int? ?? 0,
    identityKey: row['identity_key'] as String?,
    metadataOrigin: row['metadata_origin'] as String? ?? 'network',
    title: row['title'] as String,
    originalTitle: row['original_title'] as String,
    overview: row['overview'] as String,
    language: row['metadata_language'] as String,
    year: row['year'] as int?,
    posterPath: row['poster_path'] as String?,
    backdropPath: row['backdrop_path'] as String?,
    metadata: Map<String, dynamic>.from(
      jsonDecode(row['metadata_json'] as String),
    ),
    fetchedAt: row['metadata_fetched_at'] as int,
    resourceCount: row['resource_count'] as int? ?? 0,
    seasonCount: row['season_count'] as int? ?? 0,
    missingCount: row['missing_count'] as int? ?? 0,
  );

  final int id;
  final FilmMediaType type;
  final int tmdbId;
  final String? identityKey;
  final String metadataOrigin;
  String get identity => tmdbId > 0
      ? 'tmdb:${type.name}:$tmdbId'
      : identityKey ?? (throw const FilmCatalogException('invalidMetadata'));
  final String title;
  final String originalTitle;
  final String overview;
  final String language;
  final int? year;
  final String? posterPath;
  final String? backdropPath;
  final Map<String, dynamic> metadata;
  String get certification {
    final value = (metadata['certification'] as String?)?.trim();
    return value == null || value.isEmpty ? 'NR' : value;
  }

  final int fetchedAt;
  final int resourceCount;
  final int seasonCount;
  final int missingCount;

  Map<String, Object?> toRow() => {
    'media_type': type.name,
    'tmdb_id': tmdbId > 0 ? tmdbId : null,
    'identity_key': identity,
    'metadata_origin': metadataOrigin,
    'title': title,
    'original_title': originalTitle,
    'year': year,
    'overview': overview,
    'poster_path': posterPath,
    'backdrop_path': backdropPath,
    'metadata_json': jsonEncode(metadata),
    'metadata_language': language,
    'metadata_fetched_at': fetchedAt,
  };
}

class FilmResource {
  FilmResource.fromRow(Map<String, Object?> row)
    : id = row['id'] as int,
      rootId = row['root_id'] as int,
      sourceId = row['source_id'] as String,
      sourceKind = MediaSourceKind.values.byName(row['source_kind'] as String),
      type = (row['media_type'] as String?) == null
          ? null
          : FilmMediaType.values.byName(row['media_type'] as String),
      rootMode = FilmRootMode.values.byName(
        (row['root_mode'] ?? row['media_type']) as String,
      ),
      rootPath = row['root_path'] as String,
      rootName = row['display_name'] as String,
      path = row['relative_path'] as String,
      pathKey = row['path_key'] as String,
      parentPath = row['parent_path'] as String,
      name = row['name'] as String,
      mediaKind = row['media_kind'] as String,
      availability = row['availability'] as String,
      workId = row['work_id'] as int?,
      bindingOrigin = row['binding_origin'] as String,
      bindingVersion = row['binding_version'] as int,
      reviewRequired = row['review_required'] == 1,
      matchedTitle = row['matched_title'] as String?,
      matchedYear = row['matched_year'] as int?,
      matchedTmdbId = row['matched_tmdb_id'] as int?,
      season = row['season_number'] as int?,
      episode = row['episode_number'] as int?,
      versionKey = row['version_key'] as String?,
      versionName = row['version_name'] as String?,
      mappingOrigin = row['episode_mapping_origin'] as String,
      extraKind = row['extra_kind'] as String?,
      extraOrigin = row['extra_origin'] as String? ?? 'unset',
      extraStatus = row['extra_status'] as String? ?? 'unknown',
      extraEvidence = row['extra_evidence_json'] as String? ?? '{}',
      extraVersion = row['extra_rule_version'] as int? ?? 0,
      metadataOverrides = Map<String, dynamic>.from(
        jsonDecode(row['metadata_override_json'] as String? ?? '{}') as Map,
      );

  final int id, rootId, bindingVersion;
  final bool reviewRequired;
  final String? matchedTitle;
  final int? matchedYear;
  final int? matchedTmdbId;
  final String sourceId, rootPath, rootName, path, pathKey, parentPath, name;
  final String mediaKind, availability, bindingOrigin, mappingOrigin;
  final MediaSourceKind sourceKind;
  final FilmMediaType? type;
  final FilmRootMode rootMode;
  final int? workId, season, episode;
  final String? versionKey, versionName;
  final String? extraKind;
  final String extraOrigin, extraStatus, extraEvidence;
  final int extraVersion;
  final Map<String, dynamic> metadataOverrides;
  bool get isExtra => extraStatus == 'extra';
  bool get isMovieMain =>
      type == FilmMediaType.movie &&
      !isExtra &&
      (extraStatus == 'non_extra' ||
          isDisc ||
          workId != null &&
              (['search', 'nfo', 'server'].contains(bindingOrigin) ||
                  bindingOrigin == 'explicit' &&
                      RegExp(
                        r'[\[{]tmdb(?:id)?-\d+[\]}]',
                        caseSensitive: false,
                      ).hasMatch(name)));
  bool get usesResourceWatch =>
      type == FilmMediaType.movie && !isDisc && !isMovieMain;

  bool get isDisc => mediaKind == 'iso' || mediaKind == 'bdmv';
  bool get needsPendingEpisodes =>
      workId != null && type == FilmMediaType.tv && season == null;
  bool get canMarkWatched =>
      workId != null &&
      (isDisc ||
          (mediaKind == 'video' || mediaKind == 'strm') &&
              (type == FilmMediaType.movie ||
                  season != null && episode != null));

  MediaLibraryItem get playbackItem => MediaLibraryItem(
    sourceId: sourceId,
    sourceKind: sourceKind,
    parentPath: parentPath,
    name: name,
    kind: switch (mediaKind) {
      'strm' => MediaLibraryKind.strm,
      'iso' || 'bdmv' => MediaLibraryKind.iso,
      _ => MediaLibraryKind.video,
    },
    discRootPath: mediaKind == 'bdmv' ? path : null,
    playbackMode: sourceKind == MediaSourceKind.local
        ? mediaKind == 'iso' || mediaKind == 'bdmv'
              ? PlaybackMode.legacyTitle
              : PlaybackMode.localFile
        : PlaybackMode.legacyTitle,
    playbackScope: VideoPlaybackScope.directory,
  );
}

class FilmScanEntry {
  const FilmScanEntry({
    required this.path,
    required this.parentPath,
    required this.name,
    required this.mediaKind,
  });
  final String path, parentPath, name, mediaKind;
}

/// 刮削开始时的关联快照，仅保留匹配与人工纠错校验所需字段。
typedef FilmScanBinding = ({
  int? workId,
  String bindingOrigin,
  int bindingVersion,
  String mappingOrigin,
  int? season,
});

/// 本次扫描的元数据结果，完整清单提交时核对人工关联版本。
class FilmScanMatch {
  const FilmScanMatch({
    required this.work,
    required this.origin,
    required this.bindingVersion,
    this.episode,
    this.seasonNumber,
    this.seasonMetadata,
    this.reviewRequired = false,
  });
  final FilmWork work;
  final String origin;
  final int bindingVersion;
  final (int, int)? episode;
  final int? seasonNumber;
  final Map<String, dynamic>? seasonMetadata;
  final bool reviewRequired;
}

String filmPathKey(String path, MediaSourceKind kind) =>
    kind == MediaSourceKind.local ? path.toLowerCase() : path;

bool filmPathWithin(String child, String parent) =>
    parent.isEmpty || child == parent || child.startsWith('$parent/');

/// 目录库只接受来源根内的逻辑路径。
String validateFilmPath(String value) {
  if (value.startsWith('/') ||
      value.contains('\\') ||
      value.contains('\u0000') ||
      value.contains('://') ||
      (value.isNotEmpty &&
          value.split('/').any((s) => s.isEmpty || s == '.' || s == '..'))) {
    throw const FilmCatalogException('invalidPath');
  }
  return value;
}
