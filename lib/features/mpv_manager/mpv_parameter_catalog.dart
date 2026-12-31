part of 'mpv_manager_page.dart';

enum _ParameterList { configured, available, modified }

const _parameterListLabels = ['已配置', '可用参数', '已修改'];

typedef _OptionDocument = (MpvManagedFile, MpvDocumentSnapshot);
typedef _OptionLocation = (_OptionDocument, MpvLine);

String _catalogCategory(String key) {
  final guide = mpvOptionGuides[key];
  if (guide != null) return guide.category;
  if (key.startsWith('hwdec')) return '视频解码';
  if (key.startsWith('vo') || key.startsWith('gpu-')) return '视频输出';
  if (RegExp(r'^(scale|cscale|dscale|video-zoom|panscan)').hasMatch(key)) {
    return '缩放';
  }
  if (RegExp(r'^(tone-mapping|hdr|target-|icc-|dither)').hasMatch(key)) {
    return 'HDR 与色彩';
  }
  if (RegExp(r'^(deband|interpolation|sharpen)').hasMatch(key)) {
    return '图像增强';
  }
  if (key.startsWith('osd')) return '屏幕显示';
  if (key.startsWith('screenshot')) return '截图';
  if (key.startsWith('input-')) return '输入';
  if (RegExp(r'^(script|load-scripts|glsl-)').hasMatch(key)) return '脚本与着色器';
  if (RegExp(r'^(playlist|loop|include$|start$|end$|resume-)').hasMatch(key)) {
    return '播放列表与文件';
  }
  if (RegExp(r'^(pause$|speed$|keep-open|profile)').hasMatch(key)) {
    return '一般播放';
  }
  return _optionCategory(key);
}

String? _editableOptionDefault(MpvOptionInfo? info) {
  if (info == null) return null;
  final value = switch (info.defaultValue) {
    true => 'yes',
    false => 'no',
    final String value => value,
    final num value => '$value',
    _ => null,
  };
  return value != null && info.validate(value) == null ? value : null;
}

extension _ParameterCatalog on _MpvManagerPageState {
  bool _isConfiguredOption(MpvDocumentSnapshot doc, MpvLine line) =>
      line.enabled ||
      line.value.isNotEmpty ||
      mpvOptionGuides.containsKey(line.key) ||
      _capabilities?.optionNames.contains(line.key) == true ||
      doc.bytes.sublist(line.start, line.contentEnd).contains(61);

  bool _matchesParameter(String key, String value, String query) {
    final terms = query.trim().toLowerCase().split(RegExp(r'\s+'));
    if (terms.first.isEmpty) return true;
    final guide = mpvOptionGuides[key];
    final searchable = [
      key,
      value,
      if (guide != null) ...[
        guide.aliases,
        for (final language in AppLanguage.values) ...[
          AppLocalizations(language).text(guide.name),
          AppLocalizations(language).text(guide.description),
        ],
      ],
    ].join(' ').toLowerCase();
    return terms.every(
      (term) =>
          searchable.contains(term.startsWith('--') ? term.substring(2) : term),
    );
  }

  MpvOptionInfo? _optionInfo(String key) =>
      _optionDetails[key] ?? _capabilities?.options[key];

  Future<MpvOptionInfo?> _readOptionInfo(String key) async {
    final capabilities = _capabilities;
    final cached = _optionInfo(key);
    if (cached != null ||
        _optionDetails.containsKey(key) ||
        capabilities == null ||
        !capabilities.optionNames.contains(key)) {
      return cached;
    }
    final generation = _generation;
    final probe = widget.probeFactory?.call() ?? MpvCapabilityProbe();
    _detailProbe = probe;
    try {
      final result = await probe.read(_installation!.executable, {
        key,
      }, includeCatalog: false);
      if (!mounted || generation != _generation) return null;
      if (result.version != capabilities.version) {
        throw const MpvManagerException('probeChanged');
      }
      final info = result.options[key];
      _updateParameter(() => _optionDetails[key] = info);
      return info;
    } finally {
      if (identical(_detailProbe, probe)) _detailProbe = null;
    }
  }

  Widget _parameterTools() => SPPopupMenuButton<VoidCallback>(
    tooltip: context.l10n.text('配置工具'),
    onSelected: (action) => action(),
    itemBuilder: (_) => [
      PopupMenuItem(
        enabled: !_busy,
        value: () => _perform(_searchConfigurationFiles),
        child: const SPMenuItemContent(
          icon: SPIcons.search,
          child: AppText('跨文件搜索'),
        ),
      ),
      PopupMenuItem(
        enabled: !_busy,
        value: () => _perform(_manageProfiles),
        child: const SPMenuItemContent(
          icon: SPIcons.settings,
          child: AppText('管理 Profile'),
        ),
      ),
    ],
  );

  Widget _parameterListMenu(_ParameterView view) =>
      SPPopupMenuButton<_ParameterList>(
        tooltip: context.l10n.text(_parameterListLabels[view.list.index]),
        initialValue: view.list,
        icon: const Icon(SPIcons.filter),
        onSelected: (value) => _updateParameter(() {
          view.list = value;
          _category = '全部参数';
          view.selectedLine = null;
          view.revealLine = null;
          view.formTarget = null;
        }),
        itemBuilder: (_) => [
          for (final list in _ParameterList.values)
            PopupMenuItem(
              value: list,
              child: AppText(_parameterListLabels[list.index]),
            ),
        ],
      );

  Widget _availableOptions(MpvFileDraft draft, bool disabled, String category) {
    final doc = draft.document;
    final capability = _capabilities;
    if (capability == null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: AppText(
            _probingOptions
                ? '正在读取本机 MPV 参数目录。'
                : _probeError ?? '本机 MPV 未提供可用参数目录。',
          ),
        ),
      );
    }
    final names = capability.optionNames
        .where(
          (name) =>
              (category == '全部参数' || _catalogCategory(name) == category) &&
              _matchesParameter(name, '', _search.text),
        )
        .toList();
    if (names.isEmpty) return const Center(child: AppText('没有匹配的可用参数。'));
    final local = {
      for (final line in doc.entries)
        if (line.block == _block && _isConfiguredOption(doc, line)) line.key,
    };
    return DirectoryScrollView(
      builder: (controller) => ListView.builder(
        key: ValueKey(('mpv-available', doc.path)),
        controller: controller,
        padding: const EdgeInsets.symmetric(horizontal: 8),
        itemCount: names.length,
        itemBuilder: (context, index) {
          final name = names[index];
          final guide = mpvOptionGuides[name];
          return SPTile(
            onTap: () => _perform(
              () => _showOptionDetails(name, draft, canEdit: !disabled),
            ),
            child: ListTile(
              title: guide == null ? Text(name) : AppText(guide.name),
              subtitle: guide == null ? null : Text(name),
              trailing: local.contains(name) ? const AppText('已配置') : null,
            ),
          );
        },
      ),
    );
  }

  Future<List<_OptionDocument>> _optionDocuments() async {
    final seen = <String>{};
    final documents = <_OptionDocument>[];
    for (final file in _tabFiles) {
      final loaded = await widget.store.load(file.path, file.kind);
      final key = p.canonicalize(loaded.path);
      if (seen.add(key)) {
        documents.add((file, _drafts[key]?.document ?? loaded));
      }
    }
    return documents;
  }

  Iterable<_OptionLocation> _optionLocations(
    List<_OptionDocument> documents,
  ) sync* {
    for (final document in documents) {
      for (final line in document.$2.entries) {
        if (_isConfiguredOption(document.$2, line)) yield (document, line);
      }
    }
  }

  String _locationLabel(_OptionLocation location) {
    final (document, line) = location;
    final header = document.$2.profiles
        .where((header) => header.block == line.block)
        .firstOrNull;
    final place = header == null
        ? context.l10n.text('全局设置')
        : '[${header.scope}] · ${context.l10n.format('第 {line} 行', {'line': header.number})}';
    return '${document.$2.path}\n$place · ${context.l10n.format('第 {line} 行', {'line': line.number})}';
  }

  Future<MpvFileDraft?> _openLocation(_OptionLocation location) async {
    final (document, _) = location;
    if (_activeDraft?.document.path != document.$2.path) {
      await _open(document.$1);
    }
    if (!mounted) return null;
    final draft = _activeDraft;
    if (draft == null ||
        draft.document.path != document.$2.path ||
        draft.document.revision != document.$2.revision) {
      _notice('定位目标已修改，请重新查找。');
      return null;
    }
    return draft;
  }

  Future<void> _jumpToOption(_OptionLocation location) async {
    final draft = await _openLocation(location);
    if (draft == null) return;
    final line = location.$2;
    final view = _parameterView(draft)!;
    if (line.kind == MpvLineKind.section ||
        _parameterMode == _ParameterMode.source) {
      _updateParameter(() => _block = line.block);
      _locateSource(draft, view, line);
      return;
    }
    _updateParameter(() {
      _block = line.block;
      view.list = _ParameterList.configured;
      view.selectedLine = view.revealLine = view.formTarget = line.number;
      view.preferSourceWhenStackedIsTooShort = false;
    });
  }

  Future<void> _searchConfigurationFiles() async {
    final documents = await _optionDocuments();
    if (!mounted) return;
    final locations = _optionLocations(documents).toList();
    final selected = await showGlassDialog<_OptionLocation>(
      context: context,
      builder: (_) => _OptionSearchDialog(
        initialQuery: _crossFileQuery ?? _search.text,
        initialScroll: _crossFileScroll,
        onClose: (query, scroll) {
          _crossFileQuery = query;
          _crossFileScroll = scroll;
        },
        locations: locations,
        matches: (location, query) => _matchesParameter(
          location.$2.key,
          '${location.$2.value} ${location.$1.$2.path} ${location.$2.scope}',
          query,
        ),
        locationLabel: _locationLabel,
      ),
    );
    if (mounted && selected != null) await _jumpToOption(selected);
  }

  Future<void> _showOptionDetails(
    String name,
    MpvFileDraft draft, {
    required bool canEdit,
    MpvLine? currentLine,
  }) async {
    final doc = draft.document;
    final block = _block;
    final documents = await _optionDocuments();
    if (!mounted || !identical(draft, _activeDraft)) return;
    final locations = _optionLocations(
      documents,
    ).where((location) => location.$2.key == name).toList();
    final local = locations
        .where(
          (location) =>
              location.$1.$2.path == doc.path && location.$2.block == block,
        )
        .toList();
    final active = _capabilities;
    final header = doc.profiles
        .where((line) => line.block == block)
        .firstOrNull;
    final scope = header == null
        ? context.l10n.text('全局设置')
        : '[${header.scope}] · ${header.number}';
    final selected = await showGlassDialog<Object>(
      context: context,
      builder: (_) => _OptionDetailsDialog(
        name: name,
        version: active?.version,
        supported: active?.optionNames.contains(name),
        detail: () => _readOptionInfo(name),
        locations: locations,
        local: local,
        locationLabel: _locationLabel,
        destination: '${doc.path}\n$scope',
        initial: currentLine?.value,
        allowValue: canEdit && (currentLine != null || local.isEmpty),
        shaders: _installation?.shaders ?? const [],
      ),
    );
    if (!mounted || selected == null) return;
    if (selected is _OptionLocation) {
      await _jumpToOption(selected);
    } else if (selected is String && identical(draft, _activeDraft)) {
      if (_external) throw const MpvManagerException('conflict');
      final edits = currentLine == null
          ? doc.addEntry(name, selected, block: block)
          : doc.setValue(currentLine, selected);
      await _stage(doc, edits);
      if (!mounted) return;
      final line = currentLine == null
          ? draft.document.entries.lastWhere(
              (line) => line.block == block && line.key == name,
            )
          : draft.document.lines[currentLine.number - 1];
      final view = _parameterView(draft)!;
      _updateParameter(() {
        view.list = _ParameterList.configured;
        view.selectedLine = view.revealLine = view.formTarget = line.number;
        view.preferSourceWhenStackedIsTooShort = false;
      });
    }
  }
}

class _OptionSearchDialog extends StatefulWidget {
  const _OptionSearchDialog({
    required this.initialQuery,
    required this.initialScroll,
    required this.onClose,
    required this.locations,
    required this.matches,
    required this.locationLabel,
  });
  final String initialQuery;
  final double initialScroll;
  final void Function(String, double) onClose;
  final List<_OptionLocation> locations;
  final bool Function(_OptionLocation, String) matches;
  final String Function(_OptionLocation) locationLabel;

  @override
  State<_OptionSearchDialog> createState() => _OptionSearchDialogState();
}

class _OptionSearchDialogState extends State<_OptionSearchDialog> {
  late final _text = TextEditingController(text: widget.initialQuery);
  late final _scroll = SmoothWheelScrollController(
    initialScrollOffset: widget.initialScroll,
    keepScrollOffset: false,
  );

  @override
  void dispose() {
    _text.dispose();
    _scroll.dispose();
    super.dispose();
  }

  void _remember() =>
      widget.onClose(_text.text, _scroll.hasClients ? _scroll.offset : 0);

  @override
  Widget build(BuildContext context) {
    final matches = widget.locations
        .where((location) => widget.matches(location, _text.text))
        .toList();
    return PopScope<_OptionLocation>(
      onPopInvokedWithResult: (popped, _) {
        if (popped) _remember();
      },
      child: SPDialog(
        title: const AppText('跨文件搜索'),
        content: SizedBox(
          width: 760,
          height: 440,
          child: Column(
            children: [
              SizedBox(
                height:
                    AppTheme.controlHeight +
                    MediaQuery.textScalerOf(context).scale(14) -
                    14,
                child: SPSearchField(
                  controller: _text,
                  hintText: context.l10n.text('搜索参数'),
                  onSearch: (_) => setState(() {}),
                  onChanged: (_) => setState(() {
                    if (_scroll.hasClients) _scroll.jumpTo(0);
                  }),
                ),
              ),
              const SizedBox(height: 8),
              Expanded(
                child: matches.isEmpty
                    ? const Center(child: AppText('配置文件中没有匹配的声明。'))
                    : DirectoryScrollView(
                        controller: _scroll,
                        builder: (controller) => ListView.builder(
                          controller: controller,
                          itemCount: matches.length,
                          itemBuilder: (context, index) {
                            final location = matches[index];
                            return SPTile(
                              onTap: () => Navigator.of(context).pop(location),
                              child: ListTile(
                                title: Text(
                                  '${location.$2.enabled ? '' : '#'}${location.$2.key}=${location.$2.value}',
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                ),
                                subtitle: Text(widget.locationLabel(location)),
                              ),
                            );
                          },
                        ),
                      ),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const AppText('关闭'),
          ),
        ],
      ),
    );
  }
}

class _OptionDetailsDialog extends StatefulWidget {
  const _OptionDetailsDialog({
    required this.name,
    required this.version,
    required this.supported,
    required this.detail,
    required this.locations,
    required this.local,
    required this.locationLabel,
    required this.destination,
    required this.initial,
    required this.allowValue,
    required this.shaders,
  });
  final String name, destination;
  final String? version, initial;
  final bool? supported;
  final bool allowValue;
  final Future<MpvOptionInfo?> Function() detail;
  final List<_OptionLocation> locations, local;
  final String Function(_OptionLocation) locationLabel;
  final List<String> shaders;

  @override
  State<_OptionDetailsDialog> createState() => _OptionDetailsDialogState();
}

class _OptionDetailsDialogState extends State<_OptionDetailsDialog> {
  late final _value = TextEditingController(text: widget.initial);
  late final _detail = widget.detail();
  var _specified = false;

  @override
  void dispose() {
    _value.dispose();
    super.dispose();
  }

  void _selectValue(String value) {
    setState(() {
      _specified = true;
      _value.text = value;
    });
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<MpvOptionInfo?>(
    future: _detail,
    builder: (context, result) {
      final info = result.data;
      final guide = mpvOptionGuides[widget.name];
      final fallback = _editableOptionDefault(info);
      final valid =
          result.connectionState != ConnectionState.waiting &&
          (_specified || widget.initial != null) &&
          info?.validate(_value.text) == null &&
          _value.value.composing.isCollapsed;
      final choices = info?.type == 'Flag'
          ? const ['yes', 'no']
          : info?.choices ?? const <String>[];
      final label = guide == null ? widget.name : context.l10n.text(guide.name);
      return SPDialog(
        title: Text(label),
        content: SizedBox(
          width: 680,
          height: 420,
          child: DirectoryScrollView(
            builder: (controller) => ListView(
              controller: controller,
              children: [
                if (guide != null) ...[
                  SelectableText('--${widget.name}'),
                  AppText(guide.description),
                ],
                if (widget.version != null) Text(widget.version!),
                if (widget.supported == false)
                  const AppText('本机 MPV 目录未列出此参数。')
                else if (widget.supported == null)
                  const AppText('此参数在当前 MPV 中的支持状态未知。')
                else if (result.connectionState == ConnectionState.waiting)
                  const AppText('正在读取参数详情。')
                else if (result.hasError || info == null)
                  const AppText('本机 MPV 未返回参数详情。'),
                if (info != null) ...[
                  Text(
                    context.l10n.format('类型：{type} · 参考默认值：{value}', {
                      'type': info.type,
                      'value': info.defaultValue ?? '—',
                    }),
                  ),
                  if (info.minimum != null || info.maximum != null)
                    Text(
                      context.l10n.format('范围：{min} 至 {max}', {
                        'min': info.minimum ?? '—',
                        'max': info.maximum ?? '—',
                      }),
                    ),
                  if (choices.isNotEmpty)
                    Text(
                      context.l10n.format('候选值：{values}', {
                        'values': choices.join(', '),
                      }),
                    ),
                  const AppText('配置文件、Profile 和启动参数都可能覆盖参考默认值。'),
                ],
                const SizedBox(height: 12),
                AppText(
                  widget.local.isNotEmpty
                      ? '已在此作用域配置'
                      : widget.locations.isEmpty
                      ? '扫描范围内尚未配置'
                      : '已在其他文件或作用域配置',
                ),
                for (final location in widget.locations)
                  SPTile(
                    onTap: () => Navigator.of(context).pop(location),
                    child: ListTile(
                      leading: const Icon(SPIcons.document),
                      title: Text(
                        '${location.$2.enabled ? '' : '#'}${location.$2.key}=${location.$2.value}',
                      ),
                      subtitle: Text(widget.locationLabel(location)),
                    ),
                  ),
                if (widget.allowValue) ...[
                  const SizedBox(height: 12),
                  SelectableText(widget.destination),
                  const SizedBox(height: 8),
                  _ManagerField(
                    label: '参数值',
                    child: TextField(
                      controller: _value,
                      onChanged: (_) => setState(() => _specified = true),
                      contextMenuBuilder: buildClipboardHistoryMenu,
                      decoration: InputDecoration(
                        errorText:
                            _specified && info?.validate(_value.text) != null
                            ? context.l10n.text('参数值不符合当前 MPV 的类型或范围。')
                            : null,
                      ),
                    ),
                  ),
                  if (choices.isNotEmpty)
                    SPDropdownButtonFormField<String>(
                      key: ValueKey(('option-choice', _value.text)),
                      isExpanded: true,
                      initialValue: choices.contains(_value.text)
                          ? _value.text
                          : null,
                      hint: const AppText('候选值'),
                      items: [
                        for (final choice in choices)
                          DropdownMenuItem(value: choice, child: Text(choice)),
                      ],
                      onChanged: (value) {
                        if (value != null) _selectValue(value);
                      },
                    ),
                  if (guide?.picker == MpvOptionPicker.font)
                    SPFontPicker(
                      selectedFamily: _value.text.isEmpty ? null : _value.text,
                      label: '字幕字体',
                      defaultLabel: '自动选择',
                      onChanged: (value) => _selectValue(value ?? ''),
                    ),
                  if (guide?.picker == MpvOptionPicker.color)
                    _choicePicker('选择颜色', const [
                      '#FFFFFF',
                      '#000000',
                      '#FFFF00',
                      '#FF0000',
                      '#00FF00',
                      '#00FFFF',
                    ]),
                  if (guide?.picker == MpvOptionPicker.file &&
                      widget.shaders.isNotEmpty)
                    _choicePicker('选择本地着色器', widget.shaders),
                  Align(
                    alignment: AlignmentDirectional.centerStart,
                    child: Wrap(
                      spacing: 8,
                      children: [
                        if (fallback != null)
                          SPButton(
                            onPressed: () => _selectValue(fallback),
                            label: const AppText('填入参考默认值'),
                          ),
                        if (guide?.picker == MpvOptionPicker.directory)
                          SPButton(
                            onPressed: () async {
                              try {
                                final path =
                                    await WindowsFolderPicker.pickDirectory(
                                      title: context.l10n.text('选择文件夹'),
                                    );
                                if (mounted && path != null) _selectValue(path);
                              } on AppException {
                                if (context.mounted) {
                                  ScaffoldMessenger.of(context).showSnackBar(
                                    const SPNotice(
                                      content: AppText('无法打开 Windows 文件夹选择器'),
                                    ),
                                  );
                                }
                              }
                            },
                            label: const AppText('选择文件夹'),
                          ),
                      ],
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const AppText('关闭'),
          ),
          if (widget.allowValue)
            FilledButton(
              onPressed: valid
                  ? () => Navigator.of(context).pop(_value.text)
                  : null,
              child: AppText(widget.initial == null ? '添加到此作用域' : '应用到草稿'),
            ),
        ],
      );
    },
  );

  Widget _choicePicker(String label, List<String> values) =>
      SPDropdownButtonFormField<String>(
        key: ValueKey((label, _value.text)),
        isExpanded: true,
        initialValue: values.contains(_value.text) ? _value.text : null,
        hint: AppText(label),
        items: [
          for (final value in values)
            DropdownMenuItem(
              value: value,
              child: Text(value, overflow: TextOverflow.ellipsis),
            ),
        ],
        onChanged: (value) {
          if (value != null) _selectValue(value);
        },
      );
}
