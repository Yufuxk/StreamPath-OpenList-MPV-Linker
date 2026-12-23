import 'dart:math' as math;

import 'package:flutter/material.dart';

import 'canvas_data.dart';
import 'relation_mesh.dart';

/// 画布尺寸与间距；数值按影视库海报卡比例推导。
abstract final class CanvasMetrics {
  static const double posterWidth = 132;
  static const double posterHeight = 198;
  static const double cardHeight = 262;
  static const double columnPitch = 188;
  static const double gridRowPitch = 300;
  static const double labelWidth = 360;
  static const double labelInset = 24;
  static const double allViewInset = 24;
  static const double allViewHeaderGap = 64;
  static const double topInset = 150;

  /// 进入页面且没有指定作品时，首行内容与画布视口顶部的间距。
  static const double initialTopInset = 32;
  static const int gridColumns = 12;
  static const double rightMargin = 120;
  static const double bottomMargin = 180;
  static const double sectionGap = 64;

  /// 平移到边界时，世界内容与视口边缘保留的空档。上下左右一致。
  static const double panMargin = 220;
}

enum CanvasView { lineage, all }

class SeriesBlock {
  const SeriesBlock({
    required this.collection,
    required this.works,
    required this.top,
  });

  final CanvasCollection collection;
  final List<CanvasWork> works;
  final double top;

  double get bottom => top + CanvasMetrics.cardHeight;
}

class GridBlock {
  const GridBlock({
    required this.title,
    required this.meta,
    required this.works,
    required this.headerTop,
    required this.cardsTop,
    required this.left,
    required this.columns,
  });

  final String title;
  final String meta;
  final List<CanvasWork> works;
  final double headerTop;
  final double cardsTop;
  final double left;
  final int columns;

  int get rows => (works.length / columns).ceil();
  double get bottom =>
      cardsTop +
      math.max(0, rows - 1) * CanvasMetrics.gridRowPitch +
      CanvasMetrics.cardHeight;
}

class CanvasLayout {
  CanvasLayout._({
    required this.view,
    required this.positions,
    required this.series,
    required this.grids,
    required this.blocks,
    required this.contentBounds,
    required this.worldSize,
  });

  final CanvasView view;
  final Map<int, Offset> positions;
  final List<SeriesBlock> series;
  final List<GridBlock> grids;
  final Map<int, int> blocks;

  /// 实际可见内容的外框；平移边界按它计算，保证四周空档一致。
  final Rect contentBounds;
  final Size worldSize;

  /// 已离散的关系曲线，随布局一起失效；选中、筛选与搜索时直接复用。
  final relationCurves = <CanvasRelation, RelationCurve>{};

  late final _cardBands = () {
    final bands = <int, List<MapEntry<int, Offset>>>{};
    for (final entry in positions.entries) {
      bands.putIfAbsent(_bandAt(entry.value.dy), () => []).add(entry);
    }
    return bands;
  }();

  int _bandAt(double y) => (y / CanvasMetrics.gridRowPitch).floor();

  /// 只枚举与世界坐标查询区域相交的卡片。
  Iterable<int> workIdsIn(Rect rect) sync* {
    final first = _bandAt(rect.top - CanvasMetrics.cardHeight);
    final last = _bandAt(rect.bottom);
    for (var band = first; band <= last; band++) {
      for (final entry in _cardBands[band] ?? const []) {
        final point = entry.value;
        if (point.dx < rect.right &&
            point.dx + CanvasMetrics.posterWidth > rect.left &&
            point.dy < rect.bottom &&
            point.dy + CanvasMetrics.cardHeight > rect.top) {
          yield entry.key;
        }
      }
    }
  }

  Offset positionOf(int id) => positions[id] ?? Offset.zero;

  int blockOf(int id) => blocks[id] ?? -1;

  static CanvasLayout lineage(CanvasLibrary library) {
    final positions = <int, Offset>{};
    final blocks = <int, int>{};
    final series = <SeriesBlock>[];
    final grids = <GridBlock>[];
    var blockIndex = 0;

    final collections = [...library.collections];
    collections.sort((a, b) {
      final left = library.membersByCollection[a.id] ?? const <CanvasWork>[];
      final right = library.membersByCollection[b.id] ?? const <CanvasWork>[];
      if (left.length != right.length) return right.length - left.length;
      final leftYear = left.isEmpty ? 9999 : (left.first.year ?? 9999);
      final rightYear = right.isEmpty ? 9999 : (right.first.year ?? 9999);
      return leftYear.compareTo(rightYear);
    });

    var top = CanvasMetrics.topInset;
    for (final collection in collections) {
      final works = library.membersByCollection[collection.id] ?? const [];
      if (works.isEmpty) continue;
      final block = SeriesBlock(collection: collection, works: works, top: top);
      series.add(block);
      for (var i = 0; i < works.length; i++) {
        final work = works[i];
        positions[work.id] = Offset(
          CanvasMetrics.labelWidth + i * CanvasMetrics.columnPitch,
          top,
        );
        blocks[work.id] = blockIndex;
      }
      blockIndex++;
      top = block.bottom + CanvasMetrics.sectionGap;
    }

    final collectionMembers = series
        .expand((block) => block.works)
        .map((work) => work.id)
        .toSet();
    final relationWorks = <CanvasWork>[];
    for (final work in library.works) {
      if (collectionMembers.contains(work.id)) continue;
      if (library.relationsOf(work.id).isNotEmpty) relationWorks.add(work);
    }
    relationWorks.sort((a, b) {
      final count = library
          .relationsOf(b.id)
          .length
          .compareTo(library.relationsOf(a.id).length);
      if (count != 0) return count;
      return (b.year ?? 0).compareTo(a.year ?? 0);
    });

    final relatedBlock = GridBlock(
      title: '独立关联作品',
      meta: '${relationWorks.length} 部 · 与系列或其他作品存在直接关联',
      works: relationWorks,
      headerTop: top,
      cardsTop: top,
      left: CanvasMetrics.labelWidth,
      columns: CanvasMetrics.gridColumns,
    );
    if (relationWorks.isNotEmpty) {
      grids.add(relatedBlock);
      _placeGrid(relatedBlock, positions, blocks, blockIndex++);
      top = relatedBlock.bottom + CanvasMetrics.sectionGap;
    }

    final isolated =
        library.works
            .where(
              (work) =>
                  !collectionMembers.contains(work.id) &&
                  library.relationsOf(work.id).isEmpty,
            )
            .toList()
          ..sort((a, b) {
            final year = (b.year ?? 0).compareTo(a.year ?? 0);
            return year != 0 ? year : a.title.compareTo(b.title);
          });
    final isolatedBlock = GridBlock(
      title: '尚未关联',
      meta: '${isolated.length} 部 · 暂未建立作品关系',
      works: isolated,
      headerTop: top,
      cardsTop: top,
      left: CanvasMetrics.labelWidth,
      columns: CanvasMetrics.gridColumns,
    );
    if (isolated.isNotEmpty) {
      grids.add(isolatedBlock);
      _placeGrid(isolatedBlock, positions, blocks, blockIndex++);
    }

    final bottom = [
      if (grids.isNotEmpty) grids.last.bottom,
      if (series.isNotEmpty) series.last.bottom,
    ].fold<double>(0, math.max);
    final bounds = _contentBounds(
      positions,
      left: CanvasMetrics.labelInset,
      top: CanvasMetrics.topInset,
    );
    final worldWidth = math.max(
      CanvasMetrics.labelWidth +
          CanvasMetrics.gridColumns * CanvasMetrics.columnPitch,
      bounds.right + CanvasMetrics.columnPitch - CanvasMetrics.posterWidth,
    );
    return CanvasLayout._(
      view: CanvasView.lineage,
      positions: positions,
      series: series,
      grids: grids,
      blocks: blocks,
      contentBounds: bounds,
      worldSize: Size(worldWidth, bottom + CanvasMetrics.bottomMargin),
    );
  }

  static Rect _contentBounds(
    Map<int, Offset> positions, {
    required double left,
    required double top,
  }) {
    var right = left;
    var bottom = top;
    for (final position in positions.values) {
      right = math.max(right, position.dx + CanvasMetrics.posterWidth);
      bottom = math.max(bottom, position.dy + CanvasMetrics.cardHeight);
    }
    return Rect.fromLTRB(left, top, right, bottom);
  }

  static void _placeGrid(
    GridBlock block,
    Map<int, Offset> positions,
    Map<int, int> blocks,
    int blockIndex,
  ) {
    for (var i = 0; i < block.works.length; i++) {
      final work = block.works[i];
      positions[work.id] = Offset(
        block.left + (i % block.columns) * CanvasMetrics.columnPitch,
        block.cardsTop + (i ~/ block.columns) * CanvasMetrics.gridRowPitch,
      );
      blocks[work.id] = blockIndex;
    }
  }

  static CanvasLayout all(CanvasLibrary library) {
    final works = [...library.works]
      ..sort((a, b) {
        final year = (b.year ?? 0).compareTo(a.year ?? 0);
        return year != 0 ? year : a.title.compareTo(b.title);
      });
    final block = GridBlock(
      title: '全部影片',
      meta: '${works.length} 部',
      works: works,
      headerTop: CanvasMetrics.topInset,
      cardsTop: CanvasMetrics.topInset + CanvasMetrics.allViewHeaderGap,
      left: CanvasMetrics.allViewInset,
      columns: CanvasMetrics.gridColumns,
    );
    final positions = <int, Offset>{};
    final blocks = <int, int>{};
    _placeGrid(block, positions, blocks, 0);
    final worldWidth = block.left + block.columns * CanvasMetrics.columnPitch;
    return CanvasLayout._(
      view: CanvasView.all,
      positions: positions,
      series: const [],
      grids: [block],
      blocks: blocks,
      contentBounds: _contentBounds(
        positions,
        left: CanvasMetrics.allViewInset,
        top: CanvasMetrics.topInset,
      ),
      worldSize: Size(worldWidth, block.bottom + CanvasMetrics.bottomMargin),
    );
  }
}
