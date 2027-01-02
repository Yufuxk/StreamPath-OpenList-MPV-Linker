part of 'mpv_manager_page.dart';

enum _ParameterMode { form, source, split }

const _parameterModeLabels = ['表单', '源码', '双向对照'];
const _sourceEditGroup = #sourceEditing;

class _ParameterView {
  _ParameterView(MpvDocumentSnapshot document)
    : source = CodeEditingController(
        language: _mpvCodeLanguage(document.path, document.kind),
        text: document.text ?? '',
      );

  final CodeEditingController source;
  final sourceFocus = FocusNode();
  final sourceScroll = SmoothWheelScrollController(keepScrollOffset: false);
  final formScroll = SmoothWheelScrollController(keepScrollOffset: false);
  double sourcePosition = 0, formPosition = 0;
  int block = 0;
  _ParameterList list = _ParameterList.configured;
  String category = '全部参数';
  TextEditingValue search = TextEditingValue.empty;
  int? selectedLine, formTarget, revealLine;
  bool composing = false, syncing = false;
  bool preferSourceWhenStackedIsTooShort = false;
  final selections = <int, TextSelection>{};
  _ShortcutMode shortcutMode = _ShortcutMode.bindings;
  String? shortcutSection, checkedRevision;
  final checkedShortcuts = <int>{};
  final emptyMenuGroups = <String>{};
  String? changeKey;
  final changedLines = ValueNotifier<Set<int>>(const {});
  Timer? changeTimer;

  void syncSource(String text) {
    final old = source.value;
    if (old.text == text) {
      if (!composing && !old.composing.isCollapsed) {
        syncing = true;
        source.clearComposing();
        syncing = false;
      }
      return;
    }
    var start = 0;
    while (start < old.text.length &&
        start < text.length &&
        old.text.codeUnitAt(start) == text.codeUnitAt(start)) {
      start++;
    }
    var oldEnd = old.text.length, newEnd = text.length;
    while (oldEnd > start &&
        newEnd > start &&
        old.text.codeUnitAt(oldEnd - 1) == text.codeUnitAt(newEnd - 1)) {
      oldEnd--;
      newEnd--;
    }
    int rebase(int offset) {
      if (offset <= start) return offset;
      if (offset >= oldEnd) return offset + newEnd - oldEnd;
      return newEnd;
    }

    syncing = true;
    source.value = TextEditingValue(
      text: text,
      selection: TextSelection(
        baseOffset: rebase(old.selection.baseOffset),
        extentOffset: rebase(old.selection.extentOffset),
        affinity: old.selection.affinity,
        isDirectional: old.selection.isDirectional,
      ),
    );
    syncing = false;
  }

  void dispose() {
    changeTimer?.cancel();
    changedLines.dispose();
    source.dispose();
    sourceFocus.dispose();
    sourceScroll.dispose();
    formScroll.dispose();
  }
}

// 多行输入框会重新启用自动滚动条，滚动条由外层 DirectoryScrollView 绘制。
class _SourceScrollBehavior extends MaterialScrollBehavior {
  const _SourceScrollBehavior();
  @override
  Widget buildScrollbar(
    BuildContext context,
    Widget child,
    ScrollableDetails details,
  ) => child;
}

class _ParameterSource extends StatefulWidget {
  const _ParameterSource({
    super.key,
    required this.view,
    required this.readOnly,
    required this.onInput,
    required this.onBlur,
    this.fieldKey = const ValueKey('mpv-parameter-source'),
  });

  final _ParameterView view;
  final bool readOnly;
  final ValueChanged<TextEditingValue> onInput;
  final VoidCallback onBlur;
  final Key fieldKey;

  @override
  State<_ParameterSource> createState() => _ParameterSourceState();
}

class _ParameterSourceState extends State<_ParameterSource> {
  late TextEditingValue _last;

  @override
  void initState() {
    super.initState();
    _last = widget.view.source.value;
    widget.view.source.addListener(_input);
    widget.view.sourceFocus.addListener(_focusChanged);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !widget.view.sourceScroll.hasClients) return;
      final scroll = widget.view.sourceScroll;
      scroll.jumpTo(
        widget.view.sourcePosition.clamp(0.0, scroll.position.maxScrollExtent),
      );
    });
  }

  void _input() {
    final value = widget.view.source.value;
    final previous = _last;
    _last = value;
    if (!widget.view.syncing &&
        (value.text != previous.text ||
            value.composing.isCollapsed != previous.composing.isCollapsed)) {
      widget.onInput(value);
    }
  }

  void _focusChanged() {
    if (!widget.view.sourceFocus.hasFocus) widget.onBlur();
  }

  @override
  void dispose() {
    widget.view.source.removeListener(_input);
    widget.view.sourceFocus.removeListener(_focusChanged);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) =>
      NotificationListener<ScrollNotification>(
        onNotification: (notification) {
          if (notification.depth == 0 &&
              notification.metrics.axis == Axis.vertical) {
            widget.view.sourcePosition = notification.metrics.pixels;
          }
          return false;
        },
        child: DirectoryScrollView(
          controller: widget.view.sourceScroll,
          builder: (controller) => ValueListenableBuilder(
            valueListenable: widget.view.changedLines,
            builder: (context, changed, _) {
              widget.view.source.markedLines = changed;
              return ScrollConfiguration(
                behavior: const _SourceScrollBehavior(),
                child: TextField(
                  key: widget.fieldKey,
                  controller: widget.view.source,
                  focusNode: widget.view.sourceFocus,
                  scrollController: controller,
                  contextMenuBuilder: buildClipboardHistoryMenu,
                  readOnly: widget.readOnly,
                  expands: true,
                  maxLines: null,
                  keyboardType: TextInputType.multiline,
                  textAlignVertical: TextAlignVertical.top,
                  style: codeTextStyle(context),
                  decoration: const InputDecoration(
                    border: InputBorder.none,
                    filled: false,
                  ),
                ),
              );
            },
          ),
        ),
      );
}

class _ParameterFormList extends StatefulWidget {
  const _ParameterFormList({
    super.key,
    required this.view,
    required this.count,
    required this.rowHeight,
    required this.rowBuilder,
  });
  final _ParameterView view;
  final int count;
  final double Function(int) rowHeight;
  final IndexedWidgetBuilder rowBuilder;

  @override
  State<_ParameterFormList> createState() => _ParameterFormListState();
}

class _ParameterFormListState extends State<_ParameterFormList> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !widget.view.formScroll.hasClients) return;
      final scroll = widget.view.formScroll;
      scroll.jumpTo(
        widget.view.formPosition.clamp(0.0, scroll.position.maxScrollExtent),
      );
    });
  }

  @override
  Widget build(BuildContext context) =>
      NotificationListener<ScrollNotification>(
        onNotification: (notification) {
          if (notification.depth == 0 &&
              notification.metrics.axis == Axis.vertical) {
            widget.view.formPosition = notification.metrics.pixels;
          }
          return false;
        },
        child: DirectoryScrollView(
          controller: widget.view.formScroll,
          builder: (controller) => ListView.builder(
            key: const ValueKey('mpv-parameter-form-list'),
            controller: controller,
            itemCount: widget.count,
            itemExtentBuilder: (index, _) => widget.rowHeight(index),
            itemBuilder: widget.rowBuilder,
          ),
        ),
      );
}
