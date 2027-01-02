part of 'code_highlight.dart';

/// 大段源码先显示原文，后台分词后只为视口附近的代码块构建样式。
class DeferredCodeView extends StatefulWidget {
  const DeferredCodeView(
    this.text, {
    super.key,
    required this.language,
    required this.controller,
    this.isDiff = false,
    this.header,
    this.padding = EdgeInsets.zero,
  });

  final String text;
  final CodeLanguage language;
  final ScrollController controller;
  final bool isDiff;
  final Widget? header;
  final EdgeInsetsGeometry padding;

  @override
  State<DeferredCodeView> createState() => _DeferredCodeViewState();
}

class _DeferredCodeViewState extends State<DeferredCodeView> {
  late List<TextRange> _blocks;
  late Future<List<_CodeAnnotation>> _annotations;

  @override
  void initState() {
    super.initState();
    _prepare();
  }

  @override
  void didUpdateWidget(DeferredCodeView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.text != widget.text ||
        oldWidget.language != widget.language ||
        oldWidget.isDiff != widget.isDiff) {
      _prepare();
    }
  }

  void _prepare() {
    _blocks = _blockRanges(widget.text).toList(growable: false);
    _annotations = _loadAnnotations((
      widget.text,
      widget.language,
      widget.isDiff,
    ));
  }

  Future<List<_CodeAnnotation>> _loadAnnotations(
    _HighlightRequest request,
  ) async {
    await WidgetsBinding.instance.endOfFrame;
    if (!mounted ||
        widget.text != request.$1 ||
        widget.language != request.$2 ||
        widget.isDiff != request.$3) {
      return const [];
    }
    return compute(
      _computeAnnotations,
      request,
      debugLabel: 'code-highlighting',
    );
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<List<_CodeAnnotation>>(
    future: _annotations,
    builder: (context, snapshot) {
      if (snapshot.hasError) {
        Error.throwWithStackTrace(snapshot.error!, snapshot.stackTrace!);
      }
      final annotations = snapshot.connectionState == ConnectionState.done
          ? snapshot.requireData
          : const <_CodeAnnotation>[];
      final style = codeTextStyle(context);
      final palette = _CodePalette(Theme.of(context).brightness);
      return CustomScrollView(
        controller: widget.controller,
        slivers: [
          if (widget.header case final header?)
            SliverToBoxAdapter(child: header),
          SliverPadding(
            padding: widget.padding,
            sliver: SliverList.builder(
              itemCount: _blocks.length,
              itemBuilder: (context, index) {
                final block = _blocks[index];
                final spans = _annotationSpans(
                  widget.text,
                  _visibleAnnotations(annotations, block),
                  palette,
                  block: block,
                );
                return SelectableText.rich(
                  TextSpan(children: spans.toList()),
                  style: style,
                  contextMenuBuilder: (context, state) =>
                      buildSPSelectionToolbar(
                        context,
                        state.contextMenuAnchors,
                        [
                          ...state.contextMenuButtonItems,
                          ContextMenuButtonItem(
                            label: context.l10n.text('复制全文'),
                            onPressed: () async {
                              state.hideToolbar();
                              await Clipboard.setData(
                                ClipboardData(text: widget.text),
                              );
                            },
                          ),
                        ],
                      ),
                );
              },
            ),
          ),
        ],
      );
    },
  );
}

// 按物理行分块，限制单行特别长时进入同一个 Flutter 段落的文本量。
Iterable<TextRange> _blockRanges(String text) sync* {
  const maxLines = 24, maxLength = 2048;
  var start = 0, lines = 0;
  var previous = (start: 0, end: 0);
  final breaks = _newlines
      .allMatches(text)
      .map((match) => (start: match.start, end: match.end))
      .followedBy([(start: text.length, end: text.length)]);
  for (final boundary in breaks) {
    if (lines > 0 && boundary.start - start > maxLength) {
      yield TextRange(start: start, end: previous.start);
      start = previous.end;
      lines = 0;
    }
    while (boundary.start - start > maxLength) {
      var end = start + maxLength;
      if ((text.codeUnitAt(end) & 0xfc00) == 0xdc00) end--;
      yield TextRange(start: start, end: end);
      start = end;
    }
    if (++lines == maxLines) {
      yield TextRange(start: start, end: boundary.start);
      start = boundary.end;
      lines = 0;
    }
    previous = boundary;
  }
  if (lines > 0) yield TextRange(start: start, end: text.length);
}

typedef _HighlightRequest = (String, CodeLanguage, bool);

List<_CodeAnnotation> _computeAnnotations(_HighlightRequest request) =>
    _highlightAnnotations(request.$1, request.$2, request.$3).toList();

enum _DiffChange { addition, removal }

class _CodeAnnotation {
  const _CodeAnnotation(
    this.start,
    this.end, {
    this.token,
    this.change,
    this.marker = false,
  });

  final int start, end;
  final CodeToken? token;
  final _DiffChange? change;
  final bool marker;
}

Iterable<_CodeAnnotation> _highlightAnnotations(
  String text,
  CodeLanguage language,
  bool isDiff,
) sync* {
  if (!isDiff) {
    for (final range in tokenizeCode(text, language)) {
      if (range.token != null) {
        yield _CodeAnnotation(range.start, range.end, token: range.token);
      }
    }
    return;
  }
  var offset = 0;
  for (final line in text.split('\n')) {
    if (line.startsWith('@@')) {
      yield _CodeAnnotation(
        offset,
        offset + line.length,
        token: CodeToken.directive,
      );
    } else if (line.startsWith('+ ') ||
        line.startsWith('- ') ||
        line.startsWith('  ')) {
      final change = switch (line[0]) {
        '+' => _DiffChange.addition,
        '-' => _DiffChange.removal,
        _ => null,
      };
      if (change != null) {
        yield _CodeAnnotation(offset, offset + 2, change: change, marker: true);
      }
      for (final range in tokenizeCode(line.substring(2), language)) {
        if (range.token != null || change != null) {
          yield _CodeAnnotation(
            offset + 2 + range.start,
            offset + 2 + range.end,
            token: range.token,
            change: change,
          );
        }
      }
    }
    offset += line.length + 1;
  }
}

Iterable<_CodeAnnotation> _visibleAnnotations(
  List<_CodeAnnotation> annotations,
  TextRange block,
) sync* {
  var low = 0, high = annotations.length;
  while (low < high) {
    final mid = (low + high) ~/ 2;
    if (annotations[mid].end <= block.start) {
      low = mid + 1;
    } else {
      high = mid;
    }
  }
  for (var index = low; index < annotations.length; index++) {
    final annotation = annotations[index];
    if (annotation.start >= block.end) break;
    yield annotation;
  }
}

Iterable<TextSpan> _annotationSpans(
  String source,
  Iterable<_CodeAnnotation> annotations,
  _CodePalette palette, {
  TextRange? block,
}) sync* {
  var start = block?.start ?? 0;
  final end = block?.end ?? source.length;
  for (final annotation in annotations) {
    if (start < annotation.start) {
      yield TextSpan(text: source.substring(start, annotation.start));
      start = annotation.start;
    }
    final stop = math.min(annotation.end, end);
    final change = switch (annotation.change) {
      _DiffChange.addition => palette.addition,
      _DiffChange.removal => palette.removal,
      null => null,
    };
    yield _coloredSpan(
      source.substring(start, stop),
      annotation.marker ? change : palette.color(annotation.token),
      change?.withValues(alpha: .14),
    );
    start = stop;
  }
  if (start < end) yield TextSpan(text: source.substring(start, end));
}
