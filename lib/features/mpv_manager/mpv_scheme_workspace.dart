part of 'mpv_manager_page.dart';

enum _SchemePane { settings, preview, diagnostics, trial }

const _mediaLabels = {
  null: '无分类元数据',
  MpvMediaCategory.movie: '电影',
  MpvMediaCategory.series: '剧集',
  MpvMediaCategory.animeMovie: '动漫电影',
  MpvMediaCategory.animeSeries: '动漫剧集',
};

extension _MpvSchemeWorkspace on _MpvManagerPageState {
  PlayerConfig get _previewPlayer => widget.previewPlayer ?? widget.player;
  MpvScheme? get _selectedScheme => _schemes.find(_selectedSchemeId);
  MpvLaunchPreview get _launchPreview => previewMpvLaunch(
    _previewPlayer,
    _previewCategory?.mediaInfo,
    settings: _schemes,
  );

  void _changeSchemes(MpvSchemeSettings settings, {String? select}) {
    _updateParameter(() {
      _schemes = settings;
      _selectedSchemeId = select ?? _schemes.find(_selectedSchemeId)?.id;
      _diagnostics = null;
      _trialPreview = null;
    });
    widget.onSchemesChanged?.call(settings);
  }

  Widget _schemesWorkspace() => LayoutBuilder(
    builder: (context, constraints) {
      final wide =
          constraints.maxWidth >= MediaQuery.textScalerOf(context).scale(900);
      Widget scroll(Widget child) => DirectoryScrollView(
        builder: (controller) => SingleChildScrollView(
          controller: controller,
          padding: const EdgeInsets.fromLTRB(24, 12, 24, 24),
          child: child,
        ),
      );
      final list = _schemeList(wide);
      final details = _schemeDetails();
      return wide
          ? Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                SizedBox(
                  width: 360,
                  height: double.infinity,
                  child: scroll(list),
                ),
                Expanded(child: scroll(details)),
              ],
            )
          : scroll(
              Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [list, const SizedBox(height: 16), details],
              ),
            );
    },
  );

  Widget _schemeList(bool wide) => SettingsGroupCard(
    icon: SPIcons.apps,
    title: '本地方案',
    description: '每个方案引用一个配置目录和可选的启动 Profile。',
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (!wide)
          _schemePicker('查看方案', _selectedSchemeId, '播放器配置目录', _selectScheme)
        else ...[
          SPTile(
            outlinedSelection: true,
            selected: _selectedScheme == null,
            child: const ListTile(title: AppText('播放器配置目录')),
            onTap: () => _selectScheme(null),
          ),
          for (final scheme in _schemes.schemes)
            SPTile(
              outlinedSelection: true,
              selected: _selectedSchemeId == scheme.id,
              child: ListTile(
                title: Text(scheme.name),
                subtitle: Text(
                  scheme.directory,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              onTap: () => _selectScheme(scheme.id),
            ),
        ],
        const SizedBox(height: 12),
        Align(
          alignment: AlignmentDirectional.centerStart,
          child: SPButton(
            onPressed: widget.onSchemesChanged == null ? null : _editScheme,
            icon: const Icon(SPIcons.add),
            label: const AppText('登记方案'),
          ),
        ),
      ],
    ),
  );

  void _selectScheme(String? id) => _updateParameter(() {
    _selectedSchemeId = id;
    _diagnostics = null;
    _trialPreview = null;
  });

  Widget _schemeDetails() {
    final selected = _selectedScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (selected != null) ...[
          Text(selected.name, style: Theme.of(context).textTheme.titleLarge),
          _schemeText(selected.directory),
          if (selected.profile case final profile?) _schemeText('[$profile]'),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              SPButton(
                onPressed: _loading
                    ? null
                    : () async {
                        _browseRoot = selected.directory;
                        await _scan();
                        if (mounted && _error == null) _select(_Tab.options);
                      },
                label: const AppText('打开配置文件'),
              ),
              if (widget.onSchemesChanged != null) ...[
                SPButton(
                  onPressed: () => _editScheme(existing: selected),
                  label: const AppText('编辑'),
                ),
                SPButton(
                  onPressed: () => _editScheme(existing: selected, copy: true),
                  label: const AppText('复制方案'),
                ),
                SPButton(
                  onPressed: () => _removeScheme(selected),
                  label: const AppText('移除方案'),
                ),
              ],
            ],
          ),
          const SizedBox(height: 16),
        ],
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            for (final (pane, label) in [
              (_SchemePane.settings, '方案设置'),
              (_SchemePane.preview, '启动预览'),
              (_SchemePane.diagnostics, '静态诊断'),
              (_SchemePane.trial, '独立试播'),
            ])
              SPButton.dialog(
                selected: pane == _schemePane,
                onPressed: () => _updateParameter(() => _schemePane = pane),
                label: AppText(label),
              ),
          ],
        ),
        const SizedBox(height: 12),
        switch (_schemePane) {
          _SchemePane.settings => _schemeAssignments(),
          _SchemePane.preview => _schemePreview(),
          _SchemePane.diagnostics => _schemeDiagnostics(),
          _SchemePane.trial => _trialWorkspace(),
        },
      ],
    );
  }

  Widget _schemeAssignments() {
    final canEdit = widget.onSchemesChanged != null;
    final saved = widget.player.mpvSchemes;
    return SettingsGroupCard(
      icon: SPIcons.playerSettings,
      title: '播放方案选择',
      description: '方案设置通过 StreamPath 设置页提交，文件草稿单独保存。',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (_schemes != saved) ...[
            const AppText('配置方案有待保存的设置更改。'),
            Text(
              context.l10n.format('已保存的手动默认方案为 {name}。', {
                'name':
                    saved.find(saved.manualId)?.name ??
                    context.l10n.text('沿用原播放器设置'),
              }),
            ),
            const SizedBox(height: 12),
          ],
          _schemePicker(
            '手动默认方案',
            _schemes.manualId,
            '沿用原播放器设置',
            canEdit
                ? (id) => _changeSchemes(
                    MpvSchemeSettings(
                      schemes: _schemes.schemes,
                      automatic: _schemes.automatic,
                      manualId: id,
                      categoryIds: _schemes.categoryIds,
                    ),
                  )
                : null,
            key: const Key('mpv-manual-scheme'),
          ),
          const SizedBox(height: 12),
          SPToggleTile(
            key: const Key('mpv-auto-scheme'),
            title: const AppText('自动匹配方案'),
            subtitle: const AppText('按起播项目的分类匹配，未指定时使用手动默认方案。'),
            value: _schemes.automatic,
            onChanged: canEdit
                ? (value) => _changeSchemes(
                    MpvSchemeSettings(
                      schemes: _schemes.schemes,
                      automatic: value,
                      manualId: _schemes.manualId,
                      categoryIds: _schemes.categoryIds,
                    ),
                  )
                : null,
          ),
          for (final category in MpvMediaCategory.values) ...[
            const SizedBox(height: 12),
            _schemePicker(
              _mediaLabels[category]!,
              _schemes.categoryIds[category],
              '按默认顺序',
              canEdit
                  ? (id) {
                      final mapping = Map.of(_schemes.categoryIds);
                      if (id == null) {
                        mapping.remove(category);
                      } else {
                        mapping[category] = id;
                      }
                      _changeSchemes(
                        MpvSchemeSettings(
                          schemes: _schemes.schemes,
                          automatic: _schemes.automatic,
                          manualId: _schemes.manualId,
                          categoryIds: mapping,
                        ),
                      );
                    }
                  : null,
              key: ValueKey('mpv-scheme-${category.name}'),
            ),
          ],
        ],
      ),
    );
  }

  Widget _schemePicker(
    String label,
    String? value,
    String empty,
    ValueChanged<String?>? onChanged, {
    Key? key,
  }) => _ManagerField(
    label: label,
    child: SPDropdownButtonFormField<String>(
      key: key,
      initialValue: value ?? '',
      isExpanded: true,
      items: [
        DropdownMenuItem(value: '', child: AppText(empty)),
        for (final scheme in _schemes.schemes)
          DropdownMenuItem(
            value: scheme.id,
            child: Text(scheme.name, overflow: TextOverflow.ellipsis),
          ),
      ],
      onChanged: onChanged == null
          ? null
          : (id) => onChanged(id == '' ? null : id),
    ),
  );

  Future<void> _editScheme({MpvScheme? existing, bool copy = false}) async {
    final scheme = await showGlassDialog<MpvScheme>(
      context: context,
      builder: (_) => _SchemeDialog(
        existing: existing,
        directory: _installation?.roots.firstOrNull ?? '',
        copy: copy,
      ),
    );
    if (!mounted || scheme == null) return;
    _changeSchemes(_schemes.withScheme(scheme), select: scheme.id);
  }

  Future<void> _removeScheme(MpvScheme scheme) async {
    final confirmed = await _confirm('移除方案定义及其播放映射，配置目录和文件会保留。');
    if (mounted && confirmed == true) {
      _changeSchemes(_schemes.withoutScheme(scheme.id));
    }
  }

  Widget _schemePreview() {
    final preview = _launchPreview;
    final saved = widget.player.mpvSchemes.select(_previewCategory?.mediaInfo);
    final selected = _selectedScheme;
    return SettingsGroupCard(
      icon: SPIcons.document,
      title: '启动参数差异',
      description: '预览原模板的分类过滤和方案替换。播放服务按入口追加会话参数。',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _previewContext(),
          const SizedBox(height: 8),
          if (_schemes != widget.player.mpvSchemes)
            Text(
              context.l10n.format('已保存的方案匹配结果为 {name}。', {
                'name': saved.scheme?.name ?? context.l10n.text('沿用原播放器设置'),
              }),
            ),
          _previewResult(
            preview,
            context.l10n.text(switch (preview.selection.source) {
              MpvSchemeSource.category => '自动分类匹配',
              MpvSchemeSource.manual => '手动默认方案',
              MpvSchemeSource.original => '沿用原播放器设置',
            }),
          ),
          if (selected != null &&
              selected.id != preview.selection.scheme?.id) ...[
            const SizedBox(height: 16),
            _previewResult(
              previewMpvLaunch(
                _previewPlayer,
                _previewCategory?.mediaInfo,
                inspect: selected,
              ),
              context.l10n.text('所选方案对照'),
            ),
          ],
        ],
      ),
    );
  }

  Widget _previewContext() => _ManagerField(
    label: '启动参数上下文',
    child: SPDropdownButtonFormField<int>(
      key: const Key('mpv-scheme-preview-context'),
      initialValue: (_previewCategory?.index ?? -1) + 1,
      isExpanded: true,
      items: [
        for (final (index, entry) in _mediaLabels.entries.indexed)
          DropdownMenuItem(value: index, child: AppText(entry.value)),
      ],
      onChanged: (value) {
        if (value == null) return;
        _updateParameter(() {
          _previewCategory = value == 0
              ? null
              : MpvMediaCategory.values[value - 1];
          _diagnostics = null;
          _trialPreview = null;
        });
      },
    ),
  );

  Widget _previewResult(MpvLaunchPreview preview, String title) {
    final scheme = preview.selection.scheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          scheme == null ? title : '$title · ${scheme.name}',
          style: Theme.of(context).textTheme.titleMedium,
        ),
        if (scheme != null) _schemeText(scheme.directory),
        if (scheme?.profile case final profile?) _schemeText('[$profile]'),
        if (preview.blocked) const AppText('存在启动参数冲突，请先修改播放设置中的模板。'),
        for (final conflict in preview.conflicts)
          _schemeText(
            '${_templateLine(conflict.index)} · ${context.l10n.text(_conflictLabel(conflict.kind))}\n${_argumentText(conflict.argument)}',
          ),
        for (final change in preview.changes)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: _schemeText(
              [
                if (change.index case final index?) _templateLine(index),
                if (change.action != MpvArgumentAction.kept)
                  context.l10n.text(switch (change.action) {
                    MpvArgumentAction.filtered => '原分类规则省略',
                    MpvArgumentAction.directory => '方案指定配置目录',
                    MpvArgumentAction.profile => '方案指定启动 Profile',
                    MpvArgumentAction.omitProfile =>
                      '方案未选启动 Profile，省略原 Profile',
                    MpvArgumentAction.kept => throw StateError(
                      'Unexpected argument change',
                    ),
                  }),
                if (change.before == change.after && change.before != null)
                  _argumentText(change.before!),
                if (change.before != change.after)
                  '${change.before == null ? '∅' : _argumentText(change.before!)} → ${change.after == null ? '∅' : _argumentText(change.after!)}',
              ].join('  '),
            ),
          ),
      ],
    );
  }

  String _templateLine(int index) =>
      context.l10n.format('模板第 {line} 行', {'line': index + 1});

  Widget _schemeText(String text) => SelectableText(
    text,
    style: Theme.of(context).textTheme.bodyMedium?.copyWith(
      color: Theme.of(context).colorScheme.onSurfaceVariant,
      height: 1.5,
    ),
    contextMenuBuilder: buildSPTextSelectionMenu,
  );

  Map<String, String> get _diagnosticDraftVersions => {
    for (final draft in _drafts.values)
      if (draft.isDirty) draft.document.path: draft.document.revision,
  };

  void _checkScheme() {
    final installation = _installation;
    final selected = _selectedScheme;
    if (installation == null) return;
    final preview = selected == null
        ? previewMpvLaunch(
            widget.player,
            _previewCategory?.mediaInfo,
            settings: const MpvSchemeSettings.empty(),
          )
        : previewMpvLaunch(
            _previewPlayer,
            _previewCategory?.mediaInfo,
            inspect: selected,
          );
    _updateParameter(() {
      _checkedDrafts = _diagnosticDraftVersions;
      _diagnostics = scanMpvDiagnostics(
        roots: selected == null ? installation.roots : [selected.directory],
        executable: installation.executable,
        args:
            preview.plannedArgs ??
            _previewPlayer.argsFor(_previewCategory?.mediaInfo),
        drafts: [
          for (final draft in _drafts.values)
            (document: draft.document, baseline: draft.baseline),
        ],
        options: {
          ...?_capabilities?.options,
          for (final entry in _optionDetails.entries) entry.key: ?entry.value,
        },
        schemeDirectory: selected?.directory,
        profile: selected?.profile,
      );
    });
  }

  Widget _schemeDiagnostics() {
    final currentPreview = _selectedScheme == null
        ? previewMpvLaunch(
            widget.player,
            _previewCategory?.mediaInfo,
            settings: const MpvSchemeSettings.empty(),
          )
        : previewMpvLaunch(
            _previewPlayer,
            _previewCategory?.mediaInfo,
            inspect: _selectedScheme,
          );
    final future = _diagnostics;
    final stale =
        future != null && !mapEquals(_checkedDrafts, _diagnosticDraftVersions);
    return SettingsGroupCard(
      icon: SPIcons.search,
      title: '检查所选配置',
      description: '静态检查读取磁盘和当前文件草稿，条件 Profile 与脚本的运行结果需试播确认。',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _previewContext(),
          const SizedBox(height: 12),
          for (final conflict in currentPreview.conflicts)
            _schemeText(
              '${_templateLine(conflict.index)} · ${context.l10n.text(_conflictLabel(conflict.kind))}\n${_argumentText(conflict.argument)}',
            ),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              SPButton(
                onPressed: _loading || _installation == null
                    ? null
                    : _checkScheme,
                label: const AppText('扫描所选配置'),
                icon: const Icon(SPIcons.refresh),
              ),
              SPButton(
                onPressed: _loading || _installation == null
                    ? null
                    : _openParameterCheck,
                label: const AppText('验证单项参数'),
              ),
            ],
          ),
          if (stale) const AppText('文件草稿已变化，请重新扫描。'),
          if (future != null && !stale)
            FutureBuilder<List<MpvDiagnostic>>(
              future: future,
              builder: (context, snapshot) {
                if (snapshot.connectionState != ConnectionState.done) {
                  return const AppText('正在检查配置…');
                }
                if (snapshot.hasError) {
                  return AppText(_message(snapshot.error!));
                }
                final issues = snapshot.requireData;
                return issues.isEmpty
                    ? const AppText('本次静态检查未发现问题。')
                    : Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          for (final issue in issues) _diagnosticRow(issue),
                        ],
                      );
              },
            ),
        ],
      ),
    );
  }

  Widget _diagnosticRow(MpvDiagnostic issue) {
    final location = issue.location;
    final where = location == null
        ? ''
        : _locationLabel((
            (
              MpvManagedFile(
                location.document.path,
                location.document.kind,
                '',
              ),
              location.document,
            ),
            location.line,
          ));
    final section = location?.line.inputSection ?? '';
    return Padding(
      padding: const EdgeInsets.only(top: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          AppText(switch (issue.severity) {
            MpvDiagnosticSeverity.error => '诊断错误',
            MpvDiagnosticSeverity.warning => '诊断警告',
            MpvDiagnosticSeverity.info => '诊断信息',
          }, style: Theme.of(context).textTheme.labelLarge),
          AppText(_diagnosticLabel(issue.kind)),
          if (where.isNotEmpty)
            _schemeText(section.isEmpty ? where : '$where · {$section}'),
          if (issue.detail.isNotEmpty)
            _schemeText(redactDiagnosticText(issue.detail)),
          if (issue.path case final path?) _schemeText(path),
          if (location != null)
            Align(
              alignment: AlignmentDirectional.centerStart,
              child: SPButton(
                onPressed: () => _source(
                  location.document.path,
                  location.document.kind,
                  target: location,
                ),
                label: const AppText('定位源码'),
              ),
            ),
          const Divider(),
        ],
      ),
    );
  }
}

String _conflictLabel(MpvLaunchConflictKind kind) => switch (kind) {
  MpvLaunchConflictKind.configurationDisabled => '此模板参数禁用了配置读取。',
  MpvLaunchConflictKind.compound => '此模板行包含无法独立替换的配置目录或 Profile 参数。',
  MpvLaunchConflictKind.externalReference => '此模板参数仍会指定外部文件，请核对其加载路径。',
};

String _argumentText(String value) {
  if (RegExp(r'^(?:--[\w-]+=)?\{(?:url|subfile|start)\}$').hasMatch(value) ||
      RegExp(
            r'^--(?:config-dir|profile|input-conf|include|script|glsl-shader)=.+$',
          ).hasMatch(value) &&
          !value.contains('://') &&
          !RegExp(r'\s+--[\w-]').hasMatch(value)) {
    return redactDiagnosticText(value);
  }
  return PlaybackStartupTrace.redactArgs([value]).single;
}

String _diagnosticLabel(MpvDiagnosticKind kind) => switch (kind) {
  MpvDiagnosticKind.missingDirectory => '方案目录不存在，请核对目录路径。',
  MpvDiagnosticKind.missingInclude => 'include 文件缺失，请核对原始路径及解析结果。',
  MpvDiagnosticKind.includeCycle => 'include 形成循环引用。',
  MpvDiagnosticKind.includeDepth => 'include 的层级超过静态扫描范围。',
  MpvDiagnosticKind.missingInput => '快捷键文件缺失，请核对 input-conf。',
  MpvDiagnosticKind.missingShader => '着色器缺失，请核对原始路径及解析结果。',
  MpvDiagnosticKind.missingScript => '脚本或目录入口缺失，请核对原始路径及解析结果。',
  MpvDiagnosticKind.unknownPath => '此路径依赖运行环境或指向远程，静态检查无法确认。',
  MpvDiagnosticKind.readFailure => '无法读取配置，请检查文件权限。',
  MpvDiagnosticKind.encoding => '文件不是有效 UTF-8，已保留原文件并设为只读。',
  MpvDiagnosticKind.invalidLine => '无法解析此配置行，请核对语法。',
  MpvDiagnosticKind.invalidValue => '此值与已读取的 MPV 参数类型或范围不符。',
  MpvDiagnosticKind.duplicate => '同一物理配置块中重复声明了此参数。',
  MpvDiagnosticKind.shortcutConflict => '同一按键区段中存在冲突的启用绑定。',
  MpvDiagnosticKind.missingProfile => '在已扫描文件中找不到此 Profile，可能由播放器内置。',
  MpvDiagnosticKind.profileCycle => 'Profile 依赖形成循环引用。',
  MpvDiagnosticKind.conditionalProfile => '条件 Profile 的实际命中由播放器运行时决定。',
  MpvDiagnosticKind.dynamicScript => '脚本的运行结果需通过实际播放确认。',
  MpvDiagnosticKind.argumentOverride => '启动模板可能覆盖这条文件声明。',
  MpvDiagnosticKind.externalChange => '该文件与管理器的磁盘基线不同。',
};

class _SchemeDialog extends StatefulWidget {
  const _SchemeDialog({
    required this.existing,
    required this.directory,
    required this.copy,
  });
  final MpvScheme? existing;
  final String directory;
  final bool copy;

  @override
  State<_SchemeDialog> createState() => _SchemeDialogState();
}

class _SchemeDialogState extends State<_SchemeDialog> {
  late final _name = TextEditingController(
    text: widget.copy
        ? context.l10n.format('{name} 的副本', {'name': widget.existing!.name})
        : widget.existing?.name ?? '',
  );
  late final _directory = TextEditingController(
    text: widget.existing?.directory ?? widget.directory,
  );
  late final _profile = TextEditingController(
    text: widget.existing?.profile ?? '',
  );
  final _form = GlobalKey<FormState>();
  String? _directoryError;
  bool _checking = false;

  @override
  void dispose() {
    _name.dispose();
    _directory.dispose();
    _profile.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (!_form.currentState!.validate()) return;
    setState(() {
      _directoryError = null;
      _checking = true;
    });
    try {
      final resolved = await Directory(
        _directory.text.trim(),
      ).resolveSymbolicLinks();
      if (!mounted) return;
      final profile = _profile.text.trim();
      Navigator.of(context).pop(
        MpvScheme(
          widget.copy || widget.existing == null
              ? DateTime.now().microsecondsSinceEpoch.toString()
              : widget.existing!.id,
          _name.text.trim(),
          resolved,
          profile: profile.isEmpty ? null : profile,
        ),
      );
    } on FileSystemException {
      if (!mounted) return;
      setState(() {
        _checking = false;
        _directoryError = '无法打开此配置目录。';
      });
    }
  }

  Future<void> _pickDirectory() async {
    try {
      final path = await WindowsFolderPicker.pickDirectory(
        title: context.l10n.text('目录路径'),
      );
      if (mounted && path != null) _directory.text = path;
    } on PlatformException {
      if (mounted) setState(() => _directoryError = '无法打开此配置目录。');
    }
  }

  @override
  Widget build(BuildContext context) => SPDialog(
    title: AppText(
      widget.copy
          ? '复制方案'
          : widget.existing == null
          ? '登记方案'
          : '编辑方案',
    ),
    content: SizedBox(
      width: 560,
      child: DirectoryScrollView(
        builder: (controller) => SingleChildScrollView(
          controller: controller,
          child: Form(
            key: _form,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (widget.copy) ...[
                  const AppText('副本与原方案共用目录，文件编辑会影响两者。'),
                  const SizedBox(height: 12),
                ],
                _ManagerField(
                  label: '方案名称',
                  child: TextFormField(
                    key: const Key('mpv-scheme-name'),
                    controller: _name,
                    autofocus: true,
                    enabled: !_checking,
                    validator: (value) => value!.trim().isEmpty
                        ? context.l10n.text('请输入方案名称')
                        : null,
                    contextMenuBuilder: buildClipboardHistoryMenu,
                  ),
                ),
                const SizedBox(height: 12),
                _ManagerField(
                  label: '目录路径',
                  child: TextFormField(
                    key: const Key('mpv-scheme-directory'),
                    controller: _directory,
                    enabled: !_checking,
                    decoration: InputDecoration(
                      errorText: _directoryError == null
                          ? null
                          : context.l10n.text(_directoryError!),
                    ),
                    validator: (value) => p.isAbsolute(value!.trim())
                        ? null
                        : context.l10n.text('请输入绝对目录路径'),
                    contextMenuBuilder: buildClipboardHistoryMenu,
                  ),
                ),
                if (Platform.isWindows) ...[
                  const SizedBox(height: 8),
                  Align(
                    alignment: AlignmentDirectional.centerStart,
                    child: SPButton(
                      onPressed: _checking ? null : _pickDirectory,
                      label: const AppText('选择配置目录'),
                    ),
                  ),
                ],
                const SizedBox(height: 12),
                _ManagerField(
                  label: '启动 Profile（可选）',
                  child: TextFormField(
                    key: const Key('mpv-scheme-profile'),
                    controller: _profile,
                    enabled: !_checking,
                    validator: (value) =>
                        value!.trim() == 'help' ||
                            RegExp(r'[,\r\n]').hasMatch(value)
                        ? context.l10n.text('请输入单个 Profile 名称')
                        : null,
                    contextMenuBuilder: buildClipboardHistoryMenu,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.of(context).pop(),
        child: const AppText('取消'),
      ),
      FilledButton(
        onPressed: _checking ? null : _submit,
        child: const AppText('应用到设置'),
      ),
    ],
  );
}
