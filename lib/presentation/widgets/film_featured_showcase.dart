import 'transition_content.dart';
import 'dart:math' as math;
import 'dart:async';
import 'dart:ui' show ViewFocusEvent, ViewFocusState;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/physics.dart';
import 'package:flutter/services.dart';

import '../../data/local/film_catalog_store.dart';
import '../../data/models/film_catalog_item.dart';
import '../../data/models/film_collection.dart';
import '../controllers/film_catalog_controller.dart';
import '../localization/app_localizations.dart';
import '../localization/app_text.dart';
import '../theme/app_theme.dart';
import '../controllers/smooth_wheel_scroll_controller.dart';
import 'directory_scroll_view.dart';
import 'adaptive_film_backdrop.dart';
import 'film_artwork.dart';
import 'film_detail_back_button.dart';
import 'film_detail_backdrop.dart';
import 'film_detail_buttons.dart';
import 'film_information_pill.dart';
import 'film_segmented_control.dart';
import 'film_shelf.dart';
import 'film_watch_overlay.dart';
import 'film_text_styles.dart';
import 'sp_icons.dart';
import 'sp_notice.dart';

typedef FilmShowcaseEntry = ({
  Object id,
  FilmWork? work,
  String title,
  String subtitle,
  String? tooltip,
  bool enabled,
});

class FilmFeaturedShowcase extends StatefulWidget {
  const FilmFeaturedShowcase({
    super.key,
    required this.catalog,
    required this.onOpenWork,
    required this.onPlayWork,
    required this.onOpenCollection,
    required this.onWorkMenu,
    this.onCollectionMenu,
    this.initialSection = 'daily',
    this.works,
  }) : entries = null,
       initialWork = null,
       initialBackdrop = null,
       toolbar = null,
       emptyContent = null,
       loading = false,
       reorderGroup = null,
       onReorder = null,
       onReorderingChanged = null;

  const FilmFeaturedShowcase.ordered({
    super.key,
    required this.catalog,
    required this.onOpenWork,
    required this.onPlayWork,
    required this.onWorkMenu,
    required List<FilmShowcaseEntry> this.entries,
    required FilmWork this.initialWork,
    this.initialBackdrop,
    this.loading = false,
    this.toolbar,
    this.emptyContent,
    this.reorderGroup,
    this.onReorder,
    this.onReorderingChanged,
  }) : initialSection = 'daily',
       works = null,
       onOpenCollection = null,
       onCollectionMenu = null;

  final FilmCatalogController catalog;
  final String initialSection;
  final List<FilmWork>? works;
  final List<FilmShowcaseEntry>? entries;
  final FilmWork? initialWork;
  final FilmBackdropSnapshot? initialBackdrop;
  final Widget? toolbar, emptyContent;
  final bool loading;
  final String? reorderGroup;
  final ReorderCallback? onReorder;
  final ValueChanged<bool>? onReorderingChanged;
  final ValueChanged<FilmWork> onOpenWork, onPlayWork;
  final ValueChanged<FilmCollection>? onOpenCollection;
  final void Function(FilmWork, Offset) onWorkMenu;
  final void Function(FilmCollection, Offset)? onCollectionMenu;

  /// 极轻微的暗色文字阴影：亮背景上勾出字形边缘，暗背景上几乎不可见。
  static const textShadows = FilmTextStyles.shadows;

  @override
  State<FilmFeaturedShowcase> createState() => _FilmFeaturedShowcaseState();
}

class _FilmFeaturedShowcaseState extends State<FilmFeaturedShowcase>
    with StreamPathTransitionState, WidgetsBindingObserver {
  late String _section;
  Object? _dailyId;
  String? _collectionId;
  final _scroll = SmoothWheelScrollController();
  final _railScroll = SmoothWheelScrollController();
  final _railFocus = FocusNode();
  final _reorderRail = GlobalKey<ReorderableListState>();
  final _cardKeys = <Object, GlobalKey>{};
  final _dragging = ValueNotifier(false);
  List<FilmShowcaseEntry>? _dragEntries;
  bool _proxyBuilt = false, _dragInvalidated = false, _logoDirty = false;
  (Size, double, TextScaler, ThemeData, Locale?, bool)? _dragGeometry;
  int? _dragPointer, _draggedIndex;
  VelocityTracker? _dragVelocity;
  double _pointerX = 0, _builtPointerX = 0;
  Animation<double>? _proxyClock;
  _ShowcaseDropMotion? _dropMotion;
  (FilmCatalogController, String)? _backgroundSelection;
  ({int workId, String? path, String? poster})? _collectionBackdrop;
  ({int workId, String? path, String? poster})? _visibleBackdrop;
  bool _collectionBackdropLoading = false;
  int _backgroundGeneration = 0;
  bool _backdropReady = false;
  (FilmCatalogController, int)? _logoSelection;
  Future<String?>? _logoOverride;

  Color _foreground(BuildContext context) =>
      Theme.of(context).brightness == Brightness.dark
      ? AppTheme.darkTitleColor
      : _backdropReady && _visibleBackdrop?.path != null
      ? Colors.white
      : Theme.of(context).colorScheme.onSurface;

  List<FilmWork> get _works =>
      widget.works ?? widget.catalog.sectionWorks['daily'] ?? [];
  List<FilmCollection> get _collections => widget.catalog.collections;
  List<String> get _sections => widget.works != null || widget.entries != null
      ? ['daily']
      : _homeSections;
  List<String> get _homeSections => widget.catalog.homeSections
      .where((s) => s.enabled && (s.id == 'daily' || s.id == 'collections'))
      .map((s) => s.id)
      .toList();
  bool get _daily => _section == 'daily';
  List<FilmShowcaseEntry>? get _entries => _dragEntries ?? widget.entries;
  int get _count =>
      _daily ? _entries?.length ?? _works.length : _collections.length;
  int get _index {
    final index = _daily
        ? _entries?.indexWhere((entry) => entry.id == _dailyId) ??
              _works.indexWhere((work) => work.id == _dailyId)
        : _collections.indexWhere((c) => c.id == _collectionId);
    return math.max(0, index);
  }

  FilmShowcaseEntry? _entryAt(int index) => _entries?[index];
  FilmWork? _workAt(int index) =>
      widget.entries == null ? _works[index] : _entryAt(index)?.work;

  @override
  void initState() {
    super.initState();
    if (widget.entries != null) WidgetsBinding.instance.addObserver(this);
    _section = widget.initialSection;
    _dailyId = widget.initialWork?.identity;
    widget.catalog.store.addListener(_invalidateLogo);
  }

  @override
  void didUpdateWidget(FilmFeaturedShowcase oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_dragging.value) {
      final before = _dragEntries!.map((entry) => entry.id).toList();
      final after = widget.entries?.map((entry) => entry.id).toList();
      if (!listEquals(before, after) ||
          oldWidget.reorderGroup != widget.reorderGroup ||
          widget.onReorder == null ||
          widget.loading) {
        _invalidateDrag();
      }
    } else if (widget.entries case final entries?) {
      final ids = entries.map((entry) => entry.id).toSet();
      _cardKeys.removeWhere((id, _) => !ids.contains(id));
    }
    if (oldWidget.catalog != widget.catalog) {
      oldWidget.catalog.store.removeListener(_invalidateLogo);
      widget.catalog.store.addListener(_invalidateLogo);
      _logoSelection = null;
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_dragging.value &&
        (StreamPathTransitionScope.of(context) ||
            ModalRoute.of(context)?.isCurrent == false)) {
      _invalidateDrag();
    }
  }

  @override
  void didChangeViewFocus(ViewFocusEvent event) {
    if (_dragging.value &&
        event.viewId == View.of(context).viewId &&
        event.state == ViewFocusState.unfocused) {
      _cancelDrag();
    }
  }

  void _trackDragStart(PointerDownEvent event) {
    if (_dragging.value || event.buttons != kPrimaryMouseButton) return;
    _dragPointer = event.pointer;
    _dragVelocity = VelocityTracker.withKind(event.kind);
    _trackDragPosition(event);
  }

  void _trackDragPosition(PointerEvent event) {
    if (_dragPointer != event.pointer) return;
    _pointerX = event.position.dx;
    _dragVelocity!.addPosition(event.timeStamp, event.position);
  }

  void _settleDrag(int insertionIndex, double extent, double side) {
    final phase = _proxyClock?.value ?? 0;
    if (phase == 0 || MediaQuery.disableAnimationsOf(context)) return;
    final from = _draggedIndex!;
    final content = _cardKeys[_entryAt(from)!.id]?.currentContext
        ?.findRenderObject();
    final viewport = _reorderRail.currentContext?.findRenderObject();
    if (content is! RenderBox || viewport is! RenderBox) return;
    // 原生结束回调的索引仍含正在拖动的条目。
    final slot = insertionIndex > from ? insertionIndex - 1 : insertionIndex;
    final leading = side + 8 + slot * extent - _railScroll.offset;
    final origin = viewport.localToGlobal(Offset.zero).dx;
    final target = _railScroll.position.axisDirection == AxisDirection.left
        ? origin + viewport.size.width - leading - content.size.width
        : origin + leading;
    final release =
        content.localToGlobal(Offset.zero).dx + _pointerX - _builtPointerX;
    _dropMotion = _ShowcaseDropMotion(
      phase: phase,
      distance: release - target,
      velocity: _dragVelocity?.getVelocity().pixelsPerSecond.dx ?? 0,
    );
  }

  void _beginDrag(int index) {
    _railScroll.stopWheelScroll();
    _railFocus.requestFocus();
    final entries = _dragEntries = widget.entries!;
    _draggedIndex = index;
    _proxyBuilt = false;
    _proxyClock = null;
    _dropMotion = null;
    _dragInvalidated = false;
    _dragging.value = true;
    widget.onReorderingChanged?.call(true);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_dragEntries == entries && !_proxyBuilt) _finishDrag();
    });
  }

  void _invalidateDrag() {
    if (_dragInvalidated) return;
    _dragInvalidated = true;
    final entries = _dragEntries;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _dragEntries == entries) _cancelDrag();
    });
  }

  void _cancelDrag() {
    if (!_dragging.value) return;
    _dragInvalidated = true;
    _reorderRail.currentState?.cancelReorder();
    _finishDrag();
  }

  void _finishDrag() {
    if (!mounted || !_dragging.value) return;
    setState(() {
      _dragEntries = null;
      if (_logoDirty) {
        _logoDirty = false;
        _logoSelection = null;
      }
    });
    _dragPointer = null;
    _draggedIndex = null;
    _dragVelocity = null;
    _proxyClock = null;
    _dropMotion = null;
    _dragging.value = false;
    widget.onReorderingChanged?.call(false);
  }

  Widget _dragProxy(Widget child, int _, Animation<double> animation) {
    _proxyBuilt = true;
    _proxyClock = animation;
    _builtPointerX = _pointerX;
    final entries = _dragEntries;
    return _ShowcaseDragProxy(
      onRemoved: () {
        if (mounted && _dragEntries == entries) _finishDrag();
      },
      child: IgnorePointer(
        child: AnimatedBuilder(
          animation: animation,
          child: Material(type: MaterialType.transparency, child: child),
          builder: (context, child) {
            if (MediaQuery.disableAnimationsOf(context)) return child!;
            final lift = math.min(
              48.0,
              MediaQuery.textScalerOf(context).scale(32),
            );
            final clock = animation.value;
            return Transform.translate(
              offset:
                  _dropMotion?.offset(clock, lift) ??
                  Offset(0, -lift * _ShowcaseDropMotion.pickUp(clock)),
              child: child,
            );
          },
        ),
      ),
    );
  }

  void _invalidateLogo() {
    if (_dragging.value) {
      _logoDirty = true;
      return;
    }
    setState(() => _logoSelection = null);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    widget.catalog.store.removeListener(_invalidateLogo);
    _dragging.dispose();
    _scroll.dispose();
    _railScroll.dispose();
    _railFocus.dispose();
    super.dispose();
  }

  void _scheduleCollectionBackdrop(FilmCollection? collection) {
    final selection = collection == null
        ? null
        : (widget.catalog, collection.id);
    if (_backgroundSelection == selection) return;
    _backgroundSelection = selection;
    _collectionBackdrop = null;
    _collectionBackdropLoading = collection != null;
    final generation = ++_backgroundGeneration;
    if (collection != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && generation == _backgroundGeneration) {
          unawaited(
            _loadCollectionBackdrop(widget.catalog, collection.id, generation),
          );
        }
      });
    }
  }

  Future<void> _loadCollectionBackdrop(
    FilmCatalogController catalog,
    String collectionId,
    int generation,
  ) async {
    final ok = await catalog.run(() async {
      final backdrop = await catalog.collectionBackdrop(collectionId);
      if (mounted && generation == _backgroundGeneration) {
        setState(() {
          _collectionBackdrop = backdrop;
          _collectionBackdropLoading = false;
        });
      }
    }, clearError: false);
    if (!ok && mounted && generation == _backgroundGeneration) {
      ScaffoldMessenger.of(context).showSnackBar(
        SPNotice(content: AppText(filmCatalogErrorText(catalog.error!))),
      );
    }
  }

  void _select(int index, double itemWidth) {
    if (_count == 0 || _dragging.value) return;
    setState(() {
      if (_daily) {
        _dailyId = _entryAt(index)?.id ?? _works[index].id;
      } else {
        _collectionId = _collections[index].id;
      }
    });
    if (_railScroll.hasClients) {
      final position = _railScroll.position;
      final start = index * (itemWidth + 16);
      final end = start + itemWidth + 8;
      final target = start < position.pixels
          ? start
          : end > position.pixels + position.viewportDimension
          ? end - position.viewportDimension
          : position.pixels;
      _railScroll.animateTo(
        target.clamp(0.0, position.maxScrollExtent),
        duration: const Duration(milliseconds: 180),
        curve: Curves.easeOut,
      );
    }
  }

  KeyEventResult _key(KeyEvent event, double itemWidth) {
    if (event is KeyUpEvent || _count == 0) return KeyEventResult.ignored;
    if (_dragging.value) {
      if (event.logicalKey == LogicalKeyboardKey.escape) _cancelDrag();
      return KeyEventResult.handled;
    }
    if (HardwareKeyboard.instance.isAltPressed && widget.onReorder != null) {
      final offset = switch (event.logicalKey) {
        LogicalKeyboardKey.arrowLeft => -1,
        LogicalKeyboardKey.arrowRight => 1,
        _ => 0,
      };
      if (offset != 0) {
        final to = _index + offset;
        if (to >= 0 && to < _count) widget.onReorder!(_index, to);
        return KeyEventResult.handled;
      }
    }
    final next = switch (event.logicalKey) {
      LogicalKeyboardKey.arrowLeft => math.max(0, _index - 1),
      LogicalKeyboardKey.arrowRight => math.min(_count - 1, _index + 1),
      LogicalKeyboardKey.home => 0,
      LogicalKeyboardKey.end => _count - 1,
      _ => null,
    };
    if (next == null) return KeyEventResult.ignored;
    _select(next, itemWidth);
    return KeyEventResult.handled;
  }

  @override
  Widget build(BuildContext context) => StreamPathTransitionBuilder(
    listenable: widget.catalog,
    builder: (context) {
      final sections = _sections;
      final topInset = MediaQuery.paddingOf(context).top;
      final backButton = Positioned(
        top: topInset - 10,
        left: 4,
        child: FilmDetailBackButton(scrollController: _scroll),
      );
      if (sections.isEmpty) return Stack(children: [backButton]);
      if (!sections.contains(_section)) _section = sections.first;
      final work = _daily
          ? (_count > 0 ? _workAt(_index) : widget.initialWork)
          : null;
      final collection = !_daily && _count > 0 ? _collections[_index] : null;
      _scheduleCollectionBackdrop(collection);
      if (_daily &&
          (_count > 0 || widget.entries == null || _visibleBackdrop == null)) {
        _visibleBackdrop = work == null
            ? null
            : (
                workId: work.id,
                path: work.backdropPath,
                poster: work.posterPath,
              );
      } else if (!_daily && !_collectionBackdropLoading) {
        _visibleBackdrop = _collectionBackdrop;
      }
      return LayoutBuilder(
        builder: (context, constraints) {
          final narrow = constraints.maxWidth < 640;
          final scale = MediaQuery.textScalerOf(context).scale(14) / 14;
          final compact = constraints.maxHeight < 750;
          final railWidth = constraints.maxWidth - (narrow ? 32 : 48);
          final layout = FilmShelf.adaptiveLayout(
            railWidth - 8,
            widget.works != null
                ? (widget.catalog.sectionWorks['daily'] ?? []).length
                : _count,
          );
          final itemWidth = layout.width;
          final geometry = (
            constraints.biggest,
            MediaQuery.devicePixelRatioOf(context),
            MediaQuery.textScalerOf(context),
            Theme.of(context),
            Localizations.maybeLocaleOf(context),
            MediaQuery.disableAnimationsOf(context),
          );
          if (_dragging.value && _dragGeometry != geometry) _invalidateDrag();
          _dragGeometry = geometry;
          final railPadding = math.max(
            4.0,
            (railWidth - (_count * itemWidth + math.max(0, _count - 1) * 16)) /
                2,
          );

          return Stack(
            children: [
              Positioned.fill(
                child: FilmDetailBackdrop(
                  key: const Key('featured-fullscreen-backdrop'),
                  artworkKey: const Key('featured-backdrop-artwork'),
                  catalog: widget.catalog,
                  workId: _visibleBackdrop?.workId,
                  path: _visibleBackdrop?.path,
                  style: FilmBackdropStyle.showcase,
                  initialFrame: widget.initialBackdrop,
                  onImageReady: () {
                    if (mounted && !_backdropReady) {
                      setState(() => _backdropReady = true);
                    }
                  },
                ),
              ),
              if (!widget.loading) ...[
                Positioned.fill(
                  child: DirectoryScrollView(
                    controller: _scroll,
                    hideScrollbar: true,
                    builder: (controller) => CustomScrollView(
                      controller: controller,
                      slivers: [
                        if (widget.toolbar case final toolbar?)
                          SliverPadding(
                            padding: EdgeInsets.fromLTRB(
                              72,
                              topInset + 12,
                              narrow ? 16 : 24,
                              0,
                            ),
                            sliver: SliverToBoxAdapter(
                              child: Align(
                                alignment: AlignmentDirectional.centerEnd,
                                child: toolbar,
                              ),
                            ),
                          ),
                        SliverPadding(
                          padding: EdgeInsets.fromLTRB(
                            narrow ? 16 : 24,
                            widget.toolbar != null
                                ? 0
                                : topInset +
                                      (_homeSections.length > 1
                                          ? 52 * scale + 12
                                          : 40),
                            narrow ? 16 : 24,
                            0,
                          ),
                          sliver: SliverFillRemaining(
                            hasScrollBody: false,
                            child: _count == 0
                                ? Center(
                                    child:
                                        widget.emptyContent ??
                                        AppText(_daily ? '暂无每日精选' : '暂无合集'),
                                  )
                                : Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.stretch,
                                    children: [
                                      Expanded(
                                        child: _hero(context, narrow, compact),
                                      ),
                                      const SizedBox(height: 12),
                                      Padding(
                                        padding: const EdgeInsets.only(
                                          bottom: 16,
                                        ),
                                        child: _rail(
                                          context,
                                          scale,
                                          layout,
                                          railPadding,
                                        ),
                                      ),
                                    ],
                                  ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                if (sections.length > 1)
                  Positioned(
                    top: topInset + 12,
                    right: narrow ? 16 : 24,
                    child: ConstrainedBox(
                      constraints: BoxConstraints(
                        maxWidth: math.max(0, constraints.maxWidth - 96),
                      ),
                      child: FilmSegmentedControl<String>(
                        segments: [
                          for (final section in sections)
                            ButtonSegment(
                              value: section,
                              label: AppText(
                                section == 'daily' ? '每日精选' : '合集',
                              ),
                            ),
                        ],
                        selected: _section,
                        onSelectionChanged: (selection) {
                          setState(() => _section = selection);
                          if (_railScroll.hasClients) _railScroll.jumpTo(0);
                          WidgetsBinding.instance.addPostFrameCallback((_) {
                            if (mounted) _select(_index, itemWidth);
                          });
                        },
                      ),
                    ),
                  ),
                backButton,
              ],
            ],
          );
        },
      );
    },
  );

  Widget _rail(
    BuildContext context,
    double scale,
    ({double width, double height, int visible}) layout,
    double railPadding,
  ) {
    final coverHeight = layout.width * 1.5;
    final topInset = math.max(
      16.0,
      (AppTheme.posterHoverLift +
              coverHeight * ((AppTheme.posterHoverScale - 1) / 2 + .018) +
              2)
          .ceilToDouble(),
    );
    return Column(
      key: const Key('featured-poster-rail'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Focus(
          focusNode: _railFocus,
          onKeyEvent: (_, event) => _key(event, layout.width),
          child: SizedBox(
            height: math.max(
              layout.height,
              coverHeight + 52 * scale + topInset + 8,
            ),
            child: DirectoryScrollView(
              controller: _railScroll,
              scrollDirection: Axis.horizontal,
              hideScrollbar: true,
              mouseDrag: widget.reorderGroup == null,
              builder: (controller) => widget.reorderGroup != null
                  ? _reorderList(
                      controller,
                      layout.width,
                      railPadding,
                      topInset,
                    )
                  : ListView.separated(
                      key: ValueKey(_section),
                      controller: controller,
                      scrollDirection: Axis.horizontal,
                      padding: EdgeInsets.fromLTRB(
                        railPadding,
                        topInset,
                        railPadding,
                        8,
                      ),
                      itemCount: _count,
                      separatorBuilder: (_, _) => const SizedBox(width: 16),
                      itemBuilder: (_, index) =>
                          _poster(context, index, layout.width),
                    ),
            ),
          ),
        ),
      ],
    );
  }

  Widget _reorderList(
    ScrollController controller,
    double width,
    double padding,
    double topInset,
  ) => ValueListenableBuilder<bool>(
    valueListenable: _dragging,
    builder: (context, dragging, _) {
      const gap = 16.0;
      final side = math.max(0.0, padding - gap / 2);
      return Listener(
        onPointerDown: _trackDragStart,
        onPointerMove: _trackDragPosition,
        onPointerUp: _trackDragPosition,
        child: ReorderableList(
          key: _reorderRail,
          controller: controller,
          scrollDirection: Axis.horizontal,
          physics: dragging ? const NeverScrollableScrollPhysics() : null,
          itemExtent: width + gap,
          padding: EdgeInsets.fromLTRB(side, topInset, side, 8),
          itemCount: _count,
          onReorderStart: _beginDrag,
          onReorderEnd: (slot) => _settleDrag(slot, width + gap, side),
          onReorderItem: (from, to) {
            if (!dragging || !_dragInvalidated) {
              widget.onReorder?.call(from, to);
            }
            // 更新后的可见顺序与原生代理在同一帧交接。
            _finishDrag();
          },
          proxyDecorator: _dragProxy,
          itemBuilder: (context, index) {
            final id = _entryAt(index)!.id;
            return Padding(
              key: ValueKey(id),
              padding: const EdgeInsets.symmetric(horizontal: gap / 2),
              child: _ShowcaseDragStartListener(
                index: index,
                enabled: !dragging && widget.onReorder != null,
                child: _poster(context, index, width),
              ),
            );
          },
        ),
      );
    },
  );

  Widget _hero(BuildContext context, bool narrow, bool compact) {
    final entry = _daily ? _entryAt(_index) : null;
    final work = _daily ? _workAt(_index) : null;
    final collection = _daily ? null : _collections[_index];
    final dark = Theme.of(context).brightness == Brightness.dark;
    final metadataColor = dark ? AppTheme.darkBodyColor : _foreground(context);
    final score = work?.metadata['vote_average'] as num?;
    final titleSize = narrow
        ? 30.0
        : compact
        ? 32.0
        : 40.0;
    final metadata = <Widget>[
      if (score != null && score > 0)
        FilmInformationPill(
          foreground: metadataColor,
          child: Text(
            '★ ${score.toStringAsFixed(1)}',
            style: dark
                ? null
                : TextStyle(
                    fontWeight: AppTheme.fontWeight(context, FontWeight.w700),
                  ),
          ),
        ),
      if (work?.year != null)
        FilmInformationPill(
          foreground: metadataColor,
          child: Text('${work!.year}'),
        ),
      if (work != null)
        FilmInformationPill(
          foreground: metadataColor,
          child: Text(
            context.l10n.text(work.type == FilmMediaType.movie ? '电影' : '剧集'),
          ),
        ),
      if ((work?.metadata['runtime'] as num? ?? 0) > 0)
        FilmInformationPill(
          foreground: metadataColor,
          child: Text(
            context.l10n.format('{minutes} 分钟', {
              'minutes': work!.metadata['runtime'],
            }),
          ),
        ),
      if (work?.metadata['genres'] is List)
        for (final genre in (work!.metadata['genres'] as List).take(3))
          if (genre is String && genre.isNotEmpty)
            FilmInformationPill(foreground: metadataColor, child: Text(genre))
          else if (genre is Map &&
              genre['name'] is String &&
              (genre['name'] as String).isNotEmpty)
            FilmInformationPill(
              foreground: metadataColor,
              child: Text(genre['name'] as String),
            ),
      if (collection != null)
        FilmInformationPill(
          foreground: metadataColor,
          child: Text(
            context.l10n.format('收录 {count} 部作品', {'count': collection.count}),
          ),
        ),
    ];
    final identity = entry?.id ?? work?.id ?? collection!.id;
    final title = Text(
      entry?.title ?? work?.title ?? collection!.name,
      key: ValueKey<Object>(('featured-title', identity)),
      textAlign: TextAlign.center,
      maxLines: 2,
      overflow: TextOverflow.ellipsis,
      style: TextStyle(
        fontSize: titleSize,
        height: 1.2,
        fontWeight: AppTheme.fontWeight(context, FontWeight.w700),
        color: _foreground(context),
        shadows: FilmFeaturedShowcase.textShadows,
      ),
    );
    final logo = work?.metadata['logo_path'] as String?;
    final logoSelection = work == null ? null : (widget.catalog, work.id);
    if (_logoSelection != logoSelection) {
      _logoSelection = logoSelection;
      _logoOverride = work == null
          ? null
          : widget.catalog.store.logoOverride(work.id);
    }
    return Align(
      alignment: Alignment.bottomCenter,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 760),
        child: Padding(
          padding: EdgeInsets.symmetric(
            horizontal: narrow ? 8 : 24,
            vertical: 12,
          ),
          child: Column(
            key: const Key('featured-information'),
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (work != null)
                FutureBuilder<String?>(
                  key: ValueKey(logoSelection),
                  future: _logoOverride,
                  builder: (context, snapshot) {
                    if (snapshot.hasError) {
                      Error.throwWithStackTrace(
                        snapshot.error!,
                        snapshot.stackTrace!,
                      );
                    }
                    if (snapshot.connectionState != ConnectionState.done &&
                        !snapshot.hasData) {
                      if (logo == null || logo.isEmpty) return title;
                      return const SizedBox(width: 420, height: 220);
                    }
                    final path = snapshot.data ?? logo;
                    if (path == null || path.isEmpty) return title;
                    return Center(
                      child: FilmArtwork(
                        key: const Key('featured-logo'),
                        cache: widget.catalog.images,
                        path: path,
                        target: 'original',
                        transparent: true,
                        logoAutoCenter: true,
                        logoGlyphSize:
                            widget.catalog.store.featuredLogoAdaptiveSize
                            ? titleSize * 1.6
                            : null,
                        width: 420,
                        height: 220,
                        placeholder: Center(child: title),
                      ),
                    );
                  },
                )
              else
                title,
              const SizedBox(height: 12),
              Wrap(
                alignment: WrapAlignment.center,
                spacing: 12,
                runSpacing: 8,
                children: [
                  if (work != null || entry != null)
                    FilmDetailPlayButton(
                      buttonKey: const ValueKey('featured-play'),
                      onPressed:
                          work != null &&
                              (entry?.enabled ??
                                  (work.resourceCount > work.missingCount))
                          ? () {
                              if (!_dragging.value) widget.onPlayWork(work);
                            }
                          : null,
                      label: const AppText('播放'),
                    ),
                  FilmDetailActionButton(
                    buttonKey: const ValueKey('featured-open'),
                    icon: const Icon(SPIcons.chevronRight),
                    onPressed: work != null && (entry?.enabled ?? true)
                        ? () {
                            if (!_dragging.value) widget.onOpenWork(work);
                          }
                        : collection != null
                        ? () => widget.onOpenCollection?.call(collection)
                        : null,
                    label: AppText(collection != null ? '查看合集' : '查看详情'),
                  ),
                ],
              ),
              if (metadata.isNotEmpty) ...[
                const SizedBox(height: 12),
                Wrap(
                  alignment: WrapAlignment.center,
                  spacing: 8,
                  runSpacing: 8,
                  children: metadata,
                ),
              ],
              if (work != null && work.overview.isNotEmpty) ...[
                const SizedBox(height: 16),
                Center(
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(
                      maxWidth: FilmTextStyles.overviewMaxWidth,
                    ),
                    child: FilmSpoilerScope(
                      key: ValueKey<Object>(('featured-overview', identity)),
                      child: FilmWatchOverlay(
                        store: widget.catalog.store,
                        workId: work.id,
                        rootId: widget.catalog.rootId,
                        sourceIds: widget.catalog.sourceId == null
                            ? null
                            : {widget.catalog.sourceId!},
                        spoilerSensitive: true,
                        showStatus: false,
                        revealBelow: true,
                        revealCentered: true,
                        child: Text(
                          work.overview,
                          textAlign: TextAlign.center,
                          maxLines: 3,
                          overflow: TextOverflow.ellipsis,
                          style: FilmTextStyles.overview,
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _poster(BuildContext context, int index, double width) {
    final scheme = Theme.of(context).colorScheme;
    final entry = _daily ? _entryAt(index) : null;
    final work = _daily ? _workAt(index) : null;
    final collection = _daily ? null : _collections[index];
    final title = entry?.title ?? work?.title ?? collection!.name;
    final selected = index == _index;
    final titleLabel = Text(
      title,
      maxLines: entry == null ? 2 : 1,
      overflow: TextOverflow.ellipsis,
      style: TextStyle(
        fontSize: 14,
        fontWeight: AppTheme.fontWeight(context, FontWeight.w600),
        color: _foreground(context),
      ),
    );
    final content = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        AnimatedSlide(
          offset: selected ? const Offset(0, -.018) : Offset.zero,
          duration: const Duration(milliseconds: 180),
          curve: Curves.easeOut,
          child: FilmPosterHoverSurface(
            borderRadius: BorderRadius.circular(14),
            // 外圈只留给选中框，细描边贴在封面自身边缘。
            showBorder: false,
            child: AnimatedContainer(
              duration: const Duration(milliseconds: 180),
              padding: const EdgeInsets.all(2),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(14),
                border: Border.all(
                  color: selected ? scheme.primary : Colors.transparent,
                  width: 2,
                ),
              ),
              child: DecoratedBox(
                position: DecorationPosition.foreground,
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(
                    color: Colors.white.withValues(alpha: .135),
                    width: 1.5,
                  ),
                ),
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(12),
                  child: FilmArtwork(
                    cache: widget.catalog.images,
                    path:
                        work?.posterPath ??
                        widget.catalog.collectionCovers[collection?.id],
                    height: width * 1.5 - 8,
                    borderRadius: 12,
                  ),
                ),
              ),
            ),
          ),
        ),
        const SizedBox(height: 8),
        titleLabel,
        if (entry != null)
          Text(
            entry.subtitle,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: Theme.of(context).textTheme.bodySmall,
          ),
      ],
    );
    final reorderable = widget.reorderGroup != null;
    final interaction = Semantics(
      selected: selected,
      button: true,
      label: title,
      child: GestureDetector(
        onSecondaryTapUp: (details) {
          if (_dragging.value) return;
          if (work != null && (entry?.enabled ?? true)) {
            widget.onWorkMenu(work, details.globalPosition);
          } else if (collection != null && !collection.readOnly) {
            widget.onCollectionMenu?.call(collection, details.globalPosition);
          }
        },
        child: InkWell(
          hoverColor: Colors.transparent,
          key: ValueKey<Object>((
            'featured-poster',
            entry?.id ?? work?.id ?? collection!.id,
          )),
          borderRadius: BorderRadius.circular(14),
          onTap: () {
            _railFocus.requestFocus();
            _select(index, width);
          },
          child: RawGestureDetector(
            gestures: {
              SerialTapGestureRecognizer:
                  GestureRecognizerFactoryWithHandlers<
                    SerialTapGestureRecognizer
                  >(
                    () => SerialTapGestureRecognizer(
                      allowedButtonsFilter: (buttons) =>
                          buttons == kPrimaryMouseButton,
                    ),
                    (recognizer) => recognizer.onSerialTapUp = (details) {
                      _railFocus.requestFocus();
                      _select(index, width);
                      if (details.count == 2 && !_dragging.value) {
                        if (work != null && (entry?.enabled ?? true)) {
                          widget.onOpenWork(work);
                        } else if (collection != null) {
                          widget.onOpenCollection?.call(collection);
                        }
                      }
                    },
                  ),
            },
            child: reorderable
                ? KeyedSubtree(
                    key: _cardKeys.putIfAbsent(entry!.id, GlobalKey.new),
                    child: FilmPosterHover(
                      freeze: _dragging,
                      borderRadius: BorderRadius.circular(14),
                      child: content,
                    ),
                  )
                : content,
          ),
        ),
      ),
    );
    final card = SizedBox(
      width: width,
      child: reorderable
          ? interaction
          : FilmPosterHover(
              borderRadius: BorderRadius.circular(14),
              child: interaction,
            ),
    );
    final tooltip = entry?.tooltip;
    return tooltip == null ? card : Tooltip(message: tooltip, child: card);
  }
}

class _ShowcaseDropMotion {
  _ShowcaseDropMotion({
    required this.phase,
    required this.distance,
    required double velocity,
  }) : _horizontal = SpringSimulation(
         _dropSpring,
         distance,
         0,
         velocity.clamp(-1100.0, 1100.0) * phase * .25 / _sampleSeconds,
       ),
       _vertical = SpringSimulation(_dropSpring, -pickUp(phase), 0, 0);

  static const _sampleSeconds = .28;
  static const _dropSpring = SpringDescription(
    mass: 1,
    stiffness: 520,
    damping: 32,
  );
  static final _pickUp = SpringSimulation(
    const SpringDescription(mass: 1, stiffness: 700, damping: 34),
    0,
    1,
    0,
  );

  static double pickUp(double clock) =>
      _pickUp.x(clock * .25) + clock * (1 - _pickUp.x(.25));

  final double phase, distance;
  final SpringSimulation _horizontal, _vertical;

  Offset offset(double clock, double lift) {
    final progress = (1 - clock / phase).clamp(0.0, 1.0);
    final time = progress * _sampleSeconds;
    final tail =
        1 - Curves.easeInOut.transform(((progress - .8) / .2).clamp(0.0, 1.0));
    final travel = _horizontal.x(time);
    final min = math.min(0.0, distance), max = math.max(0.0, distance);
    const rebound = 8.0;
    // 即使跨过多个槽位，回弹也平滑收敛在短距离内。
    final limited = travel < min
        ? min - rebound * (1 - math.exp((travel - min) / rebound))
        : travel > max
        ? max + rebound * (1 - math.exp((max - travel) / rebound))
        : travel;
    // 原生代理仍负责占位和交接，只修正固定缓出造成的绘制偏移。
    final x = limited * tail;
    return Offset(
      x - distance * Curves.easeOut.transform(clock),
      _vertical.x(time) * lift * tail,
    );
  }
}

class _ShowcaseDragStartListener extends ReorderableDragStartListener {
  const _ShowcaseDragStartListener({
    required super.index,
    required super.enabled,
    required super.child,
  });

  @override
  MultiDragGestureRecognizer createRecognizer() =>
      HorizontalMultiDragGestureRecognizer(
        debugOwner: this,
        allowedButtonsFilter: (buttons) => buttons == kPrimaryMouseButton,
      );
}

class _ShowcaseDragProxy extends StatefulWidget {
  const _ShowcaseDragProxy({required this.child, required this.onRemoved});

  final Widget child;
  final VoidCallback onRemoved;

  @override
  State<_ShowcaseDragProxy> createState() => _ShowcaseDragProxyState();
}

class _ShowcaseDragProxyState extends State<_ShowcaseDragProxy> {
  @override
  Widget build(BuildContext context) => widget.child;

  @override
  void dispose() {
    final removed = widget.onRemoved;
    WidgetsBinding.instance.addPostFrameCallback((_) => removed());
    super.dispose();
  }
}
