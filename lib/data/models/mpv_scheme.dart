import 'playback_media_info.dart';

enum MpvMediaCategory {
  movie,
  series,
  animeMovie,
  animeSeries;

  static MpvMediaCategory? of(PlaybackMediaInfo? info) => switch (info) {
    PlaybackMediaInfo(isAnime: true, isSeries: true) => animeSeries,
    PlaybackMediaInfo(isAnime: true, isSeries: false) => animeMovie,
    PlaybackMediaInfo(isSeries: true) => series,
    PlaybackMediaInfo() => movie,
    null => null,
  };

  PlaybackMediaInfo get mediaInfo => PlaybackMediaInfo(
    isSeries: this == series || this == animeSeries,
    isAnime: this == animeMovie || this == animeSeries,
  );
}

class MpvScheme {
  const MpvScheme(this.id, this.name, this.directory, {this.profile});

  final String id, name, directory;
  final String? profile;

  @override
  bool operator ==(Object other) =>
      other is MpvScheme &&
      id == other.id &&
      name == other.name &&
      directory == other.directory &&
      profile == other.profile;

  @override
  int get hashCode => Object.hash(id, name, directory, profile);

  Map<String, Object> toJson() => {
    'id': id,
    'name': name,
    'directory': directory,
    'profile': ?profile,
  };
}

enum MpvSchemeSource { category, manual, original }

typedef MpvSchemeSelection = ({MpvScheme? scheme, MpvSchemeSource source});

class MpvSchemeSettings {
  const MpvSchemeSettings.empty()
    : schemes = const [],
      automatic = false,
      manualId = null,
      categoryIds = const {};

  MpvSchemeSettings({
    required Iterable<MpvScheme> schemes,
    this.automatic = false,
    this.manualId,
    Map<MpvMediaCategory, String> categoryIds = const {},
  }) : schemes = List.unmodifiable(schemes),
       categoryIds = Map.unmodifiable(categoryIds);

  final List<MpvScheme> schemes;
  final bool automatic;
  final String? manualId;
  final Map<MpvMediaCategory, String> categoryIds;

  @override
  bool operator ==(Object other) =>
      other is MpvSchemeSettings &&
      automatic == other.automatic &&
      manualId == other.manualId &&
      schemes.length == other.schemes.length &&
      schemes.indexed.every((entry) => entry.$2 == other.schemes[entry.$1]) &&
      categoryIds.length == other.categoryIds.length &&
      categoryIds.entries.every(
        (entry) => other.categoryIds[entry.key] == entry.value,
      );

  @override
  int get hashCode => Object.hash(
    automatic,
    manualId,
    Object.hashAll(schemes),
    Object.hashAllUnordered(
      categoryIds.entries.map((entry) => Object.hash(entry.key, entry.value)),
    ),
  );

  bool get isEmpty =>
      schemes.isEmpty && !automatic && manualId == null && categoryIds.isEmpty;

  MpvScheme? find(String? id) =>
      schemes.where((scheme) => scheme.id == id).firstOrNull;

  MpvSchemeSelection select(PlaybackMediaInfo? info) {
    final match = automatic
        ? find(categoryIds[MpvMediaCategory.of(info)])
        : null;
    if (match != null) return (scheme: match, source: MpvSchemeSource.category);
    final fallback = find(manualId);
    return (
      scheme: fallback,
      source: fallback == null
          ? MpvSchemeSource.original
          : MpvSchemeSource.manual,
    );
  }

  MpvSchemeSettings withScheme(MpvScheme scheme) => MpvSchemeSettings(
    schemes: [
      for (final existing in schemes)
        existing.id == scheme.id ? scheme : existing,
      if (find(scheme.id) == null) scheme,
    ],
    automatic: automatic,
    manualId: manualId,
    categoryIds: categoryIds,
  );

  MpvSchemeSettings withoutScheme(String id) => MpvSchemeSettings(
    schemes: schemes.where((scheme) => scheme.id != id),
    automatic: automatic,
    manualId: manualId == id ? null : manualId,
    categoryIds: Map.of(categoryIds)..removeWhere((_, value) => value == id),
  );

  Map<String, Object> toJson() => {
    'schemes': schemes.map((scheme) => scheme.toJson()).toList(),
    'automatic': automatic,
    'manualId': ?manualId,
    'categories': {
      for (final entry in categoryIds.entries) entry.key.name: entry.value,
    },
  };

  factory MpvSchemeSettings.fromJson(Object? value) {
    if (value is! Map<String, dynamic>) return const MpvSchemeSettings.empty();
    final schemes = <String, MpvScheme>{};
    final rawSchemes = value['schemes'];
    if (rawSchemes is List) {
      for (final raw in rawSchemes) {
        if (raw case {
          'id': final String id,
          'name': final String name,
          'directory': final String directory,
        } when id.isNotEmpty && name.isNotEmpty && directory.isNotEmpty) {
          final profile = raw['profile'];
          schemes.putIfAbsent(
            id,
            () => MpvScheme(
              id,
              name,
              directory,
              profile: profile is String && profile.isNotEmpty ? profile : null,
            ),
          );
        }
      }
    }
    final rawCategories = value['categories'];
    final manual = value['manualId'];
    return MpvSchemeSettings(
      schemes: schemes.values,
      automatic: value['automatic'] == true,
      manualId: schemes.containsKey(manual) ? manual as String : null,
      categoryIds: {
        if (rawCategories is Map)
          for (final category in MpvMediaCategory.values)
            if (rawCategories[category.name] case final String id
                when schemes.containsKey(id))
              category: id,
      },
    );
  }
}
