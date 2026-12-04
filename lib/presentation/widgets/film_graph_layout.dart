import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../data/models/film_relation.dart';
import '../../data/models/film_relation_graph.dart';

const filmGraphPosterSize = Size(144, 216);
const filmGraphFolderHeader = 38.0;
const _folderInset = 20.0;

/// 合集框内沿用原封面间距，整块框视为一个主体。
const _insideStep = Offset(180, 252);

/// 独立封面之间加大间距，便于画布拖动。
const _looseStep = Offset(192, 264);

/// 独立封面与合集框之间的留白。
const _subjectGap = 48.0;

Rect filmGraphPosterRect(Offset center) => Rect.fromCenter(
  center: center,
  width: filmGraphPosterSize.width,
  height: filmGraphPosterSize.height,
);

typedef FilmGraphFolder = ({
  FilmSeries series,
  Set<String> members,
  Rect bounds,
});

typedef FilmGraphLayout = ({
  Map<String, Offset> positions,
  List<FilmGraphFolder> folders,
});

FilmGraphLayout layoutFilmGraph(
  Iterable<String> ids,
  List<FilmGraphEdge> edges,
  List<FilmGraphGroup> groups, {
  String? anchor,
  String? preferredSeries,
  double? wallWidth,
}) {
  final remaining = ids.toSet();
  final blocks = <({FilmSeries? series, List<String> members})>[];
  final sorted = [...groups]
    ..sort((a, b) {
      if (a.series.id == b.series.id) return 0;
      if (a.series.id == preferredSeries) return -1;
      if (b.series.id == preferredSeries) return 1;
      final bySize = a.members.length.compareTo(b.members.length);
      return bySize == 0 ? a.series.id.compareTo(b.series.id) : bySize;
    });
  final next = <String, List<String>>{};
  final incoming = <String>{};
  for (final edge in edges) {
    if (!remaining.contains(edge.from) || !remaining.contains(edge.to)) {
      continue;
    }
    (next[edge.from] ??= []).add(edge.to);
    if (edge.type != edge.type.reverse) incoming.add(edge.to);
  }

  // 先排主线的起点，再沿已确认的关系填入后续位置。
  List<String> sequence(Set<String> members) {
    final roots = members.toList()
      ..sort((a, b) {
        final priority = (incoming.contains(a) ? 1 : 0).compareTo(
          incoming.contains(b) ? 1 : 0,
        );
        return priority == 0 ? a.compareTo(b) : priority;
      });
    final queue = <String>[];
    final used = <String>{};
    for (final root in roots) {
      if (!used.add(root)) continue;
      var index = queue.length;
      queue.add(root);
      while (index < queue.length) {
        final targets = next[queue[index++]];
        if (targets == null) continue;
        for (final target in targets) {
          if (members.contains(target) && used.add(target)) queue.add(target);
        }
      }
    }
    return queue;
  }

  for (final group in sorted) {
    final members = group.members.intersection(remaining);
    if (members.length < 2) continue;
    blocks.add((series: group.series, members: sequence(members)));
    remaining.removeAll(members);
  }
  // 非合集作品按关系连通域排在一起，单独占用墙面的空余位置。
  final looseNeighbors = <String, Set<String>>{};
  for (final edge in edges) {
    if (!remaining.contains(edge.from) || !remaining.contains(edge.to)) {
      continue;
    }
    (looseNeighbors[edge.from] ??= {}).add(edge.to);
    (looseNeighbors[edge.to] ??= {}).add(edge.from);
  }
  for (final root in ids) {
    if (!remaining.remove(root)) continue;
    final component = [root];
    for (var index = 0; index < component.length; index++) {
      for (final id in looseNeighbors[component[index]] ?? const <String>{}) {
        if (remaining.remove(id)) component.add(id);
      }
    }
    blocks.add((series: null, members: sequence(component.toSet())));
  }

  final focus = blocks.indexWhere((block) => block.members.contains(anchor));
  if (focus > 0) blocks.insert(0, blocks.removeAt(focus));

  final positions = <String, Offset>{};
  final folders = <FilmGraphFolder>[];
  final targetWidth =
      wallWidth ??
      math.sqrt(ids.length * _looseStep.dx * _looseStep.dy) * 1.2;
  final occupied = <Rect>[];
  for (final block in blocks) {
    final n = block.members.length;
    final frame = block.series;
    final columns = n <= 3 ? n : math.sqrt(n * 1.42).ceil();
    final rows = (n / columns).ceil();
    final inset = frame == null ? 0.0 : _folderInset;
    final header = frame == null ? 0.0 : filmGraphFolderHeader;
    final step = frame == null ? _looseStep : _insideStep;
    final width =
        filmGraphPosterSize.width + (columns - 1) * step.dx + inset * 2;
    final height =
        filmGraphPosterSize.height + (rows - 1) * step.dy + inset * 2 + header;
    final right = math.max(width, targetWidth);
    final rowsToTry = <double>{
      0,
      for (final rect in occupied) rect.bottom + _subjectGap,
    };
    var x = 0.0, y = 0.0;
    for (final row in rowsToTry.toList()..sort()) {
      x = 0;
      y = row;
      for (final rect in occupied) {
        if (rect.bottom + _subjectGap <= row ||
            rect.top >= row + height + _subjectGap) {
          continue;
        }
        if (x + width + _subjectGap <= rect.left) break;
        x = math.max(x, rect.right + _subjectGap);
      }
      if (x + width <= right) break;
    }
    final rectangle = Rect.fromLTWH(x, y, width, height);
    occupied.add(rectangle);
    occupied.sort((a, b) => a.left.compareTo(b.left));
    for (var i = 0; i < n; i++) {
      positions[block.members[i]] = Offset(
        x + inset + filmGraphPosterSize.width / 2 + (i % columns) * step.dx,
        y +
            inset +
            header +
            filmGraphPosterSize.height / 2 +
            (i ~/ columns) * step.dy,
      );
    }
    if (frame != null) {
      folders.add((
        series: frame,
        members: block.members.toSet(),
        bounds: rectangle,
      ));
    }
  }
  return (positions: positions, folders: folders);
}

bool filmGraphCanPlace(
  String id,
  Offset center,
  List<FilmGraphFolder> folders,
) {
  final poster = filmGraphPosterRect(center);
  for (final folder in folders) {
    if (folder.members.contains(id)) {
      final inner = folder.bounds.deflate(10);
      return Rect.fromLTRB(
            inner.left,
            inner.top + filmGraphFolderHeader,
            inner.right,
            inner.bottom,
          ).contains(poster.topLeft) &&
          poster.right <= inner.right &&
          poster.bottom <= inner.bottom;
    }
    if (folder.bounds.inflate(10).overlaps(poster)) return false;
  }
  return true;
}

Offset settleFilmGraphNode(
  Offset candidate,
  Iterable<Offset> occupied,
  Offset previous, {
  bool Function(Offset)? allowed,
}) {
  bool isFree(Offset point) {
    final rect = filmGraphPosterRect(point).inflate(10);
    return (allowed?.call(point) ?? true) &&
        occupied.every((other) => !rect.overlaps(filmGraphPosterRect(other)));
  }

  if (isFree(candidate)) return candidate;
  for (var radius = 12.0; radius <= 300; radius += 12) {
    for (var i = 0; i < 16; i++) {
      final angle = i * math.pi / 8;
      final slot =
          candidate + Offset(math.cos(angle), math.sin(angle)) * radius;
      if (isFree(slot)) return slot;
    }
  }
  return previous;
}

Offset filmGraphEdgeAnchor(Rect rect, Offset other) {
  final delta = other - rect.center;
  if (delta == Offset.zero) return rect.center;
  return rect.center +
      delta /
          math.max(
            delta.dx.abs() / (rect.width / 2),
            delta.dy.abs() / (rect.height / 2),
          );
}

bool _crosses(Offset a, Offset b, Rect box) {
  final direction = b - a;
  var start = 0.0, end = 1.0;
  for (final (first, change, low, high) in [
    (a.dx, direction.dx, box.left, box.right),
    (a.dy, direction.dy, box.top, box.bottom),
  ]) {
    if (change.abs() < .0001) {
      if (first <= low || first >= high) return false;
      continue;
    }
    final t0 = (low - first) / change;
    final t1 = (high - first) / change;
    start = math.max(start, math.min(t0, t1));
    end = math.min(end, math.max(t0, t1));
    if (start >= end) return false;
  }
  return true;
}

/// 短距离斜线保留，穿过其他卡片的边尝试走横纵留白。
List<Offset>? routeFilmGraphEdge(Rect from, Rect to, List<Rect> obstacles) {
  if (from.overlaps(to)) return null;
  final a = from.center, b = to.center;
  final elbowX = (a.dx + b.dx) / 2;
  final elbowY = (a.dy + b.dy) / 2;
  final options = <List<Offset>>[
    [],
    [Offset(elbowX, a.dy), Offset(elbowX, b.dy)],
    [Offset(a.dx, elbowY), Offset(b.dx, elbowY)],
    for (final d in [-1, 1]) ...[
      [
        Offset(
          d < 0
              ? math.min(from.left, to.left) - 15
              : math.max(from.right, to.right) + 15,
          a.dy,
        ),
        Offset(
          d < 0
              ? math.min(from.left, to.left) - 15
              : math.max(from.right, to.right) + 15,
          b.dy,
        ),
      ],
      [
        Offset(
          a.dx,
          d < 0
              ? math.min(from.top, to.top) - 15
              : math.max(from.bottom, to.bottom) + 15,
        ),
        Offset(
          b.dx,
          d < 0
              ? math.min(from.top, to.top) - 15
              : math.max(from.bottom, to.bottom) + 15,
        ),
      ],
    ],
  ];
  for (final via in options) {
    if (via.any((p) => from.contains(p) || to.contains(p))) continue;
    final candidate = [
      filmGraphEdgeAnchor(from, via.firstOrNull ?? b),
      ...via,
      filmGraphEdgeAnchor(to, via.lastOrNull ?? a),
    ];
    final route = [
      candidate.first,
      for (var i = 1; i < candidate.length; i++)
        if (candidate[i] != candidate[i - 1]) candidate[i],
    ];
    if (route.length < 2) continue;
    var clear = true;
    for (var i = 1; i < route.length && clear; i++) {
      clear = !obstacles.any((box) => _crosses(route[i - 1], route[i], box));
    }
    if (clear) return route;
  }
  return null;
}
