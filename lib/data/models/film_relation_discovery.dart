import 'film_catalog_item.dart';
import 'film_relation.dart';

/// 对外只发送带媒体类型的公开 ID。
typedef FilmDiscoveryLookup = ({FilmMediaType type, int id});

extension FilmDiscoveryLookupIdentity on FilmDiscoveryLookup {
  String get identity => 'tmdb:${type.name}:$id';
}

typedef FilmDiscoveryMapping = ({
  FilmDiscoveryLookup lookup,
  String externalId,
  bool verified,
  int? year,
});

enum FilmDiscoveryFact {
  spinOff,
  sequence,
  membership,
  prequel,
  sequel,
  mainStory,
  summary,
  original,
  alternative,
  unknown,
}

typedef FilmDiscoveryScope = ({
  int? season,
  int? firstEpisode,
  int? lastEpisode,
  bool wholeWork,
});

const FilmDiscoveryScope wholeFilmDiscoveryWork = (
  season: null,
  firstEpisode: null,
  lastEpisode: null,
  wholeWork: true,
);

const FilmDiscoveryScope unknownFilmDiscoveryScope = (
  season: null,
  firstEpisode: null,
  lastEpisode: null,
  wholeWork: false,
);

extension FilmDiscoveryScopeKey on FilmDiscoveryScope {
  String get key {
    if (wholeWork) return 'wholeWork';
    if (season == null) return 'unknown';
    if (firstEpisode == null) return 'season:$season';
    return 'episodeRange:$season:$firstEpisode:$lastEpisode';
  }
}

FilmDiscoveryScope? parseFilmDiscoveryScope(String key) {
  if (key == 'wholeWork') return wholeFilmDiscoveryWork;
  if (key == 'unknown') return unknownFilmDiscoveryScope;
  final parts = key.split(':');
  if (parts.length < 2) return null;
  final season = int.tryParse(parts[1]);
  if (season == null || season < 0) return null;
  if (parts.first == 'season' && parts.length == 2) {
    return (
      season: season,
      firstEpisode: null,
      lastEpisode: null,
      wholeWork: false,
    );
  }
  if (parts.first != 'episodeRange' || parts.length != 4) return null;
  final first = int.tryParse(parts[2]);
  final last = int.tryParse(parts[3]);
  if (first == null || last == null || first <= 0 || last < first) return null;
  return (
    season: season,
    firstEpisode: first,
    lastEpisode: last,
    wholeWork: false,
  );
}

typedef FilmDiscoveryClaim = ({
  String id,
  FilmDiscoveryFact fact,
  String target,
  String property,
  String rank,
  bool qualified,
  String? reference,
});

typedef FilmDiscoveryEntity = ({
  String id,
  int revision,
  String? seriesLabel,
  Map<String, String> labels,
  List<FilmDiscoveryClaim> claims,
});

class FilmDiscoveryResult {
  const FilmDiscoveryResult({
    required this.mappings,
    required this.entities,
    required this.hits,
    this.scopes = const {},
    this.mappingVersion,
    this.entityRevisions = const {},
    this.metadataOnlyEntities = const {},
    this.reviewOnly = false,
  });

  // 空列表表示完整查询后没有对应身份。
  final Map<FilmDiscoveryLookup, List<FilmDiscoveryMapping>> mappings;
  final List<FilmDiscoveryEntity> entities;
  final Set<FilmDiscoveryLookup> hits;
  final Map<
    ({FilmDiscoveryLookup lookup, String externalId}),
    FilmDiscoveryScope
  >
  scopes;
  final String? mappingVersion;
  final Map<String, int> entityRevisions;
  final Set<String> metadataOnlyEntities;
  final bool reviewOnly;
}

enum FilmDiscoveryDecision {
  automatic,
  sequence,
  qualified,
  ambiguous,
  conflict,
  scoped,
  unknown,
  reviewOnly,
}

typedef FilmRelationEvidence = ({
  String provider,
  String statement,
  String owner,
  String externalTarget,
  String property,
  String rank,
  String? reference,
  int revision,
  int checkedAt,
  FilmDiscoveryDecision decision,
  FilmDiscoveryScope ownerScope,
  FilmDiscoveryScope targetScope,
  String? mappingVersion,
});

typedef FilmRelationCandidate = ({
  FilmRelationWork target,
  FilmRelationType suggestedType,
  List<FilmRelationEvidence> evidence,
});

typedef FilmIdentityCandidate = ({
  String provider,
  String externalId,
  bool selected,
  FilmDiscoveryScope scope,
  Map<String, String>? labels,
  int? year,
});

typedef FilmDiscoveryReviewItem = ({
  FilmWork work,
  String? targetIdentity,
  String? targetTitle,
  int? targetYear,
});

typedef FilmIdentityDecision = ({
  String provider,
  String externalId,
  bool? accept,
});

enum FilmDiscoveryState {
  queued,
  checked,
  noEvidence,
  skipped,
  failed,
  cancelled,
}

typedef FilmDiscoveryInput = ({
  int? rootId,
  Set<String>? identities,
  Set<int>? workIds,
});

typedef FilmDiscoveryJob = ({
  String provider,
  String identity,
  int generation,
  int attempts,
});

class FilmDiscoveryProgress {
  const FilmDiscoveryProgress({
    this.states = const {},
    this.providerStates = const {},
    this.relations = 0,
    this.candidates = 0,
    this.series = 0,
  });

  final Map<FilmDiscoveryState, int> states;
  final Map<String, Map<FilmDiscoveryState, int>> providerStates;
  int get taskCount => providerStates.values
      .expand((states) => states.values)
      .fold(0, (sum, count) => sum + count);
  final int relations, candidates, series;
  int count(FilmDiscoveryState state) => states[state] ?? 0;
}

String filmDiscoveryProviderName(String id) => switch (id) {
  'wikidata' => 'Wikidata',
  'bangumi' => 'Bangumi',
  _ => id,
};

String? filmDiscoveryEntityUrl(String provider, String externalId) =>
    switch (provider) {
      'wikidata' => 'https://www.wikidata.org/wiki/$externalId',
      'bangumi' => 'https://bgm.tv/subject/$externalId',
      _ => null,
    };

String filmDiscoveryReasonLabel(FilmDiscoveryDecision decision) =>
    switch (decision) {
      FilmDiscoveryDecision.automatic => '已核实作品身份和关联依据',
      FilmDiscoveryDecision.sequence => '公开声明只说明先后顺序',
      FilmDiscoveryDecision.qualified ||
      FilmDiscoveryDecision.scoped => '声明含季集或范围限定',
      FilmDiscoveryDecision.ambiguous => '作品身份或粒度待核对',
      FilmDiscoveryDecision.conflict => '来源声明互相冲突',
      FilmDiscoveryDecision.unknown => '关系类型待核对',
      FilmDiscoveryDecision.reviewOnly => 'Bangumi 关联待人工确认',
    };
