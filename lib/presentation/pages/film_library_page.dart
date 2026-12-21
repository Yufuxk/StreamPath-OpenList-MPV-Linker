import '../widgets/transition_content.dart';
import '../widgets/film_connected_transition.dart';
import '../widgets/cinematic_states.dart';
import 'film_playlist_page.dart';
import 'film_library_shell.dart';
import '../widgets/sp_menu.dart';
import '../widgets/sp_search_field.dart';
import '../widgets/sp_notice.dart';
import 'film_related_page.dart';
import 'film_relation_canvas_page.dart';
import 'film_featured_page.dart';
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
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

enum _FilmToolbarPopup { search, source, sort }

class _FilmLibraryPageState extends State<FilmLibraryPage>
    with StreamPathTransitionState {
  static const _toolbarDividerWidth = 12.0;
  static const _libraryTitleInset = 10.0;

  MaterialPageRoute<void>? _detailRoute;
  MaterialPageRoute<void>? _featuredRoute;
  late Future<FilmCatalogController> _catalog;
  final _search = TextEditingController();
  final _searchOverlay = OverlayPortalController();
  final _searchFieldFocus = FocusNode();
  final _searchButtonFocus = FocusNode();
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
  _FilmToolbarPopup? _toolbarPopup;
  bool get _searchOpen => _toolbarPopup == _FilmToolbarPopup.search;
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
    _closeSearch();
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

  Widget _librarySelector({bool header = false}) {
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
    final theme = Theme.of(context);
    final selector = SPDropdownButtonFormField<String>(
      menuIcon: SPIcons.library,
      key: const ValueKey('film-library-selector'),
      initialValue: servers.any((row) => row.id == _sourceId) ? _sourceId : '',
      isExpanded: true,
      expands: header,
      style: (header ? theme.textTheme.titleLarge : theme.textTheme.bodySmall)
          ?.copyWith(fontWeight: AppTheme.fontWeight(context, FontWeight.w600)),
      dropdownColor: AppTheme.dropdownMenuColor(theme),
      borderRadius: AppTheme.dropdownBorderRadius,
      menuMinWidth: header ? 224 : null,
      icon: header
          ? Icon(
              SPIcons.chevronDown,
              size: 12,
              color: theme.colorScheme.onSurfaceVariant,
            )
          : null,
      decoration: header
          ? const InputDecoration(
              filled: false,
              contentPadding: EdgeInsets.symmetric(
                horizontal: _libraryTitleInset,
              ),
              enabledBorder: InputBorder.none,
              focusedBorder: InputBorder.none,
            )
          : const InputDecoration(isDense: true),
      items: [
        const DropdownMenuItem(
          value: '',
          child: AppText('主影视库', maxLines: 1, overflow: TextOverflow.ellipsis),
        ),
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
      onTap: header ? _closeSearch : null,
      onChanged: (value) => _selectLibrary(value!),
    );
    return header
        ? IntrinsicWidth(child: selector)
        : SizedBox(width: 150, child: selector);
  }

  void _toggleSearch() {
    if (_searchOpen) {
      _closeSearch();
      return;
    }
    setState(() => _toolbarPopup = _FilmToolbarPopup.search);
    _searchOverlay.show();
    _searchFieldFocus.requestFocus();
  }

  void _closeSearch() {
    if (!_searchOpen) return;
    _searchFieldFocus.unfocus();
    _searchOverlay.hide();
    setState(() => _toolbarPopup = null);
  }

  void _menuVisibilityChanged(_FilmToolbarPopup popup, bool open) {
    if (open) {
      _closeSearch();
      setState(() => _toolbarPopup = popup);
    } else if (_toolbarPopup == popup) {
      setState(() => _toolbarPopup = null);
    }
  }

  Widget _sourceFilter(BuildContext context, FilmCatalogController c) {
    final root = c.browseRoots.where((root) => root.id == c.rootId).firstOrNull;
    final l10n = context.l10n;
    final label = root == null ? l10n.text('全部来源') : _sourceTitle(root);
    return SPPopupMenuButton<int>(
      key: const ValueKey('film-root-filter'),
      tooltip: '${l10n.text('来源')} · $label',
      icon: const Icon(SPIcons.filter),
      isSelected: _toolbarPopup == _FilmToolbarPopup.source,
      onMenuVisibilityChanged: (open) =>
          _menuVisibilityChanged(_FilmToolbarPopup.source, open),
      offset: const Offset(0, AppTheme.controlHeight),
      initialValue: root?.id ?? 0,
      itemBuilder: (_) => [
        PopupMenuItem(
          value: 0,
          child: SPMenuItemContent(
            icon: root == null ? SPIcons.checkmark : SPIcons.library,
            child: const AppText('全部来源'),
          ),
        ),
        for (final source in c.browseRoots)
          PopupMenuItem(
            value: source.id,
            child: SPMenuItemContent(
              icon: root?.id == source.id ? SPIcons.checkmark : SPIcons.folder,
              child: Text(_sourceTitle(source)),
            ),
          ),
      ],
      onSelected: (value) {
        _showBrowse(true);
        c.rootId = value == 0 ? null : value;
        c.sectionId = null;
        c.refresh(home: false);
      },
    );
  }

  Widget _sortMenu(BuildContext context, FilmCatalogController c) {
    String modeLabel(FilmCatalogSortMode mode) => switch (mode) {
      FilmCatalogSortMode.title => '按标题',
      FilmCatalogSortMode.added => '按收录时间',
      FilmCatalogSortMode.year => '按年份',
      FilmCatalogSortMode.rating => '按评分',
    };
    String directionLabel(FilmCatalogSortDirection direction) =>
        direction == FilmCatalogSortDirection.ascending ? '升序' : '降序';

    final l10n = context.l10n;
    return SPPopupMenuButton<Object>(
      key: const ValueKey('film-sort-filter'),
      tooltip:
          '${l10n.text('排序')} · ${l10n.text(modeLabel(c.sortMode))} · '
          '${l10n.text(directionLabel(c.sortDirection))}',
      icon: const Icon(SPIcons.sort),
      isSelected: _toolbarPopup == _FilmToolbarPopup.sort,
      selectedValues: {c.sortMode, c.sortDirection},
      onMenuVisibilityChanged: (open) =>
          _menuVisibilityChanged(_FilmToolbarPopup.sort, open),
      offset: const Offset(0, AppTheme.controlHeight),
      itemBuilder: (_) => [
        for (final mode in FilmCatalogSortMode.values)
          PopupMenuItem(
            value: mode,
            child: SPMenuItemContent(
              icon: c.sortMode == mode ? SPIcons.checkmark : SPIcons.sort,
              child: AppText(modeLabel(mode)),
            ),
          ),
        const PopupMenuDivider(),
        for (final direction in FilmCatalogSortDirection.values)
          PopupMenuItem(
            value: direction,
            child: SPMenuItemContent(
              icon: c.sortDirection == direction
                  ? SPIcons.checkmark
                  : direction == FilmCatalogSortDirection.ascending
                  ? SPIcons.up
                  : SPIcons.down,
              child: AppText(directionLabel(direction)),
            ),
          ),
      ],
      onSelected: (value) {
        if (value is FilmCatalogSortMode) {
          c.setSort(value);
        } else if (c.sortDirection != value) {
          c.toggleSortDirection();
        }
        c.refresh(home: false);
      },
    );
  }

  Widget _toolbarActions(BuildContext context, FilmCatalogController c) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final l10n = context.l10n;
    final iconColor = theme.brightness == Brightness.dark
        ? Colors.white
        : scheme.onSurface;
    final iconStyle = theme.iconButtonTheme.style ?? const ButtonStyle();
    return IconButtonTheme(
      data: IconButtonThemeData(
        style: iconStyle.copyWith(
          iconColor: WidgetStatePropertyAll(iconColor),
          iconSize: const WidgetStatePropertyAll(20),
          backgroundBuilder: (context, states, child) {
            if (!states.contains(WidgetState.selected)) return child!;
            return Stack(
              alignment: Alignment.center,
              children: [
                child!,
                Positioned(
                  bottom: 3,
                  child: IgnorePointer(
                    child: Container(
                      key: const ValueKey('film-toolbar-popup-indicator'),
                      width: 16,
                      height: 2,
                      decoration: BoxDecoration(
                        color: scheme.primary,
                        borderRadius: AppTheme.pillRadius,
                      ),
                    ),
                  ),
                ),
              ],
            );
          },
          fixedSize: const WidgetStatePropertyAll(
            Size.square(AppTheme.controlHeight),
          ),
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        ),
      ),
      child: Wrap(
        alignment: WrapAlignment.end,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          TapRegion(
            groupId: _searchOverlay,
            child: IconButton(
              key: const ValueKey('film-library-search-toggle'),
              focusNode: _searchButtonFocus,
              tooltip: l10n.text(_searchOpen ? '关闭搜索' : '搜索库内作品'),
              isSelected: _searchOpen,
              icon: const Icon(SPIcons.search),
              onPressed: _toggleSearch,
            ),
          ),
          _sourceFilter(context, c),
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              _sortMenu(context, c),
              SizedBox(
                height: 16,
                child: VerticalDivider(
                  width: _toolbarDividerWidth,
                  thickness: 1,
                  color: iconColor.withValues(alpha: .18),
                ),
              ),
            ],
          ),
          IconButton(
            key: const ValueKey('film-playlists-button'),
            tooltip: l10n.text('播放列表'),
            icon: const Icon(SPIcons.list),
            onPressed: () => Navigator.of(context).push(
              MaterialPageRoute<void>(
                builder: (_) => StreamPathTransitionContent(
                  shellBuilder: (_) => const StreamPathPageShell(),
                  contentBuilder: (_) => FilmPlaylistPage(
                    catalog: c,
                    sidebarInset: widget.sidebarInset,
                    onPlay: (snapshot, index, {loop = false}) => context
                        .findAncestorStateOfType<FilmLibraryShellState>()!
                        .playPlaylist(snapshot, index, loop: loop),
                  ),
                ),
              ),
            ),
          ),
          IconButton(
            key: const ValueKey('film-relations-button'),
            tooltip: l10n.text('作品脉络'),
            icon: const Icon(SPIcons.link),
            onPressed: () => _openRelationCanvas(c),
          ),
          IconButton(
            key: const ValueKey('film-pending-button'),
            tooltip: l10n.format('待整理（{count}）', {'count': c.pendingCount}),
            icon: Badge(
              isLabelVisible: c.pendingCount > 0,
              label: Text(c.pendingCount > 99 ? '99+' : '${c.pendingCount}'),
              backgroundColor: scheme.primary,
              textColor: scheme.onPrimary,
              child: const Icon(SPIcons.folderOpen),
            ),
            onPressed: () => Navigator.of(context).push(
              MaterialPageRoute<void>(
                builder: (_) => StreamPathTransitionContent(
                  shellBuilder: (_) => const StreamPathPageShell(),
                  contentBuilder: (_) => FilmPendingPage(
                    catalog: c,
                    onOpenItem: widget.onOpenItem,
                    sidebarInset: widget.sidebarInset,
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _searchPopup(
    BuildContext context,
    FilmCatalogController c,
    OverlayChildLayoutInfo layout,
  ) {
    final anchor = MatrixUtils.transformPoint(
      layout.childPaintTransform,
      layout.childSize.bottomRight(Offset.zero),
    );
    return Positioned(
      top: anchor.dy + 6,
      right: layout.overlaySize.width - anchor.dx,
      width: math.min(360, layout.childSize.width),
      child: TapRegion(
        groupId: _searchOverlay,
        onTapOutside: (_) => _closeSearch(),
        child: CallbackShortcuts(
          bindings: {
            const SingleActivator(LogicalKeyboardKey.escape): () {
              _closeSearch();
              _searchButtonFocus.requestFocus();
            },
          },
          child: ListenableBuilder(
            listenable: _searchFieldFocus,
            builder: (context, child) => SPMenuSurface(
              borderColor: _searchFieldFocus.hasFocus
                  ? Theme.of(context).colorScheme.primary
                  : null,
              child: child!,
            ),
            child: Padding(
              padding: const EdgeInsets.only(right: 8),
              child: SizedBox(
                key: const ValueKey('film-library-search'),
                height: AppTheme.controlHeightFor(context),
                child: SPSearchField(
                  controller: _search,
                  focusNode: _searchFieldFocus,
                  tapGroup: _searchOverlay,
                  borderless: true,
                  hintText: context.l10n.text('搜索库内作品'),
                  onSearch: (value) {
                    _showBrowse(true);
                    c.query = value;
                    c.refresh(home: false);
                    _searchFieldFocus.requestFocus();
                  },
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _toolbar(FilmCatalogController c, bool switching) => Material(
    key: const ValueKey('film-library-toolbar'),
    type: MaterialType.transparency,
    child: SafeArea(
      bottom: false,
      child: Padding(
        padding: EdgeInsetsDirectional.fromSTEB(
          _browse
              ? AppTheme.pageInset
              : AppTheme.pageInset - _libraryTitleInset,
          8,
          AppTheme.pageInset,
          8,
        ),
        child: LayoutBuilder(
          builder: (context, constraints) {
            final controlHeight = AppTheme.controlHeightFor(context);
            const commandsWidth =
                AppTheme.controlHeight * 6 + _toolbarDividerWidth;
            const gap = 12.0;
            final titleWidth = constraints.maxWidth - commandsWidth - gap;
            final stacked =
                titleWidth < MediaQuery.textScalerOf(context).scale(150);
            return OverlayPortal.overlayChildLayoutBuilder(
              controller: _searchOverlay,
              overlayChildBuilder: (context, layout) =>
                  _searchPopup(context, c, layout),
              child: Wrap(
                alignment: WrapAlignment.spaceBetween,
                crossAxisAlignment: WrapCrossAlignment.center,
                spacing: gap,
                runSpacing: 4,
                children: [
                  ConstrainedBox(
                    key: const ValueKey('film-toolbar-library'),
                    constraints: BoxConstraints(
                      minWidth: stacked ? constraints.maxWidth : 0,
                      maxWidth: stacked ? constraints.maxWidth : titleWidth,
                    ),
                    child: Align(
                      alignment: AlignmentDirectional.centerStart,
                      widthFactor: 1,
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          if (_browse) ...[
                            IgnorePointer(
                              ignoring: switching,
                              child: ExcludeFocus(
                                excluding: switching,
                                child: FilmNavigationBackButton(
                                  key: const ValueKey('film-toolbar-home'),
                                  tooltip: '主页',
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
                            ),
                            const SizedBox(width: 8),
                          ],
                          Flexible(
                            child: SizedBox(
                              height: controlHeight,
                              child: _librarySelector(header: true),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                  SizedBox(
                    width: stacked ? constraints.maxWidth : null,
                    child: Align(
                      alignment: AlignmentDirectional.centerEnd,
                      widthFactor: 1,
                      child: IgnorePointer(
                        ignoring: switching,
                        child: ExcludeFocus(
                          excluding: switching,
                          child: _toolbarActions(context, c),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            );
          },
        ),
      ),
    ),
  );

  @override
  void dispose() {
    _serverTimer?.cancel();
    _controller?.taskChanges.removeListener(_catalogTasksChanged);
    if (_controller?.sourceId != null) unawaited(_controller?.close());
    _search.dispose();
    _searchFieldFocus.dispose();
    _searchButtonFocus.dispose();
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
                  child: Scaffold(
                    backgroundColor: Colors.transparent,
                    body: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        _toolbar(c, switching),
                        Expanded(
                          child: MediaQuery.removePadding(
                            context: context,
                            removeTop: true,
                            child: IgnorePointer(
                              ignoring: switching,
                              child: ExcludeFocus(
                                excluding: switching,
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
                            ),
                          ),
                        ),
                      ],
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
    compactHeading: true,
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
    if (!browse) _closeSearch();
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
      compactHeading: true,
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
    compactHeading: true,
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
    compactHeading: true,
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
