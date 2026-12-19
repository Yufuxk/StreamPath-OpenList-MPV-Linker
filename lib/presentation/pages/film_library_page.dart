import '../widgets/transition_content.dart';
import '../widgets/film_connected_transition.dart';
import '../widgets/cinematic_states.dart';
import 'film_playlist_page.dart';
import 'film_library_shell.dart';
import '../widgets/sp_menu.dart';
import '../widgets/sp_controls.dart';
import '../widgets/sp_control_bar.dart';
import '../widgets/sp_search_field.dart';
import '../widgets/sp_notice.dart';
import 'film_related_page.dart';
import 'film_relation_canvas_page.dart';
import 'film_featured_page.dart';
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../data/models/film_catalog_item.dart';
import '../../data/local/film_catalog_store.dart';
import '../../data/models/film_collection.dart';
import '../../data/models/film_home_section.dart';
import '../../data/models/media_source.dart';
import '../../data/models/media_library_item.dart';
import '../controllers/film_catalog_controller.dart';
import '../localization/app_localizations.dart';
import '../localization/app_text.dart';
import '../state/app_state.dart';
import '../theme/app_theme.dart';
import '../widgets/sp_icons.dart';
import '../widgets/glass_dialog.dart';
import '../widgets/sp_dialog.dart';
import 'film_detail_page.dart';
import '../widgets/film_navigation_button.dart';
import '../widgets/film_shelf.dart';
import '../widgets/film_work_menu.dart';
import '../widgets/film_artwork_picker.dart';
import '../widgets/film_artwork.dart';
import '../widgets/film_section_settings.dart';
import '../widgets/film_library_background.dart';
import '../widgets/app_background.dart';
import '../controllers/smooth_wheel_scroll_controller.dart';
import '../widgets/directory_scroll_view.dart';
import 'film_library_manage_page.dart';
import 'global_media_library_page.dart';

class FilmLibraryPage extends StatefulWidget {
  const FilmLibraryPage({
    super.key,
    required this.onOpenItem,
    this.sidebarInset = 0,
    this.continueShelf,
    this.onContinueSelected,
    this.onContinueMenu,
    this.onRefreshPlaybackStatus,
    this.sourceId,
  });
  final Future<void> Function(MediaLibraryItem) onOpenItem;
  final double sidebarInset;
  final String? sourceId;
  final Widget? continueShelf;
  final ValueChanged<MediaLibraryRecord>? onContinueSelected;
  final void Function(MediaLibraryRecord, Offset)? onContinueMenu;
  final Future<void> Function()? onRefreshPlaybackStatus;
  @override
  State<FilmLibraryPage> createState() => _FilmLibraryPageState();
}

class _FilmLibraryPageState extends State<FilmLibraryPage>
    with StreamPathTransitionState {
  MaterialPageRoute<void>? _detailRoute;
  MaterialPageRoute<void>? _featuredRoute;
  late Future<FilmCatalogController> _catalog;
  final _search = TextEditingController();
  final _scroll = SmoothWheelScrollController();
  final _homeScroll = SmoothWheelScrollController();
  FilmCatalogController? _controller;
  FilmCatalogController? _baseCatalog;
  String? _sourceId;
  int _catalogGeneration = 0;
  Timer? _serverTimer;
  final _syncing = <String>{};
  bool _prefetchScheduled = false;
  bool _browse = false;
  bool _startupFrameScheduled = false;
  bool _catalogReady = false;
  bool _continueReady = true;
  bool _backgroundReady = true;
  bool _refreshingPlayback = false;
  String? _lastCatalogError, _lastSyncError;
  Object? _lastLoadError;
  @override
  void initState() {
    super.initState();
    _scroll.addListener(_loadMore);
    _sourceId = widget.sourceId;
    _lastSyncError = _sourceId == null
        ? null
        : context.read<AppState>().serverSyncError(_sourceId!);
    _catalog = _loadCatalog(_sourceId);
    _serverTimer = Timer.periodic(const Duration(minutes: 1), (_) {
      final c = _controller;
      if (c != null &&
          context.read<AppState>().filmLibraryActive.value &&
          ModalRoute.of(context)?.isCurrent == true) {
        unawaited(_refreshVisibleServers(c));
      }
    });
  }

  Future<FilmCatalogController> _loadCatalog(String? source, {int? openRoot}) {
    final generation = ++_catalogGeneration;
    return context.read<AppState>().getFilmCatalog().then((base) async {
      _baseCatalog = base;
      final c = source == null ? base : base.forSource(source);
      final initialError = c.error;
      if (openRoot != null) c.rootId = openRoot;
      await c.refresh();
      if (!mounted || generation != _catalogGeneration) {
        if (source != null) await c.close();
        return c;
      }
      _backgroundReady = c.backgroundFile == null;
      _browse = openRoot != null && c.rootId != null;
      _search.clear();
      if (_homeScroll.hasClients) _homeScroll.jumpTo(0);
      if (_scroll.hasClients) _scroll.jumpTo(0);
      final previous = _controller;
      previous?.taskChanges.removeListener(_catalogTasksChanged);
      _controller = c;
      _lastCatalogError = initialError;
      c.taskChanges.addListener(_catalogTasksChanged);
      _catalogTasksChanged();
      if (AppBackgroundScope.maybeOf(context) == null) {
        context.findAncestorStateOfType<FilmLibraryShellState>()?.setBackground(
          c,
          _markBackgroundReady,
        );
      }
      if (previous?.sourceId != null && previous != c) {
        // 等待旧内容解除监听后释放来源控制器。
        WidgetsBinding.instance.addPostFrameCallback((_) {
          unawaited(previous!.close());
        });
      }
      unawaited(_refreshVisibleServers(c));
      return c;
    });
  }

  Future<void> _refreshVisibleServers(FilmCatalogController c) async {
    final app = context.read<AppState>();
    final ids = app.mediaConnections
        .where(
          (row) =>
              row.enabled &&
              row.kind.isMediaServer &&
              (c.sourceId == null
                  ? row.includeInMainLibrary
                  : row.id == c.sourceId),
        )
        .map((row) => row.id)
        .toList();
    for (final id in ids) {
      if (!mounted || c != _controller || app.catalogWritesSuspended) return;
      if (!_syncing.add(id)) continue;
      try {
        await c.run(
          () => app.refreshMediaServer(
            id,
            metadata: app.mediaServerMetadataDue(id),
          ),
          clearError: false,
          onError: (_) {},
        );
      } finally {
        _syncing.remove(id);
      }
    }
  }

  void _catalogTasksChanged() {
    final c = _controller!;
    final error = c.error;
    final changed = error != _lastCatalogError;
    _lastCatalogError = c.error;
    if (changed && error != null) _showErrorNotice(c, error);
  }

  void _showErrorNotice(FilmCatalogController catalog, String error) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _controller != catalog) return;
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(SPNotice(content: AppText(filmCatalogErrorText(error))));
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  void _selectLibrary(String value, {int? openRoot}) {
    final source = value.isEmpty ? null : value;
    if (source == _sourceId) return;
    _lastLoadError = null;
    _lastSyncError = source == null
        ? null
        : context.read<AppState>().serverSyncError(source);
    final previous = _controller;
    if (previous != null && previous.sourceId == null) {
      previous.type = null;
      previous.query = '';
      previous.rootId = null;
      previous.sectionId = null;
      previous.setSort(FilmCatalogSortMode.title);
    }
    setState(() {
      _sourceId = source;
      _catalog = _loadCatalog(source, openRoot: openRoot);
    });
  }

  Widget _librarySelector({bool expands = false}) {
    final app = context.watch<AppState>();
    final servers = app.mediaConnections.where((row) {
      if (!row.enabled || !row.kind.isMediaServer || row.includeInMainLibrary) {
        return false;
      }
      final roots = _baseCatalog?.roots
          .where((root) => root.sourceId == row.id)
          .toList();
      return roots == null ||
          roots.isEmpty ||
          roots.any((root) => root.enabled);
    }).toList();
    if (_sourceId != null &&
        !servers.any((row) => row.id == _sourceId) &&
        ModalRoute.of(context)?.isCurrent != false) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        final include = app.mediaConnections.any(
          (row) =>
              row.id == _sourceId && row.enabled && row.includeInMainLibrary,
        );
        final current = _controller;
        final root = include
            ? current?.rootId ?? current?.browseRoots.firstOrNull?.id
            : null;
        _selectLibrary('', openRoot: root);
      });
    }
    return SizedBox(
      width: 150,
      child: SPDropdownButtonFormField<String>(
        menuIcon: SPIcons.library,
        key: const ValueKey('film-library-selector'),
        initialValue: servers.any((row) => row.id == _sourceId)
            ? _sourceId
            : '',
        isExpanded: true,
        expands: expands,
        style: Theme.of(context).textTheme.bodySmall?.copyWith(
          fontWeight: AppTheme.fontWeight(context, FontWeight.w600),
        ),
        dropdownColor: AppTheme.dropdownMenuColor(Theme.of(context)),
        borderRadius: AppTheme.dropdownBorderRadius,
        decoration: const InputDecoration(isDense: true),
        items: [
          const DropdownMenuItem(value: '', child: AppText('主影视库')),
          for (final server in servers)
            DropdownMenuItem(
              value: server.id,
              child: Text(
                server.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
        ],
        onChanged: (value) => _selectLibrary(value!),
      ),
    );
  }

  InputDecoration _filterDecoration(String label) => InputDecoration(
    prefixIconConstraints: const BoxConstraints(minWidth: 0, minHeight: 0),
    prefixIcon: Padding(
      padding: const EdgeInsets.only(left: 12, right: 6),
      child: Text(
        '${context.l10n.text(label)}：',
        style: Theme.of(context).textTheme.bodySmall?.copyWith(
          color: Theme.of(context).colorScheme.onSurfaceVariant,
        ),
      ),
    ),
  );

  double _toolbarControlHeight(BuildContext context) {
    final scale = MediaQuery.textScalerOf(context).scale(13) / 13;
    return math.max(AppTheme.controlHeight, 20 * scale + 20);
  }

  List<double> _toolbarWidths(BuildContext context, FilmCatalogController c) {
    final scale = MediaQuery.textScalerOf(context).scale(13) / 13;
    double actionWidth(String label, double extra, {TextStyle? style}) {
      final painter = TextPainter(
        text: TextSpan(
          text: context.l10n.text(label),
          style: style ?? Theme.of(context).textTheme.labelLarge,
        ),
        textDirection: Directionality.of(context),
        textScaler: MediaQuery.textScalerOf(context),
      )..layout();
      final width = painter.width + extra;
      painter.dispose();
      return width;
    }

    return [
      150 * scale,
      260 * scale,
      190 * scale,
      210 * scale,
      actionWidth('播放列表', 52),
      actionWidth(
        '待整理',
        72 +
            actionWidth(
              '${c.pendingCount}',
              0,
              style: Theme.of(context).textTheme.labelSmall,
            ),
      ),
      actionWidth('作品脉络', 52),
      if (_browse) _toolbarControlHeight(context),
    ];
  }

  static const _toolbarInsets = AppTheme.controlGap * 2 + 2;

  double _toolbarWidth(List<double> widths, double available) => math.min(
    available,
    widths.fold<double>(0, (sum, width) => sum + width) +
        (widths.length - 1) * AppTheme.controlGap +
        _toolbarInsets,
  );

  double _toolbarHeight(FilmCatalogController c) {
    final widths = _toolbarWidths(context, c);
    final available =
        _toolbarWidth(
          widths,
          MediaQuery.sizeOf(context).width -
              widget.sidebarInset -
              AppTheme.pageInset * 2,
        ) -
        _toolbarInsets;
    var rows = 1;
    var used = 0.0;
    for (final width in [
      widths[0],
      if (_browse) widths[7],
      ...widths.skip(1).take(6),
    ]) {
      final itemWidth = math.min(width, available);
      if (used > 0 && used + AppTheme.controlGap + itemWidth > available) {
        rows++;
        used = 0;
      }
      used += (used == 0 ? 0 : AppTheme.controlGap) + itemWidth;
    }
    return rows * _toolbarControlHeight(context) +
        (rows - 1) * AppTheme.controlGap +
        50;
  }

  Widget _toolbar(FilmCatalogController c, bool switching) => Builder(
    builder: (context) => LayoutBuilder(
      builder: (context, constraints) {
        final widths = _toolbarWidths(context, c);
        return SizedBox(
          width: _toolbarWidth(widths, constraints.maxWidth),
          child: SPControlBar(
            key: const ValueKey('film-library-toolbar'),
            child: LayoutBuilder(
              builder: (context, constraints) {
                final widths = _toolbarWidths(context, c)
                    .map((width) => math.min(width, constraints.maxWidth))
                    .toList();
                final controlHeight = _toolbarControlHeight(context);
                final sortAscending =
                    c.sortDirection == FilmCatalogSortDirection.ascending;
                return Wrap(
                  spacing: AppTheme.controlGap,
                  runSpacing: AppTheme.controlGap,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    SizedBox(
                      key: const ValueKey('film-toolbar-library'),
                      width: widths[0],
                      height: controlHeight,
                      child: _librarySelector(expands: true),
                    ),
                    ...[
                      if (_browse)
                        SizedBox(
                          key: const ValueKey('film-toolbar-home'),
                          width: widths[7],
                          child: FilmNavigationBackButton.toolbar(
                            height: controlHeight,
                            onPressed: () {
                              _showBrowse(false);
                              c.type = null;
                              c.query = '';
                              c.rootId = null;
                              c.sectionId = null;
                              _search.clear();
                              c.refresh(home: false);
                            },
                          ),
                        ),
                      SizedBox(
                        key: const ValueKey('film-library-search'),
                        width: widths[1],
                        child: SPSearchField(
                          controller: _search,
                          hintText: context.l10n.text('搜索库内作品'),
                          onSearch: (value) {
                            _showBrowse(true);
                            c.query = value;
                            c.refresh(home: false);
                          },
                        ),
                      ),
                      SizedBox(
                        key: const ValueKey('film-toolbar-source'),
                        width: widths[2],
                        height: controlHeight,
                        child: SPDropdownButtonFormField<int>(
                          menuIcon: SPIcons.folder,
                          key: const ValueKey('film-root-filter'),
                          dropdownColor: AppTheme.dropdownMenuColor(
                            Theme.of(context),
                          ),
                          borderRadius: AppTheme.dropdownBorderRadius,
                          isExpanded: true,
                          expands: true,
                          initialValue: c.rootId ?? 0,
                          style: Theme.of(context).textTheme.bodySmall,
                          decoration: _filterDecoration('来源'),
                          items: [
                            const DropdownMenuItem(
                              value: 0,
                              child: AppText(
                                '全部来源',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                            for (final root in c.browseRoots)
                              DropdownMenuItem(
                                value: root.id,
                                child: Text(
                                  _sourceTitle(root),
                                  overflow: TextOverflow.ellipsis,
                                  maxLines: 1,
                                ),
                              ),
                          ],
                          onChanged: (value) {
                            _showBrowse(true);
                            c.rootId = value == 0 ? null : value;
                            c.sectionId = null;
                            c.refresh(home: false);
                          },
                        ),
                      ),
                      SizedBox(
                        key: const ValueKey('film-sort-filter'),
                        width: widths[3],
                        height: controlHeight,
                        child: Row(
                          children: [
                            Expanded(
                              child:
                                  SPDropdownButtonFormField<
                                    FilmCatalogSortMode
                                  >(
                                    menuIcon: SPIcons.sort,
                                    dropdownColor: AppTheme.dropdownMenuColor(
                                      Theme.of(context),
                                    ),
                                    borderRadius: AppTheme.dropdownBorderRadius,
                                    isExpanded: true,
                                    expands: true,
                                    initialValue: c.sortMode,
                                    style: Theme.of(
                                      context,
                                    ).textTheme.bodySmall,
                                    decoration: _filterDecoration('排序'),
                                    items: [
                                      for (final mode
                                          in FilmCatalogSortMode.values)
                                        DropdownMenuItem(
                                          value: mode,
                                          child: AppText(
                                            switch (mode) {
                                              FilmCatalogSortMode.title =>
                                                '按标题',
                                              FilmCatalogSortMode.added =>
                                                '按收录时间',
                                              FilmCatalogSortMode.year => '按年份',
                                              FilmCatalogSortMode.rating =>
                                                '按评分',
                                            },
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                          ),
                                        ),
                                    ],
                                    onChanged: (value) {
                                      if (value == null) return;
                                      c.setSort(value);
                                      c.refresh(home: false);
                                    },
                                  ),
                            ),
                            const SizedBox(width: 8),
                            Tooltip(
                              message: context.l10n.text(
                                sortAscending ? '升序' : '降序',
                              ),
                              child: SizedBox.square(
                                dimension: controlHeight,
                                child: SPButton(
                                  controlKey: const ValueKey(
                                    'film-sort-direction',
                                  ),
                                  padding: EdgeInsets.zero,
                                  minimumHeight: controlHeight,
                                  label: Icon(
                                    sortAscending ? SPIcons.up : SPIcons.down,
                                    size: 16,
                                  ),
                                  onPressed: () {
                                    c.toggleSortDirection();
                                    c.refresh(home: false);
                                  },
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                      SizedBox(
                        key: const ValueKey('film-playlists-button'),
                        width: widths[4],
                        height: controlHeight,
                        child: SPButton(
                          minimumHeight: controlHeight,
                          borderRadius: AppTheme.controlRadius,
                          icon: Icon(
                            SPIcons.list,
                            size: 16,
                            color: Theme.of(context).colorScheme.primary,
                          ),
                          label: const AppText('播放列表'),
                          onPressed: () => Navigator.of(context).push(
                            MaterialPageRoute<void>(
                              builder: (_) => StreamPathTransitionContent(
                                shellBuilder: (_) =>
                                    const StreamPathPageShell(),
                                contentBuilder: (_) => FilmPlaylistPage(
                                  catalog: c,
                                  sidebarInset: widget.sidebarInset,
                                  onPlay: (snapshot, index, {loop = false}) =>
                                      context
                                          .findAncestorStateOfType<
                                            FilmLibraryShellState
                                          >()!
                                          .playPlaylist(
                                            snapshot,
                                            index,
                                            loop: loop,
                                          ),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                      SizedBox(
                        key: const ValueKey('film-pending-button'),
                        width: widths[5],
                        height: controlHeight,
                        child: SPButton(
                          minimumHeight: controlHeight,
                          borderRadius: AppTheme.controlRadius,
                          icon: Icon(
                            SPIcons.folder,
                            size: 16,
                            color: Theme.of(context).colorScheme.primary,
                          ),
                          onPressed: () => Navigator.of(context).push(
                            MaterialPageRoute<void>(
                              builder: (_) => StreamPathTransitionContent(
                                shellBuilder: (_) =>
                                    const StreamPathPageShell(),
                                contentBuilder: (_) => FilmPendingPage(
                                  catalog: c,
                                  onOpenItem: widget.onOpenItem,
                                  sidebarInset: widget.sidebarInset,
                                ),
                              ),
                            ),
                          ),
                          label: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              const AppText('待整理'),
                              const SizedBox(width: 8),
                              Semantics(
                                label: context.l10n.format('待整理（{count}）', {
                                  'count': c.pendingCount,
                                }),
                                child: Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 6,
                                    vertical: 2,
                                  ),
                                  decoration: BoxDecoration(
                                    color: Theme.of(
                                      context,
                                    ).colorScheme.primary,
                                    borderRadius: BorderRadius.circular(999),
                                  ),
                                  child: Text(
                                    '${c.pendingCount}',
                                    style: Theme.of(context)
                                        .textTheme
                                        .labelSmall
                                        ?.copyWith(
                                          color: Theme.of(
                                            context,
                                          ).colorScheme.onPrimary,
                                        ),
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),

                      SizedBox(
                        key: const ValueKey('film-relations-button'),
                        width: widths[6],
                        height: controlHeight,
                        child: SPButton(
                          minimumHeight: controlHeight,
                          borderRadius: AppTheme.controlRadius,
                          icon: Icon(
                            SPIcons.link,
                            size: 16,
                            color: Theme.of(context).colorScheme.primary,
                          ),
                          label: const AppText('作品脉络'),
                          onPressed: () => _openRelationCanvas(c),
                        ),
                      ),
                    ].map(
                      (control) => IgnorePointer(
                        key: control.key == null ? null : ValueKey(control.key),
                        ignoring: switching,
                        child: SizedBox(
                          height: controlHeight,
                          child: ExcludeFocus(
                            excluding: switching,
                            child: control,
                          ),
                        ),
                      ),
                    ),
                  ],
                );
              },
            ),
          ),
        );
      },
    ),
  );

  @override
  void dispose() {
    _serverTimer?.cancel();
    _controller?.taskChanges.removeListener(_catalogTasksChanged);
    if (_controller?.sourceId != null) unawaited(_controller?.close());
    _search.dispose();
    _scroll.dispose();
    _homeScroll.dispose();
    super.dispose();
  }

  void _schedulePrefetch() {
    if (_prefetchScheduled) return;
    _prefetchScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _prefetchScheduled = false;
      _loadMore();
    });
  }

  void _loadMore() {
    final c = _controller;
    if (!mounted ||
        c == null ||
        c.sourceId != _sourceId ||
        c.loading ||
        !c.hasMore ||
        !_scroll.hasClients) {
      return;
    }
    final position = _scroll.position;
    final reserve = math.max(700.0, position.viewportDimension * 2);
    if (position.extentAfter <= reserve) {
      unawaited(c.refresh(more: true));
    }
  }

  void _scheduleStartupReady() {
    if (_startupFrameScheduled || context.read<AppState>().startupReady.value) {
      return;
    }
    _startupFrameScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _startupFrameScheduled = false;
      if (mounted && _catalogReady && _continueReady && _backgroundReady) {
        context.read<AppState>().startupReady.value = true;
      }
    });
  }

  void _markBackgroundReady() {
    if (!mounted || _backgroundReady) return;
    _backgroundReady = true;
    _scheduleStartupReady();
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<FilmCatalogController>(
    future: _catalog,
    builder: (context, state) {
      if (AppBackgroundScope.maybeOf(context)?.ready == true) {
        _markBackgroundReady();
      }
      if (state.connectionState == ConnectionState.done) {
        _catalogReady = true;
        _scheduleStartupReady();
      }
      final c = state.data ?? _controller;
      if (c == null) {
        if (!state.hasError) return const SizedBox.shrink();
        return Padding(
          padding: EdgeInsets.only(left: widget.sidebarInset),
          child: Scaffold(
            backgroundColor: Colors.transparent,
            appBar: AppBar(
              toolbarHeight: 48,
              backgroundColor: Colors.transparent,
              shape: const Border(),
              title: _librarySelector(),
            ),
            body: const Center(child: AppText('影视目录库操作失败')),
          ),
        );
      }
      final switching =
          state.connectionState != ConnectionState.done ||
          c.sourceId != _sourceId;
      final syncError = _sourceId == null
          ? null
          : context.watch<AppState>().serverSyncError(_sourceId!);
      if (!switching && syncError != _lastSyncError) {
        _lastSyncError = syncError;
        if (syncError != null) _showErrorNotice(c, syncError);
      }
      if (state.hasError && state.error != _lastLoadError) {
        _lastLoadError = state.error;
        _showErrorNotice(c, 'catalogStorageFailed');
      }
      return StreamPathTransitionBuilder(
        listenable: c,
        builder: (context) => GestureDetector(
          behavior: HitTestBehavior.translucent,
          onSecondaryTapUp: switching
              ? null
              : (details) => _backgroundMenu(c, details.globalPosition),
          child: Stack(
            children: [
              if (c.backgroundFile == null ||
                  context.findAncestorStateOfType<FilmLibraryShellState>() ==
                      null)
                Positioned.fill(
                  child: ExcludeSemantics(
                    child: IgnorePointer(
                      child: FilmLibraryBackground(
                        cache: c.images,
                        file: c.backgroundFile,
                        revision: c.backgroundRevision,
                        onReady: _markBackgroundReady,
                      ),
                    ),
                  ),
                ),
              FilmConnectedHomeContent(
                child: Padding(
                  padding: EdgeInsets.only(left: widget.sidebarInset),
                  child: Theme(
                    data: Theme.of(context).copyWith(
                      inputDecorationTheme: Theme.of(context)
                          .inputDecorationTheme
                          .copyWith(
                            fillColor: Theme.of(context).colorScheme.surface
                                .withValues(
                                  alpha:
                                      Theme.of(context).brightness ==
                                          Brightness.dark
                                      ? .28
                                      : .64,
                                ),
                          ),
                    ),
                    child: Scaffold(
                      backgroundColor: Colors.transparent,
                      appBar: AppBar(
                        toolbarHeight: _toolbarHeight(c),
                        titleSpacing: AppTheme.pageInset,
                        backgroundColor: Colors.transparent,
                        shape: const Border(),
                        title: MediaQuery(
                          data: MediaQuery.of(context),
                          child: _toolbar(c, switching),
                        ),
                      ),
                      body: IgnorePointer(
                        ignoring: switching,
                        child: ExcludeFocus(
                          excluding: switching,
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              Expanded(
                                child: IndexedStack(
                                  index: _browse ? 1 : 0,
                                  children: [
                                    DirectoryScrollView(
                                      controller: _homeScroll,
                                      builder: (_) => CustomScrollView(
                                        key: const Key('film-home-scroll'),
                                        controller: _homeScroll,
                                        slivers: [
                                          SliverPadding(
                                            padding: AppTheme.pagePadding,
                                            sliver: SliverMainAxisGroup(
                                              slivers: [
                                                for (final section
                                                    in c.homeSections.where(
                                                      (s) => s.enabled,
                                                    ))
                                                  SliverToBoxAdapter(
                                                    key: ValueKey(section.id),
                                                    child: _homeSection(
                                                      c,
                                                      section,
                                                    ),
                                                  ),
                                                if (!c.loading &&
                                                    c.works.isEmpty &&
                                                    c.browseRoots.isEmpty)
                                                  const SliverToBoxAdapter(
                                                    child: ImmersiveEmptyState(
                                                      icon: SPIcons.movies,
                                                      title: '暂无已匹配作品',
                                                      description:
                                                          '暂无已匹配作品，请添加影视目录并整理文件',
                                                    ),
                                                  ),
                                              ],
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                    if (_browse)
                                      NotificationListener<
                                        ScrollMetricsNotification
                                      >(
                                        onNotification: (_) {
                                          _schedulePrefetch();
                                          return false;
                                        },
                                        child: FilmPosterGrid(
                                          key: ValueKey((
                                            c,
                                            c.type,
                                            c.sectionId,
                                            c.rootId,
                                            c.query,
                                          )),
                                          loading: c.loading,
                                          emptyBuilder: (controller) =>
                                              ListView(
                                                controller: controller,
                                                children: const [
                                                  ImmersiveEmptyState(
                                                    icon: SPIcons.movies,
                                                    title: '暂无已匹配作品',
                                                    description:
                                                        '暂无已匹配作品，请添加影视目录并整理文件',
                                                  ),
                                                ],
                                              ),
                                          store: c.store,
                                          rootId: c.rootId,
                                          works: c.works,
                                          cache: c.images,
                                          controller: _scroll,
                                          onOpen: (work) => _openWork(c, work),
                                          onOpenPoster: (work, poster) =>
                                              _openWork(
                                                c,
                                                work,
                                                poster: poster,
                                              ),
                                          onMenu: (work, position) =>
                                              showFilmWorkMenu(
                                                context,
                                                catalog: c,
                                                work: work,
                                                position: position,
                                              ),
                                        ),
                                      ),
                                  ],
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
            ],
          ),
        ),
      );
    },
  );
  Future<void> _openWork(
    FilmCatalogController c,
    FilmWork work, {
    FilmPosterAnchor? poster,
  }) async {
    if (_detailRoute != null) return;
    final chrome = context.read<ValueNotifier<double?>?>();
    chrome?.value = 0;
    Widget detail(BuildContext context) => FilmDetailPage(
      catalog: c,
      workId: work.id,
      initialWork: work,
      onOpenItem: widget.onOpenItem,
      onContinueSelected: widget.onContinueSelected,
      onContinueMenu: widget.onContinueMenu,
    );
    final route = poster != null
        ? FilmConnectedDetailRoute(poster: poster, builder: detail)
        : MaterialPageRoute<void>(
            builder: (_) => StreamPathTransitionContent(
              shellBuilder: (_) => const StreamPathPageShell(),
              contentBuilder: detail,
            ),
          );
    _detailRoute = route;
    await Navigator.of(context).push(route);
    await route.completed;
    if (mounted && _detailRoute == route) {
      _detailRoute = null;
      if (ModalRoute.of(context)?.isActive == true) {
        chrome?.value = _featuredRoute?.isActive == true ? 0 : null;
      }
    }
  }

  Widget _workShelf(
    FilmCatalogController c,
    String title,
    List<FilmWork> works, {
    FilmMediaType? type,
    FilmCatalogSortMode sortMode = FilmCatalogSortMode.title,
    String? sectionId,
  }) => FilmShelf(
    title: title,
    count: works.length,
    onShowAll: () {
      if (sectionId == 'daily') {
        _openFeatured(c, 'daily');
        return;
      }
      _showBrowse(true);
      c.type = type;
      c.setSort(sortMode);
      c.sectionId = sectionId;
      c.rootId = null;
      c.query = '';
      _search.clear();
      c.refresh(home: false);
    },
    builder: (_, i) => FilmWorkCard(
      key: ValueKey((sectionId, title, works[i].id)),
      store: c.store,
      sourceIds: c.sourceId == null ? null : {c.sourceId!},
      work: works[i],
      cache: c.images,
      onTap: () => _openWork(c, works[i]),
      onOpenPoster: (poster) => _openWork(c, works[i], poster: poster),
      onMenu: (position) => showFilmWorkMenu(
        context,
        catalog: c,
        work: works[i],
        position: position,
      ),
    ),
  );

  Future<void> _openFeatured(FilmCatalogController c, String section) async {
    final chrome = context.read<ValueNotifier<double?>?>();
    chrome?.value = 0;
    final route = MaterialPageRoute<void>(
      builder: (_) => StreamPathTransitionContent(
        shellBuilder: (_) => const StreamPathPageShell(),
        contentBuilder: (_) => FilmFeaturedPage(
          catalog: c,
          initialSection: section,
          sidebarInset: widget.sidebarInset,
          onOpenItem: widget.onOpenItem,
          onOpenWork: (work) => _openWork(c, work),
          onContinueSelected: widget.onContinueSelected,
          onContinueMenu: widget.onContinueMenu,
          onCollectionMenu: (collection, position) =>
              _collectionMenu(c, collection, position),
        ),
      ),
    );
    _featuredRoute = route;
    await Navigator.of(context).push(route);
    await route.completed;
    if (mounted &&
        _featuredRoute == route &&
        ModalRoute.of(context)?.isActive == true) {
      _featuredRoute = null;
      chrome?.value = null;
    }
  }

  Widget _homeSection(FilmCatalogController c, FilmHomeSection section) =>
      switch (section.id) {
        'continue' =>
          widget.continueShelf ??
              GlobalMediaLibraryPage(
                onReadyChanged: (ready) {
                  _continueReady = ready;
                  _scheduleStartupReady();
                },
                filmCatalog: c,
                sidebarInset: widget.sidebarInset,
                onOpenItem: widget.onOpenItem,
                onContinueSelected: widget.onContinueSelected,
                onContinueMenu: widget.onContinueMenu,
              ),
        'collections' => _collectionShelf(c),
        'sources' => _sourceShelf(c),
        'recent' => _workShelf(
          c,
          '最近添加',
          c.recentWorks,
          sortMode: FilmCatalogSortMode.added,
        ),
        'movies' => _workShelf(c, '电影', c.movies, type: FilmMediaType.movie),
        'series' => _workShelf(c, '剧集', c.series, type: FilmMediaType.tv),
        'genres' ||
        'countries' ||
        'years' ||
        'ratings' => _categoryShelf(c, section),
        _ => _workShelf(
          c,
          filmSectionTitle(context, section),
          c.sectionWorks[section.id] ?? [],
          sectionId: section.id,
        ),
      };

  void _showBrowse(bool browse) {
    if (_browse != browse) {
      (_browse ? _scroll : _homeScroll).stopWheelScroll();
    }
    setState(() => _browse = browse);
  }

  void _browseCategory(FilmCatalogController c, FilmCategory category) {
    _showBrowse(true);
    c.type = null;
    c.setSort(FilmCatalogSortMode.title);
    c.sectionId = category.section.id;
    c.rootId = null;
    c.query = '';
    _search.clear();
    c.refresh(home: false);
  }

  Widget _categoryShelf(FilmCatalogController c, FilmHomeSection group) {
    final categories = c.categories
        .where((category) => category.section.categoryGroup == group.id)
        .toList();
    return FilmShelf(
      title: group.label,
      count: categories.length,
      height: 180,
      itemWidth: 320,
      maxItems: null,
      builder: (_, i) => FilmCategoryCard(
        category: categories[i],
        cache: c.images,
        onTap: () => _browseCategory(c, categories[i]),
      ),
    );
  }

  Widget _collectionShelf(FilmCatalogController c) => FilmShelf(
    title: '合集',
    count: c.collections.length,
    height: 304,
    onShowAll: () => _openFeatured(c, 'collections'),
    builder: (_, i) {
      final collection = c.collections[i];
      final path = c.collectionCovers[collection.id];
      return FilmCollectionCard(
        collection: collection,
        cache: c.images,
        path: path,
        onMenu: collection.readOnly
            ? null
            : (position) => _collectionMenu(c, collection, position),
        onTap: () => Navigator.of(context).push(
          MaterialPageRoute<void>(
            builder: (_) => StreamPathTransitionContent(
              shellBuilder: (_) => const StreamPathPageShell(),
              contentBuilder: (_) => FilmRelatedPage(
                catalog: c,
                title: collection.name,
                collection: collection,
                sidebarInset: widget.sidebarInset,
                onOpenItem: widget.onOpenItem,
                onContinueSelected: widget.onContinueSelected,
                onContinueMenu: widget.onContinueMenu,
              ),
            ),
          ),
        ),
      );
    },
  );

  Future<void> _openRelationCanvas(FilmCatalogController c) async {
    final chrome = context.read<ValueNotifier<double?>?>();
    final previous = chrome?.value;
    chrome?.value = 0;
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => StreamPathTransitionContent(
          shellBuilder: (_) => const StreamPathPageShell(),
          contentBuilder: (_) => FilmRelationCanvasPage(
            catalog: c,
            sidebarInset: widget.sidebarInset,
            onOpenItem: widget.onOpenItem,
            onContinueSelected: widget.onContinueSelected,
            onContinueMenu: widget.onContinueMenu,
          ),
        ),
      ),
    );
    if (mounted) chrome?.value = previous;
  }

  Future<void> _collectionMenu(
    FilmCatalogController c,
    FilmCollection collection,
    Offset position,
  ) async {
    if (collection.id.startsWith('server:')) return;
    final action = await _menu(position, const [
      PopupMenuItem(
        value: 'rename',
        child: SPMenuItemContent(icon: SPIcons.edit, child: AppText('重命名')),
      ),
      PopupMenuItem(
        value: 'image',
        child: SPMenuItemContent(icon: SPIcons.image, child: AppText('修改图片')),
      ),
      PopupMenuItem(
        value: 'delete',
        child: SPMenuItemContent(icon: SPIcons.delete, child: AppText('删除合集')),
      ),
    ]);
    if (!mounted) return;
    if (action == 'image') {
      await showFilmArtworkPicker(context, c, collectionId: collection.id);
    } else if (action == 'delete') {
      await c.store.removeCollection(collection.id);
    } else if (action == 'rename') {
      var name = collection.name;
      final value = await showGlassDialog<String>(
        context: context,
        builder: (context) => SPDialog(
          title: const AppText('合集名称'),
          content: TextFormField(
            contextMenuBuilder: buildSPTextSelectionMenu,
            decoration: const InputDecoration(prefixIcon: Icon(SPIcons.edit)),
            initialValue: name,
            autofocus: true,
            onChanged: (value) => name = value,
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(),
              child: const AppText('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(context).pop(name),
              child: const AppText('保存'),
            ),
          ],
        ),
      );
      if (value != null && value.trim().isNotEmpty) {
        await c.store.updateCollection(collection.id, name: value);
      }
    }
  }

  String _sourceTitle(FilmCatalogRoot root) =>
      root.sourceKind.isMediaServer && !root.path.startsWith('libraries/')
      ? '${root.displayName} · ${context.l10n.text(root.type == FilmMediaType.movie ? '电影' : '剧集')}'
      : root.displayName;

  Widget _sourceShelf(FilmCatalogController c) => FilmShelf(
    title: '媒体来源',
    count: c.browseRoots.length,
    height: 188,
    itemWidth: 280,
    builder: (_, i) {
      final root = c.browseRoots[i];
      final cover = c.rootCoverFiles[root.id];
      return GestureDetector(
        onSecondaryTapUp: (details) =>
            _sourceMenu(c, root, details.globalPosition),
        child: FilmPosterHover(
          child: Card(
            margin: EdgeInsets.zero,
            color: Colors.transparent,
            elevation: 0,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(8),
            ),
            clipBehavior: Clip.none,
            child: InkWell(
              hoverColor: Colors.transparent,
              borderRadius: BorderRadius.circular(8),
              onTap: () {
                _showBrowse(true);
                c.type = null;
                c.rootId = root.id;
                c.sectionId = null;
                c.query = '';
                _search.clear();
                c.refresh(home: false);
              },
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(
                    child: Stack(
                      fit: StackFit.expand,
                      children: [
                        FilmPosterHoverSurface(
                          child: Stack(
                            fit: StackFit.expand,
                            children: [
                              if (cover != null)
                                Image.file(
                                  cover,
                                  key: ValueKey(cover.path),
                                  fit: BoxFit.cover,
                                  cacheWidth: 560,
                                  frameBuilder: filmCoverFrameBuilder,
                                  errorBuilder: (_, _, _) => const Center(
                                    child: Icon(SPIcons.folderOpen, size: 40),
                                  ),
                                )
                              else
                                const Center(
                                  child: Icon(SPIcons.folderOpen, size: 40),
                                ),
                              ColoredBox(
                                color: Colors.black.withValues(alpha: .35),
                              ),
                            ],
                          ),
                        ),
                        Center(
                          child: Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 12),
                            child: Text(
                              _sourceTitle(root),
                              textAlign: TextAlign.center,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: Theme.of(context).textTheme.titleLarge
                                  ?.copyWith(color: Colors.white),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.all(10),
                    child: Text(
                      _sourceTitle(root),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.titleSmall,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
    },
  );

  Future<String?> _menu(Offset position, List<PopupMenuEntry<String>> items) {
    final overlay =
        Overlay.of(context).context.findRenderObject()! as RenderBox;
    final local = overlay.globalToLocal(position);
    return showSPMenu<String>(
      context: context,
      color: AppTheme.dropdownMenuColor(Theme.of(context)),
      shape: RoundedRectangleBorder(
        borderRadius: AppTheme.dropdownBorderRadius,
      ),
      position: RelativeRect.fromRect(
        Rect.fromLTWH(local.dx, local.dy, 0, 0),
        Offset.zero & overlay.size,
      ),
      items: items,
    );
  }

  Future<void> _sourceMenu(
    FilmCatalogController c,
    FilmCatalogRoot root,
    Offset position,
  ) async {
    final action = await _menu(position, [
      PopupMenuItem(
        value: 'edit',
        enabled: !c.busy && !c.scraping,
        child: const SPMenuItemContent(
          icon: SPIcons.edit,
          child: AppText('编辑影视目录'),
        ),
      ),
      const PopupMenuItem(
        value: 'image',
        child: SPMenuItemContent(icon: SPIcons.image, child: AppText('修改图片')),
      ),
    ]);
    if (!mounted) return;
    if (action == 'edit') {
      await showFilmRootEditor(context, c, root: root);
    } else if (action == 'image') {
      await showFilmArtworkPicker(context, c, rootId: root.id);
    }
  }

  Future<void> _backgroundMenu(FilmCatalogController c, Offset position) async {
    final action = await _menu(position, [
      PopupMenuItem(
        value: 'refresh',
        enabled: !_refreshingPlayback && widget.onRefreshPlaybackStatus != null,
        child: const SPMenuItemContent(
          icon: SPIcons.refresh,
          child: AppText('刷新播放状态'),
        ),
      ),
      const PopupMenuItem(
        value: 'background',
        child: SPMenuItemContent(icon: SPIcons.image, child: AppText('设置全局背景')),
      ),
    ]);
    if (!mounted) return;
    if (action == 'background') {
      await showFilmArtworkPicker(context, c);
    } else if (action == 'refresh') {
      c.reloadBackground();
      setState(() => _refreshingPlayback = true);
      try {
        await widget.onRefreshPlaybackStatus!();
      } finally {
        if (mounted) setState(() => _refreshingPlayback = false);
      }
    }
  }
}
