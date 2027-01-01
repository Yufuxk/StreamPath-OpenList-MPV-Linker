part of 'mpv_manager_page.dart';

extension _MpvResources on _MpvManagerPageState {
  MpvLocalScript? get _selectedScript {
    if (_independentScriptOptions) return null;
    final scripts = _installation?.scripts ?? const [];
    return scripts.where((script) => script.path == _scriptPath).firstOrNull ??
        scripts.firstOrNull;
  }

  List<MpvManagedFile> get _scriptOptionFiles {
    final files = _installation?.files.where(
      (file) => file.kind == MpvDocumentKind.scriptOptions,
    );
    final script = _selectedScript;
    return files?.where((file) {
          final config = script?.configPath;
          return script == null ||
              (config != null && p.equals(file.path, config));
        }).toList() ??
        [];
  }

  Future<void> _selectScript(MpvLocalScript? script) async {
    if (_busy) return;
    _activeDraft?.endEditGroup();
    _documentGeneration++;
    _updateParameter(() {
      _scriptPath = script?.path;
      _independentScriptOptions = script == null;
      _document = null;
      _search.clear();
    });
    final file = _scriptOptionFiles.firstOrNull;
    if (file != null) await _open(file);
  }

  Widget _scriptWorkspace() {
    final installation = _installation!;
    final selected = _selectedScript;
    final autoBlocked = installation.diagnostics.contains('noAutoScripts');
    final query = _scriptSearch.text.trim().toLowerCase();
    final scripts = installation.scripts.where((script) {
      return p.basename(script.path).toLowerCase().contains(query) &&
          (_scriptLoadFilter == null ||
              (_scriptLoadFilter! ? script.explicit : script.automatic)) &&
          (_scriptDisabledFilter == null ||
              _scriptDisabledFilter == script.disabled);
    }).toList();
    final scale = MediaQuery.textScalerOf(context).scale(14) / 14;
    final rowHeight = 56 + (scale - 1) * 20;
    final reveal = _scriptRevealPath;
    if (reveal != null) {
      _scriptRevealPath = null;
      final index = scripts.indexWhere((item) => p.equals(item.path, reveal));
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && index >= 0 && _scriptListScroll.hasClients) {
          final position = _scriptListScroll.position;
          position.jumpTo(
            (rowHeight * index).clamp(0.0, position.maxScrollExtent),
          );
        }
      });
    }
    final editor = [
      if (autoBlocked) _description('此目录当前未自动加载脚本，文件启停不会覆盖全局设置。'),
      if (selected != null)
        KeyedSubtree(
          key: _scriptDetailsAnchor,
          child: _scriptDetails(selected, autoBlocked: autoBlocked),
        )
      else
        _description('按脚本自身规则读取键和值，未知参数保持文本编辑。'),
      if (_document?.kind == MpvDocumentKind.scriptOptions)
        for (final (index, child) in _editor().indexed)
          index == 0
              ? KeyedSubtree(key: _scriptConfigAnchor, child: child)
              : child,
    ];
    final importEntry = Platform.isWindows
        ? _importEntry(MpvImportKind.script)
        : null;
    return LayoutBuilder(
      builder: (context, constraints) {
        final wide =
            constraints.maxWidth >= 960 * scale &&
            constraints.maxHeight >= 460 * scale;
        final scriptRows = scripts.isEmpty
            ? _description('没有匹配的本地脚本。')
            : DirectoryScrollView(
                controller: _scriptListScroll,
                builder: (controller) => ListView.builder(
                  controller: controller,
                  itemCount: scripts.length,
                  itemExtent: rowHeight,
                  itemBuilder: (context, index) {
                    final script = scripts[index];
                    return SPTile(
                      key: ValueKey(script.path),
                      selected: identical(script, selected),
                      onTap: _busy
                          ? null
                          : () => _perform(() => _selectScript(script)),
                      child: ListTile(
                        title: Text(
                          p.basename(script.path),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    );
                  },
                ),
              );
        final panel = Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SizedBox(
              height: AppTheme.controlHeight + (scale - 1) * 14,
              child: SPSearchField(
                controller: _scriptSearch,
                hintText: context.l10n.text('搜索本地脚本'),
                onSearch: (_) => _updateParameter(() {}),
                onChanged: (_) => _updateParameter(() {}),
              ),
            ),
            const SizedBox(height: 8),
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(
                  child: _scriptFilter('脚本加载方式', _scriptLoadFilter, (
                    '所有加载方式',
                    '显式加载',
                    '自动加载目录',
                  ), (value) => _scriptLoadFilter = value),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: _scriptFilter(
                    '脚本文件状态',
                    _scriptDisabledFilter,
                    ('所有文件状态', '已停用', '已启用'),
                    (value) => _scriptDisabledFilter = value,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            if (scripts.isEmpty)
              scriptRows
            else if (wide)
              Expanded(child: scriptRows)
            else
              SizedBox(
                height: (scripts.length <= 4 ? scripts.length : 4) * rowHeight,
                child: scriptRows,
              ),
            const SizedBox(height: 8),
            SPButton(
              kind: _independentScriptOptions
                  ? SPButtonKind.tonal
                  : SPButtonKind.secondary,
              onPressed: _busy
                  ? null
                  : () => _perform(() => _selectScript(null)),
              label: const AppText('独立脚本配置'),
            ),
          ],
        );
        if (!wide) {
          return DirectoryScrollView(
            key: const Key('mpv-script-config-scroll'),
            builder: (controller) => ListView(
              controller: controller,
              padding: const EdgeInsets.fromLTRB(24, 16, 24, 24),
              children: [
                ?importEntry,
                const SizedBox(height: 12),
                panel,
                const SizedBox(height: 16),
                ...editor,
              ],
            ),
          );
        }
        return Align(
          alignment: Alignment.topCenter,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 1248),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(24, 16, 24, 24),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (importEntry != null) ...[
                    importEntry,
                    const SizedBox(height: 12),
                  ],
                  Expanded(
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        SizedBox(width: 330 * scale, child: panel),
                        const SizedBox(width: 20),
                        Expanded(
                          child: KeyedSubtree(
                            key: const Key('mpv-script-config-scroll'),
                            child: DirectoryScrollView(
                              key: ValueKey(selected?.path),
                              builder: (controller) => ListView(
                                controller: controller,
                                children: editor,
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _scriptFilter(
    String label,
    bool? value,
    (String, String, String) labels,
    ValueChanged<bool?> update,
  ) => _ManagerField(
    label: label,
    child: SPDropdownButtonFormField<int>(
      initialValue: value == null
          ? 0
          : value
          ? 1
          : 2,
      isExpanded: true,
      items: [
        for (final (index, name) in [labels.$1, labels.$2, labels.$3].indexed)
          DropdownMenuItem(
            value: index,
            child: AppText(name, maxLines: 1, overflow: TextOverflow.ellipsis),
          ),
      ],
      onChanged: (value) {
        if (value != null) {
          _updateParameter(() => update(value == 0 ? null : value == 1));
        }
      },
    ),
  );

  Widget _scriptDetails(MpvLocalScript script, {required bool autoBlocked}) {
    final source = script.source;
    final config = script.configPath;
    return _resourceCard(
      title: source == null
          ? context.l10n.format('{path}（尚不存在）', {
              'path': p.basename(script.path),
            })
          : p.basename(script.path),
      path: [
        script.path,
        if (source != null && !p.equals(source, script.path)) source,
        if (script.automatic)
          context.l10n.text(autoBlocked ? '全局已关闭自动加载' : '自动加载目录'),
        if (script.explicit) context.l10n.text('显式加载'),
        context.l10n.text(script.disabled ? '已停用' : '已启用'),
        config ?? context.l10n.text('未关联脚本配置'),
        if (config != null && script.schema != null)
          context.l10n.text('已验证的插件参数'),
      ].join('\n'),
      actions: [
        if (source != null)
          SPButton(
            onPressed: _busy
                ? null
                : () => _source(source, MpvDocumentKind.source),
            icon: const Icon(SPIcons.document, size: 16),
            label: const AppText('源码'),
          ),
        if (config != null)
          SPButton(
            onPressed: _busy ? null : _revealCurrentScriptConfig,
            label: const AppText('配置'),
          ),
        for (final load in script.loads)
          SPButton(
            onPressed: _busy
                ? null
                : load.file == null
                ? _leaveRoute
                : () {
                    _pendingScriptLoad = load;
                    _select(_Tab.options);
                  },
            label: Text(
              load.file == null
                  ? '--${load.key} · ${context.l10n.text('播放设置')}'
                  : '${p.basename(load.file!)} · ${context.l10n.format('第 {line} 行', {'line': load.line!})}',
            ),
          ),
        if (script.automatic && !script.explicit && source != null)
          SPButton(
            onPressed: _busy
                ? null
                : () => _perform(() => _toggleScript(script)),
            label: AppText(script.disabled ? '启用脚本' : '停用脚本'),
          ),
        SPButton(
          onPressed: _busy ? null : () => _associate(script),
          label: const AppText('关联配置'),
        ),
      ],
    );
  }

  Future<void> _revealCurrentScriptConfig() async {
    final details = _scriptDetailsAnchor.currentContext;
    if (details != null) {
      await Scrollable.ensureVisible(details, alignment: 0);
      await WidgetsBinding.instance.endOfFrame;
    }
    final config = _scriptConfigAnchor.currentContext;
    if (config != null && config.mounted) {
      await Scrollable.ensureVisible(config, alignment: 0);
    }
  }

  Future<void> _openScriptLoad(MpvScriptLoad load) async {
    final file = _tabFiles
        .where((file) => p.equals(file.path, load.file!))
        .firstOrNull;
    if (file != null) {
      await _open(file);
      final doc = _document;
      if (!mounted || _tab != _Tab.options || doc == null) return;
      final matches = doc.entries.where(
        (line) =>
            line.enabled && line.key == load.key && line.value == load.value,
      );
      final line =
          matches.where((line) => line.number == load.line).firstOrNull ??
          (matches.length == 1 ? matches.single : null);
      if (line != null) {
        await _jumpToOption(((file, doc), line));
        return;
      }
    } else if (_tabFiles.isNotEmpty) {
      await _open(_preferredFile(_tabFiles));
    }
    _notice('定位目标已修改，请重新查找。');
  }

  Future<void> _toggleScript(MpvLocalScript script) async {
    final enabled = script.disabled;
    final target = enabled
        ? script.path.substring(0, script.path.length - '.disable'.length)
        : '${script.path}.disable';
    final action = enabled ? '启用脚本' : '停用脚本';
    final confirmed = await showGlassDialog<bool>(
      context: context,
      builder: (dialogContext) => SPDialog(
        title: AppText(action),
        content: SelectableText('${script.path}\n→ $target'),
        actions: [
          OutlinedButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: AppText(context.l10n.text('取消')),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: AppText(action),
          ),
        ],
      ),
    );
    if (!mounted || confirmed != true || _busy) return;
    _updateParameter(() => _busy = true);
    try {
      for (final path in [script.source, script.configPath].nonNulls) {
        final document = await widget.store.load(path, MpvDocumentKind.source);
        _requireCleanDraft(document.path);
      }
      for (final draft in _drafts.values.where(
        (draft) => draft.document.kind == MpvDocumentKind.options,
      )) {
        if (draft.document.entries.any(
          (line) =>
              line.enabled &&
              mpvScriptPaths(line.key, line.value).any(
                (path) => p.equals(
                  resolveMpvPath(
                        path,
                        _installation!.roots,
                        _installation!.executable,
                      ) ??
                      '',
                  script.path,
                ),
              ),
        )) {
          throw const MpvManagerException('scriptReferenced');
        }
      }
      if (widget.initialInstallation == null) {
        final player = widget.player;
        final current = await discoverMpv(
          player,
          browseRoot: _browseRoot,
          mediaInfo: PlaybackMediaInfo(
            isSeries: player.argInjectionSeriesEnabled,
            isAnime: player.argInjectionAnimeEnabled,
          ),
        );
        if (current.scripts.any(
          (item) => item.explicit && p.equals(item.path, script.path),
        )) {
          throw const MpvManagerException('scriptReferenced');
        }
      }
      await widget.store.renameScript(script.path, enabled);
      if (!mounted) return;
      _scriptPath = target;
      await _scan();
      _notice(enabled ? '脚本文件已启用。' : '脚本文件已停用。');
    } finally {
      if (mounted) _updateParameter(() => _busy = false);
    }
  }

  Future<void> _associate(MpvLocalScript script) async {
    final path = await _ask(
      '关联配置',
      '配置文件路径',
      script.configPath ??
          p.join(
            _installation!.roots.first,
            'script-opts',
            '${p.basenameWithoutExtension(script.path)}.conf',
          ),
    );
    if (path == null) return;
    await _perform(() async {
      await widget.store.associate(script.path, path);
      await _scan();
    });
  }

  MpvScriptSchema? get _currentScriptSchema {
    final document = _document;
    if (document?.kind != MpvDocumentKind.scriptOptions) return null;
    final script = _selectedScript;
    return script?.configPath != null &&
            p.equals(script!.configPath!, document!.path)
        ? script.schema
        : null;
  }

  List<Widget> _shaders() {
    final doc = _document;
    final installation = _installation!;
    final resources = installation.shaders;
    final selectedResource = resources
        .where((path) => p.equals(path, _selectedShaderPath ?? ''))
        .firstOrNull;
    final lines =
        doc?.entries
            .where(
              (line) =>
                  line.block == _block &&
                  (mpvSingleShaderOptions.contains(line.key) ||
                      mpvShaderListOptions.contains(line.key)),
            )
            .toList() ??
        [];
    if (doc != null) {
      final lookupKey = (doc.path, doc.revision, _block, _generation);
      if (_shaderLookupKey != lookupKey) {
        _shaderLookupKey = lookupKey;
        _shaderLookup = inspectMpvPaths(
          {
            for (final line in lines) ...mpvShaderPaths(line.key, line.value),
          }.where((path) => path.isNotEmpty).toList(),
          installation.roots,
          installation.executable,
        );
      }
    }
    return [
      if (Platform.isWindows) _importEntry(MpvImportKind.shader),
      _description('启停和排序只修改所选声明中的引用，着色器文件保留原名。'),
      ..._fileControls(),
      if (doc != null && lines.isNotEmpty)
        FutureBuilder(
          key: ValueKey(_shaderLookupKey),
          future: _shaderLookup,
          builder: (context, snapshot) {
            final file = _tabFiles.firstWhere(
              (file) => p.equals(file.path, doc.path),
            );
            final details = snapshot.data ?? const {};
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (snapshot.hasError) _description('无法检查着色器引用。'),
                for (final line in lines) ...[
                  _description(_locationLabel(((file, doc), line))),
                  _entry(doc, line),
                  if (mpvShaderListOptions.contains(line.key))
                    _shaderOrder(doc, line, resources, details)
                  else if (details[line.value] case final detail?)
                    _shaderLocation(detail),
                ],
              ],
            );
          },
        ),
      const Divider(height: 32),
      AppText('本地着色器文件', style: Theme.of(context).textTheme.titleMedium),
      const SizedBox(height: 12),
      for (final shader in [
        ?selectedResource,
        ...resources.where((shader) => shader != selectedResource),
      ])
        _resourceCard(
          title: p.basename(shader),
          path: shader,
          selected: shader == selectedResource,
          actions: [
            SPButton(
              onPressed: () => _source(shader, MpvDocumentKind.source),
              icon: const Icon(SPIcons.document, size: 16),
              label: const AppText('源码'),
            ),
            SPButton(
              onPressed: doc == null || doc.text == null || _busy || _external
                  ? null
                  : () => _perform(
                      () => _stage(
                        doc,
                        doc.addEntry('glsl-shader', shader, block: _block),
                      ),
                    ),
              label: const AppText('加入当前作用域'),
            ),
          ],
        ),
    ];
  }

  Widget _shaderLocation((String?, bool) detail) {
    final (path, exists) = detail;
    return SelectableText(
      path == null
          ? context.l10n.text('无法解析本地路径')
          : exists
          ? path
          : context.l10n.format('{path}（尚不存在）', {'path': path}),
      contextMenuBuilder: buildSPTextSelectionMenu,
    );
  }

  Widget _shaderOrder(
    MpvDocumentSnapshot doc,
    MpvLine line,
    List<String> resources,
    Map<String, (String?, bool)> details,
  ) {
    final paths = splitMpvPathTokens(line.value);
    final editable = !_busy && !_external && line.enabled;
    Future<void> changePaths(List<String> updated) => _stage(
      doc,
      _shaderChainEdits(doc, line, updated.join(mpvPathSeparator)),
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Align(
          alignment: Alignment.centerLeft,
          child: SPButton(
            onPressed: editable && resources.isNotEmpty
                ? () => _perform(() async {
                    final insertion = await showGlassDialog<(int, String)>(
                      context: context,
                      builder: (_) => _ShaderInsertDialog(
                        paths: paths,
                        resources: resources,
                        configRoot: _installation!.roots.first,
                      ),
                    );
                    if (!mounted || insertion == null) return;
                    final (index, path) = insertion;
                    await changePaths([
                      ...paths.take(index),
                      escapeMpvPathToken(path),
                      ...paths.skip(index),
                    ]);
                  })
                : null,
            label: const AppText('插入本地着色器'),
          ),
        ),
        if (paths.isNotEmpty)
          ReorderableListView.builder(
            key: ValueKey('${doc.revision}-${line.start}-order'),
            shrinkWrap: true,
            physics: const NeverScrollableScrollPhysics(),
            buildDefaultDragHandles: false,
            proxyDecorator: spReorderProxy,
            itemCount: paths.length,
            onReorderItem: (oldIndex, newIndex) {
              if (!editable) return;
              final ordered = [...paths];
              ordered.insert(newIndex, ordered.removeAt(oldIndex));
              unawaited(_perform(() => changePaths(ordered)));
            },
            itemBuilder: (context, index) => ListTile(
              key: ValueKey('$index-${paths[index]}'),
              leading: SPReorderHandle(
                index: index,
                tooltip: context.l10n.text('调整顺序'),
                enabled: editable,
              ),
              title: Text(paths[index]),
              subtitle: switch (details[unescapeMpvPathToken(paths[index])]) {
                final detail? => _shaderLocation(detail),
                null => null,
              },
              trailing: SPButton(
                onPressed: !editable
                    ? null
                    : () => _perform(
                        () => changePaths([...paths]..removeAt(index)),
                      ),
                label: const AppText('移除引用'),
              ),
            ),
          ),
      ],
    );
  }

  List<MpvTextEdit> _shaderChainEdits(
    MpvDocumentSnapshot doc,
    MpvLine line,
    String value,
  ) {
    final previous = _drafts[p.canonicalize(doc.path)]?.previousDocument;
    final original = previous?.entries
        .where(
          (entry) =>
              entry.number == line.number &&
              entry.block == line.block &&
              entry.key == line.key &&
              entry.value == value,
        )
        .firstOrNull;
    // 插入需要补引号时，反向操作恢复插入前的编码形式。
    if (original != null &&
        listEquals(
          previous!.apply(previous.setValue(original, line.value)),
          doc.bytes,
        )) {
      return [
        doc.edit(
          line.start,
          line.contentEnd,
          previous.bytes.sublist(original.start, original.contentEnd),
        ),
      ];
    }
    return doc.setValue(line, value);
  }
}

class _ShaderInsertDialog extends StatefulWidget {
  const _ShaderInsertDialog({
    required this.paths,
    required this.resources,
    required this.configRoot,
  });

  final List<String> paths, resources;
  final String configRoot;

  @override
  State<_ShaderInsertDialog> createState() => _ShaderInsertDialogState();
}

class _ShaderInsertDialogState extends State<_ShaderInsertDialog> {
  String? _path;
  late int _index = widget.paths.length;

  @override
  Widget build(BuildContext context) => SPDialog(
    title: const AppText('插入本地着色器'),
    content: SizedBox(
      width: 560,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _ManagerField(
            label: '本地着色器文件',
            child: SPDropdownButtonFormField<String>(
              isExpanded: true,
              initialValue: _path,
              items: [
                for (final path in widget.resources)
                  DropdownMenuItem(
                    value: path,
                    child: Tooltip(
                      message: path,
                      child: Text(
                        '${p.basename(path)} · ${p.isWithin(widget.configRoot, path) ? p.relative(p.dirname(path), from: widget.configRoot) : p.dirname(path)}',
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ),
              ],
              onChanged: (value) => setState(() => _path = value),
            ),
          ),
          const SizedBox(height: 12),
          _ManagerField(
            label: '插入位置',
            child: SPDropdownButtonFormField<int>(
              isExpanded: true,
              initialValue: _index,
              items: [
                for (var i = 0; i < widget.paths.length; i++)
                  DropdownMenuItem(
                    value: i,
                    child: Text(
                      context.l10n.format('在第 {index} 项之前 · {path}', {
                        'index': i + 1,
                        'path': widget.paths[i],
                      }),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                DropdownMenuItem(
                  value: widget.paths.length,
                  child: const AppText('链末尾'),
                ),
              ],
              onChanged: (value) => setState(() => _index = value!),
            ),
          ),
        ],
      ),
    ),
    actions: [
      OutlinedButton(
        onPressed: () => Navigator.of(context).pop(),
        child: const AppText('取消'),
      ),
      FilledButton(
        onPressed: _path == null
            ? null
            : () => Navigator.of(context).pop((_index, _path!)),
        child: const AppText('插入'),
      ),
    ],
  );
}
