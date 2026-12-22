import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../data/local/film_catalog_store.dart';
import '../../data/models/film_catalog_item.dart';
import '../../data/models/film_relation.dart';
import '../../data/models/media_library_item.dart';
import '../controllers/film_catalog_controller.dart';
import '../localization/app_localizations.dart';
import '../localization/app_text.dart';
import '../state/app_state.dart';
import '../theme/app_theme.dart';
import '../widgets/adaptive_film_backdrop.dart';
import '../widgets/cinematic_states.dart';
import '../widgets/film_artwork.dart';
import '../widgets/film_featured_showcase.dart';
import '../widgets/film_navigation_button.dart';
import '../widgets/film_poster_wall.dart';
import '../widgets/film_relation_data.dart';
import '../widgets/film_shelf.dart';
import '../widgets/film_work_menu.dart';
import '../widgets/skeleton_scope.dart';
import '../widgets/sp_icons.dart';
import '../widgets/sp_menu.dart';
import '../widgets/sp_notice.dart';
import '../widgets/transition_content.dart';
import 'film_detail_page.dart';

class FilmRelationShelf extends StatelessWidget {
  const FilmRelationShelf({
    super.key,
    required this.catalog,
    required this.work,
    required this.onOpen,
    required this.onShowAll,
  });

  final FilmCatalogController catalog;
  final FilmWork work;
  final void Function(FilmRelationWork, bool) onOpen;
  final ValueChanged<FilmSeries?> onShowAll;

  @override
  Widget build(BuildContext context) {
    final detailShowingSkeleton = SkeletonScope.isShowingOf(context);
    return FilmRelationData(
      catalog: catalog,
      anchor: work.identity,
      preview: true,
      includeCrossLibraryManual: true,
      builder: (snapshot, failed, _) => SkeletonScope(
        ready: !detailShowingSkeleton && (snapshot != null || failed),
        minimumDuration: const Duration(milliseconds: 120),
        child: snapshot == null ? const SizedBox.shrink() : _shelf(snapshot),
      ),
    );
  }

  Widget _shelf(FilmRelationSnapshot snapshot) {
    final group = snapshot.selectedSeries;
    final series = [
      for (final member in snapshot.members)
        (member.target, member.automatic && !member.manual),
    ];
    final related = [
      for (final edge in snapshot.relations)
        if (edge.target.available || !catalog.store.filmRelationsAvailableOnly)
          (
            edge.target,
            snapshot.automaticRelations.contains(edge.target.identity),
          ),
    ];
    if (snapshot.hasCrossLibraryManual && related.isEmpty) {
      return Column(
        children: [
          if (series.isNotEmpty) _shelfGroup(series, group),
          Align(
            alignment: AlignmentDirectional.centerEnd,
            child: FilmShowAllButton(
              onPressed: () => onShowAll(null),
              label: '查看关联',
            ),
          ),
        ],
      );
    }
    if (series.isEmpty && related.isEmpty) return const SizedBox.shrink();
    if (series.isEmpty) return _shelfGroup(related, null);
    if (related.isEmpty) return _shelfGroup(series, group);
    return Column(
      children: [_shelfGroup(series, group), _shelfGroup(related, null)],
    );
  }

  Widget _shelfGroup(List<(FilmRelationWork, bool)> rows, FilmSeries? group) {
    final title = group == null ? '关联作品' : '系列作品';
    return Padding(
      padding: const EdgeInsets.only(top: 24, bottom: 24),
      child: FilmShelf(
        title: title,
        compactHeading: true,
        count: rows.length,
        showAllLabel: group == null ? '查看关联' : '查看系列',
        onShowAll: () => onShowAll(group),
        skeletonHeading: true,
        builder: (context, index) {
          final (target, verified) = rows[index];
          final item = target.work;
          if (item == null || !target.available) {
            return Column(
              key: ValueKey(target.identity),
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Flexible(
                  child: AspectRatio(
                    aspectRatio: 2 / 3,
                    child: SkeletonRegion(
                      borderRadius: AppTheme.workPosterRadius,
                      child: FilmArtwork(
                        cache: catalog.images,
                        path: item?.posterPath,
                        borderRadius: 17,
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 6),
                if (item != null)
                  FilmPosterLabel(
                    child: Text(
                      item.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                FilmPosterLabel(
                  child: AppText(
                    '当前来源不可用',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ],
            );
          }
          return SkeletonInteractionBoundary(
            key: ValueKey(target.identity),
            child: FilmWorkCard(
              store: catalog.store,
              sourceIds:
                  activeFilmRelationSources(
                        context.read<AppState?>(),
                        mainLibrary: catalog.mainLibrary,
                      )
                      ?.where(
                        (id) =>
                            catalog.sourceId == null || id == catalog.sourceId,
                      )
                      .toSet(),
              work: item,
              cache: catalog.images,
              onTap: () => onOpen(target, verified),
              onMenu: (position) => showFilmWorkMenu(
                context,
                catalog: catalog,
                work: item,
                position: position,
              ),
            ),
          );
        },
      ),
    );
  }
}

Future<void> openFilmRelationWork(
  BuildContext context, {
  required FilmCatalogController catalog,
  required FilmRelationWork target,
  required bool verified,
  required Future<void> Function(MediaLibraryItem) onOpenItem,
  ValueChanged<MediaLibraryRecord>? onContinueSelected,
  void Function(MediaLibraryRecord, Offset)? onContinueMenu,
}) async {
  final origin = ModalRoute.of(context);
  FilmWork? work;
  String? error;
  await catalog.run(() async {
    work = await catalog.store.availableRelationWork(
      target.identity,
      sourceId: catalog.sourceId,
      sourceIds: activeFilmRelationSources(
        context.read<AppState?>(),
        mainLibrary: catalog.mainLibrary,
      ),
      verified: verified,
    );
  }, onError: (code) => error = filmCatalogErrorText(code));
  if (!context.mounted || origin?.isCurrent != true) return;
  final available = work;
  if (available == null) {
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SPNotice(content: AppText(error ?? '当前来源不可用')));
    return;
  }
  final chrome = context.read<ValueNotifier<double?>?>();
  final previous = chrome?.value;
  chrome?.value = 0;
  final route = MaterialPageRoute<void>(
    builder: (_) => StreamPathTransitionContent(
      shellBuilder: (_) => const StreamPathPageShell(),
      contentBuilder: (_) => FilmDetailPage(
        catalog: catalog,
        workId: available.id,
        initialWork: available,
        onOpenItem: onOpenItem,
        onContinueSelected: onContinueSelected,
        onContinueMenu: onContinueMenu,
      ),
    ),
  );
  await Navigator.of(context).push(route);
  await route.completed;
  if (context.mounted && origin?.isCurrent == true) chrome?.value = previous;
}

class FilmSeriesPage extends StatefulWidget {
  const FilmSeriesPage({
    super.key,
    required this.catalog,
    required this.work,
    required this.initialSeries,
    required this.onOpenItem,
    this.initialBackdrop,
    this.directOnly = false,
    this.onContinueSelected,
    this.onContinueMenu,
  });
  final FilmCatalogController catalog;
  final FilmWork work;
  final FilmSeries? initialSeries;
  final FilmBackdropSnapshot? initialBackdrop;
  final bool directOnly;
  final Future<void> Function(MediaLibraryItem) onOpenItem;
  final ValueChanged<MediaLibraryRecord>? onContinueSelected;
  final void Function(MediaLibraryRecord, Offset)? onContinueMenu;

  @override
  State<FilmSeriesPage> createState() => _FilmSeriesPageState();
}

class _FilmSeriesPageState extends State<FilmSeriesPage> {
  late String? _seriesId = widget.initialSeries?.id;
  ({String seriesId, List<String> previous, List<String> order})? _pendingOrder;
  bool _saving = false, _playing = false, _dragging = false;
  final _holdRelations = ValueNotifier(false);

  @override
  void dispose() {
    _holdRelations.dispose();
    super.dispose();
  }

  FilmCatalogController get _catalog => widget.catalog;

  Future<void> _reorder(
    FilmRelationSnapshot snapshot,
    List<_SeriesRow> rows,
    int from,
    int to,
    VoidCallback retry,
  ) async {
    if (_saving || from == to) return;
    final series = snapshot.selectedSeries!;
    final visible = [for (final row in rows) row.work.identity];
    final reordered = List<String>.of(visible);
    reordered.insert(to, reordered.removeAt(from));
    final visibleIds = visible.toSet();
    var next = 0;
    // 在完整指南内仅替换可见成员的槽位。
    final order = [
      for (final identity in snapshot.guideOrder)
        if (visibleIds.contains(identity)) reordered[next++] else identity,
    ];
    final previous = snapshot.savedOrder;
    setState(() {
      _saving = true;
      _pendingOrder = (seriesId: series.id, previous: previous, order: order);
    });
    _holdRelations.value = true;
    String? error;
    final ok = await _catalog.run(
      () => _catalog.store.saveFilmGuide(
        series.id,
        previous: previous,
        order: order,
        scope: (
          anchor: widget.work.identity,
          sourceId: _catalog.sourceId,
          sourceIds: activeFilmRelationSources(
            context.read<AppState?>(),
            mainLibrary: _catalog.mainLibrary,
          ),
          visible: visibleIds,
        ),
      ),
      onError: (code) => error = filmCatalogErrorText(code),
    );
    if (!mounted) return;
    setState(() {
      _saving = false;
      if (!ok) _pendingOrder = null;
    });
    _holdRelations.value = _dragging;
    retry();
    if (error != null) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SPNotice(content: AppText(error!)));
    }
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !_saving,
    child: StreamPathTransitionBuilder(
      listenable: _catalog,
      builder: (context) => FilmRelationData(
        catalog: _catalog,
        anchor: widget.work.identity,
        seriesId: _seriesId,
        directOnly: widget.directOnly,
        hold: _holdRelations,
        builder: _body,
      ),
    ),
  );

  Widget _body(
    FilmRelationSnapshot? snapshot,
    bool failed,
    VoidCallback retry,
  ) {
    final series = snapshot?.selectedSeries;
    final pending = _pendingOrder;
    if (pending != null &&
        snapshot != null &&
        (series?.id != pending.seriesId ||
            !listEquals(snapshot.savedOrder, pending.previous))) {
      _pendingOrder = null;
    }
    final rows = snapshot == null
        ? <_SeriesRow>[]
        : _rows(snapshot, _catalog.store.filmRelationsAvailableOnly);
    final reorderable =
        !failed &&
        series != null &&
        !series.id.startsWith('server:') &&
        rows.length > 1;
    final rowIndexes = {
      for (var index = 0; index < rows.length; index++)
        rows[index].work.identity: index,
    };
    final title =
        series?.name ??
        (snapshot == null ? widget.initialSeries?.name : null) ??
        context.l10n.text('关联作品');
    final years = rows.map((row) => row.work.work?.year).nonNulls.toList()
      ..sort();
    final summary = [
      context.l10n.format('{count} 部作品', {'count': rows.length}),
      if (years.isNotEmpty)
        years.first == years.last
            ? '${years.first}'
            : '${years.first}–${years.last}',
    ].join(' · ');

    final error = failed
        ? Wrap(
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              const AppText('无法读取作品关联'),
              TextButton(onPressed: retry, child: const AppText('重试')),
            ],
          )
        : null;

    return Scaffold(
      backgroundColor: Theme.of(context).scaffoldBackgroundColor,
      body: FilmFeaturedShowcase.ordered(
        catalog: _catalog,
        initialWork: widget.work,
        initialBackdrop: widget.initialBackdrop,
        loading: snapshot == null && !failed,
        entries: [
          for (final row in rows)
            (
              id: row.work.identity,
              work: row.work.work,
              title: row.work.work?.title ?? context.l10n.text('作品不可用'),
              subtitle: [
                ?row.work.releaseLabel,
                context.l10n.text(row.tag),
              ].join(' · '),
              tooltip: row.source == null && row.work.available
                  ? null
                  : [
                      if (row.source case final source?)
                        context.l10n.text(source),
                      if (!row.work.available) context.l10n.text('当前来源不可用'),
                    ].join(' · '),
              enabled: row.work.available,
            ),
        ],
        toolbar: Wrap(
          alignment: WrapAlignment.end,
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: 12,
          runSpacing: 8,
          children: [
            if (rows.isNotEmpty && error != null) error,
            if (snapshot == null || snapshot.series.length <= 1)
              Column(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  _SeriesHeading(
                    title,
                    style: Theme.of(context).textTheme.titleLarge!.copyWith(
                      color: const Color(0xffeee6d9),
                      fontWeight: FontWeight.w600,
                      shadows: FilmFeaturedShowcase.textShadows,
                    ),
                  ),
                  if (rows.isNotEmpty)
                    Text(
                      summary,
                      style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                        color: const Color(0xffd8cfc1),
                        shadows: FilmFeaturedShowcase.textShadows,
                      ),
                    ),
                ],
              )
            else
              ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 300),
                child: SPDropdownButtonFormField<String>(
                  key: ValueKey(series?.id),
                  initialValue: series?.id,
                  decoration: InputDecoration(
                    labelText: context.l10n.text('系列作品'),
                    helperText: summary,
                  ),
                  menuIcon: SPIcons.library,
                  isExpanded: true,
                  items: [
                    for (final group in snapshot.series)
                      DropdownMenuItem(
                        value: group.id,
                        child: Text(
                          group.name,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                  ],
                  onChanged: _saving
                      ? null
                      : (id) => setState(() => _seriesId = id),
                ),
              ),
          ],
        ),
        emptyContent:
            error ??
            ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 560),
              child: const ImmersiveEmptyState(
                icon: SPIcons.link,
                title: '暂无作品关联',
                padding: EdgeInsets.zero,
              ),
            ),
        reorderGroup: reorderable ? series.id : null,
        onReorderingChanged: (dragging) {
          _dragging = dragging;
          _holdRelations.value = dragging || _saving;
        },
        onReorder: reorderable && !_saving && _pendingOrder == null
            ? (from, to) => _reorder(snapshot!, rows, from, to, retry)
            : null,
        onOpenWork: (work) {
          if (work.identity == widget.work.identity) {
            Navigator.of(context).maybePop();
            return;
          }
          final row = rows[rowIndexes[work.identity]!];
          openFilmRelationWork(
            context,
            catalog: _catalog,
            target: row.work,
            verified: row.verified,
            onOpenItem: widget.onOpenItem,
            onContinueSelected: widget.onContinueSelected,
            onContinueMenu: widget.onContinueMenu,
          );
        },
        onPlayWork: (work) =>
            _play(work, rows[rowIndexes[work.identity]!].verified),
        onWorkMenu: (work, position) => showFilmWorkMenu(
          context,
          catalog: _catalog,
          work: work,
          position: position,
          relationSeriesId: series?.id,
        ),
      ),
    );
  }

  Future<void> _play(FilmWork work, bool verified) async {
    if (_playing) return;
    _playing = true;
    try {
      await playRecommendedFilmWork(
        context,
        catalog: _catalog,
        work: work,
        onOpenItem: widget.onOpenItem,
        verified: verified,
      );
    } finally {
      _playing = false;
    }
  }

  List<_SeriesRow> _rows(FilmRelationSnapshot snapshot, bool availableOnly) {
    final direct = {
      for (final edge in snapshot.relations) edge.target.identity: edge,
    };
    final members = {
      for (final member in snapshot.members)
        if (!member.excluded) member.target.identity: member,
    };
    final current = widget.work.identity;
    if (snapshot.selectedSeries == null) {
      return [
        (
          work:
              members[current]?.target ??
              FilmRelationWork(current, widget.work, available: true),
          tag: '当前作品',
          source: null,
          verified: false,
        ),
        for (final edge in direct.values)
          if (edge.target.available || !availableOnly)
            (
              work: edge.target,
              tag: edge.type.label,
              source: snapshot.automaticRelations.contains(edge.target.identity)
                  ? 'Wikidata'
                  : '手动关联作品',
              verified: snapshot.automaticRelations.contains(
                edge.target.identity,
              ),
            ),
      ];
    }
    return [
      for (final identity in _pendingOrder?.order ?? snapshot.guideOrder)
        if (members[identity] case final member?)
          if (member.target.available || !availableOnly)
            (
              work: member.target,
              tag: identity == current
                  ? '当前作品'
                  : direct[identity]?.type.label ?? '同系列',
              source: identity == current
                  ? null
                  : direct.containsKey(identity)
                  ? (snapshot.automaticRelations.contains(identity)
                        ? 'Wikidata'
                        : '手动关联作品')
                  : member.automatic
                  ? (snapshot.selectedSeries!.id.startsWith('auto:wikidata:')
                        ? 'Wikidata'
                        : 'TMDB 电影合集')
                  : '手动加入系列',
              verified:
                  member.automatic &&
                  !member.manual &&
                  !direct.containsKey(identity),
            ),
    ];
  }
}

class _SeriesHeading extends StatelessWidget {
  const _SeriesHeading(this.title, {required this.style});

  final String title;
  final TextStyle style;

  @override
  Widget build(BuildContext context) {
    final text = title.trimRight();
    final label = Text(text, textAlign: TextAlign.end, style: style);
    final direction = Directionality.of(context);
    if (!text.endsWith('）') || direction != TextDirection.ltr) return label;

    return LayoutBuilder(
      builder: (context, constraints) {
        final scaler = MediaQuery.textScalerOf(context);
        final painter = TextPainter(
          text: TextSpan(
            text: text,
            style: DefaultTextStyle.of(context).style.merge(style),
          ),
          textDirection: direction,
          locale: Localizations.maybeLocaleOf(context),
          textScaler: scaler,
          maxLines: 1,
        )..layout(maxWidth: constraints.maxWidth);
        try {
          if (painter.didExceedMaxLines) return label;
          final boxes = painter.getBoxesForSelection(
            TextSelection(
              baseOffset: text.length - 1,
              extentOffset: text.length,
            ),
          );
          if (boxes.isEmpty || boxes.last.direction != direction) return label;
          // 行尾全角右括号只占半个字宽，标题内容和行内字距保持原样。
          final halfEm = scaler.scale(style.fontSize!) / 2;
          final trim = (boxes.last.toRect().width - halfEm).clamp(0.0, halfEm);
          return Transform.translate(
            offset: Offset(trim, 0),
            transformHitTests: false,
            child: label,
          );
        } finally {
          painter.dispose();
        }
      },
    );
  }
}

typedef _SeriesRow = ({
  FilmRelationWork work,
  String tag,
  String? source,
  bool verified,
});
