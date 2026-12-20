import '../widgets/transition_content.dart';
import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import '../../data/local/film_catalog_store.dart';
import '../../data/models/film_catalog_item.dart';
import '../../data/models/film_playlist.dart';
import '../widgets/video_cache_widgets.dart';
import '../controllers/film_catalog_controller.dart';
import '../localization/app_localizations.dart';
import '../localization/app_text.dart';
import '../theme/app_theme.dart';
import '../theme/glass_tokens.dart';
import '../controllers/smooth_wheel_scroll_controller.dart';
import '../widgets/directory_scroll_view.dart';
import '../widgets/cinematic_states.dart';
import '../widgets/film_artwork.dart';
import '../widgets/film_detail_buttons.dart';
import '../widgets/film_library_background.dart';
import '../widgets/film_library_layout.dart';
import '../widgets/film_playlist_dialog.dart';
import '../widgets/film_watch_menu.dart';
import '../widgets/film_metadata_editor.dart';
import '../../data/models/film_metadata_edit.dart';
import '../widgets/film_watch_overlay.dart';
import '../widgets/glass_dialog.dart';
import '../widgets/glass_surface.dart';
import '../widgets/sp_controls.dart';
import '../widgets/sp_dialog.dart';
import '../widgets/sp_icons.dart';
import '../widgets/sp_menu.dart';
import '../widgets/sp_notice.dart';
import '../widgets/sp_reorderable.dart';

class FilmPlaylistPage extends StatefulWidget {
  const FilmPlaylistPage({
    super.key,
    required this.catalog,
    required this.onPlay,
    this.playlistId,
    this.sidebarInset = 0,
  });
  final FilmCatalogController catalog;
  final String? playlistId;
  final double sidebarInset;
  final Future<void> Function(
    FilmPlaylistSnapshot snapshot,
    int index, {
    bool loop,
  })
  onPlay;
  @override
  State<FilmPlaylistPage> createState() => _FilmPlaylistPageState();
}

class _FilmPlaylistPageState extends State<FilmPlaylistPage>
    with StreamPathTransitionState {
  final _scroll = SmoothWheelScrollController();
  List<FilmPlaylist> _lists = [];
  FilmPlaylistSnapshot? _snapshot;
  List<FilmPlaylistEntry>? _entriesBeforeDrop;
  bool _selectionMode = false;
  final Set<String> _selection = <String>{};
  bool _loading = false, _actionBusy = false;
  bool _pending = false, _dragging = false;
  bool _dragProxyBuilt = false;
  bool _loop = false;
  bool _loaded = false;
  String? _error;
  Timer? _reload;
  bool get _busy => _loading || _actionBusy;
  bool get _reordering => _dragging || _entriesBeforeDrop != null;
  bool get _playbackActionsBlocked => _actionBusy || _reordering;
  @override
  void initState() {
    super.initState();
    widget.catalog.store.addListener(_changed);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _load();
    });
  }

  void _changed() {
    if (_busy || _dragging) {
      _pending = true;
      return;
    }
    _reload ??= Timer(const Duration(milliseconds: 150), () {
      _reload = null;
      _load();
    });
  }

  Future<void> _load() async {
    if (_busy || _dragging) {
      _pending = true;
      return;
    }
    _loading = true;
    String? loadError;
    await widget.catalog.run(() async {
      if (widget.playlistId == null) {
        _lists = await widget.catalog.store.playlists(
          sourceId: widget.catalog.sourceId,
          mainLibrary: widget.catalog.mainLibrary,
        );
      } else {
        _snapshot = await widget.catalog.store.playlistSnapshot(
          widget.playlistId!,
        );
      }
    }, onError: (code) => loadError = code);
    if (!mounted) return;
    final shouldReport = loadError != null && loadError != _error;
    // 刷新后丢弃已不存在的成员，选择模式随选择清空结束。
    _selection.removeWhere(
      (id) => !(_snapshot?.entries.any((entry) => entry.id == id) ?? false),
    );
    if (_selection.isEmpty) _selectionMode = false;
    setState(() {
      _loading = false;
      _loaded = true;
      _error = loadError;
    });
    if (shouldReport && ModalRoute.of(context)?.isCurrent != false) {
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SPNotice(content: AppText(filmCatalogErrorText(loadError!))),
        );
    }
    if (_pending) {
      _pending = false;
      _changed();
    }
  }

  @override
  void dispose() {
    _reload?.cancel();
    widget.catalog.store.removeListener(_changed);
    _scroll.dispose();
    super.dispose();
  }

  Future<bool> _mutate(Future<void> Function() action) async {
    if (_busy) return false;
    setState(() => _actionBusy = true);
    final ok = await widget.catalog.run(action);
    if (!mounted) return ok;
    setState(() => _actionBusy = false);
    if (!ok) {
      ScaffoldMessenger.of(context).showSnackBar(
        SPNotice(content: AppText(filmCatalogErrorText(widget.catalog.error!))),
      );
    }
    return ok;
  }

  Future<void> _reorder(int from, int to) async {
    if (_busy) return;
    final snapshot = _snapshot!;
    final previous = List<FilmPlaylistEntry>.of(snapshot.entries);
    setState(() {
      _entriesBeforeDrop = previous;
      snapshot.entries.insert(to, snapshot.entries.removeAt(from));
    });
    final ok = await _mutate(
      () => widget.catalog.store.reorderPlaylist(
        snapshot.playlist.id,
        snapshot.entries.map((e) => e.id).toList(),
      ),
    );
    if (!mounted) return;
    if (!ok) {
      setState(() {
        snapshot.entries
          ..clear()
          ..addAll(previous);
      });
    }
    await _load();
    if (mounted) setState(() => _entriesBeforeDrop = null);
  }

  void _beginDrag(int _) {
    setState(() {
      _dragProxyBuilt = false;
      _dragging = true;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      // 同一帧内取消时，浮层尚未构建，没有 dispose 回调。
      if (!_dragProxyBuilt) _finishDrag();
    });
  }

  void _finishDrag() {
    if (!mounted || !_dragging) return;
    setState(() => _dragging = false);
    if (_pending) {
      _pending = false;
      _changed();
    }
  }

  Future<void> _play(int index) async {
    if (_busy || _reordering) return;
    await _start(entryId: _snapshot!.entries[index].id);
  }

  void _beginSelection(String entryId) => setState(() {
    _selection
      ..clear()
      ..add(entryId);
    _selectionMode = true;
  });

  void _toggleSelection(String entryId) => setState(() {
    if (!_selection.remove(entryId)) _selection.add(entryId);
    _selectionMode = _selection.isNotEmpty;
  });

  void _clearSelection() => setState(() {
    _selection.clear();
    _selectionMode = false;
  });

  Future<void> _removeSelected() async {
    final snapshot = _snapshot;
    if (snapshot == null || _selection.isEmpty) return;
    final ids = _selection.toList();
    final yes = await showGlassDialog<bool>(
      context: context,
      builder: (ctx) => SPDialog(
        title: const AppText('移除成员'),
        content: Text(
          ctx.l10n.format('从播放列表移除选中的 {count} 项？', {'count': ids.length}),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const AppText('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const AppText('移除'),
          ),
        ],
      ),
    );
    if (yes != true || !mounted) return;
    final ok = await _mutate(() async {
      for (final id in ids) {
        await widget.catalog.store.removePlaylistEntry(
          snapshot.playlist.id,
          id,
        );
      }
    });
    if (!mounted) return;
    if (ok) _clearSelection();
    await _load();
  }

  Future<void> _playAll({bool shuffle = false}) async {
    if (_busy || _reordering) return;
    await _start(shuffle: shuffle);
  }

  Future<void> _start({String? entryId, bool shuffle = false}) async {
    FilmPlaylistSnapshot? fresh;
    final ok = await _mutate(() async {
      fresh = await widget.catalog.store.playlistSnapshot(widget.playlistId!);
    });
    if (!ok || !mounted) return;
    final current = fresh!;
    final entries = List<FilmPlaylistEntry>.of(current.entries);
    if (shuffle) entries.shuffle();
    final index = entryId == null
        ? entries.indexWhere((e) => e.available)
        : entries.indexWhere((e) => e.id == entryId && e.available);
    if (index < 0) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SPNotice(content: AppText('播放列表条目不可用，请检查来源或资源')));
      return;
    }
    setState(() => _snapshot = current);
    final snapshot = FilmPlaylistSnapshot(current.playlist, entries);
    await _mutate(() => widget.onPlay(snapshot, index, loop: _loop));
    if (mounted) await _load();
  }

  Future<void> _manage(FilmPlaylist list, String action) async {
    if (_busy) return;
    if (action == 'delete') {
      final yes = await showGlassDialog<bool>(
        context: context,
        builder: (ctx) => SPDialog(
          title: const AppText('删除播放列表'),
          content: Text(list.name),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: const AppText('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(ctx).pop(true),
              child: const AppText('删除'),
            ),
          ],
        ),
      );
      if (yes != true || !mounted) return;
      final ok = await _mutate(
        () => widget.catalog.store.deletePlaylist(list.id),
      );
      if (!mounted) return;
      if (ok && widget.playlistId != null) {
        Navigator.of(context).pop();
        return;
      }
      await _load();
      return;
    }
    final name = await _playlistName(
      context,
      list.name,
      action == 'copy' ? '复制为自定义播放列表' : '重命名',
    );
    if (name == null || !mounted) return;
    String? copy;
    final ok = await _mutate(() async {
      if (action == 'copy') {
        copy = await widget.catalog.store.copyPlaylist(list.id, name);
      } else {
        await widget.catalog.store.renamePlaylist(list.id, name);
      }
    });
    if (!mounted) return;
    await _load();
    if (ok && copy != null && mounted) _open(copy!);
  }

  void _open(String id) => Navigator.of(context).push(
    MaterialPageRoute<void>(
      builder: (_) => StreamPathTransitionContent(
        shellBuilder: (_) => const StreamPathPageShell(),
        contentBuilder: (_) => FilmPlaylistPage(
          catalog: widget.catalog,
          onPlay: widget.onPlay,
          playlistId: id,
          sidebarInset: widget.sidebarInset,
        ),
      ),
    ),
  );

  Future<void> _coverMenu(
    FilmPlaylist list,
    Offset position, {
    String? entryId,
  }) async {
    if (_busy || _dragging) return;
    late FilmPlaylistSnapshot snapshot;
    final ok = await _mutate(() async {
      snapshot = await widget.catalog.store.playlistSnapshot(list.id);
    });
    if (!ok || !mounted) return;
    final entries = snapshot.entries
        .where((e) => entryId == null || e.id == entryId)
        .toList();
    final resources = entries
        .map((e) => e.resource)
        .whereType<FilmResource>()
        .toList();
    final workIds = entries.map((e) => e.workId).whereType<int>().toSet();
    final overlay =
        Overlay.of(context).context.findRenderObject()! as RenderBox;
    final local = overlay.globalToLocal(position);
    setState(() => _actionBusy = true);
    final action = await showSPMenu<String>(
      context: context,
      color: AppTheme.dropdownMenuColor(Theme.of(context)),
      shape: RoundedRectangleBorder(
        borderRadius: AppTheme.dropdownBorderRadius,
      ),
      position: RelativeRect.fromRect(
        Rect.fromLTWH(local.dx, local.dy, 0, 0),
        Offset.zero & overlay.size,
      ),
      items: [
        if (entryId != null && resources.length == 1)
          const PopupMenuItem(
            value: 'metadata',
            child: SPMenuItemContent(
              icon: SPIcons.settings,
              child: AppText('编辑元数据…'),
            ),
          ),
        if (!list.crossSource)
          const PopupMenuItem(
            value: 'cache',
            child: SPMenuItemContent(
              icon: SPIcons.download,
              child: AppText('缓存视频…'),
            ),
          ),
        PopupMenuItem(
          value: 'refresh',
          enabled: workIds.isNotEmpty,
          child: const SPMenuItemContent(
            icon: SPIcons.refresh,
            child: AppText('刷新元数据'),
          ),
        ),
        PopupMenuItem(
          value: 'watched',
          enabled: resources.any((r) => r.canMarkWatched),
          child: const SPMenuItemContent(
            icon: SPIcons.view,
            child: AppText('标记已看完'),
          ),
        ),
        PopupMenuItem(
          value: 'unwatched',
          enabled: resources.any((r) => r.canMarkWatched),
          child: const SPMenuItemContent(
            icon: SPIcons.hide,
            child: AppText('标记未看完'),
          ),
        ),
        if (!list.crossSource)
          PopupMenuItem(
            value: 'addPlaylist',
            enabled: entries.isNotEmpty,
            child: const SPMenuItemContent(
              icon: SPIcons.add,
              child: AppText('加入播放列表…'),
            ),
          ),
        PopupMenuItem(
          value: 'playlist',
          enabled: entries.isNotEmpty,
          child: SPMenuItemContent(
            icon: SPIcons.list,
            child: AppText(entryId == null ? '以本列表创建播放列表' : '以本集创建播放列表'),
          ),
        ),
        if (entryId == null || !list.readOnly) const PopupMenuDivider(),
        if (entryId != null && !list.readOnly && !_selectionMode)
          const PopupMenuItem(
            value: 'select',
            child: SPMenuItemContent(
              icon: SPIcons.checklist,
              child: AppText('选择'),
            ),
          ),
        if (entryId == null)
          ..._actions(list)
        else if (!list.readOnly)
          const PopupMenuItem(
            value: 'remove',
            child: SPMenuItemContent(
              icon: SPIcons.delete,
              child: AppText('移除成员'),
            ),
          ),
      ],
    );
    if (!mounted) return;
    setState(() => _actionBusy = false);
    if (action == null) {
      await _load();
      return;
    }
    if (action == 'metadata') {
      await showFilmMetadataEditor(
        context,
        widget.catalog,
        FilmMetadataTarget.resource(resources.single.id),
      );
    } else if (action == 'cache') {
      await showVideoCacheDialog(
        context,
        widget.catalog,
        FilmPlaylistScope.playlist(snapshot.playlist, entryId: entryId),
        title: entryId == null ? list.name : entries.single.title,
      );
    } else if (action == 'playlist' || action == 'addPlaylist') {
      await showFilmPlaylistDialog(
        context,
        widget.catalog,
        FilmPlaylistScope.playlist(snapshot.playlist, entryId: entryId),
        create: action == 'playlist',
        title: entryId == null ? list.name : entries.single.title,
      );
    } else if (action == 'watched' || action == 'unwatched') {
      await _mutate(
        () => markFilmWatch(context, resources, action == 'watched'),
      );
    } else if (action == 'refresh') {
      await _mutate(() async {
        for (final id in workIds) {
          final work = await widget.catalog.store.work(id);
          if (work != null) await widget.catalog.matcher.refresh(work);
        }
      });
    } else if (action == 'select') {
      _beginSelection(entryId!);
    } else if (action == 'remove') {
      await _mutate(
        () => widget.catalog.store.removePlaylistEntry(list.id, entryId!),
      );
    } else {
      await _manage(list, action);
      return;
    }
    if (mounted) await _load();
  }

  List<PopupMenuEntry<String>> _actions(FilmPlaylist list) => list.readOnly
      ? [
          const PopupMenuItem(
            value: 'copy',
            child: SPMenuItemContent(
              icon: SPIcons.copy,
              child: AppText('复制为自定义播放列表'),
            ),
          ),
        ]
      : [
          const PopupMenuItem(
            value: 'rename',
            child: SPMenuItemContent(icon: SPIcons.edit, child: AppText('重命名')),
          ),
          const PopupMenuItem(
            value: 'delete',
            child: SPMenuItemContent(
              icon: SPIcons.delete,
              child: AppText('删除播放列表'),
            ),
          ),
        ];
  @override
  Widget build(BuildContext context) => StreamPathTransitionBuilder(
    listenable: widget.catalog,
    builder: (context) {
      return Stack(
        children: [
          Positioned.fill(
            child: ExcludeSemantics(
              child: IgnorePointer(
                child: FilmLibraryBackground(
                  cache: widget.catalog.images,
                  file: widget.catalog.backgroundFile,
                ),
              ),
            ),
          ),
          FilmSpoilerScope(
            child: !_loaded
                ? const SizedBox.shrink()
                : Scaffold(
                    backgroundColor: Colors.transparent,
                    appBar: FilmSubpageAppBar(
                      sidebarInset: widget.sidebarInset,
                      backgroundColor: widget.playlistId == null
                          ? Colors.transparent
                          : _headerScrimTop(context),
                      title: const AppText('播放列表'),
                      actions: [
                        if (_snapshot case final snapshot?)
                          SPPopupMenuButton<String>(
                            icon: const Icon(SPIcons.more),
                            itemBuilder: (_) => _actions(snapshot.playlist),
                            onSelected: (action) =>
                                _manage(snapshot.playlist, action),
                          ),
                      ],
                    ),
                    body: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        if (widget.playlistId != null)
                          DecoratedBox(
                            decoration: BoxDecoration(
                              gradient: _headerScrim(context),
                            ),
                            child: Padding(
                              padding: EdgeInsets.only(
                                left: widget.sidebarInset,
                              ),
                              child: _snapshot == null
                                  ? const SizedBox(height: 8)
                                  : _header(_snapshot!),
                            ),
                          ),
                        Expanded(
                          child: Padding(
                            padding: EdgeInsets.only(left: widget.sidebarInset),
                            child: DirectoryScrollView(
                              controller: _scroll,
                              builder: (controller) {
                                if (widget.playlistId == null) {
                                  if (_lists.isEmpty && _error == null) {
                                    return ListView(
                                      controller: controller,
                                      children: const [
                                        ImmersiveEmptyState(
                                          icon: SPIcons.list,
                                          title: '暂无播放列表',
                                          description: '右键作品或单集封面，创建你的第一个播放列表。',
                                        ),
                                      ],
                                    );
                                  }
                                  return ListView.builder(
                                    controller: controller,
                                    padding: FilmLibraryListTile.padding,
                                    itemCount: _lists.length,
                                    itemBuilder: (_, i) {
                                      final list = _lists[i];
                                      return FilmLibraryListTile(
                                        key: ValueKey(list.id),
                                        onMenu: (position) =>
                                            _coverMenu(list, position),
                                        cover: list.artwork == null
                                            ? const Icon(SPIcons.list)
                                            : FilmWatchOverlay(
                                                store: widget.catalog.store,
                                                workId: list.artworkWorkId,
                                                sourceId:
                                                    list.artworkSourceId ??
                                                    list.sourceId,
                                                path: list.artworkPath,
                                                spoilerSensitive:
                                                    list.artworkSensitive,
                                                canReveal: false,
                                                child: FilmArtwork(
                                                  cache: widget.catalog.images,
                                                  path: list.artwork,
                                                  target: list.artworkTarget,
                                                  width: 96,
                                                  height: 54,
                                                  aspectRatio: 16 / 9,
                                                ),
                                              ),
                                        title: Text(list.name),
                                        subtitle: Text(
                                          '${list.crossSource ? context.l10n.text('跨来源') : list.sourceName} · ${context.l10n.format('成员数量：{count}', {'count': list.count})}${list.readOnly ? ' · ${context.l10n.text('只读镜像')}' : ''}',
                                        ),
                                        onTap: () => _open(list.id),
                                        trailing: SPPopupMenuButton<String>(
                                          itemBuilder: (_) => _actions(list),
                                          onSelected: (action) =>
                                              _manage(list, action),
                                        ),
                                      );
                                    },
                                  );
                                }
                                final snapshot = _snapshot;
                                if (snapshot == null) {
                                  return ListView(controller: controller);
                                }
                                if (snapshot.entries.isEmpty) {
                                  return ListView(
                                    controller: controller,
                                    children: [
                                      ImmersiveEmptyState(
                                        icon: SPIcons.list,
                                        title: '播放列表为空',
                                        description: snapshot.playlist.readOnly
                                            ? '只读镜像'
                                            : '右键作品或单集封面，将内容加入此播放列表。',
                                      ),
                                    ],
                                  );
                                }
                                if (snapshot.playlist.readOnly) {
                                  return ListView.builder(
                                    controller: controller,
                                    padding: const EdgeInsets.fromLTRB(
                                      16,
                                      12,
                                      16,
                                      0,
                                    ),
                                    itemCount: snapshot.entries.length,
                                    itemBuilder: (_, i) => _row(snapshot, i),
                                  );
                                }
                                return ReorderableListView.builder(
                                  scrollController: controller,
                                  padding: const EdgeInsets.fromLTRB(
                                    16,
                                    12,
                                    16,
                                    0,
                                  ),
                                  buildDefaultDragHandles: false,
                                  proxyDecorator: (child, index, animation) {
                                    _dragProxyBuilt = true;
                                    return _PlaylistDragProxy(
                                      onRemoved: _finishDrag,
                                      child: spReorderProxy(
                                        child,
                                        index,
                                        animation,
                                      ),
                                    );
                                  },
                                  onReorderItem: _reorder,
                                  onReorderStart: _beginDrag,
                                  itemCount: snapshot.entries.length,
                                  itemBuilder: (_, i) => _row(snapshot, i),
                                );
                              },
                            ),
                          ),
                        ),
                      ],
                    ),
                    bottomNavigationBar: _selection.isEmpty
                        ? null
                        : _selectionBar(),
                  ),
          ),
        ],
      );
    },
  );
  Color _headerScrimTop(BuildContext context) =>
      Theme.of(context).colorScheme.surface.withValues(alpha: .72);

  /// 全宽页头底色在列表前淡出，避免卡片边界把背景和滚动区分开。
  LinearGradient _headerScrim(BuildContext context) {
    final tint = Theme.of(context).colorScheme.surface;
    return LinearGradient(
      begin: Alignment.topCenter,
      end: Alignment.bottomCenter,
      colors: [
        tint.withValues(alpha: .72),
        tint.withValues(alpha: .46),
        tint.withValues(alpha: .18),
        tint.withValues(alpha: 0),
      ],
      stops: const [0, .38, .76, 1],
    );
  }

  Widget _header(FilmPlaylistSnapshot snapshot) {
    final theme = Theme.of(context);
    final entries = snapshot.entries;
    final available = entries.where((e) => e.available).length;
    final works =
        entries.map((e) => e.workId).whereType<int>().toSet().length +
        entries.where((e) => e.workId == null).length;
    final cover = (_entriesBeforeDrop ?? entries)
        .where((e) => (e.artwork ?? '').isNotEmpty)
        .firstOrNull;
    final meta = [
      snapshot.playlist.crossSource
          ? context.l10n.text('跨来源')
          : snapshot.playlist.sourceName,
      context.l10n.format('{count} 项', {'count': entries.length}),
      context.l10n.format('{count} 部作品', {'count': works}),
    ].join(' · ');
    final actionsBlocked = _playbackActionsBlocked;
    final playable = available > 0 && !actionsBlocked;
    final info = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: Text(
                snapshot.playlist.name,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.titleLarge,
              ),
            ),
            if (snapshot.playlist.readOnly) ...[
              const SizedBox(width: 8),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                decoration: BoxDecoration(
                  color: theme.colorScheme.primaryContainer,
                  borderRadius: AppTheme.pillRadius,
                ),
                child: AppText(
                  '只读镜像',
                  style: theme.textTheme.labelSmall?.copyWith(
                    color: theme.colorScheme.onPrimaryContainer,
                  ),
                ),
              ),
            ],
          ],
        ),
        const SizedBox(height: 4),
        Wrap(
          spacing: 8,
          runSpacing: 4,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Text(meta, style: theme.textTheme.bodySmall),
            if (available < entries.length)
              Text(
                context.l10n.format('{count} 项不可用', {
                  'count': entries.length - available,
                }),
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.error,
                ),
              ),
          ],
        ),
        if (snapshot.playlist.error case final error?) ...[
          const SizedBox(height: 4),
          AppText(
            filmCatalogErrorText(error),
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.error,
            ),
          ),
        ],
        const SizedBox(height: 14),
        _playbackActions(
          Wrap(
            spacing: AppTheme.controlGap,
            runSpacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              FilmDetailPlayButton(
                buttonKey: const Key('playlist-play-all'),
                label: const AppText('全部播放'),
                onPressed: playable ? () => _playAll() : null,
              ),
              SPButton(
                controlKey: const Key('playlist-shuffle'),
                minimumHeight: 44,
                icon: Icon(
                  SPIcons.shuffle,
                  size: 16,
                  color: actionsBlocked
                      ? theme.colorScheme.onSurface.withValues(alpha: .38)
                      : theme.colorScheme.primary,
                ),
                label: const AppText('随机播放'),
                onPressed: playable ? () => _playAll(shuffle: true) : null,
              ),
              Semantics(
                toggled: _loop,
                child: SPButton(
                  controlKey: const Key('playlist-loop'),
                  kind: _loop ? SPButtonKind.tonal : SPButtonKind.secondary,
                  minimumHeight: 44,
                  icon: Icon(
                    SPIcons.repeat,
                    size: 16,
                    color: actionsBlocked
                        ? theme.colorScheme.onSurface.withValues(alpha: .38)
                        : _loop
                        ? theme.colorScheme.onPrimaryContainer
                        : theme.colorScheme.primary,
                  ),
                  label: const AppText('循环播放'),
                  onPressed: actionsBlocked
                      ? null
                      : () {
                          if (!_busy) setState(() => _loop = !_loop);
                        },
                ),
              ),
            ],
          ),
        ),
      ],
    );
    Widget artwork() {
      final item = cover;
      final path = item?.artwork;
      final target = item?.display['artworkTarget'] as String? ?? 'w342';
      return ClipRRect(
        key: const Key('playlist-header-cover'),
        borderRadius: BorderRadius.circular(12),
        child: AnimatedSwitcher(
          duration: AppTheme.hoverDuration,
          child: KeyedSubtree(
            key: ValueKey((item?.id, path, target)),
            child: item == null || path == null || path.isEmpty
                ? ColoredBox(
                    color: theme.colorScheme.surfaceContainerHigh,
                    child: const Icon(SPIcons.list, size: 32),
                  )
                : FilmWatchOverlay(
                    store: widget.catalog.store,
                    resource: item.resource,
                    workId: item.workId,
                    sourceId: item.sourceId ?? snapshot.playlist.sourceId,
                    path: item.queueItem.versions.first.path,
                    spoilerSensitive: item.display['episodeArtwork'] == true,
                    showStatus: false,
                    canReveal: false,
                    child: FilmArtwork(
                      cache: widget.catalog.images,
                      path: path,
                      target: target,
                      aspectRatio: 16 / 9,
                      showCachedImmediately: true,
                    ),
                  ),
          ),
        ),
      );
    }

    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 16, 16, 20),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final scale = MediaQuery.textScalerOf(
            context,
          ).scale(1).clamp(1.0, 1.6);
          if (constraints.maxWidth < 820 * scale) {
            return Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                SizedBox(width: 128, height: 128 * 9 / 16, child: artwork()),
                const SizedBox(height: 12),
                info,
              ],
            );
          }
          return IntrinsicHeight(
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _IntrinsicFree(
                  child: AspectRatio(aspectRatio: 16 / 9, child: artwork()),
                ),
                const SizedBox(width: 16),
                Expanded(child: info),
              ],
            ),
          );
        },
      ),
    );
  }

  Widget _playbackActions(Widget child) => AnimatedSwitcher(
    duration: AppTheme.hoverDuration,
    layoutBuilder: (current, previous) => Stack(
      alignment: Alignment.topLeft,
      children: [
        for (final fading in previous)
          ExcludeSemantics(
            key: fading.key,
            child: ExcludeFocus(child: IgnorePointer(child: fading)),
          ),
        ?current,
      ],
    ),
    child: KeyedSubtree(key: ValueKey(_reordering), child: child),
  );

  /// 选择模式的底部操作条沿用播放条的全宽玻璃表面与顶部分隔线。
  Widget _selectionBar() => GlassSurface(
    level: GlassSurfaceLevel.raised,
    automaticBorder: false,
    showShadow: false,
    border: Border(
      top: BorderSide(color: Theme.of(context).glass.dividerColor),
    ),
    child: Padding(
      padding: EdgeInsets.fromLTRB(widget.sidebarInset + 16, 10, 16, 10),
      child: _selectionFooter(),
    ),
  );

  Widget _selectionFooter() => Wrap(
    alignment: WrapAlignment.spaceBetween,
    crossAxisAlignment: WrapCrossAlignment.center,
    spacing: 12,
    runSpacing: 8,
    children: [
      Text(
        context.l10n.format('已选 {count} 项', {'count': _selection.length}),
        style: Theme.of(context).textTheme.bodyMedium?.copyWith(
          color: Theme.of(context).colorScheme.onSurfaceVariant,
        ),
      ),
      Wrap(
        spacing: 8,
        runSpacing: 8,
        children: [
          SPButton(
            kind: SPButtonKind.secondary,
            minimumHeight: 36,
            onPressed: _busy ? null : _clearSelection,
            label: const AppText('取消选择'),
          ),
          SPButton(
            kind: SPButtonKind.primary,
            minimumHeight: 36,
            onPressed: _busy ? null : _removeSelected,
            label: const AppText('移除成员'),
          ),
        ],
      ),
    ],
  );

  Widget _row(FilmPlaylistSnapshot snapshot, int index) {
    final entry = snapshot.entries[index];
    final versions = entry.currentVersions ?? entry.versions;
    final info = [
      ?entry.sourceName,
      if (entry.year != null) '${entry.year}',
      if (entry.season != null)
        'S${entry.season.toString().padLeft(2, '0')}${entry.episode == null ? '' : 'E${entry.episode.toString().padLeft(2, '0')}'}',
      if (entry.pinnedPath != null) versions.first.name,
      if (!entry.available) context.l10n.text('不可用'),
    ].join(' · ');
    final episode = entry.display['episodeTitle'] as String?;
    final selected = _selection.contains(entry.id);
    return Material(
      key: ValueKey(entry.id),
      color: Colors.transparent,
      borderRadius: AppTheme.controlRadius,
      clipBehavior: Clip.antiAlias,
      child: SPTile(
        selected: selected,
        selectedColor: Theme.of(
          context,
        ).colorScheme.primary.withValues(alpha: .12),
        onTap: _selectionMode ? () => _toggleSelection(entry.id) : null,
        onSecondaryTapDown: (details) => _coverMenu(
          snapshot.playlist,
          details.globalPosition,
          entryId: entry.id,
        ),
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 72),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            child: Row(
              children: [
                Expanded(
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    // 选择模式下单击用于切换选中，双击不再播放。
                    onDoubleTap: _busy || _selectionMode
                        ? null
                        : () => _play(index),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(vertical: 9),
                      child: Row(
                        children: [
                          SizedBox(
                            width: 32,
                            child: Text(
                              '${index + 1}',
                              textAlign: TextAlign.center,
                            ),
                          ),
                          SizedBox(
                            width: 96,
                            height: 54,
                            child: ClipRRect(
                              borderRadius: BorderRadius.circular(8),
                              child: FilmWatchOverlay(
                                store: widget.catalog.store,
                                resource: entry.resource,
                                workId: entry.workId,
                                sourceId:
                                    entry.sourceId ??
                                    snapshot.playlist.sourceId,
                                path: versions.first.path,
                                spoilerSensitive:
                                    entry.display['episodeArtwork'] == true,
                                canReveal: false,
                                child: FilmArtwork(
                                  cache: widget.catalog.images,
                                  path: entry.artwork,
                                  target:
                                      entry.display['artworkTarget']
                                          as String? ??
                                      'w342',
                                  width: 96,
                                  height: 54,
                                  aspectRatio: 16 / 9,
                                ),
                              ),
                            ),
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Text(
                                  episode == null || episode.isEmpty
                                      ? entry.title
                                      : '${entry.title} · $episode',
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                ),
                                if (info.isNotEmpty)
                                  Text(
                                    info,
                                    maxLines: 2,
                                    overflow: TextOverflow.ellipsis,
                                    style: Theme.of(
                                      context,
                                    ).textTheme.bodySmall,
                                  ),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
                IconButton(
                  tooltip: context.l10n.text('播放此文件'),
                  onPressed: _playbackActionsBlocked
                      ? null
                      : () => _play(index),
                  icon: const Icon(SPIcons.play),
                ),
                if (!snapshot.playlist.readOnly) ...[
                  SPPopupMenuButton<String>(
                    icon: const Icon(SPIcons.more),
                    itemBuilder: (_) => [
                      if (!_selectionMode)
                        const PopupMenuItem(
                          value: 'select',
                          child: SPMenuItemContent(
                            icon: SPIcons.checklist,
                            child: AppText('选择'),
                          ),
                        ),
                      const PopupMenuItem(
                        value: 'remove',
                        child: SPMenuItemContent(
                          icon: SPIcons.delete,
                          child: AppText('移除成员'),
                        ),
                      ),
                    ],
                    onSelected: (value) async {
                      if (value == 'select') {
                        _beginSelection(entry.id);
                        return;
                      }
                      await _mutate(
                        () => widget.catalog.store.removePlaylistEntry(
                          snapshot.playlist.id,
                          entry.id,
                        ),
                      );
                      await _load();
                    },
                  ),
                  SPReorderHandle(
                    index: index,
                    enabled: !_busy && !_reordering && !_selectionMode,
                    tooltip: context.l10n.text('拖动排序'),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _PlaylistDragProxy extends StatefulWidget {
  const _PlaylistDragProxy({required this.child, required this.onRemoved});

  final Widget child;
  final VoidCallback onRemoved;

  @override
  State<_PlaylistDragProxy> createState() => _PlaylistDragProxyState();
}

class _PlaylistDragProxyState extends State<_PlaylistDragProxy> {
  @override
  Widget build(BuildContext context) => widget.child;

  @override
  void dispose() {
    // 浮层移除后才结束拖动，无移动或取消也走同一收尾路径。
    final onRemoved = widget.onRemoved;
    WidgetsBinding.instance.addPostFrameCallback((_) => onRemoved());
    super.dispose();
  }
}

Future<String?> _playlistName(
  BuildContext context,
  String initial,
  String title,
) async {
  final controller = TextEditingController(text: initial);
  final result = await showGlassDialog<String>(
    context: context,
    builder: (ctx) => SPDialog(
      title: AppText(title),
      content: SizedBox(
        width: 420,
        child: TextField(
          controller: controller,
          autofocus: true,
          contextMenuBuilder: buildSPTextSelectionMenu,
          decoration: InputDecoration(
            prefixIcon: const Icon(SPIcons.edit),
            labelText: ctx.l10n.text('播放列表名称'),
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(ctx).pop(),
          child: const AppText('取消'),
        ),
        FilledButton(
          onPressed: () => Navigator.of(ctx).pop(controller.text),
          child: const AppText('保存'),
        ),
      ],
    ),
  );
  controller.dispose();
  return result;
}

/// 封面不参与 IntrinsicHeight 测量，页头行高只由右侧信息列决定。
class _IntrinsicFree extends SingleChildRenderObjectWidget {
  const _IntrinsicFree({required super.child});

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderIntrinsicFree();
}

class _RenderIntrinsicFree extends RenderProxyBox {
  @override
  double computeMinIntrinsicWidth(double height) => 0;

  @override
  double computeMaxIntrinsicWidth(double height) => 0;

  @override
  double computeMinIntrinsicHeight(double width) => 0;

  @override
  double computeMaxIntrinsicHeight(double width) => 0;
}
