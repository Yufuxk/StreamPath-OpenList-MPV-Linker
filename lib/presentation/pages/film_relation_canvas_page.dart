import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../../domain/services/film_catalog_image_cache.dart';
import '../../data/models/media_library_item.dart';
import '../controllers/film_catalog_controller.dart';
import '../localization/app_localizations.dart';
import '../localization/app_text.dart';
import '../playback/playback_request_notice.dart';
import '../state/app_state.dart';
import '../theme/app_theme.dart';
import '../theme/glass_tokens.dart';
import '../widgets/directory_scroll_view.dart';
import '../widgets/film_artwork.dart';
import '../widgets/film_detail_buttons.dart';
import '../widgets/film_information_pill.dart';
import '../widgets/film_library_layout.dart';
import '../widgets/film_relation_canvas/canvas_data.dart';
import '../widgets/film_relation_canvas/canvas_layout.dart';
import '../widgets/film_relation_canvas/canvas_pan_controller.dart';
import '../widgets/film_relation_canvas/canvas_world_box.dart';
import '../widgets/film_relation_canvas/relation_painter.dart';
import '../widgets/film_relation_canvas/relation_style.dart';
import '../widgets/film_relation_data.dart';
import '../widgets/film_segmented_control.dart';
import '../widgets/glass_surface.dart';
import '../widgets/sp_controls.dart';
import '../widgets/sp_icons.dart';
import '../widgets/sp_search_field.dart';
import '../widgets/transition_content.dart';
import 'film_detail_page.dart';

const double _panelWidth = 384;
const double _panelMargin = 12;
const double _panelSpace = _panelWidth + _panelMargin * 2;
const Color _dockFill = Color(0xE61A1E25);
const Color _canvasSurface = Color(0xFF0C1117);
const Color _canvasSurfaceTop = Color(0xFF111A24);

const List<Color> _seriesAccents = [
  Color(0xFFE0B06C),
  Color(0xFF59C3BB),
  Color(0xFF8FB4E8),
  Color(0xFFC98A9D),
  Color(0xFF7FB79A),
];

const kPanelScrollPadding = EdgeInsets.fromLTRB(20, 0, 20, 24);

TextStyle panelTitleStyle(BuildContext context) =>
    Theme.of(context).textTheme.titleLarge!.copyWith(
      fontWeight: AppTheme.fontWeight(context, FontWeight.w600),
      letterSpacing: -0.2,
    );

/// 作品脉络页：数据加载、骨架过渡与入口定位；画布交互由 [_RelationCanvasView] 负责。
class FilmRelationCanvasPage extends StatefulWidget {
  const FilmRelationCanvasPage({
    super.key,
    required this.catalog,
    this.initialIdentity,
    this.includeCrossLibraryManual = false,
    this.sidebarInset = 0,
    required this.onOpenItem,
    this.onContinueSelected,
    this.onContinueMenu,
  });

  final FilmCatalogController catalog;
  final String? initialIdentity;
  final bool includeCrossLibraryManual;
  final double sidebarInset;
  final Future<void> Function(MediaLibraryItem) onOpenItem;
  final ValueChanged<MediaLibraryRecord>? onContinueSelected;
  final void Function(MediaLibraryRecord, Offset)? onContinueMenu;

  @override
  State<FilmRelationCanvasPage> createState() => _FilmRelationCanvasPageState();
}

class _FilmRelationCanvasPageState extends State<FilmRelationCanvasPage> {
  CanvasLibrary? _library;
  bool _failed = false;
  bool _started = false;
  Set<String>? _sources;
  Set<String>? _loadedSources;
  Set<String> _crossLibrarySources = const {};
  AppState? _app;
  Timer? _refreshTimer;
  bool _reading = false;
  int _revision = 0;

  /// 首次选中会用到的绘制效果每次启动只需准备一次。
  static bool _panelPrepared = false;
  final _prepareKey = GlobalKey();
  CanvasLibrary? _preparing;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_started) return;
    _started = true;
    _app = context.read<AppState?>();
    _refreshSources();
    if (widget.includeCrossLibraryManual) _app?.addListener(_refreshSources);
    widget.catalog.store.filmRelationChanges.addListener(_scheduleRefresh);
    _load();
  }

  void _refreshSources() {
    final available = activeFilmRelationSources(
      _app,
      mainLibrary: widget.catalog.mainLibrary,
    );
    final id = widget.catalog.sourceId;
    final sources =
        widget.includeCrossLibraryManual && id != null && available != null
        ? available.intersection({id})
        : available;
    final cross = widget.includeCrossLibraryManual
        ? crossLibraryFilmRelationSources(_app, widget.catalog)
        : const <String>{};
    if (setEquals(sources, _sources) &&
        setEquals(cross, _crossLibrarySources)) {
      return;
    }
    _sources = sources;
    _crossLibrarySources = cross;
    if (_library != null || _reading) _scheduleRefresh();
  }

  void _scheduleRefresh() {
    _revision++;
    _refreshTimer?.cancel();
    if (!_reading) {
      _refreshTimer = Timer(const Duration(milliseconds: 32), _load);
    }
  }

  Future<void> _load() async {
    final revision = _revision;
    _reading = true;
    try {
      final current = _library;
      final sources = _sources;
      final cross = _crossLibrarySources;
      final anchor = widget.initialIdentity;
      final library = current == null || !setEquals(sources, _loadedSources)
          ? await CanvasLibrary.load(
              widget.catalog,
              sources: sources,
              anchor: anchor,
              crossLibrarySources: cross,
            )
          : await current.reloadGraph(
              widget.catalog.store,
              sources: sources,
              anchor: anchor,
              crossLibrarySources: cross,
            );
      if (!mounted || revision != _revision || identical(library, current)) {
        return;
      }
      setState(() {
        _schedulePreparation(library);
        _loadedSources = sources;
        _library = library;
        _failed = false;
      });
    } on Exception catch (error) {
      debugPrint('Film relation canvas load failed: ${error.runtimeType}');
      if (mounted && revision == _revision && _library == null) {
        setState(() => _failed = true);
      }
    } finally {
      _reading = false;
      if (mounted && revision != _revision) _scheduleRefresh();
    }
  }

  /// 画布首次出现的同时，在屏幕外绘制一次资料面板与选中封面，让着色器和字形提前
  /// 就绪；否则首次选中时这些准备工作会落在镜头移动的前几帧里。不影响画布显示。
  void _schedulePreparation(CanvasLibrary library) {
    if (_panelPrepared || library.works.isEmpty) return;
    _panelPrepared = true;
    _preparing = library;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final boundary = _prepareKey.currentContext?.findRenderObject();
      if (boundary is RenderRepaintBoundary) {
        unawaited(
          boundary
              .toImage(pixelRatio: MediaQuery.devicePixelRatioOf(context))
              .then((image) => image.dispose()),
        );
      }
      setState(() => _preparing = null);
    });
  }

  Widget _buildPreparation(CanvasLibrary library) {
    // 占位内容只用于触发各类文字与控件的绘制，不会显示给用户。
    final work = CanvasWork(
      source: library.works.first.source,
      id: -1,
      identity: '',
      mediaType: 'movie',
      title: '—',
      originalTitle: '– —',
      year: 2000,
      overview: '—' * 160,
      poster: null,
      backdrop: null,
      vote: 8,
      genres: const ['—', '– —'],
      runtime: 100,
      certification: 'NR',
      countries: const [],
      releaseDate: null,
      director: '—',
      cast: const ['—'],
      collectionId: null,
      resourceCount: 1,
      seasonCount: 0,
    );
    return Positioned(
      left: -4000,
      top: 0,
      width: _panelWidth + CanvasMetrics.columnPitch * 2,
      height: 900,
      child: ExcludeFocus(
        child: ExcludeSemantics(
          child: RepaintBoundary(
            key: _prepareKey,
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                SizedBox(
                  width: _panelWidth,
                  child: Opacity(
                    opacity: .5,
                    child: _panelSurface(
                      child: _PanelView(
                        work: work,
                        library: library,
                        cache: widget.catalog.images,
                        deferArtwork: const AlwaysStoppedAnimation(true),
                        scrollController: null,
                        onClose: () {},
                        onOpenWork: (_) {},
                        onPlay: () {},
                        onOpenDetail: () {},
                      ),
                    ),
                  ),
                ),
                for (final selected in [true, false])
                  Padding(
                    padding: const EdgeInsets.all(28),
                    child: SizedBox(
                      width: CanvasMetrics.posterWidth,
                      child: _CanvasCard(
                        work: work,
                        cache: widget.catalog.images,
                        selection: AlwaysStoppedAnimation(
                          selected ? work.id : -1,
                        ),
                        lit: (_, _) => selected,
                        hovered: selected,
                        freeze: const AlwaysStoppedAnimation(false),
                        deferArtwork: const AlwaysStoppedAnimation(true),
                        onTap: () {},
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  void _retry() {
    setState(() => _failed = false);
    _scheduleRefresh();
  }

  @override
  void dispose() {
    _refreshTimer?.cancel();
    if (widget.includeCrossLibraryManual) _app?.removeListener(_refreshSources);
    widget.catalog.store.filmRelationChanges.removeListener(_scheduleRefresh);
    super.dispose();
  }

  Future<void> _play(CanvasWork work) async {
    showPlaybackRequestNotice(context);
    final catalog = widget.catalog;
    final foreign = work.externalSourceId;
    if (foreign != null && !_crossLibrarySources.contains(foreign)) return;
    final sources = foreign == null ? _sources : {foreign};
    final available = await catalog.store.resources(
      workId: work.source.id,
      enabledOnly: true,
    );
    final visible = available.where(
      (resource) => sources == null || sources.contains(resource.sourceId),
    );
    final scoped = visible.where(
      (resource) => resource.sourceId == catalog.sourceId,
    );
    final resources = scoped.isEmpty ? visible : scoped;
    if (resources.isEmpty) return;
    final primary = resources.firstWhere(
      (resource) => resource.isMovieMain,
      orElse: () => resources.first,
    );
    if (mounted) await widget.onOpenItem(primary.playbackItem);
  }

  Future<void> _openDetail(CanvasWork work) async {
    final origin = widget.catalog;
    final foreign = work.externalSourceId;
    if (foreign != null && !_crossLibrarySources.contains(foreign)) return;
    final externalCatalog = foreign == null ? null : origin.forSource(foreign);
    var catalog = externalCatalog ?? origin;
    if (origin.taskOwner case final owner? when externalCatalog == null) {
      final resources = await origin.store.resources(
        workId: work.source.id,
        sourceId: origin.sourceId,
        mainLibrary: origin.mainLibrary,
        enabledOnly: true,
      );
      // 跨来源作品仍在全局画布上，详情需能读取实际可用的资源。
      if (resources.isEmpty) catalog = owner;
    }
    if (!mounted) {
      externalCatalog?.dispose();
      return;
    }
    final route = MaterialPageRoute<void>(
      builder: (_) => StreamPathTransitionContent(
        shellBuilder: (_) => const StreamPathPageShell(),
        contentBuilder: (_) => FilmDetailPage(
          catalog: catalog,
          workId: work.source.id,
          initialWork: work.source,
          onOpenItem: widget.onOpenItem,
          onContinueSelected: widget.onContinueSelected,
          onContinueMenu: widget.onContinueMenu,
        ),
      ),
    );
    try {
      await Navigator.of(context).push(route);
      await route.completed;
    } finally {
      externalCatalog?.dispose();
    }
  }

  @override
  Widget build(BuildContext context) {
    final library = _library;
    Widget chrome({required Widget body}) => Scaffold(
      backgroundColor: Colors.transparent,
      appBar: FilmSubpageAppBar(
        sidebarInset: widget.sidebarInset,
        title: const AppText('作品脉络'),
      ),
      body: body,
    );
    final content = Scaffold(
      backgroundColor: Colors.transparent,
      body: Stack(
        fit: StackFit.expand,
        children: [
          const _CanvasBackground(),
          if (library != null)
            Positioned.fill(
              child: _RelationCanvasView(
                library: library,
                catalog: widget.catalog,
                initialIdentity: widget.initialIdentity,
                sidebarInset: widget.sidebarInset,
                onOpenWork: _openDetail,
                onPlayWork: _play,
              ),
            ),
          if (library == null && !_failed)
            Positioned.fill(child: chrome(body: const SizedBox.expand())),
          if (_failed)
            Positioned.fill(
              child: chrome(body: _CanvasError(onRetry: _retry)),
            ),
          // 放在最后，移除时不影响前面画布的状态。
          if (_preparing case final preparing?) _buildPreparation(preparing),
        ],
      ),
    );
    return content;
  }
}

/// 画布交互视图，数据就绪后挂载；与骨架层并存以在揭示前完成初始定位。
class _RelationCanvasView extends StatefulWidget {
  const _RelationCanvasView({
    required this.library,
    required this.catalog,
    required this.initialIdentity,
    required this.sidebarInset,
    required this.onOpenWork,
    required this.onPlayWork,
  });

  final CanvasLibrary library;
  final FilmCatalogController catalog;
  final String? initialIdentity;
  final double sidebarInset;
  final ValueChanged<CanvasWork> onOpenWork;
  final ValueChanged<CanvasWork> onPlayWork;

  @override
  State<_RelationCanvasView> createState() => _RelationCanvasViewState();
}

class _RelationCanvasViewState extends State<_RelationCanvasView>
    with TickerProviderStateMixin {
  final _canvasKey = GlobalKey();
  final _searchController = TextEditingController();
  final _panelScroll = ScrollController();
  late final CanvasPanController _pan;
  late final AnimationController _viewTransition;
  late final ValueNotifier<bool> _hoverFreeze;
  final _deferArtwork = ValueNotifier(false);
  bool _awaitingFocus = false;
  bool _panelOpening = false;
  late CanvasLayout _lineage;
  late CanvasLayout _all;

  CanvasView _view = CanvasView.lineage;
  CanvasView? _pendingView;
  bool _viewSwapped = true;
  late CanvasLayout _layout;
  // 选中态下发给当前挂载的卡片。
  final _selection = ValueNotifier<int?>(null);
  int? get _selected => _selection.value;
  int? _lastTapWork;
  DateTime? _lastTapAt;
  String _query = '';
  Set<int> _matched = const {};
  Set<String> _hiddenTypes = const {};
  final Map<CanvasView, Offset> _viewPositions = {};
  Size _viewport = Size.zero;

  @override
  void initState() {
    super.initState();
    _pan = CanvasPanController(vsync: this);
    _hoverFreeze = ValueNotifier<bool>(false);
    _pan.addListener(_onPanChanged);
    _viewTransition = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 220),
      value: 1,
    )..addListener(_onViewTransitionTick);
    _lineage = CanvasLayout.lineage(widget.library);
    _all = CanvasLayout.all(widget.library);
    _layout = _lineage;
    CanvasWork? target;
    final identity = widget.initialIdentity;
    if (identity != null) {
      for (final work in widget.library.works) {
        if (work.identity != identity) continue;
        target = work;
        _selection.value = work.id;
        break;
      }
    }
    if (target == null) {
      // 在首帧前完成初始镜头定位，避免先绘出旧位置再瞬移。
      _pan.jumpTo(_defaultPosition(_lineage));
    } else {
      _awaitingFocus = true;
      _syncArtworkLoading();
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _syncPanBounds();
      if (target != null) _focusWork(target.id);
    });
  }

  @override
  void didUpdateWidget(_RelationCanvasView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.library == widget.library) return;
    final currentView = _layout.view;
    _lineage = CanvasLayout.lineage(widget.library);
    _all = CanvasLayout.all(widget.library);
    _layout = currentView == CanvasView.lineage ? _lineage : _all;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _syncPanBounds();
    });
  }

  @override
  void dispose() {
    _pan.removeListener(_onPanChanged);
    _hoverFreeze.dispose();
    _deferArtwork.dispose();
    _selection.dispose();
    _viewTransition.dispose();
    _pan.dispose();
    _searchController.dispose();
    _panelScroll.dispose();
    super.dispose();
  }

  void _onPanChanged() {
    final frozen = !_pan.isSettled;
    if (_hoverFreeze.value != frozen) _hoverFreeze.value = frozen;
    _syncArtworkLoading();
  }

  void _syncArtworkLoading() {
    _deferArtwork.value = _awaitingFocus || _panelOpening || _pan.isFocusing;
  }

  /// 平移到边界时保留与画布四周一致的空档；内容小于可用区域时居中。
  void _syncPanBounds({bool animateCorrection = false}) {
    if (_viewport.isEmpty) return;
    final content = _layout.contentBounds;
    final (minX, maxX) = _axisBounds(
      _viewport.width,
      content.left,
      content.right,
    );
    final (minY, maxY) = _axisBounds(
      _viewport.height,
      content.top,
      content.bottom,
    );
    final panelMinX =
        _viewport.width - _panelSpace - CanvasMetrics.panMargin - content.right;
    _pan.setBounds(
      min: Offset(
        _selected != null && panelMinX < minX ? panelMinX : minX,
        minY,
      ),
      max: Offset(maxX, maxY),
      animateCorrection: animateCorrection,
    );
  }

  Offset _defaultPosition(CanvasLayout layout) =>
      Offset(0, CanvasMetrics.initialTopInset - layout.contentBounds.top);

  static (double, double) _axisBounds(
    double viewport,
    double leading,
    double trailing,
  ) {
    const margin = CanvasMetrics.panMargin;
    final max = margin - leading;
    final min = viewport - margin - trailing;
    if (min > max) {
      final center = (viewport - (trailing - leading)) / 2 - leading;
      return (center, center);
    }
    return (min, max);
  }

  void _onViewTransitionTick() {
    if (_viewSwapped || _viewTransition.value < .3) return;
    _viewSwapped = true;
    final view = _pendingView;
    if (view == null) return;
    final layout = view == CanvasView.lineage ? _lineage : _all;
    final target = _viewPositions[view] ?? _defaultPosition(layout);
    setState(() {
      _layout = layout;
    });
    _syncPanBounds();
    _pan.jumpTo(target);
    _viewPositions[view] = target;
  }

  void _select(int? id, {bool focus = false}) {
    if (_selected == id) {
      if (focus && id != null) _focusWork(id);
      return;
    }
    _panelOpening = id != null && (_panelOpening || _selected == null);
    _awaitingFocus = id != null && focus;
    _syncArtworkLoading();
    setState(() => _selection.value = id);
    if (id == null) {
      _syncPanBounds(animateCorrection: true);
      return;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_panelScroll.hasClients) _panelScroll.jumpTo(0);
    });
    if (focus) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _selected == id) _focusWork(id);
      });
    }
  }

  void _focusWork(int id) {
    final viewport = _viewport;
    final position = _layout.positions[id];
    if (!viewport.isEmpty && position != null) {
      _syncPanBounds();
      final target = Offset(
        (viewport.width - _panelSpace) / 2,
        viewport.height / 2,
      );
      final center =
          position +
          const Offset(
            CanvasMetrics.posterWidth / 2,
            CanvasMetrics.cardHeight / 2,
          );
      _pan.focusTo(target - center);
    }
    _awaitingFocus = false;
    _syncArtworkLoading();
  }

  void _tapWork(CanvasWork work) {
    final now = DateTime.now();
    final last = _lastTapAt;
    final doubled =
        _lastTapWork == work.id &&
        last != null &&
        now.difference(last) < const Duration(milliseconds: 350);
    _lastTapWork = work.id;
    _lastTapAt = now;
    _select(work.id, focus: true);
    if (doubled) widget.onOpenWork(work);
  }

  void _setView(CanvasView view) {
    if (_view == view || _viewTransition.isAnimating) return;
    _viewPositions[_view] = _pan.position;
    _awaitingFocus = false;
    _panelOpening = false;
    _syncArtworkLoading();
    setState(() {
      _view = view;
      _pendingView = view;
      _viewSwapped = false;
      _selection.value = null;
    });
    _viewTransition.forward(from: 0);
  }

  void _onQueryChanged(String value) {
    final query = value.trim();
    setState(() {
      _query = query;
      _matched = query.isEmpty
          ? const {}
          : {
              for (final work in widget.library.works)
                if (widget.library.matchesQuery(work, query)) work.id,
            };
    });
  }

  void _onSubmitted(String value) {
    _onQueryChanged(value);
    for (final id in _layout.positions.keys) {
      if (_matched.contains(id)) {
        _select(id, focus: true);
        return;
      }
    }
  }

  void _toggleType(String id) {
    setState(() {
      _hiddenTypes = {..._hiddenTypes};
      if (!_hiddenTypes.remove(id)) _hiddenTypes.add(id);
    });
  }

  void _dismiss() {
    if (_query.isNotEmpty) {
      _searchController.clear();
      _onQueryChanged('');
      return;
    }
    if (_selected != null) _select(null);
  }

  bool _lit(CanvasWork work, int? selected) {
    if (_query.isNotEmpty && !_matched.contains(work.id)) return false;
    if (selected == null) return true;
    if (work.id == selected) return true;
    final selectedWork = widget.library.byId[selected];
    if (selectedWork == null) return true;
    if (widget.library
        .relationsOf(selected)
        .any((relation) => relation.other(selected) == work.id)) {
      return true;
    }
    final collection = selectedWork.collectionId;
    return collection != null && work.collectionId == collection;
  }

  void _onPointerSignal(PointerSignalEvent event) {
    if (event is! PointerScrollEvent) return;
    final delta = event.scrollDelta;
    final shift = HardwareKeyboard.instance.isShiftPressed;
    Offset pan;
    if (shift && delta.dx == 0) {
      pan = Offset(-delta.dy, 0);
    } else if (delta.dx != 0) {
      // 平台已把 Shift + 滚轮换算为横向 delta 时直接使用。
      pan = Offset(-delta.dx, shift ? 0 : -delta.dy);
    } else {
      pan = Offset(0, -delta.dy);
    }
    if (pan != Offset.zero) _pan.wheelBy(pan);
  }

  Offset _quantize(Offset offset, double dpr) => Offset(
    (offset.dx * dpr).roundToDouble() / dpr,
    (offset.dy * dpr).roundToDouble() / dpr,
  );

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.transparent,
      appBar: FilmSubpageAppBar(
        sidebarInset: widget.sidebarInset,
        title: _buildHeaderTitle(context),
      ),
      body: _EscapeScope(
        onEscape: _dismiss,
        child: Stack(
          fit: StackFit.expand,
          children: [
            _buildCanvasTransition(context),
            if (_view == CanvasView.lineage) _buildFilterDock(context),
            _buildPanel(context),
          ],
        ),
      ),
    );
  }

  Widget _buildHeaderTitle(BuildContext context) {
    final theme = Theme.of(context);
    final titleStyle =
        theme.appBarTheme.titleTextStyle ?? theme.textTheme.titleLarge;
    final l10n = context.l10n;
    final title = l10n.text('作品脉络');
    final hints = [
      l10n.text('拖动平移'),
      l10n.text('滚轮上下'),
      l10n.text('Shift + 滚轮左右'),
    ];
    final labels = [
      (CanvasView.lineage, l10n.text('脉络')),
      (CanvasView.all, l10n.text('全部影片')),
    ];
    final segments = [
      for (final (value, label) in labels)
        ButtonSegment(value: value, label: Text(label)),
    ];
    final defaults = DefaultTextStyle.of(context).style;
    final scaler = MediaQuery.textScalerOf(context);
    final direction = Directionality.of(context);
    final locale = Localizations.localeOf(context);
    double width(String value, TextStyle? style) => TextPainter.computeWidth(
      text: TextSpan(text: value, style: defaults.merge(style)),
      textDirection: direction,
      textScaler: scaler,
      locale: locale,
      maxLines: 1,
    );
    final titleWidth = width(title, titleStyle).ceilToDouble();
    // 提示底板留白、边框以及两个居中的圆点。
    final hintsWidth =
        30 +
        2 * 19 +
        hints.fold<double>(
          0,
          (sum, hint) => sum + width(hint, theme.textTheme.bodySmall),
        );
    // 紧凑分段等宽，取最宽文字及其按钮留白、分段外框。
    final widestSegment = labels
        .map(
          ((CanvasView, String) segment) => width(
            segment.$2,
            theme.textTheme.labelLarge?.copyWith(
              fontSize: 12,
              fontWeight: AppTheme.fontWeight(
                context,
                segment.$1 == _view ? FontWeight.w600 : FontWeight.w500,
              ),
            ),
          ),
        )
        .reduce(math.max);
    final segmentWidth = math.max(160.0, 8 + 2 * (20 + widestSegment));
    const titleGap = 16.0;
    const helpWidth = 40.0;
    const searchMax = 190.0;
    const searchMin = 120.0;
    // 搜索底板留白与边框 10，分隔线及其两侧边距 17。
    final dockChrome = (segmentWidth + 27).ceilToDouble();
    return LayoutBuilder(
      builder: (context, constraints) {
        final available = constraints.maxWidth;
        final fullHints =
            available >=
            titleWidth + titleGap + dockChrome + searchMax + hintsWidth;
        final endWidth = fullHints ? hintsWidth : helpWidth;
        final contentWidth = available - titleGap - endWidth;
        final searchWidth = (contentWidth - titleWidth - dockChrome)
            .clamp(searchMin, searchMax)
            .toDouble();
        final dockWidth = dockChrome + searchWidth;
        final titleSlot = (contentWidth - dockWidth)
            .clamp(math.min(titleWidth, 52.0), titleWidth)
            .toDouble();
        final viewport = math.max(
          0.0,
          math.min(dockWidth, contentWidth - titleSlot),
        );
        final titleText = Text(
          title,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: titleStyle,
        );
        return Row(
          children: [
            SizedBox(
              width: titleSlot,
              child: titleSlot < titleWidth
                  ? Tooltip(
                      message: title,
                      excludeFromSemantics: true,
                      child: titleText,
                    )
                  : titleText,
            ),
            const SizedBox(width: titleGap),
            SizedBox(
              width: viewport,
              child: DirectoryScrollView(
                scrollDirection: Axis.horizontal,
                hideScrollbar: true,
                builder: (controller) => SingleChildScrollView(
                  controller: controller,
                  scrollDirection: Axis.horizontal,
                  clipBehavior: viewport < dockWidth
                      ? Clip.hardEdge
                      : Clip.none,
                  child: _buildSearchDock(context, searchWidth, segments),
                ),
              ),
            ),
            const Spacer(),
            if (fullHints)
              _buildHintDock(context, hints)
            else
              Tooltip(
                message: hints.join(' · '),
                triggerMode: TooltipTriggerMode.manual,
                child: Builder(
                  builder: (context) => SizedBox.square(
                    dimension: helpWidth,
                    child: IconButton(
                      icon: const Icon(SPIcons.info),
                      onPressed: () => context
                          .findAncestorStateOfType<TooltipState>()!
                          .ensureTooltipVisible(),
                    ),
                  ),
                ),
              ),
          ],
        );
      },
    );
  }

  /// 视图切换沿用主项目的页面过渡节奏：旧内容 30% 时间淡出并左移，
  /// 新内容在不可见时挂载，再用 easeOutCubic 从右侧 30px 淡入。
  Widget _buildCanvasTransition(BuildContext context) {
    final canvas = _buildCanvas(context);
    return AnimatedBuilder(
      animation: _viewTransition,
      child: canvas,
      builder: (context, child) {
        final value = _viewTransition.value;
        final moving = value < 1;
        final double opacity;
        final double offset;
        if (value < .3) {
          final progress = Curves.easeInCubic.transform(
            (value / .3).clamp(0.0, 1.0),
          );
          opacity = 1 - progress;
          offset = -30 * progress;
        } else {
          final progress = Curves.easeOutCubic.transform(
            ((value - .3) / .7).clamp(0.0, 1.0),
          );
          opacity = progress;
          offset = 30 * (1 - progress);
        }
        final direction = _view == CanvasView.all ? 1.0 : -1.0;
        return IgnorePointer(
          ignoring: moving,
          child: Opacity(
            opacity: opacity.clamp(0.0, 1.0),
            child: Transform.translate(
              offset: Offset(offset * direction, 0),
              child: child,
            ),
          ),
        );
      },
    );
  }

  Widget _buildCanvas(BuildContext context) {
    final layout = _layout;
    final theme = Theme.of(context);
    final dpr = MediaQuery.devicePixelRatioOf(context);
    final painter = RelationPainter(
      layout: layout,
      library: widget.library,
      selectedId: _selected,
      hiddenTypes: _hiddenTypes,
      matched: _matched,
      queryActive: _query.isNotEmpty,
      devicePixelRatio: dpr,
    );
    final labelPainter = RelationLabelPainter(
      layout: layout,
      library: widget.library,
      selectedId: _selected,
      hiddenTypes: _hiddenTypes,
      labelStyle: theme.textTheme.bodySmall!,
      surfaceColor: _canvasSurface,
      labels: {
        for (final style in relationStyles)
          style.id: context.l10n.text(style.label),
      },
    );
    return LayoutBuilder(
      builder: (context, constraints) {
        final size = constraints.biggest;
        if (size != _viewport) {
          _viewport = size;
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted) _syncPanBounds();
          });
        }
        return RepaintBoundary(
          key: _canvasKey,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () => _select(null),
            onPanStart: (details) {
              _pan.dragStart(eventTime: details.sourceTimeStamp);
            },
            onPanUpdate: (details) =>
                _pan.dragBy(details.delta, eventTime: details.sourceTimeStamp),
            onPanEnd: (details) {
              _pan.dragEnd(details.velocity.pixelsPerSecond);
            },
            onPanCancel: () {
              _pan.cancelDrag();
            },
            child: Listener(
              behavior: HitTestBehavior.opaque,
              onPointerSignal: _onPointerSignal,
              child: ClipRect(
                child: ListenableBuilder(
                  listenable: _pan,
                  builder: (context, child) {
                    final renderOffset = _pan.isSettled
                        ? _quantize(_pan.position, dpr)
                        : _pan.position;
                    return Transform(
                      transform: Matrix4.translationValues(
                        renderOffset.dx,
                        renderOffset.dy,
                        0,
                      ),
                      filterQuality: FilterQuality.high,
                      child: CanvasWorldBox(
                        worldSize: layout.worldSize,
                        // 在高质量平移采样前限制画布范围，边缘留出滤镜采样余量。
                        child: ClipRect(
                          clipper: _WorldClip(
                            (-renderOffset & size).inflate(4),
                          ),
                          child: child,
                        ),
                      ),
                    );
                  },
                  child: RepaintBoundary(
                    child: SizedBox(
                      width: layout.worldSize.width,
                      height: layout.worldSize.height,
                      child: Stack(
                        clipBehavior: Clip.none,
                        children: [
                          // 连线与封面分层：封面加载、淡入和悬停动画每帧都会
                          // 重绘所在层，不应连带重绘全部连线。
                          Positioned.fill(
                            child: RepaintBoundary(
                              child: CustomPaint(painter: painter),
                            ),
                          ),
                          ..._buildHeaders(context),
                          Positioned.fill(child: _buildCards(layout, size)),
                          Positioned.fill(
                            child: IgnorePointer(
                              child: CustomPaint(painter: labelPainter),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }

  List<Widget> _buildHeaders(BuildContext context) {
    final widgets = <Widget>[];
    for (var i = 0; i < _layout.series.length; i++) {
      final block = _layout.series[i];
      final years =
          block.works.map((work) => work.year).whereType<int>().toList()
            ..sort();
      final range = years.isEmpty
          ? ''
          : years.first == years.last
          ? '${years.first}'
          : '${years.first}—${years.last}';
      widgets.add(
        Positioned(
          left: CanvasMetrics.labelInset,
          top: block.top - 2,
          width: CanvasMetrics.labelWidth - CanvasMetrics.labelInset - 28,
          child: _SectionHeader(
            title: block.collection.name,
            meta: [
              context.l10n.format('{count} 部作品', {'count': block.works.length}),
              if (range.isNotEmpty) range,
            ].join(' · '),
            accent: _seriesAccents[i % _seriesAccents.length],
          ),
        ),
      );
    }
    for (final block in _layout.grids) {
      final allView = _layout.view == CanvasView.all;
      widgets.add(
        Positioned(
          left: allView ? block.left : CanvasMetrics.labelInset,
          top: block.headerTop - 2,
          width: allView
              ? 480
              : CanvasMetrics.labelWidth - CanvasMetrics.labelInset - 28,
          child: _SectionHeader(
            title: allView
                ? context.l10n.text('全部影片')
                : block.title == '独立关联作品'
                ? context.l10n.text('独立关联作品')
                : context.l10n.text('尚未关联'),
            meta: allView
                ? context.l10n.format('{count} 部作品', {
                    'count': block.works.length,
                  })
                : block.title == '独立关联作品'
                ? context.l10n.format('{count} 部 · 与系列或其他作品存在直接关联', {
                    'count': block.works.length,
                  })
                : context.l10n.format('{count} 部 · 暂未建立作品关系', {
                    'count': block.works.length,
                  }),
            accent: null,
          ),
        ),
      );
    }
    return widgets;
  }

  Widget _buildCards(CanvasLayout layout, Size viewport) {
    Rect? mountedWindow;
    Widget? mountedCards;
    final cards = <int, Positioned>{};

    Positioned createCard(int id) {
      final work = widget.library.byId[id]!;
      final position = layout.positions[id]!;
      return Positioned(
        key: ValueKey(id),
        left: position.dx,
        top: position.dy,
        width: CanvasMetrics.posterWidth,
        child: _CanvasCard(
          work: work,
          cache: widget.catalog.images,
          selection: _selection,
          lit: _lit,
          freeze: _hoverFreeze,
          deferArtwork: _deferArtwork,
          onTap: () => _tapWork(work),
        ),
      );
    }

    return ListenableBuilder(
      listenable: _pan,
      builder: (context, _) {
        // 给悬停放大、投影和下一小段平移留出空间。
        final visible = ((-_pan.position) & viewport).inflate(36);
        const step = CanvasMetrics.columnPitch / 2;
        final window = Rect.fromLTRB(
          (visible.left / step).floor() * step,
          (visible.top / step).floor() * step,
          (visible.right / step).ceil() * step,
          (visible.bottom / step).ceil() * step,
        );
        if (window == mountedWindow) return mountedCards!;
        mountedWindow = window;
        final ids = layout.workIdsIn(window).toSet();
        if (_selected case final id? when layout.positions.containsKey(id)) {
          // 保留选中封面的悬停状态，镜头移出视口再返回时继续使用。
          ids.add(id);
        }
        // 跨过缓冲区边界时，仅为新进入的作品构建卡片。
        if (mountedCards != null &&
            cards.length == ids.length &&
            ids.every(cards.containsKey)) {
          return mountedCards!;
        }
        cards.removeWhere((id, _) => !ids.contains(id));
        return mountedCards = Stack(
          clipBehavior: Clip.none,
          children: [
            for (final id in ids) cards.putIfAbsent(id, () => createCard(id)),
          ],
        );
      },
    );
  }

  Widget _buildSearchDock(
    BuildContext context,
    double searchWidth,
    List<ButtonSegment<CanvasView>> segments,
  ) {
    final theme = Theme.of(context);
    return GlassSurface(
      level: GlassSurfaceLevel.floating,
      borderRadius: BorderRadius.circular(12),
      blur: false,
      color: _dockFill,
      padding: const EdgeInsets.all(4),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          SizedBox(
            width: searchWidth,
            height: 34,
            child: Padding(
              padding: const EdgeInsets.only(left: 6),
              child: SPSearchField(
                controller: _searchController,
                hintText: context.l10n.text('搜索片名或导演'),
                borderless: true,
                onChanged: _onQueryChanged,
                onSearch: _onSubmitted,
              ),
            ),
          ),
          Container(
            width: 1,
            height: 20,
            margin: const EdgeInsets.symmetric(horizontal: 8),
            color: theme.glass.dividerColor,
          ),
          FilmSegmentedControl<CanvasView>(
            compact: true,
            blur: false,
            segments: segments,
            selected: _view,
            onSelectionChanged: _setView,
          ),
        ],
      ),
    );
  }

  Widget _buildFilterDock(BuildContext context) {
    final theme = Theme.of(context);
    final styles = relationStylesInUse(
      widget.library.relations.map(
        (relation) => relation.typeFrom(_selected).name,
      ),
    );
    final visible = _selected != null;
    return Positioned(
      left: 16,
      bottom: 16,
      child: IgnorePointer(
        ignoring: !visible,
        child: AnimatedOpacity(
          opacity: visible ? 1 : 0,
          duration: const Duration(milliseconds: 160),
          curve: Curves.easeOut,
          child: GlassSurface(
            level: GlassSurfaceLevel.floating,
            borderRadius: BorderRadius.circular(16),
            blur: false,
            color: _dockFill,
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Padding(
                  padding: const EdgeInsets.only(right: 8, left: 4),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        SPIcons.link,
                        size: 14,
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                      const SizedBox(width: 6),
                      Text(
                        context.l10n.text('关系'),
                        style: theme.textTheme.labelSmall,
                      ),
                    ],
                  ),
                ),
                for (final style in styles)
                  _LegendEntry(
                    style: style,
                    active: !_hiddenTypes.contains(style.id),
                    onTap: () => _toggleType(style.id),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildHintDock(BuildContext context, List<String> hints) {
    final theme = Theme.of(context);
    final style = theme.textTheme.bodySmall;
    Widget hint(String text) => Text(text, style: style);
    Widget dot() => Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8),
      child: Container(
        width: 3,
        height: 3,
        decoration: BoxDecoration(
          color: theme.colorScheme.onSurfaceVariant.withValues(alpha: .5),
          shape: BoxShape.circle,
        ),
      ),
    );
    return GlassSurface(
      level: GlassSurfaceLevel.floating,
      borderRadius: BorderRadius.circular(12),
      blur: false,
      color: _dockFill,
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          for (var index = 0; index < hints.length; index++) ...[
            if (index != 0) dot(),
            hint(hints[index]),
          ],
        ],
      ),
    );
  }

  Widget _buildPanel(BuildContext context) {
    final work = _selected == null ? null : widget.library.byId[_selected];
    final visible = work != null;
    return Positioned(
      right: _panelMargin,
      top: _panelMargin,
      bottom: _panelMargin,
      width: _panelWidth,
      child: IgnorePointer(
        ignoring: !visible,
        child: AnimatedSlide(
          offset: visible ? Offset.zero : const Offset(1.08, 0),
          duration: const Duration(milliseconds: 300),
          curve: Curves.easeOutCubic,
          onEnd: () {
            _panelOpening = false;
            _syncArtworkLoading();
          },
          child: AnimatedOpacity(
            opacity: visible ? 1 : 0,
            duration: const Duration(milliseconds: 220),
            curve: Curves.easeOut,
            child: _panelSurface(
              child: work == null
                  ? const SizedBox.expand()
                  : _PanelView(
                      work: work,
                      library: widget.library,
                      cache: widget.catalog.images,
                      deferArtwork: _deferArtwork,
                      scrollController: _panelScroll,
                      onClose: () => _select(null),
                      onOpenWork: (target) => _select(target.id, focus: true),
                      onPlay: () => widget.onPlayWork(work),
                      onOpenDetail: () => widget.onOpenWork(work),
                    ),
            ),
          ),
        ),
      ),
    );
  }
}

Widget _panelSurface({required Widget child}) => GlassSurface(
  level: GlassSurfaceLevel.floating,
  borderRadius: BorderRadius.circular(16),
  blur: true,
  blurSigma: 16,
  clipBehavior: Clip.antiAlias,
  child: child,
);

class _WorldClip extends CustomClipper<Rect> {
  const _WorldClip(this.bounds);

  final Rect bounds;

  @override
  Rect getClip(Size size) => bounds;

  @override
  bool shouldReclip(_WorldClip oldClipper) => oldClipper.bounds != bounds;
}

class _CanvasBackground extends StatelessWidget {
  const _CanvasBackground();

  @override
  Widget build(BuildContext context) => const DecoratedBox(
    decoration: BoxDecoration(
      gradient: LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: [_canvasSurfaceTop, _canvasSurface, Color(0xFF080B10)],
        stops: [0, .45, 1],
      ),
    ),
    child: SizedBox.expand(),
  );
}

class _CanvasError extends StatelessWidget {
  const _CanvasError({required this.onRetry});

  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) => Center(
    child: Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          context.l10n.text('无法读取作品关联'),
          style: Theme.of(context).textTheme.bodyMedium,
        ),
        const SizedBox(height: 12),
        SPButton(label: const AppText('重试'), onPressed: onRetry),
      ],
    ),
  );
}

class _EscapeScope extends StatelessWidget {
  const _EscapeScope({required this.onEscape, required this.child});

  final VoidCallback onEscape;
  final Widget child;

  @override
  Widget build(BuildContext context) => Shortcuts(
    shortcuts: const {
      SingleActivator(LogicalKeyboardKey.escape): _EscapeIntent(),
    },
    child: Actions(
      actions: {
        _EscapeIntent: CallbackAction<_EscapeIntent>(
          onInvoke: (_) {
            onEscape();
            return null;
          },
        ),
      },
      child: Focus(autofocus: true, child: child),
    ),
  );
}

class _EscapeIntent extends Intent {
  const _EscapeIntent();
}

class _SectionHeader extends StatelessWidget {
  const _SectionHeader({
    required this.title,
    required this.meta,
    required this.accent,
  });

  final String title;
  final String meta;
  final Color? accent;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (accent != null)
              Padding(
                padding: const EdgeInsets.only(top: 4, right: 10),
                child: Container(
                  width: 3,
                  height: 20,
                  decoration: BoxDecoration(
                    color: accent,
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
              ),
            Expanded(
              child: Text(
                title,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.titleLarge?.copyWith(
                  fontSize: 21,
                  height: 1.35,
                  fontWeight: AppTheme.fontWeight(context, FontWeight.w600),
                  letterSpacing: -0.2,
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 6),
        Padding(
          padding: EdgeInsets.only(left: accent != null ? 13 : 0),
          child: Text(meta, style: theme.textTheme.bodySmall),
        ),
      ],
    );
  }
}

class _CanvasCard extends StatelessWidget {
  const _CanvasCard({
    required this.work,
    required this.cache,
    required this.selection,
    required this.lit,
    required this.deferArtwork,
    required this.onTap,
    required this.freeze,
    this.hovered,
  });

  final CanvasWork work;
  final FilmCatalogImageCache cache;

  /// 当前选中作品；封面和文字各自更新选中样式。
  final ValueListenable<int?> selection;
  final bool Function(CanvasWork work, int? selected) lit;
  final VoidCallback onTap;
  final ValueListenable<bool> freeze;
  final ValueListenable<bool> deferArtwork;

  /// 固定悬停状态；为空时跟随鼠标。
  final bool? hovered;

  static String _caption(BuildContext context, CanvasWork work) {
    final pieces = <String>[];
    if (work.year != null) pieces.add('${work.year}');
    if (work.isSeries) {
      pieces.add(
        work.seasonCount > 0
            ? context.l10n.format('{count}季', {'count': work.seasonCount})
            : context.l10n.text('剧集'),
      );
    } else {
      pieces.add(
        work.resourceCount > 0
            ? context.l10n.format('{count}项内容', {'count': work.resourceCount})
            : context.l10n.text('电影'),
      );
    }
    return pieces.join(' · ');
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final baseTitle = theme.textTheme.titleSmall?.copyWith(
      fontWeight: AppTheme.fontWeight(context, FontWeight.w500),
    );
    final baseCaption = theme.textTheme.bodySmall;
    final caption = _caption(context, work);
    const radius = BorderRadius.all(Radius.circular(12));
    final card = InkWell(
      onTap: onTap,
      hoverColor: Colors.transparent,
      borderRadius: radius,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          FilmPosterHoverSurface(
            borderRadius: radius,
            overlay: _buildOverlay(radius),
            child: _CanvasArtwork(
              cache: cache,
              deferArtwork: deferArtwork,
              path: work.poster,
              target: 'w342',
              width: CanvasMetrics.posterWidth,
              height: CanvasMetrics.posterHeight,
              showCachedImmediately: true,
            ),
          ),
          const SizedBox(height: 8),
          // 标题最多两行 40px，年份紧随其后；文字区总高不变，卡片命中区与坐标保持原样。
          ConstrainedBox(
            constraints: BoxConstraints(
              minHeight:
                  40 + MediaQuery.textScalerOf(context).scale(12) * 4 / 3,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                ValueListenableBuilder<int?>(
                  valueListenable: selection,
                  builder: (context, selectedId, _) => ConstrainedBox(
                    constraints: const BoxConstraints(maxHeight: 40),
                    child: Text(
                      work.title,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: lit(work, selectedId)
                          ? baseTitle
                          : baseTitle?.copyWith(
                              color: baseTitle.color?.withValues(alpha: .28),
                            ),
                    ),
                  ),
                ),
                ValueListenableBuilder<int?>(
                  valueListenable: selection,
                  builder: (context, selectedId, _) => Text(
                    caption,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: lit(work, selectedId)
                        ? baseCaption
                        : baseCaption?.copyWith(
                            color: baseCaption.color?.withValues(alpha: .28),
                          ),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
    // 选中时锁定悬停态，鼠标移出后仍保持放大与投影。
    return ValueListenableBuilder<int?>(
      valueListenable: selection,
      builder: (context, selectedId, child) => FilmPosterHover(
        hovered: hovered,
        hold: selectedId == work.id,
        freeze: freeze,
        borderRadius: radius,
        child: child!,
      ),
      child: card,
    );
  }

  /// 变暗遮罩与选中描边跟随封面缩放，并覆盖海报表面的边缘描边。
  Widget _buildOverlay(BorderRadius radius) => ValueListenableBuilder<int?>(
    valueListenable: selection,
    builder: (context, selectedId, _) {
      final selected = selectedId == work.id;
      final dimmed = !lit(work, selectedId);
      if (!selected && !dimmed) return const SizedBox.expand();
      return IgnorePointer(
        child: Stack(
          fit: StackFit.expand,
          children: [
            if (dimmed) _CanvasDimMask(borderRadius: radius),
            if (selected)
              DecoratedBox(
                decoration: BoxDecoration(
                  borderRadius: radius,
                  border: Border.all(color: Colors.white, width: 1.5),
                ),
              ),
          ],
        ),
      );
    },
  );
}

class _CanvasArtwork extends StatelessWidget {
  const _CanvasArtwork({
    required this.cache,
    required this.deferArtwork,
    required this.path,
    required this.target,
    required this.width,
    required this.height,
    this.borderRadius = 12,
    this.showCachedImmediately = false,
    this.fallbackPath,
  });

  final FilmCatalogImageCache cache;
  final ValueListenable<bool> deferArtwork;
  final String? path, fallbackPath;
  final String target;
  final double width, height, borderRadius;
  final bool showCachedImmediately;

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<bool>(
    valueListenable: deferArtwork,
    builder: (context, defer, _) => FilmArtwork(
      cache: cache,
      deferColdLoad: defer,
      path: path,
      fallbackPath: fallbackPath,
      target: target,
      width: width,
      height: height,
      borderRadius: borderRadius,
      showCachedImmediately: showCachedImmediately,
    ),
  );
}

/// 变暗遮罩。轮廓向外扩 1px：封面自身与海报表面的 1px 描边都有抗锯齿边缘，
/// 遮罩若与其精确重合，这些半透明像素只会被部分压暗，留下亮线、角部高光与锯齿。
class _CanvasDimMask extends StatelessWidget {
  const _CanvasDimMask({required this.borderRadius});

  final BorderRadius borderRadius;

  @override
  Widget build(BuildContext context) => CustomPaint(
    painter: _CanvasDimMaskPainter(
      borderRadius: borderRadius,
      color: _canvasSurface.withValues(alpha: .78),
    ),
  );
}

class _CanvasDimMaskPainter extends CustomPainter {
  const _CanvasDimMaskPainter({
    required this.borderRadius,
    required this.color,
  });

  final BorderRadius borderRadius;
  final Color color;

  static const double _outset = 1;

  @override
  void paint(Canvas canvas, Size size) => canvas.drawRRect(
    borderRadius.toRRect(Offset.zero & size).inflate(_outset),
    Paint()..color = color,
  );

  @override
  bool shouldRepaint(_CanvasDimMaskPainter oldDelegate) =>
      color != oldDelegate.color || borderRadius != oldDelegate.borderRadius;
}

class _PanelView extends StatelessWidget {
  const _PanelView({
    required this.work,
    required this.library,
    required this.cache,
    required this.deferArtwork,
    required this.scrollController,
    required this.onClose,
    required this.onOpenWork,
    required this.onPlay,
    required this.onOpenDetail,
  });

  final CanvasWork work;
  final CanvasLibrary library;
  final FilmCatalogImageCache cache;
  final ValueListenable<bool> deferArtwork;
  final ScrollController? scrollController;
  final VoidCallback onClose;
  final ValueChanged<CanvasWork> onOpenWork;
  final VoidCallback onPlay;
  final VoidCallback onOpenDetail;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final foreground = theme.colorScheme.onSurface;
    final relations = library.relationsOf(work.id);
    final direct = [
      for (final relation in relations)
        if (library.byId[relation.other(work.id)] case final target?)
          (
            target: target,
            type: relationStyleOf(relation.typeFrom(work.id).name),
          ),
    ];
    final directIds = direct.map((entry) => entry.target.id).toSet();
    final collection = work.collectionId;
    final seriesMates = <CanvasWork>[
      if (collection != null)
        for (final mate in library.membersByCollection[collection] ?? const [])
          if (mate.id != work.id && !directIds.contains(mate.id)) mate,
    ];
    final l10n = context.l10n;
    final externalSource = work.externalSourceId;
    final app = externalSource == null ? null : context.read<AppState?>();
    final sourceName = externalSource == null
        ? null
        : (app?.mediaConnections
                  .where((source) => source.id == externalSource)
                  .firstOrNull
                  ?.name ??
              app?.localRoots
                  .where((source) => source.sourceId == externalSource)
                  .firstOrNull
                  ?.displayName ??
              app?.configStore.current.profiles
                  .where((source) => source.profileId == externalSource)
                  .firstOrNull
                  ?.name ??
              externalSource);
    final meta = <String>[
      ?sourceName,
      if (work.vote != null) '★ ${work.vote!.toStringAsFixed(1)}',
      if (work.year != null) '${work.year}',
      work.isSeries ? l10n.text('剧集') : l10n.text('电影'),
      if (work.isSeries && work.seasonCount > 0)
        l10n.format('{count} 季', {'count': work.seasonCount}),
      if (!work.isSeries && work.runtime != null && work.runtime! > 0)
        l10n.format('{minutes} 分钟', {'minutes': work.runtime}),
      ...work.genres.take(3),
      if (work.certification != null && work.certification!.isNotEmpty)
        work.certification!,
    ];
    final sides = EdgeInsets.only(
      left: kPanelScrollPadding.left,
      right: kPanelScrollPadding.right,
    );
    Widget box(List<Widget> children) => SliverPadding(
      padding: sides,
      sliver: SliverToBoxAdapter(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: children,
        ),
      ),
    );
    Widget rows(
      List<({CanvasWork target, String reason, Color color})> items,
    ) => SliverPadding(
      padding: sides,
      sliver: SliverList.builder(
        itemCount: items.length,
        itemBuilder: (context, index) {
          final item = items[index];
          return _RelationRow(
            key: ValueKey(item.target.id),
            target: item.target,
            cache: cache,
            deferArtwork: deferArtwork,
            reason: item.reason,
            color: item.color,
            onTap: () => onOpenWork(item.target),
          );
        },
      ),
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SizedBox(
          height: 208,
          child: Stack(
            fit: StackFit.expand,
            children: [
              _CanvasArtwork(
                cache: cache,
                deferArtwork: deferArtwork,
                path: work.backdrop ?? work.poster,
                target: work.backdrop != null ? 'w780' : 'w342',
                width: double.infinity,
                height: 208,
                borderRadius: 0,
              ),
              const Positioned(
                left: 0,
                right: 0,
                bottom: 0,
                height: 72,
                child: IgnorePointer(
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      gradient: LinearGradient(
                        begin: Alignment.topCenter,
                        end: Alignment.bottomCenter,
                        colors: [Color(0x00000000), Color(0xB30A0E13)],
                      ),
                    ),
                  ),
                ),
              ),
              Positioned(
                top: 10,
                right: 10,
                child: GlassSurface(
                  level: GlassSurfaceLevel.floating,
                  borderRadius: BorderRadius.circular(999),
                  blur: true,
                  blurSigma: 18,
                  showShadow: false,
                  child: IconButton(
                    tooltip: context.l10n.text('关闭'),
                    onPressed: onClose,
                    iconSize: 16,
                    icon: const Icon(SPIcons.close),
                  ),
                ),
              ),
            ],
          ),
        ),
        Expanded(
          child: DirectoryScrollView(
            controller: scrollController,
            // 关联与同系列列表按需构建；长系列不再随选中一次加载整列图片。
            builder: (controller) => CustomScrollView(
              controller: controller,
              slivers: [
                box([
                  const SizedBox(height: 16),
                  Text(
                    work.title,
                    maxLines: 3,
                    overflow: TextOverflow.ellipsis,
                    style: panelTitleStyle(context),
                  ),
                  if (work.originalTitle != null &&
                      work.originalTitle!.isNotEmpty &&
                      work.originalTitle != work.title) ...[
                    const SizedBox(height: 4),
                    Text(
                      work.originalTitle!,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodySmall,
                    ),
                  ],
                  const SizedBox(height: 14),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      for (final item in meta)
                        FilmInformationPill(
                          foreground: foreground,
                          blur: false,
                          child: Text(item),
                        ),
                    ],
                  ),
                  if (work.director.isNotEmpty) ...[
                    const SizedBox(height: 14),
                    Text(
                      '${context.l10n.text('导演')}  ${work.director}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodySmall,
                    ),
                  ],
                  if (work.cast.isNotEmpty) ...[
                    const SizedBox(height: 4),
                    Text(
                      '${context.l10n.text('主演')}  ${work.cast.take(3).join(' / ')}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodySmall,
                    ),
                  ],
                  if (work.overview.isNotEmpty) ...[
                    const SizedBox(height: 16),
                    Text(
                      work.overview,
                      maxLines: 6,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodyMedium?.copyWith(
                        color: foreground.withValues(alpha: .78),
                        height: 1.7,
                        fontSize: 13.5,
                      ),
                    ),
                  ],
                  const SizedBox(height: 18),
                  Align(
                    alignment: Alignment.centerLeft,
                    child: Wrap(
                      spacing: 10,
                      runSpacing: 8,
                      children: [
                        FilmDetailPlayButton(
                          onPressed: onPlay,
                          label: const AppText('播放'),
                        ),
                        FilmDetailActionButton(
                          blur: false,
                          buttonKey: const ValueKey(
                            'film-relation-canvas-open-detail',
                          ),
                          icon: const Icon(SPIcons.chevronRight),
                          onPressed: onOpenDetail,
                          label: const AppText('查看详情'),
                        ),
                      ],
                    ),
                  ),
                  if (direct.isNotEmpty) ...[
                    const SizedBox(height: 22),
                    Text(
                      context.l10n.text('直接关联'),
                      style: theme.textTheme.titleSmall?.copyWith(
                        fontWeight: AppTheme.fontWeight(
                          context,
                          FontWeight.w600,
                        ),
                      ),
                    ),
                    const SizedBox(height: 8),
                  ],
                ]),
                rows([
                  for (final entry in direct)
                    (
                      target: entry.target,
                      reason: context.l10n.text(entry.type.label),
                      color: entry.type.color,
                    ),
                ]),
                box([
                  if (seriesMates.isNotEmpty) ...[
                    const SizedBox(height: 22),
                    Text(
                      context.l10n.text('同系列作品'),
                      style: theme.textTheme.titleSmall?.copyWith(
                        fontWeight: AppTheme.fontWeight(
                          context,
                          FontWeight.w600,
                        ),
                      ),
                    ),
                    const SizedBox(height: 8),
                  ],
                ]),
                rows([
                  for (final mate in seriesMates)
                    (
                      target: mate,
                      reason: context.l10n.text('同系列'),
                      color: relationStyleOf('sameSeries').color,
                    ),
                ]),
                box([
                  if (direct.isEmpty && seriesMates.isEmpty) ...[
                    const SizedBox(height: 22),
                    Text(
                      context.l10n.text('暂无作品关联'),
                      style: theme.textTheme.bodySmall,
                    ),
                  ],
                  SizedBox(height: 8 + kPanelScrollPadding.bottom),
                ]),
              ],
            ),
          ),
        ),
      ],
    );
  }
}

class _LegendEntry extends StatelessWidget {
  const _LegendEntry({
    required this.style,
    required this.active,
    required this.onTap,
  });

  final RelationStyle style;
  final bool active;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Semantics(
      toggled: active,
      button: true,
      label: context.l10n.text(style.label),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 2),
        child: SPTile(
          onTap: onTap,
          borderRadius: BorderRadius.circular(8),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                // 2px 实色短线，整数高度与居中，避免小色块抗锯齿发虚。
                Container(
                  width: 12,
                  height: 2,
                  color: style.color.withValues(alpha: active ? 1 : .35),
                ),
                const SizedBox(width: 7),
                Text(
                  context.l10n.text(style.label),
                  maxLines: 1,
                  style: theme.textTheme.labelSmall?.copyWith(
                    fontSize: 13,
                    height: 16 / 13,
                    color: theme.colorScheme.onSurface.withValues(
                      alpha: active ? .92 : .38,
                    ),
                    fontWeight: AppTheme.fontWeight(context, FontWeight.w400),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _RelationRow extends StatelessWidget {
  const _RelationRow({
    super.key,
    required this.target,
    required this.cache,
    required this.deferArtwork,
    required this.reason,
    required this.color,
    required this.onTap,
  });

  final CanvasWork target;
  final FilmCatalogImageCache cache;
  final ValueListenable<bool> deferArtwork;
  final String reason;
  final Color color;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final pieces = <String>[if (target.year != null) '${target.year}', reason];
    return Padding(
      padding: const EdgeInsets.only(bottom: 4),
      child: SPTile(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
          child: Row(
            children: [
              _CanvasArtwork(
                cache: cache,
                deferArtwork: deferArtwork,
                path: target.poster,
                fallbackPath: target.poster,
                target: 'w185',
                width: 44,
                height: 66,
                borderRadius: 4,
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      target.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.titleSmall?.copyWith(
                        fontWeight: AppTheme.fontWeight(
                          context,
                          FontWeight.w500,
                        ),
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      pieces.join(' · '),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: color.withValues(alpha: .85),
                      ),
                    ),
                  ],
                ),
              ),
              Icon(
                SPIcons.chevronRight,
                size: 14,
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ],
          ),
        ),
      ),
    );
  }
}
