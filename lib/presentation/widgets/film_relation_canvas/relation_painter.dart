import 'dart:math' as math;

import 'package:flutter/material.dart';

import 'canvas_data.dart';
import 'canvas_layout.dart';
import 'relation_style.dart';

/// 关系曲线：同一行用侧边连线，跨行用上下出口的 S 形曲线。
///
/// 跨行时出口沿海报边缘按目标方向展开，避免同一作品的多数关系从同一点
/// 射出形成光束。
({Path path, Offset label}) relationCurve(Rect a, Rect b) {
  final sameRow = (a.top - b.top).abs() < 1;
  final path = Path();
  Offset start;
  Offset end;
  if (sameRow) {
    final forward = b.left >= a.left;
    start = forward ? a.centerRight : a.centerLeft;
    end = forward ? b.centerLeft : b.centerRight;
    final dx = (end.dx - start.dx) * .42;
    path.moveTo(start.dx, start.dy);
    path.cubicTo(
      start.dx + dx,
      start.dy,
      end.dx - dx,
      end.dy,
      end.dx,
      end.dy,
    );
  } else {
    final below = b.top > a.top;
    double spread(Rect rect, Rect other) {
      final dx = other.center.dx - rect.center.dx;
      final reach = CanvasMetrics.columnPitch * 5;
      return (dx / reach).clamp(-1.0, 1.0) * CanvasMetrics.posterWidth * .30;
    }

    start = Offset(a.center.dx + spread(a, b), below ? a.bottom : a.top);
    end = Offset(b.center.dx + spread(b, a), below ? b.top : b.bottom);
    final dy = end.dy - start.dy;
    final bow = math.min(170.0, 40.0 + dy.abs() * .06);
    final direction = dy.sign;
    path.moveTo(start.dx, start.dy);
    path.cubicTo(
      start.dx,
      start.dy + bow * direction,
      end.dx,
      end.dy - bow * direction,
      end.dx,
      end.dy,
    );
  }
  final metrics = path.computeMetrics().toList();
  final midpoint = Offset(
    (a.center.dx + b.center.dx) / 2,
    (a.center.dy + b.center.dy) / 2,
  );
  final label = metrics.isEmpty
      ? midpoint
      : metrics.first
                .getTangentForOffset(metrics.first.length / 2)
                ?.position ??
            midpoint;
  return (path: path, label: label);
}

/// 关系连线。连线位于海报下方，只在状态变化时重绘，视角平移仅改变父级
/// Transform，不触发本层绘制。
class RelationPainter extends CustomPainter {
  RelationPainter({
    required this.layout,
    required this.library,
    required this.selectedId,
    required this.hiddenTypes,
    required this.matched,
    required this.queryActive,
  });

  final CanvasLayout layout;
  final CanvasLibrary library;
  final int? selectedId;
  final Set<String> hiddenTypes;
  final Set<int> matched;
  final bool queryActive;

  @override
  void paint(Canvas canvas, Size size) {
    if (layout.view == CanvasView.all) return;
    _paintSeparators(canvas, size);
    final relations = library.relations;
    for (final relation in relations) {
      if (!_touchingSelected(relation)) _paintRelation(canvas, relation);
    }
    for (final relation in relations) {
      if (_touchingSelected(relation)) _paintRelation(canvas, relation);
    }
  }

  bool _touchingSelected(CanvasRelation relation) =>
      selectedId != null && relation.touches(selectedId!);

  void _paintSeparators(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = Colors.white.withValues(alpha: .05)
      ..strokeWidth = 1;
    for (final block in layout.series) {
      final y = block.bottom + 24;
      canvas.drawLine(
        Offset(CanvasMetrics.labelInset, y),
        Offset(size.width - CanvasMetrics.rightMargin, y),
        paint,
      );
    }
  }

  void _paintRelation(Canvas canvas, CanvasRelation relation) {
    final type = relation.typeFrom(selectedId).name;
    if (hiddenTypes.contains(type)) return;
    final a = layout.positions[relation.first];
    final b = layout.positions[relation.second];
    if (a == null || b == null) return;
    final style = relationStyleOf(type);
    final sameBlock =
        layout.blockOf(relation.first) == layout.blockOf(relation.second);
    final selected = selectedId;
    final touching = selected != null && relation.touches(selected);

    double alpha;
    double width;
    var glow = false;
    if (selected != null) {
      if (touching) {
        alpha = .9;
        width = 1.6;
        glow = true;
      } else {
        alpha = .05;
        width = 1;
      }
    } else if (queryActive) {
      final both =
          matched.contains(relation.first) && matched.contains(relation.second);
      alpha = both ? .34 : .035;
      width = 1;
    } else {
      final distance = (a - b).distance;
      alpha = sameBlock
          ? .30
          : distance > 1500
          ? .08
          : distance > 700
          ? .12
          : .18;
      width = 1;
    }

    final curve = relationCurve(
      Rect.fromLTWH(
        a.dx,
        a.dy,
        CanvasMetrics.posterWidth,
        CanvasMetrics.posterHeight,
      ),
      Rect.fromLTWH(
        b.dx,
        b.dy,
        CanvasMetrics.posterWidth,
        CanvasMetrics.posterHeight,
      ),
    );
    if (glow) {
      canvas.drawPath(
        curve.path,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeCap = StrokeCap.round
          ..strokeWidth = 7
          ..color = style.color.withValues(alpha: .08),
      );
    }
    canvas.drawPath(
      curve.path,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeCap = StrokeCap.round
        ..strokeWidth = width
        ..color = style.color.withValues(alpha: alpha),
    );
  }

  @override
  bool shouldRepaint(RelationPainter oldDelegate) =>
      oldDelegate.layout != layout ||
      oldDelegate.selectedId != selectedId ||
      oldDelegate.queryActive != queryActive ||
      !_sameIntSet(oldDelegate.matched, matched) ||
      !_sameSet(oldDelegate.hiddenTypes, hiddenTypes);

  static bool _sameSet(Set<String> a, Set<String> b) =>
      a.length == b.length && a.containsAll(b);

  static bool _sameIntSet(Set<int> a, Set<int> b) =>
      a.length == b.length && a.containsAll(b);
}

/// 选中关系的关系标签。绘制在海报上方，避免被淡出的卡片遮挡或透出。
class RelationLabelPainter extends CustomPainter {
  RelationLabelPainter({
    required this.layout,
    required this.library,
    required this.selectedId,
    required this.hiddenTypes,
    required this.labelStyle,
    required this.surfaceColor,
    required this.labels,
  });

  final CanvasLayout layout;
  final CanvasLibrary library;
  final int? selectedId;
  final Set<String> hiddenTypes;
  final TextStyle labelStyle;
  final Color surfaceColor;
  final Map<String, String> labels;

  @override
  void paint(Canvas canvas, Size size) {
    final selected = selectedId;
    if (selected == null || layout.view == CanvasView.all) return;
    for (final relation in library.relationsOf(selected)) {
      final type = relation.typeFrom(selected).name;
      if (hiddenTypes.contains(type)) continue;
      final a = layout.positions[relation.first];
      final b = layout.positions[relation.second];
      if (a == null || b == null) continue;
      final curve = relationCurve(
        Rect.fromLTWH(
          a.dx,
          a.dy,
          CanvasMetrics.posterWidth,
          CanvasMetrics.posterHeight,
        ),
        Rect.fromLTWH(
          b.dx,
          b.dy,
          CanvasMetrics.posterWidth,
          CanvasMetrics.posterHeight,
        ),
      );
      _paintLabel(canvas, relationStyleOf(type), curve.label);
    }
  }

  void _paintLabel(Canvas canvas, RelationStyle style, Offset position) {
    final painter = TextPainter(
      text: TextSpan(
        text: labels[style.id] ?? style.label,
        style: labelStyle.copyWith(
          fontSize: 11,
          height: 1,
          color: style.color.withValues(alpha: .96),
          fontWeight: FontWeight.w500,
        ),
      ),
      textDirection: TextDirection.ltr,
      textScaler: TextScaler.noScaling,
    )..layout();
    const paddingX = 6.0;
    const height = 20.0;
    final center = _clearOfCards(position.translate(0, -13));
    final raw = Rect.fromCenter(
      center: center,
      width: painter.width + paddingX * 2,
      height: height,
    );
    // 对齐整逻辑像素，静止时标签文字不落在半像素位置。
    final rect = Rect.fromLTWH(
      raw.left.roundToDouble(),
      raw.top.roundToDouble(),
      raw.width,
      raw.height,
    );
    final rrect = RRect.fromRectAndRadius(rect, const Radius.circular(7));
    canvas.drawRRect(
      rrect,
      Paint()..color = surfaceColor.withValues(alpha: .94),
    );
    canvas.drawRRect(
      rrect,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1
        ..color = style.color.withValues(alpha: .38),
    );
    painter.paint(
      canvas,
      Offset(
        rect.left + paddingX,
        (rect.top + (height - painter.height) / 2).roundToDouble(),
      ),
    );
    painter.dispose();
  }

  /// 标签中心落入卡片范围时，移到该卡片上方或下方的空档，避免遮挡封面
  /// 与标题。只处理选中作品，最多数条关系，逐卡片检查开销可忽略。
  Offset _clearOfCards(Offset center) {
    for (final position in layout.positions.values) {
      if (center.dx < position.dx - 6 ||
          center.dx > position.dx + CanvasMetrics.posterWidth + 6) {
        continue;
      }
      final top = position.dy;
      final bottom = position.dy + CanvasMetrics.cardHeight;
      if (center.dy < top - 12 || center.dy > bottom + 12) continue;
      final above = top - 13.0;
      final below = bottom + 13.0;
      return Offset(
        center.dx,
        center.dy - top <= bottom - center.dy ? above : below,
      );
    }
    return center;
  }

  @override
  bool shouldRepaint(RelationLabelPainter oldDelegate) =>
      oldDelegate.labels != labels ||
      oldDelegate.layout != layout ||
      oldDelegate.library != library ||
      oldDelegate.selectedId != selectedId ||
      !_sameSet(oldDelegate.hiddenTypes, hiddenTypes) ||
      oldDelegate.surfaceColor != surfaceColor;

  static bool _sameSet(Set<String> a, Set<String> b) =>
      a.length == b.length && a.containsAll(b);
}
