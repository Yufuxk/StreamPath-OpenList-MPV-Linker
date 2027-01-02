part of 'mpv_manager_page.dart';

enum _ShortcutMode { bindings, menu, source }

const _shortcutModes = [
  (_ShortcutMode.bindings, '按键列表'),
  (_ShortcutMode.menu, '菜单树'),
  (_ShortcutMode.source, '源码'),
];

class _MenuBranch {
  _MenuBranch(this.path);

  final String path;
  final groups = <String, _MenuBranch>{};
  final children = <Object>[];

  void add(List<MpvMenuPart> parts, MpvLine? line) {
    var branch = this;
    for (final part in parts.take(parts.length - (line == null ? 0 : 1))) {
      final parent = branch;
      branch = parent.groups.putIfAbsent(part.name, () {
        final child = _MenuBranch(
          parent.path.isEmpty ? part.name : '${parent.path} > ${part.name}',
        );
        parent.children.add(child);
        return child;
      });
    }
    if (line != null) branch.children.add(line);
  }

  Iterable<({String path, int depth, MpvLine? line})> rows([
    int depth = 0,
  ]) sync* {
    for (final child in children) {
      if (child is _MenuBranch) {
        yield (path: child.path, depth: depth, line: null);
        yield* child.rows(depth + 1);
      } else {
        yield (path: path, depth: depth, line: child as MpvLine);
      }
    }
  }
}

extension _ShortcutWorkspace on _MpvManagerPageState {
  void _switchShortcutView(MpvFileDraft draft, _ShortcutMode mode) {
    final view = _parameterView(draft)!;
    if (mode == view.shortcutMode) return;
    draft.endEditGroup();
    _updateParameter(() => view.shortcutMode = mode);
  }

  bool _matchesShortcut(MpvLine line, _ParameterView view) {
    final section = line.effectiveInputSection;
    final category = _inputCategory(line);
    final l10n = context.l10n;
    final text =
        '${line.key} ${line.value} ${line.menuPath} $section $category ${l10n.text(category)}'
            .toLowerCase();
    return (view.shortcutSection == null || view.shortcutSection == section) &&
        (_commandCategory == '全部命令' || category == _commandCategory) &&
        _search.text
            .trim()
            .toLowerCase()
            .split(RegExp(r'\s+'))
            .every(text.contains);
  }

  Widget _shortcutSections(MpvDocumentSnapshot doc, _ParameterView view) {
    final sections = {
      for (final line in doc.entries)
        if (line.inputSection.isNotEmpty) line.inputSection,
      'default',
    };
    return _ManagerField(
      label: '绑定区段',
      child: SPDropdownButtonFormField<String>(
        key: ValueKey((doc.path, view.shortcutSection)),
        initialValue: sections.contains(view.shortcutSection)
            ? view.shortcutSection
            : '',
        isExpanded: true,
        items: [
          const DropdownMenuItem(value: '', child: AppText('全部区段')),
          for (final section in sections)
            DropdownMenuItem(
              value: section,
              child: section == 'default'
                  ? const AppText('默认区段')
                  : Text(section),
            ),
        ],
        onChanged: (section) => _updateParameter(() {
          view.shortcutSection = section == '' ? null : section;
        }),
      ),
    );
  }

  void _checkShortcut(
    MpvDocumentSnapshot doc,
    _ParameterView view,
    MpvLine line,
  ) {
    _updateParameter(() {
      view.checkedRevision = doc.revision;
      if (!view.checkedShortcuts.remove(line.number)) {
        view.checkedShortcuts.add(line.number);
      }
    });
  }

  Widget _shortcutBulkActions(MpvDocumentSnapshot doc, _ParameterView view) {
    final selected = doc.entries
        .where((line) => view.checkedShortcuts.contains(line.number))
        .toList();
    final active = selected.where((line) => !line.menuOnly).toList();
    final editable =
        !_busy &&
        !_external &&
        !view.composing &&
        !_hasInvalidFields(_activeDraft!);
    return Wrap(
      spacing: 8,
      runSpacing: 4,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        Text(context.l10n.format('已选择 {count} 条', {'count': selected.length})),
        for (final enabled in [true, false])
          SPButton(
            onPressed: editable && active.any((line) => line.enabled != enabled)
                ? () => _perform(
                    () => _previewMenuChange(
                      doc,
                      active
                          .expand((line) => doc.setEnabled(line, enabled))
                          .toList(),
                      enabled ? '启用所选绑定' : '停用所选绑定',
                      priority:
                          enabled &&
                          active.any(
                            (line) =>
                                !line.enabled &&
                                doc
                                    .inputConflicts(
                                      line.key,
                                      line.inputSection,
                                      except: line,
                                      includeDisabled: true,
                                    )
                                    .any(
                                      (other) =>
                                          other.enabled ||
                                          active.contains(other),
                                    ),
                          ),
                    ),
                  )
                : null,
            label: AppText(enabled ? '启用所选绑定' : '停用所选绑定'),
          ),
        SPButton(
          onPressed: editable && selected.isNotEmpty
              ? () => _perform(
                  () => _previewMenuChange(
                    doc,
                    selected.expand(doc.remove).toList(),
                    '删除所选行',
                  ),
                )
              : null,
          label: const AppText('删除所选行'),
        ),
        SPButton(
          onPressed: () => _updateParameter(view.checkedShortcuts.clear),
          label: const AppText('取消选择'),
        ),
      ],
    );
  }

  Widget _shortcutWorkspace(MpvFileDraft draft, _ParameterView view) {
    final doc = draft.document;
    return LayoutBuilder(
      builder: (context, size) {
        final inset = (size.maxWidth - 1200).clamp(48.0, double.infinity) / 2;
        final padding = EdgeInsets.fromLTRB(inset, 16, inset, 24);
        if (view.shortcutMode == _ShortcutMode.source) {
          return Padding(
            padding: padding,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                ConstrainedBox(
                  constraints: BoxConstraints(maxHeight: size.maxHeight * .54),
                  child: DirectoryScrollView(
                    builder: (controller) => SingleChildScrollView(
                      controller: controller,
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: _fileControls(),
                      ),
                    ),
                  ),
                ),
                Expanded(
                  child: _parameterSurface(
                    doc.text == null
                        ? const Center(
                            child: AppText('文件不是有效 UTF-8，已保留原文件并设为只读。'),
                          )
                        : Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              Wrap(
                                spacing: 8,
                                children: [
                                  for (final (mode, label) in [
                                    (_ShortcutMode.bindings, '定位按键行'),
                                    (_ShortcutMode.menu, '定位菜单项'),
                                  ])
                                    SPButton(
                                      kind: SPButtonKind.subtle,
                                      onPressed: view.composing
                                          ? null
                                          : () {
                                              final line = _lineForSelection(
                                                doc,
                                                view.source.selection,
                                              );
                                              if (line == null ||
                                                  line.kind !=
                                                      MpvLineKind.entry ||
                                                  (mode == _ShortcutMode.menu &&
                                                      line.menuParts == null)) {
                                                _notice('光标所在行没有可定位的绑定或菜单项。');
                                                return;
                                              }
                                              _locateShortcut(
                                                draft,
                                                view,
                                                line,
                                                mode,
                                              );
                                            },
                                      label: AppText(label),
                                    ),
                                ],
                              ),
                              Expanded(
                                child: _ParameterSource(
                                  key: ValueKey(doc.path),
                                  fieldKey: const ValueKey('mpv-input-source'),
                                  view: view,
                                  readOnly:
                                      _busy || _hasInvalidFormFields(draft),
                                  onInput: (value) =>
                                      _onParameterSource(draft, view, value),
                                  onBlur: draft.endEditGroup,
                                ),
                              ),
                            ],
                          ),
                  ),
                ),
              ],
            ),
          );
        }
        return _shortcutMenu(doc, view, padding);
      },
    );
  }

  void _locateShortcut(
    MpvFileDraft draft,
    _ParameterView view,
    MpvLine line,
    _ShortcutMode mode,
  ) {
    _switchShortcutView(draft, mode);
    _updateParameter(() {
      _locatedShortcutLine = line.number;
      view.shortcutSection = null;
      _commandCategory = '全部命令';
      _search.text = mode == _ShortcutMode.menu ? line.menuPath : line.key;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final anchor = _shortcutAnchor.currentContext;
      if (anchor != null) Scrollable.ensureVisible(anchor, alignment: .25);
    });
  }

  Widget _shortcutRowTools(
    MpvDocumentSnapshot doc,
    _ParameterView view,
    MpvLine line,
    bool disabled,
  ) {
    final draft = _activeDraft!;
    return SPPopupMenuButton<VoidCallback>(
      tooltip: context.l10n.text('快捷键操作'),
      onSelected: (action) => action(),
      itemBuilder: (_) => [
        PopupMenuItem(
          enabled: !view.composing,
          value: () => _locateSource(draft, view, line),
          child: const AppText('在源码中定位'),
        ),
        if (line.menuParts != null)
          PopupMenuItem(
            value: () => _locateShortcut(draft, view, line, _ShortcutMode.menu),
            child: const AppText('定位菜单项'),
          ),
        if (!disabled && line.menuParts != null && !line.menuSeparator)
          PopupMenuItem(
            value: () => _perform(() => _changeMenuBinding(doc, line)),
            child: AppText(line.menuOnly ? '绑定按键' : '解除按键'),
          ),
        PopupMenuItem(
          enabled: !disabled && !line.menuSeparator,
          value: () => _perform(() => _editShortcutCommand(doc, line)),
          child: const AppText('编辑命令'),
        ),
        PopupMenuItem(
          enabled: !disabled,
          value: () => _delete(doc, line),
          child: const AppText('删除'),
        ),
      ],
    );
  }

  Widget _shortcutMenu(
    MpvDocumentSnapshot doc,
    _ParameterView view,
    EdgeInsets padding,
  ) {
    final all = doc.entries.where((line) => line.menuParts != null).toList();
    final editable =
        !_busy &&
        !_external &&
        doc.text != null &&
        !view.composing &&
        !_hasInvalidFields(_activeDraft!);
    final canReorder =
        editable &&
        _search.text.trim().isEmpty &&
        view.shortcutSection == null &&
        _commandCategory == '全部命令' &&
        all.length > 1;
    final tree = _MenuBranch('');
    for (final line in all.where((line) => _matchesShortcut(line, view))) {
      tree.add(line.menuParts!, line);
    }
    for (final group in view.emptyMenuGroups.where(
      (group) =>
          group.toLowerCase().contains(_search.text.trim().toLowerCase()),
    )) {
      tree.add(mpvMenuParts(group)!, null);
    }
    final rows = tree.rows().toList();
    return DirectoryScrollView(
      builder: (controller) => ReorderableListView.builder(
        key: const ValueKey('mpv-menu-tree'),
        scrollController: controller,
        padding: padding,
        buildDefaultDragHandles: false,
        proxyDecorator: spReorderProxy,
        header: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            ..._fileControls(),
            const AppText('菜单树读取 input.conf 的静态声明。动态菜单请查看对应脚本或源码。'),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 4,
              children: [
                SPButton(
                  onPressed: editable
                      ? () => _perform(() => _addMenuItem(doc, '', false))
                      : null,
                  label: const AppText('新增菜单命令'),
                ),
                SPButton(
                  onPressed: editable
                      ? () => _perform(() => _addMenuItem(doc, '', true))
                      : null,
                  label: const AppText('新增分隔项'),
                ),
                SPButton(
                  onPressed: editable
                      ? () => _perform(() => _createMenuGroup(view))
                      : null,
                  label: const AppText('新增菜单分组'),
                ),
              ],
            ),
            if (rows.isEmpty) _description('没有匹配的静态菜单项。'),
            const SizedBox(height: 8),
          ],
        ),
        itemCount: rows.length,
        onReorderItem: (from, to) {
          if (!canReorder || from == to || rows[from].line == null) return;
          final moved = rows[from].line!;
          final remaining = [...rows]..removeAt(from);
          final next = to < remaining.length ? remaining[to] : remaining.last;
          final anchor = remaining
              .skip(to)
              .firstWhere(
                (row) => row.line != null,
                orElse: () => remaining.lastWhere((row) => row.line != null),
              )
              .line!;
          final append = !remaining.skip(to).any((row) => row.line != null);
          final order = [...all]..remove(moved);
          order.insert(order.indexOf(anchor) + (append ? 1 : 0), moved);
          final targetPath = next.path == rows[from].path
              ? moved.menuPath
              : [
                  if (next.path.isNotEmpty) next.path,
                  moved.menuParts!.last.name,
                ].join(' > ');
          _perform(
            () => _previewMenuChange(
              doc,
              doc.reorderMenuRows(order, moved, targetPath),
              '应用菜单排序',
              priority: order.indexed.any(
                (item) =>
                    item.$2 != all[item.$1] &&
                    item.$2.enabled &&
                    !item.$2.menuOnly &&
                    doc
                        .inputConflicts(
                          item.$2.key,
                          item.$2.inputSection,
                          except: item.$2,
                        )
                        .isNotEmpty,
              ),
            ),
          );
        },
        itemBuilder: (context, index) {
          final node = rows[index];
          final line = node.line;
          final indent = (node.depth * 16.0).clamp(0.0, 104.0);
          return Padding(
            key: line == null
                ? ValueKey(('group', node.path))
                : ValueKey(('menu', line.number)),
            padding: EdgeInsetsDirectional.only(start: indent),
            child: line == null
                ? _menuGroupRow(doc, view, node.path, all, editable)
                : _menuLeafRow(doc, view, line, index, editable, canReorder),
          );
        },
      ),
    );
  }

  Widget _menuLeafRow(
    MpvDocumentSnapshot doc,
    _ParameterView view,
    MpvLine line,
    int index,
    bool editable,
    bool canReorder,
  ) {
    final draft = _activeDraft!;
    final parts = line.menuParts!;
    return SPTile(
      key: _locatedShortcutLine == line.number ? _shortcutAnchor : null,
      outlinedSelection: true,
      selected: _locatedShortcutLine == line.number,
      onTap: () => _updateParameter(() => _locatedShortcutLine = line.number),
      child: ListTile(
        leading: Checkbox(
          semanticLabel: context.l10n.format('选择第 {line} 行', {
            'line': line.number,
          }),
          value: view.checkedShortcuts.contains(line.number),
          onChanged: editable ? (_) => _checkShortcut(doc, view, line) : null,
        ),
        title: line.menuSeparator
            ? const AppText('菜单分隔项')
            : Text(parts.last.name),
        subtitle: Text(
          [
            if (line.menuOnly && !line.menuSeparator) context.l10n.text('仅菜单项'),
            if (!line.menuOnly) line.key,
            if (!line.enabled) context.l10n.text('已停用声明'),
            context.l10n.format('第 {line} 行', {'line': line.number}),
            if (line.value.isNotEmpty) line.value,
          ].join(' · '),
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
        ),
        trailing: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (canReorder)
              SPReorderHandle(
                key: ValueKey(('menu-drag', line.number)),
                index: index,
                tooltip: context.l10n.text('拖动调整菜单顺序'),
              ),
            SPPopupMenuButton<VoidCallback>(
              tooltip: context.l10n.text('菜单项操作'),
              onSelected: (action) => action(),
              itemBuilder: (_) => [
                PopupMenuItem(
                  value: () => _locateSource(draft, view, line),
                  child: const AppText('在源码中定位'),
                ),
                PopupMenuItem(
                  value: () => _locateShortcut(
                    draft,
                    view,
                    line,
                    _ShortcutMode.bindings,
                  ),
                  child: const AppText('定位按键行'),
                ),
                PopupMenuItem(
                  enabled: editable,
                  value: () => _perform(() => _editMenuPath(doc, line)),
                  child: const AppText('调整菜单路径'),
                ),
                PopupMenuItem(
                  enabled: editable,
                  value: () =>
                      _perform(() => _copyMenu(doc, [(line, line.menuPath)])),
                  child: const AppText('复制菜单项'),
                ),
                if (!line.menuSeparator)
                  PopupMenuItem(
                    enabled: editable,
                    value: () => _perform(() => _changeMenuBinding(doc, line)),
                    child: AppText(line.menuOnly ? '绑定按键' : '解除按键'),
                  ),
                if (line.menuOnly && !line.menuSeparator)
                  PopupMenuItem(
                    enabled: editable,
                    value: () =>
                        _perform(() => _editShortcutCommand(doc, line)),
                    child: const AppText('编辑菜单命令'),
                  ),
                PopupMenuItem(
                  enabled: editable,
                  value: () => _delete(doc, line),
                  child: const AppText('删除'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _menuGroupRow(
    MpvDocumentSnapshot doc,
    _ParameterView view,
    String path,
    List<MpvLine> all,
    bool editable,
  ) {
    final name = mpvMenuParts(path)!.last.name;
    return ListTile(
      leading: const Icon(SPIcons.folder),
      title: Text(name, style: Theme.of(context).textTheme.titleSmall),
      trailing: SPPopupMenuButton<VoidCallback>(
        tooltip: context.l10n.text('菜单分组操作'),
        onSelected: (action) => action(),
        itemBuilder: (_) => [
          PopupMenuItem(
            enabled: editable,
            value: () => _perform(() => _addMenuItem(doc, path, false)),
            child: const AppText('新增菜单命令'),
          ),
          PopupMenuItem(
            enabled: editable,
            value: () => _perform(() => _addMenuItem(doc, path, true)),
            child: const AppText('新增分隔项'),
          ),
          PopupMenuItem(
            enabled: editable,
            value: () => _perform(
              () => _editMenuGroup(doc, view, path, all, copy: false),
            ),
            child: const AppText('重命名菜单分组'),
          ),
          PopupMenuItem(
            enabled: editable,
            value: () => _perform(
              () => _editMenuGroup(doc, view, path, all, copy: true),
            ),
            child: const AppText('复制菜单分组'),
          ),
        ],
      ),
    );
  }

  Future<void> _createMenuGroup(_ParameterView view) async {
    final path = await _ask('新增菜单分组', '菜单路径', '');
    if (!mounted || path == null) return;
    final parts = mpvMenuParts(path);
    if (parts == null) throw const MpvManagerException('menuPath');
    _updateParameter(
      () =>
          view.emptyMenuGroups.add(parts.map((part) => part.name).join(' > ')),
    );
  }

  Future<void> _addMenuItem(
    MpvDocumentSnapshot doc,
    String group,
    bool separator,
  ) async {
    final path = await _ask(
      separator ? '新增分隔项' : '新增菜单命令',
      '菜单路径',
      [if (group.isNotEmpty) group, if (separator) '---'].join(' > '),
    );
    if (!mounted || path == null) return;
    final command = separator ? '' : await _ask('新增菜单命令', '命令', '');
    if (!mounted || command == null) return;
    final parts = mpvMenuParts(path);
    if (parts == null || separator && parts.last.name != '---') {
      throw const MpvManagerException('menuPath');
    }
    final prefix = parts
        .take(parts.length - 1)
        .map((part) => part.name)
        .join(' > ');
    final precedent = doc.entries
        .where(
          (line) =>
              line.menuParts
                  ?.take(parts.length - 1)
                  .map((part) => part.name)
                  .join(' > ') ==
              prefix,
        )
        .firstOrNull;
    final bang =
        precedent != null &&
        utf8
            .decode(doc.bytes.sublist(precedent.valueEnd, precedent.menuStart))
            .contains('#!');
    await _stage(doc, doc.addMenuRow(path, command, bang: bang));
  }

  Future<void> _editMenuPath(MpvDocumentSnapshot doc, MpvLine line) async {
    final path = await _ask('调整菜单路径', '菜单路径', line.menuPath);
    if (!mounted || path == null) return;
    final parts = mpvMenuParts(path);
    if (parts == null || line.menuSeparator && parts.last.name != '---') {
      throw const MpvManagerException('menuPath');
    }
    await _stage(doc, doc.setMenuPath(line, path));
  }

  Future<void> _changeMenuBinding(MpvDocumentSnapshot doc, MpvLine line) async {
    if (!line.menuOnly) {
      if (await _confirm('解除按键并保留菜单命令？') == true && mounted) {
        await _stage(doc, doc.setMenuBinding(line, null));
      }
      return;
    }
    final key = await _ask('绑定按键', '名称或按键', '', recordKey: true);
    if (!mounted ||
        key == null ||
        !await _confirmShortcutKey(doc, key, line.inputSection)) {
      return;
    }
    if (mounted) await _stage(doc, doc.setMenuBinding(line, key));
  }

  Future<void> _editMenuGroup(
    MpvDocumentSnapshot doc,
    _ParameterView view,
    String path,
    List<MpvLine> all, {
    required bool copy,
  }) async {
    final label = copy ? '复制菜单分组' : '重命名菜单分组';
    final target = await _ask(label, '菜单路径', path);
    if (!mounted || target == null || target == path) return;
    if (mpvMenuParts(target) == null) {
      throw const MpvManagerException('menuPath');
    }
    final segments = mpvMenuParts(path)!.map((part) => part.name).toList();
    final rows = <(MpvLine, String)>[];
    for (final line in all) {
      final parts = line.menuParts!;
      if (parts.length <= segments.length) continue;
      if (segments.indexed.any((item) => parts[item.$1].name != item.$2)) {
        continue;
      }
      rows.add((
        line,
        target + line.menuPath.substring(parts[segments.length - 1].end),
      ));
    }
    if (rows.isNotEmpty) {
      if (copy) {
        await _copyMenu(doc, rows);
      } else {
        await _stage(
          doc,
          rows.expand((row) => doc.setMenuPath(row.$1, row.$2)).toList(),
        );
      }
    }
    if (mounted && view.emptyMenuGroups.contains(path)) {
      _updateParameter(() {
        if (!copy) view.emptyMenuGroups.remove(path);
        view.emptyMenuGroups.add(target);
      });
    }
  }

  Future<void> _copyMenu(
    MpvDocumentSnapshot doc,
    List<(MpvLine, String)> rows,
  ) => _previewMenuChange(
    doc,
    doc.copyMenuRows(rows),
    '应用菜单复制',
    priority: rows.any((row) => row.$1.enabled && !row.$1.menuOnly),
  );

  Future<void> _previewMenuChange(
    MpvDocumentSnapshot doc,
    List<MpvTextEdit> edits,
    String action, {
    bool priority = false,
  }) async {
    if (edits.isEmpty) return;
    final after = utf8.decode(doc.apply(edits));
    if (await _showTextDiff(
              doc.text!,
              after,
              language: CodeLanguage.inputBindings,
              confirmMenuAction: action,
              bindingPriorityChanged: priority,
            ) ==
            true &&
        mounted) {
      if (_external) throw const MpvManagerException('conflict');
      await _stage(doc, edits);
    }
  }
}
