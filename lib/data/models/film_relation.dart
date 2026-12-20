import 'film_catalog_item.dart';
import 'film_relation_discovery.dart';

enum FilmRelationType {
  sequel('续作'),
  prequel('前作'),
  sideStory('外传'),
  mainStory('主体作品'),
  sameSeries('同系列'),
  alternative('替代版本'),
  summary('总集篇'),
  original('原作品'),
  other('其他关联');

  const FilmRelationType(this.label);
  final String label;

  FilmRelationType get reverse => switch (this) {
    sequel => prequel,
    prequel => sequel,
    sideStory => mainStory,
    mainStory => sideStory,
    summary => original,
    original => summary,
    _ => this,
  };
}

typedef FilmSeries = ({String id, String name});

class FilmRelationWork {
  const FilmRelationWork(this.identity, this.work, {required this.available});

  final String identity;
  final FilmWork? work;
  final bool available;

  static int compareRelease(FilmRelationWork a, FilmRelationWork b) {
    final aDate = _releaseDate(a.work);
    final bDate = _releaseDate(b.work);
    final aYear = aDate?.year ?? a.work?.year;
    final bYear = bDate?.year ?? b.work?.year;
    final yearOrder = _knownFirst(aYear, bYear);
    if (yearOrder != 0) return yearOrder;
    final dateOrder = _knownFirst(
      aDate?.millisecondsSinceEpoch,
      bDate?.millisecondsSinceEpoch,
    );
    if (dateOrder != 0) return dateOrder;
    return a.identity.compareTo(b.identity);
  }

  static int _knownFirst(int? a, int? b) {
    if (a == null) return b == null ? 0 : 1;
    return b == null ? -1 : a.compareTo(b);
  }

  static DateTime? _releaseDate(FilmWork? work) {
    final value = work?.metadata['release_date'];
    if (value is! String || value.length != 10) return null;
    final date = DateTime.tryParse(value);
    return date != null && date.toIso8601String().startsWith(value)
        ? date
        : null;
  }

  String? get releaseLabel =>
      _releaseDate(work)?.toIso8601String().substring(0, 10) ??
      work?.year?.toString();
}

typedef FilmDirectRelation = ({FilmRelationWork target, FilmRelationType type});

typedef FilmSeriesMember = ({
  FilmRelationWork target,
  bool automatic,
  bool manual,
  bool excluded,
});

typedef FilmRelationEdit = ({
  String target,
  FilmRelationType? previous,
  FilmRelationType? type,
  String? seriesId,
  String? newSeriesName,
});

enum FilmSeriesMemberAction { removeManual, excludeAutomatic, restoreAutomatic }

typedef FilmSeriesMemberEdit = ({
  String seriesId,
  String target,
  FilmSeriesMemberAction action,
});

class FilmRelationSnapshot {
  const FilmRelationSnapshot({
    required this.series,
    required this.relations,
    required this.selectedSeries,
    required this.members,
    required this.savedOrder,
    this.automaticRelations = const {},
    this.evidence = const {},
    this.candidates = const [],
    this.identityCandidates = const [],
    this.rejected = const [],
    this.hasCrossLibraryManual = false,
  });

  final List<FilmSeries> series;
  final List<FilmDirectRelation> relations;
  final FilmSeries? selectedSeries;
  final List<FilmSeriesMember> members;
  final List<String> savedOrder;
  final Set<String> automaticRelations;
  final Map<String, List<FilmRelationEvidence>> evidence;
  final List<FilmRelationCandidate> candidates;
  final List<FilmIdentityCandidate> identityCandidates;
  final List<FilmRelationWork> rejected;
  final bool hasCrossLibraryManual;

  List<String> get guideOrder {
    final saved = savedOrder.toSet();
    return [
      ...savedOrder,
      for (final member in members)
        if (!member.excluded && saved.add(member.target.identity))
          member.target.identity,
    ];
  }
}
