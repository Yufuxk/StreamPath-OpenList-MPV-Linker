import '../widgets/transition_content.dart';
import 'dart:math' as math;

import '../widgets/sp_menu.dart';
import '../../data/local/film_catalog_store.dart';
import '../../domain/services/film_catalog_scanner.dart';
import '../widgets/film_directory_dialog.dart';
import '../widgets/film_relation_dialog.dart';
import '../controllers/smooth_wheel_scroll_controller.dart';
import '../widgets/cinematic_states.dart';
import '../widgets/directory_scroll_view.dart';
import '../widgets/settings_group_card.dart';
import '../widgets/settings_columns.dart';
import '../widgets/glass_surface.dart';
import '../theme/glass_tokens.dart';

import 'package:flutter/material.dart';

import '../../data/models/film_relation_discovery.dart';
import '../../domain/services/film_relation_discovery.dart';
import 'package:provider/provider.dart';

import '../../data/models/film_catalog_item.dart';
import '../../data/models/media_source.dart';
import '../../domain/repositories/media_directory_source.dart';
import '../../domain/services/webdav_media_source_adapter.dart';
import '../controllers/film_catalog_controller.dart';
import '../localization/app_localizations.dart';
import '../localization/app_text.dart';
import '../state/app_state.dart';
import '../theme/app_theme.dart';
import '../widgets/file_tile.dart';
import '../widgets/glass_dialog.dart';
import '../widgets/film_catalog_tasks.dart';
import '../widgets/film_fast_task_ui.dart';
import '../../data/models/film_fast_task.dart';
import '../widgets/sp_dialog.dart';
import '../widgets/sp_icons.dart';
import '../widgets/sp_notice.dart';
import '../widgets/film_artwork_picker.dart';
import '../widgets/film_section_settings.dart';
import '../widgets/film_extra_controls.dart';
import '../widgets/film_transfer_dialog.dart';
import '../widgets/sp_controls.dart';

Future<void> showFilmRootEditor(
  BuildContext context,
  FilmCatalogController catalog, {
  FilmCatalogRoot? root,
}) async {
  final saved = await showGlassDialog<bool>(
    context: context,
    builder: (_) => _AddFilmRootDialog(catalog: catalog, root: root),
  );
  if (saved == true) await catalog.refresh();
}

class FilmLibraryManagePage extends StatefulWidget {
  const FilmLibraryManagePage({
    super.key,
    required this.catalog,
    this.embedded = false,
    this.directories = false,
    this.directoryExclusionFields,
  });
  final FilmCatalogController catalog;
  final bool embedded;
  final bool directories;
  final Widget? directoryExclusionFields;
  @override
  State<FilmLibraryManagePage> createState() => _FilmLibraryManagePageState();
}

/// 影视目录卡片内的维护操作：左缘与卡片文字对齐，图标略弱于文字。
class _RootActions extends StatelessWidget {
  const _RootActions({required this.children});
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Transform.translate(
      offset: const Offset(-8, 0),
      child: TextButtonTheme(
        data: TextButtonThemeData(
          style: TextButton.styleFrom(
            foregroundColor: scheme.onSurface,
            iconColor: scheme.onSurfaceVariant,
            iconSize: 16,
            minimumSize: const Size(0, 34),
            padding: const EdgeInsets.symmetric(horizontal: 8),
            shape: const RoundedRectangleBorder(
              borderRadius: AppTheme.controlRadius,
            ),
          ),
        ),
        child: Wrap(spacing: 4, runSpacing: 2, children: children),
      ),
    );
  }
}

class _FilmLibraryManagePageState extends State<FilmLibraryManagePage>
    with AutomaticKeepAliveClientMixin, StreamPathTransitionState {
  @override
  bool get wantKeepAlive => widget.directories;

  final _token = TextEditingController();
  String _language = 'zh-CN';
  String _probeMode = 'playback';
  bool _hasToken = false;
  bool _scanEnabled = true, _spoilers = false;
  bool _showPosterContentCount = false;
  bool _featuredLogoAdaptiveSize = false;
  int _scanHours = 24;
  bool _saving = false;
  @override
  void initState() {
    super.initState();
    _loadSettings(refreshCatalog: widget.catalog.roots.isEmpty);
  }

  Future<void> _loadSettings({bool refreshCatalog = true}) async {
    await widget.catalog.run(() async {
      if (widget.directories && refreshCatalog) await widget.catalog.refresh();
      if (widget.directories) return;
      final language = await widget.catalog.store.language();
      final token = await widget.catalog.tmdb.hasToken();
      final probeMode = await widget.catalog.store.probeMode();
      _scanEnabled =
          await widget.catalog.store.preference('scan_enabled') != false;
      _spoilers =
          await widget.catalog.store.preference('spoiler_protection') == true;
      _showPosterContentCount = widget.catalog.store.showPosterContentCount;
      _featuredLogoAdaptiveSize = widget.catalog.store.featuredLogoAdaptiveSize;
      _scanHours =
          (await widget.catalog.store.preference('scan_interval_hours')
              as int?) ??
          24;
      if (mounted) {
        setState(() {
          _language = language;
          _hasToken = token;
          _probeMode = probeMode;
        });
      }
    });
  }

  @override
  void dispose() {
    _token.dispose();
    super.dispose();
  }

  Future<void> _settingAction(
    Future<void> Function() action, {
    String successText = '操作完成',
  }) async {
    setState(() => _saving = true);
    final ok = await widget.catalog.run(action);
    if (!mounted) return;
    setState(() => _saving = false);
    if (ok) {
      await _loadSettings();
      if (mounted) {
        ScaffoldMessenger.of(context)
          ..hideCurrentSnackBar()
          ..showSnackBar(SPNotice(content: AppText(successText)));
      }
    }
  }

  Future<void> _addRoot() async {
    await showFilmRootEditor(context, widget.catalog);
  }

  Future<void> _scanMultiple() async {
    final selected = <int>{...widget.catalog.managementRoots.map((r) => r.id)};
    var incremental = false;
    var fullSpeed = false;
    final start = await showGlassDialog<bool>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, setDialogState) => SPDialog(
          title: const AppText('扫描多个来源'),
          content: SizedBox(
            width: 560,
            child: DirectoryScrollView(
              builder: (scrollController) => SingleChildScrollView(
                controller: scrollController,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    for (final root in widget.catalog.managementRoots)
                      CheckboxListTile(
                        title: Text(root.displayName),
                        subtitle: Text(root.path),
                        value: selected.contains(root.id),
                        onChanged: (value) => setDialogState(() {
                          if (value!) {
                            selected.add(root.id);
                          } else {
                            selected.remove(root.id);
                          }
                        }),
                      ),
                    SwitchListTile(
                      title: const AppText('全速扫描/刮削'),
                      value: fullSpeed,
                      onChanged: (value) =>
                          setDialogState(() => fullSpeed = value),
                    ),
                    if (fullSpeed &&
                        widget.catalog.roots.any(
                          (root) =>
                              selected.contains(root.id) &&
                              root.sourceKind.isMediaServer,
                        ))
                      const AppText('全速模式仅支持文件来源，请取消勾选媒体服务器'),
                    SwitchListTile(
                      title: const AppText('增量扫描'),
                      value: incremental,
                      onChanged: (value) =>
                          setDialogState(() => incremental = value),
                    ),
                  ],
                ),
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(false),
              child: const AppText('取消'),
            ),
            FilledButton(
              onPressed:
                  (selected.isEmpty ||
                      (fullSpeed &&
                          widget.catalog.roots.any(
                            (root) =>
                                selected.contains(root.id) &&
                                root.sourceKind.isMediaServer,
                          )))
                  ? null
                  : () => Navigator.of(context).pop(true),
              child: const AppText('开始扫描'),
            ),
          ],
        ),
      ),
    );
    if (start == true) {
      final roots = widget.catalog.managementRoots
          .where((r) => selected.contains(r.id))
          .toList();
      if (fullSpeed && mounted) {
        await runFilmFastTask(
          context,
          widget.catalog,
          () => widget.catalog.scanRoots(
            roots,
            incremental: incremental,
            executionMode: FilmTaskExecutionMode.fullSpeed,
          ),
        );
      } else {
        await widget.catalog.scanRoots(roots, incremental: incremental);
      }
    }
  }

  Future<void> _remove(FilmCatalogRoot root) async {
    final confirm = await showGlassDialog<bool>(
      context: context,
      builder: (context) => SPDialog(
        title: const AppText('移除影视目录？'),
        content: AppText('只移除影视目录库中的记录，媒体文件保持原样'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const AppText('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const AppText('移除'),
          ),
        ],
      ),
    );
    if (confirm == true) {
      await widget.catalog.run(() => widget.catalog.store.removeRoot(root.id));
    }
  }

  Widget _statisticsCards(BuildContext context) {
    final statistics = widget.catalog.statistics;
    final items = [
      ('电视剧', statistics.episodes),
      ('电视剧集', statistics.series),
      ('电影', statistics.movies),
      ('其他', statistics.other),
    ];
    return LayoutBuilder(
      builder: (context, constraints) {
        final scale = MediaQuery.textScalerOf(context).scale(14) / 14;
        final columns = constraints.maxWidth >= 800 * scale + 48
            ? 4
            : constraints.maxWidth >= 400 * scale + 16
            ? 2
            : 1;
        final width = (constraints.maxWidth - 16 * (columns - 1)) / columns;
        return Wrap(
          spacing: 16,
          runSpacing: 16,
          children: [
            for (final (label, count) in items)
              SizedBox(
                key: ValueKey('film-statistics-$label'),
                width: width,
                child: GlassSurface(
                  level: GlassSurfaceLevel.raised,
                  borderRadius: AppTheme.panelRadius,
                  border: Border.all(
                    color: Theme.of(context).glass.panelBorderColor,
                  ),
                  showShadow: false,
                  blur: true,
                  padding: const EdgeInsets.all(20),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      FittedBox(
                        fit: BoxFit.scaleDown,
                        alignment: Alignment.centerLeft,
                        child: Text(
                          MaterialLocalizations.of(
                            context,
                          ).formatDecimal(count),
                          style: Theme.of(context).textTheme.displaySmall
                              ?.copyWith(
                                fontWeight: AppTheme.fontWeight(
                                  context,
                                  FontWeight.w600,
                                ),
                              ),
                        ),
                      ),
                      const SizedBox(height: 8),
                      AppText(
                        label,
                        style: Theme.of(context).textTheme.titleMedium,
                      ),
                    ],
                  ),
                ),
              ),
          ],
        );
      },
    );
  }

  Widget _rootCard(BuildContext context, FilmCatalogRoot root) {
    final c = widget.catalog;
    final theme = Theme.of(context);
    final secondary = theme.textTheme.bodySmall;
    return Card(
      key: ValueKey('film-root-card-${root.id}'),
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    root.displayName,
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                ),
                Tooltip(
                  message: context.l10n.text('启用影视库'),
                  child: Switch(
                    key: ValueKey('film-root-enabled-${root.id}'),
                    value: root.enabled,
                    onChanged: _saving
                        ? null
                        : (value) => _settingAction(
                            () => c.store.setRootEnabled(root.id, value),
                          ),
                  ),
                ),
              ],
            ),
            SelectableText(
              contextMenuBuilder: buildSPTextSelectionMenu,
              root.path.isEmpty ? '/' : root.path,
              style: secondary,
            ),
            const SizedBox(height: 2),
            Wrap(
              spacing: 12,
              children: [
                AppText(switch (root.mode) {
                  FilmRootMode.movie => '电影',
                  FilmRootMode.tv => '剧集',
                  FilmRootMode.mixed => '混合',
                }, style: secondary),
                AppText(switch (root.status) {
                  'running' => '正在扫描…',
                  'completed' => '扫描完成',
                  'cancelled' => '扫描已取消',
                  'failed' => '扫描失败',
                  _ => '尚未扫描',
                }, style: secondary),
                if (root.lastSuccessAt != null)
                  Text(
                    context.l10n.format('上次成功：{time}', {
                      'time': FileTile.formatDate(
                        DateTime.fromMillisecondsSinceEpoch(
                          root.lastSuccessAt!,
                        ),
                      ),
                    }),
                    style: secondary,
                  ),
              ],
            ),
            const SizedBox(height: 10),
            // 维护操作使用中性文字，强调色只留给页面主操作；移除单独用警示色。
            _RootActions(
              children: [
                if (root.sourceKind.isMediaServer)
                  TextButton.icon(
                    onPressed: c.busy ? null : () => c.scan(root),
                    icon: const Icon(SPIcons.refresh),
                    label: const AppText('同步服务器影视库'),
                  )
                else ...[
                  TextButton.icon(
                    onPressed: c.busy || c.scraping
                        ? null
                        : () => showFilmRootEditor(context, c, root: root),
                    icon: const Icon(SPIcons.edit),
                    label: const AppText('编辑影视目录'),
                  ),
                  TextButton.icon(
                    onPressed: () =>
                        showFilmArtworkPicker(context, c, rootId: root.id),
                    icon: const Icon(SPIcons.video),
                    label: const AppText('修改图片'),
                  ),
                  TextButton.icon(
                    onPressed: c.busy ? null : () => c.scan(root),
                    icon: const Icon(SPIcons.refresh),
                    label: const AppText('手动扫描'),
                  ),
                  TextButton.icon(
                    onPressed: c.busy
                        ? null
                        : () async {
                            final path = await showGlassDialog<String>(
                              context: context,
                              builder: (_) => FilmDirectoryDialog(
                                source: c.sourceFor(root),
                                initialPath: root.path,
                                boundaryPath: root.path,
                              ),
                            );
                            if (path != null && mounted) {
                              await c.scan(
                                root,
                                scope: FilmScanScope(root.id, path),
                              );
                            }
                          },
                    icon: const Icon(SPIcons.folder),
                    label: const AppText('指定扫描'),
                  ),
                  TextButton.icon(
                    onPressed: c.busy
                        ? null
                        : () => c.scan(root, incremental: true),
                    icon: const Icon(SPIcons.add),
                    label: const AppText('增量扫描'),
                  ),
                  TextButton.icon(
                    onPressed: c.isScrapingRoot(root.id)
                        ? null
                        : () => c.scrape(root),
                    icon: const Icon(SPIcons.refresh),
                    label: const AppText('刮削元数据'),
                  ),
                  TextButton.icon(
                    onPressed:
                        root.sourceKind.isMediaServer || c.busy || c.scraping
                        ? null
                        : () => showFilmFastTaskOptions(context, c, root),
                    icon: const Icon(SPIcons.sync),
                    label: const AppText('全速扫描/刮削'),
                  ),
                  TextButton.icon(
                    onPressed:
                        root.type == FilmMediaType.movie ||
                            c.isScrapingRoot(root.id)
                        ? null
                        : () => c.scrape(root, incremental: true),
                    icon: const Icon(SPIcons.refresh),
                    label: const AppText('增量刮削'),
                  ),
                  TextButton.icon(
                    onPressed: () => _remove(root),
                    style: TextButton.styleFrom(
                      foregroundColor: theme.colorScheme.error,
                      iconColor: theme.colorScheme.error,
                    ),
                    icon: const Icon(SPIcons.delete),
                    label: const AppText('移除'),
                  ),
                ],
              ],
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final c = widget.catalog;
    return StreamPathTransitionBuilder(
      listenable: c,
      builder: (context) {
        final children = <Widget>[
          if (widget.directories) ...[
            _statisticsCards(context),
            const SizedBox(height: 16),
            SettingsGroupCard(
              icon: SPIcons.folderOpen,
              title: '管理影视目录',
              description: '递归视频、ISO 与 BDMV，包含特别篇；播放沿用已有播放器',
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  const SizedBox(height: 8),
                  const AppText('温和扫描：逐目录串行读取名称，网盘请求间隔至少一秒，不探测媒体内容'),
                  const SizedBox(height: 8),
                  const AppText('增量扫描收录新增和重新出现的文件；增量刮削只处理未匹配作品的文件'),
                  const SizedBox(height: 16),
                  Wrap(
                    spacing: 12,
                    runSpacing: 8,
                    children: [
                      FilledButton.icon(
                        onPressed: _addRoot,
                        icon: const Icon(SPIcons.add),
                        label: const AppText('添加影视目录'),
                      ),
                      OutlinedButton.icon(
                        onPressed: c.busy || c.roots.isEmpty
                            ? null
                            : _scanMultiple,
                        icon: const Icon(SPIcons.refresh),
                        label: const AppText('扫描多个来源'),
                      ),
                    ],
                  ),
                  const SizedBox(height: 16),
                  LayoutBuilder(
                    builder: (context, constraints) {
                      final scale =
                          MediaQuery.textScalerOf(context).scale(14) / 14;
                      final columns = math.max(
                        1,
                        ((constraints.maxWidth + 16) / (480 * scale + 16))
                            .floor(),
                      );
                      final width = math.min(
                        600 * scale,
                        (constraints.maxWidth - 16 * (columns - 1)) / columns,
                      );
                      return Wrap(
                        spacing: 16,
                        runSpacing: 12,
                        children: [
                          for (final root in c.managementRoots)
                            SizedBox(
                              width: width,
                              child: _rootCard(context, root),
                            ),
                        ],
                      );
                    },
                  ),
                  const SizedBox(height: 12),
                  FilmCatalogTasks(catalog: c),
                ],
              ),
            ),
          ],
          if (!widget.directories) ...[
            FilmCatalogTasks(catalog: c),
            const SizedBox(height: 16),
            SettingsGroupCard(
              icon: SPIcons.settings,
              title: '扫描与资源识别',
              description: '管理自动扫描、特典分类和文件夹排除。',
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Align(
                    alignment: Alignment.centerLeft,
                    child: SPButton(
                      onPressed: _saving
                          ? null
                          : () => showFilmExtraSettings(context, c.store),
                      icon: Icon(SPIcons.settings),
                      label: const Flexible(child: AppText('特典分类')),
                    ),
                  ),
                  const SizedBox(height: 12),
                  LayoutBuilder(
                    builder: (context, constraints) {
                      final wide =
                          constraints.maxWidth >=
                          560 * MediaQuery.textScalerOf(context).scale(14) / 14;
                      return Wrap(
                        spacing: 16,
                        runSpacing: 12,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          SizedBox(
                            width: wide
                                ? constraints.maxWidth - 236
                                : constraints.maxWidth,
                            child: SPToggleTile(
                              title: const AppText('自动扫描影视库'),
                              subtitle: const AppText('按设定间隔扫描已启用的影视目录'),
                              value: _scanEnabled,
                              onChanged: (value) => _settingAction(
                                () => c.store.setPreference(
                                  'scan_enabled',
                                  value,
                                ),
                              ),
                            ),
                          ),
                          SizedBox(
                            width: wide ? 220 : constraints.maxWidth,
                            child: SPDropdownButtonFormField<int>(
                              menuIcon: SPIcons.settings,
                              isExpanded: true,
                              initialValue: _scanHours,
                              key: ValueKey(_scanHours),
                              decoration: InputDecoration(
                                labelText: context.l10n.text('自动扫描间隔'),
                                prefixIcon: const Icon(SPIcons.settings),
                              ),
                              items: [
                                for (final hours in [6, 12, 24, 48, 168])
                                  DropdownMenuItem(
                                    value: hours,
                                    child: Text(
                                      context.l10n.format('{hours} 小时', {
                                        'hours': hours,
                                      }),
                                    ),
                                  ),
                              ],
                              onChanged: (value) => _settingAction(
                                () => c.store.setPreference(
                                  'scan_interval_hours',
                                  value,
                                ),
                              ),
                            ),
                          ),
                        ],
                      );
                    },
                  ),
                  if (widget.directoryExclusionFields case final fields?) ...[
                    const Divider(height: 24),
                    fields,
                  ],
                ],
              ),
            ),
            const SizedBox(height: 16),
            SettingsColumns(
              children: [
                SettingsGroupCard(
                  icon: SPIcons.apps,
                  title: '首页栏目',
                  description: '选择显示的分类，拖动调整从上到下的顺序',
                  child: FilmSectionSettings(catalog: c),
                ),
                SettingsGroupCard(
                  icon: SPIcons.movies,
                  title: '显示偏好',
                  description: '设置影视库的防剧透与封面展示。',
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      SPToggleTile(
                        title: const AppText('防剧透'),
                        subtitle: const AppText('隐藏未看剧集的简介与封面'),
                        value: _spoilers,
                        onChanged: (value) => _settingAction(
                          () => c.store.setPreference(
                            'spoiler_protection',
                            value,
                          ),
                        ),
                      ),
                      SPToggleTile(
                        key: const Key('film-poster-content-count'),
                        title: const AppText('显示季数与影片数'),
                        subtitle: const AppText(
                          '在封面年份后显示库内剧集季数或电影资源数（含 ISO、BDMV）',
                        ),
                        value: _showPosterContentCount,
                        onChanged: (value) => _settingAction(
                          () => c.store.setPreference(
                            'show_poster_content_count',
                            value,
                          ),
                        ),
                      ),
                      SPToggleTile(
                        key: const Key('film-featured-logo-adaptive-size'),
                        title: const AppText('Logo 自适应缩放'),
                        subtitle: const AppText(
                          '在每日精选与合集橱窗中按徽标内容自动缩放；关闭时按原始比例显示',
                        ),
                        value: _featuredLogoAdaptiveSize,
                        onChanged: (value) => _settingAction(
                          () => c.store.setPreference(
                            'featured_logo_adaptive_size',
                            value,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),

            const SizedBox(height: 16),
            ListenableBuilder(
              listenable: c.store.filmRelationChanges,
              builder: (context, _) => SettingsGroupCard(
                icon: SPIcons.link,
                title: '作品关联',
                description: '设置详情页的系列作品与来源筛选',
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    SPToggleTile(
                      title: const AppText('显示系列作品'),
                      subtitle: const AppText('在影片详情页末尾显示已确认的关联'),
                      value: c.store.showFilmRelations,
                      onChanged: _saving
                          ? null
                          : (value) => _settingAction(
                              () => c.store.setFilmRelationPreference(
                                'show_film_relations',
                                value,
                              ),
                            ),
                    ),
                    SPToggleTile(
                      title: const AppText('仅显示当前来源可用作品'),
                      value: c.store.filmRelationsAvailableOnly,
                      onChanged: _saving
                          ? null
                          : (value) => _settingAction(
                              () => c.store.setFilmRelationPreference(
                                'film_relations_available_only',
                                value,
                              ),
                            ),
                    ),
                    if (c.relationDiscovery case final discovery?)
                      _FilmDiscoverySettings(
                        discovery: discovery,
                        sources: {
                          for (final root in c.enabledRoots)
                            if (c.sourceId == null ||
                                root.sourceId == c.sourceId)
                              root.sourceId: root.displayName,
                        },
                        catalog: c,
                        saving: _saving,
                        onAction: (action) => _settingAction(action),
                      ),
                  ],
                ),
              ),
            ),

            const SizedBox(height: 16),

            SettingsColumns(
              children: [
                SettingsGroupCard(
                  icon: SPIcons.settings,
                  title: 'TMDB 元数据',
                  description: '凭据、元数据语言与图片缓存',
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      const SizedBox(height: 12),
                      AppText(
                        _hasToken ? '已保存 TMDB 凭据' : '未保存 TMDB 凭据；仍可建库和播放文件',
                      ),
                      const SizedBox(height: 12),
                      TextField(
                        contextMenuBuilder: buildSPTextSelectionMenu,
                        controller: _token,
                        obscureText: true,
                        enableSuggestions: false,
                        autocorrect: false,
                        onChanged: (_) => setState(() {}),
                        decoration: const InputDecoration(
                          prefixIcon: Icon(SPIcons.lock),
                          label: AppText('TMDB Read Access Token'),
                          helper: AppText('保存后输入框会清空；验证使用已保存的凭据'),
                        ),
                      ),
                      const SizedBox(height: 12),
                      Wrap(
                        spacing: 12,
                        runSpacing: 8,
                        children: [
                          FilledButton(
                            onPressed: _saving || _token.text.trim().isEmpty
                                ? null
                                : () => _settingAction(() async {
                                    await c.tmdb.saveToken(_token.text);
                                    _token.clear();
                                  }, successText: '已保存 TMDB 凭据'),
                            child: const AppText('保存凭据'),
                          ),
                          TextButton(
                            onPressed: _saving || !_hasToken
                                ? null
                                : () => _settingAction(
                                    c.tmdb.verify,
                                    successText: 'TMDB 凭据验证通过',
                                  ),
                            child: const AppText('验证凭据'),
                          ),
                          TextButton(
                            onPressed: _saving || !_hasToken
                                ? null
                                : () => _settingAction(c.tmdb.clearToken),
                            child: const AppText('清除凭据'),
                          ),
                        ],
                      ),
                      const SizedBox(height: 20),
                      SizedBox(
                        width: 260,
                        child: SPDropdownButtonFormField<String>(
                          menuIcon: SPIcons.language,
                          dropdownColor: AppTheme.dropdownMenuColor(
                            Theme.of(context),
                          ),
                          borderRadius: AppTheme.dropdownBorderRadius,
                          isExpanded: true,
                          key: ValueKey(_language),
                          initialValue: _language,
                          decoration: const InputDecoration(
                            label: AppText('元数据语言'),
                            prefixIcon: Icon(SPIcons.language),
                          ),
                          items: const [
                            DropdownMenuItem(
                              value: 'zh-CN',
                              child: Text('简体中文'),
                            ),
                            DropdownMenuItem(
                              value: 'zh-TW',
                              child: Text('繁體中文'),
                            ),
                            DropdownMenuItem(
                              value: 'ja-JP',
                              child: Text('日本語'),
                            ),
                            DropdownMenuItem(
                              value: 'en-US',
                              child: Text('English'),
                            ),
                          ],
                          onChanged: _saving
                              ? null
                              : (value) => _settingAction(
                                  () => c.store.setLanguage(value!),
                                ),
                        ),
                      ),
                      const SizedBox(height: 8),
                      const AppText('语言更改用于后续请求；已有作品可在详情页手动刷新'),
                      const SizedBox(height: 16),
                      Align(
                        alignment: Alignment.centerLeft,
                        child: TextButton(
                          onPressed: _saving
                              ? null
                              : () => _settingAction(c.images.clear),
                          child: const AppText('清理影视图片缓存'),
                        ),
                      ),
                    ],
                  ),
                ),
                SettingsGroupCard(
                  icon: SPIcons.diagnostic,
                  title: '视频信息探测',
                  description: '探测模式与探测任务状态',
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      const SizedBox(height: 12),
                      SPDropdownButtonFormField<String>(
                        menuIcon: SPIcons.diagnostic,
                        key: ValueKey(_probeMode),
                        borderRadius: AppTheme.dropdownBorderRadius,
                        isExpanded: true,
                        initialValue: _probeMode,
                        dropdownColor: AppTheme.dropdownMenuColor(
                          Theme.of(context),
                        ),
                        decoration: const InputDecoration(
                          label: AppText('探测方式'),
                          prefixIcon: Icon(SPIcons.diagnostic),
                        ),
                        items: const [
                          DropdownMenuItem(
                            value: 'playback',
                            child: AppText('播放时探测（默认）'),
                          ),
                          DropdownMenuItem(
                            value: 'full',
                            child: AppText('媒体库完整探测'),
                          ),
                        ],
                        onChanged: _saving
                            ? null
                            : (value) => _settingAction(
                                () =>
                                    c.mediaProbe?.setMode(value!) ??
                                    c.store.setProbeMode(value!),
                              ),
                      ),
                      const SizedBox(height: 8),
                      const AppText(
                        '警告：完整探测会读取所有媒体的部分内容，可能唤醒硬盘、消耗流量或触发服务器限流。任务仅在无播放时低频运行，开始播放会取消当前探测；STRM 在播放时获取参数。',
                      ),
                      if (c.mediaProbe != null) ...[
                        const SizedBox(height: 8),
                        if (c.mediaProbe!.busy) const LinearProgressIndicator(),
                        if (_probeMode == 'full')
                          AppText(
                            c.mediaProbe!.pausedForPlayback
                                ? '探测已暂停，播放优先'
                                : '后台低频探测',
                          ),
                        if (c.mediaProbe!.error != null)
                          AppText(filmCatalogErrorText(c.mediaProbe!.error!)),
                        TextButton(
                          onPressed: c.mediaProbe!.busy
                              ? null
                              : () => _settingAction(c.mediaProbe!.retryFailed),
                          child: const AppText('重试失败或不完整的探测'),
                        ),
                      ],
                    ],
                  ),
                ),
              ],
            ),

            const SizedBox(height: 16),

            SettingsGroupCard(
              icon: SPIcons.folderOpen,
              title: '影视库管理',
              description: '在不同设备间导入或导出影视库。',
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Wrap(
                    spacing: 12,
                    runSpacing: 8,
                    children: [
                      TextButton.icon(
                        icon: const Icon(SPIcons.download),
                        onPressed: () => showFilmTransferDialog(context),
                        label: const AppText('导出影视库'),
                      ),
                      TextButton.icon(
                        icon: const Icon(SPIcons.restore),
                        onPressed: () =>
                            showFilmTransferDialog(context, importing: true),
                        label: const AppText('导入影视库'),
                      ),
                    ],
                  ),
                ],
              ),
            ),
            const Divider(height: 40),
            Align(
              alignment: Alignment.centerLeft,
              child: Image.asset('assets/tmdb_logo.png', width: 120),
            ),
            const SizedBox(height: 12),
            const Text(
              'This product uses the TMDB API but is not endorsed or certified by TMDB.',
            ),
          ],
        ];
        if (widget.embedded && !widget.directories) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: children,
          );
        }
        final content = DirectoryScrollView(
          builder: (scrollController) => ListView(
            controller: scrollController,
            padding: const EdgeInsets.all(24),
            children: children,
          ),
        );
        return widget.embedded
            ? content
            : Scaffold(
                appBar: AppBar(
                  toolbarHeight: 48,
                  title: AppText(widget.directories ? '管理影视目录' : '影视库'),
                ),
                body: content,
              );
      },
    );
  }
}

class _AddFilmRootDialog extends StatefulWidget {
  const _AddFilmRootDialog({required this.catalog, this.root});
  final FilmCatalogController catalog;
  final FilmCatalogRoot? root;
  @override
  State<_AddFilmRootDialog> createState() => _AddFilmRootDialogState();
}

class _AddFilmRootDialogState extends State<_AddFilmRootDialog> {
  MediaSourceDescriptor? _source;
  String? _path;
  FilmRootMode _mode = FilmRootMode.movie;
  final _name = TextEditingController();
  String? _error;
  bool _saving = false;
  bool _loadingSettings = false;
  bool _settingsLoaded = false;
  bool _scheduledScan = true;
  bool _localMetadata = false;
  bool _writeBack = false;
  bool _readOnly = false;
  @override
  void initState() {
    super.initState();
    if (widget.root case final root?) {
      _source = MediaSourceDescriptor(
        sourceId: root.sourceId,
        kind: root.sourceKind,
        displayName: root.displayName,
      );
      _path = root.path;
      _mode = root.mode;
      _name.text = root.displayName;
      _loadingSettings = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _loadDirectorySettings(loadSchedule: true);
      });
    }
  }

  Future<void> _loadDirectorySettings({bool loadSchedule = false}) async {
    final store = widget.catalog.store;
    final source = _source!;
    final ok = await widget.catalog.run(() async {
      final scheduled = loadSchedule
          ? await store.preference('root_enabled:${widget.root!.id}') != false
          : _scheduledScan;
      var local = false, writeBack = false, readOnly = false;
      if (source.kind == MediaSourceKind.local ||
          source.kind == MediaSourceKind.webdav) {
        local =
            await store.preference('local_metadata:${source.sourceId}') == true;
        writeBack =
            await store.preference('write_back:${source.sourceId}') == true;
        readOnly =
            await store.preference('read_only:${source.sourceId}') == true;
      }
      if (!mounted) return;
      setState(() {
        _scheduledScan = scheduled;
        _localMetadata = local;
        _writeBack = writeBack;
        _readOnly = readOnly;
      });
    });
    if (!mounted) return;
    setState(() {
      _loadingSettings = false;
      _settingsLoaded = ok;
      if (!ok) _error = widget.catalog.error;
    });
  }

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  MediaDirectorySource _directorySource() {
    final app = context.read<AppState>();
    if (_source!.kind.isNativeStorage) {
      return app.directorySource(_source!.sourceId);
    }
    if (_source!.kind == MediaSourceKind.local) {
      final root = app.localRoots
          .where((r) => r.sourceId == _source!.sourceId && r.enabled)
          .firstOrNull;
      if (root != null) return app.localMediaSource(root);
    } else {
      final service = app.mountedService(_source!.sourceId);
      if (service != null) return WebDavMediaSourceAdapter(service);
    }
    throw const FilmCatalogException('sourceUnavailable');
  }

  Future<void> _choose() async {
    MediaDirectorySource? source;
    final ok = await widget.catalog.run(() async {
      if (_source!.kind.isNativeStorage) {
        await context.read<AppState>().mountMediaConnection(_source!.sourceId);
      }
      source = _directorySource();
    });
    if (!mounted) return;
    if (!ok) {
      setState(() => _error = widget.catalog.error);
      return;
    }
    final path = await showGlassDialog<String>(
      context: context,
      builder: (_) => FilmDirectoryDialog(source: source!),
    );
    if (path != null && mounted) setState(() => _path = path);
  }

  Future<void> _save() async {
    setState(() {
      _saving = true;
      _error = null;
    });
    final ok = await widget.catalog.run(() async {
      final name = _name.text.trim().isEmpty
          ? '${_source!.displayName} · ${_path!.isEmpty ? '/' : _path!}'
          : _name.text.trim();
      if (widget.root case final root?) {
        if (_mode != root.mode && widget.catalog.isScrapingRoot(root.id)) {
          throw const FilmCatalogException('scanBusy');
        }
        await widget.catalog.store.updateRoot(
          root,
          sourceId: _source!.sourceId,
          kind: _source!.kind,
          path: _path!,
          type: _mode.type,
          name: name,
        );
        await widget.catalog.store.setPreference(
          'root_enabled:${root.id}',
          _scheduledScan,
        );
        if (_source!.kind == MediaSourceKind.local ||
            _source!.kind == MediaSourceKind.webdav) {
          for (final setting in [
            ('local_metadata', _localMetadata),
            ('write_back', _writeBack),
            ('read_only', _readOnly),
          ]) {
            await widget.catalog.store.setPreference(
              '${setting.$1}:${_source!.sourceId}',
              setting.$2,
            );
          }
        }
      } else {
        await widget.catalog.store.addRoot(
          sourceId: _source!.sourceId,
          kind: _source!.kind,
          path: _path!,
          type: _mode.type,
          name: name,
        );
      }
    });
    if (!mounted) return;
    if (ok) {
      Navigator.of(context).pop(true);
    } else {
      setState(() {
        _saving = false;
        _error = widget.catalog.error;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final app = context.watch<AppState>();
    final sources = <MediaSourceDescriptor>[
      for (final connection in app.mediaConnections.where(
        (row) => row.enabled && row.kind.isNativeStorage,
      ))
        MediaSourceDescriptor(
          sourceId: connection.id,
          kind: connection.kind,
          displayName: connection.name,
        ),
      for (final root in app.localRoots.where((r) => r.enabled))
        MediaSourceDescriptor(
          sourceId: root.sourceId,
          kind: MediaSourceKind.local,
          displayName: root.displayName,
        ),
      for (final profile in app.configStore.current.profiles.where(
        (p) => app.configStore.current.mountedProfileIds.contains(p.profileId),
      ))
        MediaSourceDescriptor(
          sourceId: profile.profileId,
          kind: MediaSourceKind.webdav,
          displayName: profile.name,
        ),
    ];
    if (_source != null &&
        !sources.any((s) => s.sourceId == _source!.sourceId)) {
      sources.add(_source!);
    }
    return SPDialog(
      title: AppText(widget.root == null ? '添加影视目录' : '编辑影视目录'),
      content: SizedBox(
        width: 560,
        child: DirectoryScrollView(
          builder: (scrollController) => SingleChildScrollView(
            controller: scrollController,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                SPDropdownButtonFormField<String>(
                  menuIcon: SPIcons.network,
                  initialValue: _source?.sourceId,
                  dropdownColor: AppTheme.dropdownMenuColor(Theme.of(context)),
                  borderRadius: AppTheme.dropdownBorderRadius,
                  isExpanded: true,
                  decoration: const InputDecoration(
                    label: AppText('已有来源'),
                    prefixIcon: Icon(SPIcons.network),
                  ),
                  items: [
                    for (final source in sources)
                      DropdownMenuItem(
                        value: source.sourceId,
                        child: Text(source.displayName),
                      ),
                  ],
                  onChanged: _saving || _loadingSettings
                      ? null
                      : (value) {
                          setState(() {
                            _source = sources.firstWhere(
                              (s) => s.sourceId == value,
                            );
                            _path = null;
                            if (widget.root != null) {
                              _loadingSettings = true;
                              _settingsLoaded = false;
                              _error = null;
                            }
                          });
                          if (widget.root != null) _loadDirectorySettings();
                        },
                ),
                const SizedBox(height: 16),
                SPDropdownButtonFormField<FilmRootMode>(
                  menuIcon: SPIcons.movies,
                  dropdownColor: AppTheme.dropdownMenuColor(Theme.of(context)),
                  borderRadius: AppTheme.dropdownBorderRadius,
                  isExpanded: true,
                  initialValue: _mode,
                  decoration: const InputDecoration(
                    label: AppText('作品类型'),
                    prefixIcon: Icon(SPIcons.movies),
                  ),
                  items: const [
                    DropdownMenuItem(
                      value: FilmRootMode.movie,
                      child: AppText('电影'),
                    ),
                    DropdownMenuItem(
                      value: FilmRootMode.tv,
                      child: AppText('剧集'),
                    ),
                    DropdownMenuItem(
                      value: FilmRootMode.mixed,
                      child: AppText('混合'),
                    ),
                  ],
                  onChanged: _saving
                      ? null
                      : (value) => setState(() => _mode = value!),
                ),
                const SizedBox(height: 16),
                TextField(
                  contextMenuBuilder: buildSPTextSelectionMenu,
                  controller: _name,
                  decoration: const InputDecoration(
                    prefixIcon: Icon(SPIcons.edit),
                    label: AppText('显示名称（可选）'),
                  ),
                ),
                if (widget.root != null)
                  const Padding(
                    padding: EdgeInsets.only(top: 12),
                    child: AppText(
                      '更改来源、目录或类型会重建该目录的库记录与人工匹配；保存前自动备份，保存后请重新扫描',
                    ),
                  ),
                const SizedBox(height: 16),
                TextButton.icon(
                  onPressed: _source == null || _saving ? null : _choose,
                  icon: const Icon(SPIcons.folder),
                  label: const AppText('选择来源内目录'),
                ),
                if (_path != null)
                  SelectableText(
                    contextMenuBuilder: buildSPTextSelectionMenu,
                    _path!.isEmpty ? '/' : _path!,
                  ),
                if (widget.root != null) ...[
                  const SizedBox(height: 12),
                  if (_loadingSettings)
                    const LinearProgressIndicator()
                  else if (_settingsLoaded) ...[
                    ListTile(
                      title: const AppText('参与定时扫描'),
                      leading: Checkbox(
                        value: _scheduledScan,
                        onChanged: _saving
                            ? null
                            : (value) =>
                                  setState(() => _scheduledScan = value!),
                      ),
                      onTap: _saving
                          ? null
                          : () => setState(
                              () => _scheduledScan = !_scheduledScan,
                            ),
                    ),
                    if (_source!.kind == MediaSourceKind.local ||
                        _source!.kind == MediaSourceKind.webdav) ...[
                      ListTile(
                        title: const AppText('本地元数据模式'),
                        leading: Checkbox(
                          value: _localMetadata,
                          onChanged: _saving
                              ? null
                              : (value) =>
                                    setState(() => _localMetadata = value!),
                        ),
                        onTap: _saving
                            ? null
                            : () => setState(
                                () => _localMetadata = !_localMetadata,
                              ),
                      ),
                      ListTile(
                        title: const AppText('允许写回缺少的 NFO 和图片'),
                        leading: Checkbox(
                          value: _writeBack,
                          onChanged: _saving || _readOnly
                              ? null
                              : (value) => setState(() => _writeBack = value!),
                        ),
                        onTap: _saving || _readOnly
                            ? null
                            : () => setState(() => _writeBack = !_writeBack),
                      ),
                      ListTile(
                        title: const AppText('只读来源'),
                        leading: Checkbox(
                          value: _readOnly,
                          onChanged: _saving
                              ? null
                              : (value) => setState(() => _readOnly = value!),
                        ),
                        onTap: _saving
                            ? null
                            : () => setState(() => _readOnly = !_readOnly),
                      ),
                    ],
                  ],
                ],
                if (_error != null) AppText(filmCatalogErrorText(_error!)),
              ],
            ),
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: _saving ? null : () => Navigator.of(context).pop(),
          child: const AppText('取消'),
        ),
        FilledButton(
          onPressed:
              _source == null ||
                  _path == null ||
                  _saving ||
                  _loadingSettings ||
                  (widget.root != null && !_settingsLoaded)
              ? null
              : _save,
          child: AppText(widget.root == null ? '添加' : '保存'),
        ),
      ],
    );
  }
}

class _FilmDiscoverySettings extends StatefulWidget {
  const _FilmDiscoverySettings({
    required this.discovery,
    required this.sources,
    required this.catalog,
    required this.saving,
    required this.onAction,
  });

  final FilmRelationDiscovery discovery;
  final Map<String, String> sources;
  final FilmCatalogController catalog;
  final bool saving;
  final Future<void> Function(Future<void> Function()) onAction;

  @override
  State<_FilmDiscoverySettings> createState() => _FilmDiscoverySettingsState();
}

class _FilmDiscoverySettingsState extends State<_FilmDiscoverySettings> {
  String? _source;
  String? get _selectedSource =>
      widget.catalog.sourceId ??
      (widget.sources.containsKey(_source) ? _source : null);

  Future<void> _sourceLicenses() => showGlassDialog<void>(
    context: context,
    builder: (context) => SPDialog(
      title: const AppText('作品关联数据源许可'),
      content: const Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('Wikidata · CC0'),
          SelectableText('https://www.wikidata.org/wiki/Wikidata:Licensing'),
          SizedBox(height: 12),
          Text('Bangumi · CC BY-SA'),
          SelectableText('https://bgm.tv/about/copyright'),
          SelectableText('https://github.com/bangumi/Archive'),
          SizedBox(height: 12),
          Text('open-ani/bangumi-tmdb · CC BY 4.0'),
          SelectableText(
            'https://github.com/open-ani/bangumi-tmdb/blob/main/NOTICE.md',
          ),
        ],
      ),
      actions: [
        SPButton.dialog(
          onPressed: () => Navigator.of(context).pop(),
          label: const AppText('关闭'),
        ),
      ],
    ),
  );

  Future<void> _openReview() => showGlassDialog<void>(
    context: context,
    builder: (_) => _FilmDiscoveryReviewDialog(
      catalog: widget.catalog,
      discovery: widget.discovery,
      sourceId: _selectedSource,
    ),
  );

  Future<void> _installBangumi() async {
    final discovery = widget.discovery;
    final offer = await discovery.checkBangumiUpdate();
    if (offer == null || !mounted) return;
    if (offer.alreadyInstalled) {
      await showGlassDialog<void>(
        context: context,
        builder: (context) => SPDialog(
          title: const AppText('Bangumi 数据已是最新版本'),
          actions: [
            SPButton.dialog(
              onPressed: () => Navigator.pop(context),
              label: const AppText('关闭'),
            ),
          ],
        ),
      );
      return;
    }
    final confirmed = await showGlassDialog<bool>(
      context: context,
      builder: (context) => SPDialog(
        title: const AppText('下载 Bangumi 关系数据'),
        content: Text(
          context.l10n.format(
            offer.mappingOnly
                ? '将下载约 {download} MiB 的季集映射，需预留 {disk} MiB。现有归档索引可继续使用。'
                : '将从官方仓库下载约 {download} MiB 数据，安装需预留 {disk} MiB。首次安装后可离线发现待确认关联。',
            {
              'download': (offer.downloadBytes / (1024 * 1024)).ceil(),
              'disk': (offer.diskBytes / (1024 * 1024)).ceil(),
            },
          ),
        ),
        actions: [
          SPButton.dialog(
            onPressed: () => Navigator.pop(context, false),
            label: const AppText('取消'),
          ),
          SPButton.dialog(
            kind: SPButtonKind.primary,
            onPressed: () => Navigator.pop(context, true),
            label: const AppText('下载 Bangumi 关系数据'),
          ),
        ],
      ),
    );
    if (!mounted || confirmed != true) return;
    await discovery.installBangumi(offer);
  }

  String _discoverySourceStats(
    Map<FilmDiscoveryState, int>? states,
  ) => context.l10n.format(
    '已检查 {checked} 项 · 等待 {queued} 项 · 无证据 {empty} 项 · 失败 {failed} 项 · 跳过 {skipped} 项 · 取消 {cancelled} 项',
    {
      'checked': states?[FilmDiscoveryState.checked] ?? 0,
      'queued': states?[FilmDiscoveryState.queued] ?? 0,
      'empty': states?[FilmDiscoveryState.noEvidence] ?? 0,
      'failed': states?[FilmDiscoveryState.failed] ?? 0,
      'skipped': states?[FilmDiscoveryState.skipped] ?? 0,
      'cancelled': states?[FilmDiscoveryState.cancelled] ?? 0,
    },
  );

  Widget _providerTasks(
    FilmRelationDiscovery discovery,
    String provider,
    bool disabled,
  ) {
    final states = discovery.progress.providerStates[provider];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: 8,
      children: [
        Text(
          filmDiscoveryProviderName(provider),
          style: Theme.of(context).textTheme.titleSmall,
        ),
        if (states != null)
          Text(
            _discoverySourceStats(states),
            style: Theme.of(context).textTheme.bodySmall,
          ),
        if (discovery.providerErrors.containsKey(provider))
          const AppText('发现未完成，已保存的关系仍可使用。'),
        if (states?.isNotEmpty == true)
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              if (discovery.enabled &&
                  discovery.providerEnabled(provider) &&
                  (states?[FilmDiscoveryState.failed] ?? 0) > 0)
                SPButton(
                  onPressed: disabled
                      ? null
                      : () => widget.onAction(
                          () => discovery.discover(
                            sourceId: _selectedSource,
                            providerId: provider,
                            onlyFailed: true,
                          ),
                        ),
                  label: const AppText('重试失败任务'),
                ),
              if ((states?[FilmDiscoveryState.queued] ?? 0) > 0)
                SPButton(
                  onPressed: disabled
                      ? null
                      : () => widget.onAction(
                          () => discovery.cancel(providerId: provider),
                        ),
                  label: const AppText('取消发现'),
                ),
              SPButton(
                onPressed: disabled ? null : () => _clear(provider: provider),
                label: const AppText('清除本数据源缓存'),
              ),
            ],
          ),
      ],
    );
  }

  Widget _bangumiToggle(FilmRelationDiscovery discovery, bool disabled) {
    final version = discovery.bangumiVersion;
    return SPToggleTile(
      title: const Text('Bangumi'),
      subtitle: version == null
          ? const AppText('下载数据后可离线发现动漫关联，关系候选由人工确认。')
          : Text(
              context.l10n.format('已安装 {date} · {version}', {
                'date': DateTime.fromMillisecondsSinceEpoch(
                  version.revision,
                  isUtc: true,
                ).toIso8601String().split('T').first,
                'version': version.mapping.substring(0, 8),
              }),
            ),
      value: version != null && discovery.providerEnabled('bangumi'),
      onChanged: disabled || discovery.bangumiWorking || version == null
          ? null
          : (value) => widget.onAction(
              () => discovery.setProviderEnabled('bangumi', value),
            ),
    );
  }

  Widget _bangumiTasks(FilmRelationDiscovery discovery, bool disabled) {
    final version = discovery.bangumiVersion;
    final progress = discovery.bangumiProgress;
    final canInstall = !disabled && !discovery.bangumiWorking;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: 8,
      children: [
        Text('Bangumi', style: Theme.of(context).textTheme.titleSmall),
        if (discovery.progress.providerStates['bangumi'] case final states?)
          Text(
            _discoverySourceStats(states),
            style: Theme.of(context).textTheme.bodySmall,
          ),
        if (discovery.bangumiWorking)
          if (progress == null)
            const AppText('正在检查 Bangumi 数据…')
          else if (progress.indexing)
            const AppText('正在校验并构建 Bangumi 索引…')
          else
            Text(
              context.l10n.format('Bangumi 下载 {percent}%', {
                'percent': (progress.received * 100 / progress.total).floor(),
              }),
            ),
        if (progress != null && !progress.indexing && !discovery.bangumiPaused)
          LinearProgressIndicator(value: progress.received / progress.total),
        if (discovery.bangumiError case final error?)
          AppText(switch (error) {
            'bangumiDiskFull' => '磁盘空间不足，释放空间后可重试。',
            'bangumiDataset' => 'Bangumi 数据校验失败，请稍后重试。',
            'bangumiStorage' => '无法读写 Bangumi 数据，请检查磁盘后重试。',
            _ => '无法获取 Bangumi 数据，请检查网络后重试。',
          }),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            if (!discovery.bangumiWorking) ...[
              SPButton(
                onPressed: canInstall ? _installBangumi : null,
                label: AppText(
                  version == null ? '下载 Bangumi 关系数据' : '更新 Bangumi 数据',
                ),
              ),
              if (version != null)
                SPButton(
                  onPressed: canInstall
                      ? () => _clear(provider: 'bangumi')
                      : null,
                  label: const AppText('删除 Bangumi 数据'),
                ),
              if (discovery.enabled &&
                  discovery.providerEnabled('bangumi') &&
                  (discovery
                              .progress
                              .providerStates['bangumi']?[FilmDiscoveryState
                              .failed] ??
                          0) >
                      0)
                SPButton(
                  onPressed: canInstall
                      ? () => widget.onAction(
                          () => discovery.discover(
                            providerId: 'bangumi',
                            sourceId: _selectedSource,
                            onlyFailed: true,
                          ),
                        )
                      : null,
                  label: const AppText('重试失败任务'),
                ),
            ] else ...[
              if (progress != null && !progress.indexing)
                SPButton(
                  onPressed: () =>
                      discovery.pauseBangumiInstall(!discovery.bangumiPaused),
                  label: AppText(discovery.bangumiPaused ? '继续下载' : '暂停下载'),
                ),
              SPButton(
                onPressed: discovery.cancelBangumiInstall,
                label: const AppText('取消'),
              ),
            ],
          ],
        ),
      ],
    );
  }

  Future<void> _clear({String? provider}) async {
    final confirmed = await showGlassDialog<bool>(
      context: context,
      builder: (context) => SPDialog(
        title: provider == null
            ? const AppText('清除外部关联数据')
            : Text(
                '${filmDiscoveryProviderName(provider)} · ${context.l10n.text('清除外部关联数据')}',
              ),
        content: AppText(
          provider == null || provider == 'bangumi'
              ? '删除相应的本地 Bangumi 数据和外部证据，保留人工关联、拒绝和排序。'
              : '移除外部证据和待确认结果，保留人工关联、拒绝和排序。',
        ),
        actions: [
          SPButton.dialog(
            onPressed: () => Navigator.pop(context, false),
            label: const AppText('取消'),
          ),
          SPButton.dialog(
            kind: SPButtonKind.primary,
            onPressed: () => Navigator.pop(context, true),
            label: const AppText('清除外部关联数据'),
          ),
        ],
      ),
    );
    if (mounted && confirmed == true) {
      await widget.onAction(() => widget.discovery.clear(providerId: provider));
    }
  }

  @override
  Widget build(BuildContext context) {
    final discovery = widget.discovery;
    return ListenableBuilder(
      listenable: discovery,
      builder: (context, _) {
        final status = discovery.progress;
        final queued = status.count(FilmDiscoveryState.queued);
        final discovering =
            discovery.enabled && (discovery.running || queued > 0);
        final checked = status.count(FilmDiscoveryState.checked);
        final empty = status.count(FilmDiscoveryState.noEvidence);
        final failed = status.count(FilmDiscoveryState.failed);
        final skipped = status.count(FilmDiscoveryState.skipped);
        final any =
            status.taskCount > 0 ||
            status.relations > 0 ||
            status.candidates > 0 ||
            status.series > 0;
        final disabled = !discovery.ready || widget.saving;
        final source = _selectedSource;
        final networkProviders = discovery.providerIds.where(
          (provider) => provider != 'bangumi',
        );
        final providersWithTasks = networkProviders.where(
          (provider) =>
              status.providerStates[provider]?.isNotEmpty == true ||
              discovery.providerErrors.containsKey(provider),
        );
        final theme = Theme.of(context);
        final statusStyle = theme.textTheme.bodySmall?.copyWith(
          color: theme.colorScheme.onSurfaceVariant,
        );
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SPToggleTile(
              key: const Key('film-relation-discovery-enabled'),
              title: const AppText('自动发现作品关联'),
              subtitle: const AppText('在线查询会向服务方发送公开作品 ID 并暴露 IP，关闭后仍可查看本地结果。'),
              value: discovery.enabled,
              onChanged: disabled
                  ? null
                  : (value) =>
                        widget.onAction(() => discovery.setEnabled(value)),
            ),
            for (final provider in networkProviders)
              SPToggleTile(
                title: Text(filmDiscoveryProviderName(provider)),
                subtitle: const AppText('查询库内作品的公开关联资料。'),
                value: discovery.providerEnabled(provider),
                onChanged: disabled
                    ? null
                    : (value) => widget.onAction(
                        () => discovery.setProviderEnabled(provider, value),
                      ),
              ),
            if (discovery.canInstallBangumi)
              _bangumiToggle(discovery, disabled),
            const SizedBox(height: 12),
            SettingsProgressPanel(
              key: const Key('film-relation-task-progress-panel'),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                spacing: 10,
                children: [
                  Row(
                    children: [
                      Icon(
                        SPIcons.diagnostic,
                        color: theme.colorScheme.primary,
                        size: 20,
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: AppText(
                          '作品关联任务进度',
                          style: theme.textTheme.titleSmall,
                        ),
                      ),
                    ],
                  ),
                  if (discovery.enabled && discovery.paused)
                    AppText('作品关联发现已暂停', style: statusStyle)
                  else if (discovering)
                    AppText('正在发现关联…', style: statusStyle)
                  else if ((!discovery.enabled || queued == 0) &&
                      !discovery.bangumiWorking &&
                      !any)
                    AppText('空闲', style: statusStyle),
                  if (discovering && status.taskCount > 0)
                    LinearProgressIndicator(
                      value:
                          1 -
                          status.providerStates.values.fold<int>(
                                0,
                                (count, states) =>
                                    count +
                                    (states[FilmDiscoveryState.queued] ?? 0),
                              ) /
                              status.taskCount,
                    ),
                  if (any)
                    Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      spacing: 4,
                      children: [
                        if (status.states.isNotEmpty)
                          Text(
                            context.l10n.format(
                              '已检查 {checked} 部 · 等待 {queued} 部 · 无证据 {empty} 部 · 跳过 {skipped} 部 · 失败 {failed} 部',
                              {
                                'checked': checked + empty,
                                'queued': queued,
                                'empty': empty,
                                'skipped': skipped,
                                'failed': failed,
                              },
                            ),
                            style: statusStyle,
                          ),
                        if (status.taskCount > 0)
                          Text(
                            context.l10n.format('数据源任务共 {count} 项', {
                              'count': status.taskCount,
                            }),
                            style: statusStyle,
                          ),
                        Text(
                          context.l10n.format(
                            '自动关系 {relations} 条 · 待确认 {candidates} 条 · 系列 {series} 个',
                            {
                              'relations': status.relations,
                              'candidates': status.candidates,
                              'series': status.series,
                            },
                          ),
                          style: statusStyle,
                        ),
                      ],
                    ),
                  if (discovery.enabled &&
                      discovery.lastError != null &&
                      discovery.providerErrors.isEmpty)
                    const AppText('发现未完成，已保存的关系仍可使用。'),
                  if (discovery.enabled &&
                      widget.catalog.sourceId == null &&
                      widget.sources.isNotEmpty)
                    SPDropdownButtonFormField<String>(
                      key: ValueKey(source),
                      initialValue: source ?? '',
                      isExpanded: true,
                      menuIcon: SPIcons.library,
                      decoration: InputDecoration(
                        labelText: context.l10n.text('发现范围'),
                        prefixIcon: const Icon(SPIcons.library),
                      ),
                      items: [
                        DropdownMenuItem(
                          value: '',
                          child: const AppText('全部影视库'),
                        ),
                        for (final entry in widget.sources.entries)
                          DropdownMenuItem(
                            value: entry.key,
                            child: Text(
                              entry.value,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                      ],
                      onChanged: disabled
                          ? null
                          : (value) => setState(() => _source = value),
                    ),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      if (discovery.enabled)
                        SPButton(
                          key: const Key('film-relation-discover'),
                          onPressed: disabled
                              ? null
                              : () => widget.onAction(
                                  () => discovery.discover(sourceId: source),
                                ),
                          label: const AppText('发现关联'),
                        ),
                      if (discovery.enabled &&
                          (queued > 0 || discovery.paused)) ...[
                        SPButton(
                          onPressed: disabled
                              ? null
                              : () => widget.onAction(
                                  () => discovery.setPaused(!discovery.paused),
                                ),
                          label: AppText(discovery.paused ? '继续发现' : '暂停发现'),
                        ),
                        if (queued > 0)
                          SPButton(
                            onPressed: disabled
                                ? null
                                : () => widget.onAction(discovery.cancel),
                            label: const AppText('取消发现'),
                          ),
                      ],
                      SPButton(
                        key: const Key('film-relation-review'),
                        onPressed: disabled ? null : _openReview,
                        label: const AppText('查看待确认'),
                      ),
                      SPButton(
                        onPressed: _sourceLicenses,
                        label: const AppText('作品关联数据源许可'),
                      ),
                      if (any)
                        SPButton(
                          onPressed: disabled ? null : _clear,
                          label: const AppText('清除外部关联数据'),
                        ),
                    ],
                  ),
                  if (providersWithTasks.isNotEmpty ||
                      discovery.canInstallBangumi)
                    const Divider(height: 1),
                  for (final provider in providersWithTasks)
                    _providerTasks(discovery, provider, disabled),
                  if (discovery.canInstallBangumi)
                    _bangumiTasks(discovery, disabled),
                ],
              ),
            ),
          ],
        );
      },
    );
  }
}

class _FilmDiscoveryReviewDialog extends StatefulWidget {
  const _FilmDiscoveryReviewDialog({
    required this.catalog,
    required this.discovery,
    required this.sourceId,
  });

  final FilmCatalogController catalog;
  final FilmRelationDiscovery discovery;
  final String? sourceId;

  @override
  State<_FilmDiscoveryReviewDialog> createState() =>
      _FilmDiscoveryReviewDialogState();
}

class _FilmDiscoveryReviewDialogState
    extends State<_FilmDiscoveryReviewDialog> {
  static const _pageSize = 50;
  final _scroll = SmoothWheelScrollController();
  late Future<List<FilmDiscoveryReviewItem>> _items;
  int _offset = 0;
  String _provider = '';
  String _kind = '';
  String _reason = '';
  bool _opening = false;

  @override
  void initState() {
    super.initState();
    _items = _read();
  }

  Future<List<FilmDiscoveryReviewItem>> _read() =>
      widget.catalog.store.filmDiscoveryReview(
        sourceId: widget.sourceId,
        sourceIds: widget.discovery.activeSources(),
        provider: _provider.isEmpty ? null : _provider,
        identityOnly: _kind.isEmpty ? null : _kind == 'identity',
        reason: _reason.isEmpty
            ? null
            : FilmDiscoveryDecision.values.byName(_reason),
        limit: _pageSize + 1,
        offset: _offset,
      );

  void _page(int offset) {
    if (_scroll.hasClients) _scroll.jumpTo(0);
    setState(() {
      _offset = offset;
      _items = _read();
    });
  }

  Future<void> _open(FilmDiscoveryReviewItem item) async {
    setState(() => _opening = true);
    final saved = await showFilmRelationDialog(
      context,
      catalog: widget.catalog,
      work: item.work,
      reviewTarget: item.targetIdentity ?? item.work.identity,
    );
    if (!mounted) return;
    setState(() => _opening = false);
    if (saved == true) _page(0);
  }

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  String _title(String title, int? year) =>
      year == null ? title : '$title ($year)';

  Widget _filter(
    String label,
    String value,
    Map<String, String> choices,
    ValueChanged<String> update,
  ) => SizedBox(
    width: 190,
    child: SPDropdownButtonFormField<String>(
      key: ValueKey((label, value)),
      initialValue: value,
      isExpanded: true,
      decoration: InputDecoration(labelText: context.l10n.text(label)),
      items: [
        const DropdownMenuItem(value: '', child: AppText('全部')),
        for (final entry in choices.entries)
          DropdownMenuItem(value: entry.key, child: AppText(entry.value)),
      ],
      onChanged: (next) {
        if (next == null) return;
        update(next);
        _page(0);
      },
    ),
  );

  @override
  Widget build(BuildContext context) => SPDialog(
    title: const AppText('查看待确认'),
    content: ConstrainedBox(
      constraints: BoxConstraints(
        minWidth: 680,
        maxWidth: 680,
        maxHeight: MediaQuery.sizeOf(context).height * .5,
      ),
      child: FutureBuilder(
        future: _items,
        builder: (context, snapshot) {
          if (snapshot.connectionState != ConnectionState.done) {
            return const SizedBox(
              height: 184,
              child: Center(child: CircularProgressIndicator()),
            );
          }
          if (snapshot.hasError) {
            return Center(
              heightFactor: 1,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const AppText('无法读取作品关联'),
                  TextButton(
                    onPressed: () => _page(_offset),
                    child: const AppText('重试'),
                  ),
                ],
              ),
            );
          }
          final items = snapshot.requireData;
          return Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (items.isNotEmpty ||
                  _provider.isNotEmpty ||
                  _kind.isNotEmpty ||
                  _reason.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      _filter('待确认类型', _kind, {
                        'identity': '作品身份待确认',
                        'relation': '待确认关联',
                      }, (value) => _kind = value),
                      _filter('数据源', _provider, {
                        for (final id in widget.discovery.providerIds)
                          id: filmDiscoveryProviderName(id),
                      }, (value) => _provider = value),
                      _filter('待确认原因', _reason, {
                        for (final reason in FilmDiscoveryDecision.values)
                          if (reason != FilmDiscoveryDecision.automatic &&
                              reason != FilmDiscoveryDecision.scoped)
                            reason.name: filmDiscoveryReasonLabel(reason),
                      }, (value) => _reason = value),
                    ],
                  ),
                ),
              Flexible(
                child: DirectoryScrollView(
                  controller: _scroll,
                  builder: (scroll) => items.isEmpty
                      ? SingleChildScrollView(
                          controller: scroll,
                          child: const ImmersiveEmptyState(
                            icon: SPIcons.checklist,
                            title: '暂无待确认结果',
                            padding: EdgeInsets.zero,
                          ),
                        )
                      : ListView.builder(
                          controller: scroll,
                          itemCount: math.min(items.length, _pageSize),
                          itemBuilder: (context, index) {
                            final item = items[index];
                            return ListTile(
                              onTap: _opening ? null : () => _open(item),
                              title: Text(
                                _title(item.work.title, item.work.year),
                              ),
                              subtitle: item.targetTitle == null
                                  ? const AppText('作品身份待确认')
                                  : Text(
                                      _title(
                                        item.targetTitle!,
                                        item.targetYear,
                                      ),
                                    ),
                              trailing: const Icon(SPIcons.chevronRight),
                            );
                          },
                        ),
                ),
              ),
              if (_offset > 0 || items.length > _pageSize)
                Wrap(
                  alignment: WrapAlignment.end,
                  spacing: 8,
                  children: [
                    TextButton(
                      onPressed: _offset == 0
                          ? null
                          : () => _page(_offset - _pageSize),
                      child: const AppText('上一页'),
                    ),
                    TextButton(
                      onPressed: items.length <= _pageSize
                          ? null
                          : () => _page(_offset + _pageSize),
                      child: const AppText('下一页'),
                    ),
                  ],
                ),
            ],
          );
        },
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.of(context).pop(),
        child: const AppText('关闭'),
      ),
    ],
  );
}
