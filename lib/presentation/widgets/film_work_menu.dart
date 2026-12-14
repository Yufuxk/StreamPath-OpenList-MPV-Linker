import 'sp_icons.dart';
import 'film_metadata_editor.dart';
import '../../data/models/film_metadata_edit.dart';
import 'video_cache_widgets.dart';
import 'sp_menu.dart';
import 'film_collection_dialog.dart';
import 'film_relation_dialog.dart';
import 'film_watch_menu.dart';
import 'film_playlist_dialog.dart';
import '../../data/models/film_playlist.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../../data/models/media_source.dart';

import '../../data/models/film_catalog_item.dart';
import '../controllers/film_catalog_controller.dart';
import '../localization/app_text.dart';
import '../state/app_state.dart';
import '../theme/app_theme.dart';
import 'sp_notice.dart';
import 'film_match_dialog.dart';

enum _WorkAction {
  metadata,
  cache,
  watched,
  unwatched,
  favorite,
  refresh,
  correct,
  collection,
  relations,
  playlist,
  addPlaylist,
  remove,
}

Future<void> refreshFilmWork(
  AppState app,
  FilmCatalogController catalog,
  FilmWork work, {
  String? sourceId,
}) async {
  final owner =
      sourceId ??
      catalog.sourceId ??
      work.metadata['server_source_id'] as String?;
  if (owner != null && app.mediaSourceKind(owner).isMediaServer) {
    if (await app.refreshServerWork(owner, work.id)) return;
    throw const FilmCatalogException('sourceFileMissing');
  }
  await catalog.matcher.refresh(work);
}

/// 作品封面共用原资源菜单的材质与作品操作。
Future<void> showFilmWorkMenu(
  BuildContext context, {
  required FilmCatalogController catalog,
  required FilmWork work,
  required Offset position,
  bool refreshing = false,
  String? relationSeriesId,
  Future<void> Function()? onRefresh,
  Future<void> Function()? onRemove,
}) async {
  final overlay = Overlay.of(context).context.findRenderObject()! as RenderBox;
  var favorite = false;
  var watchable = false;
  var playlistable = false;
  var cacheable = false;
  final loaded = await catalog.run(() async {
    favorite = await catalog.store.isFavorite(work.id);
    final resources = await catalog.store.resources(
      workId: work.id,
      sourceId: catalog.sourceId,
      mainLibrary: catalog.mainLibrary,
    );
    cacheable = resources.any(
      (r) => !r.sourceId.startsWith('local:') && r.availability == 'present',
    );
    watchable = resources.any((r) => r.canMarkWatched);
    playlistable = resources.any(
      (r) =>
          r.availability == 'present' &&
          (r.mediaKind == 'video' || r.mediaKind == 'strm') &&
          (r.type == FilmMediaType.movie ||
              r.season != null && r.episode != null),
    );
  }, clearError: false);
  if (!context.mounted) return;
  if (!loaded) {
    ScaffoldMessenger.of(context).showSnackBar(
      SPNotice(content: AppText(filmCatalogErrorText(catalog.error!))),
    );
    return;
  }
  final local = overlay.globalToLocal(position);
  final action = await showSPMenu<_WorkAction>(
    context: context,
    color: AppTheme.dropdownMenuColor(Theme.of(context)),
    shape: RoundedRectangleBorder(borderRadius: AppTheme.dropdownBorderRadius),
    position: RelativeRect.fromRect(
      Rect.fromLTWH(local.dx, local.dy, 0, 0),
      Offset.zero & overlay.size,
    ),
    items: [
      const PopupMenuItem(
        value: _WorkAction.metadata,
        child: SPMenuItemContent(
          icon: SPIcons.settings,
          child: AppText('编辑元数据…'),
        ),
      ),
      PopupMenuItem(
        enabled: cacheable,
        value: _WorkAction.cache,
        child: SPMenuItemContent(
          icon: SPIcons.download,
          child: AppText('缓存视频…'),
        ),
      ),
      const PopupMenuItem(
        value: _WorkAction.relations,
        child: SPMenuItemContent(icon: SPIcons.link, child: AppText('管理作品关联')),
      ),
      if (onRemove != null)
        const PopupMenuItem(
          value: _WorkAction.remove,
          child: SPMenuItemContent(
            icon: SPIcons.delete,
            child: AppText('移除成员'),
          ),
        ),
      if (onRemove == null) ...[
        const PopupMenuItem(
          value: _WorkAction.collection,
          child: SPMenuItemContent(
            icon: SPIcons.library,
            child: AppText('加入合集'),
          ),
        ),
        if (watchable) ...[
          const PopupMenuItem(
            value: _WorkAction.watched,
            child: SPMenuItemContent(
              icon: SPIcons.view,
              child: AppText('标记已看完'),
            ),
          ),
          const PopupMenuItem(
            value: _WorkAction.unwatched,
            child: SPMenuItemContent(
              icon: SPIcons.hide,
              child: AppText('标记未观看'),
            ),
          ),
        ],
        PopupMenuItem(
          value: _WorkAction.favorite,
          child: SPMenuItemContent(
            icon: favorite ? SPIcons.favoriteFill : SPIcons.favorite,
            child: AppText(favorite ? '取消收藏' : '收藏'),
          ),
        ),
        PopupMenuItem(
          value: _WorkAction.refresh,
          enabled: !refreshing,
          child: const SPMenuItemContent(
            icon: SPIcons.refresh,
            child: AppText('刷新元数据'),
          ),
        ),
        const PopupMenuItem(
          value: _WorkAction.correct,
          child: SPMenuItemContent(
            icon: SPIcons.manageSearch,
            child: AppText('纠正作品匹配'),
          ),
        ),
      ],
      PopupMenuItem(
        value: _WorkAction.playlist,
        enabled: playlistable,
        child: const SPMenuItemContent(
          icon: SPIcons.list,
          child: AppText('以本作品创建播放列表'),
        ),
      ),
      PopupMenuItem(
        value: _WorkAction.addPlaylist,
        enabled: playlistable,
        child: const SPMenuItemContent(
          icon: SPIcons.add,
          child: AppText('加入播放列表…'),
        ),
      ),
    ],
  );
  if (!context.mounted || action == null) return;
  if (action == _WorkAction.metadata) {
    await showFilmMetadataEditor(
      context,
      catalog,
      FilmMetadataTarget.work(work.id),
    );
    return;
  }
  if (action == _WorkAction.cache) {
    await showVideoCacheDialog(
      context,
      catalog,
      FilmPlaylistScope.work(work.id),
      title: work.title,
    );
    return;
  }
  if (action == _WorkAction.playlist || action == _WorkAction.addPlaylist) {
    await showFilmPlaylistDialog(
      context,
      catalog,
      FilmPlaylistScope.work(work.id),
      create: action == _WorkAction.playlist,
      title: work.title,
    );
    return;
  }
  if (action == _WorkAction.remove) {
    await onRemove!();
    return;
  }
  if (action == _WorkAction.relations) {
    await showFilmRelationDialog(
      context,
      catalog: catalog,
      work: work,
      seriesId: relationSeriesId,
    );
    return;
  }
  if (action == _WorkAction.collection) {
    await showAddToFilmCollection(context, catalog, work.id);
    return;
  }
  if (action == _WorkAction.watched || action == _WorkAction.unwatched) {
    final resources = await catalog.store.resources(
      workId: work.id,
      sourceId: catalog.sourceId,
      mainLibrary: catalog.mainLibrary,
      enabledOnly: true,
    );
    if (context.mounted) {
      await markFilmWatch(context, resources, action == _WorkAction.watched);
    }
    return;
  }
  if (action == _WorkAction.correct) {
    List<FilmResource> resources = [];
    final ok = await catalog.run(() async {
      resources = await catalog.store.resources(
        workId: work.id,
        sourceId: catalog.sourceId,
        mainLibrary: catalog.mainLibrary,
        enabledOnly: true,
      );
    });
    if (!context.mounted) return;
    if (!ok) {
      ScaffoldMessenger.of(context).showSnackBar(
        SPNotice(content: AppText(filmCatalogErrorText(catalog.error!))),
      );
      return;
    }
    if (ok && resources.isNotEmpty) {
      await showFilmMatchDialog(
        context,
        catalog,
        resources.first,
        initialResources: resources,
      );
    }
    return;
  }
  if (action == _WorkAction.refresh && onRefresh != null) {
    await onRefresh();
    return;
  }
  final ok = await catalog.run(
    () => action == _WorkAction.favorite
        ? catalog.store.setFavorite(work.id, !favorite)
        : refreshFilmWork(context.read<AppState>(), catalog, work),
  );
  if (!ok && context.mounted) {
    ScaffoldMessenger.of(context).showSnackBar(
      SPNotice(content: AppText(filmCatalogErrorText(catalog.error!))),
    );
  }
}
