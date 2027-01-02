part of 'mpv_manager_page.dart';

extension _MpvTrialWorkspace on _MpvManagerPageState {
  Future<void> _openParameterCheck() => showGlassDialog<void>(
    context: context,
    barrierDismissible: false,
    builder: (_) => _MpvParameterCheckDialog(
      executable: _installation!.executable,
      options: {
        ...?_capabilities?.options,
        for (final entry in _optionDetails.entries) entry.key: ?entry.value,
      },
      onWorkChanged: (stop) => _stopParameterCheck = stop,
    ),
  );

  Map<String, String> get _trialVersions => {
    for (final draft in _drafts.values)
      if (_hasChanges(draft))
        draft.document.path:
            '${draft.document.revision}:${_hasInvalidFields(draft)}',
  };

  void _prepareTrial() {
    final scheme = _selectedScheme;
    final video = _trialVideo;
    final executable = _installation?.executable;
    if (scheme == null || video == null || executable == null) return;
    String? inputOverride;
    for (final arg in _previewPlayer.argsFor(_previewCategory?.mediaInfo)) {
      final value = arg.trim();
      if (value == '--') break;
      if (value.startsWith('--input-conf=') &&
          !RegExp(r'\s+--').hasMatch(value)) {
        inputOverride = value.substring('--input-conf='.length);
      }
    }
    _updateParameter(() {
      _trialDraftVersions = _trialVersions;
      _trialPreview = _readTrialPlan(
        scheme,
        executable,
        video,
        _trialSource,
        inputOverride,
        [
          for (final draft in _drafts.values)
            if (_hasChanges(draft))
              (document: draft.document, invalid: _hasInvalidFields(draft)),
        ],
      );
    });
  }

  Future<({MpvTrialPlan? plan, String? error})> _readTrialPlan(
    MpvScheme scheme,
    String executable,
    String video,
    MpvTrialSource source,
    String? inputOverride,
    List<MpvTrialDraft> drafts,
  ) async {
    try {
      return (
        plan: await prepareMpvTrial(
          scheme: scheme,
          executable: executable,
          video: video,
          source: source,
          drafts: drafts,
          inputOverride: inputOverride,
        ),
        error: null,
      );
    } on MpvManagerException catch (error) {
      return (
        plan: null,
        error: switch (error.code) {
          'trialVideo' => '请选择可读取的本地视频文件。',
          'trialDirectory' => '方案目录不存在，请核对目录路径。',
          _ => _message(error),
        },
      );
    } on FileSystemException catch (error) {
      return (plan: null, error: _message(error));
    }
  }

  Future<void> _chooseTrialVideo() async {
    try {
      final path = await WindowsFolderPicker.pickVideo(
        title: context.l10n.text('选择本地视频'),
      );
      if (!mounted || path == null) return;
      _updateParameter(() => _trialVideo = path);
      _prepareTrial();
    } on AppException catch (error) {
      if (mounted) _notice(error.message);
    }
  }

  Future<void> _startTrial(MpvTrialPlan plan) async {
    if (_trialSession != null) return;
    final session = MpvTrialSession(
      plan,
      onState: (state) {
        if (mounted) _updateParameter(() => _trialState = state);
      },
      onLog: (entry) {
        if (!mounted) return;
        _trialLogs.add(entry);
        if (_trialLogs.length > 160) _trialLogs.removeAt(0);
        _trialLogRefresh ??= Timer(const Duration(milliseconds: 120), () {
          _trialLogRefresh = null;
          if (mounted &&
              _contentTab == _Tab.schemes &&
              _schemePane == _SchemePane.trial) {
            _updateParameter(() {});
          }
        });
      },
    );
    _updateParameter(() {
      _runningTrial = plan;
      _trialSession = session;
      _trialState = null;
      _trialLogs.clear();
    });
    try {
      await session.start();
    } finally {
      if (mounted) _updateParameter(() => _trialSession = null);
    }
  }

  Widget _trialWorkspace() {
    final active = _trialSession != null;
    final scheme = _selectedScheme;
    final preview = _trialPreview;
    final changed =
        preview != null && !mapEquals(_trialDraftVersions, _trialVersions);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (!active)
          SettingsGroupCard(
            icon: SPIcons.playerSettings,
            title: '选择试播来源',
            description: '所选方案在独立窗口播放本地视频，试播续播目录单独管理。',
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (scheme == null) const AppText('请先选择一个本地配置方案。'),
                if (scheme != null) ...[
                  Align(
                    alignment: AlignmentDirectional.centerStart,
                    child: SPButton(
                      onPressed: _installation == null || !Platform.isWindows
                          ? null
                          : _chooseTrialVideo,
                      label: const AppText('选择本地视频'),
                    ),
                  ),
                  if (_trialVideo case final video?) _schemeText(video),
                  const SizedBox(height: 12),
                  _ManagerField(
                    label: '试播配置来源',
                    child: SPDropdownButtonFormField<MpvTrialSource>(
                      initialValue: _trialSource,
                      isExpanded: true,
                      items: [
                        for (final source in MpvTrialSource.values)
                          DropdownMenuItem(
                            value: source,
                            child: AppText(_trialSourceLabel(source)),
                          ),
                      ],
                      onChanged: (source) {
                        if (source == null) return;
                        _updateParameter(() => _trialSource = source);
                        _prepareTrial();
                      },
                    ),
                  ),
                  if (_trialVideo != null && (preview == null || changed)) ...[
                    const SizedBox(height: 12),
                    Align(
                      alignment: AlignmentDirectional.centerStart,
                      child: SPButton(
                        onPressed: _prepareTrial,
                        label: const AppText('更新试播预览'),
                      ),
                    ),
                  ],
                  if (changed) const AppText('文件草稿已变化，请更新试播预览。'),
                  if (preview != null && !changed)
                    FutureBuilder<({MpvTrialPlan? plan, String? error})>(
                      future: preview,
                      builder: (context, snapshot) {
                        if (snapshot.connectionState != ConnectionState.done) {
                          return const AppText('正在检查试播文件…');
                        }
                        final result = snapshot.requireData;
                        return result.plan == null
                            ? AppText(result.error!)
                            : _trialPlanDetails(result.plan!);
                      },
                    ),
                ],
              ],
            ),
          ),
        if (_runningTrial case final plan?) ...[
          if (!active) const SizedBox(height: 16),
          _trialMonitor(plan),
        ],
      ],
    );
  }

  Widget _trialPlanDetails(MpvTrialPlan plan) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      const SizedBox(height: 12),
      _schemeText(plan.executable),
      _schemeText(
        _capabilities?.version ?? context.l10n.text(_probeError ?? '正在读取参数信息…'),
      ),
      _schemeText(plan.scheme.directory),
      _schemeText(
        plan.scheme.profile == null
            ? context.l10n.text('沿用目录内的 Profile 规则')
            : '[${plan.scheme.profile}]',
      ),
      if (plan.inputOverride case final path?)
        _schemeText('input-conf: ${sanitizeMpvTrialLog(path)}'),
      const SizedBox(height: 8),
      AppText(
        plan.source == MpvTrialSource.saved
            ? '本次读取磁盘配置，未保存的文件草稿不参与试播。'
            : '本次使用当前文件草稿与对应资源的临时副本。',
      ),
      const AppText('试播采用方案目录、启动 Profile 和明确的 input-conf。'),
      const AppText('第三方脚本和条件 Profile 可能执行代码并写入数据。请确认所选配置可信。'),
      if (plan.blocked) const AppText('请处理下列试播阻塞项，或选择可用的配置来源。'),
      ExpansionTile(
        initiallyExpanded: plan.blocked,
        title: const AppText('检查文件来源'),
        children: [
          for (final file in plan.files)
            ListTile(
              title: _schemeText(sanitizeMpvTrialLog(file.path)),
              subtitle: AppText(switch (file.use) {
                MpvTrialFileUse.disk => '磁盘文件',
                MpvTrialFileUse.draft => '纳入文件草稿',
                MpvTrialFileUse.excludedDraft => '未纳入的文件草稿',
                MpvTrialFileUse.external => '外部引用 · 从原路径读取',
                MpvTrialFileUse.unresolved => '无法确认的文件来源',
                MpvTrialFileUse.blocked => '此文件或配置项阻塞当前试播',
              }),
            ),
        ],
      ),
      Align(
        alignment: AlignmentDirectional.centerStart,
        child: SPButton(
          kind: SPButtonKind.primary,
          onPressed: plan.blocked ? null : () => _startTrial(plan),
          label: const AppText('开始独立试播'),
        ),
      ),
    ],
  );

  Widget _trialMonitor(MpvTrialPlan plan) {
    final phase = _trialState?.phase ?? MpvTrialPhase.preparing;
    return SettingsGroupCard(
      icon: SPIcons.document,
      title: '试播状态与日志',
      description: '文件加载和播放错误按本次独立窗口报告。',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(plan.scheme.name),
          AppText(_trialSourceLabel(plan.source)),
          _schemeText(plan.video),
          if (_trialState?.version case final version?) _schemeText(version),
          if (_trialState?.pid case final id?) Text('PID $id'),
          AppText(switch (phase) {
            MpvTrialPhase.preparing => '正在准备试播…',
            MpvTrialPhase.opening => '正在加载试播视频…',
            MpvTrialPhase.playing => '试播视频已加载',
            MpvTrialPhase.finished => '试播已结束',
            MpvTrialPhase.stopped => '试播已停止',
            MpvTrialPhase.launchError => '试播启动失败',
            MpvTrialPhase.loadError => '试播视频加载失败',
            MpvTrialPhase.playbackError => '试播中发生播放错误',
          }),
          if (_trialSession case final session?)
            Align(
              alignment: AlignmentDirectional.centerStart,
              child: SPButton(
                onPressed: session.stop,
                label: const AppText('停止试播'),
              ),
            ),
          _ManagerField(
            label: '日志级别',
            child: SPDropdownButtonFormField<int>(
              initialValue: _trialMinimumLevel?.index ?? -1,
              isExpanded: true,
              items: [
                const DropdownMenuItem(value: -1, child: AppText('全部级别')),
                for (final level in [
                  MpvTrialLogLevel.warning,
                  MpvTrialLogLevel.error,
                ])
                  DropdownMenuItem(
                    value: level.index,
                    child: AppText(_trialLogLevelLabel(level)),
                  ),
              ],
              onChanged: (level) => _updateParameter(
                () => _trialMinimumLevel = level == null || level < 0
                    ? null
                    : MpvTrialLogLevel.values[level],
              ),
            ),
          ),
          for (final entry in _trialLogs)
            if (_trialMinimumLevel == null ||
                entry.level.index <= _trialMinimumLevel!.index)
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    _schemeText(
                      '${context.l10n.text(_trialLogLevelLabel(entry.level))} · ${entry.message}',
                    ),
                    if (entry.location case final location?)
                      SPButton(
                        onPressed: () => _source(
                          location.document.path,
                          location.document.kind,
                          target: location,
                        ),
                        label: const AppText('定位源码'),
                      ),
                  ],
                ),
              ),
        ],
      ),
    );
  }
}

String _trialSourceLabel(MpvTrialSource source) => switch (source) {
  MpvTrialSource.saved => '已保存配置',
  MpvTrialSource.draft => '当前文件草稿',
};

String _trialLogLevelLabel(MpvTrialLogLevel level) => switch (level) {
  MpvTrialLogLevel.error => '诊断错误',
  MpvTrialLogLevel.warning => '诊断警告',
  MpvTrialLogLevel.info => '诊断信息',
};

class _MpvParameterCheckDialog extends StatefulWidget {
  const _MpvParameterCheckDialog({
    required this.executable,
    required this.options,
    required this.onWorkChanged,
  });
  final String executable;
  final Map<String, MpvOptionInfo> options;
  final ValueChanged<Future<void> Function()?> onWorkChanged;

  @override
  State<_MpvParameterCheckDialog> createState() =>
      _MpvParameterCheckDialogState();
}

class _MpvParameterCheckDialogState extends State<_MpvParameterCheckDialog> {
  final _value = TextEditingController();
  final _name = TextEditingController();
  MpvParameterValidation? _running;
  MpvParameterResult? _result;

  Future<void> _run() async {
    final task = MpvParameterValidation();
    setState(() {
      _running = task;
      _result = null;
    });
    widget.onWorkChanged(task.stop);
    try {
      final result = await task.run(
        widget.executable,
        _name.text.trim(),
        _value.text.trim(),
      );
      if (mounted) setState(() => _result = result);
    } finally {
      widget.onWorkChanged(null);
      if (mounted) setState(() => _running = null);
    }
  }

  Future<void> _close() async {
    await _running?.stop();
    if (mounted) Navigator.of(context).pop();
  }

  @override
  void dispose() {
    unawaited(_running?.stop());
    _name.dispose();
    _value.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final result = _result;
    final testValue = _value.text.trim();
    final metadata = widget.options[_name.text.trim()];
    final invalid = metadata?.validate(testValue);
    return PopScope(
      canPop: _running == null,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) unawaited(_close());
      },
      child: SPDialog(
        title: const AppText('验证单项参数'),
        content: SizedBox(
          width: 530,
          child: DirectoryScrollView(
            builder: (controller) => SingleChildScrollView(
              controller: controller,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  const AppText('独立 MPV 仅检查单项参数是否可解析，支持数字、开关和部分枚举。'),
                  const SizedBox(height: 12),
                  _ManagerField(
                    label: 'MPV 参数名称',
                    child: TextField(
                      controller: _name,
                      autofocus: true,
                      enabled: _running == null,
                      decoration: const InputDecoration(
                        hintText: 'sub-font-size',
                      ),
                      contextMenuBuilder: buildClipboardHistoryMenu,
                      onChanged: (_) => setState(() => _result = null),
                    ),
                  ),
                  const SizedBox(height: 12),
                  _ManagerField(
                    label: '参数值',
                    child: TextField(
                      controller: _value,
                      enabled: _running == null,
                      decoration: const InputDecoration(hintText: '35'),
                      contextMenuBuilder: buildClipboardHistoryMenu,
                      onChanged: (_) => setState(() => _result = null),
                    ),
                  ),
                  if (_running != null ||
                      metadata != null && testValue.isNotEmpty ||
                      result != null)
                    const SizedBox(height: 12),
                  if (_running != null) const AppText('正在验证参数…'),
                  if (metadata != null && testValue.isNotEmpty)
                    AppText(
                      invalid == null ? '静态检查通过' : '此值与已读取的 MPV 参数类型或范围不符。',
                    ),
                  if (result != null)
                    AppText(switch (result.verdict) {
                      MpvParameterVerdict.accepted => 'MPV 接受该参数值',
                      MpvParameterVerdict.rejected => 'MPV 拒绝该参数值',
                      MpvParameterVerdict.unsupported => '该参数或值当前无法独立验证',
                      MpvParameterVerdict.unavailable => '无法完成参数验证',
                      MpvParameterVerdict.cancelled => '参数验证已取消',
                    }),
                  if (result != null && result.detail.isNotEmpty)
                    SelectableText(
                      sanitizeMpvTrialLog(result.detail),
                      contextMenuBuilder: buildSPTextSelectionMenu,
                    ),
                ],
              ),
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: _close,
            child: AppText(_running == null ? '关闭' : '取消'),
          ),
          FilledButton(
            onPressed:
                _running == null &&
                    _name.text.trim().isNotEmpty &&
                    testValue.isNotEmpty
                ? _run
                : null,
            child: const AppText('验证参数'),
          ),
        ],
      ),
    );
  }
}
