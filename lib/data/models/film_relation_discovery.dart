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

enum FilmDiscoveryFact { spinOff, sequence, membership }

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
  });

  // 空列表表示完整查询后没有对应身份。
  final Map<FilmDiscoveryLookup, List<FilmDiscoveryMapping>> mappings;
  final List<FilmDiscoveryEntity> entities;
  final Set<FilmDiscoveryLookup> hits;
}

enum FilmDiscoveryDecision {
  automatic,
  sequence,
  qualified,
  ambiguous,
  conflict,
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
  bool accept,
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

typedef FilmDiscoveryJob = ({String identity, int generation, int attempts});

class FilmDiscoveryProgress {
  const FilmDiscoveryProgress({
    this.states = const {},
    this.relations = 0,
    this.candidates = 0,
    this.series = 0,
  });

  final Map<FilmDiscoveryState, int> states;
  final int relations, candidates, series;
  int count(FilmDiscoveryState state) => states[state] ?? 0;
}
