import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../../data/models/film_catalog_item.dart';
import '../../data/models/media_library_item.dart';
import '../../data/models/media_source.dart';
import '../controllers/film_catalog_controller.dart';
import '../controllers/smooth_wheel_scroll_controller.dart';
import '../localization/app_localizations.dart';
import '../localization/app_text.dart';
import '../state/app_state.dart';
import '../theme/app_theme.dart';
import '../theme/glass_tokens.dart';
import '../widgets/cinematic_states.dart';
import '../widgets/directory_scroll_view.dart';
import '../widgets/film_library_background.dart';
import '../widgets/film_library_layout.dart';
import '../widgets/film_match_dialog.dart';
import '../widgets/glass_dialog.dart';
import '../widgets/glass_surface.dart';
import '../widgets/sp_control_bar.dart';
import '../widgets/sp_controls.dart';
import '../widgets/sp_dialog.dart';
import '../widgets/sp_icons.dart';
import '../widgets/sp_menu.dart';
import '../widgets/sp_notice.dart';
import '../widgets/transition_content.dart';
import 'film_detail_page.dart' show filmResourceState;

class FilmPendingPage extends StatefulWidget {
  const FilmPendingPage({
    super.key,
    required this.catalog,
    required this.onOpenItem,
    this.sidebarInset = 0,
  });

  final FilmCatalogController catalog;
  final Future<void> Function(MediaLibraryItem) onOpenItem;
  final double sidebarInset;

  @override
  State<FilmPendingPage> createState() => _FilmPendingPageState();
}

class _FilmPendingPageState extends State<FilmPendingPage>
    with StreamPathTransitionState {
  @override
  Widget build(BuildContext context) {
    final catalog = widget.catalog;
    final workbench = _PendingWorkbench(
      catalog: catalog,
      onOpenItem: widget.onOpenItem,
      sidebarInset: widget.sidebarInset,
    );
    return StreamPathTransitionBuilder(
      listenable: catalog,
      builder: (context) => Stack(
        children: [
          Positioned.fill(
            child: ExcludeSemantics(
              child: IgnorePointer(
                child: FilmLibraryBackground(
                  cache: catalog.images,
                  file: catalog.backgroundFile,
                ),
              ),
            ),
          ),
          Positioned.fill(child: workbench),
        ],
      ),
    );
  }
}

class _PendingWorkbench extends StatefulWidget {
  const _PendingWorkbench({
    required this.catalog,
    required this.onOpenItem,
    required this.sidebarInset,
  });
  final FilmCatalogController catalog;
  final Future<void> Function(MediaLibraryItem) onOpenItem;
  final double sidebarInset;

  @override
  State<_PendingWorkbench> createState() => _PendingWorkbenchState();
}

class _PendingWorkbenchState extends State<_PendingWorkbench>
    with StreamPathTransitionState {
  static const _pageSize = 60;
  final _scroll = SmoothWheelScrollController();
  final _search = TextEditingController();
  final _selected = <int, FilmResource>{};
  List<FilmResource> _rows = const [];
  List<FilmCatalogRoot> _roots = const [];
  Map<FilmPendingReason, int> _counts = const {};
  late int? _rootId = widget.catalog.rootId;
  FilmPendingReason? _reason;
  FilmPendingSort _sort = FilmPendingSort.catalog;
  int _limit = _pageSize;
  int? _total;
  (int?, String)? _loadedCountScope;
  int _filteredTotal = 0;
  int? _selectionAnchor;
  int _generation = 0;
  bool _loading = true;
  bool _changingFilter = false;
  bool _acting = false;
  String? _error;
  Timer? _reloadTimer;
  Timer? _searchTimer;
  double _rowExtent = 84;

  FilmCatalogController get _catalog => widget.catalog;
  bool get _actionable => !_acting && !_changingFilter && _error == null;
  (int?, String) get _countScope =>
      (_rootId, _search.text.trim().toLowerCase());

  @override
  void initState() {
    super.initState();
    _catalog.store.addListener(_storeChanged);
    _scroll.addListener(_loadMore);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_load());
    });
  }

  @override
  void dispose() {
    _reloadTimer?.cancel();
    _searchTimer?.cancel();
    _catalog.store.removeListener(_storeChanged);
    _scroll.dispose();
    _search.dispose();
    super.dispose();
  }

  void _storeChanged() {
    _reloadTimer?.cancel();
    _reloadTimer = Timer(const Duration(milliseconds: 150), () {
      if (_searchTimer?.isActive != true) unawaited(_load());
    });
  }

  void _loadMore() {
    if (_loading ||
        !_actionable ||
        _rows.length >= _filteredTotal ||
        !_scroll.hasClients ||
        !_scroll.position.hasContentDimensions) {
      return;
    }
    final position = _scroll.position;
    if (position.extentAfter <=
        math.max(520, position.viewportDimension * 1.5)) {
      unawaited(_load(more: true));
    }
  }

  void _changeFilter({bool debounce = false}) {
    ++_generation;
    _searchTimer?.cancel();
    _selectionAnchor = null;
    setState(() {
      _loading = true;
      _changingFilter = true;
    });
    if (debounce) {
      _searchTimer = Timer(
        const Duration(milliseconds: 180),
        () => _load(reportAgain: true),
      );
    } else {
      unawaited(_load(reportAgain: true));
    }
  }

  Future<void> _load({bool more = false, bool reportAgain = false}) async {
    _reloadTimer?.cancel();
    final generation = ++_generation;
    final resetScroll = _changingFilter;
    if (more) _limit += _pageSize;
    final limit = _limit;
    final countScope = _countScope;
    final (rootId, query) = countScope;
    final reason = _reason;
    final sort = _sort;
    final selectedIds = _selected.keys.toSet();
    setState(() => _loading = true);
    String? loadError;
    final ok = await _catalog.run(() async {
      final roots = await _catalog.store.roots();
      if (!mounted || generation != _generation) return;
      final page = await _catalog.store.pendingResources(
        rootId: rootId,
        sourceId: _catalog.sourceId,
        mainLibrary: _catalog.mainLibrary,
        query: query,
        reason: reason,
        sort: sort,
        limit: limit,
        selectedIds: selectedIds,
      );
      if (!mounted || generation != _generation) return;
      final offset = _scroll.hasClients ? _scroll.offset : 0.0;
      final index = (offset / _rowExtent).floor();
      final nextIndexes = {
        for (var i = 0; i < page.rows.length; i++) page.rows[i].id: i,
      };
      final anchor = _rows
          .skip(index)
          .map((r) => nextIndexes[r.id])
          .whereType<int>()
          .firstOrNull;
      final target = resetScroll
          ? 0.0
          : offset + ((anchor ?? index) - index) * _rowExtent;
      final valid = {
        for (final resource in page.selected) resource.id: resource,
      };
      final before = _selected.length;
      final restoreAfterLayout =
          _scroll.hasClients && target > _scroll.position.maxScrollExtent;
      if (_scroll.hasClients &&
          !restoreAfterLayout &&
          (target - offset).abs() >= 1) {
        _scroll.jumpTo(math.max(0.0, target));
      }
      setState(() {
        _roots = roots
            .where(
              (r) =>
                  r.enabled &&
                  (_catalog.sourceId == null ||
                      r.sourceId == _catalog.sourceId),
            )
            .toList();
        _rows = page.rows;
        _counts = page.counts;
        _total = page.total;
        _loadedCountScope = countScope;
        _filteredTotal = page.filteredTotal;
        _selected.updateAll((id, resource) => valid[id] ?? resource);
        _selected.removeWhere(
          (id, _) => selectedIds.contains(id)
              ? !valid.containsKey(id)
              : !nextIndexes.containsKey(id),
        );
        _changingFilter = false;
        _loading = false;
        _error = null;
      });
      if (restoreAfterLayout) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted || generation != _generation || !_scroll.hasClients) {
            return;
          }
          final position = target.clamp(0.0, _scroll.position.maxScrollExtent);
          if ((_scroll.offset - position).abs() >= 1) _scroll.jumpTo(position);
        });
      }
      if (resetScroll && before > _selected.length) {
        _notice(
          Text(
            context.l10n.format('已取消选择不符合筛选的 {count} 项', {
              'count': before - _selected.length,
            }),
          ),
        );
      }
    }, onError: (code) => loadError = code);
    if (!mounted || generation != _generation || ok) return;
    final shouldReport = reportAgain || loadError != _error;
    setState(() {
      _loading = false;
      _error = loadError;
    });
    if (shouldReport &&
        loadError != null &&
        ModalRoute.of(context)?.isCurrent != false) {
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SPNotice(content: AppText(filmCatalogErrorText(loadError!))),
        );
    }
  }

  void _notice(Widget content) {
    ScaffoldMessenger.of(context).showSnackBar(SPNotice(content: content));
  }

  void _toggle(int index, bool value) {
    final anchor = _rows.indexWhere((r) => r.id == _selectionAnchor);
    final shift = HardwareKeyboard.instance.isShiftPressed && anchor >= 0;
    final first = shift ? math.min(index, anchor) : index;
    final last = shift ? math.max(index, anchor) : index;
    _select(_rows.getRange(first, last + 1), value);
    if (!shift) _selectionAnchor = _rows[index].id;
  }

  void _select(Iterable<FilmResource> resources, bool value) {
    if (!_actionable) return;
    setState(() {
      for (final r in resources) {
        if (value) {
          _selected[r.id] = r;
        } else {
          _selected.remove(r.id);
        }
      }
    });
  }

  Future<void> _act(Future<bool?> Function() action) async {
    if (!_actionable) return;
    setState(() => _acting = true);
    try {
      if (await action() == true && mounted) await _load();
    } finally {
      if (mounted) setState(() => _acting = false);
    }
  }

  Future<bool?> _confirmReview(List<FilmResource> resources) async {
    final result = await showGlassDialog<bool>(
      context: context,
      builder: (context) => SPDialog(
        title: const AppText('确认作品匹配'),
        content: SizedBox(
          width: 620,
          height: math.min(
            MediaQuery.sizeOf(context).height * .56,
            resources.length * 90 * MediaQuery.textScalerOf(context).scale(1),
          ),
          child: DirectoryScrollView(
            builder: (controller) => ListView.builder(
              controller: controller,
              itemCount: resources.length,
              itemBuilder: (context, index) {
                final resource = resources[index];
                return ListTile(
                  contentPadding: EdgeInsets.zero,
                  title: Text(
                    resource.name,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                  subtitle: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        filmMatchResourceDirectory(resource),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      Text(
                        context.l10n.format('当前匹配：{title}', {
                          'title':
                              filmMatchCurrentTitle(resource) ??
                              context.l10n.text('已关联作品'),
                        }),
                      ),
                    ],
                  ),
                );
              },
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const AppText('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const AppText('确认作品匹配'),
          ),
        ],
      ),
    );
    if (result != true || !mounted) return false;
    final ok = await _catalog.run(
      () => _catalog.store.confirmScrapeReviews(resources),
    );
    if (!ok && mounted) _notice(AppText(filmCatalogErrorText(_catalog.error!)));
    return ok;
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    backgroundColor: Colors.transparent,
    appBar: FilmSubpageAppBar(
      sidebarInset: widget.sidebarInset,
      title: const AppText('待整理'),
    ),
    body: _body(),
    bottomNavigationBar: _selected.isEmpty
        ? null
        : Padding(
            padding: EdgeInsets.fromLTRB(
              widget.sidebarInset + AppTheme.pageInset,
              4,
              AppTheme.pageInset,
              10,
            ),
            child: _footer(),
          ),
  );

  Widget _body() => Padding(
    padding: EdgeInsets.fromLTRB(
      widget.sidebarInset + AppTheme.pageInset,
      8,
      AppTheme.pageInset,
      AppTheme.pageInset,
    ),
    child: LayoutBuilder(
      builder: (context, constraints) {
        final scale = MediaQuery.textScalerOf(context).scale(14) / 14;
        final wide = constraints.maxWidth >= 440 + 360 * scale;
        final labels = wide || constraints.maxWidth >= 270 + 230 * scale;
        _rowExtent = (wide ? 84.0 : 114.0) + math.max(0, scale - 1) * 72;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (final reason in <FilmPendingReason?>[
                  null,
                  ...FilmPendingReason.values,
                ])
                  _reasonButton(reason),
              ],
            ),
            const SizedBox(height: 12),
            _filters(),
            const SizedBox(height: 12),
            Expanded(child: _list(wide, labels, scale)),
          ],
        );
      },
    ),
  );

  Widget _reasonButton(FilmPendingReason? reason) {
    final selected = _reason == reason;
    final action = _acting
        ? null
        : () {
            if (selected) return;
            _reason = reason;
            _changeFilter();
          };
    final count = _error != null || _loadedCountScope != _countScope
        ? '—'
        : reason == null
        ? _total
        : _counts[reason];
    final name = context.l10n.text(
      reason == null ? '全部待整理' : _reasonLabel(reason),
    );
    final label = Text('$name  $count');
    final button = Semantics(
      selected: selected,
      child: selected
          ? FilledButton(onPressed: action, child: label)
          : OutlinedButton(onPressed: action, child: label),
    );
    return reason == FilmPendingReason.review ||
            reason == FilmPendingReason.episodes
        ? Tooltip(
            message: context.l10n.text('同一文件可同时待确认作品和待补季集'),
            child: button,
          )
        : button;
  }

  Widget _filters() => Align(
    alignment: AlignmentDirectional.centerStart,
    child: SPControlBar(
      maxWidth: double.infinity,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final width = constraints.maxWidth;
          final l10n = context.l10n;
          final scale = MediaQuery.textScalerOf(context).scale(13) / 13;
          final height = math.max(AppTheme.controlHeight, 20 * scale + 20);
          const gap = AppTheme.controlGap;
          final rootWidth = math.min(196.0, (width - 2 * gap - height) / 2);
          final sortWidth = math.min(154.0, rootWidth);
          final searchWidth = width - rootWidth - sortWidth - height - 3 * gap;
          return Wrap(
            spacing: gap,
            runSpacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              SizedBox(
                width: searchWidth >= 280 ? searchWidth : width,
                height: height,
                child: TextField(
                  controller: _search,
                  readOnly: _acting,
                  contextMenuBuilder: buildSPTextSelectionMenu,
                  style: Theme.of(context).textTheme.bodySmall,
                  expands: true,
                  maxLines: null,
                  textAlignVertical: TextAlignVertical.center,
                  onChanged: (_) => _changeFilter(debounce: true),
                  decoration: InputDecoration(
                    prefixIcon: const Icon(SPIcons.search),
                    hintText: l10n.text('搜索文件名、目录、来源或作品'),
                    suffixIcon: _search.text.isEmpty
                        ? null
                        : IconButton(
                            tooltip: l10n.text('清除搜索'),
                            onPressed: _acting
                                ? null
                                : () {
                                    _search.clear();
                                    _changeFilter();
                                  },
                            icon: const Icon(SPIcons.close),
                          ),
                  ),
                ),
              ),
              SizedBox(
                width: rootWidth,
                height: height,
                child: SPDropdownButtonFormField<int>(
                  key: ValueKey(('pending-root', _rootId)),
                  isExpanded: true,
                  expands: true,
                  initialValue: _rootId == null
                      ? 0
                      : _roots.any((r) => r.id == _rootId)
                      ? _rootId
                      : null,
                  menuIcon: SPIcons.folder,
                  items: [
                    const DropdownMenuItem(value: 0, child: AppText('全部来源')),
                    for (final root in _roots)
                      DropdownMenuItem(
                        value: root.id,
                        child: Tooltip(
                          message: root.displayName,
                          child: Text(
                            root.displayName,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                      ),
                  ],
                  hint: const AppText('来源'),
                  onChanged: _acting
                      ? null
                      : (value) {
                          final id = value == 0 ? null : value;
                          if (id == _rootId) return;
                          _rootId = id;
                          final count = _selected.length;
                          _selected.clear();
                          _limit = _pageSize;
                          _changeFilter();
                          if (count > 0) {
                            _notice(
                              Text(
                                l10n.format('切换来源后已取消选择 {count} 项', {
                                  'count': count,
                                }),
                              ),
                            );
                          }
                        },
                ),
              ),
              SizedBox(
                width: sortWidth,
                height: height,
                child: SPDropdownButtonFormField<FilmPendingSort>(
                  isExpanded: true,
                  expands: true,
                  menuIcon: SPIcons.sort,
                  initialValue: _sort,
                  items: [
                    for (final sort in FilmPendingSort.values)
                      DropdownMenuItem(
                        value: sort,
                        child: AppText(
                          switch (sort) {
                            FilmPendingSort.catalog => '默认排序',
                            FilmPendingSort.name => '按文件名',
                            FilmPendingSort.directory => '按目录',
                            FilmPendingSort.reason => '按整理状态',
                          },
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                  ],
                  onChanged: _acting
                      ? null
                      : (value) {
                          if (value == null || value == _sort) return;
                          _sort = value;
                          _changeFilter();
                        },
                ),
              ),
              Tooltip(
                message: l10n.text('刷新'),
                child: SizedBox.square(
                  key: const ValueKey('film-pending-refresh'),
                  dimension: height,
                  child: SPButton(
                    minimumHeight: height,
                    padding: EdgeInsets.zero,
                    onPressed: _loading || _acting
                        ? null
                        : () => _load(reportAgain: true),
                    label: _loading
                        ? const SizedBox.square(
                            dimension: 17,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(SPIcons.refresh, size: 18),
                  ),
                ),
              ),
            ],
          );
        },
      ),
    ),
  );

  Widget _footer() {
    final l10n = context.l10n;
    final selected = _selected.values.toList();
    final hidden =
        selected.length -
        _rows.where((r) => _selected.containsKey(r.id)).length;
    final first = selected.firstOrNull;
    final writable =
        first != null && selected.every((r) => !r.sourceKind.isMediaServer);
    final type = first == null ? null : filmMatchResourceType(first);
    final canMatch =
        writable &&
        selected.every(
          (r) => _sameDirectory(r, first) && filmMatchResourceType(r) == type,
        );
    final canMap =
        writable &&
        first.workId != null &&
        selected.every(
          (r) => r.type == FilmMediaType.tv && r.workId == first.workId,
        );
    final canConfirm =
        writable && selected.every((r) => r.reviewRequired && r.workId != null);
    return ConstrainedBox(
      constraints: const BoxConstraints(minHeight: 42),
      child: Align(
        alignment: AlignmentDirectional.centerStart,
        heightFactor: 1,
        child: SizedBox(
          width: double.infinity,
          child: Wrap(
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 8,
            runSpacing: 4,
            children: [
              Text(
                l10n.format(
                  hidden == 0
                      ? '已选 {count} 项'
                      : '已选 {count} 项（其中 {hidden} 项在其他页）',
                  {'count': selected.length, 'hidden': hidden},
                ),
              ),
              Wrap(
                spacing: 8,
                runSpacing: 4,
                children: [
                  TextButton(
                    onPressed: _acting
                        ? null
                        : () => setState(() {
                            _selected.clear();
                            _selectionAnchor = null;
                          }),
                    child: const AppText('取消选择'),
                  ),
                  Tooltip(
                    message: l10n.text(
                      canConfirm ? '确认作品匹配' : '仅可确认已有作品且待确认的资源',
                    ),
                    child: SPButton(
                      kind: SPButtonKind.tonal,
                      onPressed: _actionable && canConfirm
                          ? () => _act(() => _confirmReview(selected))
                          : null,
                      label: const AppText('确认作品匹配'),
                    ),
                  ),
                  Tooltip(
                    message: l10n.text(
                      canMatch ? '匹配选中' : '仅可同时匹配同一目录、同一类型的可整理资源',
                    ),
                    child: SPButton(
                      onPressed: _actionable && canMatch
                          ? () => _act(
                              () => showFilmMatchDialog(
                                context,
                                _catalog,
                                first,
                                initialResources: selected,
                              ),
                            )
                          : null,
                      label: const AppText('匹配选中'),
                    ),
                  ),
                  Tooltip(
                    message: l10n.text(canMap ? '批量映射季集' : '请选择已关联到同一作品的剧集'),
                    child: SPButton(
                      onPressed: _actionable && canMap
                          ? () => _act(
                              () => showFilmEpisodeMapping(
                                context,
                                _catalog,
                                selected,
                              ),
                            )
                          : null,
                      label: const AppText('批量映射季集'),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _list(bool wide, bool labels, double scale) {
    if (_rows.isEmpty) {
      if (_error != null || _total == null) return const SizedBox.shrink();
      final filtered = _reason != null || _search.text.trim().isNotEmpty;
      return DirectoryScrollView(
        builder: (controller) => ListView(
          controller: controller,
          children: [
            ImmersiveEmptyState(
              icon: filtered ? SPIcons.search : SPIcons.folderOpen,
              padding: const EdgeInsets.symmetric(vertical: AppTheme.pageInset),
              title: filtered ? '没有符合条件的待整理文件' : '没有待整理文件',
              description: filtered
                  ? '试试其他关键词或选择其他状态。'
                  : '当前文件已整理完成，新发现的未匹配或待确认文件会显示在这里。',
            ),
          ],
        ),
      );
    }
    final glass = Theme.of(context).glass;
    final actionsWidth = 112 + 112 * scale;
    final statusWidth = 118 * scale;
    final allSelected = _rows.every((r) => _selected.containsKey(r.id));
    final indexes = {for (var i = 0; i < _rows.length; i++) _rows[i].id: i};
    return GlassSurface(
      key: const ValueKey('film-pending-surface'),
      level: GlassSurfaceLevel.content,
      showShadow: false,
      border: Border.all(color: glass.borderColor),
      borderRadius: AppTheme.panelRadius,
      clipBehavior: Clip.antiAlias,
      child: Column(
        children: [
          ColoredBox(
            color: glass.chromeSurface,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 10),
              child: Row(
                children: [
                  Tooltip(
                    message: context.l10n.text('选择当前已加载结果'),
                    child: Checkbox(
                      value: allSelected
                          ? true
                          : _rows.any((r) => _selected.containsKey(r.id))
                          ? null
                          : false,
                      tristate: true,
                      onChanged: _actionable
                          ? (_) => _select(_rows, !allSelected)
                          : null,
                    ),
                  ),
                  const Expanded(child: AppText('资源名称 / 来源及目录')),
                  if (wide) ...[
                    SizedBox(width: statusWidth, child: const AppText('整理状态')),
                    SizedBox(
                      width: actionsWidth,
                      child: const AppText('操作', textAlign: TextAlign.end),
                    ),
                    const SizedBox(width: 10),
                  ],
                ],
              ),
            ),
          ),
          Expanded(
            child: CallbackShortcuts(
              bindings: {
                const SingleActivator(
                  LogicalKeyboardKey.keyA,
                  control: true,
                ): () =>
                    _select(_rows, true),
                const SingleActivator(
                  LogicalKeyboardKey.keyA,
                  meta: true,
                ): () =>
                    _select(_rows, true),
              },
              child: Focus(
                child: DirectoryScrollView(
                  controller: _scroll,
                  builder: (controller) => CustomScrollView(
                    controller: controller,
                    slivers: [
                      SliverFixedExtentList.builder(
                        itemExtent: _rowExtent,
                        itemCount: _rows.length,
                        findChildIndexCallback: (key) =>
                            indexes[(key as ValueKey<int>).value],
                        itemBuilder: (context, index) {
                          final r = _rows[index];
                          return _PendingResourceRow(
                            key: ValueKey(r.id),
                            resource: r,
                            wide: wide,
                            labels: labels,
                            actionsWidth: actionsWidth,
                            statusWidth: statusWidth,
                            selected: _selected.containsKey(r.id),
                            actionable: _actionable,
                            onSelected: (value) => _toggle(index, value),
                            onPlay: () => widget.onOpenItem(r.playbackItem),
                            onMatch: () => _act(
                              () => showFilmMatchDialog(context, _catalog, r),
                            ),
                            onMap: () => _act(
                              () => showFilmEpisodeMapping(context, _catalog, [
                                r,
                              ]),
                            ),
                            onReview: () => _act(() => _confirmReview([r])),
                            onSelectDirectory: () => _select(
                              _rows.where(
                                (candidate) => _sameDirectory(r, candidate),
                              ),
                              true,
                            ),
                          );
                        },
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

bool _sameDirectory(FilmResource a, FilmResource b) =>
    a.rootId == b.rootId &&
    a.sourceId == b.sourceId &&
    filmPathKey(a.parentPath, a.sourceKind) ==
        filmPathKey(b.parentPath, b.sourceKind);

enum _ResourceAction {
  copyPath,
  copyName,
  selectDirectory,
  match,
  review,
  episodes,
}

class _PendingResourceRow extends StatelessWidget {
  const _PendingResourceRow({
    super.key,
    required this.resource,
    required this.wide,
    required this.labels,
    required this.actionsWidth,
    required this.statusWidth,
    required this.selected,
    required this.actionable,
    required this.onSelected,
    required this.onPlay,
    required this.onMatch,
    required this.onMap,
    required this.onReview,
    required this.onSelectDirectory,
  });

  final FilmResource resource;
  final bool wide, labels, selected, actionable;
  final double actionsWidth, statusWidth;
  final ValueChanged<bool> onSelected;
  final VoidCallback onPlay, onMatch, onMap, onReview, onSelectDirectory;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final l10n = context.l10n;
    final r = resource;
    final unavailable = context.select<AppState, bool>(
      (app) => filmResourceState(app, r) == '来源不可用',
    );
    final readOnly = r.sourceKind.isMediaServer;
    final canEdit = actionable && !readOnly;
    final reason = r.workId == null
        ? FilmPendingReason.unmatched
        : r.reviewRequired
        ? FilmPendingReason.review
        : FilmPendingReason.episodes;
    final secondary =
        reason == FilmPendingReason.review && r.needsPendingEpisodes;
    final mainLabel = switch (reason) {
      FilmPendingReason.unmatched => '匹配作品',
      FilmPendingReason.review => '校正匹配',
      FilmPendingReason.episodes => '调整季集',
    };
    final mainAction = reason == FilmPendingReason.episodes ? onMap : onMatch;
    final actions = Row(
      mainAxisAlignment: MainAxisAlignment.end,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (!readOnly)
          if (labels)
            Flexible(
              child: Tooltip(
                message: l10n.text(mainLabel),
                child: SPButton(
                  minimumHeight: 34,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 5,
                  ),
                  label: AppText(
                    mainLabel,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  onPressed: canEdit ? mainAction : null,
                ),
              ),
            )
          else
            IconButton(
              tooltip: l10n.text(mainLabel),
              onPressed: canEdit ? mainAction : null,
              icon: Icon(
                reason == FilmPendingReason.episodes
                    ? SPIcons.checklist
                    : SPIcons.link,
                size: 18,
              ),
            ),
        IconButton(
          tooltip: l10n.text('播放此文件'),
          onPressed: onPlay,
          icon: const Icon(SPIcons.play, size: 18),
        ),
        SPPopupMenuButton<_ResourceAction>(
          icon: const Icon(SPIcons.more, size: 18),
          itemBuilder: (_) => [
            const PopupMenuItem(
              value: _ResourceAction.copyPath,
              child: AppText('复制路径'),
            ),
            const PopupMenuItem(
              value: _ResourceAction.copyName,
              child: AppText('复制文件名'),
            ),
            if (actionable)
              const PopupMenuItem(
                value: _ResourceAction.selectDirectory,
                child: AppText('选中同目录的已加载资源'),
              ),
            if (canEdit && r.reviewRequired && r.workId != null)
              const PopupMenuItem(
                value: _ResourceAction.review,
                child: AppText('确认作品匹配'),
              ),
            if (canEdit && secondary)
              const PopupMenuItem(
                value: _ResourceAction.episodes,
                child: AppText('调整季集'),
              ),
            if (canEdit && reason == FilmPendingReason.episodes)
              const PopupMenuItem(
                value: _ResourceAction.match,
                child: AppText('校正匹配'),
              ),
          ],
          onSelected: (value) {
            switch (value) {
              case _ResourceAction.copyPath:
                Clipboard.setData(ClipboardData(text: r.path));
              case _ResourceAction.copyName:
                Clipboard.setData(ClipboardData(text: r.name));
              case _ResourceAction.selectDirectory:
                onSelectDirectory();
              case _ResourceAction.match:
                onMatch();
              case _ResourceAction.review:
                onReview();
              case _ResourceAction.episodes:
                onMap();
            }
          },
        ),
      ],
    );
    final status = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _status(context, reason),
        if (secondary) _status(context, FilmPendingReason.episodes),
        if (unavailable || readOnly)
          AppText(
            readOnly ? '只读来源' : '来源不可用',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.labelSmall,
          ),
      ],
    );
    final current = filmMatchCurrentTitle(r);
    final info = Row(
      children: [
        Tooltip(
          message: l10n.format('选择文件：{name}', {'name': r.name}),
          child: Checkbox(
            value: selected,
            onChanged: actionable ? (value) => onSelected(value!) : null,
          ),
        ),
        DecoratedBox(
          decoration: BoxDecoration(
            color: scheme.surfaceContainerHighest,
            borderRadius: AppTheme.controlRadius,
          ),
          child: SizedBox.square(
            dimension: 34,
            child: Icon(
              r.isDisc
                  ? SPIcons.disc
                  : r.mediaKind == 'strm'
                  ? SPIcons.link
                  : SPIcons.video,
              size: 20,
              color: scheme.onSurfaceVariant,
            ),
          ),
        ),
        const SizedBox(width: 10),
        Expanded(
          child: Tooltip(
            message: '${r.name}\n${r.path}',
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  r.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.titleSmall,
                ),
                Text(
                  filmMatchResourceDirectory(r),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.bodySmall,
                ),
                if (current != null)
                  Text(
                    l10n.format('当前匹配：{title}', {
                      'title': [
                        current,
                        if (r.type == FilmMediaType.tv &&
                            r.season != null &&
                            r.episode != null)
                          'S${r.season}E${r.episode}',
                      ].join(' · '),
                    }),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodySmall,
                  ),
              ],
            ),
          ),
        ),
      ],
    );
    return DecoratedBox(
      decoration: BoxDecoration(
        border: Border(bottom: BorderSide(color: scheme.outlineVariant)),
      ),
      child: SPTile(
        selected: selected,
        selectedColor: scheme.onSurface.withValues(alpha: .06),
        borderRadius: BorderRadius.zero,
        onTap: actionable ? () => onSelected(!selected) : null,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10),
          child: wide
              ? Row(
                  children: [
                    Expanded(child: info),
                    SizedBox(width: statusWidth, child: status),
                    SizedBox(width: actionsWidth, child: actions),
                  ],
                )
              : Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    info,
                    Padding(
                      padding: const EdgeInsets.only(left: 12),
                      child: Row(
                        children: [
                          Expanded(child: status),
                          SizedBox(width: labels ? 245 : 152, child: actions),
                        ],
                      ),
                    ),
                  ],
                ),
        ),
      ),
    );
  }

  Widget _status(BuildContext context, FilmPendingReason reason) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final (icon, color) = switch (reason) {
      FilmPendingReason.unmatched => (SPIcons.link, scheme.onTertiaryContainer),
      FilmPendingReason.review => (SPIcons.warning, scheme.tertiary),
      FilmPendingReason.episodes => (
        SPIcons.checklist,
        scheme.onSecondaryContainer,
      ),
    };
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(icon, color: color, size: 14),
        const SizedBox(width: 5),
        Flexible(
          child: AppText(
            _reasonLabel(reason),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.labelMedium?.copyWith(color: color),
          ),
        ),
      ],
    );
  }
}

String _reasonLabel(FilmPendingReason reason) => switch (reason) {
  FilmPendingReason.unmatched => '未匹配',
  FilmPendingReason.review => '待确认',
  FilmPendingReason.episodes => '待补季集',
};
