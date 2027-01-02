import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../theme/app_theme.dart';
import '../sp_menu.dart';
import 'code_syntax.dart';

export 'code_syntax.dart' show CodeLanguage;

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
  List<CodeRange> _ranges = const [];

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
      _ranges = tokenizeCode(source, language);
      _parsedText = source;
    }
    final scheme = Theme.of(context).colorScheme;
    final palette = _CodePalette(scheme.brightness);
    return TextSpan(
      style: style,
      children: markedLines.isEmpty
          ? _codeSpans(source, _ranges, palette)
          : _markedSpans(
              source,
              palette,
              AppTheme.accentForeground(scheme).withValues(alpha: .17),
            ),
    );
  }

  List<TextSpan> _markedSpans(String source, _CodePalette palette, Color mark) {
    final breaks = _newlines.allMatches(source).iterator;
    var lineEnd = breaks.moveNext() ? breaks.current.end : source.length;
    var line = 1;
    final spans = <TextSpan>[];
    for (final range in _ranges) {
      var start = range.start;
      while (start < range.end) {
        if (start == lineEnd) {
          line++;
          lineEnd = breaks.moveNext() ? breaks.current.end : source.length;
        }
        final end = math.min(range.end, lineEnd);
        spans.add(
          TextSpan(
            text: source.substring(start, end),
            style: TextStyle(
              color: palette.color(range.token),
              backgroundColor: markedLines.contains(line) ? mark : null,
            ),
          ),
        );
        start = end;
      }
    }
    return spans;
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
    return SelectableText.rich(
      TextSpan(
        children: isDiff
            ? _diffSpans(palette)
            : _codeSpans(text, tokenizeCode(text, language), palette),
      ),
      style: codeTextStyle(context),
      contextMenuBuilder: buildSPTextSelectionMenu,
    );
  }

  List<TextSpan> _diffSpans(_CodePalette palette) {
    final lines = text.split('\n');
    return [
      for (final (index, line) in lines.indexed) ...[
        if (index > 0) const TextSpan(text: '\n'),
        if (line.startsWith('@@'))
          TextSpan(
            text: line,
            style: TextStyle(color: palette.color(CodeToken.directive)),
          )
        else if (line.startsWith('+ ') ||
            line.startsWith('- ') ||
            line.startsWith('  '))
          _diffLine(line, palette)
        else
          TextSpan(text: line),
      ],
    ];
  }

  TextSpan _diffLine(String line, _CodePalette palette) {
    final color = switch (line[0]) {
      '+' => palette.addition,
      '-' => palette.removal,
      _ => null,
    };
    final content = line.substring(2);
    return TextSpan(
      style: TextStyle(backgroundColor: color?.withValues(alpha: .14)),
      children: [
        TextSpan(
          text: line.substring(0, 2),
          style: TextStyle(color: color),
        ),
        ..._codeSpans(content, tokenizeCode(content, language), palette),
      ],
    );
  }
}

final _newlines = RegExp(r'\r\n|\r|\n');

List<TextSpan> _codeSpans(
  String text,
  List<CodeRange> ranges,
  _CodePalette palette,
) => [
  for (final range in ranges)
    TextSpan(
      text: text.substring(range.start, range.end),
      style: TextStyle(color: palette.color(range.token)),
    ),
];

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
