import 'package:flutter/material.dart';

/// 关系类型的显示名与线条颜色。颜色按现有主题的语义色相收敛，
/// 不使用高饱和网页色。
class RelationStyle {
  const RelationStyle(this.id, this.label, this.color);

  final String id;
  final String label;
  final Color color;
}

const relationStyles = <RelationStyle>[
  RelationStyle('sequel', '续作', Color(0xFFE0B06C)),
  RelationStyle('prequel', '前作', Color(0xFF59C3BB)),
  RelationStyle('mainStory', '主体作品', Color(0xFF8FB4E8)),
  RelationStyle('sideStory', '外传', Color(0xFFC98A9D)),
  RelationStyle('sameSeries', '同系列', Color(0xFF9C9AA6)),
  RelationStyle('alternative', '替代版本', Color(0xFFB0A0D8)),
  RelationStyle('original', '原作品', Color(0xFF7FB79A)),
  RelationStyle('summary', '总集篇', Color(0xFFD0A46E)),
  RelationStyle('other', '其他关联', Color(0xFF8A8F98)),
  RelationStyle('related', '关联', Color(0xFF8A8F98)),
];

final Map<String, RelationStyle> _byId = {
  for (final style in relationStyles) style.id: style,
};

RelationStyle relationStyleOf(String id) => _byId[id] ?? _byId['related']!;

/// 按库内实际存在的关系类型生成筛选顺序：数量多的在前，数量相同按预设顺序。
List<RelationStyle> relationStylesInUse(Iterable<String> ids) {
  final counts = <String, int>{};
  for (final id in ids) {
    counts[id] = (counts[id] ?? 0) + 1;
  }
  final result = relationStyles
      .where((style) => (counts[style.id] ?? 0) > 0)
      .toList();
  result.sort((a, b) {
    final count = (counts[b.id] ?? 0).compareTo(counts[a.id] ?? 0);
    if (count != 0) return count;
    return relationStyles.indexOf(a).compareTo(relationStyles.indexOf(b));
  });
  return result;
}
