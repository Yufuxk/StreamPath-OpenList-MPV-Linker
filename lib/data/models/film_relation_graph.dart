import 'film_catalog_item.dart';
import 'film_relation.dart';

class FilmGraphNode {
  const FilmGraphNode(this.target, {this.verified = false});

  final FilmRelationWork target;
  final bool verified;
  String get identity => target.identity;
  FilmWork? get work => target.work;
}

typedef FilmGraphEdge = ({
  String from,
  String to,
  FilmRelationType type,
  Set<String> providers,
  bool manual,
});

typedef FilmGraphGroup = ({FilmSeries series, Set<String> members});

typedef FilmGraphNeighborhood = ({
  List<FilmGraphNode> nodes,
  List<FilmSeries> series,
  FilmGraphGroup? group,
  String? nextRelation,
  String? nextMember,
});

typedef FilmGraphWallCursor = ({int? movie, int? tv});

typedef FilmGraphWallPage = ({
  List<FilmWork> works,
  bool hasNext,
  bool hasPrevious,
});
