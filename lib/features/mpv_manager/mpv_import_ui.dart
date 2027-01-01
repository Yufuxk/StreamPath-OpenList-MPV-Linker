part of 'mpv_manager_page.dart';

extension _MpvImportUi on _MpvManagerPageState {
  Widget _importEntry(MpvImportKind kind) {
    final controls = SettingsGroupCard(
      icon: SPIcons.document,
      title: '导入本地资源',
      description: kind == MpvImportKind.script
          ? '选择或拖入 Lua、JavaScript 脚本文件或目录。'
          : '选择或拖入 GLSL 着色器文件或目录。',
      child: Wrap(
        spacing: 8,
        runSpacing: 8,
        children: [
          SPButton(
            onPressed: _busy ? null : () => _pickImport(kind, directory: false),
            label: const AppText('选择导入文件'),
          ),
          SPButton(
            onPressed: _busy ? null : () => _pickImport(kind, directory: true),
            label: const AppText('选择导入目录'),
          ),
        ],
      ),
    );
    if (widget.initialInstallation != null) return controls;
    return DropRegion(
      formats: const [Formats.fileUri],
      hitTestBehavior: HitTestBehavior.opaque,
      onDropOver: (event) =>
          _canImport(kind) &&
              event.session.allowedOperations.contains(DropOperation.copy) &&
              event.session.items.any(
                (item) => item.canProvide(Formats.fileUri),
              )
          ? DropOperation.copy
          : DropOperation.none,
      onPerformDrop: (event) async {
        if (!_canImport(kind)) return;
        final reads = <Future<Uri?>>[];
        for (final item in event.session.items) {
          final reader = item.dataReader;
          if (reader == null || !reader.canProvide(Formats.fileUri)) continue;
          final result = Completer<Uri?>();
          reads.add(result.future);
          reader.getValue(
            Formats.fileUri,
            result.complete,
            onError: result.completeError,
          );
        }
        final generation = _generation;
        unawaited(
          _perform(() async {
            final values = await Future.wait(reads);
            if (_generation != generation || !_canImport(kind)) return;
            final paths = [
              for (final uri in values.nonNulls)
                if (uri.isScheme('file')) uri.toFilePath(windows: true),
            ];
            if (paths.isEmpty) {
              _notice('无法读取拖入的本地路径。');
              return;
            }
            await _importPaths(kind, paths);
          }),
        );
      },
      child: controls,
    );
  }

  bool _canImport(MpvImportKind kind) {
    final tab = kind == MpvImportKind.script ? _Tab.scripts : _Tab.shaders;
    return mounted &&
        !_busy &&
        !_loading &&
        _tab == tab &&
        _contentTab == tab &&
        ModalRoute.of(context)?.isCurrent == true;
  }

  Future<void> _pickImport(MpvImportKind kind, {required bool directory}) =>
      _perform(() async {
        if (!_canImport(kind)) return;
        final generation = _generation;
        final path = directory
            ? await WindowsFolderPicker.pickDirectory(
                title: context.l10n.text('选择导入目录'),
              )
            : await WindowsFolderPicker.pickMpvResource(
                title: context.l10n.text('选择导入文件'),
                shader: kind == MpvImportKind.shader,
              );
        if (path == null || _generation != generation || !_canImport(kind)) {
          return;
        }
        await _importPaths(kind, [path]);
      });

  Future<void> _importPaths(MpvImportKind kind, List<String> paths) async {
    if (!_canImport(kind)) return;
    final root = _installation!.roots.first;
    final tab = _tab;
    _updateParameter(() => _busy = true);
    try {
      final plan = await previewMpvImport(root, kind, paths);
      if (!mounted || _tab != tab) return;
      final targets = await showGlassDialog<Set<String>>(
        context: context,
        builder: (_) => _MpvImportPreview(plan: plan),
      );
      if (!mounted || targets == null || _tab != tab) return;
      for (final target in targets) {
        _requireCleanDraft(target);
      }
      final result = await applyMpvImport(plan, targets);
      if (!mounted) return;
      final selection = result.completed
          .where((item) => item.requiredTarget == null)
          .firstOrNull;
      if (selection != null) {
        final previousDocument = _document;
        final previousBlock = _block;
        if (kind == MpvImportKind.script) {
          _scriptPath = selection.target;
          _scriptRevealPath = selection.target;
          _independentScriptOptions = false;
          _scriptSearch.clear();
          _scriptLoadFilter = _scriptDisabledFilter = null;
        } else {
          _selectedShaderPath = selection.directory
              ? p.join(
                  selection.target,
                  p.relative(
                    selection.sourceFiles.first,
                    from: selection.source,
                  ),
                )
              : selection.target;
        }
        await _scan();
        if (!mounted) return;
        if (kind == MpvImportKind.shader) {
          final document = _document;
          if (document != null && document.path == previousDocument?.path) {
            _updateParameter(() {
              _block = previousBlock;
              _validateBlock(document);
            });
          }
        }
      }
      await showGlassDialog<void>(
        context: context,
        builder: (dialogContext) => SPDialog(
          title: const AppText('导入结果'),
          content: _importList([
            if (result.completed.isNotEmpty) ...[
              const AppText('已复制'),
              for (final item in result.completed) SelectableText(item.target),
            ],
            if (result.failures.isNotEmpty) ...[
              const AppText('复制失败'),
              for (final issue in result.failures) _importIssue(issue),
            ],
          ]),
          actions: [
            SPButton(
              onPressed: () => Navigator.of(dialogContext).pop(),
              label: const AppText('关闭'),
            ),
          ],
        ),
      );
    } finally {
      if (mounted) _updateParameter(() => _busy = false);
    }
  }
}

class _MpvImportPreview extends StatefulWidget {
  const _MpvImportPreview({required this.plan});

  final MpvImportPlan plan;

  @override
  State<_MpvImportPreview> createState() => _MpvImportPreviewState();
}

class _MpvImportPreviewState extends State<_MpvImportPreview> {
  late final _selected = {
    for (final item in widget.plan.items)
      if (item.problem == null && item.requiredTarget == null) item.target,
  };

  @override
  Widget build(BuildContext context) => SPDialog(
    title: const AppText('预览本地导入'),
    content: _importList([
      const AppText('目标配置根目录'),
      SelectableText(widget.plan.root),
      if (widget.plan.kind == MpvImportKind.script)
        const AppText('导入的脚本以停用状态保存。'),
      for (final item in widget.plan.items) ...[
        const Divider(),
        CheckboxListTile(
          contentPadding: const EdgeInsets.symmetric(horizontal: 6),
          value: _selected.contains(item.target) && item.problem == null,
          onChanged:
              item.problem != null ||
                  (item.requiredTarget != null &&
                      !_selected.contains(item.requiredTarget))
              ? null
              : (selected) => setState(() {
                  if (selected == true) {
                    _selected.add(item.target);
                  } else {
                    _selected.remove(item.target);
                    _selected.removeAll(
                      widget.plan.items
                          .where((child) => child.requiredTarget == item.target)
                          .map((child) => child.target),
                    );
                  }
                }),
          title: item.requiredTarget == null
              ? Text(p.basename(item.source))
              : const AppText('复制关联配置'),
          subtitle: Text('${item.source}\n→ ${item.target}'),
        ),
        if (item.problem case final reason?)
          AppText(_importMessage(reason))
        else if (item.directory)
          for (final path in item.sourceFiles)
            Text(p.relative(path, from: item.source)),
      ],
      for (final issue in widget.plan.issues) _importIssue(issue),
    ]),
    actions: [
      OutlinedButton(
        onPressed: () => Navigator.of(context).pop(),
        child: const AppText('取消'),
      ),
      FilledButton(
        onPressed: _selected.isEmpty
            ? null
            : () => Navigator.of(context).pop(Set.of(_selected)),
        child: const AppText('确认复制'),
      ),
    ],
  );
}

Widget _importList(List<Widget> children) => SizedBox(
  width: 680,
  height: 390,
  child: DirectoryScrollView(
    builder: (controller) => ListView(
      controller: controller,
      padding: const EdgeInsets.only(top: 4, bottom: 8),
      children: children,
    ),
  ),
);

Widget _importIssue(MpvImportIssue issue) => Padding(
  padding: const EdgeInsets.symmetric(vertical: 6),
  child: Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      SelectableText(issue.path),
      AppText(_importMessage(issue.reason)),
    ],
  ),
);

String _importMessage(String reason) => switch (reason) {
  'destinationExists' => '目标文件已存在，未覆盖任何文件。',
  'importLocalPath' => '仅支持本地文件系统路径。',
  'importNestedTarget' => '目标配置目录位于来源目录内。',
  'importScriptEntry' => '目录需要 main.lua 或 main.js，文件需要 Lua 或 JavaScript 格式。',
  'importShaderType' => '未找到 GLSL 着色器文件。',
  'importLink' => '来源或目标路径包含文件系统链接。',
  'importSourceChanged' => '来源在预览后发生变化，请重新选择。',
  'importParentFailed' => '对应脚本未复制，关联配置已跳过。',
  'importCleanup' => '无法清理此临时导入目录。',
  'missing' => '来源已不存在，请重新选择。',
  _ => '操作失败，请检查文件是否存在、目录权限和磁盘空间。',
};
