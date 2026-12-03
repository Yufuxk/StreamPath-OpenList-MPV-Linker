import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../data/local/film_catalog_store.dart';
import '../../data/models/film_catalog_item.dart';
import '../../data/models/film_relation.dart';
import '../controllers/film_catalog_controller.dart';
import '../controllers/smooth_wheel_scroll_controller.dart';
import '../localization/app_localizations.dart';
import '../localization/app_text.dart';
import '../state/app_state.dart';
import '../theme/app_theme.dart';
import 'directory_scroll_view.dart';
import 'film_artwork.dart';
import 'film_relation_data.dart';
import 'glass_dialog.dart';
import 'sp_dialog.dart';
import 'sp_icons.dart';
import 'sp_menu.dart';

Future<bool?> showFilmRelationDialog(
  BuildContext context, {
  required FilmCatalogController catalog,
  required FilmWork work,
  String? seriesId,
}) => showGlassDialog<bool>(
  context: context,
  barrierDismissible: false,
  builder: (_) =>
      _FilmRelationDialog(catalog: catalog, work: work, seriesId: seriesId),
);

enum _RelationAction { edit, source, membership, unlink, undo }

class _FilmRelationDialog extends StatefulWidget {
  const _FilmRelationDialog({
    required this.catalog,
    required this.work,
    this.seriesId,
  });
  final FilmCatalogController catalog;
  final FilmWork work;
  final String? seriesId;

  @override
  State<_FilmRelationDialog> createState() => _FilmRelationDialogState();
}

class _FilmRelationDialogState extends State<_FilmRelationDialog> {
  final _name = TextEditingController();
  final _searchField = TextEditingController();
  final _selectedResult = GlobalKey();
  final _draftWorks = <String, FilmWork>{};
  final _scroll = SmoothWheelScrollController();
  final _edges = <String, FilmRelationEdit>{};
  final _members = <(String, String), FilmSeriesMemberEdit>{};
  FilmRelationSnapshot? _snapshot;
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
  bool get _dirty => _edges.isNotEmpty || _members.isNotEmpty;

  @override
  void initState() {
    super.initState();
    _seriesId = widget.seriesId;
    unawaited(_loadGroup());
  }

  @override
  void dispose() {
    _searchTimer?.cancel();
    _name.dispose();
    _searchField.dispose();
    _scroll.dispose();
    super.dispose();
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
    setState(() {
      if (snapshot != null) _snapshot = snapshot;
      _loadError = error;
    });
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
        sourceId: _catalog.sourceId,
        sourceIds: _sources,
      ),
      onError: (value) => _editError = filmCatalogErrorText(value),
    );
    if (!mounted) return;
    setState(() => _saving = false);
    if (ok) Navigator.of(context).pop(true);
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
          const AppText('尚未加入系列')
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
            padding: EdgeInsets.symmetric(vertical: 12),
            child: AppText('没有匹配结果'),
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
        if (relations.isEmpty && _edges.isEmpty) const AppText('暂无作品关联'),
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
          setState(() {
            if (action == _RelationAction.undo) {
              _edges.remove(identity);
              _draftWorks.remove(identity);
            } else {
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
                      if (member.automatic) const AppText('TMDB 电影合集'),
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
        content: SizedBox(
          width: 880,
          height: MediaQuery.sizeOf(context).height * .68,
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
                !snapshot.selectedSeries!.id.startsWith('server:') &&
                snapshot.savedOrder.isNotEmpty
            ? TextButton(
                onPressed: _saving ? null : () => _resetOrder(snapshot),
                child: const AppText('恢复发行顺序'),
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
