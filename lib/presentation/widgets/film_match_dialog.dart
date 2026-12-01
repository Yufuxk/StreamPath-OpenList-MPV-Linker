import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/utils/file_sort.dart';
import '../../data/models/film_catalog_item.dart';
import '../../data/local/film_catalog_store.dart';
import '../../domain/services/film_catalog_matcher.dart';
import '../controllers/film_catalog_controller.dart';
import '../localization/app_localizations.dart';
import '../localization/app_text.dart';
import '../theme/app_theme.dart';
import 'directory_scroll_view.dart';
import 'film_artwork.dart';
import 'glass_dialog.dart';
import 'sp_controls.dart';
import 'sp_dialog.dart';
import 'sp_icons.dart';
import 'sp_menu.dart';
import 'sp_search_field.dart';

FilmMediaType filmMatchResourceType(FilmResource resource) =>
    resource.type ??
    (FilmCatalogMatcher.hint(resource).episode == null
        ? FilmMediaType.movie
        : FilmMediaType.tv);

String filmMatchResourceDirectory(FilmResource resource) {
  final parent = resource.parentPath;
  final root = resource.rootPath;
  final parentKey = filmPathKey(parent, resource.sourceKind);
  final rootKey = filmPathKey(root, resource.sourceKind);
  if (parentKey == rootKey || parent.isEmpty) return resource.rootName;
  final relative = root.isNotEmpty && filmPathWithin(parentKey, rootKey)
      ? parent.substring(root.length + 1)
      : parent;
  return '${resource.rootName} · $relative';
}

String? filmMatchCurrentTitle(FilmResource resource) {
  final title = resource.matchedTitle;
  return title == null || title.isEmpty
      ? null
      : resource.matchedYear == null
      ? title
      : '$title (${resource.matchedYear})';
}

Future<bool?> showFilmMatchDialog(
  BuildContext context,
  FilmCatalogController catalog,
  FilmResource resource, {
  List<FilmResource>? initialResources,
}) => showGlassDialog<bool>(
  context: context,
  builder: (_) => FilmMatchDialog(
    catalog: catalog,
    resource: resource,
    initialResources: initialResources,
  ),
);

class FilmMatchDialog extends StatefulWidget {
  const FilmMatchDialog({
    super.key,
    required this.catalog,
    required this.resource,
    this.initialResources,
  });
  final FilmCatalogController catalog;
  final FilmResource resource;
  final List<FilmResource>? initialResources;
  @override
  State<FilmMatchDialog> createState() => _FilmMatchDialogState();
}

class _FilmMatchDialogState extends State<FilmMatchDialog> {
  final _query = TextEditingController();
  final _id = TextEditingController();
  late final FilmMatchHint _hint = FilmCatalogMatcher.hint(widget.resource);
  late FilmMediaType _type;
  List<FilmWork> _results = const [];
  late List<FilmResource> _resources;
  final Set<int> _selectedFiles = {};
  FilmWork? _selected;
  bool _byId = false;
  bool _folder = false;
  late String _directory;
  bool _searching = false, _scoping = false, _saving = false, _saved = false;
  bool _saveUncertain = false;
  String? _searchError, _scopeError, _saveError, _saveWarning;
  int _searchGeneration = 0;
  int _scopeGeneration = 0;
  int _page = 0;
  bool _more = false;

  bool get _locked => _saving || _saved || _saveUncertain;
  List<FilmResource> get _initialResources =>
      widget.initialResources ?? [widget.resource];

  @override
  void initState() {
    super.initState();
    _type = filmMatchResourceType(widget.resource);
    _query.text = _hint.title;
    if (_hint.ids.length == 1) _id.text = _hint.ids.single.toString();
    _directory = widget.resource.parentPath;
    _resources = _initialResources;
    _selectedFiles.addAll(_resources.map((r) => r.id));
  }

  @override
  void dispose() {
    _query.dispose();
    _id.dispose();
    super.dispose();
  }

  void _invalidateSearch() {
    _searchGeneration++;
    _searching = false;
    _searchError = null;
    _saveError = null;
    _results = const [];
    _selected = null;
    _more = false;
    _page = 0;
  }

  Future<void> _search({bool more = false}) async {
    final input = (_byId ? _id : _query).text.trim();
    if (_locked || _searching || (!_byId && input.isEmpty)) return;
    final generation = ++_searchGeneration;
    final byId = _byId;
    final type = _type;
    final page = more ? _page + 1 : 1;
    setState(() {
      _searching = true;
      _searchError = null;
      _saveError = null;
      if (!more) {
        _selected = null;
        _page = 0;
        _more = false;
      }
    });
    List<FilmWork> results = const [];
    String? searchError;
    final ok = await widget.catalog.run(() async {
      if (byId) {
        final id = int.tryParse(input);
        if (id == null || id <= 0) {
          throw const FilmCatalogException('invalidMetadata');
        }
        results = [await widget.catalog.matcher.lookup(type, id)];
      } else {
        results = await widget.catalog.tmdb.search(
          type,
          input,
          await widget.catalog.store.language(),
          year: _hint.year,
          page: page,
        );
      }
    }, onError: (code) => searchError = code);
    if (!mounted || generation != _searchGeneration) return;
    setState(() {
      _searching = false;
      if (!ok) {
        if (!more) _results = const [];
        _searchError = searchError;
        return;
      }
      _page = page;
      _results = {
        if (more)
          for (final work in _results) work.identity: work,
        for (final work in results) work.identity: work,
      }.values.toList();
      _more = !byId && results.length == 20;
      if (byId) _selected = results.single;
    });
  }

  Future<void> _scope() async {
    final generation = ++_scopeGeneration;
    final folder = _folder;
    final directory = _directory;
    setState(() {
      _scoping = true;
      _scopeError = null;
      _saveError = null;
    });
    List<FilmResource> resources = _initialResources;
    String? scopeError;
    final ok = await widget.catalog.run(() async {
      if (!folder) return;
      resources =
          (await widget.catalog.store.resources(rootId: widget.resource.rootId))
              .where(
                (r) =>
                    r.type != FilmMediaType.movie &&
                    filmPathWithin(
                      filmPathKey(r.parentPath, r.sourceKind),
                      filmPathKey(directory, r.sourceKind),
                    ),
              )
              .toList();
    }, onError: (code) => scopeError = code);
    if (!mounted || generation != _scopeGeneration) return;
    setState(() {
      _scoping = false;
      if (!ok) {
        _scopeError = scopeError;
        return;
      }
      _resources = resources;
      _selectedFiles.clear();
      _selectedFiles.addAll(
        resources
            .where(
              (r) => r.bindingOrigin != 'manual' || r.id == widget.resource.id,
            )
            .map((r) => r.id),
      );
    });
  }

  Future<void> _save() async {
    final target = _selected;
    if (_locked ||
        _searching ||
        _scoping ||
        _scopeError != null ||
        target == null ||
        _selectedFiles.isEmpty) {
      return;
    }
    final resources = _resources
        .where((r) => _selectedFiles.contains(r.id))
        .toList();
    setState(() {
      _saving = true;
      _saveError = null;
    });
    final catalog = widget.catalog;
    final ok = await catalog.run(
      () => catalog.matcher.confirm(
        resources,
        target.type,
        target.tmdbId,
        directoryPath: _folder ? _directory : null,
      ),
    );
    if (!mounted) return;
    if (!ok) {
      final error = catalog.error!;
      if (error == 'metadataWriteFailed' || error == 'catalogStorageFailed') {
        await catalog.refresh();
        if (!mounted) return;
      }
      setState(() {
        _saving = false;
        _saved = error == 'metadataWriteFailed';
        _saveUncertain = error == 'catalogStorageFailed';
        _saveWarning = _saved
            ? '作品关联已保存，附加元数据写入失败。'
            : _saveUncertain
            ? '无法确认保存结果，请关闭后核对列表。'
            : null;
        _saveError = error;
      });
      return;
    }
    final verified = await catalog.run(
      () => catalog.matcher.verifyEpisodes(resources.map((r) => r.id).toList()),
    );
    final verificationError = verified ? null : catalog.error;
    await catalog.refresh();
    if (!mounted) return;
    final refreshFailed = verified && catalog.error == 'catalogStorageFailed';
    if (!verified || refreshFailed) {
      setState(() {
        _saving = false;
        _saved = true;
        _saveWarning = refreshFailed ? '作品关联已保存，列表刷新失败。' : '作品关联已保存，季集验证未完成。';
        _saveError = refreshFailed ? catalog.error : verificationError;
      });
    } else {
      Navigator.of(context).pop(true);
    }
  }

  @override
  Widget build(BuildContext context) {
    final screen = MediaQuery.sizeOf(context);
    final scale = MediaQuery.textScalerOf(context).scale(14) / 14;
    final width = math.min(1024.0, screen.width - 128);
    final wide = width >= 740 + math.max(0, scale - 1) * 360;
    final expanded =
        _page > 0 || _searching || _folder || _resources.length > 2;
    final desiredHeight = wide
        ? (expanded
              ? 520.0
              : _type == FilmMediaType.tv
              ? 355.0
              : 310.0)
        : (expanded ? 660.0 : 420.0);
    final height = math.min(
      desiredHeight * math.max(1, scale),
      screen.height * .69,
    );
    final lookup = _byId ? '按 TMDB ID 查找' : '搜索';
    final pending = _saving || _searching || _scoping;
    final isCorrection = _resources.any(
      (r) => r.workId != null && _selectedFiles.contains(r.id),
    );
    final commitLabel = context.l10n.format(
      isCorrection ? '确认校正 {count} 项' : '确认匹配 {count} 项',
      {'count': _selectedFiles.length},
    );
    return PopScope(
      canPop: !_saving && !_saved && !_saveUncertain,
      child: SPDialog(
        title: AppText(widget.resource.workId == null ? '匹配作品' : '校正匹配'),
        content: SizedBox(
          width: width,
          height: height,
          child: wide
              ? Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    _summary(),
                    const SizedBox(height: 12),
                    Expanded(
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Expanded(
                            flex: 6,
                            child: _scroll([..._searchSlivers(lookup)]),
                          ),
                          const VerticalDivider(width: 24),
                          Expanded(flex: 4, child: _scroll(_scopeSlivers())),
                        ],
                      ),
                    ),
                  ],
                )
              : _scroll([
                  SliverToBoxAdapter(child: _summary()),
                  ..._searchSlivers(lookup),
                  ..._scopeSlivers(),
                ]),
        ),
        actions: [
          if (_saveError != null)
            Text(
              _saveWarningText(),
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
          if (pending)
            SizedBox(
              width: 18,
              height: 18,
              child: const CircularProgressIndicator(strokeWidth: 2),
            ),
          SPButton.dialog(
            onPressed: _saving
                ? null
                : () => Navigator.of(
                    context,
                  ).pop(_saved || _saveUncertain ? true : null),
            label: AppText(_saved || _saveUncertain ? '关闭' : '取消'),
          ),
          if (!_saved && !_saveUncertain)
            SPButton.dialog(
              kind: SPButtonKind.primary,
              onPressed:
                  pending ||
                      _scopeError != null ||
                      _selected == null ||
                      _selectedFiles.isEmpty
                  ? null
                  : _save,
              label: Text(commitLabel),
            ),
        ],
      ),
    );
  }

  Widget _scroll(List<Widget> slivers) => DirectoryScrollView(
    builder: (controller) =>
        CustomScrollView(controller: controller, slivers: slivers),
  );

  String _saveWarningText() => [
    if (_saveWarning != null) context.l10n.text(_saveWarning!),
    context.l10n.text(filmCatalogErrorText(_saveError!)),
  ].join(' ');

  Widget _summary() {
    final resource = widget.resource;
    final theme = Theme.of(context);
    final current = filmMatchCurrentTitle(resource);
    return DecoratedBox(
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainerHigh,
        borderRadius: AppTheme.controlRadius,
      ),
      child: Padding(
        padding: const EdgeInsets.all(10),
        child: Row(
          children: [
            Expanded(
              child: Tooltip(
                message: resource.path,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      resource.name,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.titleSmall,
                    ),
                    Text(
                      filmMatchResourceDirectory(resource),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodySmall,
                    ),
                    if (current != null)
                      Text(
                        context.l10n.format('当前匹配：{title}', {'title': current}),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.bodySmall,
                      ),
                    if (_hint.conflicting)
                      AppText(
                        '文件与目录中的 TMDB ID 冲突，请人工确认',
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: theme.colorScheme.error,
                        ),
                      ),
                  ],
                ),
              ),
            ),
            _copyPath(resource),
          ],
        ),
      ),
    );
  }

  Widget _copyPath(FilmResource resource) => IconButton(
    tooltip: context.l10n.text('复制路径'),
    onPressed: () => Clipboard.setData(ClipboardData(text: resource.path)),
    icon: const Icon(SPIcons.copy, size: 18),
  );

  Widget _searchModeButton(bool byId) {
    final label = AppText(byId ? '按 TMDB ID 查找' : '名称搜索');
    final selected = _byId == byId;
    final action = _locked
        ? null
        : () {
            if (selected) return;
            setState(() {
              _byId = byId;
              _invalidateSearch();
            });
          };
    return Semantics(
      selected: selected,
      child: selected
          ? FilledButton(onPressed: action, child: label)
          : OutlinedButton(onPressed: action, child: label),
    );
  }

  List<Widget> _searchSlivers(String lookup) {
    final theme = Theme.of(context);
    final l10n = context.l10n;
    return [
      SliverToBoxAdapter(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 6),
              child: AppText('查找作品', style: theme.textTheme.titleSmall),
            ),
            if (widget.resource.rootMode == FilmRootMode.mixed) ...[
              SPDropdownButtonFormField<FilmMediaType>(
                menuIcon: SPIcons.movies,
                initialValue: _type,
                decoration: const InputDecoration(label: AppText('作品类型')),
                isExpanded: true,
                items: const [
                  DropdownMenuItem(
                    value: FilmMediaType.movie,
                    child: AppText('电影'),
                  ),
                  DropdownMenuItem(
                    value: FilmMediaType.tv,
                    child: AppText('剧集'),
                  ),
                ],
                onChanged: _locked
                    ? null
                    : (type) {
                        if (type == null || type == _type) return;
                        final wasFolder = _folder;
                        setState(() {
                          _type = type;
                          _folder = false;
                          _invalidateSearch();
                        });
                        if (wasFolder) _scope();
                      },
              ),
              const SizedBox(height: 12),
            ],
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [_searchModeButton(false), _searchModeButton(true)],
            ),
            const SizedBox(height: 12),
            SizedBox(
              height: math.max(
                40,
                MediaQuery.textScalerOf(context).scale(20) + 20,
              ),
              child: SPSearchField(
                key: ValueKey(_byId),
                buttonKey: const ValueKey('film-match-search-submit'),
                trailingButton: true,
                buttonTooltip: l10n.text(lookup),
                hintText: l10n.text(_byId ? '明确 TMDB ID' : '搜索作品名称'),
                controller: _byId ? _id : _query,
                readOnly: _locked,
                onChanged: (_) => setState(_invalidateSearch),
                keyboardType: _byId ? TextInputType.number : TextInputType.text,
                onSearch:
                    _searching ||
                        _locked ||
                        (!_byId && _query.text.trim().isEmpty)
                    ? null
                    : (_) => _search(),
              ),
            ),
            const SizedBox(height: 8),
            if (_searching)
              const AppText('正在查找作品')
            else if (_searchError != null)
              _retry(_searchError!, () => _search(more: _page > 0))
            else if (_page == 0)
              const AppText('输入作品名称或 TMDB ID 开始查找。')
            else if (_results.isEmpty)
              const AppText('没有找到候选作品')
            else
              Text(
                l10n.format('已加载 {count} 个候选', {'count': _results.length}),
                style: theme.textTheme.bodySmall,
              ),
            if (_results.isNotEmpty)
              AppText('请核对作品，搜索排名不代表匹配结果。', style: theme.textTheme.bodySmall),
            const SizedBox(height: 6),
          ],
        ),
      ),
      SliverList.builder(
        itemCount: _results.length,
        itemBuilder: (context, index) {
          final result = _results[index];
          final selected = _selected?.identity == result.identity;
          return Padding(
            key: ValueKey(result.identity),
            padding: const EdgeInsets.only(bottom: 5),
            child: Semantics(
              selected: selected,
              child: SPTile(
                selected: selected,
                selectedColor: theme.colorScheme.onSurface.withValues(
                  alpha: .08,
                ),
                onTap: _searching || _locked
                    ? null
                    : () => setState(() {
                        _selected = result;
                        _saveError = null;
                      }),
                child: Padding(
                  padding: const EdgeInsets.all(6),
                  child: Row(
                    children: [
                      FilmArtwork(
                        cache: widget.catalog.images,
                        path: result.posterPath,
                        target: 'w185',
                        width: 48,
                        height: 72,
                        showCachedImmediately: true,
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              result.title,
                              style: theme.textTheme.titleSmall,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                            ),
                            if (result.originalTitle.trim().isNotEmpty &&
                                result.originalTitle != result.title)
                              Text(
                                result.originalTitle,
                                style: theme.textTheme.bodySmall,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                            Text(
                              _workDetails(result),
                              style: theme.textTheme.bodySmall,
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(width: 6),
                      Icon(
                        selected ? SPIcons.completed : SPIcons.radioOff,
                        color: selected
                            ? theme.colorScheme.primary
                            : theme.colorScheme.onSurfaceVariant,
                        size: 18,
                      ),
                    ],
                  ),
                ),
              ),
            ),
          );
        },
      ),
      if (_more)
        SliverToBoxAdapter(
          child: TextButton(
            onPressed: _searching || _locked ? null : () => _search(more: true),
            child: const AppText('加载更多'),
          ),
        ),
    ];
  }

  String _workDetails(FilmWork work) => [
    if (work.year != null) '${work.year}',
    context.l10n.text(work.type == FilmMediaType.movie ? '电影' : '剧集'),
    'TMDB ${work.tmdbId}',
  ].join(' · ');

  Widget _retry(String error, VoidCallback retry) => Wrap(
    crossAxisAlignment: WrapCrossAlignment.center,
    children: [
      AppText(
        filmCatalogErrorText(error),
        style: TextStyle(color: Theme.of(context).colorScheme.error),
      ),
      TextButton(onPressed: _locked ? null : retry, child: const AppText('重试')),
    ],
  );

  List<Widget> _scopeSlivers() {
    final theme = Theme.of(context);
    final l10n = context.l10n;
    final target = _selected;
    final canSelect = !_scoping && _scopeError == null && !_locked;
    return [
      SliverToBoxAdapter(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 6),
              child: AppText('本次关联文件预览', style: theme.textTheme.titleSmall),
            ),
            if (target != null)
              DecoratedBox(
                decoration: BoxDecoration(
                  color: theme.colorScheme.surfaceContainerHigh,
                  borderRadius: AppTheme.controlRadius,
                ),
                child: Padding(
                  padding: const EdgeInsets.all(10),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const AppText('目标作品'),
                      Text(target.title, style: theme.textTheme.titleSmall),
                      Text(
                        _workDetails(target),
                        style: theme.textTheme.bodySmall,
                      ),
                    ],
                  ),
                ),
              ),
            if (_type == FilmMediaType.tv) ...[
              CheckboxListTile(
                contentPadding: EdgeInsets.zero,
                value: _folder,
                title: const AppText('确认作品目录归属'),
                subtitle: const AppText('预览并选择本次关联文件；以后新增集数继承目录归属'),
                onChanged: _locked || _scoping
                    ? null
                    : (value) {
                        setState(() => _folder = value!);
                        _scope();
                      },
              ),
              if (_folder) _directoryField(),
            ],
            if (_scoping)
              const LinearProgressIndicator(minHeight: 2)
            else if (_scopeError != null)
              _retry(_scopeError!, _scope),
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 8),
              child: Text(
                l10n.format('已选 {count} / 共 {total} 项', {
                  'count': _selectedFiles.length,
                  'total': _resources.length,
                }),
                style: theme.textTheme.bodySmall,
              ),
            ),
            if (target != null &&
                _resources.any(
                  (r) =>
                      _selectedFiles.contains(r.id) &&
                      (r.bindingOrigin == 'manual' ||
                          r.season != null ||
                          r.versionKey != null),
                ))
              AppText(
                '重新匹配会复查季集，请核对人工关联、季集和版本。',
                style: theme.textTheme.bodySmall,
              ),
            if (target != null &&
                _resources.any(
                  (r) =>
                      _selectedFiles.contains(r.id) &&
                      r.workId != null &&
                      r.matchedTmdbId == null,
                ))
              AppText(
                '确认后，本地作品及其关联文件可能合并到目标作品。',
                style: theme.textTheme.bodySmall,
              ),
          ],
        ),
      ),
      SliverList.builder(
        itemCount: _resources.length,
        itemBuilder: (context, index) {
          final resource = _resources[index];
          final current = filmMatchCurrentTitle(resource);
          final sourceLabel = filmMatchResourceDirectory(resource);
          final previousLabel = current ?? l10n.text('未匹配');
          final checked = _selectedFiles.contains(resource.id);
          return CheckboxListTile(
            key: ValueKey(resource.id),
            contentPadding: const EdgeInsets.only(left: 6),
            controlAffinity: ListTileControlAffinity.leading,
            secondary: _copyPath(resource),
            value: checked,
            title: Tooltip(
              message: resource.path,
              child: Text(
                resource.name,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            subtitle: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(sourceLabel, maxLines: 1, overflow: TextOverflow.ellipsis),
                if (target != null && checked)
                  Text(
                    '$previousLabel → ${target.title}',
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  )
                else if (current != null)
                  Text(
                    l10n.format('当前匹配：{title}', {'title': current}),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                if (resource.bindingOrigin == 'manual') const AppText('已人工匹配'),
              ],
            ),
            onChanged: !canSelect
                ? null
                : (value) => setState(() {
                    if (value == true) {
                      _selectedFiles.add(resource.id);
                    } else {
                      _selectedFiles.remove(resource.id);
                    }
                  }),
          );
        },
      ),
    ];
  }

  Widget _directoryField() {
    final resource = widget.resource;
    final ancestors = <String>[];
    var directory = resource.parentPath;
    while (filmPathWithin(
      filmPathKey(directory, resource.sourceKind),
      filmPathKey(resource.rootPath, resource.sourceKind),
    )) {
      ancestors.add(directory);
      if (filmPathKey(directory, resource.sourceKind) ==
              filmPathKey(resource.rootPath, resource.sourceKind) ||
          directory.isEmpty) {
        break;
      }
      final lastSlash = directory.lastIndexOf('/');
      directory = lastSlash < 0 ? '' : directory.substring(0, lastSlash);
    }
    return SPDropdownButtonFormField<String>(
      menuIcon: SPIcons.folder,
      isExpanded: true,
      initialValue: _directory,
      decoration: const InputDecoration(label: AppText('作品目录')),
      items: [
        for (final ancestor in ancestors)
          DropdownMenuItem(
            value: ancestor,
            child: Text(
              ancestor.isEmpty ? '/' : ancestor,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
      ],
      onChanged: _locked || _scoping
          ? null
          : (value) {
              if (value == null || _directory == value) return;
              setState(() => _directory = value);
              _scope();
            },
    );
  }
}

Future<bool?> showFilmEpisodeMapping(
  BuildContext context,
  FilmCatalogController catalog,
  List<FilmResource> resources,
) => showGlassDialog<bool>(
  context: context,
  builder: (_) => _FilmEpisodeDialog(catalog: catalog, resources: resources),
);

class _FilmEpisodeDialog extends StatefulWidget {
  const _FilmEpisodeDialog({required this.catalog, required this.resources});
  final FilmCatalogController catalog;
  final List<FilmResource> resources;
  @override
  State<_FilmEpisodeDialog> createState() => _FilmEpisodeDialogState();
}

class _FilmEpisodeDialogState extends State<_FilmEpisodeDialog> {
  final _season = TextEditingController(text: '1');
  final _episode = TextEditingController(text: '1');
  late final List<FilmResource> _resources = List.of(widget.resources)
    ..sort((a, b) => naturalCompare(a.path, b.path));
  Map<FilmResource, (int, int)>? _preview;
  final Set<int> _accepted = {};
  bool _loading = false;
  String? _error;
  @override
  void dispose() {
    _season.dispose();
    _episode.dispose();
    super.dispose();
  }

  Future<void> _makePreview() async {
    setState(() {
      _loading = true;
      _error = null;
      _preview = null;
      _accepted.clear();
    });
    final ok = await widget.catalog.run(() async {
      final season = int.tryParse(_season.text);
      final first = int.tryParse(_episode.text);
      if (season == null || first == null) {
        throw const FilmCatalogException('invalidEpisode');
      }
      final preview = await widget.catalog.matcher.mappingPreview(
        _resources,
        season,
        first,
      );
      if (mounted) setState(() => _preview = preview);
    });
    if (mounted) {
      setState(() {
        _loading = false;
        if (!ok) _error = widget.catalog.error;
      });
    }
  }

  Future<void> _save() async {
    setState(() => _loading = true);
    final mappings = {
      for (final entry in _preview!.entries)
        if (_accepted.contains(entry.key.id)) entry.key: entry.value,
    };
    final ok = await widget.catalog.run(
      () => widget.catalog.store.mapEpisodes(mappings),
    );
    if (!mounted) return;
    if (ok) {
      Navigator.of(context).pop(true);
    } else {
      setState(() {
        _loading = false;
        _error = widget.catalog.error;
      });
    }
  }

  void _invalidate(String _) => setState(() {
    _preview = null;
    _accepted.clear();
  });
  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final screen = MediaQuery.sizeOf(context);
    final preview = _preview?.entries.toList();
    final width = math.min(680.0, screen.width - 128);
    final fieldWidth = (width - 12) / 2;
    return PopScope(
      canPop: !_loading,
      child: SPDialog(
        title: const AppText('季集映射预览'),
        content: SizedBox(
          width: width,
          height: math.min(
            preview == null ? 285.0 : 500.0,
            screen.height * .66,
          ),
          child: DirectoryScrollView(
            builder: (controller) => CustomScrollView(
              controller: controller,
              slivers: [
                SliverToBoxAdapter(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Wrap(
                        spacing: 12,
                        runSpacing: 8,
                        children: [
                          SizedBox(
                            width: fieldWidth,
                            child: TextField(
                              contextMenuBuilder: buildSPTextSelectionMenu,
                              controller: _season,
                              readOnly: _loading,
                              onChanged: _invalidate,
                              keyboardType: TextInputType.number,
                              decoration: const InputDecoration(
                                label: AppText('季号（0 为特别篇）'),
                              ),
                            ),
                          ),
                          SizedBox(
                            width: fieldWidth,
                            child: TextField(
                              contextMenuBuilder: buildSPTextSelectionMenu,
                              controller: _episode,
                              readOnly: _loading,
                              onChanged: _invalidate,
                              keyboardType: TextInputType.number,
                              decoration: const InputDecoration(
                                label: AppText('首个集号'),
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 8),
                      Wrap(
                        spacing: 8,
                        children: [
                          SPButton(
                            kind: SPButtonKind.tonal,
                            onPressed: _loading ? null : _makePreview,
                            label: const AppText('生成映射预览'),
                          ),
                          if (_resources.every((r) => r.workId != null))
                            TextButton(
                              onPressed: _loading
                                  ? null
                                  : () => showFilmVersionMapping(
                                      context,
                                      widget.catalog,
                                      _resources,
                                    ),
                              child: const AppText('设置版本归属'),
                            ),
                        ],
                      ),
                      const SizedBox(height: 8),
                      AppText(
                        '逐行确认真实文件与目标集；仅保存已勾选行',
                        style: theme.textTheme.bodySmall,
                      ),
                      AppText(
                        'TMDB 未收录的集使用作品名称和图片',
                        style: theme.textTheme.bodySmall,
                      ),
                      const SizedBox(height: 8),
                      if (_loading) const LinearProgressIndicator(minHeight: 2),
                      if (_error != null)
                        AppText(
                          filmCatalogErrorText(_error!),
                          style: TextStyle(color: theme.colorScheme.error),
                        ),
                    ],
                  ),
                ),
                if (preview != null)
                  SliverList.builder(
                    itemCount: preview.length,
                    itemBuilder: (context, index) {
                      final entry = preview[index];
                      final resource = entry.key;
                      final (season, episode) = entry.value;
                      final current =
                          resource.season != null && resource.episode != null
                          ? 'S${resource.season}E${resource.episode}'
                          : '—';
                      return CheckboxListTile(
                        key: ValueKey(resource.id),
                        controlAffinity: ListTileControlAffinity.leading,
                        contentPadding: EdgeInsets.zero,
                        value: _accepted.contains(resource.id),
                        title: Tooltip(
                          message: resource.path,
                          child: Text(
                            resource.name,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                        subtitle: Text(
                          '$current → S${season.toString().padLeft(2, '0')}E${episode.toString().padLeft(2, '0')}',
                        ),
                        onChanged: _loading
                            ? null
                            : (value) => setState(() {
                                if (value == true) {
                                  _accepted.add(resource.id);
                                } else {
                                  _accepted.remove(resource.id);
                                }
                              }),
                      );
                    },
                  ),
              ],
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: _loading ? null : () => Navigator.of(context).pop(),
            child: const AppText('取消'),
          ),
          FilledButton(
            onPressed: _loading || _accepted.isEmpty ? null : _save,
            child: Text(
              context.l10n.format('保存 {count} 项季集映射', {
                'count': _accepted.length,
              }),
            ),
          ),
        ],
      ),
    );
  }
}

Future<bool?> showFilmVersionMapping(
  BuildContext context,
  FilmCatalogController catalog,
  List<FilmResource> resources,
) => showGlassDialog<bool>(
  context: context,
  builder: (_) => _FilmVersionDialog(catalog: catalog, resources: resources),
);

class _FilmVersionDialog extends StatefulWidget {
  const _FilmVersionDialog({required this.catalog, required this.resources});
  final FilmCatalogController catalog;
  final List<FilmResource> resources;
  @override
  State<_FilmVersionDialog> createState() => _FilmVersionDialogState();
}

class _FilmVersionDialogState extends State<_FilmVersionDialog> {
  final _name = TextEditingController();
  final Set<int> _selected = {};
  bool _saving = false;
  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    setState(() => _saving = true);
    final ok = await widget.catalog.run(
      () => widget.catalog.store.assignVersion(
        widget.resources.where((r) => _selected.contains(r.id)).toList(),
        _name.text,
      ),
    );
    if (!mounted) return;
    if (ok) {
      Navigator.of(context).pop(true);
    } else {
      setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) => SPDialog(
    title: const AppText('设置版本归属'),
    content: SizedBox(
      width: 680,
      height: MediaQuery.sizeOf(context).height * .5,
      child: Column(
        children: [
          TextField(
            controller: _name,
            contextMenuBuilder: buildSPTextSelectionMenu,
            onChanged: (_) => setState(() {}),
            decoration: InputDecoration(
              labelText: context.l10n.text('版本名称'),
              prefixIcon: const Icon(SPIcons.label),
            ),
          ),
          const SizedBox(height: 12),
          const AppText('勾选属于同一套版本的文件；不同季使用相同版本名称'),
          if (_saving) const LinearProgressIndicator(),
          if (widget.catalog.error != null)
            AppText(filmCatalogErrorText(widget.catalog.error!)),
          Expanded(
            child: DirectoryScrollView(
              builder: (controller) => ListView(
                controller: controller,
                children: [
                  for (final r in widget.resources)
                    CheckboxListTile(
                      value: _selected.contains(r.id),
                      title: Text(r.name),
                      subtitle: Text(r.path),
                      onChanged: _saving
                          ? null
                          : (value) => setState(() {
                              if (value == true) {
                                _selected.add(r.id);
                              } else {
                                _selected.remove(r.id);
                              }
                            }),
                    ),
                ],
              ),
            ),
          ),
        ],
      ),
    ),
    actions: [
      TextButton(
        onPressed: _saving ? null : () => Navigator.of(context).pop(),
        child: const AppText('取消'),
      ),
      FilledButton(
        onPressed: _saving || _selected.isEmpty || _name.text.trim().isEmpty
            ? null
            : _save,
        child: const AppText('保存版本归属'),
      ),
    ],
  );
}
