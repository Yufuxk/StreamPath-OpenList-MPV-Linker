part of 'mpv_manager_page.dart';

enum _ProfileAction { locate, copy, rename, delete, compare }

const _profileActionLabels = [
  '在源码中定位',
  '复制 Profile',
  '重命名 Profile',
  '删除 Profile',
  '比较 Profile 块',
];

extension _ParameterProfiles on _MpvManagerPageState {
  Future<bool> _confirmSharedProfileName(
    String name,
    List<_OptionDocument> documents,
  ) async {
    final existing = _profileLocations(
      documents,
    ).where((location) => location.$2.scope == name).toList();
    if (existing.isEmpty) return true;
    return await _confirm(
          [
            context.l10n.text('已存在同名 Profile。MPV 会按顺序加载各个声明。继续添加？'),
            for (final location in existing) _locationLabel(location),
          ].join('\n\n'),
        ) ==
        true;
  }

  Iterable<_OptionLocation> _profileLocations(
    List<_OptionDocument> documents,
  ) sync* {
    for (final document in documents) {
      for (final line in document.$2.profiles) {
        yield (document, line);
      }
    }
  }

  Future<Map<String, Set<String>>> _profileReferences(
    List<_OptionDocument> documents,
  ) async {
    final results = <String, Set<String>>{};
    void add(String names, String description) {
      for (final item in names.split(',')) {
        final name = item.trim();
        if (name.isNotEmpty && name != 'default') {
          (results[name] ??= {}).add(description);
        }
      }
    }

    for (final location in _optionLocations(documents)) {
      final line = location.$2;
      if (line.enabled && line.key == 'profile') {
        add(line.value, '${_locationLabel(location)}\nprofile=${line.value}');
      }
    }
    final l10n = context.l10n;
    for (final arg in widget.player.args.where(
      (arg) => arg.startsWith('--profile='),
    )) {
      add(arg.substring(10), '${l10n.text('已保存的播放器启动参数')}\n$arg');
    }
    final apply = RegExp(
      r'''^apply-profile\s+(?:"([^"]+)"|'([^']+)'|([^\s;]+))(?:\s+(?:apply|restore))?\s*$''',
    );
    for (final file in _installation!.files.where(
      (file) => file.kind == MpvDocumentKind.input,
    )) {
      final loaded = await widget.store.load(file.path, file.kind);
      final doc = _drafts[p.canonicalize(loaded.path)]?.document ?? loaded;
      for (final line in doc.entries.where((line) => line.enabled)) {
        final match = apply.firstMatch(line.value);
        if (match != null) {
          add(
            (match[1] ?? match[2] ?? match[3])!,
            '${doc.path} · ${l10n.format('第 {line} 行', {'line': line.number})}\n${line.value}',
          );
        }
      }
    }
    return results;
  }

  Future<void> _manageProfiles() async {
    final documents = await _optionDocuments();
    if (!mounted) return;
    final references = await _profileReferences(documents);
    if (!mounted) return;
    final groups = <String, List<_OptionLocation>>{};
    for (final location in _profileLocations(documents)) {
      (groups[location.$2.scope] ??= []).add(location);
    }
    final names = groups.keys.toList()..sort();
    final selected = await showGlassDialog<(_OptionLocation, _ProfileAction)>(
      context: context,
      builder: (dialogContext) => SPDialog(
        title: const AppText('管理 Profile'),
        content: SizedBox(
          width: 760,
          height: 440,
          child: groups.isEmpty
              ? const Center(child: AppText('配置文件中没有 Profile 块。'))
              : DirectoryScrollView(
                  builder: (controller) => ListView.builder(
                    controller: controller,
                    itemCount: names.length,
                    itemBuilder: (context, index) {
                      final name = names[index];
                      return Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Text(
                            '[$name]',
                            style: Theme.of(context).textTheme.titleMedium,
                          ),
                          if (name == 'default')
                            const AppText('[default] 用于恢复全局设置。'),
                          for (final location in groups[name]!)
                            _profileRow(location, dialogContext),
                          if (references[name] case final references?)
                            ExpansionTile(
                              title: const AppText('已知 Profile 引用'),
                              children: [
                                for (final reference in references)
                                  ListTile(title: SelectableText(reference)),
                              ],
                            ),
                          const SizedBox(height: 12),
                        ],
                      );
                    },
                  ),
                ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: const AppText('关闭'),
          ),
        ],
      ),
    );
    if (!mounted || selected == null) return;
    final (location, action) = selected;
    if (action == _ProfileAction.locate) {
      await _jumpToOption(location);
      return;
    }
    if (action == _ProfileAction.compare) {
      await _compareProfiles(location, documents);
      return;
    }
    await _editProfile(location, action, documents, references);
  }

  Widget _profileRow(_OptionLocation location, BuildContext dialogContext) {
    final (document, header) = location;
    final conditions = document.$2.entries.where(
      (line) => line.block == header.block && line.key == 'profile-cond',
    );
    return SPTile(
      onTap: () =>
          Navigator.of(dialogContext).pop((location, _ProfileAction.locate)),
      child: ListTile(
        title: Text(document.$2.path),
        subtitle: Text(
          [
            context.l10n.format('第 {line} 行', {'line': header.number}),
            for (final condition in conditions)
              '${condition.enabled ? '' : '#'}profile-cond=${condition.value}',
            if (conditions.isNotEmpty) context.l10n.text('条件表达式仅按原文显示。'),
          ].join('\n'),
        ),
        trailing: SPPopupMenuButton<_ProfileAction>(
          tooltip: context.l10n.text('Profile 操作'),
          onSelected: (action) =>
              Navigator.of(dialogContext).pop((location, action)),
          itemBuilder: (_) => [
            for (final action in _ProfileAction.values.skip(1))
              if (header.scope != 'default' || action == _ProfileAction.compare)
                PopupMenuItem(
                  value: action,
                  child: AppText(_profileActionLabels[action.index]),
                ),
          ],
        ),
      ),
    );
  }

  Future<void> _editProfile(
    _OptionLocation location,
    _ProfileAction action,
    List<_OptionDocument> documents,
    Map<String, Set<String>> references,
  ) async {
    final (document, header) = location;
    final doc = document.$2;
    final label = _profileActionLabels[action.index];
    final name = action == _ProfileAction.delete
        ? null
        : await _ask(
            label,
            '名称或按键',
            action == _ProfileAction.rename ? header.scope : '',
          );
    if (!mounted || (name == null && action != _ProfileAction.delete)) return;
    if (action == _ProfileAction.rename && name == header.scope) return;
    final edits = switch (action) {
      _ProfileAction.copy => doc.copyProfile(header, name!),
      _ProfileAction.rename => doc.renameProfile(header, name!),
      _ProfileAction.delete => doc.removeProfile(header),
      _ProfileAction.locate || _ProfileAction.compare => throw StateError(
        'Action does not edit a profile',
      ),
    };
    final impact = [
      _locationLabel(location),
      for (final other in _profileLocations(documents))
        if ((other.$1.$2.path != doc.path ||
                other.$2.number != header.number) &&
            (other.$2.scope == header.scope || other.$2.scope == name))
          _locationLabel(other),
      ...?references[header.scope],
    ];
    if (name != null && name != header.scope) {
      impact.addAll(references[name] ?? const []);
    }
    if (!mounted) return;
    if (await _showTextDiff(
          doc.text!,
          utf8.decode(doc.apply(edits)),
          language: CodeLanguage.configuration,
          confirmProfileAction: label,
          profileImpact: impact,
        ) !=
        true) {
      return;
    }
    final draft = await _openLocation(location);
    if (draft == null || !mounted) return;
    if (_external) throw const MpvManagerException('conflict');
    final view = _parameterView(draft)!;
    await _stage(draft.document, edits);
    if (!mounted) return;
    _updateParameter(() {
      _block = switch (action) {
        _ProfileAction.copy => draft.document.profiles.last.block,
        _ProfileAction.rename => header.block,
        _ => 0,
      };
      view.list = _ParameterList.configured;
      view.selectedLine = view.revealLine = view.formTarget = null;
    });
    if (_parameterMode == _ParameterMode.source && _block != 0) {
      final updated = draft.document.profiles.firstWhere(
        (line) => line.block == _block,
      );
      _locateSource(draft, view, updated);
    }
  }

  Future<void> _compareProfiles(
    _OptionLocation source,
    List<_OptionDocument> documents,
  ) async {
    final targets = _profileLocations(documents)
        .where(
          (location) =>
              location.$1.$2.path != source.$1.$2.path ||
              location.$2.number != source.$2.number,
        )
        .toList();
    final target = await showGlassDialog<_OptionLocation>(
      context: context,
      builder: (dialogContext) => SPDialog(
        title: const AppText('选择要比较的 Profile 块'),
        content: SizedBox(
          width: 680,
          height: 360,
          child: targets.isEmpty
              ? const Center(child: AppText('没有其他 Profile 块可比较。'))
              : DirectoryScrollView(
                  builder: (controller) => ListView.builder(
                    controller: controller,
                    itemCount: targets.length,
                    itemBuilder: (context, index) {
                      final location = targets[index];
                      return SPTile(
                        onTap: () => Navigator.of(dialogContext).pop(location),
                        child: ListTile(
                          title: Text('[${location.$2.scope}]'),
                          subtitle: Text(_locationLabel(location)),
                        ),
                      );
                    },
                  ),
                ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: const AppText('关闭'),
          ),
        ],
      ),
    );
    if (!mounted || target == null) return;
    await _showTextDiff(
      source.$1.$2.profileText(source.$2),
      target.$1.$2.profileText(target.$2),
      language: CodeLanguage.configuration,
      compareProfiles: [_locationLabel(source), _locationLabel(target)],
    );
  }
}
