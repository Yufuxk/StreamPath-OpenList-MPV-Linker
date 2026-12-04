import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../data/local/film_catalog_store.dart';
import '../../data/models/app_language.dart';
import '../../domain/services/film_relation_provider.dart';
import '../../domain/services/tmdb_metadata_service.dart';
import '../../data/models/film_catalog_item.dart';
import '../../data/models/film_relation.dart';
import '../../data/models/film_relation_discovery.dart';
import '../controllers/film_catalog_controller.dart';
import '../controllers/smooth_wheel_scroll_controller.dart';
import '../localization/app_localizations.dart';
import '../localization/app_text.dart';
import '../state/app_state.dart';
import '../theme/app_theme.dart';
import 'cinematic_states.dart';
import 'directory_scroll_view.dart';
import 'film_artwork.dart';
import 'film_relation_data.dart';
import 'glass_dialog.dart';
import 'sp_dialog.dart';
import 'sp_controls.dart';
import 'sp_icons.dart';
import 'sp_menu.dart';
import 'sp_reorderable.dart';

Future<bool?> showFilmRelationDialog(
  BuildContext context, {
  required FilmCatalogController catalog,
  required FilmWork work,
  String? seriesId,
  String? reviewTarget,
}) => showGlassDialog<bool>(
  context: context,
  barrierDismissible: false,
  builder: (_) => _FilmRelationDialog(
    catalog: catalog,
    work: work,
    seriesId: seriesId,
    reviewTarget: reviewTarget,
  ),
);

enum _RelationAction { edit, source, membership, unlink, undo }

class _FilmRelationDialog extends StatefulWidget {
  const _FilmRelationDialog({
    required this.catalog,
    required this.work,
    this.seriesId,
    this.reviewTarget,
  });
  final FilmCatalogController catalog;
  final FilmWork work;
  final String? seriesId;
  final String? reviewTarget;

  @override
  State<_FilmRelationDialog> createState() => _FilmRelationDialogState();
}

class _FilmRelationDialogState extends State<_FilmRelationDialog> {
  final _name = TextEditingController();
  final _searchField = TextEditingController();
  final _selectedResult = GlobalKey();
  final _reviewRow = GlobalKey();
  final _draftWorks = <String, FilmWork>{};
  final _scroll = SmoothWheelScrollController();
  final _edges = <String, FilmRelationEdit>{};
  final _members = <(String, String), FilmSeriesMemberEdit>{};
  final _pairDecisions = <String, bool>{};
  final _identityDecisions = <(String, String), FilmIdentityDecision>{};
  final _evidenceBefore = <String, List<FilmRelationEvidence>>{};
  FilmRelationSnapshot? _snapshot;
  Map<(String, String), ({int? year, String? poster})> _identityArtwork = {};
  bool _requestedIdentityArtwork = false, _loadingIdentityPresentation = false;
  String? _identityLoadError;
  FilmWork? _target;
  FilmRelationType _type = FilmRelationType.sequel;
  String? _join;
  String? _seriesId;
  List<FilmWork> _results = [];
  String _query = '';
  int _searchRevision = 0;
  int _groupRevision = 0;
  int _offset = 0;
  bool _loadingSearch = false, _more = false, _saving = false;
  String? _searchError, _loadError, _editError;
  Timer? _searchTimer;

  FilmCatalogController get _catalog => widget.catalog;
  Set<String>? get _sources =>
      activeFilmRelationSources(context.read<AppState?>());
  String get _anchor => widget.work.identity;
  bool get _dirty =>
      _edges.isNotEmpty ||
      _members.isNotEmpty ||
      _pairDecisions.isNotEmpty ||
      _identityDecisions.isNotEmpty;

  @override
  void initState() {
    super.initState();
    _seriesId = widget.seriesId;
    _catalog.store.filmRelationChanges.addListener(_onRelationChange);
    unawaited(_loadGroup());
  }

  @override
  void dispose() {
    _catalog.store.filmRelationChanges.removeListener(_onRelationChange);
    _searchTimer?.cancel();
    _name.dispose();
    _searchField.dispose();
    _scroll.dispose();
    super.dispose();
  }

  void _onRelationChange() {
    if (!_dirty &&
        _target == null &&
        !_saving &&
        _catalog.store.filmRelationChangeAffects(_anchor)) {
      unawaited(_loadGroup());
    }
  }

  Future<void> _loadGroup() async {
    final revision = ++_groupRevision;
    FilmRelationSnapshot? snapshot;
    String? error;
    await _catalog.run(() async {
      snapshot = await _catalog.store.filmRelations(
        _anchor,
        sourceId: _catalog.sourceId,
        sourceIds: _sources,
        seriesId: _seriesId,
        forManagement: true,
      );
    }, onError: (value) => error = filmCatalogErrorText(value));
    if (!mounted || revision != _groupRevision) return;
    final focusReview =
        _snapshot == null && snapshot != null && widget.reviewTarget != null;
    setState(() {
      if (snapshot != null) _snapshot = snapshot;
      _loadError = error;
    });
    if (snapshot != null && snapshot!.identityCandidates.isNotEmpty) {
      unawaited(_loadIdentityPresentation(snapshot!.identityCandidates));
    }
    if (focusReview) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (_reviewRow.currentContext case final row?) {
          Scrollable.ensureVisible(row, alignment: .12);
        }
      });
    }
  }

  Future<void> _loadIdentityPresentation(
    List<FilmIdentityCandidate> candidates, {
    bool online = false,
  }) async {
    final discovery = _catalog.relationDiscovery;
    if (online &&
        discovery?.enabled == true &&
        candidates.any((row) => row.labels == null)) {
      try {
        var changed = false;
        await _catalog.run(() async {
          changed = await discovery!.loadCachedIdentityLabels(candidates);
        }, onError: (_) => _setIdentityLoadError());
        if (!mounted) return;
        if (changed) {
          await _loadGroup();
          if (!mounted) return;
          candidates = _snapshot?.identityCandidates ?? candidates;
        }
      } on FilmDiscoveryRequestException {
        _setIdentityLoadError();
      } on DioException {
        _setIdentityLoadError();
      }
    }

    if (!mounted || (_requestedIdentityArtwork && !online)) return;
    final work = widget.work;
    final names = {
      for (final row in candidates)
        (row.provider, row.externalId): {
          for (final name in row.labels?.values ?? const <String>[])
            _identityTitleKey(name),
        },
    };
    if (names.values.every((names) => names.isEmpty)) return;
    _requestedIdentityArtwork = true;
    final artwork = <(String, String), ({int? year, String? poster})>{};
    final localKey = _identityTitleKey(work.originalTitle);
    final matchingWork = names.entries
        .where((entry) => entry.value.contains(localKey))
        .singleOrNull;
    if (matchingWork != null) {
      final year = candidates
          .firstWhere(
            (row) => (row.provider, row.externalId) == matchingWork.key,
          )
          .year;
      if (year != null && year == work.year) {
        artwork[matchingWork.key] = (year: year, poster: work.posterPath);
      }
    }
    if (work.type == FilmMediaType.tv && work.tmdbId > 0) {
      await _catalog.run(() async {
        final local = await _catalog.store.seasons(work.id);
        final seasons = <TmdbIdentitySeason>[
          for (final entry in local.entries)
            if (entry.value['name'] case final String title when entry.key > 0)
              (
                number: entry.key,
                title: title,
                year: entry.value['year'] as int?,
                poster: entry.value['poster_path'] as String?,
              ),
        ];
        _matchIdentitySeasons(names, seasons, artwork);
        if (artwork.length == names.length ||
            !online ||
            !mounted ||
            discovery?.enabled != true ||
            !await _catalog.tmdb.hasToken()) {
          return;
        }
        final locale = work.metadata['original_language'] == 'ja'
            ? 'ja-JP'
            : 'en-US';
        final original = await _catalog.tmdb.identitySeasons(
          work.tmdbId,
          locale,
        );
        _matchIdentitySeasons(names, original, artwork, local: local);
      }, onError: (_) => _setIdentityLoadError());
    }
    if (mounted) setState(() => _identityArtwork = artwork);
  }

  Future<void> _refreshIdentityPresentation(
    List<FilmIdentityCandidate> candidates,
  ) async {
    setState(() {
      _loadingIdentityPresentation = true;
      _identityLoadError = null;
    });
    try {
      await _loadIdentityPresentation(candidates, online: true);
    } finally {
      if (mounted) setState(() => _loadingIdentityPresentation = false);
    }
  }

  void _setIdentityLoadError() {
    if (mounted) setState(() => _identityLoadError = '无法读取候选资料');
  }

  static String _identityTitleKey(String name) =>
      name.toLowerCase().replaceAll(RegExp(r'[\p{P}\s]+', unicode: true), '');

  void _matchIdentitySeasons(
    Map<(String, String), Set<String>> names,
    List<TmdbIdentitySeason> seasons,
    Map<(String, String), ({int? year, String? poster})> artwork, {
    Map<int, Map<String, dynamic>> local = const {},
  }) {
    for (final entry in names.entries) {
      final season = seasons.where((season) {
        final name = _identityTitleKey(season.title);
        return entry.value.contains(name) &&
            names.values.where((titles) => titles.contains(name)).length == 1;
      }).singleOrNull;
      if (season != null) {
        artwork[entry.key] = (
          year: season.year ?? local[season.number]?['year'] as int?,
          poster:
              local[season.number]?['poster_path'] as String? ?? season.poster,
        );
      }
    }
  }

  String? _identityName(FilmIdentityCandidate row) {
    final preferred = switch (context.l10n.language) {
      AppLanguage.simplifiedChinese => const ['zh-hans', 'zh-cn', 'zh'],
      AppLanguage.traditionalChinese => const ['zh-hant', 'zh-tw', 'zh'],
      AppLanguage.japanese => const ['ja'],
      AppLanguage.english => const ['en'],
    };
    final labels = row.labels;
    if (labels == null) return null;
    for (final language in [...preferred, 'en', 'ja']) {
      if (labels[language] case final title?) return title;
    }
    return labels.values.firstOrNull;
  }

  void _queryChanged(String value) {
    _searchTimer?.cancel();
    final revision = ++_searchRevision;
    setState(() {
      _query = value.trim();
      _results = [];
      _searchError = null;
      _offset = 0;
      _more = false;
      _loadingSearch = _query.isNotEmpty;
    });
    if (_query.isEmpty) return;
    _searchTimer = Timer(
      const Duration(milliseconds: 220),
      () => _search(revision),
    );
  }

  Future<void> _search(int revision) async {
    const limit = 25;
    setState(() => _loadingSearch = true);
    List<FilmWork> results = [];
    String? error;
    await _catalog.run(() async {
      results = await _catalog.store.works(
        type: null,
        query: _query,
        sourceId: _catalog.sourceId,
        sourceIds: _sources,
        offset: _offset,
        limit: limit,
      );
    }, onError: (value) => error = filmCatalogErrorText(value));
    if (!mounted || revision != _searchRevision) return;
    setState(() {
      _loadingSearch = false;
      _searchError = error;
      if (error == null) {
        _offset += results.length;
        _more = results.length == limit;
        _results.addAll(results.where((work) => work.identity != _anchor));
      }
    });
  }

  FilmRelationType? _previous(String identity) => _snapshot?.relations
      .where((edge) => edge.target.identity == identity)
      .firstOrNull
      ?.type;

  void _choose(
    FilmWork work, {
    bool scrollToEditor = false,
    FilmRelationType defaultType = FilmRelationType.sequel,
  }) {
    setState(() {
      _target = work;
      final draft = _edges[work.identity];
      _type = draft?.type ?? _previous(work.identity) ?? defaultType;
      _join = draft?.newSeriesName != null ? '' : draft?.seriesId;
      _name.text = draft?.newSeriesName ?? widget.work.title;
      _editError = null;
    });
    if (scrollToEditor) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        final result = _selectedResult.currentContext;
        if (result != null) {
          unawaited(
            Scrollable.ensureVisible(result, duration: Durations.short4),
          );
        }
      });
    }
  }

  void _stage() {
    final target = _target!;
    final previous = _previous(target.identity);
    final newName = _join == '' ? _name.text.trim() : null;
    if (newName != null && newName.isEmpty) {
      setState(() => _editError = '请输入系列名称');
      return;
    }
    if (previous == _type && _join == null) {
      setState(() => _editError = '已存在相同关系');
      return;
    }
    setState(() {
      _draftWorks[target.identity] = target;
      _recordEvidence(target.identity);
      _pairDecisions.remove(target.identity);
      _edges[target.identity] = (
        target: target.identity,
        previous: previous,
        type: _type,
        seriesId: _join == '' ? null : _join,
        newSeriesName: newName,
      );
      _target = null;
      _editError = null;
    });
  }

  Future<void> _save() async {
    setState(() {
      _saving = true;
      _editError = null;
    });
    final ok = await _catalog.run(
      () => _catalog.store.saveFilmRelations(
        _anchor,
        edges: _edges.values.toList(),
        members: _members.values.toList(),
        pairDecisions: _pairDecisions,
        identityDecisions: _identityDecisions.values.toList(),
        expectedEvidence: {
          for (final entry in _evidenceBefore.entries)
            if (_edges.containsKey(entry.key) ||
                _pairDecisions[entry.key] == false)
              entry.key: entry.value,
        },
        sourceId: _catalog.sourceId,
        sourceIds: _sources,
      ),
      onError: (value) => _editError = filmCatalogErrorText(value),
    );
    if (!mounted) return;
    setState(() => _saving = false);
    if (ok) {
      if (_catalog.relationDiscovery case final discovery?) {
        unawaited(_catalog.run(discovery.refreshReviewProgress));
      }
      Navigator.of(context).pop(true);
    }
  }

  Future<void> _editOrder(FilmRelationSnapshot snapshot) async {
    final series = snapshot.selectedSeries!;
    final sources = _sources;
    final members = {
      for (final member in snapshot.members)
        if (!member.excluded &&
            (!_catalog.store.filmRelationsAvailableOnly ||
                member.target.available))
          member.target.identity: member.target,
    };
    final visible = snapshot.guideOrder.where(members.containsKey).toList();
    if (visible.length < 2) return;
    final initial = List<String>.of(visible);
    var saving = false;
    String? error;
    final edited = await showGlassDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, update) => PopScope(
          canPop: !saving,
          child: SPDialog(
            title: const AppText('编辑观看顺序'),
            content: SizedBox(
              width: 450,
              height: 336,
              child: Column(
                children: [
                  if (error != null) AppText(error!),
                  Expanded(
                    child: ReorderableListView.builder(
                      itemCount: visible.length,
                      buildDefaultDragHandles: false,
                      proxyDecorator: spReorderProxy,
                      onReorderItem: (from, to) {
                        if (!saving) {
                          update(
                            () => visible.insert(to, visible.removeAt(from)),
                          );
                        }
                      },
                      itemBuilder: (context, index) {
                        final id = visible[index];
                        final work = members[id]!.work;
                        return ListTile(
                          key: ValueKey(id),
                          leading: SizedBox(
                            height: 42,
                            child: _poster(work, width: 28),
                          ),
                          title: work == null
                              ? const AppText('作品不可用')
                              : Text(
                                  work.title,
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                ),
                          trailing: SPReorderHandle(
                            index: index,
                            enabled: !saving,
                            tooltip: context.l10n.text('编辑观看顺序'),
                          ),
                        );
                      },
                    ),
                  ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: saving
                    ? null
                    : () => Navigator.of(dialogContext).pop(),
                child: const AppText('取消'),
              ),
              FilledButton(
                onPressed: saving || listEquals(initial, visible)
                    ? null
                    : () async {
                        update(() {
                          saving = true;
                          error = null;
                        });
                        var index = 0;
                        final order = [
                          for (final id in snapshot.guideOrder)
                            if (members.containsKey(id))
                              visible[index++]
                            else
                              id,
                        ];
                        final ok = await _catalog.run(
                          () => _catalog.store.saveFilmGuide(
                            series.id,
                            previous: snapshot.savedOrder,
                            order: order,
                            scope: (
                              anchor: _anchor,
                              sourceId: _catalog.sourceId,
                              sourceIds: sources,
                              visible: members.keys.toSet(),
                            ),
                          ),
                          onError: (code) => error = filmCatalogErrorText(code),
                        );
                        if (!dialogContext.mounted) return;
                        if (ok) {
                          Navigator.of(dialogContext).pop(true);
                        } else {
                          update(() => saving = false);
                        }
                      },
                child: const AppText('保存'),
              ),
            ],
          ),
        ),
      ),
    );
    if (edited == true && mounted) await _loadGroup();
  }

  Future<void> _resetOrder(FilmRelationSnapshot snapshot) async {
    final series = snapshot.selectedSeries!;
    setState(() {
      _saving = true;
      _editError = null;
    });
    final ok = await _catalog.run(
      () => _catalog.store.saveFilmGuide(
        series.id,
        previous: snapshot.savedOrder,
        order: const [],
      ),
      onError: (code) => _editError = filmCatalogErrorText(code),
    );
    if (!mounted) return;
    if (ok) await _loadGroup();
    if (mounted) setState(() => _saving = false);
  }

  Widget _heading(String label, {int? count}) => Wrap(
    spacing: 8,
    crossAxisAlignment: WrapCrossAlignment.center,
    children: [
      AppText(label, style: Theme.of(context).textTheme.titleMedium),
      if (count != null)
        Text('$count', style: Theme.of(context).textTheme.bodySmall),
    ],
  );

  Widget _poster(FilmWork? work, {double width = 34}) => FilmArtwork(
    cache: _catalog.images,
    path: work?.posterPath,
    width: width,
    height: width * 1.5,
    borderRadius: 8,
  );

  String _details(FilmWork? work, {String? label, String? release}) => [
    ?(release ?? work?.year?.toString()),
    if (label != null)
      context.l10n.text(label)
    else if (work != null)
      context.l10n.text(work.type == FilmMediaType.movie ? '电影' : '剧集'),
  ].join(' · ');

  Widget _highlight({required Widget child, bool outlined = false}) {
    final colors = Theme.of(context).colorScheme;
    return Material(
      color: outlined
          ? colors.primary.withValues(alpha: .05)
          : colors.onSurface.withValues(alpha: .07),
      shape: RoundedRectangleBorder(
        borderRadius: AppTheme.controlRadius,
        side: outlined ? BorderSide(color: colors.primary) : BorderSide.none,
      ),
      clipBehavior: Clip.antiAlias,
      child: child,
    );
  }

  Widget _currentWork() => _highlight(
    child: Padding(
      padding: const EdgeInsets.all(12),
      child: Row(
        children: [
          _poster(widget.work, width: 44),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                AppText('当前作品', style: Theme.of(context).textTheme.bodySmall),
                const SizedBox(height: 2),
                Text(
                  widget.work.title,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.titleSmall,
                ),
                Text(
                  _details(widget.work),
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ],
            ),
          ),
        ],
      ),
    ),
  );

  PopupMenuItem<_RelationAction> _menuItem(
    _RelationAction action,
    IconData icon,
    String label, {
    bool warning = false,
  }) => PopupMenuItem(
    value: action,
    enabled: !_saving,
    child: DefaultTextStyle.merge(
      style: warning && !_saving
          ? TextStyle(color: Theme.of(context).colorScheme.error)
          : null,
      child: SPMenuItemContent(icon: icon, child: AppText(label)),
    ),
  );

  Widget _body(FilmRelationSnapshot snapshot) {
    final selected = snapshot.selectedSeries;
    final left = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _heading(
          '系列成员',
          count: snapshot.members.where((member) => !member.excluded).length,
        ),
        const SizedBox(height: 12),
        if (snapshot.series.isEmpty)
          const ImmersiveEmptyState.compact(
            icon: SPIcons.library,
            title: '尚未加入系列',
          )
        else
          SPDropdownButtonFormField<String>(
            key: ValueKey(selected?.id),
            initialValue: selected?.id,
            decoration: const InputDecoration(
              prefixIcon: Icon(SPIcons.library),
            ),
            icon: const Icon(SPIcons.chevronDown),
            menuIcon: SPIcons.library,
            isExpanded: true,
            items: [
              for (final group in snapshot.series)
                DropdownMenuItem(
                  value: group.id,
                  child: Text(group.name, overflow: TextOverflow.ellipsis),
                ),
            ],
            onChanged: _saving
                ? null
                : (value) {
                    setState(() => _seriesId = value);
                    unawaited(_loadGroup());
                  },
          ),
        if (selected != null) ...[
          const SizedBox(height: 8),
          for (final member in snapshot.members)
            if (member.target.identity == _anchor) _memberRow(selected, member),
          for (final member in snapshot.members)
            if (member.target.identity != _anchor) _memberRow(selected, member),
        ],
      ],
    );
    final right = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _searchPanel(snapshot),
        if (_catalog.relationDiscovery case final discovery?)
          ListenableBuilder(
            listenable: discovery,
            builder: (context, _) => !discovery.enabled
                ? const SizedBox.shrink()
                : Align(
                    alignment: AlignmentDirectional.centerStart,
                    child: SPButton(
                      onPressed: _saving
                          ? null
                          : () => _catalog.run(
                              () => discovery.discover(
                                identities: {
                                  _anchor,
                                  for (final member in snapshot.members)
                                    if (!member.excluded &&
                                        member.target.available)
                                      member.target.identity,
                                },
                                sourceId: _catalog.sourceId,
                                refresh: true,
                              ),
                            ),
                      label: const AppText('刷新关联'),
                    ),
                  ),
          ),
        if (snapshot.candidates.isNotEmpty ||
            snapshot.identityCandidates.isNotEmpty ||
            snapshot.rejected.isNotEmpty)
          _discoveryReview(snapshot),
        const SizedBox(height: 16),
        const Divider(),
        const SizedBox(height: 8),
        _confirmedRelations(snapshot),
      ],
    );
    return LayoutBuilder(
      builder: (context, constraints) => constraints.maxWidth >= 680
          ? Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(child: left),
                const SizedBox(width: 24),
                Expanded(child: right),
              ],
            )
          : Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [right, const SizedBox(height: 20), left],
            ),
    );
  }

  Widget _searchPanel(FilmRelationSnapshot snapshot) {
    final target = _target;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _heading('添加关联'),
        const SizedBox(height: 12),
        TextField(
          controller: _searchField,
          enabled: !_saving,
          onChanged: _queryChanged,
          contextMenuBuilder: buildSPTextSelectionMenu,
          decoration: InputDecoration(
            hintText: context.l10n.text('搜索库内作品'),
            prefixIcon: const Icon(SPIcons.search),
            suffixIcon: _searchField.text.isEmpty
                ? null
                : IconButton(
                    icon: const Icon(SPIcons.close),
                    tooltip: context.l10n.text('清空搜索'),
                    onPressed: _saving
                        ? null
                        : () {
                            _searchField.clear();
                            _queryChanged('');
                          },
                  ),
          ),
        ),
        if (_searchError != null)
          Wrap(
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              AppText(_searchError!),
              TextButton(
                onPressed: _saving ? null : () => _search(_searchRevision),
                child: const AppText('重试'),
              ),
            ],
          )
        else if (_query.isEmpty && target == null)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 24),
            child: Column(
              children: [
                Icon(
                  SPIcons.search,
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                ),
                const SizedBox(height: 8),
                AppText(
                  '可按片名或原名查找',
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ],
            ),
          )
        else if (_loadingSearch)
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 12),
            child: AppText('正在搜索…'),
          )
        else if (_results.isEmpty && !_more && _query.isNotEmpty)
          const Padding(
            padding: EdgeInsets.only(top: 12, bottom: 8),
            child: ImmersiveEmptyState.compact(
              icon: SPIcons.search,
              title: '没有匹配结果',
            ),
          ),
        if (target != null &&
            !_results.any((work) => work.identity == target.identity))
          _searchResult(target, snapshot),
        for (final work in _results) _searchResult(work, snapshot),
        if (_more && !_loadingSearch)
          TextButton(
            onPressed: _saving ? null : () => _search(_searchRevision),
            child: const AppText('加载更多'),
          ),
      ],
    );
  }

  Widget _searchResult(FilmWork work, FilmRelationSnapshot snapshot) {
    final selected = _target?.identity == work.identity;
    final colors = Theme.of(context).colorScheme;
    final tile = ListTile(
      key: ValueKey(('search', work.identity)),
      contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      leading: _poster(work),
      title: Text(work.title, maxLines: 2, overflow: TextOverflow.ellipsis),
      subtitle: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(_details(work)),
          if (work.originalTitle.isNotEmpty && work.originalTitle != work.title)
            Text(
              work.originalTitle,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
        ],
      ),
      trailing: selected
          ? Icon(SPIcons.checkmark, color: colors.primary)
          : null,
      selected: selected,
      selectedColor: colors.onSurface,
      onTap: _saving || selected ? null : () => _choose(work),
    );
    return Padding(
      key: ValueKey(('result-card', work.identity)),
      padding: const EdgeInsets.only(top: 8),
      child: selected
          ? _highlight(
              outlined: true,
              child: Column(
                key: _selectedResult,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  tile,
                  const Divider(indent: 12, endIndent: 12),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(12, 12, 12, 8),
                    child: _editForm(context, snapshot),
                  ),
                ],
              ),
            )
          : tile,
    );
  }

  Widget _confirmedRelations(FilmRelationSnapshot snapshot) {
    final relations = {
      for (final edge in snapshot.relations) edge.target.identity: edge,
    };
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _heading('已确认关系', count: relations.length),
        const SizedBox(height: 8),
        if (relations.isEmpty && _edges.isEmpty)
          const ImmersiveEmptyState.compact(
            icon: SPIcons.link,
            title: '暂无作品关联',
          ),
        for (final identity in {...relations.keys, ..._edges.keys})
          _relationRow(identity, relations[identity]),
      ],
    );
  }

  Widget _relationRow(String identity, FilmDirectRelation? relation) {
    final work = _draftWorks[identity] ?? relation?.target.work;
    final draft = _edges[identity];
    final label = draft == null
        ? relation!.type.label
        : draft.type?.label ?? '移除关联';
    return ListTile(
      key: ValueKey(('confirmed', identity)),
      contentPadding: EdgeInsets.zero,
      leading: _poster(work),
      title: Text(work?.title ?? context.l10n.text('作品不可用')),
      subtitle: Text(
        [
          _details(work, label: label, release: relation?.target.releaseLabel),
          if (_snapshot?.automaticRelations.contains(identity) == true) ...{
            for (final row
                in _snapshot!.evidence[identity] ??
                    const <FilmRelationEvidence>[])
              filmDiscoveryProviderName(row.provider),
          } else
            context.l10n.text('人工关联'),
          if (draft != null) context.l10n.text('待保存'),
        ].join(' · '),
      ),
      onTap: _saving || work == null
          ? null
          : () => _choose(work, scrollToEditor: true),
      trailing: SPPopupMenuButton<_RelationAction>(
        itemBuilder: (_) => [
          if (work != null)
            _menuItem(_RelationAction.edit, SPIcons.edit, '修改关系类型'),
          if (_snapshot?.evidence[identity]?.isNotEmpty == true)
            _menuItem(_RelationAction.source, SPIcons.info, '查看关联来源'),
          if (draft != null)
            _menuItem(_RelationAction.undo, SPIcons.restore, '撤销')
          else
            _menuItem(
              _RelationAction.unlink,
              SPIcons.remove,
              '移除关联',
              warning: true,
            ),
        ],
        onSelected: (action) {
          if (action == _RelationAction.edit) {
            _choose(work!, scrollToEditor: true);
            return;
          }
          if (action == _RelationAction.source) {
            _showEvidence(_snapshot!.evidence[identity]!);
            return;
          }
          setState(() {
            if (action == _RelationAction.undo) {
              _edges.remove(identity);
              _draftWorks.remove(identity);
              _evidenceBefore.remove(identity);
            } else {
              _recordEvidence(identity);
              _edges[identity] = (
                target: identity,
                previous: relation!.type,
                type: null,
                seriesId: null,
                newSeriesName: null,
              );
            }
            if (_target?.identity == identity) _target = null;
          });
        },
      ),
    );
  }

  void _recordEvidence(String identity) {
    final evidence = _snapshot?.evidence[identity];
    if (evidence != null) _evidenceBefore[identity] = evidence;
  }

  String _scopeLabel(BuildContext context, FilmDiscoveryScope scope) {
    final season = scope.season;
    if (scope.wholeWork) return context.l10n.text('作品级');
    if (season == null) return context.l10n.text('范围待确认');
    if (scope.firstEpisode case final first?) {
      return context.l10n.format('第 {season} 季 · 第 {first}–{last} 集', {
        'season': season,
        'first': first,
        'last': scope.lastEpisode ?? first,
      });
    }
    return context.l10n.format('第 {season} 季', {'season': season});
  }

  Future<void> _showEvidence(
    List<FilmRelationEvidence> evidence,
  ) => showGlassDialog<void>(
    context: context,
    builder: (context) => SPDialog(
      title: const AppText('查看关联来源'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            for (final row in evidence) ...[
              Text(
                '${filmDiscoveryProviderName(row.provider)} · ${row.property} · ${row.rank}',
              ),
              Text('${row.owner} → ${row.externalTarget} · r${row.revision}'),
              AppText(filmDiscoveryReasonLabel(row.decision)),
              Text(
                '${_scopeLabel(context, row.ownerScope)} → ${_scopeLabel(context, row.targetScope)}',
              ),
              if (row.mappingVersion case final version?) Text(version),
              Text(
                MaterialLocalizations.of(context).formatShortDate(
                  DateTime.fromMillisecondsSinceEpoch(row.checkedAt),
                ),
              ),
              if ((row.reference ??
                      filmDiscoveryEntityUrl(row.provider, row.owner))
                  case final reference?)
                SelectableText(reference),
              const SizedBox(height: 8),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const AppText('关闭'),
        ),
      ],
    ),
  );

  Widget _discoveryReview(FilmRelationSnapshot snapshot) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      const SizedBox(height: 16),
      if (snapshot.identityCandidates.isNotEmpty) ...[
        KeyedSubtree(
          key: widget.reviewTarget == _anchor ? _reviewRow : null,
          child: _heading('作品身份待确认', count: snapshot.identityCandidates.length),
        ),
        if (_identityLoadError case final error?) AppText(error),
        if (_catalog.relationDiscovery?.enabled == true &&
            _catalog.relationDiscovery?.providerEnabled('wikidata') == true &&
            snapshot.identityCandidates.any(
              (row) => row.provider == 'wikidata',
            ))
          SPButton(
            onPressed: _loadingIdentityPresentation
                ? null
                : () =>
                      _refreshIdentityPresentation(snapshot.identityCandidates),
            label: const AppText('补齐候选资料'),
          ),
        for (final row in snapshot.identityCandidates)
          ListTile(
            key: row.provider == 'wikidata'
                ? ValueKey(('identity-candidate', row.externalId))
                : ValueKey((
                    'identity-candidate',
                    row.provider,
                    row.externalId,
                  )),
            contentPadding: EdgeInsets.zero,
            leading: FilmArtwork(
              cache: _catalog.images,
              path: _identityArtwork[(row.provider, row.externalId)]?.poster,
              width: 34,
              height: 51,
              borderRadius: 8,
            ),
            title: Text(_identityName(row) ?? context.l10n.text('候选名称暂不可用')),
            subtitle: Text(
              [
                if ((_identityArtwork[(row.provider, row.externalId)]?.year ??
                        row.year)
                    case final year?)
                  '$year',
                '${filmDiscoveryProviderName(row.provider)} · ${row.externalId}',
                if (row.provider != 'wikidata' || !row.scope.wholeWork)
                  _scopeLabel(context, row.scope),
                if (_identityDecisions.containsKey((
                  row.provider,
                  row.externalId,
                )))
                  context.l10n.text('待保存')
                else if (row.selected)
                  context.l10n.text('已确认作品身份'),
              ].join(' · '),
            ),
            trailing: SPPopupMenuButton<String>(
              itemBuilder: (_) => [
                const PopupMenuItem(value: 'accept', child: AppText('确认作品身份')),
                const PopupMenuItem(value: 'reject', child: AppText('忽略候选')),
                if (row.selected)
                  const PopupMenuItem(value: 'undo', child: AppText('撤销身份确认')),
              ],
              onSelected: (action) => setState(() {
                final value = action == 'undo' ? null : action == 'accept';
                _identityDecisions.removeWhere(
                  (key, decision) =>
                      decision.provider == row.provider &&
                      decision.accept == true &&
                      value == true &&
                      snapshot.identityCandidates.any(
                        (candidate) =>
                            candidate.provider == row.provider &&
                            candidate.externalId == decision.externalId &&
                            candidate.scope == row.scope,
                      ),
                );
                _identityDecisions[(row.provider, row.externalId)] = (
                  provider: row.provider,
                  externalId: row.externalId,
                  accept: value,
                );
              }),
            ),
          ),
      ],
      if (snapshot.candidates.isNotEmpty) ...[
        _heading('待确认关联', count: snapshot.candidates.length),
        for (final candidate in snapshot.candidates)
          if (candidate.target.work case final work?)
            ListTile(
              key: ValueKey(('candidate', work.identity)),
              contentPadding: EdgeInsets.zero,
              leading: _poster(work),
              title: Text(
                work.title,
                key: widget.reviewTarget == work.identity ? _reviewRow : null,
              ),
              subtitle: Text(
                [
                  _details(work),
                  for (final reason
                      in candidate.evidence.map((row) => row.decision).toSet())
                    context.l10n.text(filmDiscoveryReasonLabel(reason)),
                  if (_pairDecisions.containsKey(work.identity) ||
                      _edges.containsKey(work.identity))
                    context.l10n.text('待保存'),
                ].join(' · '),
              ),
              trailing: SPPopupMenuButton<_RelationAction>(
                itemBuilder: (_) => [
                  _menuItem(_RelationAction.source, SPIcons.info, '查看关联来源'),
                  if (_pairDecisions.containsKey(work.identity) ||
                      _edges.containsKey(work.identity))
                    _menuItem(_RelationAction.undo, SPIcons.restore, '撤销')
                  else ...[
                    _menuItem(_RelationAction.edit, SPIcons.edit, '确认关联'),
                    _menuItem(_RelationAction.unlink, SPIcons.remove, '忽略候选'),
                  ],
                ],
                onSelected: (action) {
                  switch (action) {
                    case _RelationAction.source:
                      _showEvidence(candidate.evidence);
                    case _RelationAction.edit:
                      _choose(
                        work,
                        scrollToEditor: true,
                        defaultType: candidate.suggestedType,
                      );
                    case _RelationAction.undo:
                      setState(() {
                        _pairDecisions.remove(work.identity);
                        _edges.remove(work.identity);
                        _draftWorks.remove(work.identity);
                        _evidenceBefore.remove(work.identity);
                      });
                    case _RelationAction.unlink:
                      setState(() {
                        _recordEvidence(work.identity);
                        _pairDecisions[work.identity] = false;
                      });
                    case _RelationAction.membership:
                      break;
                  }
                },
              ),
            ),
      ],
      if (snapshot.rejected.isNotEmpty) ...[
        _heading('已解除的自动关联', count: snapshot.rejected.length),
        for (final target in snapshot.rejected)
          ListTile(
            contentPadding: EdgeInsets.zero,
            title: Text(target.work!.title),
            subtitle: _pairDecisions[target.identity] == true
                ? const AppText('待保存')
                : null,
            trailing: TextButton(
              onPressed: _saving
                  ? null
                  : () => setState(() {
                      if (_pairDecisions[target.identity] == true) {
                        _pairDecisions.remove(target.identity);
                      } else {
                        _pairDecisions[target.identity] = true;
                      }
                    }),
              child: AppText(
                _pairDecisions[target.identity] == true ? '撤销' : '恢复自动关联',
              ),
            ),
          ),
      ],
    ],
  );

  Widget _editForm(BuildContext context, FilmRelationSnapshot snapshot) {
    final target = _target!;
    return Column(
      key: ValueKey(('editor', target.identity)),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SPDropdownButtonFormField<FilmRelationType>(
          initialValue: _type,
          isExpanded: true,
          decoration: InputDecoration(
            labelText: context.l10n.text('关系类型'),
            prefixIcon: const Icon(SPIcons.link),
          ),
          icon: const Icon(SPIcons.chevronDown),
          menuIcon: SPIcons.link,
          items: [
            for (final type in FilmRelationType.values)
              DropdownMenuItem(value: type, child: AppText(type.label)),
          ],
          onChanged: _saving ? null : (value) => setState(() => _type = value!),
        ),
        const SizedBox(height: 8),
        SPDropdownButtonFormField<String>(
          initialValue: _join ?? 'none',
          isExpanded: true,
          decoration: InputDecoration(
            labelText: context.l10n.text('加入系列'),
            prefixIcon: const Icon(SPIcons.library),
          ),
          icon: const Icon(SPIcons.chevronDown),
          menuIcon: SPIcons.library,
          items: [
            const DropdownMenuItem(value: 'none', child: AppText('仅建立关系')),
            for (final group in snapshot.series)
              if (group.id != snapshot.selectedSeries?.id ||
                  snapshot.members.any(
                    (member) =>
                        member.target.identity == _anchor && !member.excluded,
                  ))
                DropdownMenuItem(
                  value: group.id,
                  child: Text(group.name, overflow: TextOverflow.ellipsis),
                ),
            const DropdownMenuItem(value: '', child: AppText('新建系列')),
          ],
          onChanged: _saving
              ? null
              : (value) =>
                    setState(() => _join = value == 'none' ? null : value),
        ),
        if (_join == '') ...[
          const SizedBox(height: 8),
          TextField(
            controller: _name,
            contextMenuBuilder: buildSPTextSelectionMenu,
            decoration: InputDecoration(
              labelText: context.l10n.text('系列名称'),
              prefixIcon: const Icon(SPIcons.label),
            ),
          ),
        ],
        const SizedBox(height: 8),
        Align(
          alignment: AlignmentDirectional.centerEnd,
          child: FilledButton(
            onPressed: _saving ? null : _stage,
            child: const AppText('加入草稿'),
          ),
        ),
      ],
    );
  }

  Widget _memberRow(FilmSeries series, FilmSeriesMember member) {
    final key = (series.id, member.target.identity);
    final work = member.target.work;
    final current = member.target.identity == _anchor;
    final draft = _members[key];
    final action = member.excluded
        ? FilmSeriesMemberAction.restoreAutomatic
        : member.automatic
        ? FilmSeriesMemberAction.excludeAutomatic
        : FilmSeriesMemberAction.removeManual;
    final label = switch (action) {
      FilmSeriesMemberAction.restoreAutomatic => '恢复自动成员',
      FilmSeriesMemberAction.excludeAutomatic => '从系列排除',
      FilmSeriesMemberAction.removeManual => '移出系列',
    };
    final source = member.automatic ? 'TMDB 电影合集' : '手动加入系列';
    final tile = ListTile(
      key: ValueKey(('member', member.target.identity)),
      contentPadding: const EdgeInsetsDirectional.only(start: 8),
      leading: _poster(work),
      title: Text(
        work?.title ?? context.l10n.text('作品不可用'),
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
      ),
      subtitle: Text(
        [
          _details(
            work,
            release: member.target.releaseLabel,
            label: member.excluded
                ? '已从系列排除'
                : current
                ? '当前作品'
                : source,
          ),
          if (!member.target.available) context.l10n.text('当前来源不可用'),
          if (draft != null) context.l10n.text('待保存'),
        ].join(' · '),
      ),
      trailing: SPPopupMenuButton<_RelationAction>(
        key: ValueKey(('member-menu', member.target.identity)),
        itemBuilder: (_) => [
          if (!current && work != null && member.target.available)
            _menuItem(_RelationAction.edit, SPIcons.edit, '修改关系类型'),
          _menuItem(_RelationAction.source, SPIcons.info, '查看关联来源'),
          const PopupMenuDivider(),
          if (draft == null)
            _menuItem(
              _RelationAction.membership,
              member.excluded ? SPIcons.restore : SPIcons.remove,
              label,
              warning: !member.excluded,
            )
          else
            _menuItem(_RelationAction.undo, SPIcons.restore, '撤销'),
        ],
        onSelected: (value) {
          switch (value) {
            case _RelationAction.edit:
              _choose(
                work!,
                scrollToEditor: true,
                defaultType: FilmRelationType.sameSeries,
              );
            case _RelationAction.source:
              showGlassDialog<void>(
                context: context,
                builder: (context) => SPDialog(
                  title: const AppText('查看关联来源'),
                  content: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(series.name),
                      if (member.automatic)
                        if (series.id.split(':') case [
                          'auto',
                          final provider,
                          final external,
                        ]) ...[
                          Text(filmDiscoveryProviderName(provider)),
                          if (filmDiscoveryEntityUrl(provider, external)
                              case final reference?)
                            SelectableText(reference),
                        ] else
                          const AppText('TMDB 电影合集'),
                      if (member.manual) const AppText('手动加入系列'),
                    ],
                  ),
                  actions: [
                    TextButton(
                      onPressed: () => Navigator.of(context).pop(),
                      child: const AppText('关闭'),
                    ),
                  ],
                ),
              );
            case _RelationAction.membership:
              setState(
                () => _members[key] = (
                  seriesId: series.id,
                  target: member.target.identity,
                  action: action,
                ),
              );
            case _RelationAction.undo:
              setState(() => _members.remove(key));
            case _RelationAction.unlink:
              break;
          }
        },
      ),
    );
    return Padding(
      padding: const EdgeInsets.only(bottom: 4),
      child: current ? _highlight(child: tile) : tile,
    );
  }

  @override
  Widget build(BuildContext context) {
    final snapshot = _snapshot;
    return PopScope(
      canPop: !_saving,
      child: SPDialog(
        title: const AppText('管理作品关联'),
        content: ConstrainedBox(
          constraints: BoxConstraints(
            minWidth: 880,
            maxWidth: 880,
            maxHeight: MediaQuery.sizeOf(context).height * .68,
          ),
          child: DirectoryScrollView(
            controller: _scroll,
            builder: (scroll) => SingleChildScrollView(
              controller: scroll,
              padding: const EdgeInsetsDirectional.only(end: 8),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  _currentWork(),
                  const SizedBox(height: 16),
                  if (_editError != null)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 8),
                      child: AppText(
                        _editError!,
                        style: TextStyle(
                          color: Theme.of(context).colorScheme.error,
                        ),
                      ),
                    ),
                  if (_loadError != null)
                    Wrap(
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        AppText(_loadError!),
                        TextButton(
                          onPressed: _loadGroup,
                          child: const AppText('重试'),
                        ),
                      ],
                    ),
                  if (snapshot != null)
                    _body(snapshot)
                  else if (_loadError == null)
                    const AppText('正在读取作品关联…'),
                ],
              ),
            ),
          ),
        ),
        leadingAction:
            snapshot != null &&
                snapshot.selectedSeries != null &&
                !snapshot.selectedSeries!.id.startsWith('server:')
            ? Wrap(
                children: [
                  TextButton(
                    onPressed:
                        _saving ||
                            _dirty ||
                            snapshot.members
                                    .where(
                                      (member) =>
                                          !member.excluded &&
                                          (!_catalog
                                                  .store
                                                  .filmRelationsAvailableOnly ||
                                              member.target.available),
                                    )
                                    .length <
                                2
                        ? null
                        : () => _editOrder(snapshot),
                    child: const AppText('编辑观看顺序'),
                  ),
                  if (snapshot.savedOrder.isNotEmpty)
                    TextButton(
                      onPressed: _saving ? null : () => _resetOrder(snapshot),
                      child: const AppText('恢复发行顺序'),
                    ),
                ],
              )
            : null,
        actions: [
          TextButton(
            onPressed: _saving ? null : () => Navigator.of(context).pop(),
            child: const AppText('取消'),
          ),
          FilledButton(
            onPressed: _saving || !_dirty ? null : _save,
            child: const AppText('保存关联'),
          ),
        ],
      ),
    );
  }
}
