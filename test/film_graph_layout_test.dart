import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:streampath/data/models/film_relation.dart';
import 'package:streampath/data/models/film_relation_graph.dart';
import 'package:streampath/presentation/widgets/film_graph_layout.dart';

void main() {
  test('重叠合集由当前系列或更具体的合集收纳，海报不重复', () {
    final groups = <FilmGraphGroup>[
      (series: (id: 'phase', name: 'Phase'), members: {'a', 'b', 'c', 'd'}),
      (series: (id: 'franchise', name: 'Franchise'), members: {'a', 'b'}),
    ];
    final edges = <FilmGraphEdge>[
      (
        from: 'a',
        to: 'b',
        type: FilmRelationType.sequel,
        providers: {},
        manual: true,
      ),
    ];
    final layout = layoutFilmGraph(['a', 'b', 'c', 'd', 'e'], edges, groups);
    expect(layout.positions, hasLength(5));
    expect(layout.folders.map((f) => f.members), [
      {'a', 'b'},
      {'c', 'd'},
    ]);
    for (final group in layout.folders) {
      for (final id in group.members) {
        expect(
          filmGraphCanPlace(id, layout.positions[id]!, layout.folders),
          isTrue,
        );
      }
    }
    expect(
      filmGraphCanPlace('e', layout.positions['a']!, layout.folders),
      isFalse,
    );
    final preferred = layoutFilmGraph(
      ['a', 'b', 'c', 'd', 'e'],
      edges,
      groups,
      preferredSeries: 'phase',
    );
    expect(preferred.folders.single.members, {'a', 'b', 'c', 'd'});
  });

  test('常见库规模的布局随作品数展开为接近方形的墙', () {
    for (final count in [24, 48, 96, 160]) {
      final ids = List.generate(count, (index) => 'work-$index');
      final groups = [
        (series: (id: 'set', name: 'Set'), members: ids.take(7).toSet()),
      ];
      final layout = layoutFilmGraph(ids, const [], groups);
      final bounds = layout.positions.values
          .map(filmGraphPosterRect)
          .reduce((a, b) => a.expandToInclude(b));
      expect(bounds.width / bounds.height, inInclusiveRange(.68, 1.48));
      expect(layout.positions.length, count);
      final rectangles = layout.positions.values
          .map(filmGraphPosterRect)
          .toList();
      for (var i = 0; i < rectangles.length; i++) {
        expect(rectangles.take(i).any(rectangles[i].overlaps), isFalse);
      }
    }
  });

  test('关系边在相邻海报间取短线，挡住时经留白绕行', () {
    const from = Rect.fromLTWH(0, 0, 100, 150);
    const to = Rect.fromLTWH(340, 0, 100, 150);
    expect(routeFilmGraphEdge(from, to, const []), [
      const Offset(100, 75),
      const Offset(340, 75),
    ]);
    expect(
      routeFilmGraphEdge(from, to, const [Rect.fromLTWH(145, 20, 150, 100)]),
      hasLength(greaterThan(2)),
    );
    expect(routeFilmGraphEdge(from, from, const []), isNull);
  });
}
