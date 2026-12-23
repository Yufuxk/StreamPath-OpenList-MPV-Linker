import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/painting.dart';

/// 一条关系曲线的折点，由三次贝塞尔曲线按平直程度自适应切分得到。
///
/// 折点只与布局有关，选中、筛选和搜索只改变颜色与粗细，不需要重新计算。
class RelationCurve {
  RelationCurve(Offset p0, Offset p1, Offset p2, Offset p3) {
    final buffer = <double>[p0.dx, p0.dy];
    _split(buffer, p0.dx, p0.dy, p1.dx, p1.dy, p2.dx, p2.dy, p3.dx, p3.dy, 0);
    points = Float32List.fromList(buffer);
  }

  /// 折线与曲线的最大偏差，单位为逻辑像素，远小于一个设备像素。
  static const double _tolerance = .06;

  /// x、y 交替存放的折点。
  late final Float32List points;

  int get segments => points.length ~/ 2 - 1;

  /// 控制点贴近弦线时用一段直线代替，否则从中点一分为二。
  static void _split(
    List<double> out,
    double x0,
    double y0,
    double x1,
    double y1,
    double x2,
    double y2,
    double x3,
    double y3,
    int depth,
  ) {
    final dx = x3 - x0, dy = y3 - y0;
    final length = math.sqrt(dx * dx + dy * dy);
    final d1 = ((x1 - x0) * dy - (y1 - y0) * dx).abs();
    final d2 = ((x2 - x0) * dy - (y2 - y0) * dx).abs();
    if (depth >= 9 || math.max(d1, d2) * .75 <= _tolerance * length) {
      out
        ..add(x3)
        ..add(y3);
      return;
    }
    final ax = (x0 + x1) / 2, ay = (y0 + y1) / 2;
    final bx = (x1 + x2) / 2, by = (y1 + y2) / 2;
    final cx = (x2 + x3) / 2, cy = (y2 + y3) / 2;
    final abx = (ax + bx) / 2, aby = (ay + by) / 2;
    final bcx = (bx + cx) / 2, bcy = (by + cy) / 2;
    final mx = (abx + bcx) / 2, my = (aby + bcy) / 2;
    _split(out, x0, y0, ax, ay, abx, aby, mx, my, depth + 1);
    _split(out, mx, my, bcx, bcy, cx, cy, x3, y3, depth + 1);
  }
}

/// 把大量半透明曲线合并为按区域分块的三角网格。
///
/// `Canvas.drawPath` 的曲线描边每一帧都要在处理器上重新展开；网格只在颜色或
/// 粗细变化时生成一次，镜头移动时由显卡直接绘制，画面外的分块整块跳过。
/// 线条两侧各留一个设备像素宽的渐隐边，覆盖率与描边抗锯齿一致。
class RelationMesh {
  RelationMesh({required this.devicePixelRatio});

  static const double _tile = 1024;

  final double devicePixelRatio;
  final _tiles = <int, _TileBuffer>{};

  /// 追加一条曲线；同一分块内后加入的曲线叠在先加入的上方。
  void add(RelationCurve curve, double width, Color color) {
    final pixel = 1 / devicePixelRatio;
    final solid = math.max(0.0, (width - pixel) / 2);
    final outer = (width + pixel) / 2;
    // 线宽不足一个设备像素时没有实心部分，按比例降低峰值。
    final peak = math.min(1.0, width / pixel);
    final core = color.withValues(alpha: color.a * peak).toARGB32();
    final edge = color.withValues(alpha: 0).toARGB32();
    final points = curve.points;
    final last = curve.segments;
    _TileBuffer? tile;
    var key = -1;
    for (var i = 0; i < last; i++) {
      final x = points[i * 2], y = points[i * 2 + 1];
      final nx = points[i * 2 + 2], ny = points[i * 2 + 3];
      final column = (x + nx) ~/ (2 * _tile), row = (y + ny) ~/ (2 * _tile);
      final next = row * 4096 + column;
      if (next != key) {
        key = next;
        tile = _tiles.putIfAbsent(next, _TileBuffer.new);
        _rib(tile, points, i, last, solid, outer, core, edge);
      }
      _rib(tile!, points, i + 1, last, solid, outer, core, edge);
      tile.stitch();
    }
  }

  /// 在第 [i] 个折点沿法线放置四个顶点：渐隐边、实心边、实心边、渐隐边。
  static void _rib(
    _TileBuffer tile,
    Float32List points,
    int i,
    int last,
    double solid,
    double outer,
    int core,
    int edge,
  ) {
    final before = i == 0 ? 0 : i - 1, after = i == last ? last : i + 1;
    var dx = points[after * 2] - points[before * 2];
    var dy = points[after * 2 + 1] - points[before * 2 + 1];
    final length = math.sqrt(dx * dx + dy * dy);
    if (length > 0) {
      dx /= length;
      dy /= length;
    }
    final x = points[i * 2], y = points[i * 2 + 1];
    tile
      ..vertex(x - dy * outer, y + dx * outer, edge)
      ..vertex(x - dy * solid, y + dx * solid, core)
      ..vertex(x + dy * solid, y - dx * solid, core)
      ..vertex(x + dy * outer, y - dx * outer, edge);
  }

  /// 绘制后立即释放网格；绘制记录自行持有所需数据。
  void paint(Canvas canvas) {
    final paint = Paint();
    for (final tile in _tiles.values) {
      tile.flush();
      for (final part in tile.parts) {
        canvas.drawVertices(part, BlendMode.dst, paint);
        part.dispose();
      }
    }
    _tiles.clear();
  }
}

class _TileBuffer {
  // 顶点索引为 16 位，单块顶点接近上限时另起一段。
  static const int _limit = 65000;

  final parts = <ui.Vertices>[];
  var _positions = Float32List(512);
  var _colors = Int32List(256);
  var _indices = Uint16List(1152);
  int _vertices = 0;
  int _indexCount = 0;

  void vertex(double x, double y, int color) {
    if (_vertices == _colors.length) {
      _positions = Float32List(_positions.length * 2)..setAll(0, _positions);
      _colors = Int32List(_colors.length * 2)..setAll(0, _colors);
    }
    _positions[_vertices * 2] = x;
    _positions[_vertices * 2 + 1] = y;
    _colors[_vertices++] = color;
  }

  /// 用三段四边形连接最近两排顶点。
  void stitch() {
    if (_indexCount + 18 > _indices.length) {
      _indices = Uint16List(_indices.length * 2)..setAll(0, _indices);
    }
    final b = _vertices - 4, a = b - 4;
    for (var k = 0; k < 3; k++) {
      _indices
        ..[_indexCount++] = a + k
        ..[_indexCount++] = a + k + 1
        ..[_indexCount++] = b + k
        ..[_indexCount++] = a + k + 1
        ..[_indexCount++] = b + k + 1
        ..[_indexCount++] = b + k;
    }
    if (_vertices < _limit) return;
    final positions = _positions.sublist(b * 2, _vertices * 2);
    final colors = _colors.sublist(b, _vertices);
    flush();
    _positions.setAll(0, positions);
    _colors.setAll(0, colors);
    _vertices = 4;
  }

  void flush() {
    if (_indexCount > 0) {
      parts.add(
        ui.Vertices.raw(
          ui.VertexMode.triangles,
          Float32List.sublistView(_positions, 0, _vertices * 2),
          colors: Int32List.sublistView(_colors, 0, _vertices),
          indices: Uint16List.sublistView(_indices, 0, _indexCount),
        ),
      );
    }
    _vertices = 0;
    _indexCount = 0;
  }
}
