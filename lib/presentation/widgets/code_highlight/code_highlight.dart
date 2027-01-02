import 'dart:math' as math;

import 'package:flutter/foundation.dart' show compute;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../localization/app_localizations.dart';
import '../../theme/app_theme.dart';
import '../sp_menu.dart';
import 'code_syntax.dart';

export 'code_syntax.dart' show CodeLanguage;

part 'deferred_code_view.dart';

// 富文本排版成本随片段数快速增长，超过预算时保留完整原文。
const _maxHighlightLength = 128 * 1024;
const _maxHighlightSpans = 4096;
const _deferredHighlightLength = 24 * 1024;

bool shouldDeferCodeHighlight(
  String text,
  CodeLanguage language, {
  bool isDiff = false,
}) {
  if (text.length >= _deferredHighlightLength) return true;
  if (text.length <= _maxHighlightSpans) return false;
  if (!isDiff) {
    return tokenizeCode(text, language).skip(_maxHighlightSpans).isNotEmpty;
  }
  var spans = 0, end = 0;
  for (final annotation in _highlightAnnotations(text, language, true)) {
    spans += annotation.start > end ? 2 : 1;
    if (spans > _maxHighlightSpans) return true;
    end = annotation.end;
  }
  return end < text.length && spans == _maxHighlightSpans;
}

List<T>? _withinHighlightBudget<T>(Iterable<T> items) {
  final limited = items.take(_maxHighlightSpans + 1).toList();
  return limited.length <= _maxHighlightSpans ? limited : null;
}

TextStyle codeTextStyle(BuildContext context) =>
    (Theme.of(context).textTheme.bodyMedium ?? const TextStyle()).copyWith(
      fontFamily: 'JetBrains Mono',
      fontFamilyFallback: const ['Sarasa UI SC'],
      fontWeight: FontWeight.w400,
      letterSpacing: 0,
      height: 1.5,
      fontFeatures: const [FontFeature.disable('calt')],
    );

class CodeEditingController extends TextEditingController {
  CodeEditingController({required this.language, super.text});

  CodeEditingController.fromValue({
    required this.language,
    required TextEditingValue value,
  }) : super.fromValue(value);

  final CodeLanguage language;
  Set<int> markedLines = const {};
  String? _parsedText;
  List<CodeRange>? _ranges;

  @override
  TextSpan buildTextSpan({
    required BuildContext context,
    TextStyle? style,
    required bool withComposing,
  }) {
    // 编辑中的组合串沿用 Flutter 的输入法下划线。
    if (withComposing && !value.composing.isCollapsed) {
      return super.buildTextSpan(
        context: context,
        style: style,
        withComposing: true,
      );
    }
    final source = text;
    if (_parsedText != source) {
      _ranges = source.length <= _maxHighlightLength
          ? _withinHighlightBudget(tokenizeCode(source, language))
          : null;
      _parsedText = source;
    }
    final ranges = _ranges;
    final scheme = Theme.of(context).colorScheme;
    final palette = _CodePalette(scheme.brightness);
    final spans = markedLines.isEmpty
        ? (ranges == null ? null : _codeSpans(source, ranges, palette).toList())
        : _withinHighlightBudget(
            _markedSpans(
              source,
              ranges ?? [(start: 0, end: source.length, token: null)],
              palette,
              AppTheme.accentForeground(scheme).withValues(alpha: .17),
            ),
          );
    return TextSpan(
      style: style,
      text: spans == null ? source : null,
      children: spans,
    );
  }

  Iterable<TextSpan> _markedSpans(
    String source,
    List<CodeRange> ranges,
    _CodePalette palette,
    Color mark,
  ) sync* {
    final marks = _markedRanges(source).iterator;
    var hasMark = marks.moveNext();
    for (final range in ranges) {
      var start = range.start;
      while (start < range.end) {
        while (hasMark && marks.current.end <= start) {
          hasMark = marks.moveNext();
        }
        final marked = hasMark && marks.current.start <= start;
        final end = !hasMark
            ? range.end
            : math.min(
                range.end,
                marked ? marks.current.end : marks.current.start,
              );
        yield _coloredSpan(
          source.substring(start, end),
          palette.color(range.token),
          marked ? mark : null,
        );
        start = end;
      }
    }
  }

  Iterable<TextRange> _markedRanges(String source) sync* {
    var start = 0, line = 1;
    final lastMarked = markedLines.reduce(math.max);
    for (final boundary in _newlines.allMatches(source)) {
      if (markedLines.contains(line)) {
        yield TextRange(start: start, end: boundary.end);
      }
      if (line == lastMarked) return;
      start = boundary.end;
      line++;
    }
    if (markedLines.contains(line) && start < source.length) {
      yield TextRange(start: start, end: source.length);
    }
  }
}

class CodeText extends StatelessWidget {
  const CodeText(
    this.text, {
    super.key,
    required this.language,
    this.isDiff = false,
  });

  final String text;
  final CodeLanguage language;
  final bool isDiff;

  @override
  Widget build(BuildContext context) {
    final palette = _CodePalette(Theme.of(context).brightness);
    final spans = text.length > _maxHighlightLength
        ? null
        : _withinHighlightBudget(
            isDiff
                ? _annotationSpans(
                    text,
                    _highlightAnnotations(text, language, true),
                    palette,
                  )
                : _codeSpans(text, tokenizeCode(text, language), palette),
          );
    return SelectableText.rich(
      TextSpan(text: spans == null ? text : null, children: spans),
      style: codeTextStyle(context),
      contextMenuBuilder: buildSPTextSelectionMenu,
    );
  }
}

final _newlines = RegExp(r'\r\n|\r|\n');

Iterable<TextSpan> _codeSpans(
  String text,
  Iterable<CodeRange> ranges,
  _CodePalette palette,
) => ranges.map(
  (range) => _coloredSpan(
    text.substring(range.start, range.end),
    palette.color(range.token),
    null,
  ),
);

TextSpan _coloredSpan(String text, Color? color, Color? background) => TextSpan(
  text: text,
  style: color == null && background == null
      ? null
      : TextStyle(color: color, backgroundColor: background),
);

class _CodePalette {
  const _CodePalette(this.brightness);

  final Brightness brightness;
  bool get _dark => brightness == Brightness.dark;
  Color get addition =>
      _dark ? const Color(0xFF9CDBAA) : const Color(0xFF25683E);
  Color get removal =>
      _dark ? const Color(0xFFFFA6B3) : const Color(0xFFA32D45);

  Color? color(CodeToken? token) => switch (token) {
    CodeToken.comment =>
      _dark ? const Color(0xFF9BA9BC) : const Color(0xFF526177),
    CodeToken.string || CodeToken.countedString =>
      _dark ? const Color(0xFFA8DAB5) : const Color(0xFF28613F),
    CodeToken.number =>
      _dark ? const Color(0xFFF3CF90) : const Color(0xFF815000),
    CodeToken.keyword =>
      _dark ? const Color(0xFFF2AFD5) : const Color(0xFF8C3267),
    CodeToken.name => _dark ? const Color(0xFFA5D4FF) : const Color(0xFF195F91),
    CodeToken.directive =>
      _dark ? const Color(0xFFD3B8FA) : const Color(0xFF6942A2),
    null => null,
  };
}
