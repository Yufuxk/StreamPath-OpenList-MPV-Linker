part of 'mpv_manager_page.dart';

typedef _ShortcutDraft = ({String key, String command, String section});

extension _ShortcutEditing on _MpvManagerPageState {
  Future<void> _addShortcut(MpvDocumentSnapshot doc) async {
    final sections = {
      for (final line in doc.entries)
        if (line.inputSection.isNotEmpty && line.inputSection != 'default')
          line.inputSection,
    };
    final binding = await showGlassDialog<_ShortcutDraft>(
      context: context,
      builder: (_) => _AddShortcutDialog(
        sections: sections,
        commands: _capabilities?.commands ?? const [],
      ),
    );
    if (binding == null || !mounted) return;
    final (key: key, command: command, section: section) = binding;
    if (!await _confirmShortcutKey(doc, key, section)) return;
    final content = section.isEmpty ? command : '{$section} $command';
    await _stage(doc, doc.addEntry(key, content));
    if (!mounted || _contentTab != _Tab.input) return;
    final draft = _activeDraft!;
    final view = _parameterView(draft)!;
    if (view.shortcutMode != _ShortcutMode.bindings) return;
    _locateShortcut(
      draft,
      view,
      draft.document.entries.last,
      _ShortcutMode.bindings,
    );
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted &&
          identical(draft, _activeDraft) &&
          view.formScroll.hasClients &&
          _shortcutAnchor.currentContext == null) {
        view.formScroll.jumpTo(view.formScroll.position.maxScrollExtent);
      }
    });
  }

  Future<void> _editShortcutCommand(
    MpvDocumentSnapshot doc,
    MpvLine line,
  ) async {
    final edited = await showGlassDialog<_ShortcutDraft>(
      context: context,
      builder: (_) => _AddShortcutDialog(
        sections: const {},
        commands: _capabilities?.commands ?? const [],
        initialCommand: line.value,
      ),
    );
    if (mounted && edited != null) {
      await _stage(doc, doc.setValue(line, edited.command));
    }
  }

  Future<bool> _confirmShortcutKey(
    MpvDocumentSnapshot doc,
    String key,
    String section, {
    MpvLine? except,
  }) async {
    final conflicts = doc.inputConflicts(key, section, except: except).toList();
    if (conflicts.isEmpty) return true;
    final selected = await showGlassDialog<Object>(
      context: context,
      builder: (dialogContext) => SPDialog(
        title: const AppText('同一区段已有此按键'),
        content: SizedBox(
          width: 650,
          height: 325,
          child: DirectoryScrollView(
            builder: (controller) => ListView(
              controller: controller,
              children: [
                SelectableText(doc.path),
                Text(section.isEmpty ? context.l10n.text('默认区段') : section),
                const SizedBox(height: 8),
                const AppText('选择已有绑定可返回并定位该行。'),
                for (final binding in conflicts)
                  SPTile(
                    onTap: () => Navigator.of(dialogContext).pop(binding),
                    child: ListTile(
                      title: Text('${binding.key} ${binding.value}'),
                      subtitle: Text(
                        context.l10n.format('第 {line} 行', {
                          'line': binding.number,
                        }),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: const AppText('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const AppText('保留同键绑定'),
          ),
        ],
      ),
    );
    if (selected is MpvLine && mounted && identical(_document, doc)) {
      final draft = _activeDraft!;
      _locateShortcut(
        draft,
        _parameterView(draft)!,
        selected,
        _ShortcutMode.bindings,
      );
    }
    return selected == true;
  }
}

class _ShortcutPreset {
  const _ShortcutPreset(
    this.label,
    this.command, {
    this.initialAmount,
    this.suffix = '',
  });
  final String label, command, suffix;
  final String? initialAmount;

  String? render(String amount) {
    if (initialAmount == null) return command;
    final value = num.tryParse(amount.trim());
    if (value == null || !value.isFinite || value <= 0) return null;
    return '$command $value$suffix';
  }

  String? readAmount(String source) {
    if (initialAmount == null) return source == command ? '' : null;
    final prefix = '$command ';
    if (source.length < prefix.length + suffix.length ||
        !source.startsWith(prefix) ||
        !source.endsWith(suffix)) {
      return null;
    }
    final amount = source.substring(
      prefix.length,
      source.length - suffix.length,
    );
    return render(amount) == source ? amount : null;
  }
}

const _shortcutPresets = [
  _ShortcutPreset('切换暂停', 'cycle pause'),
  _ShortcutPreset('相对向前跳转', 'seek', initialAmount: '10', suffix: ' relative'),
  _ShortcutPreset('提高音量', 'add volume', initialAmount: '5'),
  _ShortcutPreset('切换静音', 'cycle mute'),
  _ShortcutPreset('加快播放', 'multiply speed', initialAmount: '1.1'),
  _ShortcutPreset('切换全屏', 'cycle fullscreen'),
  _ShortcutPreset('切换音轨', 'cycle aid'),
  _ShortcutPreset('切换字幕轨道', 'cycle sid'),
  _ShortcutPreset('截取当前画面', 'screenshot'),
  _ShortcutPreset('播放列表下一项', 'playlist-next'),
  _ShortcutPreset('播放列表上一项', 'playlist-prev'),
];

class _AddShortcutDialog extends StatefulWidget {
  const _AddShortcutDialog({
    required this.sections,
    required this.commands,
    this.initialCommand,
  });
  final Set<String> sections;
  final List<String> commands;
  final String? initialCommand;

  @override
  State<_AddShortcutDialog> createState() => _AddShortcutDialogState();
}

class _AddShortcutDialogState extends State<_AddShortcutDialog> {
  final _key = TextEditingController(), _command = TextEditingController();
  final _filter = TextEditingController(), _amount = TextEditingController();
  String _section = '';
  _ShortcutPreset? _preset;

  @override
  void initState() {
    super.initState();
    final initial = widget.initialCommand;
    if (initial == null) return;
    _command.text = initial;
    for (final preset in _shortcutPresets) {
      if (!widget.commands.contains(preset.command.split(' ').first)) continue;
      final amount = preset.readAmount(initial);
      if (amount != null) {
        _preset = preset;
        _amount.text = amount;
        break;
      }
    }
  }

  @override
  void dispose() {
    for (final controller in [_key, _command, _filter, _amount]) {
      controller.dispose();
    }
    super.dispose();
  }

  void _setPreset(_ShortcutPreset preset) {
    setState(() {
      _preset = preset;
      _amount.text = preset.initialAmount ?? '';
      _command.text = preset.render(_amount.text)!;
    });
  }

  @override
  Widget build(BuildContext context) {
    final filter = _filter.text.toLowerCase().trim();
    final presets = _shortcutPresets
        .where(
          (preset) =>
              widget.commands.contains(preset.command.split(' ').first) &&
              '${context.l10n.text(preset.label)} ${preset.command}'
                  .toLowerCase()
                  .contains(filter),
        )
        .toList();
    final commands = widget.commands
        .where((command) => command.toLowerCase().contains(filter))
        .toList();
    final preset = _preset;
    final valid =
        (widget.initialCommand != null || _key.text.trim().isNotEmpty) &&
        _command.text.trim().isNotEmpty &&
        (preset?.render(_amount.text) != null || preset == null);
    return SPDialog(
      title: AppText(widget.initialCommand == null ? '新增项目' : '编辑命令'),
      content: SizedBox(
        width: 620,
        child: DirectoryScrollView(
          builder: (controller) => ListView(
            shrinkWrap: true,
            controller: controller,
            children: [
              if (widget.initialCommand == null) ...[
                _ManagerField(
                  label: '名称或按键',
                  child: TextField(
                    controller: _key,
                    contextMenuBuilder: buildClipboardHistoryMenu,
                    onChanged: (_) => setState(() {}),
                  ),
                ),
                const SizedBox(height: 8),
                Align(
                  alignment: AlignmentDirectional.centerStart,
                  child: SPButton(
                    onPressed: () async {
                      final key = await showGlassDialog<String>(
                        context: context,
                        builder: (_) => _ValueDialog(
                          '录入快捷键',
                          '名称或按键',
                          _key.text,
                          recordKey: true,
                          startRecording: true,
                        ),
                      );
                      if (mounted && key != null) {
                        setState(() => _key.text = key);
                      }
                    },
                    label: const AppText('录入快捷键'),
                  ),
                ),
                if (widget.sections.isNotEmpty) ...[
                  const SizedBox(height: 12),
                  _ManagerField(
                    label: '绑定区段',
                    child: SPDropdownButtonFormField<String>(
                      initialValue: _section,
                      isExpanded: true,
                      items: [
                        const DropdownMenuItem(
                          value: '',
                          child: AppText('默认区段'),
                        ),
                        for (final section in widget.sections)
                          DropdownMenuItem(
                            value: section,
                            child: Text(section),
                          ),
                      ],
                      onChanged: (value) {
                        if (value != null) setState(() => _section = value);
                      },
                    ),
                  ),
                ],
                const SizedBox(height: 12),
              ],
              _ManagerField(
                label: '命令',
                child: TextField(
                  key: const ValueKey('mpv-shortcut-command'),
                  controller: _command,
                  contextMenuBuilder: buildClipboardHistoryMenu,
                  onChanged: (_) => setState(() => _preset = null),
                ),
              ),
              if (widget.commands.isNotEmpty) ...[
                const SizedBox(height: 12),
                _ManagerField(
                  label: '搜索可用选项或命令',
                  child: TextField(
                    key: const ValueKey('mpv-shortcut-filter'),
                    controller: _filter,
                    contextMenuBuilder: buildClipboardHistoryMenu,
                    onChanged: (_) => setState(() {}),
                  ),
                ),
                if (presets.isNotEmpty) ...[
                  const SizedBox(height: 12),
                  _ManagerField(
                    label: '常用命令',
                    child: KeyedSubtree(
                      key: const ValueKey('mpv-shortcut-presets'),
                      child: SPDropdownButtonFormField<_ShortcutPreset>(
                        key: ValueKey((filter, preset)),
                        initialValue: presets.contains(preset) ? preset : null,
                        isExpanded: true,
                        items: [
                          for (final item in presets)
                            DropdownMenuItem(
                              value: item,
                              child: AppText(item.label),
                            ),
                        ],
                        onChanged: (value) {
                          if (value != null) _setPreset(value);
                        },
                      ),
                    ),
                  ),
                ],
                if (commands.isNotEmpty) ...[
                  const SizedBox(height: 12),
                  _ManagerField(
                    label: '选择建议',
                    child: SPDropdownButtonFormField<String>(
                      key: ValueKey(filter),
                      isExpanded: true,
                      items: [
                        for (final command in commands)
                          DropdownMenuItem(
                            value: command,
                            child: Text(command),
                          ),
                      ],
                      onChanged: (value) {
                        if (value != null) {
                          setState(() {
                            _preset = null;
                            _command.text = value;
                          });
                        }
                      },
                    ),
                  ),
                ],
              ],
              if (preset?.initialAmount != null) ...[
                const SizedBox(height: 12),
                _ManagerField(
                  label: '命令数值',
                  child: TextField(
                    controller: _amount,
                    contextMenuBuilder: buildClipboardHistoryMenu,
                    onChanged: (value) => setState(
                      () => _command.text = preset!.render(value) ?? '',
                    ),
                  ),
                ),
              ],
              if (preset != null && _command.text.isNotEmpty) ...[
                const SizedBox(height: 8),
                const AppText('命令预览'),
                SelectableText(_command.text),
              ],
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const AppText('取消'),
        ),
        FilledButton(
          onPressed: valid
              ? () => Navigator.of(context).pop((
                  key: _key.text.trim(),
                  command: _command.text,
                  section: _section,
                ))
              : null,
          child: const AppText('确定'),
        ),
      ],
    );
  }
}
