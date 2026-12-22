import 'film_watch_overlay.dart';
import 'film_card_glass.dart';
import 'skeleton_scope.dart';
import 'package:flutter/material.dart';

import '../../data/models/media_library_item.dart';
import '../../data/models/film_catalog_item.dart';
import '../controllers/film_catalog_controller.dart';
import '../localization/app_localizations.dart';
import 'film_artwork.dart';
import 'film_library_layout.dart';
import '../theme/app_theme.dart';
import 'sp_icons.dart';
import 'film_play_icon.dart';
import 'film_poster_wall.dart';

class FilmContinueCard extends StatefulWidget {
  static const landscapeWidth = 300.0;
  static const landscapeHeight = 220.0;
  const FilmContinueCard({
    super.key,
    required this.catalog,
    required this.record,
    required this.onTap,
    this.positionMs,
    this.durationMs,
    this.onMenu,
    this.reorderHandle,
    this.poster = false,
    this.posterHasEpisode,
    this.listTile = false,
  });
  final FilmCatalogController catalog;
  final MediaLibraryRecord record;
  final int? positionMs, durationMs;
  final VoidCallback onTap;
  final ValueChanged<Offset>? onMenu;
  final Widget? reorderHandle;
  final bool poster;
  final bool? posterHasEpisode;
  final bool listTile;
  @override
  State<FilmContinueCard> createState() => _FilmContinueCardState();
}

class _FilmContinueCardState extends State<FilmContinueCard> {
  late Future<Map<String, dynamic>> _metadata;
  late final _initialEpisodeRow = widget.posterHasEpisode;
  late final _initialProgressRow = widget.positionMs != null;
  @override
  void initState() {
    super.initState();
    widget.catalog.store.dataChanges.addListener(_changed);
    _metadata = _load();
  }

  @override
  void didUpdateWidget(FilmContinueCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.catalog != widget.catalog) {
      oldWidget.catalog.store.dataChanges.removeListener(_changed);
      widget.catalog.store.dataChanges.addListener(_changed);
    }
    if (oldWidget.record.item.stableKey != widget.record.item.stableKey ||
        oldWidget.catalog != widget.catalog ||
        oldWidget.poster != widget.poster) {
      _metadata = _load();
    }
  }

  void _changed() {
    if (mounted) {
      setState(() {
        _metadata = _load();
      });
    }
  }

  @override
  void dispose() {
    widget.catalog.store.dataChanges.removeListener(_changed);
    super.dispose();
  }

  Future<Map<String, dynamic>> _load() async {
    final store = widget.catalog.store;
    final item = widget.record.item;
    final resource = await store.resourceAt(
      item.sourceId,
      item.discRootPath ?? item.targetPath,
    );
    final work = resource?.workId == null
        ? null
        : await store.work(resource!.workId!);
    final season = resource?.season == null || work == null
        ? null
        : await store.season(work.id, resource!.season!);
    final episode = (season?['episodes'] as List?)
        ?.where((e) => e['episode_number'] == resource?.episode)
        .firstOrNull;
    final customPoster = resource?.metadataOverrides['poster_path'];
    final still = widget.poster ? null : episode?['still_path'];
    final backdrop = widget.poster ? null : work?.backdropPath;
    return {
      'resource': resource,
      'title':
          resource?.metadataOverrides['title'] ??
          (resource?.usesResourceWatch == true
              ? item.name
              : work?.title ?? item.name),
      'path': customPoster ?? still ?? backdrop ?? work?.posterPath,
      'artworkFallbackTarget': customPoster != null
          ? null
          : still != null
          ? 'w300'
          : backdrop != null
          ? 'w780'
          : null,
      'season': resource?.season,
      'episode': resource?.episode,
      'episodeTitle': resource?.metadataOverrides['title'] ?? episode?['name'],
      'spoilerSensitive':
          !widget.poster &&
          resource?.season != null &&
          resource?.episode != null,
    };
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<Map<String, dynamic>>(
    future: _metadata,
    builder: (context, snapshot) {
      final data = snapshot.data ?? {'title': widget.record.item.name};
      final artworkPath = data['path'] as String?;
      final fallbackTarget = data['artworkFallbackTarget'] as String?;
      final artwork = FilmWatchOverlay(
        hoverSurface: !widget.listTile,
        store: widget.catalog.store,
        resource: data['resource'] as FilmResource?,
        canReveal: false,
        spoilerSensitive: data['spoilerSensitive'] == true,
        fallbackFraction:
            widget.positionMs != null && (widget.durationMs ?? 0) > 0
            ? (widget.positionMs! / widget.durationMs!).clamp(0.0, 1.0)
            : null,
        sourceId: widget.record.item.sourceId,
        path: widget.record.item.targetPath,
        child: ClipRect(
          child: FilmArtwork(
            cache: widget.catalog.images,
            path: artworkPath,
            fallbackPath: fallbackTarget == null ? null : artworkPath,
            fallbackTarget: fallbackTarget ?? 'w342',
            width: double.infinity,
            height: double.infinity,
            borderRadius: 0,
            placeholder: const SizedBox.shrink(),
          ),
        ),
      );
      final menu = widget.onMenu;
      final menuButton = menu == null
          ? null
          : Builder(
              builder: (buttonContext) => IconButton(
                tooltip: context.l10n.text('更多操作'),
                icon: const Icon(SPIcons.more),
                // 信息区内沿用剧集卡片的 32px 按钮规格。
                iconSize: widget.listTile ? null : 18,
                padding: widget.listTile ? null : EdgeInsets.zero,
                constraints: widget.listTile
                    ? null
                    : const BoxConstraints.tightFor(width: 32, height: 32),
                onPressed: () {
                  final box = buttonContext.findRenderObject()! as RenderBox;
                  menu(box.localToGlobal(Offset(0, box.size.height)));
                },
              ),
            );
      final episode = data['season'] == null
          ? null
          : '${context.l10n.format('第 {season} 季', {'season': data['season']})} · ${context.l10n.format('第 {episode} 集', {'episode': data['episode']})}${data['episodeTitle'] == null ? '' : ' · ${data['episodeTitle']}'}';
      final played = widget.positionMs != null
          ? context.l10n.format('已播放 {time}', {
              'time': Duration(
                milliseconds: widget.positionMs!,
              ).toString().split('.').first,
            })
          : null;
      if (widget.listTile) {
        final details = [?episode, ?played].join(' · ');
        return SkeletonLoadBoundary(
          ready: snapshot.connectionState == ConnectionState.done,
          child: FilmLibraryListTile(
            cover: Stack(
              fit: StackFit.expand,
              children: [
                artwork,
                const Center(
                  child: SizedBox.square(
                    dimension: 28,
                    child: FittedBox(child: FilmPlayIcon()),
                  ),
                ),
              ],
            ),
            title: Text(
              data['title'] as String,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
            subtitle: details.isEmpty
                ? null
                : Text(details, maxLines: 1, overflow: TextOverflow.ellipsis),
            trailing: switch (widget.reorderHandle) {
              final handle? => Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  ?menuButton,
                  IconTheme(data: IconTheme.of(context), child: handle),
                ],
              ),
              null => menuButton,
            },
            onMenu: menu,
            onTap: widget.onTap,
          ),
        );
      }
      final cover = FilmPosterHover(
        borderRadius: AppTheme.stillRadius,
        child: Stack(
          fit: StackFit.expand,
          children: [
            artwork,
            const Center(child: FilmPlayIcon()),
          ],
        ),
      );
      final initialEpisodeRow = _initialEpisodeRow;
      // 同一排卡片固定行数，封面高度与播放标记不随有无季集变化。
      // 等待资料期间，可能有季集的卡片先空出第一行，避免文字换行跳动；
      // 海报墙有骨架遮住文字，未知时按无季集排版。
      final waitsEpisode =
          !snapshot.hasData &&
          snapshot.connectionState != ConnectionState.done &&
          (initialEpisodeRow ?? !widget.poster);
      final firstLine = episode ?? (waitsEpisode ? null : played) ?? '\u00a0';
      final showPlayed = widget.poster && _initialProgressRow;
      final secondLine = episode != null || waitsEpisode
          ? played ?? '\u00a0'
          : '\u00a0';
      // 首帧为空的行只占位，不画骨架条，避免加载条出现后又消失。
      Widget label(Widget child, double? width) =>
          widget.poster && width != null
          ? FilmPosterLabel(
              placeholderWidthFactor: initialEpisodeRow == null ? null : width,
              child: child,
            )
          : child;

      return SkeletonLoadBoundary(
        ready: snapshot.connectionState == ConnectionState.done,
        child: GestureDetector(
          onSecondaryTapDown: menu == null
              ? null
              : (details) => menu(details.globalPosition),
          child: Card(
            margin: EdgeInsets.zero,
            color: Colors.transparent,
            clipBehavior: Clip.none,
            borderOnForeground: false,
            child: InkWell(
              hoverColor: Colors.transparent,
              borderRadius: AppTheme.stillRadius,
              onTap: widget.onTap,
              child: FilmCardGlass(
                borderRadius: AppTheme.stillRadius,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(
                      child: widget.poster
                          ? SkeletonRegion(
                              borderRadius: AppTheme.stillRadius,
                              child: cover,
                            )
                          : cover,
                    ),
                    Padding(
                      padding: const EdgeInsetsDirectional.fromSTEB(
                        12,
                        10,
                        6,
                        10,
                      ),
                      child: Row(
                        children: [
                          Expanded(
                            child: Column(
                              crossAxisAlignment: initialEpisodeRow == null
                                  ? CrossAxisAlignment.start
                                  : CrossAxisAlignment.stretch,
                              children: [
                                label(
                                  Text(
                                    data['title'] as String,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: Theme.of(
                                      context,
                                    ).textTheme.titleSmall,
                                  ),
                                  .78,
                                ),
                                label(
                                  Text(
                                    firstLine,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: Theme.of(
                                      context,
                                    ).textTheme.bodySmall,
                                  ),
                                  initialEpisodeRow != true &&
                                          !_initialProgressRow
                                      ? null
                                      : .58,
                                ),
                                if (showPlayed)
                                  label(
                                    Text(
                                      secondLine,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: Theme.of(
                                        context,
                                      ).textTheme.bodySmall,
                                    ),
                                    initialEpisodeRow == true ? .48 : null,
                                  ),
                              ],
                            ),
                          ),
                          if (menuButton != null) ...[
                            const SizedBox(width: 4),
                            menuButton,
                          ],
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
    },
  );
}
