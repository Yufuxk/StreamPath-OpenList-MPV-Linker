part of 'film_metadata_editor.dart';

typedef _EpisodeInput = (String, String);

final _episodeNumberPattern = RegExp(r'^\d+$');

int? _episodeNumber(String text) {
  final value = text.trim();
  return _episodeNumberPattern.hasMatch(value) ? int.tryParse(value) : null;
}

(int, int)? _episodeTarget(_EpisodeInput input) {
  final season = _episodeNumber(input.$1);
  final episode = _episodeNumber(input.$2);
  return season != null && episode != null && episode > 0
      ? (season, episode)
      : null;
}

class _EpisodeMappingDraft {
  _EpisodeMappingDraft({this.focusId})
    : filter = focusId == null ? 'all' : 'file' {
    if (focusId != null) selected.add(focusId!);
  }

  final int? focusId;
  List<FilmResource>? resources;
  final edits = <int, _EpisodeInput>{};
  final selected = <int>{};
  final _fieldRevisions = <int, int>{};
  final filenames = <int, String>{};
  String filter, query = '';
  bool changedOnly = false, showBatch = false;
  int? anchor;
  _EpisodeInput batch = ('', '');

  bool get valid =>
      edits.values.every((input) => _episodeTarget(input) != null);

  Map<FilmResource, (int, int)> get mappings => {
    for (final resource in resources ?? const <FilmResource>[])
      if (edits[resource.id] case final input?)
        resource: _episodeTarget(input)!,
  };

  _EpisodeInput current(FilmResource resource) =>
      ('${resource.season ?? ''}', '${resource.episode ?? ''}');

  void edit(
    FilmResource resource,
    _EpisodeInput input, {
    bool replaceFields = false,
  }) {
    final original = current(resource);
    final target = _episodeTarget(input);
    if (input == original ||
        target != null && target == _episodeTarget(original)) {
      edits.remove(resource.id);
    } else {
      edits[resource.id] = input;
    }
    if (replaceFields) {
      _fieldRevisions.update(
        resource.id,
        (revision) => revision + 1,
        ifAbsent: () => 1,
      );
    }
  }

  void clearSelection() {
    selected.clear();
    anchor = null;
  }
}

class _EpisodeMappingEditor extends StatefulWidget {
  const _EpisodeMappingEditor({
    required this.catalog,
    required this.workId,
    required this.draft,
    required this.controller,
    required this.onEdited,
  });

  final FilmCatalogController catalog;
  final int workId;
  final _EpisodeMappingDraft draft;
  final ScrollController controller;
  final VoidCallback onEdited;

  @override
  State<_EpisodeMappingEditor> createState() => _EpisodeMappingEditorState();
}

class _EpisodeMappingEditorState extends State<_EpisodeMappingEditor> {
  bool _loadFailed = false;
  late final _search = TextEditingController(text: draft.query);
  final _searchFocus = FocusNode();
  _EpisodeMappingDraft get draft => widget.draft;
  String tr(String key) => context.l10n.text(key);

  @override
  void initState() {
    super.initState();
    if (draft.resources == null) unawaited(_load());
  }

  @override
  void dispose() {
    _search.dispose();
    _searchFocus.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final resources = (await widget.catalog.store.resources(
        workId: widget.workId,
        sourceId: widget.catalog.sourceId,
        enabledOnly: true,
      )).where((r) => r.type == FilmMediaType.tv).toList();
      if (!mounted) return;
      resources.sort((a, b) {
        final season = (a.season ?? 0x7fffffffffffffff).compareTo(
          b.season ?? 0x7fffffffffffffff,
        );
        if (season != 0) return season;
        final episode = (a.episode ?? 0).compareTo(b.episode ?? 0);
        if (episode != 0) return episode;
        final path = naturalCompare(a.path, b.path);
        return path == 0 ? a.id.compareTo(b.id) : path;
      });
      for (final resource in resources) {
        final original = resource.sourceKind.isMediaServer
            ? (jsonDecode(resource.extraEvidence) as Map)['source_name']
                  as String?
            : null;
        draft.filenames[resource.id] = original ?? resource.name;
      }
      setState(() {
        draft.resources = resources;
        if (draft.focusId != null &&
            !draft.filenames.containsKey(draft.focusId)) {
          draft.filter = 'all';
          draft.clearSelection();
        }
      });
    } on DatabaseException {
      if (mounted) setState(() => _loadFailed = true);
    }
  }

  void _filter(VoidCallback change) {
    setState(() {
      change();
      draft.clearSelection();
    });
    if (widget.controller.hasClients) widget.controller.jumpTo(0);
  }

  void _select(List<FilmResource> visible, int id, bool selected) {
    final anchor = visible.indexWhere((r) => r.id == draft.anchor);
    setState(() {
      if (HardwareKeyboard.instance.isShiftPressed && anchor >= 0) {
        final end = visible.indexWhere((r) => r.id == id);
        final ids = visible
            .getRange(
              anchor < end ? anchor : end,
              (anchor > end ? anchor : end) + 1,
            )
            .map((r) => r.id);
        if (selected) {
          draft.selected.addAll(ids);
        } else {
          draft.selected.removeAll(ids);
        }
      } else {
        if (selected) {
          draft.selected.add(id);
        } else {
          draft.selected.remove(id);
        }
        draft.anchor = id;
      }
    });
  }

  void _edit(FilmResource resource, _EpisodeInput input, {bool reset = false}) {
    setState(() {
      draft.edit(resource, input, replaceFields: reset);
      if (draft.changedOnly && !draft.edits.containsKey(resource.id)) {
        draft.selected.remove(resource.id);
      }
    });
    widget.onEdited();
  }

  Widget _labeledField(String label, double width, Widget field) {
    final title = tr(label);
    return SizedBox(
      width: width,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(title, style: Theme.of(context).textTheme.labelMedium),
          const SizedBox(height: 6),
          Semantics(label: title, child: field),
        ],
      ),
    );
  }

  Widget _number({
    required Key key,
    required double width,
    required String label,
    required String value,
    required ValueChanged<String> change,
    bool invalid = false,
  }) => _labeledField(
    label,
    MediaQuery.textScalerOf(context).scale(width),
    TextFormField(
      key: key,
      initialValue: value,
      keyboardType: TextInputType.number,
      contextMenuBuilder: buildSPTextSelectionMenu,
      decoration: InputDecoration(
        prefixIcon: const Icon(SPIcons.sort),
        errorText: invalid ? tr('编号无效') : null,
        errorMaxLines: 2,
      ),
      onChanged: change,
    ),
  );

  Widget _filters(List<FilmResource> resources) {
    final seasons = resources.map((r) => r.season).toSet();
    final textScaler = MediaQuery.textScalerOf(context);
    final searchHint = tr('搜索文件名或路径');
    return Wrap(
      spacing: AppTheme.controlGap,
      runSpacing: AppTheme.controlGap,
      crossAxisAlignment: WrapCrossAlignment.end,
      children: [
        SizedBox(
          width: textScaler.scale(250).clamp(220.0, 340.0),
          child: Semantics(
            label: searchHint,
            child: ListenableBuilder(
              listenable: _searchFocus,
              builder: (context, _) => TextField(
                key: const Key('episode-mapping-search'),
                controller: _search,
                focusNode: _searchFocus,
                contextMenuBuilder: buildSPTextSelectionMenu,
                decoration: InputDecoration(
                  prefixIcon: const Icon(SPIcons.search),
                  hint: ExcludeSemantics(
                    child: AnimatedOpacity(
                      opacity: _searchFocus.hasFocus ? 0 : 1,
                      duration: MediaQuery.disableAnimationsOf(context)
                          ? Duration.zero
                          : const Duration(milliseconds: 150),
                      child: Text(
                        searchHint,
                        style: Theme.of(context).inputDecorationTheme.hintStyle,
                      ),
                    ),
                  ),
                ),
                onChanged: (query) => _filter(() => draft.query = query),
              ),
            ),
          ),
        ),
        SizedBox(
          width: textScaler.scale(188),
          child: Semantics(
            label: tr('当前季'),
            child: SPDropdownButtonFormField<String>(
              key: const Key('episode-mapping-season-filter'),
              initialValue: draft.filter,
              isExpanded: true,
              decoration: const InputDecoration(prefixIcon: Icon(SPIcons.sort)),
              menuIcon: SPIcons.sort,
              items: [
                DropdownMenuItem(value: 'all', child: Text(tr('全部季'))),
                if (draft.filenames.containsKey(draft.focusId))
                  DropdownMenuItem(value: 'file', child: Text(tr('当前文件'))),
                for (final season in seasons.whereType<int>())
                  DropdownMenuItem(
                    value: '$season',
                    child: Text(
                      season == 0
                          ? tr('特别篇')
                          : context.l10n.format('第 {season} 季', {
                              'season': season,
                            }),
                    ),
                  ),
                if (seasons.contains(null))
                  DropdownMenuItem(value: 'unmapped', child: Text(tr('集号待确认'))),
              ],
              onChanged: (value) => _filter(() => draft.filter = value!),
            ),
          ),
        ),
      ],
    );
  }

  Widget _actions(List<FilmResource> visible, List<FilmResource> selected) {
    final versionResources = selected
        .where((r) => r.season != null && r.episode != null && !r.isDisc)
        .toList();
    final buttons = Wrap(
      spacing: 8,
      runSpacing: 4,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        SPButton.dialog(
          minimumHeight: 36,
          icon: const Icon(SPIcons.checklist, size: 16),
          onPressed: selected.length == visible.length
              ? null
              : () => setState(() {
                  draft.selected.addAll(visible.map((r) => r.id));
                }),
          label: Text(tr('全选筛选结果')),
        ),
        SPButton.dialog(
          minimumHeight: 36,
          onPressed: draft.selected.isEmpty
              ? null
              : () => setState(draft.clearSelection),
          label: Text(tr('清空选择')),
        ),
        SPButton.dialog(
          minimumHeight: 36,
          icon: const Icon(SPIcons.sort, size: 16),
          onPressed: selected.isEmpty
              ? null
              : () {
                  setState(() => draft.showBatch = !draft.showBatch);
                  if (draft.showBatch) widget.controller.jumpTo(0);
                },
          label: Text(tr('批量编号')),
        ),
        if (versionResources.isNotEmpty)
          SPButton.dialog(
            minimumHeight: 36,
            onPressed: () => showFilmVersionMapping(
              context,
              widget.catalog,
              versionResources,
            ),
            label: Text(tr('设置版本归属')),
          ),
        SPButton.dialog(
          minimumHeight: 36,
          icon: Icon(
            draft.changedOnly ? SPIcons.completed : SPIcons.view,
            size: 16,
          ),
          label: Text(tr('只看已修改')),
          selected: draft.changedOnly,
          onPressed: () => _filter(() {
            draft.changedOnly = !draft.changedOnly;
            if (draft.changedOnly) {
              draft.filter = 'all';
              draft.query = '';
              _search.clear();
            }
          }),
        ),
      ],
    );
    final theme = Theme.of(context);
    return OverflowBar(
      alignment: MainAxisAlignment.spaceBetween,
      spacing: 16,
      overflowAlignment: OverflowBarAlignment.end,
      overflowSpacing: 6,
      children: [
        buttons,
        Padding(
          padding: const EdgeInsetsDirectional.only(end: 12),
          child: Text(
            context.l10n.format('已选 {selected} · 已修改 {changed}', {
              'selected': selected.length,
              'changed': draft.edits.length,
            }),
            style: theme.textTheme.bodyMedium?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
        ),
      ],
    );
  }

  Widget _batchControls(List<FilmResource> selected) {
    final batch = _episodeTarget(draft.batch);
    final canApply =
        selected.isNotEmpty &&
        batch != null &&
        batch.$2 <= 0x7fffffffffffffff - (selected.length - 1);
    return Wrap(
      spacing: AppTheme.controlGap,
      runSpacing: AppTheme.controlGap,
      crossAxisAlignment: WrapCrossAlignment.end,
      children: [
        _number(
          key: const Key('episode-mapping-batch-season'),
          width: 135,
          label: '目标季号',
          value: draft.batch.$1,
          change: (value) =>
              setState(() => draft.batch = (value, draft.batch.$2)),
          invalid:
              draft.batch.$1.isNotEmpty &&
              _episodeNumber(draft.batch.$1) == null,
        ),
        _number(
          key: const Key('episode-mapping-batch-episode'),
          width: 135,
          label: '首个集号',
          value: draft.batch.$2,
          change: (value) =>
              setState(() => draft.batch = (draft.batch.$1, value)),
          invalid:
              draft.batch.$2.isNotEmpty &&
              ((_episodeNumber(draft.batch.$2) ?? 0) == 0 ||
                  batch != null && selected.isNotEmpty && !canApply),
        ),
        OutlinedButton(
          onPressed: !canApply
              ? null
              : () {
                  setState(() {
                    for (var i = 0; i < selected.length; i++) {
                      draft.edit(selected[i], (
                        '${batch.$1}',
                        '${batch.$2 + i}',
                      ), replaceFields: true);
                    }
                    if (draft.changedOnly) {
                      draft.selected.retainAll(draft.edits.keys);
                    }
                    draft.showBatch = false;
                  });
                  widget.onEdited();
                },
          child: Text(tr('按列表顺序连续编号')),
        ),
      ],
    );
  }

  Widget _row(
    FilmResource resource,
    List<FilmResource> visible,
    int targetCount,
  ) {
    final id = resource.id;
    final changed = draft.edits[id];
    final input = changed ?? draft.current(resource);
    final revision = draft._fieldRevisions[id];
    final filename = draft.filenames[id]!;
    final location = '${resource.rootName} · ${resource.path}';
    final current = resource.season == null
        ? tr('集号待确认')
        : 'S${resource.season.toString().padLeft(2, '0')}E${resource.episode.toString().padLeft(2, '0')}';
    return Padding(
      key: ValueKey(('episode-mapping-row', id)),
      padding: const EdgeInsetsDirectional.fromSTEB(0, 12, 12, 12),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Checkbox(
            key: ValueKey(('episode-mapping-select', id)),
            semanticLabel: filename,
            value: draft.selected.contains(id),
            onChanged: (value) => _select(visible, id, value!),
          ),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Tooltip(
                  message: '$filename\n$location',
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        filename,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                      const SizedBox(height: 4),
                      Text(
                        location,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 12),
                Wrap(
                  spacing: AppTheme.controlGap,
                  runSpacing: 8,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Flexible(
                          child: Text(
                            context.l10n.format('当前 {episode}', {
                              'episode': current,
                            }),
                          ),
                        ),
                        const SizedBox(width: 8),
                        const Icon(SPIcons.chevronRight, size: 14),
                      ],
                    ),
                    Wrap(
                      spacing: AppTheme.controlGap,
                      runSpacing: 8,
                      children: [
                        _number(
                          key: ValueKey((
                            'episode-mapping-season',
                            id,
                            revision,
                          )),
                          width: 132,
                          label: '目标季号',
                          value: input.$1,
                          change: (value) => _edit(resource, (value, input.$2)),
                          invalid:
                              changed != null &&
                              _episodeNumber(input.$1) == null,
                        ),
                        _number(
                          key: ValueKey((
                            'episode-mapping-episode',
                            id,
                            revision,
                          )),
                          width: 132,
                          label: '目标集号',
                          value: input.$2,
                          change: (value) => _edit(resource, (input.$1, value)),
                          invalid:
                              changed != null &&
                              (_episodeNumber(input.$2) ?? 0) == 0,
                        ),
                      ],
                    ),
                    if (changed != null)
                      TextButton(
                        onPressed: () => _edit(
                          resource,
                          draft.current(resource),
                          reset: true,
                        ),
                        child: Text(tr('撤销本行修改')),
                      ),
                    if (targetCount > 1)
                      Text(
                        context.l10n.format('目标集将有 {count} 个文件', {
                          'count': targetCount,
                        }),
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final resources = draft.resources;
    if (resources == null) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (_loadFailed) ...[
            Text(tr(filmCatalogErrorText('catalogStorageFailed'))),
            Align(
              alignment: AlignmentDirectional.centerStart,
              child: TextButton(
                onPressed: () {
                  setState(() => _loadFailed = false);
                  unawaited(_load());
                },
                child: Text(tr('重试')),
              ),
            ),
          ] else
            const LinearProgressIndicator(),
        ],
      );
    }
    final query = draft.query.trim().toLowerCase();
    final visible = resources.where((resource) {
      final matchesSeason = switch (draft.filter) {
        'all' => true,
        'file' => resource.id == draft.focusId,
        'unmapped' => resource.season == null,
        _ => '${resource.season}' == draft.filter,
      };
      return matchesSeason &&
          (!draft.changedOnly || draft.edits.containsKey(resource.id)) &&
          (query.isEmpty ||
              draft.filenames[resource.id]!.toLowerCase().contains(query) ||
              resource.path.toLowerCase().contains(query));
    }).toList();
    final groupCounts = <(String, int, int), int>{};
    for (final resource in resources) {
      final input = draft.edits[resource.id];
      final target = input != null
          ? _episodeTarget(input)
          : switch ((resource.season, resource.episode)) {
              (final season?, final episode?) => (season, episode),
              _ => null,
            };
      if (target != null) {
        groupCounts.update(
          (resource.sourceId, target.$1, target.$2),
          (n) => n + 1,
          ifAbsent: () => 1,
        );
      }
    }
    final selected = visible
        .where((r) => draft.selected.contains(r.id))
        .toList();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _actions(visible, selected),
        const SizedBox(height: 8),
        Expanded(
          child: DirectoryScrollView(
            controller: widget.controller,
            builder: (controller) => CustomScrollView(
              key: const Key('episode-mapping-list'),
              controller: controller,
              slivers: [
                SliverToBoxAdapter(
                  child: Padding(
                    padding: const EdgeInsetsDirectional.only(end: 12),
                    child: _filters(resources),
                  ),
                ),
                if (draft.showBatch && selected.isNotEmpty)
                  SliverToBoxAdapter(
                    child: Padding(
                      padding: const EdgeInsetsDirectional.only(
                        top: 12,
                        end: 12,
                      ),
                      child: _batchControls(selected),
                    ),
                  ),
                const SliverToBoxAdapter(child: Divider(height: 20)),
                if (visible.isEmpty)
                  SliverToBoxAdapter(child: Text(tr('没有符合条件的文件'))),
                SliverList.separated(
                  itemCount: visible.length,
                  separatorBuilder: (_, _) => const Divider(height: 1),
                  itemBuilder: (_, index) {
                    final resource = visible[index];
                    final input = draft.edits[resource.id];
                    final target = input == null ? null : _episodeTarget(input);
                    final count = target == null
                        ? 0
                        : groupCounts[(
                            resource.sourceId,
                            target.$1,
                            target.$2,
                          )]!;
                    return _row(resource, visible, count);
                  },
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}
